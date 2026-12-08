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

    // MARK: Flow-Sensitive Branch & Loop Helpers

    struct FlowSnapshot {
        let movedVariables: Set<VarKey>
        let unexaminedResults: Set<VarKey>
        let initState: InitDefiniteState?
        let invocationVars: InvocationVarSnapshot

        static func capture(from ctx: CheckContext, filterBelowScopeCount: Int? = nil) -> FlowSnapshot {
            let moved: Set<VarKey>
            let unexamined: Set<VarKey>
            if let limit = filterBelowScopeCount {
                moved = ctx.movedVariables.filter { $0.scopeDepth < limit }
                unexamined = ctx.strictness.unexaminedResults.filter { $0.scopeDepth < limit }
            } else {
                moved = ctx.movedVariables
                unexamined = ctx.strictness.unexaminedResults
            }
            return FlowSnapshot(
                movedVariables: moved,
                unexaminedResults: unexamined,
                initState: ctx.initState,
                invocationVars: snapshotInvocationVarStates(in: ctx.env)
            )
        }

        func restore(into ctx: inout CheckContext) {
            ctx.movedVariables = movedVariables
            ctx.strictness.unexaminedResults = unexaminedResults
            ctx.initState = initState
            restoreInvocationVarStates(invocationVars, into: &ctx.env)
        }

        static func joinIfElse(
            baseline: FlowSnapshot,
            thenState: FlowSnapshot,
            thenExits: Bool,
            elseState: FlowSnapshot,
            elseExits: Bool,
            into ctx: inout CheckContext
        ) {
            if thenExits && elseExits {
                ctx.movedVariables = thenState.movedVariables.intersection(elseState.movedVariables)
                ctx.strictness.unexaminedResults = thenState.unexaminedResults.union(elseState.unexaminedResults)
                ctx.initState = baseline.initState
                restoreInvocationVarStates(baseline.invocationVars, into: &ctx.env)
            } else if thenExits {
                elseState.restore(into: &ctx)
            } else if elseExits {
                thenState.restore(into: &ctx)
            } else {
                ctx.movedVariables = thenState.movedVariables.union(elseState.movedVariables)
                ctx.strictness.unexaminedResults = thenState.unexaminedResults.union(elseState.unexaminedResults)
                if var joined = baseline.initState, let thenInit = thenState.initState, let elseInit = elseState.initState {
                    joined.definitelyInitialized = thenInit.definitelyInitialized.intersection(elseInit.definitelyInitialized)
                    joined.maybeAssignedLetFields = thenInit.maybeAssignedLetFields.union(elseInit.maybeAssignedLetFields)
                    ctx.initState = joined
                }
                mergeInvocationVarStates([thenState.invocationVars, elseState.invocationVars], into: &ctx.env)
            }
        }

        static func joinArms(
            baseline: FlowSnapshot,
            arms: [(state: FlowSnapshot, exits: Bool)],
            into ctx: inout CheckContext
        ) {
            var joinedMoved: Set<VarKey>? = nil
            var joinedUnexamined: Set<VarKey>? = nil
            var joinedDefInit: Set<String>? = nil
            var joinedMaybeLet: Set<String> = baseline.initState?.maybeAssignedLetFields ?? []
            var nonExitingInv: [InvocationVarSnapshot] = []

            for (state, exits) in arms where !exits {
                joinedMoved = joinedMoved?.union(state.movedVariables) ?? state.movedVariables
                joinedUnexamined = joinedUnexamined?.union(state.unexaminedResults) ?? state.unexaminedResults
                if let armInit = state.initState {
                    joinedDefInit = joinedDefInit?.intersection(armInit.definitelyInitialized) ?? armInit.definitelyInitialized
                    joinedMaybeLet.formUnion(armInit.maybeAssignedLetFields)
                }
                nonExitingInv.append(state.invocationVars)
            }

            ctx.strictness.unexaminedResults = joinedUnexamined ?? baseline.unexaminedResults.filter { $0.scopeDepth < ctx.env.scopes.count }
            ctx.movedVariables = joinedMoved ?? baseline.movedVariables
            if !nonExitingInv.isEmpty {
                mergeInvocationVarStates(nonExitingInv, into: &ctx.env)
            } else {
                restoreInvocationVarStates(baseline.invocationVars, into: &ctx.env)
            }
            if var st = baseline.initState {
                st.definitelyInitialized = joinedDefInit ?? st.definitelyInitialized
                st.maybeAssignedLetFields = joinedMaybeLet
                ctx.initState = st
            }
        }
    }

    static func checkLoopBody(
        body: [LilaStmt],
        ctx: inout CheckContext,
        setupScope: (inout CheckContext, Int) throws -> Void = { _, _ in },
        cleanupScope: ((inout CheckContext, Int) -> Void)? = nil
    ) throws -> [LilaStmt] {
        let beforeLoop = ctx.movedVariables
        let savedLoopCheck = ctx.activeLoopMovedCheck
        let beforeLoopUnexamined = ctx.strictness.unexaminedResults
        let savedLoopBodyDepth = ctx.currentLoopBodyScopeDepth
        let beforeInitState = ctx.initState
        let savedLoopInitCheck = ctx.activeLoopInitCheck
        let beforeLoopInv = snapshotInvocationVarStates(in: ctx.env)
        if let initBefore = beforeInitState {
            ctx.activeLoopInitCheck = (baselineMaybeLet: initBefore.maybeAssignedLetFields, baselineDefInit: initBefore.definitelyInitialized)
        }
        ctx.env.pushScope()
        let bodyScopeDepth = ctx.env.scopes.count - 1
        ctx.loopDepth += 1
        ctx.currentLoopBodyScopeDepth = bodyScopeDepth
        ctx.activeLoopMovedCheck = (bodyScopeDepth: bodyScopeDepth, baseline: beforeLoop)
        let loweredBody: [LilaStmt]
        do {
            try setupScope(&ctx, bodyScopeDepth)
            loweredBody = try checkStatementList(body, ctx: &ctx)
        } catch {
            cleanupScope?(&ctx, bodyScopeDepth)
            ctx.currentLoopBodyScopeDepth = savedLoopBodyDepth
            ctx.activeLoopMovedCheck = savedLoopCheck
            ctx.activeLoopInitCheck = savedLoopInitCheck
            ctx.loopDepth -= 1
            ctx.popScope()
            throw error
        }
        cleanupScope?(&ctx, bodyScopeDepth)
        ctx.currentLoopBodyScopeDepth = savedLoopBodyDepth
        ctx.activeLoopMovedCheck = savedLoopCheck
        ctx.activeLoopInitCheck = savedLoopInitCheck
        ctx.loopDepth -= 1
        ctx.popScope()

        ctx.strictness.unexaminedResults = beforeLoopUnexamined.union(
            ctx.strictness.unexaminedResults.filter { $0.scopeDepth < bodyScopeDepth }
        )
        degradeLoopInvocationStates(before: beforeLoopInv, into: &ctx.env)
        let afterBody = ctx.movedVariables.filter { $0.scopeDepth < bodyScopeDepth }
        let newlyMovedOuter = afterBody.subtracting(beforeLoop)
        if let movedKey = newlyMovedOuter.sorted(by: { $0.name < $1.name }).first,
           !branchAlwaysExits(body) {
            throw LilaCompileError.pointerError("variable '\(movedKey.name)' declared outside loop cannot be moved via 'take' inside the loop without reassignment before the end of the iteration"
            )
        }
        if var initBefore = beforeInitState, let initAfter = ctx.initState {
            let newlyAssignedLet = initAfter.maybeAssignedLetFields.subtracting(initBefore.maybeAssignedLetFields)
            if !branchAlwaysExits(body), let letField = newlyAssignedLet.sorted().first {
                throw LilaCompileError.cannotAssignToImmutableField(type: initBefore.objectName, field: letField)
            }
            initBefore.maybeAssignedLetFields = initAfter.maybeAssignedLetFields
            ctx.initState = initBefore
        }
        ctx.movedVariables = beforeLoop.union(afterBody)
        return loweredBody
    }

    // MARK: Statement Checking & Lowering

    static func isolatedFieldAccessError(
        target: LilaExpr,
        objName: String,
        fieldName: String,
        ctx: CheckContext
    ) -> LilaCompileError {
        if ctx.currentObjectType == objName {
            if ctx.selfMode == nil {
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
            if ctx.env.stdlibCanonicalNames.contains(name) {
                return try ctx.withSavedState { ctx in
                    ctx.isInsideStdlib = true
                    return try checkVarBinding(name: name, rawType: rawType, valueExpr: valueExpr, isMutable: false, ctx: &ctx)
                }
            }
            return try checkVarBinding(name: name, rawType: rawType, valueExpr: valueExpr, isMutable: false, ctx: &ctx)

        case .varDecl(let name, let rawType, let valueExpr):
            return try checkVarBinding(name: name, rawType: rawType, valueExpr: valueExpr, isMutable: true, ctx: &ctx)

        case .assignment(let name, let valueExpr):
            guard let (binding, depth) = ctx.env.lookupVariableWithDepth(name) else {
                throw LilaCompileError.undefinedVariable(name)
            }
            try checkWhereCaptureAllowed(name: name, depth: depth, ctx: ctx)
            if ctx.isInStructDeinit, depth == ctx.structDeinitFieldScopeDepth, ctx.structDeinitFields.contains(name) {
                return try checkStatement(.memberAssignment(target: .selfRef, member: name, value: valueExpr), ctx: &ctx)
            }
            if depth == ctx.structDeinitFieldScopeDepth, ctx.structDeinitFields.contains(name), ctx.enclosingLocalSelfContext {
                throw LilaCompileError.pointerError("nested function cannot capture field '\(name)' of 'self' from 'deinit'"
                )
            }
            if let callableDepth = ctx.currentCallableScopeDepth, depth > 0 && depth < callableDepth {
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
            if ctx.iteratedPaths.contains(where: { $0.overlaps(targetPath) }) {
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
            if depth == 0 && (containsLocalType(valType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) || !valProvenance.isEmpty) {
                throw LilaCompileError.pointerError("local view '\(valType.descriptionName)' cannot be stored in global variable '\(name)'"
                )
            }
            if case .selfRef = valueExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                )
            }
            let isLocalMultipleTarget = (binding.type.pointerKind == .local(isMutable: false))
            if let origin = valIsolation {
                if depth == 0 {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in global variable '\(name)'"
                    )
                }
                if let escapeCtx = ctx.escapedVariables[targetKey] {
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
            if isLocalMultipleTarget && depth == ctx.env.scopes.count - 1 {
                ctx.env.scopes[depth].variables[name] = CheckedVarBinding(
                    type: binding.type,
                    isMutable: binding.isMutable,
                    localOrigin: newLocalOrigin,
                    localProvenance: valProvenance,
                    isolationOrigin: valIsolation
                )
                if let origin = valIsolation {
                    ctx.isolatedVariables[targetKey] = origin
                } else {
                    ctx.isolatedVariables.removeValue(forKey: targetKey)
                }
            } else if case .pointer(_, .invocation) = binding.type {
                ctx.env.scopes[depth].variables[name] = CheckedVarBinding(
                    type: binding.type,
                    isMutable: binding.isMutable,
                    localOrigin: binding.localOrigin,
                    localProvenance: valProvenance,
                    isolationOrigin: binding.isolationOrigin,
                    invocationOrigin: .unknown(reason: "variable '\(name)' was reassigned"),
                    containsLocalAccess: binding.containsLocalAccess || valContainsLocal
                )
            } else if containsLocalType(binding.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) || !valProvenance.isEmpty {
                for root in valProvenance {
                    if root.path.rootScopeDepth == tempRootDepth || root.path.rootScopeDepth > depth {
                        throw LilaCompileError.pointerError("cannot assign local view depending on '\(root.path.rootName)' to outer-scope variable '\(name)'"
                        )
                    }
                }
                let filteredProv = valProvenance.filter { !($0.path.rootScopeDepth == depth && $0.path.rootName == name && $0.path.fields.isEmpty) }
                ctx.env.scopes[depth].variables[name] = CheckedVarBinding(
                    type: binding.type,
                    isMutable: binding.isMutable,
                    localOrigin: binding.localOrigin,
                    localProvenance: filteredProv,
                    isolationOrigin: binding.isolationOrigin,
                    invocationOrigin: binding.invocationOrigin,
                    containsLocalAccess: binding.containsLocalAccess,
                    isAbstractComptimeInvocation: binding.isAbstractComptimeInvocation
                )
                ctx.activeBorrowLocks.removeAll { $0.ownerScopeDepth == depth && $0.ownerVarName == name && $0.ownerPath == nil }
                if !filteredProv.isEmpty {
                    ctx.activeBorrowLocks.append(ActiveBorrowLock(ownerScopeDepth: depth, ownerVarName: name, ownerPath: nil, roots: filteredProv))
                }
            }
            if depth == 0 {
                recordVariableEscape(valueExpr, type: valType, context: "global variable '\(name)'", ctx: &ctx)
            }
            ctx.strictness.markVariableMutated(scopeDepth: depth, name: name)
            ctx.strictness.handleVariableOverwrite(
                scopeDepth: depth,
                name: name,
                newType: finalType,
                rhsIsVariableTransfer: true,
                rhsExpr: valueExpr,
                level: ctx.currentStrictness,
                suppress: ctx.isCheckingMonomorphizedCopy,
                env: ctx.env
            )
            ctx.movedVariables.remove(targetKey)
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
                if ctx.iteratedPaths.contains(where: { $0.overlaps(fieldPath) }) {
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
                if case .selfRef = valueExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if let origin = valIsolation {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in field '\(targetType.descriptionName).\(member)'"
                    )
                }
                if containsLocalType(valType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    throw LilaCompileError.pointerError("local type '\(valType.descriptionName)' cannot be stored in field '\(targetType.descriptionName).\(member)'"
                    )
                }
                try checkNoLocalInvocationEscape(valueExpr, context: "field '\(targetType.descriptionName).\(member)'", ctx: ctx)
                guard isTypeAssignable(valType, to: fieldCap.type) || ctx.env.isImmediateNewtypeConversion(from: valType, to: fieldCap.type) else {
                    throw LilaCompileError.typeMismatch(expected: fieldCap.type.descriptionName, actual: valType.descriptionName)
                }
                if !isTypeAssignable(valType, to: fieldCap.type) {
                    try checkImplicitNewtypeConversion(from: valType, to: fieldCap.type, ctx: &ctx)
                }
                recordVariableEscape(valueExpr, type: valType, context: "field '\(targetType.descriptionName).\(member)'", ctx: &ctx)
                ctx.strictness.consumeResultValueIfVariable(valueExpr, env: ctx.env)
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
                if case .selfRef = valueExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if !structDef.isLocal, let origin = valIsolation {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in field '\(structDef.name).\(member)'"
                    )
                }
                if !structDef.isLocal && containsLocalType(valType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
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
                    ctx.activeBorrowLocks.removeAll { $0.ownerPath == dstPath }
                    if !filteredProv.isEmpty {
                        ctx.activeBorrowLocks.append(ActiveBorrowLock(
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
                    if !isLiteralSelf || ctx.currentObjectType != objDef.name {
                        throw isolatedFieldAccessError(target: target, objName: objDef.name, fieldName: member, ctx: ctx)
                    }
                } else if fieldDef.visibility == .private && ctx.currentObjectType != objDef.name {
                    throw LilaCompileError.inaccessibleMember(type: targetType.descriptionName, member: member)
                }
                if !fieldDef.isMutable {
                    if !lvalue.canAssignLetField {
                        throw LilaCompileError.cannotAssignToImmutableField(type: targetType.descriptionName, field: member)
                    }
                    if isLiteralSelf, let initState = ctx.initState, initState.maybeAssignedLetFields.contains(member) {
                        throw LilaCompileError.cannotAssignToImmutableField(type: targetType.descriptionName, field: member)
                    }
                }
                let expectedFieldExprType = fieldDef.type.pointeeType ?? fieldDef.type
                let (checkedVal, valType, valIsolation) = try checkExprFull(valueExpr, expectedType: expectedFieldExprType, ctx: &ctx)
                if case .selfRef = valueExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if !objDef.isLocal, let origin = valIsolation {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in field '\(objDef.name).\(member)'"
                    )
                }
                if !objDef.isLocal && containsLocalType(valType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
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
                if isLiteralSelf && ctx.initState != nil {
                    ctx.initState?.definitelyInitialized.insert(member)
                    if !fieldDef.isMutable {
                        ctx.initState?.maybeAssignedLetFields.insert(member)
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
            let baseline = FlowSnapshot.capture(from: ctx)
            ctx.env.pushScope()
            let loweredThen = try checkStatementList(thenBranch, ctx: &ctx)
            ctx.popScope()
            let thenState = FlowSnapshot.capture(from: ctx, filterBelowScopeCount: ctx.env.scopes.count)
            let thenExits = branchAlwaysExits(thenBranch)

            var loweredElse: [LilaStmt]? = nil
            // When there is no `else`, `elseState` equals the baseline filtered below current scope depth.
            var elseState = FlowSnapshot(
                movedVariables: baseline.movedVariables,
                unexaminedResults: baseline.unexaminedResults.filter { $0.scopeDepth < ctx.env.scopes.count },
                initState: baseline.initState,
                invocationVars: baseline.invocationVars
            )
            var elseExits = false
            if let elseBranch = elseBranch {
                baseline.restore(into: &ctx)
                ctx.env.pushScope()
                loweredElse = try checkStatementList(elseBranch, ctx: &ctx)
                ctx.popScope()
                elseState = FlowSnapshot.capture(from: ctx, filterBelowScopeCount: ctx.env.scopes.count)
                elseExits = branchAlwaysExits(elseBranch)
            }
            FlowSnapshot.joinIfElse(
                baseline: baseline,
                thenState: thenState,
                thenExits: thenExits,
                elseState: elseState,
                elseExits: elseExits,
                into: &ctx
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
                ctx.env.scopes[scopeIdx].variables[varName] = CheckedVarBinding(type: startType, isMutable: false)
                ctx.strictness.registerLocal(
                    scopeDepth: scopeIdx,
                    name: varName,
                    isMutable: false,
                    isEntryGlobal: false,
                    type: startType,
                    level: ctx.currentStrictness,
                    trackUnexaminedResult: false
                )
            }
            return .forLoop(varName: varName, start: loweredStart, end: loweredEnd, body: loweredBody)

        case .forRangeLoop(let varName, let startExpr, let endExpr, let isInclusive, let body):
            let (checkedStart, startType) = try checkExpr(startExpr, expectedType: nil, ctx: &ctx)
            let (checkedEnd, _) = try checkExpr(endExpr, expectedType: startType, ctx: &ctx)
            ctx.env.pushScope()
            let scopeIdx = ctx.env.scopes.count - 1
            ctx.env.scopes[scopeIdx].variables[varName] = CheckedVarBinding(type: startType, isMutable: false)
            ctx.loopDepth += 1
            let loweredBody = try checkStatementList(body, ctx: &ctx)
            ctx.loopDepth -= 1
            ctx.popScope()
            return .forRangeLoop(varName: varName, start: checkedStart, end: checkedEnd, isInclusive: isInclusive, body: loweredBody)

        case .forEachLoop(let varName, let mode, let collectionExpr, let body):
            return try checkForEachLoop(varName: varName, mode: mode, collectionExpr: collectionExpr, body: body, ctx: &ctx)

        case .breakStmt:
            guard ctx.loopDepth > 0 else {
                throw LilaCompileError.invalidControlFlow("break outside of loop")
            }
            if let minDepth = ctx.currentLoopBodyScopeDepth {
                ctx.strictness.checkEarlyExitUnexaminedResults(
                    minScopeDepth: minDepth,
                    excludingReturnedExpr: nil,
                    env: ctx.env,
                    suppress: ctx.isCheckingMonomorphizedCopy
                )
            }
            return .breakStmt

        case .continueStmt:
            guard ctx.loopDepth > 0 else {
                throw LilaCompileError.invalidControlFlow("continue outside of loop")
            }
            if let minDepth = ctx.currentLoopBodyScopeDepth {
                ctx.strictness.checkEarlyExitUnexaminedResults(
                    minScopeDepth: minDepth,
                    excludingReturnedExpr: nil,
                    env: ctx.env,
                    suppress: ctx.isCheckingMonomorphizedCopy
                )
            }
            if let loopCheck = ctx.activeLoopMovedCheck {
                let newlyMovedOuter = ctx.movedVariables
                    .filter { $0.scopeDepth < loopCheck.bodyScopeDepth }
                    .subtracting(loopCheck.baseline)
                if let movedKey = newlyMovedOuter.sorted(by: { $0.name < $1.name }).first {
                    throw LilaCompileError.pointerError("variable '\(movedKey.name)' declared outside loop cannot remain moved at 'continue' without reassignment"
                    )
                }
            }
            if let loopInitCheck = ctx.activeLoopInitCheck, let initCurr = ctx.initState {
                let newlyAssignedLet = initCurr.maybeAssignedLetFields.subtracting(loopInitCheck.baselineMaybeLet)
                if let letField = newlyAssignedLet.sorted().first {
                    throw LilaCompileError.cannotAssignToImmutableField(type: initCurr.objectName, field: letField)
                }
            }
            return .continueStmt

        case .returnStmt(let expr):
            guard let expectedRet = ctx.currentReturnType else {
                throw LilaCompileError.returnOutsideFunction
            }
            if let expr = expr {
                let isInferringRet = (expectedRet == .inferred)
                let expectedExprType: LilaType? = isInferringRet ? nil : (expectedRet.pointeeType ?? expectedRet)
                ctx.lastExprProvenance = []
                let (checkedExpr, exprType, exprIsolation) = try checkExprFull(expr, expectedType: expectedExprType, ctx: &ctx)
                let retProvenance = ctx.lastExprProvenance
                if case .selfRef = expr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if let origin = exprIsolation {
                    let allowLocalLifetimeReturn = !isInferringRet
                        && ctx.currentCallableLifetime != nil
                        && (containsLocalType(exprType, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
                            || containsLocalType(expectedRet, env: ctx.env, activeTypeParams: ctx.activeTypeParams))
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
                    if exprType.pointerKind?.isLocal == true || containsLocalType(exprType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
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
                    ctx.strictness.checkEarlyExitUnexaminedResults(
                        minScopeDepth: ctx.currentCallableScopeDepth ?? 1,
                        excludingReturnedExpr: expr,
                        env: ctx.env,
                        suppress: ctx.isCheckingMonomorphizedCopy
                    )
                    return .returnStmt(finalExpr)
                }
                let hasLifetime = (ctx.currentCallableLifetime != nil)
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
                if containsLocalType(expectedRet, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
                    || containsLocalType(exprType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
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
                        callableName: ctx.currentCallableKey ?? "<function>",
                        allowedSources: ctx.currentCallableLifetime,
                        paramScopeDepth: ctx.currentParamScopeDepth ?? (ctx.currentCallableScopeDepth ?? 1),
                        ctx: ctx
                    )
                }
                if !hasLifetime || !containsLocalType(exprType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    recordVariableEscape(expr, type: exprType, context: "return statement", ctx: &ctx)
                }
                ctx.strictness.checkEarlyExitUnexaminedResults(
                    minScopeDepth: ctx.currentCallableScopeDepth ?? 1,
                    excludingReturnedExpr: expr,
                    env: ctx.env,
                    suppress: ctx.isCheckingMonomorphizedCopy
                )
                return .returnStmt(finalExpr)
            } else {
                if expectedRet == .inferred {
                    ctx.closureInferredReturnTypes?.append(.void)
                    ctx.strictness.checkEarlyExitUnexaminedResults(
                        minScopeDepth: ctx.currentCallableScopeDepth ?? 1,
                        excludingReturnedExpr: nil,
                        env: ctx.env,
                        suppress: ctx.isCheckingMonomorphizedCopy
                    )
                    return .returnStmt(nil)
                }
                guard expectedRet == .void else {
                    throw LilaCompileError.typeMismatch(expected: expectedRet.descriptionName, actual: "Void")
                }
                if let initState = ctx.initState, let missing = initState.firstUninitializedField() {
                    throw LilaCompileError.uninitializedField(type: initState.objectName, field: missing)
                }
                ctx.strictness.checkEarlyExitUnexaminedResults(
                    minScopeDepth: ctx.currentCallableScopeDepth ?? 1,
                    excludingReturnedExpr: nil,
                    env: ctx.env,
                    suppress: ctx.isCheckingMonomorphizedCopy
                )
                return .returnStmt(nil)
            }

        case .funcDecl(let vis, _, let isComptime, let name, _, _, _, let body, let whereDecls):
            return try checkFuncDeclStmt(visibility: vis, isComptime: isComptime, name: name, body: body, whereDecls: whereDecls, ctx: &ctx)

        case .structDecl(let vis, let isLocal, let name, _, _, _, _):
            let scopeIdx = ctx.env.scopes.count - 1
            guard let def = ctx.env.scopes[scopeIdx].structs[name] else {
                throw LilaCompileError.undefinedType(name)
            }
            if !def.typeParams.isEmpty {
                return nil
            }
            var loweredDeinit: [LilaStmt]? = nil
            if let rawDeinit = def.deinitBody {
                loweredDeinit = try ctx.withSavedState { ctx in
                    ctx.resetStatementWhereState()
                    ctx.activeBorrowLocks = []
                    ctx.lastExprProvenance = []
                    ctx.currentCallableLifetime = nil
                    ctx.currentStrictness = ctx.declStrictness[name] ?? ctx.currentStrictness
                    if ctx.env.stdlibCanonicalNames.contains(name) {
                        ctx.isInsideStdlib = true
                    }
                    let deinitKey = "deinit:\(name)"
                    ctx.currentCallableKey = deinitKey
                    ctx.currentSyncObjectName = nil
                    ctx.isInsideSyncContext = false
                    ctx.env.syncCallGraph.setDisplayName("\(name).deinit", for: deinitKey)
                    ctx.currentReturnType = .void
                    ctx.currentObjectType = nil
                    ctx.currentSelfType = .custom(name)
                    ctx.selfMode = .deinitializing
                    ctx.enclosingLocalSelfContext = false
                    ctx.initState = nil
                    ctx.activeLoopInitCheck = nil
                    ctx.isInStructDeinit = true
                    ctx.loopDepth = 0
                    ctx.currentAllowedEffects = .all
                    ctx.currentIsPure = false
                    ctx.isInComptimeContext = false
                    ctx.env.pushScope()
                    defer { ctx.popScope() }
                    let fieldScopeIdx = ctx.env.scopes.count - 1
                    ctx.structDeinitFieldScopeDepth = fieldScopeIdx
                    ctx.structDeinitFields = Set(def.fields.map(\.name))
                    for field in def.fields {
                        let origin: IsolationOrigin? = isCopyableAndPointerFree(field.type, ctx: ctx)
                            ? nil
                            : IsolationOrigin(objectName: name, fieldName: field.name, pathDescription: field.name)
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
            }
            let erasedFields = def.fields.map { LilaStructField(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type)) }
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
            ctx.env.pushScope()
            defer { ctx.popScope() }
            let loweredBody = try checkStatementList(body, ctx: &ctx)
            return .block(loweredBody)

        case .comptimeBlock(let body):
            ctx.env.pushScope()
            defer { ctx.popScope() }
            let loweredBody = try ctx.withSavedState { ctx -> [LilaStmt] in
                ctx.resetStatementWhereState()
                if !ctx.isInComptimeContext {
                    ctx.currentReturnType = nil
                    ctx.loopDepth = 0
                }
                ctx.isInComptimeContext = true
                ctx.isInComptimeBlockOrExpr = true
                ctx.currentAllowedEffects = .none
                ctx.currentIsPure = false
                return try checkStatementList(body, ctx: &ctx)
            }
            return .comptimeBlock(loweredBody)

        case .expr(let expr):
            let (loweredExpr, exprType) = try checkExpr(expr, expectedType: nil, ctx: &ctx)
            if LilaStrictnessTracker.isResultType(exprType) {
                ctx.strictness.recordDiscardedResultStmt(
                    type: exprType,
                    level: ctx.currentStrictness,
                    suppress: ctx.isCheckingMonomorphizedCopy
                )
                ctx.strictness.consumeResultValueIfVariable(expr, env: ctx.env)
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
        let scopeIdx = ctx.env.scopes.count - 1
        guard let sig = ctx.env.scopes[scopeIdx].functions[name] else {
            throw LilaCompileError.undefinedFunction(name)
        }
        if scopeIdx > 0 && ctx.whereCaptureGuard == nil && !isComptime {
            ctx.strictness.recordNestedNonCapturingFunction(
                name: name,
                level: ctx.currentStrictness,
                suppress: ctx.isCheckingMonomorphizedCopy
            )
        }
        return try ctx.withSavedState { ctx -> LilaStmt? in
            ctx.resetStatementWhereState()
            ctx.currentStrictness = ctx.declStrictness[sig.canonicalName] ?? ctx.currentStrictness
            let fnKey = "func:\(sig.callGraphID)"
            ctx.currentCallableKey = fnKey
            if ctx.isInsideSyncContext {
                ctx.env.syncCallGraph.registerSyncContextNode(fnKey, displayName: sig.canonicalName)
                ctx.currentSyncObjectName = nil
            } else {
                ctx.env.syncCallGraph.setDisplayName(sig.canonicalName, for: fnKey)
            }
            let isTopLevelMain = (name == "main" && scopeIdx == 0)
            let defaultEffects: LilaEffectSet = isTopLevelMain ? .all : .none
            let hadLocalSelf = (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing || ctx.enclosingLocalSelfContext)
            ctx.currentReturnType = sig.returnType
            if ctx.whereCaptureGuard == nil {
                ctx.currentObjectType = nil
                ctx.currentSelfType = nil
                ctx.currentAssociatedTypes = [:]
                ctx.currentIsolatedObjectName = nil
                ctx.isInIsolatedMutableContext = false
            }
            ctx.selfMode = nil
            ctx.enclosingLocalSelfContext = hadLocalSelf
            ctx.initState = nil
            ctx.activeLoopInitCheck = nil
            ctx.isInStructDeinit = false
            ctx.loopDepth = 0
            ctx.movedVariables = []
            ctx.activeLoopMovedCheck = nil
            ctx.isolatedVariables = [:]
            ctx.activeBorrowLocks = []
            ctx.lastExprProvenance = []
            ctx.isInComptimeContext = isComptime
            ctx.isInComptimeBlockOrExpr = false
            ctx.currentAllowedEffects = isComptime ? .none : sig.annotations.effectiveEffects(default: defaultEffects)
            ctx.currentIsPure = sig.annotations.isPure
            if ctx.env.stdlibCanonicalNames.contains(sig.canonicalName) {
                ctx.isInsideStdlib = true
            }
            if sig.canonicalName.hasPrefix(LilaStdlibNames.threadsPrefix) {
                ctx.isInsideStdThreadsModule = true
            }

            if !sig.typeParams.isEmpty || sig.params.contains(where: \.isComptime) {
                for tp in sig.typeParams { ctx.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
                ctx.currentCallableLifetime = effectiveLifetimeSources(
                    explicit: sig.annotations.lifetime,
                    isMethod: false,
                    isMutatingMethod: false,
                    returnType: sig.returnType,
                    env: ctx.env,
                    activeTypeParams: ctx.activeTypeParams
                )
                ctx.isCheckingAbstractComptimeFunction = sig.params.contains(where: \.isComptime)
                if !whereDecls.isEmpty {
                    let (loweredAbstract, _) = try checkCallableBodyWithWhere(
                        whereDecls: whereDecls,
                        body: body,
                        enclosingDisplayName: name,
                        enclosingParams: sig.params,
                        enclosingReturnType: sig.returnType,
                        enclosingAllowedEffects: ctx.currentAllowedEffects,
                        enclosingIsPure: ctx.currentIsPure,
                        bindComptimeTypeParams: sig.typeParams,
                        forbidComptimeParamIsolation: true,
                        discardEmittedDecls: true,
                        ctx: &ctx
                    )
                    try enforceDefiniteReturn(body: loweredAbstract, returnType: sig.returnType, callableName: name)
                    return nil
                }
                ctx.env.pushScope()
                defer { ctx.popScope() }
                let bodyScopeIdx = ctx.env.scopes.count - 1
                ctx.currentCallableScopeDepth = bodyScopeIdx
                bindComptimeParams(sig.typeParams, scopeIdx: bodyScopeIdx, ctx: &ctx)
                ctx.currentParamNames = Set(sig.params.map(\.name))
                ctx.currentParamScopeDepth = bodyScopeIdx
                for param in sig.params {
                    let isLocal = param.type.pointerKind?.isLocal ?? false
                    let invOrigin: InvocationOrigin? = (!param.isComptime && {
                        if case .pointer(_, .invocation) = param.type { return true }
                        return false
                    }()) ? .unknown(reason: "parameter '\(param.name)' is not marked 'comptime'") : nil
                    ctx.env.scopes[bodyScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(
                        for: param,
                        invocationOrigin: invOrigin,
                        containsLocalAccess: isLocal,
                        isAbstractComptimeInvocation: param.isComptime
                    )
                    ctx.strictness.registerParameter(
                        scopeDepth: bodyScopeIdx,
                        name: param.name,
                        callable: name,
                        type: param.type,
                        level: ctx.currentStrictness
                    )
                }
                let loweredAbstract = try checkStatementList(body, ctx: &ctx)
                try enforceDefiniteReturn(body: loweredAbstract, returnType: sig.returnType, callableName: name)
                return nil
            }

            ctx.currentCallableLifetime = effectiveLifetimeSources(
                explicit: sig.annotations.lifetime,
                isMethod: false,
                isMutatingMethod: false,
                returnType: sig.returnType,
                env: ctx.env,
                activeTypeParams: ctx.activeTypeParams
            )
            let loweredBody: [LilaStmt]
            if !whereDecls.isEmpty {
                (loweredBody, _) = try checkCallableBodyWithWhere(
                    whereDecls: whereDecls,
                    body: body,
                    enclosingDisplayName: name,
                    enclosingParams: sig.params,
                    enclosingReturnType: sig.returnType,
                    enclosingAllowedEffects: ctx.currentAllowedEffects,
                    enclosingIsPure: ctx.currentIsPure,
                    ctx: &ctx
                )
            } else {
                ctx.env.pushScope()
                defer { ctx.popScope() }
                let bodyScopeIdx = ctx.env.scopes.count - 1
                ctx.currentCallableScopeDepth = bodyScopeIdx
                ctx.currentParamNames = Set(sig.params.map(\.name))
                ctx.currentParamScopeDepth = bodyScopeIdx
                for param in sig.params {
                    let isLocal = param.type.pointerKind?.isLocal ?? false
                    let invOrigin: InvocationOrigin? = {
                        if case .pointer(_, .invocation) = param.type {
                            return .unknown(reason: "parameter '\(param.name)' is not marked 'comptime'")
                        }
                        return nil
                    }()
                    ctx.env.scopes[bodyScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(
                        for: param,
                        invocationOrigin: invOrigin,
                        containsLocalAccess: isLocal
                    )
                    ctx.strictness.registerParameter(
                        scopeDepth: bodyScopeIdx,
                        name: param.name,
                        callable: name,
                        type: param.type,
                        level: ctx.currentStrictness
                    )
                }
                loweredBody = try checkStatementList(body, ctx: &ctx)
            }
            try enforceDefiniteReturn(body: loweredBody, returnType: sig.returnType, callableName: name)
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
                ctx.env.comptimeFunctions[sig.canonicalName] = storedSig
                return nil
            }
            let erasedParams = sig.params.map {
                LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
            }
            let erasedRet = ctx.env.eraseToRuntimeType(sig.returnType)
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
            let rangeVar = ctx.env.freshCanonicalName(for: "$__iter_range")
            ctx.env.pushScope()
            let outerScopeIdx = ctx.env.scopes.count - 1
            ctx.env.scopes[outerScopeIdx].variables[rangeVar] = CheckedVarBinding(type: collType, isMutable: false)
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
                    ctx.env.scopes[bodyScopeIdx].variables[varName] = CheckedVarBinding(type: rangeElemType, isMutable: false)
                    ctx.strictness.registerLocal(
                        scopeDepth: bodyScopeIdx,
                        name: varName,
                        isMutable: false,
                        isEntryGlobal: false,
                        type: rangeElemType,
                        level: ctx.currentStrictness,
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
                    .letDecl(name: rangeVar, type: ctx.env.eraseToRuntimeType(collType), value: checkedColl),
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
            if let syncHit = containsSyncPtr(collType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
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
        let collVar = ctx.env.freshCanonicalName(for: "$__iter_coll")
        let lenVar = ctx.env.freshCanonicalName(for: "$__iter_len")
        let idxVar = ctx.env.freshCanonicalName(for: "$__iter_idx")

        ctx.env.pushScope()
        let outerScopeIdx = ctx.env.scopes.count - 1
        if !borrowInPlace {
            ctx.env.scopes[outerScopeIdx].variables[collVar] = CheckedVarBinding(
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

        ctx.env.scopes[outerScopeIdx].variables[lenVar] = CheckedVarBinding(type: .int64, isMutable: false)
        ctx.env.scopes[outerScopeIdx].variables[idxVar] = CheckedVarBinding(type: .int64, isMutable: false)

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
                    ctx.env.scopes[bodyScopeIdx].variables[varName] = CheckedVarBinding(
                        type: elemType,
                        isMutable: false,
                        localProvenance: elemProvenance,
                        isolationOrigin: elemIsolation
                    )
                    ctx.strictness.registerLocal(
                        scopeDepth: bodyScopeIdx,
                        name: varName,
                        isMutable: false,
                        isEntryGlobal: false,
                        type: elemType,
                        level: ctx.currentStrictness,
                        trackUnexaminedResult: false
                    )
                    if let iterPath {
                        ctx.iteratedPaths.append(iterPath)
                    }
                    if addedLoopLock {
                        ctx.activeBorrowLocks.append(
                            ActiveBorrowLock(ownerScopeDepth: bodyScopeIdx, ownerVarName: varName, ownerPath: nil, roots: loopLockRoots)
                        )
                    }
                },
                cleanupScope: { ctx, bodyScopeIdx in
                    if addedLoopLock {
                        ctx.activeBorrowLocks.removeAll { $0.ownerScopeDepth == bodyScopeIdx && $0.ownerVarName == varName }
                    }
                    if iterPath != nil {
                        ctx.iteratedPaths.removeLast()
                    }
                }
            )
        } catch {
            ctx.popScope()
            throw error
        }
        ctx.popScope()

        let erasedCollType = ctx.env.eraseToRuntimeType(collType)
        let erasedElemType = ctx.env.eraseToRuntimeType(elemType)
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
           let binding = ctx.env.lookupVariable(n),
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
        if case .selfRef = inner, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
            throw LilaCompileError.pointerError(
                "'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
            )
        }
        _ = try checkMutableLValue(inner, operation: .mutatingMethod("mut"), ctx: &ctx)
        if let path = resolveAccessPath(for: inner, ctx: ctx) {
            try checkBorrowLocks(accessing: path, through: inner, isWrite: true, ctx: ctx)
            if ctx.iteratedPaths.contains(where: { $0.overlaps(path) }) {
                throw LilaCompileError.pointerError(
                    "cannot mutably borrow '\(varName)' while iterating over its source in 'for..in'"
                )
            }
        }
        ctx.lastExprProvenance = []
        let (checkedInner, innerType, innerIso) = try checkExprFull(inner, expectedType: nil, ctx: &ctx)
        var prov = ctx.lastExprProvenance
        if let syncHit = containsSyncPtr(innerType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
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
            if ctx.selfMode == .initializing || ctx.selfMode == .deinitializing {
                throw LilaCompileError.pointerError(
                    "'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")' via 'take'"
                )
            }
            throw LilaCompileError.pointerError("'take' cannot extract from 'self'")
        }
        if ctx.currentIsPure {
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
           let (binding, depth) = ctx.env.lookupVariableWithDepth(varName),
           binding.isTakeParam {
            try checkWhereCaptureAllowed(name: varName, depth: depth, ctx: ctx)
            if ctx.closureCapturedVarNames.contains(varName) {
                throw LilaCompileError.closureError(
                    "'\(varName)' is captured by the closure and cannot be extracted via 'take' inside it"
                )
            }
            if let callableDepth = ctx.currentCallableScopeDepth, depth > 0 && depth < callableDepth {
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
            if ctx.iteratedPaths.contains(where: { $0.overlaps(recvPath) }) {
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
        let scopeIdx = ctx.env.scopes.count - 1
        if LilaType.builtInTypeNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInType(name)
        }
        if LilaType.builtInTypespecNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInTypespec(name)
        }
        if name != "_", ctx.env.scopes[scopeIdx].variables[name] != nil {
            throw LilaCompileError.duplicateVariable(name)
        }
        let resolvedAnnotation: LilaType? = try rawType.map { rawT in
            let r = try ctx.env.resolveType(rawT, activeTypeParams: ctx.activeTypeParams, allowInternalBuffer: ctx.isInsideStdlib)
            let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
            let assocResolved = try resolveAssociatedType(selfResolved, ctx: ctx)
            return try substituteType(assocResolved, map: [:], selfType: ctx.currentSelfType, ctx: ctx)
        }
        if let t = resolvedAnnotation {
            if t == .void || ctx.env.eraseToRuntimeType(t) == .void {
                throw LilaCompileError.voidVariable(name)
            }
            try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "variable '\(name)'", allowComptimeOnly: ctx.isInComptimeContext)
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
            if scopeIdx == 0 && containsLocalType(inferredType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                throw LilaCompileError.pointerError("local view '\(inferredType.descriptionName)' cannot be stored in global variable '\(name)'"
                )
            }
            if case .selfRef = valueExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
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
                if finalType == .void || ctx.env.eraseToRuntimeType(finalType) == .void {
                    throw LilaCompileError.voidVariable(name)
                }
                try forbidComptimeOnlyTypeAtRuntime(finalType, contextDesc: "variable '\(name)'", allowComptimeOnly: ctx.isInComptimeContext)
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
                ctx.strictness.recordExplicitResultDiscard(
                    bindingName: "_",
                    level: ctx.currentStrictness,
                    suppress: ctx.isCheckingMonomorphizedCopy
                )
            }
        } else {
            ctx.env.scopes[scopeIdx].variables[name] = CheckedVarBinding(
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
                ctx.activeBorrowLocks.append(ActiveBorrowLock(ownerScopeDepth: scopeIdx, ownerVarName: name, roots: valProvenance))
            }
            if case .intrinsicCall(let intrName, _, _) = loweredVal, intrName == "__bufTake" {
                ctx.bufTakeVariables.insert(VarKey(scopeDepth: scopeIdx, name: name))
            }
            if let origin = valIsolation {
                ctx.isolatedVariables[VarKey(scopeDepth: scopeIdx, name: name)] = origin
            }
            let isModuleConst: Bool
            if scopeIdx == 0, let tree = ctx.env.moduleTree, let info = tree.declVisibilityMap[name] {
                isModuleConst = (info.ownerModule != tree.entryModuleID)
            } else {
                isModuleConst = (scopeIdx == 0 && name.contains("$"))
            }
            if !isModuleConst {
                ctx.strictness.registerLocal(
                    scopeDepth: scopeIdx,
                    name: name,
                    isMutable: isMutable,
                    isEntryGlobal: (scopeIdx == 0),
                    type: finalType,
                    level: ctx.currentStrictness,
                    trackUnexaminedResult: (scopeIdx > 0)
                )
            }
        }
        let erasedType = ctx.env.eraseToRuntimeType(finalType)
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
            if ctx.selfMode == nil {
                if ctx.closureCapturedPaths[["self"]] != nil {
                    throw LilaCompileError.closureError(
                        "cannot mutate captured value 'self'; closures in v1 may only mutate through an owned 'single mut ptr'"
                    )
                }
                if ctx.enclosingLocalSelfContext {
                    throw LilaCompileError.pointerError("nested function cannot capture 'self' from 'init' or 'deinit'"
                    )
                }
                if ctx.currentCallableScopeDepth != nil && ctx.currentSelfType != nil {
                    throw LilaCompileError.closureError(
                        "'self' is used in the closure or nested function but not in its capture list"
                    )
                }
            }
            guard let selfMode = ctx.selfMode, let selfType = ctx.currentSelfType else {
                throw LilaCompileError.selfOutsideObject
            }
            switch operation {
            case .fieldAssignment(let member):
                guard selfMode != .readOnly else {
                    throw LilaCompileError.mutatingInNonMutatingMethod(member: member)
                }
                if ctx.currentIsPure && selfMode != .initializing {
                    throw LilaCompileError.pureViolation(reason: "pure function cannot mutate 'self' field '\(member)'")
                }
                if selfMode == .mutating {
                    ctx.currentMethodMutatedSelf = true
                }
                return LValueInfo(type: selfType, canAssignLetField: selfMode == .initializing)
            case .mutatingMethod(let method):
                guard selfMode != .readOnly else {
                    throw LilaCompileError.mutatingInNonMutatingMethod(member: method)
                }
                if ctx.currentIsPure {
                    throw LilaCompileError.pureViolation(reason: "pure function cannot call mutating method '\(method)' on 'self'")
                }
                if selfMode == .mutating {
                    ctx.currentMethodMutatedSelf = true
                }
                return LValueInfo(type: selfType, canAssignLetField: false)
            }

        case .variable(let name):
            guard let (binding, depth) = ctx.env.lookupVariableWithDepth(name) else {
                throw LilaCompileError.undefinedVariable(name)
            }
            try checkWhereCaptureAllowed(name: name, depth: depth, ctx: ctx)
            if ctx.isInStructDeinit, depth == ctx.structDeinitFieldScopeDepth, ctx.structDeinitFields.contains(name) {
                return try checkMutableLValue(.memberAccess(target: .selfRef, member: name), operation: operation, ctx: &ctx)
            }
            if depth == ctx.structDeinitFieldScopeDepth, ctx.structDeinitFields.contains(name), ctx.enclosingLocalSelfContext {
                throw LilaCompileError.pointerError("nested function cannot capture field '\(name)' of 'self' from 'deinit'"
                )
            }
            if let callableDepth = ctx.currentCallableScopeDepth, depth > 0 && depth < callableDepth {
                throw LilaCompileError.closureError(
                    "'\(name)' is used in the closure or nested function but not in its capture list"
                )
            }
            if ctx.movedVariables.contains(VarKey(scopeDepth: depth, name: name)) {
                throw LilaCompileError.pointerError("use of moved variable '\(name)' after 'take'")
            }
            if case .pointer(let ptrKind, let pointee) = binding.type {
                if ptrKind == .isolated {
                    guard ctx.isInIsolatedMutableContext else {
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
            ctx.strictness.markVariableMutated(scopeDepth: depth, name: name)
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
                if ctx.selfMode == .readOnly && isPathRootedAtIsolatedSelfField(target, ctx: ctx) {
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
                            if !isLiteralSelf || ctx.currentObjectType != obj.name {
                                throw isolatedFieldAccessError(target: innerTarget, objName: obj.name, fieldName: member, ctx: ctx)
                            }
                        } else if f.visibility == .private && ctx.currentObjectType != obj.name {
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
            if case .selfRef = innerTarget, let initState = ctx.initState, !initState.definitelyInitialized.contains(member) {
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
                        guard ctx.isInIsolatedMutableContext else {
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
                    if !isLiteralSelf || ctx.currentObjectType != objDef.name {
                        throw isolatedFieldAccessError(target: innerTarget, objName: objDef.name, fieldName: member, ctx: ctx)
                    }
                } else if fieldDef.visibility == .private && ctx.currentObjectType != objDef.name {
                    throw LilaCompileError.inaccessibleMember(type: innerInfo.type.descriptionName, member: member)
                }
                if case .pointer(let pKind, let pointee) = fieldDef.type {
                    if pKind == .isolated {
                        guard ctx.isInIsolatedMutableContext else {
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
                    guard ctx.isInIsolatedMutableContext else {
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
