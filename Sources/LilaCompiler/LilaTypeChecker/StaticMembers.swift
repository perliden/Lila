// StaticMembers.swift
//
// Type-scoped constants and receiverless functions. Static functions use the
// ordinary free-function checking, calling, and lowering pipelines under a
// deterministic synthetic canonical name.

import Foundation

extension LilaTypeChecker {
    static func staticFunctionCanonicalName(ownerCallGraphID: String, member: String) -> String {
        "__LilaStaticFn_\(ownerCallGraphID)_\(member)"
    }

    static func staticConstantCanonicalName(ownerCallGraphID: String, member: String) -> String {
        "__LilaStaticConst_\(ownerCallGraphID)_\(member)"
    }

    /// Registers static-function signatures as ordinary functions in the owner's
    /// scope so normal call checking, inference, and monomorphization apply.
    static func registerStaticFunctionSignatures(
        ownerCallGraphID: String,
        ownerName: String,
        ownerTypeParams: [LilaTypeParam],
        methods: [String: LilaObjectMethod],
        scopeIndex: Int,
        ctx: inout CheckContext
    ) {
        for (_, method) in methods.sorted(by: { $0.key < $1.key }) where !method.isStaticConstant {
            let canonical = staticFunctionCanonicalName(ownerCallGraphID: ownerCallGraphID, member: method.name)
            let ownerType: LilaType = ownerTypeParams.isEmpty
                ? .custom(ownerName)
                : .generic(name: ownerName, args: ownerTypeParams.map { .custom($0.name) })
            let sig = CheckedFunctionSig(
                annotations: method.annotations,
                isComptime: false,
                canonicalName: canonical,
                callGraphID: canonical,
                typeParams: ownerTypeParams + method.typeParams,
                params: method.params,
                returnType: method.returnType,
                isSingleExprBody: method.isSingleExprBody,
                rawBody: method.body,
                rawWhereDecls: method.whereDecls,
                comptimeBody: nil,
                definingScopeDepth: scopeIndex,
                staticOwnerName: ownerName,
                staticOwnerType: ownerType
            )
            ctx.program.env.scopes[scopeIndex].functions[canonical] = sig
        }
    }

    struct StaticOwnerRef {
        let baseName: String
        let baseCanonical: String
        let baseTypeParams: [LilaTypeParam]
        let baseObject: CheckedObjectDef?
        let baseUnion: CheckedUnionDef?
        let concreteObject: CheckedObjectDef?
        let concreteUnion: CheckedUnionDef?
        let explicitTypeArgs: [LilaType]?
        let preboundTypeArgs: [String: LilaType]
        let hasConcreteInstantiation: Bool
        let ownerType: LilaType?

        var constantOwnerCanonical: String {
            if hasConcreteInstantiation {
                if let concreteObject { return concreteObject.callGraphID }
                if let concreteUnion { return concreteUnion.callGraphID }
            }
            return baseCanonical
        }

        var staticMethods: [String: LilaObjectMethod] {
            if let concreteObject { return concreteObject.staticMethods }
            if let concreteUnion { return concreteUnion.staticMethods }
            if let baseObject { return baseObject.staticMethods }
            if let baseUnion { return baseUnion.staticMethods }
            return [:]
        }
    }

    struct ResolvedStaticMember {
        let method: LilaObjectMethod
        let functionCanonical: String
        let constantCanonical: String
        let defaultExplicitTypeArgs: [LilaType]?
    }

    /// Resolves a type-qualified expression target (`Type` or `Type<Args>`) to its
    /// base declaration and, when concrete type arguments were supplied, the
    /// corresponding instantiated declaration.
    static func resolveStaticOwner(
        _ targetExpr: LilaExpr,
        rawTypeArgs: [LilaType]? = nil,
        ctx: inout CheckContext
    ) throws -> StaticOwnerRef? {
        guard case .variable(let rawName) = targetExpr else { return nil }
        var effectiveName = rawName
        var effectiveRawTypeArgs = rawTypeArgs
        if rawName == "Self" {
            guard let selfType = ctx.callable.selfType else { return nil }
            if case .custom(let name) = selfType {
                effectiveName = name
            } else if case .generic(let base, let args) = selfType {
                effectiveName = base
                if effectiveRawTypeArgs == nil {
                    effectiveRawTypeArgs = args
                }
            } else {
                return nil
            }
        } else {
            guard ctx.program.env.lookupVariable(rawName) == nil else { return nil }
        }
        let baseObject = ctx.program.env.lookupObject(effectiveName)
        let baseUnion = baseObject == nil ? ctx.program.env.lookupUnion(effectiveName) : nil
        let baseStruct = (baseObject == nil && baseUnion == nil) ? ctx.program.env.lookupStruct(effectiveName) : nil
        let baseNewtype = (baseObject == nil && baseUnion == nil && baseStruct == nil) ? ctx.program.env.lookupNewtype(effectiveName) : nil
        guard baseObject != nil || baseUnion != nil || baseStruct != nil || baseNewtype != nil else { return nil }
        let typeParams = baseObject?.typeParams ?? baseUnion?.typeParams ?? baseStruct?.typeParams ?? []
        let resolvedArgs: [LilaType]? = try effectiveRawTypeArgs.map { args in
            try args.map { raw in
                let resolved = try ctx.program.env.resolveGenericArg(
                    raw,
                    activeTypeParams: ctx.callable.activeTypeParams
                )
                let selfResolved = try resolveSelfTypeIfValid(resolved, ctx: ctx)
                return try resolveAssociatedType(selfResolved, ctx: ctx)
            }
        }
        if let args = resolvedArgs, args.count != typeParams.count {
            throw LilaCompileError.genericArgumentCountMismatch(
                name: rawName,
                expected: typeParams.count,
                actual: args.count
            )
        }
        var prebound: [String: LilaType] = [:]
        if let args = resolvedArgs {
            for (tp, arg) in zip(typeParams, args) {
                prebound[tp.name] = arg
            }
        }
        var concreteObject = baseObject
        var concreteUnion = baseUnion
        var hasConcrete = false
        if let args = resolvedArgs, !typeParams.isEmpty {
            let argsConcrete = args.allSatisfy { isConcreteType($0, ctx: ctx) }
            if let baseObject {
                let concreteType = LilaType.generic(name: baseObject.name, args: args)
                if argsConcrete {
                    try ensureTypeReady(concreteType, ctx: &ctx)
                    let mangled = mangleType(concreteType)
                    if let instantiated = ctx.program.env.lookupObject(mangled) {
                        concreteObject = instantiated
                        hasConcrete = true
                    }
                }
            } else if let baseUnion {
                let concreteType = LilaType.generic(name: baseUnion.name, args: args)
                if argsConcrete {
                    try ensureTypeReady(concreteType, ctx: &ctx)
                    let mangled = mangleType(concreteType)
                    if let instantiated = ctx.program.env.lookupUnion(mangled) {
                        concreteUnion = instantiated
                        hasConcrete = true
                    }
                }
            }
        }
        let ownerType: LilaType
        if let args = resolvedArgs, !args.isEmpty {
            ownerType = .generic(name: effectiveName, args: args)
        } else {
            ownerType = .custom(effectiveName)
        }
        return StaticOwnerRef(
            baseName: effectiveName,
            baseCanonical: baseObject?.name ?? baseUnion?.name ?? effectiveName,
            baseTypeParams: typeParams,
            baseObject: baseObject,
            baseUnion: baseUnion,
            concreteObject: concreteObject,
            concreteUnion: concreteUnion,
            explicitTypeArgs: resolvedArgs,
            preboundTypeArgs: prebound,
            hasConcreteInstantiation: hasConcrete,
            ownerType: ownerType
        )
    }

    static func staticMember(
        _ member: String,
        in owner: StaticOwnerRef,
        ctx: CheckContext
    ) throws -> ResolvedStaticMember? {
        let baseMethods = owner.baseObject?.staticMethods ?? owner.baseUnion?.staticMethods ?? [:]
        guard let baseMethod = baseMethods[member] else {
            guard let ownerType = owner.ownerType,
                  let defaultMethod = try inheritedDefaultStaticMethod(named: member, on: ownerType, ctx: ctx) else {
                return nil
            }
            let method = LilaObjectMethod(
                annotations: defaultMethod.annotations,
                visibility: .public,
                name: member,
                params: defaultMethod.params,
                returnType: defaultMethod.returnType,
                body: [],
                isStatic: true,
                typeParams: defaultMethod.methodTypeParams
            )
            return ResolvedStaticMember(
                method: method,
                functionCanonical: defaultMethod.helperName,
                constantCanonical: staticConstantCanonicalName(
                    ownerCallGraphID: owner.constantOwnerCanonical,
                    member: member
                ),
                defaultExplicitTypeArgs: defaultMethod.helperTypeArgs
            )
        }
        let concreteMethods = owner.hasConcreteInstantiation
            ? (owner.concreteObject?.staticMethods ?? owner.concreteUnion?.staticMethods ?? [:])
            : [:]
        let chosen: LilaObjectMethod
        if let concrete = concreteMethods[member] {
            chosen = concrete
        } else if !owner.preboundTypeArgs.isEmpty {
            chosen = try substituteStaticMemberMetadata(
                baseMethod,
                map: owner.preboundTypeArgs,
                ctx: ctx
            )
        } else {
            chosen = baseMethod
        }
        return ResolvedStaticMember(
            method: chosen,
            functionCanonical: staticFunctionCanonicalName(
                ownerCallGraphID: owner.baseCanonical,
                member: member
            ),
            constantCanonical: staticConstantCanonicalName(
                ownerCallGraphID: owner.constantOwnerCanonical,
                member: member
            ),
            defaultExplicitTypeArgs: nil
        )
    }

    private static func substituteStaticMemberMetadata(
        _ method: LilaObjectMethod,
        map: [String: LilaType],
        ctx: CheckContext
    ) throws -> LilaObjectMethod {
        let params = try method.params.map { param in
            LilaParam(
                name: param.name,
                type: try substituteType(param.type, map: map, selfType: nil, ctx: ctx),
                isTake: param.isTake,
                isComptime: param.isComptime,
                isMutable: param.isMutable,
                defaultValue: try param.defaultValue.map {
                    try substituteExpr($0, map: map, selfType: nil, ctx: ctx)
                },
                isGenericTake: param.isGenericTake
            )
        }
        let returnType = try substituteType(method.returnType, map: map, selfType: nil, ctx: ctx)
        return LilaObjectMethod(
            annotations: method.annotations,
            visibility: method.visibility,
            isMutating: method.isMutating,
            isConsuming: method.isConsuming,
            name: method.name,
            params: params,
            returnType: returnType,
            isSingleExprBody: method.isSingleExprBody,
            body: method.body,
            whereDecls: method.whereDecls,
            docComment: method.docComment,
            isStatic: method.isStatic,
            isStaticConstant: method.isStaticConstant,
            typeParams: method.typeParams
        )
    }

    static func requireStaticMemberAccess(
        _ method: LilaObjectMethod,
        owner: StaticOwnerRef,
        ctx: CheckContext
    ) throws {
        guard method.visibility == .private else { return }
        if let current = ctx.callable.objectType {
            if current == owner.baseName
                || current.hasPrefix("\(owner.baseName)__mono<")
                || current.hasPrefix("\(owner.baseName)$") {
                return
            }
        }
        if canAccessPrivateMember(of: owner.baseName, ctx: ctx) { return }
        throw LilaCompileError.inaccessibleMember(type: owner.baseName, member: method.name)
    }

    static func requireStaticConstantOwnerResolved(
        owner: StaticOwnerRef,
        ctx: CheckContext
    ) throws {
        guard !owner.baseTypeParams.isEmpty, owner.explicitTypeArgs == nil else { return }
        let paramName = owner.baseTypeParams[0].name
        throw LilaCompileError.cannotInferTypeArgument(
            param: paramName,
            target: owner.baseName
        )
    }

    static func checkQualifiedGenericCallExpr(
        typeName: String,
        rawOwnerTypeArgs: [LilaType],
        method: String,
        rawMethodTypeArgs: [LilaType],
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let resolvedMethodTypeArgs = try rawMethodTypeArgs.map {
            try resolveCallGenericArg($0, ctx: &ctx)
        }
        guard let staticOwner = try resolveStaticOwner(
            .variable(typeName),
            rawTypeArgs: rawOwnerTypeArgs,
            ctx: &ctx
        ), let memberRes = try staticMember(method, in: staticOwner, ctx: ctx) else {
            throw LilaCompileError.undefinedType(typeName)
        }
        try requireStaticMemberAccess(memberRes.method, owner: staticOwner, ctx: ctx)
        guard !memberRes.method.isStaticConstant else {
            throw LilaCompileError.undefinedMember(type: typeName, member: method)
        }
        return try checkResolvedStaticFunctionCall(
            member: memberRes,
            owner: staticOwner,
            args: args,
            expectedType: expectedType,
            tryErrorHint: tryErrorHint,
            explicitTypeArgs: resolvedMethodTypeArgs,
            ctx: &ctx
        )
    }

    static func checkResolvedStaticFunctionCall(
        member: ResolvedStaticMember,
        owner: StaticOwnerRef,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType?,
        explicitTypeArgs: [LilaType]? = nil,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let effectiveExplicit = explicitTypeArgs ?? member.defaultExplicitTypeArgs
        let prebound: [String: LilaType]
        if effectiveExplicit == nil {
            prebound = owner.preboundTypeArgs
        } else if member.defaultExplicitTypeArgs != nil {
            prebound = [:]
        } else {
            prebound = owner.preboundTypeArgs
        }
        let callExplicit: [LilaType]?
        let callPrebound: [String: LilaType]
        if let defaultHelperArgs = member.defaultExplicitTypeArgs {
            let displayName = "\(owner.baseName).\(member.method.name)"
            let methodTypeArgs: [LilaType]
            if !member.method.typeParams.isEmpty {
                let prep = try prepareAbstractGenericMethodCall(
                    method: member.method,
                    methodName: member.method.name,
                    args: args,
                    expectedType: expectedType,
                    ownerType: owner.ownerType ?? .custom(owner.baseName),
                    displayName: displayName,
                    explicitTypeArgs: explicitTypeArgs,
                    ctx: &ctx
                )
                methodTypeArgs = prep.abstractTypeArgs ?? []
            } else {
                if let explicit = explicitTypeArgs, !explicit.isEmpty {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: displayName,
                        expected: 0,
                        actual: explicit.count
                    )
                }
                methodTypeArgs = []
            }
            let (expr, type) = try checkCall(
                name: member.functionCanonical,
                explicitTypeArgs: defaultHelperArgs + methodTypeArgs,
                args: args,
                expectedType: expectedType,
                tryErrorHint: tryErrorHint,
                preboundTypeArgs: [:],
                ctx: &ctx
            )
            if case .call(let monoName, _) = expr {
                try verifySpecializedStaticFunctionExplicitContracts(
                    specializedFunctionName: monoName,
                    originalMethodName: member.method.name,
                    methodTypeParamCount: member.method.typeParams.count,
                    ownerType: owner.ownerType,
                    ctx: ctx
                )
            }
            return (expr, type, nil)
        }
        if explicitTypeArgs != nil, member.defaultExplicitTypeArgs == nil {
            // Explicit `<...>` on `Type.method<...>` binds the method's own
            // generic parameters; owner type parameters come from `Owner<...>`
            // or are inferred from the method signature.
            let methodTypeParams = member.method.typeParams
            let displayName = "\(owner.baseName).\(member.method.name)"
            guard let explicit = explicitTypeArgs, explicit.count <= methodTypeParams.count else {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: displayName,
                    expected: methodTypeParams.count,
                    actual: explicitTypeArgs?.count ?? 0
                )
            }
            var bound = owner.preboundTypeArgs
            for (tp, arg) in zip(methodTypeParams, explicit) {
                bound[tp.name] = arg
            }
            callExplicit = nil
            callPrebound = bound
        } else if let effectiveExplicit {
            callExplicit = effectiveExplicit
            callPrebound = prebound
        } else {
            callExplicit = nil
            callPrebound = prebound
        }
        let (expr, type) = try checkCall(
            name: member.functionCanonical,
            explicitTypeArgs: callExplicit,
            args: args,
            expectedType: expectedType,
            tryErrorHint: tryErrorHint,
            preboundTypeArgs: callPrebound,
            ctx: &ctx
        )
        if case .call(let monoName, _) = expr {
            try verifySpecializedStaticFunctionExplicitContracts(
                specializedFunctionName: monoName,
                originalMethodName: member.method.name,
                methodTypeParamCount: member.method.typeParams.count,
                ownerType: owner.ownerType,
                ctx: ctx
            )
        }
        return (expr, type, nil)
    }

    static func checkResolvedStaticFunctionValue(
        member: ResolvedStaticMember,
        owner: StaticOwnerRef,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        guard let sig = ctx.program.env.lookupFunctionByCanonical(member.functionCanonical) else {
            throw LilaCompileError.undefinedFunction(member.functionCanonical)
        }
        if sig.typeParams.isEmpty {
            return try checkExprFull(
                .functionRef(member.functionCanonical),
                expectedType: expectedType,
                ctx: &ctx
            )
        }
        if let explicit = member.defaultExplicitTypeArgs {
            let (monoName, fnType) = try specializeFunctionValue(
                sig: sig,
                typeArgs: explicit,
                callName: member.functionCanonical,
                ctx: &ctx
            )
            return (.functionRef(monoName), fnType, nil)
        }
        var bindings: [String: LilaType] = [:]
        for tp in sig.typeParams {
            if let bound = owner.preboundTypeArgs[tp.name] {
                bindings[tp.name] = bound
            }
        }
        let unbound = sig.typeParams.filter { bindings[$0.name] == nil }
        if !unbound.isEmpty {
            let subParams = try sig.params.map { param in
                LilaParam(
                    name: param.name,
                    type: try substituteType(
                        param.type,
                        map: owner.preboundTypeArgs,
                        selfType: nil,
                        ctx: ctx
                    ),
                    isTake: param.isTake,
                    isComptime: param.isComptime,
                    isMutable: param.isMutable,
                    defaultValue: try param.defaultValue.map {
                        try substituteExpr($0, map: owner.preboundTypeArgs, selfType: nil, ctx: ctx)
                    },
                    isGenericTake: param.isGenericTake
                )
            }
            let subRet = try substituteType(
                sig.returnType,
                map: owner.preboundTypeArgs,
                selfType: nil,
                ctx: ctx
            )
            let remainingSig = CheckedFunctionSig(
                annotations: sig.annotations,
                isComptime: sig.isComptime,
                canonicalName: sig.canonicalName,
                callGraphID: sig.callGraphID,
                typeParams: unbound,
                params: subParams,
                returnType: subRet,
                rawBody: sig.rawBody,
                definingScopeDepth: sig.definingScopeDepth
            )
            guard let exp = expectedType?.pointeeType ?? expectedType,
                  let expSig = exp.functionSignature,
                  let matched = matchFunctionValueType(
                      sig: remainingSig,
                      expParams: expSig.params,
                      expRet: expSig.returnType,
                      ctx: ctx
                  ) else {
                throw LilaCompileError.typeMismatch(
                    expected: "non-generic function",
                    actual: "generic function '\(member.functionCanonical)'"
                )
            }
            for (name, type) in matched where bindings[name] == nil {
                bindings[name] = type
            }
        }
        let typeArgs = try sig.typeParams.map { tp -> LilaType in
            guard let bound = bindings[tp.name] else {
                throw LilaCompileError.cannotInferTypeArgument(
                    param: tp.name,
                    target: member.functionCanonical
                )
            }
            return bound
        }
        let (monoName, fnType) = try specializeFunctionValue(
            sig: sig,
            typeArgs: typeArgs,
            callName: member.functionCanonical,
            ctx: &ctx
        )
        return (.functionRef(monoName), fnType, nil)
    }

    /// Rewrites an abstract type-qualified static access after generic type
    /// substitution into ordinary concrete type-qualified syntax, which the
    /// normal checker resolves against the concrete owner.
    static func concreteStaticAccessSyntax(
        concreteType: LilaType,
        member: String,
        isCall: Bool,
        callArgs: [LilaCallArg]?,
        ctx: CheckContext
    ) -> LilaExpr? {
        if !isCall, let numeric = substitutedNumericConstant(type: concreteType, member: member) {
            return numeric
        }
        switch concreteType {
        case .custom(let name):
            guard let object = ctx.program.env.lookupObject(name),
                  object.typeParams.isEmpty else {
                if let union = ctx.program.env.lookupUnion(name), union.typeParams.isEmpty {
                    return isCall
                        ? .methodCall(target: .variable(name), method: member, args: callArgs ?? [])
                        : .memberAccess(target: .variable(name), member: member)
                }
                return nil
            }
            return isCall
                ? .methodCall(target: .variable(name), method: member, args: callArgs ?? [])
                : .memberAccess(target: .variable(name), member: member)
        case .generic(let base, let typeArgs):
            guard ctx.program.env.lookupObject(base) != nil
                || ctx.program.env.lookupUnion(base) != nil else {
                return nil
            }
            return .qualifiedVariant(
                typeName: base,
                typeArgs: typeArgs,
                variant: member,
                args: isCall ? (callArgs ?? []) : nil
            )
        default:
            return nil
        }
    }
}

extension LilaTypeChecker {
    /// Checks and validates a type constant initializer once at its declaration.
    /// Supported initializers fold to literal/operator/constructor trees; the
    /// lowered constant is stored in a single global rather than re-evaluated at
    /// each read site.
    static func checkStaticConstant(
        method: LilaObjectMethod,
        ownerName: String,
        typeIsPure: Bool = false,
        ctx: inout CheckContext
    ) throws -> LilaExpr {
        guard method.isStaticConstant,
              method.params.isEmpty,
              method.body.count == 1,
              case .returnStmt(let initializer?) = method.body[0] else {
            throw LilaCompileError.comptimeUnsupportedOperation(
                "static constant '\(method.name)' requires a compile-time initializer expression"
            )
        }
        return try ctx.withSavedState { ctx -> LilaExpr in
            ctx.resetStatementWhereState()
            ctx.callable.key = "staticConst:\(ownerName).\(method.name)"
            ctx.callable.isInsideSyncContext = false
            ctx.callable.syncObjectName = nil
            ctx.callable.returnType = method.returnType
            ctx.callable.objectType = ownerName
            ctx.callable.selfType = nil
            ctx.callable.selfMode = nil
            ctx.callable.enclosingLocalSelfContext = false
            ctx.callable.currentMethodVisibility = method.visibility
            ctx.flow.resetForCallable()
            ctx.lastExprProvenance = .empty
            ctx.callable.isInStructDeinit = false
            ctx.callable.isInComptimeContext = false
            ctx.callable.isInComptimeBlockOrExpr = false
            ctx.callable.allowImmediateCompileError = false
            ctx.callable.allowedEffects = typeIsPure ? .pure : .unannotatedDefault
            ctx.callable.callerEffectsForReflect = ctx.callable.allowedEffects
            ctx.callable.usedEffects = .pure
            ctx.callable.invokedEffectAgnosticRequirement = false
            ctx.callable.violatesPurity = false
            ctx.callable.abstractTypespecMethodCalls = []
            let (checked, _) = try checkExpr(initializer, expectedType: method.returnType, ctx: &ctx)
            let activeTypeParams = Set(ctx.callable.activeTypeParams.keys)
            guard isStaticLiteralExpression(
                checked,
                env: ctx.program.env,
                activeTypeParams: activeTypeParams
            ) else {
                throw LilaCompileError.comptimeUnsupportedOperation(
                    "static constant '\(method.name)' initializer is not a compile-time literal expression"
                )
            }
            return checked
        }
    }

    private static func isStaticLiteralExpression(
        _ expr: LilaExpr,
        env: LilaTypeEnv,
        activeTypeParams: Set<String> = []
    ) -> Bool {
        switch expr {
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .string, .boolean:
            return true
        case .numericConvert(_, let inner), .unary(_, let inner):
            return isStaticLiteralExpression(inner, env: env, activeTypeParams: activeTypeParams)
        case .binary(_, let lhs, let rhs):
            return isStaticLiteralExpression(lhs, env: env, activeTypeParams: activeTypeParams)
                && isStaticLiteralExpression(rhs, env: env, activeTypeParams: activeTypeParams)
        case .constructUnion(_, _, let args):
            return args.allSatisfy {
                isStaticLiteralExpression($0.expr, env: env, activeTypeParams: activeTypeParams)
            }
        case .constructObjectDirect(_, let fields):
            return fields.allSatisfy {
                isStaticLiteralExpression($0.expr, env: env, activeTypeParams: activeTypeParams)
            }
        case .constructBuffer(let elements, _):
            return elements.allSatisfy {
                isStaticLiteralExpression($0, env: env, activeTypeParams: activeTypeParams)
            }
        case .tupleLiteral(let elements):
            return elements.allSatisfy {
                isStaticLiteralExpression($0, env: env, activeTypeParams: activeTypeParams)
            }
        case .call(let name, let args):
            // Constructor calls are folded by the caller into direct construction
            // when possible; permit only known type constructors here.
            return env.lookupObject(name) != nil && args.allSatisfy {
                isStaticLiteralExpression($0.expr, env: env, activeTypeParams: activeTypeParams)
            }
        case .intrinsicCall(let name, _, let args) where name == "__lilaNumericConstant":
            return args.count == 1 && { if case .string = args[0] { return true }; return false }()
        case .memberAccess(.variable(let typeName), _):
            return activeTypeParams.contains(typeName)
                || env.lookupObject(typeName) != nil
                || env.lookupUnion(typeName) != nil
        default:
            return false
        }
    }
}

extension LilaTypeChecker {
    struct NumericConstantValue {
        let expr: LilaExpr
        let type: LilaType
    }

    static func builtInNumericConstant(typeName: String, member: String) -> NumericConstantValue? {
        let canonical: String
        switch typeName {
        case "Int": canonical = "Int64"
        case "Float": canonical = "Float64"
        default: canonical = typeName
        }
        func signed(_ kind: String, _ value: Int64, _ type: LilaType) -> NumericConstantValue? {
            guard member == kind else { return nil }
            switch type {
            case .int8: return NumericConstantValue(expr: .int8(Int8(truncatingIfNeeded: value)), type: type)
            case .int16: return NumericConstantValue(expr: .int16(Int16(truncatingIfNeeded: value)), type: type)
            case .int32: return NumericConstantValue(expr: .int32(Int32(truncatingIfNeeded: value)), type: type)
            case .int64: return NumericConstantValue(expr: .int64(value), type: type)
            default: return nil
            }
        }
        switch canonical {
        case "Int8":
            if let v = signed("min", Int64(Int8.min), .int8) ?? signed("max", Int64(Int8.max), .int8) { return v }
            if member == "zero" { return NumericConstantValue(expr: .int8(0), type: .int8) }
            if member == "one" { return NumericConstantValue(expr: .int8(1), type: .int8) }
            if member == "bitWidth" { return NumericConstantValue(expr: .int64(8), type: .int64) }
        case "Int16":
            if let v = signed("min", Int64(Int16.min), .int16) ?? signed("max", Int64(Int16.max), .int16) { return v }
            if member == "zero" { return NumericConstantValue(expr: .int16(0), type: .int16) }
            if member == "one" { return NumericConstantValue(expr: .int16(1), type: .int16) }
            if member == "bitWidth" { return NumericConstantValue(expr: .int64(16), type: .int64) }
        case "Int32":
            if let v = signed("min", Int64(Int32.min), .int32) ?? signed("max", Int64(Int32.max), .int32) { return v }
            if member == "zero" { return NumericConstantValue(expr: .int32(0), type: .int32) }
            if member == "one" { return NumericConstantValue(expr: .int32(1), type: .int32) }
            if member == "bitWidth" { return NumericConstantValue(expr: .int64(32), type: .int64) }
        case "Int64":
            if member == "min" { return NumericConstantValue(expr: .int64(Int64.min), type: .int64) }
            if member == "max" { return NumericConstantValue(expr: .int64(Int64.max), type: .int64) }
            if member == "zero" { return NumericConstantValue(expr: .int64(0), type: .int64) }
            if member == "one" { return NumericConstantValue(expr: .int64(1), type: .int64) }
            if member == "bitWidth" { return NumericConstantValue(expr: .int64(64), type: .int64) }
        case "UInt8":
            if member == "max" { return NumericConstantValue(expr: .uint8(UInt8.max), type: .uint8) }
            if member == "zero" { return NumericConstantValue(expr: .uint8(0), type: .uint8) }
            if member == "one" { return NumericConstantValue(expr: .uint8(1), type: .uint8) }
            if member == "min" { return NumericConstantValue(expr: .uint8(0), type: .uint8) }
            if member == "bitWidth" { return NumericConstantValue(expr: .int64(8), type: .int64) }
        case "UInt16":
            if member == "max" { return NumericConstantValue(expr: .uint16(UInt16.max), type: .uint16) }
            if member == "zero" { return NumericConstantValue(expr: .uint16(0), type: .uint16) }
            if member == "one" { return NumericConstantValue(expr: .uint16(1), type: .uint16) }
            if member == "min" { return NumericConstantValue(expr: .uint16(0), type: .uint16) }
            if member == "bitWidth" { return NumericConstantValue(expr: .int64(16), type: .int64) }
        case "UInt32":
            if member == "max" { return NumericConstantValue(expr: .uint32(UInt32.max), type: .uint32) }
            if member == "zero" { return NumericConstantValue(expr: .uint32(0), type: .uint32) }
            if member == "one" { return NumericConstantValue(expr: .uint32(1), type: .uint32) }
            if member == "min" { return NumericConstantValue(expr: .uint32(0), type: .uint32) }
            if member == "bitWidth" { return NumericConstantValue(expr: .int64(32), type: .int64) }
        case "UInt64":
            if member == "max" { return NumericConstantValue(expr: .uint64(UInt64.max), type: .uint64) }
            if member == "zero" { return NumericConstantValue(expr: .uint64(0), type: .uint64) }
            if member == "one" { return NumericConstantValue(expr: .uint64(1), type: .uint64) }
            if member == "min" { return NumericConstantValue(expr: .uint64(0), type: .uint64) }
            if member == "bitWidth" { return NumericConstantValue(expr: .int64(64), type: .int64) }
        case "Float32":
            switch member {
            case "zero": return NumericConstantValue(expr: .float32(0), type: .float32)
            case "one": return NumericConstantValue(expr: .float32(1), type: .float32)
            case "min": return NumericConstantValue(expr: .float32(-Float32.greatestFiniteMagnitude), type: .float32)
            case "max": return NumericConstantValue(expr: .float32(Float32.greatestFiniteMagnitude), type: .float32)
            case "infinity": return NumericConstantValue(expr: .float32(.infinity), type: .float32)
            case "nan": return NumericConstantValue(expr: .float32(.nan), type: .float32)
            case "bitWidth": return NumericConstantValue(expr: .int64(32), type: .int64)
            default: return nil
            }
        case "Float64":
            switch member {
            case "zero": return NumericConstantValue(expr: .float64(0), type: .float64)
            case "one": return NumericConstantValue(expr: .float64(1), type: .float64)
            case "min": return NumericConstantValue(expr: .float64(-Double.greatestFiniteMagnitude), type: .float64)
            case "max": return NumericConstantValue(expr: .float64(Double.greatestFiniteMagnitude), type: .float64)
            case "infinity": return NumericConstantValue(expr: .float64(.infinity), type: .float64)
            case "nan": return NumericConstantValue(expr: .float64(.nan), type: .float64)
            case "bitWidth": return NumericConstantValue(expr: .int64(64), type: .int64)
            default: return nil
            }
        default: break
        }
        return nil
    }
}


extension LilaTypeChecker {
    static func abstractStaticMember(
        typeName: String,
        member: String,
        ctx: CheckContext
    ) -> LilaObjectMethod? {
        guard ctx.callable.activeTypeParams[typeName] != nil else { return nil }
        let caps = capabilities(for: .custom(typeName), ctx: ctx)
        return caps.staticMembers[member]
    }

    static func abstractNumericConstant(
        typeName: String,
        member: String,
        ctx: CheckContext
    ) -> NumericConstantValue? {
        guard ctx.callable.activeTypeParams[typeName] != nil else { return nil }
        let caps = capabilities(for: .custom(typeName), ctx: ctx)
        guard caps.isNumeric else { return nil }
        let allowed: Set<String>
        if caps.isFloat {
            allowed = ["zero", "one", "min", "max", "bitWidth", "infinity", "nan"]
        } else {
            allowed = ["zero", "one", "min", "max", "bitWidth"]
        }
        guard allowed.contains(member) else { return nil }
        let target: LilaType = .custom(typeName)
        let resultType: LilaType = member == "bitWidth" ? .int64 : target
        return NumericConstantValue(
            expr: .intrinsicCall(name: "__lilaNumericConstant", typeArgs: [target], args: [.string(member)]),
            type: resultType
        )
    }
}

extension LilaTypeChecker {
    /// Resolves `T.member` after a generic specialization substitutes `T`.
    static func substitutedNumericConstant(type: LilaType, member: String) -> LilaExpr? {
        let spelling: String
        switch type {
        case .int8: spelling = "Int8"
        case .int16: spelling = "Int16"
        case .int32: spelling = "Int32"
        case .int64: spelling = "Int64"
        case .uint8: spelling = "UInt8"
        case .uint16: spelling = "UInt16"
        case .uint32: spelling = "UInt32"
        case .uint64: spelling = "UInt64"
        case .float32: spelling = "Float32"
        case .float64: spelling = "Float64"
        case .custom(let name): spelling = name
        default: return nil
        }
        return builtInNumericConstant(typeName: spelling, member: member)?.expr
    }
}
