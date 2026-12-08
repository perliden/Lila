// StatementChecking.swift
//
// Statement checking and lowering, invocation uniqueness flow helpers,
// `for-each` loops, variable bindings, and L-value mutability checks for LilaTypeChecker.

import Foundation

extension LilaTypeChecker {
    // MARK: Invocation Static-Uniqueness Flow Helpers

    typealias InvocationVarSnapshot = [VarKey: (origin: InvocationOrigin?, containsLocal: Bool)]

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
        let unexaminedResults: Set<LilaTypeChecker.VarKey>
        let initState: LilaTypeChecker.InitDefiniteState?
        let invocationVars: LilaTypeChecker.InvocationVarSnapshot

        func filtered(belowScopeCount limit: Int) -> BranchSnapshot {
            BranchSnapshot(
                movedVariables: movedVariables,
                unexaminedResults: unexaminedResults.filter { $0.scopeDepth < limit },
                initState: initState,
                invocationVars: invocationVars
            )
        }
    }

    struct LoopSnapshot {
        let bodyScopeDepth: Int
        let beforeMoved: Set<LilaTypeChecker.VarKey>
        let savedLoopMovedCheck: (bodyScopeDepth: Int, baseline: Set<LilaTypeChecker.VarKey>)?
        let beforeUnexamined: Set<LilaTypeChecker.VarKey>
        let savedLoopBodyDepth: Int?
        let beforeInitState: LilaTypeChecker.InitDefiniteState?
        let savedLoopInitCheck: (baselineMaybeLet: Set<String>, baselineDefInit: Set<String>)?
        let beforeInvocationVars: LilaTypeChecker.InvocationVarSnapshot
    }

    func branch(
        program: LilaTypeChecker.ProgramCheckState,
        filterBelowScopeCount: Int? = nil
    ) -> BranchSnapshot {
        let moved: Set<LilaTypeChecker.VarKey>
        let unexamined: Set<LilaTypeChecker.VarKey>
        if let limit = filterBelowScopeCount {
            moved = movedVariables.filter { $0.scopeDepth < limit }
            unexamined = program.strictness.unexaminedResults.filter { $0.scopeDepth < limit }
        } else {
            moved = movedVariables
            unexamined = program.strictness.unexaminedResults
        }
        return BranchSnapshot(
            movedVariables: moved,
            unexaminedResults: unexamined,
            initState: initState,
            invocationVars: LilaTypeChecker.snapshotInvocationVarStates(in: program.env)
        )
    }

    mutating func restore(_ snapshot: BranchSnapshot, program: LilaTypeChecker.ProgramCheckState) {
        movedVariables = snapshot.movedVariables
        program.strictness.unexaminedResults = snapshot.unexaminedResults
        initState = snapshot.initState
        LilaTypeChecker.restoreInvocationVarStates(snapshot.invocationVars, into: &program.env)
    }

    mutating func joinIfElse(
        baseline: BranchSnapshot,
        thenState: BranchSnapshot,
        thenExits: Bool,
        elseState: BranchSnapshot,
        elseExits: Bool,
        program: LilaTypeChecker.ProgramCheckState
    ) {
        if thenExits && elseExits {
            movedVariables = thenState.movedVariables.intersection(elseState.movedVariables)
            program.strictness.unexaminedResults = thenState.unexaminedResults.union(elseState.unexaminedResults)
            initState = baseline.initState
            LilaTypeChecker.restoreInvocationVarStates(baseline.invocationVars, into: &program.env)
        } else if thenExits {
            restore(elseState, program: program)
        } else if elseExits {
            restore(thenState, program: program)
        } else {
            movedVariables = thenState.movedVariables.union(elseState.movedVariables)
            program.strictness.unexaminedResults = thenState.unexaminedResults.union(elseState.unexaminedResults)
            if var joined = baseline.initState, let thenInit = thenState.initState, let elseInit = elseState.initState {
                joined.definitelyInitialized = thenInit.definitelyInitialized.intersection(elseInit.definitelyInitialized)
                joined.maybeAssignedLetFields = thenInit.maybeAssignedLetFields.union(elseInit.maybeAssignedLetFields)
                initState = joined
            }
            LilaTypeChecker.mergeInvocationVarStates([thenState.invocationVars, elseState.invocationVars], into: &program.env)
        }
    }

    mutating func joinArms(
        baseline: BranchSnapshot,
        arms: [(state: BranchSnapshot, exits: Bool)],
        program: LilaTypeChecker.ProgramCheckState
    ) {
        var joinedMoved: Set<LilaTypeChecker.VarKey>? = nil
        var joinedUnexamined: Set<LilaTypeChecker.VarKey>? = nil
        var joinedDefInit: Set<String>? = nil
        var joinedMaybeLet: Set<String> = baseline.initState?.maybeAssignedLetFields ?? []
        var nonExitingInv: [LilaTypeChecker.InvocationVarSnapshot] = []

        for (state, exits) in arms where !exits {
            joinedMoved = joinedMoved?.union(state.movedVariables) ?? state.movedVariables
            joinedUnexamined = joinedUnexamined?.union(state.unexaminedResults) ?? state.unexaminedResults
            if let armInit = state.initState {
                joinedDefInit = joinedDefInit?.intersection(armInit.definitelyInitialized) ?? armInit.definitelyInitialized
                joinedMaybeLet.formUnion(armInit.maybeAssignedLetFields)
            }
            nonExitingInv.append(state.invocationVars)
        }

        program.strictness.unexaminedResults = joinedUnexamined ?? baseline.unexaminedResults.filter { $0.scopeDepth < program.env.scopes.count }
        movedVariables = joinedMoved ?? baseline.movedVariables
        if !nonExitingInv.isEmpty {
            LilaTypeChecker.mergeInvocationVarStates(nonExitingInv, into: &program.env)
        } else {
            LilaTypeChecker.restoreInvocationVarStates(baseline.invocationVars, into: &program.env)
        }
        if var st = baseline.initState {
            st.definitelyInitialized = joinedDefInit ?? st.definitelyInitialized
            st.maybeAssignedLetFields = joinedMaybeLet
            initState = st
        }
    }

    mutating func enterLoop(
        bodyScopeDepth: Int,
        program: LilaTypeChecker.ProgramCheckState
    ) -> LoopSnapshot {
        let snapshot = LoopSnapshot(
            bodyScopeDepth: bodyScopeDepth,
            beforeMoved: movedVariables,
            savedLoopMovedCheck: activeLoopMovedCheck,
            beforeUnexamined: program.strictness.unexaminedResults,
            savedLoopBodyDepth: currentLoopBodyScopeDepth,
            beforeInitState: initState,
            savedLoopInitCheck: activeLoopInitCheck,
            beforeInvocationVars: LilaTypeChecker.snapshotInvocationVarStates(in: program.env)
        )
        if let initBefore = snapshot.beforeInitState {
            activeLoopInitCheck = (baselineMaybeLet: initBefore.maybeAssignedLetFields, baselineDefInit: initBefore.definitelyInitialized)
        }
        loopDepth += 1
        currentLoopBodyScopeDepth = bodyScopeDepth
        activeLoopMovedCheck = (bodyScopeDepth: bodyScopeDepth, baseline: snapshot.beforeMoved)
        return snapshot
    }

    mutating func restoreLoopNesting(_ saved: LoopSnapshot) {
        currentLoopBodyScopeDepth = saved.savedLoopBodyDepth
        activeLoopMovedCheck = saved.savedLoopMovedCheck
        activeLoopInitCheck = saved.savedLoopInitCheck
        loopDepth -= 1
    }

    mutating func exitLoop(
        _ saved: LoopSnapshot,
        body: [LilaStmt],
        program: LilaTypeChecker.ProgramCheckState
    ) throws {
        program.strictness.unexaminedResults = saved.beforeUnexamined.union(
            program.strictness.unexaminedResults.filter { $0.scopeDepth < saved.bodyScopeDepth }
        )
        LilaTypeChecker.degradeLoopInvocationStates(before: saved.beforeInvocationVars, into: &program.env)
        let afterBody = movedVariables.filter { $0.scopeDepth < saved.bodyScopeDepth }
        let newlyMovedOuter = afterBody.subtracting(saved.beforeMoved)
        if let movedKey = newlyMovedOuter.sorted(by: { $0.name < $1.name }).first,
           !LilaTypeChecker.branchAlwaysExits(body) {
            throw LilaCompileError.pointerError("variable '\(movedKey.name)' declared outside loop cannot be moved via 'take' inside the loop without reassignment before the end of the iteration"
            )
        }
        if var initBefore = saved.beforeInitState, let initAfter = initState {
            let newlyAssignedLet = initAfter.maybeAssignedLetFields.subtracting(initBefore.maybeAssignedLetFields)
            if !LilaTypeChecker.branchAlwaysExits(body), let letField = newlyAssignedLet.sorted().first {
                throw LilaCompileError.cannotAssignToImmutableField(type: initBefore.objectName, field: letField)
            }
            initBefore.maybeAssignedLetFields = initAfter.maybeAssignedLetFields
            initState = initBefore
        }
        movedVariables = saved.beforeMoved.union(afterBody)
    }
}

extension LilaTypeChecker {
    // MARK: Flow-Sensitive Branch & Loop Helpers

    static func checkLoopBody(
        body: [LilaStmt],
        ctx: inout CheckContext,
        setupScope: (inout CheckContext, Int) throws -> Void = { _, _ in },
        cleanupScope: ((inout CheckContext, Int) -> Void)? = nil
    ) throws -> [LilaStmt] {
        ctx.program.env.pushScope()
        let bodyScopeDepth = ctx.program.env.scopes.count - 1
        let savedLoop = ctx.flow.enterLoop(bodyScopeDepth: bodyScopeDepth, program: ctx.program)
        let loweredBody: [LilaStmt]
        do {
            try setupScope(&ctx, bodyScopeDepth)
            loweredBody = try checkStatementList(body, ctx: &ctx)
        } catch {
            cleanupScope?(&ctx, bodyScopeDepth)
            ctx.flow.restoreLoopNesting(savedLoop)
            ctx.popScope()
            throw error
        }
        cleanupScope?(&ctx, bodyScopeDepth)
        ctx.flow.restoreLoopNesting(savedLoop)
        ctx.popScope()
        try ctx.flow.exitLoop(savedLoop, body: body, program: ctx.program)
        return loweredBody
    }

    // MARK: Statement Checking & Lowering

    static func isolatedFieldAccessError(
        target: LilaExpr,
        objName: String,
        fieldName: String,
        ctx: CheckContext
    ) -> LilaCompileError {
        if ctx.callable.objectType == objName {
            if ctx.callable.selfMode == nil {
                if case .variable(let paramName) = target {
                    return .isolationError(
                        "'isolated' field '\(fieldName)' can only be accessed on 'self', not on parameter '\(paramName)'. Access it through a method or declare '\(fieldName)' as 'private'."
                    )
                }
                return .isolationError(
                    "'isolated' field '\(fieldName)' of '\(objName)' can only be accessed on 'self'. Access it through a method or declare '\(fieldName)' as 'private'."
                )
            }
            return .isolationError(
                "'isolated' field '\(fieldName)' of '\(objName)' can only be accessed on 'self', not on another instance. Access it through a method or declare '\(fieldName)' as 'private'."
            )
        }
        return .isolationError(
            "field '\(fieldName)' of object '\(objName)' is 'isolated' and can only be accessed on 'self' inside '\(objName)'"
        )
    }

    static func checkStatement(
        _ stmt: LilaStmt,
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        switch stmt {
        case .moduleHeader, .strictnessDirective, .documented:
            throw LilaCompileError.invalidTopLevelStatement("module header")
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

        case .varDecl(let name, let rawType, let valueExpr):
            return try checkVarBinding(name: name, rawType: rawType, valueExpr: valueExpr, isMutable: true, ctx: &ctx)

        case .assignment(let name, let valueExpr):
            guard let (binding, depth) = ctx.program.env.lookupVariableWithDepth(name) else {
                throw LilaCompileError.undefinedVariable(name)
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
                throw LilaCompileError.closureError(
                    "cannot mutate captured value '\(name)'; closures in v1 may only mutate through an owned 'single mut ptr'"
                )
            }
            guard binding.isMutable else {
                throw LilaCompileError.cannotAssignToImmutableVariable(name)
            }
            let targetKey = VarKey(scopeDepth: depth, name: name)
            let targetPath = binding.localOrigin ?? AccessPath(rootScopeDepth: depth, rootName: name, fields: [])
            try checkBorrowLocks(accessing: targetPath, throughKey: targetKey, isWrite: true, ctx: ctx)
            if ctx.flow.iteratedPaths.contains(where: { $0.overlaps(targetPath) }) {
                throw LilaCompileError.pointerError("cannot assign to '\(name)' while iterating over it in 'for..in'"
                )
            }
            try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: true, ctx: ctx)
            let expectedExprType = binding.type.pointeeType ?? binding.type
            ctx.lastExprProvenance = []
            let (checkedVal, valType, valIsolation) = try checkExprFull(valueExpr, expectedType: expectedExprType, ctx: &ctx)
            let valProvenance = ctx.lastExprProvenance
            let valContainsLocal = ctx.lastExprContainsLocalAccess && isInvocationType(valType)
            if depth == 0 && valContainsLocal {
                throw LilaCompileError.pointerError("invocation containing local access cannot be stored in global variable '\(name)'"
                )
            }
            if depth == 0 && (containsLocalType(valType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) || !valProvenance.isEmpty) {
                throw LilaCompileError.pointerError("local view '\(valType.descriptionName)' cannot be stored in global variable '\(name)'"
                )
            }
            if case .selfRef = valueExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                )
            }
            let isLocalMultipleTarget = (binding.type.pointerKind == .local(isMutable: false))
            if let origin = valIsolation {
                if depth == 0 {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in global variable '\(name)'"
                    )
                }
                if let escapeCtx = ctx.flow.escapedVariables[targetKey] {
                    throw LilaCompileError.isolationError(
                        "variable '\(name)' cannot receive isolated access from '\(origin.objectName).\(origin.fieldName)' because it escapes via \(escapeCtx)"
                    )
                }
                if !isLocalMultipleTarget {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be assigned to variable '\(name)'"
                    )
                }
            }
            if depth == 0 {
                try forbidIsolatedPtrEverywhere(valType, contextDesc: "global variable '\(name)'", ctx: ctx)
            } else {
                try ensureIsolatedPtrAllowedInContext(valType, contextDesc: "variable '\(name)'", ctx: ctx)
            }
            let (finalVal, finalType, newLocalOrigin) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: valueExpr,
                loweredValue: checkedVal,
                inferredType: valType,
                targetType: binding.type,
                isMutableBinding: true,
                contextDesc: "assignment to '\(name)'",
                ctx: &ctx
            )
            if let origin = valIsolation,
               finalType.pointerKind != .local(isMutable: false) {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be assigned to variable '\(name)'"
                )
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
            } else if containsLocalType(binding.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) || !valProvenance.isEmpty {
                for root in valProvenance {
                    if root.path.rootScopeDepth == tempRootDepth || root.path.rootScopeDepth > depth {
                        throw LilaCompileError.pointerError("cannot assign local view depending on '\(root.path.rootName)' to outer-scope variable '\(name)'"
                        )
                    }
                }
                let filteredProv = valProvenance.filter { !($0.path.rootScopeDepth == depth && $0.path.rootName == name && $0.path.fields.isEmpty) }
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
                if !filteredProv.isEmpty {
                    ctx.flow.activeBorrowLocks.append(ActiveBorrowLock(ownerScopeDepth: depth, ownerVarName: name, ownerPath: nil, roots: filteredProv))
                }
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
            ctx.flow.movedVariables.remove(targetKey)
            return .assignment(name: name, value: finalVal)

        case .memberAssignment(let target, let member, let valueExpr):
            if let pathSegs = extractCapturePathSegments(target),
               isPathInCapturedPaths(pathSegs + [member], ctx: ctx) || isPathInCapturedPaths(pathSegs, ctx: ctx) {
                throw LilaCompileError.closureError(
                    "cannot mutate captured value '\((pathSegs + [member]).joined(separator: "."))'; closures in v1 may only mutate through an owned 'single mut ptr'"
                )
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
                let caps = capabilities(for: targetType, ctx: ctx)
                guard let fieldCap = caps.fields[member] else {
                    throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
                }
                guard fieldCap.isMutable else {
                    throw LilaCompileError.cannotAssignToImmutableField(type: targetType.descriptionName, field: member)
                }
                let (loweredVal, valType, valIsolation) = try checkExprFull(valueExpr, expectedType: fieldCap.type, ctx: &ctx)
                if case .selfRef = valueExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if let origin = valIsolation {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in field '\(targetType.descriptionName).\(member)'"
                    )
                }
                if containsLocalType(valType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    throw LilaCompileError.pointerError("local type '\(valType.descriptionName)' cannot be stored in field '\(targetType.descriptionName).\(member)'"
                    )
                }
                try checkNoLocalInvocationEscape(valueExpr, context: "field '\(targetType.descriptionName).\(member)'", ctx: ctx)
                guard isTypeAssignable(valType, to: fieldCap.type) || ctx.program.env.isImmediateNewtypeConversion(from: valType, to: fieldCap.type) else {
                    throw LilaCompileError.typeMismatch(expected: fieldCap.type.descriptionName, actual: valType.descriptionName)
                }
                if !isTypeAssignable(valType, to: fieldCap.type) {
                    try checkImplicitNewtypeConversion(from: valType, to: fieldCap.type, ctx: &ctx)
                }
                recordVariableEscape(valueExpr, type: valType, context: "field '\(targetType.descriptionName).\(member)'", ctx: &ctx)
                ctx.program.strictness.consumeResultValueIfVariable(valueExpr, env: ctx.program.env)
                let (loweredTarget, _) = try checkExpr(target, expectedType: nil, ctx: &ctx)
                return .memberAssignment(target: loweredTarget, member: member, value: loweredVal)
            }
            if let structDef = try lookupCheckedStruct(for: targetType, ctx: &ctx) {
                guard let fieldDef = structDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
                }
                let expectedFieldExprType = fieldDef.type.pointeeType ?? fieldDef.type
                ctx.lastExprProvenance = []
                let (checkedVal, valType, valIsolation) = try checkExprFull(valueExpr, expectedType: expectedFieldExprType, ctx: &ctx)
                let valProvenance = ctx.lastExprProvenance
                if case .selfRef = valueExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if !structDef.isLocal, let origin = valIsolation {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in field '\(structDef.name).\(member)'"
                    )
                }
                if !structDef.isLocal && containsLocalType(valType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    throw LilaCompileError.pointerError("local type '\(valType.descriptionName)' cannot be stored in non-local struct field '\(structDef.name).\(member)'"
                    )
                }
                if structDef.isLocal, let dstPath = resolveAccessPath(for: target, ctx: ctx)?.appending(member) {
                    for root in valProvenance {
                        if root.path.rootScopeDepth == tempRootDepth || root.path.rootScopeDepth > dstPath.rootScopeDepth {
                            throw LilaCompileError.pointerError("cannot store local view depending on '\(root.path.rootName)' into field '\(dstPath.rootName).\(member)' with shorter lifetime"
                            )
                        }
                    }
                }
                try checkNoLocalInvocationEscape(valueExpr, context: "field '\(structDef.name).\(member)'", ctx: ctx)
                let (finalVal, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: valueExpr,
                    loweredValue: checkedVal,
                    inferredType: valType,
                    targetType: fieldDef.type,
                    isMutableBinding: true,
                    contextDesc: "field assignment '\(structDef.name).\(member)'",
                    allowLocalFieldStore: structDef.isLocal,
                    ctx: &ctx
                )
                if structDef.isLocal, let dstPath = resolveAccessPath(for: target, ctx: ctx)?.appending(member) {
                    let filteredProv = valProvenance.filter { $0.path != dstPath }
                    ctx.flow.activeBorrowLocks.removeAll { $0.ownerPath == dstPath }
                    if !filteredProv.isEmpty {
                        ctx.flow.activeBorrowLocks.append(ActiveBorrowLock(
                            ownerScopeDepth: dstPath.rootScopeDepth,
                            ownerVarName: "\(dstPath.rootName).\(member)",
                            ownerPath: dstPath,
                            roots: filteredProv
                        ))
                    }
                }
                if !structDef.isLocal {
                    recordVariableEscape(valueExpr, type: valType, context: "field '\(structDef.name).\(member)'", ctx: &ctx)
                }
                let (loweredTarget, _) = try checkExpr(target, expectedType: nil, ctx: &ctx)
                return .memberAssignment(target: loweredTarget, member: member, value: finalVal)
            } else if let objDef = try lookupCheckedObject(for: targetType, ctx: &ctx) {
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
                let expectedFieldExprType = fieldDef.type.pointeeType ?? fieldDef.type
                let (checkedVal, valType, valIsolation) = try checkExprFull(valueExpr, expectedType: expectedFieldExprType, ctx: &ctx)
                if case .selfRef = valueExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if !objDef.isLocal, let origin = valIsolation {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in field '\(objDef.name).\(member)'"
                    )
                }
                if !objDef.isLocal && containsLocalType(valType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    throw LilaCompileError.pointerError("local type '\(valType.descriptionName)' cannot be stored in non-local object field '\(objDef.name).\(member)'"
                    )
                }
                try checkNoLocalInvocationEscape(valueExpr, context: "field '\(objDef.name).\(member)'", ctx: ctx)
                let (finalVal, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: valueExpr,
                    loweredValue: checkedVal,
                    inferredType: valType,
                    targetType: fieldDef.type,
                    isMutableBinding: true,
                    contextDesc: "field assignment '\(objDef.name).\(member)'",
                    allowLocalFieldStore: objDef.isLocal,
                    ctx: &ctx
                )
                if !objDef.isLocal {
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
            } else {
                throw LilaCompileError.typeMismatch(expected: "struct or object", actual: targetType.descriptionName)
            }

        case .subscriptAssignment(let targetExpr, let indexExpr, let valueExpr):
            if case .rangeExpr = indexExpr {
                throw LilaCompileError.pointerError("cannot assign to a read-only bracket slice; use '.mutSlice(...)' for mutable sub-views"
                )
            }
            if !isUntypedNumericExpr(indexExpr),
               let knownIdx = inferredPathType(indexExpr, ctx: ctx),
               case .generic(let idxBase, _) = knownIdx,
               (idxBase == LilaStdlibNames.range || idxBase == LilaStdlibNames.closedRange) {
                throw LilaCompileError.pointerError("cannot assign to a read-only bracket slice; use '.mutSlice(...)' for mutable sub-views"
                )
            }
            _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod("set"), ctx: &ctx)
            let (loweredCall, _) = try checkExpr(
                .methodCall(target: targetExpr, method: "set", args: [LilaCallArg(expr: indexExpr), LilaCallArg(expr: valueExpr)]),
                expectedType: nil,
                ctx: &ctx
            )
            return .expr(loweredCall)

        case .ifElse(let condExpr, let thenBranch, let elseBranch):
            let (loweredCond, condType) = try checkExpr(condExpr, expectedType: .bool, ctx: &ctx)
            try checkTypeAssignableOrImplicitNewtype(actual: condType, expected: .bool, ctx: &ctx)
            let baseline = ctx.flow.branch(program: ctx.program)
            ctx.program.env.pushScope()
            let loweredThen = try checkStatementList(thenBranch, ctx: &ctx)
            ctx.popScope()
            let thenState = ctx.flow.branch(program: ctx.program, filterBelowScopeCount: ctx.program.env.scopes.count)
            let thenExits = branchAlwaysExits(thenBranch)

            var loweredElse: [LilaStmt]? = nil
            // When there is no `else`, `elseState` equals the baseline filtered below current scope depth.
            var elseState = baseline.filtered(belowScopeCount: ctx.program.env.scopes.count)
            var elseExits = false
            if let elseBranch = elseBranch {
                ctx.flow.restore(baseline, program: ctx.program)
                ctx.program.env.pushScope()
                loweredElse = try checkStatementList(elseBranch, ctx: &ctx)
                ctx.popScope()
                elseState = ctx.flow.branch(program: ctx.program, filterBelowScopeCount: ctx.program.env.scopes.count)
                elseExits = branchAlwaysExits(elseBranch)
            }
            ctx.flow.joinIfElse(
                baseline: baseline,
                thenState: thenState,
                thenExits: thenExits,
                elseState: elseState,
                elseExits: elseExits,
                program: ctx.program
            )
            return .ifElse(cond: loweredCond, thenBranch: loweredThen, elseBranch: loweredElse)

        case .whileLoop(let condExpr, let body):
            let (loweredCond, condType) = try checkExpr(condExpr, expectedType: .bool, ctx: &ctx)
            try checkTypeAssignableOrImplicitNewtype(actual: condType, expected: .bool, ctx: &ctx)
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
            let loweredBody = try checkLoopBody(body: body, ctx: &ctx) { ctx, scopeIdx in
                ctx.program.env.scopes[scopeIdx].variables[varName] = CheckedVarBinding(type: startType, isMutable: false)
                ctx.program.strictness.registerLocal(
                    scopeDepth: scopeIdx,
                    name: varName,
                    isMutable: false,
                    isEntryGlobal: false,
                    type: startType,
                    level: ctx.callable.strictness,
                    trackUnexaminedResult: false
                )
            }
            return .forLoop(varName: varName, start: loweredStart, end: loweredEnd, body: loweredBody)

        case .forRangeLoop(let varName, let startExpr, let endExpr, let isInclusive, let body):
            let (checkedStart, startType) = try checkExpr(startExpr, expectedType: nil, ctx: &ctx)
            let (checkedEnd, _) = try checkExpr(endExpr, expectedType: startType, ctx: &ctx)
            ctx.program.env.pushScope()
            let scopeIdx = ctx.program.env.scopes.count - 1
            ctx.program.env.scopes[scopeIdx].variables[varName] = CheckedVarBinding(type: startType, isMutable: false)
            ctx.flow.loopDepth += 1
            let loweredBody = try checkStatementList(body, ctx: &ctx)
            ctx.flow.loopDepth -= 1
            ctx.popScope()
            return .forRangeLoop(varName: varName, start: checkedStart, end: checkedEnd, isInclusive: isInclusive, body: loweredBody)

        case .forEachLoop(let varName, let mode, let collectionExpr, let body):
            return try checkForEachLoop(varName: varName, mode: mode, collectionExpr: collectionExpr, body: body, ctx: &ctx)

        case .breakStmt:
            guard ctx.flow.loopDepth > 0 else {
                throw LilaCompileError.invalidControlFlow("break outside of loop")
            }
            if let minDepth = ctx.flow.currentLoopBodyScopeDepth {
                ctx.program.strictness.checkEarlyExitUnexaminedResults(
                    minScopeDepth: minDepth,
                    excludingReturnedExpr: nil,
                    env: ctx.program.env,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
            }
            return .breakStmt

        case .continueStmt:
            guard ctx.flow.loopDepth > 0 else {
                throw LilaCompileError.invalidControlFlow("continue outside of loop")
            }
            if let minDepth = ctx.flow.currentLoopBodyScopeDepth {
                ctx.program.strictness.checkEarlyExitUnexaminedResults(
                    minScopeDepth: minDepth,
                    excludingReturnedExpr: nil,
                    env: ctx.program.env,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
            }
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
            return .continueStmt

        case .returnStmt(let expr):
            guard let expectedRet = ctx.callable.returnType else {
                throw LilaCompileError.returnOutsideFunction
            }
            if let expr = expr {
                let isInferringRet = (expectedRet == .inferred)
                let expectedExprType: LilaType? = isInferringRet ? nil : (expectedRet.pointeeType ?? expectedRet)
                ctx.lastExprProvenance = []
                let (checkedExpr, exprType, exprIsolation) = try checkExprFull(expr, expectedType: expectedExprType, ctx: &ctx)
                let retProvenance = ctx.lastExprProvenance
                if case .selfRef = expr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if let origin = exprIsolation {
                    let allowLocalLifetimeReturn = !isInferringRet
                        && ctx.callable.lifetime != nil
                        && (containsLocalType(exprType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
                            || containsLocalType(expectedRet, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams))
                        && exprType.pointerKind != .isolated
                    if !allowLocalLifetimeReturn {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be returned"
                        )
                    }
                }
                if ctx.lastExprContainsLocalAccess && isInvocationType(exprType) {
                    throw LilaCompileError.pointerError("invocation containing local access cannot escape function via 'return'"
                    )
                }
                if isInferringRet {
                    if exprType.pointerKind?.isLocal == true || containsLocalType(exprType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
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
                    ctx.program.strictness.checkEarlyExitUnexaminedResults(
                        minScopeDepth: ctx.callable.scopeDepth ?? 1,
                        excludingReturnedExpr: expr,
                        env: ctx.program.env,
                        suppress: ctx.callable.isCheckingMonomorphizedCopy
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
                if containsLocalType(expectedRet, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
                    || containsLocalType(exprType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    var effectiveRetProv = retProvenance
                    if let expectedPK = expectedRet.pointerKind, expectedPK.isLocal,
                       !(exprType.pointerKind?.isLocal == true) {
                        let mode: BorrowLockMode = expectedPK.isMutable ? .exclusive : .read
                        if let p = resolveAccessPath(for: expr, ctx: ctx) {
                            effectiveRetProv = mergeProvenanceRoots(effectiveRetProv + [ProvenanceRoot(path: p, mode: mode)])
                        } else if !isImmortalExpr(expr, ctx: ctx) {
                            effectiveRetProv = mergeProvenanceRoots(effectiveRetProv + [
                                ProvenanceRoot(path: AccessPath(rootScopeDepth: tempRootDepth, rootName: "<temp>", fields: []), mode: mode)
                            ])
                        }
                    }
                    try verifyReturnLifetime(
                        provenance: effectiveRetProv,
                        callableName: ctx.callable.key ?? "<function>",
                        allowedSources: ctx.callable.lifetime,
                        paramScopeDepth: ctx.callable.paramScopeDepth ?? (ctx.callable.scopeDepth ?? 1),
                        ctx: ctx
                    )
                }
                if !hasLifetime || !containsLocalType(exprType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    recordVariableEscape(expr, type: exprType, context: "return statement", ctx: &ctx)
                }
                ctx.program.strictness.checkEarlyExitUnexaminedResults(
                    minScopeDepth: ctx.callable.scopeDepth ?? 1,
                    excludingReturnedExpr: expr,
                    env: ctx.program.env,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
                return .returnStmt(finalExpr)
            } else {
                if expectedRet == .inferred {
                    ctx.closureInferredReturnTypes?.append(.void)
                    ctx.program.strictness.checkEarlyExitUnexaminedResults(
                        minScopeDepth: ctx.callable.scopeDepth ?? 1,
                        excludingReturnedExpr: nil,
                        env: ctx.program.env,
                        suppress: ctx.callable.isCheckingMonomorphizedCopy
                    )
                    return .returnStmt(nil)
                }
                guard expectedRet == .void else {
                    throw LilaCompileError.typeMismatch(expected: expectedRet.descriptionName, actual: "Void")
                }
                if let initState = ctx.flow.initState, let missing = initState.firstUninitializedField() {
                    throw LilaCompileError.uninitializedField(type: initState.objectName, field: missing)
                }
                ctx.program.strictness.checkEarlyExitUnexaminedResults(
                    minScopeDepth: ctx.callable.scopeDepth ?? 1,
                    excludingReturnedExpr: nil,
                    env: ctx.program.env,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
                return .returnStmt(nil)
            }

        case .funcDecl(let vis, _, let isComptime, let name, _, _, _, let body, let whereDecls):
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
                loweredDeinit = try ctx.withSavedState { ctx in
                    ctx.resetStatementWhereState()
                    ctx.flow.resetForCallable()
                    ctx.lastExprProvenance = []
                    ctx.callable.lifetime = nil
                    ctx.callable.strictness = ctx.program.declStrictness[name] ?? ctx.callable.strictness
                    if ctx.program.env.stdlibCanonicalNames.contains(name) {
                        ctx.callable.isInsideStdlib = true
                    }
                    let deinitKey = "deinit:\(name)"
                    ctx.callable.key = deinitKey
                    ctx.callable.syncObjectName = nil
                    ctx.callable.isInsideSyncContext = false
                    ctx.program.env.syncCallGraph.setDisplayName("\(name).deinit", for: deinitKey)
                    ctx.callable.returnType = .void
                    ctx.callable.objectType = nil
                    ctx.callable.selfType = .custom(name)
                    ctx.callable.selfMode = .deinitializing
                    ctx.callable.enclosingLocalSelfContext = false
                    ctx.callable.isInStructDeinit = true
                    ctx.callable.allowedEffects = .all
                    ctx.callable.isPure = false
                    ctx.callable.isInComptimeContext = false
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
                    return try checkStatementList(rawDeinit, ctx: &ctx)
                }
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
            return try checkMatchStatement(subjectExpr: subjectExpr, arms: arms, ctx: &ctx)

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
                ctx.callable.allowedEffects = .none
                ctx.callable.isPure = false
                return try checkStatementList(body, ctx: &ctx)
            }
            return .comptimeBlock(loweredBody)

        case .expr(let expr):
            let (loweredExpr, exprType) = try checkExpr(expr, expectedType: nil, ctx: &ctx)
            if LilaStrictnessTracker.isResultType(exprType) {
                ctx.program.strictness.recordDiscardedResultStmt(
                    type: exprType,
                    level: ctx.callable.strictness,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
                ctx.program.strictness.consumeResultValueIfVariable(expr, env: ctx.program.env)
            }
            return .expr(loweredExpr)

        case .closureDecl(let annotations, let name, let captures, let params, let returnType, let isSingleExprBody, let body, let whereDecls):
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

    static func checkFuncDeclStmt(
        visibility vis: LilaVisibility,
        isComptime: Bool,
        name: String,
        body: [LilaStmt],
        whereDecls: [LilaStmt],
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        let scopeIdx = ctx.program.env.scopes.count - 1
        guard let sig = ctx.program.env.scopes[scopeIdx].functions[name] else {
            throw LilaCompileError.undefinedFunction(name)
        }
        if scopeIdx > 0 && ctx.whereCaptureGuard == nil && !isComptime {
            ctx.program.strictness.recordNestedNonCapturingFunction(
                name: name,
                level: ctx.callable.strictness,
                suppress: ctx.callable.isCheckingMonomorphizedCopy
            )
        }
        return try ctx.withSavedState { ctx -> LilaStmt? in
            ctx.resetStatementWhereState()
            ctx.callable.strictness = ctx.program.declStrictness[sig.canonicalName] ?? ctx.callable.strictness
            let fnKey = "func:\(sig.callGraphID)"
            ctx.callable.key = fnKey
            if ctx.callable.isInsideSyncContext {
                ctx.program.env.syncCallGraph.registerSyncContextNode(fnKey, displayName: sig.canonicalName)
                ctx.callable.syncObjectName = nil
            } else {
                ctx.program.env.syncCallGraph.setDisplayName(sig.canonicalName, for: fnKey)
            }
            let isTopLevelMain = (name == "main" && scopeIdx == 0)
            let defaultEffects: LilaEffectSet = isTopLevelMain ? .all : .none
            let hadLocalSelf = (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing || ctx.callable.enclosingLocalSelfContext)
            ctx.callable.returnType = sig.returnType
            if ctx.whereCaptureGuard == nil {
                ctx.callable.objectType = nil
                ctx.callable.selfType = nil
                ctx.callable.associatedTypes = [:]
                ctx.callable.isolatedObjectName = nil
                ctx.callable.isInIsolatedMutableContext = false
            }
            ctx.callable.selfMode = nil
            ctx.callable.enclosingLocalSelfContext = hadLocalSelf
            ctx.flow.resetForCallable()
            ctx.callable.isInStructDeinit = false
            ctx.lastExprProvenance = []
            ctx.callable.isInComptimeContext = isComptime
            ctx.callable.isInComptimeBlockOrExpr = false
            ctx.callable.allowedEffects = isComptime ? .none : sig.annotations.effectiveEffects(default: defaultEffects)
            ctx.callable.isPure = sig.annotations.isPure
            if ctx.program.env.stdlibCanonicalNames.contains(sig.canonicalName) {
                ctx.callable.isInsideStdlib = true
            }
            if sig.canonicalName.hasPrefix(LilaStdlibNames.threadsPrefix) {
                ctx.callable.isInsideStdThreadsModule = true
            }

            if !sig.typeParams.isEmpty || sig.params.contains(where: \.isComptime) {
                for tp in sig.typeParams { ctx.callable.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
                ctx.callable.lifetime = effectiveLifetimeSources(
                    explicit: sig.annotations.lifetime,
                    isMethod: false,
                    isMutatingMethod: false,
                    returnType: sig.returnType,
                    env: ctx.program.env,
                    activeTypeParams: ctx.callable.activeTypeParams
                )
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
                return nil
            }

            ctx.callable.lifetime = effectiveLifetimeSources(
                explicit: sig.annotations.lifetime,
                isMethod: false,
                isMutatingMethod: false,
                returnType: sig.returnType,
                env: ctx.program.env,
                activeTypeParams: ctx.callable.activeTypeParams
            )
            let (loweredBody, _) = try checkCallableBody(
                body: body,
                whereDecls: whereDecls,
                displayName: name,
                params: sig.params,
                returnType: sig.returnType,
                ctx: &ctx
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
            return .funcDecl(
                visibility: vis,
                annotations: sig.annotations,
                isComptime: false,
                name: sig.canonicalName,
                typeParams: [],
                params: erasedParams,
                returnType: erasedRet,
                body: loweredBody
            )
        }
    }


    static func checkForEachLoop(
        varName: String,
        mode: LilaForEachMode,
        collectionExpr: LilaExpr,
        body: [LilaStmt],
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        ctx.lastExprProvenance = []
        let (checkedColl, collType, collIsolation) = try checkExprFull(collectionExpr, expectedType: nil, ctx: &ctx)
        let collProvenance = ctx.lastExprProvenance

        var baseCollType = unwrapPointerPointee(collType)
        while case .localComposite(let inner) = baseCollType { baseCollType = inner }
        if case .generic(let rBaseName, let rArgs) = baseCollType,
           (rBaseName == LilaStdlibNames.range || rBaseName == LilaStdlibNames.closedRange),
           let rangeElemType = rArgs.first {
            if mode != .value {
                throw LilaCompileError.pointerError("cannot use 'for \(mode == .localMutBorrow ? "local mut" : "local")' over scalar range '\(baseCollType.descriptionName)'"
                )
            }
            let rangeVar = ctx.program.env.freshCanonicalName(for: "$__iter_range")
            ctx.program.env.pushScope()
            let outerScopeIdx = ctx.program.env.scopes.count - 1
            ctx.program.env.scopes[outerScopeIdx].variables[rangeVar] = CheckedVarBinding(type: collType, isMutable: false)
            let checkedStartAccess: LilaExpr
            let checkedEndAccess: LilaExpr
            do {
                (checkedStartAccess, _) = try checkExpr(
                    .memberAccess(target: .variable(rangeVar), member: "start"),
                    expectedType: rangeElemType,
                    ctx: &ctx
                )
                (checkedEndAccess, _) = try checkExpr(
                    .memberAccess(target: .variable(rangeVar), member: "end"),
                    expectedType: rangeElemType,
                    ctx: &ctx
                )
            } catch {
                ctx.popScope()
                throw error
            }
            let loweredBody: [LilaStmt]
            do {
                loweredBody = try checkLoopBody(body: body, ctx: &ctx) { ctx, bodyScopeIdx in
                    ctx.program.env.scopes[bodyScopeIdx].variables[varName] = CheckedVarBinding(type: rangeElemType, isMutable: false)
                    ctx.program.strictness.registerLocal(
                        scopeDepth: bodyScopeIdx,
                        name: varName,
                        isMutable: false,
                        isEntryGlobal: false,
                        type: rangeElemType,
                        level: ctx.callable.strictness,
                        trackUnexaminedResult: false
                    )
                }
            } catch {
                ctx.popScope()
                throw error
            }
            ctx.popScope()
            return .ifElse(
                cond: .boolean(true),
                thenBranch: [
                    .letDecl(name: rangeVar, type: ctx.program.env.eraseToRuntimeType(collType), value: checkedColl),
                    .forRangeLoop(
                        varName: varName,
                        start: checkedStartAccess,
                        end: checkedEndAccess,
                        isInclusive: (rBaseName == LilaStdlibNames.closedRange),
                        body: loweredBody
                    )
                ],
                elseBranch: nil
            )
        }

        if mode != .value {
            if let syncHit = containsSyncPtr(collType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                throw LilaCompileError.pointerError(
                    "cannot borrow elements of '\(collType.descriptionName)' (containing '\(syncHit)') in '\(mode == .localMutBorrow ? "for mut" : "for view")'"
                )
            }
            if pathTraversesMultipleMutOrLocalMultiple(collectionExpr, ctx: ctx) {
                throw LilaCompileError.pointerError("cannot derive a borrowed view through read-only pointer in '\(mode == .localMutBorrow ? "for mut" : "for view")'"
                )
            }
            guard conformsToContiguous(collType, mutable: mode == .localMutBorrow, ctx: ctx) else {
                let reqName = (mode == .localMutBorrow) ? "MutContiguous<T>" : "Contiguous<T>"
                var disp = unwrapPointerPointee(collType)
                while case .localComposite(let inner) = disp { disp = inner }
                throw LilaCompileError.pointerError("'\(mode == .localMutBorrow ? "for mut" : "for view")' requires explicit conformance to '\(reqName)', found '\(disp.descriptionName)'"
                )
            }
        }
        if mode == .localMutBorrow {
            guard isAddressablePath(collectionExpr, ctx: ctx) else {
                throw LilaCompileError.pointerError("cannot mutably borrow elements of a temporary expression in 'for mut'"
                )
            }
            guard isAddressablePathMutable(collectionExpr, ctx: ctx) == .ordinaryVar else {
                throw LilaCompileError.pointerError("cannot mutably borrow elements of read-only '\(collType.descriptionName)' in 'for mut'"
                )
            }
        }

        let iterPath = resolveAccessPath(for: checkedColl, ctx: ctx) ?? resolveAccessPath(for: collectionExpr, ctx: ctx)
        if let iterPath {
            try checkBorrowLocks(accessing: iterPath, through: collectionExpr, isWrite: mode == .localMutBorrow, ctx: ctx)
        }
        for root in collProvenance where root.path.rootScopeDepth != tempRootDepth {
            try checkBorrowLocks(accessing: root.path, through: collectionExpr, isWrite: mode == .localMutBorrow, ctx: ctx)
        }

        func canBorrowInPlace(_ e: LilaExpr) -> Bool {
            switch e {
            case .variable, .selfRef:
                return true
            case .memberAccess(let inner, _):
                return canBorrowInPlace(inner)
            default:
                return false
            }
        }
        let borrowInPlace = canBorrowInPlace(collectionExpr)
            && (collType.isPointer || isNonCopyable(collType, ctx: ctx) || collIsolation != nil || mode != .value)
        let finalColl: LilaExpr
        if borrowInPlace {
            finalColl = checkedColl
        } else {
            if let origin = collIsolation {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be copied into a 'for..in' loop"
                )
            }
            (finalColl, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: collectionExpr,
                loweredValue: checkedColl,
                inferredType: collType,
                targetType: nil,
                isMutableBinding: false,
                contextDesc: "for..in collection",
                ctx: &ctx
            )
        }
        let collVar = ctx.program.env.freshCanonicalName(for: "$__iter_coll")
        let lenVar = ctx.program.env.freshCanonicalName(for: "$__iter_len")
        let idxVar = ctx.program.env.freshCanonicalName(for: "$__iter_idx")

        ctx.program.env.pushScope()
        let outerScopeIdx = ctx.program.env.scopes.count - 1
        if !borrowInPlace {
            ctx.program.env.scopes[outerScopeIdx].variables[collVar] = CheckedVarBinding(
                type: collType,
                isMutable: false,
                localProvenance: collProvenance
            )
        }
        let iterTargetExpr: LilaExpr = borrowInPlace ? collectionExpr : .variable(collVar)

        let checkedCountCall: LilaExpr
        let countType: LilaType
        do {
            (checkedCountCall, countType) = try checkExpr(
                .methodCall(target: iterTargetExpr, method: "count", args: []),
                expectedType: .int64,
                ctx: &ctx
            )
        } catch {
            ctx.popScope()
            throw error
        }
        guard countType == .int64 else {
            ctx.popScope()
            throw LilaCompileError.typeMismatch(expected: "Int64", actual: countType.descriptionName)
        }

        ctx.program.env.scopes[outerScopeIdx].variables[lenVar] = CheckedVarBinding(type: .int64, isMutable: false)
        ctx.program.env.scopes[outerScopeIdx].variables[idxVar] = CheckedVarBinding(type: .int64, isMutable: false)

        let elemMethodName: String = {
            switch mode {
            case .value: return "get"
            case .localBorrow: return "at"
            case .localMutBorrow: return "atMut"
            }
        }()
        let checkedElemCall: LilaExpr
        let elemType: LilaType
        do {
            (checkedElemCall, elemType) = try checkExpr(
                .methodCall(target: iterTargetExpr, method: elemMethodName, args: [LilaCallArg(expr: .variable(idxVar))]),
                expectedType: nil,
                ctx: &ctx
            )
        } catch {
            ctx.popScope()
            throw error
        }
        if mode == .value {
            if let origin = collIsolation, !isCopyableAndPointerFree(elemType, ctx: ctx) {
                ctx.popScope()
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot expose element of type '\(elemType.descriptionName)' in 'for..in'"
                )
            }
            if isNonCopyable(elemType, ctx: ctx) {
                ctx.popScope()
                throw LilaCompileError.pointerError("cannot copy non-copyable element of type '\(elemType.descriptionName)' in 'for..in' loop"
                )
            }
        }

        let lockMode: BorrowLockMode = (mode == .localMutBorrow) ? .exclusive : .read
        var rawLockRoots: [ProvenanceRoot] = collProvenance.map {
            ProvenanceRoot(path: $0.path, mode: ($0.mode == .exclusive || lockMode == .exclusive) ? .exclusive : .read)
        }
        if let iterPath {
            rawLockRoots.append(ProvenanceRoot(path: iterPath, mode: lockMode))
        }
        let loopLockRoots = mergeProvenanceRoots(rawLockRoots)
        let elemProvenance: [ProvenanceRoot] = {
            if mode == .value { return [] }
            if borrowInPlace { return loopLockRoots }
            if !collProvenance.isEmpty { return loopLockRoots }
            return [ProvenanceRoot(path: AccessPath(rootScopeDepth: tempRootDepth, rootName: "<temp>", fields: []), mode: .read)]
        }()
        let elemIsolation: IsolationOrigin? = (mode != .value && collIsolation != nil && !isCopyableAndPointerFree(elemType, ctx: ctx))
            ? collIsolation
            : nil
        let addedLoopLock = !loopLockRoots.isEmpty

        let loweredBody: [LilaStmt]
        do {
            loweredBody = try checkLoopBody(
                body: body,
                ctx: &ctx,
                setupScope: { ctx, bodyScopeIdx in
                    ctx.program.env.scopes[bodyScopeIdx].variables[varName] = CheckedVarBinding(
                        type: elemType,
                        isMutable: false,
                        localProvenance: elemProvenance,
                        isolationOrigin: elemIsolation
                    )
                    ctx.program.strictness.registerLocal(
                        scopeDepth: bodyScopeIdx,
                        name: varName,
                        isMutable: false,
                        isEntryGlobal: false,
                        type: elemType,
                        level: ctx.callable.strictness,
                        trackUnexaminedResult: false
                    )
                    if let iterPath {
                        ctx.flow.iteratedPaths.append(iterPath)
                    }
                    if addedLoopLock {
                        ctx.flow.activeBorrowLocks.append(
                            ActiveBorrowLock(ownerScopeDepth: bodyScopeIdx, ownerVarName: varName, ownerPath: nil, roots: loopLockRoots)
                        )
                    }
                },
                cleanupScope: { ctx, bodyScopeIdx in
                    if addedLoopLock {
                        ctx.flow.activeBorrowLocks.removeAll { $0.ownerScopeDepth == bodyScopeIdx && $0.ownerVarName == varName }
                    }
                    if iterPath != nil {
                        ctx.flow.iteratedPaths.removeLast()
                    }
                }
            )
        } catch {
            ctx.popScope()
            throw error
        }
        ctx.popScope()

        let erasedCollType = ctx.program.env.eraseToRuntimeType(collType)
        let erasedElemType = ctx.program.env.eraseToRuntimeType(elemType)
        let loopStmt: LilaStmt = .forLoop(
            varName: idxVar,
            start: .int64(0),
            end: .binary(op: .subtract, lhs: .variable(lenVar), rhs: .int64(1)),
            body: [
                .letDecl(name: varName, type: erasedElemType, value: checkedElemCall),
            ] + loweredBody
        )
        let guardedLoop: LilaStmt = .ifElse(
            cond: .binary(op: .greaterThan, lhs: .variable(lenVar), rhs: .int64(0)),
            thenBranch: [loopStmt],
            elseBranch: nil
        )
        let thenStmts: [LilaStmt] = borrowInPlace
            ? [.letDecl(name: lenVar, type: .int64, value: checkedCountCall), guardedLoop]
            : [
                .letDecl(name: collVar, type: erasedCollType, value: finalColl),
                .letDecl(name: lenVar, type: .int64, value: checkedCountCall),
                guardedLoop,
            ]
        return .ifElse(
            cond: .boolean(true),
            thenBranch: thenStmts,
            elseBranch: nil
        )
    }

    static func isInvocationType(_ type: LilaType) -> Bool {
        if case .pointer(_, .invocation) = type { return true }
        return false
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

    static func checkMutBorrowAlias(
        inner: LilaExpr,
        targetType: LilaType,
        varName: String,
        ctx: inout CheckContext
    ) throws -> (loweredVal: LilaExpr, targetType: LilaType, provenance: [ProvenanceRoot], isolation: IsolationOrigin?) {
        guard case .pointer(.local(isMutable: true), let targetPointee) = targetType else {
            throw LilaCompileError.pointerError(
                "'mut' borrow initializer for '\(varName)' requires explicit 'let \(varName): mut T' annotation"
            )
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
        _ = try checkMutableLValue(inner, operation: .mutatingMethod("mut"), ctx: &ctx)
        if let path = resolveAccessPath(for: inner, ctx: ctx) {
            try checkBorrowLocks(accessing: path, through: inner, isWrite: true, ctx: ctx)
            if ctx.flow.iteratedPaths.contains(where: { $0.overlaps(path) }) {
                throw LilaCompileError.pointerError(
                    "cannot mutably borrow '\(varName)' while iterating over its source in 'for..in'"
                )
            }
        }
        ctx.lastExprProvenance = []
        let (checkedInner, innerType, innerIso) = try checkExprFull(inner, expectedType: nil, ctx: &ctx)
        var prov = ctx.lastExprProvenance
        if let syncHit = containsSyncPtr(innerType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            throw LilaCompileError.pointerError(
                "cannot create 'mut' borrow of type containing '\(syncHit)'"
            )
        }
        if innerType != targetPointee {
            guard case .pointer(let innerPK, let innerPointee) = innerType,
                  innerPK.isMutable,
                  innerPointee == targetPointee else {
                throw LilaCompileError.typeMismatch(
                    expected: targetType.descriptionName,
                    actual: LilaType.pointer(.local(isMutable: true), innerType).descriptionName
                )
            }
        }
        if let origin = innerIso {
            throw LilaCompileError.isolationError(
                "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be bound to 'mut' alias '\(varName)'"
            )
        }
        if let p = resolveAccessPath(for: inner, ctx: ctx) {
            prov.append(ProvenanceRoot(path: p, mode: .exclusive))
        }
        prov = mergeProvenanceRoots(prov)
        return (.mutBorrow(checkedInner), targetType, prov, nil)
    }

    static func checkOptionalTake(
        targetExpr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType) {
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
        if ctx.callable.isPure {
            throw LilaCompileError.pureViolation(reason: "pure function cannot extract via destructive 'take'")
        }

        ctx.lastExprProvenance = []
        let (checkedTarget, targetType, _) = try checkExprFull(targetExpr, expectedType: nil, ctx: &ctx)
        if case .pointer(let pk, let inner) = targetType, pk.isLocal && pk.isMutable,
           case .pointer(.single, _) = inner {
            throw LilaCompileError.pointerError(
                "'take' cannot extract from '\(targetType.descriptionName)'; wrap the slot in 'Optional<single \(inner.pointerKind?.isMutable == true ? "mut" : "const") ptr ...>' instead"
            )
        }

        let optType: LilaType
        if case .pointer(let pk, let inner) = targetType, pk.isLocal && pk.isMutable, isOptionalSinglePtr(inner) != nil {
            optType = inner
        } else if isOptionalSinglePtr(targetType) != nil {
            optType = targetType
        } else {
            throw LilaCompileError.pointerError(
                "'take' applies only to 'single (const | mut) ptr' variables and 'Optional<single (const | mut) ptr>' places, found '\(targetType.descriptionName)'"
            )
        }

        var validatedViaTakeParam = false
        if case .variable(let varName) = targetExpr,
           let (binding, depth) = ctx.program.env.lookupVariableWithDepth(varName),
           binding.isTakeParam {
            try checkWhereCaptureAllowed(name: varName, depth: depth, ctx: ctx)
            if ctx.closureCapturedVarNames.contains(varName) {
                throw LilaCompileError.closureError(
                    "'\(varName)' is captured by the closure and cannot be extracted via 'take' inside it"
                )
            }
            if let callableDepth = ctx.callable.scopeDepth, depth > 0 && depth < callableDepth {
                throw LilaCompileError.closureError(
                    "'\(varName)' is used in the closure or nested function but not in its capture list"
                )
            }
            try checkVariableAccessEffects(name: varName, depth: depth, binding: binding, isWrite: true, ctx: ctx)
            validatedViaTakeParam = true
        }
        if !validatedViaTakeParam {
            _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod("take"), ctx: &ctx)
        }

        if let recvPath = resolveAccessPath(for: targetExpr, ctx: ctx) {
            try checkBorrowLocks(accessing: recvPath, through: targetExpr, isWrite: true, ctx: ctx)
            if ctx.flow.iteratedPaths.contains(where: { $0.overlaps(recvPath) }) {
                throw LilaCompileError.pointerError(
                    "cannot extract from 'Optional' via 'take' while iterating over it in 'for..in'"
                )
            }
        }
        try ensureIsolatedPtrAllowedInContext(optType, contextDesc: "'take'", ctx: ctx)
        ctx.lastExprProvenance = []
        return (.optionalTake(target: checkedTarget, unionType: optType), optType)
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
        let resolvedAnnotation: LilaType? = try rawType.map { rawT in
            let r = try ctx.program.env.resolveType(rawT, activeTypeParams: ctx.callable.activeTypeParams, allowInternalBuffer: ctx.callable.isInsideStdlib)
            let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
            let assocResolved = try resolveAssociatedType(selfResolved, ctx: ctx)
            return try substituteType(assocResolved, map: [:], selfType: ctx.callable.selfType, ctx: ctx)
        }
        if let t = resolvedAnnotation {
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

        let loweredVal: LilaExpr
        let finalType: LilaType
        let localOrigin: AccessPath?
        var valProvenance: [ProvenanceRoot]
        let valIsolation: IsolationOrigin?
        let valInvOrigin: InvocationOrigin?
        let valContainsLocal: Bool
        let valIsAbstractComptime: Bool

        if case .mutBorrow(let innerExpr) = valueExpr {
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
            localOrigin = resolveAccessPath(for: innerExpr, ctx: ctx)
            valProvenance = mutRes.provenance
            valIsolation = mutRes.isolation
            valInvOrigin = nil
            valContainsLocal = true
            valIsAbstractComptime = false
        } else {
            let expectedExprType: LilaType? = {
                guard let ann = resolvedAnnotation else { return nil }
                if ann.pointerKind == .local(isMutable: true) {
                    return ann
                }
                return ann.pointeeType ?? ann
            }()
            ctx.lastExprProvenance = []
            let (checkedVal, inferredType, checkedIso) = try checkExprFull(valueExpr, expectedType: expectedExprType, ctx: &ctx)
            valProvenance = ctx.lastExprProvenance
            valIsolation = checkedIso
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
            if scopeIdx == 0 && containsLocalType(inferredType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                throw LilaCompileError.pointerError("local view '\(inferredType.descriptionName)' cannot be stored in global variable '\(name)'"
                )
            }
            if case .selfRef = valueExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                )
            }
            if let origin = valIsolation, scopeIdx == 0 {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in global variable '\(name)'"
                )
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
            if let pk = finalType.pointerKind, pk.isLocal {
                if let originPath = localOrigin ?? resolveAccessPath(for: valueExpr, ctx: ctx) {
                    valProvenance.append(ProvenanceRoot(path: originPath, mode: pk.isMutable ? .exclusive : .read))
                }
                valProvenance = mergeProvenanceRoots(valProvenance)
            }
            if let origin = valIsolation {
                let isAllowedLocalViewAlias = finalType.pointerKind == .local(isMutable: false)
                if !isAllowedLocalViewAlias {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in variable '\(name)'"
                    )
                }
            }
            if resolvedAnnotation == nil {
                if finalType == .void || ctx.program.env.eraseToRuntimeType(finalType) == .void {
                    throw LilaCompileError.voidVariable(name)
                }
                try forbidComptimeOnlyTypeAtRuntime(finalType, contextDesc: "variable '\(name)'", allowComptimeOnly: ctx.callable.isInComptimeContext)
            }
        }
        if scopeIdx == 0 {
            try forbidIsolatedPtrEverywhere(finalType, contextDesc: "global variable '\(name)'", ctx: ctx)
            recordVariableEscape(valueExpr, type: finalType, context: "global variable '\(name)'", ctx: &ctx)
        } else {
            try ensureIsolatedPtrAllowedInContext(finalType, contextDesc: "variable '\(name)'", ctx: ctx)
        }

        let storedInvOrigin: InvocationOrigin? = {
            if case .pointer(_, .invocation) = finalType {
                return valInvOrigin ?? .unknown(reason: "expression is not a statically known invocation")
            }
            return nil
        }()
        if name == "_" {
            if LilaStrictnessTracker.isResultType(finalType) {
                ctx.program.strictness.recordExplicitResultDiscard(
                    bindingName: "_",
                    level: ctx.callable.strictness,
                    suppress: ctx.callable.isCheckingMonomorphizedCopy
                )
            }
        } else {
            ctx.program.env.scopes[scopeIdx].variables[name] = CheckedVarBinding(
                type: finalType,
                isMutable: isMutable,
                localOrigin: localOrigin,
                localProvenance: valProvenance,
                isolationOrigin: valIsolation,
                invocationOrigin: storedInvOrigin,
                containsLocalAccess: valContainsLocal,
                isAbstractComptimeInvocation: valIsAbstractComptime
            )
            if !valProvenance.isEmpty {
                ctx.flow.activeBorrowLocks.append(ActiveBorrowLock(ownerScopeDepth: scopeIdx, ownerVarName: name, roots: valProvenance))
            }
            if case .intrinsicCall(let intrName, _, _) = loweredVal, intrName == "__bufTake" {
                ctx.flow.bufTakeVariables.insert(VarKey(scopeDepth: scopeIdx, name: name))
            }
            if let origin = valIsolation {
                ctx.flow.isolatedVariables[VarKey(scopeDepth: scopeIdx, name: name)] = origin
            }
            let isModuleConst: Bool
            if scopeIdx == 0, let tree = ctx.program.env.moduleTree, let info = tree.declVisibilityMap[name] {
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
                    trackUnexaminedResult: (scopeIdx > 0)
                )
            }
        }
        let erasedType = ctx.program.env.eraseToRuntimeType(finalType)
        return isMutable
            ? .varDecl(name: name, type: erasedType, value: loweredVal)
            : .letDecl(name: name, type: erasedType, value: loweredVal)
    }

    // MARK: Mutability Verification

    enum LValueOperation {
        case fieldAssignment(String)
        case mutatingMethod(String)
    }

    static func checkMutableLValue(
        _ target: LilaExpr,
        operation: LValueOperation,
        ctx: inout CheckContext
    ) throws -> LValueInfo {
        switch target {
        case .selfRef:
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
            switch operation {
            case .fieldAssignment(let member):
                guard selfMode != .readOnly else {
                    throw LilaCompileError.mutatingInNonMutatingMethod(member: member)
                }
                if ctx.callable.isPure && selfMode != .initializing {
                    throw LilaCompileError.pureViolation(reason: "pure function cannot mutate 'self' field '\(member)'")
                }
                if selfMode == .mutating {
                    ctx.callable.methodMutatedSelf = true
                }
                return LValueInfo(type: selfType, canAssignLetField: selfMode == .initializing)
            case .mutatingMethod(let method):
                guard selfMode != .readOnly else {
                    throw LilaCompileError.mutatingInNonMutatingMethod(member: method)
                }
                if ctx.callable.isPure {
                    throw LilaCompileError.pureViolation(reason: "pure function cannot call mutating method '\(method)' on 'self'")
                }
                if selfMode == .mutating {
                    ctx.callable.methodMutatedSelf = true
                }
                return LValueInfo(type: selfType, canAssignLetField: false)
            }

        case .variable(let name):
            guard let (binding, depth) = ctx.program.env.lookupVariableWithDepth(name) else {
                throw LilaCompileError.undefinedVariable(name)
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
            if case .pointer(let ptrKind, let pointee) = binding.type {
                if ptrKind == .isolated {
                    guard ctx.callable.isInIsolatedMutableContext else {
                        throw LilaCompileError.pointerError("cannot mutate through 'isolated ptr' inside a non-mutating method; declare the method 'mutating fn'"
                        )
                    }
                } else if !ptrKind.isMutable {
                    throw LilaCompileError.pointerError("cannot mutate through read-only pointer '\(name)' ('\(ptrKind.modifierDescription)')"
                    )
                }
                try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: true, ctx: ctx)
                try noteCapturedPointerMutation(name: name, ctx: &ctx)
                if case .pointer(let innerK, let innerPt) = pointee {
                    guard innerK.isMutable else {
                        throw LilaCompileError.pointerError("cannot mutate through read-only nested pointer '\(name)' ('\(innerK.modifierDescription)')"
                        )
                    }
                    return LValueInfo(type: innerPt, canAssignLetField: false)
                }
                return LValueInfo(type: pointee, canAssignLetField: false)
            }
            if ctx.closureCapturedVarNames.contains(name) {
                throw LilaCompileError.closureError(
                    "cannot mutate captured value '\(name)'; closures in v1 may only mutate through an owned 'single mut ptr'"
                )
            }
            guard binding.isMutable else {
                throw LilaCompileError.cannotAssignToImmutableVariable(name)
            }
            ctx.program.strictness.markVariableMutated(scopeDepth: depth, name: name)
            try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: true, ctx: ctx)
            return LValueInfo(type: binding.type, canAssignLetField: false)

        case .memberAccess(let innerTarget, let member):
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
                        if case .single(isMutable: true) = pKind {
                            throw LilaCompileError.pointerError("cannot mutate through 'single mut ptr' field '\(member)' of read-only container"
                            )
                        }
                        if !pKind.isMutable {
                            throw LilaCompileError.pointerError("cannot mutate through read-only pointer field '\(member)' ('\(pKind.modifierDescription)')"
                            )
                        }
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
                        if case .single(isMutable: true) = pKind {
                            throw LilaCompileError.pointerError("cannot mutate through 'single mut ptr' field '\(member)' of read-only container"
                            )
                        }
                        if !pKind.isMutable {
                            throw LilaCompileError.pointerError("cannot mutate through read-only pointer field '\(member)' ('\(pKind.modifierDescription)')"
                            )
                        }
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
                if case .pointer(let pKind, let pointee) = fieldDef.type {
                    if pKind == .isolated {
                        guard ctx.callable.isInIsolatedMutableContext else {
                            throw LilaCompileError.pointerError("cannot mutate through 'isolated ptr' field '\(member)' inside a non-mutating method"
                            )
                        }
                    } else if !pKind.isMutable {
                        throw LilaCompileError.pointerError("cannot mutate through read-only pointer field '\(member)'"
                        )
                    }
                    return LValueInfo(type: pointee, canAssignLetField: false)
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
                if case .pointer(let pKind, let pointee) = fieldDef.type {
                    if pKind == .isolated {
                        guard ctx.callable.isInIsolatedMutableContext else {
                            throw LilaCompileError.pointerError("cannot mutate through 'isolated ptr' field '\(member)' inside a non-mutating method"
                            )
                        }
                    } else if !pKind.isMutable {
                        throw LilaCompileError.pointerError("cannot mutate through read-only pointer field '\(member)'"
                        )
                    }
                    return LValueInfo(type: pointee, canAssignLetField: false)
                }
                guard fieldDef.isMutable || innerInfo.canAssignLetField else {
                    throw LilaCompileError.cannotAssignToImmutableField(type: innerInfo.type.descriptionName, field: member)
                }
                return LValueInfo(type: fieldDef.type, canAssignLetField: false)
            } else {
                throw LilaCompileError.typeMismatch(expected: "struct or object", actual: innerInfo.type.descriptionName)
            }

        default:
            if let (_, exprType) = try? checkExpr(target, expectedType: nil, ctx: &ctx) {
                if case .pointer(.isolated, let pointee) = exprType {
                    guard ctx.callable.isInIsolatedMutableContext else {
                        throw LilaCompileError.pointerError("cannot mutate through 'isolated ptr' inside a non-mutating method; declare the method 'mutating fn'"
                        )
                    }
                    return LValueInfo(type: pointee, canAssignLetField: false)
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
    }

}
