// ParallelChecking.swift
//
// Type checking for the compiler-private `__parallel*` stdlib intrinsics used by
// `std.parallel` (Core `offload`/`collect` and Layers 1 & 2).

import Foundation

extension LilaTypeChecker {
    static func requireStdParallelModuleIntrinsic(_ name: String, ctx: CheckContext) throws {
        guard ctx.callable.isInsideStdlib else {
            throw LilaCompileError.intrinsicRestrictedToStdlib(name)
        }
        if !ctx.callable.isInsideStdParallelModule {
            throw LilaCompileError.undefinedFunction(name)
        }
    }

    private static func isSliceType(_ type: LilaType, elementType: LilaType, mutable: Bool) -> Bool {
        let baseName = mutable ? LilaStdlibNames.mutSlice : LilaStdlibNames.slice
        let unwrapped: LilaType
        switch type {
        case .localComposite(let inner), .pointer(.local(isMutable: _), let inner):
            unwrapped = inner
        default:
            unwrapped = type
        }
        switch unwrapped {
        case .generic(let base, let args):
            return base == baseName && args.count == 1 && args[0] == elementType
        case .custom(let name):
            let expected = mangleType(.generic(name: baseName, args: [elementType]))
            return name == expected
        default:
            return false
        }
    }

    private static func checkParallelMutArray(
        _ raw: LilaCallArg,
        elementType: LilaType,
        ctx: inout CheckContext
    ) throws -> LilaExpr {
        let expectedArr: LilaType = .generic(name: LilaStdlibNames.array, args: [elementType])
        let param = LilaParam(name: "dst", type: .pointer(.local(isMutable: true), expectedArr))
        let lowered = try checkPointerAwareCallArguments(
            [raw],
            params: [param],
            calleeEffects: .contained,
            ctx: &ctx
        )
        let expr = lowered[0].expr
        if lowered[0].marker == .mut {
            if case .mutBorrow = expr {
                return expr
            }
            return .mutBorrow(expr)
        }
        return expr
    }

    private static func checkParallelMutSlice(
        _ raw: LilaCallArg,
        elementType: LilaType,
        ctx: inout CheckContext
    ) throws -> LilaExpr {
        let expectedSlice: LilaType = .generic(name: LilaStdlibNames.mutSlice, args: [elementType])
        let param = LilaParam(name: "data", type: .pointer(.local(isMutable: true), expectedSlice))
        let lowered = try checkPointerAwareCallArguments(
            [raw],
            params: [param],
            calleeEffects: .contained,
            ctx: &ctx
        )
        let expr = lowered[0].expr
        if lowered[0].marker == .mut {
            if case .mutBorrow = expr {
                return expr
            }
            return .mutBorrow(expr)
        }
        return expr
    }

    private static func checkParallelReadSlice(
        _ raw: LilaCallArg,
        elementType: LilaType,
        ctx: inout CheckContext
    ) throws -> LilaExpr {
        let expectedSlice: LilaType = .generic(name: LilaStdlibNames.slice, args: [elementType])
        let (expr, actualType, _) = try checkExprFull(raw.expr, expectedType: expectedSlice, ctx: &ctx)
        guard isSliceType(actualType, elementType: elementType, mutable: false) else {
            throw LilaCompileError.typeMismatch(
                expected: "local Slice<\(elementType.descriptionName)>",
                actual: actualType.descriptionName
            )
        }
        return expr
    }

    private static func checkParallelCallback(
        _ raw: LilaCallArg,
        expected: LilaType,
        ctx: inout CheckContext
    ) throws -> LilaExpr {
        let (expr, actualType) = try checkExpr(raw.expr, expectedType: expected, ctx: &ctx)
        guard isTypeAssignable(actualType, to: expected) else {
            throw LilaCompileError.typeMismatch(
                expected: expected.descriptionName,
                actual: actualType.descriptionName
            )
        }
        return expr
    }

    private static func checkParallelParts(
        _ raw: LilaCallArg,
        ctx: inout CheckContext
    ) throws -> LilaExpr {
        let (expr, actualType) = try checkExpr(raw.expr, expectedType: .int64, ctx: &ctx)
        guard actualType == .int64 else {
            throw LilaCompileError.typeMismatch(expected: "Int", actual: actualType.descriptionName)
        }
        return expr
    }

    private static func checkParallelPendingHandle(
        _ raw: LilaCallArg,
        ctx: inout CheckContext
    ) throws -> LilaExpr {
        let (expr, type) = try checkExpr(raw.expr, expectedType: .pendingHandle, ctx: &ctx)
        guard type == .pendingHandle else {
            throw LilaCompileError.typeMismatch(expected: "__PendingHandle", actual: type.descriptionName)
        }
        return expr
    }

    private static func checkParallelInvocationArg(
        _ raw: LilaCallArg,
        resultType: LilaType,
        ctx: inout CheckContext
    ) throws -> LilaExpr {
        let expectedInv: LilaType = .invocation(returnType: resultType, effects: .contained)
        let (checkedInv, invType, invIso) = try checkExprFull(raw.expr, expectedType: expectedInv, ctx: &ctx)
        guard case .pointer(_, .invocation(let invRet, let invEff)) = invType else {
            throw LilaCompileError.typeMismatch(
                expected: "single const ptr @sideEffects(Contained) Invocation<\(resultType.descriptionName)>",
                actual: invType.descriptionName
            )
        }
        guard invRet == resultType else {
            throw LilaCompileError.typeMismatch(
                expected: resultType.descriptionName,
                actual: invRet.descriptionName
            )
        }
        guard invEff.isSubset(of: .contained) else {
            throw LilaCompileError.sideEffectNotPermitted(
                operation: "offloading invocation",
                required: invEff.description,
                allowed: LilaEffectSet.contained.description
            )
        }
        let invParam = LilaParam(
            name: "task",
            type: .pointer(.single(isMutable: false), .invocation(returnType: resultType, effects: invEff)),
            isTake: true
        )
        let loweredInv = try checkPointerAwareCallArguments(
            [raw],
            params: [invParam],
            preChecked: [(checkedInv, invType, invIso)],
            calleeEffects: .contained,
            ctx: &ctx
        )
        ctx.lastExprInvocationOrigin = nil
        ctx.lastExprContainsLocalAccess = false
        ctx.lastExprIsAbstractComptimeInvocation = false
        return loweredInv[0].expr
    }

    static func checkParallelIntrinsicCall(
        op: IRParallelIntrinsic,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        try requireStdParallelModuleIntrinsic(op.rawValue, ctx: ctx)
        try requireEffects(.contained, operation: "calling '\(op.rawValue)'", ctx: &ctx)

        func requireTypeArgCount(_ expected: Int) throws -> [LilaType] {
            let ta = explicitTypeArgs ?? []
            guard ta.count == expected else {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: op.rawValue,
                    expected: expected,
                    actual: ta.count
                )
            }
            return ta
        }
        func requireCount(_ expected: Int) throws {
            guard args.count == expected else {
                throw LilaCompileError.argumentCountMismatch(expected: expected, actual: args.count)
            }
        }

        switch op {
        case .parallelOffload, .parallelRunInline:
            let ta = try requireTypeArgCount(1)
            try requireCount(1)
            let invExpr = try checkParallelInvocationArg(args[0], resultType: ta[0], ctx: &ctx)
            return (.intrinsicCall(name: op.rawValue, typeArgs: ta, args: [invExpr]), .pendingHandle)

        case .parallelWait, .parallelRethrow:
            _ = try requireTypeArgCount(0)
            try requireCount(1)
            let h = try checkParallelPendingHandle(args[0], ctx: &ctx)
            return (.intrinsicCall(name: op.rawValue, typeArgs: [], args: [h]), .void)

        case .parallelHasTrap:
            _ = try requireTypeArgCount(0)
            try requireCount(1)
            let h = try checkParallelPendingHandle(args[0], ctx: &ctx)
            return (.intrinsicCall(name: op.rawValue, typeArgs: [], args: [h]), .bool)

        case .parallelTakeResult:
            let ta = try requireTypeArgCount(1)
            try requireCount(1)
            let h = try checkParallelPendingHandle(args[0], ctx: &ctx)
            return (.intrinsicCall(name: op.rawValue, typeArgs: ta, args: [h]), ta[0])

        case .parallelPendingDrop:
            let ta = try requireTypeArgCount(1)
            try requireCount(1)
            let h = try checkParallelPendingHandle(args[0], ctx: &ctx)
            return (.intrinsicCall(name: op.rawValue, typeArgs: ta, args: [h]), .void)

        case .parallelWorkerCount:
            _ = try requireTypeArgCount(0)
            try requireCount(0)
            return (.intrinsicCall(name: op.rawValue, typeArgs: [], args: []), .int64)

        case .parallelArrayTakeAt:
            let ta = try requireTypeArgCount(1)
            try requireCount(2)
            let arrExpr = try checkParallelMutArray(args[0], elementType: ta[0], ctx: &ctx)
            let (idxExpr, idxType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard idxType == .int64 else {
                throw LilaCompileError.typeMismatch(expected: "Int", actual: idxType.descriptionName)
            }
            return (.intrinsicCall(name: op.rawValue, typeArgs: ta, args: [arrExpr, idxExpr]), ta[0])

        case .parallelScopedMapChunks:
            let ta = try requireTypeArgCount(2)
            try requireCount(3)
            let inType = ta[0]
            let outType = ta[1]
            let sliceType: LilaType = .generic(name: LilaStdlibNames.slice, args: [inType])
            let fnType: LilaType = .function(paramTypes: [sliceType], returnType: outType, effects: .contained)
            let dataExpr = try checkParallelReadSlice(args[0], elementType: inType, ctx: &ctx)
            let fnExpr = try checkParallelCallback(args[1], expected: fnType, ctx: &ctx)
            let partsExpr = try checkParallelParts(args[2], ctx: &ctx)
            let outArrType: LilaType = .generic(name: LilaStdlibNames.array, args: [outType])
            try ensureTypeReady(outArrType, ctx: &ctx)
            return (.intrinsicCall(name: op.rawValue, typeArgs: ta, args: [dataExpr, fnExpr, partsExpr]), outArrType)

        case .parallelScopedMapChunksWith:
            let ta = try requireTypeArgCount(3)
            try requireCount(4)
            let inType = ta[0]
            let outType = ta[1]
            let ctxType = ta[2]
            let sliceType: LilaType = .generic(name: LilaStdlibNames.slice, args: [inType])
            let fnType: LilaType = .function(paramTypes: [sliceType, ctxType], returnType: outType, effects: .contained)
            let dataExpr = try checkParallelReadSlice(args[0], elementType: inType, ctx: &ctx)
            let fnExpr = try checkParallelCallback(args[1], expected: fnType, ctx: &ctx)
            let (ctxExpr, actualCtxType) = try checkExpr(args[2].expr, expectedType: ctxType, ctx: &ctx)
            guard isTypeAssignable(actualCtxType, to: ctxType) else {
                throw LilaCompileError.typeMismatch(expected: ctxType.descriptionName, actual: actualCtxType.descriptionName)
            }
            let partsExpr = try checkParallelParts(args[3], ctx: &ctx)
            let outArrType: LilaType = .generic(name: LilaStdlibNames.array, args: [outType])
            try ensureTypeReady(outArrType, ctx: &ctx)
            return (.intrinsicCall(name: op.rawValue, typeArgs: ta, args: [dataExpr, fnExpr, ctxExpr, partsExpr]), outArrType)

        case .parallelScopedForEachChunkMut:
            let ta = try requireTypeArgCount(1)
            try requireCount(3)
            let elemType = ta[0]
            let mutSliceType: LilaType = .pointer(.local(isMutable: true), .generic(name: LilaStdlibNames.mutSlice, args: [elemType]))
            let fnType: LilaType = .function(paramTypes: [mutSliceType], returnType: .void, effects: .contained)
            let dataExpr = try checkParallelMutSlice(args[0], elementType: elemType, ctx: &ctx)
            let fnExpr = try checkParallelCallback(args[1], expected: fnType, ctx: &ctx)
            let partsExpr = try checkParallelParts(args[2], ctx: &ctx)
            return (.intrinsicCall(name: op.rawValue, typeArgs: ta, args: [dataExpr, fnExpr, partsExpr]), .void)

        case .parallelScopedForEachChunkMutWith:
            let ta = try requireTypeArgCount(2)
            try requireCount(4)
            let elemType = ta[0]
            let ctxType = ta[1]
            let mutSliceType: LilaType = .pointer(.local(isMutable: true), .generic(name: LilaStdlibNames.mutSlice, args: [elemType]))
            let fnType: LilaType = .function(paramTypes: [mutSliceType, ctxType], returnType: .void, effects: .contained)
            let dataExpr = try checkParallelMutSlice(args[0], elementType: elemType, ctx: &ctx)
            let fnExpr = try checkParallelCallback(args[1], expected: fnType, ctx: &ctx)
            let (ctxExpr, actualCtxType) = try checkExpr(args[2].expr, expectedType: ctxType, ctx: &ctx)
            guard isTypeAssignable(actualCtxType, to: ctxType) else {
                throw LilaCompileError.typeMismatch(expected: ctxType.descriptionName, actual: actualCtxType.descriptionName)
            }
            let partsExpr = try checkParallelParts(args[3], ctx: &ctx)
            return (.intrinsicCall(name: op.rawValue, typeArgs: ta, args: [dataExpr, fnExpr, ctxExpr, partsExpr]), .void)

        case .parallelScopedMap:
            let ta = try requireTypeArgCount(2)
            try requireCount(3)
            let inType = ta[0]
            let outType = ta[1]
            let viewElem: LilaType = .pointer(.local(isMutable: false), inType)
            let fnType: LilaType = .function(paramTypes: [viewElem], returnType: outType, effects: .contained)
            let dataExpr = try checkParallelReadSlice(args[0], elementType: inType, ctx: &ctx)
            let fnExpr = try checkParallelCallback(args[1], expected: fnType, ctx: &ctx)
            let partsExpr = try checkParallelParts(args[2], ctx: &ctx)
            let outArrType: LilaType = .generic(name: LilaStdlibNames.array, args: [outType])
            try ensureTypeReady(outArrType, ctx: &ctx)
            return (.intrinsicCall(name: op.rawValue, typeArgs: ta, args: [dataExpr, fnExpr, partsExpr]), outArrType)

        case .parallelScopedMapWith:
            let ta = try requireTypeArgCount(3)
            try requireCount(4)
            let inType = ta[0]
            let outType = ta[1]
            let ctxType = ta[2]
            let viewElem: LilaType = .pointer(.local(isMutable: false), inType)
            let fnType: LilaType = .function(paramTypes: [viewElem, ctxType], returnType: outType, effects: .contained)
            let dataExpr = try checkParallelReadSlice(args[0], elementType: inType, ctx: &ctx)
            let fnExpr = try checkParallelCallback(args[1], expected: fnType, ctx: &ctx)
            let (ctxExpr, actualCtxType) = try checkExpr(args[2].expr, expectedType: ctxType, ctx: &ctx)
            guard isTypeAssignable(actualCtxType, to: ctxType) else {
                throw LilaCompileError.typeMismatch(expected: ctxType.descriptionName, actual: actualCtxType.descriptionName)
            }
            let partsExpr = try checkParallelParts(args[3], ctx: &ctx)
            let outArrType: LilaType = .generic(name: LilaStdlibNames.array, args: [outType])
            try ensureTypeReady(outArrType, ctx: &ctx)
            return (.intrinsicCall(name: op.rawValue, typeArgs: ta, args: [dataExpr, fnExpr, ctxExpr, partsExpr]), outArrType)

        case .parallelScopedForEachMut:
            let ta = try requireTypeArgCount(1)
            try requireCount(3)
            let elemType = ta[0]
            let mutElem: LilaType = .pointer(.local(isMutable: true), elemType)
            let fnType: LilaType = .function(paramTypes: [mutElem], returnType: .void, effects: .contained)
            let dataExpr = try checkParallelMutSlice(args[0], elementType: elemType, ctx: &ctx)
            let fnExpr = try checkParallelCallback(args[1], expected: fnType, ctx: &ctx)
            let partsExpr = try checkParallelParts(args[2], ctx: &ctx)
            return (.intrinsicCall(name: op.rawValue, typeArgs: ta, args: [dataExpr, fnExpr, partsExpr]), .void)

        case .parallelScopedForEachMutWith:
            let ta = try requireTypeArgCount(2)
            try requireCount(4)
            let elemType = ta[0]
            let ctxType = ta[1]
            let mutElem: LilaType = .pointer(.local(isMutable: true), elemType)
            let fnType: LilaType = .function(paramTypes: [mutElem, ctxType], returnType: .void, effects: .contained)
            let dataExpr = try checkParallelMutSlice(args[0], elementType: elemType, ctx: &ctx)
            let fnExpr = try checkParallelCallback(args[1], expected: fnType, ctx: &ctx)
            let (ctxExpr, actualCtxType) = try checkExpr(args[2].expr, expectedType: ctxType, ctx: &ctx)
            guard isTypeAssignable(actualCtxType, to: ctxType) else {
                throw LilaCompileError.typeMismatch(expected: ctxType.descriptionName, actual: actualCtxType.descriptionName)
            }
            let partsExpr = try checkParallelParts(args[3], ctx: &ctx)
            return (.intrinsicCall(name: op.rawValue, typeArgs: ta, args: [dataExpr, fnExpr, ctxExpr, partsExpr]), .void)
        }
    }
}
