// CallChecking.swift
//
// Function call checking, stdlib intrinsic dispatch, generic function
// alias resolution, specialization, and IR call emission for LilaTypeChecker.

import Foundation

extension LilaTypeChecker {
    // MARK: Call / Constructor / Conversion Checking

    static func isCapturingClosureExpr(_ expr: LilaExpr, ctx: CheckContext) -> Bool {
        switch expr {
        case .loweredClosure(_, _, let caps, _, _, _):
            return !caps.isEmpty
        case .allocPointer(_, let inner), .convertPointer(_, let inner):
            return isCapturingClosureExpr(inner, ctx: ctx)
        case .variable(let varName):
            return ctx.program.env.lookupVariable(varName)?.isCapturingClosure == true
        default:
            return false
        }
    }

    static func resolveCallGenericArg(
        _ type: LilaType,
        ctx: inout CheckContext
    ) throws -> LilaType {
        if case .custom(let argName) = type,
           ctx.callable.activeTypeParams[argName] == nil,
           let gfa = ctx.program.env.lookupGenericFunctionAlias(argName) {
            guard gfa.aliasTypeParams.isEmpty else {
                throw LilaCompileError.invalidComptimeArgument(
                    param: argName,
                    expected: "a non-generic function",
                    actual: "generic function '\(argName)'"
                )
            }
            let (monoName, _) = try specializeFunctionValue(
                sig: gfa.targetFunction,
                typeArgs: gfa.targetTypeArgs,
                callName: argName,
                ctx: &ctx
            )
            return .constant(.function(monoName))
        }
        let r = try ctx.program.env.resolveGenericArg(type, activeTypeParams: ctx.callable.activeTypeParams)
        let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
        return try resolveAssociatedType(selfResolved, ctx: ctx)
    }

    static func makeSyntheticSig(
        for gfa: CheckedGenericFunctionAlias,
        ctx: CheckContext
    ) throws -> CheckedFunctionSig {
        var map: [String: LilaType] = [:]
        for (i, tp) in gfa.targetFunction.typeParams.enumerated() where i < gfa.targetTypeArgs.count {
            map[tp.name] = gfa.targetTypeArgs[i]
        }
        let subParams = try gfa.targetFunction.params.map {
            LilaParam(
                name: $0.name,
                type: try substituteType($0.type, map: map, selfType: nil, ctx: ctx),
                isTake: $0.isTake,
                isComptime: $0.isComptime,
                isMutable: $0.isMutable,
                defaultValue: try $0.defaultValue.map { try substituteExpr($0, map: map, selfType: nil, ctx: ctx) }
            )
        }
        let subRet = try substituteType(gfa.targetFunction.returnType, map: map, selfType: nil, ctx: ctx)
        return CheckedFunctionSig(
            annotations: gfa.targetFunction.annotations,
            isComptime: gfa.targetFunction.isComptime,
            canonicalName: gfa.canonicalName,
            callGraphID: gfa.targetFunction.callGraphID,
            typeParams: gfa.aliasTypeParams,
            params: subParams,
            returnType: subRet,
            rawBody: gfa.targetFunction.rawBody,
            rawWhereDecls: gfa.targetFunction.rawWhereDecls,
            comptimeBody: gfa.targetFunction.comptimeBody,
            definingScopeDepth: gfa.targetFunction.definingScopeDepth
        )
    }

    static func matchFunctionValueType(
        sig: CheckedFunctionSig,
        expParams: [LilaFunctionParam],
        expRet: LilaType,
        ctx: CheckContext
    ) -> [String: LilaType]? {
        guard sig.params.count == expParams.count else { return nil }
        let paramNames = Set(sig.typeParams.map(\.name))
        var bindings: [String: LilaType] = [:]
        for (param, expParam) in zip(sig.params, expParams) {
            if !unifyType(
                pattern: param.type,
                concrete: expParam.type,
                typeParamNames: paramNames,
                bindings: &bindings,
                allowTopLevelPointerCoercion: true
            ) {
                return nil
            }
        }
        if !unifyType(
            pattern: sig.returnType,
            concrete: expRet,
            typeParamNames: paramNames,
            bindings: &bindings,
            allowTopLevelPointerCoercion: true
        ) {
            return nil
        }
        for tp in sig.typeParams where bindings[tp.name] == nil {
            return nil
        }
        for (param, expParam) in zip(sig.params, expParams) {
            let subType = substituteTypeRaw(param.type, map: bindings, selfType: nil)
            let paramIsTake: Bool
            if param.isTake, !subType.isPointer, !isAbstractType(subType, ctx: ctx), !isNonCopyable(subType, ctx: ctx) {
                // Per A4: generic (take T) normalizes to non-take when T binds to concrete Copyable.
                paramIsTake = expParam.isTake
            } else {
                paramIsTake = param.isTake
            }
            guard paramIsTake == expParam.isTake else { return nil }
        }
        return bindings
    }

    static func specializeFunctionValue(
        sig: CheckedFunctionSig,
        typeArgs: [LilaType],
        callName: String,
        ctx: inout CheckContext
    ) throws -> (monoName: String, fnType: LilaType) {
        if sig.isComptime && !ctx.callable.isInComptimeContext {
            throw LilaCompileError.comptimeUnsupportedOperation(
                "compile-time function '\(callName)' cannot be used as a runtime value"
            )
        }
        guard !sig.params.contains(where: \.isComptime) else {
            throw LilaCompileError.typeMismatch(expected: "non-generic function", actual: "generic function '\(callName)'")
        }
        if sig.typeParams.isEmpty {
            let fnEff = effectiveEffectsForFunctionValue(sig, ctx: ctx)
            let fnType = LilaType.function(
                params: sig.params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                returnType: sig.returnType,
                effects: fnEff
            )
            return (sig.canonicalName, fnType)
        }
        guard typeArgs.count == sig.typeParams.count else {
            throw LilaCompileError.genericArgumentCountMismatch(name: callName, expected: sig.typeParams.count, actual: typeArgs.count)
        }
        try validateGenericTypeArguments(sig: sig, typeArgs: typeArgs, ctx: &ctx)
        let bindings = Dictionary(uniqueKeysWithValues: zip(sig.typeParams.map(\.name), typeArgs))
        let subParams = try sig.params.map {
            LilaParam(
                name: $0.name,
                type: try substituteType($0.type, map: bindings, selfType: nil, ctx: ctx),
                isTake: $0.isTake,
                isComptime: $0.isComptime,
                isMutable: $0.isMutable,
                defaultValue: try $0.defaultValue.map { try substituteExpr($0, map: bindings, selfType: nil, ctx: ctx) },
                isGenericTake: $0.isTake && (containsAnyTypeParam($0.type, Set(bindings.keys)) || isAbstractType($0.type, ctx: ctx))
            )
        }
        let subRet = try substituteType(sig.returnType, map: bindings, selfType: nil, ctx: ctx)
        let (callExpr, _) = try specializeAndEmitFunctionCall(
            sig: sig,
            typeArgs: typeArgs,
            bindings: bindings,
            subParams: subParams,
            subRet: subRet,
            loweredArgs: [],
            invMeta: [],
            ctx: &ctx
        )
        let monoName: String
        if case .call(let n, _) = callExpr {
            monoName = n
        } else {
            monoName = sig.canonicalName
        }
        let fnEff: LilaEffectSet
        if sig.annotations.adaptsEffects,
           let summary = ctx.program.adaptsSummaries["func:\(monoName)"] {
            fnEff = summary.effectiveEffects
        } else {
            fnEff = effectiveEffects(for: sig)
        }
        let fnType = LilaType.function(
            params: subParams.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
            returnType: subRet,
            effects: fnEff
        )
        return (monoName, fnType)
    }

    private static let syncBorrowHelperNames: Set<String> = [
        "std.collections.tryAt", "std.collections.tryAtMut",
        LilaStdlibNames.iterFn, LilaStdlibNames.iterMutFn,
        LilaStdlibNames.consumeEachView
    ]

    static func validateGenericTypeArguments(
        sig: CheckedFunctionSig,
        typeArgs: [LilaType],
        selfType: LilaType? = nil,
        ctx: inout CheckContext
    ) throws {
        try registerComptimeFunctions(in: typeArgs, ctx: &ctx)
        let allowVoidParams = Set(sig.typeParams.filter { typeParamAllowsVoid($0.name, in: sig) }.map(\.name))
        try verifyTypeArgsAgainstParams(
            name: sig.canonicalName,
            typeParams: sig.typeParams,
            args: typeArgs,
            selfType: selfType,
            allowVoidForParams: allowVoidParams,
            ctx: ctx
        )
        guard syncBorrowHelperNames.contains(sig.canonicalName) else { return }
        for tArg in typeArgs {
            if let syncHit = containsSyncPtr(tArg, ctx: ctx) {
                throw DiagnosticBuilder.cannotBorrowElementsContainingSyncPtr(
                    type: tArg,
                    syncHit: syncHit,
                    context: "via '\(sig.canonicalName)'"
                )
            }
        }
    }

    static func checkCall(
        name: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
        preboundTypeArgs: [String: LilaType] = [:],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if let rawTypeArgs = explicitTypeArgs {
            let resolvedTypeArgs = try rawTypeArgs.map {
                try resolveCallGenericArg($0, ctx: &ctx)
            }
            return try checkCallWithResolvedTypeArgs(
                name: name,
                explicitTypeArgs: resolvedTypeArgs,
                args: args,
                expectedType: expectedType,
                tryErrorHint: tryErrorHint,
                preboundTypeArgs: preboundTypeArgs,
                ctx: &ctx
            )
        }
        return try checkCallWithResolvedTypeArgs(
            name: name,
            explicitTypeArgs: nil,
            args: args,
            expectedType: expectedType,
            tryErrorHint: tryErrorHint,
            preboundTypeArgs: preboundTypeArgs,
            ctx: &ctx
        )
    }

    private static func checkCallWithResolvedTypeArgs(
        name: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
        preboundTypeArgs: [String: LilaType] = [:],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if ctx.callable.activeTypeParams.keys.contains(name), comptimeParamType(name, ctx: ctx) == nil {
            if capabilities(for: .custom(name), ctx: ctx).isNumeric {
                if let explicit = explicitTypeArgs {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: explicit.count)
                }
                return try checkNumericTypeCall(targetType: .custom(name), args: args, ctx: &ctx)
            }
            throw LilaCompileError.undefinedFunction(name)
        }

        if name == "__formatDisplay" {
            return try checkFormatDisplayCall(
                explicitTypeArgs: explicitTypeArgs,
                args: args,
                expectedType: expectedType,
                ctx: &ctx
            )
        }

        if isStdlibIntrinsicName(name) {
            return try checkIntrinsicCall(name: name, explicitTypeArgs: explicitTypeArgs, args: args, ctx: &ctx)
        }

        if name == "__spawnUnchecked" {
            return try checkInvocationThreadIntrinsicCall(
                name: name,
                explicitTypeArgs: explicitTypeArgs,
                args: args,
                expectedType: expectedType,
                ctx: &ctx
            )
        }

        if name == "__joinThread" {
            return try checkJoinThreadIntrinsicCall(
                name: name,
                explicitTypeArgs: explicitTypeArgs,
                args: args,
                expectedType: expectedType,
                ctx: &ctx
            )
        }

        // Calling a self-recursive named local closure inside its own body.
        if let selfCall = try checkSelfRecursiveClosureCall(name: name, args: args, ctx: &ctx) {
            if let typeArgs = explicitTypeArgs {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
            }
            return selfCall
        }

        // Calling a statement-level `where` closure directly.
        if ctx.pendingStatementWhereDecls[name] != nil {
            if let typeArgs = explicitTypeArgs {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
            }
            let (resolvedCallee, calleeType, _) = try resolvePendingStmtWhereDecl(
                name: name,
                expectedType: nil,
                isLocalArg: false,
                ctx: &ctx
            )
            if let unboxedCall = try checkUnboxedOrAbstractCallableCall(
                calleeName: name,
                loweredCallee: resolvedCallee,
                calleeType: calleeType,
                args: args,
                callSite: CallableCallSite(
                    isTakeCallee: false,
                    isFreshRvalue: false,
                    isMutablePlace: false,
                    isBorrowedPlace: false,
                    displayName: name
                ),
                ctx: &ctx
            ) {
                return unboxedCall
            }
            var fnSigType = calleeType
            while let inner = fnSigType.pointeeType {
                fnSigType = inner
            }
            guard let sig = fnSigType.functionSignature else {
                throw LilaCompileError.typeMismatch(expected: "function", actual: calleeType.descriptionName)
            }
            // Indirect function-value invocation remains strict in Pure (future: investigate relaxing).
            try requireEffects(sig.effects, operation: "calling function value", ctx: &ctx)
            try requirePureCall(calleeIsPure: sig.effects.isPure, operation: "function value", ctx: &ctx)
            if let idx = args.firstIndex(where: { $0.label != nil }), let label = args[idx].label {
                throw attachCallArgSpan(
                    .labeledArgumentOnFunctionValue(functionType: calleeType.descriptionName, label: label),
                    argIndex: idx,
                    arg: args[idx],
                    ctx: ctx
                )
            }
            let params = sig.params.enumerated().map {
                LilaParam(name: "_\($0.offset)", type: $0.element.type, isTake: $0.element.isTake)
            }
            let loweredArgs = try checkCallArguments(args, params: params, calleeEffects: sig.effects, ctx: &ctx)
            return (.callValue(callee: resolvedCallee, args: loweredArgs), sig.returnType)
        }

        // Calling a variable (or parameter) holding a function or Callable value.
        if let binding = ctx.program.env.lookupVariable(name) {
            var fnSigType = binding.type
            while let inner = fnSigType.pointeeType {
                fnSigType = inner
            }
            if fnSigType.functionSignature != nil {
                if let typeArgs = explicitTypeArgs {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
                }
                return try checkExpr(.callValue(callee: .variable(name), args: args), expectedType: expectedType, ctx: &ctx)
            }
            if case .pointer(.single(isMutable: false), .invocation) = binding.type {
                if let typeArgs = explicitTypeArgs {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
                }
                return try checkExpr(.callValue(callee: .variable(name), args: args), expectedType: expectedType, ctx: &ctx)
            }
            if unboxedCallableInfo(for: fnSigType, env: ctx.program.env) != nil
                || (isAbstractType(fnSigType, ctx: ctx) && capabilities(for: fnSigType, ctx: ctx).callable != nil) {
                if let typeArgs = explicitTypeArgs {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
                }
                return try checkExpr(.callValue(callee: .variable(name), args: args), expectedType: expectedType, ctx: &ctx)
            }
        }

        if LilaType.builtInTypeNames.contains(name) && name != "Result" && name != "Optional" {
            if let typeArgs = explicitTypeArgs {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
            }
            return try checkTypeCall(targetType: LilaType(name: name), args: args, ctx: &ctx)
        }

        if LilaType.builtInTypespecNames.contains(name) {
            throw LilaCompileError.typespecUsedAsConcreteType(name)
        }

        if let resolved = try resolveScopedCall(
            name: name,
            explicitTypeArgs: explicitTypeArgs,
            args: args,
            expectedType: expectedType,
            tryErrorHint: tryErrorHint,
            preboundTypeArgs: preboundTypeArgs,
            ctx: &ctx
        ) {
            return resolved
        }

        if let (uDef, variant) = try resolveUnqualifiedVariant(name: name, expectedType: expectedType, tryErrorHint: tryErrorHint, ctx: &ctx) {
            return try checkUnionVariantConstruction(
                unionDef: uDef,
                variant: variant,
                explicitTypeArgs: explicitTypeArgs,
                args: args,
                expectedType: expectedType,
                tryErrorHint: tryErrorHint,
                ctx: &ctx
            )
        }

        throw LilaCompileError.undefinedFunction(name)
    }

    private static func requireStdThreadsModuleIntrinsic(_ name: String, ctx: CheckContext) throws {
        guard ctx.callable.isInsideStdlib else {
            throw LilaCompileError.intrinsicRestrictedToStdlib(name)
        }
        if !ctx.callable.isInsideStdThreadsModule {
            throw LilaCompileError.undefinedFunction(name)
        }
    }

    private static func checkInvocationThreadIntrinsicCall(
        name: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        try requireStdThreadsModuleIntrinsic(name, ctx: ctx)
        try requireEffects(LilaEffectSet(effects: [.threads]), operation: "calling '__spawnUnchecked'", ctx: &ctx)
        try requirePureCall(calleeIsPure: false, operation: "__spawnUnchecked", ctx: &ctx)
        let execSlots = try resolveCallArguments(
            args: args,
            params: [LilaParam(name: "job", type: .inferred, isTake: true)],
            callableName: name,
            ctx: ctx
        )
        let execArgs = execSlots.map(\.arg)
        if let ta = explicitTypeArgs, ta.count == 2 {
            let retType = ta[0]
            let jobType = ta[1]
            let expectedParam = LilaParam(name: "job", type: jobType, isTake: true)
            let (checkedArg, argType, argIso) = try checkExprFull(execArgs[0].expr, expectedType: jobType, ctx: &ctx)
            let jobAnn = LilaAnnotations(forbiddenSideEffectTokens: [.globals])
            let reqBound: LilaTypespecExpr = .callable(tier: .once, annotations: jobAnn, params: [], returnType: retType)
            guard typeSatisfies(argType, reqBound, ctx: ctx) else {
                throw LilaCompileError.typeMismatch(
                    expected: "@banEffects(Globals) CallableOnce() -> \(retType.descriptionName)",
                    actual: argType.descriptionName
                )
            }
            let loweredArgs = try checkPointerAwareCallArguments(
                execArgs,
                params: [expectedParam],
                preChecked: [(checkedArg, argType, argIso)],
                ctx: &ctx
            )
            ctx.lastExprInvocationOrigin = nil
            ctx.lastExprContainsLocalAccess = false
            ctx.lastExprIsAbstractComptimeInvocation = false
            return (
                .intrinsicCall(name: "__spawnUnchecked", typeArgs: [retType, jobType], args: [loweredArgs[0].expr]),
                .pointer(.single(isMutable: false), .threadHandle(returnType: retType))
            )
        }
        if let ta = explicitTypeArgs, ta.count != 1 {
            throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
        }
        let expectedInvHint: LilaType? = explicitTypeArgs.map {
            .pointer(.single(isMutable: false), .invocation(returnType: $0[0], effects: .all))
        } ?? expectedType.map {
            .pointer(.single(isMutable: false), .invocation(returnType: $0, effects: .all))
        }
        let (checkedArg, argType, argIso) = try checkExprFull(execArgs[0].expr, expectedType: expectedInvHint, ctx: &ctx)
        guard case .pointer(_, .invocation(let invRet, let invEff)) = argType else {
            throw LilaCompileError.typeMismatch(expected: "single ptr Invocation<R>", actual: argType.descriptionName)
        }
        if let ta = explicitTypeArgs, ta[0] != invRet {
            throw LilaCompileError.typeMismatch(expected: ta[0].descriptionName, actual: invRet.descriptionName)
        }
        let expectedParam = LilaParam(
            name: "function",
            type: .pointer(.single(isMutable: false), .invocation(returnType: invRet, effects: invEff)),
            isTake: true
        )
        let loweredArgs = try checkPointerAwareCallArguments(
            execArgs,
            params: [expectedParam],
            preChecked: [(checkedArg, argType, argIso)],
            ctx: &ctx
        )
        ctx.lastExprInvocationOrigin = nil
        ctx.lastExprContainsLocalAccess = false
        ctx.lastExprIsAbstractComptimeInvocation = false
        return (
            .intrinsicCall(name: "__spawnUnchecked", typeArgs: [invRet], args: [loweredArgs[0].expr]),
            .pointer(.single(isMutable: false), .threadHandle(returnType: invRet))
        )
    }

    private static func checkJoinThreadIntrinsicCall(
        name: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        try requireStdThreadsModuleIntrinsic(name, ctx: ctx)
        try requireEffects(LilaEffectSet(effects: [.threads, .blocking]), operation: "calling '__joinThread'", ctx: &ctx)
        try requirePureCall(calleeIsPure: false, operation: "__joinThread", ctx: &ctx)
        guard args.count == 1 else {
            throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
        }
        if let label = args[0].label, label != "handle" {
            throw LilaCompileError.typeMismatch(expected: "handle", actual: label)
        }
        if let ta = explicitTypeArgs, ta.count != 1 {
            throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
        }
        let expectedHandleHint: LilaType? = explicitTypeArgs.map { .threadHandle(returnType: $0[0]) }
            ?? expectedType.map { .threadHandle(returnType: $0) }
        let (checkedArg, argType, argIso) = try checkExprFull(args[0].expr, expectedType: expectedHandleHint, ctx: &ctx)
        guard case .pointer(_, .threadHandle(let resType)) = argType else {
            throw LilaCompileError.typeMismatch(expected: "single ptr LiThreadHandle<R>", actual: argType.descriptionName)
        }
        if let ta = explicitTypeArgs, ta[0] != resType {
            throw LilaCompileError.typeMismatch(expected: ta[0].descriptionName, actual: resType.descriptionName)
        }
        let expectedParam = LilaParam(
            name: "handle",
            type: .pointer(.single(isMutable: false), .threadHandle(returnType: resType)),
            isTake: true
        )
        let loweredArgs = try checkPointerAwareCallArguments(
            args,
            params: [expectedParam],
            preChecked: [(checkedArg, argType, argIso)],
            ctx: &ctx
        )
        return (.intrinsicCall(name: "__joinThread", typeArgs: [resType], args: [loweredArgs[0].expr]), resType)
    }

    private static func resolveScopedCall(
        name: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType?,
        preboundTypeArgs: [String: LilaType] = [:],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType)? {
        for scope in ctx.program.env.scopes.reversed() {
            if scope.typespecs[name] != nil || scope.typespecAliases[name] != nil {
                throw LilaCompileError.typespecUsedAsConcreteType(name)
            }
            if let ga = scope.genericAliases[name] {
                guard let explicit = explicitTypeArgs else {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: ga.typeParams.count, actual: 0)
                }
                let target = try LilaTypeEnv.expandGenericAlias(ga, args: explicit)
                return try checkTypeCall(targetType: target, args: args, ctx: &ctx)
            }
            if let aliasedType = scope.typeAliases[name] {
                if let typeArgs = explicitTypeArgs {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
                }
                return try checkTypeCall(targetType: aliasedType, args: args, ctx: &ctx)
            }
            if scope.newtypes[name] != nil {
                if let typeArgs = explicitTypeArgs {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
                }
                return try checkTypeCall(targetType: .custom(name), args: args, ctx: &ctx)
            }
            if let st = scope.structs[name] {
                if st.typeParams.isEmpty {
                    if let typeArgs = explicitTypeArgs {
                        throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
                    }
                    return try checkTypeCall(targetType: .custom(name), args: args, ctx: &ctx)
                }
                return try checkGenericStructCall(stDef: st, explicitTypeArgs: explicitTypeArgs, args: args, expectedType: expectedType, ctx: &ctx)
            }
            if let u = scope.unions[name] {
                if let variant = u.variants.first(where: { $0.name == name }) {
                    return try checkUnionVariantConstruction(
                        unionDef: u,
                        variant: variant,
                        explicitTypeArgs: explicitTypeArgs,
                        args: args,
                        expectedType: expectedType,
                        tryErrorHint: tryErrorHint,
                        ctx: &ctx
                    )
                }
                throw LilaCompileError.undefinedFunction(name)
            }
            if let obj = scope.objects[name] {
                if obj.typeParams.isEmpty {
                    if let typeArgs = explicitTypeArgs {
                        throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
                    }
                    return try checkTypeCall(targetType: .custom(name), args: args, ctx: &ctx)
                }
                return try checkGenericObjectCall(objDef: obj, explicitTypeArgs: explicitTypeArgs, args: args, expectedType: expectedType, ctx: &ctx)
            }
            if let fn = scope.functions[name] {
                return try checkResolvedFunctionSignatureCall(
                    sig: fn,
                    callName: name,
                    explicitTypeArgs: explicitTypeArgs,
                    args: args,
                    expectedType: expectedType,
                    tryErrorHint: tryErrorHint,
                    preboundTypeArgs: preboundTypeArgs,
                    ctx: &ctx
                )
            }
            if let fnAlias = scope.functionAliases[name] {
                return try checkResolvedFunctionSignatureCall(
                    sig: fnAlias,
                    callName: name,
                    explicitTypeArgs: explicitTypeArgs,
                    args: args,
                    expectedType: expectedType,
                    tryErrorHint: tryErrorHint,
                    preboundTypeArgs: preboundTypeArgs,
                    ctx: &ctx
                )
            }
            if let gfa = scope.genericFunctionAliases[name] {
                let (expr, retType, _, _) = try checkGenericFunctionAliasCall(
                    gfa: gfa,
                    callName: name,
                    explicitTypeArgs: explicitTypeArgs,
                    args: args,
                    expectedType: expectedType,
                    tryErrorHint: tryErrorHint,
                    checkEffectsAtCallSite: true,
                    rejectAllIsolation: false,
                    ctx: &ctx
                )
                return (expr, retType)
            }
        }
        return nil
    }

    static func validatePrintableType(_ argType: LilaType, operation: String, ctx: CheckContext) throws {
        let erasedArg = ctx.program.env.eraseToRuntimeType(argType)
        guard argType != .void && erasedArg != .void else {
            throw LilaCompileError.typeMismatch(expected: "non-Void value", actual: "Void")
        }
        var visited = Set<LilaType>()
        try validatePrintableTypeInner(erasedArg, rootType: argType, operation: operation, visited: &visited, ctx: ctx)
    }

    private static func validatePrintableTypeInner(
        _ type: LilaType,
        rootType: LilaType,
        operation: String,
        visited: inout Set<LilaType>,
        ctx: CheckContext
    ) throws {
        if isChannelEndpointType(type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            throw LilaCompileError.typeMismatch(expected: "printable value", actual: rootType.descriptionName)
        }
        switch type {
        case .function, .erasedClosure, .invocation, .threadHandle, .moveRoot, .pipeControlHandle, .pendingHandle:
            throw LilaCompileError.typeMismatch(expected: "printable value", actual: rootType.descriptionName)
        case .pointer(let kind, let pointee):
            if kind.isLink {
                throw LilaCompileError.isolationError(
                    "'\(rootType.descriptionName)' containing 'link' pointer cannot be passed directly to '\(operation)'"
                )
            }
            try validatePrintableTypeInner(pointee, rootType: rootType, operation: operation, visited: &visited, ctx: ctx)
        case .localComposite(let inner), .buffer(let inner):
            try validatePrintableTypeInner(inner, rootType: rootType, operation: operation, visited: &visited, ctx: ctx)
        case .tuple(let elements):
            if let offending = containsSyncPtr(type, ctx: ctx) {
                throw LilaCompileError.synchronizedObjectError(
                    "'\(rootType.descriptionName)' containing '\(offending)' cannot be passed directly to '\(operation)'"
                )
            }
            for element in elements {
                try validatePrintableTypeInner(element, rootType: rootType, operation: operation, visited: &visited, ctx: ctx)
            }
        case .custom, .generic:
            guard visited.insert(type).inserted else { return }
            if let info = unboxedCallableInfo(for: type, env: ctx.program.env) {
                let displayType: String
                if type == rootType {
                    displayType = LilaType.function(
                        params: info.params,
                        returnType: info.returnType,
                        effects: info.effects
                    ).descriptionName
                } else {
                    displayType = rootType.descriptionName
                }
                throw LilaCompileError.typeMismatch(expected: "printable value", actual: displayType)
            }
            if isSynchronizedObjectType(type, env: ctx.program.env) {
                throw LilaCompileError.synchronizedObjectError(
                    "synchronized object '\(rootType.descriptionName)' cannot be passed directly to '\(operation)'; call a read method instead"
                )
            }
            if isIsolatedObjectType(type, env: ctx.program.env) {
                throw LilaCompileError.isolationError(
                    "isolated object '\(rootType.descriptionName)' cannot be passed directly to '\(operation)'; call a read method instead"
                )
            }
            switch resolveNominalInfo(type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            case .alias(let aliasT):
                try validatePrintableTypeInner(aliasT, rootType: rootType, operation: operation, visited: &visited, ctx: ctx)
            case .newtype(_, let baseRuntimeType):
                try validatePrintableTypeInner(baseRuntimeType, rootType: rootType, operation: operation, visited: &visited, ctx: ctx)
            case .nominal(_, let fieldTypes):
                for ft in fieldTypes {
                    try validatePrintableTypeInner(ft, rootType: rootType, operation: operation, visited: &visited, ctx: ctx)
                }
            case .activeTypeParam, .none:
                break
            }
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .associated, .constant, .reflectDescriptor, .inferred, .channelHandle:
            break
        }
    }

    static let stdlibIntrinsicTable: [String: LilaIntrinsicSignature] = IRIntrinsic.scalarIntrinsicTable

    private static func isStdlibIntrinsicName(_ name: String) -> Bool {
        IRIntrinsic.isSourceCallableStdlibIntrinsicName(name)
    }

    private enum BufferPointerAccess {
        case allowReadOnly
        case requireMutable(description: String)
        case requireMutableTypeMismatch
    }

    private struct CheckedBufferIntrinsicArg {
        let expr: LilaExpr
        let elemType: LilaType
        let isPointer: Bool
    }

    private static func checkInt64IntrinsicArg(_ arg: LilaCallArg, ctx: inout CheckContext) throws -> LilaExpr {
        let (expr, type) = try checkExpr(arg.expr, expectedType: .int64, ctx: &ctx)
        guard type == .int64 else {
            throw LilaCompileError.typeMismatch(expected: "Int64", actual: type.descriptionName)
        }
        return expr
    }

    private static func checkBufferIntrinsicArgument(
        name: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedArgCount: Int,
        defaultExpectedDescription: String = "__Buffer<T>",
        pointerAccess: BufferPointerAccess = .allowReadOnly,
        usesFullCheck: Bool = false,
        ctx: inout CheckContext
    ) throws -> CheckedBufferIntrinsicArg {
        if let ta = explicitTypeArgs, ta.count != 1 {
            throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
        }
        guard args.count == expectedArgCount else {
            throw LilaCompileError.argumentCountMismatch(expected: expectedArgCount, actual: args.count)
        }
        let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
        let bufExpr: LilaExpr
        let bufType: LilaType
        if usesFullCheck {
            let checked = try checkExprFull(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            bufExpr = checked.expr
            bufType = checked.type
        } else {
            let checked = try checkExpr(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            bufExpr = checked.0
            bufType = checked.1
        }
        var isPointer = false
        let elemType: LilaType
        if case .buffer(let el) = bufType {
            elemType = el
        } else if case .pointer(let pk, .buffer(let el)) = bufType, pk.isLocal {
            isPointer = true
            switch pointerAccess {
            case .allowReadOnly:
                break
            case .requireMutable(let description):
                guard pk.isMutable else {
                    throw LilaCompileError.pointerError(
                        "cannot \(description) through read-only '\(bufType.descriptionName)'"
                    )
                }
            case .requireMutableTypeMismatch:
                guard pk.isMutable else {
                    throw LilaCompileError.typeMismatch(
                        expected: expectedHint?.descriptionName ?? defaultExpectedDescription,
                        actual: bufType.descriptionName
                    )
                }
            }
            elemType = el
        } else {
            throw LilaCompileError.typeMismatch(
                expected: expectedHint?.descriptionName ?? defaultExpectedDescription,
                actual: bufType.descriptionName
            )
        }
        if let ta = explicitTypeArgs, elemType != ta[0] {
            throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
        }
        return CheckedBufferIntrinsicArg(expr: bufExpr, elemType: elemType, isPointer: isPointer)
    }

    private static func checkBufferSetIntrinsic(
        name: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let bufArg = try checkBufferIntrinsicArgument(
            name: name,
            explicitTypeArgs: explicitTypeArgs,
            args: args,
            expectedArgCount: 3,
            pointerAccess: .requireMutable(description: "mutate buffer"),
            ctx: &ctx
        )
        let idxExpr = try checkInt64IntrinsicArg(args[1], ctx: &ctx)
        let rawValExpr: LilaExpr = (args[2].marker == .take) ? .take(args[2].expr) : args[2].expr
        let (valExpr, valType, valIso) = try checkExprFull(rawValExpr, expectedType: expectedExprHint(for: bufArg.elemType), ctx: &ctx)
        if case .selfRef = rawValExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
            throw DiagnosticBuilder.selfCannotEscape(selfMode: ctx.callable.selfMode)
        }
        if let origin = valIso {
            throw DiagnosticBuilder.isolatedEscape(origin: origin, action: "cannot be stored in buffer")
        }
        if containsLocalType(valType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            throw DiagnosticBuilder.localTypeCannotBeStored(type: valType, container: "buffer")
        }
        try checkNoLocalInvocationEscape(rawValExpr, context: "buffer", ctx: ctx)
        let (finalVal, _, _) = try checkAndLowerPointerValueTransfer(
            rawValueExpr: rawValExpr,
            loweredValue: valExpr,
            inferredType: valType,
            targetType: bufArg.elemType,
            isMutableBinding: true,
            contextDesc: "__bufSet",
            ctx: &ctx
        )
        recordVariableEscape(rawValExpr, type: valType, context: "__bufSet", ctx: &ctx)
        let isPointerBuf = bufArg.isPointer || name == "__bufSetMut"
        let resultType: LilaType = isPointerBuf ? .void : .buffer(bufArg.elemType)
        return (.intrinsicCall(name: name, typeArgs: [bufArg.elemType], args: [bufArg.expr, idxExpr, finalVal]), resultType)
    }

    private static func checkBufferAtIntrinsic(
        name: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let isMutBorrow = (name == "__bufAtMut")
        let bufArg = try checkBufferIntrinsicArgument(
            name: name,
            explicitTypeArgs: explicitTypeArgs,
            args: args,
            expectedArgCount: 2,
            pointerAccess: isMutBorrow ? .requireMutable(description: "mutably borrow element") : .allowReadOnly,
            usesFullCheck: true,
            ctx: &ctx
        )
        let bufProv = ctx.lastExprProvenance
        let idxExpr = try checkInt64IntrinsicArg(args[1], ctx: &ctx)
        let outPtrKind: LilaPointerKind = .local(isMutable: isMutBorrow)
        let resultMode: BorrowLockMode = isMutBorrow ? .exclusive : .read
        var outInherited: [ProvenanceRoot] = bufProv.inherited.map {
            ProvenanceRoot(
                path: $0.path,
                mode: ($0.mode == .exclusive || isMutBorrow) ? .exclusive : .read,
                originatesFromOwnedOrDirectSource: $0.originatesFromOwnedOrDirectSource
            )
        }
        let outCursorLocks: [ProvenanceRoot] = bufProv.cursorLocks.map {
            ProvenanceRoot(
                path: $0.path,
                mode: ($0.mode == .exclusive || isMutBorrow) ? .exclusive : .read,
                originatesFromOwnedOrDirectSource: $0.originatesFromOwnedOrDirectSource
            )
        }
        if let bPath = resolveAccessPath(for: args[0].expr, ctx: ctx) {
            outInherited.append(ProvenanceRoot(path: bPath, mode: resultMode))
        }
        ctx.lastExprProvenance = TwoComponentProvenance(
            inherited: mergeProvenanceRoots(outInherited),
            cursorLocks: mergeProvenanceRoots(outCursorLocks)
        )
        return (
            .intrinsicCall(name: name, typeArgs: [bufArg.elemType], args: [bufArg.expr, idxExpr]),
            .pointer(outPtrKind, bufArg.elemType)
        )
    }

    private static func checkIntrinsicCall(
        name: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        guard ctx.callable.isInsideStdlib else {
            throw LilaCompileError.intrinsicRestrictedToStdlib(name)
        }
        if let label = args.first(where: { $0.label != nil })?.label {
            throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: label)
        }
        if let channelOp = IRChannelIntrinsic(rawValue: name) {
            return try checkChannelIntrinsicCall(
                op: channelOp,
                explicitTypeArgs: explicitTypeArgs,
                args: args,
                ctx: &ctx
            )
        }
        if let pipeOp = IRPipeIntrinsic(rawValue: name) {
            return try checkPipeIntrinsicCall(
                op: pipeOp,
                explicitTypeArgs: explicitTypeArgs,
                args: args,
                ctx: &ctx
            )
        }
        if let parallelOp = IRParallelIntrinsic(rawValue: name) {
            return try checkParallelIntrinsicCall(
                op: parallelOp,
                explicitTypeArgs: explicitTypeArgs,
                args: args,
                ctx: &ctx
            )
        }
        if let sig = stdlibIntrinsicTable[name] {
            if let ta = explicitTypeArgs, !ta.isEmpty {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: ta.count)
            }
            if !sig.effects.isPure {
                if ctx.callable.isInComptimeContext {
                    throw LilaCompileError.comptimeUnsupportedOperation("effectful intrinsic '\(name)' cannot execute at compile time")
                }
                let normalized = LilaEffectSet.normalizedAmbient(sig.effects)
                try requireEffects(normalized, operation: "calling '\(name)'", ctx: &ctx)
                try requirePureCall(calleeIsPure: false, operation: "'\(name)'", ctx: &ctx)
            }
            guard args.count == sig.params.count else {
                throw LilaCompileError.argumentCountMismatch(expected: sig.params.count, actual: args.count)
            }
            var loweredArgs: [LilaExpr] = []
            loweredArgs.reserveCapacity(sig.params.count)
            for (i, pType) in sig.params.enumerated() {
                let (argExpr, argType) = try checkExpr(args[i].expr, expectedType: pType, ctx: &ctx)
                let matchesLocalPtr: Bool = {
                    if case .pointer(let pk, let pt) = argType, pk.isLocal, pt == pType { return true }
                    return false
                }()
                guard argType == pType || matchesLocalPtr else {
                    throw LilaCompileError.typeMismatch(expected: pType.descriptionName, actual: argType.descriptionName)
                }
                loweredArgs.append(argExpr)
            }
            return (.intrinsicCall(name: name, typeArgs: [], args: loweredArgs), sig.returnType)
        }

        switch name {
        case "__bufLen":
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            if let ta = explicitTypeArgs {
                guard ta.count == 1 else {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
                }
                let expectedBuf = LilaType.buffer(ta[0])
                let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedBuf, ctx: &ctx)
                guard bufType == expectedBuf else {
                    throw LilaCompileError.typeMismatch(expected: expectedBuf.descriptionName, actual: bufType.descriptionName)
                }
                return (.intrinsicCall(name: name, typeArgs: [ta[0]], args: [bufExpr]), .int64)
            } else {
                let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: nil, ctx: &ctx)
                guard case .buffer(let elemType) = bufType else {
                    throw LilaCompileError.typeMismatch(expected: "Array<T>", actual: bufType.descriptionName)
                }
                return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr]), .int64)
            }

        case "__formatValue":
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            if let ta = explicitTypeArgs {
                guard ta.count == 1 else {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
                }
                let (valExpr, valType) = try checkExpr(args[0].expr, expectedType: ta[0], ctx: &ctx)
                guard valType == ta[0] else {
                    throw LilaCompileError.typeMismatch(expected: ta[0].descriptionName, actual: valType.descriptionName)
                }
                try validatePrintableType(valType, operation: name, ctx: ctx)
                return (.intrinsicCall(name: name, typeArgs: [valType], args: [valExpr]), .string)
            } else {
                let (valExpr, valType) = try checkExpr(args[0].expr, expectedType: nil, ctx: &ctx)
                try validatePrintableType(valType, operation: name, ctx: ctx)
                return (.intrinsicCall(name: name, typeArgs: [valType], args: [valExpr]), .string)
            }

        case "__bufAlloc":
            guard let ta = explicitTypeArgs, ta.count == 1 else {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: explicitTypeArgs?.count ?? 0)
            }
            let elemType = ta[0]
            guard elemType != .void && ctx.program.env.eraseToRuntimeType(elemType) != .void else {
                throw LilaCompileError.voidVariable("Array element")
            }
            try forbidComptimeOnlyTypeAtRuntime(elemType, contextDesc: "__bufAlloc", allowComptimeOnly: ctx.callable.isInComptimeContext)
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            let capExpr = try checkInt64IntrinsicArg(args[0], ctx: &ctx)
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [capExpr]), .buffer(elemType))

        case "__bufClear":
            guard let ta = explicitTypeArgs, ta.count == 1 else {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: explicitTypeArgs?.count ?? 0)
            }
            let elemType = ta[0]
            guard args.count == 2 else {
                throw LilaCompileError.argumentCountMismatch(expected: 2, actual: args.count)
            }
            let expectedBuf = LilaType.buffer(elemType)
            let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedBuf, ctx: &ctx)
            guard bufType == expectedBuf else {
                throw LilaCompileError.typeMismatch(expected: expectedBuf.descriptionName, actual: bufType.descriptionName)
            }
            let idxExpr = try checkInt64IntrinsicArg(args[1], ctx: &ctx)
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, idxExpr]), expectedBuf)

        case "__bufClearMut":
            let bufArg = try checkBufferIntrinsicArgument(
                name: name,
                explicitTypeArgs: explicitTypeArgs,
                args: args,
                expectedArgCount: 2,
                pointerAccess: .requireMutable(description: "clear buffer"),
                ctx: &ctx
            )
            let idxExpr = try checkInt64IntrinsicArg(args[1], ctx: &ctx)
            return (.intrinsicCall(name: name, typeArgs: [bufArg.elemType], args: [bufArg.expr, idxExpr]), .void)

        case "__bufGet":
            let bufArg = try checkBufferIntrinsicArgument(
                name: name,
                explicitTypeArgs: explicitTypeArgs,
                args: args,
                expectedArgCount: 2,
                ctx: &ctx
            )
            let elemType = bufArg.elemType
            if isNonCopyable(elemType, ctx: ctx) {
                if case .pointer(.single, _) = elemType {
                    throw LilaCompileError.pointerError("cannot copy single pointer element of type '\(elemType.descriptionName)' out of buffer")
                }
                throw LilaCompileError.pointerError("cannot copy non-copyable element of type '\(elemType.descriptionName)' out of buffer")
            }
            let idxExpr = try checkInt64IntrinsicArg(args[1], ctx: &ctx)
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufArg.expr, idxExpr]), elemType)

        case "__bufSet", "__bufSetMut":
            return try checkBufferSetIntrinsic(name: name, explicitTypeArgs: explicitTypeArgs, args: args, ctx: &ctx)

        case "__bufAt", "__bufAtMut":
            return try checkBufferAtIntrinsic(name: name, explicitTypeArgs: explicitTypeArgs, args: args, ctx: &ctx)

        case "__bufSwap":
            let bufArg = try checkBufferIntrinsicArgument(
                name: name,
                explicitTypeArgs: explicitTypeArgs,
                args: args,
                expectedArgCount: 3,
                defaultExpectedDescription: "local mut ptr __Buffer<T>",
                pointerAccess: .requireMutableTypeMismatch,
                ctx: &ctx
            )
            let iExpr = try checkInt64IntrinsicArg(args[1], ctx: &ctx)
            let jExpr = try checkInt64IntrinsicArg(args[2], ctx: &ctx)
            return (.intrinsicCall(name: name, typeArgs: [bufArg.elemType], args: [bufArg.expr, iExpr, jExpr]), .void)

        case "__bufResize":
            let bufArg = try checkBufferIntrinsicArgument(
                name: name,
                explicitTypeArgs: explicitTypeArgs,
                args: args,
                expectedArgCount: 3,
                pointerAccess: .requireMutable(description: "resize buffer"),
                ctx: &ctx
            )
            let lenExpr = try checkInt64IntrinsicArg(args[1], ctx: &ctx)
            let capExpr = try checkInt64IntrinsicArg(args[2], ctx: &ctx)
            return (.intrinsicCall(name: name, typeArgs: [bufArg.elemType], args: [bufArg.expr, lenExpr, capExpr]), .void)

        case "__bufTake":
            let bufArg = try checkBufferIntrinsicArgument(
                name: name,
                explicitTypeArgs: explicitTypeArgs,
                args: args,
                expectedArgCount: 2,
                defaultExpectedDescription: "local mut ptr __Buffer<T>",
                pointerAccess: .requireMutableTypeMismatch,
                ctx: &ctx
            )
            let idxExpr = try checkInt64IntrinsicArg(args[1], ctx: &ctx)
            return (.intrinsicCall(name: name, typeArgs: [bufArg.elemType], args: [bufArg.expr, idxExpr]), bufArg.elemType)

        case "__bufShiftRight", "__bufShiftLeft":
            let bufArg = try checkBufferIntrinsicArgument(
                name: name,
                explicitTypeArgs: explicitTypeArgs,
                args: args,
                expectedArgCount: 3,
                defaultExpectedDescription: "local mut ptr __Buffer<T>",
                pointerAccess: .requireMutableTypeMismatch,
                ctx: &ctx
            )
            let fromExpr = try checkInt64IntrinsicArg(args[1], ctx: &ctx)
            let lenExpr = try checkInt64IntrinsicArg(args[2], ctx: &ctx)
            return (.intrinsicCall(name: name, typeArgs: [bufArg.elemType], args: [bufArg.expr, fromExpr, lenExpr]), .void)

        case "__bufMutDup":
            let bufArg = try checkBufferIntrinsicArgument(
                name: name,
                explicitTypeArgs: explicitTypeArgs,
                args: args,
                expectedArgCount: 1,
                defaultExpectedDescription: "local mut ptr __Buffer<T>",
                pointerAccess: .requireMutableTypeMismatch,
                usesFullCheck: true,
                ctx: &ctx
            )
            ctx.lastExprProvenance = .empty
            return (
                .intrinsicCall(name: name, typeArgs: [bufArg.elemType], args: [bufArg.expr]),
                .pointer(.local(isMutable: true), .buffer(bufArg.elemType))
            )

        case "__bufEmpty":
            guard let ta = explicitTypeArgs, ta.count == 1 else {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: explicitTypeArgs?.count ?? 0)
            }
            guard args.isEmpty else {
                throw LilaCompileError.argumentCountMismatch(expected: 0, actual: args.count)
            }
            ctx.lastExprProvenance = .empty
            return (.intrinsicCall(name: name, typeArgs: [ta[0]], args: []), .pointer(.local(isMutable: false), .buffer(ta[0])))

        case "__bufEmptyVal":
            guard let ta = explicitTypeArgs, ta.count == 1 else {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: explicitTypeArgs?.count ?? 0)
            }
            guard args.isEmpty else {
                throw LilaCompileError.argumentCountMismatch(expected: 0, actual: args.count)
            }
            ctx.lastExprProvenance = .empty
            return (.intrinsicCall(name: name, typeArgs: [ta[0]], args: []), .buffer(ta[0]))

        case "__moveRootEmpty":
            guard let ta = explicitTypeArgs, ta.count == 1 else {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: explicitTypeArgs?.count ?? 0)
            }
            guard args.isEmpty else {
                throw LilaCompileError.argumentCountMismatch(expected: 0, actual: args.count)
            }
            return (.intrinsicCall(name: name, typeArgs: [ta[0]], args: []), .moveRoot(ta[0]))

        case "__moveRootDetach":
            guard let ta = explicitTypeArgs, ta.count == 1 else {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: explicitTypeArgs?.count ?? 0)
            }
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            let elemType = ta[0]
            let expectedArr = LilaType.generic(name: LilaStdlibNames.array, args: [elemType])
            let param = LilaParam(name: "items", type: .pointer(.local(isMutable: true), expectedArr))
            let lowered = try checkPointerAwareCallArguments(
                [args[0]],
                params: [param],
                calleeEffects: .contained,
                ctx: &ctx
            )
            let rawExpr = lowered[0].expr
            let arrExpr: LilaExpr
            if lowered[0].marker == .mut {
                if case .mutBorrow = rawExpr {
                    arrExpr = rawExpr
                } else {
                    arrExpr = .mutBorrow(rawExpr)
                }
            } else {
                arrExpr = rawExpr
            }
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [arrExpr]), .moveRoot(elemType))

        case "__moveRootTake", "__moveRootClear", "__moveRootAt":
            guard let ta = explicitTypeArgs, ta.count == 1 else {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: explicitTypeArgs?.count ?? 0)
            }
            guard args.count == 2 else {
                throw LilaCompileError.argumentCountMismatch(expected: 2, actual: args.count)
            }
            let elemType = ta[0]
            let (rootExpr, rootType) = try checkExpr(args[0].expr, expectedType: .moveRoot(elemType), ctx: &ctx)
            guard rootType == .moveRoot(elemType) else {
                throw LilaCompileError.typeMismatch(
                    expected: LilaType.moveRoot(elemType).descriptionName,
                    actual: rootType.descriptionName
                )
            }
            let idxExpr = try checkInt64IntrinsicArg(args[1], ctx: &ctx)
            let lowered = LilaExpr.intrinsicCall(name: name, typeArgs: [elemType], args: [rootExpr, idxExpr])
            switch name {
            case "__moveRootTake":
                return (lowered, elemType)
            case "__moveRootClear":
                return (lowered, .void)
            default:
                ctx.lastExprProvenance = .empty
                return (lowered, .pointer(.local(isMutable: false), elemType))
            }

        default:
            throw LilaCompileError.undefinedFunction(name)
        }
    }

    private static func initialTypeBindingsFromTryHint(
        typeParams: [LilaTypeParam],
        returnType: LilaType,
        expectedType: LilaType?,
        tryErrorHint: LilaType?
    ) -> [String: LilaType] {
        var bindings: [String: LilaType] = [:]
        if expectedType == nil, let hintE = tryErrorHint,
           case .generic("Result", let retArgs) = returnType, retArgs.count == 2 {
            let paramNames = Set(typeParams.map(\.name))
            _ = unifyType(pattern: retArgs[1], concrete: hintE, typeParamNames: paramNames, bindings: &bindings, allowTopLevelPointerCoercion: false)
        }
        return bindings
    }

    private static func checkArgumentLabels(args: [LilaCallArg], params: [LilaParam]) throws {
        for (arg, param) in zip(args, params) {
            if let label = arg.label, label != param.name {
                throw LilaCompileError.typeMismatch(expected: param.name, actual: label)
            }
        }
    }

    private static func nonMethodLifetimeSources(
        sig: CheckedFunctionSig,
        returnType: LilaType,
        ctx: CheckContext
    ) -> [LilaLifetimeSource]? {
        effectiveLifetimeSources(
            explicit: sig.annotations.lifetime,
            isMethod: false,
            isMutatingMethod: false,
            returnType: returnType,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        )
    }

    private static func applyNonMethodCallProvenance(
        params: [LilaParam],
        returnType: LilaType,
        args: [LilaCallArg],
        argProvenances: [TwoComponentProvenance],
        lifetimeSources: [LilaLifetimeSource]?,
        ctx: inout CheckContext
    ) {
        let argPaths = args.map { resolveAccessPath(for: $0.expr, ctx: ctx) }
        ctx.lastExprProvenance = computeCallProvenance(
            lifetimeSources: lifetimeSources,
            params: params,
            receiverPath: nil,
            receiverProvenance: .empty,
            returnIsMutable: containsMutableLocal(returnType, ctx: ctx),
            argPaths: argPaths,
            argProvenances: argProvenances,
            argExprs: args.map(\.expr),
            ctx: ctx
        )
    }

    private static func checkResolvedFunctionSignatureCall(
        sig: CheckedFunctionSig,
        callName: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
        preboundTypeArgs: [String: LilaType] = [:],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if sig.definingScopeDepth > 0,
           let callableDepth = ctx.callable.scopeDepth,
           callableDepth > sig.definingScopeDepth,
           ctx.callable.key != "func:\(sig.callGraphID)" {
            ctx.program.capturedNestedFunctionCanonicals.insert(sig.canonicalName)
        }
        if !sig.typeParams.isEmpty {
            return try checkGenericFunctionCall(
                sig: sig,
                explicitTypeArgs: explicitTypeArgs,
                args: args,
                expectedType: expectedType,
                tryErrorHint: tryErrorHint,
                preboundTypeArgs: preboundTypeArgs,
                ctx: &ctx
            )
        }
        if let typeArgs = explicitTypeArgs {
            throw LilaCompileError.genericArgumentCountMismatch(name: callName, expected: 0, actual: typeArgs.count)
        }
        if sig.isComptime && !ctx.callable.isInComptimeContext {
            throw LilaCompileError.comptimeUnsupportedOperation(
                "compile-time function '\(callName)' can only be called inside a 'comptime' context"
            )
        }
        let fnEff = effectiveEffects(for: sig)
        let allowContainedLocal = ctx.callable.isPure && fnEff == .contained
        try checkDirectCallableEffects(
            sig: sig,
            operation: "calling '\(callName)'",
            pureOperation: "'\(callName)'",
            allowContainedLocalCallInPure: allowContainedLocal,
            ctx: &ctx
        )
        let defaultCtx = DefaultArgEvalContext.forFunction(sig)
        let slots = try resolveCallArguments(
            args: args,
            params: sig.params,
            callableName: callName,
            bypassRulesForTypespec: !args.isEmpty && args.allSatisfy(\.isTypespecResolved),
            ctx: ctx
        )
        let fullArgs = slots.map(\.arg)
        if !sig.params.contains(where: \.isComptime) {
            let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
                fullArgs,
                params: sig.params,
                calleeEffects: fnEff,
                defaultContext: defaultCtx,
                ctx: &ctx
            )
            if allowContainedLocal && !isContainedDirectCallLocalSafe(
                params: sig.params,
                args: fullArgs,
                argProvenances: argProvenances,
                ctx: ctx
            ) {
                throw LilaCompileError.pureViolation(
                    reason: "pure function cannot call '@effects(Contained)' function '\(callName)' on external mutable state"
                )
            }
            recordAdaptsCallMutationTargets(
                params: sig.params,
                args: fullArgs,
                argProvenances: argProvenances,
                ctx: ctx
            )
            let lifetimeSources = nonMethodLifetimeSources(sig: sig, returnType: sig.returnType, ctx: ctx)
            try checkLifetimeArgsNotMultipleMut(
                lifetimeSources: lifetimeSources,
                params: sig.params,
                targetExpr: nil,
                args: fullArgs,
                ctx: ctx
            )
            applyNonMethodCallProvenance(
                params: sig.params,
                returnType: sig.returnType,
                args: fullArgs,
                argProvenances: argProvenances,
                lifetimeSources: lifetimeSources,
                ctx: &ctx
            )
            if sig.canonicalName == LilaStdlibNames.takeMove {
                recordTakeMoveSourceEmptied(args: fullArgs, ctx: &ctx)
            }
            return (.call(name: sig.canonicalName, args: loweredArgs), sig.returnType)
        }
        var evalOrder: [Int] = []
        evalOrder.reserveCapacity(fullArgs.count)
        for i in 0..<fullArgs.count where !fullArgs[i].isDefault { evalOrder.append(i) }
        for i in 0..<fullArgs.count where fullArgs[i].isDefault { evalOrder.append(i) }
        var preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?] = Array(repeating: nil, count: fullArgs.count)
        var preCheckedProvenances: [TwoComponentProvenance] = Array(repeating: .empty, count: fullArgs.count)
        var invMeta: [ArgInvocationMeta] = Array(
            repeating: ArgInvocationMeta(origin: nil, isAbstract: false, containsLocal: false),
            count: fullArgs.count
        )
        for i in evalOrder {
            let arg = fullArgs[i]
            let expectedExprType = expectedExprHint(for: sig.params[i].type)
            let checked: (LilaExpr, LilaType, IsolationOrigin?, TwoComponentProvenance, ArgInvocationMeta)
            if arg.isDefault {
                checked = try withCalleeDefaultScope(defaultCtx, ctx: &ctx) { ctx in
                    ctx.lastExprProvenance = .empty
                    let (cExpr, cType, cIso) = try checkExprFull(arg.expr, expectedType: expectedExprType, ctx: &ctx)
                    let argProv = ctx.lastExprProvenance
                    return (
                        cExpr, cType, cIso, argProv,
                        ArgInvocationMeta(
                            origin: ctx.lastExprInvocationOrigin,
                            isAbstract: ctx.lastExprIsAbstractComptimeInvocation,
                            containsLocal: ctx.lastExprContainsLocalAccess,
                            provenance: argProv
                        )
                    )
                }
            } else {
                ctx.lastExprProvenance = .empty
                let (cExpr, cType, cIso): (LilaExpr, LilaType, IsolationOrigin?)
                if arg.marker == .take {
                    let prevTake = ctx.isCheckingTakeCallArg
                    ctx.isCheckingTakeCallArg = true
                    defer { ctx.isCheckingTakeCallArg = prevTake }
                    (cExpr, cType, cIso) = try checkExprFull(arg.expr, expectedType: expectedExprType, ctx: &ctx)
                } else {
                    (cExpr, cType, cIso) = try checkExprFull(arg.expr, expectedType: expectedExprType, ctx: &ctx)
                }
                let argProv = ctx.lastExprProvenance
                checked = (
                    cExpr, cType, cIso, argProv,
                    ArgInvocationMeta(
                        origin: ctx.lastExprInvocationOrigin,
                        isAbstract: ctx.lastExprIsAbstractComptimeInvocation,
                        containsLocal: ctx.lastExprContainsLocalAccess,
                        provenance: argProv
                    )
                )
            }
            preChecked[i] = (checked.0, checked.1, checked.2)
            preCheckedProvenances[i] = checked.3
            invMeta[i] = checked.4
        }
        let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
            fullArgs,
            params: sig.params,
            preChecked: preChecked,
            preCheckedProvenances: preCheckedProvenances,
            calleeEffects: fnEff,
            defaultContext: defaultCtx,
            ctx: &ctx
        )
        if allowContainedLocal && !isContainedDirectCallLocalSafe(
            params: sig.params,
            args: fullArgs,
            argProvenances: argProvenances,
            ctx: ctx
        ) {
            throw LilaCompileError.pureViolation(
                reason: "pure function cannot call '@effects(Contained)' function '\(callName)' on external mutable state"
            )
        }
        recordAdaptsCallMutationTargets(
            params: sig.params,
            args: fullArgs,
            argProvenances: argProvenances,
            ctx: ctx
        )
        let (specializedExpr, specializedRet) = try specializeAndEmitFunctionCall(
            sig: sig,
            typeArgs: [],
            bindings: [:],
            subParams: sig.params,
            subRet: sig.returnType,
            loweredArgs: loweredArgs,
            invMeta: invMeta,
            ctx: &ctx
        )
        let lifetimeSources = nonMethodLifetimeSources(sig: sig, returnType: specializedRet, ctx: ctx)
        try checkLifetimeArgsNotMultipleMut(
            lifetimeSources: lifetimeSources,
            params: sig.params,
            targetExpr: nil,
            args: fullArgs,
            ctx: ctx
        )
        applyNonMethodCallProvenance(
            params: sig.params,
            returnType: specializedRet,
            args: fullArgs,
            argProvenances: argProvenances,
            lifetimeSources: lifetimeSources,
            ctx: &ctx
        )
        return (specializedExpr, specializedRet)
    }

    private static func checkGenericFunctionCall(
        sig: CheckedFunctionSig,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
        preboundTypeArgs: [String: LilaType] = [:],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let (expr, retType, _, _) = try checkGenericFunctionCallInternal(
            sig: sig,
            explicitTypeArgs: explicitTypeArgs,
            args: args,
            expectedType: expectedType,
            tryErrorHint: tryErrorHint,
            checkEffectsAtCallSite: true,
            rejectAllIsolation: false,
            preboundTypeArgs: preboundTypeArgs,
            ctx: &ctx
        )
        return (expr, retType)
    }

    static func checkGenericFunctionAliasCall(
        gfa: CheckedGenericFunctionAlias,
        callName: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
        checkEffectsAtCallSite: Bool,
        rejectAllIsolation: Bool,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, returnType: LilaType, params: [LilaParam], invMeta: [ArgInvocationMeta]) {
        let sig = gfa.targetFunction
        if gfa.aliasTypeParams.isEmpty {
            if let explicit = explicitTypeArgs {
                throw LilaCompileError.genericArgumentCountMismatch(name: callName, expected: 0, actual: explicit.count)
            }
            return try checkGenericFunctionCallInternal(
                sig: sig,
                explicitTypeArgs: gfa.targetTypeArgs,
                args: args,
                expectedType: expectedType,
                tryErrorHint: tryErrorHint,
                checkEffectsAtCallSite: checkEffectsAtCallSite,
                rejectAllIsolation: rejectAllIsolation,
                ctx: &ctx
            )
        }
        if let explicit = explicitTypeArgs {
            guard explicit.count == gfa.aliasTypeParams.count else {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: callName,
                    expected: gfa.aliasTypeParams.count,
                    actual: explicit.count
                )
            }
            let aliasBindings = Dictionary(uniqueKeysWithValues: zip(gfa.aliasTypeParams.map(\.name), explicit))
            let mappedArgs = try gfa.targetTypeArgs.map {
                try substituteType($0, map: aliasBindings, selfType: nil, ctx: ctx)
            }
            return try checkGenericFunctionCallInternal(
                sig: sig,
                explicitTypeArgs: mappedArgs,
                args: args,
                expectedType: expectedType,
                tryErrorHint: tryErrorHint,
                checkEffectsAtCallSite: checkEffectsAtCallSite,
                rejectAllIsolation: rejectAllIsolation,
                ctx: &ctx
            )
        }
        if sig.isComptime && !ctx.callable.isInComptimeContext {
            throw LilaCompileError.comptimeUnsupportedOperation(
                "compile-time function '\(callName)' can only be called inside a 'comptime' context"
            )
        }
        if checkEffectsAtCallSite {
            try checkDirectCallableEffects(sig: sig, operation: "calling '\(callName)'", pureOperation: "'\(callName)'", ctx: &ctx)
        }
        let synSig = try makeSyntheticSig(for: gfa, ctx: ctx)
        let aliasSlots = try resolveCallArguments(
            args: args,
            params: synSig.params,
            callableName: callName,
            ctx: ctx
        )
        let explicitAliasSlots = aliasSlots.filter { $0.sourceArgIndex != nil }
        let initialBindings = initialTypeBindingsFromTryHint(
            typeParams: synSig.typeParams,
            returnType: synSig.returnType,
            expectedType: expectedType,
            tryErrorHint: tryErrorHint
        )
        let (aliasBindings, explicitPreChecked, explicitInvMeta) = try inferTypeArgumentsWithMeta(
            targetName: callName,
            typeParams: synSig.typeParams,
            explicitTypeArgs: nil,
            paramTypes: explicitAliasSlots.map { $0.param.type },
            argExprs: explicitAliasSlots.map { $0.arg.expr },
            returnPattern: synSig.returnType,
            expectedReturnType: expectedType,
            initialBindings: initialBindings,
            ctx: &ctx
        )
        var preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?] = Array(repeating: nil, count: synSig.params.count)
        var invMeta: [ArgInvocationMeta] = Array(
            repeating: ArgInvocationMeta(origin: nil, isAbstract: false, containsLocal: false),
            count: synSig.params.count
        )
        for (pos, slot) in explicitAliasSlots.enumerated() {
            preChecked[slot.paramIndex] = explicitPreChecked[pos]
            invMeta[slot.paramIndex] = explicitInvMeta[pos]
        }
        let mappedArgs = try gfa.targetTypeArgs.map {
            try substituteType($0, map: aliasBindings, selfType: nil, ctx: ctx)
        }
        return try checkGenericFunctionCallInternal(
            sig: sig,
            explicitTypeArgs: mappedArgs,
            args: args,
            expectedType: expectedType,
            tryErrorHint: tryErrorHint,
            checkEffectsAtCallSite: checkEffectsAtCallSite,
            rejectAllIsolation: rejectAllIsolation,
            precomputedArgs: (preChecked: preChecked, invMeta: invMeta),
            ctx: &ctx
        )
    }

    static func checkGenericFunctionCallInternal(
        sig: CheckedFunctionSig,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
        checkEffectsAtCallSite: Bool,
        rejectAllIsolation: Bool,
        precomputedArgs: (
            preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?],
            invMeta: [ArgInvocationMeta]
        )? = nil,
        preboundTypeArgs: [String: LilaType] = [:],
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, returnType: LilaType, params: [LilaParam], invMeta: [ArgInvocationMeta]) {
        if sig.isComptime && !ctx.callable.isInComptimeContext {
            throw LilaCompileError.comptimeUnsupportedOperation(
                "compile-time function '\(sig.canonicalName)' can only be called inside a 'comptime' context"
            )
        }
        let genEff = effectiveEffects(for: sig)
        let allowContainedLocal = ctx.callable.isPure && genEff == .contained
        let adaptsCalleeInAdaptsScope = ctx.callable.isAdaptsScope && sig.annotations.adaptsEffects
        let deferredDefaultHelper = isUnannotatedTypespecDefaultHelper(sig, env: ctx.program.env)
        if checkEffectsAtCallSite && !deferredDefaultHelper {
            if adaptsCalleeInAdaptsScope {
                try ctx.withAdaptingOperation { inner in
                    try checkDirectCallableEffects(
                        sig: sig,
                        operation: "calling '\(sig.canonicalName)'",
                        pureOperation: "'\(sig.canonicalName)'",
                        allowContainedLocalCallInPure: allowContainedLocal,
                        ctx: &inner
                    )
                }
            } else {
                try checkDirectCallableEffects(
                    sig: sig,
                    operation: "calling '\(sig.canonicalName)'",
                    pureOperation: "'\(sig.canonicalName)'",
                    allowContainedLocalCallInPure: allowContainedLocal,
                    ctx: &ctx
                )
            }
        }
        let slots = try resolveCallArguments(
            args: args,
            params: sig.params,
            callableName: sig.canonicalName,
            bypassRulesForTypespec: !args.isEmpty && args.allSatisfy(\.isTypespecResolved),
            ctx: ctx
        )
        let explicitSlots = slots.filter { $0.sourceArgIndex != nil }
        let bindings: [String: LilaType]
        let preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]
        let invMeta: [ArgInvocationMeta]
        if let pre = precomputedArgs, let explicit = explicitTypeArgs {
            guard explicit.count == sig.typeParams.count else {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: sig.canonicalName,
                    expected: sig.typeParams.count,
                    actual: explicit.count
                )
            }
            var map: [String: LilaType] = [:]
            for (i, tp) in sig.typeParams.enumerated() { map[tp.name] = explicit[i] }
            bindings = map
            preChecked = pre.preChecked
            invMeta = pre.invMeta
        } else {
            var initialBindings = initialTypeBindingsFromTryHint(
                typeParams: sig.typeParams,
                returnType: sig.returnType,
                expectedType: expectedType,
                tryErrorHint: tryErrorHint
            )
            for (name, type) in preboundTypeArgs {
                initialBindings[name] = type
            }
            let (inferredBindings, explicitPreChecked, explicitInvMeta) = try inferTypeArgumentsWithMeta(
                targetName: sig.canonicalName,
                typeParams: sig.typeParams,
                explicitTypeArgs: explicitTypeArgs,
                paramTypes: explicitSlots.map { $0.param.type },
                argExprs: explicitSlots.map { $0.arg.expr },
                returnPattern: sig.returnType,
                expectedReturnType: expectedType,
                initialBindings: initialBindings,
                ctx: &ctx
            )
            bindings = inferredBindings
            var fullPre: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?] = Array(repeating: nil, count: sig.params.count)
            var fullMeta: [ArgInvocationMeta] = Array(
                repeating: ArgInvocationMeta(origin: nil, isAbstract: false, containsLocal: false),
                count: sig.params.count
            )
            for (pos, slot) in explicitSlots.enumerated() {
                fullPre[slot.paramIndex] = explicitPreChecked[pos]
                fullMeta[slot.paramIndex] = explicitInvMeta[pos]
            }
            preChecked = fullPre
            invMeta = fullMeta
        }

        if rejectAllIsolation {
            for pre in preChecked {
                if let (_, _, maybeOrigin) = pre, let origin = maybeOrigin {
                    throw LilaCompileError.isolationError(
                        "isolated data '\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to an invocation"
                    )
                }
            }
        }

        var typeArgs: [LilaType] = []
        typeArgs.reserveCapacity(sig.typeParams.count)
        for tp in sig.typeParams {
            guard let bound = bindings[tp.name] else {
                if tp.isComptime {
                    throw LilaCompileError.comptimeArgumentRequired(param: tp.name, target: sig.canonicalName)
                }
                throw LilaCompileError.cannotInferTypeArgument(param: tp.name, target: sig.canonicalName)
            }
            typeArgs.append(bound)
        }
        try validateGenericTypeArguments(sig: sig, typeArgs: typeArgs, ctx: &ctx)
        if checkEffectsAtCallSite {
            let extra = channelReceiverTeardownExtraEffects(
                canonicalName: sig.canonicalName,
                elementType: typeArgs.first,
                ctx: ctx
            )
            if !extra.isPure {
                try requireEffects(
                    LilaEffectSet.channelsRecv.union(extra),
                    operation: "calling '\(sig.canonicalName)'",
                    ctx: &ctx
                )
                try requirePureCall(
                    calleeIsPure: false,
                    operation: "'\(sig.canonicalName)'",
                    ctx: &ctx
                )
            }
            let pipeExtra = pipeCombinatorTeardownExtraEffects(
                canonicalName: sig.canonicalName,
                typeArgs: typeArgs,
                ctx: ctx
            )
            if !pipeExtra.isPure {
                let requiredPipeEffects = effectiveEffects(for: sig).union(pipeExtra)
                try requireEffects(
                    requiredPipeEffects,
                    operation: "calling '\(sig.canonicalName)'",
                    ctx: &ctx
                )
                try requirePureCall(
                    calleeIsPure: false,
                    operation: "'\(sig.canonicalName)'",
                    ctx: &ctx
                )
            }
            let moveSliceExtra = moveSliceFreeCallExtraEffects(
                canonicalName: sig.canonicalName,
                typeArgs: typeArgs,
                ctx: ctx
            )
            if !moveSliceExtra.isPure {
                let requiredMoveEffects = effectiveEffects(for: sig).union(moveSliceExtra)
                try requireEffects(
                    requiredMoveEffects,
                    operation: "calling '\(sig.canonicalName)'",
                    ctx: &ctx
                )
                try requirePureCall(
                    calleeIsPure: false,
                    operation: "'\(sig.canonicalName)'",
                    ctx: &ctx
                )
            }
        }

        let subParams = try sig.params.map {
            LilaParam(
                name: $0.name,
                type: try substituteType($0.type, map: bindings, selfType: nil, ctx: ctx),
                isTake: $0.isTake,
                isComptime: $0.isComptime,
                isMutable: $0.isMutable,
                defaultValue: try $0.defaultValue.map { try substituteExpr($0, map: bindings, selfType: nil, ctx: ctx) },
                isGenericTake: $0.isTake && (containsAnyTypeParam($0.type, Set(bindings.keys)) || isAbstractType($0.type, ctx: ctx))
            )
        }
        let subRet = try substituteType(sig.returnType, map: bindings, selfType: nil, ctx: ctx)
        let fullArgs = slots.map { slot -> LilaCallArg in
            if slot.sourceArgIndex == nil, let subDefault = subParams[slot.paramIndex].defaultValue {
                return LilaCallArg(label: nil, marker: .none, expr: subDefault, origin: .defaultArg)
            }
            return slot.arg
        }

        let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
            fullArgs,
            params: subParams,
            preChecked: preChecked,
            preCheckedProvenances: invMeta.map(\.provenance),
            calleeEffects: genEff,
            defaultContext: .forFunction(sig),
            ctx: &ctx
        )
        if checkEffectsAtCallSite && allowContainedLocal && !isContainedDirectCallLocalSafe(
            params: subParams,
            args: fullArgs,
            argProvenances: argProvenances,
            ctx: ctx
        ) {
            throw LilaCompileError.pureViolation(
                reason: "pure function cannot call '@effects(Contained)' function '\(sig.canonicalName)' on external mutable state"
            )
        }
        if checkEffectsAtCallSite && adaptsCalleeInAdaptsScope,
           ctx.callable.adaptsBaseEffects.isPure,
           !isContainedDirectCallLocalSafe(
               params: subParams,
               args: fullArgs,
               argProvenances: argProvenances,
               ctx: ctx
           ) {
            throw LilaCompileError.pureViolation(
                reason: "pure function cannot call '@effects(Contained)' function '\(sig.canonicalName)' on external mutable state"
            )
        }
        recordAdaptsCallMutationTargets(
            params: subParams,
            args: fullArgs,
            argProvenances: argProvenances,
            ctx: ctx
        )

        let (callExpr, finalRet) = try specializeAndEmitFunctionCall(
            sig: sig,
            typeArgs: typeArgs,
            bindings: bindings,
            subParams: subParams,
            subRet: subRet,
            loweredArgs: loweredArgs,
            invMeta: invMeta,
            ctx: &ctx
        )
        if checkEffectsAtCallSite && sig.annotations.adaptsEffects {
            if let resolved = adaptsSummaryFromCallExpr(callExpr, ctx: ctx) {
                if ctx.callable.isAdaptsScope {
                    propagateAdaptsSummary(
                        resolved.summary,
                        calleeKey: "func:\(resolved.name)",
                        params: subParams,
                        args: fullArgs,
                        argProvenances: argProvenances,
                        ctx: ctx
                    )
                } else {
                    try enforceAdaptsSpecializationAtCallSite(
                        summary: resolved.summary,
                        calleeDisplayName: sig.canonicalName,
                        params: subParams,
                        args: fullArgs,
                        argProvenances: argProvenances,
                        ctx: &ctx
                    )
                }
            } else if ctx.callable.isAdaptsScope,
                      let calleeName = adaptsCallExprName(callExpr) {
                registerAdaptsDependencyEdge(
                    calleeKey: "func:\(calleeName)",
                    args: fullArgs,
                    argProvenances: argProvenances,
                    ctx: ctx
                )
            }
        }
        let lifetimeSources = nonMethodLifetimeSources(sig: sig, returnType: finalRet, ctx: ctx)
        try checkLifetimeArgsNotMultipleMut(
            lifetimeSources: lifetimeSources,
            params: subParams,
            targetExpr: nil,
            args: fullArgs,
            ctx: ctx
        )
        applyNonMethodCallProvenance(
            params: subParams,
            returnType: finalRet,
            args: fullArgs,
            argProvenances: argProvenances,
            lifetimeSources: lifetimeSources,
            ctx: &ctx
        )
        if sig.canonicalName == LilaStdlibNames.takeMove {
            recordTakeMoveSourceEmptied(args: fullArgs, ctx: &ctx)
        }
        return (callExpr, finalRet, subParams, invMeta)
    }

    /// `takeMove(mut arr)` empties a local Array in place via a mutable borrow,
    /// so the source binding remains usable/reassignable but its scope-exit drop
    /// no longer owns any pre-detach elements. Track that fact in flow state and
    /// invalidate it on any non-read access (reassignment, mutation, or mutable
    /// borrow escape).
    private static func recordTakeMoveSourceEmptied(args: [LilaCallArg], ctx: inout CheckContext) {
        guard let first = args.first else { return }
        let varName: String?
        switch first.expr {
        case .mutBorrow(let inner):
            if case .variable(let name) = inner {
                varName = name
            } else {
                varName = nil
            }
        case .variable(let name) where first.marker == .mut:
            varName = name
        default:
            varName = nil
        }
        guard let name = varName,
              let (binding, depth) = ctx.program.env.lookupVariableWithDepth(name),
              depth > 0,
              binding.isMutable,
              case .generic(let base, _) = binding.type,
              base == LilaStdlibNames.array else { return }
        ctx.flow.definitelyEmptiedCollections.insert(VarKey(scopeDepth: depth, name: name))
    }

    private static func invocationMeta(at index: Int, in invMeta: [ArgInvocationMeta]) -> ArgInvocationMeta {
        index < invMeta.count
            ? invMeta[index]
            : ArgInvocationMeta(origin: nil, isAbstract: false, containsLocal: false)
    }

    private static func validateAbstractComptimeInvocations(
        sig: CheckedFunctionSig,
        subParams: [LilaParam],
        invMeta: [ArgInvocationMeta]
    ) throws {
        for (i, param) in subParams.enumerated() where param.isComptime {
            let meta = invocationMeta(at: i, in: invMeta)
            if !meta.isAbstract {
                if case .unknown(let reason)? = meta.origin {
                    throw LilaCompileError.invocationNotStaticallyUnique(
                        "argument for 'comptime' parameter '\(param.name)' of '\(sig.canonicalName)' is not statically unique: \(reason)"
                    )
                }
                if case .unique = meta.origin {
                    continue
                }
                throw LilaCompileError.invocationNotStaticallyUnique(
                    "argument for 'comptime' parameter '\(param.name)' of '\(sig.canonicalName)' must be a statically unique invocation"
                )
            }
        }
    }

    private static func collectComptimeParamDescriptors(
        sig: CheckedFunctionSig,
        subParams: [LilaParam],
        invMeta: [ArgInvocationMeta]
    ) throws -> [String: InvocationDescriptor] {
        var descriptors: [String: InvocationDescriptor] = [:]
        for (i, param) in subParams.enumerated() where param.isComptime {
            let meta = invocationMeta(at: i, in: invMeta)
            guard case .unique(let desc)? = meta.origin else {
                let reason: String
                if case .unknown(let r)? = meta.origin {
                    reason = r
                } else {
                    reason = "expression is not a statically known invocation"
                }
                throw LilaCompileError.invocationNotStaticallyUnique(
                    "argument for 'comptime' parameter '\(param.name)' of '\(sig.canonicalName)' is not statically unique: \(reason)"
                )
            }
            descriptors[param.name] = desc
        }
        return descriptors
    }

    private static func specializeAndEmitFunctionCall(
        sig: CheckedFunctionSig,
        typeArgs: [LilaType],
        bindings: [String: LilaType],
        subParams: [LilaParam],
        subRet: LilaType,
        loweredArgs: [LilaCallArg],
        invMeta: [ArgInvocationMeta],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let hasComptimeParams = subParams.contains(where: \.isComptime)
        let isAbstractContext = !ctx.callable.activeTypeParams.isEmpty
            || !typeArgs.allSatisfy({ isConcreteType($0, ctx: ctx) })
            || (hasComptimeParams && ctx.callable.isCheckingAbstractComptimeFunction)

        if isAbstractContext {
            try validateAbstractComptimeInvocations(sig: sig, subParams: subParams, invMeta: invMeta)
            if typeArgs.isEmpty {
                return (.call(name: sig.canonicalName, args: loweredArgs), subRet)
            }
            return (.genericCall(name: sig.canonicalName, typeArgs: typeArgs, args: loweredArgs), subRet)
        }

        let comptimeParamDescriptors: [String: InvocationDescriptor]
        if hasComptimeParams {
            comptimeParamDescriptors = try collectComptimeParamDescriptors(
                sig: sig,
                subParams: subParams,
                invMeta: invMeta
            )
        } else {
            comptimeParamDescriptors = [:]
        }
        let callerAllowedEffects = ctx.callable.allowedEffects
        let tracksCallerEffects: Bool = {
            if isUnannotatedTypespecDefaultHelper(sig, env: ctx.program.env) { return true }
            if !comptimeParamDescriptors.isEmpty { return true }
            guard let rawBody = sig.rawBody else { return false }
            return containsCallerEffectsReflect(rawBody, env: ctx.program.env, rootName: sig.canonicalName)
        }()
        let effFp: String
        if callerAllowedEffects.isPure {
            effFp = "Pure"
        } else if callerAllowedEffects.isContained {
            effFp = "Contained"
        } else {
            effFp = callerAllowedEffects.names.joined(separator: ",")
        }
        var monoName = sig.canonicalName
        if !typeArgs.isEmpty {
            monoName += "__mono<\(typeArgs.map(mangleType).joined(separator: ","))>"
        }
        if !comptimeParamDescriptors.isEmpty {
            var invFpParts: [String] = []
            invFpParts.reserveCapacity(subParams.count)
            for param in subParams where param.isComptime {
                guard let desc = comptimeParamDescriptors[param.name] else {
                    throw LilaCompileError.invalidComptimeParameter(
                        name: param.name,
                        reason: "missing invocation descriptor for compile-time parameter"
                    )
                }
                invFpParts.append(desc.fingerprint)
            }
            let invFp = invFpParts.joined(separator: ";")
            monoName += "__inv<\(invFp)>__eff<\(effFp)>"
        } else if tracksCallerEffects {
            monoName += "__eff<\(effFp)>"
        }
        let monoKey = "func:\(monoName)"

        try instantiateMonomorphizedFunctionIfNeeded(
            sig: sig,
            typeArgs: typeArgs,
            bindings: bindings,
            subParams: subParams,
            subRet: subRet,
            comptimeParamDescriptors: comptimeParamDescriptors,
            monoName: monoName,
            monoKey: monoKey,
            callerAllowedEffects: callerAllowedEffects,
            tracksCallerEffects: tracksCallerEffects,
            ctx: &ctx
        )
        return (.call(name: monoName, args: loweredArgs), subRet)
    }

    private static func instantiateMonomorphizedFunctionIfNeeded(
        sig: CheckedFunctionSig,
        typeArgs: [LilaType],
        bindings: [String: LilaType],
        subParams: [LilaParam],
        subRet: LilaType,
        comptimeParamDescriptors: [String: InvocationDescriptor],
        monoName: String,
        monoKey: String,
        callerAllowedEffects: LilaEffectSet,
        tracksCallerEffects: Bool,
        ctx: inout CheckContext
    ) throws {
        guard ctx.program.env.instantiatedFunctions[monoName] == nil else { return }
        // Recursive call to currently monomorphizing function (e.g. from type readiness).
        guard !ctx.program.activeMonoKeys.contains(monoName) else { return }
        if let currentExpr = ctx.currentExpression,
           let callSpan = ctx.syntaxContext?.resolve(expr: currentExpr, consume: false) {
            ctx.program.env.monomorphizedCallSpans[monoName] = callSpan
        }
        guard ctx.program.activeMonoKeys.count < 32 else {
            let baseDisplay = LilaDiagnosticFormatting.callableDisplayName(sig.canonicalName)
            let display = typeArgs.isEmpty
                ? baseDisplay
                : "\(baseDisplay)<\(typeArgs.map(\.descriptionName).joined(separator: ", "))>"
            throw LilaCompileError.genericRecursionLimitExceeded(display)
        }
        ctx.program.activeMonoKeys.append(monoName)
        defer { ctx.program.activeMonoKeys.removeLast() }
        var instantiationCompleted = false
        defer {
            if !instantiationCompleted {
                ctx.program.env.instantiatedFunctions[monoName] = nil
                ctx.program.env.specializedInvocationParams[monoName] = nil
                ctx.program.env.specializedCallerEffects[monoName] = nil
            }
        }

        for ta in typeArgs {
            try ensureTypeReady(ta, ctx: &ctx)
        }
        try ensureTypeReady(subRet, ctx: &ctx)
        for p in subParams {
            if sig.canonicalName == LilaStdlibNames.takeMove,
               case .pointer(.local(isMutable: true), let pointee) = p.type,
               case .generic(let baseName, _) = pointee,
               baseName == LilaStdlibNames.array {
                try ensureTypeReady(pointee, ctx: &ctx)
            } else {
                try ensureTypeReady(p.type, ctx: &ctx)
            }
        }

        let cacheKey = LilaCacheKeys.functionSpecializationKey(
            sig: sig,
            typeArgs: typeArgs,
            subParams: subParams,
            subRet: subRet,
            comptimeParamDescriptors: comptimeParamDescriptors,
            monoName: monoName,
            trackedCallerEffects: tracksCallerEffects ? callerAllowedEffects : nil,
            ctx: ctx
        )
        if let cacheKey, let cached = LilaCompilationCache.shared.lookupFunctionSpecialization(key: cacheKey),
           cached.canApply(to: ctx) {
            cached.apply(to: &ctx)
            instantiationCompleted = true
            return
        }
        let cacheJournal = cacheKey != nil ? LilaCheckStateJournal.begin(on: ctx) : nil

        let concreteStaticOwnerType: LilaType? = try sig.staticOwnerType.map {
            try substituteType($0, map: bindings, selfType: nil, ctx: ctx)
        }
        ctx.program.env.instantiatedFunctions[monoName] = CheckedFunctionSig(
            annotations: sig.annotations,
            isComptime: sig.isComptime,
            canonicalName: monoName,
            typeParams: [],
            params: subParams,
            returnType: subRet,
            rawBody: nil,
            definingScopeDepth: sig.definingScopeDepth,
            staticOwnerName: sig.staticOwnerName,
            staticOwnerType: concreteStaticOwnerType
        )
        if !comptimeParamDescriptors.isEmpty {
            ctx.program.env.specializedInvocationParams[monoName] = comptimeParamDescriptors
        }
        if tracksCallerEffects {
            ctx.program.env.specializedCallerEffects[monoName] = callerAllowedEffects
        }

        let capturedLocalScope = captureLocalNominalScope(
            for: typeArgs + subParams.map(\.type) + [subRet] + [concreteStaticOwnerType].compactMap { $0 },
            from: ctx.program.env.scopes
        )
        let depth = min(sig.definingScopeDepth, ctx.program.env.scopes.count - 1)
        let savedScopes = Array(ctx.program.env.scopes.dropFirst(depth + 1))
        ctx.program.env.scopes = Array(ctx.program.env.scopes.prefix(depth + 1))
        var whereOwners = Set(collectObjectWhereOwners(in: subParams.map(\.type) + [subRet] + typeArgs))
        if let r = sig.canonicalName.range(of: ".where.") {
            whereOwners.insert(String(sig.canonicalName[..<r.lowerBound]))
        }
        var pushedWhereScopes = 0
        for owner in whereOwners.sorted() {
            if let ws = ctx.program.env.objectWhereScopes[owner] {
                ctx.program.env.scopes.append(ws)
                pushedWhereScopes += 1
            }
        }
        if let capturedLocalScope {
            ctx.program.env.scopes.append(capturedLocalScope)
            pushedWhereScopes += 1
        }
        defer {
            for _ in 0..<pushedWhereScopes {
                ctx.program.env.popScope()
            }
            ctx.program.env.scopes.append(contentsOf: savedScopes)
        }

        let rawBody = sig.rawBody ?? []
        let rawWhere = sig.rawWhereDecls ?? []
        let isDeferredTemplate = containsComptimeControlFlow(rawBody) || containsComptimeControlFlow(rawWhere)

        let loweredBody = try ctx.withMonomorphizedBody(isDeferredComptimeTemplate: isDeferredTemplate) { ctx -> [LilaStmt] in
            ctx.flow.resetForCallable()
            ctx.callable.key = monoKey
            ctx.callable.syncObjectName = nil
            ctx.callable.isInsideSyncContext = false
            ctx.bindTypeParams([], clearExisting: true)
            ctx.callable.returnType = subRet
            ctx.callable.objectType = sig.staticOwnerName
            ctx.callable.selfType = concreteStaticOwnerType
            ctx.callable.selfMode = nil
            ctx.lastExprProvenance = .empty
            ctx.callable.lifetime = effectiveLifetimeSources(
                explicit: sig.annotations.lifetime,
                isMethod: false,
                isMutatingMethod: false,
                returnType: subRet,
                env: ctx.program.env,
                activeTypeParams: ctx.callable.activeTypeParams
            )
            ctx.callable.isInStructDeinit = false
            ctx.callable.associatedTypes = [:]
            ctx.callable.isInComptimeContext = sig.isComptime
            ctx.callable.isCheckingComptimeFn = sig.isComptime
            ctx.callable.activeComptimeParamDescriptors = comptimeParamDescriptors
            ctx.callable.strictness = ctx.program.declStrictness[sig.canonicalName] ?? ctx.program.entryStrictness
            ctx.callable.allowedWarnings = (ctx.program.declAllowedWarnings[sig.canonicalName] ?? .empty).union(sig.annotations.allowedWarnings)
            let baseAllowed = isUnannotatedTypespecDefaultHelper(sig, env: ctx.program.env)
                ? callerAllowedEffects
                : (sig.isComptime
                    ? sig.annotations.effectiveEffects(default: .contained)
                    : sig.annotations.effectiveEffects(default: .unannotatedDefault))
            let extraTeardown = channelReceiverBodyExtraEffects(
                canonicalName: sig.canonicalName,
                elementType: typeArgs.count == 1 ? typeArgs[0] : nil,
                ctx: ctx
            ).union(
                pipeBodyExtraEffects(
                    canonicalName: sig.canonicalName,
                    typeArgs: typeArgs,
                    ctx: ctx
                )
            )
            let adaptsCollector = sig.annotations.adaptsEffects
                ? LilaAdaptsEffectCollector(baseEffects: baseAllowed)
                : nil
            if let adaptsCollector {
                registerAdaptsCollectorForRecipe(
                    key: monoKey,
                    baseEffects: baseAllowed,
                    params: subParams,
                    selfIsMutatingOrConsuming: false,
                    collector: adaptsCollector,
                    ctx: ctx
                )
            }
            ctx.callable.allowedEffects = sig.annotations.adaptsEffects
                ? .all
                : baseAllowed.union(extraTeardown)
            ctx.callable.callerEffectsForReflect = tracksCallerEffects ? callerAllowedEffects : ctx.callable.allowedEffects
            ctx.callable.usedEffects = .pure
            ctx.callable.invokedEffectAgnosticRequirement = false
            ctx.callable.violatesPurity = paramsHavePurityViolation(subParams, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
            configureAdaptsCallableContext(
                annotations: sig.annotations,
                baseEffects: baseAllowed,
                collector: adaptsCollector,
                ctx: &ctx
            )
            ctx.callable.isCheckingAbstractComptimeFunction = false
            if ctx.program.env.stdlibCanonicalNames.contains(sig.canonicalName) {
                ctx.callable.isInsideStdlib = true
            }
            if sig.canonicalName.hasPrefix(LilaStdlibNames.threadsPrefix) {
                ctx.callable.isInsideStdThreadsModule = true
            }
            if sig.canonicalName.hasPrefix(LilaStdlibNames.parallelPipePrefix) {
                ctx.callable.isInsideStdParallelPipeModule = true
            }
            if LilaStdlibNames.isDirectStdParallelSymbol(sig.canonicalName) {
                ctx.callable.isInsideStdParallelModule = true
            }

            let bodyMap = withComptimeValueTypes(bindings, typeParams: sig.typeParams)
            let subBodyRaw = try rawBody.map {
                try substituteStmt($0, map: bodyMap, selfType: concreteStaticOwnerType, ctx: ctx)
            }
            let oldWherePrefix = "\(sig.canonicalName).where"
            let newWherePrefix = "\(monoName).where"
            var subWhere: [LilaStmt]
            var subBody: [LilaStmt]
            if !rawWhere.isEmpty {
                let subWhereRaw = try rawWhere.map {
                    try substituteStmt($0, map: bodyMap, selfType: concreteStaticOwnerType, ctx: ctx)
                }
                subWhere = rewriteWherePrefix(in: subWhereRaw, from: oldWherePrefix, to: newWherePrefix)
                subBody = rewriteWherePrefix(in: subBodyRaw, from: oldWherePrefix, to: newWherePrefix)
            } else {
                subWhere = []
                subBody = subBodyRaw
            }
            let localNominalNames = collectLocalNominalNames(in: subBody + subWhere)
            if !localNominalNames.isEmpty {
                var renamer = LocalNominalRenamer(prefix: monoName, localNames: localNominalNames)
                subBody = try renamer.rewriteStmts(subBody)
                subWhere = try renamer.rewriteStmts(subWhere)
            }
            let baseCallableDisplay = LilaDiagnosticFormatting.callableDisplayName(sig.canonicalName)
            let callableDisplay = typeArgs.isEmpty
                ? baseCallableDisplay
                : "\(baseCallableDisplay)<\(typeArgs.map(\.descriptionName).joined(separator: ", "))>"
            let (checkedMonoBody, _) = try withSyntaxContext(forDeclaration: sig.canonicalName, ctx: &ctx) { ctx in
                if ctx.callable.isAdaptsScope { ctx.callable.isCheckingAdaptsDefaultExpression = true }
                try checkCallableParamDefaults(
                    params: subParams,
                    displayName: callableDisplay,
                    ctx: &ctx
                )
                ctx.callable.isCheckingAdaptsDefaultExpression = false
                return try checkCallableBody(
                    body: subBody,
                    whereDecls: subWhere,
                    displayName: callableDisplay,
                    params: subParams,
                    returnType: subRet,
                    comptimeParamDescriptors: comptimeParamDescriptors,
                    registerStrictnessParams: isDeferredTemplate,
                    enforceReturn: false,
                    ctx: &ctx
                )
            }
            if let collector = adaptsCollector {
                let summary = computeAdaptsSummary(
                    baseEffects: baseAllowed,
                    collector: collector,
                    params: subParams,
                    selfIsMutatingOrConsuming: false,
                    ctx: ctx
                )
                finalizeAdaptsSummary(key: monoKey, summary: summary, ctx: ctx)
            }
            if isDeferredTemplate {
                recordTemplateSpecializationStrictness(
                    templateKey: "func:\(sig.canonicalName)",
                    displayName: baseCallableDisplay,
                    annotations: sig.annotations,
                    level: ctx.callable.strictness,
                    isSingleExprBody: sig.isSingleExprBody,
                    isExempt: sig.isComptime || sig.canonicalName.contains(".where."),
                    params: subParams,
                    paramUsage: ctx.callable.lastSpecializationParamUsage,
                    ctx: ctx
                )
            }
            return checkedMonoBody
        }
        let definiteName = typeArgs.isEmpty
            ? LilaDiagnosticFormatting.callableDisplayName(sig.canonicalName)
            : "\(LilaDiagnosticFormatting.callableDisplayName(sig.canonicalName))<\(typeArgs.map(\.descriptionName).joined(separator: ", "))>"
        try enforceDefiniteReturn(body: loweredBody, returnType: subRet, callableName: definiteName)

        if sig.isComptime {
            let fullSig = CheckedFunctionSig(
                annotations: sig.annotations,
                isComptime: true,
                canonicalName: monoName,
                typeParams: [],
                params: subParams,
                returnType: subRet,
                rawBody: nil,
                comptimeBody: loweredBody,
                definingScopeDepth: sig.definingScopeDepth,
                staticOwnerName: sig.staticOwnerName,
                staticOwnerType: concreteStaticOwnerType
            )
            ctx.program.env.comptimeFunctions[monoName] = fullSig
            ctx.program.env.instantiatedFunctions[monoName] = fullSig
        } else {
            let erasedParams = subParams.map { LilaParam(name: $0.name, type: ctx.program.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable) }
            let erasedRet = ctx.program.env.eraseToRuntimeType(subRet)
            // Emit where every function referenced by compile-time arguments is also visible.
            var emitDepth = sig.canonicalName.contains(".where.") ? 0 : sig.definingScopeDepth
            for ta in typeArgs {
                if case .constant(.function(let fname)) = ta, let fsig = ctx.program.env.comptimeFunctions[fname] {
                    emitDepth = max(emitDepth, fsig.definingScopeDepth)
                }
            }
            ctx.program.emittedMonoDeclsByDepth[emitDepth, default: []].append(
                .funcDecl(
                    annotations: sig.annotations,
                    isComptime: false,
                    name: monoName,
                    typeParams: [],
                    params: erasedParams,
                    returnType: erasedRet,
                    body: loweredBody
                )
            )
        }
        if let cacheKey, let journal = cacheJournal,
           let delta = journal.finish(ctx) {
            LilaCompilationCache.shared.storeFunctionSpecialization(key: cacheKey, delta: delta)
        }
        instantiationCompleted = true
    }

}

// MARK: - Local nominal declaration renaming for generic monomorphizations

struct LocalNominalCollector: LilaASTVisitor {
    var names = Set<String>()

    mutating func visitStmt(_ stmt: LilaStmt) throws -> Bool {
        switch stmt {
        case .comptimeIf, .comptimeMatch:
            return false
        case .structDecl(_, _, let name, let typeParams, _, _, _),
             .unionDecl(_, _, let name, let typeParams, _, _, _, _, _),
             .objectDecl(_, _, _, _, _, let name, let typeParams, _, _, _, _, _, _, _, _):
            if typeParams.isEmpty {
                names.insert(name)
            }
        default:
            break
        }
        return true
    }
}

func collectLocalNominalNames(in stmts: [LilaStmt]) -> Set<String> {
    var collector = LocalNominalCollector()
    // Invariant: collector never throws.
    try! collector.walk(stmts)
    return collector.names
}

struct LocalNominalRenamer: LilaASTRewriter {
    let prefix: String
    let map: [String: String]

    init(prefix: String, localNames: Set<String>) {
        self.prefix = prefix
        var map: [String: String] = [:]
        for name in localNames {
            map[name] = "\(prefix).\(name)"
        }
        self.map = map
    }

    private func rename(_ name: String) -> String {
        map[name] ?? name
    }

    mutating func rewriteType(_ type: LilaType) throws -> LilaType {
        switch type {
        case .custom(let n):
            return .custom(rename(n))
        case .generic(let n, let args):
            return .generic(name: assignOnly(rename(n)), args: try args.map { try rewriteType($0) })
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .constant, .reflectDescriptor, .inferred, .pipeControlHandle, .pendingHandle:
            return type
        case .buffer, .moveRoot, .channelHandle, .pointer, .function, .erasedClosure, .invocation,
             .threadHandle, .associated, .localComposite, .tuple:
            return try type.mapChildren { try rewriteType($0) }
        }
    }

    private func assignOnly(_ name: String) -> String { name }

    mutating func rewritePattern(_ pattern: LilaPattern) throws -> LilaPattern {
        switch pattern {
        case .wildcard, .identifier, .binding, .mutableBinding, .intLiteral, .boolLiteral, .stringLiteral:
            return pattern
        case .variant(let tn, let name, let subs):
            return .variant(typeName: tn.map(rename), name: name, subpatterns: try subs.map { try rewritePattern($0) })
        case .tuple(let subs):
            return .tuple(try subs.map { try rewritePattern($0) })
        }
    }

    mutating func rewriteTypespecRef(_ ref: LilaTypespecRef) throws -> LilaTypespecRef {
        LilaTypespecRef(name: rename(ref.name), typeArgs: try ref.typeArgs.map { try rewriteType($0) })
    }

    mutating func rewriteTypespecExpr(_ expr: LilaTypespecExpr) throws -> LilaTypespecExpr {
        if case .named(let n, let args) = expr {
            return .named(name: rename(n), typeArgs: try args.map { try rewriteType($0) })
        }
        return try defaultRewriteTypespecExpr(expr)
    }

    mutating func rewriteStmt(_ stmt: LilaStmt) throws -> LilaStmt? {
        if case .comptimeIf(let payload) = stmt {
            return .comptimeIf(payload.withLocalNominalMonoPrefix(prefix))
        }
        if case .comptimeMatch(let payload) = stmt {
            return .comptimeMatch(payload.withLocalNominalMonoPrefix(prefix))
        }
        let mapped = try stmt.mapChildren(&self)
        switch mapped {
        case .structDecl(let vis, let isLocal, let name, let tp, let conf, let fields, let deinitBody):
            return .structDecl(visibility: vis, isLocal: isLocal, name: rename(name), typeParams: tp, conformances: conf, fields: fields, deinitBody: deinitBody)
        case .unionDecl(let vis, let ann, let name, let tp, let conf, let variants, let assoc, let methods, let ops):
            return .unionDecl(visibility: vis, annotations: ann, name: rename(name), typeParams: tp, conformances: conf, variants: variants, associatedTypes: assoc, methods: methods, operators: ops)
        case .objectDecl(let vis, let ann, let isSync, let isIso, let isLocal, let name, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops, let whereDecls):
            return .objectDecl(visibility: vis, annotations: ann, isSynchronized: isSync, isIsolated: isIso, isLocal: isLocal, name: rename(name), typeParams: tp, conformances: conf, associatedTypes: assoc, fields: fields, initializer: initDecl, deinitDecl: deinitDecl, methods: methods, operators: ops, whereDecls: whereDecls)
        case .newtypeDecl(let vis, let name, let underlying, let conf):
            return .newtypeDecl(visibility: vis, name: rename(name), underlyingType: underlying, conformances: conf)
        case .aliasDecl(let vis, let name, let target):
            return .aliasDecl(visibility: vis, name: rename(name), target: rename(target))
        case .aliasTypeDecl(let vis, let name, let targetType):
            return .aliasTypeDecl(visibility: vis, name: rename(name), targetType: targetType)
        case .genericAliasDecl(let vis, let name, let tp, let targetType):
            return .genericAliasDecl(visibility: vis, name: rename(name), typeParams: tp, targetType: targetType)
        case .typespecDecl(let vis, let name, let isSealed, let tp, let perm, let body):
            return .typespecDecl(visibility: vis, name: rename(name), isSealed: isSealed, typeParams: tp, permittedTypes: perm?.map(rename), body: body)
        default:
            return mapped
        }
    }

    mutating func rewriteExpr(_ expr: LilaExpr) throws -> LilaExpr {
        let mapped = try expr.mapChildren(&self)
        switch mapped {
        case .call(let name, let args):
            return .call(name: rename(name), args: args)
        case .genericCall(let name, let typeArgs, let args):
            return .genericCall(name: rename(name), typeArgs: typeArgs, args: args)
        case .qualifiedVariant(let tn, let typeArgs, let variant, let args):
            return .qualifiedVariant(typeName: rename(tn), typeArgs: typeArgs, variant: variant, args: args)
        case .qualifiedGenericCall(let tn, let typeArgs, let method, let methodTypeArgs, let args):
            return .qualifiedGenericCall(typeName: rename(tn), typeArgs: typeArgs, method: method, methodTypeArgs: methodTypeArgs, args: args)
        case .variantCandidates(let unionNames, let variant, let args):
            return .variantCandidates(unionNames: unionNames.map(rename), variant: variant, args: args)
        case .constructUnion(let tn, let variant, let args):
            return .constructUnion(typeName: rename(tn), variant: variant, args: args)
        case .constructObjectDirect(let tn, let fields):
            return .constructObjectDirect(typeName: rename(tn), fields: fields)
        case .tryExpr(let inner, let target):
            return .tryExpr(inner, targetResultType: target.map(rename))
        case .variable(let name) where map[name] != nil:
            // Local type names are not variables; preserve variable bindings unchanged.
            return .variable(name)
        default:
            return mapped
        }
    }
}
