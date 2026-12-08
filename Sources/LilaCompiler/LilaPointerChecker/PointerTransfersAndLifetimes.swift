// PointerTransfersAndLifetimes.swift
//
// Pointer value transfers for bindings/assignments/returns, upward borrow
// provenance tracking, `@lifetime(...)` verification, and control-flow helpers.

import Foundation

extension LilaTypeChecker {
    // MARK: - Bindings, Assignments, and Returns

    static func checkAndLowerPointerValueTransfer(
        rawValueExpr: LilaExpr,
        loweredValue: LilaExpr,
        inferredType: LilaType,
        targetType: LilaType?,
        isMutableBinding: Bool,
        contextDesc: String,
        allowLocalFieldStore: Bool = false,
        allowLocalReturn: Bool = false,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, finalType: LilaType, localOrigin: AccessPath?) {
        ctx.program.strictness.consumeResultValueIfVariable(rawValueExpr, env: ctx.program.env)
        if case .selfRef = rawValueExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
            let ctxName = (ctx.callable.selfMode == .initializing) ? "init" : "deinit"
            throw LilaCompileError.pointerError(
                "'self' has local access only inside '\(ctxName)' and cannot escape into \(contextDesc)"
            )
        }

        // Explicit target type given (annotated var/let, reassignment, or function return)
        if let target = targetType {
            if case .pointer(let targetKind, let targetPointee) = target {
                if case .multiple(isMutable: true) = targetKind {
                    throw LilaCompileError.pointerError("'multiple mut ptr' is not permitted")
                }
                if case .sync(isMutable: false) = targetKind {
                    throw LilaCompileError.pointerError("'sync const ptr' is reserved and not yet supported; use 'sync mut ptr'")
                }
                if targetKind.isLocal {
                    if contextDesc.hasPrefix("assignment to "),
                       targetKind == .local(isMutable: false),
                       inferredType == target {
                        let origin = resolveAccessPath(for: rawValueExpr, ctx: ctx)
                        return (loweredValue, target, origin)
                    }
                    let isLocalVarInit = contextDesc.hasPrefix("variable ")
                    let isLocalVarStore = isLocalVarInit || contextDesc.hasPrefix("assignment to ")
                    if allowLocalFieldStore || allowLocalReturn || isLocalVarStore {
                        // Case A & B: Initializing `let v: view T := place` (1-level value -> view T or 2-level pointer -> view (ptr U))
                        if targetKind == .local(isMutable: false) && isLocalVarInit {
                            if targetPointee.isPointer, isTypeAssignable(inferredType, to: targetPointee) {
                                guard isAddressablePath(rawValueExpr, ctx: ctx) else {
                                    throw LilaCompileError.pointerError(
                                        "cannot form 'view' borrow from temporary expression in \(contextDesc)"
                                    )
                                }
                                if let syncHit = containsSyncPtr(inferredType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                                    throw LilaCompileError.pointerError(
                                        "cannot form 'view' borrow from type containing '\(syncHit)'"
                                    )
                                }
                                return (loweredValue, target, resolveAccessPath(for: rawValueExpr, ctx: ctx))
                            }
                            if !inferredType.isPointer {
                                guard isAddressablePath(rawValueExpr, ctx: ctx) else {
                                    throw LilaCompileError.pointerError(
                                        "cannot form 'view' borrow from temporary expression in \(contextDesc)"
                                    )
                                }
                                if isSynchronizedObjectType(inferredType, env: ctx.program.env) ||
                                   containsSyncPtr(inferredType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil {
                                    throw LilaCompileError.pointerError(
                                        "cannot form 'view' borrow from '\(inferredType.descriptionName)'"
                                    )
                                }
                                guard isTypeAssignable(inferredType, to: targetPointee) else {
                                    throw LilaCompileError.typeMismatch(expected: target.descriptionName, actual: inferredType.descriptionName)
                                }
                                return (loweredValue, target, resolveAccessPath(for: rawValueExpr, ctx: ctx))
                            }
                        }
                        guard case .pointer(let srcKind, let srcPointee) = inferredType else {
                            throw LilaCompileError.pointerError(
                                "cannot convert '\(inferredType.descriptionName)' to '\(target.descriptionName)' in \(contextDesc)"
                            )
                        }
                        if srcKind.isSync || containsSyncPtr(inferredType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil {
                            throw LilaCompileError.pointerError(
                                "cannot form '\(targetKind.modifierDescription)' borrow from '\(inferredType.descriptionName)'"
                            )
                        }
                        guard isTypeAssignable(srcPointee, to: targetPointee) else {
                            throw LilaCompileError.typeMismatch(expected: target.descriptionName, actual: inferredType.descriptionName)
                        }
                        if targetKind.isMutable && !srcKind.isMutable {
                            throw LilaCompileError.pointerError(
                                "cannot obtain '\(target.descriptionName)' from read-only '\(inferredType.descriptionName)'"
                            )
                        }
                        if !targetKind.isMutable, isAddressablePath(rawValueExpr, ctx: ctx) && srcKind == .local(isMutable: true) && (allowLocalFieldStore || allowLocalReturn) {
                            if case .variable(let vName) = rawValueExpr,
                               let (_, depth) = ctx.program.env.lookupVariableWithDepth(vName),
                               depth >= (ctx.callable.scopeDepth ?? 1) {
                                ctx.flow.movedVariables.insert(VarKey(scopeDepth: depth, name: vName))
                            }
                        }
                        if targetKind.isMutable && isAddressablePath(rawValueExpr, ctx: ctx) && (isNonCopyable(inferredType, ctx: ctx) || srcKind.isMutable) {
                            if allowLocalFieldStore || allowLocalReturn,
                               case .variable(let vName) = rawValueExpr,
                               let (_, depth) = ctx.program.env.lookupVariableWithDepth(vName),
                               depth >= (ctx.callable.scopeDepth ?? 1) {
                                ctx.flow.movedVariables.insert(VarKey(scopeDepth: depth, name: vName))
                            } else if !isLocalVarStore {
                                throw LilaCompileError.pointerError(
                                    "cannot copy mutable borrow '\(inferredType.descriptionName)' into \(contextDesc)"
                                )
                            }
                        }
                        let origin = resolveAccessPath(for: rawValueExpr, ctx: ctx)
                        if srcKind == targetKind {
                            return (loweredValue, target, origin)
                        }
                        return (.convertPointer(kind: targetKind, expr: loweredValue), target, origin)
                    }
                    throw LilaCompileError.pointerError(
                        "borrow type '\(target.descriptionName)' is not allowed in \(contextDesc)"
                    )
                }

                // Case 1: RHS is already a pointer
                if case .pointer(let srcKind, let srcPointee) = inferredType {
                    guard isTypeAssignable(srcPointee, to: targetPointee) else {
                        throw LilaCompileError.typeMismatch(expected: target.descriptionName, actual: inferredType.descriptionName)
                    }
                    if srcKind.isLocal {
                        throw LilaCompileError.pointerError(
                            "borrow '\(inferredType.descriptionName)' cannot escape into \(contextDesc)"
                        )
                    }

                    func resolveSingleTransfer(forMultiple: Bool = false) throws -> LilaExpr {
                        if case .take = loweredValue {
                            return loweredValue
                        }
                        if case .variable(let vName) = rawValueExpr {
                            if let (_, depth) = ctx.program.env.lookupVariableWithDepth(vName),
                               depth >= (ctx.callable.scopeDepth ?? 1),
                               (contextDesc == "__bufSet" || ctx.flow.bufTakeVariables.contains(VarKey(scopeDepth: depth, name: vName))) {
                                ctx.flow.movedVariables.insert(VarKey(scopeDepth: depth, name: vName))
                                return .take(.variable(vName))
                            }
                            let msg = forMultiple
                                ? "cannot share single pointer '\(vName)' without 'take'; use 'take \(vName)' to promote to '\(target.descriptionName)'"
                                : "cannot copy single pointer '\(vName)'; use 'take \(vName)' to transfer ownership"
                            throw LilaCompileError.pointerError(msg)
                        }
                        if isAddressablePath(rawValueExpr, ctx: ctx) {
                            throw LilaCompileError.pointerError(
                                "cannot move out of non-Optional field without 'take' or wrapping in 'Optional<...>'"
                            )
                        }
                        return loweredValue
                    }

                    switch (srcKind, targetKind) {
                    case (.single(let srcMut), .single(let dstMut)):
                        if dstMut && !srcMut {
                            throw LilaCompileError.pointerError(
                                "cannot obtain '\(target.descriptionName)' from read-only '\(inferredType.descriptionName)'"
                            )
                        }
                        if !dstMut,
                           let offending = containsSyncPtr(targetPointee, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                            throw LilaCompileError.pointerError(
                                "'\(target.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
                            )
                        }
                        let transferred = try resolveSingleTransfer()
                        if srcMut && !dstMut {
                            return (.convertPointer(kind: targetKind, expr: transferred), target, nil)
                        }
                        return (transferred, target, nil)

                    case (.single, .multiple(isMutable: false)):
                        let transferred = try resolveSingleTransfer(forMultiple: true)
                        try validateMultiplePtrResourceBoundary(pointee: targetPointee, pointerType: target, ctx: ctx)
                        return (.convertPointer(kind: targetKind, expr: transferred), target, nil)

                    case (.multiple, .single):
                        throw LilaCompileError.pointerError(
                            "cannot convert '\(inferredType.descriptionName)' to '\(target.descriptionName)'"
                        )

                    case (.multiple(isMutable: false), .multiple(isMutable: false)):
                        return (loweredValue, target, nil)

                    case (.sync(isMutable: true), .sync(isMutable: true)):
                        return (loweredValue, target, nil)

                    case (.isolated, .isolated):
                        guard ctx.callable.isolatedObjectName != nil || ctx.callable.isCheckingConfinedGenericContainer || !ctx.callable.activeTypeParams.isEmpty else {
                            throw LilaCompileError.isolationError(
                                "'isolated ptr' cannot be used outside an 'isolated object'"
                            )
                        }
                        return (loweredValue, target, nil)

                    case (.single(let srcMut), .isolated):
                        guard ctx.callable.isolatedObjectName != nil || ctx.callable.isCheckingConfinedGenericContainer || !ctx.callable.activeTypeParams.isEmpty else {
                            throw LilaCompileError.isolationError(
                                "'isolated ptr' cannot be used outside an 'isolated object'"
                            )
                        }
                        guard srcMut else {
                            throw LilaCompileError.pointerError(
                                "cannot absorb read-only '\(inferredType.descriptionName)' into '\(target.descriptionName)'; absorption requires 'single mut ptr'"
                            )
                        }
                        let transferred = try resolveSingleTransfer()
                        try validateIsolatedPtrPointee(targetPointee, ctx: ctx)
                        return (.convertPointer(kind: .isolated, expr: transferred), target, nil)

                    case (.isolated, .single), (.isolated, .multiple):
                        throw LilaCompileError.pointerError(
                            "cannot convert '\(inferredType.descriptionName)' to '\(target.descriptionName)'; absorption into an isolated object is one-way"
                        )

                    default:
                        throw LilaCompileError.pointerError(
                            "cannot convert '\(inferredType.descriptionName)' to '\(target.descriptionName)'"
                        )
                    }
                }

                if ctx.program.env.isImmediateNewtypeConversion(from: inferredType, to: target) {
                    try checkImplicitNewtypeConversion(from: inferredType, to: target, ctx: &ctx)
                    let (finalExpr, _, localOrigin) = try checkAndLowerPointerValueTransfer(
                        rawValueExpr: rawValueExpr,
                        loweredValue: loweredValue,
                        inferredType: ctx.program.env.eraseToRuntimeType(inferredType),
                        targetType: target,
                        isMutableBinding: isMutableBinding,
                        contextDesc: contextDesc,
                        ctx: &ctx
                    )
                    return (finalExpr, target, localOrigin)
                }

                // Case 2: RHS is an ordinary value — allowed ONLY if fresh
                if !isTypeAssignable(inferredType, to: targetPointee) {
                    if ctx.program.env.isImmediateNewtypeConversion(from: inferredType, to: targetPointee) {
                        try checkImplicitNewtypeConversion(from: inferredType, to: targetPointee, ctx: &ctx)
                    } else {
                        throw LilaCompileError.typeMismatch(expected: target.descriptionName, actual: inferredType.descriptionName)
                    }
                }
                if targetKind.isSync {
                    throw LilaCompileError.pointerError(
                        "cannot implicitly create '\(target.descriptionName)' from '\(inferredType.descriptionName)'; instantiate the synchronized object directly"
                    )
                }
                if isAddressablePath(rawValueExpr, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        "cannot implicitly create persistent pointer '\(target.descriptionName)' from existing ordinary value"
                    )
                }
                if case .single(isMutable: false) = targetKind,
                   let offending = containsSyncPtr(targetPointee, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    throw LilaCompileError.pointerError(
                        "'\(target.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
                    )
                }
                if case .multiple = targetKind {
                    try validateMultiplePtrResourceBoundary(pointee: targetPointee, pointerType: target, ctx: ctx)
                }
                if case .isolated = targetKind {
                    guard ctx.callable.isolatedObjectName != nil || ctx.callable.isCheckingConfinedGenericContainer || !ctx.callable.activeTypeParams.isEmpty else {
                        throw LilaCompileError.isolationError(
                            "'isolated ptr' cannot be allocated outside an 'isolated object'"
                        )
                    }
                    try validateIsolatedPtrPointee(targetPointee, ctx: ctx)
                }
                return (.allocPointer(kind: targetKind, value: loweredValue), target, nil)
            }

            // Target is non-pointer type
            if ctx.program.env.isImmediateNewtypeConversion(from: inferredType, to: target) {
                try checkImplicitNewtypeConversion(from: inferredType, to: target, ctx: &ctx)
                let (finalExpr, _, localOrigin) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: rawValueExpr,
                    loweredValue: loweredValue,
                    inferredType: ctx.program.env.eraseToRuntimeType(inferredType),
                    targetType: ctx.program.env.eraseToRuntimeType(target),
                    isMutableBinding: isMutableBinding,
                    contextDesc: contextDesc,
                    ctx: &ctx
                )
                return (finalExpr, target, localOrigin)
            }

            if case .pointer(let srcKind, let srcPointee) = inferredType {
                if srcKind.isLocal {
                    throw LilaCompileError.pointerError(
                        "borrow '\(inferredType.descriptionName)' cannot escape into \(contextDesc)"
                    )
                }
                if isTypeAssignable(srcPointee, to: target) {
                    throw LilaCompileError.pointerError(
                        "cannot convert pointer '\(inferredType.descriptionName)' to value type '\(target.descriptionName)'"
                    )
                }
                throw LilaCompileError.typeMismatch(expected: target.descriptionName, actual: inferredType.descriptionName)
            }

            guard isTypeAssignable(inferredType, to: target) else {
                throw LilaCompileError.typeMismatch(expected: target.descriptionName, actual: inferredType.descriptionName)
            }
            if isAddressablePath(rawValueExpr, ctx: ctx) && isNonCopyable(inferredType, ctx: ctx) {
                let isPermittedReturnOrBuf = (contextDesc == "__bufSet")
                    || (allowLocalReturn && contextDesc == "return statement"
                        && (ctx.callable.isInsideStdlib || containsLocalType(target, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)))
                if isPermittedReturnOrBuf,
                   case .variable(let vName) = rawValueExpr,
                   let (_, depth) = ctx.program.env.lookupVariableWithDepth(vName),
                   depth >= (ctx.callable.scopeDepth ?? 1) {
                    ctx.flow.movedVariables.insert(VarKey(scopeDepth: depth, name: vName))
                    return (contextDesc == "__bufSet" ? .take(.variable(vName)) : loweredValue, target, nil)
                }
                throw LilaCompileError.pointerError(
                    "cannot move or copy non-copyable value of type '\(inferredType.descriptionName)'; wrap it in 'single const ptr' or 'single mut ptr' and move with 'take'"
                )
            }
            return (loweredValue, target, nil)
        }

        // Unannotated `let` / `var` declaration
        if case .pointer(let srcKind, _) = inferredType {
            switch srcKind {
            case .local(isMutable: false):
                let origin = resolveAccessPath(for: rawValueExpr, ctx: ctx)
                return (loweredValue, inferredType, origin)

            case .local(isMutable: true):
                if isAddressablePath(rawValueExpr, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        "cannot copy exclusive mutable borrow '\(inferredType.descriptionName)'"
                    )
                }
                return (loweredValue, inferredType, nil)

            case .single:
                if case .take = loweredValue {
                    return (loweredValue, inferredType, nil)
                }
                if isAddressablePath(rawValueExpr, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        "cannot copy single pointer without 'take'"
                    )
                }
                return (loweredValue, inferredType, nil)

            case .multiple(isMutable: false), .sync(isMutable: true):
                return (loweredValue, inferredType, nil)

            case .multiple(isMutable: true):
                throw LilaCompileError.pointerError("'multiple mut ptr' is not permitted")

            case .sync(isMutable: false):
                throw LilaCompileError.pointerError("'sync const ptr' is reserved and not yet supported")

            case .isolated:
                guard ctx.callable.isolatedObjectName != nil || ctx.callable.isCheckingConfinedGenericContainer || !ctx.callable.activeTypeParams.isEmpty else {
                    throw LilaCompileError.isolationError(
                        "'isolated ptr' cannot be bound outside an 'isolated object'"
                    )
                }
                return (loweredValue, inferredType, nil)
            }
        }

        if isAddressablePath(rawValueExpr, ctx: ctx) && isNonCopyable(inferredType, ctx: ctx) {
            throw LilaCompileError.pointerError(
                "cannot copy non-copyable value of type '\(inferredType.descriptionName)'"
            )
        }

        return (loweredValue, inferredType, nil)
    }

    // MARK: - Upward Borrow Provenance & `@lifetime(...)`

    static func effectiveLifetimeSources(
        explicit: [LilaLifetimeSource]?,
        isMethod: Bool,
        isMutatingMethod: Bool,
        returnType: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> [LilaLifetimeSource]? {
        guard containsLocalType(returnType, env: env, activeTypeParams: activeTypeParams) else {
            return nil
        }
        if let explicit = explicit, !explicit.isEmpty {
            return explicit
        }
        if isMethod {
            return [LilaLifetimeSource(isMutable: isMutatingMethod, paramName: "self")]
        }
        return nil
    }

    static func containsMutOrMultiplePtr(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> Bool {
        var visited = Set<LilaType>()
        return containsMutOrMultiplePtr(type, env: env, activeTypeParams: activeTypeParams, visited: &visited)
    }

    static func containsMutOrMultiplePtr(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?],
        visited: inout Set<LilaType>
    ) -> Bool {
        switch type {
        case .pointer(let kind, let pointee):
            if kind == .single(isMutable: true) || kind == .multiple(isMutable: false) || kind == .multiple(isMutable: true) {
                return true
            }
            return containsMutOrMultiplePtr(pointee, env: env, activeTypeParams: activeTypeParams, visited: &visited)
        case .localComposite(let inner):
            return containsMutOrMultiplePtr(inner, env: env, activeTypeParams: activeTypeParams, visited: &visited)
        case .buffer(let elem):
            return containsMutOrMultiplePtr(elem, env: env, activeTypeParams: activeTypeParams, visited: &visited)
        case .custom(let name):
            if activeTypeParams[name] != nil { return false }
            guard visited.insert(type).inserted else { return false }
            if let aliasT = env.lookupTypeAlias(name) {
                return containsMutOrMultiplePtr(aliasT, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            }
            if let nt = env.lookupNewtype(name) {
                return containsMutOrMultiplePtr(nt.baseRuntimeType, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            }
            if let obj = env.instantiatedObjects[name] ?? env.lookupObject(name) {
                return obj.fields.contains { containsMutOrMultiplePtr($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
            }
            if let st = env.instantiatedStructs[name] ?? env.lookupStruct(name) {
                return st.fields.contains { containsMutOrMultiplePtr($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
            }
            return false
        case .generic(let baseName, let args):
            guard visited.insert(type).inserted else { return false }
            let mangled = mangleType(type)
            if let obj = env.instantiatedObjects[mangled] ?? env.lookupObject(baseName) {
                let subMap = Dictionary(zip(obj.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                return obj.fields.contains {
                    containsMutOrMultiplePtr(substituteTypeRaw($0.type, map: subMap, selfType: type), env: env, activeTypeParams: activeTypeParams, visited: &visited)
                }
            }
            if let st = env.instantiatedStructs[mangled] ?? env.lookupStruct(baseName) {
                let subMap = Dictionary(zip(st.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                return st.fields.contains {
                    containsMutOrMultiplePtr(substituteTypeRaw($0.type, map: subMap, selfType: type), env: env, activeTypeParams: activeTypeParams, visited: &visited)
                }
            }
            return args.contains { containsMutOrMultiplePtr($0, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
        default:
            return false
        }
    }

    static func isImmortalAccessPath(_ path: AccessPath, ctx: CheckContext) -> Bool {
        guard path.rootScopeDepth == 0,
              let gb = ctx.program.env.scopes.first?.variables[path.rootName],
              !gb.isMutable,
              !containsMutOrMultiplePtr(gb.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) else {
            return false
        }
        return true
    }

    static func isImmortalExpr(_ expr: LilaExpr, ctx: CheckContext) -> Bool {
        switch expr {
        case .string, .boolean, .intLiteral, .floatLiteral,
             .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64:
            return true
        case .numericConvert(_, let inner):
            return isImmortalExpr(inner, ctx: ctx)
        case .variable, .memberAccess:
            if let p = resolveAccessPath(for: expr, ctx: ctx) {
                return isImmortalAccessPath(p, ctx: ctx)
            }
            return false
        default:
            return false
        }
    }

    static func verifyReturnLifetime(
        provenance: [ProvenanceRoot],
        callableName: String,
        allowedSources: [LilaLifetimeSource]?,
        paramScopeDepth: Int,
        ctx: CheckContext
    ) throws {
        guard !provenance.isEmpty else { return }
        guard let allowed = allowedSources, !allowed.isEmpty else {
            throw LilaCompileError.pointerError(
                "function '\(callableName)' returning a 'view'/'mut' borrow must declare '@lifetime(...)'"
            )
        }
        if allowed.contains(where: { $0.isImmortal }) {
            for root in provenance {
                guard root.path.rootScopeDepth != tempRootDepth else {
                    throw LilaCompileError.pointerError(
                        "returned borrow from '\(callableName)' with '@lifetime(immortal)' cannot depend on a temporary value"
                    )
                }
                if isImmortalAccessPath(root.path, ctx: ctx) {
                    continue
                }
                throw LilaCompileError.pointerError(
                    "returned borrow from '\(callableName)' with '@lifetime(immortal)' cannot depend on '\(root.path.rootName)'"
                )
            }
            return
        }
        for root in provenance {
            if isImmortalAccessPath(root.path, ctx: ctx) {
                continue
            }
            if root.path.rootName == "self" && root.path.rootScopeDepth < 0 {
                guard let src = allowed.first(where: { $0.paramName == "self" }) else {
                    throw LilaCompileError.pointerError(
                        "returned borrow from '\(callableName)' depends on 'self', which is not listed in '@lifetime(...)'"
                    )
                }
                if root.mode == .exclusive && !src.isMutable && !src.isCopy {
                    throw LilaCompileError.pointerError(
                        "'@lifetime(self)' in '\(callableName)' must be '@lifetime(mut self)' to return an exclusive mutable borrow"
                    )
                }
            } else {
                guard root.path.rootScopeDepth != tempRootDepth else {
                    throw LilaCompileError.pointerError(
                        "returned borrow from '\(callableName)' depends on a temporary value that goes out of scope"
                    )
                }
                guard root.path.rootScopeDepth == paramScopeDepth,
                      let src = allowed.first(where: { $0.paramName == root.path.rootName }) else {
                    throw LilaCompileError.pointerError(
                        "returned borrow from '\(callableName)' depends on local '\(root.path.rootName)', which does not live long enough"
                    )
                }
                if root.mode == .exclusive && !src.isMutable && !src.isCopy {
                    throw LilaCompileError.pointerError(
                        "'@lifetime(\(src.paramName))' in '\(callableName)' must be '@lifetime(mut \(src.paramName))' to return an exclusive mutable borrow"
                    )
                }
            }
        }
    }

    static func mergeProvenanceRoots(_ roots: [ProvenanceRoot]) -> [ProvenanceRoot] {
        var result: [ProvenanceRoot] = []
        for root in roots {
            if let idx = result.firstIndex(where: { $0.path == root.path }) {
                let mergedMode: BorrowLockMode = (result[idx].mode == .exclusive || root.mode == .exclusive)
                    ? .exclusive
                    : .read
                result[idx] = ProvenanceRoot(path: root.path, mode: mergedMode)
            } else {
                result.append(root)
            }
        }
        return result
    }

    static func computeCallProvenance(
        lifetimeSources: [LilaLifetimeSource]?,
        params: [LilaParam],
        receiverType: LilaType? = nil,
        receiverPath: AccessPath?,
        receiverProvenance: [ProvenanceRoot],
        returnIsMutable: Bool = false,
        argPaths: [AccessPath?],
        argProvenances: [[ProvenanceRoot]],
        targetExpr: LilaExpr? = nil,
        argExprs: [LilaExpr] = [],
        ctx: CheckContext? = nil
    ) -> [ProvenanceRoot] {
        guard let sources = lifetimeSources, !sources.isEmpty else { return [] }
        var collected: [ProvenanceRoot] = []

        func addFromTarget(
            expr: LilaExpr?,
            targetType: LilaType?,
            path: AccessPath?,
            provenance: [ProvenanceRoot],
            isMutable: Bool,
            isCopy: Bool
        ) {
            if isCopy {
                let targetIsMutLocal: Bool = {
                    guard let ctx, let targetType else { return isMutable }
                    return containsLocalMutPtr(targetType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
                }()
                for r in provenance {
                    if let ctx, isImmortalAccessPath(r.path, ctx: ctx) { continue }
                    let mode: BorrowLockMode = (r.mode == .exclusive || (targetIsMutLocal && returnIsMutable)) ? .exclusive : .read
                    collected.append(ProvenanceRoot(path: r.path, mode: mode))
                }
                if targetIsMutLocal, let p = path {
                    if let ctx, isImmortalAccessPath(p, ctx: ctx) { return }
                    let lockMode: BorrowLockMode = returnIsMutable ? .exclusive : .read
                    collected.append(ProvenanceRoot(path: p, mode: lockMode))
                }
                return
            }

            let srcMode: BorrowLockMode = isMutable ? .exclusive : .read
            if !provenance.isEmpty {
                for r in provenance {
                    if let ctx, isImmortalAccessPath(r.path, ctx: ctx) { continue }
                    let mode: BorrowLockMode = (r.mode == .exclusive || isMutable) ? .exclusive : .read
                    collected.append(ProvenanceRoot(path: r.path, mode: mode))
                }
                if let p = path {
                    if let ctx, isImmortalAccessPath(p, ctx: ctx) { return }
                    collected.append(ProvenanceRoot(path: p, mode: srcMode))
                }
            } else if let p = path {
                if let ctx, isImmortalAccessPath(p, ctx: ctx) { return }
                collected.append(ProvenanceRoot(path: p, mode: srcMode))
            } else if let ctx, let expr, isImmortalExpr(expr, ctx: ctx) {
                return
            } else {
                collected.append(ProvenanceRoot(
                    path: AccessPath(rootScopeDepth: tempRootDepth, rootName: "<temp>", fields: []),
                    mode: srcMode
                ))
            }
        }

        for src in sources {
            if src.isImmortal { continue }
            if src.paramName == "self" {
                addFromTarget(
                    expr: targetExpr,
                    targetType: receiverType,
                    path: receiverPath,
                    provenance: receiverProvenance,
                    isMutable: src.isMutable,
                    isCopy: src.isCopy
                )
            } else if let idx = params.firstIndex(where: { $0.name == src.paramName }) {
                let expr = idx < argExprs.count ? argExprs[idx] : nil
                let path = idx < argPaths.count ? argPaths[idx] : nil
                let prov = idx < argProvenances.count ? argProvenances[idx] : []
                addFromTarget(
                    expr: expr,
                    targetType: params[idx].type,
                    path: path,
                    provenance: prov,
                    isMutable: src.isMutable,
                    isCopy: src.isCopy
                )
            }
        }
        return mergeProvenanceRoots(collected)
    }

    static func provenanceForLocalCompositeConstruction(
        params: [LilaParam],
        argExprs: [LilaExpr],
        argProvenances: [[ProvenanceRoot]],
        ctx: CheckContext
    ) -> [ProvenanceRoot] {
        var collected: [ProvenanceRoot] = []
        for (i, param) in params.enumerated() where i < argExprs.count {
            let isLocalPtrParam: Bool
            let isMutParam: Bool
            switch param.type {
            case .pointer(let kind, _) where kind.isLocal:
                isLocalPtrParam = true
                isMutParam = kind.isMutable
            default:
                isLocalPtrParam = containsLocalType(param.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
                isMutParam = param.isMutable || containsLocalMutPtr(param.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
            }
            guard isLocalPtrParam else { continue }
            let prov = i < argProvenances.count ? argProvenances[i] : []
            let argPath = resolveAccessPath(for: argExprs[i], ctx: ctx)
            if !prov.isEmpty {
                for r in prov {
                    let mode: BorrowLockMode = (r.mode == .exclusive || isMutParam) ? .exclusive : .read
                    collected.append(ProvenanceRoot(path: r.path, mode: mode))
                }
                if let p = argPath {
                    collected.append(ProvenanceRoot(path: p, mode: isMutParam ? .exclusive : .read))
                }
            } else if let p = argPath {
                collected.append(ProvenanceRoot(path: p, mode: isMutParam ? .exclusive : .read))
            }
        }
        return mergeProvenanceRoots(collected)
    }

    static func checkMutableGlobalLocksForCall(calleeEffects: LilaEffectSet, ctx: CheckContext) throws {
        guard calleeEffects.permits(.state) else { return }
        for lock in ctx.flow.activeBorrowLocks {
            for root in lock.roots {
                guard root.path.rootScopeDepth == 0 else { continue }
                if let globalBinding = ctx.program.env.scopes.first?.variables[root.path.rootName],
                   globalBinding.isMutable {
                    throw LilaCompileError.pointerError(
                        "cannot call '@sideEffects(State)' function while mutable global '\(root.path.rootName)' is borrowed by '\(lock.ownerVarName)'"
                    )
                }
            }
        }
    }

    static func pathTraversesMultipleMutOrLocalMultiple(_ expr: LilaExpr, ctx: CheckContext) -> Bool {
        switch expr {
        case .variable(let name):
            if let t = ctx.program.env.lookupVariable(name)?.type,
               case .pointer(let k, _) = t {
                return k == .multiple(isMutable: true) || k.isSync
            }
            return false
        case .selfRef:
            return false
        case .memberAccess(let inner, _):
            if pathTraversesMultipleMutOrLocalMultiple(inner, ctx: ctx) { return true }
            if let t = inferredPathType(expr, ctx: ctx),
               case .pointer(let k, _) = t {
                return k == .multiple(isMutable: true) || k.isSync
            }
            return false
        default:
            return false
        }
    }

    static func checkLifetimeArgsNotMultipleMut(
        lifetimeSources: [LilaLifetimeSource]?,
        params: [LilaParam],
        targetExpr: LilaExpr?,
        args: [LilaCallArg],
        ctx: CheckContext
    ) throws {
        guard let sources = lifetimeSources, !sources.isEmpty else { return }
        for src in sources {
            if src.isImmortal { continue }
            if src.paramName == "self" {
                if let recv = targetExpr, pathTraversesMultipleMutOrLocalMultiple(recv, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        "cannot derive a borrowed view through 'sync mut ptr'"
                    )
                }
            } else if let idx = params.firstIndex(where: { $0.name == src.paramName }), idx < args.count {
                if pathTraversesMultipleMutOrLocalMultiple(args[idx].expr, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        "cannot derive a borrowed view through 'sync mut ptr' parameter '\(src.paramName)'"
                    )
                }
            }
        }
    }

    static func syntacticRootVarKey(_ expr: LilaExpr, env: LilaTypeEnv) -> VarKey? {
        switch expr {
        case .variable(let name):
            guard let (_, depth) = env.lookupVariableWithDepth(name) else { return nil }
            return VarKey(scopeDepth: depth, name: name)
        case .memberAccess(let inner, _), .mutBorrow(let inner), .take(let inner):
            return syntacticRootVarKey(inner, env: env)
        default:
            return nil
        }
    }

    static func checkBorrowLocks(
        accessing path: AccessPath,
        through expr: LilaExpr? = nil,
        throughKey explicitKey: VarKey? = nil,
        isWrite: Bool,
        ctx: CheckContext
    ) throws {
        let rootKey = explicitKey ?? expr.flatMap { syntacticRootVarKey($0, env: ctx.program.env) }
        let startIdx: Int
        if let k = rootKey,
           let ownerIdx = ctx.flow.activeBorrowLocks.lastIndex(where: { $0.ownerScopeDepth == k.scopeDepth && $0.ownerVarName == k.name }) {
            startIdx = ownerIdx + 1
        } else {
            startIdx = 0
        }
        for lock in ctx.flow.activeBorrowLocks.dropFirst(startIdx) {
            for root in lock.roots {
                guard root.path.rootScopeDepth != tempRootDepth else { continue }
                if root.path.overlaps(path) {
                    if root.mode == .exclusive {
                        throw LilaCompileError.pointerError(
                            "cannot \(isWrite ? "mutate" : "read") '\(path.rootName)' while exclusive mutable borrow '\(lock.ownerVarName)' is in scope"
                        )
                    } else if isWrite {
                        throw LilaCompileError.pointerError(
                            "cannot mutate '\(path.rootName)' while read-only borrow '\(lock.ownerVarName)' is in scope"
                        )
                    }
                }
            }
        }
    }

    // MARK: - Control Flow Helpers

    static func branchAlwaysExits(_ stmts: [LilaStmt]) -> Bool {
        stmts.contains { stmtAlwaysExits($0) }
    }

    static func stmtAlwaysExits(_ stmt: LilaStmt) -> Bool {
        switch stmt {
        case .returnStmt, .breakStmt, .continueStmt:
            return true
        case .block(let body):
            return branchAlwaysExits(body)
        case .ifElse(_, let thenB, let elseB):
            guard let elseB = elseB else { return false }
            return branchAlwaysExits(thenB) && branchAlwaysExits(elseB)
        case .matchStmt(_, let arms):
            return !arms.isEmpty && arms.allSatisfy { branchAlwaysExits($0.body) }
        case .comptimeBlock(let body):
            return branchAlwaysExits(body)
        case .stmtWithWhere(let inner, _):
            return stmtAlwaysExits(inner)
        case .expr(let expr):
            switch expr {
            case .compileError:
                return true
            case .intrinsicCall(let name, _, _) where name == "__trap":
                return true
            case .call(let name, _) where name == LilaStdlibNames.assertPanic:
                return true
            default:
                return false
            }
        default:
            return false
        }
    }
}
