// TupleChecking.swift
//
// Tuple literal, member/index, destructuring `let`, tuple `for` loop, and
// tuple-pattern type checking helpers for `LilaTypeChecker`.

import Foundation

extension LilaTypeChecker {
    // MARK: - Tuple Index Parsing

    /// Parses a tuple member name (`.0`, `.1`, ...) strictly as a non-negative
    /// base-10 integer. Returns nil for named fields, signs, or non-digit text.
    static func tupleElementIndex(_ member: String) -> Int? {
        guard !member.isEmpty else { return nil }
        var value = 0
        for scalar in member.unicodeScalars {
            guard scalar.value >= 48 && scalar.value <= 57 else { return nil }
            let digit = Int(scalar.value - 48)
            if value > (Int.max - digit) / 10 { return nil }
            value = value * 10 + digit
        }
        return value
    }

    static func tupleElementType(
        _ tupleType: LilaType,
        member: String
    ) throws -> LilaType {
        guard case .tuple(let elements) = tupleType else {
            throw LilaCompileError.typeMismatch(expected: "tuple", actual: tupleType.descriptionName)
        }
        guard let index = tupleElementIndex(member) else {
            throw LilaCompileError.undefinedMember(type: tupleType.descriptionName, member: member)
        }
        guard index < elements.count else {
            throw LilaCompileError.invalidSubscript(
                "tuple index '.\(member)' is out of bounds for '\(tupleType.descriptionName)'"
            )
        }
        return elements[index]
    }

    // MARK: - Tuple Literal Checking

    static func checkTupleLiteralExpr(
        _ elements: [LilaExpr],
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        guard elements.count >= 2 else {
            throw LilaCompileError.invalidSubscript("tuples require at least two elements")
        }
        let expectedTuple: [LilaType]?
        if let expected = expectedType, case .tuple(let expectedElements) = expected,
           expectedElements.count == elements.count {
            expectedTuple = expectedElements
        } else {
            expectedTuple = nil
        }

        var lowered: [LilaExpr] = []
        lowered.reserveCapacity(elements.count)
        var elementTypes: [LilaType] = []
        elementTypes.reserveCapacity(elements.count)
        var accesses: [CallAccessRecord] = []
        accesses.reserveCapacity(elements.count)
        var isolationOrigin: IsolationOrigin?
        var isolationCount = 0
        var tupleProvenance = TwoComponentProvenance.empty
        var anyDerivedThroughLink = false

        for (index, rawElement) in elements.enumerated() {
            let expectedElement: LilaType? = expectedTuple?[index]
            ctx.lastExprProvenance = .empty
            ctx.lastExprDerivedThroughLink = false
            let (checkedElement, inferredType, elementIsolation) = try checkExprFull(
                rawElement,
                expectedType: expectedElement,
                ctx: &ctx
            )
            let elementProvenance = ctx.lastExprProvenance
            if ctx.lastExprDerivedThroughLink {
                anyDerivedThroughLink = true
            }
            if case .selfRef = rawElement,
               (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                throw DiagnosticBuilder.selfCannotEscape(selfMode: ctx.callable.selfMode)
            }
            if let iso = elementIsolation {
                isolationCount += 1
                if isolationOrigin == nil { isolationOrigin = iso }
            }
            if inferredType == .void || ctx.program.env.eraseToRuntimeType(inferredType) == .void {
                throw LilaCompileError.typeMismatch(expected: "non-Void tuple element", actual: "Void")
            }

            let targetElementType = expectedElement ?? inferredType
            let (finalElement, finalType, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawElement,
                loweredValue: checkedElement,
                inferredType: inferredType,
                targetType: targetElementType,
                isMutableBinding: true,
                contextDesc: "tuple literal element",
                allowLocalFieldStore: true,
                ctx: &ctx
            )
            tupleProvenance.inherited = mergeProvenanceRoots(
                tupleProvenance.inherited + elementProvenance.inherited
            )
            tupleProvenance.cursorLocks = mergeProvenanceRoots(
                tupleProvenance.cursorLocks + elementProvenance.cursorLocks
            )
            lowered.append(finalElement)
            elementTypes.append(finalType)

            let isTake: Bool = {
                if case .take = rawElement { return true }
                return false
            }()
            let rawPathExpr: LilaExpr = {
                if case .take(let inner) = rawElement { return inner }
                return rawElement
            }()
            let directPath = resolveAccessPath(for: rawPathExpr, ctx: ctx)
            let isTemp = directPath == nil && elementProvenance.isEmpty
            let isExclusive = isTake
                || containsMutableLocal(finalType, ctx: ctx)
                || (finalType.pointerKind?.isMutable == true)
            let capability: BorrowCapability
            if isTake {
                capability = .ownedTransfer(isMutable: finalType.pointerKind?.isMutable ?? false)
            } else if isExclusive {
                capability = .exclusiveBorrow
            } else if case .pointer(let pk, _) = finalType, pk.isLocal {
                capability = .sharedBorrow(isExplicitLocal: true)
            } else if case .pointer(let pk, _) = finalType, !pk.isMutable {
                capability = .sharedBorrow(isExplicitLocal: false)
            } else {
                capability = .valueCopy
            }
            accesses.append(CallAccessRecord(
                capability: capability,
                path: directPath,
                rootKey: syntacticRootVarKey(rawPathExpr, env: ctx.program.env),
                provenance: elementProvenance,
                isExclusive: isExclusive,
                isTemp: isTemp,
                takeVar: nil
            ))
        }

        try checkCallSiteBorrowExclusivity(
            receiverPath: nil,
            receiverProvenance: .empty,
            receiverCapability: .valueCopy,
            args: accesses,
            calleeEffects: .pure,
            ctx: ctx
        )

        let tupleType = LilaType.tuple(elementTypes)
        try ensureTypeReady(tupleType, ctx: &ctx)
        if let expected = expectedType, case .tuple = expected, expected != tupleType {
            throw LilaCompileError.typeMismatch(expected: expected.descriptionName, actual: tupleType.descriptionName)
        }
        if isolationCount > 1 {
            throw LilaCompileError.isolationError(
                "tuple literal cannot combine multiple isolated accesses"
            )
        }
        ctx.lastExprProvenance = tupleProvenance
        ctx.lastExprDerivedThroughLink = anyDerivedThroughLink
        return (.tupleLiteral(lowered), tupleType, isolationOrigin)
    }

    // MARK: - Tuple Member Assignment

    static func checkTupleElementAssignment(
        target: LilaExpr,
        member: String,
        valueExpr: LilaExpr,
        targetType: LilaType,
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        let fieldType = try tupleElementType(targetType, member: member)
        let fieldAllowsLocal = containsLocalType(targetType, ctx: ctx)
            || containsLocalType(fieldType, ctx: ctx)
        let expectedFieldExprType = fieldType.pointeeType ?? fieldType
        ctx.lastExprProvenance = .empty
        let (checkedVal, valType, valIsolation) = try checkExprFull(
            valueExpr,
            expectedType: expectedFieldExprType,
            ctx: &ctx
        )
        let valProvenance = ctx.lastExprProvenance
        if case .selfRef = valueExpr,
           (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
            throw DiagnosticBuilder.selfCannotEscape(selfMode: ctx.callable.selfMode)
        }
        if !fieldAllowsLocal, let origin = valIsolation {
            throw DiagnosticBuilder.isolatedEscape(
                origin: origin,
                action: "cannot be stored in tuple element '\(member)'"
            )
        }
        if !fieldAllowsLocal && containsLocalType(valType, ctx: ctx) {
            throw DiagnosticBuilder.localTypeCannotBeStored(
                type: valType,
                container: "non-local tuple element '\(member)'"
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
        try checkNoLocalInvocationEscape(valueExpr, context: "tuple element '\(member)'", ctx: ctx)
        let (finalVal, _, _) = try checkAndLowerPointerValueTransfer(
            rawValueExpr: valueExpr,
            loweredValue: checkedVal,
            inferredType: valType,
            targetType: fieldType,
            isMutableBinding: true,
            contextDesc: "tuple element assignment '.\(member)'",
            allowLocalFieldStore: fieldAllowsLocal,
            ctx: &ctx
        )
        if fieldAllowsLocal, let dstPath = resolveAccessPath(for: target, ctx: ctx)?.appending(member) {
            recordLocalFieldBorrowLock(dstPath: dstPath, member: member, valProvenance: valProvenance, ctx: &ctx)
        }
        if !fieldAllowsLocal {
            recordVariableEscape(valueExpr, type: valType, context: "tuple element '\(member)'", ctx: &ctx)
        }
        let (loweredTarget, _) = try checkExpr(target, expectedType: nil, ctx: &ctx)
        return .memberAssignment(target: loweredTarget, member: member, value: finalVal)
    }

    // MARK: - Destructuring Pattern Model

    enum DestructureSourceMode {
        case value
        case borrowed(isMutable: Bool)
    }

    struct DestructureBindingPlan {
        let name: String
        let type: LilaType
        let isMutable: Bool
        let localOrigin: AccessPath?
        let provenance: TwoComponentProvenance
    }

    private struct DestructureProvenanceSplit {
        let splitInheritedRoots: [ProvenanceRoot]?
        let splitCursorRoots: [ProvenanceRoot]?
        let original: TwoComponentProvenance

        init(provenance: TwoComponentProvenance, splitMultipleRoots: Bool) {
            original = provenance
            let inherited = provenance.inherited.filter { $0.path.rootScopeDepth != tempRootDepth }
            let cursors = provenance.cursorLocks.filter { $0.path.rootScopeDepth != tempRootDepth }
            // The same lock root can appear in both inherited and cursor provenance;
            // decide splitting by merged unique roots so local slice parameters still
            // produce field-disjoint splitAtMut sibling origins.
            let uniqueRootCount = TwoComponentProvenance(
                inherited: inherited,
                cursorLocks: cursors
            ).allRoots.count
            if uniqueRootCount == 1 || (uniqueRootCount > 1 && splitMultipleRoots) {
                splitInheritedRoots = inherited
                splitCursorRoots = cursors
            } else {
                splitInheritedRoots = nil
                splitCursorRoots = nil
            }
        }

        func forFields(_ fields: [String]) -> (origin: AccessPath?, provenance: TwoComponentProvenance) {
            guard !fields.isEmpty,
                  let inhRoots = splitInheritedRoots,
                  let curRoots = splitCursorRoots else {
                return (nil, original)
            }
            var firstPath: AccessPath? = nil
            func appendFields(_ roots: [ProvenanceRoot]) -> [ProvenanceRoot] {
                roots.map { root in
                    var path = root.path
                    for field in fields {
                        path = path.appending(field)
                    }
                    if firstPath == nil { firstPath = path }
                    return ProvenanceRoot(path: path, mode: root.mode)
                }
            }
            let splitInherited = appendFields(inhRoots)
            let splitCursors = appendFields(curRoots)
            return (
                firstPath,
                TwoComponentProvenance(
                    inherited: mergeProvenanceRoots(splitInherited),
                    cursorLocks: mergeProvenanceRoots(splitCursors)
                )
            )
        }
    }

    static func destructurePatternBindingTypes(
        pattern: LilaPattern,
        sourceType: LilaType,
        env: LilaTypeEnv?,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) throws -> [String: LilaType] {
        var result: [String: LilaType] = [:]
        let mode: DestructureSourceMode
        let tupleType: LilaType
        if case .pointer(let pk, let pointee) = sourceType, pk.isLocal {
            mode = .borrowed(isMutable: pk.isMutable)
            tupleType = pointee
        } else {
            mode = .value
            tupleType = sourceType
        }
        try collectDestructureBindingTypes(
            pattern: pattern,
            tupleType: tupleType,
            mode: mode,
            env: env,
            activeTypeParams: activeTypeParams,
            into: &result
        )
        return result
    }

    private static func collectDestructureBindingTypes(
        pattern: LilaPattern,
        tupleType: LilaType,
        mode: DestructureSourceMode,
        env: LilaTypeEnv?,
        activeTypeParams: [String: LilaTypespecExpr?],
        into result: inout [String: LilaType]
    ) throws {
        guard case .tuple(let elementTypes) = tupleType else {
            throw LilaCompileError.typeMismatch(expected: "tuple", actual: tupleType.descriptionName)
        }
        guard let subpatterns = tuplePatternElements(pattern) else {
            throw LilaCompileError.typeMismatch(expected: "tuple pattern", actual: "non-tuple pattern")
        }
        guard subpatterns.count == elementTypes.count else {
            throw LilaCompileError.typeMismatch(
                expected: "\(elementTypes.count)-tuple pattern",
                actual: "\(subpatterns.count)-element pattern"
            )
        }
        for (index, sub) in subpatterns.enumerated() {
            let elementType = elementTypes[index]
            switch sub {
            case .tuple(let nested):
                _ = nested
                try collectDestructureBindingTypes(
                    pattern: sub,
                    tupleType: elementType,
                    mode: mode,
                    env: env,
                    activeTypeParams: activeTypeParams,
                    into: &result
                )
            case .identifier(let name), .binding(let name), .mutableBinding(let name):
                let bindingType: LilaType
                switch mode {
                case .value:
                    bindingType = elementType
                case .borrowed(let isMutable):
                    if isMutable {
                        bindingType = .pointer(.local(isMutable: true), elementType)
                    } else if destructureTypeIsNonCopyable(elementType, env: env, activeTypeParams: activeTypeParams) {
                        bindingType = .pointer(.local(isMutable: false), elementType)
                    } else {
                        bindingType = elementType
                    }
                }
                result[name] = bindingType
            case .wildcard:
                break
            case .intLiteral, .boolLiteral, .stringLiteral, .variant:
                throw LilaCompileError.typeMismatch(expected: "irrefutable tuple destructuring pattern", actual: "refutable pattern")
            }
        }
    }

    private static func destructureTypeIsNonCopyable(
        _ type: LilaType,
        env: LilaTypeEnv?,
        activeTypeParams: [String: LilaTypespecExpr?]
    ) -> Bool {
        if let env {
            return isNonCopyable(type, env: env, activeTypeParams: activeTypeParams)
        }
        if case .pointer(.single, _) = type { return true }
        return false
    }

    private static func tuplePatternElements(_ pattern: LilaPattern) -> [LilaPattern]? {
        if case .tuple(let subs) = pattern { return subs }
        return nil
    }

    private struct PlannedBinding {
        let name: String
        let type: LilaType
        let isMutable: Bool
        let localOrigin: AccessPath?
        let provenance: TwoComponentProvenance
    }

    private static func planDestructureBindings(
        pattern: LilaPattern,
        tupleType: LilaType,
        mode: DestructureSourceMode,
        split: DestructureProvenanceSplit,
        fieldPath: [String],
        seenNames: inout Set<String>,
        bindings: inout [PlannedBinding],
        ctx: inout CheckContext
    ) throws {
        guard case .tuple(let elementTypes) = tupleType else {
            throw LilaCompileError.typeMismatch(expected: "tuple", actual: tupleType.descriptionName)
        }
        guard let subpatterns = tuplePatternElements(pattern) else {
            throw LilaCompileError.pointerError(
                "destructuring 'let' requires a tuple pattern; use a plain 'let name := ...' binding instead"
            )
        }
        guard subpatterns.count == elementTypes.count else {
            throw LilaCompileError.typeMismatch(
                expected: tupleType.descriptionName,
                actual: "\(subpatterns.count)-element pattern"
            )
        }

        for (index, sub) in subpatterns.enumerated() {
            let elementType = elementTypes[index]
            var childPath = fieldPath
            childPath.append(String(index))
            switch sub {
            case .tuple:
                try planDestructureBindings(
                    pattern: sub,
                    tupleType: elementType,
                    mode: mode,
                    split: split,
                    fieldPath: childPath,
                    seenNames: &seenNames,
                    bindings: &bindings,
                    ctx: &ctx
                )
            case .wildcard:
                continue
            case .identifier(let name), .binding(let name), .mutableBinding(let name):
                let isMutableBinding: Bool
                if case .mutableBinding = sub { isMutableBinding = true } else { isMutableBinding = false }
                if !seenNames.insert(name).inserted {
                    throw LilaCompileError.duplicateVariable(name)
                }
                let bindingType: LilaType
                switch mode {
                case .value:
                    bindingType = elementType
                    if isMutableBinding, let pk = elementType.pointerKind, pk.isLocal {
                        throw LilaCompileError.pointerError(
                            "local '\(pk.isMutable ? "mut" : "view")' borrow alias '\(name)' must be bound with 'let', not 'var'"
                        )
                    }
                case .borrowed(let isMutable):
                    if isMutableBinding {
                        throw LilaCompileError.pointerError(
                            "'var' pattern binding is not allowed when destructuring a borrowed tuple"
                        )
                    }
                    if isMutable {
                        bindingType = .pointer(.local(isMutable: true), elementType)
                    } else if isNonCopyable(elementType, ctx: ctx) {
                        bindingType = .pointer(.local(isMutable: false), elementType)
                    } else {
                        bindingType = elementType
                    }
                }
                var origin: AccessPath?
                var provenance: TwoComponentProvenance
                switch mode {
                case .value:
                    let splitResult = split.forFields(childPath)
                    origin = splitResult.origin
                    provenance = splitResult.provenance
                case .borrowed(let isMutable):
                    let splitResult = split.forFields(childPath)
                    if !isMutable, !isNonCopyable(elementType, ctx: ctx) {
                        // Copyable element values are copied out as plain read-only values.
                        origin = nil
                        provenance = .empty
                    } else {
                        // Loop element bindings alias the current element slot; do not
                        // propagate the backing collection path as a source path (the
                        // iterated path itself stays protected via the lock roots).
                        origin = nil
                        provenance = splitResult.provenance
                    }
                }
                if let pk = bindingType.pointerKind, pk.isLocal, isMutableBinding {
                    throw LilaCompileError.pointerError(
                        "local '\(pk.isMutable ? "mut" : "view")' borrow alias '\(name)' must be bound with 'let', not 'var'"
                    )
                }
                bindings.append(PlannedBinding(
                    name: name,
                    type: bindingType,
                    isMutable: isMutableBinding,
                    localOrigin: origin,
                    provenance: provenance
                ))
            case .intLiteral, .boolLiteral, .stringLiteral, .variant:
                throw LilaCompileError.pointerError(
                    "destructuring 'let' pattern must be irrefutable; use 'match' for refutable patterns"
                )
            }
        }
    }

    private static func registerDestructureBinding(
        _ binding: PlannedBinding,
        visibility: LilaVisibility,
        scopeIdx: Int,
        derivedThroughLink: Bool,
        ctx: inout CheckContext
    ) throws {
        let name = binding.name
        let type = binding.type
        if LilaType.builtInTypeNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInType(name)
        }
        if LilaType.builtInTypespecNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInTypespec(name)
        }
        if name != "_", ctx.program.env.scopes[scopeIdx].variables[name] != nil
            || ctx.program.env.scopes[scopeIdx].hasDeclarationNamed(name) {
            throw LilaCompileError.duplicateVariable(name)
        }
        if type == .void || ctx.program.env.eraseToRuntimeType(type) == .void {
            throw LilaCompileError.voidVariable(name)
        }
        try forbidComptimeOnlyTypeAtRuntime(
            type,
            contextDesc: "variable '\(name)'",
            allowComptimeOnly: ctx.callable.isInComptimeContext
        )
        try validatePointerType(type, position: .variable(name: name), isTake: false, ctx: ctx)
        try ensureTypeReady(type, ctx: &ctx)
        if scopeIdx == 0 && containsLocalType(type, ctx: ctx) {
            throw LilaCompileError.pointerError(
                "local type '\(type.descriptionName)' cannot be stored in global variable '\(name)'"
            )
        }
        if scopeIdx > 0 {
            ctx.program.pendingLocalDeinitChecks.append((
                key: VarKey(scopeDepth: scopeIdx, name: name),
                type: type,
                context: "local variable '\(name)'"
            ))
        }
        if visibility == .public && binding.isMutable {
            throw LilaCompileError.pointerError(
                "file-scope public destructuring binding '\(name)' cannot be mutable"
            )
        }
        if visibility == .public && !isFrozenType(type, ctx: ctx) {
            throw LilaCompileError.pointerError(
                "file-scope public binding '\(name)' of type '\(type.descriptionName)' must satisfy 'Frozen'"
            )
        }
        ctx.program.env.scopes[scopeIdx].variables[name] = CheckedVarBinding(
            type: type,
            isMutable: binding.isMutable,
            localOrigin: binding.localOrigin,
            localProvenance: binding.provenance,
            derivedThroughLink: derivedThroughLink || containsLinkPtr(type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil
        )
        BorrowLockValidator.recordLock(
            ownerScopeDepth: scopeIdx,
            ownerVarName: name,
            provenance: binding.provenance,
            ctx: &ctx
        )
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
                isMutable: binding.isMutable,
                isEntryGlobal: scopeIdx == 0,
                type: type,
                level: ctx.callable.strictness,
                trackUnexaminedResult: scopeIdx > 0,
                allowedWarnings: ctx.callable.allowedWarnings
            )
        }
    }

    // MARK: - Destructuring `let` Statement

    static func checkLetDestructureStatement(
        visibility: LilaVisibility,
        pattern: LilaPattern,
        rawType: LilaType?,
        valueExpr: LilaExpr,
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        let scopeIdx = ctx.program.env.scopes.count - 1
        let resolvedAnnotation: LilaType? = try rawType.map { rawT in
            let r = try resolveLocalAnnotationType(rawT, ctx: ctx)
            let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
            let assocResolved = try resolveAssociatedType(selfResolved, ctx: ctx)
            return try substituteType(assocResolved, map: [:], selfType: ctx.callable.selfType, ctx: ctx)
        }
        if let annotation = resolvedAnnotation, case .tuple = annotation {
            try forbidComptimeOnlyTypeAtRuntime(
                annotation,
                contextDesc: "destructuring binding",
                allowComptimeOnly: ctx.callable.isInComptimeContext
            )
            try validatePointerType(annotation, position: .variable(name: "tuple"), isTake: false, ctx: ctx)
            try ensureTypeReady(annotation, ctx: &ctx)
        } else if let annotation = resolvedAnnotation {
            throw LilaCompileError.typeMismatch(expected: "tuple type", actual: annotation.descriptionName)
        }

        ctx.lastExprProvenance = .empty
        ctx.lastExprDerivedThroughLink = false
        let (checkedVal, inferredType, checkedIso) = try checkExprFull(
            valueExpr,
            expectedType: resolvedAnnotation,
            ctx: &ctx
        )
        let rawProvenance = ctx.lastExprProvenance
        let rhsDerivedThroughLink = ctx.lastExprDerivedThroughLink
        if case .selfRef = valueExpr,
           (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
            throw DiagnosticBuilder.selfCannotEscape(selfMode: ctx.callable.selfMode)
        }
        if let origin = checkedIso {
            throw DiagnosticBuilder.isolatedEscape(origin: origin, action: "cannot be destructured")
        }

        let finalValue: LilaExpr
        let finalSourceType: LilaType
        if case .pointer(let pk, let pointee) = inferredType,
           pk.isLocal,
           case .tuple = pointee {
            finalValue = checkedVal
            finalSourceType = inferredType
        } else {
            if let expected = resolvedAnnotation {
                guard case .tuple = expected else {
                    throw LilaCompileError.typeMismatch(expected: "tuple type", actual: expected.descriptionName)
                }
            }
            let (transferred, transferredType, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: valueExpr,
                loweredValue: checkedVal,
                inferredType: inferredType,
                targetType: resolvedAnnotation,
                isMutableBinding: true,
                contextDesc: "destructuring 'let'",
                ctx: &ctx
            )
            guard case .tuple = transferredType else {
                throw LilaCompileError.typeMismatch(expected: "tuple", actual: transferredType.descriptionName)
            }
            finalValue = transferred
            finalSourceType = transferredType
        }

        let tupleType: LilaType
        let mode: DestructureSourceMode
        if case .pointer(let pk, let pointee) = finalSourceType, pk.isLocal {
            tupleType = pointee
            mode = .borrowed(isMutable: pk.isMutable)
        } else {
            tupleType = finalSourceType
            mode = .value
        }
        guard case .tuple(let tupleElements) = tupleType else {
            throw LilaCompileError.typeMismatch(expected: "tuple", actual: tupleType.descriptionName)
        }
        if scopeIdx > 0, case .value = mode {
            try checkLocalValuePureDeinit(tupleType, context: "destructuring 'let'", ctx: &ctx)
        }
        guard let topPatternElements = tuplePatternElements(pattern) else {
            throw LilaCompileError.pointerError(
                "destructuring 'let' requires a tuple pattern; use a plain 'let name := ...' binding instead"
            )
        }
        guard topPatternElements.count == tupleElements.count else {
            throw LilaCompileError.typeMismatch(
                expected: tupleType.descriptionName,
                actual: "\(topPatternElements.count)-element pattern"
            )
        }

        var seenNames = Set<String>()
        var planned: [PlannedBinding] = []
        let rawRoots = rawProvenance.allRoots.filter { $0.path.rootScopeDepth != tempRootDepth }
        let hasDerivedChainRoot: Bool = {
            guard rawRoots.count > 1 else { return false }
            let pathSet = Set(rawRoots.map(\.path))
            for root in rawRoots {
                guard let binding = ctx.program.env.lookupVariable(root.path.rootName),
                      !binding.localProvenance.isEmpty else { continue }
                if binding.localProvenance.allRoots.contains(where: { pathSet.contains($0.path) }) {
                    return true
                }
                if let origin = binding.localOrigin, pathSet.contains(origin) {
                    return true
                }
            }
            return false
        }()
        let split = DestructureProvenanceSplit(
            provenance: rawProvenance,
            splitMultipleRoots: hasDerivedChainRoot
        )
        try planDestructureBindings(
            pattern: pattern,
            tupleType: tupleType,
            mode: mode,
            split: split,
            fieldPath: [],
            seenNames: &seenNames,
            bindings: &planned,
            ctx: &ctx
        )

        // Register all bindings only after the pattern validated completely.
        for plannedBinding in planned {
            try registerDestructureBinding(
                plannedBinding,
                visibility: visibility,
                scopeIdx: scopeIdx,
                derivedThroughLink: rhsDerivedThroughLink,
                ctx: &ctx
            )
        }
        let erasedSourceType = ctx.program.env.eraseToRuntimeType(finalSourceType)
        return .letDestructure(
            visibility: scopeIdx == 0 ? visibility : .private,
            pattern: pattern,
            type: erasedSourceType,
            value: finalValue
        )
    }

    // MARK: - Tuple `for` Destructuring

    static func checkForEachPatternLoop(
        pattern: LilaPattern,
        mode: LilaForEachMode,
        collection: LilaExpr,
        body: [LilaStmt],
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        let tempName = ctx.freshSyntheticName(for: "$__tuple_item")
        let destructureStmt = LilaStmt.letDestructure(
            visibility: .private,
            pattern: pattern,
            type: nil,
            value: .variable(tempName)
        )
        let desugaredBody: [LilaStmt] = [destructureStmt] + body
        return try RangeAndLoopDesugarer.desugarForEachLoop(
            varName: tempName,
            mode: mode,
            collectionExpr: collection,
            body: desugaredBody,
            ctx: &ctx
        )
    }
}
