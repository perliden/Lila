// ClosuresAndWhere.swift
//
// Closure type inference and capture validation, plus statement-level
// `where` clause declaration resolution and checking for LilaTypeChecker.

import Foundation

extension LilaTypeChecker {
    // MARK: Closures & Statement-Level `where`

    static func isClosureArgExpr(_ expr: LilaExpr, ctx: CheckContext) -> (isClosure: Bool, hasOmittedParamType: Bool) {
        if case .closureExpr(_, _, let params, _, _, _) = expr {
            return (true, params.contains { $0.type == .inferred })
        }
        if case .variable(let vn) = expr, let pending = ctx.pendingStatementWhereDecls[vn] {
            switch pending.decl {
            case .closureDecl(_, _, _, let params, _, _, _, _):
                return (true, params.contains { $0.type == .inferred })
            case .funcDecl(_, _, _, _, _, let params, _, _, _):
                return (true, params.contains { $0.type == .inferred })
            default:
                return (true, false)
            }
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
        guard case .function(let pTypes, _, _, _) = fnSig else { return false }
        return pTypes.contains { containsAnyTypeParam($0, paramNames) }
    }

    static func closureExpectedHint(
        from pattern: LilaType,
        paramNames: Set<String>,
        ctx: CheckContext
    ) -> LilaType? {
        let base = pattern.pointeeType ?? pattern
        if case .function(let pTypes, let rType, let effects, let isPure) = base {
            guard !pTypes.contains(where: { containsAnyTypeParam($0, paramNames) }) else {
                return nil
            }
            let hintRet: LilaType = containsAnyTypeParam(rType, paramNames) ? .inferred : rType
            return .function(params: pTypes, returnType: hintRet, effects: effects, isPure: isPure)
        }
        guard !containsAnyTypeParam(pattern, paramNames) && (isConcreteType(pattern, ctx: ctx) || isAbstractType(pattern, ctx: ctx)) else {
            return nil
        }
        return pattern.pointeeType ?? pattern
    }

    static func extractCapturePathSegments(_ expr: LilaExpr) -> [String]? {
        switch expr {
        case .selfRef:
            return ["self"]
        case .variable(let name):
            return [name]
        case .memberAccess(let target, let member):
            guard let prefix = extractCapturePathSegments(target) else { return nil }
            return prefix + [member]
        default:
            return nil
        }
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

    static func checkCapturePathExpr(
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

    static func validateCopyableOrSharedCapture(
        type capType: LilaType,
        isolation: IsolationOrigin?,
        pathDesc: String,
        isLocalArg: Bool,
        ctx: CheckContext
    ) throws -> (capturesLocalPtr: Bool, capturesSinglePtr: Bool) {
        try forbidComptimeOnlyTypeAtRuntime(capType, contextDesc: "closure capture '\(pathDesc)'", allowComptimeOnly: ctx.callable.isInComptimeContext)
        if let syncHit = containsSyncPtr(capType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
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
        try forbidIsolatedPtrEverywhere(capType, contextDesc: "closure capture '\(pathDesc)'", ctx: ctx)
        if !satisfiesNoDeinit(capType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) && typeHasDeinit(capType, ctx: ctx) {
            throw LilaCompileError.closureError(
                "closures in v1 cannot capture value '\(pathDesc)' of a type with 'deinit'"
            )
        }
        if let origin = isolation {
            throw LilaCompileError.isolationError(
                "closures in v1 cannot capture isolated variable '\(pathDesc)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)')"
            )
        }
        if case .pointer(let pKind, _) = capType {
            if pKind.isLocal {
                if pKind.isMutable {
                    throw LilaCompileError.closureError(
                        "closures in v1 cannot capture 'mut' borrow ('\(pathDesc)')"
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
                    throw LilaCompileError.closureError(
                        "closures in v1 cannot capture 'multiple mut ptr' ('\(pathDesc)')"
                    )
                }
                return (capturesLocalPtr: false, capturesSinglePtr: false)
            }
            if case .single = pKind {
                throw LilaCompileError.pointerError("cannot capture 'single' pointer '\(pathDesc)' without 'take'"
                )
            }
        }
        if containsLocalType(capType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            if containsLocalMutPtr(capType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                throw LilaCompileError.closureError(
                    "closures in v1 cannot capture mutable local view '\(pathDesc)'"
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
        if let badAnnotation = annotations.rawNames.first(where: { $0 != "pure" && $0 != "sideEffects" }) {
            throw LilaCompileError.closureError(
                "unsupported annotation '@\(badAnnotation)' on closure; v1 supports only '@pure' and '@sideEffects(none)'"
            )
        }
        if let se = annotations.sideEffects, se != .none {
            throw LilaCompileError.closureError(
                "closures in v1 only support '@pure' or '@sideEffects(none)'"
            )
        }
        if annotations.isPure, let se = annotations.sideEffects, se != .none {
            throw LilaCompileError.closureError(
                "closures in v1 only support '@pure' or '@sideEffects(none)'"
            )
        }

        let hasExplicitPure = annotations.isPure
        let hasExplicitSideEffectsNone = (!annotations.isPure && annotations.sideEffects == LilaEffectSet.none)
        if !isLocalArg && !hasExplicitPure && !hasExplicitSideEffectsNone {
            throw LilaCompileError.closureError(
                "standalone closure must declare '@pure' or '@sideEffects(none)'"
            )
        }

        let expFn: (params: [LilaType], ret: LilaType, effects: LilaEffectSet, isPure: Bool)? = {
            guard let exp = expectedType else { return nil }
            let base = exp.pointeeType ?? exp
            if case .function(let p, let r, let e, let pure) = base {
                return (p, r, e, pure)
            }
            return nil
        }()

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
                guard let exp = expFn else {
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
                let r = try ctx.program.env.resolveType(param.type, activeTypeParams: ctx.callable.activeTypeParams, allowInternalBuffer: ctx.callable.isInsideStdlib)
                let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
                let assocResolved = try resolveAssociatedType(selfResolved, ctx: ctx)
                pType = try substituteType(assocResolved, map: [:], selfType: ctx.callable.selfType, ctx: ctx)
            }
            if pType == .void || ctx.program.env.eraseToRuntimeType(pType) == .void {
                throw LilaCompileError.voidVariable(param.name)
            }
            try forbidComptimeOnlyTypeAtRuntime(pType, contextDesc: "closure parameter '\(param.name)'", allowComptimeOnly: ctx.callable.isInComptimeContext)
            try validatePointerType(pType, position: .param(callable: nameHint ?? "closure", name: param.name), isTake: param.isTake, isMutable: param.isMutable, ctx: ctx)
            try forbidIsolatedPtrEverywhere(pType, contextDesc: "closure parameter '\(param.name)'", ctx: ctx)
            try ensureTypeReady(pType, ctx: &ctx)
            resolvedParams.append(LilaParam(name: param.name, type: pType, isTake: param.isTake, isComptime: param.isComptime, isMutable: param.isMutable))
        }

        // Resolve explicit or expected return type (nil = infer from body when local)
        let resolvedExplicitReturnType: LilaType?
        if let rawRet = returnType {
            let r = try ctx.program.env.resolveType(rawRet, activeTypeParams: ctx.callable.activeTypeParams, allowInternalBuffer: ctx.callable.isInsideStdlib)
            let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
            let assocResolved = try resolveAssociatedType(selfResolved, ctx: ctx)
            let subRet = try substituteType(assocResolved, map: [:], selfType: ctx.callable.selfType, ctx: ctx)
            try forbidComptimeOnlyTypeAtRuntime(subRet, contextDesc: "closure return type", allowComptimeOnly: ctx.callable.isInComptimeContext)
            if subRet != .void {
                try validatePointerType(subRet, position: .returnType(callable: nameHint ?? "closure"), isTake: false, ctx: ctx)
                try forbidIsolatedPtrEverywhere(subRet, contextDesc: "closure return type", ctx: ctx)
                try ensureTypeReady(subRet, ctx: &ctx)
            }
            resolvedExplicitReturnType = subRet
        } else if !isLocalArg {
            if isSingleExprBody {
                throw LilaCompileError.closureError(
                    "standalone single-expression closure must declare an explicit return type '-> ReturnType'"
                )
            }
            resolvedExplicitReturnType = .void
        } else if let expR = expFn?.ret, expR != .inferred {
            resolvedExplicitReturnType = expR
        } else {
            resolvedExplicitReturnType = nil
        }

        // Evaluate and validate captures in caller scope BEFORE entering closure scope
        var loweredCaptures: [LilaLoweredCapture] = []
        var capturedBindings: [(name: String, type: LilaType)] = []
        var capturedPathMap: [[String]: String] = [:]
        var capturedVarNames: Set<String> = []
        var introducedNames: Set<String> = []
        var capturedPathKeys: Set<[String]> = []
        var capturesSinglePtr = false
        var capturesLocalPtr = false
        var capCounter = 0

        let paramNameSet = Set(resolvedParams.map(\.name))

        for cap in captures {
            switch cap {
            case .moveVar(let varName):
                guard introducedNames.insert(varName).inserted else {
                    throw LilaCompileError.closureError("duplicate capture '\(varName)' in closure capture list")
                }
                if paramNameSet.contains(varName) {
                    throw LilaCompileError.closureError("closure capture '\(varName)' conflicts with parameter name '\(varName)'")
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
                try checkVariableAccessEffects(name: varName, depth: depth, binding: binding, isWrite: false, ctx: ctx)
                try checkBorrowLocks(
                    accessing: AccessPath(rootScopeDepth: depth, rootName: varName, fields: []),
                    isWrite: true,
                    ctx: ctx
                )
                if let isoOrigin = ctx.flow.isolatedVariables[varKey] ?? binding.isolationOrigin {
                    throw LilaCompileError.isolationError(
                        "closures in v1 cannot capture isolated variable '\(varName)' (from 'isolated' field '\(isoOrigin.fieldName)' of '\(isoOrigin.objectName)')"
                    )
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
                try forbidIsolatedPtrEverywhere(binding.type, contextDesc: "closure capture '\(varName)'", ctx: ctx)
                if let syncHit = containsSyncPtr(binding.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    throw LilaCompileError.closureError(
                        "closures in v1 cannot capture '\(syncHit)' ('\(varName)')"
                    )
                }
                if isOptionalSinglePtr(binding.type) != nil {
                    let (optTakeExpr, optType) = try checkOptionalTake(targetExpr: .variable(varName), expectedType: nil, ctx: &ctx)
                    ctx.program.strictness.markVariableRead(scopeDepth: depth, name: varName)
                    capturesSinglePtr = true
                    let erasedType = ctx.program.env.eraseToRuntimeType(optType)
                    loweredCaptures.append(LilaLoweredCapture(
                        name: varName,
                        type: erasedType,
                        initExpr: optTakeExpr,
                        isOwnedMove: true
                    ))
                    capturedBindings.append((name: varName, type: optType))
                    capturedVarNames.insert(varName)
                } else {
                    if typeHasDeinit(binding.type, ctx: ctx) {
                        throw LilaCompileError.closureError(
                            "closures in v1 cannot capture value '\(varName)' of a type with 'deinit'"
                        )
                    }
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
                    ctx.flow.movedVariables.insert(varKey)
                    ctx.program.strictness.markVariableRead(scopeDepth: depth, name: varName)
                    capturesSinglePtr = true
                    let erasedType = ctx.program.env.eraseToRuntimeType(binding.type)
                    loweredCaptures.append(LilaLoweredCapture(
                        name: varName,
                        type: erasedType,
                        initExpr: .take(.variable(varName)),
                        isOwnedMove: true
                    ))
                    capturedBindings.append((name: varName, type: binding.type))
                    capturedVarNames.insert(varName)
                }

            case .aliasPath(let alias, let segs):
                guard introducedNames.insert(alias).inserted else {
                    throw LilaCompileError.closureError("duplicate capture name or alias '\(alias)' in closure capture list")
                }
                if paramNameSet.contains(alias) {
                    throw LilaCompileError.closureError("closure capture alias '\(alias)' conflicts with parameter name '\(alias)'")
                }
                let pathDesc = segs.joined(separator: ".")
                let (loweredInit, capType, capIso) = try checkCapturePathExpr(segs, ctx: &ctx)
                let (isLocalCap, isSingleCap) = try validateCopyableOrSharedCapture(
                    type: capType,
                    isolation: capIso,
                    pathDesc: pathDesc,
                    isLocalArg: isLocalArg,
                    ctx: ctx
                )
                capturesLocalPtr = capturesLocalPtr || isLocalCap
                capturesSinglePtr = capturesSinglePtr || isSingleCap
                let erasedType = ctx.program.env.eraseToRuntimeType(capType)
                loweredCaptures.append(LilaLoweredCapture(
                    name: alias,
                    type: erasedType,
                    initExpr: loweredInit,
                    isOwnedMove: false
                ))
                capturedBindings.append((name: alias, type: capType))
                capturedVarNames.insert(alias)

            case .copyPath(let segs):
                let pathDesc = segs.joined(separator: ".")
                guard capturedPathKeys.insert(segs).inserted else {
                    throw LilaCompileError.closureError("duplicate capture '\(pathDesc)' in closure capture list")
                }
                if segs.count == 1 && segs[0] != "self" {
                    let varName = segs[0]
                    guard introducedNames.insert(varName).inserted else {
                        throw LilaCompileError.closureError("duplicate capture '\(varName)' in closure capture list")
                    }
                    if paramNameSet.contains(varName) {
                        throw LilaCompileError.closureError("closure capture '\(varName)' conflicts with parameter name '\(varName)'")
                    }
                    if let (binding, depth) = ctx.program.env.lookupVariableWithDepth(varName) {
                        try checkWhereCaptureAllowed(name: varName, depth: depth, ctx: ctx)
                        let varKey = VarKey(scopeDepth: depth, name: varName)
                        if ctx.flow.movedVariables.contains(varKey) || ctx.pendingWhereMovedVars.contains(varName) {
                            throw LilaCompileError.pointerError("use of moved variable '\(varName)' after 'take'"
                            )
                        }
                        try checkVariableAccessEffects(name: varName, depth: depth, binding: binding, isWrite: false, ctx: ctx)
                        try checkBorrowLocks(
                            accessing: AccessPath(rootScopeDepth: depth, rootName: varName, fields: []),
                            isWrite: false,
                            ctx: ctx
                        )
                    }
                    let (loweredInit, capType, capIso) = try checkCapturePathExpr(segs, ctx: &ctx)
                    let (isLocalCap, isSingleCap) = try validateCopyableOrSharedCapture(
                        type: capType,
                        isolation: capIso,
                        pathDesc: pathDesc,
                        isLocalArg: isLocalArg,
                        ctx: ctx
                    )
                    capturesLocalPtr = capturesLocalPtr || isLocalCap
                    capturesSinglePtr = capturesSinglePtr || isSingleCap
                    let erasedType = ctx.program.env.eraseToRuntimeType(capType)
                    loweredCaptures.append(LilaLoweredCapture(
                        name: varName,
                        type: erasedType,
                        initExpr: loweredInit,
                        isOwnedMove: false
                    ))
                    capturedBindings.append((name: varName, type: capType))
                    capturedVarNames.insert(varName)
                } else {
                    let (loweredInit, capType, capIso) = try checkCapturePathExpr(segs, ctx: &ctx)
                    let (isLocalCap, isSingleCap) = try validateCopyableOrSharedCapture(
                        type: capType,
                        isolation: capIso,
                        pathDesc: pathDesc,
                        isLocalArg: isLocalArg,
                        ctx: ctx
                    )
                    capturesLocalPtr = capturesLocalPtr || isLocalCap
                    capturesSinglePtr = capturesSinglePtr || isSingleCap
                    let synName = "__cap_\(capCounter)_\(segs.joined(separator: "_"))"
                    capCounter += 1
                    let erasedType = ctx.program.env.eraseToRuntimeType(capType)
                    loweredCaptures.append(LilaLoweredCapture(
                        name: synName,
                        type: erasedType,
                        initExpr: loweredInit,
                        isOwnedMove: false
                    ))
                    capturedBindings.append((name: synName, type: capType))
                    capturedPathMap[segs] = synName
                    capturedVarNames.insert(synName)
                }
            }
        }

        // Synthesize lowered closure function name
        let idx = ctx.program.closureCounter
        ctx.program.closureCounter += 1
        let closureFnName = "__closure_\(idx)"

        // Type-check closure body in isolated state
        var finalIsPure = hasExplicitPure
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
            bodyCtx.lastExprProvenance = []
            bodyCtx.callable.lifetime = nil
            bodyCtx.isCheckingLocalClosureArg = false
            bodyCtx.closureCapturedVarNames = capturedVarNames
            bodyCtx.closureCapturedPaths = capturedPathMap
            bodyCtx.closureInferredImpure = false
            bodyCtx.callable.allowedEffects = .none
            bodyCtx.callable.isPure = hasExplicitPure
            bodyCtx.callable.returnType = resolvedExplicitReturnType ?? .inferred
            bodyCtx.closureInferredReturnTypes = (resolvedExplicitReturnType == nil) ? [] : nil

            var preWhereStmts: [LilaStmt] = []
            var pushedWhereScope = false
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
                    enclosingAllowedEffects: .none,
                    enclosingIsPure: hasExplicitPure
                )
                preWhereStmts = try checkStatementListWithDeclarations(
                    whereDecls,
                    isTopLevelProgram: false,
                    isInteractiveRoot: false,
                    ctx: &bodyCtx
                )
            }
            defer {
                if pushedWhereScope {
                    let wScopeIdx = bodyCtx.program.env.scopes.count - 1
                    _ = bodyCtx.program.emittedMonoDeclsByDepth.removeValue(forKey: wScopeIdx)
                    bodyCtx.popScope()
                }
            }

            bodyCtx.program.env.pushScope()
            defer { bodyCtx.popScope() }
            let bodyScopeIdx = bodyCtx.program.env.scopes.count - 1
            bodyCtx.callable.scopeDepth = bodyScopeIdx
            bodyCtx.callable.paramNames = Set(resolvedParams.map(\.name))
            bodyCtx.callable.paramScopeDepth = bodyScopeIdx

            // Bind captures first (params shadow or conflict already checked)
            for capBinding in capturedBindings {
                let isLocal = capBinding.type.pointerKind?.isLocal ?? false
                bodyCtx.program.env.scopes[bodyScopeIdx].variables[capBinding.name] = CheckedVarBinding(
                    type: capBinding.type,
                    isMutable: false,
                    containsLocalAccess: isLocal
                )
                let suppressUnused = capBinding.name.hasPrefix("__cap_")
                bodyCtx.program.strictness.registerParameter(
                    scopeDepth: bodyScopeIdx,
                    name: capBinding.name,
                    callable: nameHint ?? closureFnName,
                    type: capBinding.type,
                    level: suppressUnused ? .easy : bodyCtx.callable.strictness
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
                    level: bodyCtx.callable.strictness
                )
            }

            let checkedBody = try checkStatementList(body, ctx: &bodyCtx)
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
                try forbidIsolatedPtrEverywhere(finalReturnType, contextDesc: "closure return type", ctx: bodyCtx)
            }
            try enforceDefiniteReturn(body: checkedBody, returnType: finalReturnType, callableName: nameHint ?? "<closure>")

            if hasExplicitPure {
                finalIsPure = true
            } else if hasExplicitSideEffectsNone {
                finalIsPure = false
            } else {
                finalIsPure = !bodyCtx.closureInferredImpure
            }
        }

        let closureAnnotations = LilaAnnotations(
            sideEffects: finalIsPure ? nil : LilaEffectSet.none,
            isPure: finalIsPure
        )
        let fnType = LilaType.function(
            params: resolvedParams.map(\.type),
            returnType: finalReturnType,
            effects: .none,
            isPure: finalIsPure
        )
        let erasedParams = resolvedParams.map {
            LilaParam(name: $0.name, type: ctx.program.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
        }
        let erasedReturn = ctx.program.env.eraseToRuntimeType(finalReturnType)
        let rawClosureExpr: LilaExpr = .loweredClosure(
            name: closureFnName,
            annotations: closureAnnotations,
            captures: loweredCaptures,
            params: erasedParams,
            returnType: erasedReturn,
            body: loweredBody
        )

        // Determine closure value type according to CLOSURES.md Section 5 pointer matrix:
        // - captures local ptr -> local ptr FnType
        // - captures single [mut] ptr, OR (!finalIsPure && !captures.isEmpty) -> single ptr FnType
        // - otherwise (non-capturing OR @pure with values/multiple ptr only) -> copyable FnType
        if capturesLocalPtr {
            let localPtrType = LilaType.pointer(.local(isMutable: false), fnType)
            return (.allocPointer(kind: .local(isMutable: false), value: rawClosureExpr), localPtrType)
        } else if capturesSinglePtr || (!finalIsPure && !captures.isEmpty) {
            let singlePtrType = LilaType.pointer(.single(isMutable: false), fnType)
            return (.allocPointer(kind: .single(isMutable: false), value: rawClosureExpr), singlePtrType)
        } else {
            return (rawClosureExpr, fnType)
        }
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
        if closureType.pointerKind?.isLocal == true {
            throw LilaCompileError.pointerError("local closure '\(name)' cannot escape into variable binding"
            )
        }
        try forbidComptimeOnlyTypeAtRuntime(closureType, contextDesc: "closure '\(name)'", allowComptimeOnly: ctx.callable.isInComptimeContext)

        ctx.program.env.scopes[scopeIdx].variables[name] = CheckedVarBinding(
            type: closureType,
            isMutable: false
        )
        ctx.program.strictness.registerLocal(
            scopeDepth: scopeIdx,
            name: name,
            isMutable: false,
            isEntryGlobal: (scopeIdx == 0),
            type: closureType,
            level: ctx.callable.strictness,
            trackUnexaminedResult: false
        )
        let erasedType = ctx.program.env.eraseToRuntimeType(closureType)
        return .letDecl(name: name, type: erasedType, value: loweredClosure)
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
            guard let (binding, depth) = ctx.program.env.lookupVariableWithDepth(pending.mangledName) else {
                throw LilaCompileError.undefinedVariable(pending.mangledName)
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
            _ = binding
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

        case .funcDecl(_, let annotations, _, let declName, _, let params, let returnType, let body, let whereDecls):
            let isSingleExpr: Bool = (body.count == 1 && {
                if case .returnStmt = body[0] { return true }
                return false
            }())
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
            trackUnexaminedResult: false
        )
        ctx.program.strictness.markVariableRead(scopeDepth: scopeIdx, name: pending.mangledName)

        let erasedType = ctx.program.env.eraseToRuntimeType(resolvedType)
        let declStmt = LilaStmt.letDecl(name: pending.mangledName, type: erasedType, value: loweredExpr)
        ctx.emittedStatementWhereStmts.append(declStmt)

        pending.resolvedStmt = declStmt
        pending.resolvedType = resolvedType
        ctx.pendingStatementWhereDecls[name] = pending

        return (.variable(pending.mangledName), resolvedType, nil)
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
        var eagerFuncs: [LilaStmt] = []
        var deferredNames: [String] = []

        for decl in whereDecls {
            switch decl {
            case .closureDecl(let annotations, let name, let captures, let params, let returnType, _, let body, let nestedWhere):
                guard seenNames.insert(name).inserted else {
                    throw LilaCompileError.duplicateDeclaration(name)
                }
                if captures.isEmpty && params.allSatisfy({ $0.type != .inferred }),
                   let explicitRet = returnType, explicitRet != .inferred {
                    eagerFuncs.append(.funcDecl(
                        visibility: .private,
                        annotations: annotations,
                        isComptime: false,
                        name: name,
                        typeParams: [],
                        params: params,
                        returnType: explicitRet,
                        body: body,
                        whereDecls: nestedWhere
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
                let idx = ctx.program.closureCounter
                ctx.program.closureCounter += 1
                let mangled = "__stmt_closure_\(idx)_\(name)"
                ctx.pendingStatementWhereDecls[name] = PendingStmtWhereDecl(
                    mangledName: mangled,
                    decl: decl
                )
                deferredNames.append(name)

            case .funcDecl(let vis, let annotations, let isComptime, let name, let typeParams, let params, let returnType, let body, let nestedWhere):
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
                    eagerFuncs.append(.funcDecl(
                        visibility: vis,
                        annotations: annotations,
                        isComptime: false,
                        name: name,
                        typeParams: [],
                        params: params,
                        returnType: returnType,
                        body: body,
                        whereDecls: nestedWhere
                    ))
                } else {
                    let idx = ctx.program.closureCounter
                    ctx.program.closureCounter += 1
                    let mangled = "__stmt_closure_\(idx)_\(name)"
                    ctx.pendingStatementWhereDecls[name] = PendingStmtWhereDecl(
                        mangledName: mangled,
                        decl: decl
                    )
                    deferredNames.append(name)
                }

            default:
                throw LilaCompileError.closureError("statement-level 'where' only supports 'fn' declarations")
            }
        }

        // Handle eager non-capturing typed helper functions in temporary scope bindings
        var savedFunctions: [String: CheckedFunctionSig?] = [:]
        var eagerLoweredDecls: [LilaStmt] = []
        if !eagerFuncs.isEmpty {
            let savedGuard = ctx.whereCaptureGuard
            let savedWhereCtx = ctx.whereCheckContext
            ctx.whereCaptureGuard = WhereCaptureGuard(
                minAllowedScopeDepth: scopeIdx + 1,
                enclosingDisplayName: "<statement where>"
            )
            ctx.whereCheckContext = WhereCheckContext(
                enclosingDisplayName: "<statement where>",
                enclosingAllowedEffects: ctx.callable.allowedEffects,
                enclosingIsPure: ctx.callable.isPure
            )
            defer {
                ctx.whereCaptureGuard = savedGuard
                ctx.whereCheckContext = savedWhereCtx
            }

            var preResolvedEager: [(vis: LilaVisibility, localName: String, sig: CheckedFunctionSig, body: [LilaStmt], nestedWhere: [LilaStmt])] = []
            for fnStmt in eagerFuncs {
                guard case .funcDecl(let vis, let annotations, let isComptime, let name, let typeParams, let params, let rawRet, let body, let nestedWhere) = fnStmt else {
                    continue
                }
                let uniqueIdx = ctx.program.closureCounter
                ctx.program.closureCounter += 1
                let canonical = "__stmt_where_\(uniqueIdx)_\(name)"
                let resolvedParams: [LilaParam] = try params.map { p in
                    let r = try ctx.program.env.resolveType(p.type, activeTypeParams: ctx.callable.activeTypeParams, allowInternalBuffer: ctx.callable.isInsideStdlib)
                    let s = try resolveSelfTypeIfValid(r, ctx: ctx)
                    let a = try resolveAssociatedType(s, ctx: ctx)
                    let t = try substituteType(a, map: [:], selfType: ctx.callable.selfType, ctx: ctx)
                    try validatePointerType(t, position: .param(callable: name, name: p.name), isTake: p.isTake, ctx: ctx)
                    try ensureTypeReady(t, ctx: &ctx)
                    return LilaParam(name: p.name, type: t, isTake: p.isTake, isComptime: p.isComptime)
                }
                let rRet = try ctx.program.env.resolveType(rawRet, activeTypeParams: ctx.callable.activeTypeParams, allowInternalBuffer: ctx.callable.isInsideStdlib)
                let sRet = try resolveSelfTypeIfValid(rRet, ctx: ctx)
                let aRet = try resolveAssociatedType(sRet, ctx: ctx)
                let resolvedRet = try substituteType(aRet, map: [:], selfType: ctx.callable.selfType, ctx: ctx)
                if resolvedRet != .void {
                    try validatePointerType(resolvedRet, position: .returnType(callable: name), isTake: false, ctx: ctx)
                    try ensureTypeReady(resolvedRet, ctx: &ctx)
                }
                let sig = CheckedFunctionSig(
                    annotations: annotations,
                    isComptime: isComptime,
                    canonicalName: canonical,
                    callGraphID: canonical,
                    typeParams: typeParams,
                    params: resolvedParams,
                    returnType: resolvedRet,
                    definingScopeDepth: scopeIdx
                )
                savedFunctions[name] = ctx.program.env.scopes[scopeIdx].functions[name]
                ctx.program.env.scopes[scopeIdx].functions[name] = sig
                preResolvedEager.append((vis: vis, localName: name, sig: sig, body: body, nestedWhere: nestedWhere))
            }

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
        }
        defer {
            for (fnName, prev) in savedFunctions {
                if let prevFn = prev {
                    ctx.program.env.scopes[scopeIdx].functions[fnName] = prevFn
                } else {
                    ctx.program.env.scopes[scopeIdx].functions.removeValue(forKey: fnName)
                }
            }
        }

        let priorEmitted = ctx.emittedStatementWhereStmts
        ctx.emittedStatementWhereStmts = eagerLoweredDecls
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

        ctx.emittedStatementWhereStmts = priorEmitted + ctx.emittedStatementWhereStmts
        return loweredInner
    }
}
