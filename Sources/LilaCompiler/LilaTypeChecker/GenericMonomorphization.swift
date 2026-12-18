// GenericMonomorphization.swift
//
// Generic type and function monomorphization (`ensureTypeReady`), comptime
// parameter binding, checked type lookups, and invocation checking for LilaTypeChecker.

import Foundation

extension LilaTypeChecker {
    // MARK: Generic Monomorphization

    /// Collects enclosing object names for any `Owner.where.Member` types referenced in `types`.
    static func collectObjectWhereOwners(in types: [LilaType]) -> [String] {
        var owners = Set<String>()
        var stack = types
        while let t = stack.popLast() {
            switch t {
            case .custom(let name):
                if let r = name.range(of: ".where.") {
                    owners.insert(String(name[..<r.lowerBound]))
                }
            case .generic(let name, let gArgs):
                if let r = name.range(of: ".where.") {
                    owners.insert(String(name[..<r.lowerBound]))
                }
                stack.append(contentsOf: gArgs)
            default:
                t.forEachChild { stack.append($0) }
            }
        }
        return owners.sorted()
    }

    static func ensureTypeReady(_ type: LilaType, ctx: inout CheckContext) throws {
        if case .generic = type {
            let quickMangled = mangleType(type)
            if ctx.program.env.instantiatedStructs[quickMangled] != nil ||
               ctx.program.env.instantiatedUnions[quickMangled] != nil ||
               ctx.program.env.instantiatedObjects[quickMangled] != nil {
                return
            }
        }
        switch type {
        case .function(let params, let returnType, _, _):
            for param in params {
                try ensureTypeReady(param, ctx: &ctx)
            }
            if returnType != .void {
                try ensureTypeReady(returnType, ctx: &ctx)
            }
            return
        case .invocation(let returnType, _, _), .threadHandle(let returnType):
            if returnType != .void {
                try ensureTypeReady(returnType, ctx: &ctx)
            }
            return
        case .associated(let base, _):
            try ensureTypeReady(base, ctx: &ctx)
            return
        case .buffer(let elem):
            try ensureTypeReady(elem, ctx: &ctx)
            return
        case .pointer(let kind, let pointee):
            try ensureTypeReady(pointee, ctx: &ctx)
            if case .multiple(isMutable: false) = kind {
                try validateMultiplePtrResourceBoundary(pointee: pointee, pointerType: type, ctx: ctx)
            }
            return
        case .generic:
            break
        default:
            return
        }
        guard case .generic(let baseName, let args) = type else {
            return
        }
        for arg in args {
            try ensureTypeReady(arg, ctx: &ctx)
        }
        guard try registerComptimeFunctions(in: args, ctx: &ctx) else { return }
        // Only monomorphize when all arguments are concrete.
        guard args.allSatisfy({ isConcreteType($0, ctx: ctx) }) else {
            // Still verify generic arity and constraint satisfaction abstractly!
            if let st = ctx.program.env.lookupStruct(baseName) {
                try verifyTypeArgsAgainstParams(name: baseName, typeParams: st.typeParams, args: args, selfType: type, ctx: ctx)
            } else if let u = ctx.program.env.lookupUnion(baseName) {
                try verifyTypeArgsAgainstParams(name: baseName, typeParams: u.typeParams, args: args, selfType: type, ctx: ctx)
            } else if let obj = ctx.program.env.lookupObject(baseName) {
                try verifyTypeArgsAgainstParams(name: baseName, typeParams: obj.typeParams, args: args, selfType: type, ctx: ctx)
            } else {
                throw LilaCompileError.undefinedType(baseName)
            }
            return
        }

        let mangled = mangleType(type)

        if let stDef = ctx.program.env.lookupStruct(baseName), !stDef.typeParams.isEmpty {
            try verifyTypeArgsAgainstParams(name: baseName, typeParams: stDef.typeParams, args: args, selfType: type, ctx: ctx)
            if ctx.program.deferFunctionConstants && stDef.deinitBody != nil {
                ctx.program.didDeferInstantiation = true
                return
            }
            if ctx.program.env.instantiatedStructs[mangled] != nil { return }
            if ctx.program.activeMonoKeys.contains(mangled) { return }
            guard ctx.program.activeMonoKeys.count < 32 else {
                throw LilaCompileError.genericRecursionLimitExceeded(mangled)
            }
            ctx.program.activeMonoKeys.append(mangled)
            defer { ctx.program.activeMonoKeys.removeLast() }

            var map: [String: LilaType] = [:]
            for (i, tp) in stDef.typeParams.enumerated() { map[tp.name] = args[i] }
            let monoFields = try stDef.fields.map {
                LilaStructField(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx))
            }
            let subDeinit: [LilaStmt]? = try stDef.deinitBody.map { body in
                try body.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
            }
            let monoDef = CheckedStructDef(
                isLocal: stDef.isLocal,
                name: mangled,
                typeParams: [],
                conformances: [],
                fields: monoFields,
                deinitBody: subDeinit,
                definingScopeDepth: stDef.definingScopeDepth,
                isIsolatedWhereType: stDef.isIsolatedWhereType
            )
            ctx.program.env.instantiatedStructs[mangled] = monoDef
            let loweredDeinit: [LilaStmt]?
            do {
                let savedAllowLink = ctx.callable.allowLinkInCurrentTypeDecl
                if stDef.isIsolatedWhereType || args.contains(where: { containsLinkPtr($0, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil }) {
                    ctx.callable.allowLinkInCurrentTypeDecl = true
                }
                defer { ctx.callable.allowLinkInCurrentTypeDecl = savedAllowLink }
                for f in monoFields {
                    let allowLocalHere = stDef.isLocal || stDef.typeParams.contains(where: \.allowsLocal)
                    let pos: PointerTypePosition = allowLocalHere
                        ? .localField(owner: type.descriptionName, name: f.name)
                        : .field(owner: type.descriptionName, name: f.name)
                    try validatePointerType(f.type, position: pos, isTake: false, ctx: ctx)
                    if let syncHit = containsSyncPtr(f.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                        throw DiagnosticBuilder.cannotStoreSyncPtr(
                            kind: "struct",
                            typeName: type.descriptionName,
                            memberKind: "field",
                            memberName: f.name,
                            syncHit: syncHit
                        )
                    }
                    try ensureTypeReady(f.type, ctx: &ctx)
                }
                if let rawDeinit = subDeinit {
                    let depth = min(stDef.definingScopeDepth, ctx.program.env.scopes.count - 1)
                    let savedScopes = Array(ctx.program.env.scopes.dropFirst(depth + 1))
                    ctx.program.env.scopes = Array(ctx.program.env.scopes.prefix(depth + 1))
                    var pushedWhereScopes = 0
                    for owner in collectObjectWhereOwners(in: args) {
                        if let ws = ctx.program.env.objectWhereScopes[owner] {
                            ctx.program.env.scopes.append(ws)
                            pushedWhereScopes += 1
                        }
                    }
                    defer {
                        for _ in 0..<pushedWhereScopes { ctx.program.env.popScope() }
                        ctx.program.env.scopes.append(contentsOf: savedScopes)
                    }
                    let isComptimeOnlyMono = containsComptimeOnlyType(type)
                    loweredDeinit = try ctx.withMonomorphizedBody { ctx -> [LilaStmt] in
                        ctx.flow.resetForCallable()
                        let deinitKey = "deinit:\(mangled)"
                        ctx.callable.key = deinitKey
                        ctx.callable.syncObjectName = nil
                        ctx.callable.isInsideSyncContext = false
                        ctx.program.env.syncCallGraph.setDisplayName("\(type.descriptionName).deinit", for: deinitKey)
                        ctx.bindTypeParams([], clearExisting: true)
                        ctx.callable.associatedTypes = [:]
                        ctx.callable.returnType = .void
                        ctx.callable.objectType = nil
                        ctx.callable.selfType = type
                        ctx.callable.selfMode = .deinitializing
                        ctx.callable.enclosingLocalSelfContext = false
                        ctx.callable.isInStructDeinit = true
                        ctx.callable.allowedEffects = .all
                        ctx.callable.isPure = false
                        ctx.callable.isInComptimeContext = isComptimeOnlyMono
                        ctx.program.env.pushScope()
                        defer { ctx.popScope() }
                        let fieldScopeIdx = ctx.program.env.scopes.count - 1
                        ctx.callable.structDeinitFieldScopeDepth = fieldScopeIdx
                        ctx.callable.structDeinitFields = Set(monoFields.map(\.name))
                        for field in monoFields {
                            let origin: IsolationOrigin? = isCopyableAndPointerFree(field.type, ctx: ctx)
                                ? nil
                                : IsolationOrigin(objectName: type.descriptionName, fieldName: field.name, pathDescription: field.name)
                            ctx.program.env.scopes[fieldScopeIdx].variables[field.name] = CheckedVarBinding(
                                type: field.type,
                                isMutable: true,
                                isolationOrigin: origin
                            )
                            if let origin = origin {
                                ctx.flow.isolatedVariables[VarKey(scopeDepth: fieldScopeIdx, name: field.name)] = origin
                            }
                        }
                        ctx.program.env.pushScope()
                        defer { ctx.popScope() }
                        let bodyScopeIdx = ctx.program.env.scopes.count - 1
                        ctx.callable.scopeDepth = bodyScopeIdx
                        return try checkStatementList(rawDeinit, ctx: &ctx)
                    }
                } else {
                    loweredDeinit = nil
                }
            } catch {
                ctx.program.env.instantiatedStructs.removeValue(forKey: mangled)
                throw error
            }
            let erasedFields = monoFields.map { LilaStructField(name: $0.name, type: ctx.program.env.eraseToRuntimeType($0.type)) }
            let monoDecl: LilaStmt = .structDecl(visibility: .private, isLocal: stDef.isLocal, name: mangled, typeParams: [], conformances: [], fields: erasedFields, deinitBody: loweredDeinit)
            ctx.program.env.cachedMonoDecls[mangled] = monoDecl
            let structEmitDepth = stDef.isIsolatedWhereType ? 0 : stDef.definingScopeDepth
            ctx.program.emittedMonoDeclsByDepth[structEmitDepth, default: []].append(monoDecl)
            return
        }

        if let uDef = ctx.program.env.lookupUnion(baseName), !uDef.typeParams.isEmpty {
            try verifyTypeArgsAgainstParams(name: baseName, typeParams: uDef.typeParams, args: args, selfType: type, ctx: ctx)
            if isUnionRecursive(baseName, env: ctx.program.env) && containsLocalType(type, ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "recursive union '\(type.descriptionName)' cannot be instantiated with a local type"
                )
            }
            let hasMembers = !uDef.rawMethods.isEmpty || !uDef.rawOperators.isEmpty
            if ctx.program.deferFunctionConstants && hasMembers {
                ctx.program.didDeferInstantiation = true
                return
            }
            if ctx.program.env.instantiatedUnions[mangled] != nil { return }
            if ctx.program.activeMonoKeys.contains(mangled) { return }
            guard ctx.program.activeMonoKeys.count < 32 else {
                throw LilaCompileError.genericRecursionLimitExceeded(mangled)
            }
            ctx.program.activeMonoKeys.append(mangled)
            defer { ctx.program.activeMonoKeys.removeLast() }

            var map: [String: LilaType] = [:]
            for (i, tp) in uDef.typeParams.enumerated() { map[tp.name] = args[i] }
            map = withComptimeValueTypes(map, typeParams: uDef.typeParams)

            let monoVariants = try uDef.variants.map { variant in
                if baseName == "Result", variant.name == "Ok", args.count >= 1,
                   args[0] == .void || ctx.program.env.eraseToRuntimeType(args[0]) == .void {
                    return LilaUnionVariant(name: "Ok", fields: [])
                }
                return LilaUnionVariant(
                    name: variant.name,
                    fields: try variant.fields.map {
                        LilaStructField(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx))
                    }
                )
            }
            var subAssoc: [String: LilaType] = [:]
            for (k, v) in uDef.associatedTypes {
                subAssoc[k] = try substituteType(v, map: map, selfType: type, ctx: ctx)
            }

            let skipAllBuiltInMethods = uDef.isBuiltIn && args.contains(where: { containsComptimeOnlyType($0) })
            let isResultVoidT = uDef.isBuiltIn && baseName == "Result" && args.count >= 1 && (args[0] == .void || ctx.program.env.eraseToRuntimeType(args[0]) == .void)
            func shouldSkipBuiltInMethod(_ methodName: String) -> Bool {
                guard uDef.isBuiltIn else { return false }
                let tArg = args.count >= 1 ? args[0] : .void
                let eArg = args.count >= 2 ? args[1] : .void
                let tRestricted = isNonCopyable(tArg, ctx: ctx) || containsLocalType(tArg, ctx: ctx)
                    || containsLinkPtr(tArg, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil
                let eRestricted = isNonCopyable(eArg, ctx: ctx) || containsLocalType(eArg, ctx: ctx)
                    || containsLinkPtr(eArg, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil
                if baseName == "Optional" {
                    switch methodName {
                    case "isSome", "isNone":
                        return isNonCopyable(tArg, ctx: ctx)
                    case "unwrapOr", "unwrapOrElse", "expect", "orElse", "filter":
                        return tRestricted
                    default:
                        return tRestricted
                    }
                }
                if baseName == "Result" {
                    switch methodName {
                    case "isOk", "isErr":
                        return args.contains(where: { isNonCopyable($0, ctx: ctx) })
                    case "unwrapOr", "expect", "ok":
                        return isResultVoidT || tRestricted
                    case "unwrapOrElse":
                        return isResultVoidT || tRestricted || eRestricted
                    case "err":
                        return eRestricted
                    default:
                        return tRestricted || eRestricted
                    }
                }
                return args.contains(where: { isNonCopyable($0, ctx: ctx) })
            }

            var subMethodMap: [String: LilaObjectMethod] = [:]
            var subMethodList: [LilaObjectMethod] = []
            if !skipAllBuiltInMethods {
                for m in uDef.rawMethods {
                    if shouldSkipBuiltInMethod(m.name) {
                        continue
                    }
                    let oldPrefix = "\(uDef.name).\(m.name).where"
                    let newPrefix = "\(mangled).\(m.name).where"
                    let p = try m.params.map {
                        LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx), isTake: $0.isTake, isMutable: $0.isMutable)
                    }
                    let ret = try substituteType(m.returnType, map: map, selfType: type, ctx: ctx)
                    let b = try m.body.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                    let w = try m.whereDecls.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                    let sm = LilaObjectMethod(
                        annotations: m.annotations,
                        visibility: m.visibility,
                        isMutating: false,
                        name: m.name,
                        params: p,
                        returnType: ret,
                        body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix),
                        whereDecls: rewriteWherePrefix(in: w, from: oldPrefix, to: newPrefix)
                    )
                    subMethodMap[m.name] = sm
                    subMethodList.append(sm)
                }
            }
            var subOperatorMap: [OperatorKey: LilaOperatorDecl] = [:]
            var subOperatorList: [LilaOperatorDecl] = []
            for opDecl in uDef.rawOperators {
                let oldPrefix = "\(uDef.name).op_\(opDecl.op.mangledName).where"
                let newPrefix = "\(mangled).op_\(opDecl.op.mangledName).where"
                let p = try opDecl.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx), isTake: $0.isTake)
                }
                let ret = try substituteType(opDecl.returnType, map: map, selfType: type, ctx: ctx)
                let b = try opDecl.body.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                let w = try opDecl.whereDecls.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                let sop = LilaOperatorDecl(
                    annotations: opDecl.annotations,
                    visibility: opDecl.visibility,
                    op: opDecl.op,
                    params: p,
                    returnType: ret,
                    body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix),
                    whereDecls: rewriteWherePrefix(in: w, from: oldPrefix, to: newPrefix)
                )
                subOperatorMap[OperatorKey(op: opDecl.op, arity: p.count)] = sop
                subOperatorList.append(sop)
            }

            let monoDef = CheckedUnionDef(
                annotations: uDef.annotations,
                name: mangled,
                callGraphID: mangled,
                typeParams: [],
                conformances: [],
                associatedTypes: subAssoc,
                variants: monoVariants,
                methods: subMethodMap,
                operators: subOperatorMap,
                definingScopeDepth: uDef.definingScopeDepth,
                isBuiltIn: uDef.isBuiltIn,
                isIsolatedWhereType: uDef.isIsolatedWhereType
            )
            // Register BEFORE recursing into variant fields/methods so recursive generic unions terminate cleanly.
            ctx.program.env.instantiatedUnions[mangled] = monoDef

            let loweredMethods: [LilaObjectMethod]
            let loweredOpMethods: [LilaObjectMethod]
            do {
                let unionAllowsLocalField = uDef.typeParams.contains(where: \.allowsLocal)
                let savedAllowLinkUnion = ctx.callable.allowLinkInCurrentTypeDecl
                if uDef.isIsolatedWhereType || uDef.isBuiltIn || args.contains(where: { containsLinkPtr($0, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil }) {
                    ctx.callable.allowLinkInCurrentTypeDecl = true
                }
                for v in monoVariants {
                    for f in v.fields {
                        let pos: PointerTypePosition = unionAllowsLocalField
                            ? .localField(owner: "\(type.descriptionName).\(v.name)", name: f.name)
                            : .field(owner: "\(type.descriptionName).\(v.name)", name: f.name)
                        try validatePointerType(f.type, position: pos, isTake: false, ctx: ctx)
                        if !uDef.isBuiltIn,
                           let syncHit = containsSyncPtr(f.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                            throw DiagnosticBuilder.cannotStoreSyncPtr(
                                kind: "union",
                                typeName: type.descriptionName,
                                memberKind: "variant",
                                memberName: "\(v.name).\(f.name)",
                                syncHit: syncHit
                            )
                        }
                        try ensureTypeReady(f.type, ctx: &ctx)
                    }
                }
                ctx.callable.allowLinkInCurrentTypeDecl = savedAllowLinkUnion
                if subMethodList.isEmpty && subOperatorList.isEmpty {
                    loweredMethods = []
                    loweredOpMethods = []
                } else {
                    let depth = min(uDef.definingScopeDepth, ctx.program.env.scopes.count - 1)
                    let savedScopes = Array(ctx.program.env.scopes.dropFirst(depth + 1))
                    ctx.program.env.scopes = Array(ctx.program.env.scopes.prefix(depth + 1))
                    var pushedWhereScopes = 0
                    for owner in collectObjectWhereOwners(in: args) {
                        if let ws = ctx.program.env.objectWhereScopes[owner] {
                            ctx.program.env.scopes.append(ws)
                            pushedWhereScopes += 1
                        }
                    }
                    defer {
                        for _ in 0..<pushedWhereScopes { ctx.program.env.popScope() }
                        ctx.program.env.scopes.append(contentsOf: savedScopes)
                    }

                    let uDefault = uDef.annotations.effectiveEffects(default: .outside)
                    let uIsPure = uDef.annotations.isPure
                    let isComptimeOnlyMono = containsComptimeOnlyType(type)

                    (loweredMethods, loweredOpMethods) = try ctx.withMonomorphizedBody {
                        ctx -> ([LilaObjectMethod], [LilaObjectMethod]) in
                        ctx.bindTypeParams([], clearExisting: true)
                        ctx.callable.associatedTypes = subAssoc
                        ctx.callable.isInComptimeContext = isComptimeOnlyMono
                        ctx.callable.enclosingLocalSelfContext = false
                        ctx.callable.structDeinitFields = []
                        ctx.callable.structDeinitFieldScopeDepth = nil
                        if uDef.isBuiltIn || ctx.program.env.stdlibCanonicalNames.contains(baseName) {
                            ctx.callable.isInsideStdlib = true
                        }
                        if baseName.hasPrefix(LilaStdlibNames.threadsPrefix) {
                            ctx.callable.isInsideStdThreadsModule = true
                        }
                        let isLinkBearingUnion = uDef.isIsolatedWhereType || ((uDef.isBuiltIn || ctx.program.env.stdlibCanonicalNames.contains(baseName))
                            && args.contains(where: { containsLinkPtr($0, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil }))
                        ctx.callable.isInsideIsolatedObject = isLinkBearingUnion
                        ctx.callable.allowLinkInCurrentTypeDecl = isLinkBearingUnion
                        ctx.callable.strictness = ctx.program.declStrictness[baseName] ?? .easy

                        var methodsOut: [LilaObjectMethod] = []
                        for m in subMethodList {
                            let methodKey = "method:\(mangled).\(m.name)"
                            ctx.callable.key = methodKey
                            ctx.callable.isInsideSyncContext = false
                            ctx.callable.syncObjectName = nil
                            ctx.program.env.syncCallGraph.setDisplayName("\(type.descriptionName).\(m.name)", for: methodKey)
                            ctx.callable.returnType = m.returnType
                            ctx.callable.objectType = mangled
                            ctx.callable.selfType = type
                            ctx.callable.selfMode = .readOnly
                            ctx.flow.resetForCallable()
                            ctx.lastExprProvenance = .empty
                            ctx.callable.lifetime = effectiveLifetimeSources(
                                explicit: m.annotations.lifetime,
                                isMethod: true,
                                isMutatingMethod: false,
                                returnType: m.returnType,
                                env: ctx.program.env,
                                activeTypeParams: ctx.callable.activeTypeParams
                            )
                            ctx.callable.isInStructDeinit = false
                            ctx.callable.isPure = m.annotations.isPure || uIsPure
                            ctx.callable.allowedEffects = ctx.callable.isPure ? .none : m.annotations.effectiveEffects(default: uDefault)
                            try ensureTypeReady(m.returnType, ctx: &ctx)
                            let (loweredBody, _) = try checkCallableBody(
                                body: m.body,
                                whereDecls: m.whereDecls,
                                displayName: "\(mangled).\(m.name)",
                                params: m.params,
                                returnType: m.returnType,
                                selfMode: ctx.callable.selfMode,
                                ensureParamTypesReady: true,
                                registerStrictnessParams: false,
                                definiteReturnDisplayName: "\(type.descriptionName).\(m.name)",
                                ctx: &ctx
                            )
                            let erasedParams = m.params.map {
                                LilaParam(name: $0.name, type: ctx.program.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
                            }
                            methodsOut.append(LilaObjectMethod(
                                annotations: m.annotations,
                                visibility: m.visibility,
                                isMutating: false,
                                name: m.name,
                                params: erasedParams,
                                returnType: ctx.program.env.eraseToRuntimeType(m.returnType),
                                body: loweredBody
                            ))
                        }

                        var opMethodsOut: [LilaObjectMethod] = []
                        for opDecl in subOperatorList {
                            let opKey = "op:\(mangled).\(opDecl.op.mangledName)"
                            ctx.callable.key = opKey
                            ctx.callable.isInsideSyncContext = false
                            ctx.callable.syncObjectName = nil
                            ctx.program.env.syncCallGraph.setDisplayName("\(type.descriptionName).operator \(opDecl.op.rawValue)", for: opKey)
                            ctx.callable.returnType = opDecl.returnType
                            ctx.callable.objectType = mangled
                            ctx.callable.selfType = type
                            ctx.callable.selfMode = nil
                            ctx.flow.resetForCallable()
                            ctx.callable.isInStructDeinit = false
                            ctx.lastExprProvenance = .empty
                            ctx.callable.lifetime = nil
                            ctx.callable.isPure = opDecl.annotations.isPure || uIsPure
                            ctx.callable.allowedEffects = ctx.callable.isPure ? .none : opDecl.annotations.effectiveEffects(default: uDefault)
                            try ensureTypeReady(opDecl.returnType, ctx: &ctx)
                            let (loweredBody, _) = try checkCallableBody(
                                body: opDecl.body,
                                whereDecls: opDecl.whereDecls,
                                displayName: "\(mangled).operator \(opDecl.op.rawValue)",
                                params: opDecl.params,
                                returnType: opDecl.returnType,
                                ensureParamTypesReady: true,
                                registerStrictnessParams: false,
                                definiteReturnDisplayName: "\(type.descriptionName).operator \(opDecl.op.rawValue)",
                                ctx: &ctx
                            )
                            opMethodsOut.append(lowerObjectOperatorToMethod(opDecl, selfType: type, env: ctx.program.env, checkedBody: loweredBody))
                        }

                        return (methodsOut, opMethodsOut)
                    }
                }
            } catch {
                ctx.program.env.instantiatedUnions.removeValue(forKey: mangled)
                throw error
            }

            let erasedVariants = monoVariants.map { variant in
                LilaUnionVariant(
                    name: variant.name,
                    fields: variant.fields.map { LilaStructField(name: $0.name, type: ctx.program.env.eraseToRuntimeType($0.type)) }
                )
            }
            let monoDecl: LilaStmt = .unionDecl(
                visibility: .private,
                annotations: uDef.annotations,
                name: mangled,
                typeParams: [],
                conformances: [],
                variants: erasedVariants,
                associatedTypes: [],
                methods: loweredMethods + loweredOpMethods,
                operators: []
            )
            ctx.program.env.cachedMonoDecls[mangled] = monoDecl
            ctx.program.emittedMonoDeclsByDepth[uDef.definingScopeDepth, default: []].append(monoDecl)
            return
        }

        if let objDef = ctx.program.env.lookupObject(baseName), !objDef.typeParams.isEmpty {
            try verifyTypeArgsAgainstParams(name: baseName, typeParams: objDef.typeParams, args: args, selfType: type, ctx: ctx)
            if ctx.program.deferFunctionConstants {
                ctx.program.didDeferInstantiation = true
                return
            }
            if ctx.program.env.instantiatedObjects[mangled] != nil { return }
            if ctx.program.activeMonoKeys.contains(mangled) { return }
            guard ctx.program.activeMonoKeys.count < 32 else {
                throw LilaCompileError.genericRecursionLimitExceeded(mangled)
            }
            ctx.program.activeMonoKeys.append(mangled)
            defer { ctx.program.activeMonoKeys.removeLast() }

            var map: [String: LilaType] = [:]
            for (i, tp) in objDef.typeParams.enumerated() { map[tp.name] = args[i] }
            map = withComptimeValueTypes(map, typeParams: objDef.typeParams)

            var subAssoc: [String: LilaType] = [:]
            for (k, v) in objDef.associatedTypes {
                subAssoc[k] = try substituteType(v, map: map, selfType: type, ctx: ctx)
            }
            let subFields = try objDef.fields.map { f in
                LilaObjectField(
                    visibility: f.visibility,
                    isMutable: f.isMutable,
                    name: f.name,
                    type: try substituteType(f.type, map: map, selfType: type, ctx: ctx),
                    defaultValue: try f.defaultValue.map { try substituteExpr($0, map: map, selfType: type, ctx: ctx) }
                )
            }
            let subInit: LilaObjectInit? = try objDef.initializer.map { initDef in
                let oldPrefix = "\(objDef.name).init.where"
                let newPrefix = "\(mangled).init.where"
                let p = try initDef.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx), isTake: $0.isTake, isMutable: $0.isMutable)
                }
                let b = try initDef.body.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                let w = try initDef.whereDecls.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                return LilaObjectInit(
                    annotations: initDef.annotations,
                    visibility: initDef.visibility,
                    params: p,
                    body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix),
                    whereDecls: rewriteWherePrefix(in: w, from: oldPrefix, to: newPrefix)
                )
            }
            let subDeinit: LilaObjectDeinit? = try objDef.deinitDecl.map { deinitDef in
                let oldPrefix = "\(objDef.name).deinit.where"
                let newPrefix = "\(mangled).deinit.where"
                let b = try deinitDef.body.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                let w = try deinitDef.whereDecls.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                return LilaObjectDeinit(
                    annotations: deinitDef.annotations,
                    body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix),
                    whereDecls: rewriteWherePrefix(in: w, from: oldPrefix, to: newPrefix)
                )
            }
            var subMethodMap: [String: LilaObjectMethod] = [:]
            var subMethodList: [LilaObjectMethod] = []
            for m in objDef.rawMethods {
                let oldPrefix = "\(objDef.name).\(m.name).where"
                let newPrefix = "\(mangled).\(m.name).where"
                let p = try m.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx), isTake: $0.isTake, isMutable: $0.isMutable)
                }
                let ret = try substituteType(m.returnType, map: map, selfType: type, ctx: ctx)
                let b = try m.body.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                let w = try m.whereDecls.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                let sm = LilaObjectMethod(
                    annotations: m.annotations,
                    visibility: m.visibility,
                    isMutating: m.isMutating,
                    name: m.name,
                    params: p,
                    returnType: ret,
                    body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix),
                    whereDecls: rewriteWherePrefix(in: w, from: oldPrefix, to: newPrefix)
                )
                subMethodMap[m.name] = sm
                subMethodList.append(sm)
            }
            var subOperatorMap: [OperatorKey: LilaOperatorDecl] = [:]
            var subOperatorList: [LilaOperatorDecl] = []
            for opDecl in objDef.rawOperators {
                let oldPrefix = "\(objDef.name).op_\(opDecl.op.mangledName).where"
                let newPrefix = "\(mangled).op_\(opDecl.op.mangledName).where"
                let p = try opDecl.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx), isTake: $0.isTake)
                }
                let ret = try substituteType(opDecl.returnType, map: map, selfType: type, ctx: ctx)
                let b = try opDecl.body.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                let w = try opDecl.whereDecls.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                let sop = LilaOperatorDecl(
                    annotations: opDecl.annotations,
                    visibility: opDecl.visibility,
                    op: opDecl.op,
                    params: p,
                    returnType: ret,
                    body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix),
                    whereDecls: rewriteWherePrefix(in: w, from: oldPrefix, to: newPrefix)
                )
                subOperatorMap[OperatorKey(op: opDecl.op, arity: p.count)] = sop
                subOperatorList.append(sop)
            }

            // Register signature BEFORE checking bodies so self-recursive references work.
            ctx.program.env.instantiatedObjects[mangled] = CheckedObjectDef(
                annotations: objDef.annotations,
                isLocal: objDef.isLocal,
                isSynchronized: objDef.isSynchronized,
                isIsolated: objDef.isIsolated,
                name: mangled,
                callGraphID: mangled,
                typeParams: [],
                conformances: [],
                associatedTypes: subAssoc,
                fields: subFields,
                initializer: subInit,
                deinitDecl: subDeinit,
                methods: subMethodMap,
                operators: subOperatorMap,
                definingScopeDepth: objDef.definingScopeDepth
            )

            let depth = min(objDef.definingScopeDepth, ctx.program.env.scopes.count - 1)
            let savedScopes = Array(ctx.program.env.scopes.dropFirst(depth + 1))
            ctx.program.env.scopes = Array(ctx.program.env.scopes.prefix(depth + 1))
            var pushedObjWhereCount = 0
            if let ws = ctx.program.env.objectWhereScopes[baseName] {
                ctx.program.env.scopes.append(ws)
                pushedObjWhereCount += 1
            }
            for owner in collectObjectWhereOwners(in: args) where owner != baseName {
                if let ws = ctx.program.env.objectWhereScopes[owner] {
                    ctx.program.env.scopes.append(ws)
                    pushedObjWhereCount += 1
                }
            }
            defer {
                for _ in 0..<pushedObjWhereCount {
                    ctx.program.env.popScope()
                }
                ctx.program.env.scopes.append(contentsOf: savedScopes)
            }

            let objDefault = objDef.annotations.effectiveEffects(default: objDef.isSynchronized ? .none : .outside)
            let objIsPure = objDef.annotations.isPure
            let isComptimeOnlyMono = containsComptimeOnlyType(type)
            let loweredFields: [LilaObjectField]
            let loweredInit: LilaObjectInit?
            let loweredDeinit: LilaObjectDeinit?
            let loweredMethods: [LilaObjectMethod]
            let loweredOpMethods: [LilaObjectMethod]
            do {
                (loweredFields, loweredInit, loweredDeinit, loweredMethods, loweredOpMethods) = try ctx.withMonomorphizedBody {
                    ctx -> ([LilaObjectField], LilaObjectInit?, LilaObjectDeinit?, [LilaObjectMethod], [LilaObjectMethod]) in
                    ctx.bindTypeParams([], clearExisting: true)
                    ctx.callable.associatedTypes = subAssoc
                    ctx.callable.isInComptimeContext = isComptimeOnlyMono
                    ctx.callable.enclosingLocalSelfContext = false
                    ctx.callable.structDeinitFields = []
                    ctx.callable.structDeinitFieldScopeDepth = nil
                    if ctx.program.env.stdlibCanonicalNames.contains(baseName) {
                        ctx.callable.isInsideStdlib = true
                    }
                    if baseName.hasPrefix(LilaStdlibNames.threadsPrefix) {
                        ctx.callable.isInsideStdThreadsModule = true
                    }

                    let isLinkBearingContainer = ctx.program.env.stdlibCanonicalNames.contains(baseName)
                        && args.contains(where: { containsLinkPtr($0, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil })
                    ctx.callable.isInsideIsolatedObject = objDef.isIsolated || isLinkBearingContainer
                    ctx.callable.allowLinkInCurrentTypeDecl = objDef.isIsolated || isLinkBearingContainer
                    var fieldsOut: [LilaObjectField] = []
                    for field in subFields {
                        let allowLocalHere = objDef.isLocal || objDef.typeParams.contains(where: \.allowsLocal)
                        let pos: PointerTypePosition = allowLocalHere
                            ? .localField(owner: type.descriptionName, name: field.name)
                            : .field(owner: type.descriptionName, name: field.name)
                        try validatePointerType(field.type, position: pos, isTake: false, ctx: ctx)
                        if field.visibility == .isolated {
                            try validateIsolatedFieldType(field.type, objectName: type.descriptionName, fieldName: field.name, isIsolatedObject: objDef.isIsolated, ctx: ctx)
                        }
                        if ![LilaStdlibNames.array, LilaStdlibNames.fixedArray].contains(baseName),
                           let syncHit = containsSyncPtr(field.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                            throw DiagnosticBuilder.cannotStoreSyncPtr(
                                kind: "object",
                                typeName: type.descriptionName,
                                memberKind: "field",
                                memberName: field.name,
                                syncHit: syncHit
                            )
                        }
                        try ensureTypeReady(field.type, ctx: &ctx)
                        var loweredDefault: LilaExpr? = nil
                        if let defaultExpr = field.defaultValue {
                            let fieldInitKey = "fieldInit:\(mangled).\(field.name)"
                            ctx.callable.key = fieldInitKey
                            ctx.callable.isInsideSyncContext = objDef.isSynchronized
                            ctx.callable.syncObjectName = nil
                            if objDef.isSynchronized {
                                ctx.program.env.syncCallGraph.registerSyncContextNode(fieldInitKey, displayName: "\(type.descriptionName).\(field.name)")
                            } else {
                                ctx.program.env.syncCallGraph.setDisplayName("\(type.descriptionName).\(field.name)", for: fieldInitKey)
                            }
                            ctx.callable.objectType = nil
                            ctx.callable.selfType = nil
                            ctx.callable.selfMode = objDef.isIsolated ? .initializing : nil
                            ctx.callable.isInsideIsolatedObject = objDef.isIsolated || isLinkBearingContainer
                            ctx.callable.allowLinkInCurrentTypeDecl = objDef.isIsolated || isLinkBearingContainer
                            ctx.callable.currentMethodVisibility = nil
                            ctx.flow.initState = nil
                            ctx.flow.activeLoopInitCheck = nil
                            ctx.callable.isInStructDeinit = false
                            ctx.callable.allowedEffects = .none
                            ctx.callable.isPure = !objDef.isSynchronized
                            let expectedDefaultType = field.type.pointeeType ?? field.type
                            let (checkedDefault, defaultType, defaultIso) = try checkExprFull(defaultExpr, expectedType: expectedDefaultType, ctx: &ctx)
                            if let origin = defaultIso {
                                throw DiagnosticBuilder.isolatedEscape(
                                    origin: origin,
                                    action: "cannot be used as default initializer for field '\(type.descriptionName).\(field.name)'"
                                )
                            }
                            let (finalDefault, _, _) = try checkAndLowerPointerValueTransfer(
                                rawValueExpr: defaultExpr,
                                loweredValue: checkedDefault,
                                inferredType: defaultType,
                                targetType: field.type,
                                isMutableBinding: field.isMutable,
                                contextDesc: "default initializer for field '\(type.descriptionName).\(field.name)'",
                                ctx: &ctx
                            )
                            loweredDefault = finalDefault
                        }
                        fieldsOut.append(LilaObjectField(
                            visibility: field.visibility,
                            isMutable: field.isMutable,
                            name: field.name,
                            type: ctx.program.env.eraseToRuntimeType(field.type),
                            defaultValue: loweredDefault
                        ))
                    }
                    if objDef.isSynchronized {
                        try validateSynchronizedObjectFields(objectName: type.descriptionName, fields: subFields, ctx: ctx)
                    } else if objDef.isIsolated {
                        try validateRestrictedObjectPublicLetFields(
                            objectName: type.descriptionName,
                            isIsolated: true,
                            isSynchronized: false,
                            fields: subFields,
                            ctx: ctx
                        )
                    }

                    var initOut: LilaObjectInit? = nil
                    if let initDef = subInit {
                        let initKey = "init:\(mangled)"
                        ctx.callable.key = initKey
                        ctx.callable.isInsideSyncContext = objDef.isSynchronized
                        ctx.callable.syncObjectName = objDef.isSynchronized ? mangled : nil
                        if objDef.isSynchronized {
                            ctx.program.env.syncCallGraph.registerSyncContextNode(initKey, displayName: "\(type.descriptionName).init")
                        } else {
                            ctx.program.env.syncCallGraph.setDisplayName("\(type.descriptionName).init", for: initKey)
                        }
                        ctx.callable.returnType = .void
                        ctx.callable.objectType = mangled
                        ctx.callable.selfType = type
                        ctx.callable.selfMode = .initializing
                        ctx.callable.isInsideIsolatedObject = objDef.isIsolated || isLinkBearingContainer
                        ctx.callable.allowLinkInCurrentTypeDecl = objDef.isIsolated || isLinkBearingContainer
                        ctx.callable.currentMethodVisibility = nil
                        ctx.flow.resetForCallable()
                        ctx.callable.isInStructDeinit = false
                        ctx.lastExprProvenance = .empty
                        ctx.callable.lifetime = nil
                        ctx.callable.isPure = initDef.annotations.isPure || objIsPure
                        ctx.callable.allowedEffects = ctx.callable.isPure ? .none : initDef.annotations.effectiveEffects(default: objDefault)
                        let defaultInitFields = Set(subFields.filter { $0.defaultValue != nil }.map(\.name))
                        let initStateVal = InitDefiniteState(
                            objectName: type.descriptionName,
                            allFieldNames: subFields.map(\.name),
                            letFieldNames: Set(subFields.filter { !$0.isMutable }.map(\.name)),
                            definitelyInitialized: defaultInitFields,
                            maybeAssignedLetFields: []
                        )
                        let (loweredBody, finalInitState) = try checkCallableBody(
                            body: initDef.body,
                            whereDecls: initDef.whereDecls,
                            displayName: "\(mangled).init",
                            params: initDef.params,
                            returnType: .void,
                            initState: initStateVal,
                            selfMode: .initializing,
                            ensureParamTypesReady: true,
                            registerStrictnessParams: false,
                            enforceReturn: false,
                            ctx: &ctx
                        )
                        if !branchAlwaysExits(initDef.body), let missing = finalInitState?.firstUninitializedField() {
                            throw LilaCompileError.uninitializedField(type: type.descriptionName, field: missing)
                        }
                        let erasedParams = initDef.params.map {
                            LilaParam(name: $0.name, type: ctx.program.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
                        }
                        initOut = LilaObjectInit(
                            annotations: initDef.annotations,
                            visibility: initDef.visibility,
                            params: erasedParams,
                            body: loweredBody
                        )
                    }

                    var deinitOut: LilaObjectDeinit? = nil
                    if let deinitDef = subDeinit {
                        let deinitKey = "deinit:\(mangled)"
                        ctx.callable.key = deinitKey
                        ctx.callable.isInsideSyncContext = false
                        ctx.callable.syncObjectName = nil
                        ctx.program.env.syncCallGraph.setDisplayName("\(type.descriptionName).deinit", for: deinitKey)
                        ctx.callable.returnType = .void
                        ctx.callable.objectType = mangled
                        ctx.callable.selfType = type
                        ctx.callable.selfMode = .deinitializing
                        ctx.callable.isInsideIsolatedObject = objDef.isIsolated || isLinkBearingContainer
                        ctx.callable.allowLinkInCurrentTypeDecl = objDef.isIsolated || isLinkBearingContainer
                        ctx.callable.currentMethodVisibility = nil
                        ctx.flow.resetForCallable()
                        ctx.callable.isInStructDeinit = false
                        ctx.lastExprProvenance = .empty
                        ctx.callable.lifetime = nil
                        ctx.callable.isPure = deinitDef.annotations.isPure || objIsPure
                        ctx.callable.allowedEffects = ctx.callable.isPure ? .none : deinitDef.annotations.effectiveEffects(default: objDefault)
                        let (loweredDeinitBody, _) = try checkCallableBody(
                            body: deinitDef.body,
                            whereDecls: deinitDef.whereDecls,
                            displayName: "\(mangled).deinit",
                            params: [],
                            returnType: .void,
                            selfMode: .deinitializing,
                            registerStrictnessParams: false,
                            enforceReturn: false,
                            ctx: &ctx
                        )
                        deinitOut = LilaObjectDeinit(annotations: deinitDef.annotations, body: loweredDeinitBody)
                    }

                    let skipCopyMethodsForNonCopyable: Set<String> = {
                        guard [LilaStdlibNames.array, LilaStdlibNames.fixedArray, LilaStdlibNames.slice, LilaStdlibNames.mutSlice].contains(baseName),
                              let elemType = args.first else {
                            return []
                        }
                        var skipped: Set<String> = []
                        if isNonCopyable(elemType, ctx: ctx) {
                            skipped.formUnion(["get", "tryGet", "first", "last", "clone", "appendAll", "toArray"])
                        }
                        if containsSyncPtr(elemType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil {
                            skipped.formUnion([
                                "at", "atMut", "tryAt", "tryAtMut", "slice", "sliceClosed", "sliceFrom", "sliceRange", "sliceClosedRange",
                                "mutSlice", "asSlice", "asMutSlice", "splitAt", "splitAtMut", "iter", "iterMut"
                            ])
                        }
                        return skipped
                    }()
                    var methodsOut: [LilaObjectMethod] = []
                    for m in subMethodList {
                        if skipCopyMethodsForNonCopyable.contains(m.name) {
                            let erasedParams = m.params.map {
                                LilaParam(name: $0.name, type: ctx.program.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
                            }
                            methodsOut.append(LilaObjectMethod(
                                annotations: m.annotations,
                                visibility: m.visibility,
                                isMutating: m.isMutating,
                                name: m.name,
                                params: erasedParams,
                                returnType: ctx.program.env.eraseToRuntimeType(m.returnType),
                                body: []
                            ))
                            continue
                        }
                        let methodKey = "method:\(mangled).\(m.name)"
                        ctx.callable.key = methodKey
                        ctx.callable.isInsideSyncContext = objDef.isSynchronized
                        ctx.callable.syncObjectName = objDef.isSynchronized ? mangled : nil
                        if objDef.isSynchronized {
                            try validateSynchronizedMethodNoBorrows(objectName: type.descriptionName, method: m, ctx: ctx)
                            ctx.program.env.syncCallGraph.registerSyncContextNode(methodKey, displayName: "\(type.descriptionName).\(m.name)")
                        } else {
                            ctx.program.env.syncCallGraph.setDisplayName("\(type.descriptionName).\(m.name)", for: methodKey)
                        }
                        ctx.callable.returnType = m.returnType
                        ctx.callable.objectType = mangled
                        ctx.callable.selfType = type
                        ctx.callable.selfMode = m.isMutating ? .mutating : .readOnly
                        ctx.callable.isInsideIsolatedObject = objDef.isIsolated || isLinkBearingContainer
                        ctx.callable.allowLinkInCurrentTypeDecl = objDef.isIsolated || isLinkBearingContainer
                        ctx.callable.currentMethodVisibility = m.visibility
                        ctx.flow.resetForCallable()
                        ctx.callable.isInStructDeinit = false
                        ctx.lastExprProvenance = .empty
                        ctx.callable.lifetime = effectiveLifetimeSources(
                            explicit: m.annotations.lifetime,
                            isMethod: true,
                            isMutatingMethod: m.isMutating,
                            returnType: m.returnType,
                            env: ctx.program.env,
                            activeTypeParams: ctx.callable.activeTypeParams
                        )
                        ctx.callable.isPure = m.annotations.isPure || objIsPure
                        ctx.callable.allowedEffects = ctx.callable.isPure ? .none : m.annotations.effectiveEffects(default: objDefault)
                        try ensureTypeReady(m.returnType, ctx: &ctx)
                        let (loweredBody, _) = try checkCallableBody(
                            body: m.body,
                            whereDecls: m.whereDecls,
                            displayName: "\(mangled).\(m.name)",
                            params: m.params,
                            returnType: m.returnType,
                            selfMode: ctx.callable.selfMode,
                            ensureParamTypesReady: true,
                            registerStrictnessParams: false,
                            definiteReturnDisplayName: "\(type.descriptionName).\(m.name)",
                            ctx: &ctx
                        )
                        let erasedParams = m.params.map {
                            LilaParam(name: $0.name, type: ctx.program.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
                        }
                        methodsOut.append(LilaObjectMethod(
                            annotations: m.annotations,
                            visibility: m.visibility,
                            isMutating: m.isMutating,
                            name: m.name,
                            params: erasedParams,
                            returnType: ctx.program.env.eraseToRuntimeType(m.returnType),
                            body: loweredBody
                        ))
                    }

                    var opMethodsOut: [LilaObjectMethod] = []
                    for opDecl in subOperatorList {
                        let opKey = "op:\(mangled).\(opDecl.op.mangledName)"
                        ctx.callable.key = opKey
                        ctx.callable.isInsideSyncContext = false
                        ctx.callable.syncObjectName = nil
                        ctx.program.env.syncCallGraph.setDisplayName("\(type.descriptionName).operator \(opDecl.op.rawValue)", for: opKey)
                        ctx.callable.returnType = opDecl.returnType
                        ctx.callable.objectType = mangled
                        ctx.callable.selfType = type
                        ctx.callable.selfMode = nil
                        ctx.callable.isInsideIsolatedObject = objDef.isIsolated || isLinkBearingContainer
                        ctx.callable.allowLinkInCurrentTypeDecl = objDef.isIsolated || isLinkBearingContainer
                        ctx.callable.currentMethodVisibility = nil
                        ctx.flow.resetForCallable()
                        ctx.callable.isInStructDeinit = false
                        ctx.lastExprProvenance = .empty
                        ctx.callable.lifetime = nil
                        ctx.callable.isPure = opDecl.annotations.isPure || objIsPure
                        ctx.callable.allowedEffects = ctx.callable.isPure ? .none : opDecl.annotations.effectiveEffects(default: objDefault)
                        try ensureTypeReady(opDecl.returnType, ctx: &ctx)
                        let (loweredBody, _) = try checkCallableBody(
                            body: opDecl.body,
                            whereDecls: opDecl.whereDecls,
                            displayName: "\(mangled).operator \(opDecl.op.rawValue)",
                            params: opDecl.params,
                            returnType: opDecl.returnType,
                            ensureParamTypesReady: true,
                            registerStrictnessParams: false,
                            definiteReturnDisplayName: "\(type.descriptionName).operator \(opDecl.op.rawValue)",
                            ctx: &ctx
                        )
                        opMethodsOut.append(lowerObjectOperatorToMethod(opDecl, selfType: type, env: ctx.program.env, checkedBody: loweredBody))
                    }

                    return (fieldsOut, initOut, deinitOut, methodsOut, opMethodsOut)
                }
            } catch {
                ctx.program.env.instantiatedObjects.removeValue(forKey: mangled)
                throw error
            }

            let monoDecl: LilaStmt = .objectDecl(
                visibility: .private,
                annotations: objDef.annotations,
                isSynchronized: objDef.isSynchronized,
                isIsolated: objDef.isIsolated,
                isLocal: objDef.isLocal,
                name: mangled,
                typeParams: [],
                conformances: [],
                associatedTypes: [],
                fields: loweredFields,
                initializer: loweredInit,
                deinitDecl: loweredDeinit,
                methods: loweredMethods + loweredOpMethods,
                operators: [],
                whereDecls: []
            )
            ctx.program.env.cachedMonoDecls[mangled] = monoDecl
            ctx.program.emittedMonoDeclsByDepth[objDef.definingScopeDepth, default: []].append(monoDecl)
            return
        }

        if let stDef = ctx.program.env.lookupStruct(baseName) {
            throw LilaCompileError.genericArgumentCountMismatch(name: baseName, expected: stDef.typeParams.count, actual: args.count)
        }
        if let uDef = ctx.program.env.lookupUnion(baseName) {
            throw LilaCompileError.genericArgumentCountMismatch(name: baseName, expected: uDef.typeParams.count, actual: args.count)
        }
        if let objDef = ctx.program.env.lookupObject(baseName) {
            throw LilaCompileError.genericArgumentCountMismatch(name: baseName, expected: objDef.typeParams.count, actual: args.count)
        }
        throw LilaCompileError.undefinedType(baseName)
    }

    static func typeParamAllowsVoid(_ tpName: String, in sig: CheckedFunctionSig) -> Bool {
        func allowsVoidInParam(_ type: LilaType) -> Bool {
            switch type {
            case .custom(let n):
                return n != tpName
            case .generic(_, let args):
                return args.allSatisfy { !containsAnyTypeParam($0, [tpName]) }
            case .buffer(let elem):
                return !containsAnyTypeParam(elem, [tpName])
            case .pointer(_, let pointee):
                if case .invocation(let ret, _, _) = pointee {
                    return allowsVoidInReturnOrContainer(ret)
                }
                if case .threadHandle(let ret) = pointee {
                    return allowsVoidInReturnOrContainer(ret)
                }
                return !containsAnyTypeParam(pointee, [tpName])
            case .associated(let base, _):
                return !containsAnyTypeParam(base, [tpName])
            case .function(let params, let ret, _, _):
                return params.allSatisfy { !containsAnyTypeParam($0, [tpName]) } && allowsVoidInReturnOrContainer(ret)
            case .invocation(let ret, _, _), .threadHandle(let ret):
                return allowsVoidInReturnOrContainer(ret)
            default:
                return true
            }
        }
        func allowsVoidInReturnOrContainer(_ type: LilaType) -> Bool {
            switch type {
            case .custom(let n) where n == tpName:
                return true
            case .pointer(_, let pointee):
                if case .invocation(let ret, _, _) = pointee {
                    return allowsVoidInReturnOrContainer(ret)
                }
                if case .threadHandle(let ret) = pointee {
                    return allowsVoidInReturnOrContainer(ret)
                }
                return !containsAnyTypeParam(pointee, [tpName])
            case .invocation(let ret, _, _), .threadHandle(let ret):
                return allowsVoidInReturnOrContainer(ret)
            case .function(let params, let ret, _, _):
                return params.allSatisfy { !containsAnyTypeParam($0, [tpName]) } && allowsVoidInReturnOrContainer(ret)
            default:
                return !containsAnyTypeParam(type, [tpName])
            }
        }
        return sig.params.allSatisfy { allowsVoidInParam($0.type) } && allowsVoidInReturnOrContainer(sig.returnType)
    }

    private static func isNominalTypeDecl(_ name: String, env: LilaTypeEnv) -> Bool {
        env.lookupStruct(name) != nil || env.lookupUnion(name) != nil || env.lookupObject(name) != nil
    }

    static func verifyTypeArgsAgainstParams(
        name: String,
        typeParams: [LilaTypeParam],
        args: [LilaType],
        selfType: LilaType?,
        allowVoidForParams: Set<String> = [],
        ctx: CheckContext
    ) throws {
        guard args.count == typeParams.count else {
            throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: typeParams.count, actual: args.count)
        }
        let effectiveAllowVoid = (name == "Result") ? allowVoidForParams.union(["T"]) : allowVoidForParams
        var map: [String: LilaType] = [:]
        for (i, tp) in typeParams.enumerated() {
            if tp.kind == .type,
               !effectiveAllowVoid.contains(tp.name),
               (args[i] == .void || ctx.program.env.eraseToRuntimeType(args[i]) == .void) {
                throw LilaCompileError.typeMismatch(expected: "non-Void type", actual: "Void")
            }
            map[tp.name] = args[i]
        }
        for (i, tp) in typeParams.enumerated() {
            try verifyGenericArg(tp, arg: args[i], map: map, ctx: ctx)
            if tp.kind == .type {
                if !tp.allowsLocal && containsLocalType(args[i], ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        "local type '\(args[i].descriptionName)' cannot be passed to escapable-only type parameter '\(tp.name)' of '\(name)'"
                    )
                }
                let builtInSyncContainers: Set<String> = ["Optional", "Result", LilaStdlibNames.array, LilaStdlibNames.fixedArray]
                if tp.allowsLocal && !builtInSyncContainers.contains(name) && isNominalTypeDecl(name, env: ctx.program.env),
                   let syncHit = containsSyncPtr(args[i], env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    throw LilaCompileError.pointerError(
                        "user-defined generic '\(name)' cannot instantiate '<local? \(tp.name)>' with '\(syncHit)'"
                    )
                }
            }
            if tp.kind == .type, let constraint = tp.constraint {
                let subConstraint = substituteTypespecExprRaw(constraint, map: map, selfType: selfType)
                if !typeSatisfies(args[i], subConstraint, ctx: ctx) {
                    throw LilaCompileError.constraintNotSatisfied(
                        type: args[i].descriptionName,
                        constraint: subConstraint.descriptionName,
                        param: tp.name
                    )
                }
            }
        }
    }

    /// Declared type of the compile-time parameter `name` if it is active in `ctx`.
    static func comptimeParamType(_ name: String, ctx: CheckContext) -> LilaType? {
        if let entry = ctx.callable.activeTypeParams[name],
           case .named(let n, let targs)? = entry,
           n == LilaTypeParam.comptimeMarker {
            return targs.first
        }
        return nil
    }

    static func integerConstant(_ v: Int64, fitsIn type: LilaType) -> Bool {
        switch type {
        case .int8: return v >= Int64(Int8.min) && v <= Int64(Int8.max)
        case .int16: return v >= Int64(Int16.min) && v <= Int64(Int16.max)
        case .int32: return v >= Int64(Int32.min) && v <= Int64(Int32.max)
        case .int64: return true
        case .uint8: return v >= 0 && v <= Int64(UInt8.max)
        case .uint16: return v >= 0 && v <= Int64(UInt16.max)
        case .uint32: return v >= 0 && v <= Int64(UInt32.max)
        case .uint64: return v >= 0
        default: return false
        }
    }

    /// Checks that one generic argument matches the category (and declared type) of its parameter.
    static func verifyGenericArg(
        _ tp: LilaTypeParam,
        arg: LilaType,
        map: [String: LilaType],
        ctx: CheckContext
    ) throws {
        func isAbstractComptime(_ t: LilaType) -> LilaType? {
            if case .custom(let n) = t { return comptimeParamType(n, ctx: ctx) }
            return nil
        }
        switch tp.kind {
        case .type:
            if case .constant = arg {
                throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: "a type", actual: arg.descriptionName)
            }
            if isAbstractComptime(arg) != nil {
                throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: "a type", actual: arg.descriptionName)
            }

        case .comptimeValue(let declared):
            let expectation = "a compile-time \(declared.descriptionName) value"
            switch arg {
            case .constant(.int(let v)):
                guard integerConstant(v, fitsIn: declared) else {
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: expectation, actual: arg.descriptionName)
                }
            case .constant(.bool):
                guard declared == .bool else {
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: expectation, actual: arg.descriptionName)
                }
            case .constant(.string):
                guard declared == .string else {
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: expectation, actual: arg.descriptionName)
                }
            default:
                guard let t = isAbstractComptime(arg), t == declared else {
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: expectation, actual: arg.descriptionName)
                }
            }

        case .comptimeFunction(let declared):
            let expected = substituteTypeRaw(declared, map: map, selfType: nil)
            let expectation = "a function of type \(expected.descriptionName)"
            switch arg {
            case .constant(.function(let fname)):
                guard let sig = ctx.program.env.lookupFunctionByCanonical(fname) else {
                    if ctx.program.deferFunctionConstants { return }
                    throw LilaCompileError.undefinedFunction(fname)
                }
                guard sig.typeParams.isEmpty else {
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: "a non-generic function", actual: "generic function '\(fname)'")
                }
                guard !sig.isComptime else {
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: "a runtime function", actual: "compile-time function '\(fname)'")
                }
                let actual = LilaType.function(
                    params: sig.params.map(\.type),
                    returnType: sig.returnType,
                    effects: effectiveEffects(for: sig),
                    isPure: sig.annotations.isPure
                )
                guard isTypeAssignable(actual, to: expected) else {
                    throw LilaCompileError.invalidComptimeArgument(
                        param: tp.name,
                        expected: expectation,
                        actual: "'\(fname)' of type \(actual.descriptionName)"
                    )
                }
            default:
                guard let t = isAbstractComptime(arg), isTypeAssignable(t, to: expected) else {
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: expectation, actual: arg.descriptionName)
                }
            }
        }
    }

    /// Registers the functions named by compile-time function arguments so monomorphization can
    /// find them after scopes are truncated. Returns `false` when a function is not yet declared
    /// and resolution is being deferred.
    @discardableResult
    static func registerComptimeFunctions(in types: [LilaType], ctx: inout CheckContext) throws -> Bool {
        for t in types {
            switch t {
            case .constant(.function(let n)):
                if ctx.program.env.comptimeFunctions[n] == nil {
                    if let sig = ctx.program.env.lookupFunctionByCanonical(n) {
                        ctx.program.env.comptimeFunctions[n] = sig
                    } else if ctx.program.deferFunctionConstants {
                        ctx.program.didDeferInstantiation = true
                        return false
                    } else {
                        throw LilaCompileError.undefinedFunction(n)
                    }
                }
            case .generic(_, let args):
                if try !registerComptimeFunctions(in: args, ctx: &ctx) { return false }
            case .function(let params, let ret, _, _):
                if try !registerComptimeFunctions(in: params + [ret], ctx: &ctx) { return false }
            default:
                break
            }
        }
        return true
    }

    /// Adds `#type:<name>` entries (declared types of integer compile-time parameters) so that
    /// substituted references to the parameter keep their declared type.
    static func withComptimeValueTypes(_ map: [String: LilaType], typeParams: [LilaTypeParam]) -> [String: LilaType] {
        var result = map
        for tp in typeParams {
            if case .comptimeValue(let t) = tp.kind { result["#type:" + tp.name] = t }
        }
        return result
    }

    /// Declares compile-time parameters as immutable variables for abstract body checking.
    static func bindComptimeParams(_ params: [LilaTypeParam], scopeIdx: Int, ctx: inout CheckContext) {
        for tp in params {
            if let t = tp.comptimeType {
                ctx.program.env.scopes[scopeIdx].variables[tp.name] = CheckedVarBinding(type: t, isMutable: false)
            }
        }
    }

    /// Returns the declared type of a visible struct/object field, if any.
    static func functionFieldType(
        of type: LilaType,
        member: String,
        target: LilaExpr,
        ctx: inout CheckContext
    ) throws -> LilaType? {
        if isAbstractType(type, ctx: ctx) {
            return capabilities(for: type, ctx: ctx).fields[member]?.type
        }
        if let structDef = try lookupCheckedStruct(for: type, ctx: &ctx) {
            return structDef.fields.first(where: { $0.name == member })?.type
        }
        if let objDef = try lookupCheckedObject(for: type, ctx: &ctx),
           let field = objDef.fields.first(where: { $0.name == member }) {
            let isLiteralSelf: Bool
            if case .selfRef = target { isLiteralSelf = true } else { isLiteralSelf = false }
            if field.visibility == .isolated {
                if !isLiteralSelf || ctx.callable.objectType != objDef.name {
                    throw isolatedFieldAccessError(target: target, objName: objDef.name, fieldName: member, ctx: ctx)
                }
            } else if field.visibility == .private && ctx.callable.objectType != objDef.name {
                throw LilaCompileError.inaccessibleMember(type: type.descriptionName, member: member)
            }
            return field.type
        }
        return nil
    }

    static func lookupCheckedStruct(for type: LilaType, ctx: inout CheckContext) throws -> CheckedStructDef? {
        switch type {
        case .custom(let name):
            return ctx.program.env.lookupStruct(name)
        case .generic(let baseName, let args):
            guard let stDef = ctx.program.env.lookupStruct(baseName), !stDef.typeParams.isEmpty else {
                return nil
            }
            if args.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
                try ensureTypeReady(type, ctx: &ctx)
                return ctx.program.env.instantiatedStructs[mangleType(type)]
            }
            var map: [String: LilaType] = [:]
            for (i, tp) in stDef.typeParams.enumerated() where i < args.count {
                map[tp.name] = args[i]
            }
            let subFields = try stDef.fields.map {
                LilaStructField(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx))
            }
            return CheckedStructDef(
                isLocal: stDef.isLocal,
                name: stDef.name,
                typeParams: stDef.typeParams,
                conformances: stDef.conformances,
                fields: subFields,
                deinitBody: stDef.deinitBody,
                definingScopeDepth: stDef.definingScopeDepth
            )
        default:
            return nil
        }
    }

    static func lookupCheckedObject(for type: LilaType, ctx: inout CheckContext) throws -> CheckedObjectDef? {
        switch type {
        case .custom(let name):
            return ctx.program.env.lookupObject(name)
        case .generic(let baseName, let args):
            guard let objDef = ctx.program.env.lookupObject(baseName), !objDef.typeParams.isEmpty else {
                return nil
            }
            if args.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
                try ensureTypeReady(type, ctx: &ctx)
                return ctx.program.env.instantiatedObjects[mangleType(type)]
            }
            var map: [String: LilaType] = [:]
            for (i, tp) in objDef.typeParams.enumerated() where i < args.count {
                map[tp.name] = args[i]
            }
            let subFields = try objDef.fields.map {
                LilaObjectField(
                    visibility: $0.visibility,
                    isMutable: $0.isMutable,
                    name: $0.name,
                    type: try substituteType($0.type, map: map, selfType: type, ctx: ctx),
                    defaultValue: $0.defaultValue
                )
            }
            var subMethods: [String: LilaObjectMethod] = [:]
            for (mName, m) in objDef.methods {
                let p = try m.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
                }
                let r = try substituteType(m.returnType, map: map, selfType: type, ctx: ctx)
                subMethods[mName] = LilaObjectMethod(
                    annotations: m.annotations,
                    visibility: m.visibility,
                    isMutating: m.isMutating,
                    name: m.name,
                    params: p,
                    returnType: r,
                    body: m.body,
                    whereDecls: m.whereDecls
                )
            }
            var subOps: [OperatorKey: LilaOperatorDecl] = [:]
            for (k, opDecl) in objDef.operators {
                let p = try opDecl.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx), isTake: $0.isTake, isComptime: $0.isComptime)
                }
                let r = try substituteType(opDecl.returnType, map: map, selfType: type, ctx: ctx)
                subOps[k] = LilaOperatorDecl(annotations: opDecl.annotations, visibility: opDecl.visibility, op: opDecl.op, params: p, returnType: r, body: opDecl.body, whereDecls: opDecl.whereDecls)
            }
            return CheckedObjectDef(
                annotations: objDef.annotations,
                isLocal: objDef.isLocal,
                isSynchronized: objDef.isSynchronized,
                isIsolated: objDef.isIsolated,
                name: objDef.name,
                callGraphID: objDef.callGraphID,
                typeParams: objDef.typeParams,
                conformances: objDef.conformances,
                associatedTypes: objDef.associatedTypes,
                fields: subFields,
                initializer: objDef.initializer,
                deinitDecl: objDef.deinitDecl,
                methods: subMethods,
                operators: subOps,
                definingScopeDepth: objDef.definingScopeDepth
            )
        default:
            return nil
        }
    }

    static func lookupCheckedUnionInfo(
        for type: LilaType,
        ctx: inout CheckContext
    ) throws -> (def: CheckedUnionDef, baseName: String, runtimeName: String)? {
        switch type {
        case .custom(let name):
            guard let uDef = ctx.program.env.lookupUnion(name) else { return nil }
            return (uDef, uDef.name, uDef.name)
        case .generic(let baseName, let args):
            guard let uDef = ctx.program.env.lookupUnion(baseName), !uDef.typeParams.isEmpty else {
                return nil
            }
            let mangled = mangleType(type)
            if args.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
                try ensureTypeReady(type, ctx: &ctx)
                guard let mono = ctx.program.env.instantiatedUnions[mangled] else { return nil }
                return (mono, baseName, mangled)
            }
            var map: [String: LilaType] = [:]
            for (i, tp) in uDef.typeParams.enumerated() where i < args.count {
                map[tp.name] = args[i]
            }
            let subVariants = try uDef.variants.map { variant in
                if baseName == "Result", variant.name == "Ok", args.count >= 1,
                   args[0] == .void || ctx.program.env.eraseToRuntimeType(args[0]) == .void {
                    return LilaUnionVariant(name: "Ok", fields: [])
                }
                return LilaUnionVariant(
                    name: variant.name,
                    fields: try variant.fields.map {
                        LilaStructField(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx))
                    }
                )
            }
            var subAssoc: [String: LilaType] = [:]
            for (k, v) in uDef.associatedTypes {
                subAssoc[k] = try substituteType(v, map: map, selfType: type, ctx: ctx)
            }
            let isResultVoidT = uDef.isBuiltIn && baseName == "Result" && args.count >= 1
                && (args[0] == .void || ctx.program.env.eraseToRuntimeType(args[0]) == .void)
            let tArgAbstract = args.count >= 1 ? args[0] : .void
            let eArgAbstract = args.count >= 2 ? args[1] : .void
            let tRestrictedAbs = isNonCopyable(tArgAbstract, ctx: ctx) || containsLocalType(tArgAbstract, ctx: ctx)
            let eRestrictedAbs = isNonCopyable(eArgAbstract, ctx: ctx) || containsLocalType(eArgAbstract, ctx: ctx)
            var subMethodMap: [String: LilaObjectMethod] = [:]
            for (mName, m) in uDef.methods {
                if uDef.isBuiltIn && baseName == "Optional" {
                    if (mName == "isSome" || mName == "isNone") {
                        if isNonCopyable(tArgAbstract, ctx: ctx) { continue }
                    } else if tRestrictedAbs {
                        continue
                    }
                } else if uDef.isBuiltIn && baseName == "Result" {
                    switch mName {
                    case "isOk", "isErr":
                        if args.contains(where: { isNonCopyable($0, ctx: ctx) }) { continue }
                    case "unwrapOr", "expect", "ok":
                        if isResultVoidT || tRestrictedAbs { continue }
                    case "unwrapOrElse":
                        if isResultVoidT || tRestrictedAbs || eRestrictedAbs { continue }
                    case "err":
                        if eRestrictedAbs { continue }
                    default:
                        if tRestrictedAbs || eRestrictedAbs { continue }
                    }
                }
                let p = try m.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx), isTake: $0.isTake)
                }
                let ret = try substituteType(m.returnType, map: map, selfType: type, ctx: ctx)
                subMethodMap[mName] = LilaObjectMethod(
                    annotations: m.annotations,
                    visibility: m.visibility,
                    isMutating: false,
                    name: m.name,
                    params: p,
                    returnType: ret,
                    body: m.body,
                    whereDecls: m.whereDecls
                )
            }
            var subOpMap: [OperatorKey: LilaOperatorDecl] = [:]
            for (key, opDecl) in uDef.operators {
                let p = try opDecl.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx), isTake: $0.isTake)
                }
                let ret = try substituteType(opDecl.returnType, map: map, selfType: type, ctx: ctx)
                subOpMap[key] = LilaOperatorDecl(
                    annotations: opDecl.annotations,
                    visibility: opDecl.visibility,
                    op: opDecl.op,
                    params: p,
                    returnType: ret,
                    body: opDecl.body,
                    whereDecls: opDecl.whereDecls
                )
            }
            let abstractUnion = CheckedUnionDef(
                annotations: uDef.annotations,
                name: uDef.name,
                callGraphID: uDef.callGraphID,
                typeParams: uDef.typeParams,
                conformances: uDef.conformances,
                associatedTypes: subAssoc,
                variants: subVariants,
                methods: subMethodMap,
                operators: subOpMap,
                definingScopeDepth: uDef.definingScopeDepth,
                isBuiltIn: uDef.isBuiltIn
            )
            return (abstractUnion, baseName, mangled)
        default:
            return nil
        }
    }

    struct ArgInvocationMeta {
        var origin: InvocationOrigin?
        var isAbstract: Bool
        var containsLocal: Bool
        var provenance: TwoComponentProvenance = .empty
    }

    static func unwrapTakesForDeferredEval(_ expr: LilaExpr) -> (expr: LilaExpr, movedVarName: String?) {
        switch expr {
        case .take(.variable(let varName)):
            return (.variable(varName), varName)
        case .convertPointer(let kind, let inner):
            let (unwrapped, moved) = unwrapTakesForDeferredEval(inner)
            return (.convertPointer(kind: kind, expr: unwrapped), moved)
        default:
            return (expr, nil)
        }
    }

    static func pointerAccessString(_ kind: LilaPointerKind?) -> String {
        guard let kind else { return "value" }
        switch kind {
        case .single: return "single"
        case .multiple(isMutable: false): return "multiple"
        case .multiple(isMutable: true): return "isolated"
        case .sync: return "sync"
        case .local: return "local"
        }
    }

    static func checkInvocationExpr(
        _ inner: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let fnName: String
        let rawExplicitTypeArgs: [LilaType]?
        let rawArgs: [LilaCallArg]
        switch inner {
        case .call(let name, let args):
            fnName = name
            rawExplicitTypeArgs = nil
            rawArgs = args
        case .genericCall(let name, let typeArgs, let args):
            fnName = name
            rawExplicitTypeArgs = typeArgs
            rawArgs = args
        case .callValue(let callee, _):
            if case .closureExpr = callee {
                throw LilaCompileError.invalidInvocation("closures cannot be used with 'invocation' or 'LiThreads.launch' in v1")
            }
            throw LilaCompileError.invalidInvocation("expected a direct call of a named function after 'invocation'")
        case .closureExpr:
            throw LilaCompileError.invalidInvocation("closures cannot be used with 'invocation' or 'LiThreads.launch' in v1")
        default:
            throw LilaCompileError.invalidInvocation("expected a direct call of a named function after 'invocation'")
        }

        if ctx.pendingStatementWhereDecls[fnName] != nil {
            throw LilaCompileError.invalidInvocation("closures cannot be used with 'invocation' or 'LiThreads.launch' in v1")
        }
        if let binding = ctx.program.env.lookupVariable(fnName) {
            let base = binding.type.pointeeType ?? binding.type
            if case .function = base {
                throw LilaCompileError.invalidInvocation("closures cannot be used with 'invocation' or 'LiThreads.launch' in v1")
            }
            throw LilaCompileError.invalidInvocation("'\(fnName)' is a variable, not a named function")
        }
        let gfaMatch = ctx.program.env.lookupGenericFunctionAlias(fnName)
        let sigMatch = ctx.program.env.lookupFunctionOrAlias(fnName)
        guard gfaMatch != nil || sigMatch != nil else {
            throw LilaCompileError.invalidInvocation("'\(fnName)' is not a named function")
        }
        let sig = gfaMatch?.targetFunction ?? sigMatch!
        guard !sig.isComptime else {
            throw LilaCompileError.invalidInvocation("compile-time function '\(fnName)' cannot be used in an invocation")
        }
        guard !sig.params.contains(where: \.isComptime) else {
            throw LilaCompileError.invalidInvocation("function '\(fnName)' with 'comptime' invocation parameter cannot be used in an invocation")
        }

        let resolvedExplicitTypeArgs: [LilaType]? = try rawExplicitTypeArgs?.map {
            try resolveCallGenericArg($0, ctx: &ctx)
        }

        let targetCanonical: String
        let resolvedParams: [LilaParam]
        let resolvedRet: LilaType
        let loweredArgs: [LilaCallArg]
        var argIsLocalTainted = false
        var invProvenance: [ProvenanceRoot] = []
        var invCursorLocks: [ProvenanceRoot] = []

        let expectedInvReturn: LilaType? = {
            if let exp = expectedType {
                let pointee = exp.pointeeType ?? exp
                if case .invocation(let ret, _, _) = pointee {
                    return ret
                }
            }
            return nil
        }()

        if let gfa = gfaMatch {
            let (callExpr, retType, subParams, invMeta) = try checkGenericFunctionAliasCall(
                gfa: gfa,
                callName: fnName,
                explicitTypeArgs: resolvedExplicitTypeArgs,
                args: rawArgs,
                expectedType: expectedInvReturn,
                checkEffectsAtCallSite: false,
                rejectAllIsolation: true,
                ctx: &ctx
            )
            for (i, meta) in invMeta.enumerated() {
                if meta.containsLocal { argIsLocalTainted = true }
                invProvenance.append(contentsOf: meta.provenance.inherited)
                invCursorLocks.append(contentsOf: meta.provenance.cursorLocks)
                if i < subParams.count && i < rawArgs.count,
                   let pk = subParams[i].type.pointerKind, pk.isLocal,
                   let argPath = resolveAccessPath(for: rawArgs[i].expr, ctx: ctx) {
                    invProvenance.append(ProvenanceRoot(path: argPath, mode: pk.isMutable ? .exclusive : .read))
                }
            }
            switch callExpr {
            case .call(let monoName, let args):
                targetCanonical = monoName
                loweredArgs = args
            case .genericCall(let name, _, let args):
                targetCanonical = name
                loweredArgs = args
            default:
                targetCanonical = sig.canonicalName
                loweredArgs = []
            }
            resolvedParams = subParams
            resolvedRet = retType
        } else if sig.typeParams.isEmpty {
            if let typeArgs = resolvedExplicitTypeArgs {
                throw LilaCompileError.genericArgumentCountMismatch(name: fnName, expected: 0, actual: typeArgs.count)
            }
            guard rawArgs.count == sig.params.count else {
                throw LilaCompileError.argumentCountMismatch(expected: sig.params.count, actual: rawArgs.count)
            }
            for (i, param) in sig.params.enumerated() {
                if let label = rawArgs[i].label, label != param.name {
                    throw LilaCompileError.typeMismatch(expected: param.name, actual: label)
                }
            }
            var preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?] = []
            var preCheckedProvenances: [TwoComponentProvenance] = []
            preChecked.reserveCapacity(rawArgs.count)
            preCheckedProvenances.reserveCapacity(rawArgs.count)
            for (i, arg) in rawArgs.enumerated() {
                if arg.marker == .take {
                    try PureReadConditionValidator.forbidTake(ctx: ctx)
                }
                let p = sig.params[i]
                if arg.marker == .mut || p.type.pointerKind == .local(isMutable: true) || (p.isMutable && isLocalCompositeType(p.type, env: ctx.program.env)) {
                    try PureReadConditionValidator.forbidMutArgument(paramName: p.name, ctx: ctx)
                }
                let expectedArgT = p.type.pointeeType ?? p.type
                ctx.lastExprProvenance = .empty
                let (cExpr, cType, cIso): (LilaExpr, LilaType, IsolationOrigin?)
                if arg.marker == .take && sig.params[i].isTake && isOptionalSinglePtr(sig.params[i].type) != nil {
                    let (optExpr, optType) = try checkOptionalTake(targetExpr: arg.expr, expectedType: sig.params[i].type, ctx: &ctx)
                    (cExpr, cType, cIso) = (optExpr, optType, nil)
                } else {
                    (cExpr, cType, cIso) = try checkExprFull(arg.expr, expectedType: expectedArgT, ctx: &ctx)
                }
                let cProv = ctx.lastExprProvenance
                let paramAcceptsLocal = sig.params[i].type.pointerKind?.isLocal == true
                    || containsLocalType(sig.params[i].type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
                if !paramAcceptsLocal && containsLocalType(cType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    throw LilaCompileError.pointerError("local type '\(cType.descriptionName)' cannot be captured in an invocation"
                    )
                }
                if let origin = cIso {
                    throw LilaCompileError.isolationError(
                        "isolated data '\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to an invocation"
                    )
                }
                if ctx.lastExprContainsLocalAccess || paramAcceptsLocal || containsLocalType(cType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    argIsLocalTainted = true
                }
                preChecked.append((cExpr, cType, cIso))
                preCheckedProvenances.append(cProv)
            }
            let (checkedArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
                rawArgs,
                params: sig.params,
                preChecked: preChecked,
                preCheckedProvenances: preCheckedProvenances,
                ctx: &ctx
            )
            loweredArgs = checkedArgs
            for (i, param) in sig.params.enumerated() {
                invProvenance.append(contentsOf: argProvenances[i].inherited)
                invCursorLocks.append(contentsOf: argProvenances[i].cursorLocks)
                if let pk = param.type.pointerKind, pk.isLocal,
                   let argPath = resolveAccessPath(for: rawArgs[i].expr, ctx: ctx) {
                    invProvenance.append(ProvenanceRoot(path: argPath, mode: pk.isMutable ? .exclusive : .read))
                } else if param.isMutable && containsLocalType(param.type, ctx: ctx),
                          let argPath = resolveAccessPath(for: rawArgs[i].expr, ctx: ctx) {
                    invProvenance.append(ProvenanceRoot(path: argPath, mode: .exclusive))
                }
            }
            targetCanonical = sig.canonicalName
            resolvedParams = sig.params
            resolvedRet = sig.returnType
        } else {
            let (callExpr, retType, subParams, invMeta) = try checkGenericFunctionCallInternal(
                sig: sig,
                explicitTypeArgs: resolvedExplicitTypeArgs,
                args: rawArgs,
                expectedType: expectedInvReturn,
                checkEffectsAtCallSite: false,
                rejectAllIsolation: true,
                ctx: &ctx
            )
            for (i, meta) in invMeta.enumerated() {
                if meta.containsLocal { argIsLocalTainted = true }
                invProvenance.append(contentsOf: meta.provenance.inherited)
                invCursorLocks.append(contentsOf: meta.provenance.cursorLocks)
                if i < subParams.count && i < rawArgs.count,
                   let pk = subParams[i].type.pointerKind, pk.isLocal,
                   let argPath = resolveAccessPath(for: rawArgs[i].expr, ctx: ctx) {
                    invProvenance.append(ProvenanceRoot(path: argPath, mode: pk.isMutable ? .exclusive : .read))
                }
            }
            switch callExpr {
            case .call(let monoName, let args):
                targetCanonical = monoName
                loweredArgs = args
            case .genericCall(let name, _, let args):
                targetCanonical = name
                loweredArgs = args
            default:
                targetCanonical = sig.canonicalName
                loweredArgs = []
            }
            resolvedParams = subParams
            resolvedRet = retType
        }

        for param in resolvedParams {
            if let linkHit = containsLinkPtr(param.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                throw LilaCompileError.isolationError(
                    "'link' pointer '\(linkHit)' cannot be captured in an invocation"
                )
            }
            if param.type.pointerKind?.isLocal != true
                && containsUnwrappedIsolatedObject(param.type, env: ctx.program.env) {
                throw LilaCompileError.isolationError(
                    "isolated object '\(param.type.descriptionName)' cannot be captured in an invocation"
                )
            }
        }
        if containsUnwrappedIsolatedObject(resolvedRet, env: ctx.program.env) {
            throw LilaCompileError.isolationError(
                "isolated object '\(resolvedRet.descriptionName)' cannot be returned from an invocation"
            )
        }
        if containsLocalType(resolvedRet, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            throw LilaCompileError.pointerError("local type '\(resolvedRet.descriptionName)' cannot be returned from an invocation"
            )
        }

        let containsLocal = argIsLocalTainted || resolvedParams.contains {
            $0.type.pointerKind?.isLocal == true || containsLocalType($0.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        }
        let argDescs = resolvedParams.map { p in
            InvocationArgDescriptor(
                name: p.name,
                type: p.type,
                access: pointerAccessString(p.type.pointerKind),
                isMutable: p.type.pointerKind?.isMutable ?? false,
                isTransferred: p.isTake
            )
        }
        let fnEff = effectiveEffects(for: sig)
        let fnPure = sig.annotations.isPure
        let desc = InvocationDescriptor(
            targetCanonicalName: targetCanonical,
            targetDisplayName: fnName,
            args: argDescs,
            returnType: resolvedRet,
            annotations: sig.annotations,
            effectiveEffects: fnEff,
            isPure: fnPure,
            containsLocalAccess: containsLocal
        )

        var evalArgs: [LilaExpr] = []
        var movedVars: [LilaMovedArgInfo] = []
        for (i, arg) in loweredArgs.enumerated() {
            let (unwrapped, movedName) = unwrapTakesForDeferredEval(arg.expr)
            evalArgs.append(unwrapped)
            if let movedName {
                movedVars.append(LilaMovedArgInfo(index: i, varName: movedName))
            }
        }

        ctx.lastExprInvocationOrigin = .unique(desc)
        ctx.lastExprContainsLocalAccess = containsLocal
        ctx.lastExprIsAbstractComptimeInvocation = false
        ctx.lastExprProvenance = TwoComponentProvenance(
            inherited: mergeProvenanceRoots(invProvenance),
            cursorLocks: mergeProvenanceRoots(invCursorLocks)
        )

        let resultType = LilaType.pointer(
            .single(isMutable: false),
            .invocation(returnType: resolvedRet, effects: fnEff, isPure: fnPure)
        )
        return (.createInvocation(functionName: targetCanonical, args: evalArgs, movedVars: movedVars), resultType, nil)
    }

}
