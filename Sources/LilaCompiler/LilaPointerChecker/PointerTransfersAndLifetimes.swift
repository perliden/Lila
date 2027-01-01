// PointerTransfersAndLifetimes.swift
//
// Pointer value transfers for bindings/assignments/returns, upward borrow
// provenance tracking, `@lifetime(...)` verification, and control-flow helpers.

import Foundation

extension LilaTypeChecker {
    // MARK: - Bindings, Assignments, and Returns

    /// Resolves a local variable reference eligible for move tracking at the
    /// current callable's scope depth or deeper, returning its move key.
    private static func localVariableMoveKey(for expr: LilaExpr, ctx: CheckContext) -> VarKey? {
        guard case .variable(let name) = expr,
              let (_, depth) = ctx.program.env.lookupVariableWithDepth(name),
              depth >= (ctx.callable.scopeDepth ?? 1) else {
            return nil
        }
        return VarKey(scopeDepth: depth, name: name)
    }

    private static func requireAddressableViewBorrowSource(
        _ rawValueExpr: LilaExpr,
        contextDesc: String,
        ctx: CheckContext
    ) throws {
        guard isAddressablePath(rawValueExpr, ctx: ctx) else {
            throw LilaCompileError.pointerError(
                "cannot form 'view' borrow from temporary expression in \(contextDesc)"
            )
        }
    }

    private static func validateLinkPointerContext(
        pointerType: LilaType,
        pointee: LilaType,
        ctx: CheckContext
    ) throws {
        guard ctx.callable.isInsideIsolatedObject else {
            throw LilaCompileError.pointerError(
                "'\(pointerType.descriptionName)' ('multiple mut ptr \(pointee.descriptionName)') is only permitted inside an 'isolated object'"
            )
        }
    }

    private static func validatePointerTarget(
        target: LilaType,
        targetKind: LilaPointerKind,
        targetPointee: LilaType,
        ctx: CheckContext
    ) throws {
        if case .multiple(isMutable: true) = targetKind {
            try validateLinkPointerContext(pointerType: target, pointee: targetPointee, ctx: ctx)
            try validateLinkPtrPointee(pointee: targetPointee, pointerType: target, ctx: ctx)
        }
        if targetKind.isSync,
           !isSynchronizedObjectType(targetPointee, env: ctx.program.env) && ctx.callable.activeTypeParams[targetPointee.descriptionName] == nil {
            throw LilaCompileError.pointerError(
                "'\(targetKind.modifierDescription)' pointee must be a 'synchronized object', found '\(targetPointee.descriptionName)'"
            )
        }
    }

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

        guard let target = targetType else {
            return try checkAndLowerUnannotatedPointerTransfer(
                rawValueExpr: rawValueExpr,
                loweredValue: loweredValue,
                inferredType: inferredType,
                ctx: ctx
            )
        }

        // Zero-cost coercion of function items / 0-capture closures to erased function types;
        // reject silent boxing of bound capturing unboxed closure variables.
        if let coerced = try tryCoerceUnboxedCallableToErased(
            expr: loweredValue,
            actualType: inferredType,
            targetType: target,
            ctx: &ctx
        ) {
            if case .pointer(let targetKind, let targetPointee) = target {
                try validatePointerTarget(
                    target: target,
                    targetKind: targetKind,
                    targetPointee: targetPointee,
                    ctx: ctx
                )
                return try checkAndLowerPointerValueTransfer(
                    rawValueExpr: rawValueExpr,
                    loweredValue: coerced.expr,
                    inferredType: coerced.type,
                    targetType: target,
                    isMutableBinding: isMutableBinding,
                    contextDesc: contextDesc,
                    allowLocalFieldStore: allowLocalFieldStore,
                    allowLocalReturn: allowLocalReturn,
                    ctx: &ctx
                )
            }
            return (coerced.expr, coerced.type, nil)
        }

        // Explicit target type given (annotated var/let, reassignment, or function return)
        let rootsInReadOnlyParam = isAutoBorrowedReadOnlyParamPath(rawValueExpr, ctx: ctx)
        if rootsInReadOnlyParam {
            if case .pointer(.local(isMutable: true), _) = target {
                throw LilaCompileError.pointerError(
                    "cannot mutably borrow read-only borrowed parameter in \(contextDesc)"
                )
            }
            if case .pointer(.local(isMutable: false), _) = target {
                // Forming a view borrow of a borrowed parameter is permitted.
            } else if isNonCopyable(inferredType, ctx: ctx),
                      !isBorrowOnlyMutableLocal(inferredType, ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "cannot copy or move read-only borrowed parameter of type '\(inferredType.descriptionName)' in \(contextDesc); declare it with 'take' to own it"
                )
            }
        }
        if case .pointer(let targetKind, let targetPointee) = target {
            try validatePointerTarget(
                target: target,
                targetKind: targetKind,
                targetPointee: targetPointee,
                ctx: ctx
            )
            if targetKind.isLocal {
                return try checkLocalPointerTransfer(
                    target: target,
                    targetKind: targetKind,
                    targetPointee: targetPointee,
                    rawValueExpr: rawValueExpr,
                    loweredValue: loweredValue,
                    inferredType: inferredType,
                    contextDesc: contextDesc,
                    allowLocalFieldStore: allowLocalFieldStore,
                    allowLocalReturn: allowLocalReturn,
                    ctx: &ctx
                )
            }
            // Case 1: RHS is already a pointer
            if case .pointer(let srcKind, let srcPointee) = inferredType {
                return try checkExistingPointerTransfer(
                    target: target,
                    targetKind: targetKind,
                    targetPointee: targetPointee,
                    srcKind: srcKind,
                    srcPointee: srcPointee,
                    inferredType: inferredType,
                    rawValueExpr: rawValueExpr,
                    loweredValue: loweredValue,
                    contextDesc: contextDesc,
                    ctx: &ctx
                )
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
                    allowLocalFieldStore: allowLocalFieldStore,
                    allowLocalReturn: allowLocalReturn,
                    ctx: &ctx
                )
                return (finalExpr, target, localOrigin)
            }
            return try checkFreshPointerAllocation(
                target: target,
                targetKind: targetKind,
                targetPointee: targetPointee,
                rawValueExpr: rawValueExpr,
                loweredValue: loweredValue,
                inferredType: inferredType,
                ctx: &ctx
            )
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
                allowLocalFieldStore: allowLocalFieldStore,
                allowLocalReturn: allowLocalReturn,
                ctx: &ctx
            )
            return (finalExpr, target, localOrigin)
        }
        return try checkNonPointerTargetValueTransfer(
            rawValueExpr: rawValueExpr,
            loweredValue: loweredValue,
            inferredType: inferredType,
            target: target,
            contextDesc: contextDesc,
            allowLocalFieldStore: allowLocalFieldStore,
            allowLocalReturn: allowLocalReturn,
            ctx: &ctx
        )
    }

    private static func checkLocalPointerTransfer(
        target: LilaType,
        targetKind: LilaPointerKind,
        targetPointee: LilaType,
        rawValueExpr: LilaExpr,
        loweredValue: LilaExpr,
        inferredType: LilaType,
        contextDesc: String,
        allowLocalFieldStore: Bool,
        allowLocalReturn: Bool,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, finalType: LilaType, localOrigin: AccessPath?) {
        if contextDesc.hasPrefix("assignment to "),
           targetKind == .local(isMutable: false),
           inferredType == target {
            let origin = resolveAccessPath(for: rawValueExpr, ctx: ctx)
            return (loweredValue, target, origin)
        }
        let isLocalVarInit = contextDesc.hasPrefix("variable ")
        let isLocalVarStore = isLocalVarInit || contextDesc.hasPrefix("assignment to ")
        guard allowLocalFieldStore || allowLocalReturn || isLocalVarStore else {
            throw LilaCompileError.pointerError(
                "borrow type '\(target.descriptionName)' is not allowed in \(contextDesc)"
            )
        }
        // Case A & B: Initializing `let v: view T := place` or returning `-> view T` under `@lifetime(...)`
        if targetKind == .local(isMutable: false) && (isLocalVarInit || allowLocalReturn) {
            if targetPointee.isPointer, isTypeAssignable(inferredType, to: targetPointee) {
                try requireAddressableViewBorrowSource(rawValueExpr, contextDesc: contextDesc, ctx: ctx)
                if let syncHit = containsSyncPtr(inferredType, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        "cannot form 'view' borrow from type containing '\(syncHit)'"
                    )
                }
                return (loweredValue, target, resolveAccessPath(for: rawValueExpr, ctx: ctx))
            }
            if !inferredType.isPointer {
                try requireAddressableViewBorrowSource(rawValueExpr, contextDesc: contextDesc, ctx: ctx)
                if isSynchronizedObjectType(inferredType, env: ctx.program.env) ||
                   containsSyncPtr(inferredType, ctx: ctx) != nil {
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
        if srcKind.isSync || containsSyncPtr(inferredType, ctx: ctx) != nil {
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
        if !targetKind.isMutable, isAddressablePath(rawValueExpr, ctx: ctx), srcKind == .local(isMutable: true), (allowLocalFieldStore || allowLocalReturn),
           let moveKey = localVariableMoveKey(for: rawValueExpr, ctx: ctx) {
            ctx.flow.markMoved(moveKey)
        }
        if targetKind.isMutable && isAddressablePath(rawValueExpr, ctx: ctx) && (isNonCopyable(inferredType, ctx: ctx) || srcKind.isMutable) {
            if let condCtx = ctx.readOnlyConditionContext {
                throw LilaCompileError.pureReadConditionViolation(
                    "cannot transfer mutable local '\(inferredType.descriptionName)' into \(contextDesc) inside \(condCtx.description)"
                )
            }
            if allowLocalFieldStore || allowLocalReturn,
               let moveKey = localVariableMoveKey(for: rawValueExpr, ctx: ctx) {
                ctx.flow.markMoved(moveKey)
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

    private static func resolveSinglePointerTransfer(
        rawValueExpr: LilaExpr,
        loweredValue: LilaExpr,
        target: LilaType,
        contextDesc: String,
        forMultiple: Bool,
        ctx: inout CheckContext
    ) throws -> LilaExpr {
        if case .take = loweredValue {
            return loweredValue
        }
        if case .allocPointer = loweredValue {
            return loweredValue
        }
        if case .variable(let vName) = rawValueExpr {
            if let moveKey = localVariableMoveKey(for: rawValueExpr, ctx: ctx),
               (contextDesc == "__bufSet" || contextDesc == "__channelSend" || ctx.flow.bufTakeVariables.contains(moveKey)) {
                ctx.flow.markMoved(moveKey)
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

    private static func checkExistingPointerTransfer(
        target: LilaType,
        targetKind: LilaPointerKind,
        targetPointee: LilaType,
        srcKind: LilaPointerKind,
        srcPointee: LilaType,
        inferredType: LilaType,
        rawValueExpr: LilaExpr,
        loweredValue: LilaExpr,
        contextDesc: String,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, finalType: LilaType, localOrigin: AccessPath?) {
        guard isTypeAssignable(srcPointee, to: targetPointee) else {
            throw LilaCompileError.typeMismatch(expected: target.descriptionName, actual: inferredType.descriptionName)
        }
        if srcKind.isLocal {
            throw LilaCompileError.pointerError(
                "borrow '\(inferredType.descriptionName)' cannot escape into \(contextDesc)"
            )
        }
        switch (srcKind, targetKind) {
        case (.single(let srcMut), .single(let dstMut)):
            if dstMut && !srcMut {
                throw LilaCompileError.pointerError(
                    "cannot obtain '\(target.descriptionName)' from read-only '\(inferredType.descriptionName)'"
                )
            }
            if !dstMut,
               let offending = containsSyncPtr(targetPointee, ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "'\(target.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
                )
            }
            let transferred = try resolveSinglePointerTransfer(
                rawValueExpr: rawValueExpr,
                loweredValue: loweredValue,
                target: target,
                contextDesc: contextDesc,
                forMultiple: false,
                ctx: &ctx
            )
            if srcMut && !dstMut {
                return (.convertPointer(kind: targetKind, expr: transferred), target, nil)
            }
            return (transferred, target, nil)

        case (.single, .multiple(isMutable: false)):
            let transferred = try resolveSinglePointerTransfer(
                rawValueExpr: rawValueExpr,
                loweredValue: loweredValue,
                target: target,
                contextDesc: contextDesc,
                forMultiple: true,
                ctx: &ctx
            )
            try validateMultiplePtrResourceBoundary(pointee: targetPointee, pointerType: target, ctx: ctx)
            return (.convertPointer(kind: targetKind, expr: transferred), target, nil)

        case (.single(isMutable: true), .multiple(isMutable: true)):
            guard ctx.callable.selfMode != .readOnly else {
                throw LilaCompileError.pointerError(
                    "cannot absorb '\(inferredType.descriptionName)' into '\(target.descriptionName)' in a non-mutating method"
                )
            }
            let transferred = try resolveSinglePointerTransfer(
                rawValueExpr: rawValueExpr,
                loweredValue: loweredValue,
                target: target,
                contextDesc: contextDesc,
                forMultiple: true,
                ctx: &ctx
            )
            return (.convertPointer(kind: targetKind, expr: transferred), target, nil)

        case (.single(isMutable: false), .multiple(isMutable: true)):
            throw LilaCompileError.pointerError(
                "cannot absorb read-only '\(inferredType.descriptionName)' into '\(target.descriptionName)' ('multiple mut ptr \(targetPointee.descriptionName)')"
            )

        case (.multiple(isMutable: true), .multiple(isMutable: true)):
            return (loweredValue, target, nil)

        case (.multiple, .single):
            throw LilaCompileError.pointerError(
                "cannot convert '\(inferredType.descriptionName)' to '\(target.descriptionName)'"
            )

        case (.multiple(isMutable: false), .multiple(isMutable: false)):
            return (loweredValue, target, nil)

        case (.sync(isMutable: true), .sync(isMutable: true)),
             (.sync(isMutable: false), .sync(isMutable: false)),
             (.sync(isMutable: true), .sync(isMutable: false)):
            return (loweredValue, target, nil)

        case (.sync(isMutable: false), .sync(isMutable: true)):
            throw DiagnosticBuilder.cannotUpgradeSyncConstPtr(from: inferredType, to: target)

        case (.local, _),
             (.single, .local), (.multiple, .local),
             (.sync(isMutable: false), .local), (.sync(isMutable: true), .local),
             (.sync(isMutable: false), .multiple(isMutable: false)),
             (.sync(isMutable: false), .multiple(isMutable: true)),
             (.sync(isMutable: true), .multiple(isMutable: false)),
             (.sync(isMutable: true), .multiple(isMutable: true)),
             (.sync(isMutable: false), .single), (.sync(isMutable: true), .single),
             (.single, .sync(isMutable: false)), (.single, .sync(isMutable: true)),
             (.multiple, .sync(isMutable: false)), (.multiple, .sync(isMutable: true)),
             (.multiple(isMutable: false), .multiple(isMutable: true)),
             (.multiple(isMutable: true), .multiple(isMutable: false)):
            throw LilaCompileError.pointerError(
                "cannot convert '\(inferredType.descriptionName)' to '\(target.descriptionName)'"
            )
        }
    }

    private static func checkFreshPointerAllocation(
        target: LilaType,
        targetKind: LilaPointerKind,
        targetPointee: LilaType,
        rawValueExpr: LilaExpr,
        loweredValue: LilaExpr,
        inferredType: LilaType,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, finalType: LilaType, localOrigin: AccessPath?) {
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
        if case .take = rawValueExpr {
            guard targetKind.isSingle else {
                throw LilaCompileError.pointerError(
                    "promoting or absorbing via 'take' into '\(target.descriptionName)' is only allowed from a direct 'single ptr', not '\(inferredType.descriptionName)'"
                )
            }
            if containsLocalType(targetPointee, ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "cannot box non-escapable local value '\(targetPointee.descriptionName)' into '\(target.descriptionName)'"
                )
            }
        } else if isAddressablePath(rawValueExpr, ctx: ctx) {
            throw LilaCompileError.pointerError(
                "cannot implicitly create persistent pointer '\(target.descriptionName)' from existing ordinary value"
            )
        }
        if case .single(isMutable: false) = targetKind,
           let offending = containsSyncPtr(targetPointee, ctx: ctx) {
            throw LilaCompileError.pointerError(
                "'\(target.descriptionName)' cannot contain '\(offending)' inside 'single const ptr'"
            )
        }
        if case .multiple(isMutable: false) = targetKind {
            try validateMultiplePtrResourceBoundary(pointee: targetPointee, pointerType: target, ctx: ctx)
        }
        if case .multiple(isMutable: true) = targetKind {
            guard ctx.callable.selfMode != .readOnly else {
                throw LilaCompileError.pointerError(
                    "cannot allocate '\(target.descriptionName)' in a non-mutating method"
                )
            }
        }
        return (.allocPointer(kind: targetKind, value: loweredValue), target, nil)
    }

    private static func checkNonPointerTargetValueTransfer(
        rawValueExpr: LilaExpr,
        loweredValue: LilaExpr,
        inferredType: LilaType,
        target: LilaType,
        contextDesc: String,
        allowLocalFieldStore: Bool,
        allowLocalReturn: Bool,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, finalType: LilaType, localOrigin: AccessPath?) {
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
            let isOwnershipTransferContext = (contextDesc == "__bufSet" || contextDesc == "__channelSend")
            let isStdlibReturnMove = contextDesc == "return statement" && ctx.callable.isInsideStdlib
            let isPermittedMove = isOwnershipTransferContext || isStdlibReturnMove
                || (allowLocalFieldStore && ctx.callable.selfMode == .initializing && isBorrowOnlyMutableLocal(inferredType, ctx: ctx))
                || (allowLocalReturn && contextDesc == "return statement"
                    && (ctx.callable.isInsideStdlib || containsLocalType(target, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)))
            if isPermittedMove, let moveKey = localVariableMoveKey(for: rawValueExpr, ctx: ctx) {
                ctx.flow.markMoved(moveKey)
                return (isOwnershipTransferContext ? .take(.variable(moveKey.name)) : loweredValue, target, nil)
            }
            throw LilaCompileError.pointerError(
                "cannot move or copy non-copyable value of type '\(inferredType.descriptionName)'; wrap it in 'single const ptr' or 'single mut ptr' and move with 'take'"
            )
        }
        return (loweredValue, target, nil)
    }

    private static func checkAndLowerUnannotatedPointerTransfer(
        rawValueExpr: LilaExpr,
        loweredValue: LilaExpr,
        inferredType: LilaType,
        ctx: CheckContext
    ) throws -> (expr: LilaExpr, finalType: LilaType, localOrigin: AccessPath?) {
        // Unannotated `let` / `var` declaration
        if case .pointer(let srcKind, let srcPointee) = inferredType {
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

            case .multiple(isMutable: false), .sync:
                return (loweredValue, inferredType, nil)

            case .multiple(isMutable: true):
                try validateLinkPointerContext(pointerType: inferredType, pointee: srcPointee, ctx: ctx)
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
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        localTypeParams: Set<String> = []
    ) -> [LilaLifetimeSource]? {
        guard containsLocalType(returnType, env: env, activeTypeParams: activeTypeParams, localTypeParams: localTypeParams) else {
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

    private static func containsMutOrMultiplePtr(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> Bool {
        var visited = Set<LilaType>()
        return containsMutOrMultiplePtr(type, env: env, activeTypeParams: activeTypeParams, visited: &visited)
    }

    private static func containsMutOrMultiplePtr(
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
        case .buffer(let elem), .moveRoot(let elem):
            return containsMutOrMultiplePtr(elem, env: env, activeTypeParams: activeTypeParams, visited: &visited)
        case .tuple(let elements):
            return elements.contains { containsMutOrMultiplePtr($0, env: env, activeTypeParams: activeTypeParams, visited: &visited) }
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
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .associated, .function, .erasedClosure, .invocation, .threadHandle,
             .channelHandle, .pipeControlHandle, .pendingHandle, .constant, .reflectDescriptor, .inferred:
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
        case .selfRef, .unary, .binary, .call, .genericCall, .methodCall, .genericMethodCall, .qualifiedGenericCall, .callValue,
             .functionRef, .methodReference, .qualifiedVariant, .variantCandidates, .constructUnion,
             .arrayLiteral, .unopenedArrayLiteral, .tupleLiteral, .subscriptAccess, .rangeExpr,
             .rangeSlice, .intrinsicCall, .constructBuffer, .constructObjectDirect,
             .comptimeExpr, .compileError, .reflectCall, .take, .mutBorrow,
             .allocPointer, .convertPointer, .invocation, .createInvocation,
             .tryExpr, .closureExpr, .loweredClosure, .optionalTake, .interpolatedString:
            return false
        }
    }

    private static func lookupMemberFieldTypeReadOnly(
        on type: LilaType,
        fieldName: String,
        ctx: CheckContext
    ) throws -> LilaType? {
        let base = unwrapPointerPointee(type)
        if let st = lookupCheckedStructReadOnly(for: base, ctx: ctx) {
            return st.fields.first(where: { $0.name == fieldName })?.type
        }
        if let obj = lookupCheckedObjectReadOnly(for: base, ctx: ctx) {
            return obj.fields.first(where: { $0.name == fieldName })?.type
        }
        return nil
    }

    private static func verifyCopySourceFieldNotOwned(
        root: ProvenanceRoot,
        src: LilaLifetimeSource,
        sourceType: LilaType?,
        callableName: String,
        ctx: CheckContext
    ) throws {
        guard src.isCopy else { return }
        if let firstField = root.path.fields.first, let st = sourceType,
           let fieldType = try lookupMemberFieldTypeReadOnly(on: st, fieldName: firstField, ctx: ctx) {
            if !containsLocalType(fieldType, ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "'@lifetime(copy \(src.paramName))' in '\(callableName)' cannot return a borrow of owned field '\(src.paramName).\(firstField)'"
                )
            }
        } else if root.path.fields.isEmpty && root.originatesFromOwnedOrDirectSource {
            throw LilaCompileError.pointerError(
                "'@lifetime(copy \(src.paramName))' in '\(callableName)' cannot return a borrow of owned/non-local source '\(src.paramName)'"
            )
        }
    }

    static func verifyReturnLifetime(
        provenance: TwoComponentProvenance,
        callableName: String,
        allowedSources: [LilaLifetimeSource]?,
        paramScopeDepth: Int,
        params: [LilaParam] = [],
        ctx: CheckContext
    ) throws {
        // Function-local sources destroyed on return drop cleanly from `cursorLocks`,
        // while `inherited` and surviving parameter/`self` locks remain checked.
        // Note: Top-level local variables inside a function body share `paramScopeDepth`,
        // so only actual parameters (`ctx.callable.paramNames`) survive at `paramScopeDepth`.
        let survivingCursorLocks = provenance.cursorLocks.filter { root in
            if root.path.rootName == "self" && root.path.rootScopeDepth < 0 { return true }
            if root.path.rootScopeDepth == tempRootDepth { return false }
            if root.path.rootScopeDepth < paramScopeDepth { return true }
            return root.path.rootScopeDepth == paramScopeDepth && ctx.callable.paramNames.contains(root.path.rootName)
        }
        let rootsToCheck = mergeProvenanceRoots(provenance.inherited + survivingCursorLocks)
        guard !rootsToCheck.isEmpty else { return }
        guard let allowed = allowedSources, !allowed.isEmpty else {
            throw LilaCompileError.pointerError(
                "function '\(callableName)' returning a 'view'/'mut' borrow must declare '@lifetime(...)'"
            )
        }
        if allowed.contains(where: { $0.isImmortal }) {
            for root in rootsToCheck {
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
        for root in rootsToCheck {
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
                try verifyCopySourceFieldNotOwned(
                    root: root,
                    src: src,
                    sourceType: ctx.callable.selfType,
                    callableName: callableName,
                    ctx: ctx
                )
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
                let srcParamType = params.first(where: { $0.name == src.paramName })?.type
                try verifyCopySourceFieldNotOwned(
                    root: root,
                    src: src,
                    sourceType: srcParamType,
                    callableName: callableName,
                    ctx: ctx
                )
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
                let mergedOwned = result[idx].originatesFromOwnedOrDirectSource || root.originatesFromOwnedOrDirectSource
                result[idx] = ProvenanceRoot(
                    path: root.path,
                    mode: mergedMode,
                    originatesFromOwnedOrDirectSource: mergedOwned
                )
            } else {
                result.append(root)
            }
        }
        return result
    }

    private static func isSelfOrParamAccessPath(_ path: AccessPath, ctx: CheckContext?) -> Bool {
        if path.rootName == "self" && path.rootScopeDepth < 0 { return true }
        guard let ctx, let paramDepth = ctx.callable.paramScopeDepth else { return false }
        return path.rootScopeDepth == paramDepth && ctx.callable.paramNames.contains(path.rootName)
    }

    static func computeCallProvenance(
        lifetimeSources: [LilaLifetimeSource]?,
        params: [LilaParam],
        receiverType: LilaType? = nil,
        receiverPath: AccessPath?,
        receiverProvenance: TwoComponentProvenance,
        returnIsMutable: Bool = false,
        argPaths: [AccessPath?],
        argProvenances: [TwoComponentProvenance],
        targetExpr: LilaExpr? = nil,
        argExprs: [LilaExpr] = [],
        ctx: CheckContext? = nil
    ) -> TwoComponentProvenance {
        guard let sources = lifetimeSources, !sources.isEmpty else { return .empty }
        var inheritedOut: [ProvenanceRoot] = []
        var cursorLocksOut: [ProvenanceRoot] = []

        func addFromTarget(
            expr: LilaExpr?,
            targetType: LilaType?,
            path: AccessPath?,
            provenance: TwoComponentProvenance,
            isMutable: Bool,
            isCopy: Bool
        ) {
            if isCopy {
                let targetIsMutLocal: Bool = {
                    guard let ctx, let targetType else { return isMutable }
                    return containsMutableLocal(targetType, ctx: ctx)
                }()
                let resultMode: BorrowLockMode = returnIsMutable ? .exclusive : .read
                for r in provenance.inherited {
                    if let ctx, isImmortalAccessPath(r.path, ctx: ctx) { continue }
                    inheritedOut.append(ProvenanceRoot(
                        path: r.path,
                        mode: resultMode,
                        originatesFromOwnedOrDirectSource: r.originatesFromOwnedOrDirectSource
                    ))
                }
                for r in provenance.cursorLocks {
                    if let ctx, isImmortalAccessPath(r.path, ctx: ctx) { continue }
                    cursorLocksOut.append(ProvenanceRoot(
                        path: r.path,
                        mode: resultMode,
                        originatesFromOwnedOrDirectSource: r.originatesFromOwnedOrDirectSource
                    ))
                }
                if let p = path, !(ctx.map { isImmortalAccessPath(p, ctx: $0) } ?? false) {
                    let isSelfOrParam = isSelfOrParamAccessPath(p, ctx: ctx)
                    if provenance.inherited.isEmpty && isSelfOrParam {
                        inheritedOut.append(ProvenanceRoot(path: p, mode: resultMode))
                    }
                    if targetIsMutLocal {
                        cursorLocksOut.append(ProvenanceRoot(path: p, mode: resultMode))
                    }
                }
                return
            }

            let srcMode: BorrowLockMode = isMutable ? .exclusive : .read
            let isCompositeTarget = targetType.map { !$0.isPointer } ?? false
            for r in provenance.inherited {
                if let ctx, isImmortalAccessPath(r.path, ctx: ctx) { continue }
                let mode: BorrowLockMode = (r.mode == .exclusive || isMutable) ? .exclusive : .read
                inheritedOut.append(ProvenanceRoot(
                    path: r.path,
                    mode: mode,
                    originatesFromOwnedOrDirectSource: r.originatesFromOwnedOrDirectSource
                ))
            }
            for r in provenance.cursorLocks {
                if let ctx, isImmortalAccessPath(r.path, ctx: ctx) { continue }
                let mode: BorrowLockMode = (r.mode == .exclusive || isMutable) ? .exclusive : .read
                cursorLocksOut.append(ProvenanceRoot(
                    path: r.path,
                    mode: mode,
                    originatesFromOwnedOrDirectSource: r.originatesFromOwnedOrDirectSource
                ))
            }
            if let p = path {
                if let ctx, isImmortalAccessPath(p, ctx: ctx) { return }
                inheritedOut.append(ProvenanceRoot(
                    path: p,
                    mode: srcMode,
                    originatesFromOwnedOrDirectSource: isCompositeTarget
                ))
            } else if provenance.isEmpty {
                if let ctx, let expr, isImmortalExpr(expr, ctx: ctx) {
                    return
                }
                inheritedOut.append(ProvenanceRoot(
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
                let prov = idx < argProvenances.count ? argProvenances[idx] : .empty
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
        return TwoComponentProvenance(
            inherited: mergeProvenanceRoots(inheritedOut),
            cursorLocks: mergeProvenanceRoots(cursorLocksOut)
        )
    }

    static func provenanceForLocalCompositeConstruction(
        params: [LilaParam],
        argExprs: [LilaExpr],
        argProvenances: [TwoComponentProvenance],
        ctx: CheckContext
    ) -> TwoComponentProvenance {
        var inheritedOut: [ProvenanceRoot] = []
        var cursorLocksOut: [ProvenanceRoot] = []
        for (i, param) in params.enumerated() where i < argExprs.count {
            let isLocalPtrParam: Bool
            let isMutParam: Bool
            if case .pointer(let kind, _) = param.type, kind.isLocal {
                isLocalPtrParam = true
                isMutParam = kind.isMutable
            } else {
                isLocalPtrParam = containsLocalType(param.type, ctx: ctx)
                isMutParam = param.isMutable || containsMutableLocal(param.type, ctx: ctx)
            }
            guard isLocalPtrParam else { continue }
            let prov = i < argProvenances.count ? argProvenances[i] : .empty
            let argPath = resolveAccessPath(for: argExprs[i], ctx: ctx)
            let isBorrowOnlyMut = isBorrowOnlyMutableLocal(param.type, ctx: ctx)

            for r in prov.inherited {
                let mode: BorrowLockMode = (r.mode == .exclusive || isMutParam) ? .exclusive : .read
                inheritedOut.append(ProvenanceRoot(
                    path: r.path,
                    mode: mode,
                    originatesFromOwnedOrDirectSource: r.originatesFromOwnedOrDirectSource
                ))
            }
            for r in prov.cursorLocks {
                let mode: BorrowLockMode = (r.mode == .exclusive || isMutParam) ? .exclusive : .read
                cursorLocksOut.append(ProvenanceRoot(
                    path: r.path,
                    mode: mode,
                    originatesFromOwnedOrDirectSource: r.originatesFromOwnedOrDirectSource
                ))
            }
            if let p = argPath, !isImmortalAccessPath(p, ctx: ctx) {
                if isBorrowOnlyMut {
                    cursorLocksOut.append(ProvenanceRoot(path: p, mode: .exclusive))
                    let isSelfOrParam = isSelfOrParamAccessPath(p, ctx: ctx)
                    if prov.inherited.isEmpty && isSelfOrParam {
                        inheritedOut.append(ProvenanceRoot(path: p, mode: .exclusive))
                    }
                } else if prov.isEmpty {
                    inheritedOut.append(ProvenanceRoot(path: p, mode: isMutParam ? .exclusive : .read))
                }
            }
        }
        return TwoComponentProvenance(
            inherited: mergeProvenanceRoots(inheritedOut),
            cursorLocks: mergeProvenanceRoots(cursorLocksOut)
        )
    }

    static func checkMutableGlobalLocksForCall(calleeEffects: LilaEffectSet, ctx: CheckContext) throws {
        guard calleeEffects.hasAnyGlobals else { return }
        for lock in ctx.flow.activeBorrowLocks {
            for root in lock.roots {
                try BorrowLockValidator.checkMutableGlobalCallConflict(
                    path: root.path,
                    isExclusive: root.mode == .exclusive,
                    calleeEffects: calleeEffects,
                    exclusiveMessage: {
                        "cannot call '@effects(\(calleeEffects.description))' function while mutable global '\($0)' is exclusively borrowed by '\(lock.ownerVarName)'"
                    },
                    sharedMessage: {
                        "cannot call '@effects(\(calleeEffects.description))' function while mutable global '\($0)' is borrowed by '\(lock.ownerVarName)'"
                    },
                    ctx: ctx
                )
            }
        }
    }

    private static func isMultipleMutOrSyncPointerType(_ type: LilaType) -> Bool {
        guard case .pointer(let kind, _) = type else { return false }
        return kind == .multiple(isMutable: true) || kind.isSync
    }

    static func pathTraversesMultipleMutOrLocalMultiple(_ expr: LilaExpr, ctx: CheckContext) -> Bool {
        switch expr {
        case .variable(let name):
            guard let type = ctx.program.env.lookupVariable(name)?.type else { return false }
            return isMultipleMutOrSyncPointerType(type)
        case .selfRef:
            return false
        case .memberAccess(let inner, _):
            if pathTraversesMultipleMutOrLocalMultiple(inner, ctx: ctx) { return true }
            guard let type = inferredPathType(expr, ctx: ctx) else { return false }
            return isMultipleMutOrSyncPointerType(type)
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .numericConvert, .string, .boolean, .unary, .binary,
             .call, .genericCall, .methodCall, .genericMethodCall, .qualifiedGenericCall, .callValue, .functionRef, .methodReference,
             .qualifiedVariant, .variantCandidates, .constructUnion,
             .arrayLiteral, .unopenedArrayLiteral, .tupleLiteral, .subscriptAccess, .rangeExpr,
             .rangeSlice, .intrinsicCall, .constructBuffer, .constructObjectDirect,
             .comptimeExpr, .compileError, .reflectCall, .take, .mutBorrow,
             .allocPointer, .convertPointer, .invocation, .createInvocation,
             .tryExpr, .closureExpr, .loweredClosure, .optionalTake, .interpolatedString:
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
                        "cannot derive a borrowed view through a 'sync' pointer"
                    )
                }
            } else if let idx = params.firstIndex(where: { $0.name == src.paramName }), idx < args.count {
                if pathTraversesMultipleMutOrLocalMultiple(args[idx].expr, ctx: ctx) {
                    let kindDesc = params[idx].type.pointerKind?.modifierDescription ?? "sync pointer"
                    throw LilaCompileError.pointerError(
                        "cannot derive a borrowed view through '\(kindDesc)' parameter '\(src.paramName)'"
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
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .numericConvert, .string, .boolean, .selfRef, .unary, .binary,
             .call, .genericCall, .methodCall, .genericMethodCall, .qualifiedGenericCall, .callValue, .functionRef, .methodReference,
             .qualifiedVariant, .variantCandidates, .constructUnion,
             .arrayLiteral, .unopenedArrayLiteral, .tupleLiteral, .subscriptAccess, .rangeExpr,
             .rangeSlice, .intrinsicCall, .constructBuffer, .constructObjectDirect,
             .comptimeExpr, .compileError, .reflectCall, .allocPointer,
             .convertPointer, .invocation, .createInvocation, .tryExpr,
             .closureExpr, .loweredClosure, .optionalTake, .interpolatedString:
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
        try BorrowLockValidator.checkAccess(
            to: path,
            through: expr,
            throughKey: explicitKey,
            isWrite: isWrite,
            ctx: ctx
        )
    }

    // MARK: - Control Flow Helpers

    static func branchAlwaysExits(_ stmts: [LilaStmt]) -> Bool {
        statementsAlwaysExit(stmts, mode: .branchExit)
    }

}
