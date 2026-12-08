// PatternMatchingAndUnions.swift
//
// Union variant construction, `match` statement/expression checking, and
// pattern exhaustiveness and usefulness analysis for LilaTypeChecker.

import Foundation

extension LilaTypeChecker {
    // MARK: Unions & Pattern Matching

    static func checkEqualityPairFull(
        _ lhsExpr: LilaExpr,
        _ rhsExpr: LilaExpr,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType, IsolationOrigin?, LilaExpr, LilaType, IsolationOrigin?) {
        if isUntypedNumericExpr(lhsExpr) || isUntypedNumericExpr(rhsExpr) {
            return try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: nil, ctx: &ctx)
        }
        do {
            let (lExpr, lType, lIso) = try checkExprFull(lhsExpr, expectedType: nil, ctx: &ctx)
            let (rExpr, rType, rIso) = try checkExprFull(rhsExpr, expectedType: lType, ctx: &ctx)
            return (lExpr, lType, lIso, rExpr, rType, rIso)
        } catch LilaCompileError.cannotInferTypeArgument, LilaCompileError.ambiguousVariant {
            let (rExpr, rType, rIso) = try checkExprFull(rhsExpr, expectedType: nil, ctx: &ctx)
            let (lExpr, lType, lIso) = try checkExprFull(lhsExpr, expectedType: rType, ctx: &ctx)
            return (lExpr, lType, lIso, rExpr, rType, rIso)
        }
    }

    static func resolveUnionReference(
        _ typeName: String,
        ctx: CheckContext
    ) -> (unionDef: CheckedUnionDef, explicitTypeArgs: [LilaType]?)? {
        for scope in ctx.program.env.scopes.reversed() {
            if let u = scope.unions[typeName] {
                return (u, nil)
            }
            if let aliasType = scope.typeAliases[typeName] {
                switch aliasType {
                case .custom(let base):
                    if let u = ctx.program.env.lookupUnion(base) {
                        return (u, nil)
                    }
                case .generic(let base, let args):
                    if let u = ctx.program.env.lookupUnion(base) {
                        return (u, args)
                    }
                default:
                    break
                }
                return nil
            }
            if scope.hasDeclarationNamed(typeName) {
                return nil
            }
        }
        return nil
    }

    static func resolveUnqualifiedVariant(
        name: String,
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
        ctx: inout CheckContext
    ) throws -> (CheckedUnionDef, LilaUnionVariant)? {
        if let exp = expectedType {
            let unionNameFromType: (LilaType) -> String? = { t in
                switch t {
                case .custom(let uName): return uName
                case .generic(let uName, _): return uName
                default: return nil
                }
            }
            let directName = unionNameFromType(exp)
            let baseUnionName: String? = {
                if let dn = directName, ctx.program.env.lookupUnion(dn) != nil {
                    return dn
                }
                if let u = ctx.program.env.immediateNewtypeUnderlying(exp) {
                    return unionNameFromType(u)
                }
                return directName
            }()
            if let uName = baseUnionName,
               let uDef = ctx.program.env.lookupUnion(uName),
               let variant = uDef.variants.first(where: { $0.name == name }) {
                return (uDef, variant)
            }
        }
        let candidates = ctx.program.env.lookupVariants(named: name)
        if candidates.isEmpty {
            return nil
        }
        if candidates.count > 1 {
            if expectedType == nil, tryErrorHint != nil,
               let resultCand = candidates.first(where: { $0.union.name == "Result" }) {
                return resultCand
            }
            throw LilaCompileError.ambiguousVariant(variant: name, unions: candidates.map { $0.union.name })
        }
        return candidates[0]
    }

    static func matchVariantArguments(
        unionName: String,
        variant: LilaUnionVariant,
        args: [LilaCallArg]
    ) throws -> (argFieldTypes: [LilaType], canonicalIndices: [Int]) {
        let hasLabels = args.contains { $0.label != nil }
        if hasLabels {
            var seenLabels = Set<String>()
            var argFieldTypes: [LilaType] = []
            var canonicalIndices: [Int] = []
            for arg in args {
                guard let label = arg.label else {
                    throw LilaCompileError.unknownVariantField(union: unionName, variant: variant.name, field: "(positional)")
                }
                guard let idx = variant.fields.firstIndex(where: { $0.name == label }) else {
                    throw LilaCompileError.unknownVariantField(union: unionName, variant: variant.name, field: label)
                }
                if seenLabels.contains(label) {
                    throw LilaCompileError.duplicateArgumentLabel(type: "\(unionName).\(variant.name)", label: label)
                }
                seenLabels.insert(label)
                argFieldTypes.append(variant.fields[idx].type)
                canonicalIndices.append(idx)
            }
            for field in variant.fields where !seenLabels.contains(field.name) {
                throw LilaCompileError.missingVariantField(union: unionName, variant: variant.name, field: field.name)
            }
            return (argFieldTypes, canonicalIndices)
        } else {
            guard args.count == variant.fields.count else {
                throw LilaCompileError.argumentCountMismatch(expected: variant.fields.count, actual: args.count)
            }
            return (variant.fields.map(\.type), Array(0..<variant.fields.count))
        }
    }

    static func checkUnionVariantConstruction(
        unionDef: CheckedUnionDef,
        variant: LilaUnionVariant,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let effectiveExpected: LilaType? = {
            guard let exp = expectedType else { return nil }
            let matchesUnion: (LilaType) -> Bool = { t in
                switch t {
                case .custom(let name): return name == unionDef.name
                case .generic(let name, _): return name == unionDef.name
                default: return false
                }
            }
            if matchesUnion(exp) { return exp }
            if let u = ctx.program.env.immediateNewtypeUnderlying(exp), matchesUnion(u) {
                return u
            }
            return exp
        }()

        if unionDef.name == "Result" && variant.name == "Ok" {
            if args.isEmpty {
                let inferredE: LilaType
                if let explicit = explicitTypeArgs {
                    guard explicit.count == unionDef.typeParams.count else {
                        throw LilaCompileError.genericArgumentCountMismatch(
                            name: unionDef.name,
                            expected: unionDef.typeParams.count,
                            actual: explicit.count
                        )
                    }
                    guard explicit[0] == .void || ctx.program.env.eraseToRuntimeType(explicit[0]) == .void else {
                        throw LilaCompileError.argumentCountMismatch(expected: 1, actual: 0)
                    }
                    inferredE = explicit[1]
                } else if case .generic(let b, let expArgs)? = effectiveExpected, b == "Result", expArgs.count == 2 {
                    guard expArgs[0] == .void || ctx.program.env.eraseToRuntimeType(expArgs[0]) == .void else {
                        throw LilaCompileError.argumentCountMismatch(expected: 1, actual: 0)
                    }
                    inferredE = expArgs[1]
                } else if let hintE = tryErrorHint {
                    inferredE = hintE
                } else {
                    throw LilaCompileError.cannotInferTypeArgument(param: "E", target: "Result")
                }
                let typeArgs = [LilaType.void, inferredE]
                try registerComptimeFunctions(in: typeArgs, ctx: &ctx)
                let instantiatedType = LilaType.generic(name: "Result", args: typeArgs)
                try verifyTypeArgsAgainstParams(
                    name: "Result",
                    typeParams: unionDef.typeParams,
                    args: typeArgs,
                    selfType: instantiatedType,
                    ctx: ctx
                )
                if ctx.callable.activeTypeParams.isEmpty && typeArgs.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
                    try ensureTypeReady(instantiatedType, ctx: &ctx)
                }
                try ensureIsolatedPtrAllowedInContext(instantiatedType, contextDesc: "union variant 'Result.Ok'", ctx: ctx)
                return (.constructUnion(typeName: mangleType(instantiatedType), variant: "Ok", args: []), instantiatedType)
            } else {
                if let explicit = explicitTypeArgs, explicit.count == 2,
                   (explicit[0] == .void || ctx.program.env.eraseToRuntimeType(explicit[0]) == .void) {
                    throw LilaCompileError.argumentCountMismatch(expected: 0, actual: args.count)
                }
                if explicitTypeArgs == nil,
                   case .generic("Result", let expArgs)? = effectiveExpected,
                   expArgs.count == 2,
                   (expArgs[0] == .void || ctx.program.env.eraseToRuntimeType(expArgs[0]) == .void) {
                    throw LilaCompileError.argumentCountMismatch(expected: 0, actual: args.count)
                }
            }
        }

        let (argFieldTypes, canonicalIndices) = try matchVariantArguments(
            unionName: unionDef.name,
            variant: variant,
            args: args
        )

        if unionDef.typeParams.isEmpty {
            if let explicit = explicitTypeArgs {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: unionDef.name,
                    expected: 0,
                    actual: explicit.count
                )
            }
            var orderedArgs = Array(repeating: LilaCallArg(label: nil, expr: .boolean(false)), count: variant.fields.count)
            var argPaths: [(path: AccessPath?, isExclusive: Bool)] = []
            for i in 0..<args.count {
                if args[i].marker == .mut {
                    throw LilaCompileError.pointerError("unexpected 'mut' marker in union variant '\(unionDef.name).\(variant.name)'")
                }
                let fieldType = argFieldTypes[i]
                let rawExpr: LilaExpr = (args[i].marker == .take) ? .take(args[i].expr) : args[i].expr
                let (checkedExpr, valType, valIso) = try checkExprFull(rawExpr, expectedType: fieldType.pointeeType ?? fieldType, ctx: &ctx)
                if case .selfRef = rawExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if let origin = valIso {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in union variant '\(unionDef.name).\(variant.name)'"
                    )
                }
                try checkNoLocalInvocationEscape(rawExpr, context: "union variant '\(unionDef.name).\(variant.name)'", ctx: ctx)
                let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: rawExpr,
                    loweredValue: checkedExpr,
                    inferredType: valType,
                    targetType: fieldType,
                    isMutableBinding: true,
                    contextDesc: "union variant '\(unionDef.name).\(variant.name)'",
                    ctx: &ctx
                )
                recordVariableEscape(args[i].expr, type: valType, context: "union variant '\(unionDef.name).\(variant.name)'", ctx: &ctx)
                argPaths.append((resolveAccessPath(for: args[i].expr, ctx: ctx), args[i].marker == .take))
                orderedArgs[canonicalIndices[i]] = LilaCallArg(label: nil, expr: finalExpr)
            }
            for i in 0..<argPaths.count {
                guard let pathI = argPaths[i].path else { continue }
                for j in (i + 1)..<argPaths.count {
                    guard let pathJ = argPaths[j].path else { continue }
                    if pathI.overlaps(pathJ) && (argPaths[i].isExclusive || argPaths[j].isExclusive) {
                        throw LilaCompileError.pointerError("conflicting access to overlapping path '\(pathI.rootName)' in union variant '\(unionDef.name).\(variant.name)'"
                        )
                    }
                }
            }
            try ensureIsolatedPtrAllowedInContext(.custom(unionDef.name), contextDesc: "union variant '\(unionDef.name).\(variant.name)'", ctx: ctx)
            return (.constructUnion(typeName: unionDef.name, variant: variant.name, args: orderedArgs), .custom(unionDef.name))
        }

        let selfPattern = LilaType.generic(name: unionDef.name, args: unionDef.typeParams.map { .custom($0.name) })
        var initialBindings: [String: LilaType] = [:]
        if unionDef.name == "Result", explicitTypeArgs == nil, effectiveExpected == nil, let hintE = tryErrorHint {
            initialBindings["E"] = hintE
        }
        let (bindings, preChecked) = try inferTypeArguments(
            targetName: unionDef.name,
            typeParams: unionDef.typeParams,
            explicitTypeArgs: explicitTypeArgs,
            paramTypes: argFieldTypes,
            argExprs: args.map { $0.marker == .take ? .take($0.expr) : $0.expr },
            returnPattern: selfPattern,
            expectedReturnType: effectiveExpected,
            initialBindings: initialBindings,
            ctx: &ctx
        )

        let typeArgs = unionDef.typeParams.map { bindings[$0.name]! }
        try registerComptimeFunctions(in: typeArgs, ctx: &ctx)
        let instantiatedType = LilaType.generic(name: unionDef.name, args: typeArgs)
        try verifyTypeArgsAgainstParams(
            name: unionDef.name,
            typeParams: unionDef.typeParams,
            args: typeArgs,
            selfType: instantiatedType,
            ctx: ctx
        )

        var orderedArgs = Array(repeating: LilaCallArg(label: nil, expr: .boolean(false)), count: variant.fields.count)
        var argPaths: [(path: AccessPath?, isExclusive: Bool)] = []
        for i in 0..<args.count {
            if args[i].marker == .mut {
                throw LilaCompileError.pointerError("unexpected 'mut' marker in union variant '\(unionDef.name).\(variant.name)'")
            }
            let subFieldType = try substituteType(argFieldTypes[i], map: bindings, selfType: instantiatedType, ctx: ctx)
            let rawExpr: LilaExpr = (args[i].marker == .take) ? .take(args[i].expr) : args[i].expr
            let (checkedExpr, valType, valIso): (LilaExpr, LilaType, IsolationOrigin?)
            if let cached = preChecked[i] {
                (checkedExpr, valType, valIso) = cached
            } else {
                (checkedExpr, valType, valIso) = try checkExprFull(rawExpr, expectedType: subFieldType.pointeeType ?? subFieldType, ctx: &ctx)
            }
            if case .selfRef = rawExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                )
            }
            if let origin = valIso {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in union variant '\(unionDef.name).\(variant.name)'"
                )
            }
            try checkNoLocalInvocationEscape(rawExpr, context: "union variant '\(unionDef.name).\(variant.name)'", ctx: ctx)
            let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawExpr,
                loweredValue: checkedExpr,
                inferredType: valType,
                targetType: subFieldType,
                isMutableBinding: true,
                contextDesc: "union variant '\(unionDef.name).\(variant.name)'",
                ctx: &ctx
            )
            recordVariableEscape(args[i].expr, type: valType, context: "union variant '\(unionDef.name).\(variant.name)'", ctx: &ctx)
            argPaths.append((resolveAccessPath(for: args[i].expr, ctx: ctx), args[i].marker == .take))
            orderedArgs[canonicalIndices[i]] = LilaCallArg(label: nil, expr: finalExpr)
        }
        for i in 0..<argPaths.count {
            guard let pathI = argPaths[i].path else { continue }
            for j in (i + 1)..<argPaths.count {
                guard let pathJ = argPaths[j].path else { continue }
                if pathI.overlaps(pathJ) && (argPaths[i].isExclusive || argPaths[j].isExclusive) {
                    throw LilaCompileError.pointerError("conflicting access to overlapping path '\(pathI.rootName)' in union variant '\(unionDef.name).\(variant.name)'"
                    )
                }
            }
        }

        if ctx.callable.activeTypeParams.isEmpty && typeArgs.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
            try ensureTypeReady(instantiatedType, ctx: &ctx)
        }
        try ensureIsolatedPtrAllowedInContext(instantiatedType, contextDesc: "union variant '\(unionDef.name).\(variant.name)'", ctx: ctx)
        let runtimeName = mangleType(instantiatedType)
        return (.constructUnion(typeName: runtimeName, variant: variant.name, args: orderedArgs), instantiatedType)
    }

    static func prepareMatchArmBindings(
        bindings: [(String, LilaType)],
        subjectExpr: LilaExpr,
        subjectIso: IsolationOrigin?,
        effectiveSubjectType: LilaType,
        hasGuard: Bool,
        armScopeIdx: Int,
        ctx: inout CheckContext
    ) throws -> (borrowedBindings: [String: LilaType], isReadOnlyBorrow: Bool) {
        let isReadOnlyBorrow = isAddressablePath(subjectExpr, ctx: ctx) && isNonCopyable(effectiveSubjectType, ctx: ctx)
        if !isReadOnlyBorrow, let origin = subjectIso, bindings.contains(where: { !isCopyableAndPointerFree($0.1, ctx: ctx) }) {
            throw LilaCompileError.isolationError(
                "cannot match by value on '\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') because type '\(effectiveSubjectType.descriptionName)' is non-copyable"
            )
        }
        if !isReadOnlyBorrow && hasGuard && bindings.contains(where: { isNonCopyable($0.1, ctx: ctx) }) {
            throw LilaCompileError.pointerError(
                "cannot use an 'if' guard on a consuming 'match' arm that binds non-copyable values"
            )
        }
        var borrowedMap: [String: LilaType] = [:]
        if isReadOnlyBorrow {
            if let subjPath = resolveAccessPath(for: subjectExpr, ctx: ctx) {
                try checkBorrowLocks(accessing: subjPath, through: subjectExpr, isWrite: false, ctx: ctx)
                ctx.flow.activeBorrowLocks.append(ActiveBorrowLock(
                    ownerScopeDepth: armScopeIdx,
                    ownerVarName: "__match_arm",
                    roots: [ProvenanceRoot(path: subjPath, mode: .read)]
                ))
            }
        }
        for (bName, bType) in bindings {
            let bindType: LilaType
            let bindIso: IsolationOrigin?
            let isBorrowed: Bool
            if isReadOnlyBorrow && isNonCopyable(bType, ctx: ctx) {
                if let syncHit = containsSyncPtr(bType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    throw LilaCompileError.pointerError(
                        "cannot borrow '\(syncHit)' as 'view' in 'match'"
                    )
                }
                bindType = .pointer(.local(isMutable: false), bType)
                bindIso = subjectIso
                isBorrowed = true
                borrowedMap[bName] = bindType
            } else {
                bindType = bType
                bindIso = nil
                isBorrowed = false
            }
            ctx.program.env.scopes[armScopeIdx].variables[bName] = CheckedVarBinding(
                type: bindType,
                isMutable: false,
                isolationOrigin: bindIso,
                containsLocalAccess: isBorrowed
            )
            ctx.program.strictness.registerLocal(
                scopeDepth: armScopeIdx,
                name: bName,
                isMutable: false,
                isEntryGlobal: false,
                type: bindType,
                level: ctx.callable.strictness,
                trackUnexaminedResult: true
            )
        }
        return (borrowedMap, isReadOnlyBorrow)
    }

    static func checkMatchStatement(
        subjectExpr: LilaExpr,
        arms: [LilaMatchArm],
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        let (loweredSubject, subjectType, subjectIso) = try checkExprFull(subjectExpr, expectedType: nil, ctx: &ctx)
        let effectiveSubjectType = (subjectType.pointerKind == .isolated ? subjectType.pointeeType ?? subjectType : subjectType)
        let isResultMatch = LilaStrictnessTracker.isResultType(effectiveSubjectType)
        if isResultMatch {
            ctx.program.strictness.consumeResultValueIfVariable(subjectExpr, env: ctx.program.env)
        }
        guard (try lookupCheckedUnionInfo(for: effectiveSubjectType, ctx: &ctx)) != nil else {
            throw LilaCompileError.invalidMatchTarget(effectiveSubjectType.descriptionName)
        }
        try ensureIsolatedPtrAllowedInContext(effectiveSubjectType, contextDesc: "'match'", ctx: ctx)

        var matrix: [[LilaPattern]] = []
        var loweredArms: [LilaMatchArm] = []
        let baseline = ctx.flow.branch(program: ctx.program)
        var armResults: [(state: FlowState.BranchSnapshot, exits: Bool)] = []
        var seenCatchAllResultArm = false

        for arm in arms {
            var seenBindings = Set<String>()
            ctx.currentMatchVisibleModuleNames = arm.visibleModuleNames
            let (loweredPattern, bindings) = try checkPattern(
                arm.pattern,
                expectedType: effectiveSubjectType,
                isTopLevel: true,
                seenBindings: &seenBindings,
                ctx: &ctx
            )
            ctx.currentMatchVisibleModuleNames = []
            if isResultMatch && ctx.callable.strictness == .laborious {
                switch loweredPattern {
                case .variant(_, let vName, _) where vName == "Ok" || vName == "Err":
                    break
                default:
                    seenCatchAllResultArm = true
                }
            }

            if try !isPatternUseful(row: [loweredPattern], against: matrix, types: [effectiveSubjectType], ctx: &ctx) {
                throw LilaCompileError.unreachableMatchArm(pattern: patternDescription(arm.pattern))
            }
            if arm.guardExpr == nil {
                matrix.append([loweredPattern])
            }

            ctx.flow.restore(baseline, program: ctx.program)
            ctx.program.env.pushScope()
            let armScopeIdx = ctx.program.env.scopes.count - 1
            let armPrep: (borrowedBindings: [String: LilaType], isReadOnlyBorrow: Bool)
            do {
                armPrep = try prepareMatchArmBindings(
                    bindings: bindings,
                    subjectExpr: subjectExpr,
                    subjectIso: subjectIso,
                    effectiveSubjectType: effectiveSubjectType,
                    hasGuard: arm.guardExpr != nil,
                    armScopeIdx: armScopeIdx,
                    ctx: &ctx
                )
            } catch {
                ctx.popScope()
                throw error
            }
            var loweredGuard: LilaExpr? = nil
            if let gExpr = arm.guardExpr {
                let preGuardMoved = ctx.flow.movedVariables
                let (checkedG, gType) = try checkExpr(gExpr, expectedType: .bool, ctx: &ctx)
                guard gType == .bool else {
                    ctx.popScope()
                    throw LilaCompileError.typeMismatch(expected: "Bool", actual: gType.descriptionName)
                }
                if ctx.flow.movedVariables != preGuardMoved {
                    ctx.popScope()
                    throw LilaCompileError.pointerError("cannot move variable via 'take' inside a 'match' guard"
                    )
                }
                loweredGuard = checkedG
            }
            let loweredBody = try checkStatementList(arm.body, ctx: &ctx)
            ctx.popScope()
            let armState = ctx.flow.branch(program: ctx.program, filterBelowScopeCount: ctx.program.env.scopes.count)
            armResults.append((state: armState, exits: branchAlwaysExits(loweredBody)))

            loweredArms.append(LilaMatchArm(
                pattern: loweredPattern,
                guardExpr: loweredGuard,
                body: loweredBody,
                borrowedBindings: armPrep.borrowedBindings
            ))
        }
        if seenCatchAllResultArm {
            ctx.program.strictness.recordUnexaminedResult(
                reason: "match on 'Result' must explicitly match 'Ok' and 'Err' variants instead of a catch-all pattern",
                level: ctx.callable.strictness,
                suppress: ctx.callable.isCheckingMonomorphizedCopy
            )
        }
        ctx.flow.joinArms(baseline: baseline, arms: armResults, program: ctx.program)

        if try isPatternUseful(row: [.wildcard], against: matrix, types: [effectiveSubjectType], ctx: &ctx) {
            let missing = try missingMatchPatterns(against: matrix, type: effectiveSubjectType, ctx: &ctx)
            throw LilaCompileError.nonExhaustiveMatch(union: effectiveSubjectType.descriptionName, missing: missing)
        }

        return .matchStmt(subject: loweredSubject, arms: loweredArms)
    }

    static func checkMatchExpression(
        subjectExpr: LilaExpr,
        arms: [LilaMatchExprArm],
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType, IsolationOrigin?) {
        let (loweredSubject, subjectType, subjectIso) = try checkExprFull(subjectExpr, expectedType: nil, ctx: &ctx)
        let effectiveSubjectType = (subjectType.pointerKind == .isolated ? subjectType.pointeeType ?? subjectType : subjectType)
        let isResultMatch = LilaStrictnessTracker.isResultType(effectiveSubjectType)
        if isResultMatch {
            ctx.program.strictness.consumeResultValueIfVariable(subjectExpr, env: ctx.program.env)
        }
        guard (try lookupCheckedUnionInfo(for: effectiveSubjectType, ctx: &ctx)) != nil else {
            throw LilaCompileError.invalidMatchTarget(effectiveSubjectType.descriptionName)
        }
        try ensureIsolatedPtrAllowedInContext(effectiveSubjectType, contextDesc: "'match'", ctx: ctx)

        var matrix: [[LilaPattern]] = []
        var loweredArms: [LilaMatchExprArm] = []
        var inferredResultType: LilaType? = nil
        let baseline = ctx.flow.branch(program: ctx.program)
        var armResults: [(state: FlowState.BranchSnapshot, exits: Bool)] = []
        var seenCatchAllResultArm = false

        for arm in arms {
            var seenBindings = Set<String>()
            ctx.currentMatchVisibleModuleNames = arm.visibleModuleNames
            let (loweredPattern, bindings) = try checkPattern(
                arm.pattern,
                expectedType: effectiveSubjectType,
                isTopLevel: true,
                seenBindings: &seenBindings,
                ctx: &ctx
            )
            ctx.currentMatchVisibleModuleNames = []
            if isResultMatch && ctx.callable.strictness == .laborious {
                switch loweredPattern {
                case .variant(_, let vName, _) where vName == "Ok" || vName == "Err":
                    break
                default:
                    seenCatchAllResultArm = true
                }
            }

            if try !isPatternUseful(row: [loweredPattern], against: matrix, types: [effectiveSubjectType], ctx: &ctx) {
                throw LilaCompileError.unreachableMatchArm(pattern: patternDescription(arm.pattern))
            }
            if arm.guardExpr == nil {
                matrix.append([loweredPattern])
            }

            ctx.flow.restore(baseline, program: ctx.program)
            ctx.program.env.pushScope()
            let armScopeIdx = ctx.program.env.scopes.count - 1
            let armPrep: (borrowedBindings: [String: LilaType], isReadOnlyBorrow: Bool)
            do {
                armPrep = try prepareMatchArmBindings(
                    bindings: bindings,
                    subjectExpr: subjectExpr,
                    subjectIso: subjectIso,
                    effectiveSubjectType: effectiveSubjectType,
                    hasGuard: arm.guardExpr != nil,
                    armScopeIdx: armScopeIdx,
                    ctx: &ctx
                )
            } catch {
                ctx.popScope()
                throw error
            }
            var loweredGuard: LilaExpr? = nil
            if let gExpr = arm.guardExpr {
                let preGuardMoved = ctx.flow.movedVariables
                let (checkedG, gType) = try checkExpr(gExpr, expectedType: .bool, ctx: &ctx)
                guard gType == .bool else {
                    throw LilaCompileError.typeMismatch(expected: "Bool", actual: gType.descriptionName)
                }
                if ctx.flow.movedVariables != preGuardMoved {
                    throw LilaCompileError.pointerError("cannot move variable via 'take' inside a 'match' guard"
                    )
                }
                loweredGuard = checkedG
            }

            let loweredStmts = try checkStatementList(arm.statements, ctx: &ctx)
            let stmtsExit = branchAlwaysExits(loweredStmts)
            var loweredValExpr: LilaExpr? = nil
            var armDiverges = stmtsExit

            if let valExpr = arm.valueExpr {
                let armHint = expectedType ?? inferredResultType
                let (checkedVal, valType, valIso) = try checkExprFull(
                    valExpr,
                    expectedType: armHint?.pointeeType ?? armHint,
                    ctx: &ctx
                )
                let valDiverges = exprDefinitelyDiverges(checkedVal)
                if stmtsExit || valDiverges {
                    armDiverges = true
                    loweredValExpr = checkedVal
                } else {
                    if let origin = valIso {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot escape a 'match' expression"
                        )
                    }
                    if valType.pointerKind?.isLocal == true {
                        throw LilaCompileError.pointerError("local access '\(valType.descriptionName)' cannot escape a 'match' expression"
                        )
                    }
                    let targetT = expectedType ?? inferredResultType
                    let (finalVal, transferredType, _) = try checkAndLowerPointerValueTransfer(
                        rawValueExpr: valExpr,
                        loweredValue: checkedVal,
                        inferredType: valType,
                        targetType: targetT,
                        isMutableBinding: false,
                        contextDesc: "'match' expression",
                        ctx: &ctx
                    )
                    if let prev = inferredResultType {
                        guard isTypeAssignable(transferredType, to: prev) else {
                            throw LilaCompileError.typeMismatch(
                                expected: prev.descriptionName,
                                actual: transferredType.descriptionName
                            )
                        }
                    } else {
                        inferredResultType = transferredType
                    }
                    recordVariableEscape(valExpr, type: valType, context: "'match' expression", ctx: &ctx)
                    loweredValExpr = finalVal
                }
            } else if !stmtsExit {
                // Block arm without trailing expression and without exit evaluates to Void.
                if let exp = expectedType, exp != .void {
                    throw LilaCompileError.typeMismatch(expected: exp.descriptionName, actual: "Void")
                }
                if let prev = inferredResultType, prev != .void {
                    throw LilaCompileError.typeMismatch(expected: prev.descriptionName, actual: "Void")
                }
                if inferredResultType == nil {
                    inferredResultType = .void
                }
            }

            ctx.popScope()
            let armState = ctx.flow.branch(program: ctx.program, filterBelowScopeCount: ctx.program.env.scopes.count)
            armResults.append((state: armState, exits: armDiverges))

            loweredArms.append(LilaMatchExprArm(
                pattern: loweredPattern,
                guardExpr: loweredGuard,
                statements: loweredStmts,
                valueExpr: loweredValExpr,
                borrowedBindings: armPrep.borrowedBindings
            ))
        }
        if seenCatchAllResultArm {
            ctx.program.strictness.recordUnexaminedResult(
                reason: "match on 'Result' must explicitly match 'Ok' and 'Err' variants instead of a catch-all pattern",
                level: ctx.callable.strictness,
                suppress: ctx.callable.isCheckingMonomorphizedCopy
            )
        }
        ctx.flow.joinArms(baseline: baseline, arms: armResults, program: ctx.program)

        if try isPatternUseful(row: [.wildcard], against: matrix, types: [effectiveSubjectType], ctx: &ctx) {
            let missing = try missingMatchPatterns(against: matrix, type: effectiveSubjectType, ctx: &ctx)
            throw LilaCompileError.nonExhaustiveMatch(union: effectiveSubjectType.descriptionName, missing: missing)
        }

        let finalType = inferredResultType ?? expectedType ?? .void
        return (.matchExpr(subject: loweredSubject, arms: loweredArms), finalType, nil)
    }

    static func verifyPatternQualifier(
        _ qualifier: String,
        expectedType: LilaType,
        baseName: String,
        ctx: CheckContext
    ) throws {
        if qualifier == baseName {
            return
        }
        if let aliasTarget = ctx.program.env.lookupTypeAlias(qualifier) {
            if aliasTarget == expectedType {
                return
            }
            throw LilaCompileError.typeMismatch(expected: expectedType.descriptionName, actual: qualifier)
        }
        if ctx.program.env.lookupUnion(qualifier) != nil ||
           ctx.program.env.lookupStruct(qualifier) != nil ||
           ctx.program.env.lookupObject(qualifier) != nil ||
           ctx.program.env.lookupNewtype(qualifier) != nil ||
           LilaType.builtInTypeNames.contains(qualifier) {
            throw LilaCompileError.typeMismatch(expected: expectedType.descriptionName, actual: qualifier)
        }
        throw LilaCompileError.undefinedType(qualifier)
    }

    static func checkPattern(
        _ pattern: LilaPattern,
        expectedType: LilaType,
        isTopLevel: Bool,
        seenBindings: inout Set<String>,
        ctx: inout CheckContext
    ) throws -> (LilaPattern, [(String, LilaType)]) {
        switch pattern {
        case .wildcard:
            return (.wildcard, [])

        case .intLiteral(let v):
            if isTopLevel {
                let info = try lookupCheckedUnionInfo(for: expectedType, ctx: &ctx)
                throw LilaCompileError.invalidMatchVariant(union: info?.baseName ?? expectedType.descriptionName, variant: String(v))
            }
            guard expectedType.isInteger else {
                throw LilaCompileError.typeMismatch(expected: expectedType.descriptionName, actual: "Int")
            }
            guard integerConstant(v, fitsIn: expectedType) else {
                throw LilaCompileError.integerLiteralOutOfRange(literal: String(v), type: expectedType.descriptionName)
            }
            return (.intLiteral(v), [])

        case .boolLiteral(let b):
            if isTopLevel {
                let info = try lookupCheckedUnionInfo(for: expectedType, ctx: &ctx)
                throw LilaCompileError.invalidMatchVariant(union: info?.baseName ?? expectedType.descriptionName, variant: b ? "true" : "false")
            }
            guard expectedType == .bool else {
                throw LilaCompileError.typeMismatch(expected: expectedType.descriptionName, actual: "Bool")
            }
            return (.boolLiteral(b), [])

        case .stringLiteral(let s):
            if isTopLevel {
                let info = try lookupCheckedUnionInfo(for: expectedType, ctx: &ctx)
                throw LilaCompileError.invalidMatchVariant(union: info?.baseName ?? expectedType.descriptionName, variant: "\"\(s)\"")
            }
            guard expectedType == .string else {
                throw LilaCompileError.typeMismatch(expected: expectedType.descriptionName, actual: "String")
            }
            return (.stringLiteral(s), [])

        case .binding(let name):
            if isTopLevel {
                return try checkPattern(.identifier(name), expectedType: expectedType, isTopLevel: true, seenBindings: &seenBindings, ctx: &ctx)
            }
            if seenBindings.contains(name) {
                throw LilaCompileError.duplicateVariable(name)
            }
            seenBindings.insert(name)
            return (.binding(name), [(name, expectedType)])

        case .identifier(let name):
            if isTopLevel {
                guard let info = try lookupCheckedUnionInfo(for: expectedType, ctx: &ctx) else {
                    throw LilaCompileError.invalidMatchTarget(expectedType.descriptionName)
                }
                guard let variant = info.def.variants.first(where: { $0.name == name }) else {
                    throw LilaCompileError.invalidMatchVariant(union: info.baseName, variant: name)
                }
                guard variant.fields.isEmpty else {
                    throw LilaCompileError.matchVariantArityMismatch(
                        variant: name,
                        expected: variant.fields.count,
                        actual: 0
                    )
                }
                return (.variant(typeName: info.runtimeName, name: name, subpatterns: []), [])
            } else {
                if let info = try lookupCheckedUnionInfo(for: expectedType, ctx: &ctx),
                   let variant = info.def.variants.first(where: { $0.name == name }) {
                    guard variant.fields.isEmpty else {
                        throw LilaCompileError.matchVariantArityMismatch(
                            variant: name,
                            expected: variant.fields.count,
                            actual: 0
                        )
                    }
                    return (.variant(typeName: info.runtimeName, name: name, subpatterns: []), [])
                }
                if seenBindings.contains(name) {
                    throw LilaCompileError.duplicateVariable(name)
                }
                seenBindings.insert(name)
                return (.binding(name), [(name, expectedType)])
            }

        case .variant(let qualifier, let vName, let subpatterns):
            guard let info = try lookupCheckedUnionInfo(for: expectedType, ctx: &ctx) else {
                throw LilaCompileError.invalidMatchTarget(expectedType.descriptionName)
            }
            if let q = qualifier {
                try verifyPatternQualifier(q, expectedType: expectedType, baseName: info.baseName, ctx: ctx)
            }
            guard let variant = info.def.variants.first(where: { $0.name == vName }) else {
                throw LilaCompileError.invalidMatchVariant(union: info.baseName, variant: vName)
            }
            if info.baseName == "Result" && vName == "Ok" && variant.fields.isEmpty && subpatterns.count == 1,
               case .wildcard = subpatterns[0] {
                return (.variant(typeName: info.runtimeName, name: "Ok", subpatterns: []), [])
            }
            guard subpatterns.count == variant.fields.count else {
                throw LilaCompileError.matchVariantArityMismatch(
                    variant: vName,
                    expected: variant.fields.count,
                    actual: subpatterns.count
                )
            }
            var loweredSubs: [LilaPattern] = []
            var allBindings: [(String, LilaType)] = []
            for (subpat, field) in zip(subpatterns, variant.fields) {
                let (loweredSub, subBindings) = try checkPattern(
                    subpat,
                    expectedType: field.type,
                    isTopLevel: false,
                    seenBindings: &seenBindings,
                    ctx: &ctx
                )
                loweredSubs.append(loweredSub)
                allBindings.append(contentsOf: subBindings)
            }
            return (.variant(typeName: info.runtimeName, name: vName, subpatterns: loweredSubs), allBindings)
        }
    }

    static func isIrrefutable(_ pattern: LilaPattern) -> Bool {
        switch pattern {
        case .wildcard, .binding, .identifier:
            return true
        case .variant, .intLiteral, .boolLiteral, .stringLiteral:
            return false
        }
    }

    static func isPatternUseful(
        row: [LilaPattern],
        against matrix: [[LilaPattern]],
        types: [LilaType],
        ctx: inout CheckContext
    ) throws -> Bool {
        if row.isEmpty {
            return matrix.isEmpty
        }
        let p0 = row[0]
        let pRest = Array(row.dropFirst())
        let t0 = types[0]
        let tRest = Array(types.dropFirst())

        if let info = try lookupCheckedUnionInfo(for: t0, ctx: &ctx) {
            let variants = info.def.variants
            if case .variant(_, let vName, let subpats) = p0 {
                guard let variant = variants.first(where: { $0.name == vName }) else {
                    return false
                }
                let arity = variant.fields.count
                let specMatrix = specializeMatrix(matrix, forVariant: vName, arity: arity)
                let specRow = subpats + pRest
                let specTypes = variant.fields.map(\.type) + tRest
                return try isPatternUseful(row: specRow, against: specMatrix, types: specTypes, ctx: &ctx)
            }

            // p0 is wildcard/binding
            var presentVariants = Set<String>()
            for mRow in matrix {
                if case .variant(_, let vName, _) = mRow[0] {
                    presentVariants.insert(vName)
                }
            }
            if presentVariants.count == variants.count {
                for variant in variants {
                    let arity = variant.fields.count
                    let wildSubs = Array(repeating: LilaPattern.wildcard, count: arity)
                    let specMatrix = specializeMatrix(matrix, forVariant: variant.name, arity: arity)
                    let specRow = wildSubs + pRest
                    let specTypes = variant.fields.map(\.type) + tRest
                    if try isPatternUseful(row: specRow, against: specMatrix, types: specTypes, ctx: &ctx) {
                        return true
                    }
                }
                return false
            } else {
                let defaultMatrix = matrix.compactMap { mRow -> [LilaPattern]? in
                    isIrrefutable(mRow[0]) ? Array(mRow.dropFirst()) : nil
                }
                return try isPatternUseful(row: pRest, against: defaultMatrix, types: tRest, ctx: &ctx)
            }
        }

        if t0 == .bool {
            if case .boolLiteral(let b) = p0 {
                let specMatrix = specializeMatrixForLiteral(matrix) { pat in
                    if case .boolLiteral(let mb) = pat { return mb == b }
                    return false
                }
                return try isPatternUseful(row: pRest, against: specMatrix, types: tRest, ctx: &ctx)
            }
            var hasTrue = false
            var hasFalse = false
            for mRow in matrix {
                if case .boolLiteral(let b) = mRow[0] {
                    if b { hasTrue = true } else { hasFalse = true }
                }
            }
            if hasTrue && hasFalse {
                for b in [true, false] {
                    let specMatrix = specializeMatrixForLiteral(matrix) { pat in
                        if case .boolLiteral(let mb) = pat { return mb == b }
                        return false
                    }
                    if try isPatternUseful(row: pRest, against: specMatrix, types: tRest, ctx: &ctx) {
                        return true
                    }
                }
                return false
            }
            let defaultMatrix = matrix.compactMap { mRow -> [LilaPattern]? in
                isIrrefutable(mRow[0]) ? Array(mRow.dropFirst()) : nil
            }
            return try isPatternUseful(row: pRest, against: defaultMatrix, types: tRest, ctx: &ctx)
        }

        if case .intLiteral(let n) = p0 {
            let specMatrix = specializeMatrixForLiteral(matrix) { pat in
                if case .intLiteral(let mn) = pat { return mn == n }
                return false
            }
            return try isPatternUseful(row: pRest, against: specMatrix, types: tRest, ctx: &ctx)
        }

        if case .stringLiteral(let s) = p0 {
            let specMatrix = specializeMatrixForLiteral(matrix) { pat in
                if case .stringLiteral(let ms) = pat { return ms == s }
                return false
            }
            return try isPatternUseful(row: pRest, against: specMatrix, types: tRest, ctx: &ctx)
        }

        // Non-union / infinite-domain column with wildcard/binding
        let defaultMatrix = matrix.compactMap { mRow -> [LilaPattern]? in
            isIrrefutable(mRow[0]) ? Array(mRow.dropFirst()) : nil
        }
        return try isPatternUseful(row: pRest, against: defaultMatrix, types: tRest, ctx: &ctx)
    }

    static func specializeMatrixForLiteral(
        _ matrix: [[LilaPattern]],
        matches: (LilaPattern) -> Bool
    ) -> [[LilaPattern]] {
        matrix.compactMap { mRow -> [LilaPattern]? in
            let rest = Array(mRow.dropFirst())
            if matches(mRow[0]) || isIrrefutable(mRow[0]) {
                return rest
            }
            return nil
        }
    }

    static func specializeMatrix(
        _ matrix: [[LilaPattern]],
        forVariant vName: String,
        arity: Int
    ) -> [[LilaPattern]] {
        matrix.compactMap { mRow -> [LilaPattern]? in
            let rest = Array(mRow.dropFirst())
            switch mRow[0] {
            case .variant(_, let name, let subs):
                return name == vName ? (subs + rest) : nil
            case .wildcard, .binding, .identifier:
                return Array(repeating: LilaPattern.wildcard, count: arity) + rest
            case .intLiteral, .boolLiteral, .stringLiteral:
                return nil
            }
        }
    }

    static func missingMatchPatterns(
        against matrix: [[LilaPattern]],
        type: LilaType,
        ctx: inout CheckContext
    ) throws -> [String] {
        guard let info = try lookupCheckedUnionInfo(for: type, ctx: &ctx) else {
            return ["_"]
        }
        var missing: [String] = []
        for variant in info.def.variants {
            let wildSubs = Array(repeating: LilaPattern.wildcard, count: variant.fields.count)
            let vPat = LilaPattern.variant(typeName: nil, name: variant.name, subpatterns: wildSubs)
            guard try isPatternUseful(row: [vPat], against: matrix, types: [type], ctx: &ctx) else {
                continue
            }
            let explicitlyMentioned = matrix.contains { row in
                if case .variant(_, variant.name, _) = row[0] { return true }
                return false
            }
            if !explicitlyMentioned || variant.fields.isEmpty {
                missing.append(variant.name)
            } else {
                let specMatrix = specializeMatrix(matrix, forVariant: variant.name, arity: variant.fields.count)
                var fieldDisplays: [String] = []
                for (idx, field) in variant.fields.enumerated() {
                    let colMatrix = specMatrix.map { [$0[idx]] }
                    if (try? lookupCheckedUnionInfo(for: field.type, ctx: &ctx)) != nil,
                       try isPatternUseful(row: [.wildcard], against: colMatrix, types: [field.type], ctx: &ctx) {
                        let subMissing = try missingMatchPatterns(against: colMatrix, type: field.type, ctx: &ctx)
                        fieldDisplays.append(subMissing.first ?? "_")
                    } else {
                        fieldDisplays.append("_")
                    }
                }
                missing.append("\(variant.name)(\(fieldDisplays.joined(separator: ", ")))")
            }
        }
        return missing
    }

    /// Returns `true` if `type` is a function type or structurally contains a function type.
    static func containsFunctionType(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        var visited = Set<LilaType>()
        return containsFunctionType(type, env: env, visited: &visited)
    }

    static func containsFunctionType(
        _ type: LilaType,
        env: LilaTypeEnv,
        visited: inout Set<LilaType>
    ) -> Bool {
        switch type {
        case .function, .invocation, .threadHandle:
            return true
        case .custom, .generic:
            guard visited.insert(type).inserted else { return false }
            switch resolveNominalInfo(type, env: env) {
            case .newtype(_, let baseRuntimeType):
                return containsFunctionType(baseRuntimeType, env: env, visited: &visited)
            case .nominal(_, let fieldTypes):
                return fieldTypes.contains { containsFunctionType($0, env: env, visited: &visited) }
            case .alias, .activeTypeParam, .none:
                return false
            }
        case .buffer(let elem):
            return containsFunctionType(elem, env: env, visited: &visited)
        case .pointer(_, let pointee):
            return containsFunctionType(pointee, env: env, visited: &visited)
        default:
            return false
        }
    }

    static func containsSelfType(_ type: LilaType) -> Bool {
        if case .selfType = type { return true }
        return type.anyChild(containsSelfType)
    }

    static func resolveSelfTypeIfValid(_ type: LilaType, ctx: CheckContext) throws -> LilaType {
        guard containsSelfType(type) else { return type }
        guard let selfType = ctx.callable.selfType else {
            throw LilaCompileError.selfTypeOutsideTypeContext
        }
        return substituteTypeRaw(type, map: [:], selfType: selfType)
    }

    static func patternDescription(_ pattern: LilaPattern) -> String {
        switch pattern {
        case .wildcard:
            return "_"
        case .identifier(let n), .binding(let n):
            return n
        case .intLiteral(let v):
            return String(v)
        case .boolLiteral(let b):
            return b ? "true" : "false"
        case .stringLiteral(let s):
            return "\"\(s)\""
        case .variant(let typeName, let name, let subs):
            let prefix = typeName.map { "\($0)." } ?? ""
            if subs.isEmpty {
                return "\(prefix)\(name)"
            }
            return "\(prefix)\(name)(\(subs.map(patternDescription).joined(separator: ", ")))"
        }
    }

}
