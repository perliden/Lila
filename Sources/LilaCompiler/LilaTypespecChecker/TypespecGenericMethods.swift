// TypespecGenericMethods.swift
//
// Shared support for Tier 2 generic method requirements on behavioral typespecs:
// declaration-time parameter validation, alpha-equivalent signature comparison,
// and canonical constraint normalization.

import Foundation

extension LilaTypeChecker {
    /// Rejects method-level generic parameter names that shadow the enclosing
    /// typespec's parameters, associated types, `Self`, or built-in type/typespec names.
    static func validateTypespecMethodTypeParamNames(
        _ typeParams: [LilaTypeParam],
        enclosingTypeParamNames: Set<String>,
        assocNames: Set<String>
    ) throws {
        for tp in typeParams {
            let shadows = tp.name == "Self"
                || enclosingTypeParamNames.contains(tp.name)
                || assocNames.contains(tp.name)
                || LilaType.builtInTypeNames.contains(tp.name)
                || LilaType.builtInTypespecNames.contains(tp.name)
            if shadows {
                throw LilaCompileError.duplicateTypeParameter(tp.name)
            }
        }
    }

    /// Substitutes enclosing typespec arguments / `Self` into method-level
    /// generic parameters without renaming the method's own parameters.
    static func substituteMethodRequirementTypeParams(
        _ typeParams: [LilaTypeParam],
        map: [String: LilaType],
        selfType: LilaType?
    ) -> [LilaTypeParam] {
        var innerMap = map
        for tp in typeParams { innerMap.removeValue(forKey: tp.name) }
        return typeParams.map { tp in
            switch tp.kind {
            case .type:
                let constraint = tp.constraint.map {
                    substituteTypespecExprRaw($0, map: innerMap, selfType: selfType)
                }
                return LilaTypeParam(
                    name: tp.name,
                    constraint: constraint,
                    kind: .type,
                    allowsLocal: tp.allowsLocal
                )
            case .comptimeValue(let t):
                return LilaTypeParam(
                    name: tp.name,
                    kind: .comptimeValue(substituteTypeRaw(t, map: innerMap, selfType: selfType))
                )
            case .comptimeFunction(let t):
                return LilaTypeParam(
                    name: tp.name,
                    kind: .comptimeFunction(substituteTypeRaw(t, map: innerMap, selfType: selfType))
                )
            }
        }
    }

    static func rewriteMethodTypeParams(
        _ typeParams: [LilaTypeParam],
        transformType: (LilaType) -> LilaType,
        transformExpr: (LilaTypespecExpr) -> LilaTypespecExpr
    ) -> [LilaTypeParam] {
        typeParams.map { tp in
            switch tp.kind {
            case .type:
                return LilaTypeParam(
                    name: tp.name,
                    constraint: tp.constraint.map(transformExpr),
                    kind: .type,
                    allowsLocal: tp.allowsLocal
                )
            case .comptimeValue(let t):
                return LilaTypeParam(name: tp.name, kind: .comptimeValue(transformType(t)))
            case .comptimeFunction(let t):
                return LilaTypeParam(name: tp.name, kind: .comptimeFunction(transformType(t)))
            }
        }
    }

    /// Verifies that a concrete generic-method specialization of an `Adapts`
    /// implementation does not exceed explicit effect contracts of generic
    /// method requirements it conforms to.
    static func verifySpecializedGenericMethodExplicitContracts(
        specializedMethod: LilaObjectMethod,
        originalMethodName: String,
        methodTypeParamCount: Int,
        ownerType: LilaType,
        ownerCallGraphID: String,
        ctx: CheckContext
    ) throws {
        guard specializedMethod.annotations.adaptsEffects,
              let summary = ctx.program.adaptsSummaries["method:\(ownerCallGraphID).\(specializedMethod.name)"] else {
            return
        }
        try verifySpecializedMethodContractsOnOwner(
            ownerType: ownerType,
            originalMethodName: originalMethodName,
            methodTypeParamCount: methodTypeParamCount,
            effects: summary.effectiveEffects,
            includeStatic: false,
            ctx: ctx
        )
    }

    /// Verifies static generic requirement contracts for a concrete specialized
    /// static implementation (canonical generic function).
    static func verifySpecializedStaticFunctionExplicitContracts(
        specializedFunctionName: String,
        originalMethodName: String,
        methodTypeParamCount: Int,
        ownerType: LilaType?,
        ctx: CheckContext
    ) throws {
        guard let ownerType,
              let summary = ctx.program.adaptsSummaries["func:\(specializedFunctionName)"] else {
            return
        }
        try verifySpecializedMethodContractsOnOwner(
            ownerType: ownerType,
            originalMethodName: originalMethodName,
            methodTypeParamCount: methodTypeParamCount,
            effects: summary.effectiveEffects,
            includeStatic: true,
            ctx: ctx
        )
    }

    private static func verifySpecializedMethodContractsOnOwner(
        ownerType: LilaType,
        originalMethodName: String,
        methodTypeParamCount: Int,
        effects: LilaEffectSet,
        includeStatic: Bool,
        ctx: CheckContext
    ) throws {
        let baseName = baseTypeName(of: ownerType) ?? ownerType.descriptionName
        let conformances: [LilaTypespecRef]
        if let obj = ctx.program.env.lookupObject(baseName) {
            conformances = obj.conformances
        } else if let union = ctx.program.env.lookupUnion(baseName) {
            conformances = union.conformances
        } else {
            return
        }
        var visited = Set<String>()
        for ref in conformances {
            try verifySpecializedMethodContractsInTypespec(
                ref,
                type: ownerType,
                typespecDisplay: ref.name,
                originalMethodName: originalMethodName,
                methodTypeParamCount: methodTypeParamCount,
                effects: effects,
                includeStatic: includeStatic,
                ctx: ctx,
                visited: &visited
            )
        }
    }

    private static func verifySpecializedMethodContractsInTypespec(
        _ ref: LilaTypespecRef,
        type: LilaType,
        typespecDisplay: String,
        originalMethodName: String,
        methodTypeParamCount: Int,
        effects: LilaEffectSet,
        includeStatic: Bool,
        ctx: CheckContext,
        visited: inout Set<String>
    ) throws {
        let key = ref.descriptionName
        guard visited.insert(key).inserted else { return }
        guard let def = ctx.program.env.lookupTypespec(ref.name) else { return }
        if let body = def.body {
            try verifySpecializedMethodContractsInExpr(
                body,
                type: type,
                typespecDisplay: typespecDisplay,
                originalMethodName: originalMethodName,
                methodTypeParamCount: methodTypeParamCount,
                effects: effects,
                includeStatic: includeStatic,
                ctx: ctx,
                visited: &visited
            )
        }
    }

    private static func verifySpecializedMethodContractsInExpr(
        _ expr: LilaTypespecExpr,
        type: LilaType,
        typespecDisplay: String,
        originalMethodName: String,
        methodTypeParamCount: Int,
        effects: LilaEffectSet,
        includeStatic: Bool,
        ctx: CheckContext,
        visited: inout Set<String>
    ) throws {
        switch expr {
        case .behavioral(let members):
            for member in members {
                let match: (LilaAnnotations, String, [LilaTypeParam])?
                if includeStatic {
                    if case .staticMethod(let annotations, let name, let typeParams, _, _, _) = member {
                        match = (annotations, name, typeParams)
                    } else {
                        match = nil
                    }
                } else if case .method(let annotations, _, _, let name, let typeParams, _, _, _) = member {
                    match = (annotations, name, typeParams)
                } else {
                    match = nil
                }
                guard let (annotations, name, typeParams) = match,
                      name == originalMethodName,
                      typeParams.count == methodTypeParamCount,
                      let req = annotations.typespecEffectConstraint else {
                    continue
                }
                let memberKind = includeStatic ? "static function" : "method"
                if req.isPure && !effects.isPure {
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "\(memberKind) '\(originalMethodName)' must be '@effects(Pure)' for this specialization"
                    )
                }
                if !effects.isSubset(of: req.effects) {
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "\(memberKind) '\(originalMethodName)' permits side effects '\(effects.description)', exceeding requirement '\(req.effects.description)' for this specialization"
                    )
                }
            }
        case .intersection(let lhs, let rhs):
            try verifySpecializedMethodContractsInExpr(lhs, type: type, typespecDisplay: typespecDisplay, originalMethodName: originalMethodName, methodTypeParamCount: methodTypeParamCount, effects: effects, includeStatic: includeStatic, ctx: ctx, visited: &visited)
            try verifySpecializedMethodContractsInExpr(rhs, type: type, typespecDisplay: typespecDisplay, originalMethodName: originalMethodName, methodTypeParamCount: methodTypeParamCount, effects: effects, includeStatic: includeStatic, ctx: ctx, visited: &visited)
        case .named(let name, let args):
            try verifySpecializedMethodContractsInTypespec(
                LilaTypespecRef(name: name, typeArgs: args),
                type: type,
                typespecDisplay: typespecDisplay,
                originalMethodName: originalMethodName,
                methodTypeParamCount: methodTypeParamCount,
                effects: effects,
                includeStatic: includeStatic,
                ctx: ctx,
                visited: &visited
            )
        case .union, .callable:
            return
        }
    }

    // MARK: - Composition Signature Keys

    /// Deterministic alpha-normalized key for a method requirement signature
    /// (receiver mode, generic parameter list, bounds, params, and return type).
    static func abstractRequirementMethodSignatureKey(
        _ method: LilaObjectMethod,
        ctx: CheckContext
    ) -> String {
        ctx.program.typeQueryMemo.requirementMethodSignatureKey(method: method, ctx: ctx) {
            var map: [String: LilaType] = [:]
            for (index, tp) in method.typeParams.enumerated() {
                map[tp.name] = .custom("__P\(index)")
            }
            let renamedTPs = substituteMethodRequirementTypeParams(method.typeParams, map: map, selfType: nil)
            let typeParamsKey = renamedTPs.map { tp in
                switch tp.kind {
                case .type:
                    let bound = tp.constraint.map {
                        canonicalConstraintKey($0, ctx: ctx)
                    } ?? "-"
                    return "type:\(tp.allowsLocal ? "local?" : "nonlocal"):\(bound)"
                case .comptimeValue(let t):
                    return "comptime:\(mangleType(t))"
                case .comptimeFunction(let t):
                    return "comptimeFn:\(mangleType(t))"
                }
            }.joined(separator: ",")
            let paramsKey = method.params.map { param in
                let t = substituteTypeRaw(param.type, map: map, selfType: nil)
                return "\(param.isTake ? "take:" : "")\(param.isMutable ? "var:" : "")\(param.isComptime ? "comptime:" : "")\(mangleType(t))"
            }.joined(separator: ",")
            let retKey = mangleType(substituteTypeRaw(method.returnType, map: map, selfType: nil))
            let mode = "\(method.isStatic ? "static" : "instance"):\(method.isMutating ? "mut" : "readonly"):\(method.isConsuming ? "take" : "borrow")"
            return "\(mode)<\(typeParamsKey)>(\(paramsKey))->\(retKey)"
        }
    }

    private static func collectIntersectionRequirementMethods(
        _ expr: LilaTypespecExpr,
        env: LilaTypeEnv,
        visited: inout Set<String>,
        instanceMethods: inout [(name: String, method: LilaObjectMethod)],
        staticMethods: inout [(name: String, method: LilaObjectMethod)]
    ) {
        switch expr {
        case .behavioral(let members):
            for member in members {
                switch member {
                case .method(let annotations, let isMutating, let isConsuming, let name, let typeParams, let params, let ret, _):
                    instanceMethods.append((
                        name,
                        LilaObjectMethod(
                            annotations: annotations,
                            visibility: .public,
                            receiverKind: MethodReceiverKind.from(isMutating: isMutating, isConsuming: isConsuming),
                            name: name,
                            params: params,
                            returnType: ret,
                            body: [],
                            typeParams: typeParams
                        )
                    ))
                case .staticMethod(let annotations, let name, let typeParams, let params, let ret, _):
                    staticMethods.append((
                        name,
                        LilaObjectMethod(
                            annotations: annotations,
                            visibility: .public,
                            receiverKind: .readOnly,
                            name: name,
                            params: params,
                            returnType: ret,
                            body: [],
                            isStatic: true,
                            typeParams: typeParams
                        )
                    ))
                case .associatedType, .field, .operatorReq, .staticConstant:
                    continue
                }
            }
        case .intersection(let lhs, let rhs):
            collectIntersectionRequirementMethods(lhs, env: env, visited: &visited, instanceMethods: &instanceMethods, staticMethods: &staticMethods)
            collectIntersectionRequirementMethods(rhs, env: env, visited: &visited, instanceMethods: &instanceMethods, staticMethods: &staticMethods)
        case .named(let name, let args):
            let key = "\(name)<\(args.map(mangleType).joined(separator: ","))>"
            guard !visited.contains(key),
                  let def = env.lookupTypespec(name),
                  let body = def.body else { return }
            visited.insert(key)
            let subMap = typeParamSubstitutionMap(def.typeParams, args: args)
            let subBody = substituteTypespecExprRaw(body, map: subMap, selfType: nil)
            collectIntersectionRequirementMethods(subBody, env: env, visited: &visited, instanceMethods: &instanceMethods, staticMethods: &staticMethods)
        case .union, .callable:
            return
        }
    }

    /// Validates declaration-time conflicts between generic method requirements
    /// contributed by both sides of an intersection (`A & B`).
    static func validateIntersectionGenericMethodConflicts(
        _ lhs: LilaTypespecExpr,
        _ rhs: LilaTypespecExpr,
        ctx: CheckContext
    ) throws {
        var visited = Set<String>()
        var lhsMethods: [(name: String, method: LilaObjectMethod)] = []
        var lhsStatics: [(name: String, method: LilaObjectMethod)] = []
        var rhsMethods: [(name: String, method: LilaObjectMethod)] = []
        var rhsStatics: [(name: String, method: LilaObjectMethod)] = []
        collectIntersectionRequirementMethods(lhs, env: ctx.program.env, visited: &visited, instanceMethods: &lhsMethods, staticMethods: &lhsStatics)
        visited.removeAll()
        collectIntersectionRequirementMethods(rhs, env: ctx.program.env, visited: &visited, instanceMethods: &rhsMethods, staticMethods: &rhsStatics)
        for lhsEntry in lhsMethods {
            for rhsEntry in rhsMethods where lhsEntry.name == rhsEntry.name {
                guard !lhsEntry.method.typeParams.isEmpty || !rhsEntry.method.typeParams.isEmpty else { continue }
                let lhsKey = abstractRequirementMethodSignatureKey(lhsEntry.method, ctx: ctx)
                let rhsKey = abstractRequirementMethodSignatureKey(rhsEntry.method, ctx: ctx)
                guard lhsKey == rhsKey else {
                    throw LilaCompileError.conflictingConformance(
                        type: "<Typespec intersection>",
                        typespec: "typespec",
                        reason: "cannot intersect conflicting generic method requirements for '\(lhsEntry.name)'"
                    )
                }
            }
        }
        for lhsEntry in lhsStatics {
            for rhsEntry in rhsStatics where lhsEntry.name == rhsEntry.name {
                guard !lhsEntry.method.typeParams.isEmpty || !rhsEntry.method.typeParams.isEmpty else { continue }
                let lhsKey = abstractRequirementMethodSignatureKey(lhsEntry.method, ctx: ctx)
                let rhsKey = abstractRequirementMethodSignatureKey(rhsEntry.method, ctx: ctx)
                guard lhsKey == rhsKey else {
                    throw LilaCompileError.conflictingConformance(
                        type: "<Typespec intersection>",
                        typespec: "typespec",
                        reason: "cannot intersect conflicting generic static function requirements for '\(lhsEntry.name)'"
                    )
                }
            }
        }
    }

    /// Resolves concrete associated-type projections anywhere inside a
    /// constraint expression (e.g. `Sink<C.Item>` after `C` is instantiated).
    static func resolveAssociatedTypesInConstraint(
        _ expr: LilaTypespecExpr,
        ctx: CheckContext
    ) throws -> LilaTypespecExpr {
        func resolveTypeTree(_ type: LilaType) throws -> LilaType {
            try resolveAssociatedType(type, ctx: ctx)
        }
        func resolveTypeParam(_ tp: LilaTypeParam) throws -> LilaTypeParam {
            switch tp.kind {
            case .type:
                let constraint = try tp.constraint.map {
                    try resolveAssociatedTypesInConstraint($0, ctx: ctx)
                }
                return LilaTypeParam(name: tp.name, constraint: constraint, kind: .type, allowsLocal: tp.allowsLocal)
            case .comptimeValue(let t):
                return LilaTypeParam(name: tp.name, kind: .comptimeValue(try resolveTypeTree(t)))
            case .comptimeFunction(let t):
                return LilaTypeParam(name: tp.name, kind: .comptimeFunction(try resolveTypeTree(t)))
            }
        }
        switch expr {
        case .named(let name, let args):
            return .named(name: name, typeArgs: try args.map(resolveTypeTree))
        case .callable(let tier, let annotations, let params, let returnType):
            return .callable(
                tier: tier,
                annotations: annotations,
                params: try params.map { LilaFunctionParam(type: try resolveTypeTree($0.type), isTake: $0.isTake) },
                returnType: try resolveTypeTree(returnType)
            )
        case .intersection(let lhs, let rhs):
            return .intersection(
                try resolveAssociatedTypesInConstraint(lhs, ctx: ctx),
                try resolveAssociatedTypesInConstraint(rhs, ctx: ctx)
            )
        case .union(let lhs, let rhs):
            return .union(
                try resolveAssociatedTypesInConstraint(lhs, ctx: ctx),
                try resolveAssociatedTypesInConstraint(rhs, ctx: ctx)
            )
        case .behavioral(let members):
            return .behavioral(members: try members.map { member in
                switch member {
                case .associatedType(let name, let constraint):
                    return .associatedType(
                        name: name,
                        constraint: try constraint.map { try resolveAssociatedTypesInConstraint($0, ctx: ctx) }
                    )
                case .field(let isMutable, let name, let type):
                    return .field(isMutable: isMutable, name: name, type: try resolveTypeTree(type))
                case .method(let annotations, let isMutating, let isConsuming, let name, let typeParams, let params, let ret, let defaultImpl):
                    return .method(
                        annotations: annotations,
                        isMutating: isMutating,
                        isConsuming: isConsuming,
                        name: name,
                        typeParams: try typeParams.map(resolveTypeParam),
                        params: try params.map {
                            LilaParam(
                                name: $0.name,
                                type: try resolveTypeTree($0.type),
                                isTake: $0.isTake,
                                isComptime: $0.isComptime,
                                isMutable: $0.isMutable,
                                isGenericTake: $0.isGenericTake
                            )
                        },
                        returnType: try resolveTypeTree(ret),
                        defaultImpl: defaultImpl
                    )
                case .operatorReq(let annotations, let op, let params, let ret, let defaultImpl):
                    return .operatorReq(
                        annotations: annotations,
                        op: op,
                        params: try params.map {
                            LilaParam(
                                name: $0.name,
                                type: try resolveTypeTree($0.type),
                                isTake: $0.isTake,
                                isComptime: $0.isComptime,
                                isMutable: $0.isMutable,
                                isGenericTake: $0.isGenericTake
                            )
                        },
                        returnType: try resolveTypeTree(ret),
                        defaultImpl: defaultImpl
                    )
                case .staticConstant(let name, let type):
                    return .staticConstant(name: name, type: try resolveTypeTree(type))
                case .staticMethod(let annotations, let name, let typeParams, let params, let ret, let defaultImpl):
                    return .staticMethod(
                        annotations: annotations,
                        name: name,
                        typeParams: try typeParams.map(resolveTypeParam),
                        params: try params.map {
                            LilaParam(
                                name: $0.name,
                                type: try resolveTypeTree($0.type),
                                isTake: $0.isTake,
                                isComptime: $0.isComptime,
                                isMutable: $0.isMutable,
                                isGenericTake: $0.isGenericTake
                            )
                        },
                        returnType: try resolveTypeTree(ret),
                        defaultImpl: defaultImpl
                    )
                }
            })
        }
    }

    // MARK: - Constrained Generic Requirement Calls

    /// Infers/binds method type arguments for a call through an abstract
    /// typespec requirement (`T.method<...>(...)`) and returns the substituted
    /// requirement signature plus the resolved method type arguments.
    static func prepareAbstractGenericMethodCall(
        method: LilaObjectMethod,
        methodName: String,
        args: [LilaCallArg],
        expectedType: LilaType?,
        ownerType: LilaType,
        displayName: String,
        explicitTypeArgs: [LilaType]?,
        ctx: inout CheckContext
    ) throws -> GenericMethodCallPreparation {
        let pseudoSig = CheckedFunctionSig(
            annotations: method.annotations,
            canonicalName: displayName,
            typeParams: method.typeParams,
            params: method.params,
            returnType: method.returnType
        )
        let slots = try resolveCallArguments(
            args: args,
            params: method.params,
            callableName: displayName,
            ctx: ctx
        )
        let explicitSlots = slots.filter { $0.sourceArgIndex != nil }
        var bindings: [String: LilaType] = [:]
        var sourcePreChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]? = nil
        var sourceProvenances: [TwoComponentProvenance]? = nil
        if let explicit = explicitTypeArgs {
            guard explicit.count <= method.typeParams.count else {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: displayName,
                    expected: method.typeParams.count,
                    actual: explicit.count
                )
            }
            for (tp, arg) in zip(method.typeParams.prefix(explicit.count), explicit) {
                bindings[tp.name] = arg
            }
        }
        let needsInference = explicitTypeArgs == nil
            || (explicitTypeArgs?.count ?? 0) < method.typeParams.count
        if needsInference {
            let (inferred, preChecked, invMeta) = try inferTypeArgumentsWithMeta(
                targetName: displayName,
                typeParams: method.typeParams,
                explicitTypeArgs: nil,
                paramTypes: explicitSlots.map { $0.param.type },
                argExprs: explicitSlots.map { $0.arg.expr },
                returnPattern: method.returnType,
                expectedReturnType: expectedType,
                initialBindings: bindings,
                ctx: &ctx
            )
            bindings = inferred
            var preSource: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?] =
                Array(repeating: nil, count: args.count)
            var provSource: [TwoComponentProvenance] =
                Array(repeating: .empty, count: args.count)
            for (pos, slot) in explicitSlots.enumerated() {
                guard let src = slot.sourceArgIndex, src >= 0, src < args.count else { continue }
                preSource[src] = preChecked[pos]
                provSource[src] = invMeta[pos].provenance
            }
            sourcePreChecked = preSource
            sourceProvenances = provSource
        }
        let typeArgs: [LilaType] = try method.typeParams.map { tp in
            if let bound = bindings[tp.name] {
                return bound
            }
            if tp.isComptime {
                throw LilaCompileError.comptimeArgumentRequired(param: tp.name, target: displayName)
            }
            throw LilaCompileError.cannotInferTypeArgument(param: tp.name, target: displayName)
        }
        try validateGenericTypeArguments(sig: pseudoSig, typeArgs: typeArgs, selfType: ownerType, ctx: &ctx)
        let map = withComptimeValueTypes(bindings, typeParams: method.typeParams)
        let subParams: [LilaParam] = try method.params.map { p in
            LilaParam(
                name: p.name,
                type: try substituteType(p.type, map: map, selfType: ownerType, ctx: ctx),
                isTake: p.isTake,
                isComptime: p.isComptime,
                isMutable: p.isMutable,
                defaultValue: try p.defaultValue.map {
                    try substituteExpr($0, map: map, selfType: ownerType, ctx: ctx)
                },
                isGenericTake: p.isTake && (containsAnyTypeParam(p.type, Set(bindings.keys)) || isAbstractType(p.type, ctx: ctx))
            )
        }
        let subRet = try substituteType(method.returnType, map: map, selfType: ownerType, ctx: ctx)
        let template = LilaObjectMethod(
            annotations: method.annotations,
            visibility: method.visibility,
            receiverKind: method.receiverKind,
            name: methodName,
            params: subParams,
            returnType: subRet,
            isSingleExprBody: method.isSingleExprBody,
            body: method.body,
            whereDecls: method.whereDecls,
            docComment: method.docComment,
            isStatic: method.isStatic,
            isStaticConstant: false,
            typeParams: []
        )
        return GenericMethodCallPreparation(
            method: template,
            abstractTypeArgs: typeArgs,
            preCheckedArgs: sourcePreChecked,
            preCheckedProvenances: sourceProvenances
        )
    }

    /// Resolves method-level generic arguments for an inherited typespec
    /// default method before calling its hidden helper.
    static func inferDefaultGenericMethodTypeArgs(
        _ def: ResolvedTypespecDefault,
        args: [LilaCallArg],
        expectedType: LilaType?,
        ownerType: LilaType,
        displayName: String,
        explicitTypeArgs: [LilaType]?,
        ctx: inout CheckContext
    ) throws -> [LilaType] {
        guard !def.methodTypeParams.isEmpty else {
            if let explicit = explicitTypeArgs, !explicit.isEmpty {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: displayName,
                    expected: 0,
                    actual: explicit.count
                )
            }
            return []
        }
        let isStatic: Bool
        if case .staticMethod = def.kind { isStatic = true } else { isStatic = false }
        let pseudoMethod = LilaObjectMethod(
            annotations: def.annotations,
            visibility: .public,
            receiverKind: MethodReceiverKind.from(isMutating: def.isMutating, isConsuming: def.isConsuming),
            name: def.memberName,
            params: def.params,
            returnType: def.returnType,
            body: [],
            isStatic: isStatic,
            typeParams: def.methodTypeParams
        )
        let prep = try prepareAbstractGenericMethodCall(
            method: pseudoMethod,
            methodName: def.memberName,
            args: args,
            expectedType: expectedType,
            ownerType: ownerType,
            displayName: displayName,
            explicitTypeArgs: explicitTypeArgs,
            ctx: &ctx
        )
        return prep.abstractTypeArgs ?? []
    }

    // MARK: - Alpha-Equivalent Conformance Signatures

    /// Validates the generic parameter list of an implementation against a
    /// generic typespec requirement and returns an alpha-renamed copy of the
    /// implementation method using the requirement's parameter names.
    static func normalizeImplementationMethodForGenericRequirement(
        requirementKind: String,
        requirementName: String,
        requirementTypeParams: [LilaTypeParam],
        implementation: LilaObjectMethod,
        on type: LilaType,
        assocMap: [String: LilaType],
        typespecDisplay: String,
        ctx: CheckContext
    ) throws -> LilaObjectMethod {
        let implTypeParams = implementation.typeParams
        guard !requirementTypeParams.isEmpty || !implTypeParams.isEmpty else {
            return implementation
        }
        let display = "\(requirementKind) '\(requirementName)'"
        guard requirementTypeParams.count == implTypeParams.count else {
            throw LilaCompileError.conformanceViolation(
                type: type.descriptionName,
                typespec: typespecDisplay,
                reason: "\(display) declares \(implTypeParams.count) generic parameter(s), expected \(requirementTypeParams.count)"
            )
        }
        var renameMap: [String: LilaType] = [:]
        for (index, reqTP) in requirementTypeParams.enumerated() {
            let implTP = implTypeParams[index]
            let ordinal = index + 1
            switch (reqTP.kind, implTP.kind) {
            case (.type, .type):
                guard reqTP.allowsLocal == implTP.allowsLocal else {
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "generic parameter \(ordinal) of \(display) 'local?' modifier does not match requirement"
                    )
                }
            case (.comptimeValue(let reqType), .comptimeValue(let implType)):
                let renamed = resolveMatchType(
                    substituteTypeRaw(implType, map: renameMap, selfType: type),
                    selfType: type,
                    assocMap: assocMap
                )
                let expected = resolveMatchType(reqType, selfType: type, assocMap: assocMap)
                guard renamed == expected else {
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "compile-time parameter \(ordinal) of \(display) has type '\(renamed.descriptionName)', expected '\(expected.descriptionName)'"
                    )
                }
            case (.comptimeFunction(let reqType), .comptimeFunction(let implType)):
                let renamed = resolveMatchType(
                    substituteTypeRaw(implType, map: renameMap, selfType: type),
                    selfType: type,
                    assocMap: assocMap
                )
                let expected = resolveMatchType(reqType, selfType: type, assocMap: assocMap)
                guard renamed == expected else {
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "compile-time parameter \(ordinal) of \(display) has type '\(renamed.descriptionName)', expected '\(expected.descriptionName)'"
                    )
                }
            default:
                let expectedKind = reqTP.isComptime ? "a compile-time parameter" : "a type parameter"
                throw LilaCompileError.conformanceViolation(
                    type: type.descriptionName,
                    typespec: typespecDisplay,
                    reason: "generic parameter \(ordinal) of \(display) must be \(expectedKind)"
                )
            }
            renameMap[implTP.name] = .custom(reqTP.name)
        }

        let renamedTypeParams: [LilaTypeParam] = try zip(requirementTypeParams, implTypeParams).enumerated().map { index, pair in
            let (reqTP, implTP) = pair
            switch reqTP.kind {
            case .type:
                let implConstraint = implTP.constraint.map { constraint in
                    let renamed = substituteTypespecExprRaw(constraint, map: renameMap, selfType: type)
                    return resolveConstraintForMatch(renamed, selfType: type, assocMap: assocMap)
                }
                let reqConstraint = reqTP.constraint.map {
                    resolveConstraintForMatch($0, selfType: type, assocMap: assocMap)
                }
                switch (reqConstraint, implConstraint) {
                case (nil, nil):
                    break
                case (let expected?, let actual?):
                    let expectedKey = canonicalConstraintKey(expected, ctx: ctx)
                    let actualKey = canonicalConstraintKey(actual, ctx: ctx)
                    guard expectedKey == actualKey else {
                        throw LilaCompileError.conformanceViolation(
                            type: type.descriptionName,
                            typespec: typespecDisplay,
                            reason: "type parameter \(index + 1) of \(display) has bound '\(actual.descriptionName)', expected '\(expected.descriptionName)'"
                        )
                    }
                case (let expected?, nil):
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "type parameter \(index + 1) of \(display) must declare bound '\(expected.descriptionName)'"
                    )
                case (nil, let actual?):
                    throw LilaCompileError.conformanceViolation(
                        type: type.descriptionName,
                        typespec: typespecDisplay,
                        reason: "type parameter \(index + 1) of \(display) must be unconstrained, found bound '\(actual.descriptionName)'"
                    )
                }
                return LilaTypeParam(name: reqTP.name, constraint: reqConstraint, kind: .type, allowsLocal: implTP.allowsLocal)
            case .comptimeValue(let t):
                return LilaTypeParam(
                    name: reqTP.name,
                    kind: .comptimeValue(resolveMatchType(substituteTypeRaw(t, map: renameMap, selfType: type), selfType: type, assocMap: assocMap))
                )
            case .comptimeFunction(let t):
                return LilaTypeParam(
                    name: reqTP.name,
                    kind: .comptimeFunction(resolveMatchType(substituteTypeRaw(t, map: renameMap, selfType: type), selfType: type, assocMap: assocMap))
                )
            }
        }

        let renamedParams = implementation.params.map { param in
            LilaParam(
                name: param.name,
                type: resolveMatchType(
                    substituteTypeRaw(param.type, map: renameMap, selfType: type),
                    selfType: type,
                    assocMap: assocMap
                ),
                isTake: param.isTake,
                isComptime: param.isComptime,
                isMutable: param.isMutable,
                defaultValue: param.defaultValue,
                isGenericTake: param.isGenericTake
            )
        }
        let renamedReturn = resolveMatchType(
            substituteTypeRaw(implementation.returnType, map: renameMap, selfType: type),
            selfType: type,
            assocMap: assocMap
        )
        return LilaObjectMethod(
            annotations: implementation.annotations,
            visibility: implementation.visibility,
            receiverKind: implementation.receiverKind,
            name: implementation.name,
            params: renamedParams,
            returnType: renamedReturn,
            isSingleExprBody: implementation.isSingleExprBody,
            body: implementation.body,
            whereDecls: implementation.whereDecls,
            docComment: implementation.docComment,
            isStatic: implementation.isStatic,
            isStaticConstant: implementation.isStaticConstant,
            typeParams: renamedTypeParams
        )
    }

    private static func resolveMatchType(
        _ type: LilaType,
        selfType: LilaType,
        assocMap: [String: LilaType]
    ) -> LilaType {
        resolveAssocWithMap(type, selfType: selfType, assocMap: assocMap)
    }

    private static func resolveConstraintForMatch(
        _ expr: LilaTypespecExpr,
        selfType: LilaType,
        assocMap: [String: LilaType]
    ) -> LilaTypespecExpr {
        resolveAssociatedTypes(inTypespecExpr: expr, selfType: selfType, assocMap: assocMap)
    }

    static func canonicalConstraintKey(
        _ expr: LilaTypespecExpr,
        ctx: CheckContext,
        visited: Set<String> = []
    ) -> String {
        ctx.program.typeQueryMemo.canonicalConstraintKey(expr: expr, visited: visited, ctx: ctx) {
            let env = ctx.program.env
            switch expr {
            case .named(let name, let args):
                let argKey = args.map { mangleType($0) }.joined(separator: ",")
                if !visited.contains(name),
                   let def = env.lookupTypespec(name),
                   let body = def.body {
                    let map = typeParamSubstitutionMap(def.typeParams, args: args)
                    let subBody = substituteTypespecExprRaw(body, map: map, selfType: nil)
                    var next = visited
                    next.insert(name)
                    return canonicalConstraintKey(subBody, ctx: ctx, visited: next)
                }
                return "named:\(name)<\(argKey)>"

            case .intersection(let lhs, let rhs):
                var parts: [String] = []
                collectCanonicalConstraints(lhs, ctx: ctx, visited: visited, into: &parts)
                collectCanonicalConstraints(rhs, ctx: ctx, visited: visited, into: &parts)
                return "&[" + Set(parts).sorted().joined(separator: ",") + "]"

            case .union(let lhs, let rhs):
                var parts: [String] = []
                collectCanonicalConstraints(lhs, ctx: ctx, visited: visited, into: &parts)
                collectCanonicalConstraints(rhs, ctx: ctx, visited: visited, into: &parts)
                return "|[" + Set(parts).sorted().joined(separator: ",") + "]"

            case .callable(let tier, let annotations, let params, let returnType):
                let effectKey: String
                if let constraint = annotations.typespecEffectConstraint {
                    effectKey = String(constraint.effects.rawValue)
                } else {
                    effectKey = "agnostic"
                }
                let paramsKey = params.map { "\($0.isTake ? "take " : "")\(mangleType($0.type))" }
                    .joined(separator: ",")
                return "callable:\(tier.rank):\(effectKey):(\(paramsKey))->\(mangleType(returnType))"

            case .behavioral(let members):
                let memberKeys = members.map { canonicalTypespecMemberKey($0, ctx: ctx, visited: visited) }.sorted()
                return "object{\(memberKeys.joined(separator: ";"))}"
            }
        }
    }

    private static func collectCanonicalConstraints(
        _ expr: LilaTypespecExpr,
        ctx: CheckContext,
        visited: Set<String>,
        into parts: inout [String]
    ) {
        switch expr {
        case .intersection(let lhs, let rhs):
            collectCanonicalConstraints(lhs, ctx: ctx, visited: visited, into: &parts)
            collectCanonicalConstraints(rhs, ctx: ctx, visited: visited, into: &parts)
        default:
            parts.append(canonicalConstraintKey(expr, ctx: ctx, visited: visited))
        }
    }

    private static func annotationContractKey(_ annotations: LilaAnnotations) -> String {
        let effectKey: String
        if let constraint = annotations.typespecEffectConstraint {
            effectKey = String(constraint.effects.rawValue)
        } else {
            effectKey = "agnostic"
        }
        let lifetimeKey = (annotations.lifetime ?? [])
            .map(\.description)
            .sorted()
            .joined(separator: ",")
        return "\(effectKey)/\(annotations.adaptsEffects ? "adapts" : "fixed")/\(lifetimeKey)"
    }

    private static func canonicalTypespecMemberKey(
        _ member: LilaTypespecMember,
        ctx: CheckContext,
        visited: Set<String>
    ) -> String {
        func renamedMethodTypeParams(_ typeParams: [LilaTypeParam]) -> (
            params: [LilaTypeParam],
            map: [String: LilaType]
        ) {
            var map: [String: LilaType] = [:]
            for (index, tp) in typeParams.enumerated() {
                map[tp.name] = .custom("__P\(index)")
            }
            let renamed = substituteMethodRequirementTypeParams(typeParams, map: map, selfType: nil)
            return (renamed, map)
        }
        switch member {
        case .associatedType(let name, let constraint):
            let c = constraint.map { canonicalConstraintKey($0, ctx: ctx, visited: visited) } ?? "-"
            return "assoc:\(name):\(c)"
        case .field(let isMutable, let name, let type):
            return "field:\(isMutable ? "var" : "let"):\(name):\(mangleType(type))"
        case .method(let annotations, let isMutating, let isConsuming, let name, let typeParams, let params, let ret, _):
            let (renamedTPs, map) = renamedMethodTypeParams(typeParams)
            let tpKey = renamedTPs.map { tp in
                switch tp.kind {
                case .type:
                    let c = tp.constraint.map { canonicalConstraintKey($0, ctx: ctx, visited: visited) } ?? "-"
                    return "\(tp.allowsLocal ? "local?" : ""):\(c)"
                case .comptimeValue(let t):
                    return "comptime:\(mangleType(t))"
                case .comptimeFunction(let t):
                    return "comptimeFn:\(mangleType(t))"
                }
            }.joined(separator: ",")
            let paramsKey = params.map { param in
                let t = substituteTypeRaw(param.type, map: map, selfType: nil)
                return "\(param.isTake ? "take " : "")\(param.isMutable ? "var " : "")\(param.isComptime ? "comptime " : "")\(mangleType(t))"
            }.joined(separator: ",")
            let retKey = mangleType(substituteTypeRaw(ret, map: map, selfType: nil))
            return "method:\(annotationContractKey(annotations)):\(isMutating ? "mut" : "ro"):\(isConsuming ? "take" : "borrow"):\(name)<\(tpKey)>(\(paramsKey))->\(retKey)"
        case .operatorReq(let annotations, let op, let params, let ret, _):
            let paramsKey = params.map { "\($0.isTake ? "take " : "")\(mangleType($0.type))" }.joined(separator: ",")
            return "op:\(annotationContractKey(annotations)):\(op.rawValue):(\(paramsKey))->\(mangleType(ret))"
        case .staticConstant(let name, let type):
            return "staticLet:\(name):\(mangleType(type))"
        case .staticMethod(let annotations, let name, let typeParams, let params, let ret, _):
            let (renamedTPs, map) = renamedMethodTypeParams(typeParams)
            let tpKey = renamedTPs.map { tp in
                switch tp.kind {
                case .type:
                    let c = tp.constraint.map { canonicalConstraintKey($0, ctx: ctx, visited: visited) } ?? "-"
                    return "\(tp.allowsLocal ? "local?" : ""):\(c)"
                case .comptimeValue(let t):
                    return "comptime:\(mangleType(t))"
                case .comptimeFunction(let t):
                    return "comptimeFn:\(mangleType(t))"
                }
            }.joined(separator: ",")
            let paramsKey = params.map { param in
                let t = substituteTypeRaw(param.type, map: map, selfType: nil)
                return "\(param.isTake ? "take " : "")\(param.isMutable ? "var " : "")\(param.isComptime ? "comptime " : "")\(mangleType(t))"
            }.joined(separator: ",")
            let retKey = mangleType(substituteTypeRaw(ret, map: map, selfType: nil))
            return "staticFn:\(annotationContractKey(annotations)):\(name)<\(tpKey)>(\(paramsKey))->\(retKey)"
        }
    }
}
