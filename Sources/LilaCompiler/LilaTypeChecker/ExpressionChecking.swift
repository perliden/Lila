// ExpressionChecking.swift
//
// Numeric/abstract literal helpers, core expression type checking and
// lowering (`checkExprFullInner`), and binary operator checking for LilaTypeChecker.

import Foundation

extension LilaTypeChecker {
    // MARK: Expression Checking & Lowering

    static func isAbstractType(_ type: LilaType, ctx: CheckContext) -> Bool {
        switch type {
        case .custom(let name):
            return ctx.callable.activeTypeParams[name] != nil
        case .associated(let base, _):
            return isAbstractType(base, ctx: ctx)
        default:
            return false
        }
    }

    static func isNumericOrAbstractNumeric(_ type: LilaType, ctx: CheckContext) -> Bool {
        if type.isNumeric { return true }
        if isAbstractType(type, ctx: ctx) {
            return capabilities(for: type, ctx: ctx).isNumeric
        }
        return false
    }

    static func isIntegerOrAbstractInteger(_ type: LilaType, ctx: CheckContext) -> Bool {
        if type.isInteger { return true }
        if isAbstractType(type, ctx: ctx) {
            return capabilities(for: type, ctx: ctx).isInteger
        }
        return false
    }

    static func isFloatOrAbstractFloat(_ type: LilaType, ctx: CheckContext) -> Bool {
        if type.isFloat { return true }
        if isAbstractType(type, ctx: ctx) {
            return capabilities(for: type, ctx: ctx).isFloat
        }
        return false
    }

    static func isSignedNumericOrAbstract(_ type: LilaType, ctx: CheckContext) -> Bool {
        if type.isSignedInteger || type.isFloat { return true }
        if isAbstractType(type, ctx: ctx) {
            let caps = capabilities(for: type, ctx: ctx)
            return caps.isSignedInteger || caps.isFloat
        }
        return false
    }

    static func isUntypedNumericExpr(_ expr: LilaExpr) -> Bool {
        switch expr {
        case .intLiteral, .floatLiteral:
            return true
        case .unary(let op, let inner) where op == .negate || op == .bitNot:
            return isUntypedNumericExpr(inner)
        case .binary(let op, let lhs, let rhs):
            switch op {
            case .add, .subtract, .multiply, .divide, .intDivide, .intModulo,
                 .bitAnd, .bitOr, .bitXor, .shl, .shr:
                return isUntypedNumericExpr(lhs) && isUntypedNumericExpr(rhs)
            default:
                return false
            }
        default:
            return false
        }
    }

    static func checkNumericPairFull(
        _ lhsExpr: LilaExpr,
        _ rhsExpr: LilaExpr,
        expectedHint: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType, IsolationOrigin?, LilaExpr, LilaType, IsolationOrigin?) {
        let lhsUntyped = isUntypedNumericExpr(lhsExpr)
        let rhsUntyped = isUntypedNumericExpr(rhsExpr)

        if !lhsUntyped && rhsUntyped {
            let (lExpr, lType, lIso) = try checkExprFull(lhsExpr, expectedType: nil, ctx: &ctx)
            let hint = isNumericOrAbstractNumeric(lType, ctx: ctx) ? lType : expectedHint
            let (rExpr, rType, rIso) = try checkExprFull(rhsExpr, expectedType: hint, ctx: &ctx)
            return (lExpr, lType, lIso, rExpr, rType, rIso)
        } else if lhsUntyped && !rhsUntyped {
            let (rExpr, rType, rIso) = try checkExprFull(rhsExpr, expectedType: nil, ctx: &ctx)
            let hint = isNumericOrAbstractNumeric(rType, ctx: ctx) ? rType : expectedHint
            let (lExpr, lType, lIso) = try checkExprFull(lhsExpr, expectedType: hint, ctx: &ctx)
            return (lExpr, lType, lIso, rExpr, rType, rIso)
        } else if lhsUntyped && rhsUntyped {
            let hint = (expectedHint.map { isNumericOrAbstractNumeric($0, ctx: ctx) } == true) ? expectedHint : nil
            let (lExpr, lType, lIso) = try checkExprFull(lhsExpr, expectedType: hint, ctx: &ctx)
            let (rExpr, rType, rIso) = try checkExprFull(rhsExpr, expectedType: hint, ctx: &ctx)
            return (lExpr, lType, lIso, rExpr, rType, rIso)
        } else {
            let (lExpr, lType, lIso) = try checkExprFull(lhsExpr, expectedType: nil, ctx: &ctx)
            let (rExpr, rType, rIso) = try checkExprFull(rhsExpr, expectedType: nil, ctx: &ctx)
            return (lExpr, lType, lIso, rExpr, rType, rIso)
        }
    }

    static func checkNumericPair(
        _ lhsExpr: LilaExpr,
        _ rhsExpr: LilaExpr,
        expectedHint: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType, LilaExpr, LilaType) {
        let (lExpr, lType, _, rExpr, rType, _) = try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: expectedHint, ctx: &ctx)
        return (lExpr, lType, rExpr, rType)
    }

    static func checkExpr(
        _ expr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let (lowered, type, _) = try checkExprFull(expr, expectedType: expectedType, ctx: &ctx)
        return (lowered, type)
    }

    static func checkExprFull(
        _ expr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        ctx.lastExprProvenance = []
        let result = try checkExprFullInner(expr, expectedType: expectedType, ctx: &ctx)
        if !containsLocalType(result.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
            && !(ctx.lastExprContainsLocalAccess && isInvocationType(result.type)) {
            ctx.lastExprProvenance = []
        }
        return result
    }

    static func checkExprFullInner(
        _ expr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        ctx.lastExprInvocationOrigin = nil
        ctx.lastExprContainsLocalAccess = false
        ctx.lastExprIsAbstractComptimeInvocation = false
        let tryErrHint = ctx.tryExpectedErrorType
        ctx.tryExpectedErrorType = nil
        switch expr {
        case .intLiteral(let raw):
            if let exp = expectedType, isAbstractType(exp, ctx: ctx) {
                let caps = capabilities(for: exp, ctx: ctx)
                if caps.isInteger {
                    if caps.isUnsignedInteger {
                        guard LilaNumericLiteralParser.parseUnsigned(raw, as: UInt64.self) != nil else {
                            throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: exp.descriptionName)
                        }
                    } else if LilaNumericLiteralParser.parseSigned(raw, as: Int64.self) == nil &&
                              LilaNumericLiteralParser.parseUnsigned(raw, as: UInt64.self) == nil {
                        throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: exp.descriptionName)
                    }
                    return (.intLiteral(raw), exp, nil)
                }
            }
            let targetType: LilaType
            if let exp = expectedType {
                if exp.isInteger {
                    targetType = exp
                } else if let underlying = ctx.program.env.immediateNewtypeUnderlying(exp), underlying.isInteger {
                    targetType = underlying
                } else {
                    targetType = .int64
                }
            } else {
                targetType = .int64
            }
            switch targetType {
            case .int8:
                guard let v = LilaNumericLiteralParser.parseSigned(raw, as: Int8.self) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.int8(v), .int8, nil)
            case .int16:
                guard let v = LilaNumericLiteralParser.parseSigned(raw, as: Int16.self) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.int16(v), .int16, nil)
            case .int32:
                guard let v = LilaNumericLiteralParser.parseSigned(raw, as: Int32.self) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.int32(v), .int32, nil)
            case .int64:
                guard let v = LilaNumericLiteralParser.parseSigned(raw, as: Int64.self) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.int64(v), .int64, nil)
            case .uint8:
                guard let v = LilaNumericLiteralParser.parseUnsigned(raw, as: UInt8.self) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.uint8(v), .uint8, nil)
            case .uint16:
                guard let v = LilaNumericLiteralParser.parseUnsigned(raw, as: UInt16.self) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.uint16(v), .uint16, nil)
            case .uint32:
                guard let v = LilaNumericLiteralParser.parseUnsigned(raw, as: UInt32.self) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.uint32(v), .uint32, nil)
            case .uint64:
                guard let v = LilaNumericLiteralParser.parseUnsigned(raw, as: UInt64.self) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.uint64(v), .uint64, nil)
            default:
                guard let v = LilaNumericLiteralParser.parseSigned(raw, as: Int64.self) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: "Int64")
                }
                return (.int64(v), .int64, nil)
            }

        case .floatLiteral(let raw):
            if let exp = expectedType, isAbstractType(exp, ctx: ctx) {
                let caps = capabilities(for: exp, ctx: ctx)
                if caps.isFloat {
                    guard let d = LilaNumericLiteralParser.parseDouble(raw), d.isFinite else {
                        throw LilaCompileError.invalidFloatLiteral(raw)
                    }
                    return (.floatLiteral(raw), exp, nil)
                }
            }
            let isFloat32Hint = (expectedType == .float32) || (expectedType.flatMap { ctx.program.env.immediateNewtypeUnderlying($0) } == .float32)
            if isFloat32Hint {
                guard let f = LilaNumericLiteralParser.parseFloat(raw), f.isFinite else {
                    throw LilaCompileError.invalidFloatLiteral(raw)
                }
                return (.float32(f), .float32, nil)
            } else {
                guard let d = LilaNumericLiteralParser.parseDouble(raw), d.isFinite else {
                    throw LilaCompileError.invalidFloatLiteral(raw)
                }
                return (.float64(d), .float64, nil)
            }

        case .int8(let v): return (.int8(v), .int8, nil)
        case .int16(let v): return (.int16(v), .int16, nil)
        case .int32(let v): return (.int32(v), .int32, nil)
        case .int64(let v): return (.int64(v), .int64, nil)
        case .uint8(let v): return (.uint8(v), .uint8, nil)
        case .uint16(let v): return (.uint16(v), .uint16, nil)
        case .uint32(let v): return (.uint32(v), .uint32, nil)
        case .uint64(let v): return (.uint64(v), .uint64, nil)
        case .float32(let v): return (.float32(v), .float32, nil)
        case .float64(let v): return (.float64(v), .float64, nil)

        case .numericConvert(let target, let inner):
            let (checkedInner, _) = try checkExpr(inner, expectedType: nil, ctx: &ctx)
            return (.numericConvert(target: target, expr: checkedInner), target, nil)

        case .string(let s):
            return (.string(s), .string, nil)

        case .boolean(let b):
            return (.boolean(b), .bool, nil)

        case .variable(let name):
            if ctx.pendingStatementWhereDecls[name] != nil {
                return try resolvePendingStmtWhereDecl(
                    name: name,
                    expectedType: expectedType,
                    isLocalArg: ctx.isCheckingLocalClosureArg,
                    ctx: &ctx
                )
            }
            if let (binding, depth) = ctx.program.env.lookupVariableWithDepth(name) {
                try checkWhereCaptureAllowed(name: name, depth: depth, ctx: ctx)
                ctx.program.strictness.markVariableRead(scopeDepth: depth, name: name)
                if depth == ctx.callable.structDeinitFieldScopeDepth && ctx.callable.structDeinitFields.contains(name) {
                    if ctx.callable.isInStructDeinit {
                        return try checkExprFull(.memberAccess(target: .selfRef, member: name), expectedType: expectedType, ctx: &ctx)
                    }
                    if ctx.callable.enclosingLocalSelfContext {
                        throw LilaCompileError.pointerError("nested function cannot capture field '\(name)' of 'self' from 'deinit'"
                        )
                    }
                }
                let varKey = VarKey(scopeDepth: depth, name: name)
                if ctx.flow.movedVariables.contains(varKey) || ctx.pendingWhereMovedVars.contains(name) {
                    throw LilaCompileError.pointerError("use of moved variable '\(name)' after 'take'"
                    )
                }
                if let callableDepth = ctx.callable.scopeDepth, depth > 0 && depth < callableDepth,
                   comptimeParamType(name, ctx: ctx) == nil,
                   !(name.contains(".where.") && !binding.isMutable) {
                    throw LilaCompileError.closureError(
                        "'\(name)' is used in the closure or nested function but not in its capture list"
                    )
                }
                let readPath = binding.localOrigin ?? AccessPath(rootScopeDepth: depth, rootName: name, fields: [])
                if !ctx.isCheckingMemberAccessBase {
                    try checkBorrowLocks(accessing: readPath, throughKey: varKey, isWrite: false, ctx: ctx)
                }
                try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: false, ctx: ctx)
                let origin: IsolationOrigin?
                if isCopyableAndPointerFree(binding.type, ctx: ctx) {
                    origin = nil
                } else {
                    origin = ctx.flow.isolatedVariables[varKey] ?? binding.isolationOrigin
                }
                let isInvBinding = isInvocationType(binding.type)
                ctx.lastExprInvocationOrigin = isInvBinding ? binding.invocationOrigin : nil
                ctx.lastExprContainsLocalAccess = isInvBinding && binding.containsLocalAccess
                ctx.lastExprIsAbstractComptimeInvocation = isInvBinding && binding.isAbstractComptimeInvocation
                if !binding.localProvenance.isEmpty {
                    ctx.lastExprProvenance = binding.localProvenance
                } else if containsLocalType(binding.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                    let mode: BorrowLockMode = (binding.isMutable && isLocalCompositeType(binding.type, env: ctx.program.env))
                        || containsLocalMutPtr(binding.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams)
                        ? .exclusive
                        : .read
                    ctx.lastExprProvenance = [ProvenanceRoot(path: AccessPath(rootScopeDepth: depth, rootName: name, fields: []), mode: mode)]
                } else {
                    ctx.lastExprProvenance = []
                }
                return (.variable(name), binding.type, origin)
            }
            // Generic function alias used as a first-class function value.
            if let gfa = ctx.program.env.lookupGenericFunctionAlias(name) {
                if gfa.aliasTypeParams.isEmpty {
                    let (monoName, fnType) = try specializeFunctionValue(
                        sig: gfa.targetFunction,
                        typeArgs: gfa.targetTypeArgs,
                        callName: name,
                        ctx: &ctx
                    )
                    return (.functionRef(monoName), fnType, nil)
                }
                if let exp = expectedType?.pointeeType ?? expectedType,
                   case .function(let expParams, let expRet, _, _) = exp {
                    let syn = try makeSyntheticSig(for: gfa, ctx: ctx)
                    if let bindings = matchFunctionValueType(sig: syn, expParams: expParams, expRet: expRet) {
                        let mappedArgs = try gfa.targetTypeArgs.map {
                            try substituteType($0, map: bindings, selfType: nil, ctx: ctx)
                        }
                        let (monoName, fnType) = try specializeFunctionValue(
                            sig: gfa.targetFunction,
                            typeArgs: mappedArgs,
                            callName: name,
                            ctx: &ctx
                        )
                        return (.functionRef(monoName), fnType, nil)
                    }
                }
                throw LilaCompileError.typeMismatch(expected: "non-generic function", actual: "generic function '\(name)'")
            }
            // A bare named function used as a value (no special syntax required).
            if let fn = ctx.program.env.lookupFunctionOrAlias(name) {
                if !fn.typeParams.isEmpty {
                    if let exp = expectedType?.pointeeType ?? expectedType,
                       case .function(let expParams, let expRet, _, _) = exp,
                       let bindings = matchFunctionValueType(sig: fn, expParams: expParams, expRet: expRet) {
                        let typeArgs = fn.typeParams.map { bindings[$0.name]! }
                        let (monoName, fnType) = try specializeFunctionValue(
                            sig: fn,
                            typeArgs: typeArgs,
                            callName: name,
                            ctx: &ctx
                        )
                        return (.functionRef(monoName), fnType, nil)
                    }
                    throw LilaCompileError.typeMismatch(expected: "non-generic function", actual: "generic function '\(name)'")
                }
                if fn.isComptime && !ctx.callable.isInComptimeContext {
                    throw LilaCompileError.comptimeUnsupportedOperation(
                        "compile-time function '\(name)' cannot be used as a runtime value"
                    )
                }
                let fnEff = effectiveEffects(for: fn)
                let fnType = LilaType.function(
                    params: fn.params.map(\.type),
                    returnType: fn.returnType,
                    effects: fnEff,
                    isPure: fn.annotations.isPure
                )
                return (.functionRef(fn.canonicalName), fnType, nil)
            }
            if let (uDef, variant) = try resolveUnqualifiedVariant(name: name, expectedType: expectedType, tryErrorHint: tryErrHint, ctx: &ctx) {
                let (e, t) = try checkUnionVariantConstruction(
                    unionDef: uDef,
                    variant: variant,
                    explicitTypeArgs: nil,
                    args: [],
                    expectedType: expectedType,
                    tryErrorHint: tryErrHint,
                    ctx: &ctx
                )
                return (e, t, nil)
            }
            throw LilaCompileError.undefinedVariable(name)

        case .functionRef(let canonical):
            guard let fn = ctx.program.env.lookupFunctionByCanonical(canonical) else {
                throw LilaCompileError.undefinedFunction(canonical)
            }
            if fn.isComptime && !ctx.callable.isInComptimeContext {
                throw LilaCompileError.comptimeUnsupportedOperation(
                    "compile-time function '\(canonical)' cannot be used as a runtime value"
                )
            }
            let fnEff = effectiveEffects(for: fn)
            let fnType = LilaType.function(
                params: fn.params.map(\.type),
                returnType: fn.returnType,
                effects: fnEff,
                isPure: fn.annotations.isPure
            )
            return (expr, fnType, nil)

        case .callValue(let calleeExpr, let args):
            let (loweredCallee, calleeType) = try checkExpr(calleeExpr, expectedType: nil, ctx: &ctx)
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
            // A compile-time function argument is known statically: call it directly (no indirection).
            if case .functionRef(let canonical) = loweredCallee {
                return (.call(name: canonical, args: loweredArgs), returnType, nil)
            }
            return (.callValue(callee: loweredCallee, args: loweredArgs), returnType, nil)

        case .selfRef:
            if ctx.callable.selfMode == nil {
                if let synName = ctx.closureCapturedPaths[["self"]],
                   let (binding, depth) = ctx.program.env.lookupVariableWithDepth(synName) {
                    ctx.program.strictness.markVariableRead(scopeDepth: depth, name: synName)
                    return (.variable(synName), binding.type, nil)
                }
                if ctx.callable.enclosingLocalSelfContext {
                    throw LilaCompileError.pointerError("nested function cannot capture 'self' from 'init' or 'deinit'"
                    )
                }
                if ctx.callable.scopeDepth != nil && ctx.callable.selfType != nil {
                    throw LilaCompileError.closureError(
                        "'self' is used in the closure or nested function but not in its capture list"
                    )
                }
            }
            guard let selfType = ctx.callable.selfType, ctx.callable.selfMode != nil else {
                throw LilaCompileError.selfOutsideObject
            }
            if let initState = ctx.flow.initState, let missing = initState.firstUninitializedField() {
                throw LilaCompileError.selfUsedBeforeInit(type: initState.objectName, uninitializedField: missing)
            }
            var origin: IsolationOrigin? = nil
            if isNonCopyable(selfType, ctx: ctx),
               let objDef = try? lookupCheckedObject(for: selfType, ctx: &ctx),
               let isoField = objDef.fields.first(where: { $0.visibility == .isolated && !isCopyableAndPointerFree($0.type, ctx: ctx) }) {
                origin = IsolationOrigin(objectName: objDef.name, fieldName: isoField.name, pathDescription: "self")
            }
            if ctx.callable.syncObjectName != nil && ctx.callable.selfMode != .initializing {
                return (.selfRef, .pointer(.sync(isMutable: true), selfType), origin)
            }
            return (.selfRef, selfType, origin)

        case .unary(let op, let operandExpr):
            switch op {
            case .not:
                let (loweredOperand, operandType, operandIso) = try checkExprFull(operandExpr, expectedType: .bool, ctx: &ctx)
                if let custom = try resolveCustomUnaryOperator(
                    op: .not,
                    rawOperand: operandExpr,
                    operandExpr: loweredOperand,
                    operandType: operandType,
                    operandIsolation: operandIso,
                    ctx: &ctx
                ) {
                    return (custom.0, custom.1, nil)
                }
                if isIntegerOrAbstractInteger(operandType, ctx: ctx) {
                    throw LilaCompileError.invalidOperatorOperands(
                        "The 'not' operator requires a 'Bool' operand (found '\(operandType.descriptionName)'). For bitwise NOT on integers, use 'bitNot'."
                    )
                }
                guard operandType == .bool || (isAbstractType(operandType, ctx: ctx) && capabilities(for: operandType, ctx: ctx).isBool) else {
                    throw LilaCompileError.typeMismatch(expected: "Bool", actual: operandType.descriptionName)
                }
                return (.unary(op: .not, expr: loweredOperand), operandType, nil)

            case .bitNot:
                let (loweredOperand, operandType, operandIso) = try checkExprFull(operandExpr, expectedType: expectedType, ctx: &ctx)
                if let custom = try resolveCustomUnaryOperator(
                    op: .bitNot,
                    rawOperand: operandExpr,
                    operandExpr: loweredOperand,
                    operandType: operandType,
                    operandIsolation: operandIso,
                    ctx: &ctx
                ) {
                    return (custom.0, custom.1, nil)
                }
                if operandType == .bool || (isAbstractType(operandType, ctx: ctx) && capabilities(for: operandType, ctx: ctx).isBool) {
                    throw LilaCompileError.invalidOperatorOperands(
                        "The 'bitNot' operator requires an integer operand (found '\(operandType.descriptionName)'). For Boolean negation, use 'not'."
                    )
                }
                guard isIntegerOrAbstractInteger(operandType, ctx: ctx) else {
                    throw LilaCompileError.invalidOperatorOperands(
                        "The 'bitNot' operator requires an integer operand (found '\(operandType.descriptionName)')."
                    )
                }
                return (.unary(op: .bitNot, expr: loweredOperand), operandType, nil)

            case .negate:
                if case .intLiteral(let raw) = operandExpr, !raw.hasPrefix("-") {
                    let effectiveIntHint: LilaType? = {
                        guard let exp = expectedType else { return nil }
                        if exp.isSignedInteger || exp.isUnsignedInteger { return exp }
                        if let u = ctx.program.env.immediateNewtypeUnderlying(exp), (u.isSignedInteger || u.isUnsignedInteger) {
                            return u
                        }
                        return nil
                    }()
                    if expectedType == nil || effectiveIntHint != nil {
                        return try checkExprFull(.intLiteral("-" + raw), expectedType: effectiveIntHint, ctx: &ctx)
                    }
                    if let exp = expectedType, isAbstractType(exp, ctx: ctx), capabilities(for: exp, ctx: ctx).isInteger {
                        return try checkExprFull(.intLiteral("-" + raw), expectedType: exp, ctx: &ctx)
                    }
                }
                let (loweredOperand, operandType, operandIso) = try checkExprFull(operandExpr, expectedType: expectedType, ctx: &ctx)
                if let custom = try resolveCustomUnaryOperator(
                    op: .subtract,
                    rawOperand: operandExpr,
                    operandExpr: loweredOperand,
                    operandType: operandType,
                    operandIsolation: operandIso,
                    ctx: &ctx
                ) {
                    return (custom.0, custom.1, nil)
                }
                guard isSignedNumericOrAbstract(operandType, ctx: ctx) else {
                    throw LilaCompileError.typeMismatch(expected: "signed numeric type", actual: operandType.descriptionName)
                }
                return (.unary(op: .negate, expr: loweredOperand), operandType, nil)
            }

        case .binary(let op, let lhsExpr, let rhsExpr):
            return try checkBinaryExpr(op: op, lhsExpr: lhsExpr, rhsExpr: rhsExpr, expectedType: expectedType, ctx: &ctx)

        case .call(let name, let args):
            let (e, t) = try checkCall(name: name, explicitTypeArgs: nil, args: args, expectedType: expectedType, tryErrorHint: tryErrHint, ctx: &ctx)
            return (e, t, nil)

        case .genericCall(let name, let typeArgs, let args):
            let (e, t) = try checkCall(name: name, explicitTypeArgs: typeArgs, args: args, expectedType: expectedType, tryErrorHint: tryErrHint, ctx: &ctx)
            return (e, t, nil)

        case .memberAccess(let targetExpr, let member):
            return try checkMemberAccessExpr(
                targetExpr: targetExpr,
                member: member,
                fullExpr: expr,
                expectedType: expectedType,
                tryErrHint: tryErrHint,
                ctx: &ctx
            )

        case .methodCall(let targetExpr, let methodName, let args):
            return try checkMethodCallExpr(
                targetExpr: targetExpr,
                methodName: methodName,
                args: args,
                expectedType: expectedType,
                tryErrHint: tryErrHint,
                ctx: &ctx
            )

        case .qualifiedVariant(let typeName, let rawTypeArgs, let variantName, let rawArgs):
            let resolvedTypeArgs = try rawTypeArgs.map {
                let r = try ctx.program.env.resolveGenericArg($0, activeTypeParams: ctx.callable.activeTypeParams)
                let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
                return try resolveAssociatedType(selfResolved, ctx: ctx)
            }
            let unionDef: CheckedUnionDef
            let finalTypeArgs: [LilaType]
            if let ga = ctx.program.env.lookupGenericAlias(typeName) {
                let expanded = try LilaTypeEnv.expandGenericAlias(ga, args: resolvedTypeArgs)
                switch expanded {
                case .generic(let base, let args):
                    guard let u = ctx.program.env.lookupUnion(base) else {
                        throw LilaCompileError.undefinedType(expanded.descriptionName)
                    }
                    unionDef = u
                    finalTypeArgs = args
                case .custom(let base):
                    guard let u = ctx.program.env.lookupUnion(base) else {
                        throw LilaCompileError.undefinedType(expanded.descriptionName)
                    }
                    unionDef = u
                    finalTypeArgs = []
                default:
                    throw LilaCompileError.undefinedType(expanded.descriptionName)
                }
            } else if let u = ctx.program.env.lookupUnion(typeName) {
                unionDef = u
                finalTypeArgs = resolvedTypeArgs
            } else {
                throw LilaCompileError.undefinedType(typeName)
            }
            guard let variant = unionDef.variants.first(where: { $0.name == variantName }) else {
                throw LilaCompileError.invalidMatchVariant(union: unionDef.name, variant: variantName)
            }
            let (e, t) = try checkUnionVariantConstruction(
                unionDef: unionDef,
                variant: variant,
                explicitTypeArgs: finalTypeArgs,
                args: rawArgs ?? [],
                expectedType: expectedType,
                tryErrorHint: tryErrHint,
                ctx: &ctx
            )
            return (e, t, nil)

        case .variantCandidates(let unionNames, let variantName, let rawArgs):
            if let exp = expectedType {
                let baseUnionName: String?
                switch exp {
                case .custom(let uName): baseUnionName = uName
                case .generic(let uName, _): baseUnionName = uName
                default: baseUnionName = nil
                }
                if let uName = baseUnionName,
                   unionNames.contains(uName),
                   let uDef = ctx.program.env.lookupUnion(uName),
                   let variant = uDef.variants.first(where: { $0.name == variantName }) {
                    let (e, t) = try checkUnionVariantConstruction(
                        unionDef: uDef,
                        variant: variant,
                        explicitTypeArgs: nil,
                        args: rawArgs ?? [],
                        expectedType: expectedType,
                        tryErrorHint: tryErrHint,
                        ctx: &ctx
                    )
                    return (e, t, nil)
                }
            }
            if expectedType == nil,
               tryErrHint != nil,
               unionNames.contains("Result"),
               let rDef = ctx.program.env.lookupUnion("Result"),
               let variant = rDef.variants.first(where: { $0.name == variantName }) {
                let (e, t) = try checkUnionVariantConstruction(
                    unionDef: rDef,
                    variant: variant,
                    explicitTypeArgs: nil,
                    args: rawArgs ?? [],
                    expectedType: nil,
                    tryErrorHint: tryErrHint,
                    ctx: &ctx
                )
                return (e, t, nil)
            }
            throw LilaCompileError.ambiguousVariant(variant: variantName, unions: unionNames.sorted())

        case .constructUnion(let typeName, _, _):
            return (expr, .custom(typeName), nil)

        case .arrayLiteral(let elements):
            let (e, t) = try checkArrayLiteral(elements, arrayInScope: true, expectedType: expectedType, ctx: &ctx)
            return (e, t, nil)

        case .unopenedArrayLiteral(let elements):
            let (e, t) = try checkArrayLiteral(elements, arrayInScope: false, expectedType: expectedType, ctx: &ctx)
            return (e, t, nil)

        case .rangeExpr(let startExpr, let endExpr, let isInclusive):
            let targetName = isInclusive ? LilaStdlibNames.closedRange : LilaStdlibNames.range
            let (e, t) = try checkCall(
                name: targetName,
                explicitTypeArgs: nil,
                args: [LilaCallArg(label: "start", expr: startExpr), LilaCallArg(label: "end", expr: endExpr)],
                expectedType: expectedType,
                tryErrorHint: tryErrHint,
                ctx: &ctx
            )
            return (e, t, nil)

        case .rangeSlice(let targetExpr, let startExpr, let endExpr, let isInclusive):
            ctx.lastExprProvenance = []
            let (checkedTarget, rawTargetType, targetIso) = try checkExprFull(targetExpr, expectedType: nil, ctx: &ctx)
            let targetProv = ctx.lastExprProvenance
            var baseTarget = unwrapPointerPointee(rawTargetType)
            while case .localComposite(let inner) = baseTarget { baseTarget = inner }
            if baseTarget == .string || baseTarget == .custom(LilaStdlibNames.stringSlice) {
                throw LilaCompileError.pointerError("bracket slicing is not supported on '\(baseTarget.descriptionName)'; use byte-named slicing methods"
                )
            }
            let isSliceable: Bool = {
                if case .generic(let baseName, _) = baseTarget {
                    return [LilaStdlibNames.array, LilaStdlibNames.fixedArray, LilaStdlibNames.slice, LilaStdlibNames.mutSlice].contains(baseName)
                }
                return false
            }()
            guard isSliceable else {
                throw LilaCompileError.pointerError("bracket slicing is only supported on 'Array', 'FixedArray', 'Slice', and 'MutSlice', found '\(baseTarget.descriptionName)'"
                )
            }
            let sliceMethod: String
            let sliceArgs: [LilaCallArg]
            if let s = startExpr, let e = endExpr {
                sliceMethod = isInclusive ? "sliceClosed" : "slice"
                sliceArgs = [LilaCallArg(expr: s), LilaCallArg(expr: e)]
            } else if let s = startExpr {
                sliceMethod = "sliceFrom"
                sliceArgs = [LilaCallArg(expr: s)]
            } else if let e = endExpr {
                sliceMethod = isInclusive ? "sliceClosed" : "slice"
                sliceArgs = [LilaCallArg(expr: .int64(0)), LilaCallArg(expr: e)]
            } else {
                sliceMethod = "asSlice"
                sliceArgs = []
            }
            return try checkMethodCallExpr(
                targetExpr: targetExpr,
                methodName: sliceMethod,
                args: sliceArgs,
                expectedType: expectedType,
                tryErrHint: tryErrHint,
                preCheckedTarget: (checkedTarget, rawTargetType, targetIso, targetProv),
                ctx: &ctx
            )

        case .subscriptAccess(let targetExpr, let indexExpr):
            ctx.lastExprProvenance = []
            let (checkedTarget, rawTargetType, targetIso) = try checkExprFull(targetExpr, expectedType: nil, ctx: &ctx)
            let targetProv = ctx.lastExprProvenance
            var baseTarget = unwrapPointerPointee(rawTargetType)
            while case .localComposite(let inner) = baseTarget { baseTarget = inner }
            let targetIsSliceable: Bool = {
                if case .generic(let baseName, _) = baseTarget {
                    return [LilaStdlibNames.array, LilaStdlibNames.fixedArray, LilaStdlibNames.slice, LilaStdlibNames.mutSlice].contains(baseName)
                }
                return false
            }()
            let targetIsStringOrSlice = (baseTarget == .string || baseTarget == .custom(LilaStdlibNames.stringSlice))
            let indexIsRangeSyntax: Bool
            if case .rangeExpr = indexExpr { indexIsRangeSyntax = true } else { indexIsRangeSyntax = false }
            if indexIsRangeSyntax || (!isUntypedNumericExpr(indexExpr) && (targetIsSliceable || targetIsStringOrSlice)) {
                ctx.lastExprProvenance = []
                let (checkedIdx, idxType, idxIso) = try checkExprFull(indexExpr, expectedType: nil, ctx: &ctx)
                let idxProv = ctx.lastExprProvenance
                if case .generic(let idxBase, let idxArgs) = idxType,
                   (idxBase == LilaStdlibNames.range || idxBase == LilaStdlibNames.closedRange) {
                    guard idxArgs.first == .int64 else {
                        throw LilaCompileError.typeMismatch(expected: "Range<Int>", actual: idxType.descriptionName)
                    }
                    if targetIsStringOrSlice {
                        throw LilaCompileError.pointerError("bracket slicing is not supported on '\(baseTarget.descriptionName)'; use byte-named slicing methods"
                        )
                    }
                    guard targetIsSliceable else {
                        throw LilaCompileError.pointerError("bracket slicing is only supported on 'Array', 'FixedArray', 'Slice', and 'MutSlice', found '\(baseTarget.descriptionName)'"
                        )
                    }
                    let methodName = (idxBase == LilaStdlibNames.closedRange) ? "sliceClosedRange" : "sliceRange"
                    return try checkMethodCallExpr(
                        targetExpr: targetExpr,
                        methodName: methodName,
                        args: [LilaCallArg(expr: checkedIdx)],
                        expectedType: expectedType,
                        tryErrHint: tryErrHint,
                        preCheckedTarget: (checkedTarget, rawTargetType, targetIso, targetProv),
                        preCheckedArgs: [(checkedIdx, idxType, idxIso)],
                        preCheckedArgProvenances: [idxProv],
                        ctx: &ctx
                    )
                }
                return try checkMethodCallExpr(
                    targetExpr: targetExpr,
                    methodName: "get",
                    args: [LilaCallArg(expr: indexExpr)],
                    expectedType: expectedType,
                    tryErrHint: tryErrHint,
                    preCheckedTarget: (checkedTarget, rawTargetType, targetIso, targetProv),
                    preCheckedArgs: [(checkedIdx, idxType, idxIso)],
                    preCheckedArgProvenances: [idxProv],
                    ctx: &ctx
                )
            }
            return try checkMethodCallExpr(
                targetExpr: targetExpr,
                methodName: "get",
                args: [LilaCallArg(expr: indexExpr)],
                expectedType: expectedType,
                tryErrHint: tryErrHint,
                preCheckedTarget: (checkedTarget, rawTargetType, targetIso, targetProv),
                ctx: &ctx
            )

        case .intrinsicCall(let name, let typeArgs, let args):
            switch name {
            case "__bufAlloc", "__bufClear":
                return (expr, .buffer(typeArgs[0]), nil)
            case "__bufSetMut", "__bufClearMut", "__bufResize":
                return (expr, .void, nil)
            case "__bufSet":
                if let firstArg = args.first {
                    let (_, t0) = try checkExpr(firstArg, expectedType: nil, ctx: &ctx)
                    if t0.isPointer {
                        return (expr, .void, nil)
                    }
                }
                return (expr, .buffer(typeArgs[0]), nil)
            case "__bufGet", "__bufTake":
                return (expr, typeArgs[0], nil)
            case "__bufAt":
                return (expr, .pointer(.local(isMutable: false), typeArgs[0]), nil)
            case "__bufAtMut":
                return (expr, .pointer(.local(isMutable: true), typeArgs[0]), nil)
            case "__bufMutDup":
                return (expr, .pointer(.local(isMutable: true), .buffer(typeArgs[0])), nil)
            case "__bufEmpty":
                return (expr, .pointer(.local(isMutable: false), .buffer(typeArgs[0])), nil)
            case "__bufSwap", "__bufShiftRight", "__bufShiftLeft":
                return (expr, .void, nil)
            case "__bufLen":
                return (expr, .int64, nil)
            case "__formatValue":
                if let valType = typeArgs.first {
                    try validatePrintableType(valType, operation: name, ctx: ctx)
                }
                return (expr, .string, nil)
            case "__builtinCompare":
                return (expr, .int64, nil)
            case "__builtinHash":
                return (expr, .uint64, nil)
            case "__executeInvocation", "__joinThread":
                return (expr, typeArgs[0], nil)
            case "__spawnUnchecked":
                return (expr, .pointer(.single(isMutable: false), .threadHandle(returnType: typeArgs[0])), nil)
            default:
                if let sig = stdlibIntrinsicTable[name] {
                    return (expr, sig.returnType, nil)
                }
                throw LilaCompileError.undefinedFunction(name)
            }

        case .constructBuffer(let elements, _):
            if let first = elements.first {
                let (_, elemType) = try checkExpr(first, expectedType: nil, ctx: &ctx)
                return (expr, .buffer(elemType), nil)
            }
            return (expr, .buffer(.void), nil)

        case .constructObjectDirect(let typeName, _):
            return (expr, .custom(typeName), nil)

        case .comptimeExpr(let inner):
            let (loweredInner, innerType) = try ctx.withSavedState { ctx -> (LilaExpr, LilaType) in
                ctx.callable.returnType = nil
                ctx.callable.isInComptimeContext = true
                ctx.callable.isInComptimeBlockOrExpr = true
                ctx.callable.allowedEffects = .none
                ctx.callable.isPure = false
                return try checkExpr(inner, expectedType: expectedType, ctx: &ctx)
            }
            if containsComptimeOnlyType(innerType) {
                throw LilaCompileError.comptimeOnlyTypeUsedAtRuntime(
                    "compile-time reflection descriptor '\(innerType.descriptionName)' cannot escape 'comptime' expression"
                )
            }
            return (.comptimeExpr(loweredInner), innerType, nil)

        case .compileError(let msgExpr):
            guard ctx.callable.isInComptimeContext else {
                throw LilaCompileError.comptimeUnsupportedOperation("'compileError' can only be used in a 'comptime' context")
            }
            let (loweredMsg, msgType) = try checkExpr(msgExpr, expectedType: .string, ctx: &ctx)
            try checkTypeAssignableOrImplicitNewtype(actual: msgType, expected: .string, ctx: &ctx)
            return (.compileError(loweredMsg), .void, nil)

        case .reflectCall(let method, let targetType, let args):
            let (e, t) = try checkReflectCall(method: method, targetType: targetType, args: args, ctx: &ctx)
            return (e, t, nil)

        case .mutBorrow:
            throw LilaCompileError.pointerError(
                "'mut' borrow prefix is only allowed in 'mut' call arguments and 'let x: mut T := mut ...' bindings"
            )

        case .take(let inner):
            if case .selfRef = inner {
                if ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")' via 'take'"
                    )
                }
                throw LilaCompileError.pointerError("'take' can only be applied to a whole variable of 'single (const | mut) ptr' type or an 'Optional<single (const | mut) ptr>' place"
                )
            }
            guard case .variable(let varName) = inner else {
                let (optExpr, optType) = try checkOptionalTake(targetExpr: inner, expectedType: expectedType, ctx: &ctx)
                return (optExpr, optType, nil)
            }
            guard let (binding, depth) = ctx.program.env.lookupVariableWithDepth(varName) else {
                throw LilaCompileError.undefinedVariable(varName)
            }
            if isOptionalSinglePtr(binding.type) != nil {
                let (optExpr, optType) = try checkOptionalTake(targetExpr: inner, expectedType: expectedType, ctx: &ctx)
                return (optExpr, optType, nil)
            }
            if case .pointer(let pk, let pt) = binding.type, pk.isLocal && pk.isMutable, isOptionalSinglePtr(pt) != nil {
                let (optExpr, optType) = try checkOptionalTake(targetExpr: inner, expectedType: expectedType, ctx: &ctx)
                return (optExpr, optType, nil)
            }
            if ctx.callable.isInStructDeinit, depth == ctx.callable.structDeinitFieldScopeDepth, ctx.callable.structDeinitFields.contains(varName) {
                throw LilaCompileError.pointerError("'take' can only be applied to a whole variable of 'single (const | mut) ptr' type or an 'Optional<single (const | mut) ptr>' place"
                )
            }
            if depth == ctx.callable.structDeinitFieldScopeDepth, ctx.callable.structDeinitFields.contains(varName), ctx.callable.enclosingLocalSelfContext {
                throw LilaCompileError.pointerError("nested function cannot capture field '\(varName)' of 'self' from 'deinit'"
                )
            }
            let varKey = VarKey(scopeDepth: depth, name: varName)
            if ctx.flow.movedVariables.contains(varKey) || ctx.pendingWhereMovedVars.contains(varName) {
                throw LilaCompileError.pointerError("use of moved variable '\(varName)' after 'take'"
                )
            }
            if ctx.closureCapturedVarNames.contains(varName) {
                throw LilaCompileError.closureError(
                    "'\(varName)' is captured by the closure and cannot be given away inside it, because the closure may be called more than once"
                )
            }
            let takePath = binding.localOrigin ?? AccessPath(rootScopeDepth: depth, rootName: varName, fields: [])
            try checkBorrowLocks(accessing: takePath, isWrite: true, ctx: ctx)
            if ctx.flow.iteratedPaths.contains(where: { $0.overlaps(takePath) }) {
                throw LilaCompileError.pointerError("cannot transfer '\(varName)' via 'take' while iterating over it in 'for..in'"
                )
            }
            if let callableDepth = ctx.callable.scopeDepth, depth > 0 && depth < callableDepth {
                throw LilaCompileError.closureError(
                    "'\(varName)' is used in the closure or nested function but not in its capture list"
                )
            }
            try checkVariableAccessEffects(name: varName, depth: depth, binding: binding, isWrite: false, ctx: ctx)
            guard case .pointer(let kind, _) = binding.type else {
                throw LilaCompileError.pointerError("'take' applies only to 'single (const | mut) ptr' variables and 'Optional<single (const | mut) ptr>' places, found '\(binding.type.descriptionName)'"
                )
            }
            if kind.isLocal {
                if kind.isMutable, case .pointer(.single, _) = binding.type.pointeeType {
                    throw LilaCompileError.pointerError(
                        "'take' cannot extract from '\(binding.type.descriptionName)'; wrap the slot in 'Optional<single ... ptr ...>' instead"
                    )
                }
                throw LilaCompileError.pointerError("local borrow '\(varName)' cannot escape via 'take'"
                )
            }
            guard case .single = kind else {
                throw LilaCompileError.pointerError("'take' requires a 'single (const | mut) ptr' variable or 'Optional<single (const | mut) ptr>' place, found '\(binding.type.descriptionName)'"
                )
            }
            ctx.flow.movedVariables.insert(varKey)
            let origin = ctx.flow.isolatedVariables[varKey] ?? binding.isolationOrigin
            ctx.lastExprInvocationOrigin = binding.invocationOrigin
            ctx.lastExprContainsLocalAccess = binding.containsLocalAccess
            ctx.lastExprIsAbstractComptimeInvocation = binding.isAbstractComptimeInvocation
            return (.take(.variable(varName)), binding.type, origin)

        case .allocPointer(let kind, let value):
            let (checkedVal, valType) = try checkExpr(value, expectedType: expectedType?.pointeeType, ctx: &ctx)
            let ptrT = LilaType.pointer(kind, valType)
            if kind == .isolated {
                try ensureIsolatedPtrAllowedInContext(ptrT, contextDesc: "pointer allocation", ctx: ctx)
            }
            return (.allocPointer(kind: kind, value: checkedVal), ptrT, nil)

        case .convertPointer(let kind, let inner):
            let (checkedInner, innerType, _) = try checkExprFull(inner, expectedType: nil, ctx: &ctx)
            let pointee = innerType.pointeeType ?? innerType
            return (.convertPointer(kind: kind, expr: checkedInner), .pointer(kind, pointee), nil)

        case .optionalTake(let target, let unionType):
            let (checkedTarget, _) = try checkExpr(target, expectedType: unionType, ctx: &ctx)
            return (.optionalTake(target: checkedTarget, unionType: unionType), unionType, nil)

        case .invocation(let inner):
            return try checkInvocationExpr(inner, expectedType: expectedType, ctx: &ctx)

        case .createInvocation(let fnName, let args, let movedVars):
            guard let fn = ctx.program.env.lookupFunctionByCanonical(fnName) else {
                throw LilaCompileError.undefinedFunction(fnName)
            }
            var checkedArgs: [LilaExpr] = []
            for (i, argExpr) in args.enumerated() where i < fn.params.count {
                let expectedArgT = fn.params[i].type.pointeeType ?? fn.params[i].type
                let (cExpr, _) = try checkExpr(argExpr, expectedType: expectedArgT, ctx: &ctx)
                checkedArgs.append(cExpr)
            }
            for mv in movedVars {
                if let (_, depth) = ctx.program.env.lookupVariableWithDepth(mv.varName) {
                    ctx.flow.movedVariables.insert(VarKey(scopeDepth: depth, name: mv.varName))
                }
            }
            let fnEff = effectiveEffects(for: fn)
            let invType = LilaType.pointer(
                .single(isMutable: false),
                .invocation(returnType: fn.returnType, effects: fnEff, isPure: fn.annotations.isPure)
            )
            return (.createInvocation(functionName: fnName, args: checkedArgs, movedVars: movedVars), invType, nil)

        case .closureExpr(let annotations, let captures, let params, let returnType, let isSingleExprBody, let body):
            let (loweredClosure, closureType) = try checkClosureExpr(
                annotations: annotations,
                captures: captures,
                params: params,
                returnType: returnType,
                isSingleExprBody: isSingleExprBody,
                body: body,
                whereDecls: [],
                isLocalArg: ctx.isCheckingLocalClosureArg,
                expectedType: expectedType,
                nameHint: nil,
                ctx: &ctx
            )
            return (loweredClosure, closureType, nil)

        case .loweredClosure(_, let annotations, _, let params, let returnType, _):
            let eff = annotations.effectiveEffects(default: .none)
            let fnType = LilaType.function(
                params: params.map(\.type),
                returnType: returnType,
                effects: eff,
                isPure: annotations.isPure
            )
            return (expr, fnType, nil)

        case .tryExpr(let inner, _):
            guard !ctx.callable.isInComptimeBlockOrExpr, let rawRetType = ctx.callable.returnType else {
                throw LilaCompileError.tryOutsideResultFunction(enclosingReturnType: nil)
            }
            guard case .generic("Result", let retArgs) = rawRetType, retArgs.count == 2 else {
                throw LilaCompileError.tryOutsideResultFunction(enclosingReturnType: rawRetType.descriptionName)
            }
            ctx.program.strictness.recordTryExpr(level: ctx.callable.strictness, suppress: ctx.callable.isCheckingMonomorphizedCopy)
            ctx.program.strictness.consumeResultValueIfVariable(inner, env: ctx.program.env)
            let enclosingE = retArgs[1]
            let (loweredInner, innerType, innerIso): (LilaExpr, LilaType, IsolationOrigin?)
            if let expT = expectedType {
                (loweredInner, innerType, innerIso) = try checkExprFull(
                    inner,
                    expectedType: .generic(name: "Result", args: [expT, enclosingE]),
                    ctx: &ctx
                )
            } else {
                let savedHint = ctx.tryExpectedErrorType
                ctx.tryExpectedErrorType = enclosingE
                defer { ctx.tryExpectedErrorType = savedHint }
                (loweredInner, innerType, innerIso) = try checkExprFull(inner, expectedType: nil, ctx: &ctx)
            }
            guard case .generic("Result", let innerArgs) = innerType, innerArgs.count == 2 else {
                throw LilaCompileError.tryNonResultOperand(actual: innerType.descriptionName)
            }
            let actualT = innerArgs[0]
            let actualE = innerArgs[1]
            guard actualE == enclosingE else {
                throw LilaCompileError.tryErrorTypeMismatch(
                    expected: enclosingE.descriptionName,
                    actual: actualE.descriptionName
                )
            }
            if let origin = innerIso {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be propagated via 'try'"
                )
            }
            if isAddressablePath(inner, ctx: ctx) && isNonCopyable(innerType, ctx: ctx) {
                throw LilaCompileError.pointerError("cannot copy non-copyable value of type '\(innerType.descriptionName)' in 'try'"
                )
            }
            recordVariableEscape(inner, type: actualE, context: "'try' expression", ctx: &ctx)
            if ctx.callable.activeTypeParams.isEmpty {
                if isConcreteType(innerType, ctx: ctx) {
                    try ensureTypeReady(innerType, ctx: &ctx)
                }
                if isConcreteType(rawRetType, ctx: ctx) {
                    try ensureTypeReady(rawRetType, ctx: &ctx)
                }
            }
            let targetTag: String? = isConcreteType(rawRetType, ctx: ctx) ? mangleType(rawRetType) : nil
            return (.tryExpr(loweredInner, targetResultType: targetTag), actualT, nil)

        case .matchExpr(let subject, let arms):
            return try checkMatchExpression(
                subjectExpr: subject,
                arms: arms,
                expectedType: expectedType,
                ctx: &ctx
            )
        }
    }

    static func checkBinaryExpr(
        op: LilaBinaryOp,
        lhsExpr: LilaExpr,
        rhsExpr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        switch op {
        case .add, .subtract, .multiply:
            let (lExpr, lType, lIso, rExpr, rType, rIso) = try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: expectedType, ctx: &ctx)
            if let custom = try resolveCustomBinaryOperator(
                op: LilaOperatorSymbol(binaryOp: op),
                rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
                rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
                ctx: &ctx
            ) {
                return (custom.0, custom.1, nil)
            }
            guard isNumericOrAbstractNumeric(lType, ctx: ctx) && isNumericOrAbstractNumeric(rType, ctx: ctx) else {
                if !isNumericOrAbstractNumeric(lType, ctx: ctx) {
                    throw LilaCompileError.typeMismatch(expected: "numeric", actual: lType.descriptionName)
                } else {
                    throw LilaCompileError.typeMismatch(expected: lType.descriptionName, actual: rType.descriptionName)
                }
            }
            guard lType == rType else {
                throw LilaCompileError.mixedTypeArithmetic(
                    op: op.symbol,
                    lhs: lType.descriptionName,
                    rhs: rType.descriptionName
                )
            }
            return (.binary(op: op, lhs: lExpr, rhs: rExpr), lType, nil)

        case .divide:
            let (lExpr, lType, lIso, rExpr, rType, rIso) = try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: expectedType, ctx: &ctx)
            if let custom = try resolveCustomBinaryOperator(
                op: .divide,
                rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
                rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
                ctx: &ctx
            ) {
                return (custom.0, custom.1, nil)
            }
            let lIsFloat = isFloatOrAbstractFloat(lType, ctx: ctx)
            let rIsFloat = isFloatOrAbstractFloat(rType, ctx: ctx)
            if lIsFloat && rIsFloat {
                guard lType == rType else {
                    throw LilaCompileError.mixedTypeArithmetic(
                        op: "/",
                        lhs: lType.descriptionName,
                        rhs: rType.descriptionName
                    )
                }
                return (.binary(op: .divide, lhs: lExpr, rhs: rExpr), lType, nil)
            }
            let lIsInt = isIntegerOrAbstractInteger(lType, ctx: ctx)
            let rIsInt = isIntegerOrAbstractInteger(rType, ctx: ctx)
            if lIsInt && rIsInt {
                throw LilaCompileError.invalidOperatorOperands(
                    """
                    The '/' operator requires floating-point operands.

                    Both operands are integers ('\(lType.descriptionName)' and '\(rType.descriptionName)').

                    For integer division, use 'div'.
                    For integer remainder, use 'mod'.
                    """
                )
            }
            if (lIsInt && rIsFloat) || (lIsFloat && rIsInt) {
                let floatTarget = lIsFloat ? lType.descriptionName : rType.descriptionName
                throw LilaCompileError.invalidOperatorOperands(
                    """
                    The '/' operator requires floating-point operands.

                    Left operand is '\(lType.descriptionName)', right operand is '\(rType.descriptionName)'.
                    LILA does not implicitly convert integers to floating-point; use '\(floatTarget)(...)' to convert explicitly, or use 'div' for integer division.
                    """
                )
            }
            if lType == rType && isAbstractType(lType, ctx: ctx) {
                throw LilaCompileError.invalidOperatorOperands(
                    """
                    The '/' operator requires floating-point operands (type '\(lType.descriptionName)' is not constrained to 'FloatingPoint').

                    Constrain the type parameter with 'FloatingPoint' for '/', or 'Integer' for 'div' and 'mod'.
                    """
                )
            }
            throw LilaCompileError.invalidOperatorOperands(
                """
                The '/' operator requires floating-point operands.

                Left operand is '\(lType.descriptionName)', right operand is '\(rType.descriptionName)'.
                """
            )

        case .intDivide, .intModulo:
            let (lExpr, lType, lIso, rExpr, rType, rIso) = try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: expectedType, ctx: &ctx)
            if let custom = try resolveCustomBinaryOperator(
                op: LilaOperatorSymbol(binaryOp: op),
                rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
                rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
                ctx: &ctx
            ) {
                return (custom.0, custom.1, nil)
            }
            let lIsInt = isIntegerOrAbstractInteger(lType, ctx: ctx)
            let rIsInt = isIntegerOrAbstractInteger(rType, ctx: ctx)
            guard lIsInt && rIsInt else {
                let lIsFloat = isFloatOrAbstractFloat(lType, ctx: ctx)
                let rIsFloat = isFloatOrAbstractFloat(rType, ctx: ctx)
                if op == .intDivide && lIsFloat && rIsFloat {
                    throw LilaCompileError.invalidOperatorOperands(
                        "The 'div' operator requires integer operands (both operands are floating-point: '\(lType.descriptionName)' and '\(rType.descriptionName)'). For floating-point division, use '/'."
                    )
                }
                if lType == rType && isAbstractType(lType, ctx: ctx) {
                    throw LilaCompileError.invalidOperatorOperands(
                        "The '\(op.symbol)' operator requires integer operands (type '\(lType.descriptionName)' is not constrained to 'Integer')."
                    )
                }
                let hint = (op == .intDivide && (lIsFloat || rIsFloat)) ? " For floating-point division, use '/'." : ""
                throw LilaCompileError.invalidOperatorOperands(
                    "The '\(op.symbol)' operator requires integer operands (left operand is '\(lType.descriptionName)', right operand is '\(rType.descriptionName)').\(hint)"
                )
            }
            guard lType == rType else {
                throw LilaCompileError.mixedTypeArithmetic(
                    op: op.symbol,
                    lhs: lType.descriptionName,
                    rhs: rType.descriptionName
                )
            }
            return (.binary(op: op, lhs: lExpr, rhs: rExpr), lType, nil)

        case .bitAnd, .bitOr, .bitXor, .shl, .shr:
            let (lExpr, lType, lIso, rExpr, rType, rIso) = try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: expectedType, ctx: &ctx)
            if let custom = try resolveCustomBinaryOperator(
                op: LilaOperatorSymbol(binaryOp: op),
                rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
                rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
                ctx: &ctx
            ) {
                return (custom.0, custom.1, nil)
            }
            let lIsInt = isIntegerOrAbstractInteger(lType, ctx: ctx)
            let rIsInt = isIntegerOrAbstractInteger(rType, ctx: ctx)
            guard lIsInt && rIsInt else {
                if lType == .bool || rType == .bool {
                    let boolAlt: String
                    switch op {
                    case .bitAnd: boolAlt = " For Boolean logic, use 'and'."
                    case .bitOr: boolAlt = " For Boolean logic, use 'or'."
                    case .bitXor: boolAlt = " For Boolean logic, use 'xor'."
                    default: boolAlt = ""
                    }
                    throw LilaCompileError.invalidOperatorOperands(
                        "The '\(op.symbol)' operator requires integer operands (left operand is '\(lType.descriptionName)', right operand is '\(rType.descriptionName)').\(boolAlt)"
                    )
                }
                if lType == rType && isAbstractType(lType, ctx: ctx) {
                    throw LilaCompileError.invalidOperatorOperands(
                        "The '\(op.symbol)' operator requires integer operands (type '\(lType.descriptionName)' is not constrained to 'Integer')."
                    )
                }
                throw LilaCompileError.invalidOperatorOperands(
                    "The '\(op.symbol)' operator requires integer operands (left operand is '\(lType.descriptionName)', right operand is '\(rType.descriptionName)')."
                )
            }
            guard lType == rType else {
                throw LilaCompileError.mixedTypeArithmetic(
                    op: op.symbol,
                    lhs: lType.descriptionName,
                    rhs: rType.descriptionName
                )
            }
            return (.binary(op: op, lhs: lExpr, rhs: rExpr), lType, nil)

        case .concat:
            let (lExpr, lType, lIso) = try checkExprFull(lhsExpr, expectedType: nil, ctx: &ctx)
            let (rExpr, rType, rIso) = try checkExprFull(rhsExpr, expectedType: nil, ctx: &ctx)
            if let custom = try resolveCustomBinaryOperator(
                op: .concat,
                rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
                rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
                ctx: &ctx
            ) {
                return (custom.0, custom.1, nil)
            }
            guard lType == .string else {
                throw LilaCompileError.typeMismatch(expected: "String", actual: lType.descriptionName)
            }
            guard rType == .string else {
                throw LilaCompileError.typeMismatch(expected: "String", actual: rType.descriptionName)
            }
            return (.binary(op: .concat, lhs: lExpr, rhs: rExpr), .string, nil)

        case .equal, .notEqual:
            let (lExpr, lType, lIso, rExpr, rType, rIso) = try checkEqualityPairFull(lhsExpr, rhsExpr, ctx: &ctx)
            if let custom = try resolveCustomBinaryOperator(
                op: LilaOperatorSymbol(binaryOp: op),
                rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
                rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
                ctx: &ctx
            ) {
                return (custom.0, custom.1, nil)
            }
            guard lType != .void && ctx.program.env.eraseToRuntimeType(lType) != .void else {
                throw LilaCompileError.typeMismatch(expected: "non-Void value", actual: "Void")
            }
            let allowReflectTypeEq = ctx.callable.isInComptimeContext && lType == .reflectDescriptor(.typeInfo)
            if !allowReflectTypeEq && (containsFunctionType(lType, env: ctx.program.env) || containsComptimeOnlyType(lType)) {
                throw LilaCompileError.typeMismatch(expected: "comparable value (function equality is not supported)", actual: lType.descriptionName)
            }
            if containsSynchronizedObject(lType, env: ctx.program.env) {
                throw LilaCompileError.synchronizedObjectError(
                    "equality operator '\(op.symbol)' is not supported for synchronized object type '\(lType.descriptionName)'"
                )
            }
            if containsIsolatedObject(lType, env: ctx.program.env) {
                throw LilaCompileError.isolationError(
                    "built-in equality operator '\(op.symbol)' is not supported for isolated object type '\(lType.descriptionName)'"
                )
            }
            func isAllowedIsolatedEqualityType(_ t: LilaType) -> Bool {
                if case .pointer(.isolated, _) = t { return true }
                if case .generic("Optional", let args) = t, args.count == 1,
                   case .pointer(.isolated, _) = args[0] {
                    return true
                }
                return false
            }
            if !isAllowedIsolatedEqualityType(lType), let hit = containsIsolatedPtr(lType, ctx: ctx) {
                throw LilaCompileError.isolationError(
                    "built-in equality operator '\(op.symbol)' is not supported for isolation-confined type '\(lType.descriptionName)' (contains '\(hit)')"
                )
            }
            guard lType == rType else {
                throw LilaCompileError.typeMismatch(expected: lType.descriptionName, actual: rType.descriptionName)
            }
            return (.binary(op: op, lhs: lExpr, rhs: rExpr), .bool, nil)

        case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
            let (lExpr, lType, lIso, rExpr, rType, rIso) = try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: nil, ctx: &ctx)
            if let custom = try resolveCustomBinaryOperator(
                op: LilaOperatorSymbol(binaryOp: op),
                rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
                rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
                ctx: &ctx
            ) {
                return (custom.0, custom.1, nil)
            }
            guard isNumericOrAbstractNumeric(lType, ctx: ctx) else {
                throw LilaCompileError.typeMismatch(expected: "numeric", actual: lType.descriptionName)
            }
            guard lType == rType else {
                throw LilaCompileError.typeMismatch(expected: lType.descriptionName, actual: rType.descriptionName)
            }
            return (.binary(op: op, lhs: lExpr, rhs: rExpr), .bool, nil)

        case .logicalAnd, .logicalOr, .logicalXor:
            let (lExpr, lType) = try checkExpr(lhsExpr, expectedType: .bool, ctx: &ctx)
            if !(lType == .bool || (isAbstractType(lType, ctx: ctx) && capabilities(for: lType, ctx: ctx).isBool)) {
                if isIntegerOrAbstractInteger(lType, ctx: ctx) {
                    throw LilaCompileError.invalidOperatorOperands(
                        "The '\(op.symbol)' operator requires 'Bool' operands (found '\(lType.descriptionName)'). For bitwise operations on integers, use 'bitAnd', 'bitOr', or 'bitXor'."
                    )
                }
                throw LilaCompileError.typeMismatch(expected: "Bool", actual: lType.descriptionName)
            }
            let (rExpr, rType) = try checkExpr(rhsExpr, expectedType: .bool, ctx: &ctx)
            if !(rType == .bool || (isAbstractType(rType, ctx: ctx) && capabilities(for: rType, ctx: ctx).isBool)) {
                if isIntegerOrAbstractInteger(rType, ctx: ctx) {
                    throw LilaCompileError.invalidOperatorOperands(
                        "The '\(op.symbol)' operator requires 'Bool' operands (found '\(rType.descriptionName)'). For bitwise operations on integers, use 'bitAnd', 'bitOr', or 'bitXor'."
                    )
                }
                throw LilaCompileError.typeMismatch(expected: "Bool", actual: rType.descriptionName)
            }
            return (.binary(op: op, lhs: lExpr, rhs: rExpr), .bool, nil)
        }
    }

    static func unwrapPointerPointee(_ t: LilaType) -> LilaType {
        var cur = t
        while case .pointer(_, let inner) = cur {
            cur = inner
        }
        return cur
    }

}
