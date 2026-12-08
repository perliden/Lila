// WhereTypeInference.swift
//
// Fixed-point monomorphic type inference, slot unification, capture
// verification, and AST inference walkers for `where` module declarations.

import Foundation

extension LilaTypeChecker {

    // MARK: - Inference Slot State

    enum WhereSlotState: Equatable {
        case unknown
        case untypedIntLiteral
        case untypedFloatLiteral
        case concrete(LilaType)

        var concreteType: LilaType? {
            if case .concrete(let t) = self { return t }
            return nil
        }

        var isKnownConcrete: Bool {
            if case .concrete = self { return true }
            return false
        }
    }

    struct InferredWhereFunc {
        let canonicalName: String
        let displayName: String
        let paramNames: [String]
        let paramTakes: [Bool]
        let paramExplicit: [Bool]
        let returnExplicit: Bool
        var paramSlots: [WhereSlotState]
        var returnSlot: WhereSlotState
        let body: [LilaStmt]
        let nestedWhereDecls: [LilaStmt]
        let annotations: LilaAnnotations
        let isComptime: Bool
        var sawValueReturn: Bool = false
        var sawBareReturn: Bool = false
    }

    // MARK: - Callable + `where` Checking Orchestrator

    /// Type-checks `whereDecls` inside a dedicated `where` scope (with signature inference,
    /// effect/purity bounds, and no-capture enforcement), optionally persists/emits lowered
    /// declarations to depth 0, and then type-checks `enclosingBody` in a child parameter scope.
    static func checkCallableBodyWithWhere(
        whereDecls: [LilaStmt],
        body enclosingBody: [LilaStmt],
        enclosingDisplayName: String,
        enclosingParams: [LilaParam],
        enclosingReturnType: LilaType,
        enclosingAllowedEffects: LilaEffectSet,
        enclosingIsPure: Bool,
        enclosingInitState: InitDefiniteState? = nil,
        enclosingSelfMode: LilaSelfMode? = nil,
        bindComptimeTypeParams: [LilaTypeParam] = [],
        forbidComptimeParamIsolation: Bool = false,
        discardEmittedDecls: Bool = false,
        comptimeParamDescriptors: [String: InvocationDescriptor] = [:],
        ctx: inout CheckContext
    ) throws -> (loweredBody: [LilaStmt], finalInitState: InitDefiniteState?) {
        // 1. Push the `where` scope below the enclosing callable's parameter scope.
        ctx.program.env.pushScope()
        let whereScopeIdx = ctx.program.env.scopes.count - 1
        if !bindComptimeTypeParams.isEmpty {
            bindComptimeParams(bindComptimeTypeParams, scopeIdx: whereScopeIdx, ctx: &ctx)
        }
        var cleanedUpWhereScope = false
        func cleanupWhereScope() {
            if !cleanedUpWhereScope {
                cleanedUpWhereScope = true
                _ = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: whereScopeIdx)
                ctx.popScope()
            }
        }
        defer { cleanupWhereScope() }

        // Save enclosing callable context before checking `whereDecls`.
        let savedSelfMode = ctx.callable.selfMode
        let savedActiveLoopInit = ctx.flow.activeLoopInitCheck
        let savedReturnType = ctx.callable.returnType
        let savedAllowedEffects = ctx.callable.allowedEffects
        let savedIsPure = ctx.callable.isPure
        let savedParamNames = ctx.callable.paramNames
        let savedParamDepth = ctx.callable.paramScopeDepth
        let savedCallableDepth = ctx.callable.scopeDepth
        let savedWhereGuard = ctx.whereCaptureGuard
        let savedWhereCtx = ctx.whereCheckContext
        let savedSyncObjectName = ctx.callable.syncObjectName

        ctx.callable.selfMode = nil
        ctx.flow.initState = nil
        ctx.flow.activeLoopInitCheck = nil
        ctx.callable.syncObjectName = nil
        ctx.whereCheckContext = WhereCheckContext(
            enclosingDisplayName: enclosingDisplayName,
            enclosingAllowedEffects: enclosingAllowedEffects,
            enclosingIsPure: enclosingIsPure
        )
        ctx.whereCaptureGuard = WhereCaptureGuard(
            minAllowedScopeDepth: whereScopeIdx,
            enclosingDisplayName: enclosingDisplayName
        )

        var resolvedWhere = whereDecls
        let loweredWhereDecls = try checkStatementListWithDeclarations(
            resolvedWhere,
            isTopLevelProgram: false,
            isInteractiveRoot: false,
            afterPass3_7: { stmts, innerCtx in
                try inferAndApplyWhereSignatures(
                    whereDecls: &stmts,
                    whereScopeIdx: whereScopeIdx,
                    enclosingBody: enclosingBody,
                    enclosingParams: enclosingParams,
                    enclosingReturnType: enclosingReturnType,
                    ctx: &innerCtx
                )
                resolvedWhere = stmts
            },
            ctx: &ctx
        )

        // Drain any monomorphizations produced inside `whereScope` before running body.
        let whereInternalMonos = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: whereScopeIdx) ?? []

        // Persist non-generic checked `where` symbols for comptime evaluation and `reflect.*`,
        // and emit lowered runtime declarations to depth 0 unless checking an abstract generic.
        if !discardEmittedDecls {
            persistWhereScopeSymbols(
                scopeIdx: whereScopeIdx,
                whereInternalMonos: whereInternalMonos,
                loweredWhereDecls: loweredWhereDecls,
                ctx: &ctx
            )
        }

        // Restore enclosing callable state before entering enclosing parameter scope + body.
        ctx.whereCheckContext = savedWhereCtx
        ctx.whereCaptureGuard = savedWhereGuard
        ctx.callable.syncObjectName = savedSyncObjectName
        ctx.callable.selfMode = enclosingSelfMode ?? savedSelfMode
        ctx.flow.initState = enclosingInitState
        ctx.flow.activeLoopInitCheck = savedActiveLoopInit
        ctx.callable.returnType = savedReturnType
        ctx.callable.allowedEffects = savedAllowedEffects
        ctx.callable.isPure = savedIsPure
        ctx.callable.paramNames = savedParamNames
        ctx.callable.paramScopeDepth = savedParamDepth
        ctx.callable.scopeDepth = savedCallableDepth

        // 2. Push enclosing callable's parameter scope on top of `whereScope`.
        ctx.program.env.pushScope()
        let bodyScopeIdx = ctx.program.env.scopes.count - 1
        defer { ctx.popScope() }

        try bindCallableParameters(
            enclosingParams,
            bodyScopeIdx: bodyScopeIdx,
            displayName: enclosingDisplayName,
            bindComptimeTypeParams: bindComptimeTypeParams,
            forbidComptimeParamIsolation: forbidComptimeParamIsolation,
            comptimeParamDescriptors: comptimeParamDescriptors,
            ensureParamTypesReady: !discardEmittedDecls,
            ctx: &ctx
        )

        let loweredBody = try checkStatementList(enclosingBody, ctx: &ctx)
        let resultingInitState = ctx.flow.initState

        // Drain any generic instantiations of `where`-declared generics triggered from `enclosingBody`.
        let bodyTriggeredMonos = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: whereScopeIdx) ?? []
        if !discardEmittedDecls && !bodyTriggeredMonos.isEmpty {
            ctx.program.emittedMonoDeclsByDepth[0, default: []].append(contentsOf: bodyTriggeredMonos)
        }

        return (loweredBody, resultingInitState)
    }

    /// Binds callable parameters (and optional abstract comptime type parameters) into `bodyScopeIdx`.
    static func bindCallableParameters(
        _ params: [LilaParam],
        bodyScopeIdx: Int,
        displayName: String,
        bindComptimeTypeParams: [LilaTypeParam] = [],
        forbidComptimeParamIsolation: Bool = false,
        comptimeParamDescriptors: [String: InvocationDescriptor] = [:],
        ensureParamTypesReady: Bool = false,
        registerStrictnessParams: Bool = true,
        ctx: inout CheckContext
    ) throws {
        ctx.callable.scopeDepth = bodyScopeIdx
        ctx.callable.paramNames = Set(params.map(\.name))
        ctx.callable.paramScopeDepth = bodyScopeIdx
        if !bindComptimeTypeParams.isEmpty {
            bindComptimeParams(bindComptimeTypeParams, scopeIdx: bodyScopeIdx, ctx: &ctx)
        }
        for param in params {
            if ensureParamTypesReady {
                try ensureTypeReady(param.type, ctx: &ctx)
            }
            let isLocal = param.type.pointerKind?.isLocal ?? false
            let paramOrigin: InvocationOrigin?
            let paramContainsLocal: Bool
            if let desc = comptimeParamDescriptors[param.name] {
                paramOrigin = .unique(desc)
                paramContainsLocal = desc.containsLocalAccess
            } else if case .pointer(_, .invocation) = param.type, !(forbidComptimeParamIsolation && param.isComptime) {
                paramOrigin = .unknown(reason: "parameter '\(param.name)' is not marked 'comptime'")
                paramContainsLocal = isLocal
            } else {
                paramOrigin = nil
                paramContainsLocal = isLocal
            }
            ctx.program.env.scopes[bodyScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(
                for: param,
                invocationOrigin: paramOrigin,
                containsLocalAccess: paramContainsLocal,
                isAbstractComptimeInvocation: forbidComptimeParamIsolation && param.isComptime
            )
            if registerStrictnessParams {
                ctx.program.strictness.registerParameter(
                    scopeDepth: bodyScopeIdx,
                    name: param.name,
                    callable: displayName,
                    type: param.type,
                    level: ctx.callable.strictness
                )
            }
        }
    }

    /// Unified callable body checking wrapper handling optional `where` blocks, parameter scope
    /// setup/teardown, initializer field state, and definite-return enforcement.
    static func checkCallableBody(
        body: [LilaStmt],
        whereDecls: [LilaStmt] = [],
        displayName: String,
        params: [LilaParam],
        returnType: LilaType,
        initState: InitDefiniteState? = nil,
        selfMode: LilaSelfMode? = nil,
        bindComptimeTypeParams: [LilaTypeParam] = [],
        forbidComptimeParamIsolation: Bool = false,
        discardEmittedWhereDecls: Bool = false,
        comptimeParamDescriptors: [String: InvocationDescriptor] = [:],
        ensureParamTypesReady: Bool = false,
        registerStrictnessParams: Bool = true,
        enforceReturn: Bool = true,
        definiteReturnDisplayName: String? = nil,
        ctx: inout CheckContext
    ) throws -> (loweredBody: [LilaStmt], finalInitState: InitDefiniteState?) {
        let loweredBody: [LilaStmt]
        let finalInitState: InitDefiniteState?
        if !whereDecls.isEmpty {
            if ensureParamTypesReady {
                for param in params { try ensureTypeReady(param.type, ctx: &ctx) }
            }
            (loweredBody, finalInitState) = try checkCallableBodyWithWhere(
                whereDecls: whereDecls,
                body: body,
                enclosingDisplayName: displayName,
                enclosingParams: params,
                enclosingReturnType: returnType,
                enclosingAllowedEffects: ctx.callable.allowedEffects,
                enclosingIsPure: ctx.callable.isPure,
                enclosingInitState: initState,
                enclosingSelfMode: selfMode,
                bindComptimeTypeParams: bindComptimeTypeParams,
                forbidComptimeParamIsolation: forbidComptimeParamIsolation,
                discardEmittedDecls: discardEmittedWhereDecls,
                comptimeParamDescriptors: comptimeParamDescriptors,
                ctx: &ctx
            )
            if initState != nil {
                ctx.flow.initState = nil
                ctx.flow.activeLoopInitCheck = nil
            }
        } else {
            ctx.flow.initState = initState
            ctx.flow.activeLoopInitCheck = nil
            ctx.program.env.pushScope()
            defer {
                ctx.popScope()
                if initState != nil {
                    ctx.flow.initState = nil
                    ctx.flow.activeLoopInitCheck = nil
                }
            }
            let bodyScopeIdx = ctx.program.env.scopes.count - 1
            try bindCallableParameters(
                params,
                bodyScopeIdx: bodyScopeIdx,
                displayName: displayName,
                bindComptimeTypeParams: bindComptimeTypeParams,
                forbidComptimeParamIsolation: forbidComptimeParamIsolation,
                comptimeParamDescriptors: comptimeParamDescriptors,
                ensureParamTypesReady: ensureParamTypesReady,
                registerStrictnessParams: registerStrictnessParams,
                ctx: &ctx
            )
            loweredBody = try checkStatementList(body, ctx: &ctx)
            finalInitState = ctx.flow.initState
        }
        if enforceReturn {
            try enforceDefiniteReturn(
                body: loweredBody,
                returnType: returnType,
                callableName: definiteReturnDisplayName ?? displayName
            )
        }
        return (loweredBody, finalInitState)
    }

    // MARK: - Fixed-Point Monomorphic Type Inference

    static func inferAndApplyWhereSignatures(
        whereDecls: inout [LilaStmt],
        whereScopeIdx: Int,
        enclosingBody: [LilaStmt],
        enclosingParams: [LilaParam],
        enclosingReturnType: LilaType,
        ctx: inout CheckContext
    ) throws {
        var inferredFuncs: [String: InferredWhereFunc] = [:]
        var inferredOrder: [String] = []
        var whereLetDecls: [(name: String, rawType: LilaType?, value: LilaExpr)] = []

        func collectWhereFuncs(from stmts: [LilaStmt], isDirectScope: Bool) {
            for stmt in stmts {
                switch stmt {
                case .letDecl(_, let name, let rawType, let value) where isDirectScope:
                    whereLetDecls.append((name: name, rawType: rawType, value: value))
                case .funcDecl(_, let ann, let isComptime, let name, let typeParams, let params, let ret, let body, let nestedWhere):
                    if typeParams.isEmpty {
                        let resolvedSig = isDirectScope ? ctx.program.env.scopes[whereScopeIdx].functions[name] : nil
                        let effectiveParams = resolvedSig?.params ?? params
                        let effectiveRet = resolvedSig?.returnType ?? ret
                        let effectiveAnn = resolvedSig?.annotations ?? ann
                        let needsInference = effectiveRet == .inferred || effectiveParams.contains { $0.type == .inferred }
                        if needsInference {
                            let paramSlots: [WhereSlotState] = effectiveParams.map { p in
                                p.type == .inferred ? .unknown : .concrete(p.type)
                            }
                            let retSlot: WhereSlotState = effectiveRet == .inferred ? .unknown : .concrete(effectiveRet)
                            let shortName = name.split(separator: ".").last.map(String.init) ?? name
                            inferredFuncs[name] = InferredWhereFunc(
                                canonicalName: name,
                                displayName: shortName,
                                paramNames: effectiveParams.map(\.name),
                                paramTakes: effectiveParams.map(\.isTake),
                                paramExplicit: effectiveParams.map { $0.type != .inferred },
                                returnExplicit: effectiveRet != .inferred,
                                paramSlots: paramSlots,
                                returnSlot: retSlot,
                                body: body,
                                nestedWhereDecls: nestedWhere,
                                annotations: effectiveAnn,
                                isComptime: isComptime
                            )
                            inferredOrder.append(name)
                        }
                    }
                    if !nestedWhere.isEmpty {
                        collectWhereFuncs(from: nestedWhere, isDirectScope: false)
                    }
                default:
                    break
                }
            }
        }

        collectWhereFuncs(from: whereDecls, isDirectScope: true)
        guard !inferredOrder.isEmpty else { return }

        // Prepare enclosing parameter locals map.
        var enclosingLocals: [String: WhereSlotState] = [:]
        for p in enclosingParams where p.type != .inferred {
            enclosingLocals[p.name] = .concrete(p.type)
        }

        // Fixed-point solver loop.
        var whereLetTypes: [String: WhereSlotState] = [:]
        var changed = true
        var passCount = 0
        while changed && passCount < 128 {
            changed = false
            passCount += 1

            // 1. Walk `where` `let` initializers.
            for (lName, lRawType, lVal) in whereLetDecls {
                var expSlot: WhereSlotState = .unknown
                if let rt = lRawType, let resolved = try? ctx.program.env.resolveType(rt, activeTypeParams: ctx.callable.activeTypeParams) {
                    let sResolved = (try? resolveSelfTypeIfValid(resolved, ctx: ctx)) ?? resolved
                    expSlot = .concrete(sResolved)
                }
                let inferredVal = try inferWalkExpr(
                    lVal,
                    expected: expSlot,
                    localVars: whereLetTypes,
                    currentFnName: nil,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )
                let chosen = expSlot.isKnownConcrete ? expSlot : inferredVal
                if chosen != .unknown && whereLetTypes[lName] != chosen {
                    whereLetTypes[lName] = chosen
                    changed = true
                }
            }

            // 2. Walk enclosing callable body.
            let encRetSlot: WhereSlotState = enclosingReturnType == .inferred ? .unknown : .concrete(enclosingReturnType)
            var encBodyLocals = enclosingLocals.merging(whereLetTypes) { a, _ in a }
            try inferWalkStatements(
                enclosingBody,
                expectedReturn: encRetSlot,
                localVars: &encBodyLocals,
                currentFnName: nil,
                inferredFuncs: &inferredFuncs,
                changed: &changed,
                ctx: &ctx
            )

            // 3. Walk each inferred `where` function body.
            for fnName in inferredOrder {
                guard let entry = inferredFuncs[fnName] else { continue }
                var fnLocals = whereLetTypes
                for (i, pName) in entry.paramNames.enumerated() {
                    fnLocals[pName] = entry.paramSlots[i]
                }
                try inferWalkStatements(
                    entry.body,
                    expectedReturn: entry.returnSlot,
                    localVars: &fnLocals,
                    currentFnName: fnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )
            }

            // 4. When propagation stalls, promote standard literal defaults and empty/Void block returns.
            if !changed {
                var didDefault = false
                for fnName in inferredOrder {
                    guard var entry = inferredFuncs[fnName] else { continue }
                    for i in entry.paramSlots.indices {
                        if case .untypedIntLiteral = entry.paramSlots[i] {
                            entry.paramSlots[i] = .concrete(.int64)
                            didDefault = true
                        } else if case .untypedFloatLiteral = entry.paramSlots[i] {
                            entry.paramSlots[i] = .concrete(.float64)
                            didDefault = true
                        }
                    }
                    if case .untypedIntLiteral = entry.returnSlot {
                        entry.returnSlot = .concrete(.int64)
                        didDefault = true
                    } else if case .untypedFloatLiteral = entry.returnSlot {
                        entry.returnSlot = .concrete(.float64)
                        didDefault = true
                    } else if entry.returnSlot == .unknown && !entry.sawValueReturn {
                        entry.returnSlot = .concrete(.void)
                        didDefault = true
                    }
                    inferredFuncs[fnName] = entry
                }
                if didDefault {
                    changed = true
                }
            }
        }

        // Validate that every inferred function has resolved to a single concrete signature.
        var finalSignatures: [String: (params: [LilaParam], returnType: LilaType)] = [:]
        for fnName in inferredOrder {
            guard let entry = inferredFuncs[fnName] else { continue }
            var resolvedParams: [LilaParam] = []
            for (i, pName) in entry.paramNames.enumerated() {
                guard let pType = entry.paramSlots[i].concreteType else {
                    throw LilaCompileError.cannotInferWhereParamType(funcName: entry.displayName, paramName: pName)
                }
                if pType == .void || ctx.program.env.eraseToRuntimeType(pType) == .void {
                    throw LilaCompileError.voidVariable(pName)
                }
                try forbidComptimeOnlyTypeAtRuntime(pType, contextDesc: "function '\(entry.displayName)'", allowComptimeOnly: entry.isComptime)
                try validatePointerType(pType, position: .param(callable: entry.displayName, name: pName), isTake: entry.paramTakes[i], isComptime: false, ctx: ctx)
                try ensureTypeReady(pType, ctx: &ctx)
                resolvedParams.append(LilaParam(name: pName, type: pType, isTake: entry.paramTakes[i], isComptime: false))
            }
            guard let retType = entry.returnSlot.concreteType else {
                throw LilaCompileError.cannotInferWhereReturnType(funcName: entry.displayName)
            }
            try forbidComptimeOnlyTypeAtRuntime(retType, contextDesc: "function '\(entry.displayName)'", allowComptimeOnly: entry.isComptime)
            try validatePointerType(retType, position: .returnType(callable: entry.displayName), isTake: false, ctx: ctx)
            try ensureTypeReady(retType, ctx: &ctx)
            finalSignatures[fnName] = (params: resolvedParams, returnType: retType)
        }

        // Apply resolved signatures back onto AST (`whereDecls`) and `whereScope.functions` + `functionAliases`.
        whereDecls = rewriteInferredFuncDecls(whereDecls, resolved: finalSignatures)
        for (fnName, resolvedSig) in finalSignatures {
            if let existing = ctx.program.env.scopes[whereScopeIdx].functions[fnName] {
                let updated = CheckedFunctionSig(
                    annotations: existing.annotations,
                    isComptime: existing.isComptime,
                    canonicalName: existing.canonicalName,
                    callGraphID: existing.callGraphID,
                    typeParams: existing.typeParams,
                    params: resolvedSig.params,
                    returnType: resolvedSig.returnType,
                    rawBody: existing.rawBody,
                    rawWhereDecls: existing.rawWhereDecls,
                    comptimeBody: existing.comptimeBody,
                    definingScopeDepth: existing.definingScopeDepth
                )
                ctx.program.env.scopes[whereScopeIdx].functions[fnName] = updated
                for (aliasName, aliasTarget) in ctx.program.env.scopes[whereScopeIdx].functionAliases where aliasTarget.canonicalName == existing.canonicalName {
                    ctx.program.env.scopes[whereScopeIdx].functionAliases[aliasName] = updated
                }
            }
        }
    }

    static func rewriteInferredFuncDecls(
        _ stmts: [LilaStmt],
        resolved: [String: (params: [LilaParam], returnType: LilaType)]
    ) -> [LilaStmt] {
        stmts.map { stmt in
            guard case .funcDecl(let vis, let ann, let isCt, let name, let tp, let params, let ret, let body, let nestedWhere) = stmt else {
                return stmt
            }
            let updatedNested = nestedWhere.isEmpty ? [] : rewriteInferredFuncDecls(nestedWhere, resolved: resolved)
            let updatedParams = resolved[name]?.params ?? params
            let updatedRet = resolved[name]?.returnType ?? ret
            return .funcDecl(
                visibility: vis,
                annotations: ann,
                isComptime: isCt,
                name: name,
                typeParams: tp,
                params: updatedParams,
                returnType: updatedRet,
                body: body,
                whereDecls: updatedNested
            )
        }
    }

    // MARK: - Slot Unification

    static func unifySlot(
        _ lhs: WhereSlotState,
        with rhs: WhereSlotState,
        funcName: String,
        subject: String
    ) throws -> WhereSlotState {
        switch (lhs, rhs) {
        case (.unknown, _):
            return rhs
        case (_, .unknown):
            return lhs
        case (.untypedIntLiteral, .untypedIntLiteral):
            return .untypedIntLiteral
        case (.untypedFloatLiteral, .untypedFloatLiteral):
            return .untypedFloatLiteral
        case (.untypedIntLiteral, .concrete(let t)), (.concrete(let t), .untypedIntLiteral):
            guard t.isInteger else {
                throw LilaCompileError.conflictingInferredType(
                    funcName: funcName,
                    subject: subject,
                    first: t.descriptionName,
                    second: "Int literal"
                )
            }
            return .concrete(t)
        case (.untypedFloatLiteral, .concrete(let t)), (.concrete(let t), .untypedFloatLiteral):
            guard t.isFloat else {
                throw LilaCompileError.conflictingInferredType(
                    funcName: funcName,
                    subject: subject,
                    first: t.descriptionName,
                    second: "Float literal"
                )
            }
            return .concrete(t)
        case (.untypedIntLiteral, .untypedFloatLiteral), (.untypedFloatLiteral, .untypedIntLiteral):
            throw LilaCompileError.conflictingInferredType(
                funcName: funcName,
                subject: subject,
                first: "Int literal",
                second: "Float literal"
            )
        case (.concrete(let a), .concrete(let b)):
            if a == b {
                return .concrete(a)
            }
            if case .function(let ap, let ar, let ae, let apure) = a,
               case .function(let bp, let br, let be, let bpure) = b,
               ap == bp && ar == br {
                return .concrete(.function(params: ap, returnType: ar, effects: ae.union(be), isPure: apure && bpure))
            }
            throw LilaCompileError.conflictingInferredType(
                funcName: funcName,
                subject: subject,
                first: a.descriptionName,
                second: b.descriptionName
            )
        }
    }

    static func unifyFunctionParam(
        fnName: String,
        paramIndex: Int,
        with state: WhereSlotState,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool
    ) throws {
        guard var entry = inferredFuncs[fnName], paramIndex < entry.paramSlots.count else { return }
        let merged = try unifySlot(
            entry.paramSlots[paramIndex],
            with: state,
            funcName: entry.displayName,
            subject: "parameter '\(entry.paramNames[paramIndex])'"
        )
        if merged != entry.paramSlots[paramIndex] {
            entry.paramSlots[paramIndex] = merged
            inferredFuncs[fnName] = entry
            changed = true
        }
    }

    static func unifyFunctionReturn(
        fnName: String,
        with state: WhereSlotState,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool
    ) throws {
        guard var entry = inferredFuncs[fnName] else { return }
        let merged = try unifySlot(
            entry.returnSlot,
            with: state,
            funcName: entry.displayName,
            subject: "return type"
        )
        if merged != entry.returnSlot {
            entry.returnSlot = merged
            inferredFuncs[fnName] = entry
            changed = true
        }
    }

    // MARK: - AST Inference Walkers

    static func inferWalkStatements(
        _ stmts: [LilaStmt],
        expectedReturn: WhereSlotState,
        localVars: inout [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
        for stmt in stmts {
            switch stmt {
            case .letDecl(_, let name, let rawType, let val), .varDecl(let name, let rawType, let val):
                var expSlot: WhereSlotState = .unknown
                if let rt = rawType,
                   rt != .inferred,
                   let resolved = try? ctx.program.env.resolveType(rt, activeTypeParams: ctx.callable.activeTypeParams) {
                    let sResolved = (try? resolveSelfTypeIfValid(resolved, ctx: ctx)) ?? resolved
                    let deref = sResolved.pointeeType ?? sResolved
                    expSlot = .concrete(deref)
                }
                let valSlot = try inferWalkExpr(
                    val,
                    expected: expSlot,
                    localVars: localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )
                if let rt = rawType,
                   rt != .inferred,
                   let resolved = try? ctx.program.env.resolveType(rt, activeTypeParams: ctx.callable.activeTypeParams) {
                    let sResolved = (try? resolveSelfTypeIfValid(resolved, ctx: ctx)) ?? resolved
                    localVars[name] = .concrete(sResolved)
                } else if valSlot.isKnownConcrete {
                    localVars[name] = valSlot
                }

            case .assignment(let name, let val):
                let targetSlot = localVars[name] ?? (ctx.program.env.lookupVariable(name).map { .concrete($0.type.pointeeType ?? $0.type) } ?? .unknown)
                let valSlot = try inferWalkExpr(
                    val,
                    expected: targetSlot,
                    localVars: localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )
                if let curFn = currentFnName,
                   let entry = inferredFuncs[curFn],
                   let pIdx = entry.paramNames.firstIndex(of: name) {
                    try unifyFunctionParam(fnName: curFn, paramIndex: pIdx, with: valSlot, inferredFuncs: &inferredFuncs, changed: &changed)
                    if let updated = inferredFuncs[curFn]?.paramSlots[pIdx] {
                        localVars[name] = updated
                    }
                } else if valSlot.isKnownConcrete && !(localVars[name]?.isKnownConcrete ?? false) {
                    localVars[name] = valSlot
                }

            case .memberAssignment(let target, let member, let val):
                let tSlot = try inferWalkExpr(target, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                var memberExp: WhereSlotState = .unknown
                if let tt = tSlot.concreteType {
                    let deref = tt.pointeeType ?? tt
                    if let st = try? lookupCheckedStruct(for: deref, ctx: &ctx),
                       let f = st.fields.first(where: { $0.name == member }) {
                        memberExp = .concrete(f.type.pointeeType ?? f.type)
                    } else if let obj = try? lookupCheckedObject(for: deref, ctx: &ctx),
                              let f = obj.fields.first(where: { $0.name == member }) {
                        memberExp = .concrete(f.type.pointeeType ?? f.type)
                    }
                }
                _ = try inferWalkExpr(val, expected: memberExp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

            case .subscriptAssignment(let target, let index, let val):
                let tSlot = try inferWalkExpr(target, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                _ = try inferWalkExpr(index, expected: .concrete(.int64), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                var elemExp: WhereSlotState = .unknown
                if case .concrete(.generic(name: LilaStdlibNames.array, args: let args)) = tSlot, let el = args.first {
                    elemExp = .concrete(el)
                }
                _ = try inferWalkExpr(val, expected: elemExp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

            case .ifElse(let cond, let thenB, let elseB):
                _ = try inferWalkExpr(cond, expected: .concrete(.bool), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                var thenLocals = localVars
                try inferWalkStatements(thenB, expectedReturn: expectedReturn, localVars: &thenLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                if let elseB {
                    var elseLocals = localVars
                    try inferWalkStatements(elseB, expectedReturn: expectedReturn, localVars: &elseLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }

            case .whileLoop(let cond, let body):
                _ = try inferWalkExpr(cond, expected: .concrete(.bool), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                var bodyLocals = localVars
                try inferWalkStatements(body, expectedReturn: expectedReturn, localVars: &bodyLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

            case .forLoop(let varName, let start, let end, let body), .forRangeLoop(let varName, let start, let end, _, let body):
                let sSlot = try inferWalkExpr(start, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                let eSlot = try inferWalkExpr(end, expected: sSlot, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                var bodyLocals = localVars
                let loopT = sSlot.concreteType ?? eSlot.concreteType ?? .int64
                bodyLocals[varName] = .concrete(loopT)
                try inferWalkStatements(body, expectedReturn: expectedReturn, localVars: &bodyLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

            case .forEachLoop(let varName, let mode, let coll, let body):
                let cSlot = try inferWalkExpr(coll, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                var bodyLocals = localVars
                if case .concrete(.generic(name: LilaStdlibNames.array, args: let args)) = cSlot, let el = args.first {
                    let elemSlotType: LilaType = {
                        switch mode {
                        case .value: return el
                        case .localBorrow: return .pointer(.local(isMutable: false), el)
                        case .localMutBorrow: return .pointer(.local(isMutable: true), el)
                        }
                    }()
                    bodyLocals[varName] = .concrete(elemSlotType)
                }
                try inferWalkStatements(body, expectedReturn: expectedReturn, localVars: &bodyLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

            case .returnStmt(let expr):
                if let curFn = currentFnName, var curEntry = inferredFuncs[curFn] {
                    if let expr {
                        curEntry.sawValueReturn = true
                        if curEntry.sawBareReturn {
                            throw LilaCompileError.conflictingInferredType(
                                funcName: curEntry.displayName,
                                subject: "return type",
                                first: "Void",
                                second: "non-Void"
                            )
                        }
                        inferredFuncs[curFn] = curEntry
                        let retSlot = try inferWalkExpr(
                            expr,
                            expected: curEntry.returnSlot,
                            localVars: localVars,
                            currentFnName: curFn,
                            inferredFuncs: &inferredFuncs,
                            changed: &changed,
                            ctx: &ctx
                        )
                        try unifyFunctionReturn(fnName: curFn, with: retSlot, inferredFuncs: &inferredFuncs, changed: &changed)
                    } else {
                        curEntry.sawBareReturn = true
                        if curEntry.sawValueReturn {
                            let existingDesc = curEntry.returnSlot.concreteType?.descriptionName ?? "non-Void"
                            throw LilaCompileError.conflictingInferredType(
                                funcName: curEntry.displayName,
                                subject: "return type",
                                first: existingDesc,
                                second: "Void"
                            )
                        }
                        inferredFuncs[curFn] = curEntry
                        try unifyFunctionReturn(fnName: curFn, with: .concrete(.void), inferredFuncs: &inferredFuncs, changed: &changed)
                    }
                } else if let expr {
                    _ = try inferWalkExpr(expr, expected: expectedReturn, localVars: localVars, currentFnName: nil, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }

            case .matchStmt(let subject, let arms):
                let subSlot = try inferWalkExpr(subject, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                for arm in arms {
                    var armLocals = localVars
                    if let subType = subSlot.concreteType {
                        bindInferencePattern(arm.pattern, expectedUnion: subType, into: &armLocals, ctx: &ctx)
                    }
                    if let guardExpr = arm.guardExpr {
                        _ = try inferWalkExpr(guardExpr, expected: .concrete(.bool), localVars: armLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                    }
                    try inferWalkStatements(arm.body, expectedReturn: expectedReturn, localVars: &armLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }

            case .expr(let e):
                _ = try inferWalkExpr(e, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

            case .comptimeBlock(let body), .block(let body):
                var ctLocals = localVars
                try inferWalkStatements(body, expectedReturn: .unknown, localVars: &ctLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

            case .stmtWithWhere(let innerStmt, _):
                try inferWalkStatements([innerStmt], expectedReturn: expectedReturn, localVars: &localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

            default:
                break
            }
        }
    }

    static func bindInferencePattern(
        _ pattern: LilaPattern,
        expectedUnion: LilaType,
        into locals: inout [String: WhereSlotState],
        ctx: inout CheckContext
    ) {
        guard case .variant(let optTypeName, let variantName, let subs) = pattern else { return }
        let unionType: LilaType
        if let tn = optTypeName {
            unionType = (tn == expectedUnion.descriptionName) ? expectedUnion : .custom(tn)
        } else {
            unionType = expectedUnion
        }
        guard let info = try? lookupCheckedUnionInfo(for: unionType, ctx: &ctx),
              let variant = info.def.variants.first(where: { $0.name == variantName }) else {
            return
        }
        for (idx, sub) in subs.enumerated() where idx < variant.fields.count {
            let fType = variant.fields[idx].type
            switch sub {
            case .identifier(let n), .binding(let n):
                locals[n] = .concrete(fType)
            case .variant:
                bindInferencePattern(sub, expectedUnion: fType, into: &locals, ctx: &ctx)
            case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
                break
            }
        }
    }

    static func resolveKnownType(_ type: LilaType, ctx: CheckContext) -> LilaType {
        if type == .inferred { return type }
        let resolved = (try? ctx.program.env.resolveType(type, activeTypeParams: ctx.callable.activeTypeParams)) ?? type
        return (try? resolveSelfTypeIfValid(resolved, ctx: ctx)) ?? resolved
    }

    static func resolveCandidateParamTypes(
        params: [LilaParam],
        ctx: CheckContext
    ) -> [LilaType] {
        params.map { resolveKnownType($0.type, ctx: ctx) }
    }

    static func inferWalkExpr(
        _ expr: LilaExpr,
        expected: WhereSlotState,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
        switch expr {
        case .intLiteral:
            if case .concrete(let t) = expected, t.isInteger {
                return .concrete(t)
            }
            return .untypedIntLiteral

        case .floatLiteral:
            if case .concrete(let t) = expected, t.isFloat {
                return .concrete(t)
            }
            return .untypedFloatLiteral

        case .int8: return .concrete(.int8)
        case .int16: return .concrete(.int16)
        case .int32: return .concrete(.int32)
        case .int64: return .concrete(.int64)
        case .uint8: return .concrete(.uint8)
        case .uint16: return .concrete(.uint16)
        case .uint32: return .concrete(.uint32)
        case .uint64: return .concrete(.uint64)
        case .float32: return .concrete(.float32)
        case .float64: return .concrete(.float64)
        case .string: return .concrete(.string)
        case .boolean: return .concrete(.bool)

        case .numericConvert(let target, let inner):
            _ = try inferWalkExpr(inner, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            return .concrete(resolveKnownType(target, ctx: ctx))

        case .take(let inner):
            return try inferWalkExpr(inner, expected: expected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .mutBorrow(let inner):
            return try inferWalkExpr(inner, expected: expected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .comptimeExpr(let inner):
            return try inferWalkExpr(inner, expected: expected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .invocation(let inner):
            if case .concrete(.pointer(_, .invocation(let retT, _, _))) = expected {
                _ = try inferWalkExpr(inner, expected: .concrete(retT), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                return expected
            }
            let innerSlot = try inferWalkExpr(inner, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            if case .concrete(let r) = innerSlot {
                return .concrete(.pointer(.local(isMutable: false), .invocation(returnType: r, effects: .none, isPure: false)))
            }
            return .unknown

        case .tryExpr(let inner, _):
            let innerExpected: WhereSlotState
            if let exp = ctx.tryExpectedErrorType, case .concrete(let okT) = expected {
                innerExpected = .concrete(.generic(name: "Result", args: [okT, exp]))
            } else {
                innerExpected = .unknown
            }
            let innerSlot = try inferWalkExpr(inner, expected: innerExpected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            if case .concrete(.generic(name: "Result", args: let args)) = innerSlot, let okType = args.first {
                return .concrete(okType)
            }
            return .unknown

        case .variable(let name):
            if let curFn = currentFnName,
               let curEntry = inferredFuncs[curFn],
               let pIdx = curEntry.paramNames.firstIndex(of: name) {
                if expected != .unknown {
                    try unifyFunctionParam(fnName: curFn, paramIndex: pIdx, with: expected, inferredFuncs: &inferredFuncs, changed: &changed)
                }
                return inferredFuncs[curFn]?.paramSlots[pIdx] ?? .unknown
            }
            if let lSlot = localVars[name] {
                return lSlot
            }
            if var targetEntry = inferredFuncs[name] {
                if case .concrete(.function(let expParams, let expRet, _, _)) = expected,
                   expParams.count == targetEntry.paramSlots.count {
                    for i in expParams.indices {
                        try unifyFunctionParam(fnName: name, paramIndex: i, with: .concrete(expParams[i]), inferredFuncs: &inferredFuncs, changed: &changed)
                    }
                    try unifyFunctionReturn(fnName: name, with: .concrete(expRet), inferredFuncs: &inferredFuncs, changed: &changed)
                    targetEntry = inferredFuncs[name]!
                }
                let pTypes = targetEntry.paramSlots.compactMap(\.concreteType)
                if pTypes.count == targetEntry.paramSlots.count, let rType = targetEntry.returnSlot.concreteType {
                    let eff = targetEntry.isComptime ? .none : targetEntry.annotations.effectiveEffects(default: .none)
                    return .concrete(.function(params: pTypes, returnType: rType, effects: eff, isPure: targetEntry.annotations.isPure))
                }
                return .unknown
            }
            if let fn = ctx.program.env.lookupFunctionOrAlias(name), fn.typeParams.isEmpty {
                let pTypes = resolveCandidateParamTypes(params: fn.params, ctx: ctx)
                let rType = resolveKnownType(fn.returnType, ctx: ctx)
                return .concrete(.function(params: pTypes, returnType: rType, effects: effectiveEffects(for: fn), isPure: fn.annotations.isPure))
            }
            if let gfa = ctx.program.env.lookupGenericFunctionAlias(name), gfa.aliasTypeParams.isEmpty {
                let map = Dictionary(uniqueKeysWithValues: zip(gfa.targetFunction.typeParams.map(\.name), gfa.targetTypeArgs))
                let subParams = gfa.targetFunction.params.compactMap { p -> LilaParam? in
                    guard let st = try? substituteType(p.type, map: map, selfType: nil, ctx: ctx) else { return nil }
                    return LilaParam(name: p.name, type: st, isTake: p.isTake, isComptime: p.isComptime, isMutable: p.isMutable)
                }
                if subParams.count == gfa.targetFunction.params.count,
                   let subRet = try? substituteType(gfa.targetFunction.returnType, map: map, selfType: nil, ctx: ctx) {
                    let pTypes = resolveCandidateParamTypes(params: subParams, ctx: ctx)
                    return .concrete(.function(params: pTypes, returnType: resolveKnownType(subRet, ctx: ctx), effects: effectiveEffects(for: gfa.targetFunction), isPure: gfa.targetFunction.annotations.isPure))
                }
            }
            if let binding = ctx.program.env.lookupVariable(name) {
                return .concrete(binding.type)
            }
            if let ctType = comptimeParamType(name, ctx: ctx) {
                return .concrete(ctType)
            }
            if let (uDef, variant) = try? resolveUnqualifiedVariant(name: name, expectedType: expected.concreteType, tryErrorHint: ctx.tryExpectedErrorType, ctx: &ctx),
               variant.fields.isEmpty, uDef.typeParams.isEmpty {
                return .concrete(.custom(uDef.name))
            }
            return .unknown

        case .functionRef(let canon):
            if let fn = ctx.program.env.lookupFunctionByCanonical(canon), fn.typeParams.isEmpty {
                return .concrete(.function(params: fn.params.map(\.type), returnType: fn.returnType, effects: effectiveEffects(for: fn), isPure: fn.annotations.isPure))
            }
            return .unknown

        case .callValue(let callee, let args):
            let calleeSlot = try inferWalkExpr(callee, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            if case .concrete(.function(let pTypes, let rType, _, _)) = calleeSlot {
                for (i, arg) in args.enumerated() {
                    let pExp: WhereSlotState = i < pTypes.count ? .concrete(pTypes[i].pointeeType ?? pTypes[i]) : .unknown
                    _ = try inferWalkExpr(arg.expr, expected: pExp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }
                return .concrete(rType)
            }
            for arg in args {
                _ = try inferWalkExpr(arg.expr, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            }
            return .unknown

        case .call(let calleeName, let args):
            if let calleeEntry = inferredFuncs[calleeName], args.count == calleeEntry.paramSlots.count {
                for i in args.indices {
                    let currentParamSlot = inferredFuncs[calleeName]?.paramSlots[i] ?? .unknown
                    let argExp: WhereSlotState = {
                        if case .concrete(let pt) = currentParamSlot {
                            return .concrete(pt.pointeeType ?? pt)
                        }
                        return currentParamSlot
                    }()
                    let argSlot = try inferWalkExpr(args[i].expr, expected: argExp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                    if argSlot != .unknown {
                        try unifyFunctionParam(fnName: calleeName, paramIndex: i, with: argSlot, inferredFuncs: &inferredFuncs, changed: &changed)
                    }
                    if let updatedSlot = inferredFuncs[calleeName]?.paramSlots[i], updatedSlot.isKnownConcrete {
                        _ = try inferWalkExpr(args[i].expr, expected: updatedSlot, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                    }
                }
                if expected != .unknown {
                    try unifyFunctionReturn(fnName: calleeName, with: expected, inferredFuncs: &inferredFuncs, changed: &changed)
                }
                return inferredFuncs[calleeName]?.returnSlot ?? .unknown
            }
            if let fn = ctx.program.env.lookupFunctionOrAlias(calleeName), fn.typeParams.isEmpty {
                for (i, arg) in args.enumerated() {
                    let pExp: WhereSlotState = i < fn.params.count ? .concrete(fn.params[i].type.pointeeType ?? fn.params[i].type) : .unknown
                    _ = try inferWalkExpr(arg.expr, expected: pExp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }
                return .concrete(resolveKnownType(fn.returnType, ctx: ctx))
            }
            if let fn = ctx.program.env.lookupFunctionOrAlias(calleeName), !fn.typeParams.isEmpty {
                let typeParamNames = Set(fn.typeParams.map(\.name))
                for (i, arg) in args.enumerated() {
                    let argExp: WhereSlotState
                    if i < fn.params.count, !containsAnyTypeParam(fn.params[i].type, typeParamNames) {
                        argExp = .concrete(fn.params[i].type.pointeeType ?? fn.params[i].type)
                    } else {
                        argExp = .unknown
                    }
                    _ = try inferWalkExpr(arg.expr, expected: argExp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }
                if !containsAnyTypeParam(fn.returnType, typeParamNames) {
                    return .concrete(resolveKnownType(fn.returnType, ctx: ctx))
                }
                return .unknown
            }
            if let gfa = ctx.program.env.lookupGenericFunctionAlias(calleeName), gfa.aliasTypeParams.isEmpty {
                let map = Dictionary(uniqueKeysWithValues: zip(gfa.targetFunction.typeParams.map(\.name), gfa.targetTypeArgs))
                for (i, arg) in args.enumerated() {
                    let pType = i < gfa.targetFunction.params.count ? ((try? substituteType(gfa.targetFunction.params[i].type, map: map, selfType: nil, ctx: ctx)) ?? .inferred) : .inferred
                    let exp: WhereSlotState = pType == .inferred ? .unknown : .concrete(pType.pointeeType ?? pType)
                    _ = try inferWalkExpr(arg.expr, expected: exp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }
                if let subRet = try? substituteType(gfa.targetFunction.returnType, map: map, selfType: nil, ctx: ctx) {
                    return .concrete(resolveKnownType(subRet, ctx: ctx))
                }
            }
            if let stDef = ctx.program.env.lookupStruct(calleeName), stDef.typeParams.isEmpty {
                for (i, arg) in args.enumerated() {
                    let fieldType: LilaType?
                    if let label = arg.label {
                        fieldType = stDef.fields.first(where: { $0.name == label })?.type
                    } else if i < stDef.fields.count {
                        fieldType = stDef.fields[i].type
                    } else {
                        fieldType = nil
                    }
                    let exp: WhereSlotState = fieldType.map { .concrete($0.pointeeType ?? $0) } ?? .unknown
                    _ = try inferWalkExpr(arg.expr, expected: exp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }
                return .concrete(.custom(stDef.name))
            }
            if let objDef = ctx.program.env.lookupObject(calleeName), objDef.typeParams.isEmpty {
                for (i, arg) in args.enumerated() {
                    let fieldType: LilaType?
                    if let initDef = objDef.initializer {
                        fieldType = i < initDef.params.count ? initDef.params[i].type : nil
                    } else if let label = arg.label {
                        fieldType = objDef.fields.first(where: { $0.name == label })?.type
                    } else if i < objDef.fields.count {
                        fieldType = objDef.fields[i].type
                    } else {
                        fieldType = nil
                    }
                    let exp: WhereSlotState = fieldType.map { .concrete($0.pointeeType ?? $0) } ?? .unknown
                    _ = try inferWalkExpr(arg.expr, expected: exp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }
                return .concrete(.custom(objDef.name))
            }
            if let ntDef = ctx.program.env.lookupNewtype(calleeName) {
                for arg in args {
                    _ = try inferWalkExpr(arg.expr, expected: .concrete(ntDef.immediateUnderlying), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }
                return .concrete(.custom(ntDef.name))
            }
            if let builtinT = builtInConversionTarget(calleeName) {
                for arg in args {
                    _ = try inferWalkExpr(arg.expr, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }
                return .concrete(builtinT)
            }
            if let (uDef, variant) = try? resolveUnqualifiedVariant(name: calleeName, expectedType: expected.concreteType, tryErrorHint: ctx.tryExpectedErrorType, ctx: &ctx),
               uDef.typeParams.isEmpty {
                for (i, arg) in args.enumerated() {
                    let fieldType: LilaType?
                    if let label = arg.label {
                        fieldType = variant.fields.first(where: { $0.name == label })?.type
                    } else if i < variant.fields.count {
                        fieldType = variant.fields[i].type
                    } else {
                        fieldType = nil
                    }
                    let exp: WhereSlotState = fieldType.map { .concrete($0.pointeeType ?? $0) } ?? .unknown
                    _ = try inferWalkExpr(arg.expr, expected: exp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }
                return .concrete(.custom(uDef.name))
            }
            for arg in args {
                _ = try inferWalkExpr(arg.expr, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            }
            return .unknown

        case .genericCall(let name, let typeArgs, let args):
            if let gfa = ctx.program.env.lookupGenericFunctionAlias(name), gfa.aliasTypeParams.count == typeArgs.count {
                let aliasMap = Dictionary(uniqueKeysWithValues: zip(gfa.aliasTypeParams.map(\.name), typeArgs))
                let mappedArgs = gfa.targetTypeArgs.compactMap { try? substituteType($0, map: aliasMap, selfType: nil, ctx: ctx) }
                if mappedArgs.count == gfa.targetFunction.typeParams.count {
                    let map = Dictionary(uniqueKeysWithValues: zip(gfa.targetFunction.typeParams.map(\.name), mappedArgs))
                    for (i, arg) in args.enumerated() {
                        let pType = i < gfa.targetFunction.params.count ? ((try? substituteType(gfa.targetFunction.params[i].type, map: map, selfType: nil, ctx: ctx)) ?? .inferred) : .inferred
                        let exp: WhereSlotState = pType == .inferred ? .unknown : .concrete(pType.pointeeType ?? pType)
                        _ = try inferWalkExpr(arg.expr, expected: exp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                    }
                    if let subRet = try? substituteType(gfa.targetFunction.returnType, map: map, selfType: nil, ctx: ctx) {
                        return .concrete(subRet)
                    }
                }
            }
            if let fn = ctx.program.env.lookupFunctionOrAlias(name), fn.typeParams.count == typeArgs.count {
                let map = Dictionary(uniqueKeysWithValues: zip(fn.typeParams.map(\.name), typeArgs))
                for (i, arg) in args.enumerated() {
                    let pType = i < fn.params.count ? ((try? substituteType(fn.params[i].type, map: map, selfType: nil, ctx: ctx)) ?? .inferred) : .inferred
                    let exp: WhereSlotState = pType == .inferred ? .unknown : .concrete(pType.pointeeType ?? pType)
                    _ = try inferWalkExpr(arg.expr, expected: exp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }
                if let subRet = try? substituteType(fn.returnType, map: map, selfType: nil, ctx: ctx) {
                    return .concrete(subRet)
                }
            }
            for arg in args {
                _ = try inferWalkExpr(arg.expr, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            }
            return .unknown

        case .memberAccess(let target, let member):
            if case .variable(let uName) = target,
               let uDef = ctx.program.env.lookupUnion(uName),
               let variant = uDef.variants.first(where: { $0.name == member }),
               variant.fields.isEmpty, uDef.typeParams.isEmpty {
                return .concrete(.custom(uDef.name))
            }
            let tSlot = try inferWalkExpr(target, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            if let tt = tSlot.concreteType {
                let deref = tt.pointeeType ?? tt
                if isAbstractType(deref, ctx: ctx) {
                    let caps = capabilities(for: deref, ctx: ctx)
                    if let f = caps.fields[member] {
                        return .concrete(f.type)
                    }
                }
                if let st = try? lookupCheckedStruct(for: deref, ctx: &ctx),
                   let f = st.fields.first(where: { $0.name == member }) {
                    return .concrete(f.type)
                }
                if let obj = try? lookupCheckedObject(for: deref, ctx: &ctx),
                   let f = obj.fields.first(where: { $0.name == member }) {
                    return .concrete(f.type)
                }
            }
            return .unknown

        case .methodCall(let target, let method, let args):
            if case .variable(let uName) = target,
               let uDef = ctx.program.env.lookupUnion(uName),
               let variant = uDef.variants.first(where: { $0.name == method }),
               uDef.typeParams.isEmpty {
                for (i, arg) in args.enumerated() {
                    let ft: LilaType?
                    if let label = arg.label {
                        ft = variant.fields.first(where: { $0.name == label })?.type
                    } else if i < variant.fields.count {
                        ft = variant.fields[i].type
                    } else {
                        ft = nil
                    }
                    let exp: WhereSlotState = ft.map { .concrete($0.pointeeType ?? $0) } ?? .unknown
                    _ = try inferWalkExpr(arg.expr, expected: exp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }
                return .concrete(.custom(uDef.name))
            }
            let tSlot = try inferWalkExpr(target, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            if let tt = tSlot.concreteType {
                let deref = tt.pointeeType ?? tt
                if deref == .string {
                    for arg in args {
                        _ = try inferWalkExpr(arg.expr, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                    }
                    switch method {
                    case "count", "length": return .concrete(.int64)
                    case "isEmpty", "contains", "startsWith", "endsWith": return .concrete(.bool)
                    default: break
                    }
                }
                if isAbstractType(deref, ctx: ctx) {
                    let caps = capabilities(for: deref, ctx: ctx)
                    if let m = caps.methods[method]?.first(where: { $0.params.count == args.count }) ?? caps.methods[method]?.first {
                        for (i, arg) in args.enumerated() {
                            let pExp: WhereSlotState = i < m.params.count ? .concrete(m.params[i].type.pointeeType ?? m.params[i].type) : .unknown
                            _ = try inferWalkExpr(arg.expr, expected: pExp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                        }
                        return .concrete(m.returnType)
                    }
                }
                if let obj = try? lookupCheckedObject(for: deref, ctx: &ctx),
                   let m = obj.methods[method] {
                    for (i, arg) in args.enumerated() {
                        let pExp: WhereSlotState = i < m.params.count ? .concrete(m.params[i].type.pointeeType ?? m.params[i].type) : .unknown
                        _ = try inferWalkExpr(arg.expr, expected: pExp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                    }
                    return .concrete(m.returnType)
                }
                if let uInfo = try? lookupCheckedUnionInfo(for: deref, ctx: &ctx),
                   let m = uInfo.def.methods[method] {
                    for (i, arg) in args.enumerated() {
                        let pExp: WhereSlotState = i < m.params.count ? .concrete(m.params[i].type.pointeeType ?? m.params[i].type) : .unknown
                        _ = try inferWalkExpr(arg.expr, expected: pExp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                    }
                    return .concrete(m.returnType)
                }
            }
            for arg in args {
                _ = try inferWalkExpr(arg.expr, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            }
            return .unknown

        case .qualifiedVariant(let typeName, let typeArgs, let variantName, let args):
            let uType: LilaType = typeArgs.isEmpty ? .custom(typeName) : .generic(name: typeName, args: typeArgs)
            if let info = try? lookupCheckedUnionInfo(for: uType, ctx: &ctx),
               let variant = info.def.variants.first(where: { $0.name == variantName }) {
                if let args {
                    for (i, arg) in args.enumerated() {
                        let ft: LilaType? = arg.label.flatMap { lbl in variant.fields.first(where: { $0.name == lbl })?.type }
                            ?? (i < variant.fields.count ? variant.fields[i].type : nil)
                        let exp: WhereSlotState = ft.map { .concrete($0.pointeeType ?? $0) } ?? .unknown
                        _ = try inferWalkExpr(arg.expr, expected: exp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                    }
                }
                return .concrete(uType)
            }
            if let args {
                for arg in args {
                    _ = try inferWalkExpr(arg.expr, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }
            }
            return .concrete(uType)

        case .variantCandidates(let unionNames, let variantName, let args):
            let matchedUnion: CheckedUnionDef? = {
                if let expT = expected.concreteType,
                   case .custom(let expName) = expT,
                   unionNames.contains(expName) {
                    return ctx.program.env.lookupUnion(expName)
                }
                if unionNames.count == 1 {
                    return ctx.program.env.lookupUnion(unionNames[0])
                }
                return nil
            }()
            if let uDef = matchedUnion, let variant = uDef.variants.first(where: { $0.name == variantName }), uDef.typeParams.isEmpty {
                if let args {
                    for (i, arg) in args.enumerated() {
                        let ft: LilaType? = arg.label.flatMap { lbl in variant.fields.first(where: { $0.name == lbl })?.type }
                            ?? (i < variant.fields.count ? variant.fields[i].type : nil)
                        let exp: WhereSlotState = ft.map { .concrete($0.pointeeType ?? $0) } ?? .unknown
                        _ = try inferWalkExpr(arg.expr, expected: exp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                    }
                }
                return .concrete(.custom(uDef.name))
            }
            if let args {
                for arg in args {
                    _ = try inferWalkExpr(arg.expr, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }
            }
            return .unknown

        case .unary(let op, let inner):
            switch op {
            case .not:
                _ = try inferWalkExpr(inner, expected: .concrete(.bool), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                return .concrete(.bool)
            case .negate, .bitNot:
                return try inferWalkExpr(inner, expected: expected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            }

        case .binary(let op, let lhs, let rhs):
            switch op {
            case .logicalAnd, .logicalOr, .logicalXor:
                _ = try inferWalkExpr(lhs, expected: .concrete(.bool), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                _ = try inferWalkExpr(rhs, expected: .concrete(.bool), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                return .concrete(.bool)

            case .add, .subtract, .multiply, .divide, .intDivide, .intModulo,
                 .bitAnd, .bitOr, .bitXor, .shl, .shr, .concat,
                 .equal, .notEqual, .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
                let isComparison = (op == .equal || op == .notEqual || op == .lessThan || op == .lessThanOrEqual || op == .greaterThan || op == .greaterThanOrEqual)
                let initialOpExpected: WhereSlotState = isComparison ? .unknown : (op == .concat ? .concrete(.string) : expected)
                let lSlot = try inferWalkExpr(lhs, expected: initialOpExpected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                let rExpected: WhereSlotState = {
                    if lSlot.isKnownConcrete { return lSlot }
                    if initialOpExpected.isKnownConcrete { return initialOpExpected }
                    return lSlot
                }()
                let rSlot = try inferWalkExpr(rhs, expected: rExpected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                // Custom operator check if operand is a user object or abstract type.
                if let opType = lSlot.concreteType ?? rSlot.concreteType {
                    if let opSig = try? findCustomBinaryOperator(op: op, operandType: opType, ctx: &ctx) {
                        if opSig.params.count == 2 {
                            _ = try inferWalkExpr(lhs, expected: .concrete(opSig.params[0]), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                            _ = try inferWalkExpr(rhs, expected: .concrete(opSig.params[1]), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                        }
                        return .concrete(opSig.returnType)
                    }
                    // Built-in same-type constraint: push concrete side back into the other side.
                    if !lSlot.isKnownConcrete {
                        _ = try inferWalkExpr(lhs, expected: .concrete(opType), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                    }
                    if !rSlot.isKnownConcrete {
                        _ = try inferWalkExpr(rhs, expected: .concrete(opType), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                    }
                    return isComparison ? .concrete(.bool) : .concrete(opType)
                }
                let combined: WhereSlotState
                if lSlot != .unknown && rSlot != .unknown {
                    combined = (try? unifySlot(lSlot, with: rSlot, funcName: currentFnName ?? "where", subject: "binary '\(op.symbol)'")) ?? lSlot
                } else {
                    combined = lSlot != .unknown ? lSlot : rSlot
                }
                if combined != .unknown {
                    if lSlot == .unknown {
                        _ = try inferWalkExpr(lhs, expected: combined, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                    }
                    if rSlot == .unknown {
                        _ = try inferWalkExpr(rhs, expected: combined, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                    }
                }
                return isComparison ? .concrete(.bool) : combined
            }

        case .arrayLiteral(let elems), .unopenedArrayLiteral(let elems):
            var elemExp: WhereSlotState = .unknown
            if case .concrete(.generic(name: LilaStdlibNames.array, args: let args)) = expected, let el = args.first {
                elemExp = .concrete(el)
            }
            var foundElem: WhereSlotState = elemExp
            for el in elems {
                let s = try inferWalkExpr(el, expected: foundElem, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                if foundElem == .unknown && s.isKnownConcrete {
                    foundElem = s
                }
            }
            if case .concrete(let elT) = foundElem {
                return .concrete(.generic(name: LilaStdlibNames.array, args: [elT]))
            }
            return .unknown

        case .subscriptAccess(let target, let index):
            let tSlot = try inferWalkExpr(target, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            _ = try inferWalkExpr(index, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            if case .concrete(.generic(name: LilaStdlibNames.array, args: let args)) = tSlot, let el = args.first {
                return .concrete(el)
            }
            return .unknown

        case .rangeExpr(let start, let end, let isInclusive):
            let sSlot = try inferWalkExpr(start, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            let eSlot = try inferWalkExpr(end, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            let el = sSlot.concreteType ?? eSlot.concreteType ?? .int64
            return .concrete(.generic(name: isInclusive ? LilaStdlibNames.closedRange : LilaStdlibNames.range, args: [el]))

        case .rangeSlice(let target, let start, let end, _):
            _ = try inferWalkExpr(target, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            if let start { _ = try inferWalkExpr(start, expected: .concrete(.int64), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx) }
            if let end { _ = try inferWalkExpr(end, expected: .concrete(.int64), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx) }
            return .unknown

        case .matchExpr(let subject, let arms):
            let subSlot = try inferWalkExpr(subject, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            var resultSlot: WhereSlotState = expected
            for arm in arms {
                var armLocals = localVars
                if let subType = subSlot.concreteType {
                    bindInferencePattern(arm.pattern, expectedUnion: subType, into: &armLocals, ctx: &ctx)
                }
                if let guardExpr = arm.guardExpr {
                    _ = try inferWalkExpr(guardExpr, expected: .concrete(.bool), localVars: armLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }
                try inferWalkStatements(arm.statements, expectedReturn: .unknown, localVars: &armLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                if let valueExpr = arm.valueExpr {
                    let valSlot = try inferWalkExpr(valueExpr, expected: resultSlot, localVars: armLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                    if valSlot != .unknown {
                        if resultSlot == .unknown {
                            resultSlot = valSlot
                        } else if let merged = try? unifySlot(resultSlot, with: valSlot, funcName: currentFnName ?? "where", subject: "match arm") {
                            resultSlot = merged
                        }
                    }
                }
            }
            return resultSlot

        default:
            return .unknown
        }
    }

    static func builtInConversionTarget(_ name: String) -> LilaType? {
        switch name {
        case "Int8": return .int8
        case "Int16": return .int16
        case "Int32": return .int32
        case "Int64", "Int": return .int64
        case "UInt8": return .uint8
        case "UInt16": return .uint16
        case "UInt32": return .uint32
        case "UInt64": return .uint64
        case "Float32": return .float32
        case "Float64", "Float": return .float64
        case "String": return .string
        case "Bool": return .bool
        default: return nil
        }
    }

    static func findCustomBinaryOperator(
        op: LilaBinaryOp,
        operandType: LilaType,
        ctx: inout CheckContext
    ) throws -> (params: [LilaType], returnType: LilaType)? {
        guard let opSym = LilaOperatorSymbol(binaryOpOrNil: op) else { return nil }
        let key = OperatorKey(op: opSym, arity: 2)
        if isAbstractType(operandType, ctx: ctx) {
            if let sig = capabilities(for: operandType, ctx: ctx).operators[key]?.first {
                return (sig.params, sig.returnType)
            }
            return nil
        }
        if let obj = try? lookupCheckedObject(for: operandType, ctx: &ctx),
           let opDecl = obj.operators[key] {
            return (opDecl.params.map(\.type), opDecl.returnType)
        }
        if let uInfo = try? lookupCheckedUnionInfo(for: operandType, ctx: &ctx),
           let opDecl = uInfo.def.operators[key] {
            return (opDecl.params.map(\.type), opDecl.returnType)
        }
        return nil
    }

}

extension LilaOperatorSymbol {
    init?(binaryOpOrNil op: LilaBinaryOp) {
        switch op {
        case .logicalAnd, .logicalOr, .logicalXor:
            return nil
        default:
            self = LilaOperatorSymbol(binaryOp: op)
        }
    }
}
