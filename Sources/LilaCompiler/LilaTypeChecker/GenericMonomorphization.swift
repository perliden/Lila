// GenericMonomorphization.swift
//
// Generic type and function monomorphization (`ensureTypeReady`), comptime
// parameter binding, checked type lookups, and invocation checking for LilaTypeChecker.

import Foundation

extension LilaTypeChecker {
    // MARK: Generic Monomorphization

    static func ensureTypeReady(_ type: LilaType, ctx: inout CheckContext) throws {
        if case .generic = type {
            let quickMangled = mangleType(type)
            if ctx.env.instantiatedStructs[quickMangled] != nil ||
               ctx.env.instantiatedUnions[quickMangled] != nil ||
               ctx.env.instantiatedObjects[quickMangled] != nil {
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
            if case .multiple = kind {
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
            if let st = ctx.env.lookupStruct(baseName) {
                try verifyTypeArgsAgainstParams(name: baseName, typeParams: st.typeParams, args: args, selfType: type, ctx: ctx)
            } else if let u = ctx.env.lookupUnion(baseName) {
                try verifyTypeArgsAgainstParams(name: baseName, typeParams: u.typeParams, args: args, selfType: type, ctx: ctx)
            } else if let obj = ctx.env.lookupObject(baseName) {
                try verifyTypeArgsAgainstParams(name: baseName, typeParams: obj.typeParams, args: args, selfType: type, ctx: ctx)
            } else {
                throw LilaCompileError.undefinedType(baseName)
            }
            return
        }

        let mangled = mangleType(type)

        if let stDef = ctx.env.lookupStruct(baseName), !stDef.typeParams.isEmpty {
            try verifyTypeArgsAgainstParams(name: baseName, typeParams: stDef.typeParams, args: args, selfType: type, ctx: ctx)
            if ctx.deferFunctionConstants && stDef.deinitBody != nil {
                ctx.didDeferInstantiation = true
                return
            }
            if ctx.env.instantiatedStructs[mangled] != nil { return }
            if ctx.activeMonoKeys.contains(mangled) { return }
            guard ctx.activeMonoKeys.count < 32 else {
                throw LilaCompileError.genericRecursionLimitExceeded(mangled)
            }
            ctx.activeMonoKeys.append(mangled)
            defer { ctx.activeMonoKeys.removeLast() }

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
                definingScopeDepth: stDef.definingScopeDepth
            )
            ctx.env.instantiatedStructs[mangled] = monoDef
            let loweredDeinit: [LilaStmt]?
            do {
                for f in monoFields {
                    let pos: PointerTypePosition = stDef.isLocal
                        ? .localField(owner: type.descriptionName, name: f.name)
                        : .field(owner: type.descriptionName, name: f.name)
                    try validatePointerType(f.type, position: pos, isTake: false, ctx: ctx)
                    if let syncHit = containsSyncPtr(f.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                        throw LilaCompileError.pointerError(
                            "user-defined struct '\(type.descriptionName)' cannot store '\(syncHit)' in field '\(f.name)'"
                        )
                    }
                    try ensureTypeReady(f.type, ctx: &ctx)
                }
                if let rawDeinit = subDeinit {
                    let depth = min(stDef.definingScopeDepth, ctx.env.scopes.count - 1)
                    let savedScopes = Array(ctx.env.scopes.dropFirst(depth + 1))
                    ctx.env.scopes = Array(ctx.env.scopes.prefix(depth + 1))
                    defer { ctx.env.scopes.append(contentsOf: savedScopes) }
                    let isComptimeOnlyMono = containsComptimeOnlyType(type)
                    let hasConfinedArgs = args.contains { containsIsolatedPtr($0, ctx: ctx) != nil }
                    loweredDeinit = try ctx.withMonomorphizedBody { ctx -> [LilaStmt] in
                        let deinitKey = "deinit:\(mangled)"
                        ctx.isCheckingConfinedGenericContainer = hasConfinedArgs
                        ctx.currentCallableKey = deinitKey
                        ctx.currentSyncObjectName = nil
                        ctx.isInsideSyncContext = false
                        ctx.env.syncCallGraph.setDisplayName("\(type.descriptionName).deinit", for: deinitKey)
                        ctx.activeTypeParams = [:]
                        ctx.currentAssociatedTypes = [:]
                        ctx.currentReturnType = .void
                        ctx.currentObjectType = nil
                        ctx.currentSelfType = type
                        ctx.selfMode = .deinitializing
                        ctx.enclosingLocalSelfContext = false
                        ctx.initState = nil
                        ctx.activeLoopInitCheck = nil
                        ctx.isInStructDeinit = true
                        ctx.loopDepth = 0
                        ctx.currentAllowedEffects = .all
                        ctx.currentIsPure = false
                        ctx.isInComptimeContext = isComptimeOnlyMono
                        ctx.env.pushScope()
                        defer { ctx.popScope() }
                        let fieldScopeIdx = ctx.env.scopes.count - 1
                        ctx.structDeinitFieldScopeDepth = fieldScopeIdx
                        ctx.structDeinitFields = Set(monoFields.map(\.name))
                        for field in monoFields {
                            let origin: IsolationOrigin? = isCopyableAndPointerFree(field.type, ctx: ctx)
                                ? nil
                                : IsolationOrigin(objectName: type.descriptionName, fieldName: field.name, pathDescription: field.name)
                            ctx.env.scopes[fieldScopeIdx].variables[field.name] = CheckedVarBinding(
                                type: field.type,
                                isMutable: true,
                                isolationOrigin: origin
                            )
                            if let origin = origin {
                                ctx.isolatedVariables[VarKey(scopeDepth: fieldScopeIdx, name: field.name)] = origin
                            }
                        }
                        ctx.env.pushScope()
                        defer { ctx.popScope() }
                        let bodyScopeIdx = ctx.env.scopes.count - 1
                        ctx.currentCallableScopeDepth = bodyScopeIdx
                        return try checkStatementList(rawDeinit, ctx: &ctx)
                    }
                } else {
                    loweredDeinit = nil
                }
            } catch {
                ctx.env.instantiatedStructs.removeValue(forKey: mangled)
                throw error
            }
            let erasedFields = monoFields.map { LilaStructField(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type)) }
            let monoDecl: LilaStmt = .structDecl(visibility: .private, isLocal: stDef.isLocal, name: mangled, typeParams: [], conformances: [], fields: erasedFields, deinitBody: loweredDeinit)
            ctx.env.cachedMonoDecls[mangled] = monoDecl
            ctx.emittedMonoDeclsByDepth[stDef.definingScopeDepth, default: []].append(monoDecl)
            return
        }

        if let uDef = ctx.env.lookupUnion(baseName), !uDef.typeParams.isEmpty {
            try verifyTypeArgsAgainstParams(name: baseName, typeParams: uDef.typeParams, args: args, selfType: type, ctx: ctx)
            let hasMembers = !uDef.rawMethods.isEmpty || !uDef.rawOperators.isEmpty
            if ctx.deferFunctionConstants && hasMembers {
                ctx.didDeferInstantiation = true
                return
            }
            if ctx.env.instantiatedUnions[mangled] != nil { return }
            if ctx.activeMonoKeys.contains(mangled) { return }
            guard ctx.activeMonoKeys.count < 32 else {
                throw LilaCompileError.genericRecursionLimitExceeded(mangled)
            }
            ctx.activeMonoKeys.append(mangled)
            defer { ctx.activeMonoKeys.removeLast() }

            var map: [String: LilaType] = [:]
            for (i, tp) in uDef.typeParams.enumerated() { map[tp.name] = args[i] }
            map = withComptimeValueTypes(map, typeParams: uDef.typeParams)

            let monoVariants = try uDef.variants.map { variant in
                if baseName == "Result", variant.name == "Ok", args.count >= 1,
                   args[0] == .void || ctx.env.eraseToRuntimeType(args[0]) == .void {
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

            let skipAllBuiltInMethods = uDef.isBuiltIn && args.contains(where: { isNonCopyable($0, ctx: ctx) || containsComptimeOnlyType($0) })
            let isResultVoidT = uDef.isBuiltIn && baseName == "Result" && args.count >= 1 && (args[0] == .void || ctx.env.eraseToRuntimeType(args[0]) == .void)
            let allowedResultVoidMethods: Set<String> = ["isOk", "isErr", "err"]

            var subMethodMap: [String: LilaObjectMethod] = [:]
            var subMethodList: [LilaObjectMethod] = []
            if !skipAllBuiltInMethods {
                for m in uDef.rawMethods {
                    if isResultVoidT && !allowedResultVoidMethods.contains(m.name) {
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
                isBuiltIn: uDef.isBuiltIn
            )
            // Register BEFORE recursing into variant fields/methods so recursive generic unions terminate cleanly.
            ctx.env.instantiatedUnions[mangled] = monoDef

            let loweredMethods: [LilaObjectMethod]
            let loweredOpMethods: [LilaObjectMethod]
            do {
                for v in monoVariants {
                    for f in v.fields {
                        if !uDef.isBuiltIn,
                           let syncHit = containsSyncPtr(f.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                            throw LilaCompileError.pointerError(
                                "user-defined union '\(type.descriptionName)' cannot store '\(syncHit)' in variant '\(v.name).\(f.name)'"
                            )
                        }
                        try ensureTypeReady(f.type, ctx: &ctx)
                    }
                }
                if subMethodList.isEmpty && subOperatorList.isEmpty {
                    loweredMethods = []
                    loweredOpMethods = []
                } else {
                    let depth = min(uDef.definingScopeDepth, ctx.env.scopes.count - 1)
                    let savedScopes = Array(ctx.env.scopes.dropFirst(depth + 1))
                    ctx.env.scopes = Array(ctx.env.scopes.prefix(depth + 1))
                    defer { ctx.env.scopes.append(contentsOf: savedScopes) }

                    let uDefault = uDef.annotations.effectiveEffects(default: .none)
                    let uIsPure = uDef.annotations.isPure
                    let isComptimeOnlyMono = containsComptimeOnlyType(type)
                    let hasConfinedArgs = args.contains { containsIsolatedPtr($0, ctx: ctx) != nil }

                    (loweredMethods, loweredOpMethods) = try ctx.withMonomorphizedBody {
                        ctx -> ([LilaObjectMethod], [LilaObjectMethod]) in
                        ctx.isCheckingConfinedGenericContainer = hasConfinedArgs
                        ctx.activeTypeParams = [:]
                        ctx.currentAssociatedTypes = subAssoc
                        ctx.isInComptimeContext = isComptimeOnlyMono
                        ctx.enclosingLocalSelfContext = false
                        ctx.structDeinitFields = []
                        ctx.structDeinitFieldScopeDepth = nil
                        if uDef.isBuiltIn || ctx.env.stdlibCanonicalNames.contains(baseName) {
                            ctx.isInsideStdlib = true
                        }
                        if baseName.hasPrefix(LilaStdlibNames.threadsPrefix) {
                            ctx.isInsideStdThreadsModule = true
                        }
                        ctx.currentStrictness = ctx.declStrictness[baseName] ?? .easy

                        var methodsOut: [LilaObjectMethod] = []
                        for m in subMethodList {
                            let methodKey = "method:\(mangled).\(m.name)"
                            ctx.currentCallableKey = methodKey
                            ctx.isInsideSyncContext = false
                            ctx.currentSyncObjectName = nil
                            ctx.env.syncCallGraph.setDisplayName("\(type.descriptionName).\(m.name)", for: methodKey)
                            ctx.currentReturnType = m.returnType
                            ctx.currentObjectType = mangled
                            ctx.currentSelfType = type
                            ctx.selfMode = .readOnly
                            ctx.initState = nil
                            ctx.activeLoopInitCheck = nil
                            ctx.isInStructDeinit = false
                            ctx.loopDepth = 0
                            ctx.movedVariables = []
                            ctx.activeLoopMovedCheck = nil
                            ctx.activeBorrowLocks = []
                            ctx.lastExprProvenance = []
                            ctx.currentCallableLifetime = effectiveLifetimeSources(
                                explicit: m.annotations.lifetime,
                                isMethod: true,
                                isMutatingMethod: false,
                                returnType: m.returnType,
                                env: ctx.env,
                                activeTypeParams: ctx.activeTypeParams
                            )
                            ctx.currentIsPure = m.annotations.isPure || uIsPure
                            ctx.currentAllowedEffects = ctx.currentIsPure ? .none : m.annotations.effectiveEffects(default: uDefault)
                            try ensureTypeReady(m.returnType, ctx: &ctx)
                            let loweredBody: [LilaStmt]
                            if !m.whereDecls.isEmpty {
                                for param in m.params { try ensureTypeReady(param.type, ctx: &ctx) }
                                (loweredBody, _) = try checkCallableBodyWithWhere(
                                    whereDecls: m.whereDecls,
                                    body: m.body,
                                    enclosingDisplayName: "\(mangled).\(m.name)",
                                    enclosingParams: m.params,
                                    enclosingReturnType: m.returnType,
                                    enclosingAllowedEffects: ctx.currentAllowedEffects,
                                    enclosingIsPure: ctx.currentIsPure,
                                    enclosingSelfMode: ctx.selfMode,
                                    ctx: &ctx
                                )
                            } else {
                                ctx.env.pushScope()
                                defer { ctx.popScope() }
                                let mScopeIdx = ctx.env.scopes.count - 1
                                ctx.currentCallableScopeDepth = mScopeIdx
                                ctx.currentParamNames = Set(m.params.map(\.name))
                                ctx.currentParamScopeDepth = mScopeIdx
                                for param in m.params {
                                    try ensureTypeReady(param.type, ctx: &ctx)
                                    let isLocal = param.type.pointerKind?.isLocal ?? false
                                    ctx.env.scopes[mScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                                }
                                loweredBody = try checkStatementList(m.body, ctx: &ctx)
                            }
                            try enforceDefiniteReturn(body: loweredBody, returnType: m.returnType, callableName: "\(type.descriptionName).\(m.name)")
                            let erasedParams = m.params.map {
                                LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
                            }
                            methodsOut.append(LilaObjectMethod(
                                annotations: m.annotations,
                                visibility: m.visibility,
                                isMutating: false,
                                name: m.name,
                                params: erasedParams,
                                returnType: ctx.env.eraseToRuntimeType(m.returnType),
                                body: loweredBody
                            ))
                        }

                        var opMethodsOut: [LilaObjectMethod] = []
                        for opDecl in subOperatorList {
                            let opKey = "op:\(mangled).\(opDecl.op.mangledName)"
                            ctx.currentCallableKey = opKey
                            ctx.isInsideSyncContext = false
                            ctx.currentSyncObjectName = nil
                            ctx.env.syncCallGraph.setDisplayName("\(type.descriptionName).operator \(opDecl.op.rawValue)", for: opKey)
                            ctx.currentReturnType = opDecl.returnType
                            ctx.currentObjectType = mangled
                            ctx.currentSelfType = type
                            ctx.selfMode = nil
                            ctx.initState = nil
                            ctx.activeLoopInitCheck = nil
                            ctx.isInStructDeinit = false
                            ctx.loopDepth = 0
                            ctx.movedVariables = []
                            ctx.activeLoopMovedCheck = nil
                            ctx.activeBorrowLocks = []
                            ctx.lastExprProvenance = []
                            ctx.currentCallableLifetime = nil
                            ctx.currentIsPure = opDecl.annotations.isPure || uIsPure
                            ctx.currentAllowedEffects = ctx.currentIsPure ? .none : opDecl.annotations.effectiveEffects(default: uDefault)
                            try ensureTypeReady(opDecl.returnType, ctx: &ctx)
                            let loweredBody: [LilaStmt]
                            if !opDecl.whereDecls.isEmpty {
                                for param in opDecl.params { try ensureTypeReady(param.type, ctx: &ctx) }
                                (loweredBody, _) = try checkCallableBodyWithWhere(
                                    whereDecls: opDecl.whereDecls,
                                    body: opDecl.body,
                                    enclosingDisplayName: "\(mangled).operator \(opDecl.op.rawValue)",
                                    enclosingParams: opDecl.params,
                                    enclosingReturnType: opDecl.returnType,
                                    enclosingAllowedEffects: ctx.currentAllowedEffects,
                                    enclosingIsPure: ctx.currentIsPure,
                                    ctx: &ctx
                                )
                            } else {
                                ctx.env.pushScope()
                                defer { ctx.popScope() }
                                let oScopeIdx = ctx.env.scopes.count - 1
                                ctx.currentCallableScopeDepth = oScopeIdx
                                ctx.currentParamNames = Set(opDecl.params.map(\.name))
                                ctx.currentParamScopeDepth = oScopeIdx
                                for param in opDecl.params {
                                    try ensureTypeReady(param.type, ctx: &ctx)
                                    let isLocal = param.type.pointerKind?.isLocal ?? false
                                    ctx.env.scopes[oScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                                }
                                loweredBody = try checkStatementList(opDecl.body, ctx: &ctx)
                            }
                            try enforceDefiniteReturn(body: loweredBody, returnType: opDecl.returnType, callableName: "\(type.descriptionName).operator \(opDecl.op.rawValue)")
                            opMethodsOut.append(lowerObjectOperatorToMethod(opDecl, selfType: type, env: ctx.env, checkedBody: loweredBody))
                        }

                        return (methodsOut, opMethodsOut)
                    }
                }
            } catch {
                ctx.env.instantiatedUnions.removeValue(forKey: mangled)
                throw error
            }

            let erasedVariants = monoVariants.map { variant in
                LilaUnionVariant(
                    name: variant.name,
                    fields: variant.fields.map { LilaStructField(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type)) }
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
            ctx.env.cachedMonoDecls[mangled] = monoDecl
            ctx.emittedMonoDeclsByDepth[uDef.definingScopeDepth, default: []].append(monoDecl)
            return
        }

        if let objDef = ctx.env.lookupObject(baseName), !objDef.typeParams.isEmpty {
            try verifyTypeArgsAgainstParams(name: baseName, typeParams: objDef.typeParams, args: args, selfType: type, ctx: ctx)
            if ctx.deferFunctionConstants {
                ctx.didDeferInstantiation = true
                return
            }
            if ctx.env.instantiatedObjects[mangled] != nil { return }
            if ctx.activeMonoKeys.contains(mangled) { return }
            guard ctx.activeMonoKeys.count < 32 else {
                throw LilaCompileError.genericRecursionLimitExceeded(mangled)
            }
            ctx.activeMonoKeys.append(mangled)
            defer { ctx.activeMonoKeys.removeLast() }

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
            ctx.env.instantiatedObjects[mangled] = CheckedObjectDef(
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

            let depth = min(objDef.definingScopeDepth, ctx.env.scopes.count - 1)
            let savedScopes = Array(ctx.env.scopes.dropFirst(depth + 1))
            ctx.env.scopes = Array(ctx.env.scopes.prefix(depth + 1))
            var pushedObjWhereMono = false
            if let ws = ctx.env.objectWhereScopes[baseName] {
                ctx.env.scopes.append(ws)
                pushedObjWhereMono = true
            }
            defer {
                if pushedObjWhereMono {
                    ctx.env.popScope()
                }
                ctx.env.scopes.append(contentsOf: savedScopes)
            }

            let objDefault = objDef.annotations.effectiveEffects(default: .none)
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
                    ctx.activeTypeParams = [:]
                    ctx.currentAssociatedTypes = subAssoc
                    ctx.isCheckingConfinedGenericContainer = !objDef.isIsolated && args.contains { containsIsolatedPtr($0, ctx: ctx) != nil }
                    ctx.isInComptimeContext = isComptimeOnlyMono
                    ctx.enclosingLocalSelfContext = false
                    ctx.structDeinitFields = []
                    ctx.structDeinitFieldScopeDepth = nil
                    if ctx.env.stdlibCanonicalNames.contains(baseName) {
                        ctx.isInsideStdlib = true
                    }
                    if baseName.hasPrefix(LilaStdlibNames.threadsPrefix) {
                        ctx.isInsideStdThreadsModule = true
                    }

                    var fieldsOut: [LilaObjectField] = []
                    for field in subFields {
                        let pos: PointerTypePosition = objDef.isLocal
                            ? .localField(owner: type.descriptionName, name: field.name)
                            : .field(owner: type.descriptionName, name: field.name)
                        try validatePointerType(field.type, position: pos, isTake: false, ctx: ctx)
                        if objDef.isIsolated {
                            if field.visibility != .isolated {
                                throw LilaCompileError.isolationError(
                                    "isolated object '\(type.descriptionName)' cannot declare '\(field.visibility == .public ? "public" : "private")' field '\(field.name)'; all fields of an 'isolated object' are isolated to the object"
                                )
                            }
                            ctx.currentIsolatedObjectName = mangled
                            ctx.isInIsolatedMutableContext = true
                        } else if !ctx.isCheckingConfinedGenericContainer {
                            try forbidIsolatedPtrEverywhere(field.type, contextDesc: "field '\(type.descriptionName).\(field.name)'", ctx: ctx)
                        }
                        if field.visibility == .isolated && !objDef.isIsolated {
                            try validateIsolatedFieldType(field.type, objectName: type.descriptionName, fieldName: field.name, ctx: ctx)
                        }
                        if ![LilaStdlibNames.array, LilaStdlibNames.fixedArray].contains(baseName),
                           let syncHit = containsSyncPtr(field.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                            throw LilaCompileError.pointerError(
                                "user-defined object '\(type.descriptionName)' cannot store '\(syncHit)' in field '\(field.name)'"
                            )
                        }
                        try ensureTypeReady(field.type, ctx: &ctx)
                        var loweredDefault: LilaExpr? = nil
                        if let defaultExpr = field.defaultValue {
                            let fieldInitKey = "fieldInit:\(mangled).\(field.name)"
                            ctx.currentCallableKey = fieldInitKey
                            ctx.isInsideSyncContext = objDef.isSynchronized
                            ctx.currentSyncObjectName = nil
                            if objDef.isSynchronized {
                                ctx.env.syncCallGraph.registerSyncContextNode(fieldInitKey, displayName: "\(type.descriptionName).\(field.name)")
                            } else {
                                ctx.env.syncCallGraph.setDisplayName("\(type.descriptionName).\(field.name)", for: fieldInitKey)
                            }
                            ctx.currentObjectType = objDef.isIsolated ? mangled : nil
                            ctx.currentSelfType = objDef.isIsolated ? type : nil
                            ctx.selfMode = nil
                            ctx.initState = nil
                            ctx.activeLoopInitCheck = nil
                            ctx.isInStructDeinit = false
                            ctx.currentAllowedEffects = .none
                            ctx.currentIsPure = !objDef.isSynchronized
                            let expectedDefaultType = field.type.pointeeType ?? field.type
                            let (checkedDefault, defaultType, defaultIso) = try checkExprFull(defaultExpr, expectedType: expectedDefaultType, ctx: &ctx)
                            if let origin = defaultIso {
                                throw LilaCompileError.isolationError(
                                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be used as default initializer for field '\(type.descriptionName).\(field.name)'"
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
                        ctx.currentIsolatedObjectName = nil
                        ctx.isInIsolatedMutableContext = false
                        fieldsOut.append(LilaObjectField(
                            visibility: field.visibility,
                            isMutable: field.isMutable,
                            name: field.name,
                            type: ctx.env.eraseToRuntimeType(field.type),
                            defaultValue: loweredDefault
                        ))
                    }
                    if objDef.isSynchronized {
                        try validateSynchronizedObjectFields(objectName: type.descriptionName, fields: subFields, ctx: ctx)
                    }

                    var initOut: LilaObjectInit? = nil
                    if let initDef = subInit {
                        let initKey = "init:\(mangled)"
                        ctx.currentCallableKey = initKey
                        ctx.isInsideSyncContext = objDef.isSynchronized
                        ctx.currentSyncObjectName = objDef.isSynchronized ? mangled : nil
                        ctx.currentIsolatedObjectName = objDef.isIsolated ? mangled : nil
                        ctx.isInIsolatedMutableContext = objDef.isIsolated
                        defer {
                            ctx.currentIsolatedObjectName = nil
                            ctx.isInIsolatedMutableContext = false
                        }
                        if objDef.isSynchronized {
                            ctx.env.syncCallGraph.registerSyncContextNode(initKey, displayName: "\(type.descriptionName).init")
                        } else {
                            ctx.env.syncCallGraph.setDisplayName("\(type.descriptionName).init", for: initKey)
                        }
                        if objDef.isIsolated {
                            for p in initDef.params {
                                try forbidIsolatedPtrEverywhere(p.type, contextDesc: "initializer parameter '\(type.descriptionName).init(\(p.name))'", ctx: ctx)
                            }
                        }
                        ctx.currentReturnType = .void
                        ctx.currentObjectType = mangled
                        ctx.currentSelfType = type
                        ctx.selfMode = .initializing
                        ctx.isInStructDeinit = false
                        ctx.loopDepth = 0
                        ctx.movedVariables = []
                        ctx.activeLoopMovedCheck = nil
                        ctx.activeBorrowLocks = []
                        ctx.lastExprProvenance = []
                        ctx.currentCallableLifetime = nil
                        ctx.currentIsPure = initDef.annotations.isPure || objIsPure
                        ctx.currentAllowedEffects = ctx.currentIsPure ? .none : initDef.annotations.effectiveEffects(default: objDefault)
                        let defaultInitFields = Set(subFields.filter { $0.defaultValue != nil }.map(\.name))
                        let initStateVal = InitDefiniteState(
                            objectName: type.descriptionName,
                            allFieldNames: subFields.map(\.name),
                            letFieldNames: Set(subFields.filter { !$0.isMutable }.map(\.name)),
                            definitelyInitialized: defaultInitFields,
                            maybeAssignedLetFields: []
                        )
                        let loweredBody: [LilaStmt]
                        let finalInitState: InitDefiniteState?
                        if !initDef.whereDecls.isEmpty {
                            for param in initDef.params { try ensureTypeReady(param.type, ctx: &ctx) }
                            (loweredBody, finalInitState) = try checkCallableBodyWithWhere(
                                whereDecls: initDef.whereDecls,
                                body: initDef.body,
                                enclosingDisplayName: "\(mangled).init",
                                enclosingParams: initDef.params,
                                enclosingReturnType: .void,
                                enclosingAllowedEffects: ctx.currentAllowedEffects,
                                enclosingIsPure: ctx.currentIsPure,
                                enclosingInitState: initStateVal,
                                enclosingSelfMode: .initializing,
                                ctx: &ctx
                            )
                            ctx.initState = nil
                            ctx.activeLoopInitCheck = nil
                        } else {
                            ctx.initState = initStateVal
                            ctx.activeLoopInitCheck = nil
                            ctx.env.pushScope()
                            defer {
                                ctx.popScope()
                                ctx.initState = nil
                                ctx.activeLoopInitCheck = nil
                            }
                            let initScopeIdx = ctx.env.scopes.count - 1
                            ctx.currentCallableScopeDepth = initScopeIdx
                            ctx.currentParamNames = Set(initDef.params.map(\.name))
                            ctx.currentParamScopeDepth = initScopeIdx
                            for param in initDef.params {
                                try ensureTypeReady(param.type, ctx: &ctx)
                                let isLocal = param.type.pointerKind?.isLocal ?? false
                                ctx.env.scopes[initScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                            }
                            loweredBody = try checkStatementList(initDef.body, ctx: &ctx)
                            finalInitState = ctx.initState
                        }
                        if !branchAlwaysExits(initDef.body), let missing = finalInitState?.firstUninitializedField() {
                            throw LilaCompileError.uninitializedField(type: type.descriptionName, field: missing)
                        }
                        let erasedParams = initDef.params.map {
                            LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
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
                        ctx.currentCallableKey = deinitKey
                        ctx.isInsideSyncContext = false
                        ctx.currentSyncObjectName = nil
                        ctx.currentIsolatedObjectName = objDef.isIsolated ? mangled : nil
                        ctx.isInIsolatedMutableContext = objDef.isIsolated
                        defer {
                            ctx.currentIsolatedObjectName = nil
                            ctx.isInIsolatedMutableContext = false
                        }
                        ctx.env.syncCallGraph.setDisplayName("\(type.descriptionName).deinit", for: deinitKey)
                        ctx.currentReturnType = .void
                        ctx.currentObjectType = mangled
                        ctx.currentSelfType = type
                        ctx.selfMode = .deinitializing
                        ctx.initState = nil
                        ctx.activeLoopInitCheck = nil
                        ctx.isInStructDeinit = false
                        ctx.loopDepth = 0
                        ctx.movedVariables = []
                        ctx.activeLoopMovedCheck = nil
                        ctx.activeBorrowLocks = []
                        ctx.lastExprProvenance = []
                        ctx.currentCallableLifetime = nil
                        ctx.currentIsPure = deinitDef.annotations.isPure || objIsPure
                        ctx.currentAllowedEffects = ctx.currentIsPure ? .none : deinitDef.annotations.effectiveEffects(default: objDefault)
                        let loweredDeinitBody: [LilaStmt]
                        if !deinitDef.whereDecls.isEmpty {
                            (loweredDeinitBody, _) = try checkCallableBodyWithWhere(
                                whereDecls: deinitDef.whereDecls,
                                body: deinitDef.body,
                                enclosingDisplayName: "\(mangled).deinit",
                                enclosingParams: [],
                                enclosingReturnType: .void,
                                enclosingAllowedEffects: ctx.currentAllowedEffects,
                                enclosingIsPure: ctx.currentIsPure,
                                enclosingSelfMode: .deinitializing,
                                ctx: &ctx
                            )
                        } else {
                            ctx.env.pushScope()
                            defer { ctx.popScope() }
                            let dScopeIdx = ctx.env.scopes.count - 1
                            ctx.currentCallableScopeDepth = dScopeIdx
                            ctx.currentParamNames = []
                            ctx.currentParamScopeDepth = dScopeIdx
                            loweredDeinitBody = try checkStatementList(deinitDef.body, ctx: &ctx)
                        }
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
                        if containsSyncPtr(elemType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) != nil {
                            skipped.formUnion([
                                "at", "atMut", "slice", "sliceClosed", "sliceFrom", "sliceRange", "sliceClosedRange",
                                "mutSlice", "asSlice", "asMutSlice", "splitAt", "splitAtMut"
                            ])
                        }
                        return skipped
                    }()
                    var methodsOut: [LilaObjectMethod] = []
                    for m in subMethodList {
                        if skipCopyMethodsForNonCopyable.contains(m.name) {
                            let erasedParams = m.params.map {
                                LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
                            }
                            methodsOut.append(LilaObjectMethod(
                                annotations: m.annotations,
                                visibility: m.visibility,
                                isMutating: m.isMutating,
                                name: m.name,
                                params: erasedParams,
                                returnType: ctx.env.eraseToRuntimeType(m.returnType),
                                body: []
                            ))
                            continue
                        }
                        let methodKey = "method:\(mangled).\(m.name)"
                        ctx.currentCallableKey = methodKey
                        ctx.isInsideSyncContext = objDef.isSynchronized
                        ctx.currentSyncObjectName = objDef.isSynchronized ? mangled : nil
                        ctx.currentIsolatedObjectName = objDef.isIsolated ? mangled : nil
                        ctx.isInIsolatedMutableContext = objDef.isIsolated && m.isMutating
                        defer {
                            ctx.currentIsolatedObjectName = nil
                            ctx.isInIsolatedMutableContext = false
                        }
                        if objDef.isIsolated && m.visibility == .public {
                            for p in m.params {
                                try forbidIsolatedPtrEverywhere(p.type, contextDesc: "public method parameter '\(type.descriptionName).\(m.name)(\(p.name))'", ctx: ctx)
                            }
                            if m.returnType != .void {
                                try forbidIsolatedPtrEverywhere(m.returnType, contextDesc: "public method return type of '\(type.descriptionName).\(m.name)'", ctx: ctx)
                            }
                        }
                        if objDef.isSynchronized {
                            ctx.env.syncCallGraph.registerSyncContextNode(methodKey, displayName: "\(type.descriptionName).\(m.name)")
                        } else {
                            ctx.env.syncCallGraph.setDisplayName("\(type.descriptionName).\(m.name)", for: methodKey)
                        }
                        ctx.currentReturnType = m.returnType
                        ctx.currentObjectType = mangled
                        ctx.currentSelfType = type
                        ctx.selfMode = m.isMutating ? .mutating : .readOnly
                        ctx.initState = nil
                        ctx.activeLoopInitCheck = nil
                        ctx.isInStructDeinit = false
                        ctx.loopDepth = 0
                        ctx.movedVariables = []
                        ctx.activeLoopMovedCheck = nil
                        ctx.activeBorrowLocks = []
                        ctx.lastExprProvenance = []
                        ctx.currentCallableLifetime = effectiveLifetimeSources(
                            explicit: m.annotations.lifetime,
                            isMethod: true,
                            isMutatingMethod: m.isMutating,
                            returnType: m.returnType,
                            env: ctx.env,
                            activeTypeParams: ctx.activeTypeParams
                        )
                        ctx.currentIsPure = m.annotations.isPure || objIsPure
                        ctx.currentAllowedEffects = ctx.currentIsPure ? .none : m.annotations.effectiveEffects(default: objDefault)
                        try ensureTypeReady(m.returnType, ctx: &ctx)
                        let loweredBody: [LilaStmt]
                        if !m.whereDecls.isEmpty {
                            for param in m.params { try ensureTypeReady(param.type, ctx: &ctx) }
                            (loweredBody, _) = try checkCallableBodyWithWhere(
                                whereDecls: m.whereDecls,
                                body: m.body,
                                enclosingDisplayName: "\(mangled).\(m.name)",
                                enclosingParams: m.params,
                                enclosingReturnType: m.returnType,
                                enclosingAllowedEffects: ctx.currentAllowedEffects,
                                enclosingIsPure: ctx.currentIsPure,
                                enclosingSelfMode: ctx.selfMode,
                                ctx: &ctx
                            )
                        } else {
                            ctx.env.pushScope()
                            defer { ctx.popScope() }
                            let mScopeIdx = ctx.env.scopes.count - 1
                            ctx.currentCallableScopeDepth = mScopeIdx
                            ctx.currentParamNames = Set(m.params.map(\.name))
                            ctx.currentParamScopeDepth = mScopeIdx
                            for param in m.params {
                                try ensureTypeReady(param.type, ctx: &ctx)
                                let isLocal = param.type.pointerKind?.isLocal ?? false
                                ctx.env.scopes[mScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                            }
                            loweredBody = try checkStatementList(m.body, ctx: &ctx)
                        }
                        try enforceDefiniteReturn(body: loweredBody, returnType: m.returnType, callableName: "\(type.descriptionName).\(m.name)")
                        let erasedParams = m.params.map {
                            LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
                        }
                        methodsOut.append(LilaObjectMethod(
                            annotations: m.annotations,
                            visibility: m.visibility,
                            isMutating: m.isMutating,
                            name: m.name,
                            params: erasedParams,
                            returnType: ctx.env.eraseToRuntimeType(m.returnType),
                            body: loweredBody
                        ))
                    }

                    var opMethodsOut: [LilaObjectMethod] = []
                    for opDecl in subOperatorList {
                        let opKey = "op:\(mangled).\(opDecl.op.mangledName)"
                        ctx.currentCallableKey = opKey
                        ctx.isInsideSyncContext = false
                        ctx.currentSyncObjectName = nil
                        ctx.currentIsolatedObjectName = nil
                        ctx.isInIsolatedMutableContext = false
                        if objDef.isIsolated {
                            for p in opDecl.params {
                                try forbidIsolatedPtrEverywhere(p.type, contextDesc: "operator '\(type.descriptionName).\(opDecl.op.rawValue)' parameter '\(p.name)'", ctx: ctx)
                            }
                            if opDecl.returnType != .void {
                                try forbidIsolatedPtrEverywhere(opDecl.returnType, contextDesc: "operator '\(type.descriptionName).\(opDecl.op.rawValue)' return type", ctx: ctx)
                            }
                        }
                        ctx.env.syncCallGraph.setDisplayName("\(type.descriptionName).operator \(opDecl.op.rawValue)", for: opKey)
                        ctx.currentReturnType = opDecl.returnType
                        ctx.currentObjectType = mangled
                        ctx.currentSelfType = type
                        ctx.selfMode = nil
                        ctx.initState = nil
                        ctx.activeLoopInitCheck = nil
                        ctx.isInStructDeinit = false
                        ctx.loopDepth = 0
                        ctx.movedVariables = []
                        ctx.activeLoopMovedCheck = nil
                        ctx.activeBorrowLocks = []
                        ctx.lastExprProvenance = []
                        ctx.currentCallableLifetime = nil
                        ctx.currentIsPure = opDecl.annotations.isPure || objIsPure
                        ctx.currentAllowedEffects = ctx.currentIsPure ? .none : opDecl.annotations.effectiveEffects(default: objDefault)
                        try ensureTypeReady(opDecl.returnType, ctx: &ctx)
                        let loweredBody: [LilaStmt]
                        if !opDecl.whereDecls.isEmpty {
                            for param in opDecl.params { try ensureTypeReady(param.type, ctx: &ctx) }
                            (loweredBody, _) = try checkCallableBodyWithWhere(
                                whereDecls: opDecl.whereDecls,
                                body: opDecl.body,
                                enclosingDisplayName: "\(mangled).operator \(opDecl.op.rawValue)",
                                enclosingParams: opDecl.params,
                                enclosingReturnType: opDecl.returnType,
                                enclosingAllowedEffects: ctx.currentAllowedEffects,
                                enclosingIsPure: ctx.currentIsPure,
                                ctx: &ctx
                            )
                        } else {
                            ctx.env.pushScope()
                            defer { ctx.popScope() }
                            let oScopeIdx = ctx.env.scopes.count - 1
                            ctx.currentCallableScopeDepth = oScopeIdx
                            ctx.currentParamNames = Set(opDecl.params.map(\.name))
                            ctx.currentParamScopeDepth = oScopeIdx
                            for param in opDecl.params {
                                try ensureTypeReady(param.type, ctx: &ctx)
                                let isLocal = param.type.pointerKind?.isLocal ?? false
                                ctx.env.scopes[oScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                            }
                            loweredBody = try checkStatementList(opDecl.body, ctx: &ctx)
                        }
                        try enforceDefiniteReturn(body: loweredBody, returnType: opDecl.returnType, callableName: "\(type.descriptionName).operator \(opDecl.op.rawValue)")
                        opMethodsOut.append(lowerObjectOperatorToMethod(opDecl, selfType: type, env: ctx.env, checkedBody: loweredBody))
                    }

                    return (fieldsOut, initOut, deinitOut, methodsOut, opMethodsOut)
                }
            } catch {
                ctx.env.instantiatedObjects.removeValue(forKey: mangled)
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
            ctx.env.cachedMonoDecls[mangled] = monoDecl
            ctx.emittedMonoDeclsByDepth[objDef.definingScopeDepth, default: []].append(monoDecl)
            return
        }

        if let stDef = ctx.env.lookupStruct(baseName) {
            throw LilaCompileError.genericArgumentCountMismatch(name: baseName, expected: stDef.typeParams.count, actual: args.count)
        }
        if let uDef = ctx.env.lookupUnion(baseName) {
            throw LilaCompileError.genericArgumentCountMismatch(name: baseName, expected: uDef.typeParams.count, actual: args.count)
        }
        if let objDef = ctx.env.lookupObject(baseName) {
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
               (args[i] == .void || ctx.env.eraseToRuntimeType(args[i]) == .void) {
                throw LilaCompileError.typeMismatch(expected: "non-Void type", actual: "Void")
            }
            map[tp.name] = args[i]
        }
        for (i, tp) in typeParams.enumerated() {
            try verifyGenericArg(tp, arg: args[i], map: map, ctx: ctx)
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
        if let entry = ctx.activeTypeParams[name],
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
                guard let sig = ctx.env.lookupFunctionByCanonical(fname) else {
                    if ctx.deferFunctionConstants { return }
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
                if ctx.env.comptimeFunctions[n] == nil {
                    if let sig = ctx.env.lookupFunctionByCanonical(n) {
                        ctx.env.comptimeFunctions[n] = sig
                    } else if ctx.deferFunctionConstants {
                        ctx.didDeferInstantiation = true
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
                ctx.env.scopes[scopeIdx].variables[tp.name] = CheckedVarBinding(type: t, isMutable: false)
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
                if !isLiteralSelf || ctx.currentObjectType != objDef.name {
                    throw isolatedFieldAccessError(target: target, objName: objDef.name, fieldName: member, ctx: ctx)
                }
            } else if field.visibility == .private && ctx.currentObjectType != objDef.name {
                throw LilaCompileError.inaccessibleMember(type: type.descriptionName, member: member)
            }
            return field.type
        }
        return nil
    }

    static func lookupCheckedStruct(for type: LilaType, ctx: inout CheckContext) throws -> CheckedStructDef? {
        switch type {
        case .custom(let name):
            return ctx.env.lookupStruct(name)
        case .generic(let baseName, let args):
            guard let stDef = ctx.env.lookupStruct(baseName), !stDef.typeParams.isEmpty else {
                return nil
            }
            if args.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
                try ensureTypeReady(type, ctx: &ctx)
                return ctx.env.instantiatedStructs[mangleType(type)]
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
            return ctx.env.lookupObject(name)
        case .generic(let baseName, let args):
            guard let objDef = ctx.env.lookupObject(baseName), !objDef.typeParams.isEmpty else {
                return nil
            }
            if args.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
                try ensureTypeReady(type, ctx: &ctx)
                return ctx.env.instantiatedObjects[mangleType(type)]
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
            guard let uDef = ctx.env.lookupUnion(name) else { return nil }
            return (uDef, uDef.name, uDef.name)
        case .generic(let baseName, let args):
            guard let uDef = ctx.env.lookupUnion(baseName), !uDef.typeParams.isEmpty else {
                return nil
            }
            let mangled = mangleType(type)
            if args.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
                try ensureTypeReady(type, ctx: &ctx)
                guard let mono = ctx.env.instantiatedUnions[mangled] else { return nil }
                return (mono, baseName, mangled)
            }
            var map: [String: LilaType] = [:]
            for (i, tp) in uDef.typeParams.enumerated() where i < args.count {
                map[tp.name] = args[i]
            }
            let subVariants = try uDef.variants.map { variant in
                if baseName == "Result", variant.name == "Ok", args.count >= 1,
                   args[0] == .void || ctx.env.eraseToRuntimeType(args[0]) == .void {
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
            var subMethodMap: [String: LilaObjectMethod] = [:]
            for (mName, m) in uDef.methods {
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
        var provenance: [ProvenanceRoot] = []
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
        case .multiple: return "multiple"
        case .sync: return "sync"
        case .local: return "local"
        case .isolated: return "isolated"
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
        if let binding = ctx.env.lookupVariable(fnName) {
            let base = binding.type.pointeeType ?? binding.type
            if case .function = base {
                throw LilaCompileError.invalidInvocation("closures cannot be used with 'invocation' or 'LiThreads.launch' in v1")
            }
            throw LilaCompileError.invalidInvocation("'\(fnName)' is a variable, not a named function")
        }
        let gfaMatch = ctx.env.lookupGenericFunctionAlias(fnName)
        let sigMatch = ctx.env.lookupFunctionOrAlias(fnName)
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
                invProvenance.append(contentsOf: meta.provenance)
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
            var preCheckedProvenances: [[ProvenanceRoot]] = []
            preChecked.reserveCapacity(rawArgs.count)
            preCheckedProvenances.reserveCapacity(rawArgs.count)
            for (i, arg) in rawArgs.enumerated() {
                let expectedArgT = sig.params[i].type.pointeeType ?? sig.params[i].type
                ctx.lastExprProvenance = []
                let (cExpr, cType, cIso): (LilaExpr, LilaType, IsolationOrigin?)
                if arg.marker == .take && sig.params[i].isTake && isOptionalSinglePtr(sig.params[i].type) != nil {
                    let (optExpr, optType) = try checkOptionalTake(targetExpr: arg.expr, expectedType: sig.params[i].type, ctx: &ctx)
                    (cExpr, cType, cIso) = (optExpr, optType, nil)
                } else {
                    (cExpr, cType, cIso) = try checkExprFull(arg.expr, expectedType: expectedArgT, ctx: &ctx)
                }
                let cProv = ctx.lastExprProvenance
                if containsIsolatedObject(cType, env: ctx.env) {
                    throw LilaCompileError.isolationError(
                        "isolated object '\(cType.descriptionName)' cannot be captured in an invocation"
                    )
                }
                let paramAcceptsLocal = sig.params[i].type.pointerKind?.isLocal == true
                    || containsLocalType(sig.params[i].type, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
                if !paramAcceptsLocal && containsLocalType(cType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    throw LilaCompileError.pointerError("local type '\(cType.descriptionName)' cannot be captured in an invocation"
                    )
                }
                try forbidIsolatedPtrEverywhere(cType, contextDesc: "invocation argument", ctx: ctx)
                if let origin = cIso {
                    throw LilaCompileError.isolationError(
                        "isolated data '\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to an invocation"
                    )
                }
                if ctx.lastExprContainsLocalAccess || paramAcceptsLocal || containsLocalType(cType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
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
                invProvenance.append(contentsOf: argProvenances[i])
                if let pk = param.type.pointerKind, pk.isLocal,
                   let argPath = resolveAccessPath(for: rawArgs[i].expr, ctx: ctx) {
                    invProvenance.append(ProvenanceRoot(path: argPath, mode: pk.isMutable ? .exclusive : .read))
                } else if param.isMutable && containsLocalType(param.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams),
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
                invProvenance.append(contentsOf: meta.provenance)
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

        if containsIsolatedObject(resolvedRet, env: ctx.env) {
            throw LilaCompileError.isolationError(
                "isolated object '\(resolvedRet.descriptionName)' cannot be returned from an invocation"
            )
        }
        if containsLocalType(resolvedRet, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
            throw LilaCompileError.pointerError("local type '\(resolvedRet.descriptionName)' cannot be returned from an invocation"
            )
        }
        try forbidIsolatedPtrEverywhere(resolvedRet, contextDesc: "invocation return type", ctx: ctx)

        let containsLocal = argIsLocalTainted || resolvedParams.contains {
            $0.type.pointerKind?.isLocal == true || containsLocalType($0.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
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
        ctx.lastExprProvenance = mergeProvenanceRoots(invProvenance)

        let resultType = LilaType.pointer(
            .single(isMutable: false),
            .invocation(returnType: resolvedRet, effects: fnEff, isPure: fnPure)
        )
        return (.createInvocation(functionName: targetCanonical, args: evalArgs, movedVars: movedVars), resultType, nil)
    }

}
