// PatternMatchingAndUnions.swift
//
// Union variant construction, `match` statement checking, and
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

    private static func checkUnionVariantArg(
        arg: LilaCallArg,
        fieldType: LilaType,
        preChecked: (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?,
        preCheckedProvenance: TwoComponentProvenance?,
        unionName: String,
        variantName: String,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, pathInfo: (path: AccessPath?, isExclusive: Bool), provenance: TwoComponentProvenance) {
        if arg.marker == .mut {
            throw DiagnosticBuilder.unexpectedMutInVariant(union: unionName, variant: variantName)
        }
        let rawExpr: LilaExpr = (arg.marker == .take) ? .take(arg.expr) : arg.expr
        let (checkedExpr, valType, valIso): (LilaExpr, LilaType, IsolationOrigin?)
        let argProv: TwoComponentProvenance
        if let cached = preChecked {
            (checkedExpr, valType, valIso) = cached
            argProv = preCheckedProvenance ?? .empty
        } else {
            ctx.lastExprProvenance = .empty
            (checkedExpr, valType, valIso) = try checkExprFull(rawExpr, expectedType: fieldType.pointeeType ?? fieldType, ctx: &ctx)
            argProv = ctx.lastExprProvenance
        }
        try PureReadConditionValidator.forbidSyncMutPtrArgument(type: valType, ctx: ctx)
        if case .selfRef = rawExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
            throw DiagnosticBuilder.selfCannotEscape(selfMode: ctx.callable.selfMode)
        }
        if let origin = valIso {
            throw DiagnosticBuilder.isolatedEscape(
                origin: origin,
                action: "cannot be stored in union variant '\(unionName).\(variantName)'"
            )
        }
        try checkNoLocalInvocationEscape(rawExpr, context: "union variant '\(unionName).\(variantName)'", ctx: ctx)

        let fieldIsLocal = containsLocalType(fieldType, ctx: ctx)
        let isAddressable = isAddressablePath(arg.expr, ctx: ctx)
        let isBorrowOnlyReborrow = (arg.marker == .none) && isAddressable && isBorrowOnlyMutableLocal(valType, ctx: ctx)
        let argPath = resolveAccessPath(for: arg.expr, ctx: ctx)

        let finalExpr: LilaExpr
        if isBorrowOnlyReborrow && fieldIsLocal {
            if case .pointer(let dstKind, let dstPt) = fieldType {
                guard case .pointer(let srcKind, let srcPt) = valType, dstKind.isLocal, srcKind.isLocal else {
                    throw LilaCompileError.pointerError(
                        "cannot convert '\(valType.descriptionName)' to '\(fieldType.descriptionName)' in union variant '\(unionName).\(variantName)'"
                    )
                }
                guard isTypeAssignable(srcPt, to: dstPt) else {
                    throw LilaCompileError.typeMismatch(expected: fieldType.descriptionName, actual: valType.descriptionName)
                }
                if dstKind.isMutable && !srcKind.isMutable {
                    throw LilaCompileError.pointerError(
                        "cannot obtain '\(fieldType.descriptionName)' from read-only '\(valType.descriptionName)'"
                    )
                }
                finalExpr = (srcKind == dstKind) ? checkedExpr : .convertPointer(kind: dstKind, expr: checkedExpr)
            } else {
                guard isTypeAssignable(valType, to: fieldType) else {
                    throw LilaCompileError.typeMismatch(expected: fieldType.descriptionName, actual: valType.descriptionName)
                }
                finalExpr = checkedExpr
            }
            if let argPath {
                try checkBorrowLocks(accessing: argPath, through: arg.expr, isWrite: containsMutableLocal(fieldType, ctx: ctx), ctx: ctx)
            }
        } else {
            (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawExpr,
                loweredValue: checkedExpr,
                inferredType: valType,
                targetType: fieldType,
                isMutableBinding: true,
                contextDesc: "union variant '\(unionName).\(variantName)'",
                allowLocalFieldStore: fieldIsLocal,
                ctx: &ctx
            )
        }
        if !fieldIsLocal {
            recordVariableEscape(arg.expr, type: valType, context: "union variant '\(unionName).\(variantName)'", ctx: &ctx)
        }
        let isExclusive = (arg.marker == .take) || (isBorrowOnlyReborrow && containsMutableLocal(fieldType, ctx: ctx))
        return (finalExpr, (argPath, isExclusive), argProv)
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
            if !ctx.callable.isInsideIsolatedObject,
               unionDef.isIsolatedWhereType || variant.fields.contains(where: { containsLinkPtr($0.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil }) {
                throw LilaCompileError.isolationError(
                    "cannot construct 'link'-bearing union '\(unionDef.name)' outside an 'isolated object'"
                )
            }
            var orderedArgs = Array(repeating: LilaCallArg(label: nil, expr: .boolean(false)), count: variant.fields.count)
            var argPaths: [(path: AccessPath?, isExclusive: Bool)] = []
            var argProvenances: [TwoComponentProvenance] = []
            var fieldParams: [LilaParam] = []
            for i in 0..<args.count {
                let fieldType = argFieldTypes[i]
                let (finalExpr, pathInfo, argProv) = try checkUnionVariantArg(
                    arg: args[i],
                    fieldType: fieldType,
                    preChecked: nil,
                    preCheckedProvenance: nil,
                    unionName: unionDef.name,
                    variantName: variant.name,
                    ctx: &ctx
                )
                argPaths.append(pathInfo)
                argProvenances.append(argProv)
                fieldParams.append(LilaParam(name: "v\(i)", type: fieldType))
                orderedArgs[canonicalIndices[i]] = LilaCallArg(label: nil, expr: finalExpr)
            }
            for i in 0..<argPaths.count {
                guard let pathI = argPaths[i].path else { continue }
                for j in (i + 1)..<argPaths.count {
                    guard let pathJ = argPaths[j].path else { continue }
                    if pathI.overlaps(pathJ) && (argPaths[i].isExclusive || argPaths[j].isExclusive) {
                        throw DiagnosticBuilder.overlappingPathInVariant(
                            rootName: pathI.rootName,
                            union: unionDef.name,
                            variant: variant.name
                        )
                    }
                }
            }
            ctx.lastExprProvenance = provenanceForLocalCompositeConstruction(
                params: fieldParams,
                argExprs: args.map(\.expr),
                argProvenances: argProvenances,
                ctx: ctx
            )
            return (.constructUnion(typeName: unionDef.name, variant: variant.name, args: orderedArgs), .custom(unionDef.name))
        }

        let selfPattern = LilaType.generic(name: unionDef.name, args: unionDef.typeParams.map { .custom($0.name) })
        var initialBindings: [String: LilaType] = [:]
        if unionDef.name == "Result", explicitTypeArgs == nil, effectiveExpected == nil, let hintE = tryErrorHint {
            initialBindings["E"] = hintE
        }
        let (bindings, preChecked, invMeta) = try inferTypeArgumentsWithMeta(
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
        if !ctx.callable.isInsideIsolatedObject,
           unionDef.isIsolatedWhereType || containsLinkPtr(instantiatedType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil {
            throw LilaCompileError.isolationError(
                "cannot construct 'link'-bearing union '\(unionDef.name)' outside an 'isolated object'"
            )
        }
        try verifyTypeArgsAgainstParams(
            name: unionDef.name,
            typeParams: unionDef.typeParams,
            args: typeArgs,
            selfType: instantiatedType,
            ctx: ctx
        )

        var orderedArgs = Array(repeating: LilaCallArg(label: nil, expr: .boolean(false)), count: variant.fields.count)
        var argPaths: [(path: AccessPath?, isExclusive: Bool)] = []
        var argProvenances: [TwoComponentProvenance] = []
        var fieldParams: [LilaParam] = []
        for i in 0..<args.count {
            let subFieldType = try substituteType(argFieldTypes[i], map: bindings, selfType: instantiatedType, ctx: ctx)
            let (finalExpr, pathInfo, argProv) = try checkUnionVariantArg(
                arg: args[i],
                fieldType: subFieldType,
                preChecked: preChecked[i],
                preCheckedProvenance: i < invMeta.count ? invMeta[i].provenance : nil,
                unionName: unionDef.name,
                variantName: variant.name,
                ctx: &ctx
            )
            argPaths.append(pathInfo)
            argProvenances.append(argProv)
            fieldParams.append(LilaParam(name: "v\(i)", type: subFieldType))
            orderedArgs[canonicalIndices[i]] = LilaCallArg(label: nil, expr: finalExpr)
        }
        for i in 0..<argPaths.count {
            guard let pathI = argPaths[i].path else { continue }
            for j in (i + 1)..<argPaths.count {
                guard let pathJ = argPaths[j].path else { continue }
                if pathI.overlaps(pathJ) && (argPaths[i].isExclusive || argPaths[j].isExclusive) {
                    throw DiagnosticBuilder.overlappingPathInVariant(
                        rootName: pathI.rootName,
                        union: unionDef.name,
                        variant: variant.name
                    )
                }
            }
        }

        if ctx.callable.activeTypeParams.isEmpty && typeArgs.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
            try ensureTypeReady(instantiatedType, ctx: &ctx)
        }
        ctx.lastExprProvenance = provenanceForLocalCompositeConstruction(
            params: fieldParams,
            argExprs: args.map(\.expr),
            argProvenances: argProvenances,
            ctx: ctx
        )
        let runtimeName = mangleType(instantiatedType)
        return (.constructUnion(typeName: runtimeName, variant: variant.name, args: orderedArgs), instantiatedType)
    }

    private static func makeArmProvenance(
        from subjectProvenance: TwoComponentProvenance,
        subjectPath: AccessPath?,
        lockMode: BorrowLockMode,
        addSubjectAsCursorLock: Bool
    ) -> TwoComponentProvenance {
        var inherited = subjectProvenance.inherited.map {
            ProvenanceRoot(
                path: $0.path,
                mode: ($0.mode == .exclusive || lockMode == .exclusive) ? .exclusive : .read,
                originatesFromOwnedOrDirectSource: $0.originatesFromOwnedOrDirectSource
            )
        }
        var cursorLocks = subjectProvenance.cursorLocks.map {
            ProvenanceRoot(
                path: $0.path,
                mode: ($0.mode == .exclusive || lockMode == .exclusive) ? .exclusive : .read,
                originatesFromOwnedOrDirectSource: $0.originatesFromOwnedOrDirectSource
            )
        }
        if let p = subjectPath {
            let root = ProvenanceRoot(path: p, mode: lockMode)
            if addSubjectAsCursorLock && !subjectProvenance.inherited.isEmpty {
                cursorLocks.append(root)
            } else {
                inherited.append(root)
            }
        }
        return TwoComponentProvenance(
            inherited: mergeProvenanceRoots(inherited),
            cursorLocks: mergeProvenanceRoots(cursorLocks)
        )
    }

    private static func findBorrowScrutineeRoot(
        for expr: LilaExpr,
        subjectType: LilaType,
        ctx: CheckContext
    ) -> (path: AccessPath?, isMutable: Bool)? {
        if let pk = subjectType.pointerKind, pk.isLocal {
            return (resolveAccessPath(for: expr, ctx: ctx), pk.isMutable)
        }
        var curr = expr
        while case .memberAccess(let base, _) = curr {
            var probe = ctx
            if let (_, baseT) = try? checkExpr(base, expectedType: nil, ctx: &probe),
               let pk = baseT.pointerKind, pk.isLocal {
                return (resolveAccessPath(for: base, ctx: ctx), pk.isMutable)
            }
            curr = base
        }
        return nil
    }

    static func prepareMatchArmBindings(
        bindings: [(name: String, type: LilaType, isMutable: Bool)],
        subjectExpr: LilaExpr,
        subjectType: LilaType,
        subjectIso: IsolationOrigin?,
        subjectProvenance: TwoComponentProvenance,
        subjectDerivedThroughLink: Bool = false,
        effectiveSubjectType: LilaType,
        hasGuard: Bool,
        armScopeIdx: Int,
        ctx: inout CheckContext
    ) throws -> [String: LilaType] {
        let isTakeScrutinee: Bool = {
            if case .optionalTake = subjectExpr { return true }
            return false
        }()
        let isAddressable = !isTakeScrutinee && isAddressablePath(subjectExpr, ctx: ctx)
        let isReadOnlyViewScrutinee: Bool = {
            if case .pointer(let pk, _) = subjectType, !pk.isMutable {
                return true
            }
            return isAddressable && isPathThroughDeeplyImmutablePointer(subjectExpr, ctx: ctx)
        }()
        let subjectIsMutablePlace: Bool = {
            if !isAddressable || isTakeScrutinee { return true }
            if isReadOnlyViewScrutinee { return false }
            if case .pointer(let pk, _) = subjectType {
                return pk.isMutable
            }
            return isAddressablePathMutable(subjectExpr, ctx: ctx) == .ordinaryVar
        }()

        let anyOwnershipOrDeinit = hasOwnershipOrDeinit(effectiveSubjectType, ctx: ctx)
            || bindings.contains(where: { hasOwnershipOrDeinit($0.type, ctx: ctx) })
        let anyBorrowOnlyMutable = !anyOwnershipOrDeinit
            && bindings.contains(where: { isBorrowOnlyMutableLocal($0.type, ctx: ctx) })
        let anyNonCopyableBinding = bindings.contains(where: { isNonCopyable($0.type, ctx: ctx) })
        let anyLocalBinding = bindings.contains(where: { containsLocalType($0.type, ctx: ctx) })

        let borrowRoot = findBorrowScrutineeRoot(for: subjectExpr, subjectType: subjectType, ctx: ctx)
        let isThroughBorrow = (borrowRoot != nil)
        let anyLinkBinding = bindings.contains(where: {
            containsLinkPtr($0.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil
        })
        let isReadOnlyLinkContext = (ctx.callable.selfMode == .readOnly)
            || (ctx.callable.selfMode == nil && subjectDerivedThroughLink)
        let isThroughReadOnlySelfOrLink = isReadOnlyLinkContext && (
            subjectType.pointerKind?.isLink == true
            || pathTraversesLinkPtr(subjectExpr, ctx: ctx) != nil
            || isPathRootedAtIsolatedSelfField(subjectExpr, ctx: ctx)
            || subjectDerivedThroughLink
        )
        let isReadOnlyLinkMatch = !isTakeScrutinee && anyLinkBinding && (
            isThroughBorrow || isThroughReadOnlySelfOrLink || isReadOnlyViewScrutinee
        )

        let isPointerScrutinee = subjectType.isPointer
        let isConsumingMatch = anyOwnershipOrDeinit && (!isAddressable || isTakeScrutinee) && !isPointerScrutinee
        let isReadOnlyBorrowMatch: Bool = {
            if isReadOnlyLinkMatch { return true }
            if anyOwnershipOrDeinit && (isAddressable || isPointerScrutinee) && !isTakeScrutinee { return true }
            if isReadOnlyViewScrutinee && (anyBorrowOnlyMutable || anyNonCopyableBinding) { return true }
            return false
        }()
        let isExclusiveReborrowMatch = !anyOwnershipOrDeinit && !isReadOnlyViewScrutinee && !isReadOnlyLinkMatch && anyBorrowOnlyMutable

        if isConsumingMatch, let origin = subjectIso,
           bindings.contains(where: { !isCopyableAndPointerFree($0.type, ctx: ctx) }) {
            throw LilaCompileError.isolationError(
                "cannot match by value on '\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') because type '\(effectiveSubjectType.descriptionName)' is non-copyable"
            )
        }
        if isConsumingMatch && hasGuard && anyNonCopyableBinding {
            throw LilaCompileError.pointerError(
                "cannot use an 'if' guard on a consuming 'match' arm that binds non-copyable values"
            )
        }

        for (bName, bType, bIsMutable) in bindings where bIsMutable {
            if isReadOnlyViewScrutinee || isReadOnlyLinkMatch {
                throw LilaCompileError.pointerError(
                    "cannot bind mutable 'var' pattern '\(bName)' when matching read-only '\(subjectType.descriptionName)'"
                )
            }
            if anyOwnershipOrDeinit && !isConsumingMatch {
                throw LilaCompileError.pointerError(
                    "cannot use 'var' pattern '\(bName)' on addressable ownership/deinit union; match yields a read-only 'view' borrow"
                )
            }
            if !isConsumingMatch && !subjectIsMutablePlace
                && (isNonCopyable(bType, ctx: ctx) || containsLocalType(bType, ctx: ctx)) {
                throw LilaCompileError.pointerError(
                    "cannot use 'var' pattern '\(bName)' on immutable 'let' scrutinee '\(effectiveSubjectType.descriptionName)'"
                )
            }
        }

        let armLockMode: BorrowLockMode = {
            if isReadOnlyBorrowMatch { return .read }
            if isExclusiveReborrowMatch { return .exclusive }
            if bindings.contains(where: { containsMutableLocal($0.type, ctx: ctx) }) { return .exclusive }
            return .read
        }()

        let subjPath: AccessPath? = {
            if isReadOnlyLinkMatch {
                if let bRoot = borrowRoot {
                    return bRoot.path
                }
                return AccessPath(rootScopeDepth: -1, rootName: "self", fields: [])
            }
            return isAddressable ? resolveAccessPath(for: subjectExpr, ctx: ctx) : nil
        }()
        if let subjPath, !bindings.isEmpty, (isReadOnlyBorrowMatch || isExclusiveReborrowMatch || anyLocalBinding) {
            try checkBorrowLocks(accessing: subjPath, through: subjectExpr, isWrite: armLockMode == .exclusive, ctx: ctx)
        }

        let armLockProv: TwoComponentProvenance = {
            guard !bindings.isEmpty,
                  (isReadOnlyBorrowMatch || isExclusiveReborrowMatch || anyLocalBinding || isConsumingMatch) else {
                return .empty
            }
            let useCursor = anyBorrowOnlyMutable
                || isExclusiveReborrowMatch
                || !subjectProvenance.inherited.isEmpty
                || (isReadOnlyLinkMatch && borrowRoot?.isMutable == true)
            return makeArmProvenance(
                from: subjectProvenance,
                subjectPath: subjPath,
                lockMode: armLockMode,
                addSubjectAsCursorLock: useCursor
            )
        }()

        BorrowLockValidator.recordLock(
            ownerScopeDepth: armScopeIdx,
            ownerVarName: "__match_arm",
            provenance: armLockProv,
            ctx: &ctx
        )

        var borrowedMap: [String: LilaType] = [:]
        for (bName, bType, bIsMutable) in bindings {
            let bindType: LilaType
            let bindIso: IsolationOrigin?
            let isBorrowed: Bool
            let bHasLink = containsLinkPtr(bType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil
            if isReadOnlyLinkMatch && bHasLink {
                if case .pointer(.multiple(isMutable: true), let linkPointee) = bType {
                    bindType = .pointer(.local(isMutable: false), linkPointee)
                } else if case .pointer(.local(isMutable: true), let pt) = bType {
                    bindType = .pointer(.local(isMutable: false), pt)
                } else {
                    bindType = .pointer(.local(isMutable: false), bType)
                }
                bindIso = subjectIso
                isBorrowed = true
                borrowedMap[bName] = bindType
            } else if isReadOnlyBorrowMatch && (isNonCopyable(bType, ctx: ctx) || containsMutableLocal(bType, ctx: ctx)) {
                if let syncHit = containsSyncPtr(bType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    throw LilaCompileError.pointerError(
                        "cannot borrow '\(syncHit)' as 'view' in 'match'"
                    )
                }
                if case .pointer(.local(isMutable: true), let pt) = bType {
                    bindType = .pointer(.local(isMutable: false), pt)
                } else {
                    bindType = .pointer(.local(isMutable: false), bType)
                }
                bindIso = subjectIso
                isBorrowed = true
                borrowedMap[bName] = bindType
            } else {
                bindType = bType
                bindIso = nil
                isBorrowed = containsLocalType(bType, ctx: ctx)
            }
            let bindProv = containsLocalType(bindType, ctx: ctx) ? armLockProv : .empty
            let bindDerivedLink = bHasLink || subjectDerivedThroughLink
            ctx.program.env.scopes[armScopeIdx].variables[bName] = CheckedVarBinding(
                type: bindType,
                isMutable: bIsMutable,
                localProvenance: bindProv,
                isolationOrigin: bindIso,
                containsLocalAccess: isBorrowed,
                derivedThroughLink: bindDerivedLink
            )
            ctx.program.strictness.registerLocal(
                scopeDepth: armScopeIdx,
                name: bName,
                isMutable: bIsMutable,
                isEntryGlobal: false,
                type: bindType,
                level: ctx.callable.strictness,
                trackUnexaminedResult: true
            )
        }
        return borrowedMap
    }

    static func checkMatchStatement(
        subjectExpr: LilaExpr,
        arms: [LilaMatchArm],
        extraFirstArmSetup: ((inout CheckContext, Int) -> Void)? = nil,
        extraFirstArmCleanup: ((inout CheckContext, Int) -> Void)? = nil,
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        ctx.lastExprProvenance = .empty
        ctx.lastExprDerivedThroughLink = false
        let (loweredSubject, subjectType, subjectIso) = try checkExprFull(subjectExpr, expectedType: nil, ctx: &ctx)
        let subjectProvenance = ctx.lastExprProvenance
        let subjectDerivedThroughLink = ctx.lastExprDerivedThroughLink
            || (subjectType.pointerKind?.isLink == true)
            || (pathTraversesLinkPtr(subjectExpr, ctx: ctx) != nil)
        let effectiveSubjectType: LilaType = {
            if case .pointer(let pk, let pt) = subjectType, !pk.isSync {
                return pt
            }
            return subjectType
        }()
        let isResultMatch = LilaStrictnessTracker.isResultType(effectiveSubjectType)
        if isResultMatch {
            ctx.program.strictness.consumeResultValueIfVariable(subjectExpr, env: ctx.program.env)
        }
        guard (try lookupCheckedUnionInfo(for: effectiveSubjectType, ctx: &ctx)) != nil else {
            throw LilaCompileError.invalidMatchTarget(effectiveSubjectType.descriptionName)
        }

        var matrix: [[LilaPattern]] = []
        var loweredArms: [LilaMatchArm] = []
        let baseline = ctx.flow.branch(program: ctx.program)
        var armResults: [(state: FlowState.BranchSnapshot, exits: Bool)] = []
        var seenCatchAllResultArm = false

        for (armIdx, arm) in arms.enumerated() {
            var seenBindings = Set<String>()
            let (loweredPattern, bindings) = try checkPattern(
                arm.pattern,
                expectedType: effectiveSubjectType,
                isTopLevel: true,
                seenBindings: &seenBindings,
                ctx: &ctx
            )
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
            var loweredGuard: LilaExpr? = nil
            var loweredBody: [LilaStmt] = []
            var borrowedBindings: [String: LilaType] = [:]
            do {
                ctx.program.env.pushScope()
                let armScopeIdx = ctx.program.env.scopes.count - 1
                defer {
                    if armIdx == 0 {
                        extraFirstArmCleanup?(&ctx, armScopeIdx)
                    }
                    ctx.popScope()
                }
                borrowedBindings = try prepareMatchArmBindings(
                    bindings: bindings,
                    subjectExpr: subjectExpr,
                    subjectType: subjectType,
                    subjectIso: subjectIso,
                    subjectProvenance: subjectProvenance,
                    subjectDerivedThroughLink: subjectDerivedThroughLink,
                    effectiveSubjectType: effectiveSubjectType,
                    hasGuard: arm.guardExpr != nil,
                    armScopeIdx: armScopeIdx,
                    ctx: &ctx
                )
                if armIdx == 0 {
                    extraFirstArmSetup?(&ctx, armScopeIdx)
                }
                if let gExpr = arm.guardExpr {
                    let savedCondCtx = ctx.readOnlyConditionContext
                    if savedCondCtx == nil {
                        ctx.readOnlyConditionContext = .matchGuard
                    }
                    let checkedG: LilaExpr
                    let gType: LilaType
                    do {
                        (checkedG, gType) = try checkExpr(gExpr, expectedType: .bool, ctx: &ctx)
                        ctx.readOnlyConditionContext = savedCondCtx
                    } catch {
                        ctx.readOnlyConditionContext = savedCondCtx
                        throw error
                    }
                    try checkTypeAssignableOrImplicitNewtype(actual: gType, expected: .bool, ctx: &ctx)
                    loweredGuard = checkedG
                }
                loweredBody = try checkStatementList(arm.body, ctx: &ctx)
            }
            let armState = ctx.flow.branch(program: ctx.program, filterBelowScopeCount: ctx.program.env.scopes.count)
            armResults.append((state: armState, exits: branchAlwaysExits(loweredBody)))

            loweredArms.append(LilaMatchArm(
                pattern: loweredPattern,
                guardExpr: loweredGuard,
                body: loweredBody,
                borrowedBindings: borrowedBindings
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
    ) throws -> (LilaPattern, [(name: String, type: LilaType, isMutable: Bool)]) {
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
            return (.binding(name), [(name: name, type: expectedType, isMutable: false)])

        case .mutableBinding(let name):
            if isTopLevel {
                throw LilaCompileError.pointerError("'var' pattern binding is only allowed inside a union variant subpattern")
            }
            if seenBindings.contains(name) {
                throw LilaCompileError.duplicateVariable(name)
            }
            seenBindings.insert(name)
            return (.mutableBinding(name), [(name: name, type: expectedType, isMutable: true)])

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
                return (.binding(name), [(name: name, type: expectedType, isMutable: false)])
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
            var allBindings: [(name: String, type: LilaType, isMutable: Bool)] = []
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
        case .wildcard, .binding, .mutableBinding, .identifier:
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
            case .wildcard, .binding, .mutableBinding, .identifier:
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
        case .buffer(let elem), .localComposite(let elem):
            return containsFunctionType(elem, env: env, visited: &visited)
        case .pointer(_, let pointee):
            return containsFunctionType(pointee, env: env, visited: &visited)
        case .custom, .generic:
            guard visited.insert(type).inserted else { return false }
            switch resolveNominalInfo(type, env: env) {
            case .alias(let aliasT):
                return containsFunctionType(aliasT, env: env, visited: &visited)
            case .newtype(_, let baseRuntimeType):
                return containsFunctionType(baseRuntimeType, env: env, visited: &visited)
            case .nominal(_, let fieldTypes):
                return fieldTypes.contains { containsFunctionType($0, env: env, visited: &visited) }
            case .activeTypeParam, .none:
                return false
            }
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
        case .mutableBinding(let n):
            return "var \(n)"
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
