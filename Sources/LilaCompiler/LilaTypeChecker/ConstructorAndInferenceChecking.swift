// ConstructorAndInferenceChecking.swift
//
// Generic struct/object call checking, type argument inference, type calls,
// and struct/object constructor validation for LilaTypeChecker.

import Foundation

extension LilaTypeChecker {
    static func checkGenericStructCall(
        stDef: CheckedStructDef,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let name = stDef.name
        if let conversion = try tryCheckGenericNewtypeConversion(
            name: name,
            typeParams: stDef.typeParams,
            explicitTypeArgs: explicitTypeArgs,
            args: args,
            ctx: &ctx
        ) {
            return conversion
        }
        let paramTypes = try matchStructArgTypes(stDef: stDef, args: args)
        let selfPattern = LilaType.generic(name: name, args: stDef.typeParams.map { .custom($0.name) })
        let (bindings, preChecked, invMeta) = try inferTypeArgumentsWithMeta(
            targetName: name,
            typeParams: stDef.typeParams,
            explicitTypeArgs: explicitTypeArgs,
            paramTypes: paramTypes,
            argExprs: args.map { $0.marker == .take ? .take($0.expr) : $0.expr },
            returnPattern: selfPattern,
            expectedReturnType: expectedType,
            ctx: &ctx
        )

        let typeArgs = stDef.typeParams.map { bindings[$0.name]! }
        try registerComptimeFunctions(in: typeArgs, ctx: &ctx)
        let instantiatedType = LilaType.generic(name: name, args: typeArgs)
        try verifyTypeArgsAgainstParams(
            name: name,
            typeParams: stDef.typeParams,
            args: typeArgs,
            selfType: instantiatedType,
            ctx: ctx
        )

        if !ctx.callable.activeTypeParams.isEmpty || !typeArgs.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
            let subFields = try stDef.fields.map {
                LilaStructField(name: $0.name, type: try substituteType($0.type, map: bindings, selfType: instantiatedType, ctx: ctx))
            }
            let abstractStruct = CheckedStructDef(
                isLocal: stDef.isLocal,
                name: name,
                typeParams: [],
                conformances: [],
                fields: subFields,
                deinitBody: stDef.deinitBody,
                definingScopeDepth: stDef.definingScopeDepth
            )
            let loweredArgs = try checkStructConstructor(structDef: abstractStruct, args: args, preChecked: preChecked, preCheckedProvenances: invMeta.map(\.provenance), ctx: &ctx)
            return (.genericCall(name: name, typeArgs: typeArgs, args: loweredArgs), instantiatedType)
        }

        try ensureTypeReady(instantiatedType, ctx: &ctx)
        let mangled = mangleType(instantiatedType)
        guard let monoDef = ctx.program.env.instantiatedStructs[mangled] else {
            throw LilaCompileError.undefinedType(mangled)
        }
        let loweredArgs = try checkStructConstructor(structDef: monoDef, args: args, preChecked: preChecked, preCheckedProvenances: invMeta.map(\.provenance), ctx: &ctx)
        return (.call(name: mangled, args: loweredArgs), instantiatedType)
    }

    static func checkGenericObjectCall(
        objDef: CheckedObjectDef,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let name = objDef.name
        if let conversion = try tryCheckGenericNewtypeConversion(
            name: name,
            typeParams: objDef.typeParams,
            explicitTypeArgs: explicitTypeArgs,
            args: args,
            ctx: &ctx
        ) {
            return conversion
        }
        let initSlots: [ResolvedCallArgSlot]?
        let paramTypes: [LilaType]
        let inferArgExprs: [LilaExpr]
        if let initDef = objDef.initializer {
            let slots = try resolveCallArguments(
                args: args,
                params: initDef.params,
                callableName: "\(name).init",
                ctx: ctx
            )
            initSlots = slots
            let explicitSlots = slots.filter { $0.sourceArgIndex != nil }
            paramTypes = explicitSlots.map { $0.param.type }
            inferArgExprs = explicitSlots.map { $0.arg.expr }
        } else {
            initSlots = nil
            paramTypes = try matchObjectArgTypes(objDef: objDef, args: args)
            inferArgExprs = args.map { $0.marker == .take ? .take($0.expr) : $0.expr }
        }
        let selfPattern = LilaType.generic(name: name, args: objDef.typeParams.map { .custom($0.name) })
        let (bindings, preChecked, invMeta) = try inferTypeArgumentsWithMeta(
            targetName: name,
            typeParams: objDef.typeParams,
            explicitTypeArgs: explicitTypeArgs,
            paramTypes: paramTypes,
            argExprs: inferArgExprs,
            returnPattern: selfPattern,
            expectedReturnType: expectedType,
            ctx: &ctx
        )

        let typeArgs = objDef.typeParams.map { bindings[$0.name]! }
        try registerComptimeFunctions(in: typeArgs, ctx: &ctx)
        let instantiatedType = LilaType.generic(name: name, args: typeArgs)
        try verifyTypeArgsAgainstParams(
            name: name,
            typeParams: objDef.typeParams,
            args: typeArgs,
            selfType: instantiatedType,
            ctx: ctx
        )

        if !ctx.callable.activeTypeParams.isEmpty || !typeArgs.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
            let subFields = try objDef.fields.map {
                LilaObjectField(
                    visibility: $0.visibility,
                    isMutable: $0.isMutable,
                    name: $0.name,
                    type: try substituteType($0.type, map: bindings, selfType: instantiatedType, ctx: ctx),
                    defaultValue: $0.defaultValue,
                    allowedWarnings: $0.allowedWarnings
                )
            }
            let subInit: LilaObjectInit? = try objDef.initializer.map { initDef in
                let p = try initDef.params.map {
                    LilaParam(
                        name: $0.name,
                        type: try substituteType($0.type, map: bindings, selfType: instantiatedType, ctx: ctx),
                        isTake: $0.isTake,
                        isMutable: $0.isMutable,
                        defaultValue: try $0.defaultValue.map { try substituteExpr($0, map: bindings, selfType: instantiatedType, ctx: ctx) }
                    )
                }
                return LilaObjectInit(annotations: initDef.annotations, visibility: initDef.visibility, params: p, body: initDef.body)
            }
            let abstractObj = CheckedObjectDef(
                annotations: objDef.annotations,
                isLocal: objDef.isLocal,
                isSynchronized: objDef.isSynchronized,
                isIsolated: objDef.isIsolated,
                name: name,
                callGraphID: objDef.callGraphID,
                typeParams: [],
                conformances: [],
                associatedTypes: objDef.associatedTypes,
                fields: subFields,
                initializer: subInit,
                deinitDecl: objDef.deinitDecl,
                methods: objDef.methods,
                operators: objDef.operators,
                definingScopeDepth: objDef.definingScopeDepth
            )
            let alignedPre: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]
            let alignedProvs: [TwoComponentProvenance]
            let ctorArgs: [LilaCallArg]
            if let slots = initSlots, let subInitDef = subInit {
                let explicitSlots = slots.filter { $0.sourceArgIndex != nil }
                var fp: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?] = Array(repeating: nil, count: subInitDef.params.count)
                var fprov: [TwoComponentProvenance] = Array(repeating: .empty, count: subInitDef.params.count)
                for (pos, slot) in explicitSlots.enumerated() {
                    fp[slot.paramIndex] = preChecked[pos]
                    fprov[slot.paramIndex] = invMeta[pos].provenance
                }
                alignedPre = fp
                alignedProvs = fprov
                ctorArgs = slots.map { slot in
                    if slot.sourceArgIndex == nil, let subDef = subInitDef.params[slot.paramIndex].defaultValue {
                        return LilaCallArg(label: nil, marker: .none, expr: subDef, origin: .defaultArg)
                    }
                    return slot.arg
                }
            } else {
                alignedPre = preChecked
                alignedProvs = invMeta.map(\.provenance)
                ctorArgs = args
            }
            let loweredArgs = try checkObjectConstructor(
                objDef: abstractObj,
                args: ctorArgs,
                preChecked: alignedPre,
                preCheckedProvenances: alignedProvs,
                alreadyResolvedInitArgs: initSlots != nil,
                ctx: &ctx
            )
            let ctorResultType: LilaType = abstractObj.isSynchronized ? .pointer(.sync(isMutable: true), instantiatedType) : instantiatedType
            return (.genericCall(name: name, typeArgs: typeArgs, args: loweredArgs), ctorResultType)
        }

        try ensureTypeReady(instantiatedType, ctx: &ctx)
        let mangled = mangleType(instantiatedType)
        guard let monoDef = ctx.program.env.instantiatedObjects[mangled] else {
            throw LilaCompileError.undefinedType(mangled)
        }
        let alignedPre: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]
        let alignedProvs: [TwoComponentProvenance]
        let ctorArgs: [LilaCallArg]
        if let slots = initSlots, let monoInitDef = monoDef.initializer {
            let explicitSlots = slots.filter { $0.sourceArgIndex != nil }
            var fp: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?] = Array(repeating: nil, count: monoInitDef.params.count)
            var fprov: [TwoComponentProvenance] = Array(repeating: .empty, count: monoInitDef.params.count)
            for (pos, slot) in explicitSlots.enumerated() {
                fp[slot.paramIndex] = preChecked[pos]
                fprov[slot.paramIndex] = invMeta[pos].provenance
            }
            alignedPre = fp
            alignedProvs = fprov
            ctorArgs = slots.map { slot in
                if slot.sourceArgIndex == nil, let subDef = monoInitDef.params[slot.paramIndex].defaultValue {
                    return LilaCallArg(label: nil, marker: .none, expr: subDef, origin: .defaultArg)
                }
                return slot.arg
            }
        } else {
            alignedPre = preChecked
            alignedProvs = invMeta.map(\.provenance)
            ctorArgs = args
        }
        let loweredArgs = try checkObjectConstructor(
            objDef: monoDef,
            args: ctorArgs,
            preChecked: alignedPre,
            preCheckedProvenances: alignedProvs,
            alreadyResolvedInitArgs: initSlots != nil,
            ctx: &ctx
        )
        let ctorResultType: LilaType = monoDef.isSynchronized ? .pointer(.sync(isMutable: true), instantiatedType) : instantiatedType
        return (.call(name: mangled, args: loweredArgs), ctorResultType)
    }

    /// Handles `Wrapper<T>(value)` newtype conversion when explicit type arguments match a single
    /// unlabeled argument. Returns `nil` when the call is not a newtype conversion; the speculative
    /// argument check's moved-variable state is rolled back so normal inference can re-check the argument.
    private static func tryCheckGenericNewtypeConversion(
        name: String,
        typeParams: [LilaTypeParam],
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType)? {
        guard let explicit = explicitTypeArgs,
              explicit.count == typeParams.count,
              args.count == 1,
              args[0].label == nil,
              !isUntypedNumericExpr(args[0].expr) else {
            return nil
        }
        let instantiated = LilaType.generic(name: name, args: explicit)
        let savedState = ctx.captureSpeculativeState()
        let rawArgExpr: LilaExpr = (args[0].marker == .take) ? .take(args[0].expr) : args[0].expr
        let (checkedArg, argType, argIso) = try checkExprFull(rawArgExpr, expectedType: nil, ctx: &ctx)
        guard ctx.program.env.isNewtypeDescendant(argType, of: instantiated) else {
            ctx.restoreSpeculativeState(savedState)
            return nil
        }
        if args[0].marker == .mut {
            throw LilaCompileError.pointerError("unexpected 'mut' marker in newtype conversion to '\(instantiated.descriptionName)'")
        }
        if case .selfRef = rawArgExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
            throw DiagnosticBuilder.selfCannotEscape(selfMode: ctx.callable.selfMode)
        }
        if let origin = argIso {
            throw DiagnosticBuilder.isolatedEscape(origin: origin, action: "cannot be converted via newtype")
        }
        try verifyTypeArgsAgainstParams(name: name, typeParams: typeParams, args: explicit, selfType: instantiated, ctx: ctx)
        if ctx.callable.activeTypeParams.isEmpty && explicit.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
            try ensureTypeReady(instantiated, ctx: &ctx)
        }
        let (finalArg, _, _) = try checkAndLowerPointerValueTransfer(
            rawValueExpr: rawArgExpr,
            loweredValue: checkedArg,
            inferredType: ctx.program.env.eraseToRuntimeType(argType),
            targetType: ctx.program.env.eraseToRuntimeType(instantiated),
            isMutableBinding: false,
            contextDesc: "newtype unwrap to '\(instantiated.descriptionName)'",
            ctx: &ctx
        )
        return (finalArg, instantiated)
    }

    private static func matchStructArgTypes(stDef: CheckedStructDef, args: [LilaCallArg]) throws -> [LilaType] {
        let hasLabels = args.contains { $0.label != nil }
        if hasLabels {
            var seen = Set<String>()
            var result: [LilaType] = []
            for arg in args {
                guard let label = arg.label else {
                    throw LilaCompileError.unknownStructField(structName: stDef.name, fieldName: "(positional)")
                }
                guard let fieldDef = stDef.fields.first(where: { $0.name == label }) else {
                    throw LilaCompileError.unknownStructField(structName: stDef.name, fieldName: label)
                }
                if seen.contains(label) {
                    throw LilaCompileError.duplicateArgumentLabel(type: stDef.name, label: label)
                }
                seen.insert(label)
                result.append(fieldDef.type)
            }
            return result
        } else {
            guard args.count == stDef.fields.count else {
                throw LilaCompileError.argumentCountMismatch(expected: stDef.fields.count, actual: args.count)
            }
            return stDef.fields.map(\.type)
        }
    }

    private static func matchObjectArgTypes(objDef: CheckedObjectDef, args: [LilaCallArg]) throws -> [LilaType] {
        if let initDef = objDef.initializer {
            guard args.count == initDef.params.count else {
                throw LilaCompileError.argumentCountMismatch(expected: initDef.params.count, actual: args.count)
            }
            for (i, p) in initDef.params.enumerated() {
                if let label = args[i].label, label != p.name {
                    throw LilaCompileError.typeMismatch(expected: p.name, actual: label)
                }
            }
            return initDef.params.map(\.type)
        } else {
            let hasLabels = args.contains { $0.label != nil }
            if hasLabels {
                var seen = Set<String>()
                var result: [LilaType] = []
                for arg in args {
                    guard let label = arg.label else {
                        throw LilaCompileError.unknownObjectField(objectName: objDef.name, fieldName: "(positional)")
                    }
                    guard let fieldDef = objDef.fields.first(where: { $0.name == label }) else {
                        throw LilaCompileError.unknownObjectField(objectName: objDef.name, fieldName: label)
                    }
                    if seen.contains(label) {
                        throw LilaCompileError.duplicateArgumentLabel(type: objDef.name, label: label)
                    }
                    seen.insert(label)
                    result.append(fieldDef.type)
                }
                return result
            } else {
                guard args.count <= objDef.fields.count else {
                    throw LilaCompileError.argumentCountMismatch(expected: objDef.fields.count, actual: args.count)
                }
                return objDef.fields.prefix(args.count).map(\.type)
            }
        }
    }

    /// Expected-type hint for an argument checked during type-argument inference.
    private static func inferredArgumentHint(
        subPat: LilaType,
        isClos: Bool,
        paramNames: Set<String>,
        ctx: CheckContext
    ) -> LilaType? {
        if isClos {
            return closureExpectedHint(from: subPat, paramNames: paramNames, ctx: ctx)
        }
        let isConcreteOrAbstract = !containsAnyTypeParam(subPat, paramNames)
            && (isConcreteType(subPat, ctx: ctx) || isAbstractType(subPat, ctx: ctx))
        return isConcreteOrAbstract ? (subPat.pointeeType ?? subPat) : nil
    }

    /// Looks up a callee type parameter's `Callable` capability when `pattern` is that type parameter.
    private static func callableCapability(
        forPattern pattern: LilaType,
        typeParams: [LilaTypeParam],
        ctx: CheckContext
    ) -> CallableCapability? {
        let base = pattern.pointeeType ?? pattern
        guard case .custom(let tpName) = base,
              let tp = typeParams.first(where: { $0.name == tpName }),
              let constraint = tp.constraint else {
            return nil
        }
        return capabilities(forConstraint: constraint, selfType: base, ctx: ctx).callable
    }

    private static func shouldDeferCallableArg(
        subPat: LilaType,
        argExpr: LilaExpr,
        typeParams: [LilaTypeParam],
        bindings: [String: LilaType],
        paramNames: Set<String>,
        ctx: CheckContext
    ) -> Bool {
        if closureShouldDeferForParams(pattern: subPat, argExpr: argExpr, paramNames: paramNames, ctx: ctx) {
            return true
        }
        let (isClos, hasOmitted) = isClosureArgExpr(argExpr, ctx: ctx)
        guard isClos && hasOmitted,
              let callableCap = callableCapability(forPattern: subPat, typeParams: typeParams, ctx: ctx) else {
            return false
        }
        return callableCap.params.contains { param in
            let pSub = substituteTypeRaw(param.type, map: bindings, selfType: nil)
            return containsAnyTypeParam(pSub, paramNames)
        }
    }

    private static func unboxedCallableHintForArg(
        subPat: LilaType,
        isClos: Bool,
        typeParams: [LilaTypeParam],
        bindings: [String: LilaType],
        paramNames: Set<String>,
        ctx: CheckContext
    ) -> UnboxedCallableHint? {
        guard isClos,
              let callableCap = callableCapability(forPattern: subPat, typeParams: typeParams, ctx: ctx) else {
            return nil
        }
        let subParams = callableCap.params.map { param in
            LilaFunctionParam(type: substituteTypeRaw(param.type, map: bindings, selfType: nil), isTake: param.isTake)
        }
        let subRetRaw = substituteTypeRaw(callableCap.returnType, map: bindings, selfType: nil)
        let subRet: LilaType? = containsAnyTypeParam(subRetRaw, paramNames) ? nil : subRetRaw
        return UnboxedCallableHint(params: subParams, returnType: subRet)
    }

    private static func unifyCallableConstraint(
        callableCap: CallableCapability,
        concreteType: LilaType,
        paramNames: Set<String>,
        bindings: inout [String: LilaType],
        ctx: CheckContext
    ) -> Bool {
        guard let concInfo = concreteCallableInfo(for: concreteType, env: ctx.program.env),
              concInfo.params.count == callableCap.params.count else {
            return false
        }
        let before = bindings.count
        for (patP, concP) in zip(callableCap.params, concInfo.params) {
            _ = unifyType(pattern: patP.type, concrete: concP.type, typeParamNames: paramNames, bindings: &bindings, allowTopLevelPointerCoercion: true)
        }
        _ = unifyType(pattern: callableCap.returnType, concrete: concInfo.returnType, typeParamNames: paramNames, bindings: &bindings, allowTopLevelPointerCoercion: true)
        return bindings.count > before
    }

    /// Checks one argument, records its pre-checked expression/invocation metadata, and unifies its
    /// parameter pattern into `bindings`.
    private static func checkInferredArgument(
        index: Int,
        paramType: LilaType,
        argExpr: LilaExpr,
        isClos: Bool,
        hint: LilaType?,
        unboxedHint: UnboxedCallableHint?,
        typeParams: [LilaTypeParam],
        paramNames: Set<String>,
        bindings: inout [String: LilaType],
        preChecked: inout [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?],
        invMeta: inout [ArgInvocationMeta],
        ctx: inout CheckContext
    ) throws {
        let prevLocalClos = ctx.isCheckingLocalClosureArg
        let prevUnboxedHint = ctx.unboxedCallableHint
        if isClos { ctx.isCheckingLocalClosureArg = true }
        ctx.unboxedCallableHint = unboxedHint
        defer {
            ctx.isCheckingLocalClosureArg = prevLocalClos
            ctx.unboxedCallableHint = prevUnboxedHint
        }
        ctx.lastExprProvenance = .empty
        let (checkedExpr, actualType, actualIso) = try checkExprFull(argExpr, expectedType: hint, ctx: &ctx)
        preChecked[index] = (checkedExpr, actualType, actualIso)
        invMeta[index] = ArgInvocationMeta(
            origin: ctx.lastExprInvocationOrigin,
            isAbstract: ctx.lastExprIsAbstractComptimeInvocation,
            containsLocal: ctx.lastExprContainsLocalAccess,
            provenance: ctx.lastExprProvenance
        )
        var unifyConcrete = actualType
        let patBase = paramType.pointeeType ?? paramType
        if let info = unboxedCallableInfo(for: actualType, env: ctx.program.env) {
            if case .invocation = patBase, info.params.isEmpty {
                unifyConcrete = .pointer(.single(isMutable: false), .invocation(returnType: info.returnType, effects: info.effects))
            } else if info.kind == .functionItem || !info.takesSelf {
                if case .erasedClosure = patBase {
                    unifyConcrete = .erasedClosure(params: info.params, returnType: info.returnType, effects: info.effects)
                } else if case .function = patBase {
                    unifyConcrete = .function(params: info.params, returnType: info.returnType, effects: info.effects)
                }
            }
        }
        _ = unifyType(pattern: paramType, concrete: unifyConcrete, typeParamNames: paramNames, bindings: &bindings, allowTopLevelPointerCoercion: true)
        if let callableCap = callableCapability(forPattern: paramType, typeParams: typeParams, ctx: ctx) {
            _ = unifyCallableConstraint(
                callableCap: callableCap,
                concreteType: actualType,
                paramNames: paramNames,
                bindings: &bindings,
                ctx: ctx
            )
        }
    }

    static func inferTypeArgumentsWithMeta(
        targetName: String,
        typeParams: [LilaTypeParam],
        explicitTypeArgs: [LilaType]?,
        paramTypes: [LilaType],
        argExprs: [LilaExpr],
        returnPattern: LilaType,
        expectedReturnType: LilaType?,
        initialBindings: [String: LilaType] = [:],
        ctx: inout CheckContext
    ) throws -> (bindings: [String: LilaType], preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?], invMeta: [ArgInvocationMeta]) {
        var preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?] = Array(repeating: nil, count: argExprs.count)
        var invMeta: [ArgInvocationMeta] = Array(
            repeating: ArgInvocationMeta(origin: nil, isAbstract: false, containsLocal: false),
            count: argExprs.count
        )

        if let explicit = explicitTypeArgs {
            guard explicit.count == typeParams.count else {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: targetName,
                    expected: typeParams.count,
                    actual: explicit.count
                )
            }
            var bindings: [String: LilaType] = [:]
            for (i, tp) in typeParams.enumerated() {
                bindings[tp.name] = explicit[i]
            }
            return (bindings, preChecked, invMeta)
        }

        let paramNames = Set(typeParams.map(\.name))
        var bindings: [String: LilaType] = initialBindings

        // Phase 0: Unify expected return/constructed type first so nested/unqualified variants get context
        if let exp = expectedReturnType {
            var tempBindings = bindings
            if unifyType(pattern: returnPattern, concrete: exp, typeParamNames: paramNames, bindings: &tempBindings, allowTopLevelPointerCoercion: true) {
                bindings = tempBindings
            }
        }

        // Phase A: Non-untyped-numeric argument unification (deferring args that need inference from later args)
        var deferredIndices: [Int] = []
        for i in 0..<argExprs.count where i < paramTypes.count {
            if !isUntypedNumericExpr(argExprs[i]) {
                let subPat = substituteTypeRaw(paramTypes[i], map: bindings, selfType: nil)
                let (isClos, _) = isClosureArgExpr(argExprs[i], ctx: ctx)
                if shouldDeferCallableArg(subPat: subPat, argExpr: argExprs[i], typeParams: typeParams, bindings: bindings, paramNames: paramNames, ctx: ctx) {
                    deferredIndices.append(i)
                    continue
                }
                let hint = inferredArgumentHint(subPat: subPat, isClos: isClos, paramNames: paramNames, ctx: ctx)
                let unboxedHint = unboxedCallableHintForArg(subPat: subPat, isClos: isClos, typeParams: typeParams, bindings: bindings, paramNames: paramNames, ctx: ctx)
                let savedState = ctx.captureSpeculativeState()
                do {
                    try checkInferredArgument(
                        index: i,
                        paramType: paramTypes[i],
                        argExpr: argExprs[i],
                        isClos: isClos,
                        hint: hint,
                        unboxedHint: unboxedHint,
                        typeParams: typeParams,
                        paramNames: paramNames,
                        bindings: &bindings,
                        preChecked: &preChecked,
                        invMeta: &invMeta,
                        ctx: &ctx
                    )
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
                    deferredIndices.append(i)
                }
            }
        }

        // Phase C: Untyped numeric literal arguments
        for i in 0..<argExprs.count where i < paramTypes.count && preChecked[i] == nil && isUntypedNumericExpr(argExprs[i]) {
            let subPat = substituteTypeRaw(paramTypes[i], map: bindings, selfType: nil)
            let isUnderlyingNumeric = ctx.program.env.immediateNewtypeUnderlying(subPat)?.isNumeric == true
            let hint: LilaType? = (!containsAnyTypeParam(subPat, paramNames) && (subPat.isNumeric || isAbstractType(subPat, ctx: ctx) || isUnderlyingNumeric)) ? subPat : nil
            try checkInferredArgument(
                index: i,
                paramType: paramTypes[i],
                argExpr: argExprs[i],
                isClos: false,
                hint: hint,
                unboxedHint: nil,
                typeParams: typeParams,
                paramNames: paramNames,
                bindings: &bindings,
                preChecked: &preChecked,
                invMeta: &invMeta,
                ctx: &ctx
            )
        }

        // Phase A2: Retry deferred arguments now that bindings from other arguments and numeric literals are available
        while !deferredIndices.isEmpty {
            var remaining: [Int] = []
            var progressed = false
            for i in deferredIndices {
                let subPat = substituteTypeRaw(paramTypes[i], map: bindings, selfType: nil)
                let (isClos, _) = isClosureArgExpr(argExprs[i], ctx: ctx)
                if shouldDeferCallableArg(subPat: subPat, argExpr: argExprs[i], typeParams: typeParams, bindings: bindings, paramNames: paramNames, ctx: ctx) {
                    remaining.append(i)
                    continue
                }
                let hint = inferredArgumentHint(subPat: subPat, isClos: isClos, paramNames: paramNames, ctx: ctx)
                let unboxedHint = unboxedCallableHintForArg(subPat: subPat, isClos: isClos, typeParams: typeParams, bindings: bindings, paramNames: paramNames, ctx: ctx)
                let savedState = ctx.captureSpeculativeState()
                do {
                    try checkInferredArgument(
                        index: i,
                        paramType: paramTypes[i],
                        argExpr: argExprs[i],
                        isClos: isClos,
                        hint: hint,
                        unboxedHint: unboxedHint,
                        typeParams: typeParams,
                        paramNames: paramNames,
                        bindings: &bindings,
                        preChecked: &preChecked,
                        invMeta: &invMeta,
                        ctx: &ctx
                    )
                    progressed = true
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
                    remaining.append(i)
                }
            }
            if !progressed {
                let firstIdx = remaining[0]
                let subPat = substituteTypeRaw(paramTypes[firstIdx], map: bindings, selfType: nil)
                let (isClos, _) = isClosureArgExpr(argExprs[firstIdx], ctx: ctx)
                let hint = inferredArgumentHint(subPat: subPat, isClos: isClos, paramNames: paramNames, ctx: ctx)
                let unboxedHint = unboxedCallableHintForArg(subPat: subPat, isClos: isClos, typeParams: typeParams, bindings: bindings, paramNames: paramNames, ctx: ctx)
                let prevLocalClos = ctx.isCheckingLocalClosureArg
                let prevUnboxedHint = ctx.unboxedCallableHint
                if isClos { ctx.isCheckingLocalClosureArg = true }
                ctx.unboxedCallableHint = unboxedHint
                defer {
                    ctx.isCheckingLocalClosureArg = prevLocalClos
                    ctx.unboxedCallableHint = prevUnboxedHint
                }
                _ = try checkExpr(argExprs[firstIdx], expectedType: hint, ctx: &ctx)
                break
            }
            deferredIndices = remaining
        }

        // Phase D: Infer remaining unbound params from constraints of bound params (e.g., `<E, C: Container<E>>`, `<In, Out, F: Callable(In) -> Out>`)
        var progressed = true
        while progressed {
            progressed = false
            for tp in typeParams {
                guard let bound = bindings[tp.name], let constraint = tp.constraint else { continue }
                if let callableCap = capabilities(forConstraint: constraint, selfType: .custom(tp.name), ctx: ctx).callable {
                    if unifyCallableConstraint(callableCap: callableCap, concreteType: bound, paramNames: paramNames, bindings: &bindings, ctx: ctx) {
                        progressed = true
                    }
                }
                var refs: [LilaTypespecRef] = []
                collectNamedRefs(in: constraint, into: &refs)
                for ref in refs where !ref.typeArgs.isEmpty {
                    let matches = findConformanceTypeArgs(of: bound, to: ref.name, ctx: ctx)
                    if matches.count == 1, matches[0].count == ref.typeArgs.count {
                        for (patArg, concArg) in zip(ref.typeArgs, matches[0]) {
                            let beforeCount = bindings.count
                            _ = unifyType(pattern: patArg, concrete: concArg, typeParamNames: paramNames, bindings: &bindings)
                            if bindings.count > beforeCount {
                                progressed = true
                            }
                        }
                    }
                }
            }
        }

        // Phase E: Verify every type parameter was bound
        for tp in typeParams {
            guard bindings[tp.name] != nil else {
                if tp.isComptime {
                    throw LilaCompileError.comptimeArgumentRequired(param: tp.name, target: targetName)
                }
                throw LilaCompileError.cannotInferTypeArgument(param: tp.name, target: targetName)
            }
        }

        return (bindings, preChecked, invMeta)
    }

    static func containsAnyTypeParam(_ type: LilaType, _ paramNames: Set<String>) -> Bool {
        if case .custom(let name) = type {
            return paramNames.contains(name)
        }
        return type.anyChild { containsAnyTypeParam($0, paramNames) }
    }

    private static func collectNamedRefs(in expr: LilaTypespecExpr, into refs: inout [LilaTypespecRef]) {
        switch expr {
        case .named(let name, let args):
            refs.append(LilaTypespecRef(name: name, typeArgs: args))
        case .intersection(let l, let r):
            collectNamedRefs(in: l, into: &refs)
            collectNamedRefs(in: r, into: &refs)
        case .union, .behavioral, .callable:
            break
        }
    }

    /// Numeric type calls (`Int(x)`, `UInt64(1)`, `To(x)`, ...): literal parsing,
    /// bounded-generic conversions, and `[trappingNumericConversion]` lint emission.
    static func checkNumericTypeCall(
        targetType: LilaType,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        guard args.count == 1 else {
            throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
        }
        if let label = args[0].label {
            throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: label)
        }
        let argExpr = args[0].expr
        let checkedArg: LilaExpr
        let argType: LilaType

        if case .intLiteral(let raw) = argExpr {
            if let v64 = LilaNumericLiteralParser.parseSigned(raw, as: Int64.self) {
                checkedArg = .int64(v64)
                argType = .int64
            } else if let u64 = LilaNumericLiteralParser.parseUnsigned(raw, as: UInt64.self) {
                checkedArg = .uint64(u64)
                argType = .uint64
            } else {
                throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: "UInt64")
            }
        } else {
            (checkedArg, argType) = try checkExpr(argExpr, expectedType: nil, ctx: &ctx)
        }

        if ctx.program.env.isNewtypeDescendant(argType, of: targetType) {
            return (checkedArg, targetType)
        }
        let effArgType = unwrapLocalPrimitiveBorrow(argType, ctx: ctx)
        if isNumericOrAbstractNumeric(effArgType, ctx: ctx) {
            maybeWarnTrappingNumericConversion(
                rawArgExpr: argExpr,
                fromType: effArgType,
                toType: targetType,
                ctx: &ctx
            )
            return (.numericConvert(target: targetType, expr: checkedArg), targetType)
        }
        throw LilaCompileError.invalidConversion(from: argType.descriptionName, to: targetType.descriptionName)
    }

    private static let float64ToFloat32OverflowMidpoint: Double = 340282356779733661637539395458142568448.0

    private static func maybeWarnTrappingNumericConversion(
        rawArgExpr: LilaExpr,
        fromType: LilaType,
        toType: LilaType,
        ctx: inout CheckContext
    ) {
        guard LilaStrictnessTracker.trappingNumericConversionSeverity(for: ctx.callable.strictness) == .warning,
              !ctx.callable.isCheckingMonomorphizedCopy,
              !ctx.callable.allowedWarnings.contains(.trappingNumericConversion),
              let fromCandidates = concreteNumericCandidates(for: fromType, ctx: ctx),
              let toCandidates = concreteNumericCandidates(for: toType, ctx: ctx) else {
            return
        }
        if isLosslessNumericConversion(fromCandidates: fromCandidates, toCandidates: toCandidates) {
            return
        }
        if isStaticallyInRangeUntypedLiteral(rawArgExpr, toCandidates: toCandidates) {
            return
        }
        let canSuggestSaturating = fromCandidates.allSatisfy(\.isInteger) && toCandidates.allSatisfy(\.isInteger)
        let fromName = fromType.descriptionName
        let toName = toType.descriptionName
        let message: String
        if case .custom = toType {
            if canSuggestSaturating {
                message = "[trappingNumericConversion] converting '\(fromName)' to '\(toName)' may trap on overflow; use 'std.convert.tryConvert<\(fromName), \(toName)>(...)', 'std.convert.saturatingConvert<\(fromName), \(toName)>(...)', or suppress with '@allow(trappingNumericConversion)'"
            } else {
                message = "[trappingNumericConversion] converting '\(fromName)' to '\(toName)' may trap on overflow; use 'std.convert.tryConvert<\(fromName), \(toName)>(...)' or suppress with '@allow(trappingNumericConversion)'"
            }
        } else if canSuggestSaturating {
            message = "[trappingNumericConversion] converting '\(fromName)' to '\(toName)' may trap on overflow; use 'std.convert.try\(toName)(...)', 'std.convert.saturating\(toName)(...)', or suppress with '@allow(trappingNumericConversion)'"
        } else {
            message = "[trappingNumericConversion] converting '\(fromName)' to '\(toName)' may trap on overflow; use 'std.convert.try\(toName)(...)' or suppress with '@allow(trappingNumericConversion)'"
        }
        ctx.program.strictness.recordTrappingNumericConversionWarning(
            message: message,
            level: ctx.callable.strictness,
            suppress: ctx.callable.isCheckingMonomorphizedCopy,
            allowedWarnings: ctx.callable.allowedWarnings
        )
    }

    private static func concreteNumericCandidates(
        for type: LilaType,
        ctx: CheckContext
    ) -> [LilaType]? {
        if type.isNumeric {
            return [type]
        }
        guard case .custom = type else { return nil }
        let caps = capabilities(for: type, ctx: ctx)
        guard caps.isNumeric else { return nil }
        if caps.isSignedInteger {
            return [.int8, .int16, .int32, .int64]
        }
        if caps.isUnsignedInteger {
            return [.uint8, .uint16, .uint32, .uint64]
        }
        if caps.isInteger {
            return [.int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64]
        }
        if caps.isFloat {
            return [.float32, .float64]
        }
        return [.int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .float32, .float64]
    }

    private static func integerBitWidth(_ type: LilaType) -> Int? {
        switch type {
        case .int8, .uint8: return 8
        case .int16, .uint16: return 16
        case .int32, .uint32: return 32
        case .int64, .uint64: return 64
        default: return nil
        }
    }

    private static func isLosslessConcreteNumericConversion(from: LilaType, to: LilaType) -> Bool {
        if from == to { return true }
        if to.isFloat {
            if from.isInteger { return true }
            return from == .float32 && to == .float64
        }
        guard let fromWidth = integerBitWidth(from), let toWidth = integerBitWidth(to) else {
            return false
        }
        if from.isSignedInteger && to.isSignedInteger {
            return fromWidth < toWidth
        }
        if from.isUnsignedInteger && to.isUnsignedInteger {
            return fromWidth < toWidth
        }
        if from.isUnsignedInteger && to.isSignedInteger {
            return fromWidth < toWidth
        }
        return false
    }

    private static func isLosslessNumericConversion(
        fromCandidates: [LilaType],
        toCandidates: [LilaType]
    ) -> Bool {
        for f in fromCandidates {
            for t in toCandidates {
                if !isLosslessConcreteNumericConversion(from: f, to: t) {
                    return false
                }
            }
        }
        return true
    }

    private static func isStaticallyInRangeUntypedLiteral(
        _ expr: LilaExpr,
        toCandidates: [LilaType]
    ) -> Bool {
        var current = expr
        var isNegated = false
        while case .unary(let op, let inner) = current {
            guard op == .negate else { return false }
            isNegated.toggle()
            current = inner
        }
        switch current {
        case .intLiteral(let raw):
            let effectiveRaw = isNegated ? "-\(raw)" : raw
            if let signed = LilaNumericLiteralParser.parseSigned(effectiveRaw, as: Int64.self) {
                return toCandidates.allSatisfy { intFitsInType(signed: signed, target: $0) }
            }
            if !isNegated, let unsigned = LilaNumericLiteralParser.parseUnsigned(raw, as: UInt64.self) {
                return toCandidates.allSatisfy { uintFitsInType(unsigned: unsigned, target: $0) }
            }
            return false
        case .floatLiteral(let raw):
            guard let parsed = LilaNumericLiteralParser.parseDouble(raw) else { return false }
            let d = isNegated ? -parsed : parsed
            guard d.isFinite else { return false }
            return toCandidates.allSatisfy { doubleFitsInType(d, target: $0) }
        default:
            return false
        }
    }

    private static func intFitsInType(signed value: Int64, target: LilaType) -> Bool {
        switch target {
        case .int8: return value >= Int64(Int8.min) && value <= Int64(Int8.max)
        case .int16: return value >= Int64(Int16.min) && value <= Int64(Int16.max)
        case .int32: return value >= Int64(Int32.min) && value <= Int64(Int32.max)
        case .int64: return true
        case .uint8: return value >= 0 && value <= Int64(UInt8.max)
        case .uint16: return value >= 0 && value <= Int64(UInt16.max)
        case .uint32: return value >= 0 && value <= Int64(UInt32.max)
        case .uint64: return value >= 0
        case .float32, .float64: return true
        default: return false
        }
    }

    private static func uintFitsInType(unsigned value: UInt64, target: LilaType) -> Bool {
        switch target {
        case .int8: return value <= UInt64(Int8.max)
        case .int16: return value <= UInt64(Int16.max)
        case .int32: return value <= UInt64(Int32.max)
        case .int64: return value <= UInt64(Int64.max)
        case .uint8: return value <= UInt64(UInt8.max)
        case .uint16: return value <= UInt64(UInt16.max)
        case .uint32: return value <= UInt64(UInt32.max)
        case .uint64: return true
        case .float32, .float64: return true
        default: return false
        }
    }

    private static func doubleFitsInType(_ d: Double, target: LilaType) -> Bool {
        switch target {
        case .int8: return d > -129.0 && d < 128.0
        case .int16: return d > -32769.0 && d < 32768.0
        case .int32: return d > -2147483649.0 && d < 2147483648.0
        case .int64: return d >= -9223372036854775808.0 && d < 9223372036854775808.0
        case .uint8: return d >= 0.0 && d < 256.0
        case .uint16: return d >= 0.0 && d < 65536.0
        case .uint32: return d >= 0.0 && d < 4294967296.0
        case .uint64: return d >= 0.0 && d < 18446744073709551616.0
        case .float32: return abs(d) < float64ToFloat32OverflowMidpoint
        case .float64: return true
        default: return false
        }
    }

    /// Attempts newtype-unwrapping conversion for `StructName(value)` / `ObjectName(value)` / union
    /// alias calls. If the argument is not a newtype descendant, restores speculative moved/strictness
    /// state and returns `nil` so the caller can fall back to normal constructor checking (or report
    /// an undefined type for unions).
    private static func tryNewtypeUnwrapConversion(
        targetType: LilaType,
        typeName: String,
        args: [LilaCallArg],
        genericUnion: (name: String, typeArgs: [LilaType], typeParams: [LilaTypeParam])? = nil,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType)? {
        guard args.count == 1, args[0].label == nil, !isUntypedNumericExpr(args[0].expr) else {
            return nil
        }
        let savedState = ctx.captureSpeculativeState()
        let arg = args[0]
        let rawArgExpr: LilaExpr = (arg.marker == .take) ? .take(arg.expr) : arg.expr
        let (checkedArg, argType, argIso) = try checkExprFull(rawArgExpr, expectedType: nil, ctx: &ctx)
        guard ctx.program.env.isNewtypeDescendant(argType, of: targetType) else {
            ctx.restoreSpeculativeState(savedState)
            return nil
        }
        if arg.marker == .mut {
            throw LilaCompileError.pointerError("unexpected 'mut' marker in newtype unwrap to '\(typeName)'")
        }
        if case .selfRef = rawArgExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
            throw DiagnosticBuilder.selfCannotEscape(selfMode: ctx.callable.selfMode)
        }
        if let origin = argIso {
            throw DiagnosticBuilder.isolatedEscape(origin: origin, action: "cannot be unwrapped from newtype")
        }
        if let generic = genericUnion {
            try verifyTypeArgsAgainstParams(
                name: generic.name,
                typeParams: generic.typeParams,
                args: generic.typeArgs,
                selfType: targetType,
                ctx: ctx
            )
            if ctx.callable.activeTypeParams.isEmpty && generic.typeArgs.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
                try ensureTypeReady(targetType, ctx: &ctx)
            }
        }
        let (finalArg, _, _) = try checkAndLowerPointerValueTransfer(
            rawValueExpr: rawArgExpr,
            loweredValue: checkedArg,
            inferredType: ctx.program.env.eraseToRuntimeType(argType),
            targetType: ctx.program.env.eraseToRuntimeType(targetType),
            isMutableBinding: false,
            contextDesc: "newtype unwrap to '\(typeName)'",
            ctx: &ctx
        )
        return (finalArg, targetType)
    }

    static func checkTypeCall(
        targetType: LilaType,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if targetType.isNumeric {
            return try checkNumericTypeCall(targetType: targetType, args: args, ctx: &ctx)
        }

        if targetType == .string || targetType == .bool || targetType == .void {
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            if let label = args[0].label {
                throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: label)
            }
            let (checkedArg, argType) = try checkExpr(args[0].expr, expectedType: nil, ctx: &ctx)
            if ctx.program.env.isNewtypeDescendant(argType, of: targetType) {
                return (checkedArg, targetType)
            }
            throw LilaCompileError.invalidConversion(from: argType.descriptionName, to: targetType.descriptionName)
        }

        // Generic type alias (e.g., `alias IntBox = Box<Int>` -> `IntBox(42)`)
        if case .generic(let baseName, let typeArgs) = targetType {
            if let st = ctx.program.env.lookupStruct(baseName) {
                return try checkGenericStructCall(stDef: st, explicitTypeArgs: typeArgs, args: args, expectedType: nil, ctx: &ctx)
            }
            if let obj = ctx.program.env.lookupObject(baseName) {
                return try checkGenericObjectCall(objDef: obj, explicitTypeArgs: typeArgs, args: args, expectedType: nil, ctx: &ctx)
            }
            if let uDef = ctx.program.env.lookupUnion(baseName),
               typeArgs.count == uDef.typeParams.count,
               let converted = try tryNewtypeUnwrapConversion(
                   targetType: targetType,
                   typeName: targetType.descriptionName,
                   args: args,
                   genericUnion: (name: baseName, typeArgs: typeArgs, typeParams: uDef.typeParams),
                   ctx: &ctx
               ) {
                return converted
            }
            throw LilaCompileError.undefinedType(targetType.descriptionName)
        }

        guard case .custom(let typeName) = targetType else {
            throw LilaCompileError.undefinedType(targetType.descriptionName)
        }

        if let ntDef = ctx.program.env.lookupNewtype(typeName) {
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            if let label = args[0].label {
                throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: label)
            }
            if args[0].marker == .mut {
                throw LilaCompileError.pointerError("unexpected 'mut' marker in newtype conversion to '\(typeName)'")
            }
            let rawArgExpr: LilaExpr = (args[0].marker == .take) ? .take(args[0].expr) : args[0].expr
            let baseErased = ctx.program.env.eraseToRuntimeType(ntDef.baseRuntimeType)
            let hint: LilaType? = (isUntypedNumericExpr(rawArgExpr) && baseErased.isNumeric)
                ? baseErased
                : baseErased.pointeeType
            var (checkedArg, argType, argIso) = try checkExprFull(rawArgExpr, expectedType: hint, ctx: &ctx)
            if let coerced = try tryCoerceUnboxedCallableToErased(
                expr: checkedArg,
                actualType: argType,
                targetType: baseErased,
                ctx: &ctx
            ) {
                checkedArg = coerced.expr
                argType = coerced.type
            }
            if case .selfRef = rawArgExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                throw DiagnosticBuilder.selfCannotEscape(selfMode: ctx.callable.selfMode)
            }
            if let origin = argIso {
                throw DiagnosticBuilder.isolatedEscape(origin: origin, action: "cannot be wrapped in newtype '\(typeName)'")
            }

            let valid = (argType == targetType) ||
                        ctx.program.env.isNewtypeDescendant(targetType, of: argType) ||
                        ctx.program.env.isNewtypeDescendant(argType, of: targetType) ||
                        (baseErased.isPointer && isTypeAssignable(argType, to: baseErased.pointeeType ?? baseErased))
            guard valid else {
                throw LilaCompileError.invalidConversion(from: argType.descriptionName, to: typeName)
            }
            let (finalArg, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawArgExpr,
                loweredValue: checkedArg,
                inferredType: ctx.program.env.eraseToRuntimeType(argType),
                targetType: baseErased,
                isMutableBinding: false,
                contextDesc: "newtype '\(typeName)'",
                ctx: &ctx
            )
            return (finalArg, targetType)
        }

        if let structDef = ctx.program.env.lookupStruct(typeName) {
            if let converted = try tryNewtypeUnwrapConversion(targetType: targetType, typeName: typeName, args: args, ctx: &ctx) {
                return converted
            }
            let loweredArgs = try checkStructConstructor(structDef: structDef, args: args, ctx: &ctx)
            return (.call(name: typeName, args: loweredArgs), targetType)
        }

        if let objDef = ctx.program.env.lookupObject(typeName) {
            if let converted = try tryNewtypeUnwrapConversion(targetType: targetType, typeName: typeName, args: args, ctx: &ctx) {
                return converted
            }
            let loweredArgs = try checkObjectConstructor(objDef: objDef, args: args, ctx: &ctx)
            let ctorResultType: LilaType = objDef.isSynchronized ? .pointer(.sync(isMutable: true), targetType) : targetType
            return (.call(name: typeName, args: loweredArgs), ctorResultType)
        }

        if ctx.program.env.lookupUnion(typeName) != nil {
            if let converted = try tryNewtypeUnwrapConversion(targetType: targetType, typeName: typeName, args: args, ctx: &ctx) {
                return converted
            }
        }

        throw LilaCompileError.undefinedType(typeName)
    }

    static func checkCallArguments(
        _ args: [LilaCallArg],
        params: [LilaParam],
        calleeEffects: LilaEffectSet = .pure,
        ctx: inout CheckContext,
        stripMismatchedLabels: Bool = false
    ) throws -> [LilaCallArg] {
        return try checkPointerAwareCallArguments(
            args,
            params: params,
            preChecked: nil,
            calleeEffects: calleeEffects,
            ctx: &ctx,
            stripMismatchedLabels: stripMismatchedLabels
        )
    }

    /// Checks, validates, and lowers one field-initializer argument for a struct/object constructor.
    /// `container` is the diagnostic description, e.g. `"struct field 'S.x'"`.
    private static func checkAndLowerConstructorFieldArg(
        rawExpr: LilaExpr,
        originalExpr: LilaExpr,
        index: Int,
        fieldType: LilaType,
        container: String,
        isMutableBinding: Bool,
        preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]?,
        ctx: inout CheckContext
    ) throws -> LilaExpr {
        let expectedExprType = expectedExprHint(for: fieldType)
        let (checkedExpr, valType, valIso): (LilaExpr, LilaType, IsolationOrigin?)
        if let cached = preChecked?[index] {
            (checkedExpr, valType, valIso) = cached
        } else {
            (checkedExpr, valType, valIso) = try checkExprFull(rawExpr, expectedType: expectedExprType, ctx: &ctx)
        }
        try PureReadConditionValidator.forbidSyncPtrArgument(type: valType, ctx: ctx)
        if case .selfRef = rawExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
            throw DiagnosticBuilder.selfCannotEscape(selfMode: ctx.callable.selfMode)
        }
        if let origin = valIso {
            throw DiagnosticBuilder.isolatedEscape(origin: origin, action: "cannot be stored in \(container)")
        }
        if containsLocalType(valType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            throw DiagnosticBuilder.localTypeCannotBeStored(type: valType, container: container)
        }
        try checkNoLocalInvocationEscape(rawExpr, context: container, ctx: ctx)
        let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
            rawValueExpr: rawExpr,
            loweredValue: checkedExpr,
            inferredType: valType,
            targetType: fieldType,
            isMutableBinding: isMutableBinding,
            contextDesc: container,
            ctx: &ctx
        )
        recordVariableEscape(originalExpr, type: valType, context: container, ctx: &ctx)
        return finalExpr
    }

    /// Rejects overlapping exclusive/borrowed access paths among constructor field arguments.
    private static func validateNoConstructorArgPathOverlap(
        argPaths: [(path: AccessPath?, isExclusive: Bool)],
        constructorKind: String,
        name: String
    ) throws {
        for i in 0..<argPaths.count {
            guard let pathI = argPaths[i].path else { continue }
            for j in (i + 1)..<argPaths.count {
                guard let pathJ = argPaths[j].path else { continue }
                if pathI.overlaps(pathJ) && (argPaths[i].isExclusive || argPaths[j].isExclusive) {
                    throw LilaCompileError.pointerError(
                        "conflicting access to overlapping path '\(pathI.rootName)' in \(constructorKind) constructor '\(name)'"
                    )
                }
            }
        }
    }

    private static func constructorFieldParam(
        name: String,
        type: LilaType,
        ctx: CheckContext
    ) -> LilaParam {
        let takesOwnership: Bool
        if case .pointer(.single, _) = type {
            takesOwnership = true
        } else if !isAbstractType(type, ctx: ctx),
                  isNonCopyable(type, ctx: ctx),
                  !isBorrowOnlyMutableLocal(type, ctx: ctx) {
            takesOwnership = true
        } else {
            takesOwnership = false
        }
        return LilaParam(name: name, type: type, isTake: takesOwnership)
    }

    private static func checkStructConstructor(
        structDef: CheckedStructDef,
        args: [LilaCallArg],
        preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]? = nil,
        preCheckedProvenances: [TwoComponentProvenance]? = nil,
        ctx: inout CheckContext
    ) throws -> [LilaCallArg] {
        let name = structDef.name
        if !ctx.callable.isInsideIsolatedObject,
           structDef.fields.contains(where: { containsLinkPtr($0.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) != nil }) {
            throw LilaCompileError.isolationError(
                "cannot construct 'link'-bearing struct '\(name)' outside an 'isolated object'"
            )
        }
        let hasLabels = args.contains { $0.label != nil }

        if structDef.isLocal || structDef.fields.contains(where: { containsLocalType($0.type, ctx: ctx) }) {
            var matchedParams: [LilaParam] = []
            if hasLabels {
                var seenFields = Set<String>()
                for arg in args {
                    guard let label = arg.label else {
                        throw LilaCompileError.unknownStructField(structName: name, fieldName: "(positional)")
                    }
                    guard let fieldDef = structDef.fields.first(where: { $0.name == label }) else {
                        throw LilaCompileError.unknownStructField(structName: name, fieldName: label)
                    }
                    if seenFields.contains(label) {
                        throw LilaCompileError.duplicateArgumentLabel(type: name, label: label)
                    }
                    seenFields.insert(label)
                    matchedParams.append(constructorFieldParam(name: fieldDef.name, type: fieldDef.type, ctx: ctx))
                }
                for fieldDef in structDef.fields where !seenFields.contains(fieldDef.name) {
                    throw LilaCompileError.missingStructField(structName: name, fieldName: fieldDef.name)
                }
            } else {
                guard args.count == structDef.fields.count else {
                    throw LilaCompileError.argumentCountMismatch(expected: structDef.fields.count, actual: args.count)
                }
                matchedParams = structDef.fields.map { constructorFieldParam(name: $0.name, type: $0.type, ctx: ctx) }
            }
            let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
                args,
                params: matchedParams,
                preChecked: preChecked,
                preCheckedProvenances: preCheckedProvenances,
                ctx: &ctx
            )
            ctx.lastExprProvenance = provenanceForLocalCompositeConstruction(
                params: matchedParams,
                argExprs: args.map(\.expr),
                argProvenances: argProvenances,
                ctx: ctx
            )
            return loweredArgs
        }

        var loweredArgs: [LilaCallArg] = []
        var argPaths: [(path: AccessPath?, isExclusive: Bool)] = []

        if hasLabels {
            var seenFields = Set<String>()
            for (i, arg) in args.enumerated() {
                guard let label = arg.label else {
                    throw LilaCompileError.unknownStructField(structName: name, fieldName: "(positional)")
                }
                if arg.marker == .mut {
                    throw LilaCompileError.pointerError("unexpected 'mut' marker in struct constructor '\(name)'")
                }
                guard let fieldDef = structDef.fields.first(where: { $0.name == label }) else {
                    throw LilaCompileError.unknownStructField(structName: name, fieldName: label)
                }
                if seenFields.contains(label) {
                    throw LilaCompileError.duplicateArgumentLabel(type: name, label: label)
                }
                let rawExpr: LilaExpr = (arg.marker == .take) ? .take(arg.expr) : arg.expr
                let finalExpr = try checkAndLowerConstructorFieldArg(
                    rawExpr: rawExpr,
                    originalExpr: arg.expr,
                    index: i,
                    fieldType: fieldDef.type,
                    container: "struct field '\(name).\(label)'",
                    isMutableBinding: true,
                    preChecked: preChecked,
                    ctx: &ctx
                )
                argPaths.append((resolveAccessPath(for: arg.expr, ctx: ctx), arg.marker == .take))
                seenFields.insert(label)
                loweredArgs.append(LilaCallArg(label: label, expr: finalExpr))
            }
            for fieldDef in structDef.fields where !seenFields.contains(fieldDef.name) {
                throw LilaCompileError.missingStructField(structName: name, fieldName: fieldDef.name)
            }
        } else {
            guard args.count == structDef.fields.count else {
                throw LilaCompileError.argumentCountMismatch(expected: structDef.fields.count, actual: args.count)
            }
            for (i, fieldDef) in structDef.fields.enumerated() {
                let arg = args[i]
                if arg.marker == .mut {
                    throw LilaCompileError.pointerError("unexpected 'mut' marker in struct constructor '\(name)'")
                }
                let rawExpr: LilaExpr = (arg.marker == .take) ? .take(arg.expr) : arg.expr
                let finalExpr = try checkAndLowerConstructorFieldArg(
                    rawExpr: rawExpr,
                    originalExpr: arg.expr,
                    index: i,
                    fieldType: fieldDef.type,
                    container: "struct field '\(name).\(fieldDef.name)'",
                    isMutableBinding: true,
                    preChecked: preChecked,
                    ctx: &ctx
                )
                argPaths.append((resolveAccessPath(for: arg.expr, ctx: ctx), arg.marker == .take))
                loweredArgs.append(LilaCallArg(label: nil, expr: finalExpr))
            }
        }
        try validateNoConstructorArgPathOverlap(argPaths: argPaths, constructorKind: "struct", name: name)
        ctx.lastExprProvenance = .empty
        return loweredArgs
    }

    private static func checkObjectConstructor(
        objDef: CheckedObjectDef,
        args: [LilaCallArg],
        preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]? = nil,
        preCheckedProvenances: [TwoComponentProvenance]? = nil,
        alreadyResolvedInitArgs: Bool = false,
        ctx: inout CheckContext
    ) throws -> [LilaCallArg] {
        let name = objDef.name
        if objDef.isIsolated && ctx.callable.isInComptimeContext {
            throw LilaCompileError.comptimeUnsupportedOperation(
                "isolated object '\(name)' cannot be constructed at compile time"
            )
        }
        if objDef.isSynchronized {
            if ctx.callable.isInComptimeContext {
                throw LilaCompileError.comptimeUnsupportedOperation(
                    "synchronized object '\(name)' cannot be constructed at compile time"
                )
            }
            try requirePureCall(calleeIsPure: false, operation: "constructing synchronized object '\(name)'", ctx: &ctx)
        }
        if ctx.callable.isPure {
            try checkLocalValuePureDeinit(.custom(name), context: "constructed value", ctx: &ctx)
        }
        if let initDef = objDef.initializer {
            if initDef.visibility == .private && !canAccessPrivateMember(of: name, ctx: ctx) {
                throw LilaCompileError.inaccessibleMember(type: name, member: "init")
            }
            let initEffects = effectiveMemberEffects(initDef.annotations, on: objDef)
            let allowContainedLocal = ctx.callable.isPure && initEffects == .contained
            let isUnannotatedDefault = !initDef.annotations.hasExplicitEffectAnnotation
                && !objDef.annotations.hasExplicitEffectAnnotation
                && !objDef.isSynchronized
            let initKey = "init:\(objDef.callGraphID)"
            let adaptsSummary = initDef.annotations.adaptsEffects
                ? ctx.program.adaptsSummaries[initKey]
                : nil
            let adaptsScope = ctx.callable.isAdaptsScope
            if initDef.annotations.adaptsEffects && adaptsScope {
                ctx.callable.sawAdaptingOperation = true
                try ctx.withAdaptingOperation { inner in
                    try requireEffects(
                        initEffects,
                        operation: "initializer of '\(name)'",
                        isUnannotatedCalleeDefault: isUnannotatedDefault,
                        allowContainedLocalCallInPure: allowContainedLocal,
                        ctx: &inner
                    )
                    if !allowContainedLocal {
                        try requirePureCall(calleeIsPure: initEffects.isPure, operation: "initializer of '\(name)'", ctx: &inner)
                    }
                }
            } else {
                try requireEffects(
                    initEffects,
                    operation: "initializer of '\(name)'",
                    isUnannotatedCalleeDefault: isUnannotatedDefault,
                    allowContainedLocalCallInPure: allowContainedLocal,
                    ctx: &ctx
                )
                if !allowContainedLocal {
                    try requirePureCall(calleeIsPure: initEffects.isPure, operation: "initializer of '\(name)'", ctx: &ctx)
                }
            }
            let fullArgs: [LilaCallArg]
            if alreadyResolvedInitArgs {
                fullArgs = args
            } else {
                let slots = try resolveCallArguments(
                    args: args,
                    params: initDef.params,
                    callableName: "\(name).init",
                    ctx: ctx
                )
                fullArgs = slots.map(\.arg)
            }
            let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
                fullArgs,
                params: initDef.params,
                preChecked: preChecked,
                preCheckedProvenances: preCheckedProvenances,
                calleeEffects: initEffects,
                defaultContext: .forObjectMember(objDef, visibility: initDef.visibility),
                ctx: &ctx
            )
            if (allowContainedLocal || (initDef.annotations.adaptsEffects && adaptsScope && ctx.callable.adaptsBaseEffects.isPure))
                && !isContainedDirectCallLocalSafe(
                    params: initDef.params,
                    args: fullArgs,
                    argProvenances: argProvenances,
                    ctx: ctx
                ) {
                throw LilaCompileError.pureViolation(
                    reason: "pure function cannot call '@effects(Contained)' initializer of '\(name)' on external mutable state"
                )
            }
            recordAdaptsCallMutationTargets(
                params: initDef.params,
                args: fullArgs,
                argProvenances: argProvenances,
                ctx: ctx
            )
            if initDef.annotations.adaptsEffects, let summary = adaptsSummary {
                let headerBound = adaptsObjectHeaderBound(objDef)
                try enforceAdaptsMemberHeaderBound(
                    summary: summary,
                    objectDisplayName: baseNominalDisplayName(objDef.name),
                    memberName: "init",
                    memberEffects: summary.effectiveEffects,
                    objectBound: headerBound
                )
                if adaptsScope {
                    propagateAdaptsSummary(
                        summary,
                        calleeKey: initKey,
                        params: initDef.params,
                        args: fullArgs,
                        argProvenances: argProvenances,
                        ctx: ctx
                    )
                } else {
                    try enforceAdaptsSpecializationAtCallSite(
                        summary: summary,
                        calleeDisplayName: "\(name).init",
                        params: initDef.params,
                        args: fullArgs,
                        argProvenances: argProvenances,
                        ctx: &ctx
                    )
                }
            } else if initDef.annotations.adaptsEffects && adaptsScope, adaptsSummary == nil {
                registerAdaptsDependencyEdge(
                    calleeKey: initKey,
                    args: fullArgs,
                    argProvenances: argProvenances,
                    ctx: ctx
                )
            }
            let objHasLocalFields = objDef.isLocal
                || objDef.fields.contains(where: { containsLocalType($0.type, ctx: ctx) })
                || initDef.params.contains(where: { containsLocalType($0.type, ctx: ctx) })
            if objHasLocalFields {
                ctx.lastExprProvenance = provenanceForLocalCompositeConstruction(
                    params: initDef.params,
                    argExprs: fullArgs.map(\.expr),
                    argProvenances: argProvenances,
                    ctx: ctx
                )
            } else {
                ctx.lastExprProvenance = .empty
            }
            return loweredArgs
        } else {
            var initialized = Set<String>()
            for field in objDef.fields where field.defaultValue != nil {
                initialized.insert(field.name)
            }
            let hasLabels = args.contains { $0.label != nil }
            if objDef.isLocal || objDef.fields.contains(where: { containsLocalType($0.type, ctx: ctx) }) {
                var matchedParams: [LilaParam] = []
                if hasLabels {
                    var seenLabels = Set<String>()
                    for arg in args {
                        guard let label = arg.label else {
                            throw LilaCompileError.unknownObjectField(objectName: name, fieldName: "(positional)")
                        }
                        guard let fieldDef = objDef.fields.first(where: { $0.name == label }) else {
                            throw LilaCompileError.unknownObjectField(objectName: name, fieldName: label)
                        }
                        if seenLabels.contains(label) {
                            throw LilaCompileError.duplicateArgumentLabel(type: name, label: label)
                        }
                        seenLabels.insert(label)
                        initialized.insert(label)
                        matchedParams.append(constructorFieldParam(name: fieldDef.name, type: fieldDef.type, ctx: ctx))
                    }
                } else {
                    guard args.count <= objDef.fields.count else {
                        throw LilaCompileError.argumentCountMismatch(expected: objDef.fields.count, actual: args.count)
                    }
                    for fieldDef in objDef.fields.prefix(args.count) {
                        initialized.insert(fieldDef.name)
                        matchedParams.append(constructorFieldParam(name: fieldDef.name, type: fieldDef.type, ctx: ctx))
                    }
                }
                for fieldDef in objDef.fields where !initialized.contains(fieldDef.name) {
                    throw LilaCompileError.missingObjectField(objectName: name, fieldName: fieldDef.name)
                }
                let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
                    args,
                    params: matchedParams,
                    preChecked: preChecked,
                    preCheckedProvenances: preCheckedProvenances,
                    ctx: &ctx
                )
                ctx.lastExprProvenance = provenanceForLocalCompositeConstruction(
                    params: matchedParams,
                    argExprs: args.map(\.expr),
                    argProvenances: argProvenances,
                    ctx: ctx
                )
                return loweredArgs
            }

            var loweredArgs: [LilaCallArg] = []
            var argPaths: [(path: AccessPath?, isExclusive: Bool)] = []
            if hasLabels {
                var seenLabels = Set<String>()
                for (i, arg) in args.enumerated() {
                    guard let label = arg.label else {
                        throw LilaCompileError.unknownObjectField(objectName: name, fieldName: "(positional)")
                    }
                    if arg.marker == .mut {
                        throw LilaCompileError.pointerError("unexpected 'mut' marker in object constructor '\(name)'")
                    }
                    guard let fieldDef = objDef.fields.first(where: { $0.name == label }) else {
                        throw LilaCompileError.unknownObjectField(objectName: name, fieldName: label)
                    }
                    if seenLabels.contains(label) {
                        throw LilaCompileError.duplicateArgumentLabel(type: name, label: label)
                    }
                    seenLabels.insert(label)
                    let rawExpr: LilaExpr = (arg.marker == .take) ? .take(arg.expr) : arg.expr
                    let finalExpr = try checkAndLowerConstructorFieldArg(
                        rawExpr: rawExpr,
                        originalExpr: arg.expr,
                        index: i,
                        fieldType: fieldDef.type,
                        container: "object field '\(name).\(label)'",
                        isMutableBinding: fieldDef.isMutable,
                        preChecked: preChecked,
                        ctx: &ctx
                    )
                    argPaths.append((resolveAccessPath(for: arg.expr, ctx: ctx), arg.marker == .take))
                    initialized.insert(label)
                    loweredArgs.append(LilaCallArg(label: label, expr: finalExpr))
                }
            } else {
                guard args.count <= objDef.fields.count else {
                    throw LilaCompileError.argumentCountMismatch(expected: objDef.fields.count, actual: args.count)
                }
                for (i, arg) in args.enumerated() {
                    let fieldDef = objDef.fields[i]
                    if arg.marker == .mut {
                        throw LilaCompileError.pointerError("unexpected 'mut' marker in object constructor '\(name)'")
                    }
                    let rawExpr: LilaExpr = (arg.marker == .take) ? .take(arg.expr) : arg.expr
                    let finalExpr = try checkAndLowerConstructorFieldArg(
                        rawExpr: rawExpr,
                        originalExpr: arg.expr,
                        index: i,
                        fieldType: fieldDef.type,
                        container: "object field '\(name).\(fieldDef.name)'",
                        isMutableBinding: fieldDef.isMutable,
                        preChecked: preChecked,
                        ctx: &ctx
                    )
                    argPaths.append((resolveAccessPath(for: arg.expr, ctx: ctx), arg.marker == .take))
                    initialized.insert(fieldDef.name)
                    loweredArgs.append(LilaCallArg(label: nil, expr: finalExpr))
                }
            }
            try validateNoConstructorArgPathOverlap(argPaths: argPaths, constructorKind: "object", name: name)
            for fieldDef in objDef.fields where !initialized.contains(fieldDef.name) {
                throw LilaCompileError.missingObjectField(objectName: name, fieldName: fieldDef.name)
            }
            ctx.lastExprProvenance = .empty
            return loweredArgs
        }
    }

}
