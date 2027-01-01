// WhereTypeInference.swift
//
// Fixed-point monomorphic type inference, slot unification, capture
// verification, and AST inference walkers for `where` module declarations.

import Foundation

extension LilaTypeChecker {

    // MARK: - Inference Slot State

    private enum WhereSlotState: Equatable {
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

    private struct InferredWhereFunc {
        let canonicalName: String
        let displayName: String
        let paramNames: [String]
        let paramTakes: [Bool]
        let paramDefaults: [LilaExpr?]
        var paramSlots: [WhereSlotState]
        var returnSlot: WhereSlotState
        let body: [LilaStmt]
        let annotations: LilaAnnotations
        let isComptime: Bool
        var sawValueReturn: Bool = false
        var sawBareReturn: Bool = false
    }

    private struct WhereLetDecl {
        let name: String
        let rawType: LilaType?
        let value: LilaExpr
    }

    private struct ResolvedWhereSignature {
        let params: [LilaParam]
        let returnType: LilaType
    }

    private struct SavedWhereCallableState {
        let key: String?
        let selfMode: LilaSelfMode?
        let activeLoopInitCheck: (baselineMaybeLet: Set<String>, baselineDefInit: Set<String>)?
        let returnType: LilaType?
        let allowedEffects: LilaEffectSet
        let usedEffects: LilaEffectSet
        let violatesPurity: Bool
        let paramNames: Set<String>
        let params: [LilaParam]
        let paramScopeDepth: Int?
        let scopeDepth: Int?
        let whereCaptureGuard: WhereCaptureGuard?
        let whereCheckContext: WhereCheckContext?
        let syncObjectName: String?
        let isInsideIsolatedObject: Bool
        let allowLinkInCurrentTypeDecl: Bool
        let currentMethodVisibility: LilaVisibility?

        init(from ctx: CheckContext) {
            self.key = ctx.callable.key
            self.selfMode = ctx.callable.selfMode
            self.activeLoopInitCheck = ctx.flow.activeLoopInitCheck
            self.returnType = ctx.callable.returnType
            self.allowedEffects = ctx.callable.allowedEffects
            self.usedEffects = ctx.callable.usedEffects
            self.violatesPurity = ctx.callable.violatesPurity
            self.paramNames = ctx.callable.paramNames
            self.params = ctx.callable.params
            self.paramScopeDepth = ctx.callable.paramScopeDepth
            self.scopeDepth = ctx.callable.scopeDepth
            self.whereCaptureGuard = ctx.whereCaptureGuard
            self.whereCheckContext = ctx.whereCheckContext
            self.syncObjectName = ctx.callable.syncObjectName
            self.isInsideIsolatedObject = ctx.callable.isInsideIsolatedObject
            self.allowLinkInCurrentTypeDecl = ctx.callable.allowLinkInCurrentTypeDecl
            self.currentMethodVisibility = ctx.callable.currentMethodVisibility
        }

        func restore(
            into ctx: inout CheckContext,
            selfModeOverride: LilaSelfMode?,
            initState: InitDefiniteState?
        ) {
            ctx.callable.key = key
            ctx.whereCheckContext = whereCheckContext
            ctx.whereCaptureGuard = whereCaptureGuard
            ctx.callable.syncObjectName = syncObjectName
            ctx.callable.isInsideIsolatedObject = isInsideIsolatedObject
            ctx.callable.allowLinkInCurrentTypeDecl = allowLinkInCurrentTypeDecl
            ctx.callable.currentMethodVisibility = currentMethodVisibility
            ctx.callable.selfMode = selfModeOverride ?? selfMode
            ctx.flow.initState = initState
            ctx.flow.activeLoopInitCheck = activeLoopInitCheck
            ctx.callable.returnType = returnType
            ctx.callable.allowedEffects = allowedEffects
            ctx.callable.usedEffects = usedEffects
            ctx.callable.violatesPurity = violatesPurity
            ctx.callable.paramNames = paramNames
            ctx.callable.params = params
            ctx.callable.paramScopeDepth = paramScopeDepth
            ctx.callable.scopeDepth = scopeDepth
        }
    }

    private static let maxWhereInferencePasses = 128

    // MARK: - Callable + `where` Checking Orchestrator

    /// Type-checks `whereDecls` inside a dedicated `where` scope (with signature inference,
    /// effect/purity bounds, and no-capture enforcement), optionally persists/emits lowered
    /// declarations to depth 0, and then type-checks `enclosingBody` in a child parameter scope.
    private static func checkCallableBodyWithWhere(
        whereDecls: [LilaStmt],
        body enclosingBody: [LilaStmt],
        enclosingDisplayName: String,
        enclosingParams: [LilaParam],
        enclosingReturnType: LilaType,
        enclosingAllowedEffects: LilaEffectSet,
        enclosingInitState: InitDefiniteState? = nil,
        enclosingSelfMode: LilaSelfMode? = nil,
        bindComptimeTypeParams: [LilaTypeParam] = [],
        forbidComptimeParamIsolation: Bool = false,
        discardEmittedDecls: Bool = false,
        registerStrictnessParams: Bool = true,
        comptimeParamDescriptors: [String: InvocationDescriptor] = [:],
        ctx: inout CheckContext
    ) throws -> (loweredBody: [LilaStmt], finalInitState: InitDefiniteState?) {
        // 1. Push the `where` scope below the enclosing callable's parameter scope.
        ctx.program.env.pushScope()
        let whereScopeIdx = ctx.program.env.scopes.count - 1
        if !bindComptimeTypeParams.isEmpty {
            bindComptimeParams(bindComptimeTypeParams, scopeIdx: whereScopeIdx, ctx: &ctx)
        }
        // Invariant: clear any un-drained monomorphizations keyed to `whereScopeIdx` before popping
        // the scope so an error throw cannot leave stale entries for a reused scope depth.
        defer {
            _ = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: whereScopeIdx)
            ctx.popScope()
        }

        // Save enclosing callable context and isolate `where` checking from `self`, `initState`,
        // and outer loop/monitor state (enforcing no-capture of enclosing locals/parameters).
        let savedState = SavedWhereCallableState(from: ctx)

        let enclosingIsIsolated = ctx.callable.isInsideIsolatedObject
        ctx.callable.selfMode = nil
        ctx.callable.isInsideIsolatedObject = false
        ctx.callable.allowLinkInCurrentTypeDecl = false
        ctx.callable.currentMethodVisibility = nil
        ctx.flow.initState = nil
        ctx.flow.activeLoopInitCheck = nil
        ctx.callable.syncObjectName = nil
        ctx.whereCheckContext = WhereCheckContext(
            enclosingDisplayName: enclosingDisplayName,
            enclosingAllowedEffects: enclosingAllowedEffects,
            isInsideIsolatedObject: enclosingIsIsolated
        )
        ctx.whereCaptureGuard = WhereCaptureGuard(
            minAllowedScopeDepth: whereScopeIdx,
            enclosingDisplayName: enclosingDisplayName
        )

        let loweredWhereDecls: [LilaStmt]
        do {
            loweredWhereDecls = try checkStatementListWithDeclarations(
                whereDecls,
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
                },
                ctx: &ctx
            )
        } catch {
            // Restore enclosing callable state even when `where` checking throws.
            savedState.restore(into: &ctx, selfModeOverride: enclosingSelfMode, initState: enclosingInitState)
            throw error
        }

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
        savedState.restore(into: &ctx, selfModeOverride: enclosingSelfMode, initState: enclosingInitState)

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
            registerStrictnessParams: registerStrictnessParams,
            ctx: &ctx
        )

        let pendingDeinitStart = ctx.program.pendingLocalDeinitChecks.count
        let loweredBody = try checkStatementList(enclosingBody, ctx: &ctx)
        try drainPendingLocalDeinitChecks(from: pendingDeinitStart, ctx: &ctx)
        if ctx.callable.isDeferredComptimeTemplateSpecialization {
            var usage: [String: (read: Bool, mutated: Bool)] = [:]
            for param in enclosingParams {
                let key = VarKey(scopeDepth: bodyScopeIdx, name: param.name)
                usage[param.name] = (
                    read: ctx.program.strictness.wasVariableRead(key: key),
                    mutated: ctx.program.strictness.wasVariableMutated(key: key)
                )
            }
            ctx.callable.lastSpecializationParamUsage = usage
        }
        let resultingInitState = ctx.flow.initState

        // Drain any generic instantiations of `where`-declared generics triggered from `enclosingBody`.
        let bodyTriggeredMonos = ctx.program.emittedMonoDeclsByDepth.removeValue(forKey: whereScopeIdx) ?? []
        if !discardEmittedDecls && !bodyTriggeredMonos.isEmpty {
            ctx.program.emittedMonoDeclsByDepth[0, default: []].append(contentsOf: bodyTriggeredMonos)
        }

        return (loweredBody, resultingInitState)
    }

    /// Binds callable parameters (and optional abstract comptime type parameters) into `bodyScopeIdx`.
    private static func bindCallableParameters(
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
        ctx.callable.params = params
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
                    level: ctx.callable.strictness,
                    allowedWarnings: ctx.callable.allowedWarnings
                )
            }
        }
    }

    static func drainPendingLocalDeinitChecks(from start: Int, ctx: inout CheckContext) throws {
        guard ctx.program.pendingLocalDeinitChecks.count > start else { return }
        let pending = Array(ctx.program.pendingLocalDeinitChecks[start...])
        ctx.program.pendingLocalDeinitChecks.removeSubrange(start...)
        for item in pending where !ctx.flow.definitelyMovedVariables.contains(item.key)
            && !ctx.flow.definitelyEmptiedCollections.contains(item.key) {
            try checkLocalValuePureDeinit(item.type, context: item.context, ctx: &ctx)
            if let binding = ctx.program.env.lookupVariable(item.key.name),
               case .unique(let desc) = binding.invocationOrigin,
               !desc.capturedDeinitEffects.isPure {
                try requireEffects(
                    desc.capturedDeinitEffects,
                    operation: "dropping unexecuted invocation '\(item.key.name)'",
                    ctx: &ctx
                )
                try requirePureCall(
                    calleeIsPure: false,
                    operation: "dropping unexecuted invocation '\(item.key.name)'",
                    ctx: &ctx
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
        let savedCondCtx = ctx.readOnlyConditionContext
        let savedDisplayName = ctx.callable.displayName
        ctx.readOnlyConditionContext = nil
        ctx.callable.displayName = LilaDiagnosticFormatting.callableDisplayName(displayName)
        defer {
            ctx.readOnlyConditionContext = savedCondCtx
            ctx.callable.displayName = savedDisplayName
        }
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
                enclosingInitState: initState,
                enclosingSelfMode: selfMode,
                bindComptimeTypeParams: bindComptimeTypeParams,
                forbidComptimeParamIsolation: forbidComptimeParamIsolation,
                discardEmittedDecls: discardEmittedWhereDecls,
                registerStrictnessParams: registerStrictnessParams,
                comptimeParamDescriptors: comptimeParamDescriptors,
                ctx: &ctx
            )
            if initState != nil {
                ctx.flow.initState = nil
                ctx.flow.activeLoopInitCheck = nil
            }
        } else {
            let pendingDeinitStart = ctx.program.pendingLocalDeinitChecks.count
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
            try drainPendingLocalDeinitChecks(from: pendingDeinitStart, ctx: &ctx)
            for param in params where param.isTake {
                let paramKey = VarKey(scopeDepth: bodyScopeIdx, name: param.name)
                if !ctx.flow.definitelyMovedVariables.contains(paramKey)
                    && !ctx.flow.definitelyEmptiedCollections.contains(paramKey) {
                    try checkLocalValuePureDeinit(param.type, context: "parameter '\(param.name)'", ctx: &ctx)
                }
            }
            if ctx.callable.isAdaptsScope && ctx.callable.adaptsCollector == nil {
                for param in params where !param.isTake {
                    let paramKey = VarKey(scopeDepth: bodyScopeIdx, name: param.name)
                    guard !ctx.flow.definitelyMovedVariables.contains(paramKey),
                          !ctx.program.strictness.wasVariableRead(key: paramKey),
                          containsAbstractTypeParam(param.type, ctx: ctx),
                          !satisfiesNoDeinit(
                              param.type,
                              env: ctx.program.env,
                              activeTypeParams: ctx.callable.activeTypeParams,
                              localTypeParams: ctx.callable.localTypeParams
                          ) else { continue }
                    ctx.callable.sawAdaptingOperation = true
                }
            }
            if selfMode == .consuming, let selfType = ctx.callable.selfType,
               !ctx.flow.definitelyMovedVariables.contains(selfMoveKey) {
                try checkLocalValuePureDeinit(selfType, context: "consuming receiver 'self'", ctx: &ctx)
            }
            if ctx.callable.isDeferredComptimeTemplateSpecialization {
                var usage: [String: (read: Bool, mutated: Bool)] = [:]
                for param in params {
                    let key = VarKey(scopeDepth: bodyScopeIdx, name: param.name)
                    usage[param.name] = (
                        read: ctx.program.strictness.wasVariableRead(key: key),
                        mutated: ctx.program.strictness.wasVariableMutated(key: key)
                    )
                }
                ctx.callable.lastSpecializationParamUsage = usage
            }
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

    private static func inferAndApplyWhereSignatures(
        whereDecls: inout [LilaStmt],
        whereScopeIdx: Int,
        enclosingBody: [LilaStmt],
        enclosingParams: [LilaParam],
        enclosingReturnType: LilaType,
        ctx: inout CheckContext
    ) throws {
        var inferredFuncs: [String: InferredWhereFunc] = [:]
        var inferredOrder: [String] = []
        var whereLetDecls: [WhereLetDecl] = []

        collectWhereInferenceTargets(
            from: whereDecls,
            whereScopeIdx: whereScopeIdx,
            inferredFuncs: &inferredFuncs,
            inferredOrder: &inferredOrder,
            whereLetDecls: &whereLetDecls,
            ctx: ctx
        )
        guard !inferredOrder.isEmpty else { return }

        // Prepare enclosing parameter locals map.
        var enclosingLocals: [String: WhereSlotState] = [:]
        for p in enclosingParams where p.type != .inferred {
            enclosingLocals[p.name] = .concrete(p.type)
        }

        let encRetSlot: WhereSlotState = enclosingReturnType == .inferred ? .unknown : .concrete(enclosingReturnType)

        // Fixed-point solver loop with dependency-driven dirty tracking.
        var whereLetTypes: [String: WhereSlotState] = [:]
        var passCount = 0

        struct FuncSlotSnapshot {
            let paramSlots: [WhereSlotState]
            let returnSlot: WhereSlotState
        }
        func snapshotFuncs() -> [String: FuncSlotSnapshot] {
            var result: [String: FuncSlotSnapshot] = [:]
            result.reserveCapacity(inferredFuncs.count)
            for (name, entry) in inferredFuncs {
                result[name] = FuncSlotSnapshot(paramSlots: entry.paramSlots, returnSlot: entry.returnSlot)
            }
            return result
        }
        func changedFuncNames(from before: [String: FuncSlotSnapshot]) -> Set<String> {
            var changedNames = Set<String>()
            for (name, entry) in inferredFuncs {
                guard let old = before[name] else {
                    changedNames.insert(name)
                    continue
                }
                if old.paramSlots != entry.paramSlots || old.returnSlot != entry.returnSlot {
                    changedNames.insert(name)
                }
            }
            return changedNames
        }
        func references(in statements: [LilaStmt]) -> Set<String> {
            var refs = Set<String>()
            LilaModuleSystem.collectCanonicalRefs(in: .block(statements), into: &refs)
            return refs
        }
        func references(in expr: LilaExpr) -> Set<String> {
            var refs = Set<String>()
            LilaModuleSystem.collectCanonicalRefs(in: .expr(expr), into: &refs)
            return refs
        }

        let bodyDeps = references(in: enclosingBody)
        var whereLetDeps: [String: Set<String>] = [:]
        var pendingWhereLets = Set(whereLetDecls.indices)
        for (idx, decl) in whereLetDecls.enumerated() {
            whereLetDeps[decl.name] = references(in: decl.value).union([decl.name])
            pendingWhereLets.insert(idx)
        }
        var funcDeps: [String: Set<String>] = [:]
        for fnName in inferredOrder {
            guard let entry = inferredFuncs[fnName] else { continue }
            var deps = references(in: entry.body)
            for defaultExpr in entry.paramDefaults {
                if let defaultExpr {
                    deps.formUnion(references(in: defaultExpr))
                }
            }
            funcDeps[fnName] = deps
        }

        var bodyDirty = true
        var pendingFunctions = Set(inferredOrder)
        while passCount < maxWhereInferencePasses {
            let hasWork = bodyDirty || !pendingWhereLets.isEmpty || !pendingFunctions.isEmpty
            guard hasWork else { break }
            passCount += 1
            var changedFunctions = Set<String>()
            var changedWhereLets = Set<String>()
            var changed = false

            // 1. Walk dirty `where` `let` initializers.
            if !pendingWhereLets.isEmpty {
                let dirtyLets = pendingWhereLets
                pendingWhereLets.removeAll()
                for idx in dirtyLets.sorted() where idx < whereLetDecls.count {
                    let decl = whereLetDecls[idx]
                    let expSlot: WhereSlotState = resolveDeclaredType(decl.rawType, ctx: ctx).map { .concrete($0) } ?? .unknown
                    changed = false
                    let inferredVal = try inferWalkExpr(
                        decl.value,
                        expected: expSlot,
                        localVars: whereLetTypes,
                        currentFnName: nil,
                        inferredFuncs: &inferredFuncs,
                        changed: &changed,
                        ctx: &ctx
                    )
                    let chosen = expSlot.isKnownConcrete ? expSlot : inferredVal
                    if chosen != .unknown && whereLetTypes[decl.name] != chosen {
                        whereLetTypes[decl.name] = chosen
                        changedWhereLets.insert(decl.name)
                    }
                }
            }
            if !changedWhereLets.isEmpty {
                for fnName in inferredOrder where !changedWhereLets.isDisjoint(with:funcDeps[fnName] ?? []) {
                    pendingFunctions.insert(fnName)
                }
                if bodyDirty || !changedWhereLets.isDisjoint(with:bodyDeps) {
                    bodyDirty = true
                }
            }

            // 2. Walk enclosing callable body only when its inputs changed.
            if bodyDirty {
                bodyDirty = false
                let before = snapshotFuncs()
                var encBodyLocals = enclosingLocals.merging(whereLetTypes) { a, _ in a }
                changed = false
                try inferWalkStatements(
                    enclosingBody,
                    expectedReturn: encRetSlot,
                    localVars: &encBodyLocals,
                    currentFnName: nil,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )
                changedFunctions.formUnion(changedFuncNames(from: before))
            }
            if !changedFunctions.isEmpty || !changedWhereLets.isEmpty {
                let changes = changedFunctions.union(changedWhereLets)
                for fnName in inferredOrder {
                    if changes.contains(fnName) || !changes.isDisjoint(with:funcDeps[fnName] ?? []) {
                        pendingFunctions.insert(fnName)
                    }
                }
            }

            // 3. Walk only dirty inferred `where` function bodies.
            if !pendingFunctions.isEmpty {
                let dirtyFunctions = pendingFunctions
                pendingFunctions.removeAll()
                for fnName in inferredOrder where dirtyFunctions.contains(fnName) {
                    guard let entry = inferredFuncs[fnName] else { continue }
                    var fnLocals = whereLetTypes
                    for (i, pName) in entry.paramNames.enumerated() {
                        fnLocals[pName] = entry.paramSlots[i]
                    }
                    let before = snapshotFuncs()
                    changed = false
                    try inferWalkStatements(
                        entry.body,
                        expectedReturn: entry.returnSlot,
                        localVars: &fnLocals,
                        currentFnName: fnName,
                        inferredFuncs: &inferredFuncs,
                        changed: &changed,
                        ctx: &ctx
                    )
                    changedFunctions.formUnion(changedFuncNames(from: before))
                }
            }

            // 4. When propagation stalls, promote standard literal defaults and empty/Void block returns.
            let passProducedChanges = !changedFunctions.isEmpty || !changedWhereLets.isEmpty
            if !passProducedChanges {
                let beforePromotion = snapshotFuncs()
                _ = promoteDefaultWhereSlots(inferredOrder: inferredOrder, inferredFuncs: &inferredFuncs)
                changedFunctions.formUnion(changedFuncNames(from: beforePromotion))
            }

            let allChanges = changedFunctions.union(changedWhereLets)
            guard !allChanges.isEmpty else { break }
            for (idx, decl) in whereLetDecls.enumerated() {
                if !allChanges.isDisjoint(with:whereLetDeps[decl.name] ?? []) {
                    pendingWhereLets.insert(idx)
                }
            }
            if !bodyDirty && !allChanges.isDisjoint(with:bodyDeps) {
                bodyDirty = true
            }
            for fnName in inferredOrder {
                if changedFunctions.contains(fnName) || !allChanges.isDisjoint(with:funcDeps[fnName] ?? []) {
                    pendingFunctions.insert(fnName)
                }
            }
        }

        let finalSignatures = try validateAndBuildFinalSignatures(
            inferredOrder: inferredOrder,
            inferredFuncs: inferredFuncs,
            ctx: &ctx
        )
        applyResolvedWhereSignatures(finalSignatures, to: &whereDecls, whereScopeIdx: whereScopeIdx, ctx: &ctx)
    }

    /// Collects only declarations belonging to this `where` scope. Nested `where` clauses
    /// attached to individual helpers are resolved separately by that helper's own
    /// `checkCallableBodyWithWhere` pass, where its scope and enclosing signature exist.
    private static func collectWhereInferenceTargets(
        from stmts: [LilaStmt],
        whereScopeIdx: Int,
        inferredFuncs: inout [String: InferredWhereFunc],
        inferredOrder: inout [String],
        whereLetDecls: inout [WhereLetDecl],
        ctx: CheckContext
    ) {
        for stmt in stmts {
            switch stmt {
            case .letDecl(_, let name, let rawType, let value):
                whereLetDecls.append(WhereLetDecl(name: name, rawType: rawType, value: value))
            case .funcDecl(_, let ann, let isComptime, let name, let typeParams, let params, let ret, _, let body, _):
                if typeParams.isEmpty {
                    let resolvedSig = ctx.program.env.scopes[whereScopeIdx].functions[name]
                    let effectiveParams = resolvedSig?.params ?? params
                    let effectiveRet = resolvedSig?.returnType ?? ret
                    let effectiveAnn = resolvedSig?.annotations ?? ann
                    let needsInference = effectiveRet == .inferred || effectiveParams.contains { $0.type == .inferred }
                    if needsInference {
                        let paramSlots: [WhereSlotState] = effectiveParams.map {
                            $0.type == .inferred ? .unknown : .concrete($0.type)
                        }
                        let retSlot: WhereSlotState = effectiveRet == .inferred ? .unknown : .concrete(effectiveRet)
                        let shortName = name.split(separator: ".").last.map(String.init) ?? name
                        inferredFuncs[name] = InferredWhereFunc(
                            canonicalName: name,
                            displayName: shortName,
                            paramNames: effectiveParams.map(\.name),
                            paramTakes: effectiveParams.map(\.isTake),
                            paramDefaults: effectiveParams.map(\.defaultValue),
                            paramSlots: paramSlots,
                            returnSlot: retSlot,
                            body: body,
                            annotations: effectiveAnn,
                            isComptime: isComptime
                        )
                        inferredOrder.append(name)
                    }
                }
            case .allowWarnings(let payload):
                collectWhereInferenceTargets(
                    from: [payload.stmt],
                    whereScopeIdx: whereScopeIdx,
                    inferredFuncs: &inferredFuncs,
                    inferredOrder: &inferredOrder,
                    whereLetDecls: &whereLetDecls,
                    ctx: ctx
                )
            case .varDecl, .letDestructure, .assignment, .memberAssignment, .subscriptAssignment,
                 .ifElse, .whileLoop, .forLoop, .forRangeLoop, .forEachLoop,
                 .forEachPatternLoop, .returnStmt, .block, .comptimeBlock,
                 .structDecl, .unionDecl, .matchStmt, .objectDecl, .newtypeDecl,
                 .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl,
                 .closureDecl, .stmtWithWhere, .comptimeIf, .comptimeMatch, .expr, .moduleHeader, .moduleDecl,
                 .openDecl, .breakStmt, .continueStmt, .strictnessDirective, .documented:
                break
            }
        }
    }

    private static func promoteLiteralSlot(_ slot: inout WhereSlotState) -> Bool {
        switch slot {
        case .untypedIntLiteral:
            slot = .concrete(.int64)
            return true
        case .untypedFloatLiteral:
            slot = .concrete(.float64)
            return true
        case .unknown, .concrete:
            return false
        }
    }

    private static func promoteDefaultWhereSlots(
        inferredOrder: [String],
        inferredFuncs: inout [String: InferredWhereFunc]
    ) -> Bool {
        var didDefault = false
        for fnName in inferredOrder {
            guard var entry = inferredFuncs[fnName] else { continue }
            for i in entry.paramSlots.indices {
                if promoteLiteralSlot(&entry.paramSlots[i]) {
                    didDefault = true
                }
            }
            if promoteLiteralSlot(&entry.returnSlot) {
                didDefault = true
            } else if entry.returnSlot == .unknown && !entry.sawValueReturn {
                entry.returnSlot = .concrete(.void)
                didDefault = true
            }
            inferredFuncs[fnName] = entry
        }
        return didDefault
    }

    private static func validateAndBuildFinalSignatures(
        inferredOrder: [String],
        inferredFuncs: [String: InferredWhereFunc],
        ctx: inout CheckContext
    ) throws -> [String: ResolvedWhereSignature] {
        var finalSignatures: [String: ResolvedWhereSignature] = [:]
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
                resolvedParams.append(LilaParam(
                    name: pName,
                    type: pType,
                    isTake: entry.paramTakes[i],
                    isComptime: false,
                    defaultValue: entry.paramDefaults[i]
                ))
            }
            guard let retType = entry.returnSlot.concreteType else {
                throw LilaCompileError.cannotInferWhereReturnType(funcName: entry.displayName)
            }
            try forbidComptimeOnlyTypeAtRuntime(retType, contextDesc: "function '\(entry.displayName)'", allowComptimeOnly: entry.isComptime)
            try validatePointerType(retType, position: .returnType(callable: entry.displayName), isTake: false, ctx: ctx)
            try ensureTypeReady(retType, ctx: &ctx)
            finalSignatures[fnName] = ResolvedWhereSignature(params: resolvedParams, returnType: retType)
        }
        return finalSignatures
    }

    private static func applyResolvedWhereSignatures(
        _ finalSignatures: [String: ResolvedWhereSignature],
        to whereDecls: inout [LilaStmt],
        whereScopeIdx: Int,
        ctx: inout CheckContext
    ) {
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
                    isSingleExprBody: existing.isSingleExprBody,
                    isUnannotatedWhereHelper: existing.isUnannotatedWhereHelper,
                    rawBody: existing.rawBody,
                    rawWhereDecls: existing.rawWhereDecls,
                    comptimeBody: existing.comptimeBody,
                    definingScopeDepth: existing.definingScopeDepth
                )
                ctx.program.env.scopes[whereScopeIdx].functions[fnName] = updated
                for (aliasName, aliasTarget) in ctx.program.env.scopes[whereScopeIdx].functionAliases
                    where aliasTarget.canonicalName == existing.canonicalName {
                    ctx.program.env.scopes[whereScopeIdx].functionAliases[aliasName] = updated
                }
            }
        }
    }

    private static func rewriteInferredFuncDecls(
        _ stmts: [LilaStmt],
        resolved: [String: ResolvedWhereSignature]
    ) -> [LilaStmt] {
        stmts.map { stmt in
            guard case .funcDecl(let vis, let ann, let isCt, let name, let tp, let params, let ret, let isSingleExprBody, let body, let nestedWhere) = stmt else {
                return stmt
            }
            // Nested `where` clauses are inferred in their own hierarchical pass.
            let updatedNested = nestedWhere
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
                isSingleExprBody: isSingleExprBody,
                body: body,
                whereDecls: updatedNested
            )
        }
    }

    // MARK: - Slot Unification

    private static func unifySlot(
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
            // Unify a value U with a read-only view U inferred from a single-pointer call site.
            if case .pointer(.local(isMutable: false), let viewPointee) = a, viewPointee == b {
                return .concrete(a)
            }
            if case .pointer(.local(isMutable: false), let viewPointee) = b, viewPointee == a {
                return .concrete(b)
            }
            // Merge compatible function signatures by taking the union of effects.
            if case .function(let ap, let ar, let ae) = a,
               case .function(let bp, let br, let be) = b,
               ap == bp && ar == br {
                return .concrete(.function(params: ap, returnType: ar, effects: ae.union(be)))
            }
            if case .erasedClosure(let ap, let ar, let ae) = a,
               case .erasedClosure(let bp, let br, let be) = b,
               ap == bp && ar == br {
                return .concrete(.erasedClosure(params: ap, returnType: ar, effects: ae.union(be)))
            }
            throw LilaCompileError.conflictingInferredType(
                funcName: funcName,
                subject: subject,
                first: a.descriptionName,
                second: b.descriptionName
            )
        }
    }

    private static func isViewUnborrowableWherePointee(_ type: LilaType, ctx: CheckContext) -> Bool {
        if containsSyncPtr(type, ctx: ctx) != nil { return true }
        switch type {
        case .invocation, .function, .erasedClosure:
            return true
        default:
            return false
        }
    }

    private static func normalizeWhereArgSlot(
        _ state: WhereSlotState,
        paramIndex: Int,
        entry: InferredWhereFunc,
        ctx: CheckContext
    ) throws -> WhereSlotState {
        guard paramIndex < entry.paramTakes.count, !entry.paramTakes[paramIndex] else { return state }
        guard case .concrete(let type) = state else { return state }
        if case .pointer(let kind, let pointee) = type, kind.isSingle {
            if isViewUnborrowableWherePointee(pointee, ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "untyped where parameter '\(entry.paramNames[paramIndex])' cannot infer a view from '\(type.descriptionName)'; annotate the parameter explicitly (for example with 'take')"
                )
            }
            return .concrete(.pointer(.local(isMutable: false), pointee))
        }
        if containsSyncPtr(type, ctx: ctx) != nil, isNonCopyable(type, ctx: ctx) {
            throw LilaCompileError.pointerError(
                "untyped where parameter '\(entry.paramNames[paramIndex])' cannot pass non-copyable sync-bearing '\(type.descriptionName)' by value copy or auto-borrow; annotate the parameter explicitly (for example with 'take')"
            )
        }
        return state
    }

    private static func unifyFunctionParam(
        fnName: String,
        paramIndex: Int,
        with state: WhereSlotState,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: CheckContext
    ) throws {
        guard var entry = inferredFuncs[fnName], paramIndex < entry.paramSlots.count else { return }
        let normalized = try normalizeWhereArgSlot(state, paramIndex: paramIndex, entry: entry, ctx: ctx)
        let merged = try unifySlot(
            entry.paramSlots[paramIndex],
            with: normalized,
            funcName: entry.displayName,
            subject: "parameter '\(entry.paramNames[paramIndex])'"
        )
        if merged != entry.paramSlots[paramIndex] {
            entry.paramSlots[paramIndex] = merged
            inferredFuncs[fnName] = entry
            changed = true
        }
    }

    private static func unifyFunctionReturn(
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

    /// Shared-hook adapter for expression variants whose inference result stays
    /// `.unknown`. Walks children through `LilaExpr.walkChildren` so child calls
    /// and variables still constrain inferred `where` functions. Statement
    /// children (closure bodies) run in an isolated nested-callable scope so
    /// their returns and locals never escape into the enclosing function.
    private struct UnknownResultExprChildVisitor: LilaASTVisitor {
        let localVars: [String: WhereSlotState]
        let currentFnName: String?
        var nestedLocals: [String: WhereSlotState]
        var inferredFuncs: [String: InferredWhereFunc]
        var changed: Bool
        var ctx: CheckContext

        init(
            localVars: [String: WhereSlotState],
            currentFnName: String?,
            inferredFuncs: [String: InferredWhereFunc],
            changed: Bool,
            ctx: CheckContext
        ) {
            self.localVars = localVars
            self.currentFnName = currentFnName
            self.nestedLocals = localVars
            self.inferredFuncs = inferredFuncs
            self.changed = changed
            self.ctx = ctx
        }

        mutating func visitExpr(_ expr: LilaExpr) throws -> Bool {
            _ = try LilaTypeChecker.inferWalkExpr(
                expr,
                expected: .unknown,
                localVars: localVars,
                currentFnName: currentFnName,
                inferredFuncs: &inferredFuncs,
                changed: &changed,
                ctx: &ctx
            )
            return false
        }

        mutating func visitStmt(_ stmt: LilaStmt) throws -> Bool {
            try LilaTypeChecker.inferWalkStatements(
                [stmt],
                expectedReturn: .unknown,
                localVars: &nestedLocals,
                currentFnName: nil,
                inferredFuncs: &inferredFuncs,
                changed: &changed,
                ctx: &ctx
            )
            return false
        }
    }

    /// Walks the shared `LilaExpr.walkChildren` children of an expression whose
    /// inferred slot remains `.unknown`, propagating constraints to `inferredFuncs`.
    private static func inferWalkUnknownResultExprChildren(
        _ expr: LilaExpr,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
        var visitor = UnknownResultExprChildVisitor(
            localVars: localVars,
            currentFnName: currentFnName,
            inferredFuncs: inferredFuncs,
            changed: changed,
            ctx: ctx
        )
        defer {
            inferredFuncs = visitor.inferredFuncs
            changed = visitor.changed
            ctx = visitor.ctx
        }
        try expr.walkChildren(&visitor)
    }

    /// Walks a nested declaration or callable body in its own local scope,
    /// without attributing its returns or assignments to the enclosing function.
    private static func inferWalkIsolatedStatements(
        _ stmts: [LilaStmt],
        localVars: [String: WhereSlotState],
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
        var isolatedLocals = localVars
        try inferWalkStatements(
            stmts,
            expectedReturn: .unknown,
            localVars: &isolatedLocals,
            currentFnName: nil,
            inferredFuncs: &inferredFuncs,
            changed: &changed,
            ctx: &ctx
        )
    }

    private static func inferWalkNestedCallable(
        body: [LilaStmt],
        whereDecls: [LilaStmt],
        localVars: [String: WhereSlotState],
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
        try inferWalkIsolatedStatements(body, localVars: localVars, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        try inferWalkIsolatedStatements(whereDecls, localVars: localVars, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
    }

    private static func inferWalkMethodsAndOperators(
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        localVars: [String: WhereSlotState],
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
        for method in methods {
            try inferWalkNestedCallable(
                body: method.body,
                whereDecls: method.whereDecls,
                localVars: localVars,
                inferredFuncs: &inferredFuncs,
                changed: &changed,
                ctx: &ctx
            )
        }
        for opDecl in operators {
            try inferWalkNestedCallable(
                body: opDecl.body,
                whereDecls: opDecl.whereDecls,
                localVars: localVars,
                inferredFuncs: &inferredFuncs,
                changed: &changed,
                ctx: &ctx
            )
        }
    }

    private static func inferWalkObjectDeclChildren(
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        deinitDecl: LilaObjectDeinit?,
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        whereDecls: [LilaStmt],
        localVars: [String: WhereSlotState],
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
        for field in fields {
            if let defaultValue = field.defaultValue {
                _ = try inferWalkExpr(
                    defaultValue,
                    expected: .unknown,
                    localVars: localVars,
                    currentFnName: nil,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )
            }
        }
        if let initializer {
            try inferWalkNestedCallable(
                body: initializer.body,
                whereDecls: initializer.whereDecls,
                localVars: localVars,
                inferredFuncs: &inferredFuncs,
                changed: &changed,
                ctx: &ctx
            )
        }
        if let deinitDecl {
            try inferWalkNestedCallable(
                body: deinitDecl.body,
                whereDecls: deinitDecl.whereDecls,
                localVars: localVars,
                inferredFuncs: &inferredFuncs,
                changed: &changed,
                ctx: &ctx
            )
        }
        try inferWalkMethodsAndOperators(
            methods: methods,
            operators: operators,
            localVars: localVars,
            inferredFuncs: &inferredFuncs,
            changed: &changed,
            ctx: &ctx
        )
        try inferWalkIsolatedStatements(whereDecls, localVars: localVars, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
    }

    private static func inferWalkStatements(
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
                try inferWalkVarDecl(
                    name: name,
                    rawType: rawType,
                    val: val,
                    localVars: &localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )

            case .letDestructure(_, let pattern, let rawType, let val):
                let resolvedAnnotated = resolveDeclaredType(rawType, ctx: ctx)
                let expSlot: WhereSlotState = resolvedAnnotated.map { .concrete($0.pointeeType ?? $0) } ?? .unknown
                let valSlot = try inferWalkExpr(
                    val,
                    expected: expSlot,
                    localVars: localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )
                if let patternType = resolvedAnnotated?.pointeeType ?? valSlot.concreteType {
                    bindInferencePattern(pattern, expectedType: patternType, into: &localVars, ctx: &ctx)
                }

            case .assignment(let name, let val):
                try inferWalkAssignment(
                    name: name,
                    val: val,
                    localVars: &localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )

            case .memberAssignment(let target, let member, let val):
                try inferWalkMemberAssignment(
                    target: target,
                    member: member,
                    val: val,
                    localVars: localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )

            case .subscriptAssignment(let target, let index, let val):
                try inferWalkSubscriptAssignment(
                    target: target,
                    index: index,
                    val: val,
                    localVars: localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )

            case .ifElse(let cond, let thenBody, let elseBody, _):
                try inferWalkIfElse(
                    cond: cond,
                    thenBody: thenBody,
                    elseBody: elseBody,
                    expectedReturn: expectedReturn,
                    localVars: localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )

            case .whileLoop(let cond, let body):
                try inferWalkWhileLoop(
                    cond: cond,
                    body: body,
                    expectedReturn: expectedReturn,
                    localVars: localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )

            case .forLoop(let varName, let start, let end, let body), .forRangeLoop(let varName, let start, let end, _, let body):
                try inferWalkForLoop(
                    varName: varName,
                    start: start,
                    end: end,
                    body: body,
                    expectedReturn: expectedReturn,
                    localVars: localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )

            case .forEachLoop(let varName, let mode, let coll, let body):
                try inferWalkForEachLoop(
                    varName: varName,
                    mode: mode,
                    coll: coll,
                    body: body,
                    expectedReturn: expectedReturn,
                    localVars: localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )

            case .forEachPatternLoop(let pattern, let mode, let coll, let body):
                let cSlot = try inferWalkExpr(coll, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                var bodyLocals = localVars
                if case .concrete(let collType) = cSlot,
                   let elemType = forEachElementType(collectionType: collType, mode: mode, ctx: ctx) {
                    bindInferencePattern(pattern, expectedType: elemType, into: &bodyLocals, ctx: &ctx)
                }
                try inferWalkStatements(body, expectedReturn: expectedReturn, localVars: &bodyLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

            case .returnStmt(let expr):
                try inferWalkReturnStmt(
                    expr: expr,
                    expectedReturn: expectedReturn,
                    localVars: localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )

            case .matchStmt(let subject, let arms):
                try inferWalkMatchStmt(
                    subject: subject,
                    arms: arms,
                    expectedReturn: expectedReturn,
                    localVars: localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )

            case .expr(let e):
                _ = try inferWalkExpr(e, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

            case .comptimeBlock(let body), .block(let body):
                try inferWalkBlock(
                    body: body,
                    localVars: localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )

            case .comptimeIf, .comptimeMatch:
                break

            case .stmtWithWhere(let innerStmt, let whereDecls):
                let outerLocals = localVars
                try inferWalkStatements([innerStmt], expectedReturn: expectedReturn, localVars: &localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                try inferWalkIsolatedStatements(whereDecls, localVars: outerLocals, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

            case .documented(_, let inner):
                try inferWalkStatements([inner], expectedReturn: expectedReturn, localVars: &localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

            case .allowWarnings(let payload):
                try inferWalkStatements([payload.stmt], expectedReturn: expectedReturn, localVars: &localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

            case .moduleDecl(_, _, let body, _):
                try inferWalkIsolatedStatements(body, localVars: localVars, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

            case .funcDecl(_, _, _, _, _, _, _, _, let body, let whereDecls):
                try inferWalkNestedCallable(body: body, whereDecls: whereDecls, localVars: localVars, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

            case .closureDecl(_, _, _, _, _, _, let body, let whereDecls):
                try inferWalkNestedCallable(body: body, whereDecls: whereDecls, localVars: localVars, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

            case .structDecl(_, _, _, _, _, _, let deinitBody):
                if let deinitBody {
                    try inferWalkIsolatedStatements(deinitBody, localVars: localVars, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }

            case .unionDecl(_, _, _, _, _, _, _, let methods, let operators):
                try inferWalkMethodsAndOperators(methods: methods, operators: operators, localVars: localVars, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

            case .objectDecl(_, _, _, _, _, _, _, _, _, let fields, let initializer, let deinitDecl, let methods, let operators, let whereDecls):
                try inferWalkObjectDeclChildren(
                    fields: fields,
                    initializer: initializer,
                    deinitDecl: deinitDecl,
                    methods: methods,
                    operators: operators,
                    whereDecls: whereDecls,
                    localVars: localVars,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )

            case .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl,
                 .typespecDecl, .moduleHeader, .openDecl, .breakStmt,
                 .continueStmt, .strictnessDirective:
                break
            }
        }
    }

    private static func inferWalkIfElse(
        cond: LilaExpr,
        thenBody: [LilaStmt],
        elseBody: [LilaStmt]?,
        expectedReturn: WhereSlotState,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
        _ = try inferWalkExpr(cond, expected: .concrete(.bool), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        var thenLocals = localVars
        try inferWalkStatements(thenBody, expectedReturn: expectedReturn, localVars: &thenLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        if let elseBody {
            var elseLocals = localVars
            try inferWalkStatements(elseBody, expectedReturn: expectedReturn, localVars: &elseLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        }
    }

    private static func inferWalkWhileLoop(
        cond: LilaExpr,
        body: [LilaStmt],
        expectedReturn: WhereSlotState,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
        _ = try inferWalkExpr(cond, expected: .concrete(.bool), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        var bodyLocals = localVars
        try inferWalkStatements(body, expectedReturn: expectedReturn, localVars: &bodyLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
    }

    private static func inferWalkForLoop(
        varName: String,
        start: LilaExpr,
        end: LilaExpr,
        body: [LilaStmt],
        expectedReturn: WhereSlotState,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
        let sSlot = try inferWalkExpr(start, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        let eSlot = try inferWalkExpr(end, expected: sSlot, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        var bodyLocals = localVars
        bodyLocals[varName] = .concrete(sSlot.concreteType ?? eSlot.concreteType ?? .int64)
        try inferWalkStatements(body, expectedReturn: expectedReturn, localVars: &bodyLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
    }

    private static func inferWalkMatchStmt(
        subject: LilaExpr,
        arms: [LilaMatchArm],
        expectedReturn: WhereSlotState,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
        let subSlot = try inferWalkExpr(subject, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        for arm in arms {
            var armLocals = localVars
            if let subType = subSlot.concreteType {
                bindInferencePattern(arm.pattern, expectedType: subType, into: &armLocals, ctx: &ctx)
            }
            if let guardExpr = arm.guardExpr {
                _ = try inferWalkExpr(guardExpr, expected: .concrete(.bool), localVars: armLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            }
            try inferWalkStatements(arm.body, expectedReturn: expectedReturn, localVars: &armLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        }
    }

    private static func inferWalkBlock(
        body: [LilaStmt],
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
        var blockLocals = localVars
        try inferWalkStatements(body, expectedReturn: .unknown, localVars: &blockLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
    }

    private static func inferWalkVarDecl(
        name: String,
        rawType: LilaType?,
        val: LilaExpr,
        localVars: inout [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
        let resolvedAnnotated = resolveDeclaredType(rawType, ctx: ctx)
        let expSlot: WhereSlotState = resolvedAnnotated.map { .concrete($0.pointeeType ?? $0) } ?? .unknown
        let valSlot = try inferWalkExpr(
            val,
            expected: expSlot,
            localVars: localVars,
            currentFnName: currentFnName,
            inferredFuncs: &inferredFuncs,
            changed: &changed,
            ctx: &ctx
        )
        if let resolvedAnnotated {
            localVars[name] = .concrete(resolvedAnnotated)
        } else if valSlot.isKnownConcrete {
            localVars[name] = valSlot
        }
    }

    private static func inferWalkAssignment(
        name: String,
        val: LilaExpr,
        localVars: inout [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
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
            try unifyFunctionParam(fnName: curFn, paramIndex: pIdx, with: valSlot, inferredFuncs: &inferredFuncs, changed: &changed, ctx: ctx)
            if let updated = inferredFuncs[curFn]?.paramSlots[pIdx] {
                localVars[name] = updated
            }
        } else if valSlot.isKnownConcrete && !(localVars[name]?.isKnownConcrete ?? false) {
            localVars[name] = valSlot
        }
    }

    private static func inferWalkMemberAssignment(
        target: LilaExpr,
        member: String,
        val: LilaExpr,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
        let tSlot = try inferWalkExpr(target, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        var memberExp: WhereSlotState = .unknown
        if let tt = tSlot.concreteType {
            let deref = tt.pointeeType ?? tt
            if let fieldType = lookupFieldType(member: member, on: deref, includeCapabilities: false, ctx: &ctx) {
                memberExp = .concrete(fieldType.pointeeType ?? fieldType)
            }
        }
        _ = try inferWalkExpr(val, expected: memberExp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
    }

    private static func inferWalkSubscriptAssignment(
        target: LilaExpr,
        index: LilaExpr,
        val: LilaExpr,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
        let tSlot = try inferWalkExpr(target, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        _ = try inferWalkExpr(index, expected: .concrete(.int64), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        var elemExp: WhereSlotState = .unknown
        if case .concrete(.generic(name: LilaStdlibNames.array, args: let args)) = tSlot, let el = args.first {
            elemExp = .concrete(el)
        }
        _ = try inferWalkExpr(val, expected: elemExp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
    }

    private static func inferWalkForEachLoop(
        varName: String,
        mode: LilaForEachMode,
        coll: LilaExpr,
        body: [LilaStmt],
        expectedReturn: WhereSlotState,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
        let cSlot = try inferWalkExpr(coll, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        var bodyLocals = localVars
        if case .concrete(let collType) = cSlot,
           let elemType = forEachElementType(collectionType: collType, mode: mode, ctx: ctx) {
            bodyLocals[varName] = .concrete(elemType)
        }
        try inferWalkStatements(body, expectedReturn: expectedReturn, localVars: &bodyLocals, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
    }

    private static func forEachElementType(
        collectionType: LilaType,
        mode: LilaForEachMode,
        ctx: CheckContext
    ) -> LilaType? {
        if case .generic(name: LilaStdlibNames.array, args: let args) = collectionType,
           let el = args.first {
            switch mode {
            case .value:
                return el
            case .localBorrow:
                return .pointer(.local(isMutable: false), el)
            case .localMutBorrow:
                return .pointer(.local(isMutable: true), el)
            case .mutableValue:
                break
            }
        }
        switch mode {
        case .mutableValue, .value:
            return LilaTypeChecker.iteratorItemType(for: collectionType, ctx: ctx)
        case .localBorrow, .localMutBorrow:
            return nil
        }
    }

    private static func inferWalkReturnStmt(
        expr: LilaExpr?,
        expectedReturn: WhereSlotState,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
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
                // Write `sawValueReturn` before recursing so a recursive call in `expr` sees
                // the updated entry and subsequent updates to `inferredFuncs[curFn]` are preserved.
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
    }

    private static func bindInferencePattern(
        _ pattern: LilaPattern,
        expectedType: LilaType,
        into locals: inout [String: WhereSlotState],
        ctx: inout CheckContext
    ) {
        switch pattern {
        case .identifier(let n), .binding(let n), .mutableBinding(let n):
            locals[n] = .concrete(expectedType.pointeeType ?? expectedType)
        case .tuple(let subs):
            guard case .tuple(let elementTypes) = expectedType.pointeeType ?? expectedType else {
                return
            }
            for (idx, sub) in subs.enumerated() where idx < elementTypes.count {
                bindInferencePattern(sub, expectedType: elementTypes[idx], into: &locals, ctx: &ctx)
            }
        case .variant(let optTypeName, let variantName, let subs):
            let unionType: LilaType
            if let tn = optTypeName {
                unionType = (tn == expectedType.descriptionName) ? expectedType : .custom(tn)
            } else {
                unionType = expectedType
            }
            guard let info = try? lookupCheckedUnionInfo(for: unionType, ctx: &ctx),
                  let variant = info.def.variants.first(where: { $0.name == variantName }) else {
                return
            }
            for (idx, sub) in subs.enumerated() where idx < variant.fields.count {
                bindInferencePattern(sub, expectedType: variant.fields[idx].type, into: &locals, ctx: &ctx)
            }
        case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
            break
        }
    }

    private static func resolveInferenceType(_ type: LilaType, ctx: CheckContext) -> LilaType? {
        guard let resolved = try? ctx.program.env.resolveType(type, activeTypeParams: ctx.callable.activeTypeParams) else {
            return nil
        }
        return (try? resolveSelfTypeIfValid(resolved, ctx: ctx)) ?? resolved
    }

    private static func resolveDeclaredType(_ rawType: LilaType?, ctx: CheckContext) -> LilaType? {
        guard let rt = rawType, rt != .inferred else { return nil }
        return resolveInferenceType(rt, ctx: ctx)
    }

    private static func resolveKnownType(_ type: LilaType, ctx: CheckContext) -> LilaType {
        if type == .inferred { return type }
        return resolveInferenceType(type, ctx: ctx) ?? type
    }

    private static func resolveCandidateParamTypes(
        params: [LilaParam],
        ctx: CheckContext
    ) -> [LilaType] {
        params.map { resolveKnownType($0.type, ctx: ctx) }
    }

    private static func lookupFieldType(
        member: String,
        on targetType: LilaType,
        includeCapabilities: Bool,
        ctx: inout CheckContext
    ) -> LilaType? {
        if includeCapabilities && isAbstractType(targetType, ctx: ctx) {
            if let f = capabilities(for: targetType, ctx: ctx).fields[member] {
                return f.type
            }
        }
        if let st = try? lookupCheckedStruct(for: targetType, ctx: &ctx),
           let f = st.fields.first(where: { $0.name == member }) {
            return f.type
        }
        if let obj = try? lookupCheckedObject(for: targetType, ctx: &ctx),
           let f = obj.fields.first(where: { $0.name == member }) {
            return f.type
        }
        return nil
    }

    private static func expectedFieldSlot<Field>(
        for arg: LilaCallArg,
        at index: Int,
        in fields: [Field],
        name: KeyPath<Field, String>,
        type: KeyPath<Field, LilaType>
    ) -> WhereSlotState {
        let fieldType: LilaType?
        if let label = arg.label {
            fieldType = fields.first(where: { $0[keyPath: name] == label })?[keyPath: type]
        } else if index < fields.count {
            fieldType = fields[index][keyPath: type]
        } else {
            fieldType = nil
        }
        return fieldType.map { .concrete($0.pointeeType ?? $0) } ?? .unknown
    }

    private static func mapCallArgIndices(
        _ args: [LilaCallArg],
        paramNames: [String]
    ) -> [Int?] {
        var nextPos = 0
        var lastIdx = -1
        return args.map { arg in
            if let label = arg.label {
                guard let idx = paramNames.firstIndex(of: label) else { return nil }
                lastIdx = idx
                return idx
            }
            if lastIdx >= 0 && nextPos == 0 {
                return nil
            }
            guard nextPos < paramNames.count else { return nil }
            let idx = nextPos
            lastIdx = idx
            nextPos += 1
            return idx
        }
    }

    private static func inferWalkPositionalArgs(
        _ args: [LilaCallArg],
        paramTypes: [LilaType],
        paramNames: [String]? = nil,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
        let mappedIndices = paramNames.map { mapCallArgIndices(args, paramNames: $0) }
        for (i, arg) in args.enumerated() {
            let paramIdx = mappedIndices?[i] ?? i
            let pExp: WhereSlotState = (paramIdx < paramTypes.count)
                ? .concrete(paramTypes[paramIdx].pointeeType ?? paramTypes[paramIdx])
                : .unknown
            _ = try inferWalkExpr(arg.expr, expected: pExp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        }
    }

    private static func inferWalkUnknownArgs(
        _ args: [LilaCallArg],
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
        for arg in args {
            _ = try inferWalkExpr(arg.expr, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        }
    }

    private static func inferWalkStructFieldArgs(
        _ args: [LilaCallArg],
        fields: [LilaStructField],
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws {
        for (i, arg) in args.enumerated() {
            let exp = expectedFieldSlot(for: arg, at: i, in: fields, name: \.name, type: \.type)
            _ = try inferWalkExpr(arg.expr, expected: exp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        }
    }

    private static func inferWalkSubstitutedCall(
        params: [LilaParam],
        returnType: LilaType,
        args: [LilaCallArg],
        typeMap: [String: LilaType],
        resolveReturn: Bool,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState? {
        for (i, arg) in args.enumerated() {
            let pType = i < params.count ? ((try? substituteType(params[i].type, map: typeMap, selfType: nil, ctx: ctx)) ?? .inferred) : .inferred
            let exp: WhereSlotState = pType == .inferred ? .unknown : .concrete(pType.pointeeType ?? pType)
            _ = try inferWalkExpr(arg.expr, expected: exp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        }
        if let subRet = try? substituteType(returnType, map: typeMap, selfType: nil, ctx: ctx) {
            return .concrete(resolveReturn ? resolveKnownType(subRet, ctx: ctx) : subRet)
        }
        return nil
    }

    private static func inferWalkExpr(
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
        case .interpolatedString(let parts):
            for part in parts {
                if case .expression(let inner, _) = part {
                    _ = try inferWalkExpr(inner, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }
            }
            return .concrete(.string)
        case .boolean: return .concrete(.bool)

        case .numericConvert(let target, let inner):
            _ = try inferWalkExpr(inner, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            return .concrete(resolveKnownType(target, ctx: ctx))

        case .take(let inner), .mutBorrow(let inner), .comptimeExpr(let inner):
            return try inferWalkExpr(inner, expected: expected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .invocation(let inner):
            return try inferWalkInvocation(inner: inner, expected: expected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .tryExpr(let inner, _):
            return try inferWalkTryExpr(inner: inner, expected: expected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .variable(let name):
            return try inferWalkVariable(name: name, expected: expected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .functionRef(let canon):
            if let fn = ctx.program.env.lookupFunctionByCanonical(canon), fn.typeParams.isEmpty {
                return .concrete(.function(
                    params: fn.params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                    returnType: fn.returnType,
                    effects: effectiveEffects(for: fn)
                ))
            }
            return .unknown
        case .methodReference(let key):
            if let fn = ctx.program.env.methodReferenceSignatures[key] {
                return .concrete(.function(
                    params: fn.params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                    returnType: fn.returnType,
                    effects: effectiveEffects(for: fn)
                ))
            }
            return .unknown

        case .callValue(let callee, let args):
            return try inferWalkCallValue(callee: callee, args: args, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .call(let calleeName, let args):
            return try inferWalkNamedCall(calleeName: calleeName, args: args, expected: expected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .genericCall(let name, let typeArgs, let args):
            return try inferWalkGenericCall(name: name, typeArgs: typeArgs, args: args, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .memberAccess(let target, let member):
            return try inferWalkMemberAccess(target: target, member: member, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .methodCall(let target, let method, let args):
            return try inferWalkMethodCall(target: target, method: method, args: args, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .qualifiedVariant(let typeName, let typeArgs, let variantName, let args):
            return try inferWalkQualifiedVariant(typeName: typeName, typeArgs: typeArgs, variantName: variantName, args: args, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .variantCandidates(let unionNames, let variantName, let args):
            return try inferWalkVariantCandidates(unionNames: unionNames, variantName: variantName, args: args, expected: expected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .unary(let op, let inner):
            return try inferWalkUnary(op: op, inner: inner, expected: expected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .binary(let op, let lhs, let rhs):
            return try inferWalkBinary(op: op, lhs: lhs, rhs: rhs, expected: expected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .arrayLiteral(let elems), .unopenedArrayLiteral(let elems):
            return try inferWalkArrayLiteral(elems: elems, expected: expected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .tupleLiteral(let elems):
            return try inferWalkTupleLiteral(elems: elems, expected: expected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .subscriptAccess(let target, let index):
            return try inferWalkSubscriptAccess(target: target, index: index, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .rangeExpr(let start, let end, let isInclusive):
            return try inferWalkRangeExpr(start: start, end: end, isInclusive: isInclusive, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .rangeSlice(let target, let start, let end, _):
            return try inferWalkRangeSlice(target: target, start: start, end: end, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)

        case .selfRef:
            return .unknown

        case .genericMethodCall, .qualifiedGenericCall, .constructUnion, .intrinsicCall, .constructBuffer, .constructObjectDirect,
             .compileError, .reflectCall, .allocPointer, .convertPointer,
             .createInvocation, .closureExpr, .loweredClosure, .optionalTake:
            try inferWalkUnknownResultExprChildren(
                expr,
                localVars: localVars,
                currentFnName: currentFnName,
                inferredFuncs: &inferredFuncs,
                changed: &changed,
                ctx: &ctx
            )
            return .unknown
        }
    }

    private static func inferWalkUnary(
        op: LilaUnaryOp,
        inner: LilaExpr,
        expected: WhereSlotState,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
        switch op {
        case .not:
            _ = try inferWalkExpr(inner, expected: .concrete(.bool), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            return .concrete(.bool)
        case .negate, .bitNot:
            return try inferWalkExpr(inner, expected: expected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        }
    }

    private static func inferWalkSubscriptAccess(
        target: LilaExpr,
        index: LilaExpr,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
        let tSlot = try inferWalkExpr(target, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        _ = try inferWalkExpr(index, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        if case .concrete(.generic(name: LilaStdlibNames.array, args: let args)) = tSlot, let el = args.first {
            return .concrete(el)
        }
        return .unknown
    }

    private static func inferWalkRangeExpr(
        start: LilaExpr,
        end: LilaExpr,
        isInclusive: Bool,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
        let sSlot = try inferWalkExpr(start, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        let eSlot = try inferWalkExpr(end, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        let el = sSlot.concreteType ?? eSlot.concreteType ?? .int64
        return .concrete(.generic(name: isInclusive ? LilaStdlibNames.closedRange : LilaStdlibNames.range, args: [el]))
    }

    private static func inferWalkRangeSlice(
        target: LilaExpr,
        start: LilaExpr?,
        end: LilaExpr?,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
        _ = try inferWalkExpr(target, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        if let start {
            _ = try inferWalkExpr(start, expected: .concrete(.int64), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        }
        if let end {
            _ = try inferWalkExpr(end, expected: .concrete(.int64), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        }
        return .unknown
    }

    private static func inferWalkInvocation(
        inner: LilaExpr,
        expected: WhereSlotState,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
        if case .concrete(.pointer(_, .invocation(let retT, _))) = expected {
            _ = try inferWalkExpr(inner, expected: .concrete(retT), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            return expected
        }
        let innerSlot = try inferWalkExpr(inner, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        if case .concrete(let r) = innerSlot {
            return .concrete(.pointer(.local(isMutable: false), .invocation(returnType: r, effects: .pure)))
        }
        return .unknown
    }

    private static func inferWalkTryExpr(
        inner: LilaExpr,
        expected: WhereSlotState,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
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
    }

    private static func inferWalkVariable(
        name: String,
        expected: WhereSlotState,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
        if let curFn = currentFnName,
           let curEntry = inferredFuncs[curFn],
           let pIdx = curEntry.paramNames.firstIndex(of: name) {
            if expected != .unknown {
                try unifyFunctionParam(fnName: curFn, paramIndex: pIdx, with: expected, inferredFuncs: &inferredFuncs, changed: &changed, ctx: ctx)
            }
            return inferredFuncs[curFn]?.paramSlots[pIdx] ?? .unknown
        }
        if let lSlot = localVars[name] {
            return lSlot
        }
        if var targetEntry = inferredFuncs[name] {
            if case .concrete(let expectedType) = expected,
               let expSig = expectedType.functionSignature,
               expSig.params.count == targetEntry.paramSlots.count {
                for i in expSig.params.indices {
                    try unifyFunctionParam(fnName: name, paramIndex: i, with: .concrete(expSig.params[i].type), inferredFuncs: &inferredFuncs, changed: &changed, ctx: ctx)
                }
                try unifyFunctionReturn(fnName: name, with: .concrete(expSig.returnType), inferredFuncs: &inferredFuncs, changed: &changed)
                guard let updatedEntry = inferredFuncs[name] else { return .unknown }
                targetEntry = updatedEntry
            }
            var pTypes: [LilaType] = []
            pTypes.reserveCapacity(targetEntry.paramSlots.count)
            for slot in targetEntry.paramSlots {
                guard let concrete = slot.concreteType else { return .unknown }
                pTypes.append(concrete)
            }
            guard let rType = targetEntry.returnSlot.concreteType else { return .unknown }
            let eff = targetEntry.isComptime
                ? targetEntry.annotations.effectiveEffects(default: .contained)
                : targetEntry.annotations.effectiveEffects(default: .unannotatedDefault)
            return .concrete(.function(paramTypes: pTypes, returnType: rType, effects: eff))
        }
        if let fn = ctx.program.env.lookupFunctionOrAlias(name), fn.typeParams.isEmpty {
            let pTypes = resolveCandidateParamTypes(params: fn.params, ctx: ctx)
            let rType = resolveKnownType(fn.returnType, ctx: ctx)
            let fParams = zip(pTypes, fn.params).map { LilaFunctionParam(type: $0.0, isTake: $0.1.isTake) }
            return .concrete(.function(params: fParams, returnType: rType, effects: effectiveEffects(for: fn)))
        }
        if let gfa = ctx.program.env.lookupGenericFunctionAlias(name), gfa.aliasTypeParams.isEmpty {
            let map = Dictionary(uniqueKeysWithValues: zip(gfa.targetFunction.typeParams.map(\.name), gfa.targetTypeArgs))
            let subParams = gfa.targetFunction.params.compactMap { p -> LilaParam? in
                guard let st = try? substituteType(p.type, map: map, selfType: nil, ctx: ctx) else { return nil }
                return LilaParam(
                    name: p.name,
                    type: st,
                    isTake: p.isTake,
                    isComptime: p.isComptime,
                    isMutable: p.isMutable,
                    defaultValue: p.defaultValue
                )
            }
            if subParams.count == gfa.targetFunction.params.count,
               let subRet = try? substituteType(gfa.targetFunction.returnType, map: map, selfType: nil, ctx: ctx) {
                let pTypes = resolveCandidateParamTypes(params: subParams, ctx: ctx)
                let fParams = zip(pTypes, subParams).map { LilaFunctionParam(type: $0.0, isTake: $0.1.isTake) }
                return .concrete(.function(params: fParams, returnType: resolveKnownType(subRet, ctx: ctx), effects: effectiveEffects(for: gfa.targetFunction)))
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
    }

    private static func inferWalkCallValue(
        callee: LilaExpr,
        args: [LilaCallArg],
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
        let calleeSlot = try inferWalkExpr(callee, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        if case .concrete(let calleeType) = calleeSlot,
           let sig = calleeType.functionSignature {
            try inferWalkPositionalArgs(args, paramTypes: sig.params.map(\.type), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            return .concrete(sig.returnType)
        }
        try inferWalkUnknownArgs(args, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        return .unknown
    }

    private static func inferWalkNamedCall(
        calleeName: String,
        args: [LilaCallArg],
        expected: WhereSlotState,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
        if let calleeEntry = inferredFuncs[calleeName],
           args.count == calleeEntry.paramSlots.count || (args.count < calleeEntry.paramSlots.count && calleeEntry.paramDefaults.contains(where: { $0 != nil })) {
            return try inferWalkWhereFunctionCall(
                calleeName: calleeName,
                args: args,
                expected: expected,
                localVars: localVars,
                currentFnName: currentFnName,
                inferredFuncs: &inferredFuncs,
                changed: &changed,
                ctx: &ctx
            )
        }
        if let fn = ctx.program.env.lookupFunctionOrAlias(calleeName) {
            if fn.typeParams.isEmpty {
                try inferWalkPositionalArgs(
                    args,
                    paramTypes: fn.params.map(\.type),
                    paramNames: fn.params.map(\.name),
                    localVars: localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )
                return .concrete(resolveKnownType(fn.returnType, ctx: ctx))
            }
            let typeParamNames = Set(fn.typeParams.map(\.name))
            let mappedIndices = mapCallArgIndices(args, paramNames: fn.params.map(\.name))
            for (i, arg) in args.enumerated() {
                let argExp: WhereSlotState
                if let paramIdx = mappedIndices[i], paramIdx < fn.params.count, !containsAnyTypeParam(fn.params[paramIdx].type, typeParamNames) {
                    argExp = .concrete(fn.params[paramIdx].type.pointeeType ?? fn.params[paramIdx].type)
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
            if let retSlot = try inferWalkSubstitutedCall(
                params: gfa.targetFunction.params,
                returnType: gfa.targetFunction.returnType,
                args: args,
                typeMap: map,
                resolveReturn: true,
                localVars: localVars,
                currentFnName: currentFnName,
                inferredFuncs: &inferredFuncs,
                changed: &changed,
                ctx: &ctx
            ) {
                return retSlot
            }
        }
        if let stDef = ctx.program.env.lookupStruct(calleeName), stDef.typeParams.isEmpty {
            try inferWalkStructFieldArgs(args, fields: stDef.fields, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            return .concrete(.custom(stDef.name))
        }
        if let objDef = ctx.program.env.lookupObject(calleeName), objDef.typeParams.isEmpty {
            if let initDef = objDef.initializer {
                try inferWalkPositionalArgs(
                    args,
                    paramTypes: initDef.params.map(\.type),
                    paramNames: initDef.params.map(\.name),
                    localVars: localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )
            } else {
                for (i, arg) in args.enumerated() {
                    let exp = expectedFieldSlot(for: arg, at: i, in: objDef.fields, name: \.name, type: \.type)
                    _ = try inferWalkExpr(arg.expr, expected: exp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                }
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
            try inferWalkUnknownArgs(args, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            return .concrete(builtinT)
        }
        if let (uDef, variant) = try? resolveUnqualifiedVariant(name: calleeName, expectedType: expected.concreteType, tryErrorHint: ctx.tryExpectedErrorType, ctx: &ctx),
           uDef.typeParams.isEmpty {
            try inferWalkStructFieldArgs(args, fields: variant.fields, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            return .concrete(.custom(uDef.name))
        }
        try inferWalkUnknownArgs(args, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        return .unknown
    }

    private static func inferWalkWhereFunctionCall(
        calleeName: String,
        args: [LilaCallArg],
        expected: WhereSlotState,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
        let paramNames = inferredFuncs[calleeName]?.paramNames ?? []
        let mappedIndices = mapCallArgIndices(args, paramNames: paramNames)
        for i in args.indices {
            guard let paramIdx = mappedIndices[i] else {
                _ = try inferWalkExpr(args[i].expr, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                continue
            }
            let currentParamSlot = inferredFuncs[calleeName]?.paramSlots[paramIdx] ?? .unknown
            let argExp: WhereSlotState
            let wasConcrete: Bool
            if case .concrete(let pt) = currentParamSlot {
                argExp = .concrete(pt.pointeeType ?? pt)
                wasConcrete = true
            } else {
                argExp = currentParamSlot
                wasConcrete = false
            }
            let argSlot = try inferWalkExpr(args[i].expr, expected: argExp, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            if argSlot != .unknown {
                try unifyFunctionParam(fnName: calleeName, paramIndex: paramIdx, with: argSlot, inferredFuncs: &inferredFuncs, changed: &changed, ctx: ctx)
            }
            if !wasConcrete, let updatedType = inferredFuncs[calleeName]?.paramSlots[paramIdx].concreteType {
                let rewalkExpected: WhereSlotState = .concrete(updatedType.pointeeType ?? updatedType)
                _ = try inferWalkExpr(args[i].expr, expected: rewalkExpected, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            }
        }
        if expected != .unknown {
            try unifyFunctionReturn(fnName: calleeName, with: expected, inferredFuncs: &inferredFuncs, changed: &changed)
        }
        return inferredFuncs[calleeName]?.returnSlot ?? .unknown
    }

    private static func inferWalkGenericCall(
        name: String,
        typeArgs: [LilaType],
        args: [LilaCallArg],
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
        if let gfa = ctx.program.env.lookupGenericFunctionAlias(name), gfa.aliasTypeParams.count == typeArgs.count {
            let aliasMap = Dictionary(uniqueKeysWithValues: zip(gfa.aliasTypeParams.map(\.name), typeArgs))
            let mappedArgs = gfa.targetTypeArgs.compactMap { try? substituteType($0, map: aliasMap, selfType: nil, ctx: ctx) }
            if mappedArgs.count == gfa.targetFunction.typeParams.count {
                let map = Dictionary(uniqueKeysWithValues: zip(gfa.targetFunction.typeParams.map(\.name), mappedArgs))
                if let retSlot = try inferWalkSubstitutedCall(
                    params: gfa.targetFunction.params,
                    returnType: gfa.targetFunction.returnType,
                    args: args,
                    typeMap: map,
                    resolveReturn: true,
                    localVars: localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                ) {
                    return retSlot
                }
            }
        }
        if let fn = ctx.program.env.lookupFunctionOrAlias(name), fn.typeParams.count == typeArgs.count {
            let map = Dictionary(uniqueKeysWithValues: zip(fn.typeParams.map(\.name), typeArgs))
            if let retSlot = try inferWalkSubstitutedCall(
                params: fn.params,
                returnType: fn.returnType,
                args: args,
                typeMap: map,
                resolveReturn: true,
                localVars: localVars,
                currentFnName: currentFnName,
                inferredFuncs: &inferredFuncs,
                changed: &changed,
                ctx: &ctx
            ) {
                return retSlot
            }
        }
        try inferWalkUnknownArgs(args, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        return .unknown
    }

    private static func inferWalkMemberAccess(
        target: LilaExpr,
        member: String,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
        if case .variable(let uName) = target,
           let uDef = ctx.program.env.lookupUnion(uName),
           let variant = uDef.variants.first(where: { $0.name == member }),
           variant.fields.isEmpty, uDef.typeParams.isEmpty {
            return .concrete(.custom(uDef.name))
        }
        let tSlot = try inferWalkExpr(target, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        if let tt = tSlot.concreteType {
            let deref = tt.pointeeType ?? tt
            if let fieldType = lookupFieldType(member: member, on: deref, includeCapabilities: true, ctx: &ctx) {
                return .concrete(fieldType)
            }
        }
        return .unknown
    }

    private static func inferWalkMethodCall(
        target: LilaExpr,
        method: String,
        args: [LilaCallArg],
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
        if case .variable("Debug") = target,
           method == "println",
           localVars["Debug"] == nil,
           ctx.program.env.lookupVariable("Debug") == nil,
           ctx.program.env.lookupFunctionOrAlias("Debug") == nil,
           ctx.program.env.lookupUnion("Debug") == nil {
            try inferWalkUnknownArgs(args, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            return .concrete(.void)
        }
        if case .variable(let uName) = target,
           let uDef = ctx.program.env.lookupUnion(uName),
           let variant = uDef.variants.first(where: { $0.name == method }),
           uDef.typeParams.isEmpty {
            try inferWalkStructFieldArgs(args, fields: variant.fields, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            return .concrete(.custom(uDef.name))
        }
        let tSlot = try inferWalkExpr(target, expected: .unknown, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        if let tt = tSlot.concreteType {
            let deref = tt.pointeeType ?? tt
            if deref == .string {
                try inferWalkUnknownArgs(args, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
                switch method {
                case "count", "length": return .concrete(.int64)
                case "isEmpty", "contains", "startsWith", "endsWith": return .concrete(.bool)
                default: return .unknown
                }
            }
            if isAbstractType(deref, ctx: ctx) {
                let caps = capabilities(for: deref, ctx: ctx)
                if let m = caps.methods[method]?.first(where: { $0.params.count == args.count }) ?? caps.methods[method]?.first {
                    try inferWalkPositionalArgs(
                        args,
                        paramTypes: m.params.map(\.type),
                        paramNames: m.params.map(\.name),
                        localVars: localVars,
                        currentFnName: currentFnName,
                        inferredFuncs: &inferredFuncs,
                        changed: &changed,
                        ctx: &ctx
                    )
                    return .concrete(m.returnType)
                }
            }
            if let obj = try? lookupCheckedObject(for: deref, ctx: &ctx),
               let m = obj.methods[method] {
                try inferWalkPositionalArgs(
                    args,
                    paramTypes: m.params.map(\.type),
                    paramNames: m.params.map(\.name),
                    localVars: localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )
                return .concrete(m.returnType)
            }
            if let uInfo = try? lookupCheckedUnionInfo(for: deref, ctx: &ctx),
               let m = uInfo.def.methods[method] {
                try inferWalkPositionalArgs(
                    args,
                    paramTypes: m.params.map(\.type),
                    paramNames: m.params.map(\.name),
                    localVars: localVars,
                    currentFnName: currentFnName,
                    inferredFuncs: &inferredFuncs,
                    changed: &changed,
                    ctx: &ctx
                )
                return .concrete(m.returnType)
            }
        }
        try inferWalkUnknownArgs(args, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        return .unknown
    }

    private static func inferWalkQualifiedVariant(
        typeName: String,
        typeArgs: [LilaType],
        variantName: String,
        args: [LilaCallArg]?,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
        let uType: LilaType = typeArgs.isEmpty ? .custom(typeName) : .generic(name: typeName, args: typeArgs)
        if let info = try? lookupCheckedUnionInfo(for: uType, ctx: &ctx),
           let variant = info.def.variants.first(where: { $0.name == variantName }) {
            if let args {
                try inferWalkStructFieldArgs(args, fields: variant.fields, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            }
            return .concrete(uType)
        }
        if let args {
            try inferWalkUnknownArgs(args, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        }
        return .concrete(uType)
    }

    private static func inferWalkVariantCandidates(
        unionNames: [String],
        variantName: String,
        args: [LilaCallArg]?,
        expected: WhereSlotState,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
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
                try inferWalkStructFieldArgs(args, fields: variant.fields, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            }
            return .concrete(.custom(uDef.name))
        }
        if let args {
            try inferWalkUnknownArgs(args, localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
        }
        return .unknown
    }

    private static func inferWalkBinary(
        op: LilaBinaryOp,
        lhs: LilaExpr,
        rhs: LilaExpr,
        expected: WhereSlotState,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
        switch op {
        case .logicalAnd, .logicalOr, .logicalXor:
            _ = try inferWalkExpr(lhs, expected: .concrete(.bool), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            _ = try inferWalkExpr(rhs, expected: .concrete(.bool), localVars: localVars, currentFnName: currentFnName, inferredFuncs: &inferredFuncs, changed: &changed, ctx: &ctx)
            return .concrete(.bool)

        case .add, .subtract, .multiply, .divide, .intDivide, .intModulo,
             .bitAnd, .bitOr, .bitXor, .shl, .shr, .concat,
             .equal, .notEqual, .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
            let isComparison = op.isComparison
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
    }

    private static func inferWalkTupleLiteral(
        elems: [LilaExpr],
        expected: WhereSlotState,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
        var expectedElements: [LilaType]? = nil
        if case .concrete(.tuple(let types)) = expected, types.count == elems.count {
            expectedElements = types
        }
        var elementSlots: [WhereSlotState] = []
        elementSlots.reserveCapacity(elems.count)
        for (idx, elem) in elems.enumerated() {
            let exp: WhereSlotState = expectedElements.map { .concrete($0[idx]) } ?? .unknown
            var slot = try inferWalkExpr(
                elem,
                expected: exp,
                localVars: localVars,
                currentFnName: currentFnName,
                inferredFuncs: &inferredFuncs,
                changed: &changed,
                ctx: &ctx
            )
            if !slot.isKnownConcrete {
                _ = promoteLiteralSlot(&slot)
            }
            elementSlots.append(slot)
        }
        guard elementSlots.allSatisfy(\.isKnownConcrete) else {
            return .unknown
        }
        return .concrete(.tuple(elementSlots.compactMap(\.concreteType)))
    }

    private static func inferWalkArrayLiteral(
        elems: [LilaExpr],
        expected: WhereSlotState,
        localVars: [String: WhereSlotState],
        currentFnName: String?,
        inferredFuncs: inout [String: InferredWhereFunc],
        changed: inout Bool,
        ctx: inout CheckContext
    ) throws -> WhereSlotState {
        var foundElem: WhereSlotState = .unknown
        if case .concrete(.generic(name: LilaStdlibNames.array, args: let args)) = expected, let el = args.first {
            foundElem = .concrete(el)
        }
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
    }

    private static func builtInConversionTarget(_ name: String) -> LilaType? {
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

    private static func findCustomBinaryOperator(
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

private extension LilaBinaryOp {
    var isComparison: Bool {
        switch self {
        case .equal, .notEqual, .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
            return true
        case .add, .subtract, .multiply, .divide, .intDivide, .intModulo,
             .concat, .logicalAnd, .logicalOr, .logicalXor,
             .bitAnd, .bitOr, .bitXor, .shl, .shr:
            return false
        }
    }
}

private extension LilaOperatorSymbol {
    init?(binaryOpOrNil op: LilaBinaryOp) {
        switch op {
        case .logicalAnd, .logicalOr, .logicalXor:
            return nil
        case .add, .subtract, .multiply, .divide, .intDivide, .intModulo,
             .concat, .equal, .notEqual, .lessThan, .lessThanOrEqual,
             .greaterThan, .greaterThanOrEqual, .bitAnd, .bitOr, .bitXor,
             .shl, .shr:
            self = LilaOperatorSymbol(binaryOp: op)
        }
    }
}
