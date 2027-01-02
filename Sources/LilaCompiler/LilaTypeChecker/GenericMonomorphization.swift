// GenericMonomorphization.swift
//
// Generic type and function monomorphization (`ensureTypeReady`), comptime
// parameter binding, checked type lookups, and invocation checking for LilaTypeChecker.

import Foundation

// Small named result carriers to keep monomorphization/invocation frames compact
// (returning multi-element tuples from large helpers inflates `-Onone` stack frames).
private struct MonomorphizedUnionMembers {
    var methods: [LilaObjectMethod]
    var operatorMethods: [LilaObjectMethod]
    var staticConstantMethods: [LilaObjectMethod]
}

private struct MonomorphizedObjectMembers {
    var fields: [LilaObjectField]
    var initializer: LilaObjectInit?
    var deinitDecl: LilaObjectDeinit?
    var methods: [LilaObjectMethod]
    var operatorMethods: [LilaObjectMethod]
    var staticConstantMethods: [LilaObjectMethod]
}

/// Shared checked-method call result descriptor used by both direct method-call
/// checking and invocation capture synthesis.
struct CheckedMethodCallDescriptor {
    let method: LilaObjectMethod
    let methodName: String
    let receiverExpr: LilaExpr
    let rawTargetExpr: LilaExpr
    let rawTargetType: LilaType
    let targetType: LilaType
    let receiverProvenance: LilaTypeChecker.TwoComponentProvenance
    let receiverPath: LilaTypeChecker.AccessPath?
    let loweredArgs: [LilaCallArg]
    let rawArgExprs: [LilaExpr]
    let argProvenances: [LilaTypeChecker.TwoComponentProvenance]
    let effects: LilaEffectSet
    let genericTypeArgs: [LilaType]?
    let ownerName: String
    let isObject: Bool
    let isLocalOwner: Bool
}

/// Mutable handoff from method-call checking into invocation construction when
/// an `invocation receiver.method<...>(args...)` target is lowered.
final class InvocationMethodCaptureBox {
    var descriptor: CheckedMethodCallDescriptor?
}

private enum InvocationMethodBodyReceiver {
    case value
    case take
    case mutBorrow
}

private struct InvocationMethodBody {
    let name: String
    let typeArgs: [LilaType]?
    let receiver: InvocationMethodBodyReceiver
}

private struct ResolvedInvocationCall {
    var targetCanonical: String
    var loweredArgs: [LilaCallArg]
}

private struct ResolvedInvocationArguments {
    var loweredArgs: [LilaCallArg]
    var argIsLocalTainted: Bool
    var provenance: [LilaTypeChecker.ProvenanceRoot]
    var cursorLocks: [LilaTypeChecker.ProvenanceRoot]
}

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

    /// Captures the visible non-generic local nominal definitions needed by a
    /// generic specialization whose concrete type arguments reference types
    /// declared in the caller's lexical scope. The returned scope is temporary
    /// and reused only while checking that specialization; it never enters the
    /// persistent generic instantiation tables.
    static func captureLocalNominalScope(
        for types: [LilaType],
        from scopes: [LilaTypeScope]
    ) -> LilaTypeScope? {
        var needed = Set<String>()
        var stack = types
        while let t = stack.popLast() {
            if case .custom(let name) = t { needed.insert(name) }
            t.forEachChild { stack.append($0) }
        }
        guard !needed.isEmpty else { return nil }
        var captured = LilaTypeScope()
        var capturedAny = false
        var resolved = Set<String>()
        for scope in scopes.reversed() {
            for name in needed where !resolved.contains(name) {
                if let obj = scope.objects[name] {
                    resolved.insert(name)
                    if obj.definingScopeDepth > 0 {
                        captured.objects[name] = obj
                        capturedAny = true
                    }
                } else if let union = scope.unions[name] {
                    resolved.insert(name)
                    if union.definingScopeDepth > 0 {
                        captured.unions[name] = union
                        capturedAny = true
                    }
                } else if let st = scope.structs[name] {
                    resolved.insert(name)
                    if st.definingScopeDepth > 0 {
                        captured.structs[name] = st
                        capturedAny = true
                    }
                }
            }
            if resolved.count == needed.count { break }
        }
        return capturedAny ? captured : nil
    }

    static func ensureTypeReady(_ type: LilaType, ctx: inout CheckContext) throws {
        let savedAnchor = ctx.headerAnchorType
        ctx.headerAnchorType = type
        defer { ctx.headerAnchorType = savedAnchor }
        if case .generic = type {
            recordMonomorphizedTypeSpan(mangled: mangleType(type), type: type, ctx: ctx)
        }
        do {
            try ensureTypeReadyImpl(type, ctx: &ctx)
        } catch let error as LilaCompileError {
            throw attachHeaderDiagnosticSpanIfNeeded(error, ctx: ctx, anchorType: type)
        }
    }

    private static func ensureTypeReadyImpl(_ type: LilaType, ctx: inout CheckContext) throws {
        if case .generic = type {
            let quickMangled = mangleType(type)
            if ctx.program.env.instantiatedStructs[quickMangled] != nil ||
               ctx.program.env.instantiatedUnions[quickMangled] != nil ||
               ctx.program.env.instantiatedObjects[quickMangled] != nil {
                return
            }
        }
        switch type {
        case .function(let params, let returnType, _),
             .erasedClosure(let params, let returnType, _):
            for param in params {
                try ensureTypeReady(param.type, ctx: &ctx)
            }
            if returnType != .void {
                try ensureTypeReady(returnType, ctx: &ctx)
            }
            return
        case .invocation(let returnType, _), .threadHandle(let returnType):
            if returnType != .void {
                try ensureTypeReady(returnType, ctx: &ctx)
            }
            return
        case .associated(let base, _):
            try ensureTypeReady(base, ctx: &ctx)
            return
        case .buffer(let elem), .moveRoot(let elem):
            try ensureTypeReady(elem, ctx: &ctx)
            return
        case .pipeControlHandle, .pendingHandle:
            return
        case .channelHandle(let elem):
            try ensureTypeReady(elem, ctx: &ctx)
            return
        case .tuple(let elements):
            for element in elements {
                try ensureTypeReady(element, ctx: &ctx)
            }
            return
        case .pointer(let kind, let pointee):
            try ensureTypeReady(pointee, ctx: &ctx)
            switch kind {
            case .multiple(isMutable: false):
                try validateMultiplePtrResourceBoundary(pointee: pointee, pointerType: type, ctx: ctx)
            case .single(isMutable: false):
                if let offending = containsSyncPtr(pointee, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        "'\(type.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
                    )
                }
            case .local:
                if let offending = containsSyncPtr(pointee, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        "cannot form '\(kind.modifierDescription)' borrow over type containing '\(offending)'"
                    )
                }
            case .multiple(isMutable: true):
                try validateLinkPtrPointee(pointee: pointee, pointerType: type, ctx: ctx)
            case .single(isMutable: true), .sync:
                break
            }
            return
        case .generic:
            break
        case .localComposite(let inner):
            try ensureTypeReady(inner, ctx: &ctx)
            return
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .custom, .constant, .reflectDescriptor,
             .inferred:
            return
        }
        try ensureGenericTypeReady(type, ctx: &ctx)
    }

    private static func ensureGenericTypeReady(_ type: LilaType, ctx: inout CheckContext) throws {
        guard case .generic(let baseName, let args) = type else { return }
        for arg in args {
            try ensureTypeReady(arg, ctx: &ctx)
        }
        guard try registerComptimeFunctions(in: args, ctx: &ctx) else { return }
        // Only monomorphize when all arguments are concrete.
        guard args.allSatisfy({ isConcreteType($0, ctx: ctx) }) else {
            // Still verify generic arity and constraint satisfaction abstractly!
            try verifyAbstractGenericArguments(name: baseName, args: args, selfType: type, ctx: ctx)
            return
        }

        let mangled = mangleType(type)
        if let stDef = ctx.program.env.lookupStruct(baseName), !stDef.typeParams.isEmpty {
            try monomorphizeStruct(stDef, baseName: baseName, type: type, args: args, mangled: mangled, ctx: &ctx)
            return
        }
        if let uDef = ctx.program.env.lookupUnion(baseName), !uDef.typeParams.isEmpty {
            try monomorphizeUnion(uDef, baseName: baseName, type: type, args: args, mangled: mangled, ctx: &ctx)
            return
        }
        if let objDef = ctx.program.env.lookupObject(baseName), !objDef.typeParams.isEmpty {
            try monomorphizeObject(objDef, baseName: baseName, type: type, args: args, mangled: mangled, ctx: &ctx)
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

    private static func verifyAbstractGenericArguments(
        name: String,
        args: [LilaType],
        selfType: LilaType,
        ctx: CheckContext
    ) throws {
        if let st = ctx.program.env.lookupStruct(name) {
            try verifyTypeArgsAgainstParams(name: name, typeParams: st.typeParams, args: args, selfType: selfType, ctx: ctx)
        } else if let u = ctx.program.env.lookupUnion(name) {
            try verifyTypeArgsAgainstParams(name: name, typeParams: u.typeParams, args: args, selfType: selfType, ctx: ctx)
        } else if let obj = ctx.program.env.lookupObject(name) {
            try verifyTypeArgsAgainstParams(name: name, typeParams: obj.typeParams, args: args, selfType: selfType, ctx: ctx)
        } else {
            throw LilaCompileError.undefinedType(name)
        }
    }

    private static func typeSubstitutionMap(typeParams: [LilaTypeParam], args: [LilaType]) -> [String: LilaType] {
        var map: [String: LilaType] = [:]
        for (i, tp) in typeParams.enumerated() where i < args.count {
            map[tp.name] = args[i]
        }
        return map
    }

    static func withScopedWhereOwners<T>(
        owners: [String],
        definingScopeDepth: Int,
        ctx: inout CheckContext,
        _ body: (inout CheckContext) throws -> T
    ) throws -> T {
        // Snapshot/restore the lexical scopes around body lowering so both normal
        // and throwing exits leave the checker's scope stack untouched.
        let depth = min(definingScopeDepth, ctx.program.env.scopes.count - 1)
        let savedScopes = Array(ctx.program.env.scopes.dropFirst(depth + 1))
        ctx.program.env.scopes = Array(ctx.program.env.scopes.prefix(depth + 1))
        var pushedWhereScopes = 0
        for owner in owners {
            if let ws = ctx.program.env.objectWhereScopes[owner] {
                ctx.program.env.scopes.append(ws)
                pushedWhereScopes += 1
            }
        }
        defer {
            for _ in 0..<pushedWhereScopes {
                ctx.program.env.popScope()
            }
            ctx.program.env.scopes.append(contentsOf: savedScopes)
        }
        return try body(&ctx)
    }

    private static func recordMonomorphizedTypeSpan(
        mangled: String,
        type: LilaType,
        ctx: CheckContext
    ) {
        guard ctx.program.env.monomorphizedTypeSpans[mangled] == nil,
              let span = currentTypeInstantiationSpan(for: type, ctx: ctx) else {
            return
        }
        ctx.program.env.monomorphizedTypeSpans[mangled] = span
    }

    private static func monomorphizeStruct(
        _ stDef: CheckedStructDef,
        baseName: String,
        type: LilaType,
        args: [LilaType],
        mangled: String,
        ctx: inout CheckContext
    ) throws {
        let displayName = type.descriptionName
        try verifyTypeArgsAgainstParams(name: baseName, typeParams: stDef.typeParams, args: args, selfType: type, ctx: ctx)
        if ctx.program.deferFunctionConstants && stDef.deinitBody != nil {
            ctx.program.didDeferInstantiation = true
            return
        }
        if ctx.program.env.instantiatedStructs[mangled] != nil { return }
        if ctx.program.activeMonoKeys.contains(mangled) { return }
        guard ctx.program.activeMonoKeys.count < 32 else {
            throw LilaCompileError.genericRecursionLimitExceeded(displayName)
        }
        ctx.program.activeMonoKeys.append(mangled)
        defer { ctx.program.activeMonoKeys.removeLast() }
        recordMonomorphizedTypeSpan(mangled: mangled, type: type, ctx: ctx)
        let cacheKey = LilaCacheKeys.typeSpecializationKey(baseName: baseName, mangled: mangled, args: args, ctx: ctx)
        if let cacheKey, let cached = LilaCompilationCache.shared.lookupTypeSpecialization(key: cacheKey),
           cached.canApply(to: ctx) {
            cached.apply(to: &ctx)
            return
        }
        let cacheJournal = cacheKey != nil ? LilaCheckStateJournal.begin(on: ctx) : nil

        let map = typeSubstitutionMap(typeParams: stDef.typeParams, args: args)
        let monoFields = try substituteStructFields(stDef.fields, map: map, selfType: type, ctx: ctx)
        let subDeinit = try substituteStructDeinitBody(stDef.deinitBody, map: map, selfType: type, ctx: ctx)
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
        var deinitResult: StructDeinitCheckResult? = nil
        do {
            let savedAllowLink = ctx.callable.allowLinkInCurrentTypeDecl
            if stDef.isIsolatedWhereType || args.contains(where: { containsLinkPtr($0, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil }) {
                ctx.callable.allowLinkInCurrentTypeDecl = true
            }
            defer { ctx.callable.allowLinkInCurrentTypeDecl = savedAllowLink }
            let allowLocalHere = stDef.isLocal || stDef.typeParams.contains(where: \.allowsLocal)
            for f in monoFields {
                let pos: PointerTypePosition = allowLocalHere
                    ? .localField(owner: displayName, name: f.name)
                    : .field(owner: displayName, name: f.name)
                try validatePointerType(f.type, position: pos, isTake: false, ctx: ctx)
                try ensureTypeReady(f.type, ctx: &ctx)
            }
            if let rawDeinit = subDeinit {
                deinitResult = try lowerMonomorphizedStructDeinit(
                    rawDeinit,
                    stDef: stDef,
                    monoFields: monoFields,
                    type: type,
                    mangled: mangled,
                    args: args,
                    ctx: &ctx
                )
            }
        } catch {
            ctx.program.env.instantiatedStructs.removeValue(forKey: mangled)
            throw error
        }
        if let deinitResult {
            ctx.program.env.instantiatedStructs[mangled] = CheckedStructDef(
                isLocal: monoDef.isLocal,
                name: monoDef.name,
                typeParams: monoDef.typeParams,
                conformances: monoDef.conformances,
                fields: monoDef.fields,
                deinitBody: monoDef.deinitBody,
                deinitEffects: deinitResult.usedEffects,
                definingScopeDepth: monoDef.definingScopeDepth,
                isIsolatedWhereType: monoDef.isIsolatedWhereType
            )
        }
        let loweredDeinit = deinitResult?.body
        let erasedFields = monoFields.map { LilaStructField(name: $0.name, type: ctx.program.env.eraseToRuntimeType($0.type)) }
        let monoDecl: LilaStmt = .structDecl(visibility: .private, isLocal: stDef.isLocal, name: mangled, typeParams: [], conformances: [], fields: erasedFields, deinitBody: loweredDeinit)
        ctx.program.env.cachedMonoDecls[mangled] = monoDecl
        let structEmitDepth = stDef.isIsolatedWhereType ? 0 : stDef.definingScopeDepth
        ctx.program.emittedMonoDeclsByDepth[structEmitDepth, default: []].append(monoDecl)
        if let cacheKey, let journal = cacheJournal,
           let delta = journal.finish(ctx) {
            LilaCompilationCache.shared.storeTypeSpecialization(key: cacheKey, delta: delta)
        }
    }

    private static func lowerMonomorphizedStructDeinit(
        _ rawDeinit: [LilaStmt],
        stDef: CheckedStructDef,
        monoFields: [LilaStructField],
        type: LilaType,
        mangled: String,
        args: [LilaType],
        ctx: inout CheckContext
    ) throws -> StructDeinitCheckResult {
        let isComptimeOnlyMono = containsComptimeOnlyType(type)
        let whereOwners = collectObjectWhereOwners(in: args)
        let isDeferredDeinit = containsComptimeControlFlow(rawDeinit)
        return try withScopedWhereOwners(
            owners: whereOwners,
            definingScopeDepth: stDef.definingScopeDepth,
            ctx: &ctx
        ) { ctx in
            try ctx.withMonomorphizedBody(isDeferredComptimeTemplate: isDeferredDeinit) { ctx -> StructDeinitCheckResult in
                ctx.flow.resetForCallable()
                let deinitKey = "deinit:\(mangled)"
                ctx.callable.key = deinitKey
                ctx.callable.syncObjectName = nil
                ctx.callable.isInsideSyncContext = false
                ctx.bindTypeParams([], clearExisting: true)
                ctx.callable.associatedTypes = [:]
                ctx.callable.returnType = .void
                ctx.callable.objectType = nil
                ctx.callable.selfType = type
                ctx.callable.selfMode = .deinitializing
                ctx.callable.enclosingLocalSelfContext = false
                ctx.callable.isInStructDeinit = true
                ctx.callable.allowedEffects = .all
                ctx.callable.callerEffectsForReflect = .all
                ctx.callable.usedEffects = .pure
                ctx.callable.isInComptimeContext = isComptimeOnlyMono
                configureStructDeinitIsolatedLinkContext(
                    isIsolatedWhere: stDef.isIsolatedWhereType,
                    typeArgs: args,
                    ctx: &ctx
                )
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
                let body = try checkStatementList(rawDeinit, ctx: &ctx)
                return StructDeinitCheckResult(body: body, usedEffects: ctx.callable.usedEffects)
            }
        }
    }

    private static func monomorphizeUnion(
        _ uDef: CheckedUnionDef,
        baseName: String,
        type: LilaType,
        args: [LilaType],
        mangled: String,
        ctx: inout CheckContext
    ) throws {
        let displayName = type.descriptionName
        try verifyTypeArgsAgainstParams(name: baseName, typeParams: uDef.typeParams, args: args, selfType: type, ctx: ctx)
        if isUnionRecursive(baseName, env: ctx.program.env) && containsLocalType(type, ctx: ctx) {
            throw LilaCompileError.pointerError(
                "recursive union '\(displayName)' cannot be instantiated with a local type"
            )
        }
        let hasMembers = uDef.rawMethods.contains { !$0.isStatic || $0.isStaticConstant }
            || !uDef.rawOperators.isEmpty
            || uDef.staticMethods.values.contains(where: \.isStaticConstant)
        if ctx.program.deferFunctionConstants && hasMembers {
            ctx.program.didDeferInstantiation = true
            return
        }
        if ctx.program.env.instantiatedUnions[mangled] != nil { return }
        if ctx.program.activeMonoKeys.contains(mangled) { return }
        guard ctx.program.activeMonoKeys.count < 32 else {
            throw LilaCompileError.genericRecursionLimitExceeded(displayName)
        }
        ctx.program.activeMonoKeys.append(mangled)
        defer { ctx.program.activeMonoKeys.removeLast() }
        recordMonomorphizedTypeSpan(mangled: mangled, type: type, ctx: ctx)
        let cacheKey = LilaCacheKeys.typeSpecializationKey(baseName: baseName, mangled: mangled, args: args, ctx: ctx)
        if let cacheKey, let cached = LilaCompilationCache.shared.lookupTypeSpecialization(key: cacheKey),
           cached.canApply(to: ctx) {
            cached.apply(to: &ctx)
            return
        }
        let cacheJournal = cacheKey != nil ? LilaCheckStateJournal.begin(on: ctx) : nil

        var map = typeSubstitutionMap(typeParams: uDef.typeParams, args: args)
        map = withComptimeValueTypes(map, typeParams: uDef.typeParams)
        let monoVariants = try substituteUnionVariants(
            uDef.variants,
            baseName: baseName,
            args: args,
            map: map,
            selfType: type,
            ctx: ctx
        )
        let subAssoc = try substituteAssociatedTypes(uDef.associatedTypes, map: map, selfType: type, ctx: ctx)

        let isResultVoidT = uDef.isBuiltIn && isVoidResultType(baseName: baseName, args: args, ctx: ctx)

        var subMethodMap: [String: LilaObjectMethod] = [:]
        var subMethodList: [LilaObjectMethod] = []
        for m in uDef.rawMethods where !m.isStatic {
            if shouldSkipBuiltInUnionMethod(m.name, uDef: uDef, baseName: baseName, args: args, isResultVoidT: isResultVoidT, ctx: ctx) {
                continue
            }
            let sm = try substituteMonomorphizedMethod(
                m,
                ownerName: uDef.name,
                mangled: mangled,
                forceNonMutating: true,
                map: map,
                selfType: type,
                ctx: ctx
            )
            subMethodMap[m.name] = sm
            subMethodList.append(sm)
        }
        var subStaticMethods: [String: LilaObjectMethod] = [:]
        for (name, m) in uDef.staticMethods.sorted(by: { $0.key < $1.key }) {
            let sm = try substituteMonomorphizedMethod(
                m,
                ownerName: uDef.name,
                mangled: mangled,
                forceNonMutating: true,
                map: map,
                selfType: type,
                ctx: ctx
            )
            subStaticMethods[name] = sm
        }
        var subOperatorMap: [OperatorKey: LilaOperatorDecl] = [:]
        var subOperatorList: [LilaOperatorDecl] = []
        for opDecl in uDef.rawOperators {
            let sop = try substituteMonomorphizedOperator(
                opDecl,
                ownerName: uDef.name,
                mangled: mangled,
                map: map,
                selfType: type,
                ctx: ctx
            )
            subOperatorMap[OperatorKey(op: opDecl.op, arity: sop.params.count)] = sop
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
            staticMethods: subStaticMethods,
            operators: subOperatorMap,
            definingScopeDepth: uDef.definingScopeDepth,
            isBuiltIn: uDef.isBuiltIn,
            isIsolatedWhereType: uDef.isIsolatedWhereType
        )
        // Register BEFORE recursing into variant fields/methods so recursive generic unions terminate cleanly.
        ctx.program.env.instantiatedUnions[mangled] = monoDef

        let loweredMembers: MonomorphizedUnionMembers
        do {
            try validateMonomorphizedUnionVariants(monoVariants, uDef: uDef, type: type, args: args, ctx: &ctx)
            loweredMembers = try lowerMonomorphizedUnionMembers(
                uDef: uDef,
                subAssoc: subAssoc,
                methods: subMethodList,
                operators: subOperatorList,
                staticMethods: subStaticMethods,
                baseName: baseName,
                type: type,
                mangled: mangled,
                args: args,
                ctx: &ctx
            )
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
            methods: loweredMembers.methods + loweredMembers.operatorMethods + loweredMembers.staticConstantMethods,
            operators: []
        )
        ctx.program.env.cachedMonoDecls[mangled] = monoDecl
        ctx.program.emittedMonoDeclsByDepth[uDef.definingScopeDepth, default: []].append(monoDecl)
        if let cacheKey, let journal = cacheJournal,
           let delta = journal.finish(ctx) {
            LilaCompilationCache.shared.storeTypeSpecialization(key: cacheKey, delta: delta)
        }
    }

    private static func validateMonomorphizedUnionVariants(
        _ monoVariants: [LilaUnionVariant],
        uDef: CheckedUnionDef,
        type: LilaType,
        args: [LilaType],
        ctx: inout CheckContext
    ) throws {
        let unionAllowsLocalField = uDef.typeParams.contains(where: \.allowsLocal)
        let savedAllowLinkUnion = ctx.callable.allowLinkInCurrentTypeDecl
        if uDef.isIsolatedWhereType || uDef.isBuiltIn || args.contains(where: { containsLinkPtr($0, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil }) {
            ctx.callable.allowLinkInCurrentTypeDecl = true
        }
        defer { ctx.callable.allowLinkInCurrentTypeDecl = savedAllowLinkUnion }
        for v in monoVariants {
            for f in v.fields {
                let pos: PointerTypePosition = unionAllowsLocalField
                    ? .localField(owner: "\(type.descriptionName).\(v.name)", name: f.name)
                    : .field(owner: "\(type.descriptionName).\(v.name)", name: f.name)
                try validatePointerType(f.type, position: pos, isTake: false, ctx: ctx)
                try ensureTypeReady(f.type, ctx: &ctx)
            }
        }
    }

    private static func lowerMonomorphizedUnionMembers(
        uDef: CheckedUnionDef,
        subAssoc: [String: LilaType],
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        staticMethods: [String: LilaObjectMethod],
        baseName: String,
        type: LilaType,
        mangled: String,
        args: [LilaType],
        ctx: inout CheckContext
    ) throws -> MonomorphizedUnionMembers {
        if methods.isEmpty && operators.isEmpty && !staticMethods.values.contains(where: \.isStaticConstant) {
            return MonomorphizedUnionMembers(methods: [], operatorMethods: [], staticConstantMethods: [])
        }
        let uDefault = uDef.annotations.effectiveEffects(default: .unannotatedDefault)
        let uIsPure = uDef.annotations.isPure
        let isComptimeOnlyMono = containsComptimeOnlyType(type)
        let whereOwners = collectObjectWhereOwners(in: args)
        return try withScopedWhereOwners(
            owners: whereOwners,
            definingScopeDepth: uDef.definingScopeDepth,
            ctx: &ctx
        ) { ctx in
            try ctx.withMonomorphizedBody { ctx -> MonomorphizedUnionMembers in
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
                if baseName.hasPrefix(LilaStdlibNames.parallelPipePrefix) {
                    ctx.callable.isInsideStdParallelPipeModule = true
                }
                if LilaStdlibNames.isDirectStdParallelSymbol(baseName) {
                    ctx.callable.isInsideStdParallelModule = true
                }
                let isLinkBearingUnion = uDef.isIsolatedWhereType || ((uDef.isBuiltIn || ctx.program.env.stdlibCanonicalNames.contains(baseName))
                    && args.contains(where: { containsLinkPtr($0, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil }))
                ctx.callable.isInsideIsolatedObject = isLinkBearingUnion
                ctx.callable.allowLinkInCurrentTypeDecl = isLinkBearingUnion
                ctx.callable.strictness = ctx.program.declStrictness[baseName] ?? .easy
                ctx.callable.allowedWarnings = (ctx.program.declAllowedWarnings[baseName] ?? .empty).union(uDef.annotations.allowedWarnings)

                let loweredMethods = try lowerMonomorphizedUnionMethods(
                    methods,
                    mangled: mangled,
                    type: type,
                    defaultEffects: uDefault,
                    isPureType: uIsPure,
                    ctx: &ctx
                )
                let loweredOpMethods = try lowerMonomorphizedUnionOperators(
                    operators,
                    mangled: mangled,
                    type: type,
                    defaultEffects: uDefault,
                    isPureType: uIsPure,
                    ctx: &ctx
                )
                let loweredStatics = try lowerMonomorphizedStaticConstants(
                    staticMethods,
                    ownerDisplayName: uDef.name,
                    ownerLocalName: mangled,
                    typeIsPure: uIsPure,
                    ctx: &ctx
                )
                return MonomorphizedUnionMembers(
                    methods: loweredMethods,
                    operatorMethods: loweredOpMethods,
                    staticConstantMethods: loweredStatics
                )
            }
        }
    }

    private static func lowerMonomorphizedUnionMethods(
        _ methods: [LilaObjectMethod],
        mangled: String,
        type: LilaType,
        defaultEffects: LilaEffectSet,
        isPureType: Bool,
        ctx: inout CheckContext
    ) throws -> [LilaObjectMethod] {
        var methodsOut: [LilaObjectMethod] = []
        for m in methods {
            if !m.typeParams.isEmpty { continue }
            let methodKey = "method:\(mangled).\(m.name)"
            let isDeferred = containsComptimeControlFlow(m.body) || containsComptimeControlFlow(m.whereDecls)
            let methodDisplay = "\(type.descriptionName).\(m.name)"
            let loweredBody = try ctx.withMonomorphizedBody(isDeferredComptimeTemplate: isDeferred) { ctx -> [LilaStmt] in
                ctx.callable.key = methodKey
                ctx.callable.isInsideSyncContext = false
                ctx.callable.syncObjectName = nil
                ctx.callable.returnType = m.returnType
                ctx.callable.objectType = mangled
                ctx.callable.selfType = type
                ctx.callable.selfMode = m.isConsuming ? .consuming : .readOnly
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
                ctx.callable.allowedEffects = isPureType ? .pure : m.annotations.effectiveEffects(default: defaultEffects)
                if m.isConsuming {
                    let dropEff = builtInOptionalOrResultDropEffects(
                        unionType: type,
                        methodName: m.name,
                        ctx: ctx
                    )
                    ctx.callable.allowedEffects.formUnion(dropEff)
                    // A struct with `deinit` is conservatively treated as impure by `satisfiesPureDeinit`
                    // even if its `deinitEffects` are `.pure` or not yet lowered; avoid leaving `isPure`
                    // true for built-in consuming methods whose dropped payload contains such a struct.
                    if ctx.callable.allowedEffects.isPure && !satisfiesPureDeinit(type, ctx: ctx) {
                        ctx.callable.allowedEffects = .all
                    }
                }
                let adaptsBase = isPureType ? .pure : m.annotations.effectiveEffects(default: defaultEffects)
                let adaptsCollector = m.annotations.adaptsEffects
                    ? LilaAdaptsEffectCollector(baseEffects: adaptsBase)
                    : nil
                if let adaptsCollector {
                    registerAdaptsCollectorForRecipe(
                        key: methodKey,
                        baseEffects: adaptsBase,
                        params: m.params,
                        selfIsMutatingOrConsuming: m.isConsuming,
                        collector: adaptsCollector,
                        ctx: ctx
                    )
                }
                ctx.callable.callerEffectsForReflect = ctx.callable.allowedEffects
                ctx.callable.usedEffects = .pure
                ctx.callable.invokedEffectAgnosticRequirement = false
                ctx.callable.violatesPurity = paramsHavePurityViolation(m.params, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
                configureAdaptsCallableContext(
                    annotations: m.annotations,
                    baseEffects: adaptsBase,
                    collector: adaptsCollector,
                    ctx: &ctx
                )
                if m.annotations.adaptsEffects { ctx.callable.allowedEffects = .all }
                try ensureTypeReady(m.returnType, ctx: &ctx)
                if ctx.callable.isAdaptsScope { ctx.callable.isCheckingAdaptsDefaultExpression = true }
                try checkCallableParamDefaults(
                    params: m.params,
                    displayName: methodDisplay,
                    ctx: &ctx
                )
                ctx.callable.isCheckingAdaptsDefaultExpression = false
                let (body, _) = try checkCallableBody(
                    body: m.body,
                    whereDecls: m.whereDecls,
                    displayName: methodDisplay,
                    params: m.params,
                    returnType: m.returnType,
                    selfMode: ctx.callable.selfMode,
                    ensureParamTypesReady: true,
                    registerStrictnessParams: isDeferred,
                    definiteReturnDisplayName: methodDisplay,
                    ctx: &ctx
                )
                if let collector = adaptsCollector {
                    let summary = computeAdaptsSummary(
                        baseEffects: adaptsBase,
                        collector: collector,
                        params: m.params,
                        selfIsMutatingOrConsuming: m.isConsuming,
                        ctx: ctx
                    )
                    finalizeAdaptsSummary(key: methodKey, summary: summary, ctx: ctx)
                }
                if isDeferred {
                    let baseName = mangled.split(separator: "$", maxSplits: 1).first.map(String.init) ?? mangled
                    recordTemplateSpecializationStrictness(
                        templateKey: "unionMethod:\(baseName).\(m.name)",
                        displayName: "\(baseName).\(m.name)",
                        annotations: m.annotations,
                        level: ctx.callable.strictness,
                        isSingleExprBody: false,
                        isExempt: false,
                        params: m.params,
                        paramUsage: ctx.callable.lastSpecializationParamUsage,
                        ctx: ctx
                    )
                }
                return body
            }
            let erasedParams = eraseParamTypes(m.params, env: ctx.program.env)
            methodsOut.append(LilaObjectMethod(
                annotations: m.annotations,
                visibility: m.visibility,
                receiverKind: m.isConsuming ? .consuming : .readOnly,
                name: m.name,
                params: erasedParams,
                returnType: ctx.program.env.eraseToRuntimeType(m.returnType),
                body: loweredBody
            ))
        }
        return methodsOut
    }

    static func builtInOptionalOrResultDropEffects(
        unionType: LilaType,
        methodName: String,
        ctx: CheckContext
    ) -> LilaEffectSet {
        guard case .generic(let baseName, let args) = unionType else { return .pure }
        if baseName == "Optional", args.count == 1 {
            let tEff = deinitEffects(of: args[0], ctx: ctx)
            switch methodName {
            case "unwrapOr", "expect":
                return tEff
            default:
                return .pure
            }
        }
        if baseName == "Result", args.count == 2 {
            let tEff = deinitEffects(of: args[0], ctx: ctx)
            let eEff = deinitEffects(of: args[1], ctx: ctx)
            switch methodName {
            case "expect", "ok":
                return eEff
            case "expectErr", "err":
                return tEff
            case "unwrapOr":
                return tEff.union(eEff)
            default:
                return .pure
            }
        }
        return .pure
    }

    private static func lowerMonomorphizedUnionOperators(
        _ operators: [LilaOperatorDecl],
        mangled: String,
        type: LilaType,
        defaultEffects: LilaEffectSet,
        isPureType: Bool,
        ctx: inout CheckContext
    ) throws -> [LilaObjectMethod] {
        var opMethodsOut: [LilaObjectMethod] = []
        for opDecl in operators {
            let opKey = "op:\(mangled).\(opDecl.op.mangledName)"
            let isDeferred = containsComptimeControlFlow(opDecl.body) || containsComptimeControlFlow(opDecl.whereDecls)
            let opDisplay = "\(type.descriptionName).operator \(opDecl.op.rawValue)"
            let loweredBody = try ctx.withMonomorphizedBody(isDeferredComptimeTemplate: isDeferred) { ctx -> [LilaStmt] in
                ctx.callable.key = opKey
                ctx.callable.isInsideSyncContext = false
                ctx.callable.syncObjectName = nil
                ctx.callable.returnType = opDecl.returnType
                ctx.callable.objectType = mangled
                ctx.callable.selfType = type
                ctx.callable.selfMode = nil
                ctx.flow.resetForCallable()
                ctx.callable.isInStructDeinit = false
                ctx.lastExprProvenance = .empty
                ctx.callable.lifetime = nil
                ctx.callable.allowedEffects = isPureType ? .pure : opDecl.annotations.effectiveEffects(default: defaultEffects)
                let adaptsBase = isPureType ? .pure : opDecl.annotations.effectiveEffects(default: defaultEffects)
                let adaptsCollector = opDecl.annotations.adaptsEffects
                    ? LilaAdaptsEffectCollector(baseEffects: adaptsBase)
                    : nil
                if let adaptsCollector {
                    registerAdaptsCollectorForRecipe(
                        key: opKey,
                        baseEffects: adaptsBase,
                        params: opDecl.params,
                        selfIsMutatingOrConsuming: false,
                        collector: adaptsCollector,
                        ctx: ctx
                    )
                }
                ctx.callable.callerEffectsForReflect = ctx.callable.allowedEffects
                ctx.callable.usedEffects = .pure
                ctx.callable.invokedEffectAgnosticRequirement = false
                ctx.callable.violatesPurity = paramsHavePurityViolation(opDecl.params, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
                configureAdaptsCallableContext(
                    annotations: opDecl.annotations,
                    baseEffects: adaptsBase,
                    collector: adaptsCollector,
                    ctx: &ctx
                )
                if opDecl.annotations.adaptsEffects { ctx.callable.allowedEffects = .all }
                try ensureTypeReady(opDecl.returnType, ctx: &ctx)
                let (body, _) = try checkCallableBody(
                    body: opDecl.body,
                    whereDecls: opDecl.whereDecls,
                    displayName: opDisplay,
                    params: opDecl.params,
                    returnType: opDecl.returnType,
                    ensureParamTypesReady: true,
                    registerStrictnessParams: isDeferred,
                    definiteReturnDisplayName: opDisplay,
                    ctx: &ctx
                )
                if let collector = adaptsCollector {
                    let summary = computeAdaptsSummary(
                        baseEffects: adaptsBase,
                        collector: collector,
                        params: opDecl.params,
                        selfIsMutatingOrConsuming: false,
                        ctx: ctx
                    )
                    finalizeAdaptsSummary(key: opKey, summary: summary, ctx: ctx)
                }
                if isDeferred {
                    let baseName = mangled.split(separator: "$", maxSplits: 1).first.map(String.init) ?? mangled
                    recordTemplateSpecializationStrictness(
                        templateKey: "unionOp:\(baseName).\(opDecl.op.mangledName)",
                        displayName: "\(baseName).operator \(opDecl.op.rawValue)",
                        annotations: opDecl.annotations,
                        level: ctx.callable.strictness,
                        isSingleExprBody: false,
                        isExempt: false,
                        params: opDecl.params,
                        paramUsage: ctx.callable.lastSpecializationParamUsage,
                        ctx: ctx
                    )
                }
                return body
            }
            opMethodsOut.append(lowerObjectOperatorToMethod(opDecl, selfType: type, env: ctx.program.env, checkedBody: loweredBody))
        }
        return opMethodsOut
    }

    private static func shouldSkipBuiltInUnionMethod(
        _ methodName: String,
        uDef: CheckedUnionDef,
        baseName: String,
        args: [LilaType],
        isResultVoidT: Bool,
        ctx: CheckContext
    ) -> Bool {
        guard uDef.isBuiltIn else { return false }
        let tArg = args.count >= 1 ? args[0] : .void
        let eArg = args.count >= 2 ? args[1] : .void
        let hasComptimeOnlyArg = args.contains(where: { containsComptimeOnlyType($0) })
        let tEscapableRestricted = !satisfiesEscapable(
            tArg,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        )
            || containsLinkPtr(tArg, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil
            || containsComptimeOnlyType(tArg)
        let eEscapableRestricted = !satisfiesEscapable(
            eArg,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        )
            || containsLinkPtr(eArg, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil
            || containsComptimeOnlyType(eArg)
        // Tag-only predicates never copy or return the payload, so keep them available
        // through the normal union-method pipeline even for non-copyable/comptime-only payloads.
        if baseName == "Optional" {
            switch methodName {
            case "isSome", "isNone":
                return false
            case "unwrapOr", "expect":
                return tEscapableRestricted
            case "unwrapOrElse", "orElse", "filter":
                return true
            default:
                return tEscapableRestricted || isNonCopyable(tArg, ctx: ctx)
            }
        }
        if baseName == "Result" {
            switch methodName {
            case "isOk", "isErr":
                return false
            case "unwrapOr", "expect", "ok":
                return isResultVoidT || tEscapableRestricted
            case "unwrapOrElse":
                return true
            case "expectErr", "err":
                return eEscapableRestricted
            default:
                return tEscapableRestricted || eEscapableRestricted
            }
        }
        if hasComptimeOnlyArg { return true }
        return args.contains(where: { isNonCopyable($0, ctx: ctx) || containsLocalType($0, ctx: ctx)
            || containsLinkPtr($0, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil })
    }

    private static func monomorphizeObject(
        _ objDef: CheckedObjectDef,
        baseName: String,
        type: LilaType,
        args: [LilaType],
        mangled: String,
        ctx: inout CheckContext
    ) throws {
        let displayName = type.descriptionName
        try verifyTypeArgsAgainstParams(name: baseName, typeParams: objDef.typeParams, args: args, selfType: type, ctx: ctx)
        if ctx.program.deferFunctionConstants {
            ctx.program.didDeferInstantiation = true
            return
        }
        if ctx.program.env.instantiatedObjects[mangled] != nil { return }
        if ctx.program.activeMonoKeys.contains(mangled) { return }
        guard ctx.program.activeMonoKeys.count < 32 else {
            throw LilaCompileError.genericRecursionLimitExceeded(displayName)
        }
        ctx.program.activeMonoKeys.append(mangled)
        defer { ctx.program.activeMonoKeys.removeLast() }
        recordMonomorphizedTypeSpan(mangled: mangled, type: type, ctx: ctx)
        let cacheKey = LilaCacheKeys.typeSpecializationKey(baseName: baseName, mangled: mangled, args: args, ctx: ctx)
        if let cacheKey, let cached = LilaCompilationCache.shared.lookupTypeSpecialization(key: cacheKey),
           cached.canApply(to: ctx) {
            cached.apply(to: &ctx)
            return
        }
        let cacheJournal = cacheKey != nil ? LilaCheckStateJournal.begin(on: ctx) : nil

        var map = typeSubstitutionMap(typeParams: objDef.typeParams, args: args)
        map = withComptimeValueTypes(map, typeParams: objDef.typeParams)

        let subAssoc = try substituteAssociatedTypes(objDef.associatedTypes, map: map, selfType: type, ctx: ctx)
        let subFields = try substituteObjectFields(objDef.fields, map: map, selfType: type, ctx: ctx)
        let subInit = try substituteMonomorphizedInit(objDef.initializer, ownerName: objDef.name, mangled: mangled, map: map, selfType: type, ctx: ctx)
        let subDeinit = try substituteMonomorphizedDeinit(objDef.deinitDecl, ownerName: objDef.name, mangled: mangled, map: map, selfType: type, ctx: ctx)
        var subMethodMap: [String: LilaObjectMethod] = [:]
        var subMethodList: [LilaObjectMethod] = []
        for m in objDef.rawMethods where !m.isStatic {
            let sm = try substituteMonomorphizedMethod(
                m,
                ownerName: objDef.name,
                mangled: mangled,
                forceNonMutating: false,
                map: map,
                selfType: type,
                ctx: ctx
            )
            subMethodMap[m.name] = sm
            subMethodList.append(sm)
        }
        var subStaticMethods: [String: LilaObjectMethod] = [:]
        for (name, m) in objDef.staticMethods.sorted(by: { $0.key < $1.key }) {
            let sm = try substituteMonomorphizedMethod(
                m,
                ownerName: objDef.name,
                mangled: mangled,
                forceNonMutating: false,
                map: map,
                selfType: type,
                ctx: ctx
            )
            subStaticMethods[name] = sm
        }
        var subOperatorMap: [OperatorKey: LilaOperatorDecl] = [:]
        var subOperatorList: [LilaOperatorDecl] = []
        for opDecl in objDef.rawOperators {
            let sop = try substituteMonomorphizedOperator(
                opDecl,
                ownerName: objDef.name,
                mangled: mangled,
                map: map,
                selfType: type,
                ctx: ctx
            )
            subOperatorMap[OperatorKey(op: opDecl.op, arity: sop.params.count)] = sop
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
            staticMethods: subStaticMethods,
            operators: subOperatorMap,
            definingScopeDepth: objDef.definingScopeDepth
        )

        let members: MonomorphizedObjectMembers
        do {
            members = try lowerMonomorphizedObjectMembers(
                subFields: subFields,
                subInit: subInit,
                subDeinit: subDeinit,
                subMethodList: subMethodList,
                subOperatorList: subOperatorList,
                subStaticMethods: subStaticMethods,
                subAssoc: subAssoc,
                objDef: objDef,
                baseName: baseName,
                args: args,
                type: type,
                mangled: mangled,
                ctx: &ctx
            )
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
            fields: members.fields,
            initializer: members.initializer,
            deinitDecl: members.deinitDecl,
            methods: members.methods + members.operatorMethods + members.staticConstantMethods,
            operators: [],
            whereDecls: []
        )
        ctx.program.env.cachedMonoDecls[mangled] = monoDecl
        ctx.program.emittedMonoDeclsByDepth[objDef.definingScopeDepth, default: []].append(monoDecl)
        if let cacheKey, let journal = cacheJournal,
           let delta = journal.finish(ctx) {
            LilaCompilationCache.shared.storeTypeSpecialization(key: cacheKey, delta: delta)
        }
    }

    private static func substituteMonomorphizedInit(
        _ initDef: LilaObjectInit?,
        ownerName: String,
        mangled: String,
        map: [String: LilaType],
        selfType: LilaType,
        ctx: CheckContext
    ) throws -> LilaObjectInit? {
        guard let initDef else { return nil }
        let oldPrefix = "\(ownerName).init.where"
        let newPrefix = "\(mangled).init.where"
        let p = try initDef.params.map {
            LilaParam(
                name: $0.name,
                type: try substituteType($0.type, map: map, selfType: selfType, ctx: ctx),
                isTake: $0.isTake,
                isComptime: $0.isComptime,
                isMutable: $0.isMutable,
                defaultValue: try $0.defaultValue.map { try substituteExpr($0, map: map, selfType: selfType, ctx: ctx) },
                isGenericTake: $0.isTake && (containsAnyTypeParam($0.type, Set(map.keys)) || isAbstractType($0.type, ctx: ctx))
            )
        }
        let b = try initDef.body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
        let w = try initDef.whereDecls.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
        return LilaObjectInit(
            annotations: initDef.annotations,
            visibility: initDef.visibility,
            params: p,
            body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix),
            whereDecls: rewriteWherePrefix(in: w, from: oldPrefix, to: newPrefix),
            docComment: initDef.docComment
        )
    }

    private static func substituteMonomorphizedDeinit(
        _ deinitDef: LilaObjectDeinit?,
        ownerName: String,
        mangled: String,
        map: [String: LilaType],
        selfType: LilaType,
        ctx: CheckContext
    ) throws -> LilaObjectDeinit? {
        guard let deinitDef else { return nil }
        let oldPrefix = "\(ownerName).deinit.where"
        let newPrefix = "\(mangled).deinit.where"
        let b = try deinitDef.body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
        let w = try deinitDef.whereDecls.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
        return LilaObjectDeinit(
            annotations: deinitDef.annotations,
            body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix),
            whereDecls: rewriteWherePrefix(in: w, from: oldPrefix, to: newPrefix)
        )
    }

    private static func lowerMonomorphizedObjectMembers(
        subFields: [LilaObjectField],
        subInit: LilaObjectInit?,
        subDeinit: LilaObjectDeinit?,
        subMethodList: [LilaObjectMethod],
        subOperatorList: [LilaOperatorDecl],
        subStaticMethods: [String: LilaObjectMethod],
        subAssoc: [String: LilaType],
        objDef: CheckedObjectDef,
        baseName: String,
        args: [LilaType],
        type: LilaType,
        mangled: String,
        ctx: inout CheckContext
    ) throws -> MonomorphizedObjectMembers {
        var whereOwners = [baseName]
        whereOwners.append(contentsOf: collectObjectWhereOwners(in: args).filter { $0 != baseName })
        let objDefault = objDef.annotations.effectiveEffects(default: objDef.isSynchronized ? .contained : .unannotatedDefault)
        let objIsPure = objDef.annotations.isPure
        let isComptimeOnlyMono = containsComptimeOnlyType(type)
        return try withScopedWhereOwners(
            owners: whereOwners,
            definingScopeDepth: objDef.definingScopeDepth,
            ctx: &ctx
        ) { ctx in
            try ctx.withMonomorphizedBody { ctx -> MonomorphizedObjectMembers in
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
                if baseName.hasPrefix(LilaStdlibNames.parallelPipePrefix) {
                    ctx.callable.isInsideStdParallelPipeModule = true
                }
                if LilaStdlibNames.isDirectStdParallelSymbol(baseName) {
                    ctx.callable.isInsideStdParallelModule = true
                }

                let isLinkBearingContainer = ctx.program.env.stdlibCanonicalNames.contains(baseName)
                    && args.contains(where: { containsLinkPtr($0, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil })
                ctx.callable.isInsideIsolatedObject = objDef.isIsolated || isLinkBearingContainer
                ctx.callable.allowLinkInCurrentTypeDecl = objDef.isIsolated || isLinkBearingContainer

                let fieldsOut = try lowerMonomorphizedObjectFields(
                    subFields,
                    objDef: objDef,
                    baseName: baseName,
                    type: type,
                    mangled: mangled,
                    isLinkBearingContainer: isLinkBearingContainer,
                    ctx: &ctx
                )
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
                let initOut = try lowerMonomorphizedObjectInit(
                    subInit,
                    subFields: subFields,
                    objDef: objDef,
                    type: type,
                    mangled: mangled,
                    objDefault: objDefault,
                    objIsPure: objIsPure,
                    isLinkBearingContainer: isLinkBearingContainer,
                    ctx: &ctx
                )
                let deinitOut = try lowerMonomorphizedObjectDeinit(
                    subDeinit,
                    objDef: objDef,
                    type: type,
                    mangled: mangled,
                    objDefault: objDefault,
                    objIsPure: objIsPure,
                    isLinkBearingContainer: isLinkBearingContainer,
                    ctx: &ctx
                )
                let methodsOut = try lowerMonomorphizedObjectMethods(
                    subMethodList,
                    objDef: objDef,
                    baseName: baseName,
                    args: args,
                    type: type,
                    mangled: mangled,
                    objDefault: objDefault,
                    objIsPure: objIsPure,
                    isLinkBearingContainer: isLinkBearingContainer,
                    ctx: &ctx
                )
                let opMethodsOut = try lowerMonomorphizedObjectOperators(
                    subOperatorList,
                    objDef: objDef,
                    type: type,
                    mangled: mangled,
                    objDefault: objDefault,
                    objIsPure: objIsPure,
                    isLinkBearingContainer: isLinkBearingContainer,
                    ctx: &ctx
                )
                let staticConstantsOut = try lowerMonomorphizedStaticConstants(
                    subStaticMethods,
                    ownerDisplayName: objDef.name,
                    ownerLocalName: mangled,
                    typeIsPure: objIsPure,
                    ctx: &ctx
                )
                return MonomorphizedObjectMembers(
                    fields: fieldsOut,
                    initializer: initOut,
                    deinitDecl: deinitOut,
                    methods: methodsOut,
                    operatorMethods: opMethodsOut,
                    staticConstantMethods: staticConstantsOut
                )
            }
        }
    }

    private static func lowerMonomorphizedStaticConstants(
        _ staticMethods: [String: LilaObjectMethod],
        ownerDisplayName: String,
        ownerLocalName: String,
        typeIsPure: Bool,
        ctx: inout CheckContext
    ) throws -> [LilaObjectMethod] {
        var result: [LilaObjectMethod] = []
        for (_, method) in staticMethods.sorted(by: { $0.key < $1.key }) where method.isStaticConstant {
            let value = try checkStaticConstant(
                method: method,
                ownerName: ownerDisplayName,
                typeIsPure: typeIsPure,
                ctx: &ctx
            )
            result.append(LilaObjectMethod(
                annotations: method.annotations,
                visibility: method.visibility,
                receiverKind: .readOnly,
                name: method.name,
                params: [],
                returnType: ctx.program.env.eraseToRuntimeType(method.returnType),
                isSingleExprBody: true,
                body: [.returnStmt(value)],
                docComment: method.docComment,
                isStatic: true,
                isStaticConstant: true
            ))
        }
        return result
    }

    private static func lowerMonomorphizedObjectFields(
        _ subFields: [LilaObjectField],
        objDef: CheckedObjectDef,
        baseName: String,
        type: LilaType,
        mangled: String,
        isLinkBearingContainer: Bool,
        ctx: inout CheckContext
    ) throws -> [LilaObjectField] {
        let allowLocalHere = objDef.isLocal || objDef.typeParams.contains(where: \.allowsLocal)
        let skipsSyncPtrCheck = [LilaStdlibNames.array, LilaStdlibNames.fixedArray, LilaStdlibNames.moveSlice].contains(baseName)
        var fieldsOut: [LilaObjectField] = []
        for field in subFields {
            let pos: PointerTypePosition = allowLocalHere
                ? .localField(owner: type.descriptionName, name: field.name)
                : .field(owner: type.descriptionName, name: field.name)
            try validatePointerType(field.type, position: pos, isTake: false, ctx: ctx)
            if field.visibility == .isolated {
                try validateIsolatedFieldType(field.type, objectName: type.descriptionName, fieldName: field.name, isIsolatedObject: objDef.isIsolated, ctx: ctx)
            }
            if !skipsSyncPtrCheck,
               let syncHit = containsSyncPtr(field.type, ctx: ctx) {
                throw DiagnosticBuilder.cannotStoreSyncPtr(
                    kind: "object",
                    typeName: type.descriptionName,
                    memberKind: "field",
                    memberName: field.name,
                    syncHit: syncHit
                )
            }
            try ensureTypeReady(field.type, ctx: &ctx)
            let loweredDefault = try lowerMonomorphizedFieldDefault(
                for: field,
                objDef: objDef,
                type: type,
                mangled: mangled,
                isLinkBearingContainer: isLinkBearingContainer,
                ctx: &ctx
            )
            fieldsOut.append(LilaObjectField(
                visibility: field.visibility,
                isMutable: field.isMutable,
                name: field.name,
                type: ctx.program.env.eraseToRuntimeType(field.type),
                defaultValue: loweredDefault,
                allowedWarnings: field.allowedWarnings
            ))
        }
        return fieldsOut
    }

    private static func lowerMonomorphizedFieldDefault(
        for field: LilaObjectField,
        objDef: CheckedObjectDef,
        type: LilaType,
        mangled: String,
        isLinkBearingContainer: Bool,
        ctx: inout CheckContext
    ) throws -> LilaExpr? {
        guard let defaultExpr = field.defaultValue else { return nil }
        let fieldInitKey = "fieldInit:\(mangled).\(field.name)"
        ctx.callable.key = fieldInitKey
        ctx.callable.isInsideSyncContext = objDef.isSynchronized
        ctx.callable.syncObjectName = nil
        ctx.callable.objectType = nil
        ctx.callable.selfType = nil
        ctx.callable.selfMode = objDef.isIsolated ? .initializing : nil
        ctx.callable.isInsideIsolatedObject = objDef.isIsolated || isLinkBearingContainer
        ctx.callable.allowLinkInCurrentTypeDecl = objDef.isIsolated || isLinkBearingContainer
        ctx.callable.currentMethodVisibility = nil
        ctx.flow.initState = nil
        ctx.flow.activeLoopInitCheck = nil
        ctx.callable.isInStructDeinit = false
        ctx.callable.allowedEffects = objDef.isSynchronized ? .contained : .pure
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
        return finalDefault
    }

    private static func lowerMonomorphizedObjectInit(
        _ initDef: LilaObjectInit?,
        subFields: [LilaObjectField],
        objDef: CheckedObjectDef,
        type: LilaType,
        mangled: String,
        objDefault: LilaEffectSet,
        objIsPure: Bool,
        isLinkBearingContainer: Bool,
        ctx: inout CheckContext
    ) throws -> LilaObjectInit? {
        guard let initDef else { return nil }
        let initKey = "init:\(mangled)"
        let isDeferred = containsComptimeControlFlow(initDef.body) || containsComptimeControlFlow(initDef.whereDecls)
        let (loweredBody, finalInitState) = try ctx.withMonomorphizedBody(isDeferredComptimeTemplate: isDeferred) { ctx -> ([LilaStmt], InitDefiniteState?) in
            ctx.callable.key = initKey
            ctx.callable.isInsideSyncContext = objDef.isSynchronized
            ctx.callable.syncObjectName = objDef.isSynchronized ? mangled : nil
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
            ctx.callable.allowedEffects = objIsPure ? .pure : initDef.annotations.effectiveEffects(default: objDefault)
            let adaptsBase = objIsPure ? .pure : initDef.annotations.effectiveEffects(default: objDefault)
            let adaptsCollector = initDef.annotations.adaptsEffects
                ? LilaAdaptsEffectCollector(baseEffects: adaptsBase)
                : nil
            if let adaptsCollector {
                registerAdaptsCollectorForRecipe(
                    key: initKey,
                    baseEffects: adaptsBase,
                    params: initDef.params,
                    selfIsMutatingOrConsuming: false,
                    collector: adaptsCollector,
                    ctx: ctx
                )
            }
            ctx.callable.callerEffectsForReflect = ctx.callable.allowedEffects
            ctx.callable.usedEffects = .pure
            ctx.callable.invokedEffectAgnosticRequirement = false
            ctx.callable.violatesPurity = paramsHavePurityViolation(initDef.params, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
            configureAdaptsCallableContext(
                annotations: initDef.annotations,
                baseEffects: adaptsBase,
                collector: adaptsCollector,
                ctx: &ctx
            )
            if initDef.annotations.adaptsEffects { ctx.callable.allowedEffects = .all }
            let defaultInitFields = Set(subFields.filter { $0.defaultValue != nil }.map(\.name))
            if ctx.callable.isAdaptsScope { ctx.callable.isCheckingAdaptsDefaultExpression = true }
            try checkCallableParamDefaults(
                params: initDef.params,
                displayName: "\(type.descriptionName).init",
                ctx: &ctx
            )
            ctx.callable.isCheckingAdaptsDefaultExpression = false
            let initStateVal = InitDefiniteState(
                objectName: type.descriptionName,
                allFieldNames: subFields.map(\.name),
                definitelyInitialized: defaultInitFields,
                maybeAssignedLetFields: []
            )
            let result = try checkCallableBody(
                body: initDef.body,
                whereDecls: initDef.whereDecls,
                displayName: "\(type.descriptionName).init",
                params: initDef.params,
                returnType: .void,
                initState: initStateVal,
                selfMode: .initializing,
                ensureParamTypesReady: true,
                registerStrictnessParams: isDeferred,
                enforceReturn: false,
                ctx: &ctx
            )
            if let collector = adaptsCollector {
                let summary = computeAdaptsSummary(
                    baseEffects: adaptsBase,
                    collector: collector,
                    params: initDef.params,
                    selfIsMutatingOrConsuming: false,
                    ctx: ctx
                )
                finalizeAdaptsSummary(key: initKey, summary: summary, ctx: ctx)
            }
            if isDeferred {
                recordTemplateSpecializationStrictness(
                    templateKey: "objInit:\(objDef.name)",
                    displayName: "\(objDef.name).init",
                    annotations: initDef.annotations,
                    level: ctx.callable.strictness,
                    isSingleExprBody: false,
                    isExempt: false,
                    params: initDef.params,
                    paramUsage: ctx.callable.lastSpecializationParamUsage,
                    ctx: ctx
                )
            }
            return result
        }
        if !branchAlwaysExits(loweredBody), let missing = finalInitState?.firstUninitializedField() {
            throw LilaCompileError.uninitializedField(type: type.descriptionName, field: missing)
        }
        let erasedParams = eraseParamTypes(initDef.params, env: ctx.program.env)
        return LilaObjectInit(
            annotations: initDef.annotations,
            visibility: initDef.visibility,
            params: erasedParams,
            body: loweredBody
        )
    }

    private static func lowerMonomorphizedObjectDeinit(
        _ deinitDef: LilaObjectDeinit?,
        objDef: CheckedObjectDef,
        type: LilaType,
        mangled: String,
        objDefault: LilaEffectSet,
        objIsPure: Bool,
        isLinkBearingContainer: Bool,
        ctx: inout CheckContext
    ) throws -> LilaObjectDeinit? {
        guard let deinitDef else { return nil }
        let deinitKey = "deinit:\(mangled)"
        let isDeferred = containsComptimeControlFlow(deinitDef.body) || containsComptimeControlFlow(deinitDef.whereDecls)
        let loweredDeinitBody = try ctx.withMonomorphizedBody(isDeferredComptimeTemplate: isDeferred) { ctx -> [LilaStmt] in
            ctx.callable.key = deinitKey
            ctx.callable.isInsideSyncContext = false
            ctx.callable.syncObjectName = nil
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
            ctx.callable.allowedEffects = objIsPure ? .pure : deinitDef.annotations.effectiveEffects(default: objDefault)
            if objDef.name == LilaStdlibNames.pipeType, case .generic(_, let typeArgs) = type, let elem = typeArgs.first {
                ctx.callable.allowedEffects.formUnion(deinitEffects(of: elem, ctx: ctx))
            }
            ctx.callable.callerEffectsForReflect = ctx.callable.allowedEffects
            ctx.callable.usedEffects = .pure
            ctx.callable.invokedEffectAgnosticRequirement = false
            ctx.callable.violatesPurity = true
            let (body, _) = try checkCallableBody(
                body: deinitDef.body,
                whereDecls: deinitDef.whereDecls,
                displayName: "\(type.descriptionName).deinit",
                params: [],
                returnType: .void,
                selfMode: .deinitializing,
                registerStrictnessParams: false,
                enforceReturn: false,
                ctx: &ctx
            )
            if isDeferred {
                recordTemplateSpecializationStrictness(
                    templateKey: "objDeinit:\(objDef.name)",
                    displayName: "\(objDef.name).deinit",
                    annotations: deinitDef.annotations,
                    level: ctx.callable.strictness,
                    isSingleExprBody: false,
                    isExempt: false,
                    params: [],
                    paramUsage: [:],
                    ctx: ctx
                )
            }
            return body
        }
        return LilaObjectDeinit(annotations: deinitDef.annotations, body: loweredDeinitBody)
    }

    private static func lowerMonomorphizedObjectMethods(
        _ methods: [LilaObjectMethod],
        objDef: CheckedObjectDef,
        baseName: String,
        args: [LilaType],
        type: LilaType,
        mangled: String,
        objDefault: LilaEffectSet,
        objIsPure: Bool,
        isLinkBearingContainer: Bool,
        ctx: inout CheckContext
    ) throws -> [LilaObjectMethod] {
        let skipCopyMethodsForNonCopyable = skippedCopyMethodsForContainer(baseName: baseName, args: args, ctx: ctx)
        var methodsOut: [LilaObjectMethod] = []
        for m in methods {
            if !m.typeParams.isEmpty { continue }
            if skipCopyMethodsForNonCopyable.contains(m.name) {
                // The typechecker still exposes this signature for diagnostics via
                // `instantiatedObjects`, but it is not callable for this element type;
                // do not emit a runtime stub whose metadata may reference containers that
                // were intentionally never monomorphized (e.g. Slice<sync ptr>).
                continue
            }
            let methodKey = "method:\(mangled).\(m.name)"
            let isDeferred = containsComptimeControlFlow(m.body) || containsComptimeControlFlow(m.whereDecls)
            let methodDisplay = "\(type.descriptionName).\(m.name)"
            let loweredBody = try ctx.withMonomorphizedBody(isDeferredComptimeTemplate: isDeferred) { ctx -> [LilaStmt] in
                ctx.callable.key = methodKey
                ctx.callable.isInsideSyncContext = objDef.isSynchronized
                ctx.callable.syncObjectName = objDef.isSynchronized ? mangled : nil
                if objDef.isSynchronized {
                    try validateSynchronizedMethodNoBorrows(objectName: type.descriptionName, method: m, ctx: ctx)
                }
                ctx.callable.returnType = m.returnType
                ctx.callable.objectType = mangled
                ctx.callable.selfType = type
                ctx.callable.selfMode = m.isConsuming ? .consuming : (m.isMutating ? .mutating : .readOnly)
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
                ctx.callable.allowedEffects = objIsPure ? .pure : m.annotations.effectiveEffects(default: objDefault)
                let adaptsBase = objIsPure ? .pure : m.annotations.effectiveEffects(default: objDefault)
                let adaptsCollector = m.annotations.adaptsEffects
                    ? LilaAdaptsEffectCollector(baseEffects: adaptsBase)
                    : nil
                if let adaptsCollector {
                    registerAdaptsCollectorForRecipe(
                        key: methodKey,
                        baseEffects: adaptsBase,
                        params: m.params,
                        selfIsMutatingOrConsuming: m.isMutating || m.isConsuming,
                        collector: adaptsCollector,
                        ctx: ctx
                    )
                }
                if baseName == LilaStdlibNames.pipeType, let elem = args.first {
                    ctx.callable.allowedEffects.formUnion(deinitEffects(of: elem, ctx: ctx))
                }
                ctx.callable.callerEffectsForReflect = ctx.callable.allowedEffects
                ctx.callable.methodMutatedSelf = false
                ctx.callable.usedEffects = .pure
                ctx.callable.invokedEffectAgnosticRequirement = false
                ctx.callable.violatesPurity = m.isMutating || paramsHavePurityViolation(m.params, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
                configureAdaptsCallableContext(
                    annotations: m.annotations,
                    baseEffects: adaptsBase,
                    collector: adaptsCollector,
                    ctx: &ctx
                )
                if m.annotations.adaptsEffects { ctx.callable.allowedEffects = .all }
                try ensureTypeReady(m.returnType, ctx: &ctx)
                if ctx.callable.isAdaptsScope { ctx.callable.isCheckingAdaptsDefaultExpression = true }
                try checkCallableParamDefaults(
                    params: m.params,
                    displayName: methodDisplay,
                    allowObjectWhereScope: m.visibility == .isolated ? objDef.name : nil,
                    ctx: &ctx
                )
                ctx.callable.isCheckingAdaptsDefaultExpression = false
                let (body, _) = try checkCallableBody(
                    body: m.body,
                    whereDecls: m.whereDecls,
                    displayName: methodDisplay,
                    params: m.params,
                    returnType: m.returnType,
                    selfMode: ctx.callable.selfMode,
                    ensureParamTypesReady: true,
                    registerStrictnessParams: isDeferred,
                    definiteReturnDisplayName: methodDisplay,
                    ctx: &ctx
                )
                if let collector = adaptsCollector {
                    let summary = computeAdaptsSummary(
                        baseEffects: adaptsBase,
                        collector: collector,
                        params: m.params,
                        selfIsMutatingOrConsuming: m.isMutating || m.isConsuming,
                        ctx: ctx
                    )
                    finalizeAdaptsSummary(key: methodKey, summary: summary, ctx: ctx)
                }
                if isDeferred {
                    let reqMut = m.isMutating && typespecRequiresMutatingMethod(
                        conformances: objDef.conformances,
                        methodName: m.name,
                        selfType: type,
                        assocMap: allAssociatedTypes(for: type, ctx: ctx),
                        ctx: ctx
                    )
                    recordTemplateSpecializationStrictness(
                        templateKey: "objMethod:\(objDef.name).\(m.name)",
                        displayName: "\(objDef.name).\(m.name)",
                        annotations: m.annotations,
                        level: ctx.callable.strictness,
                        isSingleExprBody: false,
                        isExempt: false,
                        params: m.params,
                        paramUsage: ctx.callable.lastSpecializationParamUsage,
                        isMutatingMethod: m.isMutating,
                        objectName: objDef.name,
                        requiresMutatingViaTypespec: reqMut,
                        ctx: ctx
                    )
                }
                return body
            }
            let erasedParams = eraseParamTypes(m.params, env: ctx.program.env)
            methodsOut.append(LilaObjectMethod(
                annotations: m.annotations,
                visibility: m.visibility,
                receiverKind: m.receiverKind,
                name: m.name,
                params: erasedParams,
                returnType: ctx.program.env.eraseToRuntimeType(m.returnType),
                body: loweredBody
            ))
        }
        return methodsOut
    }

    private static func skippedCopyMethodsForContainer(
        baseName: String,
        args: [LilaType],
        ctx: CheckContext
    ) -> Set<String> {
        guard [LilaStdlibNames.array, LilaStdlibNames.fixedArray, LilaStdlibNames.slice, LilaStdlibNames.mutSlice, LilaStdlibNames.moveSlice].contains(baseName),
              let elemType = args.first else {
            return []
        }
        var skipped: Set<String> = []
        if isNonCopyable(elemType, ctx: ctx) {
            skipped.formUnion(["get", "tryGet", "first", "last", "clone", "appendAll", "toArray"])
        }
        if containsSyncPtr(elemType, ctx: ctx) != nil {
            if baseName == LilaStdlibNames.moveSlice {
                skipped.insert("consumeEachView")
            } else {
                skipped.formUnion(syncGatedContainerBorrowMethods)
            }
        }
        return skipped
    }

    private static func lowerMonomorphizedObjectOperators(
        _ operators: [LilaOperatorDecl],
        objDef: CheckedObjectDef,
        type: LilaType,
        mangled: String,
        objDefault: LilaEffectSet,
        objIsPure: Bool,
        isLinkBearingContainer: Bool,
        ctx: inout CheckContext
    ) throws -> [LilaObjectMethod] {
        var opMethodsOut: [LilaObjectMethod] = []
        for opDecl in operators {
            let opKey = "op:\(mangled).\(opDecl.op.mangledName)"
            let isDeferred = containsComptimeControlFlow(opDecl.body) || containsComptimeControlFlow(opDecl.whereDecls)
            let opDisplay = "\(type.descriptionName).operator \(opDecl.op.rawValue)"
            let loweredBody = try ctx.withMonomorphizedBody(isDeferredComptimeTemplate: isDeferred) { ctx -> [LilaStmt] in
                ctx.callable.key = opKey
                ctx.callable.isInsideSyncContext = false
                ctx.callable.syncObjectName = nil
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
                ctx.callable.allowedEffects = objIsPure ? .pure : opDecl.annotations.effectiveEffects(default: objDefault)
                let adaptsBase = objIsPure ? .pure : opDecl.annotations.effectiveEffects(default: objDefault)
                let adaptsCollector = opDecl.annotations.adaptsEffects
                    ? LilaAdaptsEffectCollector(baseEffects: adaptsBase)
                    : nil
                if let adaptsCollector {
                    registerAdaptsCollectorForRecipe(
                        key: opKey,
                        baseEffects: adaptsBase,
                        params: opDecl.params,
                        selfIsMutatingOrConsuming: false,
                        collector: adaptsCollector,
                        ctx: ctx
                    )
                }
                ctx.callable.callerEffectsForReflect = ctx.callable.allowedEffects
                ctx.callable.usedEffects = .pure
                ctx.callable.invokedEffectAgnosticRequirement = false
                ctx.callable.violatesPurity = paramsHavePurityViolation(opDecl.params, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
                configureAdaptsCallableContext(
                    annotations: opDecl.annotations,
                    baseEffects: adaptsBase,
                    collector: adaptsCollector,
                    ctx: &ctx
                )
                if opDecl.annotations.adaptsEffects { ctx.callable.allowedEffects = .all }
                try ensureTypeReady(opDecl.returnType, ctx: &ctx)
                let (body, _) = try checkCallableBody(
                    body: opDecl.body,
                    whereDecls: opDecl.whereDecls,
                    displayName: opDisplay,
                    params: opDecl.params,
                    returnType: opDecl.returnType,
                    ensureParamTypesReady: true,
                    registerStrictnessParams: isDeferred,
                    definiteReturnDisplayName: opDisplay,
                    ctx: &ctx
                )
                if let collector = adaptsCollector {
                    let summary = computeAdaptsSummary(
                        baseEffects: adaptsBase,
                        collector: collector,
                        params: opDecl.params,
                        selfIsMutatingOrConsuming: false,
                        ctx: ctx
                    )
                    finalizeAdaptsSummary(key: opKey, summary: summary, ctx: ctx)
                }
                if isDeferred {
                    recordTemplateSpecializationStrictness(
                        templateKey: "objOp:\(objDef.name).\(opDecl.op.mangledName)",
                        displayName: "\(objDef.name).operator \(opDecl.op.rawValue)",
                        annotations: opDecl.annotations,
                        level: ctx.callable.strictness,
                        isSingleExprBody: false,
                        isExempt: false,
                        params: opDecl.params,
                        paramUsage: ctx.callable.lastSpecializationParamUsage,
                        ctx: ctx
                    )
                }
                return body
            }
            opMethodsOut.append(lowerObjectOperatorToMethod(opDecl, selfType: type, env: ctx.program.env, checkedBody: loweredBody))
        }
        return opMethodsOut
    }

    private static func substituteStructFields(
        _ fields: [LilaStructField],
        map: [String: LilaType],
        selfType: LilaType,
        ctx: CheckContext
    ) throws -> [LilaStructField] {
        try fields.map {
            LilaStructField(name: $0.name, type: try substituteType($0.type, map: map, selfType: selfType, ctx: ctx))
        }
    }

    private static func substituteStructDeinitBody(
        _ body: [LilaStmt]?,
        map: [String: LilaType],
        selfType: LilaType,
        ctx: CheckContext
    ) throws -> [LilaStmt]? {
        try body.map { stmts in
            try stmts.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
        }
    }

    private static func substituteObjectFields(
        _ fields: [LilaObjectField],
        map: [String: LilaType],
        selfType: LilaType,
        ctx: CheckContext
    ) throws -> [LilaObjectField] {
        try fields.map { field in
            LilaObjectField(
                visibility: field.visibility,
                isMutable: field.isMutable,
                name: field.name,
                type: try substituteType(field.type, map: map, selfType: selfType, ctx: ctx),
                defaultValue: try field.defaultValue.map {
                    try substituteExpr($0, map: map, selfType: selfType, ctx: ctx)
                },
                docComment: field.docComment,
                allowedWarnings: field.allowedWarnings
            )
        }
    }

    private static func substituteUnionVariants(
        _ variants: [LilaUnionVariant],
        baseName: String,
        args: [LilaType],
        map: [String: LilaType],
        selfType: LilaType,
        ctx: CheckContext
    ) throws -> [LilaUnionVariant] {
        try variants.map { variant in
            if baseName == "Result", variant.name == "Ok",
               isVoidResultType(baseName: baseName, args: args, ctx: ctx) {
                return LilaUnionVariant(name: "Ok", fields: [])
            }
            return LilaUnionVariant(
                name: variant.name,
                fields: try substituteStructFields(variant.fields, map: map, selfType: selfType, ctx: ctx)
            )
        }
    }

    private static func substituteAssociatedTypes(
        _ associatedTypes: [String: LilaType],
        map: [String: LilaType],
        selfType: LilaType,
        ctx: CheckContext
    ) throws -> [String: LilaType] {
        var result: [String: LilaType] = [:]
        for (key, value) in associatedTypes.sorted(by: { $0.key < $1.key }) {
            result[key] = try substituteType(value, map: map, selfType: selfType, ctx: ctx)
        }
        return result
    }

    private static func isVoidResultType(baseName: String, args: [LilaType], ctx: CheckContext) -> Bool {
        guard baseName == "Result", args.count >= 1 else { return false }
        return args[0] == .void || ctx.program.env.eraseToRuntimeType(args[0]) == .void
    }

    private static func collectCustomTypeNames(_ type: LilaType, into names: inout Set<String>) {
        switch type {
        case .custom(let name):
            names.insert(name)
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .constant, .reflectDescriptor, .inferred,
             .pipeControlHandle, .pendingHandle:
            break
        case .generic(_, let args), .tuple(let args):
            for arg in args { collectCustomTypeNames(arg, into: &names) }
        case .buffer(let elem), .moveRoot(let elem), .channelHandle(let elem), .localComposite(let elem):
            collectCustomTypeNames(elem, into: &names)
        case .pointer(_, let pointee):
            collectCustomTypeNames(pointee, into: &names)
        case .associated(let base, _):
            collectCustomTypeNames(base, into: &names)
        case .function(let params, let ret, _),
             .erasedClosure(let params, let ret, _):
            for p in params { collectCustomTypeNames(p.type, into: &names) }
            collectCustomTypeNames(ret, into: &names)
        case .invocation(let ret, _), .threadHandle(let ret):
            collectCustomTypeNames(ret, into: &names)
        }
    }

    private static func alphaRenameCollidingMethodTypeParams(
        _ m: LilaObjectMethod,
        ownerMap: [String: LilaType],
        selfType: LilaType,
        ctx: CheckContext
    ) throws -> LilaObjectMethod {
        guard !m.typeParams.isEmpty else { return m }
        var reserved = Set<String>()
        for value in ownerMap.values {
            var names = Set<String>()
            collectCustomTypeNames(value, into: &names)
            reserved.formUnion(names)
        }
        var selfNames = Set<String>()
        collectCustomTypeNames(selfType, into: &selfNames)
        reserved.formUnion(selfNames)
        let methodNames = Set(m.typeParams.map(\.name))
        let collisions = methodNames.intersection(reserved)
        guard !collisions.isEmpty else { return m }
        var rename: [String: String] = [:]
        for name in collisions.sorted() {
            var fresh = "__LilaMethodTP_\(m.name)_\(name)"
            while reserved.contains(fresh) || methodNames.contains(fresh) {
                fresh += "_"
            }
            reserved.insert(fresh)
            rename[name] = fresh
        }
        let typeMap = rename.mapValues { LilaType.custom($0) }
        let subParams = try m.params.map { p in
            LilaParam(
                name: p.name,
                type: try substituteType(p.type, map: typeMap, selfType: selfType, ctx: ctx),
                isTake: p.isTake,
                isComptime: p.isComptime,
                isMutable: p.isMutable,
                defaultValue: try p.defaultValue.map {
                    try substituteExpr($0, map: typeMap, selfType: selfType, ctx: ctx)
                },
                isGenericTake: p.isGenericTake
            )
        }
        let subRet = try substituteType(m.returnType, map: typeMap, selfType: selfType, ctx: ctx)
        let subBody = try m.body.map {
            try substituteStmt($0, map: typeMap, selfType: selfType, ctx: ctx)
        }
        let subWhere = try m.whereDecls.map {
            try substituteStmt($0, map: typeMap, selfType: selfType, ctx: ctx)
        }
        let subTypeParams = try m.typeParams.map { tp -> LilaTypeParam in
            let newName = rename[tp.name] ?? tp.name
            switch tp.kind {
            case .type:
                return LilaTypeParam(
                    name: newName,
                    constraint: tp.constraint.map {
                        substituteTypespecExprRaw($0, map: typeMap, selfType: selfType)
                    },
                    kind: .type,
                    allowsLocal: tp.allowsLocal
                )
            case .comptimeValue(let t):
                return LilaTypeParam(
                    name: newName,
                    constraint: nil,
                    kind: .comptimeValue(try substituteType(t, map: typeMap, selfType: selfType, ctx: ctx))
                )
            case .comptimeFunction(let t):
                return LilaTypeParam(
                    name: newName,
                    constraint: nil,
                    kind: .comptimeFunction(try substituteType(t, map: typeMap, selfType: selfType, ctx: ctx))
                )
            }
        }
        return LilaObjectMethod(
            annotations: m.annotations,
            visibility: m.visibility,
            receiverKind: m.receiverKind,
            name: m.name,
            params: subParams,
            returnType: subRet,
            isSingleExprBody: m.isSingleExprBody,
            body: subBody,
            whereDecls: subWhere,
            docComment: m.docComment,
            isStatic: m.isStatic,
            isStaticConstant: m.isStaticConstant,
            typeParams: subTypeParams
        )
    }

    private static func substituteMonomorphizedMethod(
        _ m: LilaObjectMethod,
        ownerName: String,
        mangled: String,
        forceNonMutating: Bool,
        map: [String: LilaType],
        selfType: LilaType,
        ctx: CheckContext
    ) throws -> LilaObjectMethod {
        let m = try alphaRenameCollidingMethodTypeParams(m, ownerMap: map, selfType: selfType, ctx: ctx)
        let oldPrefix = "\(ownerName).\(m.name).where"
        let newPrefix = "\(mangled).\(m.name).where"
        let (subTypeParams, innerMap) = try substituteTypeParams(
            m.typeParams,
            map: map,
            selfType: selfType,
            ctx: ctx
        )
        let p = try m.params.map {
            LilaParam(
                name: $0.name,
                type: try substituteType($0.type, map: innerMap, selfType: selfType, ctx: ctx),
                isTake: $0.isTake,
                isComptime: $0.isComptime,
                isMutable: $0.isMutable,
                defaultValue: try $0.defaultValue.map { try substituteExpr($0, map: innerMap, selfType: selfType, ctx: ctx) },
                isGenericTake: $0.isTake && (containsAnyTypeParam($0.type, Set(innerMap.keys)) || isAbstractType($0.type, ctx: ctx))
            )
        }
        let ret = try substituteType(m.returnType, map: innerMap, selfType: selfType, ctx: ctx)
        let b = try m.body.map { try substituteStmt($0, map: innerMap, selfType: selfType, ctx: ctx) }
        let w = try m.whereDecls.map { try substituteStmt($0, map: innerMap, selfType: selfType, ctx: ctx) }
        return LilaObjectMethod(
            annotations: m.annotations,
            visibility: m.visibility,
            receiverKind: MethodReceiverKind.from(isMutating: forceNonMutating ? false : m.isMutating, isConsuming: m.isConsuming),
            name: m.name,
            params: p,
            returnType: ret,
            isSingleExprBody: m.isSingleExprBody,
            body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix),
            whereDecls: rewriteWherePrefix(in: w, from: oldPrefix, to: newPrefix),
            docComment: m.docComment,
            isStatic: m.isStatic,
            isStaticConstant: m.isStaticConstant,
            typeParams: subTypeParams
        )
    }

    private static func substituteMonomorphizedOperator(
        _ opDecl: LilaOperatorDecl,
        ownerName: String,
        mangled: String,
        map: [String: LilaType],
        selfType: LilaType,
        ctx: CheckContext
    ) throws -> LilaOperatorDecl {
        let oldPrefix = "\(ownerName).op_\(opDecl.op.mangledName).where"
        let newPrefix = "\(mangled).op_\(opDecl.op.mangledName).where"
        let p = try opDecl.params.map {
            LilaParam(
                name: $0.name,
                type: try substituteType($0.type, map: map, selfType: selfType, ctx: ctx),
                isTake: $0.isTake,
                isComptime: $0.isComptime,
                isMutable: $0.isMutable,
                isGenericTake: $0.isTake && (containsAnyTypeParam($0.type, Set(map.keys)) || isAbstractType($0.type, ctx: ctx))
            )
        }
        let ret = try substituteType(opDecl.returnType, map: map, selfType: selfType, ctx: ctx)
        let b = try opDecl.body.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
        let w = try opDecl.whereDecls.map { try substituteStmt($0, map: map, selfType: selfType, ctx: ctx) }
        return LilaOperatorDecl(
            annotations: opDecl.annotations,
            visibility: opDecl.visibility,
            op: opDecl.op,
            params: p,
            returnType: ret,
            isSingleExprBody: opDecl.isSingleExprBody,
            body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix),
            whereDecls: rewriteWherePrefix(in: w, from: oldPrefix, to: newPrefix),
            docComment: opDecl.docComment
        )
    }

    static func eraseParamTypes(_ params: [LilaParam], env: LilaTypeEnv) -> [LilaParam] {
        params.map {
            LilaParam(
                name: $0.name,
                type: env.eraseToRuntimeType($0.type),
                isTake: $0.isTake,
                isMutable: $0.isMutable,
                isGenericTake: $0.isGenericTake
            )
        }
    }

    static func typeParamAllowsVoid(_ tpName: String, in sig: CheckedFunctionSig) -> Bool {
        func allowsVoidInParam(_ type: LilaType) -> Bool {
            switch type {
            case .custom(let n):
                return n != tpName
            case .generic(_, let args):
                return args.allSatisfy { !containsAnyTypeParam($0, [tpName]) }
            case .tuple(let elements):
                return elements.allSatisfy { !containsAnyTypeParam($0, [tpName]) }
            case .buffer(let elem):
                return !containsAnyTypeParam(elem, [tpName])
            case .moveRoot(let elem):
                return !containsAnyTypeParam(elem, [tpName])
            case .channelHandle(let elem):
                return !containsAnyTypeParam(elem, [tpName])
            case .pointer(_, let pointee):
                if case .invocation(let ret, _) = pointee {
                    return allowsVoidInReturnOrContainer(ret)
                }
                if case .threadHandle(let ret) = pointee {
                    return allowsVoidInReturnOrContainer(ret)
                }
                return !containsAnyTypeParam(pointee, [tpName])
            case .associated(let base, _):
                return !containsAnyTypeParam(base, [tpName])
            case .function(let params, let ret, _),
                 .erasedClosure(let params, let ret, _):
                return params.allSatisfy { !containsAnyTypeParam($0.type, [tpName]) } && allowsVoidInReturnOrContainer(ret)
            case .invocation(let ret, _), .threadHandle(let ret):
                return allowsVoidInReturnOrContainer(ret)
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .constant(_), .reflectDescriptor(_),
                 .localComposite(_), .inferred, .pipeControlHandle, .pendingHandle:
                return true
            }
        }
        func allowsVoidInReturnOrContainer(_ type: LilaType) -> Bool {
            switch type {
            case .custom(let n):
                return n == tpName || !containsAnyTypeParam(type, [tpName])
            case .generic(_, let args):
                return args.allSatisfy { !containsAnyTypeParam($0, [tpName]) }
            case .tuple(let elements):
                return elements.allSatisfy { !containsAnyTypeParam($0, [tpName]) }
            case .buffer(let elem):
                return !containsAnyTypeParam(elem, [tpName])
            case .moveRoot(let elem):
                return !containsAnyTypeParam(elem, [tpName])
            case .channelHandle(let elem):
                return !containsAnyTypeParam(elem, [tpName])
            case .pointer(_, let pointee):
                if case .invocation(let ret, _) = pointee {
                    return allowsVoidInReturnOrContainer(ret)
                }
                if case .threadHandle(let ret) = pointee {
                    return allowsVoidInReturnOrContainer(ret)
                }
                return !containsAnyTypeParam(pointee, [tpName])
            case .associated(let base, _):
                return !containsAnyTypeParam(base, [tpName])
            case .function(let params, let ret, _),
                 .erasedClosure(let params, let ret, _):
                return params.allSatisfy { !containsAnyTypeParam($0.type, [tpName]) } && allowsVoidInReturnOrContainer(ret)
            case .invocation(let ret, _), .threadHandle(let ret):
                return allowsVoidInReturnOrContainer(ret)
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void,
                 .selfType, .constant(_), .reflectDescriptor(_), .inferred, .pipeControlHandle, .pendingHandle:
                return true
            case .localComposite(let inner):
                return !containsAnyTypeParam(inner, [tpName])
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
               (args[i] == .void || ctx.program.env.eraseToRuntimeType(args[i]) == .void) {
                throw LilaCompileError.typeMismatch(expected: "non-Void type", actual: "Void")
            }
            map[tp.name] = args[i]
        }
        let builtInSyncContainers: Set<String> = ["Optional", "Result", LilaStdlibNames.array, LilaStdlibNames.fixedArray]
        for (i, tp) in typeParams.enumerated() {
            try verifyGenericArg(tp, arg: args[i], map: map, ctx: ctx)
            guard case .type = tp.kind else { continue }
            if !tp.allowsLocal && containsLocalType(args[i], ctx: ctx) {
                if name.hasPrefix(LilaStdlibNames.channelsPrefix) {
                    let isLocalPointer: Bool = {
                        if case .pointer(let kind, _) = args[i] { return kind.isLocal }
                        return false
                    }()
                    let reason = isLocalPointer ? "local borrow" : "local view"
                    throw LilaCompileError.pointerError(
                        "type '\(args[i].descriptionName)' cannot cross threads: \(reason) cannot cross threads"
                    )
                }
                throw LilaCompileError.pointerError(
                    "local type '\(args[i].descriptionName)' cannot be passed to escapable-only type parameter '\(tp.name)' of '\(name)'"
                )
            }
            if tp.allowsLocal && !builtInSyncContainers.contains(name) && ctx.program.env.lookupObject(name) != nil,
               let syncHit = containsSyncPtr(args[i], ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "user-defined generic '\(name)' cannot instantiate '<local? \(tp.name)>' with '\(syncHit)'"
                )
            }
            if let constraint = tp.constraint {
                var subConstraint = substituteTypespecExprRaw(constraint, map: map, selfType: selfType)
                subConstraint = try resolveAssociatedTypesInConstraint(subConstraint, ctx: ctx)
                if !typeSatisfies(args[i], subConstraint, ctx: ctx) {
                    throw LilaCompileError.constraintNotSatisfied(
                        type: args[i].descriptionName,
                        constraint: subConstraint.descriptionName,
                        param: tp.name
                    )
                }
                var conformanceCtx = ctx
                try verifyAdaptsExplicitContractConformance(
                    type: args[i],
                    constraint: subConstraint,
                    ctx: &conformanceCtx
                )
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
        case .float32, .float64, .string, .bool, .void, .selfType,
             .custom(_), .generic(_, _), .tuple(_), .buffer(_), .moveRoot(_), .channelHandle(_), .pointer(_, _),
             .associated(_, _), .function(_, _, _), .erasedClosure(_, _, _), .invocation(_, _),
             .threadHandle(_), .constant(_), .reflectDescriptor(_),
             .localComposite(_), .inferred, .pipeControlHandle, .pendingHandle:
            return false
        }
    }

    /// Checks that one generic argument matches the category (and declared type) of its parameter.
    private static func verifyGenericArg(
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
            if case .constant(let value) = arg {
                switch value {
                case .int(let v):
                    guard integerConstant(v, fitsIn: declared) else {
                        throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: expectation, actual: arg.descriptionName)
                    }
                case .bool:
                    guard declared == .bool else {
                        throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: expectation, actual: arg.descriptionName)
                    }
                case .string:
                    guard declared == .string else {
                        throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: expectation, actual: arg.descriptionName)
                    }
                case .function:
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: expectation, actual: arg.descriptionName)
                }
            } else {
                guard let t = isAbstractComptime(arg), t == declared else {
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: expectation, actual: arg.descriptionName)
                }
            }

        case .comptimeFunction(let declared):
            let expected = substituteTypeRaw(declared, map: map, selfType: nil)
            let expectation = "a function of type \(expected.descriptionName)"
            if case .constant(.function(let fname)) = arg {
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
                    params: sig.params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                    returnType: sig.returnType,
                    effects: effectiveEffects(for: sig)
                )
                guard isTypeAssignable(actual, to: expected) else {
                    throw LilaCompileError.invalidComptimeArgument(
                        param: tp.name,
                        expected: expectation,
                        actual: "'\(fname)' of type \(actual.descriptionName)"
                    )
                }
            } else {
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
            if case .constant(.function(let n)) = t {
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
            } else if case .generic(_, let args) = t {
                if try !registerComptimeFunctions(in: args, ctx: &ctx) { return false }
            } else if let sig = t.functionSignature {
                if try !registerComptimeFunctions(in: sig.params.map(\.type) + [sig.returnType], ctx: &ctx) { return false }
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
        if case .custom(let name) = type {
            return ctx.program.env.lookupStruct(name)
        }
        guard case .generic(let baseName, let args) = type else { return nil }
        guard let stDef = ctx.program.env.lookupStruct(baseName), !stDef.typeParams.isEmpty else {
            return nil
        }
        if args.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
            try ensureTypeReady(type, ctx: &ctx)
            return ctx.program.env.instantiatedStructs[mangleType(type)]
        }
        if let cached = ctx.program.typeQueryMemo.abstractStruct(type, ctx: ctx) {
            return cached
        }
        let map = typeSubstitutionMap(typeParams: stDef.typeParams, args: args)
        let subFields = try substituteStructFields(stDef.fields, map: map, selfType: type, ctx: ctx)
        let subDeinitBody = try substituteStructDeinitBody(stDef.deinitBody, map: map, selfType: type, ctx: ctx)
        let projected = CheckedStructDef(
            isLocal: stDef.isLocal,
            name: stDef.name,
            typeParams: stDef.typeParams,
            conformances: stDef.conformances,
            fields: subFields,
            deinitBody: subDeinitBody,
            deinitEffects: stDef.deinitEffects,
            definingScopeDepth: stDef.definingScopeDepth,
            isIsolatedWhereType: stDef.isIsolatedWhereType
        )
        ctx.program.typeQueryMemo.storeAbstractStruct(projected, type: type, ctx: ctx)
        return projected
    }

    static func lookupCheckedObject(for type: LilaType, ctx: inout CheckContext) throws -> CheckedObjectDef? {
        if case .custom(let name) = type {
            return ctx.program.env.lookupObject(name)
        }
        guard case .generic(let baseName, let args) = type else { return nil }
        guard let objDef = ctx.program.env.lookupObject(baseName), !objDef.typeParams.isEmpty else {
            return nil
        }
        if args.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
            try ensureTypeReady(type, ctx: &ctx)
            return ctx.program.env.instantiatedObjects[mangleType(type)]
        }
        if let cached = ctx.program.typeQueryMemo.abstractObject(type, ctx: ctx) {
            return cached
        }
        var map = typeSubstitutionMap(typeParams: objDef.typeParams, args: args)
        map = withComptimeValueTypes(map, typeParams: objDef.typeParams)
        let subAssoc = try substituteAssociatedTypes(objDef.associatedTypes, map: map, selfType: type, ctx: ctx)
        let subFields = try substituteObjectFields(objDef.fields, map: map, selfType: type, ctx: ctx)
        let subInit = try substituteMonomorphizedInit(
            objDef.initializer,
            ownerName: objDef.name,
            mangled: objDef.name,
            map: map,
            selfType: type,
            ctx: ctx
        )
        let subDeinit = try substituteMonomorphizedDeinit(
            objDef.deinitDecl,
            ownerName: objDef.name,
            mangled: objDef.name,
            map: map,
            selfType: type,
            ctx: ctx
        )
        var subMethods: [String: LilaObjectMethod] = [:]
        let methodsToSubstitute = objDef.rawMethods.isEmpty
            ? objDef.methods.sorted(by: { $0.key < $1.key }).map(\.value)
            : objDef.rawMethods
        for m in methodsToSubstitute where !m.isStatic {
            let sm = try substituteMonomorphizedMethod(
                m,
                ownerName: objDef.name,
                mangled: objDef.name,
                forceNonMutating: false,
                map: map,
                selfType: type,
                ctx: ctx
            )
            subMethods[sm.name] = sm
        }
        var subStaticMethods: [String: LilaObjectMethod] = [:]
        for (name, m) in objDef.staticMethods.sorted(by: { $0.key < $1.key }) {
            let sm = try substituteMonomorphizedMethod(
                m,
                ownerName: objDef.name,
                mangled: objDef.name,
                forceNonMutating: false,
                map: map,
                selfType: type,
                ctx: ctx
            )
            subStaticMethods[name] = sm
        }
        var subOps: [OperatorKey: LilaOperatorDecl] = [:]
        let operatorsToSubstitute = objDef.rawOperators.isEmpty
            ? objDef.operators.values.sorted { lhs, rhs in
                if lhs.op.rawValue != rhs.op.rawValue {
                    return lhs.op.rawValue < rhs.op.rawValue
                }
                return lhs.params.count < rhs.params.count
            }
            : objDef.rawOperators
        for opDecl in operatorsToSubstitute {
            let sop = try substituteMonomorphizedOperator(
                opDecl,
                ownerName: objDef.name,
                mangled: objDef.name,
                map: map,
                selfType: type,
                ctx: ctx
            )
            subOps[OperatorKey(op: sop.op, arity: sop.params.count)] = sop
        }
        let projected = CheckedObjectDef(
            annotations: objDef.annotations,
            isLocal: objDef.isLocal,
            isSynchronized: objDef.isSynchronized,
            isIsolated: objDef.isIsolated,
            name: objDef.name,
            callGraphID: objDef.callGraphID,
            typeParams: objDef.typeParams,
            conformances: objDef.conformances,
            associatedTypes: subAssoc,
            fields: subFields,
            initializer: subInit,
            deinitDecl: subDeinit,
            methods: subMethods,
            staticMethods: subStaticMethods,
            operators: subOps,
            definingScopeDepth: objDef.definingScopeDepth
        )
        ctx.program.typeQueryMemo.storeAbstractObject(projected, type: type, ctx: ctx)
        return projected
    }

    static func lookupCheckedUnionInfo(
        for type: LilaType,
        ctx: inout CheckContext
    ) throws -> (def: CheckedUnionDef, baseName: String, runtimeName: String)? {
        if case .custom(let name) = type {
            guard let uDef = ctx.program.env.lookupUnion(name) else { return nil }
            return (uDef, uDef.name, uDef.name)
        }
        guard case .generic(let baseName, let args) = type else { return nil }
        guard let uDef = ctx.program.env.lookupUnion(baseName), !uDef.typeParams.isEmpty else {
            return nil
        }
        let mangled = mangleType(type)
        if args.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
            try ensureTypeReady(type, ctx: &ctx)
            guard let mono = ctx.program.env.instantiatedUnions[mangled] else { return nil }
            return (mono, baseName, mangled)
        }
        if let cached = ctx.program.typeQueryMemo.abstractUnion(type, ctx: ctx) {
            return (cached.def, cached.baseName, cached.runtimeName)
        }
        let map = typeSubstitutionMap(typeParams: uDef.typeParams, args: args)
        let subVariants = try substituteUnionVariants(
            uDef.variants,
            baseName: baseName,
            args: args,
            map: map,
            selfType: type,
            ctx: ctx
        )
        let subAssoc = try substituteAssociatedTypes(uDef.associatedTypes, map: map, selfType: type, ctx: ctx)
        let isResultVoidT = uDef.isBuiltIn && isVoidResultType(baseName: baseName, args: args, ctx: ctx)
        var subMethodMap: [String: LilaObjectMethod] = [:]
        for (mName, m) in uDef.methods.sorted(by: { $0.key < $1.key }) {
            if shouldSkipBuiltInUnionMethod(
                mName,
                uDef: uDef,
                baseName: baseName,
                args: args,
                isResultVoidT: isResultVoidT,
                ctx: ctx
            ) {
                continue
            }
            subMethodMap[mName] = try substituteMonomorphizedMethod(
                m,
                ownerName: uDef.name,
                mangled: uDef.name,
                forceNonMutating: true,
                map: map,
                selfType: type,
                ctx: ctx
            )
        }
        var subStaticMethods: [String: LilaObjectMethod] = [:]
        for (name, m) in uDef.staticMethods.sorted(by: { $0.key < $1.key }) {
            subStaticMethods[name] = try substituteMonomorphizedMethod(
                m,
                ownerName: uDef.name,
                mangled: uDef.name,
                forceNonMutating: true,
                map: map,
                selfType: type,
                ctx: ctx
            )
        }
        var subOpMap: [OperatorKey: LilaOperatorDecl] = [:]
        let operatorsToSubstitute = uDef.rawOperators.isEmpty
            ? uDef.operators.sorted { lhs, rhs in
                if lhs.key.op.rawValue != rhs.key.op.rawValue {
                    return lhs.key.op.rawValue < rhs.key.op.rawValue
                }
                return lhs.key.arity < rhs.key.arity
            }.map(\.value)
            : uDef.rawOperators
        for opDecl in operatorsToSubstitute {
            let sop = try substituteMonomorphizedOperator(
                opDecl,
                ownerName: uDef.name,
                mangled: uDef.name,
                map: map,
                selfType: type,
                ctx: ctx
            )
            subOpMap[OperatorKey(op: sop.op, arity: sop.params.count)] = sop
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
            staticMethods: subStaticMethods,
            operators: subOpMap,
            definingScopeDepth: uDef.definingScopeDepth,
            isBuiltIn: uDef.isBuiltIn,
            isIsolatedWhereType: uDef.isIsolatedWhereType
        )
        ctx.program.typeQueryMemo.storeAbstractUnion(
            LilaTypeQueryMemo.CheckedUnionInfoCacheEntry(def: abstractUnion, baseName: baseName, runtimeName: mangled),
            type: type,
            ctx: ctx
        )
        return (abstractUnion, baseName, mangled)
    }

    struct ArgInvocationMeta {
        var origin: InvocationOrigin?
        var isAbstract: Bool
        var containsLocal: Bool
        var provenance: TwoComponentProvenance = .empty
    }

    private static func unwrapTakesForDeferredEval(_ expr: LilaExpr) -> (expr: LilaExpr, movedVarName: String?) {
        if case .take(.variable(let varName)) = expr {
            return (.variable(varName), varName)
        }
        if case .convertPointer(let kind, let inner) = expr {
            let (unwrapped, moved) = unwrapTakesForDeferredEval(inner)
            return (.convertPointer(kind: kind, expr: unwrapped), moved)
        }
        return (expr, nil)
    }

    private static func pointerAccessString(_ kind: LilaPointerKind?) -> String {
        guard let kind else { return "value" }
        switch kind {
        case .single: return "single"
        case .multiple(isMutable: false): return "multiple"
        case .multiple(isMutable: true): return "isolated"
        case .sync: return "sync"
        case .local: return "local"
        }
    }

    private static func resolveGenericInvocationCall(
        callExpr: LilaExpr,
        subParams: [LilaParam],
        invMeta: [ArgInvocationMeta],
        ctx: inout CheckContext,
        argIsLocalTainted: inout Bool,
        invProvenance: inout [ProvenanceRoot],
        invCursorLocks: inout [ProvenanceRoot]
    ) throws -> ResolvedInvocationCall {
        let loweredArgs: [LilaCallArg]
        let targetCanonical: String
        if case .call(let monoName, let args) = callExpr {
            targetCanonical = monoName
            loweredArgs = args
        } else if case .genericCall(let name, _, let args) = callExpr {
            targetCanonical = name
            loweredArgs = args
        } else {
            // `checkGenericFunction*` only produces `.call`/`.genericCall`; fail loudly instead
            // of silently dropping arguments if that contract ever changes.
            throw LilaCompileError.invalidInvocation("generic call did not produce a lowered call expression")
        }
        for (i, meta) in invMeta.enumerated() {
            if meta.containsLocal { argIsLocalTainted = true }
            invProvenance.append(contentsOf: meta.provenance.inherited)
            invCursorLocks.append(contentsOf: meta.provenance.cursorLocks)
            if i < subParams.count && i < loweredArgs.count,
               let pk = subParams[i].type.pointerKind, pk.isLocal,
               let argPath = resolveAccessPath(for: loweredArgs[i].expr, ctx: ctx) {
                invProvenance.append(ProvenanceRoot(path: argPath, mode: pk.isMutable ? .exclusive : .read))
            }
        }
        return ResolvedInvocationCall(targetCanonical: targetCanonical, loweredArgs: loweredArgs)
    }

    private static func checkNonGenericInvocationArguments(
        rawArgs: [LilaCallArg],
        sig: CheckedFunctionSig,
        ctx: inout CheckContext
    ) throws -> ResolvedInvocationArguments {
        let defaultCtx = DefaultArgEvalContext.forFunction(sig)
        let slots = try resolveCallArguments(
            args: rawArgs,
            params: sig.params,
            callableName: sig.canonicalName,
            ctx: ctx
        )
        let fullArgs = slots.map(\.arg)
        var evalOrder: [Int] = []
        evalOrder.reserveCapacity(fullArgs.count)
        for i in 0..<fullArgs.count where !fullArgs[i].isDefault { evalOrder.append(i) }
        for i in 0..<fullArgs.count where fullArgs[i].isDefault { evalOrder.append(i) }
        var argIsLocalTainted = false
        var preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?] = Array(repeating: nil, count: fullArgs.count)
        var preCheckedProvenances: [TwoComponentProvenance] = Array(repeating: .empty, count: fullArgs.count)
        for i in evalOrder {
            let arg = fullArgs[i]
            let p = sig.params[i]
            let evalSlot: (inout CheckContext) throws -> ((LilaExpr, LilaType, IsolationOrigin?), TwoComponentProvenance, Bool) = { ctx in
                if arg.marker == .take {
                    try PureReadConditionValidator.forbidTake(ctx: ctx)
                }
                if arg.marker == .mut || p.type.pointerKind == .local(isMutable: true) || (p.isMutable && isLocalCompositeType(p.type, env: ctx.program.env)) {
                    try PureReadConditionValidator.forbidMutArgument(paramName: p.name, ctx: ctx)
                }
                let expectedArgT = expectedExprHint(for: p.type)
                ctx.lastExprProvenance = .empty
                let (cExpr, cType, cIso): (LilaExpr, LilaType, IsolationOrigin?)
                if arg.marker == .take && p.isTake && isMutableOptionalPlace(arg.expr, ctx: ctx) {
                    let (optExpr, optType) = try checkOptionalTake(targetExpr: arg.expr, expectedType: p.type, ctx: &ctx)
                    (cExpr, cType, cIso) = (optExpr, optType, nil)
                } else if arg.marker == .take {
                    let prevTake = ctx.isCheckingTakeCallArg
                    ctx.isCheckingTakeCallArg = true
                    defer { ctx.isCheckingTakeCallArg = prevTake }
                    (cExpr, cType, cIso) = try checkExprFull(arg.expr, expectedType: expectedArgT, ctx: &ctx)
                } else {
                    (cExpr, cType, cIso) = try checkExprFull(arg.expr, expectedType: expectedArgT, ctx: &ctx)
                }
                let cProv = ctx.lastExprProvenance
                let paramAcceptsLocal = p.type.pointerKind?.isLocal == true
                    || containsLocalType(p.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
                if !paramAcceptsLocal && containsLocalType(cType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    throw LilaCompileError.pointerError("local type '\(cType.descriptionName)' cannot be captured in an invocation")
                }
                if let origin = cIso {
                    throw LilaCompileError.isolationError(
                        "isolated data '\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to an invocation"
                    )
                }
                let tainted = ctx.lastExprContainsLocalAccess || paramAcceptsLocal || containsLocalType(cType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
                if p.isTake && arg.marker != .take && (isNonCopyable(cType, ctx: ctx) || isAbstractType(cType, ctx: ctx)) {
                    try PureReadConditionValidator.forbidTake(ctx: ctx)
                }
                return ((cExpr, cType, cIso), cProv, tainted)
            }
            let (checked, cProv, tainted) = arg.isDefault
                ? try withCalleeDefaultScope(defaultCtx, ctx: &ctx, evalSlot)
                : try evalSlot(&ctx)
            if tainted { argIsLocalTainted = true }
            preChecked[i] = checked
            preCheckedProvenances[i] = cProv
        }
        let (checkedArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
            fullArgs,
            params: sig.params,
            preChecked: preChecked,
            preCheckedProvenances: preCheckedProvenances,
            defaultContext: defaultCtx,
            ctx: &ctx
        )
        var invProvenance: [ProvenanceRoot] = []
        var invCursorLocks: [ProvenanceRoot] = []
        for (i, param) in sig.params.enumerated() {
            invProvenance.append(contentsOf: argProvenances[i].inherited)
            invCursorLocks.append(contentsOf: argProvenances[i].cursorLocks)
            if let pk = param.type.pointerKind, pk.isLocal,
               let argPath = resolveAccessPath(for: fullArgs[i].expr, ctx: ctx) {
                invProvenance.append(ProvenanceRoot(path: argPath, mode: pk.isMutable ? .exclusive : .read))
            } else if param.isMutable && containsLocalType(param.type, ctx: ctx),
                      let argPath = resolveAccessPath(for: fullArgs[i].expr, ctx: ctx) {
                invProvenance.append(ProvenanceRoot(path: argPath, mode: .exclusive))
            }
        }
        return ResolvedInvocationArguments(
            loweredArgs: checkedArgs,
            argIsLocalTainted: argIsLocalTainted,
            provenance: invProvenance,
            cursorLocks: invCursorLocks
        )
    }

    private static func isInvocationTargetCallableValue(
        _ inner: LilaExpr,
        ctx: CheckContext
    ) -> Bool {
        switch inner {
        case .callValue:
            return true
        case .call(let name, _):
            return ctx.pendingStatementWhereDecls[name] != nil
                || ctx.program.env.lookupVariable(name) != nil
        case .genericCall, .closureExpr:
            return false
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .numericConvert, .string, .boolean, .selfRef, .variable,
             .unary, .binary, .methodCall, .genericMethodCall, .qualifiedGenericCall, .functionRef, .methodReference, .qualifiedVariant,
             .variantCandidates, .constructUnion, .arrayLiteral, .unopenedArrayLiteral,
             .tupleLiteral, .subscriptAccess, .rangeExpr, .rangeSlice,
             .intrinsicCall, .constructBuffer, .constructObjectDirect,
             .memberAccess, .compileError, .reflectCall,
             .take, .mutBorrow, .allocPointer, .convertPointer, .invocation,
             .createInvocation, .tryExpr, .loweredClosure, .optionalTake, .comptimeExpr,
             .interpolatedString:
            return false
        }
    }

    private struct InvocationCapturedField {
        let name: String
        let semanticType: LilaType
        let erasedType: LilaType
        let initExpr: LilaExpr
        let isMutable: Bool
        let isDefault: Bool
        let callArgExpr: LilaExpr
        let callArgMarker: LilaArgMarker
        let isOwnedCapture: Bool
    }

    private static func synthesizeUnboxedInvocationStruct(
        structName: String,
        targetCanonical: String,
        targetField: InvocationCapturedField?,
        argFields: [InvocationCapturedField],
        resolvedRet: LilaType,
        fnEff: LilaEffectSet,
        isLocalStruct: Bool,
        provenance: TwoComponentProvenance,
        isTargetCallValue: Bool,
        targetTakesSelf: Bool,
        targetTier: CallableTier,
        invocationMethod: InvocationMethodBody? = nil,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType) {
        let allFields: [InvocationCapturedField] = (targetField.map { [$0] } ?? []) + argFields
        let takesSelf = !allFields.isEmpty
        let callFnName = "\(structName).__call"
        let selfParamName = "__closure_self"

        let semanticFields = allFields.map { LilaStructField(name: $0.name, type: $0.semanticType) }
        let erasedFields = allFields.map { LilaStructField(name: $0.name, type: $0.erasedType) }
        let captureFieldMutabilities = allFields.map(\.isMutable)

        let callAnnotations = LilaAnnotations(sideEffects: fnEff)
        let callableInfo = CheckedUnboxedCallableInfo(
            kind: .closure,
            tier: .once,
            callTargetCanonicalName: callFnName,
            takesSelf: takesSelf,
            params: [],
            returnType: resolvedRet,
            effects: fnEff,
            annotations: callAnnotations,
            captureFieldMutabilities: captureFieldMutabilities
        )
        let structDef = CheckedStructDef(
            isLocal: isLocalStruct,
            name: structName,
            typeParams: [],
            conformances: [],
            fields: semanticFields,
            deinitBody: nil,
            deinitEffects: .pure,
            definingScopeDepth: 0,
            callableInfo: callableInfo
        )
        ctx.program.env.instantiatedStructs[structName] = structDef

        let loweredStructDecl: LilaStmt = .structDecl(
            visibility: .private,
            isLocal: isLocalStruct,
            name: structName,
            typeParams: [],
            conformances: [],
            fields: erasedFields,
            deinitBody: nil
        )
        if ctx.callable.activeTypeParams.isEmpty {
            ctx.program.loweredTypeDeclsByCanonical[structName] = loweredStructDecl
            ctx.program.emittedMonoDeclsByDepth[0, default: []].append(loweredStructDecl)
        }

        var bodyCallArgs: [LilaCallArg] = []
        if isTargetCallValue, let tf = targetField {
            if targetTakesSelf {
                let targetRef: LilaExpr
                switch targetTier {
                case .call:
                    targetRef = .variable(tf.name)
                case .mut:
                    targetRef = .mutBorrow(.variable(tf.name))
                case .once:
                    targetRef = .take(.variable(tf.name))
                }
                bodyCallArgs.append(LilaCallArg(expr: targetRef))
            }
        }
        for af in argFields {
            bodyCallArgs.append(LilaCallArg(marker: af.callArgMarker, expr: af.callArgExpr))
        }
        let bodyCallExpr: LilaExpr
        if let invocationMethod, let tf = targetField {
            let receiverRef: LilaExpr
            switch invocationMethod.receiver {
            case .value:
                receiverRef = .variable(tf.name)
            case .take:
                receiverRef = .take(.variable(tf.name))
            case .mutBorrow:
                receiverRef = .mutBorrow(.variable(tf.name))
            }
            if let typeArgs = invocationMethod.typeArgs {
                bodyCallExpr = .genericMethodCall(
                    target: receiverRef,
                    method: invocationMethod.name,
                    typeArgs: typeArgs,
                    args: bodyCallArgs
                )
            } else {
                bodyCallExpr = .methodCall(target: receiverRef, method: invocationMethod.name, args: bodyCallArgs)
            }
        } else if targetCanonical.isEmpty, let tf = targetField {
            // Plain/erased function pointer target
            let calleeExpr: LilaExpr = (targetTier == .once) ? .take(.variable(tf.name)) : .variable(tf.name)
            bodyCallExpr = .callValue(callee: calleeExpr, args: bodyCallArgs)
        } else {
            bodyCallExpr = .call(name: targetCanonical, args: bodyCallArgs)
        }
        let callBody: [LilaStmt] = (resolvedRet == .void)
            ? [.expr(bodyCallExpr)]
            : [.returnStmt(bodyCallExpr)]

        let structType = LilaType.custom(structName)
        let callParams: [LilaParam] = takesSelf
            ? [LilaParam(name: selfParamName, type: structType, isTake: true)]
            : []
        let erasedReturn = ctx.program.env.eraseToRuntimeType(resolvedRet)
        let callSig = CheckedFunctionSig(
            annotations: callAnnotations,
            isComptime: false,
            canonicalName: callFnName,
            callGraphID: callFnName,
            typeParams: [],
            params: callParams,
            returnType: resolvedRet,
            isSingleExprBody: false,
            definingScopeDepth: 0
        )
        ctx.program.env.instantiatedFunctions[callFnName] = callSig
        let loweredFuncDecl: LilaStmt = .funcDecl(
            visibility: .private,
            annotations: callAnnotations,
            isComptime: false,
            name: callFnName,
            typeParams: [],
            params: callParams,
            returnType: erasedReturn,
            isSingleExprBody: false,
            body: callBody,
            whereDecls: []
        )
        if ctx.callable.activeTypeParams.isEmpty {
            ctx.program.loweredFuncDeclsByCanonical[callFnName] = loweredFuncDecl
            ctx.program.emittedMonoDeclsByDepth[0, default: []].append(loweredFuncDecl)
        }

        let ctorArgs = allFields.map {
            $0.isDefault ? LilaCallArg(expr: $0.initExpr, origin: .defaultArg) : LilaCallArg(expr: $0.initExpr)
        }
        ctx.lastExprInvocationOrigin = nil
        ctx.lastExprContainsLocalAccess = isLocalStruct
        ctx.lastExprIsAbstractComptimeInvocation = false
        ctx.lastExprProvenance = provenance
        return (.call(name: structName, args: ctorArgs), structType)
    }

    private static func checkInvocationCallableValueTarget(
        _ inner: LilaExpr,
        directErasedExp: (ret: LilaType, effects: LilaEffectSet)?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let rawCallee: LilaExpr
        let rawArgs: [LilaCallArg]
        switch inner {
        case .callValue(let callee, let args):
            rawCallee = callee
            rawArgs = args
        case .call(let name, let args):
            rawCallee = .variable(name)
            rawArgs = args
        case .genericCall, .closureExpr, .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64, .numericConvert, .string,
             .boolean, .selfRef, .variable, .unary, .binary, .methodCall, .genericMethodCall, .qualifiedGenericCall, .functionRef, .methodReference,
             .qualifiedVariant, .variantCandidates, .constructUnion, .arrayLiteral,
             .unopenedArrayLiteral, .tupleLiteral, .subscriptAccess, .rangeExpr, .rangeSlice,
             .intrinsicCall, .constructBuffer, .constructObjectDirect,
             .memberAccess, .compileError, .reflectCall, .take, .mutBorrow, .allocPointer,
             .convertPointer, .invocation, .createInvocation, .tryExpr, .loweredClosure,
             .optionalTake, .comptimeExpr, .interpolatedString:
            throw LilaCompileError.invalidInvocation("expected a callable target expression after 'invocation'")
        }

        let isExplicitTake: Bool
        let isFreshRvalue: Bool
        let calleeDisplay: String?
        switch rawCallee {
        case .take(let takenInner):
            isExplicitTake = true
            isFreshRvalue = false
            if case .variable(let vn) = takenInner { calleeDisplay = vn } else { calleeDisplay = nil }
        case .variable(let vn):
            isExplicitTake = false
            isFreshRvalue = false
            calleeDisplay = vn
        default:
            isExplicitTake = false
            isFreshRvalue = true
            calleeDisplay = nil
        }

        ctx.lastExprProvenance = .empty
        let (loweredCallee, calleeType, calleeIso) = try checkExprFull(rawCallee, expectedType: nil, ctx: &ctx)
        let calleeProv = ctx.lastExprProvenance
        if let origin = calleeIso {
            throw LilaCompileError.isolationError(
                "isolated value '\(origin.pathDescription)' cannot be captured as an invocation target"
            )
        }

        let baseType = calleeType.pointeeType ?? calleeType
        let targetCanonical: String
        let targetTakesSelf: Bool
        let targetTier: CallableTier
        let targetParams: [LilaParam]
        let resolvedRet: LilaType
        let fnEff: LilaEffectSet
        let isTargetCallValue: Bool

        if let info = unboxedCallableInfo(for: baseType, env: ctx.program.env) {
            if info.tier == .mut && !isExplicitTake && !isFreshRvalue {
                throw LilaCompileError.invalidInvocation(
                    "'CallableMut' target '\(calleeDisplay ?? "callable")' requires 'take' in 'invocation (take \(calleeDisplay ?? "cb"))(...)'"
                )
            }
            if info.tier == .once && !isExplicitTake && !isFreshRvalue {
                throw LilaCompileError.invalidInvocation(
                    "'CallableOnce' target '\(calleeDisplay ?? "callable")' requires 'take' in 'invocation (take \(calleeDisplay ?? "cb"))(...)'"
                )
            }
            if info.tier == .call && !isExplicitTake && !isFreshRvalue && isNonCopyable(calleeType, ctx: ctx) {
                throw LilaCompileError.invalidInvocation(
                    "non-copyable callable target '\(calleeDisplay ?? "callable")' requires 'take' in 'invocation (take \(calleeDisplay ?? "cb"))(...)'"
                )
            }
            if info.tier == .once && !isFreshRvalue {
                try PureReadConditionValidator.forbidTake(ctx: ctx)
            }
            targetCanonical = info.callTargetCanonicalName
            targetTakesSelf = info.takesSelf
            targetTier = info.tier
            targetParams = info.params.enumerated().map {
                LilaParam(name: "_\($0.offset)", type: $0.element.type, isTake: $0.element.isTake)
            }
            resolvedRet = info.returnType
            fnEff = info.effects
            isTargetCallValue = true
        } else if let sig = baseType.functionSignature {
            if case .pointer(.single(isMutable: false), .erasedClosure) = calleeType, !isExplicitTake && !isFreshRvalue {
                throw LilaCompileError.invalidInvocation(
                    "non-copyable erased closure '\(calleeDisplay ?? "callable")' requires 'take' in 'invocation (take \(calleeDisplay ?? "cb"))(...)'"
                )
            }
            targetCanonical = ""
            targetTakesSelf = false
            targetTier = .call
            targetParams = sig.params.enumerated().map {
                LilaParam(name: "_\($0.offset)", type: $0.element.type, isTake: $0.element.isTake)
            }
            resolvedRet = sig.returnType
            fnEff = sig.effects
            isTargetCallValue = false
        } else if case .pointer(.single(isMutable: false), .invocation(let invRet, let invEff)) = calleeType {
            if !isExplicitTake && !isFreshRvalue {
                throw LilaCompileError.invalidInvocation(
                    "invocation handle '\(calleeDisplay ?? "inv")' requires 'take' in 'invocation (take \(calleeDisplay ?? "inv"))(...)'"
                )
            }
            targetCanonical = ""
            targetTakesSelf = false
            targetTier = .once
            targetParams = []
            resolvedRet = invRet
            fnEff = invEff
            isTargetCallValue = false
        } else {
            throw LilaCompileError.invalidInvocation(
                "'\(calleeDisplay ?? formatUserCallableType(calleeType, env: ctx.program.env))' is not callable in an invocation"
            )
        }

        if let idx = rawArgs.firstIndex(where: { $0.label != nil }), let label = rawArgs[idx].label {
            throw attachCallArgSpan(
                .labeledArgumentOnFunctionValue(functionType: formatUserCallableType(calleeType, env: ctx.program.env), label: label),
                argIndex: idx,
                arg: rawArgs[idx],
                ctx: ctx
            )
        }
        let targetSig = CheckedFunctionSig(
            annotations: LilaAnnotations(sideEffects: fnEff),
            isComptime: false,
            canonicalName: targetCanonical,
            callGraphID: targetCanonical,
            typeParams: [],
            params: targetParams,
            returnType: resolvedRet,
            isSingleExprBody: false,
            definingScopeDepth: 0
        )
        let resolvedArgs = try checkNonGenericInvocationArguments(rawArgs: rawArgs, sig: targetSig, ctx: &ctx)
        if containsLocalType(resolvedRet, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            throw LilaCompileError.pointerError("local type '\(resolvedRet.descriptionName)' cannot be returned from an invocation")
        }

        let targetContainsLocal = containsLocalType(calleeType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
        let isLocalStruct = targetContainsLocal
            || resolvedArgs.argIsLocalTainted
            || targetParams.contains {
                $0.type.pointerKind?.isLocal == true
                    || containsLocalType($0.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
            }

        var argFields: [InvocationCapturedField] = []
        var argProvRoots: [ProvenanceRoot] = []
        argProvRoots.append(contentsOf: calleeProv.inherited)
        argProvRoots.append(contentsOf: resolvedArgs.provenance)
        var allCursorLocks = calleeProv.cursorLocks
        allCursorLocks.append(contentsOf: resolvedArgs.cursorLocks)
        var anyArgLocal = false

        for (i, arg) in resolvedArgs.loweredArgs.enumerated() {
            let p = targetParams[i]
            let rawArg = rawArgs[i]
            let field = makeInvocationArgField(
                index: i,
                param: p,
                loweredArg: arg,
                rawArgExpr: rawArg.expr,
                ctx: ctx
            )
            if field.semanticType.pointerKind?.isLocal == true
                || containsLocalType(field.semanticType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                anyArgLocal = true
                if let argPath = resolveAccessPath(for: rawArg.expr, ctx: ctx) {
                    let mode: BorrowLockMode = (field.semanticType.pointerKind?.isMutable == true) ? .exclusive : .read
                    argProvRoots.append(ProvenanceRoot(path: argPath, mode: mode))
                }
            }
            argFields.append(field)
        }

        let targetField: InvocationCapturedField?
        if isTargetCallValue && !targetTakesSelf {
            targetField = nil
        } else {
            targetField = InvocationCapturedField(
                name: "__target",
                semanticType: calleeType,
                erasedType: ctx.program.env.eraseToRuntimeType(calleeType),
                initExpr: loweredCallee,
                isMutable: targetTier == .mut,
                isDefault: false,
                callArgExpr: .variable("__target"),
                callArgMarker: .none,
                isOwnedCapture: true
            )
        }

        let finalLocal = isLocalStruct || anyArgLocal
        let structName = ctx.freshSyntheticName(for: LilaTypeChecker.syntheticUnboxedInvocationBaseName)
        let provenance = TwoComponentProvenance(
            inherited: mergeProvenanceRoots(argProvRoots),
            cursorLocks: mergeProvenanceRoots(allCursorLocks)
        )
        let (ctorExpr, structType) = try synthesizeUnboxedInvocationStruct(
            structName: structName,
            targetCanonical: targetCanonical,
            targetField: targetField,
            argFields: argFields,
            resolvedRet: resolvedRet,
            fnEff: fnEff,
            isLocalStruct: finalLocal,
            provenance: provenance,
            isTargetCallValue: isTargetCallValue,
            targetTakesSelf: targetTakesSelf,
            targetTier: targetTier,
            ctx: &ctx
        )

        if let erasedExp = directErasedExp {
            return try boxUnboxedCallableIntoErasedInvocation(
                loweredJob: ctorExpr,
                jobType: structType,
                jobIsLocal: finalLocal,
                expectedRet: erasedExp.ret,
                expectedEffects: erasedExp.effects,
                ctx: &ctx
            )
        }
        return (ctorExpr, structType, nil)
    }

    private static func makeInvocationArgField(
        index: Int,
        param: LilaParam,
        loweredArg: LilaCallArg,
        rawArgExpr: LilaExpr,
        ctx: CheckContext
    ) -> InvocationCapturedField {
        let fieldName = "__arg\(index)"
        let paramType = param.type
        let isLocalMutParam = (paramType.pointerKind == .local(isMutable: true))
            || (param.isMutable && isLocalCompositeType(paramType, env: ctx.program.env))
        let isLocalReadParam = (paramType.pointerKind == .local(isMutable: false))
        let isAutoBorrowAddressableNonCopyable = !param.isTake
            && !paramType.isPointer
            && isNonCopyable(paramType, ctx: ctx)
            && isAddressablePath(rawArgExpr, ctx: ctx)

        if isAutoBorrowAddressableNonCopyable {
            let viewType: LilaType = .pointer(.local(isMutable: false), paramType)
            // Keep the raw addressable expression; `lowerArgValue`/`lowerPointerTypedArg`
            // creates the local read-only borrow from the address without copying.
            return InvocationCapturedField(
                name: fieldName,
                semanticType: viewType,
                erasedType: ctx.program.env.eraseToRuntimeType(viewType),
                initExpr: loweredArg.expr,
                isMutable: false,
                isDefault: loweredArg.isDefault,
                callArgExpr: .variable(fieldName),
                callArgMarker: .none,
                isOwnedCapture: false
            )
        }

        var initExpr = loweredArg.expr
        if isLocalMutParam {
            if case .mutBorrow = initExpr {
                // already a mutable borrow
            } else {
                initExpr = .mutBorrow(initExpr)
            }
        }
        let isConsumedInCall = param.isTake || paramType.pointerKind?.isSingle == true
        let isOwned = isConsumedInCall || (!paramType.isPointer && isNonCopyable(paramType, ctx: ctx))
        let callArgExpr: LilaExpr = isConsumedInCall ? .take(.variable(fieldName)) : .variable(fieldName)
        let callArgMarker: LilaArgMarker = isLocalMutParam ? .mut : (param.isTake ? .take : .none)
        let semanticType = isLocalMutParam && paramType.pointerKind == nil
            ? .pointer(.local(isMutable: true), paramType)
            : paramType
        let isMutField = isLocalMutParam
        _ = isLocalReadParam
        return InvocationCapturedField(
            name: fieldName,
            semanticType: semanticType,
            erasedType: ctx.program.env.eraseToRuntimeType(semanticType),
            initExpr: initExpr,
            isMutable: isMutField,
            isDefault: loweredArg.isDefault,
            callArgExpr: callArgExpr,
            callArgMarker: callArgMarker,
            isOwnedCapture: isOwned
        )
    }

    static func boxUnboxedCallableIntoErasedInvocation(
        loweredJob: LilaExpr,
        jobType: LilaType,
        jobIsLocal: Bool,
        expectedRet: LilaType,
        expectedEffects: LilaEffectSet,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let boxDesc = "single const ptr Invocation<\(expectedRet.descriptionName)>"
        guard let info = unboxedCallableInfo(for: jobType, env: ctx.program.env) else {
            throw LilaCompileError.typeMismatch(expected: boxDesc, actual: formatUserCallableType(jobType, env: ctx.program.env))
        }
        guard info.params.isEmpty else {
            throw LilaCompileError.typeMismatch(expected: boxDesc, actual: formatUserCallableType(jobType, env: ctx.program.env))
        }
        guard isTypeAssignable(info.returnType, to: expectedRet) else {
            throw LilaCompileError.typeMismatch(expected: expectedRet.descriptionName, actual: info.returnType.descriptionName)
        }
        if jobIsLocal || containsLocalType(jobType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            throw LilaCompileError.pointerError("local callable '\(formatUserCallableType(jobType, env: ctx.program.env))' cannot be boxed into '\(boxDesc)'")
        }
        if let syncHit = containsSyncPtr(jobType, ctx: ctx) {
            throw LilaCompileError.closureError("sync-capturing callable ('\(syncHit)') cannot be boxed into '\(boxDesc)'")
        }
        if expectedEffects.isPure && !info.effects.isPure {
            throw LilaCompileError.pureViolation(
                reason: "cannot box impure callable into '@effects(Pure) \(boxDesc)'"
            )
        }
        if !info.effects.isSubset(of: expectedEffects) {
            throw LilaCompileError.sideEffectNotPermitted(
                operation: "boxing callable into '\(boxDesc)'",
                required: info.effects.names.joined(separator: ", "),
                allowed: expectedEffects.names.joined(separator: ", ")
            )
        }
        if let st = try? lookupCheckedStruct(for: jobType, ctx: &ctx) {
            try validateErasedBoxDeinitCeiling(
                fieldTypes: st.fields.map(\.type),
                boxEffects: expectedEffects,
                boxDesc: boxDesc,
                ctx: ctx
            )
        }
        let callArgs: [LilaExpr] = info.takesSelf ? [loweredJob] : []
        let resultType = LilaType.pointer(
            .single(isMutable: false),
            .invocation(returnType: expectedRet, effects: expectedEffects)
        )
        ctx.lastExprInvocationOrigin = nil
        ctx.lastExprContainsLocalAccess = false
        ctx.lastExprIsAbstractComptimeInvocation = false
        ctx.lastExprProvenance = .empty
        return (.createInvocation(functionName: info.callTargetCanonicalName, args: callArgs, movedVars: [], defaultArgIndices: []), resultType, nil)
    }

    private static func checkInvocationStaticMethodTarget(
        ownerTarget: LilaExpr,
        method: String,
        resolvedTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        directErasedExp: (ret: LilaType, effects: LilaEffectSet)?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)? {
        guard case .variable(let typeName) = ownerTarget,
              ctx.program.env.lookupVariable(typeName) == nil,
              let staticOwner = try resolveStaticOwner(ownerTarget, ctx: &ctx),
              let memberRes = try staticMember(method, in: staticOwner, ctx: ctx),
              !memberRes.method.isStaticConstant else {
            return nil
        }
        try requireStaticMemberAccess(memberRes.method, owner: staticOwner, ctx: ctx)
        let ownerType = staticOwner.ownerType ?? .custom(typeName)
        let ownerArgs: [LilaType] = staticOwner.baseTypeParams.map { tp in
            staticOwner.preboundTypeArgs[tp.name] ?? .custom(tp.name)
        }
        let methodArgs: [LilaType]
        if memberRes.method.typeParams.isEmpty {
            if let explicit = resolvedTypeArgs, !explicit.isEmpty {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: "\(typeName).\(method)",
                    expected: 0,
                    actual: explicit.count
                )
            }
            methodArgs = []
        } else {
            let prep = try prepareAbstractGenericMethodCall(
                method: memberRes.method,
                methodName: method,
                args: args,
                expectedType: nil,
                ownerType: ownerType,
                displayName: "\(typeName).\(method)",
                explicitTypeArgs: resolvedTypeArgs,
                ctx: &ctx
            )
            methodArgs = prep.abstractTypeArgs ?? []
        }
        let inner: LilaExpr
        if let defaultArgs = memberRes.defaultExplicitTypeArgs {
            inner = .genericCall(
                name: memberRes.functionCanonical,
                typeArgs: defaultArgs + methodArgs,
                args: args
            )
        } else {
            let allTypeArgs = ownerArgs + methodArgs
            if allTypeArgs.isEmpty {
                inner = .call(name: memberRes.functionCanonical, args: args)
            } else {
                inner = .genericCall(name: memberRes.functionCanonical, typeArgs: allTypeArgs, args: args)
            }
        }
        let expectedInvocation: LilaType? = directErasedExp.map {
            .pointer(.single(isMutable: false), .invocation(returnType: $0.ret, effects: $0.effects))
        }
        return try checkInvocationExpr(inner, expectedType: expectedInvocation, ctx: &ctx)
    }

    private static func checkInvocationMethodCall(
        target: LilaExpr,
        method: String,
        rawTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        directErasedExp: (ret: LilaType, effects: LilaEffectSet)?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let resolvedTypeArgs = try rawTypeArgs?.map {
            try resolveCallGenericArg($0, ctx: &ctx)
        }
        if let staticResult = try checkInvocationStaticMethodTarget(
            ownerTarget: target,
            method: method,
            resolvedTypeArgs: resolvedTypeArgs,
            args: args,
            directErasedExp: directErasedExp,
            ctx: &ctx
        ) {
            return staticResult
        }
        let box = InvocationMethodCaptureBox()
        _ = try checkMethodCallExpr(
            targetExpr: target,
            methodName: method,
            args: args,
            expectedType: nil,
            tryErrHint: nil,
            explicitMethodTypeArgs: resolvedTypeArgs,
            invocationCaptureBox: box,
            ctx: &ctx
        )
        guard let descriptor = box.descriptor else {
            throw LilaCompileError.invalidInvocation(
                "invocation target '\(method)' must resolve to an object or union method"
            )
        }
        let resolvedMethod = descriptor.method
        let receiverExpr = descriptor.receiverExpr
        if containsLocalType(resolvedMethod.returnType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            throw LilaCompileError.pointerError(
                "local type '\(resolvedMethod.returnType.descriptionName)' cannot be returned from an invocation"
            )
        }
        for param in resolvedMethod.params {
            if let linkHit = containsLinkPtr(param.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                throw LilaCompileError.isolationError(
                    "'link' pointer '\(linkHit)' cannot be captured in an invocation"
                )
            }
        }
        if let linkHit = containsLinkPtr(descriptor.rawTargetType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            throw LilaCompileError.isolationError(
                "'link' pointer '\(linkHit)' cannot be captured in an invocation"
            )
        }

        let rawTargetExpr = descriptor.rawTargetExpr
        let rawTargetType = descriptor.rawTargetType
        let unwrappedTargetType = descriptor.targetType
        var receiverField: InvocationCapturedField
        var receiverBody: InvocationMethodBodyReceiver = .value
        var receiverNeedsLocalBorrow = false

        if resolvedMethod.isConsuming {
            receiverField = InvocationCapturedField(
                name: "__target",
                semanticType: rawTargetType,
                erasedType: ctx.program.env.eraseToRuntimeType(rawTargetType),
                initExpr: receiverExpr,
                isMutable: false,
                isDefault: false,
                callArgExpr: .variable("__target"),
                callArgMarker: .take,
                isOwnedCapture: true
            )
            receiverBody = .take
        } else if resolvedMethod.isMutating {
            if rawTargetType.isPointer {
                receiverField = InvocationCapturedField(
                    name: "__target",
                    semanticType: rawTargetType,
                    erasedType: ctx.program.env.eraseToRuntimeType(rawTargetType),
                    initExpr: receiverExpr,
                    isMutable: false,
                    isDefault: false,
                    callArgExpr: .variable("__target"),
                    callArgMarker: .none,
                    isOwnedCapture: isNonCopyable(rawTargetType, ctx: ctx)
                )
                receiverBody = .value
            } else if isAddressablePath(rawTargetExpr, ctx: ctx) {
                let borrowedType: LilaType = .pointer(.local(isMutable: true), unwrappedTargetType)
                let borrowInit: LilaExpr
                if case .mutBorrow = receiverExpr {
                    borrowInit = receiverExpr
                } else {
                    borrowInit = .mutBorrow(receiverExpr)
                }
                receiverField = InvocationCapturedField(
                    name: "__target",
                    semanticType: borrowedType,
                    erasedType: ctx.program.env.eraseToRuntimeType(borrowedType),
                    initExpr: borrowInit,
                    isMutable: true,
                    isDefault: false,
                    callArgExpr: .variable("__target"),
                    callArgMarker: .none,
                    isOwnedCapture: false
                )
                receiverBody = .value
                receiverNeedsLocalBorrow = true
            } else {
                receiverField = InvocationCapturedField(
                    name: "__target",
                    semanticType: unwrappedTargetType,
                    erasedType: ctx.program.env.eraseToRuntimeType(unwrappedTargetType),
                    initExpr: receiverExpr,
                    isMutable: true,
                    isDefault: false,
                    callArgExpr: .variable("__target"),
                    callArgMarker: .none,
                    isOwnedCapture: isNonCopyable(unwrappedTargetType, ctx: ctx)
                )
                receiverBody = .mutBorrow
            }
        } else if rawTargetType.isPointer {
            receiverField = InvocationCapturedField(
                name: "__target",
                semanticType: rawTargetType,
                erasedType: ctx.program.env.eraseToRuntimeType(rawTargetType),
                initExpr: receiverExpr,
                isMutable: false,
                isDefault: false,
                callArgExpr: .variable("__target"),
                callArgMarker: .none,
                isOwnedCapture: isNonCopyable(rawTargetType, ctx: ctx)
            )
            receiverBody = .value
        } else if isNonCopyable(unwrappedTargetType, ctx: ctx) && isAddressablePath(rawTargetExpr, ctx: ctx) {
            let borrowedType: LilaType = .pointer(.local(isMutable: false), unwrappedTargetType)
            receiverField = InvocationCapturedField(
                name: "__target",
                semanticType: borrowedType,
                erasedType: ctx.program.env.eraseToRuntimeType(borrowedType),
                initExpr: receiverExpr,
                isMutable: false,
                isDefault: false,
                callArgExpr: .variable("__target"),
                callArgMarker: .none,
                isOwnedCapture: false
            )
            receiverBody = .value
            receiverNeedsLocalBorrow = true
        } else {
            let owned = isNonCopyable(unwrappedTargetType, ctx: ctx)
            receiverField = InvocationCapturedField(
                name: "__target",
                semanticType: unwrappedTargetType,
                erasedType: ctx.program.env.eraseToRuntimeType(unwrappedTargetType),
                initExpr: receiverExpr,
                isMutable: false,
                isDefault: false,
                callArgExpr: .variable("__target"),
                callArgMarker: .none,
                isOwnedCapture: owned
            )
            receiverBody = .value
        }

        var argFields: [InvocationCapturedField] = []
        var argProvRoots: [ProvenanceRoot] = []
        var allCursorLocks = descriptor.receiverProvenance.cursorLocks
        argProvRoots.append(contentsOf: descriptor.receiverProvenance.inherited)
        if receiverNeedsLocalBorrow,
           let path = descriptor.receiverPath ?? resolveAccessPath(for: rawTargetExpr, ctx: ctx) {
            argProvRoots.append(ProvenanceRoot(
                path: path,
                mode: resolvedMethod.isMutating ? .exclusive : .read
            ))
        }
        var anyArgLocal = receiverNeedsLocalBorrow
            || rawTargetType.pointerKind?.isLocal == true
            || containsLocalType(rawTargetType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
            || containsLocalType(unwrappedTargetType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
            || descriptor.isLocalOwner
        for (i, param) in resolvedMethod.params.enumerated() where i < descriptor.loweredArgs.count {
            let field = makeInvocationArgField(
                index: i,
                param: param,
                loweredArg: descriptor.loweredArgs[i],
                rawArgExpr: i < descriptor.rawArgExprs.count ? descriptor.rawArgExprs[i] : descriptor.loweredArgs[i].expr,
                ctx: ctx
            )
            if i < descriptor.argProvenances.count {
                argProvRoots.append(contentsOf: descriptor.argProvenances[i].inherited)
                allCursorLocks.append(contentsOf: descriptor.argProvenances[i].cursorLocks)
            }
            if field.semanticType.pointerKind?.isLocal == true
                || containsLocalType(field.semanticType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                anyArgLocal = true
                if i < descriptor.rawArgExprs.count,
                   let argPath = resolveAccessPath(for: descriptor.rawArgExprs[i], ctx: ctx) {
                    let mode: BorrowLockMode = (field.semanticType.pointerKind?.isMutable == true) ? .exclusive : .read
                    argProvRoots.append(ProvenanceRoot(path: argPath, mode: mode))
                }
            }
            argFields.append(field)
        }

        if ctx.callable.isPure {
            let ownedFields = [receiverField] + argFields
            for field in ownedFields where field.isOwnedCapture {
                try checkLocalValuePureDeinit(field.semanticType, context: "invocation capture '\(field.name)'", ctx: &ctx)
            }
        }

        let finalLocal = anyArgLocal
            || resolvedMethod.params.contains {
                $0.type.pointerKind?.isLocal == true
                    || containsLocalType($0.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
            }
        let structName = ctx.freshSyntheticName(for: LilaTypeChecker.syntheticUnboxedInvocationBaseName)
        let provenance = TwoComponentProvenance(
            inherited: mergeProvenanceRoots(argProvRoots),
            cursorLocks: mergeProvenanceRoots(allCursorLocks)
        )
        let (ctorExpr, structType) = try synthesizeUnboxedInvocationStruct(
            structName: structName,
            targetCanonical: "",
            targetField: receiverField,
            argFields: argFields,
            resolvedRet: resolvedMethod.returnType,
            fnEff: descriptor.effects,
            isLocalStruct: finalLocal,
            provenance: provenance,
            isTargetCallValue: false,
            targetTakesSelf: false,
            targetTier: .once,
            invocationMethod: InvocationMethodBody(
                name: descriptor.methodName,
                typeArgs: descriptor.genericTypeArgs,
                receiver: receiverBody
            ),
            ctx: &ctx
        )
        if let erasedExp = directErasedExp {
            return try boxUnboxedCallableIntoErasedInvocation(
                loweredJob: ctorExpr,
                jobType: structType,
                jobIsLocal: finalLocal,
                expectedRet: erasedExp.ret,
                expectedEffects: erasedExp.effects,
                ctx: &ctx
            )
        }
        ctx.lastExprProvenance = provenance
        ctx.lastExprContainsLocalAccess = finalLocal
        ctx.lastExprIsAbstractComptimeInvocation = false
        ctx.lastExprInvocationOrigin = nil
        return (ctorExpr, structType, nil)
    }

    static func checkInvocationExpr(
        _ inner: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let directErasedExp: (ret: LilaType, effects: LilaEffectSet)? = {
            guard let exp = expectedType else { return nil }
            if case .pointer(.single(isMutable: false), .invocation(let ret, let eff)) = exp {
                return (ret, eff)
            }
            if case .invocation(let ret, let eff) = exp {
                return (ret, eff)
            }
            return nil
        }()

        if isInvocationTargetCallableValue(inner, ctx: ctx) {
            return try checkInvocationCallableValueTarget(inner, directErasedExp: directErasedExp, ctx: &ctx)
        }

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
        case .methodCall(let target, let method, let args):
            return try checkInvocationMethodCall(
                target: target,
                method: method,
                rawTypeArgs: nil,
                args: args,
                directErasedExp: directErasedExp,
                ctx: &ctx
            )
        case .genericMethodCall(let target, let method, let typeArgs, let args):
            return try checkInvocationMethodCall(
                target: target,
                method: method,
                rawTypeArgs: typeArgs,
                args: args,
                directErasedExp: directErasedExp,
                ctx: &ctx
            )
        case .qualifiedGenericCall(let typeName, let rawOwnerTypeArgs, let method, let rawMethodTypeArgs, let args):
            let resolvedOwnerArgs = try rawOwnerTypeArgs.map { try resolveCallGenericArg($0, ctx: &ctx) }
            let resolvedMethodArgs = try rawMethodTypeArgs.map { try resolveCallGenericArg($0, ctx: &ctx) }
            guard let staticOwner = try resolveStaticOwner(
                .variable(typeName),
                rawTypeArgs: resolvedOwnerArgs,
                ctx: &ctx
            ), let memberRes = try staticMember(method, in: staticOwner, ctx: ctx),
                !memberRes.method.isStaticConstant else {
                throw LilaCompileError.invalidInvocation("'\(typeName).\(method)' is not a static function target")
            }
            try requireStaticMemberAccess(memberRes.method, owner: staticOwner, ctx: ctx)
            let ownerType = staticOwner.ownerType ?? .custom(typeName)
            let ownerArgs = staticOwner.baseTypeParams.isEmpty ? [] : resolvedOwnerArgs
            let methodArgs: [LilaType]
            if memberRes.method.typeParams.isEmpty {
                if !resolvedMethodArgs.isEmpty {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: "\(typeName).\(method)",
                        expected: 0,
                        actual: resolvedMethodArgs.count
                    )
                }
                methodArgs = []
            } else {
                let prep = try prepareAbstractGenericMethodCall(
                    method: memberRes.method,
                    methodName: method,
                    args: args,
                    expectedType: nil,
                    ownerType: ownerType,
                    displayName: "\(typeName).\(method)",
                    explicitTypeArgs: resolvedMethodArgs,
                    ctx: &ctx
                )
                methodArgs = prep.abstractTypeArgs ?? []
            }
            let inner: LilaExpr
            if let defaultArgs = memberRes.defaultExplicitTypeArgs {
                inner = .genericCall(
                    name: memberRes.functionCanonical,
                    typeArgs: defaultArgs + methodArgs,
                    args: args
                )
            } else {
                let allTypeArgs = ownerArgs + methodArgs
                if allTypeArgs.isEmpty {
                    inner = .call(name: memberRes.functionCanonical, args: args)
                } else {
                    inner = .genericCall(
                        name: memberRes.functionCanonical,
                        typeArgs: allTypeArgs,
                        args: args
                    )
                }
            }
            let expectedInvocation: LilaType? = directErasedExp.map {
                .pointer(.single(isMutable: false), .invocation(returnType: $0.ret, effects: $0.effects))
            }
            return try checkInvocationExpr(inner, expectedType: expectedInvocation, ctx: &ctx)
        case .closureExpr:
            throw LilaCompileError.invalidInvocation("expected a call expression after 'invocation'; wrap closure literal as '(fn [...] (...) = ...)(...)'")
        default:
            throw LilaCompileError.invalidInvocation("expected a callable target call after 'invocation'")
        }

        if let dot = fnName.lastIndex(of: ".") {
            let ownerName = String(fnName[..<dot])
            let memberName = String(fnName[fnName.index(after: dot)...])
            let resolvedExplicit: [LilaType]? = try rawExplicitTypeArgs?.map {
                try resolveCallGenericArg($0, ctx: &ctx)
            }
            if let staticResult = try checkInvocationStaticMethodTarget(
                ownerTarget: .variable(ownerName),
                method: memberName,
                resolvedTypeArgs: resolvedExplicit,
                args: rawArgs,
                directErasedExp: directErasedExp,
                ctx: &ctx
            ) {
                return staticResult
            }
        }

        let gfaMatch = ctx.program.env.lookupGenericFunctionAlias(fnName)
        let sigMatch = ctx.program.env.lookupFunctionOrAlias(fnName)
        guard let sig = gfaMatch?.targetFunction ?? sigMatch else {
            throw LilaCompileError.invalidInvocation("'\(fnName)' is not a named function")
        }
        guard !sig.isComptime else {
            throw LilaCompileError.invalidInvocation("compile-time function '\(fnName)' cannot be used in an invocation")
        }
        if sig.definingScopeDepth > 0,
           ctx.program.capturedNestedFunctionCanonicals.contains(sig.canonicalName) {
            throw LilaCompileError.invalidInvocation(
                "nested function '\(fnName)' is captured by another nested function and cannot be targeted by an invocation; call it directly or hoist it to module scope"
            )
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

        let expectedInvReturn: LilaType? = directErasedExp?.ret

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
            let resolved = try resolveGenericInvocationCall(
                callExpr: callExpr,
                subParams: subParams,
                invMeta: invMeta,
                ctx: &ctx,
                argIsLocalTainted: &argIsLocalTainted,
                invProvenance: &invProvenance,
                invCursorLocks: &invCursorLocks
            )
            targetCanonical = resolved.targetCanonical
            loweredArgs = resolved.loweredArgs
            resolvedParams = subParams
            resolvedRet = retType
        } else if sig.typeParams.isEmpty {
            if let typeArgs = resolvedExplicitTypeArgs {
                throw LilaCompileError.genericArgumentCountMismatch(name: fnName, expected: 0, actual: typeArgs.count)
            }
            let resolvedArgs = try checkNonGenericInvocationArguments(rawArgs: rawArgs, sig: sig, ctx: &ctx)
            loweredArgs = resolvedArgs.loweredArgs
            argIsLocalTainted = resolvedArgs.argIsLocalTainted
            invProvenance.append(contentsOf: resolvedArgs.provenance)
            invCursorLocks.append(contentsOf: resolvedArgs.cursorLocks)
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
            let resolved = try resolveGenericInvocationCall(
                callExpr: callExpr,
                subParams: subParams,
                invMeta: invMeta,
                ctx: &ctx,
                argIsLocalTainted: &argIsLocalTainted,
                invProvenance: &invProvenance,
                invCursorLocks: &invCursorLocks
            )
            targetCanonical = resolved.targetCanonical
            loweredArgs = resolved.loweredArgs
            resolvedParams = subParams
            resolvedRet = retType
        }

        for param in resolvedParams {
            if let linkHit = containsLinkPtr(param.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                throw LilaCompileError.isolationError(
                    "'link' pointer '\(linkHit)' cannot be captured in an invocation"
                )
            }
        }
        if containsLocalType(resolvedRet, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            throw LilaCompileError.pointerError("local type '\(resolvedRet.descriptionName)' cannot be returned from an invocation")
        }

        var fnEff: LilaEffectSet
        if sig.annotations.adaptsEffects,
           let summary = ctx.program.adaptsSummaries["func:\(targetCanonical)"] {
            fnEff = summary.effectiveEffects
        } else {
            fnEff = effectiveEffects(for: sig)
        }
        if LilaStdlibNames.channelReceiverTeardownFunctions.contains(sig.canonicalName),
           let firstParamType = resolvedParams.first?.type,
           let elemType = channelReceiverElementType(of: firstParamType, env: ctx.program.env) {
            fnEff.formUnion(deinitEffects(of: elemType, ctx: ctx))
        }
        if LilaStdlibNames.pipeCombinatorFunctions.contains(sig.canonicalName) {
            if let firstParamType = resolvedParams.first?.type {
                fnEff.formUnion(deinitEffects(of: firstParamType, ctx: ctx))
            }
            fnEff.formUnion(deinitEffects(of: resolvedRet, ctx: ctx))
        }

        if let erasedExp = directErasedExp {
            let containsLocal = argIsLocalTainted || resolvedParams.contains {
                $0.type.pointerKind?.isLocal == true || containsLocalType($0.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
            }
            let boxDesc = "single const ptr Invocation<\(erasedExp.ret.descriptionName)>"
            if containsLocal {
                throw LilaCompileError.pointerError("local invocation cannot be boxed into '\(boxDesc)'")
            }
            for p in resolvedParams {
                if let syncHit = containsSyncPtr(p.type, ctx: ctx) {
                    throw LilaCompileError.closureError("sync-capturing invocation ('\(syncHit)') cannot be boxed into '\(boxDesc)'")
                }
            }
            if erasedExp.effects.isPure && !fnEff.isPure {
                throw LilaCompileError.pureViolation(
                    reason: "cannot box impure invocation of '\(fnName)' into '@effects(Pure) \(boxDesc)'"
                )
            }
            if !fnEff.isSubset(of: erasedExp.effects) {
                throw LilaCompileError.sideEffectNotPermitted(
                    operation: "boxing invocation of '\(fnName)' into '\(boxDesc)'",
                    required: fnEff.names.joined(separator: ", "),
                    allowed: erasedExp.effects.names.joined(separator: ", ")
                )
            }
            let ownedFieldTypes = resolvedParams
                .filter { $0.isTake || $0.type.pointerKind?.isSingle == true }
                .map(\.type)
            try validateErasedBoxDeinitCeiling(
                fieldTypes: ownedFieldTypes,
                boxEffects: erasedExp.effects,
                boxDesc: boxDesc,
                ctx: ctx
            )

            let argDescs = resolvedParams.map { p in
                let pointerKind = p.type.pointerKind
                let isSinglePointer: Bool
                if case .single? = pointerKind { isSinglePointer = true } else { isSinglePointer = false }
                let access: String
                if p.isTake && (pointerKind == nil || p.isGenericTake) {
                    access = "take"
                } else if isSinglePointer {
                    access = p.isTake ? "single" : "value"
                } else {
                    access = pointerAccessString(pointerKind)
                }
                let paramIsMutable: Bool
                if isSinglePointer {
                    paramIsMutable = p.isTake && !p.isGenericTake && (pointerKind?.isMutable ?? false)
                } else {
                    paramIsMutable = (pointerKind?.isMutable ?? false) || p.isMutable
                }
                return InvocationArgDescriptor(
                    name: p.name,
                    type: p.type,
                    access: access,
                    isMutable: paramIsMutable,
                    isTransferred: p.isTake
                )
            }
            var capturedDeinitEff = LilaEffectSet.pure
            for p in resolvedParams where p.isTake || p.type.pointerKind?.isSingle == true {
                capturedDeinitEff.formUnion(deinitEffects(of: p.type, ctx: ctx))
            }
            let desc = InvocationDescriptor(
                targetCanonicalName: targetCanonical,
                targetDisplayName: fnName,
                args: argDescs,
                returnType: resolvedRet,
                annotations: sig.annotations,
                effectiveEffects: fnEff,
                containsLocalAccess: false,
                capturedDeinitEffects: capturedDeinitEff
            )
            var evalArgs: [LilaExpr] = []
            var movedVars: [LilaMovedArgInfo] = []
            var defaultArgIndices: [Int] = []
            for (i, arg) in loweredArgs.enumerated() {
                let (unwrapped, movedName) = unwrapTakesForDeferredEval(arg.expr)
                var deferredExpr = unwrapped
                if i < resolvedParams.count,
                   resolvedParams[i].isMutable || resolvedParams[i].type.pointerKind == .local(isMutable: true) {
                    var alreadyBorrow = false
                    if case .mutBorrow = deferredExpr { alreadyBorrow = true }
                    if !alreadyBorrow {
                        deferredExpr = .mutBorrow(deferredExpr)
                    }
                }
                evalArgs.append(deferredExpr)
                if let movedName {
                    movedVars.append(LilaMovedArgInfo(index: i, varName: movedName))
                }
                if arg.isDefault {
                    defaultArgIndices.append(i)
                }
            }
            ctx.lastExprInvocationOrigin = .unique(desc)
            ctx.lastExprContainsLocalAccess = false
            ctx.lastExprIsAbstractComptimeInvocation = false
            ctx.lastExprProvenance = .empty
            if ctx.callable.isPure {
                for p in resolvedParams {
                    try checkLocalValuePureDeinit(p.type, context: "invocation argument '\(p.name)'", ctx: &ctx)
                }
            }
            let resultType = LilaType.pointer(
                .single(isMutable: false),
                .invocation(returnType: resolvedRet, effects: fnEff)
            )
            return (.createInvocation(functionName: targetCanonical, args: evalArgs, movedVars: movedVars, defaultArgIndices: defaultArgIndices), resultType, nil)
        }

        // Default: desugar `invocation f(args...)` to unboxed `__LilaInvocation_N` (`CallableOnce() -> R`).
        var argFields: [InvocationCapturedField] = []
        var anyArgLocal = argIsLocalTainted
        for (i, arg) in loweredArgs.enumerated() {
            let p = resolvedParams[i]
            let rawExpr: LilaExpr = (i < rawArgs.count) ? rawArgs[i].expr : arg.expr
            let field = makeInvocationArgField(
                index: i,
                param: p,
                loweredArg: arg,
                rawArgExpr: rawExpr,
                ctx: ctx
            )
            if field.semanticType.pointerKind?.isLocal == true
                || containsLocalType(field.semanticType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                anyArgLocal = true
                if let argPath = resolveAccessPath(for: rawExpr, ctx: ctx) {
                    let mode: BorrowLockMode = (field.semanticType.pointerKind?.isMutable == true) ? .exclusive : .read
                    invProvenance.append(ProvenanceRoot(path: argPath, mode: mode))
                }
            }
            argFields.append(field)
        }

        if ctx.callable.isPure {
            for af in argFields where af.isOwnedCapture {
                try checkLocalValuePureDeinit(af.semanticType, context: "invocation argument '\(af.name)'", ctx: &ctx)
            }
        }

        let structName = ctx.freshSyntheticName(for: LilaTypeChecker.syntheticUnboxedInvocationBaseName)
        let provenance = TwoComponentProvenance(
            inherited: mergeProvenanceRoots(invProvenance),
            cursorLocks: mergeProvenanceRoots(invCursorLocks)
        )
        let (ctorExpr, structType) = try synthesizeUnboxedInvocationStruct(
            structName: structName,
            targetCanonical: targetCanonical,
            targetField: nil,
            argFields: argFields,
            resolvedRet: resolvedRet,
            fnEff: fnEff,
            isLocalStruct: anyArgLocal,
            provenance: provenance,
            isTargetCallValue: false,
            targetTakesSelf: false,
            targetTier: .call,
            ctx: &ctx
        )
        return (ctorExpr, structType, nil)
    }

}


