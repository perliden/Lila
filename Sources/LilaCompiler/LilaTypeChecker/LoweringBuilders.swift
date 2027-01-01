// LoweringBuilders.swift
//
// Isolated AST lowering builders (`OperatorRewriter`, `RangeAndLoopDesugarer`, `ClosureLifter`)
// separating AST desugaring and lowered-node assembly from type-checking traversal.

import Foundation

extension LilaTypeChecker {
    enum OperatorRewriter {
        private struct OperatorOwner {
            let name: String
            let callGraphID: String
            let annotations: LilaAnnotations
            let operators: [OperatorKey: LilaOperatorDecl]
        }

        private static func lookupOwner(for type: LilaType, ctx: inout CheckContext) throws -> OperatorOwner? {
            if let objDef = try lookupCheckedObject(for: type, ctx: &ctx) {
                return OperatorOwner(
                    name: objDef.name,
                    callGraphID: objDef.callGraphID,
                    annotations: objDef.annotations,
                    operators: objDef.operators
                )
            }
            if let uInfo = try lookupCheckedUnionInfo(for: type, ctx: &ctx) {
                return OperatorOwner(
                    name: uInfo.def.name,
                    callGraphID: uInfo.def.callGraphID,
                    annotations: uInfo.def.annotations,
                    operators: uInfo.def.operators
                )
            }
            return nil
        }

        private static func lowerOperatorCall(
            op: LilaOperatorSymbol,
            arity: Int,
            owner: OperatorOwner,
            ownerType: LilaType,
            opDecl: LilaOperatorDecl,
            operands: [(raw: LilaExpr, lowered: LilaExpr, type: LilaType, isolation: IsolationOrigin?)],
            targetIndex: Int,
            ctx: inout CheckContext
        ) throws -> (LilaExpr, LilaType) {
            if opDecl.visibility == .private && ctx.callable.objectType != owner.name {
                throw LilaCompileError.inaccessibleMember(type: ownerType.descriptionName, member: "operator \(op.rawValue)")
            }
            let objDefault = owner.annotations.effectiveEffects(default: .unannotatedDefault)
            let opEff: LilaEffectSet = owner.annotations.isPure
                ? .pure
                : opDecl.annotations.effectiveEffects(default: objDefault)
            let isUnannotatedDefault = !opDecl.annotations.hasExplicitEffectAnnotation && !owner.annotations.hasExplicitEffectAnnotation
            let allowContainedLocal = ctx.callable.isPure && opEff == .contained
            let opKey = "op:\(owner.callGraphID).\(opDecl.op.mangledName)"
            let adaptsSummary = opDecl.annotations.adaptsEffects
                ? ctx.program.adaptsSummaries[opKey]
                : nil
            let adaptsScope = ctx.callable.isAdaptsScope
            if allowContainedLocal {
                let operandExprs = operands.map(\.raw)
                for expr in operandExprs where hasExternalMutableProvenance(expr, ctx: ctx) {
                    // Only reject if parameter may mutate/take
                    if let idx = operandExprs.firstIndex(of: expr), idx < opDecl.params.count {
                        let p = opDecl.params[idx]
                        if p.isTake || p.type.pointerKind?.isMutable == true || containsMutableLocal(p.type, ctx: ctx) {
                            throw LilaCompileError.pureViolation(
                                reason: "pure function cannot call '@effects(Contained)' operator '\(op.rawValue)' on external mutable state"
                            )
                        }
                    }
                }
            }
            if opDecl.annotations.adaptsEffects && adaptsScope {
                ctx.callable.sawAdaptingOperation = true
                try ctx.withAdaptingOperation { inner in
                    try EffectContractValidator.checkCallContract(
                        effects: opEff,
                        operation: "operator '\(op.rawValue)' on '\(ownerType.descriptionName)'",
                        pureOperation: "operator '\(op.rawValue)'",
                        isUnannotatedCalleeDefault: isUnannotatedDefault,
                        allowContainedLocalCallInPure: allowContainedLocal,
                        ctx: &inner
                    )
                }
            } else {
                try EffectContractValidator.checkCallContract(
                    effects: opEff,
                    operation: "operator '\(op.rawValue)' on '\(ownerType.descriptionName)'",
                    pureOperation: "operator '\(op.rawValue)'",
                    isUnannotatedCalleeDefault: isUnannotatedDefault,
                    allowContainedLocalCallInPure: allowContainedLocal,
                    ctx: &ctx
                )
            }
            for operand in operands {
                try PureReadConditionValidator.forbidSyncPtrArgument(type: operand.type, ctx: ctx)
                try IsolationTransferValidator.checkNoEscape(
                    origin: operand.isolation,
                    action: "cannot be passed to custom operator '\(op.rawValue)'"
                )
            }
            var finalOperands: [LilaExpr] = []
            finalOperands.reserveCapacity(operands.count)
            for (idx, operand) in operands.enumerated() {
                let param = opDecl.params[idx]
                if !param.isTake, param.type.pointerKind == nil {
                    if containsSyncPtr(operand.type, ctx: ctx) != nil {
                        if isNonCopyable(operand.type, ctx: ctx) {
                            throw LilaCompileError.pointerError(
                                "operator '\(op.rawValue)' cannot accept non-copyable operand '\(operand.type.descriptionName)' containing a sync pointer; operators cannot declare 'take' or auto-borrow sync-bearing values"
                            )
                        }
                        finalOperands.append(operand.lowered)
                        continue
                    }
                    // Non-take value parameters auto-borrow read-only, matching
                    // ordinary call semantics. This also permits !Copyable
                    // operands when the operator parameter is a value type.
                    finalOperands.append(operand.lowered)
                    continue
                }
                let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: operand.raw,
                    loweredValue: operand.lowered,
                    inferredType: operand.type,
                    targetType: param.type,
                    isMutableBinding: false,
                    contextDesc: "operator '\(op.rawValue)'",
                    ctx: &ctx
                )
                finalOperands.append(finalExpr)
            }
            for operand in operands {
                recordVariableEscape(operand.raw, type: operand.type, context: "operator '\(op.rawValue)'", ctx: &ctx)
            }
            let opArgs = finalOperands.map { LilaCallArg(expr: $0) }
            let emptyProvs = Array(repeating: TwoComponentProvenance.empty, count: opArgs.count)
            recordAdaptsCallMutationTargets(
                params: opDecl.params,
                args: opArgs,
                argProvenances: emptyProvs,
                ctx: ctx
            )
            if opDecl.annotations.adaptsEffects, let summary = adaptsSummary {
                let objectDisplay = baseNominalDisplayName(owner.name)
                let ownerBound: LilaEffectSet = owner.annotations.isPure
                    ? .pure
                    : owner.annotations.effectiveEffects(default: .unannotatedDefault)
                try enforceAdaptsMemberHeaderBound(
                    summary: summary,
                    objectDisplayName: objectDisplay,
                    memberName: "operator \(op.rawValue)",
                    memberEffects: summary.effectiveEffects,
                    objectBound: ownerBound
                )
                if adaptsScope {
                    propagateAdaptsSummary(
                        summary,
                        calleeKey: opKey,
                        params: opDecl.params,
                        args: opArgs,
                        argProvenances: emptyProvs,
                        ctx: ctx
                    )
                } else {
                    try enforceAdaptsSpecializationAtCallSite(
                        summary: summary,
                        calleeDisplayName: "\(ownerType.descriptionName).operator \(op.rawValue)",
                        params: opDecl.params,
                        args: opArgs,
                        argProvenances: emptyProvs,
                        ctx: &ctx
                    )
                }
            } else if opDecl.annotations.adaptsEffects && adaptsScope, adaptsSummary == nil {
                registerAdaptsDependencyEdge(
                    calleeKey: opKey,
                    args: opArgs,
                    argProvenances: emptyProvs,
                    ctx: ctx
                )
            }
            let methodName = objectOperatorMethodName(op: op, arity: arity)
            let args: [LilaCallArg] = finalOperands.enumerated().compactMap { idx, expr in
                idx == targetIndex ? nil : LilaCallArg(expr: expr)
            }
            return (.methodCall(target: finalOperands[targetIndex], method: methodName, args: args), opDecl.returnType)
        }

        static func resolveUnary(
            op: LilaOperatorSymbol,
            rawOperand: LilaExpr,
            operandExpr: LilaExpr,
            operandType: LilaType,
            operandIsolation: IsolationOrigin?,
            ctx: inout CheckContext
        ) throws -> (LilaExpr, LilaType)? {
            let key = OperatorKey(op: op, arity: 1)

            if isAbstractType(operandType, ctx: ctx) {
                let caps = capabilities(for: operandType, ctx: ctx)
                guard let sig = caps.operators[key]?.first(where: { $0.params == [operandType] }) else {
                    return nil
                }
                let adaptsScope = ctx.callable.isAdaptsScope
                if adaptsScope { ctx.callable.sawAdaptingOperation = true }
                if let constraint = sig.annotations.typespecEffectConstraint {
                    if adaptsScope {
                        try ctx.withAdaptingOperation { inner in
                            try EffectContractValidator.checkCallContract(
                                effects: constraint.effects,
                                operation: "operator '\(op.rawValue)' on '\(operandType.descriptionName)'",
                                pureOperation: "operator '\(op.rawValue)'",
                                ctx: &inner
                            )
                        }
                    } else {
                        try EffectContractValidator.checkCallContract(
                            effects: constraint.effects,
                            operation: "operator '\(op.rawValue)' on '\(operandType.descriptionName)'",
                            pureOperation: "operator '\(op.rawValue)'",
                            ctx: &ctx
                        )
                    }
                } else {
                    if !adaptsScope {
                        ctx.callable.invokedEffectAgnosticRequirement = true
                    }
                }
                guard let unaryOp = op.unaryOp else {
                    throw LilaCompileError.invalidOperatorOperands("operator '\(op.rawValue)' has no unary form")
                }
                return (.unary(op: unaryOp, expr: operandExpr), sig.returnType)
            }

            if let owner = try lookupOwner(for: operandType, ctx: &ctx),
               let opDecl = owner.operators[key] {
                return try lowerOperatorCall(
                    op: op,
                    arity: 1,
                    owner: owner,
                    ownerType: operandType,
                    opDecl: opDecl,
                    operands: [(rawOperand, operandExpr, operandType, operandIsolation)],
                    targetIndex: 0,
                    ctx: &ctx
                )
            }
            if let defaultOp = try inheritedDefaultOperator(op: op, arity: 1, on: operandType, ctx: ctx),
               defaultOp.params.count == 1,
               defaultOp.params[0].type == operandType {
                return try emitDefaultOperatorCall(
                    defaultOp,
                    operands: [(rawOperand, operandExpr, operandType, operandIsolation)],
                    ctx: &ctx
                )
            }

            return nil
        }

        static func resolveBinary(
            op: LilaOperatorSymbol,
            rawLhs: LilaExpr,
            lhs: LilaExpr,
            lhsType: LilaType,
            lhsIsolation: IsolationOrigin?,
            rawRhs: LilaExpr,
            rhs: LilaExpr,
            rhsType: LilaType,
            rhsIsolation: IsolationOrigin?,
            ctx: inout CheckContext
        ) throws -> (LilaExpr, LilaType)? {
            let key = OperatorKey(op: op, arity: 2)

            if isAbstractType(lhsType, ctx: ctx) || isAbstractType(rhsType, ctx: ctx) {
                for absType in [lhsType, rhsType] where isAbstractType(absType, ctx: ctx) {
                    let caps = capabilities(for: absType, ctx: ctx)
                    guard let sig = caps.operators[key]?.first(where: { $0.params == [lhsType, rhsType] }) else {
                        continue
                    }
                    let adaptsScope = ctx.callable.isAdaptsScope
                    if adaptsScope { ctx.callable.sawAdaptingOperation = true }
                    if let constraint = sig.annotations.typespecEffectConstraint {
                        if adaptsScope {
                            try ctx.withAdaptingOperation { inner in
                                try EffectContractValidator.checkCallContract(
                                    effects: constraint.effects,
                                    operation: "operator '\(op.rawValue)'",
                                    ctx: &inner
                                )
                            }
                        } else {
                            try EffectContractValidator.checkCallContract(
                                effects: constraint.effects,
                                operation: "operator '\(op.rawValue)'",
                                ctx: &ctx
                            )
                        }
                    } else {
                        if !adaptsScope {
                            ctx.callable.invokedEffectAgnosticRequirement = true
                        }
                    }
                    guard let binaryOp = op.binaryOp else {
                        throw LilaCompileError.invalidOperatorOperands("operator '\(op.rawValue)' has no binary form")
                    }
                    return (.binary(op: binaryOp, lhs: lhs, rhs: rhs), sig.returnType)
                }
                return nil
            }

            let candidates: [(type: LilaType, targetIndex: Int)] = [
                (lhsType, 0),
                (rhsType, 1),
            ]
            let operands: [(raw: LilaExpr, lowered: LilaExpr, type: LilaType, isolation: IsolationOrigin?)] = [
                (rawLhs, lhs, lhsType, lhsIsolation),
                (rawRhs, rhs, rhsType, rhsIsolation),
            ]
            for (ownerType, targetIndex) in candidates {
                if let owner = try lookupOwner(for: ownerType, ctx: &ctx),
                   let opDecl = owner.operators[key],
                   opDecl.params[0].type == lhsType && opDecl.params[1].type == rhsType {
                    return try lowerOperatorCall(
                        op: op,
                        arity: 2,
                        owner: owner,
                        ownerType: ownerType,
                        opDecl: opDecl,
                        operands: operands,
                        targetIndex: targetIndex,
                        ctx: &ctx
                    )
                }
            }
            for (ownerType, _) in candidates {
                if let defaultOp = try inheritedDefaultOperator(op: op, arity: 2, on: ownerType, ctx: ctx),
                   defaultOp.params.count == 2,
                   defaultOp.params[0].type == lhsType,
                   defaultOp.params[1].type == rhsType {
                    return try emitDefaultOperatorCall(defaultOp, operands: operands, ctx: &ctx)
                }
            }
            if op == .notEqual, lhsType == rhsType,
               typeSatisfies(lhsType, .named(name: "Equatable", typeArgs: []), ctx: ctx),
               let owner = try lookupOwner(for: lhsType, ctx: &ctx),
               let eqDecl = owner.operators[OperatorKey(op: .equal, arity: 2)] {
                let eq = try lowerOperatorCall(
                    op: .equal,
                    arity: 2,
                    owner: owner,
                    ownerType: lhsType,
                    opDecl: eqDecl,
                    operands: operands,
                    targetIndex: 0,
                    ctx: &ctx
                )
                return (.unary(op: .not, expr: eq.0), .bool)
            }
            if op == .notEqual, lhsType == rhsType,
               typeSatisfies(lhsType, .named(name: "Equatable", typeArgs: []), ctx: ctx) {
                return (.unary(op: .not, expr: .binary(op: .equal, lhs: lhs, rhs: rhs)), .bool)
            }

            return nil
        }

        private static func emitDefaultOperatorCall(
            _ def: ResolvedTypespecDefault,
            operands: [(raw: LilaExpr, lowered: LilaExpr, type: LilaType, isolation: IsolationOrigin?)],
            ctx: inout CheckContext
        ) throws -> (LilaExpr, LilaType) {
            guard let sig = ctx.program.env.lookupFunctionByCanonical(def.helperName) else {
                throw LilaCompileError.undefinedFunction(def.helperName)
            }
            let rawArgs = operands.map { LilaCallArg(expr: $0.raw) }
            let preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)] = operands.map {
                ($0.lowered, $0.type, $0.isolation)
            }
            let invMeta = operands.map { op in
                ArgInvocationMeta(
                    origin: nil,
                    isAbstract: LilaTypeChecker.isAbstractType(op.type, ctx: ctx),
                    containsLocal: LilaTypeChecker.containsLocalType(
                        op.type,
                        env: ctx.program.env,
                        activeTypeParams: ctx.callable.activeTypeParams
                    )
                )
            }
            let call = try checkGenericFunctionCallInternal(
                sig: sig,
                explicitTypeArgs: def.helperTypeArgs,
                args: rawArgs,
                expectedType: nil,
                checkEffectsAtCallSite: true,
                rejectAllIsolation: false,
                precomputedArgs: (preChecked: preChecked, invMeta: invMeta),
                ctx: &ctx
            )
            return (call.expr, call.returnType)
        }
    }

    enum RangeAndLoopDesugarer {
        private static func isReadOnlyBracketSliceIndex(_ indexExpr: LilaExpr, ctx: CheckContext) -> Bool {
            if case .rangeExpr = indexExpr { return true }
            guard !isUntypedNumericExpr(indexExpr),
                  let knownIdx = inferredPathType(indexExpr, ctx: ctx),
                  case .generic(let idxBase, _) = knownIdx else {
                return false
            }
            return idxBase == LilaStdlibNames.range || idxBase == LilaStdlibNames.closedRange
        }

        static func desugarSubscriptAssignment(
            targetExpr: LilaExpr,
            indexExpr: LilaExpr,
            valueExpr: LilaExpr,
            ctx: inout CheckContext
        ) throws -> LilaStmt {
            if isReadOnlyBracketSliceIndex(indexExpr, ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "cannot assign to a read-only bracket slice; use '.mutSlice(...)' for mutable sub-views"
                )
            }
            _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod("set"), ctx: &ctx)
            let valueArg: LilaCallArg
            if case .take(let inner) = valueExpr {
                valueArg = LilaCallArg(marker: .take, expr: inner)
            } else {
                valueArg = LilaCallArg(expr: valueExpr)
            }
            let (loweredCall, _) = try checkExpr(
                .methodCall(target: targetExpr, method: "set", args: [LilaCallArg(expr: indexExpr), valueArg]),
                expectedType: nil,
                ctx: &ctx
            )
            return .expr(loweredCall)
        }

        static func desugarRangeExpr(
            startExpr: LilaExpr,
            endExpr: LilaExpr,
            isInclusive: Bool,
            expectedType: LilaType?,
            tryErrHint: LilaType?,
            ctx: inout CheckContext
        ) throws -> (LilaExpr, LilaType, IsolationOrigin?) {
            let targetName = isInclusive ? LilaStdlibNames.closedRange : LilaStdlibNames.range
            let (e, t) = try checkCall(
                name: targetName,
                explicitTypeArgs: nil,
                args: [LilaCallArg(label: "start", expr: startExpr), LilaCallArg(label: "end", expr: endExpr)],
                expectedType: expectedType,
                tryErrorHint: tryErrHint,
                ctx: &ctx
            )
            return (e, t, nil)
        }

        static func desugarRangeSlice(
            targetExpr: LilaExpr,
            startExpr: LilaExpr?,
            endExpr: LilaExpr?,
            isInclusive: Bool,
            expectedType: LilaType?,
            tryErrHint: LilaType?,
            ctx: inout CheckContext
        ) throws -> (LilaExpr, LilaType, IsolationOrigin?) {
            ctx.lastExprProvenance = .empty
            let (checkedTarget, rawTargetType, targetIso) = try checkExprFull(targetExpr, expectedType: nil, ctx: &ctx)
            let targetProv = ctx.lastExprProvenance
            let baseTarget = displayBaseType(rawTargetType)
            if baseTarget == .string || baseTarget == .custom(LilaStdlibNames.stringSlice) {
                throw LilaCompileError.pointerError(
                    "bracket slicing is not supported on '\(baseTarget.descriptionName)'; use byte-named slicing methods"
                )
            }
            let isSliceable: Bool = {
                if case .generic(let baseName, _) = baseTarget {
                    return [LilaStdlibNames.array, LilaStdlibNames.fixedArray, LilaStdlibNames.slice, LilaStdlibNames.mutSlice].contains(baseName)
                }
                return false
            }()
            guard isSliceable else {
                throw LilaCompileError.pointerError(
                    "bracket slicing is only supported on 'Array', 'FixedArray', 'Slice', and 'MutSlice', found '\(baseTarget.descriptionName)'"
                )
            }
            let sliceMethod: String
            let sliceArgs: [LilaCallArg]
            if let s = startExpr, let e = endExpr {
                sliceMethod = isInclusive ? "sliceClosed" : "slice"
                sliceArgs = [LilaCallArg(expr: s), LilaCallArg(expr: e)]
            } else if let s = startExpr {
                sliceMethod = "sliceFrom"
                sliceArgs = [LilaCallArg(expr: s)]
            } else if let e = endExpr {
                sliceMethod = isInclusive ? "sliceClosed" : "slice"
                sliceArgs = [LilaCallArg(expr: .int64(0)), LilaCallArg(expr: e)]
            } else {
                sliceMethod = "asSlice"
                sliceArgs = []
            }
            return try checkMethodCallExpr(
                targetExpr: targetExpr,
                methodName: sliceMethod,
                args: sliceArgs,
                expectedType: expectedType,
                tryErrHint: tryErrHint,
                preCheckedTarget: (checkedTarget, rawTargetType, targetIso, targetProv),
                ctx: &ctx
            )
        }

        private static func forModeDescription(_ mode: LilaForEachMode) -> String {
            switch mode {
            case .value: return "for"
            case .mutableValue: return "for var"
            case .localBorrow: return "for view"
            case .localMutBorrow: return "for mut"
            }
        }

        private static func displayBaseType(_ type: LilaType) -> LilaType {
            var disp = unwrapPointerPointee(type)
            while case .localComposite(let inner) = disp { disp = inner }
            return disp
        }

        private static func escalatingProvenanceRoots(
            _ roots: [ProvenanceRoot],
            to lockMode: BorrowLockMode
        ) -> [ProvenanceRoot] {
            roots.map {
                ProvenanceRoot(
                    path: $0.path,
                    mode: ($0.mode == .exclusive || lockMode == .exclusive) ? .exclusive : .read,
                    originatesFromOwnedOrDirectSource: $0.originatesFromOwnedOrDirectSource
                )
            }
        }

        private static func canBorrowInPlace(_ expr: LilaExpr) -> Bool {
            if case .variable = expr { return true }
            if case .selfRef = expr { return true }
            if case .memberAccess(let inner, _) = expr { return canBorrowInPlace(inner) }
            return false
        }

        static func desugarForEachLoop(
            varName: String,
            mode: LilaForEachMode,
            collectionExpr: LilaExpr,
            body: [LilaStmt],
            ctx: inout CheckContext
        ) throws -> LilaStmt {
            ctx.lastExprProvenance = .empty
            let (checkedColl, collType, collIsolation) = try checkExprFull(collectionExpr, expectedType: nil, ctx: &ctx)
            let collProvenance = ctx.lastExprProvenance
            let baseCollType = displayBaseType(collType)

            if let rangeLoop = try desugarRangeForEachLoop(
                varName: varName,
                mode: mode,
                checkedColl: checkedColl,
                collType: collType,
                baseCollType: baseCollType,
                body: body,
                ctx: &ctx
            ) {
                return rangeLoop
            }

            if let iteratorLoop = try desugarIteratorForEachLoopIfApplicable(
                varName: varName,
                mode: mode,
                collectionExpr: collectionExpr,
                checkedColl: checkedColl,
                collType: collType,
                collIsolation: collIsolation,
                collProvenance: collProvenance,
                body: body,
                ctx: &ctx
            ) {
                return iteratorLoop
            }

            return try desugarStructuralCollectionForEachLoop(
                varName: varName,
                mode: mode,
                collectionExpr: collectionExpr,
                checkedColl: checkedColl,
                collType: collType,
                collIsolation: collIsolation,
                collProvenance: collProvenance,
                body: body,
                ctx: &ctx
            )
        }

        private static func desugarRangeForEachLoop(
            varName: String,
            mode: LilaForEachMode,
            checkedColl: LilaExpr,
            collType: LilaType,
            baseCollType: LilaType,
            body: [LilaStmt],
            ctx: inout CheckContext
        ) throws -> LilaStmt? {
            guard case .generic(let rBaseName, let rArgs) = baseCollType,
                  (rBaseName == LilaStdlibNames.range || rBaseName == LilaStdlibNames.closedRange),
                  let rangeElemType = rArgs.first else {
                return nil
            }
            if mode != .value {
                throw LilaCompileError.pointerError(
                    "cannot use '\(forModeDescription(mode))' over scalar range '\(baseCollType.descriptionName)'"
                )
            }
            let rangeVar = ctx.freshSyntheticName(for: "$__iter_range")
            ctx.program.env.pushScope()
            defer { ctx.popScope() }
            let outerScopeIdx = ctx.program.env.scopes.count - 1
            ctx.program.env.scopes[outerScopeIdx].variables[rangeVar] = CheckedVarBinding(type: collType, isMutable: false)
            let (checkedStartAccess, _) = try checkExpr(
                .memberAccess(target: .variable(rangeVar), member: "start"),
                expectedType: rangeElemType,
                ctx: &ctx
            )
            let (checkedEndAccess, _) = try checkExpr(
                .memberAccess(target: .variable(rangeVar), member: "end"),
                expectedType: rangeElemType,
                ctx: &ctx
            )
            let loweredBody = try checkLoopBody(body: body, ctx: &ctx) { ctx, bodyScopeIdx in
                ctx.program.env.scopes[bodyScopeIdx].variables[varName] = CheckedVarBinding(type: rangeElemType, isMutable: false)
                ctx.program.strictness.registerLocal(
                    scopeDepth: bodyScopeIdx,
                    name: varName,
                    isMutable: false,
                    isEntryGlobal: false,
                    type: rangeElemType,
                    level: ctx.callable.strictness,
                    trackUnexaminedResult: false,
                    allowedWarnings: ctx.callable.allowedWarnings
                )
            }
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

        private static func desugarIteratorForEachLoopIfApplicable(
            varName: String,
            mode: LilaForEachMode,
            collectionExpr: LilaExpr,
            checkedColl: LilaExpr,
            collType: LilaType,
            collIsolation: IsolationOrigin?,
            collProvenance: TwoComponentProvenance,
            body: [LilaStmt],
            ctx: inout CheckContext
        ) throws -> LilaStmt? {
            switch mode {
            case .localBorrow, .localMutBorrow:
                if let syncHit = containsSyncPtr(collType, ctx: ctx) {
                    throw DiagnosticBuilder.cannotBorrowElementsContainingSyncPtr(
                        type: collType,
                        syncHit: syncHit,
                        context: "in '\(forModeDescription(mode))'"
                    )
                }
                if pathTraversesMultipleMutOrLocalMultiple(collectionExpr, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        "cannot derive a borrowed view through read-only pointer in '\(forModeDescription(mode))'"
                    )
                }
                guard conformsToContiguous(collType, mutable: mode == .localMutBorrow, ctx: ctx) else {
                    let reqName = (mode == .localMutBorrow) ? "MutContiguous<T>" : "Contiguous<T>"
                    throw LilaCompileError.pointerError(
                        "'\(forModeDescription(mode))' requires explicit conformance to '\(reqName)', found '\(displayBaseType(collType).descriptionName)'"
                    )
                }
                return nil
            case .mutableValue:
                guard let itemType = iteratorItemType(for: collType, ctx: ctx) else {
                    throw LilaCompileError.pointerError(
                        "'for var' requires explicit conformance to 'Iterator<Item>', found '\(displayBaseType(collType).descriptionName)'"
                    )
                }
                return try desugarIteratorForEachLoop(
                    varName: varName,
                    isMutableBinding: true,
                    collectionExpr: collectionExpr,
                    checkedColl: checkedColl,
                    collType: collType,
                    collIsolation: collIsolation,
                    collProvenance: collProvenance,
                    itemType: itemType,
                    body: body,
                    ctx: &ctx
                )
            case .value:
                guard let itemType = iteratorItemType(for: collType, ctx: ctx) else {
                    return nil
                }
                let hasContiguous = conformsToContiguousIgnoringSync(collType, mutable: false, ctx: ctx)
                let hasStructural = try hasStructuralCountAndGet(collType, ctx: &ctx)
                if hasContiguous || hasStructural {
                    throw LilaCompileError.pointerError(
                        "ambiguous 'for' loop over '\(displayBaseType(collType).descriptionName)': type conforms to both 'Iterator' and a collection interface; use '.asSlice()', '.iter()', or an explicit loop"
                    )
                }
                return try desugarIteratorForEachLoop(
                    varName: varName,
                    isMutableBinding: false,
                    collectionExpr: collectionExpr,
                    checkedColl: checkedColl,
                    collType: collType,
                    collIsolation: collIsolation,
                    collProvenance: collProvenance,
                    itemType: itemType,
                    body: body,
                    ctx: &ctx
                )
            }
        }

        private static func desugarStructuralCollectionForEachLoop(
            varName: String,
            mode: LilaForEachMode,
            collectionExpr: LilaExpr,
            checkedColl: LilaExpr,
            collType: LilaType,
            collIsolation: IsolationOrigin?,
            collProvenance: TwoComponentProvenance,
            body: [LilaStmt],
            ctx: inout CheckContext
        ) throws -> LilaStmt {
            if mode == .localMutBorrow {
                guard isAddressablePath(collectionExpr, ctx: ctx) else {
                    throw LilaCompileError.pointerError("cannot mutably borrow elements of a temporary expression in 'for mut'")
                }
                guard isAddressablePathMutable(collectionExpr, ctx: ctx) == .ordinaryVar else {
                    throw LilaCompileError.pointerError(
                        "cannot mutably borrow elements of read-only '\(collType.descriptionName)' in 'for mut'"
                    )
                }
                try checkGlobalWritePath(collectionExpr, ctx: &ctx)
            }

            let iterPath = resolveAccessPath(for: checkedColl, ctx: ctx) ?? resolveAccessPath(for: collectionExpr, ctx: ctx)
            if let iterPath {
                try BorrowLockValidator.checkAccess(to: iterPath, through: collectionExpr, isWrite: mode == .localMutBorrow, ctx: ctx)
            }
            try BorrowLockValidator.checkProvenancePaths(collProvenance, through: collectionExpr, isWrite: mode == .localMutBorrow, ctx: ctx)

            let borrowInPlace = canBorrowInPlace(collectionExpr)
                && (collType.isPointer || isNonCopyable(collType, ctx: ctx) || collIsolation != nil || mode != .value)
            let finalColl: LilaExpr
            if borrowInPlace {
                finalColl = checkedColl
            } else {
                try IsolationTransferValidator.checkNoEscape(
                    origin: collIsolation,
                    action: "cannot be copied into a 'for..in' loop"
                )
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
            let collVar = ctx.freshSyntheticName(for: "$__iter_coll")
            let lenVar = ctx.freshSyntheticName(for: "$__iter_len")
            let idxVar = ctx.freshSyntheticName(for: "$__iter_idx")

            ctx.program.env.pushScope()
            defer { ctx.popScope() }
            let outerScopeIdx = ctx.program.env.scopes.count - 1
            if !borrowInPlace {
                ctx.program.env.scopes[outerScopeIdx].variables[collVar] = CheckedVarBinding(
                    type: collType,
                    isMutable: false,
                    localProvenance: collProvenance
                )
            }
            let iterTargetExpr: LilaExpr = borrowInPlace ? collectionExpr : .variable(collVar)

            let (checkedCountCall, countType) = try checkExpr(
                .methodCall(target: iterTargetExpr, method: "count", args: []),
                expectedType: .int64,
                ctx: &ctx
            )
            guard countType == .int64 else {
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: countType.descriptionName)
            }

            ctx.program.env.scopes[outerScopeIdx].variables[lenVar] = CheckedVarBinding(type: .int64, isMutable: false)
            ctx.program.env.scopes[outerScopeIdx].variables[idxVar] = CheckedVarBinding(type: .int64, isMutable: false)

            let elemMethodName: String
            switch mode {
            case .value, .mutableValue: elemMethodName = "get"
            case .localBorrow: elemMethodName = "at"
            case .localMutBorrow: elemMethodName = "atMut"
            }
            let (checkedElemCall, elemType) = try checkExpr(
                .methodCall(target: iterTargetExpr, method: elemMethodName, args: [LilaCallArg(expr: .variable(idxVar))]),
                expectedType: nil,
                ctx: &ctx
            )
            if mode == .value {
                if let origin = collIsolation, !isCopyableAndPointerFree(elemType, ctx: ctx) {
                    throw DiagnosticBuilder.isolatedEscape(
                        origin: origin,
                        action: "cannot expose element of type '\(elemType.descriptionName)' in 'for..in'"
                    )
                }
                if isNonCopyable(elemType, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        "cannot copy non-copyable element of type '\(elemType.descriptionName)' in 'for..in' loop"
                    )
                }
            }

            let lockMode: BorrowLockMode = (mode == .localMutBorrow) ? .exclusive : .read
            var rawInherited = escalatingProvenanceRoots(collProvenance.inherited, to: lockMode)
            var rawCursorLocks = escalatingProvenanceRoots(collProvenance.cursorLocks, to: lockMode)
            if let iterPath {
                if collProvenance.isEmpty {
                    rawInherited.append(ProvenanceRoot(path: iterPath, mode: lockMode))
                } else {
                    rawCursorLocks.append(ProvenanceRoot(path: iterPath, mode: lockMode))
                }
            }
            let loopLockProv = TwoComponentProvenance(
                inherited: mergeProvenanceRoots(rawInherited),
                cursorLocks: mergeProvenanceRoots(rawCursorLocks)
            )
            let elemProvenance: TwoComponentProvenance
            if mode == .value {
                elemProvenance = .empty
            } else if borrowInPlace || !collProvenance.isEmpty {
                elemProvenance = loopLockProv
            } else {
                elemProvenance = TwoComponentProvenance(inherited: [ProvenanceRoot(path: AccessPath(rootScopeDepth: tempRootDepth, rootName: "<temp>", fields: []), mode: .read)])
            }
            let elemIsolation: IsolationOrigin? = (mode != .value && collIsolation != nil && !isCopyableAndPointerFree(elemType, ctx: ctx))
                ? collIsolation
                : nil
            let addedLoopLock = !loopLockProv.isEmpty

            let loweredBody = try checkLoopBody(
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
                        trackUnexaminedResult: false,
                        allowedWarnings: ctx.callable.allowedWarnings
                    )
                    if let iterPath {
                        ctx.flow.iteratedPaths.append(iterPath)
                    }
                    if addedLoopLock {
                        BorrowLockValidator.recordLock(
                            ownerScopeDepth: bodyScopeIdx,
                            ownerVarName: varName,
                            provenance: loopLockProv,
                            ctx: &ctx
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

            let erasedCollType = ctx.program.env.eraseToRuntimeType(collType)
            let erasedElemType = ctx.program.env.eraseToRuntimeType(elemType)
            let loopStmt: LilaStmt = .forRangeLoop(
                varName: idxVar,
                start: .int64(0),
                end: .binary(op: .subtract, lhs: .variable(lenVar), rhs: .int64(1)),
                isInclusive: true,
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

        private static func desugarIteratorForEachLoop(
            varName: String,
            isMutableBinding: Bool,
            collectionExpr: LilaExpr,
            checkedColl: LilaExpr,
            collType: LilaType,
            collIsolation: IsolationOrigin?,
            collProvenance: TwoComponentProvenance,
            itemType: LilaType,
            body: [LilaStmt],
            ctx: inout CheckContext
        ) throws -> LilaStmt {
            if isMutableBinding, case .pointer(.local, _) = itemType {
                throw LilaCompileError.pointerError(
                    "'for var' cannot bind bare borrow type '\(itemType.descriptionName)'; use 'for \(varName) in ...' instead"
                )
            }

            let isPlace = isAddressablePath(collectionExpr, ctx: ctx)
            let iterPath: AccessPath?
            let iterTargetExpr: LilaExpr
            var pushedIteratorScope = false
            defer {
                if pushedIteratorScope {
                    ctx.popScope()
                }
            }
            var iterVar: String? = nil

            if isPlace {
                guard isAddressablePathMutable(collectionExpr, ctx: ctx) == .ordinaryVar else {
                    throw LilaCompileError.pointerError(
                        "cannot iterate over immutable iterator '\(collType.descriptionName)' in 'for..in'; iterator must be a mutable 'var' binding or 'mut' place"
                    )
                }
                try checkGlobalWritePath(collectionExpr, ctx: &ctx)
                let resolvedPath = resolveAccessPath(for: checkedColl, ctx: ctx) ?? resolveAccessPath(for: collectionExpr, ctx: ctx)
                if let resolvedPath {
                    try BorrowLockValidator.checkAccess(to: resolvedPath, through: collectionExpr, isWrite: true, ctx: ctx)
                }
                try BorrowLockValidator.checkProvenancePaths(
                    collProvenance,
                    through: collectionExpr,
                    isWrite: containsMutableLocal(collType, ctx: ctx),
                    ctx: ctx
                )
                iterPath = resolvedPath
                iterTargetExpr = collectionExpr
            } else {
                try IsolationTransferValidator.checkNoEscape(
                    origin: collIsolation,
                    action: "cannot be used in 'for..in'"
                )
                let freshIterVar = ctx.freshSyntheticName(for: "$__iter")
                ctx.program.env.pushScope()
                pushedIteratorScope = true
                let scopeIdx = ctx.program.env.scopes.count - 1
                ctx.program.env.scopes[scopeIdx].variables[freshIterVar] = CheckedVarBinding(
                    type: collType,
                    isMutable: true,
                    localProvenance: collProvenance,
                    isolationOrigin: collIsolation,
                    containsLocalAccess: containsLocalType(collType, ctx: ctx)
                )
                BorrowLockValidator.recordLock(
                    ownerScopeDepth: scopeIdx,
                    ownerVarName: freshIterVar,
                    provenance: collProvenance,
                    ctx: &ctx
                )
                iterVar = freshIterVar
                iterPath = AccessPath(rootScopeDepth: scopeIdx, rootName: freshIterVar, fields: [])
                iterTargetExpr = .variable(freshIterVar)
            }

            let somePattern: LilaPattern = .variant(
                typeName: nil,
                name: "Some",
                subpatterns: [isMutableBinding ? .mutableBinding(varName) : .binding(varName)]
            )
            let arms: [LilaMatchArm] = [
                LilaMatchArm(pattern: somePattern, guardExpr: nil, body: body),
                LilaMatchArm(pattern: .variant(typeName: nil, name: "None", subpatterns: []), guardExpr: nil, body: [.breakStmt])
            ]
            let nextSubject: LilaExpr = .methodCall(target: iterTargetExpr, method: "next", args: [])
            let unloweredMatch: LilaStmt = .matchStmt(subject: nextSubject, arms: arms)

            var pushedIterPath = false
            let loweredLoopBody = try checkLoopBody(
                body: [unloweredMatch],
                ctx: &ctx,
                bodyChecker: { ctx in
                    let checkedMatch = try checkMatchStatement(
                        subjectExpr: nextSubject,
                        arms: arms,
                        extraFirstArmSetup: { ctx, armScopeIdx in
                            if let iterPath {
                                if isPlace {
                                    BorrowLockValidator.recordLock(
                                        ownerScopeDepth: armScopeIdx,
                                        ownerVarName: "$__for_iter_lock",
                                        provenance: TwoComponentProvenance(
                                            inherited: [ProvenanceRoot(path: iterPath, mode: .exclusive)],
                                            cursorLocks: []
                                        ),
                                        ctx: &ctx
                                    )
                                }
                                ctx.flow.iteratedPaths.append(iterPath)
                                pushedIterPath = true
                            }
                        },
                        extraFirstArmCleanup: { ctx, _ in
                            if pushedIterPath {
                                ctx.flow.iteratedPaths.removeLast()
                                pushedIterPath = false
                            }
                        },
                        ctx: &ctx
                    )
                    return [checkedMatch]
                }
            )

            let whileLoop: LilaStmt = .whileLoop(cond: .boolean(true), body: loweredLoopBody)
            if let iterVar {
                let erasedCollType = ctx.program.env.eraseToRuntimeType(collType)
                return .block([
                    .varDecl(name: iterVar, type: erasedCollType, value: checkedColl),
                    whileLoop
                ])
            }
            return whileLoop
        }
    }

    enum ClosureLifter {
        static func buildLoweredClosure(
            name: String,
            effects: LilaEffectSet,
            captures: [LilaLoweredCapture],
            params: [LilaParam],
            returnType: LilaType,
            body: [LilaStmt],
            capturesLocalPtr: Bool,
            capturesSinglePtr: Bool,
            explicitPointerKind: LilaPointerKind? = nil,
            env: LilaTypeEnv
        ) -> (expr: LilaExpr, type: LilaType) {
            let closureAnnotations = LilaAnnotations(sideEffects: effects)
            let fnType = LilaType.function(
                params: params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                returnType: returnType,
                effects: effects
            )
            let erasedClosureType = LilaType.erasedClosure(
                params: params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                returnType: returnType,
                effects: effects
            )
            let erasedParams = params.map {
                LilaParam(
                    name: $0.name,
                    type: env.eraseToRuntimeType($0.type),
                    isTake: $0.isTake,
                    isComptime: $0.isComptime,
                    isMutable: $0.isMutable
                )
            }
            let erasedReturn = env.eraseToRuntimeType(returnType)
            let rawClosureExpr: LilaExpr = .loweredClosure(
                name: name,
                annotations: closureAnnotations,
                captures: captures,
                params: erasedParams,
                returnType: erasedReturn,
                body: body
            )

            if let explicitKind = explicitPointerKind {
                let pointeeType = (explicitKind == .single(isMutable: false) || explicitKind == .local(isMutable: false))
                    ? erasedClosureType
                    : fnType
                let ptrType = LilaType.pointer(explicitKind, pointeeType)
                return (.allocPointer(kind: explicitKind, value: rawClosureExpr), ptrType)
            }
            if capturesLocalPtr {
                let localPtrType = LilaType.pointer(.local(isMutable: false), erasedClosureType)
                return (.allocPointer(kind: .local(isMutable: false), value: rawClosureExpr), localPtrType)
            } else if capturesSinglePtr || (!effects.isPure && !captures.isEmpty) {
                let singlePtrType = LilaType.pointer(.single(isMutable: false), erasedClosureType)
                return (.allocPointer(kind: .single(isMutable: false), value: rawClosureExpr), singlePtrType)
            } else {
                return (rawClosureExpr, fnType)
            }
        }

        static func lowerClosureDeclBinding(
            name: String,
            loweredClosure: LilaExpr,
            closureType: LilaType,
            provenance: TwoComponentProvenance = .empty,
            derivedThroughLink: Bool = false,
            ctx: inout CheckContext
        ) throws -> LilaStmt {
            let scopeIdx = ctx.program.env.scopes.count - 1
            let isUnboxed = unboxedCallableInfo(for: closureType, env: ctx.program.env) != nil
            if !isUnboxed && closureType.pointerKind?.isLocal == true {
                throw LilaCompileError.pointerError("local closure '\(name)' cannot escape into variable binding")
            }
            try forbidComptimeOnlyTypeAtRuntime(
                closureType,
                contextDesc: "closure '\(name)'",
                allowComptimeOnly: ctx.callable.isInComptimeContext
            )
            let isLocal = containsLocalType(closureType, ctx: ctx) || !provenance.isEmpty
            ctx.program.env.scopes[scopeIdx].variables[name] = CheckedVarBinding(
                type: closureType,
                isMutable: false,
                localProvenance: provenance,
                containsLocalAccess: isLocal,
                derivedThroughLink: derivedThroughLink,
                isCapturingClosure: LilaTypeChecker.isCapturingClosureExpr(loweredClosure, ctx: ctx)
            )
            if !provenance.isEmpty {
                BorrowLockValidator.recordLock(
                    ownerScopeDepth: scopeIdx,
                    ownerVarName: name,
                    provenance: provenance,
                    ctx: &ctx
                )
            }
            ctx.program.strictness.registerLocal(
                scopeDepth: scopeIdx,
                name: name,
                isMutable: false,
                isEntryGlobal: (scopeIdx == 0),
                type: closureType,
                level: ctx.callable.strictness,
                trackUnexaminedResult: false,
                allowedWarnings: ctx.callable.allowedWarnings
            )
            let erasedType = ctx.program.env.eraseToRuntimeType(closureType)
            return .letDecl(name: name, type: erasedType, value: loweredClosure)
        }
    }
}
