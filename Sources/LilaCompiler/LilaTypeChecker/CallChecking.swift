// CallChecking.swift
//
// Function call checking, stdlib intrinsic dispatch, generic function
// alias resolution, specialization, and IR call emission for LilaTypeChecker.

import Foundation

extension LilaTypeChecker {
    // MARK: Call / Constructor / Conversion Checking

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
                isComptime: $0.isComptime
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
        expParams: [LilaType],
        expRet: LilaType
    ) -> [String: LilaType]? {
        guard sig.params.count == expParams.count else { return nil }
        let paramNames = Set(sig.typeParams.map(\.name))
        var bindings: [String: LilaType] = [:]
        for (param, expParam) in zip(sig.params, expParams) {
            _ = unifyType(
                pattern: param.type,
                concrete: expParam,
                typeParamNames: paramNames,
                bindings: &bindings,
                allowTopLevelPointerCoercion: true
            )
        }
        _ = unifyType(
            pattern: sig.returnType,
            concrete: expRet,
            typeParamNames: paramNames,
            bindings: &bindings,
            allowTopLevelPointerCoercion: true
        )
        for tp in sig.typeParams where bindings[tp.name] == nil {
            return nil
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
            let fnEff = effectiveEffects(for: sig)
            let fnType = LilaType.function(
                params: sig.params.map(\.type),
                returnType: sig.returnType,
                effects: fnEff,
                isPure: sig.annotations.isPure
            )
            return (sig.canonicalName, fnType)
        }
        guard typeArgs.count == sig.typeParams.count else {
            throw LilaCompileError.genericArgumentCountMismatch(name: callName, expected: sig.typeParams.count, actual: typeArgs.count)
        }
        try registerComptimeFunctions(in: typeArgs, ctx: &ctx)
        let allowVoidParams = Set(sig.typeParams.filter { typeParamAllowsVoid($0.name, in: sig) }.map(\.name))
        try verifyTypeArgsAgainstParams(
            name: sig.canonicalName,
            typeParams: sig.typeParams,
            args: typeArgs,
            selfType: nil,
            allowVoidForParams: allowVoidParams,
            ctx: ctx
        )
        let syncBorrowHelpers: Set<String> = [
            "std.collections.tryAt", "std.collections.tryAtMut",
            LilaStdlibNames.iterFn, LilaStdlibNames.iterMutFn
        ]
        if syncBorrowHelpers.contains(sig.canonicalName) {
            for tArg in typeArgs {
                if let syncHit = containsSyncPtr(tArg, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    throw DiagnosticBuilder.cannotBorrowElementsContainingSyncPtr(
                        type: tArg,
                        syncHit: syncHit,
                        context: "via '\(sig.canonicalName)'"
                    )
                }
            }
        }
        let bindings = Dictionary(uniqueKeysWithValues: zip(sig.typeParams.map(\.name), typeArgs))
        let subParams = try sig.params.map {
            LilaParam(name: $0.name, type: try substituteType($0.type, map: bindings, selfType: nil, ctx: ctx), isTake: $0.isTake, isComptime: $0.isComptime)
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
        switch callExpr {
        case .call(let n, _):
            monoName = n
        default:
            monoName = sig.canonicalName
        }
        let fnEff = effectiveEffects(for: sig)
        let fnType = LilaType.function(
            params: subParams.map(\.type),
            returnType: subRet,
            effects: fnEff,
            isPure: sig.annotations.isPure
        )
        return (monoName, fnType)
    }

    static func checkCall(
        name: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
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
                ctx: &ctx
            )
        }
        return try checkCallWithResolvedTypeArgs(
            name: name,
            explicitTypeArgs: nil,
            args: args,
            expectedType: expectedType,
            tryErrorHint: tryErrorHint,
            ctx: &ctx
        )
    }

    static func checkCallWithResolvedTypeArgs(
        name: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if ctx.callable.activeTypeParams.keys.contains(name), comptimeParamType(name, ctx: ctx) == nil {
            throw LilaCompileError.undefinedFunction(name)
        }

        if isStdlibIntrinsicName(name) {
            return try checkIntrinsicCall(name: name, explicitTypeArgs: explicitTypeArgs, args: args, ctx: &ctx)
        }

        if name == "execute" || name == "__spawnUnchecked" {
            if name == "__spawnUnchecked" {
                guard ctx.callable.isInsideStdlib else {
                    throw LilaCompileError.intrinsicRestrictedToStdlib(name)
                }
                if !ctx.callable.isInsideStdThreadsModule {
                    throw LilaCompileError.undefinedFunction(name)
                }
            }
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            if let label = args[0].label, label != "function" {
                throw LilaCompileError.typeMismatch(expected: "function", actual: label)
            }
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            let expectedInvHint: LilaType? = explicitTypeArgs.map {
                .invocation(returnType: $0[0], effects: .all, isPure: false)
            } ?? expectedType.map {
                .invocation(returnType: $0, effects: .all, isPure: false)
            }
            let (checkedArg, argType, argIso) = try checkExprFull(args[0].expr, expectedType: expectedInvHint, ctx: &ctx)
            guard case .pointer(_, .invocation(let invRet, let invEff, let invPure)) = argType else {
                throw LilaCompileError.typeMismatch(expected: "single ptr Invocation<R>", actual: argType.descriptionName)
            }
            if let ta = explicitTypeArgs, ta[0] != invRet {
                throw LilaCompileError.typeMismatch(expected: ta[0].descriptionName, actual: invRet.descriptionName)
            }
            if name == "execute" {
                try requireEffects(invEff, operation: "executing invocation", ctx: ctx)
                try requirePureCall(calleeIsPure: invPure, operation: "invocation", ctx: &ctx)
                if !invPure {
                    ctx.program.env.syncCallGraph.recordDirectViolation(
                        from: ctx.callable.key,
                        reason: "executes non-@pure invocation of type '\(argType.descriptionName)'"
                    )
                }
            } else {
                ctx.program.env.syncCallGraph.recordDirectViolation(
                    from: ctx.callable.key,
                    reason: "calls thread operation '\(name)'"
                )
            }
            let expectedParam = LilaParam(
                name: "function",
                type: .pointer(.single(isMutable: false), .invocation(returnType: invRet, effects: invEff, isPure: invPure)),
                isTake: true
            )
            let loweredArgs = try checkPointerAwareCallArguments(
                args,
                params: [expectedParam],
                preChecked: [(checkedArg, argType, argIso)],
                ctx: &ctx
            )
            ctx.lastExprInvocationOrigin = nil
            ctx.lastExprContainsLocalAccess = false
            ctx.lastExprIsAbstractComptimeInvocation = false
            if name == "execute" {
                return (.intrinsicCall(name: "__executeInvocation", typeArgs: [invRet], args: [loweredArgs[0].expr]), invRet)
            } else {
                return (
                    .intrinsicCall(name: "__spawnUnchecked", typeArgs: [invRet], args: [loweredArgs[0].expr]),
                    .pointer(.single(isMutable: false), .threadHandle(returnType: invRet))
                )
            }
        }

        if name == "__joinThread" {
            guard ctx.callable.isInsideStdlib else {
                throw LilaCompileError.intrinsicRestrictedToStdlib(name)
            }
            if !ctx.callable.isInsideStdThreadsModule {
                throw LilaCompileError.undefinedFunction(name)
            }
            try requirePureCall(calleeIsPure: false, operation: "__joinThread", ctx: &ctx)
            ctx.program.env.syncCallGraph.recordDirectViolation(
                from: ctx.callable.key,
                reason: "calls thread operation '\(name)'"
            )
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
            let fnSigType = calleeType.pointeeType ?? calleeType
            guard case .function(let paramTypes, let returnType, let effects, let isPure) = fnSigType else {
                throw LilaCompileError.typeMismatch(expected: "function", actual: calleeType.descriptionName)
            }
            try requireEffects(effects, operation: "calling function value", ctx: ctx)
            try requirePureCall(calleeIsPure: isPure, operation: "function value", ctx: &ctx)
            if !isPure {
                ctx.program.env.syncCallGraph.recordDirectViolation(
                    from: ctx.callable.key,
                    reason: "invokes non-@pure function value of type '\(calleeType.descriptionName)'"
                )
            }
            if let label = args.first(where: { $0.label != nil })?.label {
                throw LilaCompileError.typeMismatch(expected: "unlabeled argument (function types have no parameter names)", actual: label)
            }
            let params = paramTypes.enumerated().map { LilaParam(name: "_\($0.offset)", type: $0.element) }
            let loweredArgs = try checkCallArguments(args, params: params, calleeEffects: effects, ctx: &ctx)
            return (.callValue(callee: resolvedCallee, args: loweredArgs), returnType)
        }

        // Calling a variable (or parameter) holding a function value.
        if let binding = ctx.program.env.lookupVariable(name) {
            let fnSigType = binding.type.pointeeType ?? binding.type
            if case .function = fnSigType {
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

    static func validatePrintableType(_ argType: LilaType, operation: String, ctx: CheckContext) throws {
        guard argType != .void && ctx.program.env.eraseToRuntimeType(argType) != .void else {
            throw LilaCompileError.typeMismatch(expected: "non-Void value", actual: "Void")
        }
        let erasedArg = ctx.program.env.eraseToRuntimeType(argType)
        var visited = Set<LilaType>()
        try validatePrintableTypeInner(erasedArg, rootType: argType, operation: operation, visited: &visited, ctx: ctx)
        try forbidIsolatedPtrEverywhere(erasedArg, contextDesc: "'\(operation)'", ctx: ctx)
    }

    private static func validatePrintableTypeInner(
        _ type: LilaType,
        rootType: LilaType,
        operation: String,
        visited: inout Set<LilaType>,
        ctx: CheckContext
    ) throws {
        switch type {
        case .function, .invocation, .threadHandle:
            throw LilaCompileError.typeMismatch(expected: "printable value", actual: rootType.descriptionName)
        case .pointer(_, let pointee):
            try validatePrintableTypeInner(pointee, rootType: rootType, operation: operation, visited: &visited, ctx: ctx)
        case .localComposite(let inner), .buffer(let inner):
            try validatePrintableTypeInner(inner, rootType: rootType, operation: operation, visited: &visited, ctx: ctx)
        case .custom, .generic:
            guard visited.insert(type).inserted else { return }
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
        default:
            break
        }
    }

    struct StdlibIntrinsicSig: Sendable {
        let params: [LilaType]
        let returnType: LilaType
        let effect: LilaEffect?

        init(_ params: [LilaType], _ returnType: LilaType, _ effect: LilaEffect? = nil) {
            self.params = params
            self.returnType = returnType
            self.effect = effect
        }
    }

    static let stdlibIntrinsicTable: [String: StdlibIntrinsicSig] = [
        "__trap": StdlibIntrinsicSig([.string], .void),

        // String intrinsics (Unicode scalar semantics & UTF-8 byte views)
        "__strLen": StdlibIntrinsicSig([.string], .int64),
        "__strByteLen": StdlibIntrinsicSig([.string], .int64),
        "__strCharAt": StdlibIntrinsicSig([.string, .int64], .string),
        "__strSlice": StdlibIntrinsicSig([.string, .int64, .int64], .string),
        "__strValidateUtf8Range": StdlibIntrinsicSig([.string, .int64, .int64], .void),
        "__strByteSlice": StdlibIntrinsicSig([.string, .int64, .int64], .string),
        "__strCodePointAt": StdlibIntrinsicSig([.string, .int64], .int64),
        "__strFromCodePoint": StdlibIntrinsicSig([.int64], .string),
        "__strIndexOf": StdlibIntrinsicSig([.string, .string, .int64], .int64),
        "__strLastIndexOf": StdlibIntrinsicSig([.string, .string], .int64),
        "__strToLower": StdlibIntrinsicSig([.string], .string),
        "__strToUpper": StdlibIntrinsicSig([.string], .string),
        "__strTrim": StdlibIntrinsicSig([.string], .string),
        "__strTrimStart": StdlibIntrinsicSig([.string], .string),
        "__strTrimEnd": StdlibIntrinsicSig([.string], .string),

        // Numeric float conversion intrinsics
        "__floatToString": StdlibIntrinsicSig([.float64], .string),
        "__parseFloatValid": StdlibIntrinsicSig([.string], .bool),
        "__parseFloatValue": StdlibIntrinsicSig([.string], .float64),

        // Math intrinsics (Float64)
        "__mathSqrt": StdlibIntrinsicSig([.float64], .float64),
        "__mathCbrt": StdlibIntrinsicSig([.float64], .float64),
        "__mathPow": StdlibIntrinsicSig([.float64, .float64], .float64),
        "__mathSin": StdlibIntrinsicSig([.float64], .float64),
        "__mathCos": StdlibIntrinsicSig([.float64], .float64),
        "__mathTan": StdlibIntrinsicSig([.float64], .float64),
        "__mathAsin": StdlibIntrinsicSig([.float64], .float64),
        "__mathAcos": StdlibIntrinsicSig([.float64], .float64),
        "__mathAtan": StdlibIntrinsicSig([.float64], .float64),
        "__mathAtan2": StdlibIntrinsicSig([.float64, .float64], .float64),
        "__mathHypot": StdlibIntrinsicSig([.float64, .float64], .float64),
        "__mathExp": StdlibIntrinsicSig([.float64], .float64),
        "__mathLn": StdlibIntrinsicSig([.float64], .float64),
        "__mathLog10": StdlibIntrinsicSig([.float64], .float64),
        "__mathLog2": StdlibIntrinsicSig([.float64], .float64),
        "__mathFloor": StdlibIntrinsicSig([.float64], .float64),
        "__mathCeil": StdlibIntrinsicSig([.float64], .float64),
        "__mathRound": StdlibIntrinsicSig([.float64], .float64),
        "__mathTrunc": StdlibIntrinsicSig([.float64], .float64),
        "__mathFmod": StdlibIntrinsicSig([.float64, .float64], .float64),
        "__mathIsNaN": StdlibIntrinsicSig([.float64], .bool),
        "__mathIsInfinite": StdlibIntrinsicSig([.float64], .bool),
        "__mathIsFinite": StdlibIntrinsicSig([.float64], .bool),

        // Deterministic PRNG intrinsics
        "__rngNext": StdlibIntrinsicSig([.uint64], .uint64),
        "__rngMix": StdlibIntrinsicSig([.uint64], .uint64),
        "__rngToUnitFloat": StdlibIntrinsicSig([.uint64], .float64),

        // Console I/O intrinsics
        "__ioWrite": StdlibIntrinsicSig([.string], .void, .ioConsole),
        "__ioWriteLine": StdlibIntrinsicSig([.string], .void, .ioConsole),
        "__ioWriteErr": StdlibIntrinsicSig([.string], .void, .ioConsole),
        "__ioWriteErrLine": StdlibIntrinsicSig([.string], .void, .ioConsole),
        "__ioReadLine": StdlibIntrinsicSig([], .buffer(.string), .ioConsole),
        "__ioFlush": StdlibIntrinsicSig([], .void, .ioConsole),

        // File system intrinsics
        "__fsReadText": StdlibIntrinsicSig([.string], .buffer(.string), .ioFileSystem),
        "__fsWriteText": StdlibIntrinsicSig([.string, .string], .buffer(.string), .ioFileSystem),
        "__fsAppendText": StdlibIntrinsicSig([.string, .string], .buffer(.string), .ioFileSystem),
        "__fsExists": StdlibIntrinsicSig([.string], .bool, .ioFileSystem),
        "__fsIsFile": StdlibIntrinsicSig([.string], .bool, .ioFileSystem),
        "__fsIsDir": StdlibIntrinsicSig([.string], .bool, .ioFileSystem),
        "__fsRemoveFile": StdlibIntrinsicSig([.string], .buffer(.string), .ioFileSystem),
        "__fsRemoveDir": StdlibIntrinsicSig([.string], .buffer(.string), .ioFileSystem),
        "__fsCreateDirAll": StdlibIntrinsicSig([.string], .buffer(.string), .ioFileSystem),
        "__fsListDir": StdlibIntrinsicSig([.string], .buffer(.string), .ioFileSystem),

        // Environment intrinsics
        "__envGet": StdlibIntrinsicSig([.string], .buffer(.string), .environment),
        "__envSet": StdlibIntrinsicSig([.string, .string], .bool, .environment),
        "__envUnset": StdlibIntrinsicSig([.string], .bool, .environment),
        "__envArgs": StdlibIntrinsicSig([], .buffer(.string), .environment),
        "__envCwd": StdlibIntrinsicSig([], .buffer(.string), .environment),
        "__envSetCwd": StdlibIntrinsicSig([.string], .buffer(.string), .environment),

        // Time & system random intrinsics
        "__timeNowUnixNanos": StdlibIntrinsicSig([], .int64, .time),
        "__timeMonotonicNanos": StdlibIntrinsicSig([], .int64, .time),
        "__timeSleepMillis": StdlibIntrinsicSig([.int64], .void, .time),
        "__randUInt64": StdlibIntrinsicSig([], .uint64, .random),
    ]

    static func isStdlibIntrinsicName(_ name: String) -> Bool {
        if stdlibIntrinsicTable[name] != nil { return true }
        switch name {
        case "__bufAlloc", "__bufGet", "__bufSet", "__bufSetMut", "__bufClear", "__bufClearMut", "__bufLen",
             "__bufAt", "__bufAtMut", "__bufSwap", "__bufResize", "__bufTake",
             "__bufShiftRight", "__bufShiftLeft", "__bufMutDup", "__bufEmpty",
             "__formatValue":
            return true
        default:
            return false
        }
    }

    static func checkIntrinsicCall(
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
        if let sig = stdlibIntrinsicTable[name] {
            if let ta = explicitTypeArgs, !ta.isEmpty {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: ta.count)
            }
            if let eff = sig.effect {
                if ctx.callable.isInComptimeContext {
                    throw LilaCompileError.comptimeUnsupportedOperation("effectful intrinsic '\(name)' cannot execute at compile time")
                }
                try requireEffects(LilaEffectSet(effects: [eff]), operation: "calling '\(name)'", ctx: ctx)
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
                    throw LilaCompileError.typeMismatch(expected: "__Buffer<T>", actual: bufType.descriptionName)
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
                throw LilaCompileError.voidVariable("__Buffer element")
            }
            try forbidComptimeOnlyTypeAtRuntime(elemType, contextDesc: "__bufAlloc", allowComptimeOnly: ctx.callable.isInComptimeContext)
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            let (capExpr, capType) = try checkExpr(args[0].expr, expectedType: .int64, ctx: &ctx)
            guard capType == .int64 else {
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: capType.descriptionName)
            }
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
            let (idxExpr, idxType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard idxType == .int64 else {
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: idxType.descriptionName)
            }
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, idxExpr]), expectedBuf)

        case "__bufClearMut":
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            guard args.count == 2 else {
                throw LilaCompileError.argumentCountMismatch(expected: 2, actual: args.count)
            }
            let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
            let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            let elemType: LilaType
            switch bufType {
            case .buffer(let el):
                elemType = el
            case .pointer(let pk, .buffer(let el)) where pk.isLocal:
                guard pk.isMutable else {
                    throw LilaCompileError.pointerError("cannot clear buffer through read-only '\(bufType.descriptionName)'")
                }
                elemType = el
            default:
                throw LilaCompileError.typeMismatch(expected: expectedHint?.descriptionName ?? "__Buffer<T>", actual: bufType.descriptionName)
            }
            if let ta = explicitTypeArgs, elemType != ta[0] {
                throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
            }
            let (idxExpr, idxType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard idxType == .int64 else {
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: idxType.descriptionName)
            }
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, idxExpr]), .void)

        case "__bufGet":
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            guard args.count == 2 else {
                throw LilaCompileError.argumentCountMismatch(expected: 2, actual: args.count)
            }
            let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
            let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            let elemType: LilaType
            switch bufType {
            case .buffer(let el):
                elemType = el
            case .pointer(let pk, .buffer(let el)) where pk.isLocal:
                elemType = el
            default:
                throw LilaCompileError.typeMismatch(expected: expectedHint?.descriptionName ?? "__Buffer<T>", actual: bufType.descriptionName)
            }
            if let ta = explicitTypeArgs, elemType != ta[0] {
                throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
            }
            if isNonCopyable(elemType, ctx: ctx) {
                if case .pointer(.single, _) = elemType {
                    throw LilaCompileError.pointerError("cannot copy single pointer element of type '\(elemType.descriptionName)' out of buffer"
                    )
                }
                throw LilaCompileError.pointerError("cannot copy non-copyable element of type '\(elemType.descriptionName)' out of buffer"
                )
            }
            let (idxExpr, idxType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard idxType == .int64 else {
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: idxType.descriptionName)
            }
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, idxExpr]), elemType)

        case "__bufSet", "__bufSetMut":
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            guard args.count == 3 else {
                throw LilaCompileError.argumentCountMismatch(expected: 3, actual: args.count)
            }
            let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
            let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            let elemType: LilaType
            let isPointerBuf: Bool
            switch bufType {
            case .buffer(let el):
                elemType = el
                isPointerBuf = (name == "__bufSetMut")
            case .pointer(let pk, .buffer(let el)) where pk.isLocal:
                guard pk.isMutable else {
                    throw LilaCompileError.pointerError("cannot mutate buffer through read-only '\(bufType.descriptionName)'"
                    )
                }
                elemType = el
                isPointerBuf = true
            default:
                throw LilaCompileError.typeMismatch(expected: expectedHint?.descriptionName ?? "__Buffer<T>", actual: bufType.descriptionName)
            }
            if let ta = explicitTypeArgs, elemType != ta[0] {
                throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
            }
            let expectedBuf = LilaType.buffer(elemType)
            let (idxExpr, idxType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard idxType == .int64 else {
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: idxType.descriptionName)
            }
            let rawValExpr: LilaExpr = (args[2].marker == .take) ? .take(args[2].expr) : args[2].expr
            let (valExpr, valType, valIso) = try checkExprFull(rawValExpr, expectedType: elemType.pointeeType ?? elemType, ctx: &ctx)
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
                targetType: elemType,
                isMutableBinding: true,
                contextDesc: "__bufSet",
                ctx: &ctx
            )
            recordVariableEscape(rawValExpr, type: valType, context: "__bufSet", ctx: &ctx)
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, idxExpr, finalVal]), isPointerBuf ? .void : expectedBuf)

        case "__bufAt", "__bufAtMut":
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            guard args.count == 2 else {
                throw LilaCompileError.argumentCountMismatch(expected: 2, actual: args.count)
            }
            let isMutBorrow = (name == "__bufAtMut")
            let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
            ctx.lastExprProvenance = .empty
            let (bufExpr, bufType, _) = try checkExprFull(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            let bufProv = ctx.lastExprProvenance
            let elemType: LilaType
            switch bufType {
            case .buffer(let el):
                elemType = el
            case .pointer(let pk, .buffer(let el)) where pk.isLocal:
                if isMutBorrow && !pk.isMutable {
                    throw LilaCompileError.pointerError("cannot mutably borrow element through read-only '\(bufType.descriptionName)'"
                    )
                }
                elemType = el
            default:
                throw LilaCompileError.typeMismatch(expected: expectedHint?.descriptionName ?? "__Buffer<T>", actual: bufType.descriptionName)
            }
            if let ta = explicitTypeArgs, elemType != ta[0] {
                throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
            }
            let (idxExpr, idxType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard idxType == .int64 else {
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: idxType.descriptionName)
            }
            let outPtrKind: LilaPointerKind = .local(isMutable: isMutBorrow)
            let resultMode: BorrowLockMode = isMutBorrow ? .exclusive : .read
            var outInherited: [ProvenanceRoot] = bufProv.inherited.map {
                ProvenanceRoot(path: $0.path, mode: ($0.mode == .exclusive || isMutBorrow) ? .exclusive : .read, originatesFromOwnedOrDirectSource: $0.originatesFromOwnedOrDirectSource)
            }
            let outCursorLocks: [ProvenanceRoot] = bufProv.cursorLocks.map {
                ProvenanceRoot(path: $0.path, mode: ($0.mode == .exclusive || isMutBorrow) ? .exclusive : .read, originatesFromOwnedOrDirectSource: $0.originatesFromOwnedOrDirectSource)
            }
            if let bPath = resolveAccessPath(for: args[0].expr, ctx: ctx) {
                outInherited.append(ProvenanceRoot(path: bPath, mode: resultMode))
            }
            ctx.lastExprProvenance = TwoComponentProvenance(
                inherited: mergeProvenanceRoots(outInherited),
                cursorLocks: mergeProvenanceRoots(outCursorLocks)
            )
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, idxExpr]), .pointer(outPtrKind, elemType))

        case "__bufSwap":
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            guard args.count == 3 else {
                throw LilaCompileError.argumentCountMismatch(expected: 3, actual: args.count)
            }
            let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
            let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            let elemType: LilaType
            switch bufType {
            case .buffer(let el):
                elemType = el
            case .pointer(let pk, .buffer(let el)) where pk.isLocal && pk.isMutable:
                elemType = el
            default:
                throw LilaCompileError.typeMismatch(expected: expectedHint?.descriptionName ?? "local mut ptr __Buffer<T>", actual: bufType.descriptionName)
            }
            if let ta = explicitTypeArgs, elemType != ta[0] {
                throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
            }
            let (iExpr, iType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard iType == .int64 else { throw LilaCompileError.typeMismatch(expected: "Int64", actual: iType.descriptionName) }
            let (jExpr, jType) = try checkExpr(args[2].expr, expectedType: .int64, ctx: &ctx)
            guard jType == .int64 else { throw LilaCompileError.typeMismatch(expected: "Int64", actual: jType.descriptionName) }
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, iExpr, jExpr]), .void)

        case "__bufResize":
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            guard args.count == 3 else {
                throw LilaCompileError.argumentCountMismatch(expected: 3, actual: args.count)
            }
            let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
            let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            let elemType: LilaType
            switch bufType {
            case .buffer(let el):
                elemType = el
            case .pointer(let pk, .buffer(let el)) where pk.isLocal:
                guard pk.isMutable else {
                    throw LilaCompileError.pointerError("cannot resize buffer through read-only '\(bufType.descriptionName)'")
                }
                elemType = el
            default:
                throw LilaCompileError.typeMismatch(expected: expectedHint?.descriptionName ?? "__Buffer<T>", actual: bufType.descriptionName)
            }
            if let ta = explicitTypeArgs, elemType != ta[0] {
                throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
            }
            let (lenExpr, lenType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard lenType == .int64 else { throw LilaCompileError.typeMismatch(expected: "Int64", actual: lenType.descriptionName) }
            let (capExpr, capType) = try checkExpr(args[2].expr, expectedType: .int64, ctx: &ctx)
            guard capType == .int64 else { throw LilaCompileError.typeMismatch(expected: "Int64", actual: capType.descriptionName) }
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, lenExpr, capExpr]), .void)

        case "__bufTake":
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            guard args.count == 2 else {
                throw LilaCompileError.argumentCountMismatch(expected: 2, actual: args.count)
            }
            let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
            let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            let elemType: LilaType
            switch bufType {
            case .buffer(let el):
                elemType = el
            case .pointer(let pk, .buffer(let el)) where pk.isLocal && pk.isMutable:
                elemType = el
            default:
                throw LilaCompileError.typeMismatch(expected: expectedHint?.descriptionName ?? "local mut ptr __Buffer<T>", actual: bufType.descriptionName)
            }
            if let ta = explicitTypeArgs, elemType != ta[0] {
                throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
            }
            let (idxExpr, idxType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard idxType == .int64 else { throw LilaCompileError.typeMismatch(expected: "Int64", actual: idxType.descriptionName) }
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, idxExpr]), elemType)

        case "__bufShiftRight", "__bufShiftLeft":
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            guard args.count == 3 else {
                throw LilaCompileError.argumentCountMismatch(expected: 3, actual: args.count)
            }
            let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
            let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            let elemType: LilaType
            switch bufType {
            case .buffer(let el):
                elemType = el
            case .pointer(let pk, .buffer(let el)) where pk.isLocal && pk.isMutable:
                elemType = el
            default:
                throw LilaCompileError.typeMismatch(expected: expectedHint?.descriptionName ?? "local mut ptr __Buffer<T>", actual: bufType.descriptionName)
            }
            if let ta = explicitTypeArgs, elemType != ta[0] {
                throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
            }
            let (fromExpr, fromType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard fromType == .int64 else { throw LilaCompileError.typeMismatch(expected: "Int64", actual: fromType.descriptionName) }
            let (lenExpr, lenType) = try checkExpr(args[2].expr, expectedType: .int64, ctx: &ctx)
            guard lenType == .int64 else { throw LilaCompileError.typeMismatch(expected: "Int64", actual: lenType.descriptionName) }
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, fromExpr, lenExpr]), .void)

        case "__bufMutDup":
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
            ctx.lastExprProvenance = .empty
            let (bufExpr, bufType, _) = try checkExprFull(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            let el: LilaType
            switch bufType {
            case .buffer(let elem):
                el = elem
            case .pointer(let pk, .buffer(let elem)) where pk.isLocal && pk.isMutable:
                el = elem
            default:
                throw LilaCompileError.typeMismatch(expected: expectedHint?.descriptionName ?? "local mut ptr __Buffer<T>", actual: bufType.descriptionName)
            }
            if let ta = explicitTypeArgs, el != ta[0] {
                throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
            }
            ctx.lastExprProvenance = .empty
            return (.intrinsicCall(name: name, typeArgs: [el], args: [bufExpr]), .pointer(.local(isMutable: true), .buffer(el)))

        case "__bufEmpty":
            guard let ta = explicitTypeArgs, ta.count == 1 else {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: explicitTypeArgs?.count ?? 0)
            }
            guard args.isEmpty else {
                throw LilaCompileError.argumentCountMismatch(expected: 0, actual: args.count)
            }
            ctx.lastExprProvenance = .empty
            return (.intrinsicCall(name: name, typeArgs: [ta[0]], args: []), .pointer(.local(isMutable: false), .buffer(ta[0])))

        default:
            throw LilaCompileError.undefinedFunction(name)
        }
    }

    static func checkResolvedFunctionSignatureCall(
        sig: CheckedFunctionSig,
        callName: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if !sig.typeParams.isEmpty {
            return try checkGenericFunctionCall(sig: sig, explicitTypeArgs: explicitTypeArgs, args: args, expectedType: expectedType, tryErrorHint: tryErrorHint, ctx: &ctx)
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
        try requireEffects(fnEff, operation: "calling '\(callName)'", ctx: ctx)
        try requirePureCall(calleeIsPure: sig.annotations.isPure || sig.isComptime, operation: "'\(callName)'", ctx: &ctx)
        if sig.canonicalName == LilaStdlibNames.threadsLaunch || sig.canonicalName == LilaStdlibNames.threadsJoin {
            ctx.program.env.syncCallGraph.recordDirectViolation(
                from: ctx.callable.key,
                reason: "calls thread operation '\(sig.canonicalName)'"
            )
        } else {
            let fnKey = "func:\(sig.callGraphID)"
            ctx.program.env.syncCallGraph.setDisplayName(sig.canonicalName, for: fnKey)
            ctx.program.env.syncCallGraph.recordEdge(from: ctx.callable.key, to: fnKey)
        }
        if !sig.params.contains(where: \.isComptime) {
            let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(args, params: sig.params, calleeEffects: fnEff, ctx: &ctx)
            let argPaths = args.map { resolveAccessPath(for: $0.expr, ctx: ctx) }
            let lifetimeSources = effectiveLifetimeSources(
                explicit: sig.annotations.lifetime,
                isMethod: false,
                isMutatingMethod: false,
                returnType: sig.returnType,
                env: ctx.program.env,
                activeTypeParams: ctx.callable.activeTypeParams,
                localTypeParams: ctx.callable.localTypeParams
            )
            try checkLifetimeArgsNotMultipleMut(
                lifetimeSources: lifetimeSources,
                params: sig.params,
                targetExpr: nil,
                args: args,
                ctx: ctx
            )
            ctx.lastExprProvenance = computeCallProvenance(
                lifetimeSources: lifetimeSources,
                params: sig.params,
                receiverPath: nil,
                receiverProvenance: .empty,
                returnIsMutable: containsMutableLocal(sig.returnType, ctx: ctx),
                argPaths: argPaths,
                argProvenances: argProvenances,
                argExprs: args.map(\.expr),
                ctx: ctx
            )
            return (.call(name: sig.canonicalName, args: loweredArgs), sig.returnType)
        }
        guard args.count == sig.params.count else {
            throw LilaCompileError.argumentCountMismatch(expected: sig.params.count, actual: args.count)
        }
        var preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?] = []
        var preCheckedProvenances: [TwoComponentProvenance] = []
        var invMeta: [ArgInvocationMeta] = []
        for (i, arg) in args.enumerated() {
            let expectedExprType = sig.params[i].type.pointeeType ?? sig.params[i].type
            ctx.lastExprProvenance = .empty
            let (cExpr, cType, cIso) = try checkExprFull(arg.expr, expectedType: expectedExprType, ctx: &ctx)
            preChecked.append((cExpr, cType, cIso))
            let argProv = ctx.lastExprProvenance
            preCheckedProvenances.append(argProv)
            invMeta.append(ArgInvocationMeta(
                origin: ctx.lastExprInvocationOrigin,
                isAbstract: ctx.lastExprIsAbstractComptimeInvocation,
                containsLocal: ctx.lastExprContainsLocalAccess,
                provenance: argProv
            ))
        }
        let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
            args,
            params: sig.params,
            preChecked: preChecked,
            preCheckedProvenances: preCheckedProvenances,
            calleeEffects: fnEff,
            ctx: &ctx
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
        let argPaths = args.map { resolveAccessPath(for: $0.expr, ctx: ctx) }
        let lifetimeSources = effectiveLifetimeSources(
            explicit: sig.annotations.lifetime,
            isMethod: false,
            isMutatingMethod: false,
            returnType: specializedRet,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        )
        ctx.lastExprProvenance = computeCallProvenance(
            lifetimeSources: lifetimeSources,
            params: sig.params,
            receiverPath: nil,
            receiverProvenance: .empty,
            returnIsMutable: containsMutableLocal(specializedRet, ctx: ctx),
            argPaths: argPaths,
            argProvenances: argProvenances,
            argExprs: args.map(\.expr),
            ctx: ctx
        )
        return (specializedExpr, specializedRet)
    }

    static func checkGenericFunctionCall(
        sig: CheckedFunctionSig,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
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
            let fnEff = effectiveEffects(for: sig)
            try requireEffects(fnEff, operation: "calling '\(callName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: sig.annotations.isPure || sig.isComptime, operation: "'\(callName)'", ctx: &ctx)
        }
        let synSig = try makeSyntheticSig(for: gfa, ctx: ctx)
        guard args.count == synSig.params.count else {
            throw LilaCompileError.argumentCountMismatch(expected: synSig.params.count, actual: args.count)
        }
        for (i, param) in synSig.params.enumerated() {
            if let label = args[i].label, label != param.name {
                throw LilaCompileError.typeMismatch(expected: param.name, actual: label)
            }
        }
        let paramTypes = synSig.params.map(\.type)
        var initialBindings: [String: LilaType] = [:]
        if expectedType == nil, let hintE = tryErrorHint,
           case .generic("Result", let retArgs) = synSig.returnType, retArgs.count == 2 {
            let paramNames = Set(synSig.typeParams.map(\.name))
            _ = unifyType(pattern: retArgs[1], concrete: hintE, typeParamNames: paramNames, bindings: &initialBindings, allowTopLevelPointerCoercion: false)
        }
        let (aliasBindings, preChecked, invMeta) = try inferTypeArgumentsWithMeta(
            targetName: callName,
            typeParams: synSig.typeParams,
            explicitTypeArgs: nil,
            paramTypes: paramTypes,
            argExprs: args.map(\.expr),
            returnPattern: synSig.returnType,
            expectedReturnType: expectedType,
            initialBindings: initialBindings,
            ctx: &ctx
        )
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
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, returnType: LilaType, params: [LilaParam], invMeta: [ArgInvocationMeta]) {
        if sig.isComptime && !ctx.callable.isInComptimeContext {
            throw LilaCompileError.comptimeUnsupportedOperation(
                "compile-time function '\(sig.canonicalName)' can only be called inside a 'comptime' context"
            )
        }
        if checkEffectsAtCallSite {
            let fnEff = effectiveEffects(for: sig)
            try requireEffects(fnEff, operation: "calling '\(sig.canonicalName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: sig.annotations.isPure || sig.isComptime, operation: "'\(sig.canonicalName)'", ctx: &ctx)
        }
        if sig.canonicalName == LilaStdlibNames.threadsLaunch || sig.canonicalName == LilaStdlibNames.threadsJoin {
            ctx.program.env.syncCallGraph.recordDirectViolation(
                from: ctx.callable.key,
                reason: "calls thread operation '\(sig.canonicalName)'"
            )
        }
        guard args.count == sig.params.count else {
            throw LilaCompileError.argumentCountMismatch(expected: sig.params.count, actual: args.count)
        }
        for (i, param) in sig.params.enumerated() {
            if let label = args[i].label, label != param.name {
                throw LilaCompileError.typeMismatch(expected: param.name, actual: label)
            }
        }

        let paramTypes = sig.params.map(\.type)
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
            var initialBindings: [String: LilaType] = [:]
            if expectedType == nil, let hintE = tryErrorHint,
               case .generic("Result", let retArgs) = sig.returnType, retArgs.count == 2 {
                let paramNames = Set(sig.typeParams.map(\.name))
                _ = unifyType(pattern: retArgs[1], concrete: hintE, typeParamNames: paramNames, bindings: &initialBindings, allowTopLevelPointerCoercion: false)
            }
            (bindings, preChecked, invMeta) = try inferTypeArgumentsWithMeta(
                targetName: sig.canonicalName,
                typeParams: sig.typeParams,
                explicitTypeArgs: explicitTypeArgs,
                paramTypes: paramTypes,
                argExprs: args.map(\.expr),
                returnPattern: sig.returnType,
                expectedReturnType: expectedType,
                initialBindings: initialBindings,
                ctx: &ctx
            )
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

        let typeArgs = sig.typeParams.map { bindings[$0.name]! }
        try registerComptimeFunctions(in: typeArgs, ctx: &ctx)
        let allowVoidParams = Set(sig.typeParams.filter { typeParamAllowsVoid($0.name, in: sig) }.map(\.name))
        try verifyTypeArgsAgainstParams(
            name: sig.canonicalName,
            typeParams: sig.typeParams,
            args: typeArgs,
            selfType: nil,
            allowVoidForParams: allowVoidParams,
            ctx: ctx
        )
        let syncBorrowHelpers: Set<String> = [
            "std.collections.tryAt", "std.collections.tryAtMut",
            LilaStdlibNames.iterFn, LilaStdlibNames.iterMutFn
        ]
        if syncBorrowHelpers.contains(sig.canonicalName) {
            for tArg in typeArgs {
                if let syncHit = containsSyncPtr(tArg, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    throw DiagnosticBuilder.cannotBorrowElementsContainingSyncPtr(
                        type: tArg,
                        syncHit: syncHit,
                        context: "via '\(sig.canonicalName)'"
                    )
                }
            }
        }

        let subParams = try sig.params.map {
            LilaParam(name: $0.name, type: try substituteType($0.type, map: bindings, selfType: nil, ctx: ctx), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
        }
        let subRet = try substituteType(sig.returnType, map: bindings, selfType: nil, ctx: ctx)

        let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
            args,
            params: subParams,
            preChecked: preChecked,
            preCheckedProvenances: invMeta.map(\.provenance),
            calleeEffects: effectiveEffects(for: sig),
            ctx: &ctx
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
        let argPaths = args.map { resolveAccessPath(for: $0.expr, ctx: ctx) }
        let lifetimeSources = effectiveLifetimeSources(
            explicit: sig.annotations.lifetime,
            isMethod: false,
            isMutatingMethod: false,
            returnType: finalRet,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams
        )
        try checkLifetimeArgsNotMultipleMut(
            lifetimeSources: lifetimeSources,
            params: subParams,
            targetExpr: nil,
            args: args,
            ctx: ctx
        )
        ctx.lastExprProvenance = computeCallProvenance(
            lifetimeSources: lifetimeSources,
            params: subParams,
            receiverPath: nil,
            receiverProvenance: .empty,
            returnIsMutable: containsMutableLocal(finalRet, ctx: ctx),
            argPaths: argPaths,
            argProvenances: argProvenances,
            argExprs: args.map(\.expr),
            ctx: ctx
        )
        return (callExpr, finalRet, subParams, invMeta)
    }

    static func specializeAndEmitFunctionCall(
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
            if hasComptimeParams {
                for (i, param) in subParams.enumerated() where param.isComptime {
                    let meta = (i < invMeta.count) ? invMeta[i] : ArgInvocationMeta(origin: nil, isAbstract: false, containsLocal: false)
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
            if typeArgs.isEmpty {
                return (.call(name: sig.canonicalName, args: loweredArgs), subRet)
            }
            return (.genericCall(name: sig.canonicalName, typeArgs: typeArgs, args: loweredArgs), subRet)
        }

        var comptimeParamDescriptors: [String: InvocationDescriptor] = [:]
        if hasComptimeParams {
            for (i, param) in subParams.enumerated() where param.isComptime {
                let meta = (i < invMeta.count) ? invMeta[i] : ArgInvocationMeta(origin: nil, isAbstract: false, containsLocal: false)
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
                if sig.canonicalName == LilaStdlibNames.threadsLaunch {
                    if (meta.containsLocal || desc.containsLocalAccess) && desc.args.allSatisfy({ $0.access != "local" }) {
                        throw LilaCompileError.pointerError("invocation containing local access cannot cross threads"
                        )
                    }
                }
                comptimeParamDescriptors[param.name] = desc
            }
        }

        let callerAllowedEffects = ctx.callable.allowedEffects
        var monoName = sig.canonicalName
        if !typeArgs.isEmpty {
            monoName += "__mono<\(typeArgs.map(mangleType).joined(separator: ","))>"
        }
        if !comptimeParamDescriptors.isEmpty {
            let invFp = subParams.filter(\.isComptime).map { comptimeParamDescriptors[$0.name]!.fingerprint }.joined(separator: ";")
            let effFp = callerAllowedEffects.names.joined(separator: ",")
            monoName += "__inv<\(invFp)>__eff<\(effFp)>"
        }
        let monoKey = "func:\(monoName)"
        ctx.program.env.syncCallGraph.setDisplayName(monoName, for: monoKey)
        if sig.canonicalName != LilaStdlibNames.threadsLaunch && sig.canonicalName != LilaStdlibNames.threadsJoin {
            ctx.program.env.syncCallGraph.recordEdge(from: ctx.callable.key, to: monoKey)
        }

        if ctx.program.env.instantiatedFunctions[monoName] == nil {
            guard !ctx.program.activeMonoKeys.contains(monoName) else {
                // Recursive call to currently monomorphizing function
                return (.call(name: monoName, args: loweredArgs), subRet)
            }
            guard ctx.program.activeMonoKeys.count < 32 else {
                throw LilaCompileError.genericRecursionLimitExceeded(monoName)
            }
            ctx.program.activeMonoKeys.append(monoName)
            defer { ctx.program.activeMonoKeys.removeLast() }

            for ta in typeArgs {
                try ensureIsolatedPtrAllowedInContext(ta, contextDesc: "generic function call '\(sig.canonicalName)'", ctx: ctx)
                try ensureTypeReady(ta, ctx: &ctx)
            }
            try ensureIsolatedPtrAllowedInContext(subRet, contextDesc: "generic function call '\(sig.canonicalName)'", ctx: ctx)
            try ensureTypeReady(subRet, ctx: &ctx)
            for p in subParams {
                try ensureIsolatedPtrAllowedInContext(p.type, contextDesc: "generic function call '\(sig.canonicalName)'", ctx: ctx)
                try ensureTypeReady(p.type, ctx: &ctx)
            }

            ctx.program.env.instantiatedFunctions[monoName] = CheckedFunctionSig(
                annotations: sig.annotations,
                isComptime: sig.isComptime,
                canonicalName: monoName,
                typeParams: [],
                params: subParams,
                returnType: subRet,
                rawBody: nil,
                definingScopeDepth: sig.definingScopeDepth
            )
            if !comptimeParamDescriptors.isEmpty {
                ctx.program.env.specializedInvocationParams[monoName] = comptimeParamDescriptors
                ctx.program.env.specializedCallerEffects[monoName] = callerAllowedEffects
            }

            let depth = min(sig.definingScopeDepth, ctx.program.env.scopes.count - 1)
            let savedScopes = Array(ctx.program.env.scopes.dropFirst(depth + 1))
            ctx.program.env.scopes = Array(ctx.program.env.scopes.prefix(depth + 1))
            defer { ctx.program.env.scopes.append(contentsOf: savedScopes) }

            let hasConfinedArgs = typeArgs.contains { containsIsolatedPtr($0, ctx: ctx) != nil }
                || subParams.contains { containsIsolatedPtr($0.type, ctx: ctx) != nil }
                || containsIsolatedPtr(subRet, ctx: ctx) != nil

            let loweredBody = try ctx.withMonomorphizedBody { ctx -> [LilaStmt] in
                ctx.flow.resetForCallable()
                ctx.callable.isCheckingConfinedGenericContainer = hasConfinedArgs
                ctx.callable.key = monoKey
                ctx.callable.syncObjectName = nil
                ctx.callable.isInsideSyncContext = false
                ctx.bindTypeParams([], clearExisting: true)
                ctx.callable.returnType = subRet
                ctx.callable.objectType = nil
                ctx.callable.selfType = nil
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
                ctx.callable.isPure = sig.annotations.isPure
                ctx.callable.allowedEffects = sig.isComptime ? .none : sig.annotations.effectiveEffects(default: .none)
                ctx.callable.isCheckingAbstractComptimeFunction = false
                if ctx.program.env.stdlibCanonicalNames.contains(sig.canonicalName) {
                    ctx.callable.isInsideStdlib = true
                }
                if sig.canonicalName.hasPrefix(LilaStdlibNames.threadsPrefix) {
                    ctx.callable.isInsideStdThreadsModule = true
                }

                let rawBody = sig.rawBody ?? []
                let bodyMap = withComptimeValueTypes(bindings, typeParams: sig.typeParams)
                let subBodyRaw = try rawBody.map { try substituteStmt($0, map: bodyMap, selfType: nil, ctx: ctx) }
                let rawWhere = sig.rawWhereDecls ?? []
                let oldWherePrefix = "\(sig.canonicalName).where"
                let newWherePrefix = "\(monoName).where"
                let subWhere: [LilaStmt]
                let subBody: [LilaStmt]
                if !rawWhere.isEmpty {
                    let subWhereRaw = try rawWhere.map { try substituteStmt($0, map: bodyMap, selfType: nil, ctx: ctx) }
                    subWhere = rewriteWherePrefix(in: subWhereRaw, from: oldWherePrefix, to: newWherePrefix)
                    subBody = rewriteWherePrefix(in: subBodyRaw, from: oldWherePrefix, to: newWherePrefix)
                } else {
                    subWhere = []
                    subBody = subBodyRaw
                }
                let (checkedMonoBody, _) = try checkCallableBody(
                    body: subBody,
                    whereDecls: subWhere,
                    displayName: monoName,
                    params: subParams,
                    returnType: subRet,
                    comptimeParamDescriptors: comptimeParamDescriptors,
                    registerStrictnessParams: false,
                    enforceReturn: false,
                    ctx: &ctx
                )
                return checkedMonoBody
            }
            try enforceDefiniteReturn(body: loweredBody, returnType: subRet, callableName: sig.canonicalName)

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
                    definingScopeDepth: sig.definingScopeDepth
                )
                ctx.program.env.comptimeFunctions[monoName] = fullSig
                ctx.program.env.instantiatedFunctions[monoName] = fullSig
            } else {
                let erasedParams = subParams.map { LilaParam(name: $0.name, type: ctx.program.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable) }
                let erasedRet = ctx.program.env.eraseToRuntimeType(subRet)
                // Emit where every function referenced by compile-time arguments is also visible.
                var emitDepth = sig.definingScopeDepth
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
        }

        return (.call(name: monoName, args: loweredArgs), subRet)
    }

}
