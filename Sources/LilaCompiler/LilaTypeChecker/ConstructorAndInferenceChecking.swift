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
        if let explicit = explicitTypeArgs,
           explicit.count == stDef.typeParams.count,
           args.count == 1,
           args[0].label == nil,
           !isUntypedNumericExpr(args[0].expr) {
            let instantiated = LilaType.generic(name: name, args: explicit)
            let savedMoved = ctx.flow.movedVariables
            let rawArgExpr: LilaExpr = (args[0].marker == .take) ? .take(args[0].expr) : args[0].expr
            let (checkedArg, argType, argIso) = try checkExprFull(rawArgExpr, expectedType: nil, ctx: &ctx)
            if ctx.program.env.isNewtypeDescendant(argType, of: instantiated) {
                if args[0].marker == .mut {
                    throw LilaCompileError.pointerError("unexpected 'mut' marker in newtype conversion to '\(instantiated.descriptionName)'")
                }
                if case .selfRef = rawArgExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if let origin = argIso {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be converted via newtype"
                    )
                }
                try verifyTypeArgsAgainstParams(name: name, typeParams: stDef.typeParams, args: explicit, selfType: instantiated, ctx: ctx)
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
            ctx.flow.movedVariables = savedMoved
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
            try ensureIsolatedPtrAllowedInContext(instantiatedType, contextDesc: "struct construction '\(instantiatedType.descriptionName)'", ctx: ctx)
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

        try ensureIsolatedPtrAllowedInContext(instantiatedType, contextDesc: "struct construction '\(instantiatedType.descriptionName)'", ctx: ctx)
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
        if let explicit = explicitTypeArgs,
           explicit.count == objDef.typeParams.count,
           args.count == 1,
           args[0].label == nil,
           !isUntypedNumericExpr(args[0].expr) {
            let instantiated = LilaType.generic(name: name, args: explicit)
            let savedMoved = ctx.flow.movedVariables
            let rawArgExpr: LilaExpr = (args[0].marker == .take) ? .take(args[0].expr) : args[0].expr
            let (checkedArg, argType, argIso) = try checkExprFull(rawArgExpr, expectedType: nil, ctx: &ctx)
            if ctx.program.env.isNewtypeDescendant(argType, of: instantiated) {
                if args[0].marker == .mut {
                    throw LilaCompileError.pointerError("unexpected 'mut' marker in newtype conversion to '\(instantiated.descriptionName)'")
                }
                if case .selfRef = rawArgExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if let origin = argIso {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be converted via newtype"
                    )
                }
                try verifyTypeArgsAgainstParams(name: name, typeParams: objDef.typeParams, args: explicit, selfType: instantiated, ctx: ctx)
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
            ctx.flow.movedVariables = savedMoved
        }
        let paramTypes = try matchObjectArgTypes(objDef: objDef, args: args)
        let selfPattern = LilaType.generic(name: name, args: objDef.typeParams.map { .custom($0.name) })
        let inferArgExprs: [LilaExpr] = (objDef.initializer != nil)
            ? args.map(\.expr)
            : args.map { $0.marker == .take ? .take($0.expr) : $0.expr }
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
                    defaultValue: $0.defaultValue
                )
            }
            let subInit: LilaObjectInit? = try objDef.initializer.map { initDef in
                let p = try initDef.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: bindings, selfType: instantiatedType, ctx: ctx), isTake: $0.isTake, isMutable: $0.isMutable)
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
            let loweredArgs = try checkObjectConstructor(objDef: abstractObj, args: args, preChecked: preChecked, preCheckedProvenances: invMeta.map(\.provenance), ctx: &ctx)
            let ctorResultType: LilaType = abstractObj.isSynchronized ? .pointer(.sync(isMutable: true), instantiatedType) : instantiatedType
            return (.genericCall(name: name, typeArgs: typeArgs, args: loweredArgs), ctorResultType)
        }

        try ensureTypeReady(instantiatedType, ctx: &ctx)
        let mangled = mangleType(instantiatedType)
        guard let monoDef = ctx.program.env.instantiatedObjects[mangled] else {
            throw LilaCompileError.undefinedType(mangled)
        }
        let loweredArgs = try checkObjectConstructor(objDef: monoDef, args: args, preChecked: preChecked, preCheckedProvenances: invMeta.map(\.provenance), ctx: &ctx)
        let ctorResultType: LilaType = monoDef.isSynchronized ? .pointer(.sync(isMutable: true), instantiatedType) : instantiatedType
        return (.call(name: mangled, args: loweredArgs), ctorResultType)
    }

    static func matchStructArgTypes(stDef: CheckedStructDef, args: [LilaCallArg]) throws -> [LilaType] {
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

    static func matchObjectArgTypes(objDef: CheckedObjectDef, args: [LilaCallArg]) throws -> [LilaType] {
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

    static func inferTypeArguments(
        targetName: String,
        typeParams: [LilaTypeParam],
        explicitTypeArgs: [LilaType]?,
        paramTypes: [LilaType],
        argExprs: [LilaExpr],
        returnPattern: LilaType,
        expectedReturnType: LilaType?,
        initialBindings: [String: LilaType] = [:],
        ctx: inout CheckContext
    ) throws -> (bindings: [String: LilaType], preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]) {
        let (bindings, preChecked, _) = try inferTypeArgumentsWithMeta(
            targetName: targetName,
            typeParams: typeParams,
            explicitTypeArgs: explicitTypeArgs,
            paramTypes: paramTypes,
            argExprs: argExprs,
            returnPattern: returnPattern,
            expectedReturnType: expectedReturnType,
            initialBindings: initialBindings,
            ctx: &ctx
        )
        return (bindings, preChecked)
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
                if closureShouldDeferForParams(pattern: subPat, argExpr: argExprs[i], paramNames: paramNames, ctx: ctx) {
                    deferredIndices.append(i)
                    continue
                }
                let hint: LilaType? = isClos
                    ? closureExpectedHint(from: subPat, paramNames: paramNames, ctx: ctx)
                    : ((!containsAnyTypeParam(subPat, paramNames) && (isConcreteType(subPat, ctx: ctx) || isAbstractType(subPat, ctx: ctx))) ? (subPat.pointeeType ?? subPat) : nil)
                do {
                    let prevLocalClos = ctx.isCheckingLocalClosureArg
                    if isClos { ctx.isCheckingLocalClosureArg = true }
                    defer { ctx.isCheckingLocalClosureArg = prevLocalClos }
                    ctx.lastExprProvenance = []
                    let (checkedExpr, actualType, actualIso) = try checkExprFull(argExprs[i], expectedType: hint, ctx: &ctx)
                    preChecked[i] = (checkedExpr, actualType, actualIso)
                    invMeta[i] = ArgInvocationMeta(
                        origin: ctx.lastExprInvocationOrigin,
                        isAbstract: ctx.lastExprIsAbstractComptimeInvocation,
                        containsLocal: ctx.lastExprContainsLocalAccess,
                        provenance: ctx.lastExprProvenance
                    )
                    _ = unifyType(pattern: paramTypes[i], concrete: actualType, typeParamNames: paramNames, bindings: &bindings, allowTopLevelPointerCoercion: true)
                } catch LilaCompileError.cannotInferTypeArgument, LilaCompileError.ambiguousVariant {
                    deferredIndices.append(i)
                }
            }
        }

        // Phase C: Untyped numeric literal arguments
        for i in 0..<argExprs.count where i < paramTypes.count && preChecked[i] == nil && isUntypedNumericExpr(argExprs[i]) {
            let subPat = substituteTypeRaw(paramTypes[i], map: bindings, selfType: nil)
            let isUnderlyingNumeric = ctx.program.env.immediateNewtypeUnderlying(subPat)?.isNumeric == true
            let hint: LilaType? = (!containsAnyTypeParam(subPat, paramNames) && (subPat.isNumeric || isAbstractType(subPat, ctx: ctx) || isUnderlyingNumeric)) ? subPat : nil
            ctx.lastExprProvenance = []
            let (checkedExpr, actualType, actualIso) = try checkExprFull(argExprs[i], expectedType: hint, ctx: &ctx)
            preChecked[i] = (checkedExpr, actualType, actualIso)
            invMeta[i] = ArgInvocationMeta(
                origin: ctx.lastExprInvocationOrigin,
                isAbstract: ctx.lastExprIsAbstractComptimeInvocation,
                containsLocal: ctx.lastExprContainsLocalAccess,
                provenance: ctx.lastExprProvenance
            )
            _ = unifyType(pattern: paramTypes[i], concrete: actualType, typeParamNames: paramNames, bindings: &bindings, allowTopLevelPointerCoercion: true)
        }

        // Phase A2: Retry deferred arguments now that bindings from other arguments and numeric literals are available
        while !deferredIndices.isEmpty {
            var remaining: [Int] = []
            var progressed = false
            for i in deferredIndices {
                let subPat = substituteTypeRaw(paramTypes[i], map: bindings, selfType: nil)
                let (isClos, _) = isClosureArgExpr(argExprs[i], ctx: ctx)
                if closureShouldDeferForParams(pattern: subPat, argExpr: argExprs[i], paramNames: paramNames, ctx: ctx) {
                    remaining.append(i)
                    continue
                }
                let hint: LilaType? = isClos
                    ? closureExpectedHint(from: subPat, paramNames: paramNames, ctx: ctx)
                    : ((!containsAnyTypeParam(subPat, paramNames) && (isConcreteType(subPat, ctx: ctx) || isAbstractType(subPat, ctx: ctx))) ? (subPat.pointeeType ?? subPat) : nil)
                do {
                    let prevLocalClos = ctx.isCheckingLocalClosureArg
                    if isClos { ctx.isCheckingLocalClosureArg = true }
                    defer { ctx.isCheckingLocalClosureArg = prevLocalClos }
                    ctx.lastExprProvenance = []
                    let (checkedExpr, actualType, actualIso) = try checkExprFull(argExprs[i], expectedType: hint, ctx: &ctx)
                    preChecked[i] = (checkedExpr, actualType, actualIso)
                    invMeta[i] = ArgInvocationMeta(
                        origin: ctx.lastExprInvocationOrigin,
                        isAbstract: ctx.lastExprIsAbstractComptimeInvocation,
                        containsLocal: ctx.lastExprContainsLocalAccess,
                        provenance: ctx.lastExprProvenance
                    )
                    _ = unifyType(pattern: paramTypes[i], concrete: actualType, typeParamNames: paramNames, bindings: &bindings, allowTopLevelPointerCoercion: true)
                    progressed = true
                } catch LilaCompileError.cannotInferTypeArgument, LilaCompileError.ambiguousVariant {
                    remaining.append(i)
                }
            }
            if !progressed {
                let firstIdx = remaining[0]
                let subPat = substituteTypeRaw(paramTypes[firstIdx], map: bindings, selfType: nil)
                let (isClos, _) = isClosureArgExpr(argExprs[firstIdx], ctx: ctx)
                let hint: LilaType? = isClos
                    ? closureExpectedHint(from: subPat, paramNames: paramNames, ctx: ctx)
                    : ((!containsAnyTypeParam(subPat, paramNames) && (isConcreteType(subPat, ctx: ctx) || isAbstractType(subPat, ctx: ctx))) ? (subPat.pointeeType ?? subPat) : nil)
                let prevLocalClos = ctx.isCheckingLocalClosureArg
                if isClos { ctx.isCheckingLocalClosureArg = true }
                defer { ctx.isCheckingLocalClosureArg = prevLocalClos }
                _ = try checkExpr(argExprs[firstIdx], expectedType: hint, ctx: &ctx)
                break
            }
            deferredIndices = remaining
        }

        // Phase D: Infer remaining unbound params from constraints of bound params (e.g., `<E, C: Container<E>>`)
        var progressed = true
        while progressed {
            progressed = false
            for tp in typeParams {
                guard let bound = bindings[tp.name], let constraint = tp.constraint else { continue }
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

    static func collectNamedRefs(in expr: LilaTypespecExpr, into refs: inout [LilaTypespecRef]) {
        switch expr {
        case .named(let name, let args):
            refs.append(LilaTypespecRef(name: name, typeArgs: args))
        case .intersection(let l, let r):
            collectNamedRefs(in: l, into: &refs)
            collectNamedRefs(in: r, into: &refs)
        case .union, .behavioral:
            break
        }
    }

    static func checkTypeCall(
        targetType: LilaType,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if targetType.isNumeric {
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            guard args[0].label == nil else {
                throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: args[0].label!)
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
            if argType.isNumeric {
                return (.numericConvert(target: targetType, expr: checkedArg), targetType)
            }
            throw LilaCompileError.invalidConversion(from: argType.descriptionName, to: targetType.descriptionName)
        }

        if targetType == .string || targetType == .bool || targetType == .void {
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            guard args[0].label == nil else {
                throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: args[0].label!)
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
               args.count == 1,
               args[0].label == nil,
               !isUntypedNumericExpr(args[0].expr) {
                let (checkedArg, argType) = try checkExpr(args[0].expr, expectedType: nil, ctx: &ctx)
                if ctx.program.env.isNewtypeDescendant(argType, of: targetType) {
                    try verifyTypeArgsAgainstParams(name: baseName, typeParams: uDef.typeParams, args: typeArgs, selfType: targetType, ctx: ctx)
                    if ctx.callable.activeTypeParams.isEmpty && typeArgs.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
                        try ensureTypeReady(targetType, ctx: &ctx)
                    }
                    return (checkedArg, targetType)
                }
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
            guard args[0].label == nil else {
                throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: args[0].label!)
            }
            if args[0].marker == .mut {
                throw LilaCompileError.pointerError("unexpected 'mut' marker in newtype conversion to '\(typeName)'")
            }
            let rawArgExpr: LilaExpr = (args[0].marker == .take) ? .take(args[0].expr) : args[0].expr
            let baseErased = ctx.program.env.eraseToRuntimeType(ntDef.baseRuntimeType)
            let hint: LilaType? = (isUntypedNumericExpr(rawArgExpr) && baseErased.isNumeric)
                ? baseErased
                : baseErased.pointeeType
            let (checkedArg, argType, argIso) = try checkExprFull(rawArgExpr, expectedType: hint, ctx: &ctx)
            if case .selfRef = rawArgExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                )
            }
            if let origin = argIso {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be wrapped in newtype '\(typeName)'"
                )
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
            if args.count == 1 && args[0].label == nil && !isUntypedNumericExpr(args[0].expr) {
                let savedMoved = ctx.flow.movedVariables
                let savedStrictness = ctx.program.strictness
                let rawArgExpr: LilaExpr = (args[0].marker == .take) ? .take(args[0].expr) : args[0].expr
                let (checkedArg, argType, argIso) = try checkExprFull(rawArgExpr, expectedType: nil, ctx: &ctx)
                if ctx.program.env.isNewtypeDescendant(argType, of: targetType) {
                    if args[0].marker == .mut {
                        throw LilaCompileError.pointerError("unexpected 'mut' marker in newtype unwrap to '\(typeName)'")
                    }
                    if case .selfRef = rawArgExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                        throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                        )
                    }
                    if let origin = argIso {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be unwrapped from newtype"
                        )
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
                ctx.flow.movedVariables = savedMoved
                ctx.program.strictness = savedStrictness
            }
            try ensureIsolatedPtrAllowedInContext(targetType, contextDesc: "struct construction '\(typeName)'", ctx: ctx)
            let loweredArgs = try checkStructConstructor(structDef: structDef, args: args, ctx: &ctx)
            return (.call(name: typeName, args: loweredArgs), targetType)
        }

        if let objDef = ctx.program.env.lookupObject(typeName) {
            if args.count == 1 && args[0].label == nil && !isUntypedNumericExpr(args[0].expr) {
                let savedMoved = ctx.flow.movedVariables
                let savedStrictness = ctx.program.strictness
                let rawArgExpr: LilaExpr = (args[0].marker == .take) ? .take(args[0].expr) : args[0].expr
                let (checkedArg, argType, argIso) = try checkExprFull(rawArgExpr, expectedType: nil, ctx: &ctx)
                if ctx.program.env.isNewtypeDescendant(argType, of: targetType) {
                    if args[0].marker == .mut {
                        throw LilaCompileError.pointerError("unexpected 'mut' marker in newtype unwrap to '\(typeName)'")
                    }
                    if case .selfRef = rawArgExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                        throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                        )
                    }
                    if let origin = argIso {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be unwrapped from newtype"
                        )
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
                ctx.flow.movedVariables = savedMoved
                ctx.program.strictness = savedStrictness
            }
            let loweredArgs = try checkObjectConstructor(objDef: objDef, args: args, ctx: &ctx)
            let ctorResultType: LilaType = objDef.isSynchronized ? .pointer(.sync(isMutable: true), targetType) : targetType
            return (.call(name: typeName, args: loweredArgs), ctorResultType)
        }

        if ctx.program.env.lookupUnion(typeName) != nil {
            if args.count == 1 && args[0].label == nil && !isUntypedNumericExpr(args[0].expr) {
                let rawArgExpr: LilaExpr = (args[0].marker == .take) ? .take(args[0].expr) : args[0].expr
                let (checkedArg, argType, argIso) = try checkExprFull(rawArgExpr, expectedType: nil, ctx: &ctx)
                if ctx.program.env.isNewtypeDescendant(argType, of: targetType) {
                    if args[0].marker == .mut {
                        throw LilaCompileError.pointerError("unexpected 'mut' marker in newtype unwrap to '\(typeName)'")
                    }
                    if case .selfRef = rawArgExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                        throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                        )
                    }
                    if let origin = argIso {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be unwrapped from newtype"
                        )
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
            }
        }

        throw LilaCompileError.undefinedType(typeName)
    }

    static func checkCallArguments(
        _ args: [LilaCallArg],
        params: [LilaParam],
        calleeEffects: LilaEffectSet = .none,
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

    static func checkStructConstructor(
        structDef: CheckedStructDef,
        args: [LilaCallArg],
        preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]? = nil,
        preCheckedProvenances: [[ProvenanceRoot]]? = nil,
        ctx: inout CheckContext
    ) throws -> [LilaCallArg] {
        let name = structDef.name
        let hasLabels = args.contains { $0.label != nil }

        if structDef.isLocal {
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
                    matchedParams.append(LilaParam(name: fieldDef.name, type: fieldDef.type))
                }
                for fieldDef in structDef.fields where !seenFields.contains(fieldDef.name) {
                    throw LilaCompileError.missingStructField(structName: name, fieldName: fieldDef.name)
                }
            } else {
                guard args.count == structDef.fields.count else {
                    throw LilaCompileError.argumentCountMismatch(expected: structDef.fields.count, actual: args.count)
                }
                matchedParams = structDef.fields.map { LilaParam(name: $0.name, type: $0.type) }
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
                let expectedExprType = fieldDef.type.pointeeType ?? fieldDef.type
                let (checkedExpr, valType, valIso): (LilaExpr, LilaType, IsolationOrigin?)
                if let cached = preChecked?[i] {
                    (checkedExpr, valType, valIso) = cached
                } else {
                    (checkedExpr, valType, valIso) = try checkExprFull(rawExpr, expectedType: expectedExprType, ctx: &ctx)
                }
                if case .selfRef = rawExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if let origin = valIso {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in struct field '\(name).\(label)'"
                    )
                }
                if containsLocalType(valType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    throw LilaCompileError.pointerError("local type '\(valType.descriptionName)' cannot be stored in struct field '\(name).\(label)'"
                    )
                }
                try checkNoLocalInvocationEscape(rawExpr, context: "struct field '\(name).\(label)'", ctx: ctx)
                let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: rawExpr,
                    loweredValue: checkedExpr,
                    inferredType: valType,
                    targetType: fieldDef.type,
                    isMutableBinding: true,
                    contextDesc: "struct field '\(name).\(label)'",
                    ctx: &ctx
                )
                recordVariableEscape(arg.expr, type: valType, context: "struct field '\(name).\(label)'", ctx: &ctx)
                argPaths.append((resolveAccessPath(for: arg.expr, ctx: ctx), arg.marker == .take))
                seenFields.insert(label)
                loweredArgs.append(LilaCallArg(label: label, expr: finalExpr))
            }
            for fieldDef in structDef.fields {
                if !seenFields.contains(fieldDef.name) {
                    throw LilaCompileError.missingStructField(structName: name, fieldName: fieldDef.name)
                }
            }
        } else {
            guard args.count == structDef.fields.count else {
                throw LilaCompileError.argumentCountMismatch(expected: structDef.fields.count, actual: args.count)
            }
            for (i, fieldDef) in structDef.fields.enumerated() {
                if args[i].marker == .mut {
                    throw LilaCompileError.pointerError("unexpected 'mut' marker in struct constructor '\(name)'")
                }
                let rawExpr: LilaExpr = (args[i].marker == .take) ? .take(args[i].expr) : args[i].expr
                let expectedExprType = fieldDef.type.pointeeType ?? fieldDef.type
                let (checkedExpr, valType, valIso): (LilaExpr, LilaType, IsolationOrigin?)
                if let cached = preChecked?[i] {
                    (checkedExpr, valType, valIso) = cached
                } else {
                    (checkedExpr, valType, valIso) = try checkExprFull(rawExpr, expectedType: expectedExprType, ctx: &ctx)
                }
                if case .selfRef = rawExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if let origin = valIso {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in struct field '\(name).\(fieldDef.name)'"
                    )
                }
                if containsLocalType(valType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    throw LilaCompileError.pointerError("local type '\(valType.descriptionName)' cannot be stored in struct field '\(name).\(fieldDef.name)'"
                    )
                }
                try checkNoLocalInvocationEscape(rawExpr, context: "struct field '\(name).\(fieldDef.name)'", ctx: ctx)
                let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: rawExpr,
                    loweredValue: checkedExpr,
                    inferredType: valType,
                    targetType: fieldDef.type,
                    isMutableBinding: true,
                    contextDesc: "struct field '\(name).\(fieldDef.name)'",
                    ctx: &ctx
                )
                recordVariableEscape(args[i].expr, type: valType, context: "struct field '\(name).\(fieldDef.name)'", ctx: &ctx)
                argPaths.append((resolveAccessPath(for: args[i].expr, ctx: ctx), args[i].marker == .take))
                loweredArgs.append(LilaCallArg(label: nil, expr: finalExpr))
            }
        }
        for i in 0..<argPaths.count {
            guard let pathI = argPaths[i].path else { continue }
            for j in (i + 1)..<argPaths.count {
                guard let pathJ = argPaths[j].path else { continue }
                if pathI.overlaps(pathJ) && (argPaths[i].isExclusive || argPaths[j].isExclusive) {
                    throw LilaCompileError.pointerError("conflicting access to overlapping path '\(pathI.rootName)' in struct constructor '\(name)'"
                    )
                }
            }
        }
        ctx.lastExprProvenance = []
        return loweredArgs
    }

    static func checkObjectConstructor(
        objDef: CheckedObjectDef,
        args: [LilaCallArg],
        preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]? = nil,
        preCheckedProvenances: [[ProvenanceRoot]]? = nil,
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
        } else if ctx.callable.activeTypeParams.isEmpty {
            if objDef.initializer != nil {
                let initKey = "init:\(objDef.callGraphID)"
                ctx.program.env.syncCallGraph.setDisplayName("\(name).init", for: initKey)
                ctx.program.env.syncCallGraph.recordEdge(from: ctx.callable.key, to: initKey)
            } else {
                for field in objDef.fields where field.defaultValue != nil {
                    let fKey = "fieldInit:\(objDef.callGraphID).\(field.name)"
                    ctx.program.env.syncCallGraph.setDisplayName("\(name).\(field.name)", for: fKey)
                    ctx.program.env.syncCallGraph.recordEdge(from: ctx.callable.key, to: fKey)
                }
            }
        }
        if let initDef = objDef.initializer {
            if initDef.visibility == .private && ctx.callable.objectType != name {
                throw LilaCompileError.inaccessibleMember(type: name, member: "init")
            }
            let (initEffects, initPure) = effectiveMemberEffects(initDef.annotations, on: objDef)
            try requireEffects(initEffects, operation: "initializer of '\(name)'", ctx: ctx)
            try requirePureCall(calleeIsPure: initPure, operation: "initializer of '\(name)'", ctx: &ctx)
            let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
                args,
                params: initDef.params,
                preChecked: preChecked,
                preCheckedProvenances: preCheckedProvenances,
                calleeEffects: initEffects,
                ctx: &ctx
            )
            if objDef.isLocal {
                ctx.lastExprProvenance = provenanceForLocalCompositeConstruction(
                    params: initDef.params,
                    argExprs: args.map(\.expr),
                    argProvenances: argProvenances,
                    ctx: ctx
                )
            } else {
                ctx.lastExprProvenance = []
            }
            return loweredArgs
        } else {
            var initialized = Set<String>()
            for field in objDef.fields where field.defaultValue != nil {
                initialized.insert(field.name)
            }
            let hasLabels = args.contains { $0.label != nil }
            if objDef.isLocal {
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
                        matchedParams.append(LilaParam(name: fieldDef.name, type: fieldDef.type))
                    }
                } else {
                    guard args.count <= objDef.fields.count else {
                        throw LilaCompileError.argumentCountMismatch(expected: objDef.fields.count, actual: args.count)
                    }
                    for (i, _) in args.enumerated() {
                        let fieldDef = objDef.fields[i]
                        initialized.insert(fieldDef.name)
                        matchedParams.append(LilaParam(name: fieldDef.name, type: fieldDef.type))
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
                    let expectedExprType = fieldDef.type.pointeeType ?? fieldDef.type
                    let (checkedExpr, valType, valIso): (LilaExpr, LilaType, IsolationOrigin?)
                    if let cached = preChecked?[i] {
                        (checkedExpr, valType, valIso) = cached
                    } else {
                        (checkedExpr, valType, valIso) = try checkExprFull(rawExpr, expectedType: expectedExprType, ctx: &ctx)
                    }
                    if case .selfRef = rawExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                        throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                        )
                    }
                    if let origin = valIso {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in object field '\(name).\(label)'"
                        )
                    }
                    if containsLocalType(valType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                        throw LilaCompileError.pointerError("local type '\(valType.descriptionName)' cannot be stored in object field '\(name).\(label)'"
                        )
                    }
                    try checkNoLocalInvocationEscape(rawExpr, context: "object field '\(name).\(label)'", ctx: ctx)
                    let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                        rawValueExpr: rawExpr,
                        loweredValue: checkedExpr,
                        inferredType: valType,
                        targetType: fieldDef.type,
                        isMutableBinding: fieldDef.isMutable,
                        contextDesc: "object field '\(name).\(label)'",
                        ctx: &ctx
                    )
                    recordVariableEscape(arg.expr, type: valType, context: "object field '\(name).\(label)'", ctx: &ctx)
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
                    let expectedExprType = fieldDef.type.pointeeType ?? fieldDef.type
                    let (checkedExpr, valType, valIso): (LilaExpr, LilaType, IsolationOrigin?)
                    if let cached = preChecked?[i] {
                        (checkedExpr, valType, valIso) = cached
                    } else {
                        (checkedExpr, valType, valIso) = try checkExprFull(rawExpr, expectedType: expectedExprType, ctx: &ctx)
                    }
                    if case .selfRef = rawExpr, (ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing) {
                        throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")'"
                        )
                    }
                    if let origin = valIso {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in object field '\(name).\(fieldDef.name)'"
                        )
                    }
                    if containsLocalType(valType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                        throw LilaCompileError.pointerError("local type '\(valType.descriptionName)' cannot be stored in object field '\(name).\(fieldDef.name)'"
                        )
                    }
                    try checkNoLocalInvocationEscape(rawExpr, context: "object field '\(name).\(fieldDef.name)'", ctx: ctx)
                    let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                        rawValueExpr: rawExpr,
                        loweredValue: checkedExpr,
                        inferredType: valType,
                        targetType: fieldDef.type,
                        isMutableBinding: fieldDef.isMutable,
                        contextDesc: "object field '\(name).\(fieldDef.name)'",
                        ctx: &ctx
                    )
                    recordVariableEscape(arg.expr, type: valType, context: "object field '\(name).\(fieldDef.name)'", ctx: &ctx)
                    argPaths.append((resolveAccessPath(for: arg.expr, ctx: ctx), arg.marker == .take))
                    initialized.insert(fieldDef.name)
                    loweredArgs.append(LilaCallArg(label: nil, expr: finalExpr))
                }
            }
            for i in 0..<argPaths.count {
                guard let pathI = argPaths[i].path else { continue }
                for j in (i + 1)..<argPaths.count {
                    guard let pathJ = argPaths[j].path else { continue }
                    if pathI.overlaps(pathJ) && (argPaths[i].isExclusive || argPaths[j].isExclusive) {
                        throw LilaCompileError.pointerError("conflicting access to overlapping path '\(pathI.rootName)' in object constructor '\(name)'"
                        )
                    }
                }
            }
            for fieldDef in objDef.fields {
                if !initialized.contains(fieldDef.name) {
                    throw LilaCompileError.missingObjectField(objectName: name, fieldName: fieldDef.name)
                }
            }
            ctx.lastExprProvenance = []
            return loweredArgs
        }
    }

}
