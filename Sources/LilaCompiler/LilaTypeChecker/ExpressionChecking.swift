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

    private static func isFloatOrAbstractFloat(_ type: LilaType, ctx: CheckContext) -> Bool {
        if type.isFloat { return true }
        if isAbstractType(type, ctx: ctx) {
            return capabilities(for: type, ctx: ctx).isFloat
        }
        return false
    }

    private static func isSignedNumericOrAbstract(_ type: LilaType, ctx: CheckContext) -> Bool {
        if type.isSignedInteger || type.isFloat { return true }
        if isAbstractType(type, ctx: ctx) {
            let caps = capabilities(for: type, ctx: ctx)
            return caps.isSignedInteger || caps.isFloat
        }
        return false
    }

    static func unwrapLocalPrimitiveBorrow(_ type: LilaType, ctx: CheckContext) -> LilaType {
        guard case .pointer(.local, let pt) = type else { return type }
        if pt.isNumeric || pt == .bool || pt == .string {
            return pt
        }
        if isAbstractType(pt, ctx: ctx) {
            let caps = capabilities(for: pt, ctx: ctx)
            if caps.isNumeric || caps.isBool {
                return pt
            }
        }
        return type
    }

    private static func isBoolOrAbstractBool(_ type: LilaType, ctx: CheckContext) -> Bool {
        type == .bool || (isAbstractType(type, ctx: ctx) && capabilities(for: type, ctx: ctx).isBool)
    }

    private static func resolveCustomUnaryExpr(
        op: LilaOperatorSymbol,
        rawOperand: LilaExpr,
        operandExpr: LilaExpr,
        operandType: LilaType,
        operandIsolation: IsolationOrigin?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)? {
        guard let custom = try resolveCustomUnaryOperator(
            op: op,
            rawOperand: rawOperand,
            operandExpr: operandExpr,
            operandType: operandType,
            operandIsolation: operandIsolation,
            ctx: &ctx
        ) else { return nil }
        return (custom.0, custom.1, nil)
    }

    private static func resolveCustomBinaryExpr(
        op: LilaOperatorSymbol,
        rawLhs: LilaExpr,
        lhs: LilaExpr,
        lhsType: LilaType,
        lhsIsolation: IsolationOrigin?,
        rawRhs: LilaExpr,
        rhs: LilaExpr,
        rhsType: LilaType,
        rhsIsolation: IsolationOrigin?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)? {
        guard let custom = try resolveCustomBinaryOperator(
            op: op,
            rawLhs: rawLhs,
            lhs: lhs,
            lhsType: lhsType,
            lhsIsolation: lhsIsolation,
            rawRhs: rawRhs,
            rhs: rhs,
            rhsType: rhsType,
            rhsIsolation: rhsIsolation,
            ctx: &ctx
        ) else { return nil }
        return (custom.0, custom.1, nil)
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
            let effLType = unwrapLocalPrimitiveBorrow(lType, ctx: ctx)
            let hint = isNumericOrAbstractNumeric(effLType, ctx: ctx) ? effLType : expectedHint
            let (rExpr, rType, rIso) = try checkExprFull(rhsExpr, expectedType: hint, ctx: &ctx)
            return (lExpr, lType, lIso, rExpr, rType, rIso)
        } else if lhsUntyped && !rhsUntyped {
            let (rExpr, rType, rIso) = try checkExprFull(rhsExpr, expectedType: nil, ctx: &ctx)
            let effRType = unwrapLocalPrimitiveBorrow(rType, ctx: ctx)
            let hint = isNumericOrAbstractNumeric(effRType, ctx: ctx) ? effRType : expectedHint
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
        let prevExpression = ctx.currentExpression
        ctx.currentExpression = expr
        defer { ctx.currentExpression = prevExpression }
        ctx.lastExprProvenance = .empty
        do {
            let result = try checkExprFullInner(expr, expectedType: expectedType, ctx: &ctx)
            if !containsLocalType(result.type, ctx: ctx)
                && !(ctx.lastExprContainsLocalAccess && isInvocationType(result.type)) {
                ctx.lastExprProvenance = .empty
            }
            ctx.lastCheckedExpression = expr
            if let span = ctx.syntaxContext?.resolve(expr: expr, consume: true) {
                ctx.lastCheckedExpressionSpan = span
            }
            return result
        } catch let error as LilaCompileError {
            ctx.lastCheckedExpression = expr
            throw attachDiagnosticSpan(error, expr: expr, ctx: &ctx)
        }
    }

    private static func checkExprFullInner(
        _ expr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        ctx.lastExprInvocationOrigin = nil
        ctx.lastExprContainsLocalAccess = false
        ctx.lastExprIsAbstractComptimeInvocation = false
        ctx.lastExprDerivedThroughLink = false
        let tryErrHint = ctx.tryExpectedErrorType
        ctx.tryExpectedErrorType = nil
        let isTakeCallArg = ctx.isCheckingTakeCallArg
        ctx.isCheckingTakeCallArg = false
        switch expr {
        case .intLiteral(let raw):
            return try checkIntLiteralExpr(raw: raw, expectedType: expectedType, ctx: &ctx)

        case .floatLiteral(let raw):
            return try checkFloatLiteralExpr(raw: raw, expectedType: expectedType, ctx: &ctx)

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

        case .interpolatedString(let parts):
            return try checkInterpolatedStringExpr(parts: parts, ctx: &ctx)

        case .boolean(let b):
            return (.boolean(b), .bool, nil)

        case .variable(let name):
            let res = try checkVariableExpr(name: name, expectedType: expectedType, tryErrHint: tryErrHint, ctx: &ctx)
            let boxedInput: (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) = isTakeCallArg
                ? (.take(res.expr), res.type, res.isolation)
                : res
            let boxed = try maybeBoxForExpectedErasedInvocation(
                boxedInput,
                expectedType: expectedType,
                isAddressableWithoutTake: !isTakeCallArg,
                ctx: &ctx
            )
            if isTakeCallArg && boxed.type == res.type {
                return res
            }
            return boxed

        case .functionRef(let canonical):
            return try checkFunctionRefExpr(canonical: canonical, ctx: &ctx)

        case .methodReference(let key):
            guard let sig = ctx.program.env.methodReferenceSignatures[key] else {
                throw LilaCompileError.undefinedFunction(key)
            }
            let fnType = LilaType.function(
                params: sig.params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                returnType: sig.returnType,
                effects: effectiveEffects(for: sig)
            )
            return (.methodReference(key), fnType, nil)

        case .callValue(let calleeExpr, let args):
            return try checkCallValueExpr(calleeExpr: calleeExpr, args: args, ctx: &ctx)

        case .selfRef:
            return try checkSelfRefExpr(expectedType: expectedType, tryErrHint: tryErrHint, ctx: &ctx)

        case .unary(let op, let operandExpr):
            return try checkUnaryExpr(op: op, operandExpr: operandExpr, expectedType: expectedType, ctx: &ctx)

        case .binary(let op, let lhsExpr, let rhsExpr):
            return try checkBinaryExpr(op: op, lhsExpr: lhsExpr, rhsExpr: rhsExpr, expectedType: expectedType, ctx: &ctx)

        case .call(let name, let args):
            let (e, t) = try checkCall(name: name, explicitTypeArgs: nil, args: args, expectedType: expectedType, tryErrorHint: tryErrHint, ctx: &ctx)
            return try maybeBoxForExpectedErasedInvocation((e, t, nil), expectedType: expectedType, isAddressableWithoutTake: false, ctx: &ctx)

        case .genericCall(let name, let typeArgs, let args):
            let parts = name.split(separator: ".", omittingEmptySubsequences: false)
            if parts.count >= 2 {
                let ownerName = parts.dropLast().joined(separator: ".")
                let memberName = String(parts.last ?? "")
                if let owner = try resolveStaticOwner(.variable(ownerName), ctx: &ctx),
                   let memberRes = try staticMember(memberName, in: owner, ctx: ctx),
                   !memberRes.method.isStaticConstant {
                    try requireStaticMemberAccess(memberRes.method, owner: owner, ctx: ctx)
                    let (e, t, _) = try checkResolvedStaticFunctionCall(
                        member: memberRes,
                        owner: owner,
                        args: args,
                        expectedType: expectedType,
                        tryErrorHint: tryErrHint,
                        explicitTypeArgs: typeArgs,
                        ctx: &ctx
                    )
                    return try maybeBoxForExpectedErasedInvocation((e, t, nil), expectedType: expectedType, isAddressableWithoutTake: false, ctx: &ctx)
                }
            }
            let (e, t) = try checkCall(name: name, explicitTypeArgs: typeArgs, args: args, expectedType: expectedType, tryErrorHint: tryErrHint, ctx: &ctx)
            return try maybeBoxForExpectedErasedInvocation((e, t, nil), expectedType: expectedType, isAddressableWithoutTake: false, ctx: &ctx)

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

        case .genericMethodCall(let targetExpr, let methodName, let rawTypeArgs, let args):
            let resolvedTypeArgs = try rawTypeArgs.map {
                try resolveCallGenericArg($0, ctx: &ctx)
            }
            return try checkMethodCallExpr(
                targetExpr: targetExpr,
                methodName: methodName,
                args: args,
                expectedType: expectedType,
                tryErrHint: tryErrHint,
                explicitMethodTypeArgs: resolvedTypeArgs,
                ctx: &ctx
            )

        case .qualifiedGenericCall(let typeName, let rawOwnerTypeArgs, let method, let rawMethodTypeArgs, let args):
            return try checkQualifiedGenericCallExpr(
                typeName: typeName,
                rawOwnerTypeArgs: rawOwnerTypeArgs,
                method: method,
                rawMethodTypeArgs: rawMethodTypeArgs,
                args: args,
                expectedType: expectedType,
                tryErrorHint: tryErrHint,
                ctx: &ctx
            )

        case .qualifiedVariant(let typeName, let rawTypeArgs, let variantName, let rawArgs):
            return try checkQualifiedVariantExpr(
                typeName: typeName,
                rawTypeArgs: rawTypeArgs,
                variantName: variantName,
                rawArgs: rawArgs,
                expectedType: expectedType,
                tryErrHint: tryErrHint,
                ctx: &ctx
            )

        case .variantCandidates(let unionNames, let variantName, let rawArgs):
            return try checkVariantCandidatesExpr(
                unionNames: unionNames,
                variantName: variantName,
                rawArgs: rawArgs,
                expectedType: expectedType,
                tryErrHint: tryErrHint,
                ctx: &ctx
            )

        case .constructUnion(let typeName, _, _):
            return (expr, .custom(typeName), nil)

        case .arrayLiteral(let elements):
            let (e, t) = try checkArrayLiteral(elements, arrayInScope: true, expectedType: expectedType, ctx: &ctx)
            return (e, t, nil)

        case .unopenedArrayLiteral(let elements):
            let (e, t) = try checkArrayLiteral(elements, arrayInScope: false, expectedType: expectedType, ctx: &ctx)
            return (e, t, nil)

        case .tupleLiteral(let elements):
            return try checkTupleLiteralExpr(elements, expectedType: expectedType, ctx: &ctx)

        case .rangeExpr(let startExpr, let endExpr, let isInclusive):
            return try RangeAndLoopDesugarer.desugarRangeExpr(
                startExpr: startExpr,
                endExpr: endExpr,
                isInclusive: isInclusive,
                expectedType: expectedType,
                tryErrHint: tryErrHint,
                ctx: &ctx
            )

        case .rangeSlice(let targetExpr, let startExpr, let endExpr, let isInclusive):
            return try RangeAndLoopDesugarer.desugarRangeSlice(
                targetExpr: targetExpr,
                startExpr: startExpr,
                endExpr: endExpr,
                isInclusive: isInclusive,
                expectedType: expectedType,
                tryErrHint: tryErrHint,
                ctx: &ctx
            )

        case .subscriptAccess(let targetExpr, let indexExpr):
            return try checkSubscriptAccessExpr(
                targetExpr: targetExpr,
                indexExpr: indexExpr,
                expectedType: expectedType,
                tryErrHint: tryErrHint,
                ctx: &ctx
            )

        case .intrinsicCall(let name, let typeArgs, let args):
            return try checkIntrinsicCallExpr(name: name, typeArgs: typeArgs, args: args, ctx: &ctx)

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
                ctx.callable.allowedEffects = .contained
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
            return try checkTakeExpr(inner: inner, expectedType: expectedType, ctx: &ctx)

        case .allocPointer(let kind, let value):
            let (checkedVal, valType) = try checkExpr(value, expectedType: expectedType?.pointeeType, ctx: &ctx)
            let ptrT = LilaType.pointer(kind, valType)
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

        case .createInvocation(let fnName, let args, let movedVars, let defaultArgIndices):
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
                    ctx.flow.markMoved(VarKey(scopeDepth: depth, name: mv.varName))
                }
            }
            let fnEff = effectiveEffectsForFunctionValue(fn, ctx: ctx)
            let invType = LilaType.pointer(
                .single(isMutable: false),
                .invocation(returnType: fn.returnType, effects: fnEff)
            )
            return (.createInvocation(functionName: fnName, args: checkedArgs, movedVars: movedVars, defaultArgIndices: defaultArgIndices), invType, nil)

        case .closureExpr(let annotations, let captures, let params, let returnType, let isSingleExprBody, let body):
            let savedAllowCompileError = ctx.callable.allowImmediateCompileError
            ctx.callable.allowImmediateCompileError = false
            defer { ctx.callable.allowImmediateCompileError = savedAllowCompileError }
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
            return try maybeBoxForExpectedErasedInvocation(
                (loweredClosure, closureType, nil),
                expectedType: expectedType,
                isAddressableWithoutTake: false,
                ctx: &ctx
            )

        case .loweredClosure(_, let annotations, _, let params, let returnType, _):
            let eff = annotations.effectiveEffects(default: .unannotatedDefault)
            let fnType = LilaType.function(
                params: params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
                returnType: returnType,
                effects: eff
            )
            return (expr, fnType, nil)

        case .tryExpr(let inner, _):
            return try checkTryExpr(inner: inner, expectedType: expectedType, ctx: &ctx)
        }
    }

    private static func checkIntLiteralExpr(
        raw: String,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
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
            return try parseSignedIntLiteral(raw, as: Int8.self, targetType: targetType, wrap: LilaExpr.int8)
        case .int16:
            return try parseSignedIntLiteral(raw, as: Int16.self, targetType: targetType, wrap: LilaExpr.int16)
        case .int32:
            return try parseSignedIntLiteral(raw, as: Int32.self, targetType: targetType, wrap: LilaExpr.int32)
        case .int64:
            return try parseSignedIntLiteral(raw, as: Int64.self, targetType: targetType, wrap: LilaExpr.int64)
        case .uint8:
            return try parseUnsignedIntLiteral(raw, as: UInt8.self, targetType: targetType, wrap: LilaExpr.uint8)
        case .uint16:
            return try parseUnsignedIntLiteral(raw, as: UInt16.self, targetType: targetType, wrap: LilaExpr.uint16)
        case .uint32:
            return try parseUnsignedIntLiteral(raw, as: UInt32.self, targetType: targetType, wrap: LilaExpr.uint32)
        case .uint64:
            return try parseUnsignedIntLiteral(raw, as: UInt64.self, targetType: targetType, wrap: LilaExpr.uint64)
        default:
            // `targetType` is only ever `.int64` or one of the eight built-in integer types.
            return try parseSignedIntLiteral(raw, as: Int64.self, targetType: .int64, wrap: LilaExpr.int64)
        }
    }

    private static func parseSignedIntLiteral<T: FixedWidthInteger & SignedInteger>(
        _ raw: String,
        as type: T.Type,
        targetType: LilaType,
        wrap: (T) -> LilaExpr
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        guard let value = LilaNumericLiteralParser.parseSigned(raw, as: type) else {
            throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
        }
        return (wrap(value), targetType, nil)
    }

    private static func parseUnsignedIntLiteral<T: FixedWidthInteger & UnsignedInteger>(
        _ raw: String,
        as type: T.Type,
        targetType: LilaType,
        wrap: (T) -> LilaExpr
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        guard let value = LilaNumericLiteralParser.parseUnsigned(raw, as: type) else {
            throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
        }
        return (wrap(value), targetType, nil)
    }

    private static func checkFloatLiteralExpr(
        raw: String,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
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
        }
        guard let d = LilaNumericLiteralParser.parseDouble(raw), d.isFinite else {
            throw LilaCompileError.invalidFloatLiteral(raw)
        }
        return (.float64(d), .float64, nil)
    }

    private static func checkVariableExpr(
        name: String,
        expectedType: LilaType?,
        tryErrHint: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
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
            if let selector = ctx.callable.comptimeSelectorKind {
                if let constExpr = binding.comptimeMatchConstExpr {
                    ctx.program.strictness.markVariableRead(scopeDepth: depth, name: name)
                    return (constExpr, binding.type, nil)
                }
                if let reflectType = binding.comptimeMatchReflectType {
                    ctx.program.strictness.markVariableRead(scopeDepth: depth, name: name)
                    return (.reflectCall(method: "typeOf", targetType: reflectType, args: []), binding.type, nil)
                }
                if binding.comptimeMatchVMValueID != nil {
                    ctx.program.strictness.markVariableRead(scopeDepth: depth, name: name)
                    return (.variable(name), binding.type, nil)
                }
                let isComptimeInvocationParam = (depth == ctx.callable.paramScopeDepth)
                    && (ctx.callable.activeComptimeParamDescriptors[name] != nil)
                if !isComptimeInvocationParam && !binding.isWhereComptimeConst {
                    if depth == 0 {
                        if binding.isMutable {
                            throw LilaCompileError.comptimeUnsupportedOperation(
                                "comptime \(selector.label) cannot depend on mutable global '\(name)'."
                            )
                        }
                        if !isFrozenType(binding.type, ctx: ctx) {
                            throw LilaCompileError.comptimeUnsupportedOperation(
                                "comptime \(selector.label) cannot depend on non-Frozen global '\(name)'."
                            )
                        }
                        if let info = ctx.program.topLevelLetComptimeInfo[name], !info.isComptimeEvaluable {
                            throw LilaCompileError.comptimeUnsupportedOperation(
                                "comptime \(selector.label) cannot depend on side effect '\(info.disallowedEffects.description)' in global '\(name)'."
                            )
                        }
                    } else if ctx.callable.isCheckingComptimeFn && depth == ctx.callable.paramScopeDepth {
                        throw LilaCompileError.comptimeUnsupportedOperation(
                            "comptime \(selector.label) cannot depend on comptime fn parameter '\(name)'."
                        )
                    } else {
                        throw LilaCompileError.comptimeUnsupportedOperation(
                            "comptime \(selector.label) cannot depend on runtime variable '\(name)'."
                        )
                    }
                }
            } else if ctx.callable.isInComptimeContext {
                if let constExpr = binding.comptimeMatchConstExpr {
                    ctx.program.strictness.markVariableRead(scopeDepth: depth, name: name)
                    return (constExpr, binding.type, nil)
                }
                if let reflectType = binding.comptimeMatchReflectType {
                    ctx.program.strictness.markVariableRead(scopeDepth: depth, name: name)
                    return (.reflectCall(method: "typeOf", targetType: reflectType, args: []), binding.type, nil)
                }
            } else if binding.comptimeMatchReflectType != nil || binding.comptimeMatchVMValueID != nil {
                throw LilaCompileError.comptimeOnlyTypeUsedAtRuntime(
                    "compile-time reflection descriptor '\(binding.type.descriptionName)' cannot escape 'comptime' context"
                )
            }
            if depth == 0 && (binding.isMutable || !isFrozenType(binding.type, ctx: ctx)) {
                ctx.callable.topLevelLetSawNonFrozenOrMutableGlobal = true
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
            try checkVariableAccessEffects(name: name, depth: depth, binding: binding, access: .read, ctx: &ctx)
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
            ctx.lastExprDerivedThroughLink = binding.derivedThroughLink || (binding.type.pointerKind?.isLink == true)
            if !binding.localProvenance.isEmpty {
                ctx.lastExprProvenance = binding.localProvenance
            } else if containsLocalType(binding.type, ctx: ctx),
                      (depth == ctx.callable.paramScopeDepth || binding.localOrigin != nil) {
                let mode: BorrowLockMode = (binding.isMutable && isLocalCompositeType(binding.type, env: ctx.program.env))
                    || containsMutableLocal(binding.type, ctx: ctx)
                    ? .exclusive
                    : .read
                ctx.lastExprProvenance = TwoComponentProvenance(
                    inherited: [ProvenanceRoot(path: AccessPath(rootScopeDepth: depth, rootName: name, fields: []), mode: mode)]
                )
            } else {
                ctx.lastExprProvenance = .empty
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
                if let exp = expectedType?.pointeeType ?? expectedType, exp.functionSignature != nil {
                    return (.functionRef(monoName), fnType, nil)
                }
                if let monoSig = ctx.program.env.lookupFunctionByCanonical(monoName) {
                    let (itemExpr, itemType) = try synthesizeFunctionItem(for: monoSig, displayName: name, ctx: &ctx)
                    return (itemExpr, itemType, nil)
                }
                if case .function(let fnParams, let fnRet, _) = fnType {
                    let pOverride = fnParams.enumerated().map { LilaParam(name: "_\($0.offset)", type: $0.element.type, isTake: $0.element.isTake) }
                    let (itemExpr, itemType) = try synthesizeFunctionItem(for: gfa.targetFunction, displayName: name, paramsOverride: pOverride, returnOverride: fnRet, ctx: &ctx)
                    return (itemExpr, itemType, nil)
                }
                return (.functionRef(monoName), fnType, nil)
            }
            if let exp = expectedType?.pointeeType ?? expectedType,
               let expSig = exp.functionSignature {
                let syn = try makeSyntheticSig(for: gfa, ctx: ctx)
                if let bindings = matchFunctionValueType(sig: syn, expParams: expSig.params, expRet: expSig.returnType, ctx: ctx) {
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
                   let expSig = exp.functionSignature,
                   let bindings = matchFunctionValueType(sig: fn, expParams: expSig.params, expRet: expSig.returnType, ctx: ctx) {
                    let typeArgs = try fn.typeParams.map { tp -> LilaType in
                        guard let bound = bindings[tp.name] else {
                            throw LilaCompileError.typeMismatch(
                                expected: "non-generic function",
                                actual: "generic function '\(name)'"
                            )
                        }
                        return bound
                    }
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
            if let exp = expectedType?.pointeeType ?? expectedType, exp.functionSignature != nil {
                let fnType = try functionValueType(
                    for: fn,
                    displayName: name,
                    isInComptimeContext: ctx.callable.isInComptimeContext,
                    ctx: ctx
                )
                return (.functionRef(fn.canonicalName), fnType, nil)
            }
            let (itemExpr, itemType) = try synthesizeFunctionItem(for: fn, displayName: name, ctx: &ctx)
            return (itemExpr, itemType, nil)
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
    }

    private static func functionValueType(
        for fn: CheckedFunctionSig,
        displayName: String,
        isInComptimeContext: Bool,
        ctx: CheckContext
    ) throws -> LilaType {
        if fn.isComptime && !isInComptimeContext {
            throw LilaCompileError.comptimeUnsupportedOperation(
                "compile-time function '\(displayName)' cannot be used as a runtime value"
            )
        }
        let fnEff = effectiveEffectsForFunctionValue(fn, ctx: ctx)
        return LilaType.function(
            params: fn.params.map { LilaFunctionParam(type: $0.type, isTake: $0.isTake) },
            returnType: fn.returnType,
            effects: fnEff
        )
    }

    private static func checkFunctionRefExpr(
        canonical: String,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        guard let fn = ctx.program.env.lookupFunctionByCanonical(canonical) else {
            throw LilaCompileError.undefinedFunction(canonical)
        }
        let fnType = try functionValueType(
            for: fn,
            displayName: LilaDiagnosticFormatting.callableDisplayName(canonical),
            isInComptimeContext: ctx.callable.isInComptimeContext,
            ctx: ctx
        )
        return (.functionRef(canonical), fnType, nil)
    }

    private static func checkCallValueExpr(
        calleeExpr: LilaExpr,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let callSite = classifyCallableCallSite(for: calleeExpr, ctx: ctx)
        if callSite.isTakeCallee {
            try PureReadConditionValidator.forbidCallableTierInCondition(
                tier: .once,
                isExplicitTakeCallee: true,
                calleeDesc: callSite.displayName ?? "callable",
                ctx: ctx
            )
        }
        let (loweredCallee, calleeType) = try checkExpr(calleeExpr, expectedType: nil, ctx: &ctx)
        if let (callExpr, retType) = try checkUnboxedOrAbstractCallableCall(
            calleeName: callSite.displayName,
            loweredCallee: loweredCallee,
            calleeType: calleeType,
            args: args,
            callSite: callSite,
            ctx: &ctx
        ) {
            return (callExpr, retType, nil)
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
        // A named function reference callee is known statically: call it directly (no indirection).
        if case .functionRef(let canonical) = loweredCallee {
            return (.call(name: canonical, args: loweredArgs), sig.returnType, nil)
        }
        return (.callValue(callee: loweredCallee, args: loweredArgs), sig.returnType, nil)
    }

    private static func checkSelfRefExpr(
        expectedType: LilaType?,
        tryErrHint: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        if let selector = ctx.callable.comptimeSelectorKind {
            throw LilaCompileError.comptimeUnsupportedOperation(
                "comptime \(selector.label) cannot depend on runtime variable 'self'."
            )
        }
        if ctx.callable.selfMode == nil {
            if let synName = ctx.closureCapturedPaths[["self"]] {
                return try checkVariableExpr(
                    name: synName,
                    expectedType: expectedType,
                    tryErrHint: tryErrHint,
                    ctx: &ctx
                )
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
        if ctx.callable.selfMode == .consuming && ctx.flow.movedVariables.contains(selfMoveKey) {
            throw LilaCompileError.pointerError("use of moved 'self' after 'take'")
        }
        if let initState = ctx.flow.initState, let missing = initState.firstUninitializedField() {
            throw LilaCompileError.selfUsedBeforeInit(type: initState.objectName, uninitializedField: missing)
        }
        var origin: IsolationOrigin? = nil
        if isNonCopyable(selfType, ctx: ctx),
           let objDef = try lookupCheckedObject(for: selfType, ctx: &ctx),
           let isoField = objDef.fields.first(where: { $0.visibility == .isolated && !isCopyableAndPointerFree($0.type, ctx: ctx) }) {
            origin = IsolationOrigin(objectName: objDef.name, fieldName: isoField.name, pathDescription: "self")
        }
        if ctx.callable.syncObjectName != nil && ctx.callable.selfMode != .initializing {
            let isMutSelf = (ctx.callable.selfMode == .mutating)
            return (.selfRef, .pointer(.sync(isMutable: isMutSelf), selfType), origin)
        }
        return (.selfRef, selfType, origin)
    }

    private static func checkUnaryExpr(
        op: LilaUnaryOp,
        operandExpr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        switch op {
        case .not:
            let (loweredOperand, operandType, operandIso) = try checkExprFull(operandExpr, expectedType: .bool, ctx: &ctx)
            if let custom = try resolveCustomUnaryExpr(
                op: .not,
                rawOperand: operandExpr,
                operandExpr: loweredOperand,
                operandType: operandType,
                operandIsolation: operandIso,
                ctx: &ctx
            ) {
                return custom
            }
            let effOpType = unwrapLocalPrimitiveBorrow(operandType, ctx: ctx)
            if isIntegerOrAbstractInteger(effOpType, ctx: ctx) {
                throw LilaCompileError.invalidOperatorOperands(
                    "The 'not' operator requires a 'Bool' operand (found '\(operandType.descriptionName)'). For bitwise NOT on integers, use 'bitNot'."
                )
            }
            guard isBoolOrAbstractBool(effOpType, ctx: ctx) else {
                throw LilaCompileError.typeMismatch(expected: "Bool", actual: operandType.descriptionName)
            }
            return (.unary(op: .not, expr: loweredOperand), effOpType, nil)

        case .bitNot:
            let (loweredOperand, operandType, operandIso) = try checkExprFull(operandExpr, expectedType: expectedType, ctx: &ctx)
            if let custom = try resolveCustomUnaryExpr(
                op: .bitNot,
                rawOperand: operandExpr,
                operandExpr: loweredOperand,
                operandType: operandType,
                operandIsolation: operandIso,
                ctx: &ctx
            ) {
                return custom
            }
            let effOpType = unwrapLocalPrimitiveBorrow(operandType, ctx: ctx)
            if isBoolOrAbstractBool(effOpType, ctx: ctx) {
                throw LilaCompileError.invalidOperatorOperands(
                    "The 'bitNot' operator requires an integer operand (found '\(operandType.descriptionName)'). For Boolean negation, use 'not'."
                )
            }
            guard isIntegerOrAbstractInteger(effOpType, ctx: ctx) else {
                throw LilaCompileError.invalidOperatorOperands(
                    "The 'bitNot' operator requires an integer operand (found '\(operandType.descriptionName)')."
                )
            }
            return (.unary(op: .bitNot, expr: loweredOperand), effOpType, nil)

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
            if let custom = try resolveCustomUnaryExpr(
                op: .subtract,
                rawOperand: operandExpr,
                operandExpr: loweredOperand,
                operandType: operandType,
                operandIsolation: operandIso,
                ctx: &ctx
            ) {
                return custom
            }
            let effOpType = unwrapLocalPrimitiveBorrow(operandType, ctx: ctx)
            guard isSignedNumericOrAbstract(effOpType, ctx: ctx) else {
                throw LilaCompileError.typeMismatch(expected: "signed numeric type", actual: operandType.descriptionName)
            }
            return (.unary(op: .negate, expr: loweredOperand), effOpType, nil)
        }
    }

    private static func checkQualifiedVariantExpr(
        typeName: String,
        rawTypeArgs: [LilaType],
        variantName: String,
        rawArgs: [LilaCallArg]?,
        expectedType: LilaType?,
        tryErrHint: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let resolvedTypeArgs = try rawTypeArgs.map {
            let r = try ctx.program.env.resolveGenericArg($0, activeTypeParams: ctx.callable.activeTypeParams)
            let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
            return try resolveAssociatedType(selfResolved, ctx: ctx)
        }
        if let staticOwner = try resolveStaticOwner(
            .variable(typeName),
            rawTypeArgs: rawTypeArgs,
            ctx: &ctx
        ), let memberRes = try staticMember(variantName, in: staticOwner, ctx: ctx) {
            try requireStaticMemberAccess(memberRes.method, owner: staticOwner, ctx: ctx)
            if memberRes.method.isStaticConstant {
                guard rawArgs == nil else {
                    throw LilaCompileError.undefinedMember(type: typeName, member: variantName)
                }
                try requireStaticConstantOwnerResolved(owner: staticOwner, ctx: ctx)
                return (.variable(memberRes.constantCanonical), memberRes.method.returnType, nil)
            }
            if let args = rawArgs {
                return try checkResolvedStaticFunctionCall(
                    member: memberRes,
                    owner: staticOwner,
                    args: args,
                    expectedType: expectedType,
                    tryErrorHint: tryErrHint,
                    ctx: &ctx
                )
            }
            return try checkResolvedStaticFunctionValue(
                member: memberRes,
                owner: staticOwner,
                expectedType: expectedType,
                ctx: &ctx
            )
        }
        let unionDef: CheckedUnionDef
        let finalTypeArgs: [LilaType]
        if let ga = ctx.program.env.lookupGenericAlias(typeName) {
            let expanded = try LilaTypeEnv.expandGenericAlias(ga, args: resolvedTypeArgs)
            if case .generic(let base, let args) = expanded {
                guard let u = ctx.program.env.lookupUnion(base) else {
                    throw LilaCompileError.undefinedType(expanded.descriptionName)
                }
                unionDef = u
                finalTypeArgs = args
            } else if case .custom(let base) = expanded {
                guard let u = ctx.program.env.lookupUnion(base) else {
                    throw LilaCompileError.undefinedType(expanded.descriptionName)
                }
                unionDef = u
                finalTypeArgs = []
            } else {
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
    }

    private static func checkVariantCandidatesExpr(
        unionNames: [String],
        variantName: String,
        rawArgs: [LilaCallArg]?,
        expectedType: LilaType?,
        tryErrHint: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        if ctx.program.env.lookupVariableWithDepth(variantName) != nil {
            if let args = rawArgs {
                let (e, t) = try checkCall(
                    name: variantName,
                    explicitTypeArgs: nil,
                    args: args,
                    expectedType: expectedType,
                    tryErrorHint: tryErrHint,
                    ctx: &ctx
                )
                return (e, t, nil)
            }
            return try checkExprFull(.variable(variantName), expectedType: expectedType, ctx: &ctx)
        }
        var resolved: (unionDef: CheckedUnionDef, variant: LilaUnionVariant)?
        if let exp = expectedType {
            let baseUnionName: String?
            if case .custom(let uName) = exp {
                baseUnionName = uName
            } else if case .generic(let uName, _) = exp {
                baseUnionName = uName
            } else {
                baseUnionName = nil
            }
            if let uName = baseUnionName,
               unionNames.contains(uName),
               let uDef = ctx.program.env.lookupUnion(uName),
               let variant = uDef.variants.first(where: { $0.name == variantName }) {
                resolved = (uDef, variant)
            }
        }
        if resolved == nil,
           unionNames.count == 1,
           let uDef = ctx.program.env.lookupUnion(unionNames[0]),
           let variant = uDef.variants.first(where: { $0.name == variantName }) {
            resolved = (uDef, variant)
        }
        if resolved == nil,
           expectedType == nil,
           tryErrHint != nil,
           unionNames.contains("Result"),
           let rDef = ctx.program.env.lookupUnion("Result"),
           let variant = rDef.variants.first(where: { $0.name == variantName }) {
            resolved = (rDef, variant)
        }
        guard let (unionDef, variant) = resolved else {
            throw LilaCompileError.ambiguousVariant(variant: variantName, unions: unionNames.sorted())
        }
        let (e, t) = try checkUnionVariantConstruction(
            unionDef: unionDef,
            variant: variant,
            explicitTypeArgs: nil,
            args: rawArgs ?? [],
            expectedType: expectedType,
            tryErrorHint: tryErrHint,
            ctx: &ctx
        )
        return (e, t, nil)
    }

    private static func checkSubscriptAccessExpr(
        targetExpr: LilaExpr,
        indexExpr: LilaExpr,
        expectedType: LilaType?,
        tryErrHint: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        ctx.lastExprProvenance = .empty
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
            ctx.lastExprProvenance = .empty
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
    }

    private static func checkIntrinsicCallExpr(
        name: String,
        typeArgs: [LilaType],
        args: [LilaExpr],
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let expr = LilaExpr.intrinsicCall(name: name, typeArgs: typeArgs, args: args)
        switch name {
        case "__bufAlloc", "__bufClear":
            return (expr, .buffer(try requireIntrinsicTypeArg(typeArgs, intrinsic: name)), nil)
        case "__bufSetMut", "__bufClearMut", "__bufResize":
            return (expr, .void, nil)
        case "__bufSet":
            if let firstArg = args.first {
                let (_, t0) = try checkExpr(firstArg, expectedType: nil, ctx: &ctx)
                if t0.isPointer {
                    return (expr, .void, nil)
                }
            }
            return (expr, .buffer(try requireIntrinsicTypeArg(typeArgs, intrinsic: name)), nil)
        case "__bufGet", "__bufTake":
            return (expr, try requireIntrinsicTypeArg(typeArgs, intrinsic: name), nil)
        case "__bufAt":
            return (expr, .pointer(.local(isMutable: false), try requireIntrinsicTypeArg(typeArgs, intrinsic: name)), nil)
        case "__bufAtMut":
            return (expr, .pointer(.local(isMutable: true), try requireIntrinsicTypeArg(typeArgs, intrinsic: name)), nil)
        case "__bufMutDup":
            return (expr, .pointer(.local(isMutable: true), .buffer(try requireIntrinsicTypeArg(typeArgs, intrinsic: name))), nil)
        case "__bufEmpty":
            return (expr, .pointer(.local(isMutable: false), .buffer(try requireIntrinsicTypeArg(typeArgs, intrinsic: name))), nil)
        case "__bufEmptyVal":
            return (expr, .buffer(try requireIntrinsicTypeArg(typeArgs, intrinsic: name)), nil)
        case "__moveRootEmpty":
            return (expr, .moveRoot(try requireIntrinsicTypeArg(typeArgs, intrinsic: name)), nil)
        case "__bufSwap", "__bufShiftRight", "__bufShiftLeft":
            return (expr, .void, nil)
        case "__bufLen":
            return (expr, .int64, nil)
        case "__moveRootDetach":
            return (expr, .moveRoot(try requireIntrinsicTypeArg(typeArgs, intrinsic: name)), nil)
        case "__moveRootTake":
            return (expr, try requireIntrinsicTypeArg(typeArgs, intrinsic: name), nil)
        case "__moveRootClear":
            return (expr, .void, nil)
        case "__moveRootAt":
            return (expr, .pointer(.local(isMutable: false), try requireIntrinsicTypeArg(typeArgs, intrinsic: name)), nil)
        case "__formatValue":
            if let valType = typeArgs.first {
                try validatePrintableType(valType, operation: name, ctx: ctx)
            }
            return (expr, .string, nil)
        case "__builtinCompare":
            return (expr, .int64, nil)
        case "__builtinHash":
            return (expr, .uint64, nil)
        case "__lilaNumericConstant":
            guard typeArgs.count == 1,
                  args.count == 1,
                  case .string(let member) = args[0] else {
                throw LilaCompileError.typeMismatch(
                    expected: "numeric constant intrinsic with one type and one member name",
                    actual: name
                )
            }
            let targetType = typeArgs[0]
            if ctx.callable.activeTypeParams.isEmpty {
                guard LilaTypeChecker.substitutedNumericConstant(type: targetType, member: member) != nil else {
                    throw LilaCompileError.undefinedMember(
                        type: targetType.descriptionName,
                        member: member
                    )
                }
            } else if LilaTypeChecker.abstractNumericConstant(
                typeName: targetType.descriptionName,
                member: member,
                ctx: ctx
            ) == nil {
                throw LilaCompileError.undefinedMember(
                    type: targetType.descriptionName,
                    member: member
                )
            }
            return (expr, member == "bitWidth" ? .int64 : targetType, nil)
        case "__executeInvocation", "__joinThread":
            return (expr, try requireIntrinsicTypeArg(typeArgs, intrinsic: name), nil)
        case "__spawnUnchecked":
            let inner = try requireIntrinsicTypeArg(typeArgs, intrinsic: name)
            return (expr, .pointer(.single(isMutable: false), .threadHandle(returnType: inner)), nil)
        default:
            if let op = IRIntrinsic(rawValue: name), op.isChannelFamily {
                _ = try requireIntrinsicTypeArg(typeArgs, intrinsic: name)
                let resultType = try op.resultLilaType(
                    typeArgs: typeArgs,
                    firstArgIsPointer: false
                )
                return (expr, resultType, nil)
            }
            if let op = IRIntrinsic(rawValue: name), op.isPipeFamily {
                let resultType = try op.resultLilaType(
                    typeArgs: typeArgs,
                    firstArgIsPointer: false
                )
                return (expr, resultType, nil)
            }
            if let op = IRIntrinsic(rawValue: name), op.isParallelFamily {
                let resultType = try op.resultLilaType(
                    typeArgs: typeArgs,
                    firstArgIsPointer: false
                )
                return (expr, resultType, nil)
            }
            if let sig = stdlibIntrinsicTable[name] {
                try ensureTypeReady(sig.returnType, ctx: &ctx)
                return (expr, sig.returnType, nil)
            }
            throw LilaCompileError.undefinedFunction(name)
        }
    }

    private static func requireIntrinsicTypeArg(_ typeArgs: [LilaType], intrinsic name: String) throws -> LilaType {
        guard let typeArg = typeArgs.first else {
            throw LilaCompileError.invalidControlFlow(
                "compiler intrinsic '\(name)' requires a type argument"
            )
        }
        return typeArg
    }

    static func isAutoBorrowedReadOnlyParamPath(_ expr: LilaExpr, ctx: CheckContext) -> Bool {
        var current = expr
        while true {
            switch current {
            case .memberAccess(let base, _):
                current = base
            case .variable(let name):
                return ctx.program.env.lookupVariable(name)?.isAutoBorrowedReadOnlyParam == true
            default:
                return false
            }
        }
    }

    private static func checkTakeExpr(
        inner: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        try PureReadConditionValidator.forbidTake(ctx: ctx)
        if case .selfRef = inner {
            if ctx.callable.selfMode == .consuming {
                guard let selfType = ctx.callable.selfType else {
                    throw LilaCompileError.pointerError("'self' is not available in this context")
                }
                if ctx.flow.movedVariables.contains(selfMoveKey) {
                    throw LilaCompileError.pointerError("use of moved 'self' after 'take'")
                }
                if ctx.callable.isPure && hasExternalMutableProvenance(.selfRef, ctx: ctx) {
                    throw LilaCompileError.pureViolation(reason: "pure function cannot transfer external 'self' via 'take'")
                }
                if isNonCopyable(selfType, ctx: ctx) || isAbstractType(selfType, ctx: ctx) {
                    ctx.flow.markMoved(selfMoveKey)
                }
                if let collector = ctx.callable.adaptsCollector,
                   !ctx.callable.isCheckingAdaptsDefaultExpression {
                    collector.recordMutatedSelf()
                }
                ctx.lastExprProvenance = .empty
                return (.take(.selfRef), selfType, nil)
            }
            if ctx.callable.selfMode == .initializing || ctx.callable.selfMode == .deinitializing {
                throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.callable.selfMode == .initializing ? "init" : "deinit")' via 'take'"
                )
            }
            throw LilaCompileError.pointerError("'take' on 'self' is only allowed inside a 'take fn' consuming method")
        }
        guard case .variable(let varName) = inner else {
            let (optExpr, optType) = try checkOptionalTake(targetExpr: inner, expectedType: expectedType, ctx: &ctx)
            return (optExpr, optType, nil)
        }
        guard let (binding, depth) = ctx.program.env.lookupVariableWithDepth(varName) else {
            throw LilaCompileError.undefinedVariable(varName)
        }
        if binding.isAutoBorrowedReadOnlyParam {
            throw LilaCompileError.pointerError(
                "cannot take read-only borrowed parameter '\(varName)'; declare 'take \(varName)' in the parameter list to consume it"
            )
        }
        if let collector = ctx.callable.adaptsCollector,
           !ctx.callable.isCheckingAdaptsDefaultExpression,
           !binding.isTakeParam,
           depth == ctx.callable.paramScopeDepth,
           let idx = ctx.callable.params.firstIndex(where: { $0.name == varName }) {
            collector.recordMutatedParam(idx)
        }
        // §2.3 Optional<T> precedence:
        // - Mutable Optional<T> place (var opt, mut Optional<T>, global var) -> destructive extraction (stays Live)
        // - Immutable let opt or take parameter of type Optional<T> -> whole-value move (becomes Moved)
        let isMutLocalOpt: Bool
        if case .pointer(let pk, let pt) = binding.type, pk.isLocal && pk.isMutable,
           optionalNonCopyableEscapablePayload(pt, ctx: ctx) != nil {
            isMutLocalOpt = true
        } else {
            isMutLocalOpt = false
        }
        let isOptionalWholeVarExtract = binding.isMutable && !binding.isTakeParam
            && optionalNonCopyableEscapablePayload(binding.type, ctx: ctx) != nil
        if isMutLocalOpt || isOptionalWholeVarExtract {
            let (optExpr, optType) = try checkOptionalTake(targetExpr: inner, expectedType: expectedType, ctx: &ctx)
            return (optExpr, optType, nil)
        }
        try checkWhereCaptureAllowed(name: varName, depth: depth, ctx: ctx)
        ctx.program.strictness.markVariableRead(scopeDepth: depth, name: varName)
        if ctx.callable.isInStructDeinit, depth == ctx.callable.structDeinitFieldScopeDepth, ctx.callable.structDeinitFields.contains(varName) {
            throw LilaCompileError.pointerError("cannot move field '\(varName)' of 'self' inside 'deinit'; only destructive 'take self.slot' on mutable 'Optional<T>' fields is allowed")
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
            if ctx.isCheckingUnboxedClosureBody && ctx.closureTakeableCaptureNames.contains(varName) {
                ctx.closureConsumedCaptureNames.insert(varName)
            } else if ctx.closureCopyCaptureNames.contains(varName) {
                throw LilaCompileError.closureError(
                    "cannot move copy-captured variable '\(varName)' with 'take'; use '[take \(varName)]' (for non-copyable values) or '[var \(varName)]'"
                )
            } else {
                throw LilaCompileError.closureError(
                    "'\(varName)' is captured by the closure and cannot be given away inside it, because the closure may be called more than once"
                )
            }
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
        if depth == 0 {
            throw LilaCompileError.pointerError(
                "whole-value 'take' is forbidden on global variable '\(varName)'; wrap it in 'var \(varName): Optional<T>' for destructive extraction"
            )
        }
        try checkVariableAccessEffects(name: varName, depth: depth, binding: binding, access: .readWrite, ctx: &ctx)
        if ctx.callable.isPure && hasExternalMutableProvenance(.variable(varName), ctx: ctx) {
            throw LilaCompileError.pureViolation(
                reason: "pure function cannot transfer external value '\(varName)' via 'take'"
            )
        }
        let isMonoCopyCheck = ctx.callable.isCheckingMonomorphizedCopy || ctx.callable.isDeferredComptimeTemplateSpecialization
        if case .pointer(let kind, _) = binding.type {
            if kind.isLocal {
                if kind.isMutable, case .pointer(.single, _) = binding.type.pointeeType {
                    throw LilaCompileError.pointerError(
                        "'take' cannot extract from '\(binding.type.descriptionName)'; wrap the slot in 'Optional<single ... ptr ...>' instead"
                    )
                }
                throw LilaCompileError.pointerError("local borrow '\(varName)' cannot escape via 'take'"
                )
            }
            if !kind.isSingle {
                if isMonoCopyCheck && !isNonCopyable(binding.type, ctx: ctx) {
                    return (.variable(varName), binding.type, nil)
                }
                throw LilaCompileError.pointerError("'take' requires a 'single (const | mut) ptr' or whole non-copyable value, found '\(binding.type.descriptionName)'"
                )
            }
        } else if containsAbstractTypeParam(binding.type, ctx: ctx) {
            // §2.2: Inside generic bodies on unconstrained <T> (including composites like `Optional<T>`),
            // `take` is always valid and uniformly marks the binding Moved parametrically; in Copyable
            // monomorphization it lowers to a copy and leaves the source Live.
        } else if !isNonCopyable(binding.type, ctx: ctx) {
            // §2.2: Concrete Copyable `take` is allowed when targeting a generic `take` param or `take fn`.
            // Caller (`checkTakeValueArgument` / consuming method check) validates target position.
            if isMonoCopyCheck || expectedType.map({ isAbstractType($0, ctx: ctx) }) == true {
                return (.variable(varName), binding.type, nil)
            }
            throw LilaCompileError.pointerError(
                "'take' applies only to non-copyable values, generic type parameters, or mutable 'Optional<T>' places, found copyable type '\(binding.type.descriptionName)'"
            )
        }
        if !isMonoCopyCheck || isNonCopyable(binding.type, ctx: ctx) {
            ctx.flow.markMoved(varKey)
        }
        let origin = ctx.flow.isolatedVariables[varKey] ?? binding.isolationOrigin
        ctx.lastExprInvocationOrigin = binding.invocationOrigin
        ctx.lastExprContainsLocalAccess = binding.containsLocalAccess
        ctx.lastExprIsAbstractComptimeInvocation = binding.isAbstractComptimeInvocation
        ctx.lastExprDerivedThroughLink = binding.derivedThroughLink || (binding.type.pointerKind?.isLink == true)
        if !binding.localProvenance.isEmpty {
            ctx.lastExprProvenance = binding.localProvenance
        } else if containsLocalType(binding.type, ctx: ctx),
                  (depth == ctx.callable.paramScopeDepth || binding.localOrigin != nil) {
            let mode: BorrowLockMode = (binding.isMutable && isLocalCompositeType(binding.type, env: ctx.program.env))
                || containsMutableLocal(binding.type, ctx: ctx)
                ? .exclusive
                : .read
            ctx.lastExprProvenance = TwoComponentProvenance(
                inherited: [ProvenanceRoot(path: AccessPath(rootScopeDepth: depth, rootName: varName, fields: []), mode: mode)]
            )
        } else {
            ctx.lastExprProvenance = .empty
        }
        let takeRes: (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) = (.take(.variable(varName)), binding.type, origin)
        return try maybeBoxForExpectedErasedInvocation(
            takeRes,
            expectedType: expectedType,
            isAddressableWithoutTake: false,
            ctx: &ctx
        )
    }

    private static func maybeBoxForExpectedErasedInvocation(
        _ result: (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?),
        expectedType: LilaType?,
        isAddressableWithoutTake: Bool,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        guard let exp = expectedType else { return result }
        if case .function(let fnParams, _, let fnEff) = result.type,
           case .pointer(let ptrKind, .erasedClosure(let expParams, let expRet, let expEff)) = exp,
           ptrKind == .single(isMutable: false) || ptrKind == .local(isMutable: false) {
            let targetFn = LilaType.function(params: expParams, returnType: expRet, effects: expEff)
            guard isTypeAssignable(result.type, to: targetFn) else {
                throw LilaCompileError.typeMismatch(expected: exp.descriptionName, actual: result.type.descriptionName)
            }
            if fnParams.count != expParams.count {
                throw LilaCompileError.argumentCountMismatch(expected: expParams.count, actual: fnParams.count)
            }
            let forwardParams = expParams.enumerated().map { idx, p in
                LilaParam(name: "_p\(idx)", type: p.type, isTake: p.isTake)
            }
            let callArgs = forwardParams.map { p in
                LilaCallArg(expr: p.isTake ? .take(.variable(p.name)) : .variable(p.name))
            }
            let callExpr: LilaExpr
            let captures: [LilaLoweredCapture]
            if case .functionRef(let canonical) = result.expr {
                callExpr = .call(name: canonical, args: callArgs)
                captures = []
            } else {
                callExpr = .callValue(callee: .variable("__boxed_fn"), args: callArgs)
                captures = [LilaLoweredCapture(name: "__boxed_fn", type: ctx.program.env.eraseToRuntimeType(result.type), initExpr: result.expr, isOwnedMove: false)]
            }
            let body: [LilaStmt] = (expRet == .void) ? [.expr(callExpr)] : [.returnStmt(callExpr)]
            let synthName = ctx.freshSyntheticName(for: "__boxed_fn")
            let (boxedExpr, boxedType) = ClosureLifter.buildLoweredClosure(
                name: synthName,
                effects: fnEff,
                captures: captures,
                params: forwardParams,
                returnType: expRet,
                body: body,
                capturesLocalPtr: ptrKind == .local(isMutable: false),
                capturesSinglePtr: ptrKind == .single(isMutable: false),
                explicitPointerKind: ptrKind,
                env: ctx.program.env
            )
            return (boxedExpr, boxedType, nil)
        }
        guard let info = unboxedCallableInfo(for: result.type, env: ctx.program.env) else {
            return result
        }

        // Case 1: expected `single const ptr Invocation<R>`
        if case .pointer(.single(isMutable: false), .invocation(let ret, let eff)) = exp {
            if isAddressableWithoutTake && isNonCopyable(result.type, ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "boxing non-copyable callable '\(formatUserCallableType(result.type, env: ctx.program.env))' into 'single const ptr Invocation<\(ret.descriptionName)>' requires 'take'"
                )
            }
            return try boxUnboxedCallableIntoErasedInvocation(
                loweredJob: result.expr,
                jobType: result.type,
                jobIsLocal: ctx.lastExprContainsLocalAccess,
                expectedRet: ret,
                expectedEffects: eff,
                ctx: &ctx
            )
        }
        if case .invocation(let ret, let eff) = exp {
            if isAddressableWithoutTake && isNonCopyable(result.type, ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "boxing non-copyable callable '\(formatUserCallableType(result.type, env: ctx.program.env))' into 'single const ptr Invocation<\(ret.descriptionName)>' requires 'take'"
                )
            }
            return try boxUnboxedCallableIntoErasedInvocation(
                loweredJob: result.expr,
                jobType: result.type,
                jobIsLocal: ctx.lastExprContainsLocalAccess,
                expectedRet: ret,
                expectedEffects: eff,
                ctx: &ctx
            )
        }

        // Case 2: expected `single const ptr (P...) -> R` (explicit boxing of read-only Callable only)
        if case .pointer(.single(isMutable: false), .erasedClosure(let expParams, let expRet, let expEff)) = exp {
            if info.tier != .call {
                throw LilaCompileError.closureError(
                    "cannot box '\(info.tier.displayName)' closure into 'single const ptr \(LilaType.erasedClosure(params: expParams, returnType: expRet, effects: expEff).descriptionName)'; only read-only 'Callable' values can be boxed into erased function types (use 'single const ptr Invocation<R>' for one-shot erasure)"
                )
            }
            if containsLocalType(result.type, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
                throw LilaCompileError.pointerError(
                    "local callable '\(formatUserCallableType(result.type, env: ctx.program.env))' cannot be boxed into '\(exp.descriptionName)'"
                )
            }
            if let syncHit = containsSyncPtr(result.type, ctx: ctx) {
                throw LilaCompileError.closureError(
                    "sync-capturing callable ('\(syncHit)') cannot be boxed into '\(exp.descriptionName)'"
                )
            }
            if isAddressableWithoutTake && isNonCopyable(result.type, ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "boxing non-copyable callable '\(formatUserCallableType(result.type, env: ctx.program.env))' into '\(exp.descriptionName)' requires 'take'"
                )
            }
            if let st = try? lookupCheckedStruct(for: result.type, ctx: &ctx) {
                try validateErasedBoxDeinitCeiling(
                    fieldTypes: st.fields.map(\.type),
                    boxEffects: expEff,
                    boxDesc: exp.descriptionName,
                    ctx: ctx
                )
            }
            if info.params.count != expParams.count {
                throw LilaCompileError.argumentCountMismatch(expected: expParams.count, actual: info.params.count)
            }
            let forwardParams = expParams.enumerated().map { idx, p in
                LilaParam(name: "_p\(idx)", type: p.type, isTake: p.isTake)
            }
            let callArgs = forwardParams.enumerated().map { idx, p in
                LilaCallArg(expr: p.isTake ? .take(.variable(p.name)) : .variable(p.name))
            }
            let callArgsWithSelf: [LilaCallArg] = info.takesSelf
                ? [LilaCallArg(expr: .variable("__boxed_cb"))] + callArgs
                : callArgs
            let callExpr: LilaExpr = .call(name: info.callTargetCanonicalName, args: callArgsWithSelf)
            let body: [LilaStmt] = (expRet == .void) ? [.expr(callExpr)] : [.returnStmt(callExpr)]
            let captures: [LilaLoweredCapture] = info.takesSelf
                ? [LilaLoweredCapture(name: "__boxed_cb", type: ctx.program.env.eraseToRuntimeType(result.type), initExpr: result.expr, isOwnedMove: isNonCopyable(result.type, ctx: ctx))]
                : []
            let synthName = ctx.freshSyntheticName(for: "__boxed_closure")
            let (boxedExpr, boxedType) = ClosureLifter.buildLoweredClosure(
                name: synthName,
                effects: info.effects,
                captures: captures,
                params: forwardParams,
                returnType: expRet,
                body: body,
                capturesLocalPtr: false,
                capturesSinglePtr: true,
                explicitPointerKind: .single(isMutable: false),
                env: ctx.program.env
            )
            return (boxedExpr, boxedType, nil)
        }

        // Case 3: expected plain `(P...) -> R` (only non-capturing 0-capture Callables allowed)
        if case .function = exp {
            if info.takesSelf {
                throw LilaCompileError.closureError(
                    "capturing closure '\(formatUserCallableType(result.type, env: ctx.program.env))' cannot be converted to plain function pointer '\(exp.descriptionName)'; use a generic 'Callable'/'CallableMut'/'CallableOnce' bound or explicit 'single const ptr (...)' / 'view (...)'"
                )
            }
            let fnType = LilaType.function(params: info.params, returnType: info.returnType, effects: info.effects)
            return (.functionRef(info.callTargetCanonicalName), fnType, nil)
        }

        return result
    }

    private static func checkTryExpr(
        inner: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        guard !ctx.callable.isInComptimeBlockOrExpr, let rawRetType = ctx.callable.returnType else {
            throw LilaCompileError.tryOutsideResultFunction(enclosingReturnType: nil)
        }
        guard case .generic("Result", let retArgs) = rawRetType, retArgs.count == 2 else {
            throw LilaCompileError.tryOutsideResultFunction(enclosingReturnType: rawRetType.descriptionName)
        }
        ctx.program.strictness.recordTryExpr(level: ctx.callable.strictness, suppress: ctx.callable.isCheckingMonomorphizedCopy)
        if case .take(let takenInner) = inner {
            ctx.program.strictness.consumeResultValueIfVariable(takenInner, env: ctx.program.env)
        } else {
            ctx.program.strictness.consumeResultValueIfVariable(inner, env: ctx.program.env)
        }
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
        let enclosingT = retArgs[0]
        if containsLocalType(actualT, ctx: ctx)
            || containsLocalType(actualE, ctx: ctx)
            || containsLocalType(enclosingT, ctx: ctx)
            || containsLocalType(enclosingE, ctx: ctx) {
            throw LilaCompileError.pointerError(
                "cannot use 'try' on 'Result' with local type '\(innerType.descriptionName)'; use 'match' instead"
            )
        }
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
            throw LilaCompileError.pointerError("cannot copy non-copyable value of type '\(innerType.descriptionName)' in 'try'; use 'try (take ...)'"
            )
        }
        recordVariableEscape(inner, type: actualT, context: "'try' expression", ctx: &ctx)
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
    }

    private static func checkArithmeticBinaryExpr(
        op: LilaBinaryOp,
        lhsExpr: LilaExpr,
        rhsExpr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let (lExpr, lType, lIso, rExpr, rType, rIso) = try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: expectedType, ctx: &ctx)
        if let custom = try resolveCustomBinaryExpr(
            op: LilaOperatorSymbol(binaryOp: op),
            rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
            rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
            ctx: &ctx
        ) {
            return custom
        }
        let effLType = unwrapLocalPrimitiveBorrow(lType, ctx: ctx)
        let effRType = unwrapLocalPrimitiveBorrow(rType, ctx: ctx)
        guard isNumericOrAbstractNumeric(effLType, ctx: ctx) && isNumericOrAbstractNumeric(effRType, ctx: ctx) else {
            if !isNumericOrAbstractNumeric(effLType, ctx: ctx) {
                throw LilaCompileError.typeMismatch(expected: "numeric", actual: lType.descriptionName)
            } else {
                throw LilaCompileError.typeMismatch(expected: effLType.descriptionName, actual: rType.descriptionName)
            }
        }
        guard effLType == effRType else {
            throw LilaCompileError.mixedTypeArithmetic(
                op: op.symbol,
                lhs: effLType.descriptionName,
                rhs: effRType.descriptionName
            )
        }
        return (.binary(op: op, lhs: lExpr, rhs: rExpr), effLType, nil)
    }

    private static func checkDivideBinaryExpr(
        lhsExpr: LilaExpr,
        rhsExpr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let (lExpr, lType, lIso, rExpr, rType, rIso) = try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: expectedType, ctx: &ctx)
        if let custom = try resolveCustomBinaryExpr(
            op: .divide,
            rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
            rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
            ctx: &ctx
        ) {
            return custom
        }
        let effLType = unwrapLocalPrimitiveBorrow(lType, ctx: ctx)
        let effRType = unwrapLocalPrimitiveBorrow(rType, ctx: ctx)
        let lIsFloat = isFloatOrAbstractFloat(effLType, ctx: ctx)
        let rIsFloat = isFloatOrAbstractFloat(effRType, ctx: ctx)
        if lIsFloat && rIsFloat {
            guard effLType == effRType else {
                throw LilaCompileError.mixedTypeArithmetic(
                    op: "/",
                    lhs: effLType.descriptionName,
                    rhs: effRType.descriptionName
                )
            }
            return (.binary(op: .divide, lhs: lExpr, rhs: rExpr), effLType, nil)
        }
        let lIsInt = isIntegerOrAbstractInteger(effLType, ctx: ctx)
        let rIsInt = isIntegerOrAbstractInteger(effRType, ctx: ctx)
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
    }

    private static func checkIntegerDivModBinaryExpr(
        op: LilaBinaryOp,
        lhsExpr: LilaExpr,
        rhsExpr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let (lExpr, lType, lIso, rExpr, rType, rIso) = try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: expectedType, ctx: &ctx)
        if let custom = try resolveCustomBinaryExpr(
            op: LilaOperatorSymbol(binaryOp: op),
            rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
            rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
            ctx: &ctx
        ) {
            return custom
        }
        let effLType = unwrapLocalPrimitiveBorrow(lType, ctx: ctx)
        let effRType = unwrapLocalPrimitiveBorrow(rType, ctx: ctx)
        let lIsInt = isIntegerOrAbstractInteger(effLType, ctx: ctx)
        let rIsInt = isIntegerOrAbstractInteger(effRType, ctx: ctx)
        guard lIsInt && rIsInt else {
            let lIsFloat = isFloatOrAbstractFloat(effLType, ctx: ctx)
            let rIsFloat = isFloatOrAbstractFloat(effRType, ctx: ctx)
            if op == .intDivide && lIsFloat && rIsFloat {
                throw LilaCompileError.invalidOperatorOperands(
                    "The 'div' operator requires integer operands (both operands are floating-point: '\(lType.descriptionName)' and '\(rType.descriptionName)'). For floating-point division, use '/'."
                )
            }
            if effLType == effRType && isAbstractType(effLType, ctx: ctx) {
                throw LilaCompileError.invalidOperatorOperands(
                    "The '\(op.symbol)' operator requires integer operands (type '\(effLType.descriptionName)' is not constrained to 'Integer')."
                )
            }
            let hint = (op == .intDivide && (lIsFloat || rIsFloat)) ? " For floating-point division, use '/'." : ""
            throw LilaCompileError.invalidOperatorOperands(
                "The '\(op.symbol)' operator requires integer operands (left operand is '\(lType.descriptionName)', right operand is '\(rType.descriptionName)').\(hint)"
            )
        }
        guard effLType == effRType else {
            throw LilaCompileError.mixedTypeArithmetic(
                op: op.symbol,
                lhs: effLType.descriptionName,
                rhs: effRType.descriptionName
            )
        }
        return (.binary(op: op, lhs: lExpr, rhs: rExpr), effLType, nil)
    }

    private static func checkBitwiseBinaryExpr(
        op: LilaBinaryOp,
        lhsExpr: LilaExpr,
        rhsExpr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let (lExpr, lType, lIso, rExpr, rType, rIso) = try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: expectedType, ctx: &ctx)
        if let custom = try resolveCustomBinaryExpr(
            op: LilaOperatorSymbol(binaryOp: op),
            rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
            rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
            ctx: &ctx
        ) {
            return custom
        }
        let effLType = unwrapLocalPrimitiveBorrow(lType, ctx: ctx)
        let effRType = unwrapLocalPrimitiveBorrow(rType, ctx: ctx)
        let lIsInt = isIntegerOrAbstractInteger(effLType, ctx: ctx)
        let rIsInt = isIntegerOrAbstractInteger(effRType, ctx: ctx)
        guard lIsInt && rIsInt else {
            if effLType == .bool || effRType == .bool {
                let boolAlt: String
                if op == .bitAnd { boolAlt = " For Boolean logic, use 'and'." }
                else if op == .bitOr { boolAlt = " For Boolean logic, use 'or'." }
                else if op == .bitXor { boolAlt = " For Boolean logic, use 'xor'." }
                else { boolAlt = "" }
                throw LilaCompileError.invalidOperatorOperands(
                    "The '\(op.symbol)' operator requires integer operands (left operand is '\(lType.descriptionName)', right operand is '\(rType.descriptionName)').\(boolAlt)"
                )
            }
            if effLType == effRType && isAbstractType(effLType, ctx: ctx) {
                throw LilaCompileError.invalidOperatorOperands(
                    "The '\(op.symbol)' operator requires integer operands (type '\(effLType.descriptionName)' is not constrained to 'Integer')."
                )
            }
            throw LilaCompileError.invalidOperatorOperands(
                "The '\(op.symbol)' operator requires integer operands (left operand is '\(lType.descriptionName)', right operand is '\(rType.descriptionName)')."
            )
        }
        guard effLType == effRType else {
            throw LilaCompileError.mixedTypeArithmetic(
                op: op.symbol,
                lhs: effLType.descriptionName,
                rhs: effRType.descriptionName
            )
        }
        return (.binary(op: op, lhs: lExpr, rhs: rExpr), effLType, nil)
    }

    private static func checkConcatBinaryExpr(
        lhsExpr: LilaExpr,
        rhsExpr: LilaExpr,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let (lExpr, lType, lIso) = try checkExprFull(lhsExpr, expectedType: nil, ctx: &ctx)
        let (rExpr, rType, rIso) = try checkExprFull(rhsExpr, expectedType: nil, ctx: &ctx)
        if let custom = try resolveCustomBinaryExpr(
            op: .concat,
            rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
            rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
            ctx: &ctx
        ) {
            return custom
        }
        guard unwrapLocalPrimitiveBorrow(lType, ctx: ctx) == .string else {
            throw LilaCompileError.typeMismatch(expected: "String", actual: lType.descriptionName)
        }
        guard unwrapLocalPrimitiveBorrow(rType, ctx: ctx) == .string else {
            throw LilaCompileError.typeMismatch(expected: "String", actual: rType.descriptionName)
        }
        return (.binary(op: .concat, lhs: lExpr, rhs: rExpr), .string, nil)
    }

    private static func checkEqualityBinaryExpr(
        op: LilaBinaryOp,
        lhsExpr: LilaExpr,
        rhsExpr: LilaExpr,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let (lExpr, lType, lIso, rExpr, rType, rIso) = try checkEqualityPairFull(lhsExpr, rhsExpr, ctx: &ctx)
        if let custom = try resolveCustomBinaryExpr(
            op: LilaOperatorSymbol(binaryOp: op),
            rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
            rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
            ctx: &ctx
        ) {
            return custom
        }
        guard lType != .void && ctx.program.env.eraseToRuntimeType(lType) != .void else {
            throw LilaCompileError.typeMismatch(expected: "non-Void value", actual: "Void")
        }
        let allowReflectTypeEq = ctx.callable.isInComptimeContext && lType == .reflectDescriptor(.typeInfo)
        if !allowReflectTypeEq && isMoveSliceType(lType) {
            throw LilaCompileError.typeMismatch(
                expected: "comparable value (MoveSlice equality is not supported)",
                actual: lType.descriptionName
            )
        }
        if !allowReflectTypeEq && containsChannelEndpointType(
            lType,
            env: ctx.program.env,
            activeTypeParams: ctx.callable.activeTypeParams
        ) {
            throw LilaCompileError.typeMismatch(
                expected: "comparable value (channel endpoint equality is not supported)",
                actual: lType.descriptionName
            )
        }
        if !allowReflectTypeEq && (containsFunctionType(lType, env: ctx.program.env) || containsComptimeOnlyType(lType)) {
            let displayType: String
            if let info = unboxedCallableInfo(for: lType, env: ctx.program.env) {
                displayType = LilaType.function(
                    params: info.params,
                    returnType: info.returnType,
                    effects: info.effects
                ).descriptionName
            } else {
                displayType = lType.descriptionName
            }
            throw LilaCompileError.typeMismatch(expected: "comparable value (function equality is not supported)", actual: displayType)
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
        if containsNonComparableLinkType(lType, env: ctx.program.env, activeTypeParams: ctx.callable.activeTypeParams) {
            throw LilaCompileError.isolationError(
                "built-in equality operator '\(op.symbol)' is not supported for 'link'-bearing type '\(lType.descriptionName)'"
            )
        }
        if containsLocalType(lType, ctx: ctx) && isNonCopyable(lType, ctx: ctx) {
            throw LilaCompileError.pointerError(
                "equality operator '\(op.symbol)' is not supported for non-copyable local type '\(lType.descriptionName)'"
            )
        }
        if case .tuple = lType, isNonCopyable(lType, ctx: ctx) {
            throw LilaCompileError.pointerError(
                "equality operator '\(op.symbol)' is not supported for non-copyable tuple type '\(lType.descriptionName)'"
            )
        }
        let effLType = unwrapLocalPrimitiveBorrow(lType, ctx: ctx)
        let effRType = unwrapLocalPrimitiveBorrow(rType, ctx: ctx)
        if effLType != lType || effRType != rType {
            guard effLType == effRType else {
                throw LilaCompileError.typeMismatch(expected: effLType.descriptionName, actual: effRType.descriptionName)
            }
            return (.binary(op: op, lhs: lExpr, rhs: rExpr), .bool, nil)
        }
        guard lType == rType else {
            throw LilaCompileError.typeMismatch(expected: lType.descriptionName, actual: rType.descriptionName)
        }
        return (.binary(op: op, lhs: lExpr, rhs: rExpr), .bool, nil)
    }

    private static func checkComparisonBinaryExpr(
        op: LilaBinaryOp,
        lhsExpr: LilaExpr,
        rhsExpr: LilaExpr,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let (lExpr, lType, lIso, rExpr, rType, rIso) = try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: nil, ctx: &ctx)
        if let custom = try resolveCustomBinaryExpr(
            op: LilaOperatorSymbol(binaryOp: op),
            rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
            rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
            ctx: &ctx
        ) {
            return custom
        }
        let effLType = unwrapLocalPrimitiveBorrow(lType, ctx: ctx)
        let effRType = unwrapLocalPrimitiveBorrow(rType, ctx: ctx)
        guard isNumericOrAbstractNumeric(effLType, ctx: ctx) else {
            throw LilaCompileError.typeMismatch(expected: "numeric", actual: lType.descriptionName)
        }
        guard effLType == effRType else {
            throw LilaCompileError.typeMismatch(expected: effLType.descriptionName, actual: rType.descriptionName)
        }
        return (.binary(op: op, lhs: lExpr, rhs: rExpr), .bool, nil)
    }

    private static func checkLogicalBinaryExpr(
        op: LilaBinaryOp,
        lhsExpr: LilaExpr,
        rhsExpr: LilaExpr,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let (lExpr, lType) = try checkExpr(lhsExpr, expectedType: .bool, ctx: &ctx)
        let effLType = unwrapLocalPrimitiveBorrow(lType, ctx: ctx)
        if !isBoolOrAbstractBool(effLType, ctx: ctx) {
            if isIntegerOrAbstractInteger(effLType, ctx: ctx) {
                throw LilaCompileError.invalidOperatorOperands(
                    "The '\(op.symbol)' operator requires 'Bool' operands (found '\(lType.descriptionName)'). For bitwise operations on integers, use 'bitAnd', 'bitOr', or 'bitXor'."
                )
            }
            throw LilaCompileError.typeMismatch(expected: "Bool", actual: lType.descriptionName)
        }
        let rExpr: LilaExpr
        let rType: LilaType
        if op == .logicalAnd || op == .logicalOr {
            let savedCondCtx = ctx.readOnlyConditionContext
            if savedCondCtx == nil {
                ctx.readOnlyConditionContext = (op == .logicalAnd) ? .shortCircuitAndRHS : .shortCircuitOrRHS
            }
            defer { ctx.readOnlyConditionContext = savedCondCtx }
            (rExpr, rType) = try checkExpr(rhsExpr, expectedType: .bool, ctx: &ctx)
        } else {
            (rExpr, rType) = try checkExpr(rhsExpr, expectedType: .bool, ctx: &ctx)
        }
        let effRType = unwrapLocalPrimitiveBorrow(rType, ctx: ctx)
        if !isBoolOrAbstractBool(effRType, ctx: ctx) {
            if isIntegerOrAbstractInteger(effRType, ctx: ctx) {
                throw LilaCompileError.invalidOperatorOperands(
                    "The '\(op.symbol)' operator requires 'Bool' operands (found '\(rType.descriptionName)'). For bitwise operations on integers, use 'bitAnd', 'bitOr', or 'bitXor'."
                )
            }
            throw LilaCompileError.typeMismatch(expected: "Bool", actual: rType.descriptionName)
        }
        return (.binary(op: op, lhs: lExpr, rhs: rExpr), .bool, nil)
    }

    private static func checkBinaryExpr(
        op: LilaBinaryOp,
        lhsExpr: LilaExpr,
        rhsExpr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        switch op {
        case .add, .subtract, .multiply:
            return try checkArithmeticBinaryExpr(op: op, lhsExpr: lhsExpr, rhsExpr: rhsExpr, expectedType: expectedType, ctx: &ctx)

        case .divide:
            return try checkDivideBinaryExpr(lhsExpr: lhsExpr, rhsExpr: rhsExpr, expectedType: expectedType, ctx: &ctx)

        case .intDivide, .intModulo:
            return try checkIntegerDivModBinaryExpr(op: op, lhsExpr: lhsExpr, rhsExpr: rhsExpr, expectedType: expectedType, ctx: &ctx)

        case .bitAnd, .bitOr, .bitXor, .shl, .shr:
            return try checkBitwiseBinaryExpr(op: op, lhsExpr: lhsExpr, rhsExpr: rhsExpr, expectedType: expectedType, ctx: &ctx)

        case .concat:
            return try checkConcatBinaryExpr(lhsExpr: lhsExpr, rhsExpr: rhsExpr, ctx: &ctx)

        case .equal, .notEqual:
            return try checkEqualityBinaryExpr(op: op, lhsExpr: lhsExpr, rhsExpr: rhsExpr, ctx: &ctx)

        case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
            return try checkComparisonBinaryExpr(op: op, lhsExpr: lhsExpr, rhsExpr: rhsExpr, ctx: &ctx)

        case .logicalAnd, .logicalOr, .logicalXor:
            return try checkLogicalBinaryExpr(op: op, lhsExpr: lhsExpr, rhsExpr: rhsExpr, ctx: &ctx)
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
