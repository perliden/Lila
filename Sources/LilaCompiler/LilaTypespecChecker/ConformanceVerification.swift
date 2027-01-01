// ConformanceVerification.swift
//
// Explicit and external typespec conformance validation, requirement flattening,
// and duplicate conformance detection (`LilaTypeChecker` extension).

import Foundation

extension LilaTypeChecker {
    // MARK: - Conformance Validation & Verification

    static func verifyAllConformances(
        newtypeNames: [String],
        structNames: [String],
        unionNames: [String],
        objectNames: [String],
        scopeIdx: Int,
        ctx: inout CheckContext
    ) throws {
        // 1. Validate & verify inline conformances on newtypes, structs, unions, and objects.
        for ntName in newtypeNames {
            guard let nt = ctx.program.env.scopes[scopeIdx].newtypes[ntName] else { continue }
            try validateAndVerifyTypeConformances(
                type: .custom(ntName),
                conformances: nt.conformances,
                ctx: ctx
            )
        }
        for stName in structNames {
            guard let st = ctx.program.env.scopes[scopeIdx].structs[stName] else { continue }
            let targetType = declarationTargetType(stName, typeParams: st.typeParams)
            let innerCtx = conformanceContext(
                base: ctx,
                targetType: targetType,
                typeParams: st.typeParams
            )
            try validateAndVerifyTypeConformances(
                type: targetType,
                conformances: st.conformances,
                ctx: innerCtx
            )
        }
        for uName in unionNames {
            guard let u = ctx.program.env.scopes[scopeIdx].unions[uName] else { continue }
            let targetType = declarationTargetType(uName, typeParams: u.typeParams)
            let innerCtx = conformanceContext(
                base: ctx,
                targetType: targetType,
                typeParams: u.typeParams
            )
            try validateAndVerifyTypeConformances(
                type: targetType,
                conformances: u.conformances,
                ctx: innerCtx
            )
        }
        for objName in objectNames {
            guard let obj = ctx.program.env.scopes[scopeIdx].objects[objName] else { continue }
            let targetType = declarationTargetType(objName, typeParams: obj.typeParams)
            let innerCtx = conformanceContext(
                base: ctx,
                targetType: targetType,
                typeParams: obj.typeParams,
                associatedTypes: obj.associatedTypes
            )
            try validateAndVerifyTypeConformances(
                type: targetType,
                conformances: obj.conformances,
                ctx: innerCtx
            )
        }

        // 2. Check duplicate & transitive-duplicate conformances within each declaration's `implements` list.
        try checkDuplicateConformances(
            newtypeNames: newtypeNames,
            structNames: structNames,
            unionNames: unionNames,
            objectNames: objectNames,
            scopeIdx: scopeIdx,
            ctx: ctx
        )
    }

    static func materializeSynchronizedDefaultMethods(
        into obj: inout CheckedObjectDef,
        targetType: LilaType,
        ctx: inout CheckContext
    ) throws {
        let defaults = try inheritedInstanceMethodDefaultsForSynchronization(on: targetType, ctx: ctx)
        for def in defaults where obj.methods[def.memberName] == nil {
            guard let helperSig = ctx.program.env.lookupFunctionByCanonical(def.helperName),
                  let rawBody = helperSig.rawBody else {
                throw LilaCompileError.undefinedFunction(def.helperName)
            }
            let substituted = try rawBody.map {
                try substituteStmt(
                    $0,
                    map: ["__LilaDefaultSelf": targetType],
                    selfType: targetType,
                    ctx: ctx
                )
            }
            var bodyRewriter = SynchronizedDefaultBodyRewriter()
            let body = try bodyRewriter.rewriteStmts(substituted)
            let method = LilaObjectMethod(
                annotations: def.annotations,
                visibility: .public,
                isMutating: def.isMutating,
                isConsuming: false,
                name: def.memberName,
                params: def.params,
                returnType: def.returnType,
                body: body,
                isStatic: false,
                typeParams: def.methodTypeParams
            )
            obj.methods[def.memberName] = method
            obj.rawMethods.append(method)

            // Wrapper bodies must be checked like ordinary synchronized methods
            // so the helper call is specialized and lowered before codegen.
            var usedEffects: LilaEffectSet = .pure
            var violatesPurity = false
            var invokedEffectAgnostic = false
            let objDefault = obj.annotations.effectiveEffects(default: .contained)
            if let checked = try checkObjectMethod(
                method,
                def: obj,
                name: obj.name,
                selfType: targetType,
                defaultEffects: objDefault,
                typeIsPure: obj.annotations.isPure,
                combinedUsedEffects: &usedEffects,
                combinedViolatesPurity: &violatesPurity,
                combinedInvokedEffectAgnosticRequirement: &invokedEffectAgnostic,
                ctx: &ctx
            ) {
                obj.methods[def.memberName] = checked
                if let idx = obj.rawMethods.firstIndex(where: { $0.name == def.memberName && !$0.isStatic }) {
                    obj.rawMethods[idx] = checked
                }
            }
        }
    }

    private static func declarationTargetType(_ name: String, typeParams: [LilaTypeParam]) -> LilaType {
        typeParams.isEmpty
            ? .custom(name)
            : .generic(name: name, args: typeParams.map { .custom($0.name) })
    }

    private static func conformanceContext(
        base ctx: CheckContext,
        targetType: LilaType,
        typeParams: [LilaTypeParam],
        associatedTypes: [String: LilaType]? = nil
    ) -> CheckContext {
        var innerCtx = ctx
        for tp in typeParams { innerCtx.callable.activeTypeParams[tp.name] = tp.activeEntry }
        innerCtx.callable.selfType = targetType
        if let associatedTypes {
            innerCtx.callable.associatedTypes = associatedTypes
        }
        return innerCtx
    }

    private static func validateAndVerifyTypeConformances(
        type: LilaType,
        conformances: [LilaTypespecRef],
        ctx: CheckContext
    ) throws {
        let typeDisplay = type.descriptionName
        let baseName = baseTypeName(of: type) ?? typeDisplay
        try validateAllInheritedDefaults(for: type, ctx: ctx)

        for ref in conformances {
            if (ref.name == "Contiguous" || ref.name == "MutContiguous"
                || ref.name == LilaStdlibNames.contiguous || ref.name == LilaStdlibNames.mutContiguous),
               let syncHit = containsSyncPtr(type, ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "type '\(typeDisplay)' cannot implement '\(ref.name)' because it contains '\(syncHit)'; sync-bearing values are unborrowable and cannot provide contiguous element views"
                )
            }
            if ref.name == "Callable" {
                throw LilaCompileError.cannotImplementSealedTypespec(typespec: "Callable", type: typeDisplay)
            }
            if (ref.name == LilaStdlibNames.formattable || ref.name == "Formattable"),
               containsSyncPtr(type, ctx: ctx) != nil,
               isNonCopyable(type, ctx: ctx) {
                throw conformanceError(
                    type: type,
                    typespec: "Formattable",
                    reason: "non-consuming 'format' method cannot be implemented by non-copyable sync-bearing type '\(typeDisplay)'"
                )
            }
            guard let specDef = ctx.program.env.lookupTypespec(ref.name) else {
                if ctx.program.env.lookupStruct(ref.name) != nil ||
                   ctx.program.env.lookupUnion(ref.name) != nil ||
                   ctx.program.env.lookupObject(ref.name) != nil ||
                   ctx.program.env.lookupNewtype(ref.name) != nil ||
                   LilaType.builtInTypeNames.contains(ref.name) {
                    throw LilaCompileError.expectedTypespec(ref.name)
                }
                throw LilaCompileError.undefinedTypespec(ref.name)
            }

            // Sealed typespec enforcement
            if specDef.isSealed && (specDef.isBuiltIn || specDef.permittedTypes?.contains(baseName) != true) {
                throw LilaCompileError.cannotImplementSealedTypespec(typespec: ref.name, type: typeDisplay)
            }

            // Callable typespecs (and aliases containing them) are sealed
            if let body = specDef.body, typespecContainsCallable(body, env: ctx.program.env) {
                throw LilaCompileError.cannotImplementSealedTypespec(typespec: ref.name, type: typeDisplay)
            }

            // Union typespecs cannot be directly implemented
            if let body = specDef.body, case .union = body {
                throw LilaCompileError.cannotImplementUnionTypespec(typespec: ref.name)
            }

            // Generic argument arity & constraint checks on the typespec ref
            guard ref.typeArgs.count == specDef.typeParams.count else {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: ref.name,
                    expected: specDef.typeParams.count,
                    actual: ref.typeArgs.count
                )
            }
            let specMap = typeParamSubstitutionMap(specDef.typeParams, args: ref.typeArgs)
            for (i, tp) in specDef.typeParams.enumerated() {
                let arg = ref.typeArgs[i]
                if arg == .void || ctx.program.env.eraseToRuntimeType(arg) == .void {
                    throw LilaCompileError.typeMismatch(expected: "non-Void type", actual: "Void")
                }
                if !tp.allowsLocal && containsLocalType(arg, ctx: ctx) {
                    throw LilaCompileError.pointerError(
                        "local type '\(arg.descriptionName)' cannot be passed to escapable-only type parameter '\(tp.name)' of '\(ref.name)'"
                    )
                }
                if let constraint = tp.constraint {
                    let subConstraint = substituteTypespecExprRaw(constraint, map: specMap, selfType: type)
                    if !typeSatisfies(arg, subConstraint, ctx: ctx) {
                        throw LilaCompileError.constraintNotSatisfied(
                            type: arg.descriptionName,
                            constraint: subConstraint.descriptionName,
                            param: tp.name
                        )
                    }
                }
            }

            // Verify all behavioral, associated-type, and operator requirements
            try verifySingleConformance(
                type: type,
                specDef: specDef,
                specArgs: ref.typeArgs,
                typespecDisplay: ref.descriptionName,
                ctx: ctx
            )
        }
    }

    private static func conformanceError(
        type: LilaType,
        typespec: String,
        reason: String
    ) -> LilaCompileError {
        .conformanceViolation(type: type.descriptionName, typespec: typespec, reason: reason)
    }

    /// A requirement's generic `take T` parameter normalizes to by-value when
    /// `T` is substituted with a concrete `Copyable` type, matching generic
    /// `take` call-site rules.
    private static func genericTakeRequirementNormalizesToCopyable(
        _ reqParam: LilaParam,
        requirementTypeParams: [LilaTypeParam],
        ctx: CheckContext
    ) -> Bool {
        guard reqParam.isTake, reqParam.isGenericTake else { return false }
        let methodTypeParamNames = Set(requirementTypeParams.map(\.name))
        guard !LilaTypeChecker.containsAnyTypeParam(reqParam.type, methodTypeParamNames) else {
            return false
        }
        return LilaTypeChecker.satisfiesCopyable(
            reqParam.type,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        )
    }

    private static func verifySingleConformance(
        type: LilaType,
        specDef: CheckedTypespecDef,
        specArgs: [LilaType],
        typespecDisplay: String,
        ctx: CheckContext
    ) throws {
        guard let body = specDef.body else { return }
        let specMap = typeParamSubstitutionMap(specDef.typeParams, args: specArgs)

        // Gather associated types declared directly on `type` (object or union), with generic arguments substituted.
        let assocMap = allAssociatedTypes(for: type, ctx: ctx)

        var reqs = FlattenedRequirements()
        flattenRequirements(
            expr: body,
            map: specMap,
            selfType: type,
            assocMap: assocMap,
            ctx: ctx,
            visited: [specDef.name],
            into: &reqs
        )

        // Verify any union clauses that appeared inside intersections
        for uExpr in reqs.unions {
            if !typeSatisfies(type, uExpr, ctx: ctx) {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "does not belong to '\(uExpr.descriptionName)'"
                )
            }
        }

        // 1. Verify associated types first
        try verifyAssociatedTypeRequirements(
            reqs.associatedTypes,
            assocMap: assocMap,
            type: type,
            typespecDisplay: typespecDisplay,
            ctx: ctx
        )

        // 2. Verify fields
        try verifyFieldRequirements(
            reqs.fields,
            on: type,
            typespecDisplay: typespecDisplay,
            ctx: ctx
        )

        // 3. Verify methods
        try verifyMethodRequirements(
            reqs.methods,
            assocMap: assocMap,
            on: type,
            typespecDisplay: typespecDisplay,
            ctx: ctx
        )

        // 4. Verify operators
        try verifyOperatorRequirements(
            reqs.operators,
            on: type,
            typespecDisplay: typespecDisplay,
            allowBuiltInEquatableNotEqual: specDef.isBuiltIn && specDef.name == "Equatable",
            ctx: ctx
        )

        // 5. Verify layout static constants and static functions
        try verifyStaticConstantRequirements(
            reqs.staticConstants,
            on: type,
            typespecDisplay: typespecDisplay,
            ctx: ctx
        )
        try verifyStaticMethodRequirements(
            reqs.staticMethods,
            assocMap: assocMap,
            on: type,
            typespecDisplay: typespecDisplay,
            ctx: ctx
        )
    }

    private static func lookupStaticMemberForConformance(
        name: String,
        on type: LilaType,
        ctx: CheckContext
    ) -> LilaObjectMethod? {
        guard let baseName = baseTypeName(of: type) else { return nil }
        if let object = ctx.program.env.lookupObject(baseName) {
            return object.staticMethods[name]
        }
        if let union = ctx.program.env.lookupUnion(baseName) {
            return union.staticMethods[name]
        }
        return nil
    }

    private static func verifyStaticConstantRequirements(
        _ requirements: [(name: String, type: LilaType)],
        on type: LilaType,
        typespecDisplay: String,
        ctx: CheckContext
    ) throws {
        for req in requirements {
            guard let impl = lookupStaticMemberForConformance(name: req.name, on: type, ctx: ctx),
                  impl.isStaticConstant else {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "missing static constant '\(req.name)'"
                )
            }
            if impl.visibility != .public {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "static constant '\(req.name)' must be 'public'"
                )
            }
            if impl.returnType != req.type {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "static constant '\(req.name)' has type '\(impl.returnType.descriptionName)', expected '\(req.type.descriptionName)'"
                )
            }
        }
    }

    private static func verifyStaticMethodRequirements(
        _ requirements: [(annotations: LilaAnnotations, name: String, typeParams: [LilaTypeParam], params: [LilaParam], returnType: LilaType)],
        assocMap: [String: LilaType],
        on type: LilaType,
        typespecDisplay: String,
        ctx: CheckContext
    ) throws {
        for req in requirements {
            guard let lookupImpl = lookupStaticMemberForConformance(name: req.name, on: type, ctx: ctx),
                  !lookupImpl.isStaticConstant else {
                if try inheritedDefaultStaticMethod(named: req.name, on: type, ctx: ctx) != nil {
                    continue
                }
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "missing static function '\(req.name)'"
                )
            }
            let impl = lookupImpl
            if !impl.isStatic {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "static function '\(req.name)' must be declared 'static'"
                )
            }
            if impl.visibility != .public {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "static function '\(req.name)' must be 'public'"
                )
            }
            let normalizedImpl = try normalizeImplementationMethodForGenericRequirement(
                requirementKind: "static function",
                requirementName: req.name,
                requirementTypeParams: req.typeParams,
                implementation: impl,
                on: type,
                assocMap: assocMap,
                typespecDisplay: typespecDisplay,
                ctx: ctx
            )
            if normalizedImpl.params.count != req.params.count {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "static function '\(req.name)' expects \(req.params.count) parameter(s), found \(normalizedImpl.params.count)"
                )
            }
            for (i, reqParam) in req.params.enumerated() {
                let implParam = normalizedImpl.params[i]
                if implParam.isTake != reqParam.isTake && !genericTakeRequirementNormalizesToCopyable(reqParam, requirementTypeParams: req.typeParams, ctx: ctx) {
                    throw conformanceError(
                        type: type,
                        typespec: typespecDisplay,
                        reason: "parameter \(i + 1) of static function '\(req.name)' 'take' modifier does not match requirement"
                    )
                }
                if implParam.isMutable != reqParam.isMutable {
                    throw conformanceError(
                        type: type,
                        typespec: typespecDisplay,
                        reason: "parameter \(i + 1) of static function '\(req.name)' 'var' modifier does not match requirement"
                    )
                }
                if implParam.isComptime != reqParam.isComptime {
                    throw conformanceError(
                        type: type,
                        typespec: typespecDisplay,
                        reason: "parameter \(i + 1) of static function '\(req.name)' 'comptime' modifier does not match requirement"
                    )
                }
                if !LilaTypeChecker.isTypeAssignable(reqParam.type, to: implParam.type) && implParam.type != reqParam.type {
                    throw conformanceError(
                        type: type,
                        typespec: typespecDisplay,
                        reason: "parameter \(i + 1) of static function '\(req.name)' has type '\(implParam.type.descriptionName)', expected '\(reqParam.type.descriptionName)'"
                    )
                }
            }
            if !LilaTypeChecker.isTypeAssignable(normalizedImpl.returnType, to: req.returnType) {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "static function '\(req.name)' returns '\(normalizedImpl.returnType.descriptionName)', expected '\(req.returnType.descriptionName)'"
                )
            }
            try verifyCallableLifetime(
                requirementAnnotations: req.annotations,
                requirementIsMutating: false,
                requirementParams: req.params,
                requirementReturnType: req.returnType,
                requirementName: req.name,
                requirementKind: "static function",
                implementationAnnotations: normalizedImpl.annotations,
                implementationIsMutating: false,
                implementationParams: normalizedImpl.params,
                implementationReturnType: normalizedImpl.returnType,
                implementationIsMethod: false,
                on: type,
                typespecDisplay: typespecDisplay,
                ctx: ctx
            )
            if let reqConstraint = req.annotations.typespecEffectConstraint {
                let implEffects = normalizedImpl.annotations.effectiveEffects(default: .unannotatedDefault)
                if reqConstraint.isPure && !implEffects.isPure {
                    throw conformanceError(
                        type: type,
                        typespec: typespecDisplay,
                        reason: "static function '\(req.name)' must be '@effects(Pure)'"
                    )
                }
                if !implEffects.isSubset(of: reqConstraint.effects) {
                    throw conformanceError(
                        type: type,
                        typespec: typespecDisplay,
                        reason: "static function '\(req.name)' permits side effects '\(implEffects.description)', exceeding requirement '\(reqConstraint.effects.description)'"
                    )
                }
            }
        }
    }

    private static func verifyAssociatedTypeRequirements(
        _ requirements: [(name: String, constraint: LilaTypespecExpr?)],
        assocMap: [String: LilaType],
        type: LilaType,
        typespecDisplay: String,
        ctx: CheckContext
    ) throws {
        for assocReq in requirements {
            guard let boundType = assocMap[assocReq.name] else {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "missing associated type '\(assocReq.name)'"
                )
            }
            if let constraint = assocReq.constraint,
               !typeSatisfies(boundType, constraint, ctx: ctx) {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "associated type '\(assocReq.name)' ('\(boundType.descriptionName)') does not satisfy '\(constraint.descriptionName)'"
                )
            }
        }
    }

    private static func verifyFieldRequirements(
        _ requirements: [(isMutable: Bool, name: String, type: LilaType)],
        on type: LilaType,
        typespecDisplay: String,
        ctx: CheckContext
    ) throws {
        for fieldReq in requirements {
            guard let actualField = lookupFieldRequirement(name: fieldReq.name, on: type, ctx: ctx) else {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "missing public field '\(fieldReq.name)'"
                )
            }
            if actualField.visibility != .public {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "field '\(fieldReq.name)' must be 'public'"
                )
            }
            if fieldReq.isMutable && !actualField.isMutable {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "field '\(fieldReq.name)' must be mutable ('var')"
                )
            }
            if actualField.type != fieldReq.type {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "field '\(fieldReq.name)' has type '\(actualField.type.descriptionName)', expected '\(fieldReq.type.descriptionName)'"
                )
            }
        }
    }

    private static func verifyMethodRequirements(
        _ requirements: [(annotations: LilaAnnotations, isMutating: Bool, isConsuming: Bool, name: String, typeParams: [LilaTypeParam], params: [LilaParam], returnType: LilaType)],
        assocMap: [String: LilaType],
        on type: LilaType,
        typespecDisplay: String,
        ctx: CheckContext
    ) throws {
        for methodReq in requirements {
            guard let (lookupImpl, implEffects) = lookupMethodForConformance(name: methodReq.name, on: type, ctx: ctx) else {
                if try inheritedDefaultInstanceMethod(named: methodReq.name, on: type, ctx: ctx) != nil {
                    continue
                }
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "missing method '\(methodReq.name)'"
                )
            }
            let impl = lookupImpl
            if impl.visibility != .public {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "method '\(methodReq.name)' must be 'public'"
                )
            }
            if methodReq.isConsuming != impl.isConsuming {
                let reason = methodReq.isConsuming
                    ? "method '\(methodReq.name)' must be marked 'take fn'"
                    : "method '\(methodReq.name)' cannot be marked 'take fn'"
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: reason
                )
            }
            if !methodReq.isMutating && impl.isMutating {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "method '\(methodReq.name)' cannot be 'mutating'"
                )
            }
            let normalizedImpl = try normalizeImplementationMethodForGenericRequirement(
                requirementKind: "method",
                requirementName: methodReq.name,
                requirementTypeParams: methodReq.typeParams,
                implementation: impl,
                on: type,
                assocMap: assocMap,
                typespecDisplay: typespecDisplay,
                ctx: ctx
            )
            if normalizedImpl.params.count != methodReq.params.count {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "method '\(methodReq.name)' expects \(methodReq.params.count) parameter(s), found \(normalizedImpl.params.count)"
                )
            }
            for (i, reqP) in methodReq.params.enumerated() {
                if normalizedImpl.params[i].isTake != reqP.isTake && !genericTakeRequirementNormalizesToCopyable(reqP, requirementTypeParams: methodReq.typeParams, ctx: ctx) {
                    throw conformanceError(
                        type: type,
                        typespec: typespecDisplay,
                        reason: "parameter \(i + 1) of method '\(methodReq.name)' 'take' modifier does not match requirement"
                    )
                }
                if normalizedImpl.params[i].isMutable != reqP.isMutable {
                    throw conformanceError(
                        type: type,
                        typespec: typespecDisplay,
                        reason: "parameter \(i + 1) of method '\(methodReq.name)' 'var' modifier does not match requirement"
                    )
                }
                if !LilaTypeChecker.isTypeAssignable(reqP.type, to: normalizedImpl.params[i].type) && normalizedImpl.params[i].type != reqP.type {
                    throw conformanceError(
                        type: type,
                        typespec: typespecDisplay,
                        reason: "parameter \(i + 1) of method '\(methodReq.name)' has type '\(normalizedImpl.params[i].type.descriptionName)', expected '\(reqP.type.descriptionName)'"
                    )
                }
            }
            if !LilaTypeChecker.isTypeAssignable(normalizedImpl.returnType, to: methodReq.returnType) {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "method '\(methodReq.name)' returns '\(normalizedImpl.returnType.descriptionName)', expected '\(methodReq.returnType.descriptionName)'"
                )
            }
            try verifyMethodLifetime(
                requirement: methodReq,
                implementation: normalizedImpl,
                on: type,
                typespecDisplay: typespecDisplay,
                ctx: ctx
            )
            if let reqConstraint = methodReq.annotations.typespecEffectConstraint {
                if reqConstraint.isPure && !implEffects.isPure {
                    throw conformanceError(
                        type: type,
                        typespec: typespecDisplay,
                        reason: "method '\(methodReq.name)' must be '@effects(Pure)'"
                    )
                }
                if !implEffects.isSubset(of: reqConstraint.effects) {
                    throw conformanceError(
                        type: type,
                        typespec: typespecDisplay,
                        reason: "method '\(methodReq.name)' permits side effects '\(implEffects.description)', exceeding requirement '\(reqConstraint.effects.description)'"
                    )
                }
            }
        }
    }

    private static func verifyMethodLifetime(
        requirement methodReq: (annotations: LilaAnnotations, isMutating: Bool, isConsuming: Bool, name: String, typeParams: [LilaTypeParam], params: [LilaParam], returnType: LilaType),
        implementation impl: LilaObjectMethod,
        on type: LilaType,
        typespecDisplay: String,
        ctx: CheckContext
    ) throws {
        try verifyCallableLifetime(
            requirementAnnotations: methodReq.annotations,
            requirementIsMutating: methodReq.isMutating,
            requirementParams: methodReq.params,
            requirementReturnType: methodReq.returnType,
            requirementName: methodReq.name,
            requirementKind: "method",
            implementationAnnotations: impl.annotations,
            implementationIsMutating: impl.isMutating,
            implementationParams: impl.params,
            implementationReturnType: impl.returnType,
            implementationIsMethod: true,
            on: type,
            typespecDisplay: typespecDisplay,
            ctx: ctx
        )
    }

    private static func verifyCallableLifetime(
        requirementAnnotations: LilaAnnotations,
        requirementIsMutating: Bool,
        requirementParams: [LilaParam],
        requirementReturnType: LilaType,
        requirementName: String,
        requirementKind: String,
        implementationAnnotations: LilaAnnotations,
        implementationIsMutating: Bool,
        implementationParams: [LilaParam],
        implementationReturnType: LilaType,
        implementationIsMethod: Bool,
        on type: LilaType,
        typespecDisplay: String,
        ctx: CheckContext
    ) throws {
        let reqLifetime = effectiveLifetimeSources(
            explicit: requirementAnnotations.lifetime,
            isMethod: implementationIsMethod,
            isMutatingMethod: requirementIsMutating,
            returnType: requirementReturnType,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        )
        let implLifetime = effectiveLifetimeSources(
            explicit: implementationAnnotations.lifetime,
            isMethod: implementationIsMethod,
            isMutatingMethod: implementationIsMutating,
            returnType: implementationReturnType,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        )
        guard let implSources = implLifetime else { return }
        let display = "\(requirementKind) '\(requirementName)'"
        guard let reqSources = reqLifetime else {
            throw conformanceError(
                type: type,
                typespec: typespecDisplay,
                reason: "\(display) returns a local view whose '@lifetime' must match the typespec requirement"
            )
        }
        let implIsImmortal = implSources.contains(where: { $0.isImmortal })
        let reqIsImmortal = reqSources.contains(where: { $0.isImmortal })
        if reqIsImmortal && !implIsImmortal {
            throw conformanceError(
                type: type,
                typespec: typespecDisplay,
                reason: "\(display) must declare '@lifetime(immortal)' to satisfy the typespec"
            )
        }
        guard !implIsImmortal else { return }
        for implSrc in implSources {
            let matchedReq: LilaLifetimeSource?
            if implSrc.paramName == "self" {
                matchedReq = reqSources.first(where: { $0.paramName == "self" })
            } else if let implIdx = implementationParams.firstIndex(where: { $0.name == implSrc.paramName }),
                      implIdx < requirementParams.count {
                let reqParamName = requirementParams[implIdx].name
                matchedReq = reqSources.first(where: { $0.paramName == reqParamName })
            } else {
                matchedReq = nil
            }
            guard let reqSrc = matchedReq else {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "\(display) '@lifetime' depends on '\(implSrc.paramName)', which is not allowed by the typespec"
                )
            }
            if implSrc.isMutable && !reqSrc.isMutable && !reqSrc.isCopy {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "\(display) '@lifetime(mut \(implSrc.paramName))' exceeds non-mutable '@lifetime(\(reqSrc.paramName))' requirement"
                )
            }
            if !implSrc.isMutable && !implSrc.isCopy && reqSrc.isMutable
                && LilaTypeChecker.containsMutableLocal(implementationReturnType, ctx: ctx) {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "\(display) returning mutable local view cannot downgrade '@lifetime(mut \(reqSrc.paramName))' to '@lifetime(\(implSrc.paramName))'"
                )
            }
            if reqSrc.isCopy && !implSrc.isCopy {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "\(display) must declare '@lifetime(copy \(implSrc.paramName))' to match the typespec"
                )
            }
        }
    }

    private static func verifyOperatorRequirements(
        _ requirements: [(annotations: LilaAnnotations, op: LilaOperatorSymbol, params: [LilaParam], returnType: LilaType)],
        on type: LilaType,
        typespecDisplay: String,
        allowBuiltInEquatableNotEqual: Bool,
        ctx: CheckContext
    ) throws {
        for opReq in requirements {
            let key = OperatorKey(op: opReq.op, arity: opReq.params.count)
            let reqParamTypes = opReq.params.map(\.type)
            if let (impl, implEffects) = lookupOperatorForConformance(key: key, on: type, ctx: ctx) {
                if impl.visibility != .public {
                    throw conformanceError(
                        type: type,
                        typespec: typespecDisplay,
                        reason: "operator '\(opReq.op.rawValue)' must be 'public'"
                    )
                }
                try verifyOperatorParameterModifiers(
                    requirement: opReq.params,
                    implementation: impl.params,
                    op: opReq.op,
                    type: type,
                    typespecDisplay: typespecDisplay
                )
                if impl.params.map(\.type) != reqParamTypes {
                    throw conformanceError(
                        type: type,
                        typespec: typespecDisplay,
                        reason: "operator '\(opReq.op.rawValue)' parameter types do not match requirement"
                    )
                }
                if !LilaTypeChecker.isTypeAssignable(impl.returnType, to: opReq.returnType) {
                    throw conformanceError(
                        type: type,
                        typespec: typespecDisplay,
                        reason: "operator '\(opReq.op.rawValue)' returns '\(impl.returnType.descriptionName)', expected '\(opReq.returnType.descriptionName)'"
                    )
                }
                try verifyCallableLifetime(
                    requirementAnnotations: opReq.annotations,
                    requirementIsMutating: false,
                    requirementParams: opReq.params,
                    requirementReturnType: opReq.returnType,
                    requirementName: opReq.op.rawValue,
                    requirementKind: "operator",
                    implementationAnnotations: impl.annotations,
                    implementationIsMutating: false,
                    implementationParams: impl.params,
                    implementationReturnType: impl.returnType,
                    implementationIsMethod: false,
                    on: type,
                    typespecDisplay: typespecDisplay,
                    ctx: ctx
                )
                try verifyOperatorEffectsAndPurity(
                    op: opReq.op,
                    requirementAnnotations: opReq.annotations,
                    implementationEffects: implEffects,
                    type: type,
                    typespecDisplay: typespecDisplay
                )
            } else if let builtIn = builtInOperatorSignature(for: type, op: opReq.op, arity: opReq.params.count, env: ctx.program.env) {
                // Built-in operators are pure, side-effect-free calls whose operands are
                // immutable by-value inputs (no take/var/comptime modifiers).
                let builtInParams = builtIn.params.enumerated().map { index, paramType in
                    LilaParam(
                        name: index < opReq.params.count ? opReq.params[index].name : "arg\(index)",
                        type: paramType,
                        isTake: false,
                        isComptime: false,
                        isMutable: false
                    )
                }
                try verifyOperatorParameterModifiers(
                    requirement: opReq.params,
                    implementation: builtInParams,
                    op: opReq.op,
                    type: type,
                    typespecDisplay: typespecDisplay
                )
                if builtIn.params != reqParamTypes || builtIn.returnType != opReq.returnType {
                    throw conformanceError(
                        type: type,
                        typespec: typespecDisplay,
                        reason: "built-in operator '\(opReq.op.rawValue)' signature does not match requirement"
                    )
                }
                try verifyCallableLifetime(
                    requirementAnnotations: opReq.annotations,
                    requirementIsMutating: false,
                    requirementParams: opReq.params,
                    requirementReturnType: opReq.returnType,
                    requirementName: opReq.op.rawValue,
                    requirementKind: "operator",
                    implementationAnnotations: .empty,
                    implementationIsMutating: false,
                    implementationParams: builtInParams,
                    implementationReturnType: builtIn.returnType,
                    implementationIsMethod: false,
                    on: type,
                    typespecDisplay: typespecDisplay,
                    ctx: ctx
                )
                try verifyOperatorEffectsAndPurity(
                    op: opReq.op,
                    requirementAnnotations: opReq.annotations,
                    implementationEffects: .pure,
                    type: type,
                    typespecDisplay: typespecDisplay
                )
            } else if allowBuiltInEquatableNotEqual && opReq.op == .notEqual && opReq.params.count == 2 {
                // Built-in Equatable supplies `a != b` as `not (a == b)` unless overridden.
                continue
            } else if try inheritedDefaultOperator(op: opReq.op, arity: opReq.params.count, on: type, ctx: ctx) != nil {
                continue
            } else {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "missing operator '\(opReq.op.rawValue)'"
                )
            }
        }
    }

    private static func verifyOperatorParameterModifiers(
        requirement: [LilaParam],
        implementation: [LilaParam],
        op: LilaOperatorSymbol,
        type: LilaType,
        typespecDisplay: String
    ) throws {
        for (index, reqParam) in requirement.enumerated() where index < implementation.count {
            let implParam = implementation[index]
            if implParam.isTake != reqParam.isTake {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "parameter \(index + 1) of operator '\(op.rawValue)' 'take' modifier does not match requirement"
                )
            }
            if implParam.isMutable != reqParam.isMutable {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "parameter \(index + 1) of operator '\(op.rawValue)' 'var' modifier does not match requirement"
                )
            }
            if implParam.isComptime != reqParam.isComptime {
                throw conformanceError(
                    type: type,
                    typespec: typespecDisplay,
                    reason: "parameter \(index + 1) of operator '\(op.rawValue)' 'comptime' modifier does not match requirement"
                )
            }
        }
    }

    private static func verifyOperatorEffectsAndPurity(
        op: LilaOperatorSymbol,
        requirementAnnotations: LilaAnnotations,
        implementationEffects: LilaEffectSet,
        type: LilaType,
        typespecDisplay: String
    ) throws {
        guard let reqConstraint = requirementAnnotations.typespecEffectConstraint else {
            return
        }
        if reqConstraint.isPure && !implementationEffects.isPure {
            throw conformanceError(
                type: type,
                typespec: typespecDisplay,
                reason: "operator '\(op.rawValue)' must be '@effects(Pure)'"
            )
        }
        if !implementationEffects.isSubset(of: reqConstraint.effects) {
            throw conformanceError(
                type: type,
                typespec: typespecDisplay,
                reason: "operator '\(op.rawValue)' permits side effects '\(implementationEffects.description)', exceeding requirement '\(reqConstraint.effects.description)'"
            )
        }
    }

    private static func flattenRequirements(
        expr: LilaTypespecExpr,
        map: [String: LilaType],
        selfType: LilaType,
        assocMap: [String: LilaType],
        ctx: CheckContext,
        visited: Set<String>,
        into reqs: inout FlattenedRequirements
    ) {
        func resolveReqType(_ raw: LilaType) -> LilaType {
            let sub = substituteTypeRaw(raw, map: map, selfType: selfType)
            return resolveAssocWithMap(sub, selfType: selfType, assocMap: assocMap)
        }
        func resolveReqTypeParams(_ rawTypeParams: [LilaTypeParam]) -> [LilaTypeParam] {
            let substituted = substituteMethodRequirementTypeParams(rawTypeParams, map: map, selfType: selfType)
            return substituted.map { tp in
                switch tp.kind {
                case .type:
                    let constraint = tp.constraint.map {
                        resolveAssociatedTypes(inTypespecExpr: $0, selfType: selfType, assocMap: assocMap)
                    }
                    return LilaTypeParam(name: tp.name, constraint: constraint, kind: .type, allowsLocal: tp.allowsLocal)
                case .comptimeValue(let t):
                    return LilaTypeParam(
                        name: tp.name,
                        kind: .comptimeValue(resolveAssocWithMap(t, selfType: selfType, assocMap: assocMap))
                    )
                case .comptimeFunction(let t):
                    return LilaTypeParam(
                        name: tp.name,
                        kind: .comptimeFunction(resolveAssocWithMap(t, selfType: selfType, assocMap: assocMap))
                    )
                }
            }
        }

        switch expr {
        case .behavioral(let members):
            for m in members {
                switch m {
                case .associatedType(let name, let constraint):
                    let subConstraint = constraint.map {
                        let substituted = substituteTypespecExprRaw($0, map: map, selfType: selfType)
                        return resolveAssociatedTypes(inTypespecExpr: substituted, selfType: selfType, assocMap: assocMap)
                    }
                    reqs.associatedTypes.append((name, subConstraint))
                case .field(let isMutable, let name, let type):
                    reqs.fields.append((isMutable, name, resolveReqType(type)))
                case .method(let annotations, let isMutating, let isConsuming, let name, let typeParams, let params, let ret, _):
                    let resolvedTypeParams = resolveReqTypeParams(typeParams)
                    let resolvedParams = params.map { LilaParam(name: $0.name, type: resolveReqType($0.type), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable, isGenericTake: $0.isGenericTake) }
                    let resolvedRet = resolveReqType(ret)
                    reqs.methods.append((annotations, isMutating, isConsuming, name, resolvedTypeParams, resolvedParams, resolvedRet))
                case .operatorReq(let annotations, let op, let params, let ret, _):
                    let resolvedParams = params.map {
                        LilaParam(
                            name: $0.name,
                            type: resolveReqType($0.type),
                            isTake: $0.isTake,
                            isComptime: $0.isComptime,
                            isMutable: $0.isMutable,
                            isGenericTake: $0.isGenericTake
                        )
                    }
                    let resolvedRet = resolveReqType(ret)
                    reqs.operators.append((annotations, op, resolvedParams, resolvedRet))
                case .staticConstant(let name, let type):
                    reqs.staticConstants.append((name, resolveReqType(type)))
                case .staticMethod(let annotations, let name, let typeParams, let params, let ret, _):
                    let resolvedTypeParams = resolveReqTypeParams(typeParams)
                    let resolvedParams = params.map {
                        LilaParam(
                            name: $0.name,
                            type: resolveReqType($0.type),
                            isTake: $0.isTake,
                            isComptime: $0.isComptime,
                            isMutable: $0.isMutable,
                            isGenericTake: $0.isGenericTake
                        )
                    }
                    reqs.staticMethods.append((annotations, name, resolvedTypeParams, resolvedParams, resolveReqType(ret)))
                }
            }

        case .callable:
            return

        case .intersection(let lhs, let rhs):
            flattenRequirements(expr: lhs, map: map, selfType: selfType, assocMap: assocMap, ctx: ctx, visited: visited, into: &reqs)
            flattenRequirements(expr: rhs, map: map, selfType: selfType, assocMap: assocMap, ctx: ctx, visited: visited, into: &reqs)

        case .union:
            reqs.unions.append(substituteTypespecExprRaw(expr, map: map, selfType: selfType))

        case .named(let name, let args):
            if visited.contains(name) { return }
            let subArgs = args.map { resolveReqType($0) }
            if let def = ctx.program.env.lookupTypespec(name) {
                if def.isBuiltIn && def.isSealed {
                    reqs.unions.append(.named(name: name, typeArgs: subArgs))
                    return
                }
                guard let subBody = def.body else { return }
                let nextMap = typeParamSubstitutionMap(def.typeParams, args: subArgs)
                var nextVisited = visited
                nextVisited.insert(name)
                flattenRequirements(
                    expr: subBody,
                    map: nextMap,
                    selfType: selfType,
                    assocMap: assocMap,
                    ctx: ctx,
                    visited: nextVisited,
                    into: &reqs
                )
            }
        }
    }

    static func typespecRequiresMutatingMethod(
        conformances: [LilaTypespecRef],
        methodName: String,
        selfType: LilaType,
        assocMap: [String: LilaType],
        ctx: CheckContext
    ) -> Bool {
        for ref in conformances {
            guard let specDef = ctx.program.env.lookupTypespec(ref.name),
                  let body = specDef.body else { continue }
            let specMap = typeParamSubstitutionMap(specDef.typeParams, args: ref.typeArgs)
            var reqs = FlattenedRequirements()
            flattenRequirements(
                expr: body,
                map: specMap,
                selfType: selfType,
                assocMap: assocMap,
                ctx: ctx,
                visited: [specDef.name],
                into: &reqs
            )
            if reqs.methods.contains(where: { $0.name == methodName && $0.isMutating }) {
                return true
            }
        }
        return false
    }

    static func resolveAssociatedTypes(
        inTypespecExpr expr: LilaTypespecExpr,
        selfType: LilaType,
        assocMap: [String: LilaType]
    ) -> LilaTypespecExpr {
        switch expr {
        case .named(let name, let args):
            return .named(
                name: name,
                typeArgs: args.map { resolveAssocWithMap($0, selfType: selfType, assocMap: assocMap) }
            )
        case .callable(let tier, let annotations, let params, let ret):
            let resolvedParams = params.map {
                LilaFunctionParam(
                    type: resolveAssocWithMap($0.type, selfType: selfType, assocMap: assocMap),
                    isTake: $0.isTake
                )
            }
            return .callable(
                tier: tier,
                annotations: annotations,
                params: resolvedParams,
                returnType: resolveAssocWithMap(ret, selfType: selfType, assocMap: assocMap)
            )
        case .intersection(let lhs, let rhs):
            return .intersection(
                resolveAssociatedTypes(inTypespecExpr: lhs, selfType: selfType, assocMap: assocMap),
                resolveAssociatedTypes(inTypespecExpr: rhs, selfType: selfType, assocMap: assocMap)
            )
        case .union(let lhs, let rhs):
            return .union(
                resolveAssociatedTypes(inTypespecExpr: lhs, selfType: selfType, assocMap: assocMap),
                resolveAssociatedTypes(inTypespecExpr: rhs, selfType: selfType, assocMap: assocMap)
            )
        case .behavioral(let members):
            return .behavioral(members: members.map { member in
                switch member {
                case .associatedType(let name, let constraint):
                    return .associatedType(
                        name: name,
                        constraint: constraint.map {
                            resolveAssociatedTypes(inTypespecExpr: $0, selfType: selfType, assocMap: assocMap)
                        }
                    )
                case .field(let isMutable, let name, let type):
                    return .field(
                        isMutable: isMutable,
                        name: name,
                        type: resolveAssocWithMap(type, selfType: selfType, assocMap: assocMap)
                    )
                case .method(let annotations, let isMutating, let isConsuming, let name, let typeParams, let params, let ret, let defaultImpl):
                    return .method(
                        annotations: annotations,
                        isMutating: isMutating,
                        isConsuming: isConsuming,
                        name: name,
                        typeParams: typeParams.map { tp in
                            rewriteTypeParamAssociated(tp, selfType: selfType, assocMap: assocMap)
                        },
                        params: params.map {
                            LilaParam(
                                name: $0.name,
                                type: resolveAssocWithMap($0.type, selfType: selfType, assocMap: assocMap),
                                isTake: $0.isTake,
                                isComptime: $0.isComptime,
                                isMutable: $0.isMutable,
                                isGenericTake: $0.isGenericTake
                            )
                        },
                        returnType: resolveAssocWithMap(ret, selfType: selfType, assocMap: assocMap),
                        defaultImpl: defaultImpl
                    )
                case .operatorReq(let annotations, let op, let params, let ret, let defaultImpl):
                    return .operatorReq(
                        annotations: annotations,
                        op: op,
                        params: params.map {
                            LilaParam(
                                name: $0.name,
                                type: resolveAssocWithMap($0.type, selfType: selfType, assocMap: assocMap),
                                isTake: $0.isTake,
                                isComptime: $0.isComptime,
                                isMutable: $0.isMutable,
                                isGenericTake: $0.isGenericTake
                            )
                        },
                        returnType: resolveAssocWithMap(ret, selfType: selfType, assocMap: assocMap),
                        defaultImpl: defaultImpl
                    )
                case .staticConstant(let name, let type):
                    return .staticConstant(
                        name: name,
                        type: resolveAssocWithMap(type, selfType: selfType, assocMap: assocMap)
                    )
                case .staticMethod(let annotations, let name, let typeParams, let params, let ret, let defaultImpl):
                    return .staticMethod(
                        annotations: annotations,
                        name: name,
                        typeParams: typeParams.map { tp in
                            rewriteTypeParamAssociated(tp, selfType: selfType, assocMap: assocMap)
                        },
                        params: params.map {
                            LilaParam(
                                name: $0.name,
                                type: resolveAssocWithMap($0.type, selfType: selfType, assocMap: assocMap),
                                isTake: $0.isTake,
                                isComptime: $0.isComptime,
                                isMutable: $0.isMutable,
                                isGenericTake: $0.isGenericTake
                            )
                        },
                        returnType: resolveAssocWithMap(ret, selfType: selfType, assocMap: assocMap),
                        defaultImpl: defaultImpl
                    )
                }
            })
        }
    }

    private static func rewriteTypeParamAssociated(
        _ tp: LilaTypeParam,
        selfType: LilaType,
        assocMap: [String: LilaType]
    ) -> LilaTypeParam {
        switch tp.kind {
        case .type:
            let constraint = tp.constraint.map {
                resolveAssociatedTypes(inTypespecExpr: $0, selfType: selfType, assocMap: assocMap)
            }
            return LilaTypeParam(name: tp.name, constraint: constraint, kind: .type, allowsLocal: tp.allowsLocal)
        case .comptimeValue(let t):
            return LilaTypeParam(
                name: tp.name,
                kind: .comptimeValue(resolveAssocWithMap(t, selfType: selfType, assocMap: assocMap))
            )
        case .comptimeFunction(let t):
            return LilaTypeParam(
                name: tp.name,
                kind: .comptimeFunction(resolveAssocWithMap(t, selfType: selfType, assocMap: assocMap))
            )
        }
    }

    static func resolveAssocWithMap(
        _ type: LilaType,
        selfType: LilaType,
        assocMap: [String: LilaType]
    ) -> LilaType {
        switch type {
        case .associated(let base, let member):
            let resolvedBase = resolveAssocWithMap(base, selfType: selfType, assocMap: assocMap)
            if resolvedBase == selfType, let bound = assocMap[member] {
                return bound
            }
            return .associated(base: resolvedBase, member: member)
        case .generic(let name, let args):
            return .generic(name: name, args: args.map { resolveAssocWithMap($0, selfType: selfType, assocMap: assocMap) })
        case .tuple(let elements):
            return .tuple(elements.map { resolveAssocWithMap($0, selfType: selfType, assocMap: assocMap) })
        case .buffer(let elem):
            return .buffer(resolveAssocWithMap(elem, selfType: selfType, assocMap: assocMap))
        case .channelHandle(let elem):
            return .channelHandle(resolveAssocWithMap(elem, selfType: selfType, assocMap: assocMap))
        case .pipeControlHandle:
            return .pipeControlHandle
        case .pendingHandle:
            return .pendingHandle
        case .pointer(let kind, let pointee):
            return .pointer(kind, resolveAssocWithMap(pointee, selfType: selfType, assocMap: assocMap))
        case .function(let params, let returnType, let effects):
            return .function(
                params: params.map {
                    LilaFunctionParam(
                        type: resolveAssocWithMap($0.type, selfType: selfType, assocMap: assocMap),
                        isTake: $0.isTake
                    )
                },
                returnType: resolveAssocWithMap(returnType, selfType: selfType, assocMap: assocMap),
                effects: effects
            )
        case .erasedClosure(let params, let returnType, let effects):
            return .erasedClosure(
                params: params.map {
                    LilaFunctionParam(
                        type: resolveAssocWithMap($0.type, selfType: selfType, assocMap: assocMap),
                        isTake: $0.isTake
                    )
                },
                returnType: resolveAssocWithMap(returnType, selfType: selfType, assocMap: assocMap),
                effects: effects
            )
        case .invocation(let returnType, let effects):
            return .invocation(
                returnType: resolveAssocWithMap(returnType, selfType: selfType, assocMap: assocMap),
                effects: effects
            )
        case .threadHandle(let returnType):
            return .threadHandle(returnType: resolveAssocWithMap(returnType, selfType: selfType, assocMap: assocMap))
        case .localComposite(let inner):
            return .localComposite(resolveAssocWithMap(inner, selfType: selfType, assocMap: assocMap))
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .selfType,
             .custom, .constant, .reflectDescriptor, .inferred:
            return type
        }
    }

    static func allAssociatedTypes(for type: LilaType, ctx: CheckContext) -> [String: LilaType] {
        var result: [String: LilaType] = [:]
        switch type {
        case .custom(let name):
            if let obj = ctx.program.env.lookupObject(name) {
                for (k, v) in obj.associatedTypes { result[k] = v }
            }
            if let u = ctx.program.env.lookupUnion(name) {
                for (k, v) in u.associatedTypes { result[k] = v }
            }
        case .generic(let name, let args):
            if let obj = ctx.program.env.lookupObject(name) {
                let subMap = typeParamSubstitutionMap(obj.typeParams, args: args)
                for (k, v) in obj.associatedTypes {
                    result[k] = substituteTypeRaw(v, map: subMap, selfType: type)
                }
            }
            if let u = ctx.program.env.lookupUnion(name) {
                let subMap = typeParamSubstitutionMap(u.typeParams, args: args)
                for (k, v) in u.associatedTypes {
                    result[k] = substituteTypeRaw(v, map: subMap, selfType: type)
                }
            }
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .selfType,
             .buffer, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .associated, .function, .erasedClosure, .invocation, .threadHandle,
             .constant, .reflectDescriptor, .localComposite, .inferred, .tuple:
            break
        }
        return result
    }

    private static func lookupFieldRequirement(
        name: String,
        on type: LilaType,
        ctx: CheckContext
    ) -> (visibility: LilaVisibility, isMutable: Bool, type: LilaType)? {
        switch type {
        case .custom(let typeName):
            if let st = ctx.program.env.lookupStruct(typeName),
               let f = st.fields.first(where: { $0.name == name }) {
                return (.public, true, f.type)
            }
            if let obj = ctx.program.env.lookupObject(typeName),
               let f = obj.fields.first(where: { $0.name == name }) {
                return (f.visibility, f.isMutable, f.type)
            }
            return nil
        case .generic(let typeName, let args):
            if let st = ctx.program.env.lookupStruct(typeName),
               let f = st.fields.first(where: { $0.name == name }) {
                let subMap = typeParamSubstitutionMap(st.typeParams, args: args)
                let t = substituteTypeRaw(f.type, map: subMap, selfType: type)
                return (.public, true, t)
            }
            if let obj = ctx.program.env.lookupObject(typeName),
               let f = obj.fields.first(where: { $0.name == name }) {
                let subMap = typeParamSubstitutionMap(obj.typeParams, args: args)
                let t = substituteTypeRaw(f.type, map: subMap, selfType: type)
                return (f.visibility, f.isMutable, t)
            }
            return nil
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .selfType,
             .buffer, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .associated, .function, .erasedClosure, .invocation, .threadHandle,
             .constant, .reflectDescriptor, .localComposite, .inferred, .tuple:
            return nil
        }
    }

    private static func substitutingMethod(
        _ method: LilaObjectMethod,
        typeParams: [LilaTypeParam],
        args: [LilaType],
        selfType: LilaType
    ) -> LilaObjectMethod {
        let subMap = typeParamSubstitutionMap(typeParams, args: args)
        let subTypeParams = substituteMethodRequirementTypeParams(
            method.typeParams,
            map: subMap,
            selfType: selfType
        )
        let subParams = method.params.map {
            LilaParam(
                name: $0.name,
                type: substituteTypeRaw($0.type, map: subMap, selfType: selfType),
                isTake: $0.isTake,
                isComptime: $0.isComptime,
                isMutable: $0.isMutable,
                isGenericTake: $0.isGenericTake
            )
        }
        let subRet = substituteTypeRaw(method.returnType, map: subMap, selfType: selfType)
        return LilaObjectMethod(
            annotations: method.annotations,
            visibility: method.visibility,
            isMutating: method.isMutating,
            isConsuming: method.isConsuming,
            name: method.name,
            params: subParams,
            returnType: subRet,
            body: method.body,
            typeParams: subTypeParams
        )
    }

    private static func lookupMethodForConformance(
        name: String,
        on type: LilaType,
        ctx: CheckContext
    ) -> (method: LilaObjectMethod, effectiveEffects: LilaEffectSet)? {
        switch type {
        case .custom(let typeName):
            if let obj = ctx.program.env.lookupObject(typeName), let m = obj.methods[name] {
                let eff = LilaTypeChecker.effectiveMemberEffects(m.annotations, on: obj)
                return (m, eff)
            }
            if let u = ctx.program.env.lookupUnion(typeName), let m = u.methods[name] {
                let eff = LilaTypeChecker.effectiveMemberEffects(m.annotations, on: u)
                return (m, eff)
            }
        case .generic(let typeName, let args):
            if let obj = ctx.program.env.lookupObject(typeName), let m = obj.methods[name] {
                let subM = substitutingMethod(m, typeParams: obj.typeParams, args: args, selfType: type)
                let eff = LilaTypeChecker.effectiveMemberEffects(m.annotations, on: obj)
                return (subM, eff)
            }
            if let u = ctx.program.env.lookupUnion(typeName), let m = u.methods[name] {
                let subM = substitutingMethod(m, typeParams: u.typeParams, args: args, selfType: type)
                let eff = LilaTypeChecker.effectiveMemberEffects(m.annotations, on: u)
                return (subM, eff)
            }
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .selfType,
             .buffer, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .associated, .function, .erasedClosure, .invocation, .threadHandle,
             .constant, .reflectDescriptor, .localComposite, .inferred, .tuple:
            break
        }
        return nil
    }

    private static func substitutingOperator(
        _ opDecl: LilaOperatorDecl,
        typeParams: [LilaTypeParam],
        args: [LilaType],
        selfType: LilaType
    ) -> LilaOperatorDecl {
        let subMap = typeParamSubstitutionMap(typeParams, args: args)
        let subParams = opDecl.params.map {
            LilaParam(
                name: $0.name,
                type: substituteTypeRaw($0.type, map: subMap, selfType: selfType),
                isTake: $0.isTake
            )
        }
        let subRet = substituteTypeRaw(opDecl.returnType, map: subMap, selfType: selfType)
        return LilaOperatorDecl(
            annotations: opDecl.annotations,
            visibility: opDecl.visibility,
            op: opDecl.op,
            params: subParams,
            returnType: subRet,
            body: opDecl.body
        )
    }

    private static func lookupOperatorForConformance(
        key: OperatorKey,
        on type: LilaType,
        ctx: CheckContext
    ) -> (decl: LilaOperatorDecl, effectiveEffects: LilaEffectSet)? {
        switch type {
        case .custom(let typeName):
            if let obj = ctx.program.env.lookupObject(typeName), let opDecl = obj.operators[key] {
                let eff = LilaTypeChecker.effectiveMemberEffects(opDecl.annotations, on: obj)
                return (opDecl, eff)
            }
            if let u = ctx.program.env.lookupUnion(typeName), let opDecl = u.operators[key] {
                let eff = LilaTypeChecker.effectiveMemberEffects(opDecl.annotations, on: u)
                return (opDecl, eff)
            }
        case .generic(let typeName, let args):
            if let obj = ctx.program.env.lookupObject(typeName), let opDecl = obj.operators[key] {
                let subOp = substitutingOperator(opDecl, typeParams: obj.typeParams, args: args, selfType: type)
                let eff = LilaTypeChecker.effectiveMemberEffects(opDecl.annotations, on: obj)
                return (subOp, eff)
            }
            if let u = ctx.program.env.lookupUnion(typeName), let opDecl = u.operators[key] {
                let subOp = substitutingOperator(opDecl, typeParams: u.typeParams, args: args, selfType: type)
                let eff = LilaTypeChecker.effectiveMemberEffects(opDecl.annotations, on: u)
                return (subOp, eff)
            }
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void, .selfType,
             .buffer, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .associated, .function, .erasedClosure, .invocation, .threadHandle,
             .constant, .reflectDescriptor, .localComposite, .inferred, .tuple:
            break
        }
        return nil
    }

    // MARK: - Duplicate Conformance Detection

    private static func verifyConformanceList(
        targetType: LilaType,
        conformances: [LilaTypespecRef],
        env: LilaTypeEnv
    ) throws {
        var seenInSameList: [LilaTypespecRef] = []
        for ref in conformances {
            if let prev = seenInSameList.first(where: {
                typespecRefImplies($0, ref, env: env) || typespecRefImplies(ref, $0, env: env)
            }) {
                let dupName = typespecRefImplies(prev, ref, env: env) ? ref.descriptionName : prev.descriptionName
                throw LilaCompileError.duplicateConformance(type: targetType.descriptionName, typespec: dupName)
            }
            seenInSameList.append(ref)
        }
    }

    private static func checkDuplicateConformances(
        newtypeNames: [String],
        structNames: [String],
        unionNames: [String],
        objectNames: [String],
        scopeIdx: Int,
        ctx: CheckContext
    ) throws {
        let scope = ctx.program.env.scopes[scopeIdx]
        for name in newtypeNames {
            if let nt = scope.newtypes[name] {
                try verifyConformanceList(
                    targetType: .custom(name),
                    conformances: nt.conformances,
                    env: ctx.program.env
                )
            }
        }
        for name in structNames {
            if let st = scope.structs[name] {
                try verifyConformanceList(
                    targetType: declarationTargetType(name, typeParams: st.typeParams),
                    conformances: st.conformances,
                    env: ctx.program.env
                )
            }
        }
        for name in unionNames {
            if let u = scope.unions[name] {
                try verifyConformanceList(
                    targetType: declarationTargetType(name, typeParams: u.typeParams),
                    conformances: u.conformances,
                    env: ctx.program.env
                )
            }
        }
        for name in objectNames {
            if let obj = scope.objects[name] {
                try verifyConformanceList(
                    targetType: declarationTargetType(name, typeParams: obj.typeParams),
                    conformances: obj.conformances,
                    env: ctx.program.env
                )
            }
        }
    }

    private static func typespecRefImplies(_ a: LilaTypespecRef, _ b: LilaTypespecRef, env: LilaTypeEnv) -> Bool {
        if a == b { return true }
        return constraintImplies(
            .named(name: a.name, typeArgs: a.typeArgs),
            .named(name: b.name, typeArgs: b.typeArgs),
            env: env
        )
    }

}
