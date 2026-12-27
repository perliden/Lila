// ClosuresAndWhere.swift
//
// Closure type inference and capture validation, plus statement-level
// `where` clause declaration resolution and checking for LilaTypeChecker.

import Foundation

// Per-closure capture-lowering accumulators shared by the capture handlers below.
private struct ClosureCaptureState {
    var loweredCaptures: [LilaLoweredCapture] = []
    var capturedBindings: [(name: String, type: LilaType)] = []
    var capturedPathMap: [[String]: String] = [:]
    var capturedVarNames: Set<String> = []
    var introducedNames: Set<String> = []
    var capturedPathKeys: Set<[String]> = []
    var capturesSinglePtr = false
    var capturesLocalPtr = false
    var capturesLinkSelf = false
    var capCounter = 0
}

// Result of checking and validating one capture path expression before it is
// recorded into the closure's capture tables.
private struct ValidatedPathCapture {
    let loweredInit: LilaExpr
    let capType: LilaType
    let erasedType: LilaType
    let isLocalCap: Bool
    let isSingleCap: Bool
    let linksSelf: Bool
}

// Result of type-checking a closure body in isolated state.
private struct ClosureBodyCheckResult {
    let loweredBody: [LilaStmt]
    let returnType: LilaType
    let effects: LilaEffectSet
}

// Statement-level `where` helper accepted eagerly (no captures or type inference).
private struct EagerWhereFunc {
    let visibility: LilaVisibility
    let annotations: LilaAnnotations
    let name: String
    let params: [LilaParam]
    let returnType: LilaType
    let isSingleExprBody: Bool
    let body: [LilaStmt]
    let nestedWhere: [LilaStmt]
}

extension LilaTypeChecker {
    // MARK: Closures & Statement-Level `where`

    static func isClosureArgExpr(_ expr: LilaExpr, ctx: CheckContext) -> (isClosure: Bool, hasOmittedParamType: Bool) {
        if case .closureExpr(_, _, let params, _, _, _) = expr {
            return (true, params.contains { $0.type == .inferred })
        }
        if case .variable(let vn) = expr, let pending = ctx.pendingStatementWhereDecls[vn] {
            if case .closureDecl(_, _, _, let params, _, _, _, _) = pending.decl {
                return (true, params.contains { $0.type == .inferred })
            }
            if case .funcDecl(_, _, _, _, _, let params, _, _, _, _) = pending.decl {
                return (true, params.contains { $0.type == .inferred })
            }
            return (true, false)
        }
        return (false, false)
    }

    static func closureShouldDeferForParams(
        pattern: LilaType,
        argExpr: LilaExpr,
        paramNames: Set<String>,
        ctx: CheckContext
    ) -> Bool {
        let (isClos, hasOmitted) = isClosureArgExpr(argExpr, ctx: ctx)
        guard isClos && hasOmitted else { return false }
        let fnSig = pattern.pointeeType ?? pattern
        guard case .function(let pTypes, _, _) = fnSig else { return false }
        return pTypes.contains { containsAnyTypeParam($0.type, paramNames) }
    }

    static func closureExpectedHint(
        from pattern: LilaType,
        paramNames: Set<String>,
        ctx: CheckContext
    ) -> LilaType? {
        let base = pattern.pointeeType ?? pattern
        if case .function(let pTypes, let rType, let effects) = base {
            guard !pTypes.contains(where: { containsAnyTypeParam($0.type, paramNames) }) else {
                return nil
            }
            let hintRet: LilaType = containsAnyTypeParam(rType, paramNames) ? .inferred : rType
            return .function(params: pTypes, returnType: hintRet, effects: effects)
        }
        guard !containsAnyTypeParam(pattern, paramNames) && (isConcreteType(pattern, ctx: ctx) || isAbstractType(pattern, ctx: ctx)) else {
            return nil
        }
        return pattern.pointeeType ?? pattern
    }

    static func extractCapturePathSegments(_ expr: LilaExpr) -> [String]? {
        if case .selfRef = expr {
            return ["self"]
        }
        if case .variable(let name) = expr {
            return [name]
        }
        if case .memberAccess(let target, let member) = expr {
            guard let prefix = extractCapturePathSegments(target) else { return nil }
            return prefix + [member]
        }
        return nil
    }

    static func isPathInCapturedPaths(_ segs: [String], ctx: CheckContext) -> Bool {
        guard !ctx.closureCapturedPaths.isEmpty else { return false }
        for len in stride(from: segs.count, through: 1, by: -1) {
            if ctx.closureCapturedPaths[Array(segs.prefix(len))] != nil {
                return true
            }
        }
        return false
    }

    static func resolveCapturedPathExpr(
        _ segs: [String],
        ctx: CheckContext
    ) -> (synName: String, type: LilaType, remaining: [String])? {
        for len in stride(from: segs.count, through: 1, by: -1) {
            let prefix = Array(segs.prefix(len))
            if let synName = ctx.closureCapturedPaths[prefix],
               let binding = ctx.program.env.lookupVariable(synName) {
                return (synName, binding.type, Array(segs.dropFirst(len)))
            }
        }
        return nil
    }

    private static func checkCapturePathExpr(
        _ segs: [String],
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        if segs.count >= 2 && segs[0] == "self",
           let selfType = ctx.callable.selfType,
           let objDef = try? lookupCheckedObject(for: selfType, ctx: &ctx),
           let fieldDef = objDef.fields.first(where: { $0.name == segs[1] }),
           fieldDef.visibility == .isolated {
            throw LilaCompileError.isolationError(
                "closures in v1 cannot capture isolated field 'self.\(fieldDef.name)' of '\(objDef.name)'"
            )
        }
        var cur: LilaExpr = segs[0] == "self" ? .selfRef : .variable(segs[0])
        for i in 1..<segs.count {
            cur = .memberAccess(target: cur, member: segs[i])
        }
        return try checkExprFull(cur, expectedType: nil, ctx: &ctx)
    }

    private static func validateCopyableOrSharedCapture(
        type capType: LilaType,
        isolation: IsolationOrigin?,
        pathDesc: String,
        isLocalArg: Bool,
        ctx: CheckContext
    ) throws -> (capturesLocalPtr: Bool, capturesSinglePtr: Bool) {
        try forbidComptimeOnlyTypeAtRuntime(capType, contextDesc: "closure capture '\(pathDesc)'", allowComptimeOnly: ctx.callable.isInComptimeContext)
        try PureReadConditionValidator.forbidSyncPtrArgument(type: capType, ctx: ctx)
        if let syncHit = containsSyncPtr(capType, ctx: ctx) {
            throw LilaCompileError.closureError(
                "closures in v1 cannot capture '\(syncHit)' ('\(pathDesc)')"
            )
        }
        if containsSynchronizedObject(capType, env: ctx.program.env) {
            throw LilaCompileError.closureError(
                "closures in v1 cannot capture 'synchronized object' value '\(pathDesc)'"
            )
        }
        if containsIsolatedObject(capType, env: ctx.program.env) {
            throw LilaCompileError.closureError(
                "closures in v1 cannot capture 'isolated object' value '\(pathDesc)'"
            )
        }
        if !satisfiesNoDeinit(
            capType,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        ) {
            throw LilaCompileError.closureError(
                "closures in v1 cannot capture value '\(pathDesc)' of type '\(capType.descriptionName)' (does not satisfy 'NoDeinit')"
            )
        }
        if let origin = isolation {
            throw DiagnosticBuilder.closureCannotCaptureIsolated(varName: pathDesc, origin: origin)
        }
        let isCapCopyable = satisfiesCopyable(
            capType,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        )
        if case .pointer(let pKind, _) = capType {
            if pKind.isLocal {
                if pKind.isMutable {
                    throw LilaCompileError.closureError(
                        "closures in v1 cannot capture 'mut' borrow ('\(pathDesc)')"
                    )
                }
                if !isCapCopyable {
                    throw LilaCompileError.closureError(
                        "local closures in v1 require 'Copyable & NoDeinit' captures; cannot capture non-copyable '\(pathDesc)' of type '\(capType.descriptionName)'"
                    )
                }
                if !isLocalArg {
                    throw LilaCompileError.pointerError("closure capturing '\(pathDesc)' ('\(pKind.modifierDescription)') is strictly local and cannot escape"
                    )
                }
                return (capturesLocalPtr: true, capturesSinglePtr: false)
            }
            if case .multiple(let isMut) = pKind {
                if isMut {
                    if !isCapCopyable {
                        throw LilaCompileError.closureError(
                            "local closures in v1 require 'Copyable & NoDeinit' captures; cannot capture non-copyable '\(pathDesc)' of type '\(capType.descriptionName)'"
                        )
                    }
                    if !isLocalArg {
                        throw LilaCompileError.pointerError(
                            "closure capturing '\(pathDesc)' ('\(capType.descriptionName)') is strictly local and cannot escape"
                        )
                    }
                    return (capturesLocalPtr: true, capturesSinglePtr: false)
                }
                return (capturesLocalPtr: false, capturesSinglePtr: false)
            }
            if case .single = pKind {
                throw LilaCompileError.pointerError("cannot capture 'single' pointer '\(pathDesc)' without 'take'"
                )
            }
        }
        if containsLinkPtr(capType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil {
            if !isCapCopyable {
                throw LilaCompileError.closureError(
                    "local closures in v1 require 'Copyable & NoDeinit' captures; cannot capture non-copyable '\(pathDesc)' of type '\(capType.descriptionName)'"
                )
            }
            if !isLocalArg {
                throw LilaCompileError.pointerError(
                    "closure capturing '\(pathDesc)' ('\(capType.descriptionName)') is strictly local and cannot escape"
                )
            }
            return (capturesLocalPtr: true, capturesSinglePtr: false)
        }
        if !satisfiesEscapable(
            capType,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        ) {
            if !isCapCopyable {
                throw LilaCompileError.closureError(
                    "local closures in v1 require 'Copyable & NoDeinit' captures; cannot capture non-copyable '\(pathDesc)' of type '\(capType.descriptionName)'"
                )
            }
            if !isLocalArg {
                throw LilaCompileError.pointerError("closure capturing local view '\(pathDesc)' ('\(capType.descriptionName)') is strictly local and cannot escape"
                )
            }
            return (capturesLocalPtr: true, capturesSinglePtr: false)
        }
        if isNonCopyable(capType, ctx: ctx) {
            throw LilaCompileError.pointerError("cannot capture non-copyable value '\(pathDesc)' of type '\(capType.descriptionName)'; wrap in 'single (const | mut) ptr' and capture via 'take'"
            )
        }
        return (capturesLocalPtr: false, capturesSinglePtr: false)
    }

    // Resolve a type annotation written on a closure/where helper, substituting self and associated types.
    private static func resolveClosureAnnotationType(_ raw: LilaType, ctx: CheckContext) throws -> LilaType {
        let r = try ctx.program.env.resolveType(
            raw,
            activeTypeParams: ctx.callable.activeTypeParams,
            allowInternalBuffer: ctx.callable.isInsideStdlib,
            assocNames: Set(ctx.callable.associatedTypes.keys),
            boundAssociatedTypes: ctx.callable.associatedTypes
        )
        let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
        let assocResolved = try resolveAssociatedType(selfResolved, ctx: ctx)
        return try substituteType(assocResolved, map: [:], selfType: ctx.callable.selfType, ctx: ctx)
    }

    private static func validatePathCapture(
        segs: [String],
        pathDesc: String,
        isLocalArg: Bool,
        ctx: inout CheckContext
    ) throws -> ValidatedPathCapture {
        let (loweredInit, capType, capIso) = try checkCapturePathExpr(segs, ctx: &ctx)
        let (isLocalCap, isSingleCap) = try validateCopyableOrSharedCapture(
            type: capType,
            isolation: capIso,
            pathDesc: pathDesc,
            isLocalArg: isLocalArg,
            ctx: ctx
        )
        let linksSelf = containsLinkPtr(capType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil
        return ValidatedPathCapture(
            loweredInit: loweredInit,
            capType: capType,
            erasedType: ctx.program.env.eraseToRuntimeType(capType),
            isLocalCap: isLocalCap,
            isSingleCap: isSingleCap,
            linksSelf: linksSelf
        )
    }

    private static func applyPathCapture(
        _ capture: ValidatedPathCapture,
        name: String,
        state: inout ClosureCaptureState
    ) {
        state.capturesLocalPtr = state.capturesLocalPtr || capture.isLocalCap
        state.capturesSinglePtr = state.capturesSinglePtr || capture.isSingleCap
        if capture.linksSelf {
            state.capturesLinkSelf = true
        }
        state.loweredCaptures.append(LilaLoweredCapture(
            name: name,
            type: capture.erasedType,
            initExpr: capture.loweredInit,
            isOwnedMove: false
        ))
        state.capturedBindings.append((name: name, type: capture.capType))
        state.capturedVarNames.insert(name)
    }

    private static func handleMoveVarCapture(
        varName: String,
        paramNameSet: Set<String>,
        ctx: inout CheckContext,
        state: inout ClosureCaptureState
    ) throws {
        try PureReadConditionValidator.forbidTake(ctx: ctx)
        guard state.introducedNames.insert(varName).inserted else {
            throw DiagnosticBuilder.duplicateClosureCapture(name: varName, isAlias: false)
        }
        if paramNameSet.contains(varName) {
            throw DiagnosticBuilder.closureCaptureConflictsWithParam(name: varName, isAlias: false)
        }
        guard let (binding, depth) = ctx.program.env.lookupVariableWithDepth(varName) else {
            throw LilaCompileError.undefinedVariable(varName)
        }
        try checkWhereCaptureAllowed(name: varName, depth: depth, ctx: ctx)
        if ctx.closureCapturedVarNames.contains(varName) {
            throw LilaCompileError.closureError(
                "'\(varName)' is captured by the closure and cannot be given away inside it, because the closure may be called more than once"
            )
        }
        if ctx.callable.isInStructDeinit, depth == ctx.callable.structDeinitFieldScopeDepth, ctx.callable.structDeinitFields.contains(varName) {
            throw LilaCompileError.pointerError("'take' can only be applied to a whole variable of 'single' pointer type"
            )
        }
        let varKey = VarKey(scopeDepth: depth, name: varName)
        if ctx.flow.movedVariables.contains(varKey) || ctx.pendingWhereMovedVars.contains(varName) {
            throw LilaCompileError.pointerError("use of moved variable '\(varName)' after 'take'"
            )
        }
        let takePath = binding.localOrigin ?? AccessPath(rootScopeDepth: depth, rootName: varName, fields: [])
        if ctx.flow.iteratedPaths.contains(where: { $0.overlaps(takePath) }) {
            throw LilaCompileError.pointerError("cannot transfer '\(varName)' via 'take' while iterating over it in 'for..in'"
            )
        }
        if depth == 0 {
            try checkGlobalWritePath(.variable(varName), ctx: &ctx)
        } else {
            try checkVariableAccessEffects(name: varName, depth: depth, binding: binding, access: .readWrite, ctx: &ctx)
        }
        try checkBorrowLocks(
            accessing: AccessPath(rootScopeDepth: depth, rootName: varName, fields: []),
            isWrite: true,
            ctx: ctx
        )
        if let isoOrigin = ctx.flow.isolatedVariables[varKey] ?? binding.isolationOrigin {
            throw DiagnosticBuilder.closureCannotCaptureIsolated(varName: varName, origin: isoOrigin)
        }
        if containsSynchronizedObject(binding.type, env: ctx.program.env) {
            throw LilaCompileError.closureError(
                "closures in v1 cannot capture 'synchronized object' value '\(varName)'"
            )
        }
        if containsIsolatedObject(binding.type, env: ctx.program.env) {
            throw LilaCompileError.closureError(
                "closures in v1 cannot capture 'isolated object' value '\(varName)'"
            )
        }
        if let syncHit = containsSyncPtr(binding.type, ctx: ctx) {
            throw LilaCompileError.closureError(
                "closures in v1 cannot capture '\(syncHit)' ('\(varName)')"
            )
        }
        if !satisfiesNoDeinit(
            binding.type,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        ) {
            throw LilaCompileError.closureError(
                "closures in v1 cannot capture value '\(varName)' of type '\(binding.type.descriptionName)' (does not satisfy 'NoDeinit')"
            )
        }
        if isOptionalSinglePtr(binding.type) != nil {
            let (optTakeExpr, optType) = try checkOptionalTake(targetExpr: .variable(varName), expectedType: nil, ctx: &ctx)
            ctx.program.strictness.markVariableRead(scopeDepth: depth, name: varName)
            state.capturesSinglePtr = true
            let erasedType = ctx.program.env.eraseToRuntimeType(optType)
            state.loweredCaptures.append(LilaLoweredCapture(
                name: varName,
                type: erasedType,
                initExpr: optTakeExpr,
                isOwnedMove: true
            ))
            state.capturedBindings.append((name: varName, type: optType))
            state.capturedVarNames.insert(varName)
        } else {
            guard case .pointer(let ptrKind, _) = binding.type else {
                throw LilaCompileError.pointerError("'take' can only be applied to a whole variable of 'single (const | mut) ptr' type or an 'Optional<single (const | mut) ptr>' place, found '\(binding.type.descriptionName)'"
                )
            }
            if ptrKind.isLocal {
                throw LilaCompileError.pointerError("local access '\(varName)' cannot escape via 'take'"
                )
            }
            guard case .single = ptrKind else {
                throw LilaCompileError.pointerError("'take' requires a 'single (const | mut) ptr' variable, found '\(binding.type.descriptionName)'"
                )
            }
            ctx.flow.markMoved(varKey)
            ctx.program.strictness.markVariableRead(scopeDepth: depth, name: varName)
            state.capturesSinglePtr = true
            let erasedType = ctx.program.env.eraseToRuntimeType(binding.type)
            state.loweredCaptures.append(LilaLoweredCapture(
                name: varName,
                type: erasedType,
                initExpr: .take(.variable(varName)),
                isOwnedMove: true
            ))
            state.capturedBindings.append((name: varName, type: binding.type))
            state.capturedVarNames.insert(varName)
        }
    }

    private static func handleAliasPathCapture(
        alias: String,
        segs: [String],
        paramNameSet: Set<String>,
        isLocalArg: Bool,
        ctx: inout CheckContext,
        state: inout ClosureCaptureState
    ) throws {
        guard state.introducedNames.insert(alias).inserted else {
            throw DiagnosticBuilder.duplicateClosureCapture(name: alias, isAlias: true)
        }
        if paramNameSet.contains(alias) {
            throw DiagnosticBuilder.closureCaptureConflictsWithParam(name: alias, isAlias: true)
        }
        let pathDesc = segs.joined(separator: ".")
        let capture = try validatePathCapture(segs: segs, pathDesc: pathDesc, isLocalArg: isLocalArg, ctx: &ctx)
        applyPathCapture(capture, name: alias, state: &state)
    }

    private static func handleCopyPathCapture(
        segs: [String],
        paramNameSet: Set<String>,
        isLocalArg: Bool,
        ctx: inout CheckContext,
        state: inout ClosureCaptureState
    ) throws {
        let pathDesc = segs.joined(separator: ".")
        guard state.capturedPathKeys.insert(segs).inserted else {
            throw DiagnosticBuilder.duplicateClosureCapture(name: pathDesc, isAlias: false)
        }
        if segs.count == 1 && segs[0] != "self" {
            let varName = segs[0]
            guard state.introducedNames.insert(varName).inserted else {
                throw DiagnosticBuilder.duplicateClosureCapture(name: varName, isAlias: false)
            }
            if paramNameSet.contains(varName) {
                throw DiagnosticBuilder.closureCaptureConflictsWithParam(name: varName, isAlias: false)
            }
            if let (binding, depth) = ctx.program.env.lookupVariableWithDepth(varName) {
                try checkWhereCaptureAllowed(name: varName, depth: depth, ctx: ctx)
                let varKey = VarKey(scopeDepth: depth, name: varName)
                if ctx.flow.movedVariables.contains(varKey) || ctx.pendingWhereMovedVars.contains(varName) {
                    throw LilaCompileError.pointerError("use of moved variable '\(varName)' after 'take'"
                    )
                }
                try checkVariableAccessEffects(name: varName, depth: depth, binding: binding, access: .read, ctx: &ctx)
                try checkBorrowLocks(
                    accessing: AccessPath(rootScopeDepth: depth, rootName: varName, fields: []),
                    isWrite: false,
                    ctx: ctx
                )
            }
            let capture = try validatePathCapture(segs: segs, pathDesc: pathDesc, isLocalArg: isLocalArg, ctx: &ctx)
            applyPathCapture(capture, name: varName, state: &state)
        } else {
            let capture = try validatePathCapture(segs: segs, pathDesc: pathDesc, isLocalArg: isLocalArg, ctx: &ctx)
            let synName = "__cap_\(state.capCounter)_\(segs.joined(separator: "_"))"
            state.capCounter += 1
            applyPathCapture(capture, name: synName, state: &state)
            state.capturedPathMap[segs] = synName
        }
    }

    private static func resolveClosureParams(
        _ params: [LilaParam],
        isLocalArg: Bool,
        expectedFunction: (params: [LilaType], ret: LilaType, effects: LilaEffectSet)?,
        nameHint: String?,
        ctx: inout CheckContext
    ) throws -> [LilaParam] {
        // Resolve parameter types
        var resolvedParams: [LilaParam] = []
        resolvedParams.reserveCapacity(params.count)
        for (i, param) in params.enumerated() {
            let pType: LilaType
            if param.type == .inferred {
                if !isLocalArg {
                    throw LilaCompileError.closureError(
                        "standalone closure parameter '\(param.name)' must have an explicit type"
                    )
                }
                guard let exp = expectedFunction else {
                    throw LilaCompileError.closureError(
                        "cannot infer type for closure parameter '\(param.name)'"
                    )
                }
                guard i < exp.params.count else {
                    throw LilaCompileError.argumentCountMismatch(expected: exp.params.count, actual: params.count)
                }
                let candidate = exp.params[i]
                if candidate == .inferred {
                    throw LilaCompileError.closureError(
                        "cannot infer type for closure parameter '\(param.name)'"
                    )
                }
                pType = candidate
            } else {
                pType = try resolveClosureAnnotationType(param.type, ctx: ctx)
            }
            if pType == .void || ctx.program.env.eraseToRuntimeType(pType) == .void {
                throw LilaCompileError.voidVariable(param.name)
            }
            try forbidComptimeOnlyTypeAtRuntime(pType, contextDesc: "closure parameter '\(param.name)'", allowComptimeOnly: ctx.callable.isInComptimeContext)
            try validatePointerType(pType, position: .param(callable: nameHint ?? "closure", name: param.name), isTake: param.isTake, isMutable: param.isMutable, ctx: ctx)
            try ensureTypeReady(pType, ctx: &ctx)
            resolvedParams.append(LilaParam(name: param.name, type: pType, isTake: param.isTake, isComptime: param.isComptime, isMutable: param.isMutable))
        }
        return resolvedParams
    }

    private static func resolveClosureReturnType(
        _ returnType: LilaType?,
        isLocalArg: Bool,
        isSingleExprBody: Bool,
        expectedReturn: LilaType?,
        nameHint: String?,
        ctx: inout CheckContext
    ) throws -> LilaType? {
        // Resolve explicit or expected return type (nil = infer from body when local)
        if let rawRet = returnType {
            let subRet = try resolveClosureAnnotationType(rawRet, ctx: ctx)
            try forbidComptimeOnlyTypeAtRuntime(subRet, contextDesc: "closure return type", allowComptimeOnly: ctx.callable.isInComptimeContext)
            if subRet != .void {
                try validatePointerType(subRet, position: .returnType(callable: nameHint ?? "closure"), isTake: false, ctx: ctx)
                try ensureTypeReady(subRet, ctx: &ctx)
            }
            return subRet
        }
        if !isLocalArg {
            if isSingleExprBody {
                throw LilaCompileError.closureError(
                    "standalone single-expression closure must declare an explicit return type '-> ReturnType'"
                )
            }
            return .void
        }
        if let expR = expectedReturn, expR != .inferred {
            return expR
        }
        return nil
    }

    private static func checkClosureBody(
        annotations: LilaAnnotations,
        resolvedParams: [LilaParam],
        resolvedExplicitReturnType: LilaType?,
        capturedBindings: [(name: String, type: LilaType)],
        capturedPathMap: [[String]: String],
        capturedVarNames: Set<String>,
        closureAllowedEffects: LilaEffectSet,
        whereDecls: [LilaStmt],
        body: [LilaStmt],
        isLocalArg: Bool,
        nameHint: String?,
        closureFnName: String,
        ctx: inout CheckContext
    ) throws -> ClosureBodyCheckResult {
        var finalEffects: LilaEffectSet = closureAllowedEffects
        var finalReturnType: LilaType = resolvedExplicitReturnType ?? .void
        var loweredBody: [LilaStmt] = []

        try ctx.withSavedState { bodyCtx in
            bodyCtx.resetStatementWhereState()

            let hadLocalSelf = (bodyCtx.callable.selfMode == .initializing || bodyCtx.callable.selfMode == .deinitializing || bodyCtx.callable.enclosingLocalSelfContext)
            bodyCtx.flow.resetForCallable()
            bodyCtx.callable.key = nil
            bodyCtx.callable.syncObjectName = nil
            bodyCtx.callable.isInsideSyncContext = false
            bodyCtx.callable.selfMode = nil
            bodyCtx.callable.enclosingLocalSelfContext = hadLocalSelf
            bodyCtx.callable.isInStructDeinit = false
            bodyCtx.lastExprProvenance = .empty
            bodyCtx.callable.lifetime = nil
            bodyCtx.isCheckingLocalClosureArg = false
            bodyCtx.readOnlyConditionContext = nil
            bodyCtx.closureCapturedVarNames = capturedVarNames
            bodyCtx.closureCapturedPaths = capturedPathMap
            bodyCtx.closureInferredImpure = false
            bodyCtx.callable.allowedEffects = closureAllowedEffects
            bodyCtx.callable.usedEffects = .pure
            bodyCtx.callable.invokedEffectAgnosticRequirement = false
            bodyCtx.callable.violatesPurity = paramsHavePurityViolation(resolvedParams, env: bodyCtx.program.env, activeTypeParams: bodyCtx.callable.activeTypeParams)
            try validatePureSignature(params: resolvedParams, context: nameHint ?? closureFnName, isPure: closureAllowedEffects.isPure, env: bodyCtx.program.env, activeTypeParams: bodyCtx.callable.activeTypeParams)
            bodyCtx.callable.returnType = resolvedExplicitReturnType ?? .inferred
            bodyCtx.closureInferredReturnTypes = (resolvedExplicitReturnType == nil) ? [] : nil

            var preWhereStmts: [LilaStmt] = []
            var pushedWhereScope = false
            defer {
                if pushedWhereScope {
                    let wScopeIdx = bodyCtx.program.env.scopes.count - 1
                    _ = bodyCtx.program.emittedMonoDeclsByDepth.removeValue(forKey: wScopeIdx)
                    bodyCtx.popScope()
                }
            }
            if !whereDecls.isEmpty {
                bodyCtx.program.env.pushScope()
                pushedWhereScope = true
                let wScopeIdx = bodyCtx.program.env.scopes.count - 1
                bodyCtx.whereCaptureGuard = WhereCaptureGuard(
                    minAllowedScopeDepth: wScopeIdx,
                    enclosingDisplayName: nameHint ?? closureFnName
                )
                bodyCtx.whereCheckContext = WhereCheckContext(
                    enclosingDisplayName: nameHint ?? closureFnName,
                    enclosingAllowedEffects: closureAllowedEffects
                )
                preWhereStmts = try checkStatementListWithDeclarations(
                    whereDecls,
                    isTopLevelProgram: false,
                    isInteractiveRoot: false,
                    ctx: &bodyCtx
                )
            }

            bodyCtx.program.env.pushScope()
            defer { bodyCtx.popScope() }
            let bodyScopeIdx = bodyCtx.program.env.scopes.count - 1
            bodyCtx.callable.scopeDepth = bodyScopeIdx
            bodyCtx.callable.paramNames = Set(resolvedParams.map(\.name))
            bodyCtx.callable.params = resolvedParams
            bodyCtx.callable.paramScopeDepth = bodyScopeIdx

            // Bind captures first (params shadow or conflict already checked)
            for capBinding in capturedBindings {
                let isLocal = capBinding.type.pointerKind?.isLocal ?? false
                let isLinkCap = containsLinkPtr(capBinding.type, env: bodyCtx.program.env, activeTypeParams: bodyCtx.callable.activeTypeParams) != nil
                bodyCtx.program.env.scopes[bodyScopeIdx].variables[capBinding.name] = CheckedVarBinding(
                    type: capBinding.type,
                    isMutable: false,
                    containsLocalAccess: isLocal,
                    derivedThroughLink: isLinkCap
                )
                let suppressUnused = capBinding.name.hasPrefix("__cap_")
                bodyCtx.program.strictness.registerParameter(
                    scopeDepth: bodyScopeIdx,
                    name: capBinding.name,
                    callable: nameHint ?? closureFnName,
                    type: capBinding.type,
                    level: suppressUnused ? .easy : bodyCtx.callable.strictness,
                    allowedWarnings: bodyCtx.callable.allowedWarnings
                )
            }

            // Bind closure parameters
            for param in resolvedParams {
                let isLocal = param.type.pointerKind?.isLocal ?? false
                bodyCtx.program.env.scopes[bodyScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(
                    for: param,
                    containsLocalAccess: isLocal
                )
                bodyCtx.program.strictness.registerParameter(
                    scopeDepth: bodyScopeIdx,
                    name: param.name,
                    callable: nameHint ?? closureFnName,
                    type: param.type,
                    level: bodyCtx.callable.strictness,
                    allowedWarnings: bodyCtx.callable.allowedWarnings
                )
            }

            let pendingDeinitStart = bodyCtx.program.pendingLocalDeinitChecks.count
            let checkedBody = try checkStatementList(body, ctx: &bodyCtx)
            try drainPendingLocalDeinitChecks(from: pendingDeinitStart, ctx: &bodyCtx)
            loweredBody = preWhereStmts + checkedBody

            if let explicitRet = resolvedExplicitReturnType {
                finalReturnType = explicitRet
            } else if let collectedRets = bodyCtx.closureInferredReturnTypes {
                if collectedRets.isEmpty {
                    finalReturnType = .void
                } else {
                    let firstRet = collectedRets[0]
                    for r in collectedRets.dropFirst() {
                        guard isTypeAssignable(r, to: firstRet) else {
                            throw LilaCompileError.typeMismatch(
                                expected: firstRet.descriptionName,
                                actual: r.descriptionName
                            )
                        }
                    }
                    finalReturnType = firstRet
                }
            }
            if finalReturnType != .void {
                if containsLocalType(finalReturnType, env: bodyCtx.program.env, activeTypeParams: bodyCtx.callable.activeTypeParams) {
                    throw LilaCompileError.pointerError("closure cannot return local view '\(finalReturnType.descriptionName)'"
                    )
                }
            }
            try enforceDefiniteReturn(body: checkedBody, returnType: finalReturnType, callableName: nameHint ?? "<closure>")

            if let explicitEffects = annotations.sideEffects {
                finalEffects = explicitEffects
            } else if isLocalArg {
                if !bodyCtx.callable.violatesPurity && !bodyCtx.callable.usedEffects.hasAmbientEffects && !bodyCtx.closureInferredImpure {
                    finalEffects = .pure
                } else if !bodyCtx.callable.usedEffects.hasAmbientEffects {
                    finalEffects = .contained
                } else {
                    finalEffects = LilaEffectSet.normalizedAmbient(bodyCtx.callable.usedEffects)
                }
            } else {
                finalEffects = .unannotatedDefault
            }
        }
        return ClosureBodyCheckResult(
            loweredBody: loweredBody,
            returnType: finalReturnType,
            effects: finalEffects
        )
    }

    private static func validateClosureAnnotations(
        _ annotations: LilaAnnotations
    ) throws {
        if let badAnnotation = annotations.rawNames.first(where: { $0 != "sideEffects" }) {
            throw LilaCompileError.closureError(
                "unsupported annotation '@\(badAnnotation)' on closure; v1 supports only '@sideEffects(...)'"
            )
        }
        if let se = annotations.sideEffects, se.hasAnyGlobals {
            throw LilaCompileError.closureError(
                "closures in v1 cannot declare 'Globals' side effects"
            )
        }
    }

    static func checkClosureExpr(
        annotations: LilaAnnotations,
        captures: [LilaCaptureSpec],
        params: [LilaParam],
        returnType: LilaType?,
        isSingleExprBody: Bool,
        body: [LilaStmt],
        whereDecls: [LilaStmt],
        isLocalArg: Bool,
        expectedType: LilaType?,
        nameHint: String?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType) {
        try validateClosureAnnotations(annotations)
        ctx.program.strictness.checkRedundantSideEffects(
            annotations: annotations,
            level: ctx.callable.strictness,
            suppress: ctx.callable.isCheckingMonomorphizedCopy,
            allowedWarnings: ctx.callable.allowedWarnings.union(annotations.allowedWarnings)
        )

        let closureAllowedEffects: LilaEffectSet = annotations.sideEffects ?? .unannotatedDefault

        let expFn: (params: [LilaType], ret: LilaType, effects: LilaEffectSet)? = {
            guard let exp = expectedType else { return nil }
            let base = exp.pointeeType ?? exp
            if case .function(let p, let r, let e) = base {
                return (p.map(\.type), r, e)
            }
            return nil
        }()

        let resolvedParams = try resolveClosureParams(
            params,
            isLocalArg: isLocalArg,
            expectedFunction: expFn,
            nameHint: nameHint,
            ctx: &ctx
        )
        let resolvedExplicitReturnType = try resolveClosureReturnType(
            returnType,
            isLocalArg: isLocalArg,
            isSingleExprBody: isSingleExprBody,
            expectedReturn: expFn?.ret,
            nameHint: nameHint,
            ctx: &ctx
        )

        // Evaluate and validate captures in caller scope BEFORE entering closure scope
        var captureState = ClosureCaptureState()
        let paramNameSet = Set(resolvedParams.map(\.name))
        for cap in captures {
            switch cap {
            case .moveVar(let varName):
                try handleMoveVarCapture(
                    varName: varName,
                    paramNameSet: paramNameSet,
                    ctx: &ctx,
                    state: &captureState
                )
            case .aliasPath(let alias, let segs):
                try handleAliasPathCapture(
                    alias: alias,
                    segs: segs,
                    paramNameSet: paramNameSet,
                    isLocalArg: isLocalArg,
                    ctx: &ctx,
                    state: &captureState
                )
            case .copyPath(let segs):
                try handleCopyPathCapture(
                    segs: segs,
                    paramNameSet: paramNameSet,
                    isLocalArg: isLocalArg,
                    ctx: &ctx,
                    state: &captureState
                )
            }
        }

        if captureState.capturesLocalPtr && captureState.capturesSinglePtr {
            throw LilaCompileError.closureError(
                "local closures ('view (...) -> R') require 'Copyable & NoDeinit' captures and cannot combine a local/link capture with 'take'"
            )
        }

        // Synthesize lowered closure function name
        let closureFnName = ctx.freshSyntheticName(for: "__closure")

        // Type-check closure body in isolated state
        let bodyResult = try ctx.withAllowedWarnings(annotations.allowedWarnings) { ctx in
            try checkClosureBody(
                annotations: annotations,
                resolvedParams: resolvedParams,
                resolvedExplicitReturnType: resolvedExplicitReturnType,
                capturedBindings: captureState.capturedBindings,
                capturedPathMap: captureState.capturedPathMap,
                capturedVarNames: captureState.capturedVarNames,
                closureAllowedEffects: closureAllowedEffects,
                whereDecls: whereDecls,
                body: body,
                isLocalArg: isLocalArg,
                nameHint: nameHint,
                closureFnName: closureFnName,
                ctx: &ctx
            )
        }

        let builtClosure = ClosureLifter.buildLoweredClosure(
            name: closureFnName,
            effects: bodyResult.effects,
            captures: captureState.loweredCaptures,
            params: resolvedParams,
            returnType: bodyResult.returnType,
            body: bodyResult.loweredBody,
            capturesLocalPtr: captureState.capturesLocalPtr,
            capturesSinglePtr: captureState.capturesSinglePtr,
            env: ctx.program.env
        )
        if captureState.capturesLinkSelf {
            let selfRoot = ProvenanceRoot(path: AccessPath(rootScopeDepth: -1, rootName: "self", fields: []), mode: .read)
            ctx.lastExprProvenance = TwoComponentProvenance(inherited: [selfRoot])
            ctx.lastExprDerivedThroughLink = true
        }
        return builtClosure
    }

    static func checkClosureDeclStmt(
        annotations: LilaAnnotations,
        name: String,
        captures: [LilaCaptureSpec],
        params: [LilaParam],
        returnType: LilaType?,
        isSingleExprBody: Bool,
        body: [LilaStmt],
        whereDecls: [LilaStmt],
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        let scopeIdx = ctx.program.env.scopes.count - 1
        if LilaType.builtInTypeNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInType(name)
        }
        if LilaType.builtInTypespecNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInTypespec(name)
        }
        if ctx.program.env.scopes[scopeIdx].variables[name] != nil || ctx.program.env.scopes[scopeIdx].functions[name] != nil {
            throw LilaCompileError.duplicateVariable(name)
        }

        let (loweredClosure, closureType) = try checkClosureExpr(
            annotations: annotations,
            captures: captures,
            params: params,
            returnType: returnType,
            isSingleExprBody: isSingleExprBody,
            body: body,
            whereDecls: whereDecls,
            isLocalArg: false,
            expectedType: nil,
            nameHint: name,
            ctx: &ctx
        )
        return try ClosureLifter.lowerClosureDeclBinding(
            name: name,
            loweredClosure: loweredClosure,
            closureType: closureType,
            ctx: &ctx
        )
    }

    static func resolvePendingStmtWhereDecl(
        name: String,
        expectedType: LilaType?,
        isLocalArg: Bool,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        guard var pending = ctx.pendingStatementWhereDecls[name] else {
            throw LilaCompileError.undefinedVariable(name)
        }
        if let resolvedType = pending.resolvedType {
            guard let (_, depth) = ctx.program.env.lookupVariableWithDepth(pending.mangledName) else {
                throw LilaCompileError.undefinedVariable(name)
            }
            let varKey = VarKey(scopeDepth: depth, name: pending.mangledName)
            if ctx.flow.movedVariables.contains(varKey) {
                throw LilaCompileError.pointerError("use of moved closure '\(name)' after 'take'"
                )
            }
            if resolvedType.pointerKind?.isLocal == true && !isLocalArg {
                throw LilaCompileError.pointerError("closure '\(name)' capturing local pointer cannot escape local call site"
                )
            }
            ctx.program.strictness.markVariableRead(scopeDepth: depth, name: pending.mangledName)
            return (.variable(pending.mangledName), resolvedType, nil)
        }

        let loweredExpr: LilaExpr
        let resolvedType: LilaType

        switch pending.decl {
        case .closureDecl(let annotations, let declName, let captures, let params, let returnType, let isSingleExprBody, let body, let whereDecls):
            for cap in captures {
                if case .moveVar(let movedVar) = cap {
                    ctx.pendingWhereMovedVars.remove(movedVar)
                }
            }
            (loweredExpr, resolvedType) = try checkClosureExpr(
                annotations: annotations,
                captures: captures,
                params: params,
                returnType: returnType,
                isSingleExprBody: isSingleExprBody,
                body: body,
                whereDecls: whereDecls,
                isLocalArg: isLocalArg,
                expectedType: isLocalArg ? expectedType : nil,
                nameHint: declName,
                ctx: &ctx
            )

        case .funcDecl(_, let annotations, _, let declName, _, let params, let returnType, let isSingleExpr, let body, let whereDecls):
            (loweredExpr, resolvedType) = try checkClosureExpr(
                annotations: annotations,
                captures: [],
                params: params,
                returnType: returnType,
                isSingleExprBody: isSingleExpr,
                body: body,
                whereDecls: whereDecls,
                isLocalArg: isLocalArg,
                expectedType: isLocalArg ? expectedType : nil,
                nameHint: declName,
                ctx: &ctx
            )

        default:
            throw LilaCompileError.closureError("statement-level 'where' only supports 'fn' declarations")
        }

        if resolvedType.pointerKind?.isLocal == true && !isLocalArg {
            throw LilaCompileError.pointerError("closure '\(name)' capturing local pointer cannot escape local call site"
            )
        }

        let scopeIdx = ctx.program.env.scopes.count - 1
        let isLocal = resolvedType.pointerKind?.isLocal ?? false
        ctx.program.env.scopes[scopeIdx].variables[pending.mangledName] = CheckedVarBinding(
            type: resolvedType,
            isMutable: false,
            containsLocalAccess: isLocal
        )
        ctx.program.strictness.registerLocal(
            scopeDepth: scopeIdx,
            name: pending.mangledName,
            isMutable: false,
            isEntryGlobal: (scopeIdx == 0),
            type: resolvedType,
            level: ctx.callable.strictness,
            trackUnexaminedResult: false,
            allowedWarnings: ctx.callable.allowedWarnings
        )
        ctx.program.strictness.markVariableRead(scopeDepth: scopeIdx, name: pending.mangledName)

        let erasedType = ctx.program.env.eraseToRuntimeType(resolvedType)
        let declStmt = LilaStmt.letDecl(name: pending.mangledName, type: erasedType, value: loweredExpr)
        ctx.emittedStatementWhereStmts.append(declStmt)

        pending.resolvedType = resolvedType
        ctx.pendingStatementWhereDecls[name] = pending

        return (.variable(pending.mangledName), resolvedType, nil)
    }

    private static func registerDeferredWhereClosure(
        decl: LilaStmt,
        name: String,
        ctx: inout CheckContext,
        deferredNames: inout [String]
    ) {
        let mangled = ctx.freshSyntheticName(for: "__stmt_closure_\(name)")
        ctx.pendingStatementWhereDecls[name] = PendingStmtWhereDecl(
            mangledName: mangled,
            decl: decl
        )
        deferredNames.append(name)
    }

    private static func checkEagerWhereFuncs(
        _ eagerFuncs: [EagerWhereFunc],
        scopeIdx: Int,
        savedFunctions: inout [String: CheckedFunctionSig?],
        ctx: inout CheckContext
    ) throws -> [LilaStmt] {
        guard !eagerFuncs.isEmpty else { return [] }
        let savedGuard = ctx.whereCaptureGuard
        let savedWhereCtx = ctx.whereCheckContext
        ctx.whereCaptureGuard = WhereCaptureGuard(
            minAllowedScopeDepth: scopeIdx + 1,
            enclosingDisplayName: "<statement where>"
        )
        ctx.whereCheckContext = WhereCheckContext(
            enclosingDisplayName: "<statement where>",
            enclosingAllowedEffects: ctx.callable.allowedEffects
        )
        defer {
            ctx.whereCaptureGuard = savedGuard
            ctx.whereCheckContext = savedWhereCtx
        }

        var preResolvedEager: [(vis: LilaVisibility, localName: String, sig: CheckedFunctionSig, body: [LilaStmt], nestedWhere: [LilaStmt])] = []
        for fn in eagerFuncs {
            let canonical = ctx.freshSyntheticName(for: "__stmt_where_\(fn.name)")
            let resolvedParams: [LilaParam] = try fn.params.map { p in
                let t = try resolveClosureAnnotationType(p.type, ctx: ctx)
                try validatePointerType(t, position: .param(callable: fn.name, name: p.name), isTake: p.isTake, ctx: ctx)
                try ensureTypeReady(t, ctx: &ctx)
                return LilaParam(name: p.name, type: t, isTake: p.isTake, isComptime: p.isComptime)
            }
            let resolvedRet = try resolveClosureAnnotationType(fn.returnType, ctx: ctx)
            if resolvedRet != .void {
                try validatePointerType(resolvedRet, position: .returnType(callable: fn.name), isTake: false, ctx: ctx)
                try ensureTypeReady(resolvedRet, ctx: &ctx)
            }
            let sig = CheckedFunctionSig(
                annotations: fn.annotations,
                isComptime: false,
                canonicalName: canonical,
                callGraphID: canonical,
                typeParams: [],
                params: resolvedParams,
                returnType: resolvedRet,
                isSingleExprBody: fn.isSingleExprBody,
                definingScopeDepth: scopeIdx
            )
            savedFunctions[fn.name] = ctx.program.env.scopes[scopeIdx].functions[fn.name]
            ctx.program.env.scopes[scopeIdx].functions[fn.name] = sig
            preResolvedEager.append((vis: fn.visibility, localName: fn.name, sig: sig, body: fn.body, nestedWhere: fn.nestedWhere))
        }

        var eagerLoweredDecls: [LilaStmt] = []
        for item in preResolvedEager {
            let sig = item.sig
            if let loweredFn = try checkStatement(
                .funcDecl(
                    visibility: item.vis,
                    annotations: sig.annotations,
                    isComptime: sig.isComptime,
                    name: item.localName,
                    typeParams: [],
                    params: sig.params,
                    returnType: sig.returnType,
                    isSingleExprBody: sig.isSingleExprBody,
                    body: item.body,
                    whereDecls: item.nestedWhere
                ),
                ctx: &ctx
            ) {
                if ctx.callable.activeTypeParams.isEmpty {
                    ctx.program.env.instantiatedFunctions[sig.canonicalName] = sig
                    ctx.program.emittedMonoDeclsByDepth[0, default: []].append(loweredFn)
                } else {
                    eagerLoweredDecls.append(loweredFn)
                }
            }
        }
        return eagerLoweredDecls
    }

    static func checkStmtWithWhere(
        _ innerStmt: LilaStmt,
        whereDecls: [LilaStmt],
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        let savedPending = ctx.pendingStatementWhereDecls
        let savedMoved = ctx.pendingWhereMovedVars
        defer {
            ctx.pendingStatementWhereDecls = savedPending
            ctx.pendingWhereMovedVars = savedMoved
        }

        let scopeIdx = ctx.program.env.scopes.count - 1
        var seenNames: Set<String> = []
        var eagerFuncs: [EagerWhereFunc] = []
        var deferredNames: [String] = []

        for decl in whereDecls {
            switch decl {
            case .closureDecl(let annotations, let name, let captures, let params, let returnType, let isSingleExprBody, let body, let nestedWhere):
                try validateClosureAnnotations(annotations)
                guard seenNames.insert(name).inserted else {
                    throw LilaCompileError.duplicateDeclaration(name)
                }
                if captures.isEmpty && params.allSatisfy({ $0.type != .inferred }),
                   let explicitRet = returnType, explicitRet != .inferred {
                    eagerFuncs.append(EagerWhereFunc(
                        visibility: .private,
                        annotations: annotations,
                        name: name,
                        params: params,
                        returnType: explicitRet,
                        isSingleExprBody: isSingleExprBody,
                        body: body,
                        nestedWhere: nestedWhere
                    ))
                    continue
                }
                for cap in captures {
                    if case .moveVar(let movedVar) = cap {
                        if !ctx.pendingWhereMovedVars.insert(movedVar).inserted {
                            throw LilaCompileError.pointerError("use of moved variable '\(movedVar)' after 'take'"
                            )
                        }
                    }
                }
                registerDeferredWhereClosure(decl: decl, name: name, ctx: &ctx, deferredNames: &deferredNames)

            case .funcDecl(let vis, let annotations, let isComptime, let name, let typeParams, let params, let returnType, let isSingleExprBody, let body, let nestedWhere):
                if isComptime {
                    throw LilaCompileError.closureError("statement-level 'where' does not support 'comptime fn'")
                }
                if !typeParams.isEmpty {
                    throw LilaCompileError.closureError("statement-level 'where' functions cannot declare generic type parameters in v1")
                }
                guard seenNames.insert(name).inserted else {
                    throw LilaCompileError.duplicateDeclaration(name)
                }
                if params.allSatisfy({ $0.type != .inferred }) && returnType != .inferred {
                    eagerFuncs.append(EagerWhereFunc(
                        visibility: vis,
                        annotations: annotations,
                        name: name,
                        params: params,
                        returnType: returnType,
                        isSingleExprBody: isSingleExprBody,
                        body: body,
                        nestedWhere: nestedWhere
                    ))
                } else {
                    registerDeferredWhereClosure(decl: decl, name: name, ctx: &ctx, deferredNames: &deferredNames)
                }

            default:
                throw LilaCompileError.closureError("statement-level 'where' only supports 'fn' declarations")
            }
        }

        // Handle eager non-capturing typed helper functions in temporary scope bindings
        var savedFunctions: [String: CheckedFunctionSig?] = [:]
        defer {
            for (fnName, prev) in savedFunctions {
                if let prevFn = prev {
                    ctx.program.env.scopes[scopeIdx].functions[fnName] = prevFn
                } else {
                    ctx.program.env.scopes[scopeIdx].functions.removeValue(forKey: fnName)
                }
            }
        }
        let eagerLoweredDecls = try checkEagerWhereFuncs(
            eagerFuncs,
            scopeIdx: scopeIdx,
            savedFunctions: &savedFunctions,
            ctx: &ctx
        )

        let priorEmitted = ctx.emittedStatementWhereStmts
        ctx.emittedStatementWhereStmts = eagerLoweredDecls
        defer { ctx.emittedStatementWhereStmts = priorEmitted + ctx.emittedStatementWhereStmts }
        let loweredInner = try checkStatement(innerStmt, ctx: &ctx)

        // Ensure any unreferenced pending statement-where closures still get checked and moved
        for name in deferredNames {
            if let pending = ctx.pendingStatementWhereDecls[name], pending.resolvedType == nil {
                _ = try resolvePendingStmtWhereDecl(
                    name: name,
                    expectedType: nil,
                    isLocalArg: false,
                    ctx: &ctx
                )
            }
        }

        return loweredInner
    }
}
