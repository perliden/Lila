// StatementChecking.swift
//
// Statement checking and lowering, invocation uniqueness flow helpers,
// `for-each` loops, variable bindings, and L-value mutability checks for LilaTypeChecker.

import Foundation

extension LilaTypeChecker {
    // MARK: Invocation Static-Uniqueness Flow Helpers

    typealias InvocationVarSnapshot = [VarKey: (origin: InvocationOrigin?, containsLocal: Bool)]

    typealias LocalProvenanceSnapshot = [VarKey: TwoComponentProvenance]

    static func snapshotLocalProvenances(in env: LilaTypeEnv) -> LocalProvenanceSnapshot {
        var snap: LocalProvenanceSnapshot = [:]
        for (depth, scope) in env.scopes.enumerated() {
            for (name, binding) in scope.variables where !binding.localProvenance.isEmpty {
                snap[VarKey(scopeDepth: depth, name: name)] = binding.localProvenance
            }
        }
        return snap
    }

    static func restoreLocalProvenances(_ snap: LocalProvenanceSnapshot, into env: inout LilaTypeEnv) {
        for (depth, scope) in env.scopes.enumerated() {
            for (name, existing) in scope.variables {
                let key = VarKey(scopeDepth: depth, name: name)
                let savedProv = snap[key] ?? .empty
                if existing.localProvenance != savedProv {
                    env.scopes[depth].variables[name] = existing.withLocalProvenance(savedProv)
                }
            }
        }
    }

    static func unionLocalProvenances(
        _ snapshots: [LocalProvenanceSnapshot],
        into env: inout LilaTypeEnv
    ) {
        guard !snapshots.isEmpty else { return }
        for (depth, scope) in env.scopes.enumerated() {
            for (name, existing) in scope.variables {
                let key = VarKey(scopeDepth: depth, name: name)
                let provs = snapshots.compactMap { $0[key] }
                guard !provs.isEmpty else { continue }
                let merged = TwoComponentProvenance.union(provs)
                if existing.localProvenance != merged {
                    env.scopes[depth].variables[name] = existing.withLocalProvenance(merged)
                }
            }
        }
    }

    private static func deduplicatedBorrowLocks(
        _ lists: [[ActiveBorrowLock]],
        belowScopeCount limit: Int
    ) -> [ActiveBorrowLock] {
        var seen = Set<ActiveBorrowLock>()
        var result: [ActiveBorrowLock] = []
        for list in lists {
            for lock in list where lock.ownerScopeDepth < limit {
                if seen.insert(lock).inserted {
                    result.append(lock)
                }
            }
        }
        return result
    }

    static func snapshotInvocationVarStates(in env: LilaTypeEnv) -> InvocationVarSnapshot {
        var snap: InvocationVarSnapshot = [:]
        for (depth, scope) in env.scopes.enumerated() {
            for (name, binding) in scope.variables where binding.invocationOrigin != nil || binding.containsLocalAccess {
                snap[VarKey(scopeDepth: depth, name: name)] = (binding.invocationOrigin, binding.containsLocalAccess)
            }
        }
        return snap
    }

    static func restoreInvocationVarStates(_ snap: InvocationVarSnapshot, into env: inout LilaTypeEnv) {
        for (key, state) in snap where key.scopeDepth < env.scopes.count {
            if let existing = env.scopes[key.scopeDepth].variables[key.name] {
                env.scopes[key.scopeDepth].variables[key.name] = existing.withInvocationState(
                    origin: state.origin,
                    containsLocal: state.containsLocal
                )
            }
        }
    }

    static func mergeInvocationVarStates(
        _ branchSnapshots: [InvocationVarSnapshot],
        into env: inout LilaTypeEnv
    ) {
        guard let first = branchSnapshots.first else { return }
        for (depth, scope) in env.scopes.enumerated() {
            for (name, existing) in scope.variables {
                let key = VarKey(scopeDepth: depth, name: name)
                let states = branchSnapshots.compactMap { $0[key] }
                guard !states.isEmpty else { continue }
                let mergedLocal = states.contains { $0.containsLocal }
                let firstOrigin = first[key]?.origin
                let allSame = states.count == branchSnapshots.count && states.allSatisfy { $0.origin == firstOrigin }
                let mergedOrigin: InvocationOrigin? = allSame
                    ? firstOrigin
                    : .unknown(reason: "variable '\(name)' may hold different invocations across branches")
                env.scopes[depth].variables[name] = existing.withInvocationState(
                    origin: mergedOrigin,
                    containsLocal: mergedLocal
                )
            }
        }
    }

    static func degradeLoopInvocationStates(before: InvocationVarSnapshot, into env: inout LilaTypeEnv) {
        for (key, prevState) in before where key.scopeDepth < env.scopes.count {
            if let existing = env.scopes[key.scopeDepth].variables[key.name] {
                let originChanged = existing.invocationOrigin != prevState.origin
                let mergedOrigin = originChanged
                    ? .unknown(reason: "variable '\(key.name)' was reassigned in loop")
                    : prevState.origin
                env.scopes[key.scopeDepth].variables[key.name] = existing.withInvocationState(
                    origin: mergedOrigin,
                    containsLocal: prevState.containsLocal || existing.containsLocalAccess
                )
            }
        }
    }
}

extension LilaTypeChecker.FlowState {
    struct BranchSnapshot {
        let movedVariables: Set<LilaTypeChecker.VarKey>
        let definitelyMovedVariables: Set<LilaTypeChecker.VarKey>
        let definitelyEmptiedCollections: Set<LilaTypeChecker.VarKey>
        let unexaminedResults: Set<LilaStrictnessTracker.ResultValueID>
        let initState: LilaTypeChecker.InitDefiniteState?
        let invocationVars: LilaTypeChecker.InvocationVarSnapshot
        let activeBorrowLocks: [LilaTypeChecker.ActiveBorrowLock]
        let localProvenances: LilaTypeChecker.LocalProvenanceSnapshot

        func filtered(belowScopeCount limit: Int) -> BranchSnapshot {
            BranchSnapshot(
                movedVariables: movedVariables.filter { $0.scopeDepth < limit },
                definitelyMovedVariables: definitelyMovedVariables.filter { $0.scopeDepth < limit },
                definitelyEmptiedCollections: definitelyEmptiedCollections.filter { $0.scopeDepth < limit },
                unexaminedResults: unexaminedResults.filter { $0.key.scopeDepth < limit },
                initState: initState,
                invocationVars: invocationVars,
                activeBorrowLocks: activeBorrowLocks.filter { $0.ownerScopeDepth < limit },
                localProvenances: localProvenances.filter { $0.key.scopeDepth < limit }
            )
        }
    }

    struct LoopSnapshot {
        let bodyScopeDepth: Int
        let beforeMoved: Set<LilaTypeChecker.VarKey>
        let beforeDefMoved: Set<LilaTypeChecker.VarKey>
        let beforeEmptied: Set<LilaTypeChecker.VarKey>
        let savedLoopMovedCheck: (bodyScopeDepth: Int, baseline: Set<LilaTypeChecker.VarKey>)?
        let beforeUnexamined: Set<LilaStrictnessTracker.ResultValueID>
        let savedLoopBodyDepth: Int?
        let beforeInitState: LilaTypeChecker.InitDefiniteState?
        let savedLoopInitCheck: (baselineMaybeLet: Set<String>, baselineDefInit: Set<String>)?
        let beforeInvocationVars: LilaTypeChecker.InvocationVarSnapshot
        let beforeBorrowLocks: [LilaTypeChecker.ActiveBorrowLock]
        let beforeLocalProvenances: LilaTypeChecker.LocalProvenanceSnapshot
        let savedBreakMovedVariables: Set<LilaTypeChecker.VarKey>
        let savedBreakDefMovedVariables: Set<LilaTypeChecker.VarKey>
        let savedBreakDefEmptiedCollections: Set<LilaTypeChecker.VarKey>
        let savedHasBreakEdge: Bool
        let savedBreakMaybeAssignedLetFields: Set<String>
    }

    func branch(
        program: LilaTypeChecker.ProgramCheckState,
        filterBelowScopeCount: Int? = nil
    ) -> BranchSnapshot {
        let moved: Set<LilaTypeChecker.VarKey>
        let defMoved: Set<LilaTypeChecker.VarKey>
        let defEmptied: Set<LilaTypeChecker.VarKey>
        let unexamined: Set<LilaStrictnessTracker.ResultValueID>
        let locks: [LilaTypeChecker.ActiveBorrowLock]
        let provenances: LilaTypeChecker.LocalProvenanceSnapshot
        if let limit = filterBelowScopeCount {
            moved = movedVariables.filter { $0.scopeDepth < limit }
            defMoved = definitelyMovedVariables.filter { $0.scopeDepth < limit }
            defEmptied = definitelyEmptiedCollections.filter { $0.scopeDepth < limit }
            unexamined = program.strictness.snapshotUnexaminedResults().filter { $0.key.scopeDepth < limit }
            locks = activeBorrowLocks.filter { $0.ownerScopeDepth < limit }
            provenances = LilaTypeChecker.snapshotLocalProvenances(in: program.env).filter { $0.key.scopeDepth < limit }
        } else {
            moved = movedVariables
            defMoved = definitelyMovedVariables
            defEmptied = definitelyEmptiedCollections
            unexamined = program.strictness.snapshotUnexaminedResults()
            locks = activeBorrowLocks
            provenances = LilaTypeChecker.snapshotLocalProvenances(in: program.env)
        }
        return BranchSnapshot(
            movedVariables: moved,
            definitelyMovedVariables: defMoved,
            definitelyEmptiedCollections: defEmptied,
            unexaminedResults: unexamined,
            initState: initState,
            invocationVars: LilaTypeChecker.snapshotInvocationVarStates(in: program.env),
            activeBorrowLocks: locks,
            localProvenances: provenances
        )
    }

    mutating func restore(_ snapshot: BranchSnapshot, program: LilaTypeChecker.ProgramCheckState) {
        movedVariables = snapshot.movedVariables
        definitelyMovedVariables = snapshot.definitelyMovedVariables
        definitelyEmptiedCollections = snapshot.definitelyEmptiedCollections
        program.strictness.restoreUnexaminedResults(snapshot.unexaminedResults)
        initState = snapshot.initState
        LilaTypeChecker.restoreInvocationVarStates(snapshot.invocationVars, into: &program.env)
        activeBorrowLocks = snapshot.activeBorrowLocks
        LilaTypeChecker.restoreLocalProvenances(snapshot.localProvenances, into: &program.env)
    }

    mutating func joinArms(
        baseline: BranchSnapshot,
        arms: [(state: BranchSnapshot, exits: Bool)],
        program: LilaTypeChecker.ProgramCheckState
    ) {
        var joinedMoved: Set<LilaTypeChecker.VarKey>? = nil
        var joinedDefMoved: Set<LilaTypeChecker.VarKey>? = nil
        var joinedDefEmptied: Set<LilaTypeChecker.VarKey>? = nil
        var joinedUnexamined: Set<LilaStrictnessTracker.ResultValueID>? = nil
        var joinedDefInit: Set<String>? = nil
        var joinedMaybeLet: Set<String> = baseline.initState?.maybeAssignedLetFields ?? []
        var nonExitingInv: [LilaTypeChecker.InvocationVarSnapshot] = []
        var nonExitingLocks: [[LilaTypeChecker.ActiveBorrowLock]] = []
        var nonExitingProvs: [LilaTypeChecker.LocalProvenanceSnapshot] = []

        for (state, exits) in arms where !exits {
            joinedMoved = joinedMoved?.union(state.movedVariables) ?? state.movedVariables
            joinedDefMoved = joinedDefMoved?.intersection(state.definitelyMovedVariables) ?? state.definitelyMovedVariables
            joinedDefEmptied = joinedDefEmptied?.intersection(state.definitelyEmptiedCollections) ?? state.definitelyEmptiedCollections
            joinedUnexamined = joinedUnexamined?.union(state.unexaminedResults) ?? state.unexaminedResults
            if let armInit = state.initState {
                joinedDefInit = joinedDefInit?.intersection(armInit.definitelyInitialized) ?? armInit.definitelyInitialized
                joinedMaybeLet.formUnion(armInit.maybeAssignedLetFields)
            }
            nonExitingInv.append(state.invocationVars)
            nonExitingLocks.append(state.activeBorrowLocks)
            nonExitingProvs.append(state.localProvenances)
        }

        let scopeCount = program.env.scopes.count
        if nonExitingInv.isEmpty {
            var allExitingMoved: Set<LilaTypeChecker.VarKey>? = nil
            var allExitingDefMoved: Set<LilaTypeChecker.VarKey>? = nil
            var allExitingDefEmptied: Set<LilaTypeChecker.VarKey>? = nil
            var allExitingUnexamined: Set<LilaStrictnessTracker.ResultValueID>? = nil
            for (state, _) in arms {
                allExitingMoved = allExitingMoved?.intersection(state.movedVariables) ?? state.movedVariables
                allExitingDefMoved = allExitingDefMoved?.intersection(state.definitelyMovedVariables) ?? state.definitelyMovedVariables
                allExitingDefEmptied = allExitingDefEmptied?.intersection(state.definitelyEmptiedCollections) ?? state.definitelyEmptiedCollections
                allExitingUnexamined = allExitingUnexamined?.union(state.unexaminedResults) ?? state.unexaminedResults
            }
            program.strictness.restoreUnexaminedResults(
                (allExitingUnexamined ?? baseline.unexaminedResults)
                    .filter { $0.key.scopeDepth < scopeCount }
            )
            movedVariables = allExitingMoved ?? baseline.movedVariables
            definitelyMovedVariables = allExitingDefMoved ?? baseline.definitelyMovedVariables
            definitelyEmptiedCollections = allExitingDefEmptied ?? baseline.definitelyEmptiedCollections
            LilaTypeChecker.restoreInvocationVarStates(baseline.invocationVars, into: &program.env)
            activeBorrowLocks = baseline.activeBorrowLocks.filter { $0.ownerScopeDepth < scopeCount }
            LilaTypeChecker.restoreLocalProvenances(baseline.localProvenances, into: &program.env)
            if var st = baseline.initState {
                st.maybeAssignedLetFields = joinedMaybeLet
                initState = st
            }
        } else {
            program.strictness.restoreUnexaminedResults(
                joinedUnexamined ?? baseline.unexaminedResults.filter { $0.key.scopeDepth < scopeCount }
            )
            movedVariables = joinedMoved ?? baseline.movedVariables
            definitelyMovedVariables = joinedDefMoved ?? baseline.definitelyMovedVariables
            definitelyEmptiedCollections = joinedDefEmptied ?? baseline.definitelyEmptiedCollections
            LilaTypeChecker.mergeInvocationVarStates(nonExitingInv, into: &program.env)
            activeBorrowLocks = LilaTypeChecker.deduplicatedBorrowLocks(nonExitingLocks, belowScopeCount: scopeCount)
            LilaTypeChecker.unionLocalProvenances(nonExitingProvs, into: &program.env)
            if var st = baseline.initState {
                st.definitelyInitialized = joinedDefInit ?? st.definitelyInitialized
                st.maybeAssignedLetFields = joinedMaybeLet
                initState = st
            }
        }
    }

    mutating func enterLoop(
        bodyScopeDepth: Int,
        program: LilaTypeChecker.ProgramCheckState
    ) -> LoopSnapshot {
        let snapshot = LoopSnapshot(
            bodyScopeDepth: bodyScopeDepth,
            beforeMoved: movedVariables,
            beforeDefMoved: definitelyMovedVariables,
            beforeEmptied: definitelyEmptiedCollections,
            savedLoopMovedCheck: activeLoopMovedCheck,
            beforeUnexamined: program.strictness.snapshotUnexaminedResults(),
            savedLoopBodyDepth: currentLoopBodyScopeDepth,
            beforeInitState: initState,
            savedLoopInitCheck: activeLoopInitCheck,
            beforeInvocationVars: LilaTypeChecker.snapshotInvocationVarStates(in: program.env),
            beforeBorrowLocks: activeBorrowLocks,
            beforeLocalProvenances: LilaTypeChecker.snapshotLocalProvenances(in: program.env),
            savedBreakMovedVariables: breakMovedVariables,
            savedBreakDefMovedVariables: breakDefinitelyMovedVariables,
            savedBreakDefEmptiedCollections: breakDefinitelyEmptiedCollections,
            savedHasBreakEdge: hasBreakEdge,
            savedBreakMaybeAssignedLetFields: breakMaybeAssignedLetFields
        )
        if let initBefore = snapshot.beforeInitState {
            activeLoopInitCheck = (baselineMaybeLet: initBefore.maybeAssignedLetFields, baselineDefInit: initBefore.definitelyInitialized)
        }
        loopDepth += 1
        currentLoopBodyScopeDepth = bodyScopeDepth
        activeLoopMovedCheck = (bodyScopeDepth: bodyScopeDepth, baseline: snapshot.beforeMoved)
        breakMovedVariables = []
        breakDefinitelyMovedVariables = []
        breakDefinitelyEmptiedCollections = []
        hasBreakEdge = false
        breakMaybeAssignedLetFields = []
        return snapshot
    }

    mutating func recordBreakEdge() {
        if let bodyDepth = currentLoopBodyScopeDepth {
            breakMovedVariables.formUnion(movedVariables.filter { $0.scopeDepth < bodyDepth })
            let curDef = definitelyMovedVariables.filter { $0.scopeDepth < bodyDepth }
            let curEmptied = definitelyEmptiedCollections.filter { $0.scopeDepth < bodyDepth }
            if !hasBreakEdge {
                breakDefinitelyMovedVariables = curDef
                breakDefinitelyEmptiedCollections = curEmptied
                hasBreakEdge = true
            } else {
                breakDefinitelyMovedVariables.formIntersection(curDef)
                breakDefinitelyEmptiedCollections.formIntersection(curEmptied)
            }
        }
        if let curInit = initState {
            breakMaybeAssignedLetFields.formUnion(curInit.maybeAssignedLetFields)
        }
    }

    mutating func restoreLoopNesting(_ saved: LoopSnapshot) {
        pendingExitBreakMoved = breakMovedVariables
        pendingExitBreakDefMoved = breakDefinitelyMovedVariables
        pendingExitBreakDefEmptied = breakDefinitelyEmptiedCollections
        pendingExitHasBreakEdge = hasBreakEdge
        pendingExitBreakMaybeLet = breakMaybeAssignedLetFields
        currentLoopBodyScopeDepth = saved.savedLoopBodyDepth
        activeLoopMovedCheck = saved.savedLoopMovedCheck
        activeLoopInitCheck = saved.savedLoopInitCheck
        breakMovedVariables = saved.savedBreakMovedVariables
        breakDefinitelyMovedVariables = saved.savedBreakDefMovedVariables
        breakDefinitelyEmptiedCollections = saved.savedBreakDefEmptiedCollections
        hasBreakEdge = saved.savedHasBreakEdge
        breakMaybeAssignedLetFields = saved.savedBreakMaybeAssignedLetFields
        loopDepth -= 1
    }

    mutating func exitLoop(
        _ saved: LoopSnapshot,
        body: [LilaStmt],
        program: LilaTypeChecker.ProgramCheckState
    ) throws {
        let exitedBreakMoved = pendingExitBreakMoved
        let exitedBreakDefMoved = pendingExitBreakDefMoved
        let exitedBreakDefEmptied = pendingExitBreakDefEmptied
        let exitedHasBreak = pendingExitHasBreakEdge
        let exitedBreakMaybeLet = pendingExitBreakMaybeLet
        pendingExitBreakMoved = []
        pendingExitBreakDefMoved = []
        pendingExitBreakDefEmptied = []
        pendingExitHasBreakEdge = false
        pendingExitBreakMaybeLet = []
        program.strictness.restoreUnexaminedResults(
            saved.beforeUnexamined.union(
                program.strictness.snapshotUnexaminedResults().filter { $0.key.scopeDepth < saved.bodyScopeDepth }
            )
        )
        LilaTypeChecker.degradeLoopInvocationStates(before: saved.beforeInvocationVars, into: &program.env)
        let afterBody = movedVariables.filter { $0.scopeDepth < saved.bodyScopeDepth }
        let bodyAlwaysExits = LilaTypeChecker.branchAlwaysExits(body)
        let newlyMovedOuter = afterBody.subtracting(saved.beforeMoved)
        if let movedKey = newlyMovedOuter.sorted(by: { $0.name < $1.name }).first,
           !bodyAlwaysExits {
            throw LilaCompileError.pointerError("variable '\(movedKey.name)' declared outside loop cannot be moved via 'take' inside the loop without reassignment before the end of the iteration"
            )
        }
        let postLoopMoved = afterBody.union(exitedBreakMoved)
        if var initBefore = saved.beforeInitState, let initAfter = initState {
            let newlyAssignedLet = initAfter.maybeAssignedLetFields.subtracting(initBefore.maybeAssignedLetFields)
            if !bodyAlwaysExits, let letField = newlyAssignedLet.sorted().first {
                throw LilaCompileError.cannotAssignToImmutableField(type: initBefore.objectName, field: letField)
            }
            initBefore.maybeAssignedLetFields = initAfter.maybeAssignedLetFields.union(exitedBreakMaybeLet)
            initState = initBefore
        }
        movedVariables = saved.beforeMoved.union(postLoopMoved)
        definitelyMovedVariables = exitedHasBreak
            ? saved.beforeDefMoved.intersection(exitedBreakDefMoved)
            : saved.beforeDefMoved
        let afterBodyEmptied = definitelyEmptiedCollections.filter { $0.scopeDepth < saved.bodyScopeDepth }
        var postLoopEmptied = saved.beforeEmptied.intersection(afterBodyEmptied)
        if exitedHasBreak {
            postLoopEmptied.formIntersection(exitedBreakDefEmptied)
        }
        definitelyEmptiedCollections = postLoopEmptied
        activeBorrowLocks = LilaTypeChecker.deduplicatedBorrowLocks(
            [saved.beforeBorrowLocks, activeBorrowLocks],
            belowScopeCount: saved.bodyScopeDepth
        )
        let afterLoopProvs = LilaTypeChecker.snapshotLocalProvenances(in: program.env)
            .filter { $0.key.scopeDepth < saved.bodyScopeDepth }
        LilaTypeChecker.unionLocalProvenances([saved.beforeLocalProvenances, afterLoopProvs], into: &program.env)
    }
}

extension LilaTypeChecker {
    // MARK: Flow-Sensitive Branch & Loop Helpers

    static func checkLoopBody(
        body: [LilaStmt],
        ctx: inout CheckContext,
        setupScope: (inout CheckContext, Int) throws -> Void = { _, _ in },
        cleanupScope: ((inout CheckContext, Int) -> Void)? = nil,
        bodyChecker: ((inout CheckContext) throws -> [LilaStmt])? = nil
    ) throws -> [LilaStmt] {
        ctx.program.env.pushScope()
        let bodyScopeDepth = ctx.program.env.scopes.count - 1
        let savedLoop = ctx.flow.enterLoop(bodyScopeDepth: bodyScopeDepth, program: ctx.program)
        let loweredBody: [LilaStmt]
        do {
            // Restore nesting and pop the loop scope on both success and error paths.
            defer {
                cleanupScope?(&ctx, bodyScopeDepth)
                ctx.flow.restoreLoopNesting(savedLoop)
                ctx.popScope()
            }
            try setupScope(&ctx, bodyScopeDepth)
            if let bodyChecker {
                loweredBody = try bodyChecker(&ctx)
            } else {
                loweredBody = try checkStatementList(body, ctx: &ctx)
            }
        }
        try ctx.flow.exitLoop(savedLoop, body: loweredBody, program: ctx.program)
        return loweredBody
    }

    // MARK: Statement Checking & Lowering

    static func isolatedFieldAccessError(
        target: LilaExpr,
        objName: String,
        fieldName: String,
        ctx: CheckContext
    ) -> LilaCompileError {
        IsolationTransferValidator.isolatedFieldAccessError(
            target: target,
            objName: objName,
            fieldName: fieldName,
            ctx: ctx
        )
    }

    static func checkStatement(
        _ stmt: LilaStmt,
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        let prevStatement = ctx.currentStatement
        let prevExpression = ctx.currentExpression
        let prevLastExpression = ctx.lastCheckedExpression
        let prevLastExpressionSpan = ctx.lastCheckedExpressionSpan
        ctx.currentStatement = stmt
        ctx.currentExpression = nil
        ctx.lastCheckedExpression = nil
        ctx.lastCheckedExpressionSpan = nil
        defer {
            ctx.currentStatement = prevStatement
            ctx.currentExpression = prevExpression
            ctx.lastCheckedExpression = prevLastExpression
            ctx.lastCheckedExpressionSpan = prevLastExpressionSpan
        }
        do {
            let lowered = try checkStatementInner(stmt, ctx: &ctx)
            _ = ctx.syntaxContext?.resolve(stmt: stmt, consume: true)
            return lowered
        } catch let error as LilaCompileError {
            throw attachDiagnosticSpan(
                error,
                expr: prevExpression ?? ctx.lastCheckedExpression,
                stmt: stmt,
                ctx: &ctx
            )
        }
    }

    private static func checkStatementInner(
        _ stmt: LilaStmt,
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        switch stmt {
        case .moduleHeader, .strictnessDirective, .documented:
            throw LilaCompileError.invalidTopLevelStatement("module header")
        case .allowWarnings(let payload):
            return try ctx.withAllowedWarnings(payload.allowedWarnings) { ctx in
                try checkStatementInner(payload.stmt, ctx: &ctx)
            }
        case .moduleDecl(_, let path, _, _):
            throw LilaCompileError.moduleInsideFunction(path.joined(separator: "."))
        case .openDecl:
            throw LilaCompileError.invalidTopLevelStatement("open")

        case .letDecl(_, let name, let rawType, let valueExpr):
            if ctx.program.env.stdlibCanonicalNames.contains(name) {
                return try ctx.withSavedState { ctx in
                    ctx.callable.isInsideStdlib = true
                    return try checkVarBinding(name: name, rawType: rawType, valueExpr: valueExpr, isMutable: false, ctx: &ctx)
                }
            }
            return try checkVarBinding(name: name, rawType: rawType, valueExpr: valueExpr, isMutable: false, ctx: &ctx)

        case .letDestructure(let visibility, let pattern, let rawType, let valueExpr):
            return try checkLetDestructureStatement(
                visibility: visibility,
                pattern: pattern,
                rawType: rawType,
                valueExpr: valueExpr,
                ctx: &ctx
            )

        case .varDecl(let name, let rawType, let valueExpr):
            return try checkVarBinding(name: name, rawType: rawType, valueExpr: valueExpr, isMutable: true, ctx: &ctx)

        case .assignment(let name, let valueExpr):
            return try checkVariableAssignment(name: name, valueExpr: valueExpr, ctx: &ctx)

        case .memberAssignment(let target, let member, let valueExpr):
            return try checkMemberAssignment(target: target, member: member, valueExpr: valueExpr, ctx: &ctx)

        case .subscriptAssignment(let targetExpr, let indexExpr, let valueExpr):
            return try RangeAndLoopDesugarer.desugarSubscriptAssignment(
                targetExpr: targetExpr,
                indexExpr: indexExpr,
                valueExpr: valueExpr,
                ctx: &ctx
            )

        case .ifElse(let condExpr, let thenBranch, let elseBranch, let isElseIf):
            return try checkIfElseStatement(
                condExpr: condExpr,
                thenBranch: thenBranch,
                elseBranch: elseBranch,
                isElseIf: isElseIf,
                ctx: &ctx
            )

        case .whileLoop(let condExpr, let body):
            let (loweredCond, condType) = try checkExpr(condExpr, expectedType: .bool, ctx: &ctx)
            try checkTypeAssignableOrImplicitNewtype(actual: condType, expected: .bool, ctx: &ctx)
            let savedAllowCompileError = ctx.callable.allowImmediateCompileError
            ctx.callable.allowImmediateCompileError = false
            defer { ctx.callable.allowImmediateCompileError = savedAllowCompileError }
            let loweredBody = try checkLoopBody(body: body, ctx: &ctx)
            return .whileLoop(cond: loweredCond, body: loweredBody)

        case .forLoop(let varName, let startExpr, let endExpr, let body):
            let (loweredStart, startType, loweredEnd, endType) = try checkNumericPair(startExpr, endExpr, expectedHint: nil, ctx: &ctx)
            guard isIntegerOrAbstractInteger(startType, ctx: ctx) else {
                throw LilaCompileError.typeMismatch(expected: "integer", actual: startType.descriptionName)
            }
            guard startType == endType else {
                throw LilaCompileError.typeMismatch(expected: startType.descriptionName, actual: endType.descriptionName)
            }
            let savedAllowCompileError = ctx.callable.allowImmediateCompileError
            ctx.callable.allowImmediateCompileError = false
            defer { ctx.callable.allowImmediateCompileError = savedAllowCompileError }
            let loweredBody = try checkLoopBody(body: body, ctx: &ctx) { ctx, scopeIdx in
                ctx.program.env.scopes[scopeIdx].variables[varName] = CheckedVarBinding(type: startType, isMutable: false)
                ctx.program.strictness.registerLocal(
                    scopeDepth: scopeIdx,
                    name: varName,
                    isMutable: false,
                    isEntryGlobal: false,
                    type: startType,
                    level: ctx.callable.strictness,
                    trackUnexaminedResult: false,
                    allowedWarnings: ctx.callable.allowedWarnings
                )
            }
            return .forLoop(varName: varName, start: loweredStart, end: loweredEnd, body: loweredBody)

        case .forRangeLoop(let varName, let startExpr, let endExpr, let isInclusive, let body):
            let savedAllowCompileError = ctx.callable.allowImmediateCompileError
            ctx.callable.allowImmediateCompileError = false
            defer { ctx.callable.allowImmediateCompileError = savedAllowCompileError }
            return try checkForRangeLoopStatement(
                varName: varName,
                startExpr: startExpr,
                endExpr: endExpr,
                isInclusive: isInclusive,
                body: body,
                ctx: &ctx
            )

        case .forEachLoop(let varName, let mode, let collectionExpr, let body):
            let savedAllowCompileError = ctx.callable.allowImmediateCompileError
            ctx.callable.allowImmediateCompileError = false
            defer { ctx.callable.allowImmediateCompileError = savedAllowCompileError }
            return try RangeAndLoopDesugarer.desugarForEachLoop(
                varName: varName,
                mode: mode,
                collectionExpr: collectionExpr,
                body: body,
                ctx: &ctx
            )

        case .forEachPatternLoop(let pattern, let mode, let collectionExpr, let body):
            let savedAllowCompileError = ctx.callable.allowImmediateCompileError
            ctx.callable.allowImmediateCompileError = false
            defer { ctx.callable.allowImmediateCompileError = savedAllowCompileError }
            return try checkForEachPatternLoop(
                pattern: pattern,
                mode: mode,
                collection: collectionExpr,
                body: body,
                ctx: &ctx
            )

        case .breakStmt:
            guard ctx.flow.loopDepth > 0 else {
                throw LilaCompileError.invalidControlFlow("break outside of loop")
            }
            recordLoopEarlyExitUnexaminedResults(ctx: ctx)
            ctx.flow.recordBreakEdge()
            return .breakStmt

        case .continueStmt:
            guard ctx.flow.loopDepth > 0 else {
                throw LilaCompileError.invalidControlFlow("continue outside of loop")
            }
            recordLoopEarlyExitUnexaminedResults(ctx: ctx)
            try checkContinueLoopInvariants(ctx: ctx)
            return .continueStmt

        case .returnStmt(let expr):
            return try checkReturnStatement(expr: expr, ctx: &ctx)

        case .funcDecl(let vis, _, let isComptime, let name, _, _, _, _, let body, let whereDecls):
            return try checkFuncDeclStmt(visibility: vis, isComptime: isComptime, name: name, body: body, whereDecls: whereDecls, ctx: &ctx)

        case .structDecl(let vis, let isLocal, let name, _, _, _, _):
            let scopeIdx = ctx.program.env.scopes.count - 1
            guard let def = ctx.program.env.scopes[scopeIdx].structs[name] else {
                throw LilaCompileError.undefinedType(name)
            }
            if !def.typeParams.isEmpty {
                return nil
            }
            var loweredDeinit: [LilaStmt]? = nil
            if let rawDeinit = def.deinitBody {
                let deinitResult = try lowerStructDeinitBody(
                    name: name,
                    def: def,
                    rawDeinit: rawDeinit,
                    ctx: &ctx
                )
                loweredDeinit = deinitResult.body
                ctx.program.env.scopes[scopeIdx].structs[name] = CheckedStructDef(
                    isLocal: def.isLocal,
                    name: def.name,
                    typeParams: def.typeParams,
                    conformances: def.conformances,
                    fields: def.fields,
                    deinitBody: def.deinitBody,
                    deinitEffects: deinitResult.usedEffects,
                    definingScopeDepth: def.definingScopeDepth,
                    isIsolatedWhereType: def.isIsolatedWhereType
                )
            }
            let erasedFields = def.fields.map { LilaStructField(name: $0.name, type: ctx.program.env.eraseToRuntimeType($0.type)) }
            return .structDecl(visibility: vis, isLocal: isLocal, name: name, typeParams: [], conformances: [], fields: erasedFields, deinitBody: loweredDeinit)

        case .unionDecl(let vis, let annotations, let name, _, _, _, _, let originalMethods, let originalOperators):
            return try checkUnionDeclStmt(
                visibility: vis,
                annotations: annotations,
                name: name,
                originalMethods: originalMethods,
                originalOperators: originalOperators,
                ctx: &ctx
            )

        case .matchStmt(let subjectExpr, let arms):
            let savedAllowCompileError = ctx.callable.allowImmediateCompileError
            ctx.callable.allowImmediateCompileError = false
            defer { ctx.callable.allowImmediateCompileError = savedAllowCompileError }
            return try checkMatchStatement(subjectExpr: subjectExpr, arms: arms, ctx: &ctx)

        case .comptimeIf(let payload):
            return try elaborateComptimeIf(payload, ctx: &ctx)

        case .comptimeMatch(let payload):
            return try elaborateComptimeMatch(payload, ctx: &ctx)

        case .objectDecl(let vis, let annotations, let isSynchronized, let isIsolated, _, let name, _, _, _, _, _, _, let originalMethods, let originalOperators, _):
            return try checkObjectDeclStmt(
                visibility: vis,
                annotations: annotations,
                isSynchronized: isSynchronized,
                isIsolated: isIsolated,
                name: name,
                originalMethods: originalMethods,
                originalOperators: originalOperators,
                ctx: &ctx
            )

        case .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl:
            return nil

        case .block(let body):
            ctx.program.env.pushScope()
            defer { ctx.popScope() }
            let loweredBody = try checkStatementList(body, ctx: &ctx)
            return .block(loweredBody)

        case .comptimeBlock(let body):
            ctx.program.env.pushScope()
            defer { ctx.popScope() }
            let loweredBody = try ctx.withSavedState { ctx -> [LilaStmt] in
                ctx.resetStatementWhereState()
                if !ctx.callable.isInComptimeContext {
                    ctx.callable.returnType = nil
                    ctx.flow.loopDepth = 0
                }
                ctx.callable.isInComptimeContext = true
                ctx.callable.isInComptimeBlockOrExpr = true
                ctx.callable.allowedEffects = .contained
                return try checkStatementList(body, ctx: &ctx)
            }
            return .comptimeBlock(loweredBody)

        case .expr(.compileError(let msgExpr)) where ctx.callable.allowImmediateCompileError:
            try evaluateImmediateCompileError(msgExpr, ctx: &ctx)

        case .expr(let expr):
            let (loweredExpr, exprType) = try checkExpr(expr, expectedType: nil, ctx: &ctx)
            if LilaStrictnessTracker.isResultType(exprType) {
                ctx.program.strictness.recordDiscardedResultStmt(
                    type: exprType,
                    level: ctx.callable.strictness,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy,
                    allowedWarnings: ctx.callable.allowedWarnings
                )
                ctx.program.strictness.consumeResultValueIfVariable(expr, env: ctx.program.env)
            }
            if !isAddressablePath(expr, ctx: ctx) {
                try checkLocalValuePureDeinit(exprType, context: "temporary expression", ctx: &ctx)
            }
            return .expr(loweredExpr)

        case .closureDecl(let annotations, let name, let captures, let params, let returnType, let isSingleExprBody, let body, let whereDecls):
            let savedAllowCompileError = ctx.callable.allowImmediateCompileError
            ctx.callable.allowImmediateCompileError = false
            defer { ctx.callable.allowImmediateCompileError = savedAllowCompileError }
            return try checkClosureDeclStmt(
                annotations: annotations,
                name: name,
                captures: captures,
                params: params,
                returnType: returnType,
                isSingleExprBody: isSingleExprBody,
                body: body,
                whereDecls: whereDecls,
                ctx: &ctx
            )

        case .stmtWithWhere(let innerStmt, let whereDecls):
            return try checkStmtWithWhere(innerStmt, whereDecls: whereDecls, ctx: &ctx)
        }
    }

    private static func checkVariableAssignment(
        name: String,
        valueExpr: LilaExpr,
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        guard let (binding, depth) = ctx.program.env.lookupVariableWithDepth(name) else {
            throw LilaCompileError.undefinedVariable(name)
        }
        if let collector = ctx.callable.adaptsCollector,
           !ctx.callable.isCheckingAdaptsDefaultExpression,
           depth == ctx.callable.paramScopeDepth,
           let idx = ctx.callable.params.firstIndex(where: { $0.name == name }) {
            collector.recordMutatedParam(idx)
        }
        try checkWhereCaptureAllowed(name: name, depth: depth, ctx: ctx)
        if ctx.callable.isInStructDeinit, depth == ctx.callable.structDeinitFieldScopeDepth, ctx.callable.structDeinitFields.contains(name) {
            return try checkStatement(.memberAssignment(target: .selfRef, member: name, value: valueExpr), ctx: &ctx)
        }
        if depth == ctx.callable.structDeinitFieldScopeDepth, ctx.callable.structDeinitFields.contains(name), ctx.callable.enclosingLocalSelfContext {
            throw LilaCompileError.pointerError("nested function cannot capture field '\(name)' of 'self' from 'deinit'"
            )
        }
        if let callableDepth = ctx.callable.scopeDepth, depth > 0 && depth < callableDepth {
            throw LilaCompileError.closureError(
                "'\(name)' is used in the closure or nested function but not in its capture list"
            )
        }
        if ctx.closureCapturedVarNames.contains(name) {
            if ctx.isCheckingUnboxedClosureBody && ctx.closureMutableCaptureNames.contains(name) {
                ctx.closureMutatedCaptureNames.insert(name)
            } else if ctx.closureCopyCaptureNames.contains(name) {
                throw LilaCompileError.closureError(
                    "cannot mutate copy-captured variable '\(name)'; use '[var \(name)]' or '[var alias := ...]' to own a mutable copy"
                )
            } else {
                throw LilaCompileError.closureError(
                    "cannot mutate captured value '\(name)'; use '[var \(name)]' or '[mut \(name)]'"
                )
            }
        }
        let mutBorrowPointee: LilaType?
        if case .pointer(.local(isMutable: true), let pointee) = binding.type {
            mutBorrowPointee = pointee
        } else {
            mutBorrowPointee = nil
        }
        guard binding.isMutable || mutBorrowPointee != nil else {
            throw LilaCompileError.cannotAssignToImmutableVariable(name)
        }
        let targetKey = VarKey(scopeDepth: depth, name: name)
        let targetPath = binding.localOrigin ?? AccessPath(rootScopeDepth: depth, rootName: name, fields: [])
        try checkBorrowLocks(accessing: targetPath, throughKey: targetKey, isWrite: true, ctx: ctx)
        if ctx.flow.iteratedPaths.contains(where: { $0.overlaps(targetPath) }) {
            throw LilaCompileError.pointerError("cannot assign to '\(name)' while iterating over it in 'for..in'"
            )
        }
        if depth == 0 {
            try checkGlobalWritePath(.variable(name), access: .write, ctx: &ctx)
        } else {
            try checkVariableAccessEffects(name: name, depth: depth, binding: binding, access: .write, ctx: &ctx)
        }
        let expectedExprType = expectedExprHint(for: binding.type)
        ctx.lastExprProvenance = .empty
        let (checkedVal, valType, valIsolation) = try checkExprFull(valueExpr, expectedType: expectedExprType, ctx: &ctx)
        let valProvenance = ctx.lastExprProvenance
        let valContainsLocal = ctx.lastExprContainsLocalAccess && isInvocationType(valType)
        if depth == 0 && valContainsLocal {
            throw LilaCompileError.pointerError("invocation containing local access cannot be stored in global variable '\(name)'"
            )
        }
        if depth == 0 && (containsLocalType(valType, ctx: ctx) || !valProvenance.isEmpty) {
            throw LilaCompileError.pointerError("local view '\(valType.descriptionName)' cannot be stored in global variable '\(name)'"
            )
        }
        if case .selfRef = valueExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
            throw DiagnosticBuilder.selfCannotEscape(selfMode: ctx.callable.selfMode)
        }
        let isLocalMultipleTarget = (binding.type.pointerKind == .local(isMutable: false))
        let assignmentTargetType = mutBorrowPointee ?? binding.type
        if let origin = valIsolation {
            if depth == 0 {
                throw DiagnosticBuilder.isolatedEscape(
                    origin: origin,
                    action: "cannot be stored in global variable '\(name)'"
                )
            }
            if let escapeCtx = ctx.flow.escapedVariables[targetKey] {
                throw LilaCompileError.isolationError(
                    "variable '\(name)' cannot receive isolated access from '\(origin.objectName).\(origin.fieldName)' because it escapes via \(escapeCtx)"
                )
            }
            if !isLocalMultipleTarget {
                throw DiagnosticBuilder.isolatedEscape(
                    origin: origin,
                    action: "cannot be assigned to variable '\(name)'"
                )
            }
        }
        let (finalVal, finalType, newLocalOrigin) = try checkAndLowerPointerValueTransfer(
            rawValueExpr: valueExpr,
            loweredValue: checkedVal,
            inferredType: valType,
            targetType: assignmentTargetType,
            isMutableBinding: true,
            contextDesc: "assignment to '\(name)'",
            ctx: &ctx
        )
        if let origin = valIsolation,
           finalType.pointerKind != .local(isMutable: false) {
            throw DiagnosticBuilder.isolatedEscape(
                origin: origin,
                action: "cannot be assigned to variable '\(name)'"
            )
        }
        if mutBorrowPointee != nil {
            // Whole-target assignment through a bare `mut T` borrow writes the
            // pointee in place; the borrow binding itself stays unchanged, but it must
            // still obey escape/lifetime guards, drop-site deinit effects, and strictness.
            if containsLocalType(assignmentTargetType, ctx: ctx) || !valProvenance.isEmpty {
                try checkUniversalEscapeGuard(
                    dstRoot: AccessPath(rootScopeDepth: depth, rootName: name, fields: []),
                    dstProvenance: binding.localProvenance,
                    rhsProvenance: valProvenance,
                    ctx: ctx
                )
                let nonImmortalTargetDepths = binding.localProvenance.inherited
                    .filter { !isImmortalAccessPath($0.path, ctx: ctx) && $0.path.rootScopeDepth != tempRootDepth }
                    .map(\.path.rootScopeDepth)
                let targetDepth = nonImmortalTargetDepths.min() ?? depth
                for root in valProvenance.inherited where !isImmortalAccessPath(root.path, ctx: ctx) {
                    if root.path.rootScopeDepth == tempRootDepth || root.path.rootScopeDepth > targetDepth {
                        throw LilaCompileError.pointerError(
                            "cannot assign local view depending on '\(root.path.rootName)' to outer-scope borrow '\(name)'"
                        )
                    }
                }
                if let loopDepth = ctx.flow.currentLoopBodyScopeDepth, targetDepth < loopDepth {
                    for root in valProvenance.allRoots where root.mode == .exclusive {
                        if ctx.flow.iteratedPaths.contains(where: { $0.overlaps(root.path) })
                            || root.path.rootScopeDepth > targetDepth {
                            throw LilaCompileError.pointerError(
                                "cannot assign exclusive local borrow depending on '\(root.path.rootName)' to outer-scope borrow '\(name)' inside 'for mut'"
                            )
                        }
                    }
                }
            }
            try checkLocalValuePureDeinit(
                assignmentTargetType,
                context: "overwritten target of '\(name)'",
                ctx: &ctx
            )
            ctx.program.strictness.markVariableMutated(scopeDepth: depth, name: name)
            // Writing through a bare `mut T` borrow consumes any `Result` RHS variable
            // without registering the borrowed out-parameter/alias itself as unexamined.
            ctx.program.strictness.consumeResultValueIfVariable(valueExpr, env: ctx.program.env)
            return .assignment(name: name, value: finalVal)
        }
        if isLocalMultipleTarget && depth == ctx.program.env.scopes.count - 1 {
            ctx.program.env.scopes[depth].variables[name] = CheckedVarBinding(
                type: binding.type,
                isMutable: binding.isMutable,
                localOrigin: newLocalOrigin,
                localProvenance: valProvenance,
                isolationOrigin: valIsolation
            )
            if let origin = valIsolation {
                ctx.flow.isolatedVariables[targetKey] = origin
            } else {
                ctx.flow.isolatedVariables.removeValue(forKey: targetKey)
            }
        } else if case .pointer(_, .invocation) = binding.type {
            ctx.program.env.scopes[depth].variables[name] = CheckedVarBinding(
                type: binding.type,
                isMutable: binding.isMutable,
                localOrigin: binding.localOrigin,
                localProvenance: valProvenance,
                isolationOrigin: binding.isolationOrigin,
                invocationOrigin: .unknown(reason: "variable '\(name)' was reassigned"),
                containsLocalAccess: binding.containsLocalAccess || valContainsLocal
            )
        } else if containsLocalType(binding.type, ctx: ctx) || !valProvenance.isEmpty {
            try checkUniversalEscapeGuard(
                dstRoot: AccessPath(rootScopeDepth: depth, rootName: name, fields: []),
                dstProvenance: binding.localProvenance,
                rhsProvenance: valProvenance,
                ctx: ctx
            )
            for root in valProvenance.inherited where !isImmortalAccessPath(root.path, ctx: ctx) {
                if root.path.rootScopeDepth == tempRootDepth || root.path.rootScopeDepth > depth {
                    throw LilaCompileError.pointerError("cannot assign local view depending on '\(root.path.rootName)' to outer-scope variable '\(name)'"
                    )
                }
            }
            if let loopDepth = ctx.flow.currentLoopBodyScopeDepth, depth < loopDepth {
                for root in valProvenance.allRoots where root.mode == .exclusive {
                    if ctx.flow.iteratedPaths.contains(where: { $0.overlaps(root.path) })
                        || root.path.rootScopeDepth > depth {
                        throw LilaCompileError.pointerError(
                            "cannot assign exclusive local borrow depending on '\(root.path.rootName)' to outer-scope variable '\(name)' inside 'for mut'"
                        )
                    }
                }
            }
            let isSelfRoot: (ProvenanceRoot) -> Bool = {
                $0.path.rootScopeDepth == depth && $0.path.rootName == name && $0.path.fields.isEmpty
            }
            let filteredProv = TwoComponentProvenance(
                inherited: valProvenance.inherited.filter { !isSelfRoot($0) },
                cursorLocks: valProvenance.cursorLocks.filter { !isSelfRoot($0) }
            )
            ctx.program.env.scopes[depth].variables[name] = CheckedVarBinding(
                type: binding.type,
                isMutable: binding.isMutable,
                localOrigin: binding.localOrigin,
                localProvenance: filteredProv,
                isolationOrigin: binding.isolationOrigin,
                invocationOrigin: binding.invocationOrigin,
                containsLocalAccess: binding.containsLocalAccess,
                isAbstractComptimeInvocation: binding.isAbstractComptimeInvocation
            )
            ctx.flow.activeBorrowLocks.removeAll { $0.ownerScopeDepth == depth && $0.ownerVarName == name && $0.ownerPath == nil }
            BorrowLockValidator.recordLock(
                ownerScopeDepth: depth,
                ownerVarName: name,
                ownerPath: nil,
                provenance: filteredProv,
                ctx: &ctx
            )
        }
        if depth == 0 {
            recordVariableEscape(valueExpr, type: valType, context: "global variable '\(name)'", ctx: &ctx)
        }
        ctx.program.strictness.markVariableMutated(scopeDepth: depth, name: name)
        ctx.program.strictness.handleVariableOverwrite(
            scopeDepth: depth,
            name: name,
            newType: finalType,
            rhsIsVariableTransfer: true,
            rhsExpr: valueExpr,
            level: ctx.callable.strictness,
            suppress: ctx.callable.isCheckingMonomorphizedCopy,
            env: ctx.program.env
        )
        if depth > 0, !ctx.flow.definitelyMovedVariables.contains(targetKey) {
            try checkLocalValuePureDeinit(binding.type, context: "reassignment of variable '\(name)'", ctx: &ctx)
        }
        ctx.flow.markLive(targetKey)
        return .assignment(name: name, value: finalVal)
    }

    private static func checkMemberAssignment(
        target: LilaExpr,
        member: String,
        valueExpr: LilaExpr,
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        if let pathSegs = extractCapturePathSegments(target) {
            let fullSegs = pathSegs + [member]
            if let (synName, _, remaining) = resolveCapturedPathExpr(fullSegs, ctx: ctx) {
                if ctx.isCheckingUnboxedClosureBody && ctx.closureMutableCaptureNames.contains(synName) {
                    ctx.closureMutatedCaptureNames.insert(synName)
                    if remaining.isEmpty {
                        if let stmt = try checkVariableAssignment(name: synName, valueExpr: valueExpr, ctx: &ctx) {
                            return stmt
                        }
                        return .block([])
                    }
                    var rewrittenTarget: LilaExpr = .variable(synName)
                    for seg in remaining.dropLast() {
                        rewrittenTarget = .memberAccess(target: rewrittenTarget, member: seg)
                    }
                    return try checkMemberAssignment(
                        target: rewrittenTarget,
                        member: remaining[remaining.count - 1],
                        valueExpr: valueExpr,
                        ctx: &ctx
                    )
                }
                throw LilaCompileError.closureError(
                    "cannot mutate captured value '\(fullSegs.joined(separator: "."))'; use '[mut ...]' or '[var alias := ...]' to mutate a capture"
                )
            }
        }
        if let fieldPath = resolveAccessPath(for: target, ctx: ctx)?.appending(member) {
            try checkBorrowLocks(accessing: fieldPath, through: target, isWrite: true, ctx: ctx)
            if ctx.flow.iteratedPaths.contains(where: { $0.overlaps(fieldPath) }) {
                throw LilaCompileError.pointerError("cannot assign to field '\(member)' while iterating over it in 'for..in'"
                )
            }
        }
        let lvalue = try checkMutableLValue(target, operation: .fieldAssignment(member), ctx: &ctx)
        let targetType = lvalue.type
        if isAbstractType(targetType, ctx: ctx) {
            return try checkAbstractMemberAssignment(
                target: target,
                member: member,
                valueExpr: valueExpr,
                targetType: targetType,
                ctx: &ctx
            )
        }
        if let structDef = try lookupCheckedStruct(for: targetType, ctx: &ctx) {
            return try checkStructFieldAssignment(
                target: target,
                member: member,
                valueExpr: valueExpr,
                targetType: targetType,
                structDef: structDef,
                ctx: &ctx
            )
        }
        if let objDef = try lookupCheckedObject(for: targetType, ctx: &ctx) {
            return try checkObjectFieldAssignment(
                target: target,
                member: member,
                valueExpr: valueExpr,
                targetType: targetType,
                lvalue: lvalue,
                objDef: objDef,
                ctx: &ctx
            )
        }
        if case .tuple = targetType {
            return try checkTupleElementAssignment(
                target: target,
                member: member,
                valueExpr: valueExpr,
                targetType: targetType,
                ctx: &ctx
            )
        }
        throw LilaCompileError.typeMismatch(expected: "struct or object", actual: targetType.descriptionName)
    }

    private static func checkAbstractMemberAssignment(
        target: LilaExpr,
        member: String,
        valueExpr: LilaExpr,
        targetType: LilaType,
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        let caps = capabilities(for: targetType, ctx: ctx)
        guard let fieldCap = caps.fields[member] else {
            throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
        }
        guard fieldCap.isMutable else {
            throw LilaCompileError.cannotAssignToImmutableField(type: targetType.descriptionName, field: member)
        }
        let (loweredVal, valType, valIsolation) = try checkExprFull(valueExpr, expectedType: fieldCap.type, ctx: &ctx)
        if case .selfRef = valueExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
            throw DiagnosticBuilder.selfCannotEscape(selfMode: ctx.callable.selfMode)
        }
        if let origin = valIsolation {
            throw DiagnosticBuilder.isolatedEscape(
                origin: origin,
                action: "cannot be stored in field '\(targetType.descriptionName).\(member)'"
            )
        }
        if containsLocalType(valType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            throw DiagnosticBuilder.localTypeCannotBeStored(
                type: valType,
                container: "field '\(targetType.descriptionName).\(member)'"
            )
        }
        try checkNoLocalInvocationEscape(valueExpr, context: "field '\(targetType.descriptionName).\(member)'", ctx: ctx)
        let isAssignable = isTypeAssignable(valType, to: fieldCap.type)
        guard isAssignable || ctx.program.env.isImmediateNewtypeConversion(from: valType, to: fieldCap.type) else {
            throw LilaCompileError.typeMismatch(expected: fieldCap.type.descriptionName, actual: valType.descriptionName)
        }
        if !isAssignable {
            try checkImplicitNewtypeConversion(from: valType, to: fieldCap.type, ctx: &ctx)
        }
        recordVariableEscape(valueExpr, type: valType, context: "field '\(targetType.descriptionName).\(member)'", ctx: &ctx)
        ctx.program.strictness.consumeResultValueIfVariable(valueExpr, env: ctx.program.env)
        let (loweredTarget, _) = try checkExpr(target, expectedType: nil, ctx: &ctx)
        return .memberAssignment(target: loweredTarget, member: member, value: loweredVal)
    }

    private static func checkStructFieldAssignment(
        target: LilaExpr,
        member: String,
        valueExpr: LilaExpr,
        targetType: LilaType,
        structDef: CheckedStructDef,
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        guard let fieldDef = structDef.fields.first(where: { $0.name == member }) else {
            throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
        }
        let fieldAllowsLocal = structDef.isLocal || containsLocalType(fieldDef.type, ctx: ctx)
        let expectedFieldExprType = expectedExprHint(for: fieldDef.type)
        ctx.lastExprProvenance = .empty
        let (checkedVal, valType, valIsolation) = try checkExprFull(valueExpr, expectedType: expectedFieldExprType, ctx: &ctx)
        let valProvenance = ctx.lastExprProvenance
        if case .selfRef = valueExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
            throw DiagnosticBuilder.selfCannotEscape(selfMode: ctx.callable.selfMode)
        }
        if !fieldAllowsLocal, let origin = valIsolation {
            throw DiagnosticBuilder.isolatedEscape(
                origin: origin,
                action: "cannot be stored in field '\(structDef.name).\(member)'"
            )
        }
        if !fieldAllowsLocal && containsLocalType(valType, ctx: ctx) {
            throw DiagnosticBuilder.localTypeCannotBeStored(
                type: valType,
                container: "non-local struct field '\(structDef.name).\(member)'"
            )
        }
        if let targetPath = resolveAccessPath(for: target, ctx: ctx) {
            try checkUniversalEscapeGuard(
                dstRoot: targetPath,
                dstProvenance: rootBindingProvenance(for: targetPath, ctx: ctx),
                rhsProvenance: valProvenance,
                ctx: ctx
            )
        }
        if fieldAllowsLocal, let dstPath = resolveAccessPath(for: target, ctx: ctx)?.appending(member) {
            try checkLocalFieldStoreLifetime(provenance: valProvenance, dstPath: dstPath, member: member, ctx: ctx)
        }
        try checkNoLocalInvocationEscape(valueExpr, context: "field '\(structDef.name).\(member)'", ctx: ctx)
        let (finalVal, _, _) = try checkAndLowerPointerValueTransfer(
            rawValueExpr: valueExpr,
            loweredValue: checkedVal,
            inferredType: valType,
            targetType: fieldDef.type,
            isMutableBinding: true,
            contextDesc: "field assignment '\(structDef.name).\(member)'",
            allowLocalFieldStore: fieldAllowsLocal,
            ctx: &ctx
        )
        if fieldAllowsLocal, let dstPath = resolveAccessPath(for: target, ctx: ctx)?.appending(member) {
            recordLocalFieldBorrowLock(dstPath: dstPath, member: member, valProvenance: valProvenance, ctx: &ctx)
        }
        if !fieldAllowsLocal {
            recordVariableEscape(valueExpr, type: valType, context: "field '\(structDef.name).\(member)'", ctx: &ctx)
        }
        let (loweredTarget, _) = try checkExpr(target, expectedType: nil, ctx: &ctx)
        return .memberAssignment(target: loweredTarget, member: member, value: finalVal)
    }

    private static func checkObjectFieldAssignment(
        target: LilaExpr,
        member: String,
        valueExpr: LilaExpr,
        targetType: LilaType,
        lvalue: LValueInfo,
        objDef: CheckedObjectDef,
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        guard let fieldDef = objDef.fields.first(where: { $0.name == member }) else {
            throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
        }
        let isLiteralSelf: Bool
        if case .selfRef = target { isLiteralSelf = true } else { isLiteralSelf = false }
        if fieldDef.visibility == .isolated {
            if !isLiteralSelf || ctx.callable.objectType != objDef.name {
                throw isolatedFieldAccessError(target: target, objName: objDef.name, fieldName: member, ctx: ctx)
            }
        } else if fieldDef.visibility == .private && ctx.callable.objectType != objDef.name {
            throw LilaCompileError.inaccessibleMember(type: targetType.descriptionName, member: member)
        }
        if !fieldDef.isMutable {
            if !lvalue.canAssignLetField {
                throw LilaCompileError.cannotAssignToImmutableField(type: targetType.descriptionName, field: member)
            }
            if isLiteralSelf, let initState = ctx.flow.initState, initState.maybeAssignedLetFields.contains(member) {
                throw LilaCompileError.cannotAssignToImmutableField(type: targetType.descriptionName, field: member)
            }
        }
        let fieldAllowsLocal = objDef.isLocal || containsLocalType(fieldDef.type, ctx: ctx)
        let expectedFieldExprType = expectedExprHint(for: fieldDef.type)
        ctx.lastExprProvenance = .empty
        let (checkedVal, valType, valIsolation) = try checkExprFull(valueExpr, expectedType: expectedFieldExprType, ctx: &ctx)
        let valProvenance = ctx.lastExprProvenance
        if case .selfRef = valueExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
            throw DiagnosticBuilder.selfCannotEscape(selfMode: ctx.callable.selfMode)
        }
        if !fieldAllowsLocal, let origin = valIsolation {
            throw DiagnosticBuilder.isolatedEscape(
                origin: origin,
                action: "cannot be stored in field '\(objDef.name).\(member)'"
            )
        }
        if !fieldAllowsLocal && containsLocalType(valType, ctx: ctx) {
            throw DiagnosticBuilder.localTypeCannotBeStored(
                type: valType,
                container: "non-local object field '\(objDef.name).\(member)'"
            )
        }
        if let targetPath = resolveAccessPath(for: target, ctx: ctx) {
            try checkUniversalEscapeGuard(
                dstRoot: targetPath,
                dstProvenance: rootBindingProvenance(for: targetPath, ctx: ctx),
                rhsProvenance: valProvenance,
                ctx: ctx
            )
        } else if isLiteralSelf {
            try checkUniversalEscapeGuard(
                dstRoot: AccessPath(rootScopeDepth: -1, rootName: "self", fields: []),
                dstProvenance: .empty,
                rhsProvenance: valProvenance,
                ctx: ctx
            )
        }
        if fieldAllowsLocal, let dstPath = resolveAccessPath(for: target, ctx: ctx)?.appending(member), dstPath.rootScopeDepth >= 0 {
            try checkLocalFieldStoreLifetime(provenance: valProvenance, dstPath: dstPath, member: member, ctx: ctx)
        }
        try checkNoLocalInvocationEscape(valueExpr, context: "field '\(objDef.name).\(member)'", ctx: ctx)
        let (finalVal, _, _) = try checkAndLowerPointerValueTransfer(
            rawValueExpr: valueExpr,
            loweredValue: checkedVal,
            inferredType: valType,
            targetType: fieldDef.type,
            isMutableBinding: true,
            contextDesc: "field assignment '\(objDef.name).\(member)'",
            allowLocalFieldStore: fieldAllowsLocal,
            ctx: &ctx
        )
        if fieldAllowsLocal, let dstPath = resolveAccessPath(for: target, ctx: ctx)?.appending(member), dstPath.rootScopeDepth >= 0 {
            recordLocalFieldBorrowLock(dstPath: dstPath, member: member, valProvenance: valProvenance, ctx: &ctx)
        }
        if !fieldAllowsLocal {
            recordVariableEscape(valueExpr, type: valType, context: "field '\(objDef.name).\(member)'", ctx: &ctx)
        }
        let loweredTarget: LilaExpr
        if isLiteralSelf {
            loweredTarget = .selfRef
        } else {
            (loweredTarget, _) = try checkExpr(target, expectedType: nil, ctx: &ctx)
        }
        if isLiteralSelf && ctx.flow.initState != nil {
            ctx.flow.initState?.definitelyInitialized.insert(member)
            if !fieldDef.isMutable {
                ctx.flow.initState?.maybeAssignedLetFields.insert(member)
            }
        }
        return .memberAssignment(target: loweredTarget, member: member, value: finalVal)
    }

    static func rootBindingProvenance(
        for path: AccessPath,
        ctx: CheckContext
    ) -> TwoComponentProvenance {
        guard path.rootScopeDepth >= 0,
              path.rootScopeDepth < ctx.program.env.scopes.count,
              let binding = ctx.program.env.scopes[path.rootScopeDepth].variables[path.rootName] else {
            return .empty
        }
        return binding.localProvenance
    }

    static func checkLocalFieldStoreLifetime(
        provenance: TwoComponentProvenance,
        dstPath: AccessPath,
        member: String,
        ctx: CheckContext
    ) throws {
        for root in provenance.inherited where !isImmortalAccessPath(root.path, ctx: ctx) {
            if root.path.rootScopeDepth == tempRootDepth || root.path.rootScopeDepth > dstPath.rootScopeDepth {
                throw LilaCompileError.pointerError("cannot store local view depending on '\(root.path.rootName)' into field '\(dstPath.rootName).\(member)' with shorter lifetime"
                )
            }
        }
    }

    static func recordLocalFieldBorrowLock(
        dstPath: AccessPath,
        member: String,
        valProvenance: TwoComponentProvenance,
        ctx: inout CheckContext
    ) {
        let filteredProv = TwoComponentProvenance(
            inherited: valProvenance.inherited.filter { $0.path != dstPath },
            cursorLocks: valProvenance.cursorLocks.filter { $0.path != dstPath }
        )
        ctx.flow.activeBorrowLocks.removeAll { $0.ownerPath == dstPath }
        BorrowLockValidator.recordLock(
            ownerScopeDepth: dstPath.rootScopeDepth,
            ownerVarName: "\(dstPath.rootName).\(member)",
            ownerPath: dstPath,
            provenance: filteredProv,
            ctx: &ctx
        )
    }

    private static func checkIfElseStatement(
        condExpr: LilaExpr,
        thenBranch: [LilaStmt],
        elseBranch: [LilaStmt]?,
        isElseIf: Bool,
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        let savedCondCtx = ctx.readOnlyConditionContext
        if savedCondCtx == nil {
            ctx.readOnlyConditionContext = isElseIf ? .elseIfCondition : .ifCondition
        }
        let loweredCond: LilaExpr
        let condType: LilaType
        do {
            defer { ctx.readOnlyConditionContext = savedCondCtx }
            (loweredCond, condType) = try checkExpr(condExpr, expectedType: .bool, ctx: &ctx)
        }
        try checkTypeAssignableOrImplicitNewtype(actual: condType, expected: .bool, ctx: &ctx)
        let savedAllowCompileError = ctx.callable.allowImmediateCompileError
        ctx.callable.allowImmediateCompileError = false
        defer { ctx.callable.allowImmediateCompileError = savedAllowCompileError }
        let baseline = ctx.flow.branch(program: ctx.program)
        ctx.program.env.pushScope()
        let loweredThen: [LilaStmt]
        do {
            defer { ctx.popScope() }
            loweredThen = try checkStatementList(thenBranch, ctx: &ctx)
        }
        let thenState = ctx.flow.branch(program: ctx.program, filterBelowScopeCount: ctx.program.env.scopes.count)
        let thenExits = branchAlwaysExits(loweredThen)

        var loweredElse: [LilaStmt]? = nil
        // When there is no `else`, `elseState` equals the baseline filtered below current scope depth.
        var elseState = baseline.filtered(belowScopeCount: ctx.program.env.scopes.count)
        var elseExits = false
        if let elseBranch = elseBranch {
            ctx.flow.restore(baseline, program: ctx.program)
            ctx.program.env.pushScope()
            do {
                defer { ctx.popScope() }
                loweredElse = try checkStatementList(elseBranch, ctx: &ctx)
            }
            elseState = ctx.flow.branch(program: ctx.program, filterBelowScopeCount: ctx.program.env.scopes.count)
            elseExits = branchAlwaysExits(loweredElse ?? elseBranch)
        }
        ctx.flow.joinArms(
            baseline: baseline,
            arms: [(state: thenState, exits: thenExits), (state: elseState, exits: elseExits)],
            program: ctx.program
        )
        return .ifElse(cond: loweredCond, thenBranch: loweredThen, elseBranch: loweredElse, isElseIf: isElseIf)
    }

    private static func checkForRangeLoopStatement(
        varName: String,
        startExpr: LilaExpr,
        endExpr: LilaExpr,
        isInclusive: Bool,
        body: [LilaStmt],
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        let (checkedStart, startType) = try checkExpr(startExpr, expectedType: nil, ctx: &ctx)
        let (checkedEnd, _) = try checkExpr(endExpr, expectedType: startType, ctx: &ctx)
        let loweredBody = try checkLoopBody(body: body, ctx: &ctx) { ctx, scopeIdx in
            ctx.program.env.scopes[scopeIdx].variables[varName] = CheckedVarBinding(type: startType, isMutable: false)
            ctx.program.strictness.registerLocal(
                scopeDepth: scopeIdx,
                name: varName,
                isMutable: false,
                isEntryGlobal: false,
                type: startType,
                level: ctx.callable.strictness,
                trackUnexaminedResult: false,
                allowedWarnings: ctx.callable.allowedWarnings
            )
        }
        return .forRangeLoop(varName: varName, start: checkedStart, end: checkedEnd, isInclusive: isInclusive, body: loweredBody)
    }

    private static func checkContinueLoopInvariants(ctx: CheckContext) throws {
        if let loopCheck = ctx.flow.activeLoopMovedCheck {
            let newlyMovedOuter = ctx.flow.movedVariables
                .filter { $0.scopeDepth < loopCheck.bodyScopeDepth }
                .subtracting(loopCheck.baseline)
            if let movedKey = newlyMovedOuter.sorted(by: { $0.name < $1.name }).first {
                throw LilaCompileError.pointerError("variable '\(movedKey.name)' declared outside loop cannot remain moved at 'continue' without reassignment"
                )
            }
        }
        if let loopInitCheck = ctx.flow.activeLoopInitCheck, let initCurr = ctx.flow.initState {
            let newlyAssignedLet = initCurr.maybeAssignedLetFields.subtracting(loopInitCheck.baselineMaybeLet)
            if let letField = newlyAssignedLet.sorted().first {
                throw LilaCompileError.cannotAssignToImmutableField(type: initCurr.objectName, field: letField)
            }
        }
    }

    private static func checkReturnStatement(
        expr: LilaExpr?,
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        guard let expectedRet = ctx.callable.returnType else {
            throw LilaCompileError.returnOutsideFunction
        }
        if let expr = expr {
            let isInferringRet = (expectedRet == .inferred)
            let expectedExprType: LilaType? = isInferringRet ? nil : expectedExprHint(for: expectedRet)
            ctx.lastExprProvenance = .empty
            ctx.lastExprDerivedThroughLink = false
            let checkRes = try checkExprFull(expr, expectedType: expectedExprType, ctx: &ctx)
            let checkedExpr = checkRes.expr
            var exprType = checkRes.type
            let exprIsolation = checkRes.isolation
            if !isInferringRet,
               case .pointer(.local(isMutable: true), let pointee) = exprType,
               !expectedRet.isPointer,
               !isNonCopyable(pointee, ctx: ctx),
               case .variable(let name) = expr,
               ctx.isCheckingUnboxedClosureBody,
               ctx.closureMutableCaptureNames.contains(name),
               !ctx.closureTakeableCaptureNames.contains(name),
               isTypeAssignable(pointee, to: expectedRet) {
                exprType = pointee
            }
            let retProvenance = ctx.lastExprProvenance
            let retDerivedThroughLink = ctx.lastExprDerivedThroughLink
                || (pathTraversesLinkPtr(expr, ctx: ctx) != nil)
            if case .selfRef = expr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                )
            }
            if ctx.callable.isInsideIsolatedObject,
               ctx.callable.currentMethodVisibility == .public,
               containsLocalType(expectedRet, ctx: ctx),
               retDerivedThroughLink {
                throw LilaCompileError.isolationError(
                    "returning a borrow derived through internal 'link' from public method '\(LilaDiagnosticFormatting.callableDisplayName(ctx.callable.displayName))' is not yet supported; keep 'link'-derived borrows inside the 'isolated object'"
                )
            }
            if let origin = exprIsolation {
                let allowLocalLifetimeReturn = !isInferringRet
                    && ctx.callable.lifetime != nil
                    && (containsLocalType(exprType, ctx: ctx)
                        || containsLocalType(expectedRet, ctx: ctx))
                if !allowLocalLifetimeReturn {
                    throw DiagnosticBuilder.isolatedEscape(origin: origin, action: "cannot be returned")
                }
            }
            if ctx.lastExprContainsLocalAccess && isInvocationType(exprType) {
                throw LilaCompileError.pointerError("invocation containing local access cannot escape function via 'return'"
                )
            }
            if isInferringRet {
                if exprType.pointerKind?.isLocal == true || containsLocalType(exprType, ctx: ctx) {
                    throw LilaCompileError.pointerError("local access '\(exprType.descriptionName)' cannot escape closure via 'return'"
                    )
                }
                let (finalExpr, finalRetType, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: expr,
                    loweredValue: checkedExpr,
                    inferredType: exprType,
                    targetType: exprType,
                    isMutableBinding: false,
                    contextDesc: "return statement",
                    ctx: &ctx
                )
                ctx.closureInferredReturnTypes?.append(finalRetType)
                recordVariableEscape(expr, type: exprType, context: "return statement", ctx: &ctx)
                recordEarlyExitUnexaminedResults(
                    minScopeDepth: ctx.callable.scopeDepth ?? 1,
                    excludingReturnedExpr: expr,
                    ctx: ctx
                )
                return .returnStmt(finalExpr)
            }
            let hasLifetime = (ctx.callable.lifetime != nil)
            let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: expr,
                loweredValue: checkedExpr,
                inferredType: exprType,
                targetType: expectedRet,
                isMutableBinding: false,
                contextDesc: "return statement",
                allowLocalReturn: hasLifetime,
                ctx: &ctx
            )
            if containsLocalType(expectedRet, ctx: ctx) || containsLocalType(exprType, ctx: ctx) {
                var effectiveRetProv = retProvenance
                if let expectedPK = expectedRet.pointerKind, expectedPK.isLocal,
                   !(exprType.pointerKind?.isLocal == true) {
                    let mode: BorrowLockMode = expectedPK.isMutable ? .exclusive : .read
                    if let p = resolveAccessPath(for: expr, ctx: ctx) {
                        effectiveRetProv.inherited = mergeProvenanceRoots(
                            effectiveRetProv.inherited + [ProvenanceRoot(path: p, mode: mode)]
                        )
                    } else if !isImmortalExpr(expr, ctx: ctx) {
                        effectiveRetProv.inherited = mergeProvenanceRoots(
                            effectiveRetProv.inherited + [
                                ProvenanceRoot(path: AccessPath(rootScopeDepth: tempRootDepth, rootName: "<temp>", fields: []), mode: mode)
                            ]
                        )
                    }
                }
                try verifyReturnLifetime(
                    provenance: effectiveRetProv,
                    callableName: LilaDiagnosticFormatting.callableDisplayName(ctx.callable.displayName),
                    allowedSources: ctx.callable.lifetime,
                    paramScopeDepth: ctx.callable.paramScopeDepth ?? (ctx.callable.scopeDepth ?? 1),
                    params: ctx.callable.params,
                    ctx: ctx
                )
            }
            if !hasLifetime || !containsLocalType(exprType, ctx: ctx) {
                recordVariableEscape(expr, type: exprType, context: "return statement", ctx: &ctx)
            }
            recordEarlyExitUnexaminedResults(
                minScopeDepth: ctx.callable.scopeDepth ?? 1,
                excludingReturnedExpr: expr,
                ctx: ctx
            )
            return .returnStmt(finalExpr)
        } else {
            if expectedRet == .inferred {
                ctx.closureInferredReturnTypes?.append(.void)
                recordEarlyExitUnexaminedResults(
                    minScopeDepth: ctx.callable.scopeDepth ?? 1,
                    excludingReturnedExpr: nil,
                    ctx: ctx
                )
                return .returnStmt(nil)
            }
            guard expectedRet == .void else {
                throw LilaCompileError.typeMismatch(expected: expectedRet.descriptionName, actual: "Void")
            }
            if let initState = ctx.flow.initState, let missing = initState.firstUninitializedField() {
                throw LilaCompileError.uninitializedField(type: initState.objectName, field: missing)
            }
            recordEarlyExitUnexaminedResults(
                minScopeDepth: ctx.callable.scopeDepth ?? 1,
                excludingReturnedExpr: nil,
                ctx: ctx
            )
            return .returnStmt(nil)
        }
    }

    private static func recordLoopEarlyExitUnexaminedResults(ctx: CheckContext) {
        guard let minDepth = ctx.flow.currentLoopBodyScopeDepth else { return }
        recordEarlyExitUnexaminedResults(minScopeDepth: minDepth, excludingReturnedExpr: nil, ctx: ctx)
    }

    private static func recordEarlyExitUnexaminedResults(
        minScopeDepth: Int,
        excludingReturnedExpr: LilaExpr?,
        ctx: CheckContext
    ) {
        ctx.program.strictness.checkEarlyExitUnexaminedResults(
            minScopeDepth: minScopeDepth,
            excludingReturnedExpr: excludingReturnedExpr,
            env: ctx.program.env,
            suppress: ctx.callable.isCheckingMonomorphizedCopy
        )
    }

    private static func lowerStructDeinitBody(
        name: String,
        def: CheckedStructDef,
        rawDeinit: [LilaStmt],
        ctx: inout CheckContext
    ) throws -> StructDeinitCheckResult {
        let inheritedAllowedEffects = ctx.callable.allowedEffects
        return try ctx.withSavedState { ctx in
            ctx.resetStatementWhereState()
            ctx.flow.resetForCallable()
            ctx.lastExprProvenance = .empty
            ctx.callable.lifetime = nil
            ctx.callable.strictness = ctx.program.declStrictness[name] ?? ctx.callable.strictness
            ctx.callable.allowedWarnings = (ctx.program.declAllowedWarnings[name] ?? .empty).union(ctx.callable.allowedWarnings)
            if ctx.program.env.stdlibCanonicalNames.contains(name) {
                ctx.callable.isInsideStdlib = true
            }
            let deinitKey = "deinit:\(name)"
            ctx.callable.key = deinitKey
            ctx.callable.syncObjectName = nil
            ctx.callable.isInsideSyncContext = false
            ctx.callable.returnType = .void
            ctx.callable.objectType = nil
            ctx.callable.selfType = .custom(name)
            ctx.callable.selfMode = .deinitializing
            ctx.callable.enclosingLocalSelfContext = false
            ctx.callable.isInStructDeinit = true
            // Struct `deinit` has no annotation syntax; inherit the enclosing
            // declaration context's effect bound (top-level defaults to `.all`).
            ctx.callable.allowedEffects = inheritedAllowedEffects
            ctx.callable.usedEffects = .pure
            ctx.callable.isInComptimeContext = false
            configureStructDeinitIsolatedLinkContext(
                isIsolatedWhere: def.isIsolatedWhereType || (ctx.whereCheckContext?.isInsideIsolatedObject ?? false),
                ctx: &ctx
            )
            ctx.program.env.pushScope()
            defer { ctx.popScope() }
            let fieldScopeIdx = ctx.program.env.scopes.count - 1
            ctx.callable.structDeinitFieldScopeDepth = fieldScopeIdx
            ctx.callable.structDeinitFields = Set(def.fields.map(\.name))
            for field in def.fields {
                let origin: IsolationOrigin? = isCopyableAndPointerFree(field.type, ctx: ctx)
                    ? nil
                    : IsolationOrigin(objectName: name, fieldName: field.name, pathDescription: field.name)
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

    static func checkFuncDeclStmt(
        visibility vis: LilaVisibility,
        isComptime: Bool,
        name: String,
        body: [LilaStmt],
        whereDecls: [LilaStmt],
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        let scopeIdx = ctx.program.env.scopes.count - 1
        guard var sig = ctx.program.env.scopes[scopeIdx].functions[name] else {
            throw LilaCompileError.undefinedFunction(name)
        }
        let enclosingAdaptsBase = ctx.callable.isAdaptsScope ? ctx.callable.adaptsBaseEffects : nil
        if let base = enclosingAdaptsBase,
           scopeIdx > 0,
           sig.typeParams.isEmpty,
           !isComptime,
           !sig.annotations.hasExplicitEffectAnnotation {
            let inheritedAnnotations = LilaAnnotations(
                sideEffects: base,
                lifetime: sig.annotations.lifetime,
                rawNames: sig.annotations.rawNames,
                allowedWarnings: sig.annotations.allowedWarnings
            )
            sig = CheckedFunctionSig(
                annotations: inheritedAnnotations,
                isComptime: sig.isComptime,
                canonicalName: sig.canonicalName,
                callGraphID: sig.callGraphID,
                typeParams: sig.typeParams,
                params: sig.params,
                returnType: sig.returnType,
                isSingleExprBody: sig.isSingleExprBody,
                isUnannotatedWhereHelper: sig.isUnannotatedWhereHelper,
                rawBody: sig.rawBody,
                rawWhereDecls: sig.rawWhereDecls,
                comptimeBody: sig.comptimeBody,
                definingScopeDepth: sig.definingScopeDepth,
                staticOwnerName: sig.staticOwnerName,
                staticOwnerType: sig.staticOwnerType
            )
            ctx.program.env.scopes[scopeIdx].functions[name] = sig
        }
        if scopeIdx > 0 && ctx.whereCaptureGuard == nil && !isComptime {
            ctx.program.strictness.recordNestedNonCapturingFunction(
                name: name,
                level: ctx.callable.strictness,
                suppress: ctx.callable.isCheckingMonomorphizedCopy,
                allowedWarnings: ctx.callable.allowedWarnings.union(sig.annotations.allowedWarnings)
            )
        }
        return try ctx.withSavedState { ctx -> LilaStmt? in
            ctx.resetStatementWhereState()
            ctx.callable.strictness = ctx.program.declStrictness[sig.canonicalName] ?? ctx.callable.strictness
            ctx.callable.allowedWarnings = (ctx.program.declAllowedWarnings[sig.canonicalName] ?? ctx.callable.allowedWarnings).union(sig.annotations.allowedWarnings)
            let fnKey = "func:\(sig.callGraphID)"
            ctx.callable.key = fnKey
            if ctx.callable.isInsideSyncContext {
                ctx.callable.syncObjectName = nil
            }
            let isTopLevelMain = (name == "main" && scopeIdx == 0)
            let defaultEffects: LilaEffectSet = isTopLevelMain ? .all : .unannotatedDefault
            let hadLocalSelf = (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing || ctx.callable.enclosingLocalSelfContext)
            ctx.callable.returnType = sig.returnType
            if ctx.whereCaptureGuard == nil {
                if let owner = sig.staticOwnerName, let ownerType = sig.staticOwnerType {
                    ctx.callable.objectType = owner
                    ctx.callable.selfType = ownerType
                } else {
                    ctx.callable.objectType = nil
                    ctx.callable.selfType = nil
                    ctx.callable.associatedTypes = [:]
                }
            }
            ctx.callable.selfMode = nil
            ctx.callable.enclosingLocalSelfContext = hadLocalSelf
            ctx.flow.resetForCallable()
            ctx.callable.isInStructDeinit = false
            ctx.lastExprProvenance = .empty
            ctx.callable.isInComptimeContext = isComptime
            ctx.callable.isInComptimeBlockOrExpr = false
            ctx.callable.isCheckingComptimeFn = isComptime
            ctx.callable.allowImmediateCompileError = false
            ctx.callable.allowedEffects = isComptime
                ? sig.annotations.effectiveEffects(default: .contained)
                : sig.annotations.effectiveEffects(default: defaultEffects)
            ctx.callable.callerEffectsForReflect = ctx.callable.allowedEffects
            configureAdaptsCallableContext(
                annotations: sig.annotations,
                baseEffects: ctx.callable.allowedEffects,
                collector: nil,
                ctx: &ctx
            )
            try validatePureSignature(params: sig.params, context: sig.canonicalName, isPure: ctx.callable.isPure, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
            ctx.callable.usedEffects = .pure
            ctx.callable.invokedEffectAgnosticRequirement = false
            ctx.callable.violatesPurity = paramsHavePurityViolation(sig.params, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
            let isWhereHelper = (ctx.whereCheckContext != nil)
            if ctx.program.env.stdlibCanonicalNames.contains(sig.canonicalName) {
                ctx.callable.isInsideStdlib = true
            }
            if sig.canonicalName.hasPrefix(LilaStdlibNames.threadsPrefix) {
                ctx.callable.isInsideStdThreadsModule = true
            }
            if sig.canonicalName.hasPrefix(LilaStdlibNames.parallelPipePrefix) {
                ctx.callable.isInsideStdParallelPipeModule = true
            }
            if LilaStdlibNames.isDirectStdParallelSymbol(sig.canonicalName) {
                ctx.callable.isInsideStdParallelModule = true
            }

            ctx.callable.abstractTypespecMethodCalls = []
            let isAbstractComptimeCallable = !sig.typeParams.isEmpty || sig.params.contains(where: \.isComptime)
            if isAbstractComptimeCallable {
                ctx.bindTypeParams(sig.typeParams)
            }
            ctx.callable.lifetime = effectiveLifetimeSources(
                explicit: sig.annotations.lifetime,
                isMethod: false,
                isMutatingMethod: false,
                returnType: sig.returnType,
                env: ctx.program.env,
                activeTypeParams: ctx.callable.activeTypeParams,
                localTypeParams: ctx.callable.localTypeParams
            )
            if ctx.callable.isAdaptsScope { ctx.callable.isCheckingAdaptsDefaultExpression = true }
            try checkCallableParamDefaults(
                params: sig.params,
                displayName: name,
                ctx: &ctx
            )
            ctx.callable.isCheckingAdaptsDefaultExpression = false
            if isAbstractComptimeCallable {
                if containsComptimeControlFlow(body) || containsComptimeControlFlow(whereDecls) {
                    recordAdaptsTemplateSyntaxIfNeeded(
                        templateKey: "func:\(sig.canonicalName)",
                        annotations: sig.annotations,
                        body: body,
                        whereDecls: whereDecls,
                        ctx: ctx
                    )
                    return nil
                }
                ctx.callable.isCheckingAbstractComptimeFunction = sig.params.contains(where: \.isComptime)
                _ = try checkCallableBody(
                    body: body,
                    whereDecls: whereDecls,
                    displayName: name,
                    params: sig.params,
                    returnType: sig.returnType,
                    bindComptimeTypeParams: sig.typeParams,
                    forbidComptimeParamIsolation: true,
                    discardEmittedWhereDecls: true,
                    ctx: &ctx
                )
                if !ctx.callable.abstractTypespecMethodCalls.isEmpty {
                    try sanitizeGenericFunctionTemplate(
                        canonicalName: sig.canonicalName,
                        scopeIdx: scopeIdx,
                        targetCalls: ctx.callable.abstractTypespecMethodCalls,
                        ctx: &ctx
                    )
                }
                finalizeCallableStrictness(
                    name: name,
                    sig: sig,
                    isComptime: isComptime,
                    isTopLevelMain: isTopLevelMain,
                    isWhereHelper: isWhereHelper,
                    ctx: ctx
                )
                return nil
            }

            let (loweredBody, _) = try checkCallableBody(
                body: body,
                whereDecls: whereDecls,
                displayName: name,
                params: sig.params,
                returnType: sig.returnType,
                ctx: &ctx
            )
            finalizeCallableStrictness(
                name: name,
                sig: sig,
                isComptime: isComptime,
                isTopLevelMain: isTopLevelMain,
                isWhereHelper: isWhereHelper,
                ctx: ctx
            )
            if isComptime {
                let storedSig = CheckedFunctionSig(
                    annotations: sig.annotations,
                    isComptime: true,
                    canonicalName: sig.canonicalName,
                    typeParams: sig.typeParams,
                    params: sig.params,
                    returnType: sig.returnType,
                    rawBody: sig.rawBody,
                    rawWhereDecls: sig.rawWhereDecls,
                    comptimeBody: loweredBody,
                    definingScopeDepth: sig.definingScopeDepth
                )
                ctx.program.env.comptimeFunctions[sig.canonicalName] = storedSig
                return nil
            }
            let erasedParams = sig.params.map {
                LilaParam(name: $0.name, type: ctx.program.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
            }
            let erasedRet = ctx.program.env.eraseToRuntimeType(sig.returnType)
            let loweredDecl: LilaStmt = .funcDecl(
                visibility: vis,
                annotations: sig.annotations,
                isComptime: false,
                name: sig.canonicalName,
                typeParams: [],
                params: erasedParams,
                returnType: erasedRet,
                isSingleExprBody: sig.isSingleExprBody,
                body: loweredBody,
                whereDecls: []
            )
            if scopeIdx == 0 {
                ctx.program.loweredFuncDeclsByCanonical[sig.canonicalName] = loweredDecl
            }
            return loweredDecl
        }
    }


    private static func finalizeCallableStrictness(
        name: String,
        sig: CheckedFunctionSig,
        isComptime: Bool,
        isTopLevelMain: Bool,
        isWhereHelper: Bool,
        ctx: CheckContext
    ) {
        if sig.isUnannotatedWhereHelper && !ctx.callable.isCheckingMonomorphizedCopy {
            ctx.program.unannotatedWhereHelperUsage[sig.callGraphID] = UnannotatedWhereHelperUsage(
                usedEffects: ctx.callable.usedEffects,
                violatesPurity: ctx.callable.violatesPurity,
                invokedEffectAgnosticRequirement: ctx.callable.invokedEffectAgnosticRequirement
            )
        }
        let isHiddenDefaultHelper = ctx.program.env.typespecDefaultHelpers[name] != nil
        ctx.program.strictness.checkCallableSideEffectStrictness(
            name: name,
            annotations: sig.annotations,
            usedEffects: ctx.callable.usedEffects,
            violatesPurity: ctx.callable.violatesPurity,
            isSingleExprBody: sig.isSingleExprBody,
            isExempt: isComptime || isTopLevelMain || isWhereHelper || isHiddenDefaultHelper,
            level: ctx.callable.strictness,
            suppress: ctx.callable.isCheckingMonomorphizedCopy || isHiddenDefaultHelper,
            suppressBroadWarning: ctx.callable.invokedEffectAgnosticRequirement,
            allowedWarnings: ctx.callable.allowedWarnings
        )
        ctx.program.strictness.checkAdaptsOperationWarning(
            annotations: sig.annotations,
            sawAdaptingOperation: ctx.callable.sawAdaptingOperation,
            level: ctx.callable.strictness,
            suppress: ctx.callable.isCheckingMonomorphizedCopy,
            allowedWarnings: ctx.callable.allowedWarnings
        )
    }

    /// Generated unboxed invocation values are synthesized as local callable
    /// structs named `__LilaInvocation#...` (see `synthesizeUnboxedInvocationStruct`).
    static let syntheticUnboxedInvocationBaseName = "__LilaInvocation"

    static func isInvocationType(_ type: LilaType) -> Bool {
        switch type {
        case .pointer(_, .invocation):
            return true
        case .custom(let name):
            return name.hasPrefix(syntheticUnboxedInvocationBaseName)
        default:
            return false
        }
    }

    /// Preserves pointer qualifiers that carry distinct expression-lowering semantics
    /// (`mut T`, `single const ptr Invocation<R>`, `single const ptr (P...) -> R`, `view (P...) -> R`).
    static func expectedExprHint(for targetType: LilaType) -> LilaType {
        if targetType.pointerKind == .local(isMutable: true) {
            return targetType
        }
        if case .pointer(.single(isMutable: false), .invocation) = targetType {
            return targetType
        }
        if case .pointer(.single(isMutable: false), .erasedClosure) = targetType {
            return targetType
        }
        if case .pointer(.local(isMutable: false), .erasedClosure) = targetType {
            return targetType
        }
        return targetType.pointeeType ?? targetType
    }

    /// Enforces §3.3 / §4.2 erased-capture deinit ceiling: every captured field must satisfy
    /// `deinitEffects(field) <= boxEffects`, and `satisfiesPureDeinit(field)` when `boxEffects.isPure`.
    static func validateErasedBoxDeinitCeiling(
        fieldTypes: [LilaType],
        boxEffects: LilaEffectSet,
        boxDesc: String,
        ctx: CheckContext
    ) throws {
        for fieldType in fieldTypes {
            if boxEffects.isPure && !satisfiesPureDeinit(fieldType, ctx: ctx) {
                throw LilaCompileError.pureViolation(
                    reason: "cannot box value of type '\(formatUserCallableType(fieldType, env: ctx.program.env))' with non-Pure 'deinit' into '@effects(Pure) \(boxDesc)'"
                )
            }
            let dEff = deinitEffects(of: fieldType, ctx: ctx)
            if !dEff.isSubset(of: boxEffects) {
                let forbidden = dEff.subtracting(boxEffects)
                throw LilaCompileError.sideEffectNotPermitted(
                    operation: "boxing value with 'deinit' effects [\(forbidden.names.joined(separator: ", "))] into '\(boxDesc)'",
                    required: dEff.names.joined(separator: ", "),
                    allowed: boxEffects.names.joined(separator: ", ")
                )
            }
        }
    }

    static func formatUserCallableType(_ type: LilaType, env: LilaTypeEnv) -> String {
        if let info = unboxedCallableInfo(for: type, env: env) {
            let params = info.params.map { param -> String in
                let prefix = param.isTake ? "take " : ""
                return prefix + formatUserCallableType(param.type, env: env)
            }.joined(separator: ", ")
            let ret = formatUserCallableType(info.returnType, env: env)
            return "\(info.tier.displayName)(\(params)) -> \(ret)"
        }
        return type.descriptionName
    }

    static func checkNoLocalInvocationEscape(_ rawExpr: LilaExpr, context: String, ctx: CheckContext) throws {
        if ctx.lastExprContainsLocalAccess {
            throw LilaCompileError.pointerError("invocation containing local access cannot escape into \(context)"
            )
        }
        let varName: String?
        switch rawExpr {
        case .variable(let n): varName = n
        case .take(.variable(let n)): varName = n
        default: varName = nil
        }
        if let n = varName,
           let binding = ctx.program.env.lookupVariable(n),
           isInvocationType(binding.type),
           binding.containsLocalAccess {
            throw LilaCompileError.pointerError("invocation containing local access cannot escape into \(context)"
            )
        }
    }

    /// Rejects storing an external local borrow into `self` (outside `fn init`) or into a
    /// parameter/`mut` destination whose provenance does not already include the RHS roots.
    static func checkUniversalEscapeGuard(
        dstRoot: AccessPath,
        dstProvenance: TwoComponentProvenance,
        rhsProvenance: TwoComponentProvenance,
        ctx: CheckContext
    ) throws {
        guard !rhsProvenance.isEmpty else { return }
        let isSelfDest = (dstRoot.rootName == "self" && dstRoot.rootScopeDepth < 0)
        if isSelfDest {
            if ctx.callable.selfMode == .initializing { return }
            for root in rhsProvenance.allRoots where !isImmortalAccessPath(root.path, ctx: ctx) {
                if !(root.path.rootName == "self" && root.path.rootScopeDepth < 0) {
                    throw LilaCompileError.pointerError(
                        "cannot store external local borrow depending on '\(root.path.rootName)' into field of 'self'"
                    )
                }
            }
            return
        }
        guard let paramDepth = ctx.callable.paramScopeDepth,
              dstRoot.rootScopeDepth == paramDepth,
              ctx.callable.paramNames.contains(dstRoot.rootName) else {
            return
        }
        let dstAllRoots = dstProvenance.allRoots
        for root in rhsProvenance.allRoots where !isImmortalAccessPath(root.path, ctx: ctx) {
            let matchesDstSelf = (root.path.rootScopeDepth == dstRoot.rootScopeDepth && root.path.rootName == dstRoot.rootName)
            let matchesDstProv = dstAllRoots.contains { $0.path.rootScopeDepth == root.path.rootScopeDepth && $0.path.rootName == root.path.rootName }
            if !matchesDstSelf && !matchesDstProv {
                throw LilaCompileError.pointerError(
                    "cannot store local borrow depending on '\(root.path.rootName)' into '\(dstRoot.rootName)'"
                )
            }
        }
    }

    /// Validates that a 2-level `mut (single|multiple ptr U)` / `mut (link U)`
    /// borrow targets a mutable *slot* (the pointer handle itself), not the
    /// pointer's pointee. Deep pointee mutability is still checked separately
    /// for member access through the resulting borrow.
    private static func checkMutableSlotBorrowPlace(
        _ target: LilaExpr,
        targetPointee: LilaType,
        ctx: inout CheckContext
    ) throws {
        switch target {
        case .variable(let name):
            guard let (binding, depth) = ctx.program.env.lookupVariableWithDepth(name) else {
                throw LilaCompileError.undefinedVariable(name)
            }
            try checkWhereCaptureAllowed(name: name, depth: depth, ctx: ctx)
            if let callableDepth = ctx.callable.scopeDepth, depth > 0 && depth < callableDepth {
                throw LilaCompileError.closureError(
                    "'\(name)' is used in the closure or nested function but not in its capture list"
                )
            }
            if ctx.closureCapturedVarNames.contains(name) {
                if ctx.isCheckingUnboxedClosureBody && ctx.closureMutableCaptureNames.contains(name) {
                    ctx.closureMutatedCaptureNames.insert(name)
                } else if ctx.closureCopyCaptureNames.contains(name) {
                    throw LilaCompileError.closureError(
                        "cannot mutate copy-captured variable '\(name)'; use '[var \(name)]' or '[var alias := ...]' to own a mutable copy"
                    )
                } else {
                    throw LilaCompileError.closureError(
                        "cannot mutate captured value '\(name)'; use '[var \(name)]' or '[mut \(name)]'"
                    )
                }
            }
            if ctx.flow.movedVariables.contains(VarKey(scopeDepth: depth, name: name)) {
                throw LilaCompileError.pointerError("use of moved variable '\(name)' after 'take'")
            }
            let isMutableMutBorrow: Bool = {
                if case .pointer(.local(isMutable: true), _) = binding.type { return true }
                return false
            }()
            guard binding.isMutable || isMutableMutBorrow else {
                throw LilaCompileError.cannotAssignToImmutableVariable(name)
            }
            if depth == 0 {
                try checkGlobalWritePath(.variable(name), access: .write, ctx: &ctx)
            } else {
                try checkVariableAccessEffects(name: name, depth: depth, binding: binding, access: .write, ctx: &ctx)
            }
            return
        case .selfRef:
            guard let selfMode = ctx.callable.selfMode, let selfType = ctx.callable.selfType else {
                throw LilaCompileError.selfOutsideObject
            }
            guard selfMode != .readOnly else {
                throw LilaCompileError.mutatingInNonMutatingMethod(member: "mut")
            }
            if selfMode != .initializing {
                ctx.callable.violatesPurity = true
                if ctx.callable.isPure {
                    throw LilaCompileError.pureViolation(reason: "pure function cannot mutate 'self' field 'mut'")
                }
            }
            if selfMode == .mutating {
                ctx.callable.methodMutatedSelf = true
            }
            _ = selfType
            return
        case .memberAccess(let inner, let member):
            let baseInfo = try checkMutableLValue(inner, operation: .fieldAssignment(member), ctx: &ctx)
            if let structDef = try lookupCheckedStruct(for: baseInfo.type, ctx: &ctx) {
                guard structDef.fields.contains(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: baseInfo.type.descriptionName, member: member)
                }
                return
            }
            if let objDef = try lookupCheckedObject(for: baseInfo.type, ctx: &ctx) {
                guard let fieldDef = objDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: baseInfo.type.descriptionName, member: member)
                }
                let isLiteralSelf: Bool
                if case .selfRef = inner { isLiteralSelf = true } else { isLiteralSelf = false }
                if fieldDef.visibility == .isolated {
                    if !isLiteralSelf || ctx.callable.objectType != objDef.name {
                        throw isolatedFieldAccessError(target: inner, objName: objDef.name, fieldName: member, ctx: ctx)
                    }
                } else if fieldDef.visibility == .private && ctx.callable.objectType != objDef.name {
                    throw LilaCompileError.inaccessibleMember(type: baseInfo.type.descriptionName, member: member)
                }
                guard fieldDef.isMutable || baseInfo.canAssignLetField else {
                    throw LilaCompileError.cannotAssignToImmutableField(type: baseInfo.type.descriptionName, field: member)
                }
                return
            }
            if case .tuple = baseInfo.type {
                _ = try tupleElementType(baseInfo.type, member: member)
                return
            }
            throw LilaCompileError.typeMismatch(expected: "struct or object", actual: baseInfo.type.descriptionName)
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .numericConvert, .string, .boolean, .unary, .binary, .call, .genericCall,
             .methodCall, .genericMethodCall, .qualifiedGenericCall, .callValue, .functionRef, .methodReference, .qualifiedVariant, .variantCandidates,
             .constructUnion, .arrayLiteral, .unopenedArrayLiteral, .tupleLiteral,
             .subscriptAccess, .rangeExpr, .rangeSlice, .intrinsicCall,
             .constructBuffer, .constructObjectDirect, .comptimeExpr, .compileError,
             .reflectCall, .take, .mutBorrow, .allocPointer, .convertPointer,
             .invocation, .createInvocation, .tryExpr, .closureExpr,
             .loweredClosure, .optionalTake, .interpolatedString:
            // Non-addressable expressions (e.g. `arr.atMut(0)` whose type is
            // already `mut (ptr U)`) are validated by the expression/type checks
            // that follow and by borrow-lock checking on their root path.
            if let exprType = try? checkExpr(target, expectedType: nil, ctx: &ctx).1,
               case .pointer(.local(isMutable: true), let pointee) = exprType,
               pointee == targetPointee {
                return
            }
            throw LilaCompileError.pointerError(
                "mutable borrow of '\(targetPointee.descriptionName)' requires a mutable place or an existing 'mut' borrow"
            )
        }
    }

    static func checkMutBorrowAlias(
        inner: LilaExpr,
        targetType: LilaType?,
        varName: String,
        ctx: inout CheckContext
    ) throws -> (loweredVal: LilaExpr, targetType: LilaType, provenance: TwoComponentProvenance, isolation: IsolationOrigin?) {
        let explicitPointee: LilaType?
        if let targetType {
            guard case .pointer(.local(isMutable: true), let tp) = targetType else {
                throw LilaCompileError.pointerError(
                    "'mut' borrow initializer for '\(varName)' requires explicit 'let \(varName): mut T' annotation"
                )
            }
            explicitPointee = tp
        } else {
            explicitPointee = nil
        }
        if case .subscriptAccess = inner {
            throw LilaCompileError.pointerError(
                "'mut' cannot borrow an array element via indexing 'a[i]'; use 'a.atMut(i)' instead"
            )
        }
        if case .selfRef = inner, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
            throw LilaCompileError.pointerError(
                "'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
            )
        }
        if let targetPointee = explicitPointee, targetPointee.isPointer {
            try checkMutableSlotBorrowPlace(inner, targetPointee: targetPointee, ctx: &ctx)
        } else {
            _ = try checkMutableLValue(inner, operation: .mutatingMethod("mut"), ctx: &ctx)
        }
        ctx.lastExprProvenance = .empty
        ctx.lastExprDerivedThroughLink = false
        let (checkedInner, innerType, innerIso) = try checkExprFull(inner, expectedType: nil, ctx: &ctx)
        let resolvedPointee: LilaType
        let resolvedTargetType: LilaType
        if let explicitPointee, let targetType {
            resolvedPointee = explicitPointee
            resolvedTargetType = targetType
        } else if case .pointer(let innerPK, let innerPointee) = innerType, innerPK.isMutable {
            resolvedPointee = innerPointee
            resolvedTargetType = .pointer(.local(isMutable: true), innerPointee)
        } else {
            resolvedPointee = innerType
            resolvedTargetType = .pointer(.local(isMutable: true), innerType)
        }
        var prov = ctx.lastExprProvenance
        let innerDerivedThroughLink = ctx.lastExprDerivedThroughLink
            || (innerType.pointerKind?.isLink == true)
            || (pathTraversesLinkPtr(inner, ctx: ctx) != nil)
        let lockPath = borrowLockPath(for: inner, exprType: innerType, isDirectSlotBorrow: resolvedPointee.isPointer, ctx: ctx)
        if let path = lockPath {
            try checkBorrowLocks(accessing: path, through: inner, isWrite: true, ctx: ctx)
            if ctx.flow.iteratedPaths.contains(where: { $0.overlaps(path) }) {
                throw LilaCompileError.pointerError(
                    "cannot mutably borrow '\(varName)' while iterating over its source in 'for..in'"
                )
            }
        }
        if let syncHit = containsSyncPtr(innerType, ctx: ctx) {
            throw LilaCompileError.pointerError(
                "cannot create 'mut' borrow of type containing '\(syncHit)'"
            )
        }
        if innerType != resolvedPointee {
            guard case .pointer(let innerPK, let innerPointee) = innerType,
                  innerPK.isMutable,
                  innerPointee == resolvedPointee else {
                throw LilaCompileError.typeMismatch(
                    expected: resolvedTargetType.descriptionName,
                    actual: LilaType.pointer(.local(isMutable: true), innerType).descriptionName
                )
            }
        }
        if let origin = innerIso {
            throw DiagnosticBuilder.isolatedEscape(origin: origin, action: "cannot be bound to 'mut' alias '\(varName)'")
        }
        if let p = lockPath {
            if prov.isEmpty {
                prov.inherited = mergeProvenanceRoots(prov.inherited + [ProvenanceRoot(path: p, mode: .exclusive)])
            } else {
                prov.cursorLocks = mergeProvenanceRoots(prov.cursorLocks + [ProvenanceRoot(path: p, mode: .exclusive)])
            }
        }
        ctx.lastExprDerivedThroughLink = innerDerivedThroughLink
        return (.mutBorrow(checkedInner), resolvedTargetType, prov, nil)
    }

    static func checkOptionalTake(
        targetExpr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType) {
        try PureReadConditionValidator.forbidTake(ctx: ctx)
        if case .subscriptAccess = targetExpr {
            throw LilaCompileError.pointerError(
                "'take' cannot extract from array indexing 'a[i]'; store in a local 'var' slot or object field instead"
            )
        }
        if case .selfRef = targetExpr {
            if ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing {
                throw LilaCompileError.pointerError(
                    "'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")' via 'take'"
                )
            }
            throw LilaCompileError.pointerError("'take' cannot extract from 'self'")
        }
        if ctx.callable.isPure && hasExternalMutableProvenance(targetExpr, ctx: ctx) {
            throw LilaCompileError.pureViolation(reason: "pure function cannot extract external state via destructive 'take'")
        }

        ctx.lastExprProvenance = .empty
        let (checkedTarget, targetType, _) = try checkExprFull(targetExpr, expectedType: nil, ctx: &ctx)
        if case .pointer(let pk, let inner) = targetType, pk.isLocal && pk.isMutable,
           case .pointer(.single, _) = inner {
            throw LilaCompileError.pointerError(
                "'take' cannot extract from '\(targetType.descriptionName)'; wrap the slot in 'Optional<single \(inner.pointerKind?.isMutable == true ? "mut" : "const") ptr ...>' instead"
            )
        }

        let optType: LilaType
        if case .pointer(let pk, let inner) = targetType, pk.isLocal && pk.isMutable,
           optionalNonCopyableEscapablePayload(inner, ctx: ctx) != nil {
            optType = inner
        } else if optionalNonCopyableEscapablePayload(targetType, ctx: ctx) != nil {
            optType = targetType
        } else if isAddressablePath(targetExpr, ctx: ctx) {
            if case .memberAccess = targetExpr {
                throw LilaCompileError.pointerError(
                    "partial move via 'take' is forbidden on non-Optional field of type '\(targetType.descriptionName)'"
                )
            }
            if case .tupleLiteral = targetExpr {
                throw LilaCompileError.pointerError(
                    "partial move via 'take' is forbidden on tuple element of type '\(targetType.descriptionName)'"
                )
            }
            throw LilaCompileError.pointerError(
                "'take' applies only to non-copyable values, generic type parameters, or mutable 'Optional<T>' places (where T is !Copyable & Escapable), found '\(targetType.descriptionName)'"
            )
        } else {
            throw LilaCompileError.pointerError(
                "'take' applies only to non-copyable values, generic type parameters, or mutable 'Optional<T>' places (where T is !Copyable & Escapable), found '\(targetType.descriptionName)'"
            )
        }

        _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod("take"), ctx: &ctx)

        if let linkHit = pathTraversesLinkPtr(targetExpr, ctx: ctx) {
            throw LilaCompileError.pointerError(
                "destructive 'take' is forbidden on paths traversing internally aliased '\(linkHit)'"
            )
        }
        if let recvPath = resolveAccessPath(for: targetExpr, ctx: ctx) {
            try checkBorrowLocks(accessing: recvPath, through: targetExpr, isWrite: true, ctx: ctx)
            if ctx.flow.iteratedPaths.contains(where: { $0.overlaps(recvPath) }) {
                throw LilaCompileError.pointerError(
                    "cannot extract from 'Optional' via 'take' while iterating over it in 'for..in'"
                )
            }
        }
        ctx.lastExprProvenance = .empty
        return (.optionalTake(target: checkedTarget, unionType: optType), optType)
    }

    private struct VarBindingInitialization {
        let loweredValue: LilaExpr
        let finalType: LilaType
        let localOrigin: AccessPath?
        let provenance: TwoComponentProvenance
        let isolation: IsolationOrigin?
        let invocationOrigin: InvocationOrigin?
        let containsLocalAccess: Bool
        let isAbstractComptimeInvocation: Bool
        let derivedThroughLink: Bool
    }

    private static func checkMutBorrowBinding(
        name: String,
        innerExpr: LilaExpr,
        resolvedAnnotation: LilaType?,
        scopeIdx: Int,
        ctx: inout CheckContext
    ) throws -> VarBindingInitialization {
        let loweredVal: LilaExpr
        let finalType: LilaType
        let localOrigin: AccessPath?
        let valProvenance: TwoComponentProvenance
        let valIsolation: IsolationOrigin?
        let valInvOrigin: InvocationOrigin?
        let valContainsLocal: Bool
        let valIsAbstractComptime: Bool
        let valDerivedThroughLink: Bool
        guard let mutTargetType = resolvedAnnotation, mutTargetType.pointerKind == .local(isMutable: true) else {
            throw LilaCompileError.pointerError(
                "'mut' borrow initializer for '\(name)' requires explicit 'let \(name): mut T' annotation"
            )
        }
        if scopeIdx == 0 {
            throw LilaCompileError.pointerError("local borrow '\(name)' cannot be stored in a global variable")
        }
        let mutRes = try checkMutBorrowAlias(
            inner: innerExpr,
            targetType: mutTargetType,
            varName: name,
            ctx: &ctx
        )
        loweredVal = mutRes.loweredVal
        finalType = mutRes.targetType
        valDerivedThroughLink = ctx.lastExprDerivedThroughLink
        localOrigin = borrowLockPath(
            for: innerExpr,
            exprType: mutTargetType.pointeeType ?? mutTargetType,
            isDirectSlotBorrow: mutTargetType.pointeeType?.isPointer == true,
            ctx: ctx
        ) ?? resolveAccessPath(for: innerExpr, ctx: ctx)
        valProvenance = mutRes.provenance
        valIsolation = mutRes.isolation
        valInvOrigin = nil
        valContainsLocal = true
        valIsAbstractComptime = false
        return VarBindingInitialization(
            loweredValue: loweredVal,
            finalType: finalType,
            localOrigin: localOrigin,
            provenance: valProvenance,
            isolation: valIsolation,
            invocationOrigin: valInvOrigin,
            containsLocalAccess: valContainsLocal,
            isAbstractComptimeInvocation: valIsAbstractComptime,
            derivedThroughLink: valDerivedThroughLink
        )
    }

    private static func checkInitializedVarBinding(
        name: String,
        valueExpr: LilaExpr,
        resolvedAnnotation: LilaType?,
        isMutable: Bool,
        scopeIdx: Int,
        ctx: inout CheckContext
    ) throws -> VarBindingInitialization {
        let loweredVal: LilaExpr
        let finalType: LilaType
        let localOrigin: AccessPath?
        var valProvenance: TwoComponentProvenance
        let valIsolation: IsolationOrigin?
        let valInvOrigin: InvocationOrigin?
        let valContainsLocal: Bool
        let valIsAbstractComptime: Bool
        let valDerivedThroughLink: Bool
        let expectedExprType: LilaType? = resolvedAnnotation.map { expectedExprHint(for: $0) }
        ctx.lastExprProvenance = .empty
        ctx.lastExprDerivedThroughLink = false
        let (checkedVal, inferredType, checkedIso) = try checkExprFull(valueExpr, expectedType: expectedExprType, ctx: &ctx)
        valProvenance = ctx.lastExprProvenance
        valIsolation = checkedIso
        valDerivedThroughLink = ctx.lastExprDerivedThroughLink
            || (inferredType.pointerKind?.isLink == true)
            || (pathTraversesLinkPtr(valueExpr, ctx: ctx) != nil)
        let valIsInv = isInvocationType(inferredType)
        valInvOrigin = valIsInv ? ctx.lastExprInvocationOrigin : nil
        valContainsLocal = valIsInv ? ctx.lastExprContainsLocalAccess : false
        valIsAbstractComptime = valIsInv ? ctx.lastExprIsAbstractComptimeInvocation : false
        if resolvedAnnotation?.pointerKind == .local(isMutable: true),
           inferredType.pointerKind != .local(isMutable: true) {
            throw LilaCompileError.pointerError(
                "initializing 'let \(name): mut ...' requires 'mut <place>' or a temporary 'mut' borrow on the right-hand side"
            )
        }
        if scopeIdx == 0 && valContainsLocal {
            throw LilaCompileError.pointerError("invocation containing local access cannot be stored in global variable '\(name)'"
            )
        }
        if scopeIdx == 0 && (containsLocalType(inferredType, ctx: ctx) || !valProvenance.isEmpty) {
            throw LilaCompileError.pointerError("local view '\(inferredType.descriptionName)' cannot be stored in global variable '\(name)'"
            )
        }
        if case .selfRef = valueExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
            throw DiagnosticBuilder.selfCannotEscape(selfMode: ctx.callable.selfMode)
        }
        if let origin = valIsolation, scopeIdx == 0 {
            throw DiagnosticBuilder.isolatedEscape(origin: origin, action: "cannot be stored in global variable '\(name)'")
        }
        let (transferredVal, transferredType, transferredOrigin) = try checkAndLowerPointerValueTransfer(
            rawValueExpr: valueExpr,
            loweredValue: checkedVal,
            inferredType: inferredType,
            targetType: resolvedAnnotation,
            isMutableBinding: isMutable,
            contextDesc: "variable '\(name)'",
            ctx: &ctx
        )
        loweredVal = transferredVal
        finalType = transferredType
        localOrigin = transferredOrigin
        if finalType.pointerKind?.isLocal == true || containsLocalType(finalType, ctx: ctx) {
            let dependsOnTemporary = valProvenance.inherited.contains { $0.path.rootScopeDepth == tempRootDepth }
                || valProvenance.cursorLocks.contains { $0.path.rootScopeDepth == tempRootDepth }
            if dependsOnTemporary {
                throw LilaCompileError.pointerError(
                    "cannot bind local view '\(name)' to a result derived from a temporary value; use the call result directly or bind the owner to a local variable first"
                )
            }
        }
        if let pk = finalType.pointerKind, pk.isLocal {
            let isDirectSlot = finalType.pointeeType?.isPointer == true
            if let originPath = borrowLockPath(for: valueExpr, exprType: inferredType, isDirectSlotBorrow: isDirectSlot, ctx: ctx) ?? localOrigin {
                if valProvenance.isEmpty {
                    valProvenance.inherited = mergeProvenanceRoots(
                        valProvenance.inherited + [ProvenanceRoot(path: originPath, mode: pk.isMutable ? .exclusive : .read)]
                    )
                } else if pk.isMutable {
                    valProvenance.cursorLocks = mergeProvenanceRoots(
                        valProvenance.cursorLocks + [ProvenanceRoot(path: originPath, mode: .exclusive)]
                    )
                }
            }
        }
        if let origin = valIsolation {
            let isAllowedLocalViewAlias = finalType.pointerKind == .local(isMutable: false)
            if !isAllowedLocalViewAlias {
                throw DiagnosticBuilder.isolatedEscape(origin: origin, action: "cannot be stored in variable '\(name)'")
            }
        }
        if resolvedAnnotation == nil {
            if finalType == .void || ctx.program.env.eraseToRuntimeType(finalType) == .void {
                throw LilaCompileError.voidVariable(name)
            }
            try forbidComptimeOnlyTypeAtRuntime(finalType, contextDesc: "variable '\(name)'", allowComptimeOnly: ctx.callable.isInComptimeContext)
        }
        return VarBindingInitialization(
            loweredValue: loweredVal,
            finalType: finalType,
            localOrigin: localOrigin,
            provenance: valProvenance,
            isolation: valIsolation,
            invocationOrigin: valInvOrigin,
            containsLocalAccess: valContainsLocal,
            isAbstractComptimeInvocation: valIsAbstractComptime,
            derivedThroughLink: valDerivedThroughLink
        )
    }

    static func resolveLocalAnnotationType(
        _ rawType: LilaType,
        ctx: CheckContext
    ) throws -> LilaType {
        var provider = CommittedScopeLookup(env: ctx.program.env)
        let options = TypeResolutionOptions(
            typeParamNames: Set(ctx.callable.activeTypeParams.keys),
            assocNames: Set(ctx.callable.associatedTypes.keys),
            boundAssociatedTypes: ctx.callable.associatedTypes,
            allowSelf: true,
            allowUnappliedGeneric: false,
            allowInternalBuffer: ctx.callable.isInsideStdlib
        )
        return try LilaTypeResolver.resolve(rawType, options: options, lookup: &provider)
    }

    static func checkVarBinding(
        name: String,
        rawType: LilaType?,
        valueExpr: LilaExpr,
        isMutable: Bool,
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        let scopeIdx = ctx.program.env.scopes.count - 1
        if LilaType.builtInTypeNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInType(name)
        }
        if LilaType.builtInTypespecNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInTypespec(name)
        }
        if name != "_", ctx.program.env.scopes[scopeIdx].variables[name] != nil {
            throw LilaCompileError.duplicateVariable(name)
        }
        let statementSpan = ctx.currentStatement.flatMap { ctx.syntaxContext?.resolve(stmt: $0) }
        let annotationLabel = isMutable ? "var" : "let"
        let annotationContainer = rawType.flatMap {
            ctx.syntaxContext?.typeUseSpan(label: annotationLabel, type: $0, within: statementSpan)
        } ?? statementSpan
        let resolvedAnnotation: LilaType? = try rawType.map { rawT in
            try withHeaderSpanContext(
                containerSpan: annotationContainer,
                anchorType: rawT,
                ctx: &ctx
            ) { ctx in
                let r = try resolveLocalAnnotationType(rawT, ctx: ctx)
                let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
                let assocResolved = try resolveAssociatedType(selfResolved, ctx: ctx)
                return try substituteType(assocResolved, map: [:], selfType: ctx.callable.selfType, ctx: ctx)
            }
        }
        if let t = resolvedAnnotation {
            try withHeaderSpanContext(
                containerSpan: annotationContainer,
                anchorType: rawType,
                ctx: &ctx
            ) { ctx in
                if t == .void || ctx.program.env.eraseToRuntimeType(t) == .void {
                    throw LilaCompileError.voidVariable(name)
                }
                try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "variable '\(name)'", allowComptimeOnly: ctx.callable.isInComptimeContext)
                try validatePointerType(t, position: .variable(name: name), isTake: false, ctx: ctx)
                try ensureTypeReady(t, ctx: &ctx)
                if let pk = t.pointerKind, pk.isLocal && isMutable {
                    throw LilaCompileError.pointerError(
                        "local '\(pk.isMutable ? "mut" : "view")' borrow alias '\(name)' must be bound with 'let', not 'var'"
                    )
                }
            }
        }

        let trackTopLevelLet = (scopeIdx == 0 && !isMutable)
        let savedUsedEffects = ctx.callable.usedEffects
        let savedSawNonFrozen = ctx.callable.topLevelLetSawNonFrozenOrMutableGlobal
        if trackTopLevelLet {
            ctx.callable.usedEffects = .pure
            ctx.callable.topLevelLetSawNonFrozenOrMutableGlobal = false
        }
        let bindingInit: VarBindingInitialization
        do {
            if case .mutBorrow(let innerExpr) = valueExpr {
                bindingInit = try checkMutBorrowBinding(
                    name: name,
                    innerExpr: innerExpr,
                    resolvedAnnotation: resolvedAnnotation,
                    scopeIdx: scopeIdx,
                    ctx: &ctx
                )
            } else {
                bindingInit = try checkInitializedVarBinding(
                    name: name,
                    valueExpr: valueExpr,
                    resolvedAnnotation: resolvedAnnotation,
                    isMutable: isMutable,
                    scopeIdx: scopeIdx,
                    ctx: &ctx
                )
            }
        } catch {
            if trackTopLevelLet {
                ctx.callable.usedEffects = savedUsedEffects
                ctx.callable.topLevelLetSawNonFrozenOrMutableGlobal = savedSawNonFrozen
            }
            throw error
        }
        let topLevelLetUsedEffects = ctx.callable.usedEffects
        let topLevelLetSawNonFrozen = ctx.callable.topLevelLetSawNonFrozenOrMutableGlobal
        if trackTopLevelLet {
            ctx.callable.usedEffects = savedUsedEffects.union(topLevelLetUsedEffects)
            ctx.callable.topLevelLetSawNonFrozenOrMutableGlobal = savedSawNonFrozen
        }
        let loweredVal = bindingInit.loweredValue
        let finalType = bindingInit.finalType
        let localOrigin = bindingInit.localOrigin
        let valProvenance = bindingInit.provenance
        let valIsolation = bindingInit.isolation
        let valInvOrigin = bindingInit.invocationOrigin
        let valContainsLocal = bindingInit.containsLocalAccess
        let valIsAbstractComptime = bindingInit.isAbstractComptimeInvocation
        let valDerivedThroughLink = bindingInit.derivedThroughLink
        if scopeIdx == 0 {
            recordVariableEscape(valueExpr, type: finalType, context: "global variable '\(name)'", ctx: &ctx)
        } else {
            ctx.program.pendingLocalDeinitChecks.append((
                key: VarKey(scopeDepth: scopeIdx, name: name),
                type: finalType,
                context: "local variable '\(name)'"
            ))
        }

        let storedInvOrigin: InvocationOrigin? = isInvocationType(finalType)
            ? (valInvOrigin ?? .unknown(reason: "expression is not a statically known invocation"))
            : nil
        if name == "_" {
            if LilaStrictnessTracker.isResultType(finalType) {
                ctx.program.strictness.recordExplicitResultDiscard(
                    bindingName: "_",
                    level: ctx.callable.strictness,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
            }
        } else {
            let isWhereComptimeConst = (ctx.whereCheckContext != nil && !isMutable)
            let isCapturing = isCapturingClosureExpr(loweredVal, ctx: ctx)
            ctx.program.env.scopes[scopeIdx].variables[name] = CheckedVarBinding(
                type: finalType,
                isMutable: isMutable,
                localOrigin: localOrigin,
                localProvenance: valProvenance,
                isolationOrigin: valIsolation,
                invocationOrigin: storedInvOrigin,
                containsLocalAccess: valContainsLocal,
                derivedThroughLink: valDerivedThroughLink,
                isAbstractComptimeInvocation: valIsAbstractComptime,
                isWhereComptimeConst: isWhereComptimeConst,
                isCapturingClosure: isCapturing
            )
            let keepLocalCompositeLockOnMove = !isInvocationType(finalType)
                && containsLocalType(finalType, ctx: ctx)
                && isNonCopyable(finalType, ctx: ctx)
            BorrowLockValidator.recordLock(
                ownerScopeDepth: scopeIdx,
                ownerVarName: name,
                provenance: valProvenance,
                keepOnMove: keepLocalCompositeLockOnMove,
                ctx: &ctx
            )
            if case .intrinsicCall(let intrName, _, _) = loweredVal,
               (intrName == "__bufTake" || intrName == "__pipeArrayTakeAt" || intrName == "__parallelArrayTakeAt") {
                ctx.flow.bufTakeVariables.insert(VarKey(scopeDepth: scopeIdx, name: name))
            }
            if let origin = valIsolation {
                ctx.flow.isolatedVariables[VarKey(scopeDepth: scopeIdx, name: name)] = origin
            }
            let isModuleConst: Bool
            if scopeIdx == 0,
               let tree = ctx.program.env.moduleTree,
               let info = ctx.program.env.symbolIndex?.visibility(forCanonical: name) ?? tree.declVisibilityMap[name] {
                isModuleConst = (info.ownerModule != tree.entryModuleID)
            } else {
                isModuleConst = (scopeIdx == 0 && name.contains("$"))
            }
            if !isModuleConst {
                ctx.program.strictness.registerLocal(
                    scopeDepth: scopeIdx,
                    name: name,
                    isMutable: isMutable,
                    isEntryGlobal: (scopeIdx == 0),
                    type: finalType,
                    level: ctx.callable.strictness,
                    trackUnexaminedResult: (scopeIdx > 0),
                    allowedWarnings: ctx.callable.allowedWarnings
                )
            }
        }
        let erasedType = ctx.program.env.eraseToRuntimeType(finalType)
        let loweredDecl: LilaStmt = isMutable
            ? .varDecl(name: name, type: erasedType, value: loweredVal)
            : .letDecl(name: name, type: erasedType, value: loweredVal)
        if name != "_" {
            if trackTopLevelLet {
                let isFrozen = isFrozenType(finalType, ctx: ctx)
                let disallowed = topLevelLetUsedEffects.ambientOnly
                let evaluable = isFrozen && !topLevelLetSawNonFrozen && !disallowed.hasAmbientEffects
                ctx.program.topLevelLetComptimeInfo[name] = TopLevelLetComptimeInfo(
                    isComptimeEvaluable: evaluable,
                    disallowedEffects: disallowed,
                    loweredDecl: evaluable ? loweredDecl : nil
                )
            } else if ctx.whereCheckContext != nil && !isMutable {
                ctx.program.whereLetComptimeDecls[name] = loweredDecl
            }
        }
        return loweredDecl
    }

    // MARK: Mutability Verification

    static func pathTraversesLinkPtr(_ expr: LilaExpr, ctx: CheckContext) -> String? {
        var curr = expr
        while true {
            let innerExpr: LilaExpr
            switch curr {
            case .memberAccess(let base, _), .subscriptAccess(let base, _), .rangeSlice(let base, _, _, _):
                innerExpr = base
            case .variable(let name):
                if let binding = ctx.program.env.lookupVariable(name), binding.derivedThroughLink {
                    return binding.type.descriptionName
                }
                return nil
            default:
                return nil
            }
            var probeCtx = ctx
            if let (_, baseType) = try? checkExpr(innerExpr, expectedType: nil, ctx: &probeCtx) {
                if case .pointer(let pk, let pt) = baseType {
                    if pk.isLink {
                        return baseType.descriptionName
                    }
                    if pk.isLocal, case .pointer(let innerK, _) = pt, innerK.isLink {
                        return baseType.descriptionName
                    }
                }
            }
            curr = innerExpr
        }
    }

    enum LValueOperation {
        case fieldAssignment(String)
        case mutatingMethod(String)

        var memberName: String {
            switch self {
            case .fieldAssignment(let name), .mutatingMethod(let name):
                return name
            }
        }
    }

    static func checkMutableLValue(
        _ target: LilaExpr,
        operation: LValueOperation,
        ctx: inout CheckContext
    ) throws -> LValueInfo {
        switch target {
        case .selfRef:
            return try checkMutableSelfLValue(operation: operation, ctx: &ctx)

        case .variable(let name):
            return try checkMutableVariableLValue(name: name, target: target, operation: operation, ctx: &ctx)

        case .memberAccess(let innerTarget, let member):
            return try checkMutableMemberLValue(
                target: target,
                innerTarget: innerTarget,
                member: member,
                operation: operation,
                ctx: &ctx
            )

        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .numericConvert, .string, .boolean, .unary, .binary, .call, .genericCall,
             .methodCall, .genericMethodCall, .qualifiedGenericCall, .callValue, .functionRef, .methodReference, .qualifiedVariant, .variantCandidates, .constructUnion,
             .arrayLiteral, .unopenedArrayLiteral, .tupleLiteral, .subscriptAccess, .rangeExpr, .rangeSlice, .intrinsicCall,
             .constructBuffer, .constructObjectDirect, .comptimeExpr, .compileError, .reflectCall, .take,
             .mutBorrow, .allocPointer, .convertPointer, .invocation, .createInvocation, .tryExpr,
             .closureExpr, .loweredClosure, .optionalTake, .interpolatedString:
            return try checkMutableTemporaryLValue(target: target, operation: operation, ctx: &ctx)
        }
    }

    private static func checkMutableSelfLValue(
        operation: LValueOperation,
        ctx: inout CheckContext
    ) throws -> LValueInfo {
        if ctx.callable.selfMode == nil {
            if ctx.closureCapturedPaths[["self"]] != nil {
                throw LilaCompileError.closureError(
                    "cannot mutate captured value 'self'; closures in v1 may only mutate through an owned 'single mut ptr'"
                )
            }
            if ctx.callable.enclosingLocalSelfContext {
                throw LilaCompileError.pointerError("nested function cannot capture 'self' from 'init' or 'deinit'"
                )
            }
            if ctx.callable.scopeDepth != nil && ctx.callable.selfType != nil {
                throw LilaCompileError.closureError(
                    "'self' is used in the closure or nested function but not in its capture list"
                )
            }
        }
        guard let selfMode = ctx.callable.selfMode, let selfType = ctx.callable.selfType else {
            throw LilaCompileError.selfOutsideObject
        }
        if selfMode == .consuming && ctx.flow.movedVariables.contains(selfMoveKey) {
            throw LilaCompileError.pointerError("use of moved 'self' after 'take'")
        }
        if let collector = ctx.callable.adaptsCollector,
           !ctx.callable.isCheckingAdaptsDefaultExpression,
           selfMode != .initializing && selfMode != .deinitializing {
            collector.recordMutatedSelf()
        }
        switch operation {
        case .fieldAssignment(let member):
            guard selfMode != .readOnly else {
                throw LilaCompileError.mutatingInNonMutatingMethod(member: member)
            }
            if selfMode != .initializing && selfMode != .consuming {
                ctx.callable.violatesPurity = true
                if ctx.callable.isPure {
                    throw LilaCompileError.pureViolation(reason: "pure function cannot mutate 'self' field '\(member)'")
                }
            }
            if selfMode == .mutating {
                ctx.callable.methodMutatedSelf = true
            }
            return LValueInfo(type: selfType, canAssignLetField: selfMode == .initializing)
        case .mutatingMethod(let method):
            guard selfMode != .readOnly else {
                throw LilaCompileError.mutatingInNonMutatingMethod(member: method)
            }
            // §2.3: Destructive `take self.slot` on mutable Optional<T> fields is allowed inside `deinit`
            // (and owned `take fn` `self` may mutate/take itself without violating purity).
            if selfMode != .consuming && !(selfMode == .deinitializing && method == "take") {
                ctx.callable.violatesPurity = true
                if ctx.callable.isPure {
                    throw LilaCompileError.pureViolation(reason: "pure function cannot call mutating method '\(method)' on 'self'")
                }
            }
            if selfMode == .mutating {
                ctx.callable.methodMutatedSelf = true
            }
            return LValueInfo(type: selfType, canAssignLetField: false)
        }
    }

    private static func checkMutableVariableLValue(
        name: String,
        target: LilaExpr,
        operation: LValueOperation,
        ctx: inout CheckContext
    ) throws -> LValueInfo {
        guard let (binding, depth) = ctx.program.env.lookupVariableWithDepth(name) else {
            throw LilaCompileError.undefinedVariable(name)
        }
        if let collector = ctx.callable.adaptsCollector,
           !ctx.callable.isCheckingAdaptsDefaultExpression,
           depth == ctx.callable.paramScopeDepth,
           let idx = ctx.callable.params.firstIndex(where: { $0.name == name }) {
            collector.recordMutatedParam(idx)
        }
        try checkWhereCaptureAllowed(name: name, depth: depth, ctx: ctx)
        if ctx.callable.isInStructDeinit, depth == ctx.callable.structDeinitFieldScopeDepth, ctx.callable.structDeinitFields.contains(name) {
            return try checkMutableLValue(.memberAccess(target: .selfRef, member: name), operation: operation, ctx: &ctx)
        }
        if depth == ctx.callable.structDeinitFieldScopeDepth, ctx.callable.structDeinitFields.contains(name), ctx.callable.enclosingLocalSelfContext {
            throw LilaCompileError.pointerError("nested function cannot capture field '\(name)' of 'self' from 'deinit'"
            )
        }
        if let callableDepth = ctx.callable.scopeDepth, depth > 0 && depth < callableDepth {
            throw LilaCompileError.closureError(
                "'\(name)' is used in the closure or nested function but not in its capture list"
            )
        }
        if ctx.flow.movedVariables.contains(VarKey(scopeDepth: depth, name: name)) {
            throw LilaCompileError.pointerError("use of moved variable '\(name)' after 'take'")
        }
        if binding.isAutoBorrowedReadOnlyParam,
           case .pointer(.single(isMutable: true), _) = binding.type {
            throw LilaCompileError.pointerError(
                "cannot mutate through read-only borrowed parameter '\(name)'; pass it via a 'mut' parameter or 'take' ownership"
            )
        }
        if case .pointer(let ptrKind, let pointee) = binding.type {
            if ptrKind == .sync(isMutable: false), case .mutatingMethod(let method) = operation {
                throw DiagnosticBuilder.cannotCallMutatingMethodOnSyncConstPtr(method: method, receiverType: binding.type)
            }
            if !ptrKind.isMutable {
                throw LilaCompileError.pointerError("cannot mutate through read-only pointer '\(name)' ('\(ptrKind.modifierDescription)')"
                )
            }
            if ptrKind.isLink {
                if ctx.closureCapturedVarNames.contains(name) {
                    throw LilaCompileError.closureError(
                        "cannot mutate through captured 'link' pointer '\(name)'; local closures only read 'link' pointers"
                    )
                }
                guard ctx.callable.selfMode != .readOnly else {
                    throw LilaCompileError.mutatingInNonMutatingMethod(member: operation.memberName)
                }
                if ctx.callable.selfMode != .initializing {
                    ctx.callable.violatesPurity = true
                    if ctx.callable.isPure {
                        throw LilaCompileError.pureViolation(reason: "pure function cannot mutate through 'link' pointer '\(name)'")
                    }
                }
                try checkBorrowLocks(accessing: AccessPath(rootScopeDepth: -1, rootName: "self", fields: []), through: target, isWrite: true, ctx: ctx)
                if ctx.callable.selfMode == .mutating {
                    ctx.callable.methodMutatedSelf = true
                }
                return LValueInfo(type: pointee, canAssignLetField: false)
            }
            if depth == 0 {
                try checkGlobalWritePath(.variable(name), ctx: &ctx)
            } else {
                try checkVariableAccessEffects(name: name, depth: depth, binding: binding, access: .readWrite, ctx: &ctx)
            }
            try noteCapturedPointerMutation(name: name, ctx: &ctx)
            if case .pointer(let innerK, let innerPt) = pointee {
                if innerK.isLink {
                    throw LilaCompileError.pointerError(
                        "cannot mutate through '\(binding.type.descriptionName)'; traversing an internal 'link' through a 'mut' borrow is read-only"
                    )
                }
                guard innerK.isMutable else {
                    throw LilaCompileError.pointerError("cannot mutate through read-only nested pointer '\(name)' ('\(innerK.modifierDescription)')"
                    )
                }
                return LValueInfo(type: innerPt, canAssignLetField: false)
            }
            return LValueInfo(type: pointee, canAssignLetField: false)
        }
        if ctx.closureCapturedVarNames.contains(name) {
            if ctx.isCheckingUnboxedClosureBody && ctx.closureMutableCaptureNames.contains(name) {
                ctx.closureMutatedCaptureNames.insert(name)
            } else if ctx.closureCopyCaptureNames.contains(name) {
                throw LilaCompileError.closureError(
                    "cannot mutate copy-captured variable '\(name)'; use '[var \(name)]' or '[var alias := ...]' to own a mutable copy"
                )
            } else {
                throw LilaCompileError.closureError(
                    "cannot mutate captured value '\(name)'; use '[var \(name)]' or '[mut \(name)]'"
                )
            }
        }
        guard binding.isMutable else {
            throw LilaCompileError.cannotAssignToImmutableVariable(name)
        }
        ctx.program.strictness.markVariableMutated(scopeDepth: depth, name: name)
        if depth == 0 {
            try checkGlobalWritePath(.variable(name), ctx: &ctx)
        } else {
            try checkVariableAccessEffects(name: name, depth: depth, binding: binding, access: .readWrite, ctx: &ctx)
        }
        return LValueInfo(type: binding.type, canAssignLetField: false)
    }

    private static func checkMutableMemberLValue(
        target: LilaExpr,
        innerTarget: LilaExpr,
        member: String,
        operation: LValueOperation,
        ctx: inout CheckContext
    ) throws -> LValueInfo {
        if let pathSegs = extractCapturePathSegments(target),
           isPathInCapturedPaths(pathSegs, ctx: ctx) {
            throw LilaCompileError.closureError(
                "cannot mutate captured value '\(pathSegs.joined(separator: "."))'; closures in v1 may only mutate through an owned 'single mut ptr'"
            )
        }
        // Check if the field itself is a mutable pointer accessed through a read-only container
        let innerInfo: LValueInfo
        do {
            innerInfo = try checkMutableLValue(innerTarget, operation: operation, ctx: &ctx)
        } catch let outerErr {
            if ctx.callable.selfMode == .readOnly && isPathRootedAtIsolatedSelfField(target, ctx: ctx) {
                throw outerErr
            }
            if let (innerExpr, innerType) = try? checkExpr(innerTarget, expectedType: nil, ctx: &ctx) {
                _ = innerExpr
                let derefType = innerType.pointeeType ?? innerType
                if let st = try? lookupCheckedStruct(for: derefType, ctx: &ctx),
                   let f = st.fields.first(where: { $0.name == member }),
                   case .pointer(let pKind, _) = f.type {
                    try checkMutablePointerFieldKind(pKind, member: member)
                    throw outerErr
                }
                if let obj = try? lookupCheckedObject(for: derefType, ctx: &ctx),
                   let f = obj.fields.first(where: { $0.name == member }),
                   case .pointer(let pKind, _) = f.type {
                    let isLiteralSelf: Bool
                    if case .selfRef = innerTarget { isLiteralSelf = true } else { isLiteralSelf = false }
                    if f.visibility == .isolated {
                        if !isLiteralSelf || ctx.callable.objectType != obj.name {
                            throw isolatedFieldAccessError(target: innerTarget, objName: obj.name, fieldName: member, ctx: ctx)
                        }
                    } else if f.visibility == .private && ctx.callable.objectType != obj.name {
                        throw LilaCompileError.inaccessibleMember(type: derefType.descriptionName, member: member)
                    }
                    try checkMutablePointerFieldKind(pKind, member: member)
                    throw outerErr
                }
                if case .tuple = derefType,
                   let elementType = try? tupleElementType(derefType, member: member),
                   case .pointer(let pKind, let pointee) = elementType {
                    if case .sync(isMutable: true) = pKind,
                       case .mutatingMethod = operation {
                        return LValueInfo(type: pointee, canAssignLetField: false)
                    }
                    if pKind.isLink {
                        throw LilaCompileError.pointerError(
                            "cannot mutate through 'link' tuple element '.\(member)' of read-only container"
                        )
                    }
                    if case .single(isMutable: true) = pKind,
                       !innerType.isPointer,
                       let compileErr = outerErr as? LilaCompileError,
                       case .cannotAssignToImmutableVariable = compileErr.kind {
                        return LValueInfo(type: pointee, canAssignLetField: false)
                    }
                    try checkMutablePointerFieldKind(pKind, member: member)
                    throw outerErr
                }
            }
            throw outerErr
        }
        if case .selfRef = innerTarget, let initState = ctx.flow.initState, !initState.definitelyInitialized.contains(member) {
            throw LilaCompileError.uninitializedField(type: initState.objectName, field: member)
        }
        if isAbstractType(innerInfo.type, ctx: ctx) {
            let caps = capabilities(for: innerInfo.type, ctx: ctx)
            guard let fieldCap = caps.fields[member] else {
                throw LilaCompileError.undefinedMember(type: innerInfo.type.descriptionName, member: member)
            }
            if case .pointer(let pKind, let pointee) = fieldCap.type {
                guard pKind.isMutable else {
                    throw LilaCompileError.pointerError("cannot mutate through read-only pointer field '\(member)'"
                    )
                }
                return LValueInfo(type: pointee, canAssignLetField: false)
            }
            guard fieldCap.isMutable || innerInfo.canAssignLetField else {
                throw LilaCompileError.cannotAssignToImmutableField(type: innerInfo.type.descriptionName, field: member)
            }
            return LValueInfo(type: fieldCap.type, canAssignLetField: false)
        }
        if let structDef = try lookupCheckedStruct(for: innerInfo.type, ctx: &ctx) {
            guard let fieldDef = structDef.fields.first(where: { $0.name == member }) else {
                throw LilaCompileError.undefinedMember(type: innerInfo.type.descriptionName, member: member)
            }
            if let pointerInfo = try checkMutableMemberPointerField(
                fieldType: fieldDef.type,
                member: member,
                innerTarget: innerTarget,
                target: target,
                ctx: ctx
            ) {
                return pointerInfo
            }
            return LValueInfo(type: fieldDef.type, canAssignLetField: false)
        } else if let objDef = try lookupCheckedObject(for: innerInfo.type, ctx: &ctx) {
            guard let fieldDef = objDef.fields.first(where: { $0.name == member }) else {
                throw LilaCompileError.undefinedMember(type: innerInfo.type.descriptionName, member: member)
            }
            let isLiteralSelf: Bool
            if case .selfRef = innerTarget { isLiteralSelf = true } else { isLiteralSelf = false }
            if fieldDef.visibility == .isolated {
                if !isLiteralSelf || ctx.callable.objectType != objDef.name {
                    throw isolatedFieldAccessError(target: innerTarget, objName: objDef.name, fieldName: member, ctx: ctx)
                }
            } else if fieldDef.visibility == .private && ctx.callable.objectType != objDef.name {
                throw LilaCompileError.inaccessibleMember(type: innerInfo.type.descriptionName, member: member)
            }
            if let pointerInfo = try checkMutableMemberPointerField(
                fieldType: fieldDef.type,
                member: member,
                innerTarget: innerTarget,
                target: target,
                ctx: ctx
            ) {
                return pointerInfo
            }
            guard fieldDef.isMutable || innerInfo.canAssignLetField else {
                throw LilaCompileError.cannotAssignToImmutableField(type: innerInfo.type.descriptionName, field: member)
            }
            return LValueInfo(type: fieldDef.type, canAssignLetField: false)
        } else if case .tuple = innerInfo.type {
            let fieldType = try tupleElementType(innerInfo.type, member: member)
            if let pointerInfo = try checkMutableMemberPointerField(
                fieldType: fieldType,
                member: member,
                innerTarget: innerTarget,
                target: target,
                ctx: ctx
            ) {
                return pointerInfo
            }
            return LValueInfo(type: fieldType, canAssignLetField: false)
        } else {
            throw LilaCompileError.typeMismatch(expected: "struct or object", actual: innerInfo.type.descriptionName)
        }
    }

    private static func checkMutableTemporaryLValue(
        target: LilaExpr,
        operation: LValueOperation,
        ctx: inout CheckContext
    ) throws -> LValueInfo {
        if let (_, exprType) = try? checkExpr(target, expectedType: nil, ctx: &ctx) {
            if case .pointer(.sync(isMutable: false), _) = exprType,
               case .mutatingMethod(let method) = operation {
                throw DiagnosticBuilder.cannotCallMutatingMethodOnSyncConstPtr(method: method, receiverType: exprType)
            }
            if case .pointer(.sync(isMutable: true), let pointee) = exprType {
                return LValueInfo(type: pointee, canAssignLetField: false)
            }
            if case .pointer(let pk, let pointee) = exprType, pk.isLocal {
                guard pk.isMutable else {
                    throw LilaCompileError.pointerError("cannot mutate through read-only '\(exprType.descriptionName)'"
                    )
                }
                if case .pointer(let innerK, let innerPt) = pointee {
                    if innerK.isLink {
                        throw LilaCompileError.pointerError(
                            "cannot mutate through 'link' accessed via '\(exprType.descriptionName)'; traversing internal 'link' through a borrow is read-only"
                        )
                    }
                    guard innerK.isMutable else {
                        throw LilaCompileError.pointerError("cannot mutate through read-only nested pointer '\(innerK.modifierDescription)'"
                        )
                    }
                    return LValueInfo(type: innerPt, canAssignLetField: false)
                }
                return LValueInfo(type: pointee, canAssignLetField: false)
            }
        }
        switch operation {
        case .fieldAssignment:
            throw LilaCompileError.cannotMutateTemporary(method: "assignment")
        case .mutatingMethod(let method):
            throw LilaCompileError.cannotMutateTemporary(method: method)
        }
    }

    private static func checkMutablePointerFieldKind(
        _ pKind: LilaPointerKind,
        member: String
    ) throws {
        if case .single(isMutable: true) = pKind {
            throw LilaCompileError.pointerError("cannot mutate through 'single mut ptr' field '\(member)' of read-only container"
            )
        }
        if !pKind.isMutable {
            throw LilaCompileError.pointerError("cannot mutate through read-only pointer field '\(member)' ('\(pKind.modifierDescription)')"
            )
        }
    }

    private static func containsLocalBorrowPrefix(_ expr: LilaExpr, ctx: CheckContext) -> LilaType? {
        var current = expr
        while true {
            var probe = ctx
            if let (_, baseT) = try? checkExpr(current, expectedType: nil, ctx: &probe),
               baseT.pointerKind?.isLocal == true {
                return baseT
            }
            if case .memberAccess(let parent, _) = current {
                current = parent
            } else {
                return nil
            }
        }
    }

    private static func checkMutableMemberPointerField(
        fieldType: LilaType,
        member: String,
        innerTarget: LilaExpr,
        target: LilaExpr,
        ctx: CheckContext
    ) throws -> LValueInfo? {
        guard case .pointer(let pKind, let pointee) = fieldType else { return nil }
        if pKind.isLink {
            if let borrowBaseType = containsLocalBorrowPrefix(innerTarget, ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "cannot mutate through 'link' field '\(member)' accessed via '\(borrowBaseType.descriptionName)'; traversing internal 'link' through a borrow is read-only"
                )
            }
            try checkBorrowLocks(accessing: AccessPath(rootScopeDepth: -1, rootName: "self", fields: []), through: target, isWrite: true, ctx: ctx)
        }
        if !pKind.isMutable {
            throw LilaCompileError.pointerError("cannot mutate through read-only pointer field '\(member)'"
            )
        }
        return LValueInfo(type: pointee, canAssignLetField: false)
    }

}
