// PatternMatchingAndUnions.swift
//
// Union variant construction, `match` statement checking, and
// pattern exhaustiveness and usefulness analysis for LilaTypeChecker.

import Foundation

/// Checked path metadata for a single variant/constructor argument.
private struct VariantArgPath {
    let path: LilaTypeChecker.AccessPath?
    let isExclusive: Bool
}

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
        let savedState = ctx.captureSpeculativeState()
        do {
            let (lExpr, lType, lIso) = try checkExprFull(lhsExpr, expectedType: nil, ctx: &ctx)
            let (rExpr, rType, rIso) = try checkExprFull(rhsExpr, expectedType: lType, ctx: &ctx)
            return (lExpr, lType, lIso, rExpr, rType, rIso)
        } catch let error as LilaCompileError {
            let shouldDefer: Bool
            if case .cannotInferTypeArgument = error.kind {
                shouldDefer = true
            } else if case .ambiguousVariant = error.kind {
                shouldDefer = true
            } else {
                shouldDefer = false
            }
            guard shouldDefer else { throw error }
            ctx.restoreSpeculativeState(savedState)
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
                if case .custom(let base) = aliasType {
                    if let u = ctx.program.env.lookupUnion(base) {
                        return (u, nil)
                    }
                } else if case .generic(let base, let args) = aliasType {
                    if let u = ctx.program.env.lookupUnion(base) {
                        return (u, args)
                    }
                }
                return nil
            }
            if scope.hasDeclarationNamed(typeName) {
                return nil
            }
        }
        return nil
    }

    private static func nominalBaseName(of type: LilaType) -> String? {
        if case .custom(let name) = type { return name }
        if case .generic(let name, _) = type { return name }
        return nil
    }

    static func resolveUnqualifiedVariant(
        name: String,
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
        ctx: inout CheckContext
    ) throws -> (CheckedUnionDef, LilaUnionVariant)? {
        if let exp = expectedType {
            let directName = nominalBaseName(of: exp)
            let baseUnionName: String? = {
                if let dn = directName, ctx.program.env.lookupUnion(dn) != nil {
                    return dn
                }
                if let u = ctx.program.env.immediateNewtypeUnderlying(exp) {
                    return nominalBaseName(of: u)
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

    private static func matchVariantArguments(
        unionName: String,
        variant: LilaUnionVariant,
        args: [LilaCallArg]
    ) throws -> (argFieldTypes: [LilaType], canonicalIndices: [Int]) {
        guard args.contains(where: { $0.label != nil }) else {
            guard args.count == variant.fields.count else {
                throw LilaCompileError.argumentCountMismatch(expected: variant.fields.count, actual: args.count)
            }
            return (variant.fields.map(\.type), Array(0..<variant.fields.count))
        }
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
    }

    private static func checkUnionVariantArg(
        arg: LilaCallArg,
        fieldType: LilaType,
        preChecked: (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?,
        preCheckedProvenance: TwoComponentProvenance?,
        unionName: String,
        variantName: String,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, path: VariantArgPath, provenance: TwoComponentProvenance) {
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
            (checkedExpr, valType, valIso) = try checkExprFull(rawExpr, expectedType: expectedExprHint(for: fieldType), ctx: &ctx)
            argProv = ctx.lastExprProvenance
        }
        try PureReadConditionValidator.forbidSyncPtrArgument(type: valType, ctx: ctx)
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
        return (finalExpr, VariantArgPath(path: argPath, isExclusive: isExclusive), argProv)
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
        let effectiveExpected = effectiveExpectedUnionType(
            unionDef: unionDef,
            expectedType: expectedType,
            ctx: ctx
        )
        if let special = try constructVoidResultOkIfApplicable(
            unionDef: unionDef,
            variant: variant,
            explicitTypeArgs: explicitTypeArgs,
            args: args,
            effectiveExpected: effectiveExpected,
            tryErrorHint: tryErrorHint,
            ctx: &ctx
        ) {
            return special
        }

        let (argFieldTypes, canonicalIndices) = try matchVariantArguments(
            unionName: unionDef.name,
            variant: variant,
            args: args
        )
        if unionDef.typeParams.isEmpty {
            return try constructMonomorphicUnionVariant(
                unionDef: unionDef,
                variant: variant,
                explicitTypeArgs: explicitTypeArgs,
                args: args,
                argFieldTypes: argFieldTypes,
                canonicalIndices: canonicalIndices,
                ctx: &ctx
            )
        }
        return try constructGenericUnionVariant(
            unionDef: unionDef,
            variant: variant,
            explicitTypeArgs: explicitTypeArgs,
            args: args,
            argFieldTypes: argFieldTypes,
            canonicalIndices: canonicalIndices,
            effectiveExpected: effectiveExpected,
            tryErrorHint: tryErrorHint,
            ctx: &ctx
        )
    }

    private static func effectiveExpectedUnionType(
        unionDef: CheckedUnionDef,
        expectedType: LilaType?,
        ctx: CheckContext
    ) -> LilaType? {
        guard let exp = expectedType else { return nil }
        if let base = nominalBaseName(of: exp), base == unionDef.name {
            return exp
        }
        if let u = ctx.program.env.immediateNewtypeUnderlying(exp),
           let base = nominalBaseName(of: u), base == unionDef.name {
            return u
        }
        return exp
    }

    /// Handles the zero-payload, Void-`Ok` form of the built-in `Result` union.
    /// Returns `nil` when construction should proceed through normal argument matching.
    private static func constructVoidResultOkIfApplicable(
        unionDef: CheckedUnionDef,
        variant: LilaUnionVariant,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        effectiveExpected: LilaType?,
        tryErrorHint: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType)? {
        guard unionDef.name == "Result", variant.name == "Ok" else { return nil }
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
        }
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
        return nil
    }

    private static func checkUnionConstructionIsolation(
        unionDef: CheckedUnionDef,
        constructionContainsLink: Bool,
        isInsideIsolatedObject: Bool,
        ctx: CheckContext
    ) throws {
        let definitionCarriesLink = unionDef.variants.contains { variant in
            variant.fields.contains {
                containsLinkPtr($0.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil
            }
        }
        let requiresIsolatedContext = constructionContainsLink
            || (unionDef.isIsolatedWhereType && definitionCarriesLink)
        if !isInsideIsolatedObject && requiresIsolatedContext {
            throw LilaCompileError.isolationError(
                "cannot construct 'link'-bearing union '\(unionDef.name)' outside an 'isolated object'"
            )
        }
    }

    private static func validateVariantArgPaths(
        _ argPaths: [VariantArgPath],
        unionName: String,
        variantName: String
    ) throws {
        for i in 0..<argPaths.count {
            guard let pathI = argPaths[i].path else { continue }
            for j in (i + 1)..<argPaths.count {
                guard let pathJ = argPaths[j].path else { continue }
                if pathI.overlaps(pathJ) && (argPaths[i].isExclusive || argPaths[j].isExclusive) {
                    throw DiagnosticBuilder.overlappingPathInVariant(
                        rootName: pathI.rootName,
                        union: unionName,
                        variant: variantName
                    )
                }
            }
        }
    }

    /// A union value only stores the selected variant's payload, so construction isolation
    /// depends on whether that payload (after type-argument substitution) contains a link pointer.
    private static func variantPayloadContainsLink(
        _ fieldTypes: [LilaType],
        ctx: CheckContext
    ) -> Bool {
        fieldTypes.contains {
            containsLinkPtr($0, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil
        }
    }

    private static func constructMonomorphicUnionVariant(
        unionDef: CheckedUnionDef,
        variant: LilaUnionVariant,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        argFieldTypes: [LilaType],
        canonicalIndices: [Int],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if let explicit = explicitTypeArgs {
            throw LilaCompileError.genericArgumentCountMismatch(
                name: unionDef.name,
                expected: 0,
                actual: explicit.count
            )
        }
        let variantContainsLink = variantPayloadContainsLink(variant.fields.map(\.type), ctx: ctx)
        try checkUnionConstructionIsolation(
            unionDef: unionDef,
            constructionContainsLink: variantContainsLink,
            isInsideIsolatedObject: ctx.callable.isInsideIsolatedObject,
            ctx: ctx
        )
        var orderedArgs = Array(repeating: LilaCallArg(label: nil, expr: .boolean(false)), count: variant.fields.count)
        var argPaths: [VariantArgPath] = []
        var argProvenances: [TwoComponentProvenance] = []
        var fieldParams: [LilaParam] = []
        for i in 0..<args.count {
            let fieldType = argFieldTypes[i]
            let checked = try checkUnionVariantArg(
                arg: args[i],
                fieldType: fieldType,
                preChecked: nil,
                preCheckedProvenance: nil,
                unionName: unionDef.name,
                variantName: variant.name,
                ctx: &ctx
            )
            argPaths.append(checked.path)
            argProvenances.append(checked.provenance)
            fieldParams.append(LilaParam(name: "v\(i)", type: fieldType))
            orderedArgs[canonicalIndices[i]] = LilaCallArg(label: nil, expr: checked.expr)
        }
        try validateVariantArgPaths(argPaths, unionName: unionDef.name, variantName: variant.name)
        ctx.lastExprProvenance = provenanceForLocalCompositeConstruction(
            params: fieldParams,
            argExprs: args.map(\.expr),
            argProvenances: argProvenances,
            ctx: ctx
        )
        return (.constructUnion(typeName: unionDef.name, variant: variant.name, args: orderedArgs), .custom(unionDef.name))
    }

    private static func constructGenericUnionVariant(
        unionDef: CheckedUnionDef,
        variant: LilaUnionVariant,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        argFieldTypes: [LilaType],
        canonicalIndices: [Int],
        effectiveExpected: LilaType?,
        tryErrorHint: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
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

        var typeArgs: [LilaType] = []
        for tp in unionDef.typeParams {
            guard let bound = bindings[tp.name] else {
                throw LilaCompileError.cannotInferTypeArgument(param: tp.name, target: unionDef.name)
            }
            typeArgs.append(bound)
        }
        try registerComptimeFunctions(in: typeArgs, ctx: &ctx)
        let instantiatedType = LilaType.generic(name: unionDef.name, args: typeArgs)
        let variantFieldTypes = try variant.fields.map {
            try substituteType($0.type, map: bindings, selfType: instantiatedType, ctx: ctx)
        }
        let variantContainsLink = variantPayloadContainsLink(variantFieldTypes, ctx: ctx)
        try checkUnionConstructionIsolation(
            unionDef: unionDef,
            constructionContainsLink: variantContainsLink,
            isInsideIsolatedObject: ctx.callable.isInsideIsolatedObject,
            ctx: ctx
        )
        try verifyTypeArgsAgainstParams(
            name: unionDef.name,
            typeParams: unionDef.typeParams,
            args: typeArgs,
            selfType: instantiatedType,
            ctx: ctx
        )

        var orderedArgs = Array(repeating: LilaCallArg(label: nil, expr: .boolean(false)), count: variant.fields.count)
        var argPaths: [VariantArgPath] = []
        var argProvenances: [TwoComponentProvenance] = []
        var fieldParams: [LilaParam] = []
        for i in 0..<args.count {
            let subFieldType = try substituteType(argFieldTypes[i], map: bindings, selfType: instantiatedType, ctx: ctx)
            let checked = try checkUnionVariantArg(
                arg: args[i],
                fieldType: subFieldType,
                preChecked: preChecked[i],
                preCheckedProvenance: i < invMeta.count ? invMeta[i].provenance : nil,
                unionName: unionDef.name,
                variantName: variant.name,
                ctx: &ctx
            )
            argPaths.append(checked.path)
            argProvenances.append(checked.provenance)
            fieldParams.append(LilaParam(name: "v\(i)", type: subFieldType))
            orderedArgs[canonicalIndices[i]] = LilaCallArg(label: nil, expr: checked.expr)
        }
        try validateVariantArgPaths(argPaths, unionName: unionDef.name, variantName: variant.name)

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

    private static func prepareMatchArmBindings(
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
            switch subjectExpr {
            case .optionalTake, .take: return true
            default: return false
            }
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

        try validateMutablePatternBindings(
            bindings,
            subjectType: subjectType,
            effectiveSubjectType: effectiveSubjectType,
            isReadOnlyViewScrutinee: isReadOnlyViewScrutinee,
            isReadOnlyLinkMatch: isReadOnlyLinkMatch,
            anyOwnershipOrDeinit: anyOwnershipOrDeinit,
            isConsumingMatch: isConsumingMatch,
            subjectIsMutablePlace: subjectIsMutablePlace,
            ctx: ctx
        )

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

        return try installMatchArmBindings(
            bindings: bindings,
            isReadOnlyLinkMatch: isReadOnlyLinkMatch,
            isReadOnlyBorrowMatch: isReadOnlyBorrowMatch,
            subjectIso: subjectIso,
            subjectDerivedThroughLink: subjectDerivedThroughLink,
            armLockProv: armLockProv,
            armScopeIdx: armScopeIdx,
            ctx: &ctx
        )
    }

    private static func validateMutablePatternBindings(
        _ bindings: [(name: String, type: LilaType, isMutable: Bool)],
        subjectType: LilaType,
        effectiveSubjectType: LilaType,
        isReadOnlyViewScrutinee: Bool,
        isReadOnlyLinkMatch: Bool,
        anyOwnershipOrDeinit: Bool,
        isConsumingMatch: Bool,
        subjectIsMutablePlace: Bool,
        ctx: CheckContext
    ) throws {
        for (bName, bType, bIsMutable) in bindings where bIsMutable {
            if let pk = bType.pointerKind, pk.isLocal {
                throw LilaCompileError.pointerError(
                    "cannot use 'var' pattern '\(bName)' for bare '\(pk.modifierDescription)' borrow"
                )
            }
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
    }

    private static func installMatchArmBindings(
        bindings: [(name: String, type: LilaType, isMutable: Bool)],
        isReadOnlyLinkMatch: Bool,
        isReadOnlyBorrowMatch: Bool,
        subjectIso: IsolationOrigin?,
        subjectDerivedThroughLink: Bool,
        armLockProv: TwoComponentProvenance,
        armScopeIdx: Int,
        ctx: inout CheckContext
    ) throws -> [String: LilaType] {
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
                if let syncHit = containsSyncPtr(bType, ctx: ctx) {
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
                trackUnexaminedResult: true,
                allowedWarnings: ctx.callable.allowedWarnings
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
        let matchUnionInfo = try lookupCheckedUnionInfo(for: effectiveSubjectType, ctx: &ctx)
        let isTupleSubject: Bool = {
            if case .tuple = effectiveSubjectType { return true }
            return false
        }()
        guard matchUnionInfo != nil || isTupleSubject else {
            throw LilaCompileError.invalidMatchTarget(effectiveSubjectType.descriptionName)
        }
        if isTupleSubject {
            try validateTupleMatchSubject(
                subjectExpr: subjectExpr,
                rawSubjectType: subjectType,
                subjectTupleType: effectiveSubjectType,
                arms: arms,
                ctx: &ctx
            )
        }
        let subjectIsOwnedOrConsumed = !isAddressablePath(subjectExpr, ctx: ctx)
        let isMetadataUnionTagMatch: Bool = {
            guard let uInfo = matchUnionInfo,
                  case .selfRef = subjectExpr,
                  ctx.callable.selfMode == .readOnly else { return false }
            return uInfo.def.isBuiltIn
                || LilaStdlibNames.channelsResultUnionNames.contains(baseNominalDisplayName(uInfo.def.name))
        }()
        if !subjectIsOwnedOrConsumed,
           !isMetadataUnionTagMatch,
           containsSyncPtr(effectiveSubjectType, ctx: ctx) != nil,
           isNonCopyable(effectiveSubjectType, ctx: ctx) {
            throw LilaCompileError.pointerError(
                "cannot borrow-match non-copyable '\(effectiveSubjectType.descriptionName)' containing a sync pointer; use 'match take <place>' or match a fresh rvalue"
            )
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
                case .wildcard, .identifier, .binding, .mutableBinding,
                     .intLiteral, .boolLiteral, .stringLiteral, .variant, .tuple:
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
                var didRunFirstArmSetup = false
                defer {
                    if armIdx == 0 && didRunFirstArmSetup {
                        extraFirstArmCleanup?(&ctx, armScopeIdx)
                    }
                    ctx.popScope()
                }
                if subjectIsOwnedOrConsumed {
                    let discardedTypes = try collectDiscardedPatternTypes(
                        loweredPattern,
                        expectedType: effectiveSubjectType,
                        ctx: &ctx
                    )
                    for discardedType in discardedTypes {
                        try checkLocalValuePureDeinit(discardedType, context: "match subject", ctx: &ctx)
                    }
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
                    didRunFirstArmSetup = true
                }
                if let gExpr = arm.guardExpr {
                    loweredGuard = try checkMatchGuardExpr(gExpr, ctx: &ctx)
                }
                loweredBody = try checkStatementList(arm.body, ctx: &ctx)
                if subjectIsOwnedOrConsumed {
                    for (bName, bType, _) in bindings where borrowedBindings[bName] == nil {
                        let bKey = VarKey(scopeDepth: armScopeIdx, name: bName)
                        if ctx.flow.moveState(of: bKey) != .moved {
                            try checkLocalValuePureDeinit(bType, context: "match subject", ctx: &ctx)
                        }
                    }
                }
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

    private static func collectDiscardedPatternTypes(
        _ pattern: LilaPattern,
        expectedType: LilaType,
        ctx: inout CheckContext
    ) throws -> [LilaType] {
        switch pattern {
        case .wildcard:
            return [expectedType]
        case .intLiteral, .boolLiteral, .stringLiteral, .identifier, .binding, .mutableBinding:
            return []
        case .tuple(let subs):
            guard case .tuple(let elems) = expectedType, elems.count == subs.count else {
                return []
            }
            var out: [LilaType] = []
            for (sub, elemType) in zip(subs, elems) {
                out.append(contentsOf: try collectDiscardedPatternTypes(sub, expectedType: elemType, ctx: &ctx))
            }
            return out
        case .variant(_, let vName, let subs):
            guard let info = try lookupCheckedUnionInfo(for: expectedType, ctx: &ctx),
                  let variant = info.def.variants.first(where: { $0.name == vName }),
                  variant.fields.count == subs.count else {
                return []
            }
            var out: [LilaType] = []
            for (sub, field) in zip(subs, variant.fields) {
                out.append(contentsOf: try collectDiscardedPatternTypes(sub, expectedType: field.type, ctx: &ctx))
            }
            return out
        }
    }

    private static func validateTupleMatchSubject(
        subjectExpr: LilaExpr,
        rawSubjectType: LilaType,
        subjectTupleType: LilaType,
        arms: [LilaMatchArm],
        ctx: inout CheckContext
    ) throws {
        guard case .tuple = subjectTupleType else { return }
        let isBorrowed = isAddressablePath(subjectExpr, ctx: ctx)
        let isReadOnlyBorrow: Bool = {
            if case .pointer(let pk, _) = rawSubjectType {
                return !pk.isMutable
            }
            return isBorrowed && isAddressablePathMutable(subjectExpr, ctx: ctx) == .ordinaryLet
        }()
        if isReadOnlyBorrow {
            for arm in arms {
                try rejectMutableBindings(in: arm.pattern)
            }
        }
        _ = ctx
    }

    private static func rejectMutableBindings(in pattern: LilaPattern) throws {
        switch pattern {
        case .mutableBinding:
            throw LilaCompileError.pointerError("'var' pattern binding is not allowed when matching a read-only tuple subject")
        case .variant(_, _, let subs), .tuple(let subs):
            for sub in subs { try rejectMutableBindings(in: sub) }
        case .wildcard, .identifier, .binding, .intLiteral, .boolLiteral, .stringLiteral:
            break
        }
    }

    private static func checkMatchGuardExpr(
        _ guardExpr: LilaExpr,
        ctx: inout CheckContext
    ) throws -> LilaExpr {
        let savedCondCtx = ctx.readOnlyConditionContext
        if savedCondCtx == nil {
            ctx.readOnlyConditionContext = .matchGuard
        }
        defer { ctx.readOnlyConditionContext = savedCondCtx }
        let (checkedG, gType) = try checkExpr(guardExpr, expectedType: .bool, ctx: &ctx)
        try checkTypeAssignableOrImplicitNewtype(actual: gType, expected: .bool, ctx: &ctx)
        return checkedG
    }

    private static func verifyPatternQualifier(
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
        allowLiteralTopLevel: Bool = false,
        ctx: inout CheckContext
    ) throws -> (LilaPattern, [(name: String, type: LilaType, isMutable: Bool)]) {
        switch pattern {
        case .wildcard:
            return (.wildcard, [])

        case .intLiteral(let v):
            if isTopLevel && !allowLiteralTopLevel {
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
            if isTopLevel && !allowLiteralTopLevel {
                let info = try lookupCheckedUnionInfo(for: expectedType, ctx: &ctx)
                throw LilaCompileError.invalidMatchVariant(union: info?.baseName ?? expectedType.descriptionName, variant: b ? "true" : "false")
            }
            guard expectedType == .bool else {
                throw LilaCompileError.typeMismatch(expected: expectedType.descriptionName, actual: "Bool")
            }
            return (.boolLiteral(b), [])

        case .stringLiteral(let s):
            if isTopLevel && !allowLiteralTopLevel {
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
                throw LilaCompileError.pointerError("'var' pattern binding is only allowed inside a union variant or tuple subpattern")
            }
            if seenBindings.contains(name) {
                throw LilaCompileError.duplicateVariable(name)
            }
            seenBindings.insert(name)
            return (.mutableBinding(name), [(name: name, type: expectedType, isMutable: true)])

        case .identifier(let name):
            if isTopLevel {
                if let info = try lookupCheckedUnionInfo(for: expectedType, ctx: &ctx) {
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
                }
                if allowLiteralTopLevel {
                    if seenBindings.contains(name) {
                        throw LilaCompileError.duplicateVariable(name)
                    }
                    seenBindings.insert(name)
                    return (.binding(name), [(name: name, type: expectedType, isMutable: false)])
                }
                throw LilaCompileError.invalidMatchTarget(expectedType.descriptionName)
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

        case .tuple(let subpatterns):
            guard case .tuple(let elementTypes) = expectedType else {
                throw LilaCompileError.typeMismatch(expected: expectedType.descriptionName, actual: "tuple pattern")
            }
            guard subpatterns.count == elementTypes.count else {
                throw LilaCompileError.typeMismatch(
                    expected: expectedType.descriptionName,
                    actual: "\(subpatterns.count)-element tuple pattern"
                )
            }
            var loweredSubs: [LilaPattern] = []
            var allBindings: [(name: String, type: LilaType, isMutable: Bool)] = []
            for (subpat, elementType) in zip(subpatterns, elementTypes) {
                let (loweredSub, subBindings) = try checkPattern(
                    subpat,
                    expectedType: elementType,
                    isTopLevel: false,
                    seenBindings: &seenBindings,
                    ctx: &ctx
                )
                loweredSubs.append(loweredSub)
                allBindings.append(contentsOf: subBindings)
            }
            return (.tuple(loweredSubs), allBindings)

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

    private static func isIrrefutable(_ pattern: LilaPattern) -> Bool {
        switch pattern {
        case .wildcard, .binding, .mutableBinding, .identifier:
            return true
        case .tuple(let subs):
            return subs.allSatisfy(isIrrefutable)
        case .variant, .intLiteral, .boolLiteral, .stringLiteral:
            return false
        }
    }

    private static func irrefutableDefaultMatrix(_ matrix: [[LilaPattern]]) -> [[LilaPattern]] {
        matrix.compactMap { mRow -> [LilaPattern]? in
            isIrrefutable(mRow[0]) ? Array(mRow.dropFirst()) : nil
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
            if presentVariants.count != variants.count {
                return try isPatternUseful(
                    row: pRest,
                    against: irrefutableDefaultMatrix(matrix),
                    types: tRest,
                    ctx: &ctx
                )
            }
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
        }

        if case .tuple(let elementTypes) = t0 {
            let arity = elementTypes.count
            if case .tuple(let subpats) = p0 {
                guard subpats.count == arity else { return false }
                let specMatrix = specializeMatrixForTuple(matrix, arity: arity)
                let specRow = subpats + pRest
                let specTypes = elementTypes + tRest
                return try isPatternUseful(row: specRow, against: specMatrix, types: specTypes, ctx: &ctx)
            }
            if isIrrefutable(p0) {
                let wildSubs = Array(repeating: LilaPattern.wildcard, count: arity)
                let specMatrix = specializeMatrixForTuple(matrix, arity: arity)
                let specRow = wildSubs + pRest
                let specTypes = elementTypes + tRest
                return try isPatternUseful(row: specRow, against: specMatrix, types: specTypes, ctx: &ctx)
            }
            return false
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
            if !(hasTrue && hasFalse) {
                return try isPatternUseful(
                    row: pRest,
                    against: irrefutableDefaultMatrix(matrix),
                    types: tRest,
                    ctx: &ctx
                )
            }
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
        return try isPatternUseful(
            row: pRest,
            against: irrefutableDefaultMatrix(matrix),
            types: tRest,
            ctx: &ctx
        )
    }

    private static func specializeMatrixForLiteral(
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

    private static func specializeMatrixForTuple(
        _ matrix: [[LilaPattern]],
        arity: Int
    ) -> [[LilaPattern]] {
        matrix.compactMap { mRow -> [LilaPattern]? in
            let rest = Array(mRow.dropFirst())
            switch mRow[0] {
            case .tuple(let subs):
                guard subs.count == arity else { return nil }
                return subs + rest
            case .wildcard, .binding, .mutableBinding, .identifier:
                return Array(repeating: LilaPattern.wildcard, count: arity) + rest
            case .variant, .intLiteral, .boolLiteral, .stringLiteral:
                return nil
            }
        }
    }

    private static func specializeMatrix(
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
            case .intLiteral, .boolLiteral, .stringLiteral, .tuple:
                return nil
            }
        }
    }

    static func missingMatchPatterns(
        against matrix: [[LilaPattern]],
        type: LilaType,
        ctx: inout CheckContext
    ) throws -> [String] {
        if type == .bool {
            var hasTrue = false
            var hasFalse = false
            for row in matrix {
                if case .boolLiteral(let b) = row[0] {
                    if b { hasTrue = true } else { hasFalse = true }
                } else if isIrrefutable(row[0]) {
                    return []
                }
            }
            var missing: [String] = []
            if !hasTrue { missing.append("true") }
            if !hasFalse { missing.append("false") }
            return missing
        }
        if case .tuple(let elementTypes) = type {
            let specMatrix = specializeMatrixForTuple(matrix, arity: elementTypes.count)
            var columnAlternatives: [[String]] = []
            for (idx, elemType) in elementTypes.enumerated() {
                let colMatrix = specMatrix.map { [$0[idx]] }
                if try isPatternUseful(row: [.wildcard], against: colMatrix, types: [elemType], ctx: &ctx) {
                    let subMissing = try missingMatchPatterns(against: colMatrix, type: elemType, ctx: &ctx)
                    columnAlternatives.append(subMissing.isEmpty ? ["_"] : subMissing)
                } else {
                    columnAlternatives.append(["_"])
                }
            }
            var combinations: [[String]] = [[]]
            for alternatives in columnAlternatives {
                var next: [[String]] = []
                for prefix in combinations {
                    for alt in alternatives {
                        next.append(prefix + [alt])
                    }
                }
                combinations = next
            }
            return combinations.map { "(\($0.joined(separator: ", ")))" }
        }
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
                // Expand nested missing alternatives into one pattern per combination
                // (e.g. `Some(Ok)`, `Some(Err)`) instead of truncating to the first field case.
                var fieldAlternatives: [[String]] = []
                for (idx, field) in variant.fields.enumerated() {
                    let colMatrix = specMatrix.map { [$0[idx]] }
                    if try isPatternUseful(row: [.wildcard], against: colMatrix, types: [field.type], ctx: &ctx) {
                        let subMissing = try missingMatchPatterns(against: colMatrix, type: field.type, ctx: &ctx)
                        fieldAlternatives.append(subMissing.isEmpty ? ["_"] : subMissing)
                    } else {
                        fieldAlternatives.append(["_"])
                    }
                }
                var combinations: [[String]] = [[]]
                for alternatives in fieldAlternatives {
                    var next: [[String]] = []
                    for prefix in combinations {
                        for alt in alternatives {
                            next.append(prefix + [alt])
                        }
                    }
                    combinations = next
                }
                for combo in combinations {
                    missing.append("\(variant.name)(\(combo.joined(separator: ", ")))")
                }
            }
        }
        return missing
    }

    /// Returns `true` if `type` is a function type or structurally contains a function type.
    static func containsFunctionType(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        var visited = Set<LilaType>()
        return containsFunctionType(type, env: env, visited: &visited)
    }

    private static func containsFunctionType(
        _ type: LilaType,
        env: LilaTypeEnv,
        visited: inout Set<LilaType>
    ) -> Bool {
        switch type {
        case .function, .erasedClosure, .invocation, .threadHandle:
            return true
        case .pipeControlHandle, .pendingHandle:
            return false
        case .tuple(let elements):
            return elements.contains { containsFunctionType($0, env: env, visited: &visited) }
        case .buffer(let elem), .moveRoot(let elem), .localComposite(let elem):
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
            case .nominal(let flags, let fieldTypes):
                if flags.isUnboxedCallable { return true }
                return fieldTypes.contains { containsFunctionType($0, env: env, visited: &visited) }
            case .activeTypeParam, .none:
                return false
            }
        // Leaf/placeholder types; `.associated` resolution is context-dependent and
        // intentionally not followed here (preserves existing behavior).
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .associated, .constant, .reflectDescriptor, .inferred, .channelHandle:
            return false
        }
    }

    private static func containsSelfType(_ type: LilaType) -> Bool {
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
        case .tuple(let subs):
            return "(\(subs.map(patternDescription).joined(separator: ", ")))"
        case .variant(let typeName, let name, let subs):
            let prefix = typeName.map { "\($0)." } ?? ""
            if subs.isEmpty {
                return "\(prefix)\(name)"
            }
            return "\(prefix)\(name)(\(subs.map(patternDescription).joined(separator: ", ")))"
        }
    }

}
