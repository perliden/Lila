// PipeChecking.swift
//
// Type checking for the compiler-private `__pipe*` stdlib intrinsics used by
// `std.parallel.pipe`.

import Foundation

extension LilaTypeChecker {
    private static func pipeIntrinsicEffects(_ op: IRPipeIntrinsic) -> LilaEffectSet {
        switch op {
        case .pipeControlCreate, .pipeControlCancel, .pipeControlIsCancelled,
             .pipeControlThrowIfTrapped, .pipeControlDrainAborted,
             .pipeControlRegisterChannel, .pipeControlAttachLastReceiverCancel:
            return .channels
        case .pipeRecvAbortable, .pipeRecvAbortablePush:
            return [.channelsRecv, .blocking]
        case .pipeSpawn:
            return .threads
        case .pipeCallSinkGuarded:
            return LilaEffectSet(effects: [.channels, .threads, .blocking])
        case .pipeArrayTakeAt, .pipeOptionalPush:
            return .contained
        }
    }

    static func canAccessPrivateMember(of objName: String, ctx: CheckContext) -> Bool {
        if ctx.callable.objectType == objName {
            return true
        }
        if ctx.callable.isInsideStdlib
            && ctx.callable.isInsideStdParallelPipeModule
            && (objName == LilaStdlibNames.pipeType || objName.hasPrefix("\(LilaStdlibNames.pipeType)__mono<")) {
            return true
        }
        return ctx.callable.isInsideStdlib
            && ctx.callable.isInsideStdParallelModule
            && (objName == LilaStdlibNames.pendingType || objName.hasPrefix("\(LilaStdlibNames.pendingType)__mono<"))
    }

    static func requireStdParallelPipeModuleIntrinsic(_ name: String, ctx: CheckContext) throws {
        guard ctx.callable.isInsideStdlib else {
            throw LilaCompileError.intrinsicRestrictedToStdlib(name)
        }
        if !ctx.callable.isInsideStdParallelPipeModule {
            throw LilaCompileError.undefinedFunction(name)
        }
    }

    private static func isMpmcReceiverPointer(_ type: LilaType, elementType: LilaType) -> Bool {
        guard case .pointer(let kind, let pointee) = type else {
            return false
        }
        switch kind {
        case .single, .local(isMutable: false), .local(isMutable: true):
            break
        case .multiple, .sync:
            return false
        }
        switch pointee {
        case .generic(let base, let args):
            return base == LilaStdlibNames.mpmcReceiver && args.count == 1 && args[0] == elementType
        case .custom(let name):
            let expected = mangleType(.generic(name: LilaStdlibNames.mpmcReceiver, args: [elementType]))
            return name == expected || name.hasPrefix("\(LilaStdlibNames.mpmcReceiver)__mono<")
        default:
            return false
        }
    }

    private static func isOptionalType(_ type: LilaType, elementType: LilaType) -> Bool {
        switch type {
        case .generic(let name, let args):
            return name == "Optional" && args.count == 1 && args[0] == elementType
        case .custom(let name):
            let expected = mangleType(.generic(name: "Optional", args: [elementType]))
            return name == expected
        default:
            return false
        }
    }

    static func checkPipeIntrinsicCall(
        op: IRPipeIntrinsic,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        try requireStdParallelPipeModuleIntrinsic(op.rawValue, ctx: ctx)
        let reqEffects = pipeIntrinsicEffects(op)
        try requireEffects(reqEffects, operation: "calling '\(op.rawValue)'", ctx: &ctx)
        if reqEffects.hasAmbientEffects {
            try requirePureCall(calleeIsPure: false, operation: "'\(op.rawValue)'", ctx: &ctx)
        }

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
        func checkControl(_ index: Int) throws -> LilaExpr {
            let (expr, type) = try checkExpr(args[index].expr, expectedType: .pipeControlHandle, ctx: &ctx)
            guard type == .pipeControlHandle else {
                throw LilaCompileError.typeMismatch(
                    expected: "__PipeControlHandle",
                    actual: type.descriptionName
                )
            }
            return expr
        }
        func checkReceiver(_ index: Int, elementType: LilaType) throws -> LilaExpr {
            let (expr, type, _) = try checkExprFull(args[index].expr, expectedType: nil, ctx: &ctx)
            guard isMpmcReceiverPointer(type, elementType: elementType) else {
                throw LilaCompileError.typeMismatch(
                    expected: "MpmcReceiver<\(elementType.descriptionName)> pointer",
                    actual: type.descriptionName
                )
            }
            return expr
        }
        func checkMutArray(_ index: Int, elementType: LilaType) throws -> LilaExpr {
            let raw = args[index]
            let expectedArr: LilaType = .generic(name: LilaStdlibNames.array, args: [elementType])
            let param = LilaParam(name: "dst", type: .pointer(.local(isMutable: true), expectedArr))
            let lowered = try checkPointerAwareCallArguments(
                [raw],
                params: [param],
                calleeEffects: reqEffects,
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

        switch op {
        case .pipeControlCreate:
            _ = try requireTypeArgCount(0)
            try requireCount(0)
            return (.intrinsicCall(name: op.rawValue, typeArgs: [], args: []), .pipeControlHandle)

        case .pipeControlCancel, .pipeControlThrowIfTrapped, .pipeControlDrainAborted:
            _ = try requireTypeArgCount(0)
            try requireCount(1)
            let ctrl = try checkControl(0)
            return (.intrinsicCall(name: op.rawValue, typeArgs: [], args: [ctrl]), .void)

        case .pipeControlIsCancelled:
            _ = try requireTypeArgCount(0)
            try requireCount(1)
            let ctrl = try checkControl(0)
            return (.intrinsicCall(name: op.rawValue, typeArgs: [], args: [ctrl]), .bool)

        case .pipeControlRegisterChannel, .pipeControlAttachLastReceiverCancel:
            let ta = try requireTypeArgCount(1)
            try requireCount(2)
            let ctrl = try checkControl(0)
            let rx = try checkReceiver(1, elementType: ta[0])
            return (.intrinsicCall(name: op.rawValue, typeArgs: ta, args: [ctrl, rx]), .void)

        case .pipeRecvAbortable:
            let ta = try requireTypeArgCount(1)
            try requireCount(2)
            let ctrl = try checkControl(0)
            let rx = try checkReceiver(1, elementType: ta[0])
            let recvResultType: LilaType = .generic(name: LilaStdlibNames.channelsRecvResult, args: [ta[0]])
            return (.intrinsicCall(name: op.rawValue, typeArgs: ta, args: [ctrl, rx]), recvResultType)

        case .pipeRecvAbortablePush:
            let ta = try requireTypeArgCount(1)
            try requireCount(3)
            let ctrl = try checkControl(0)
            let rx = try checkReceiver(1, elementType: ta[0])
            let dst = try checkMutArray(2, elementType: ta[0])
            return (.intrinsicCall(name: op.rawValue, typeArgs: ta, args: [ctrl, rx, dst]), .bool)

        case .pipeSpawn:
            if let ta = explicitTypeArgs, !ta.isEmpty {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: op.rawValue,
                    expected: 0,
                    actual: ta.count
                )
            }
            try requireCount(2)
            let ctrl = try checkControl(0)
            let expectedInv: LilaType = .pointer(.single(isMutable: false), .invocation(returnType: .void, effects: .all))
            let (checkedInv, invType, invIso) = try checkExprFull(args[1].expr, expectedType: expectedInv, ctx: &ctx)
            guard case .pointer(_, .invocation(let invRet, let invEff)) = invType, invRet == .void else {
                throw LilaCompileError.typeMismatch(
                    expected: "single const ptr Invocation<Void>",
                    actual: invType.descriptionName
                )
            }
            let invParam = LilaParam(
                name: "function",
                type: .pointer(.single(isMutable: false), .invocation(returnType: .void, effects: invEff)),
                isTake: true
            )
            let loweredInv = try checkPointerAwareCallArguments(
                [args[1]],
                params: [invParam],
                preChecked: [(checkedInv, invType, invIso)],
                ctx: &ctx
            )
            ctx.lastExprInvocationOrigin = nil
            ctx.lastExprContainsLocalAccess = false
            ctx.lastExprIsAbstractComptimeInvocation = false
            return (
                .intrinsicCall(name: op.rawValue, typeArgs: [.void], args: [ctrl, loweredInv[0].expr]),
                .pointer(.single(isMutable: false), .threadHandle(returnType: .void))
            )

        case .pipeCallSinkGuarded:
            let ta = try requireTypeArgCount(2)
            try requireCount(3)
            let elemType = ta[0]
            let sinkParamType = ta[1]
            let ctrl = try checkControl(0)
            let sinkParam = LilaParam(name: "sink", type: .pointer(.local(isMutable: true), sinkParamType))
            let loweredSink = try checkPointerAwareCallArguments(
                [args[1]],
                params: [sinkParam],
                calleeEffects: reqEffects,
                ctx: &ctx
            )
            let sinkExpr: LilaExpr
            if loweredSink[0].marker == .mut {
                if case .mutBorrow = loweredSink[0].expr {
                    sinkExpr = loweredSink[0].expr
                } else {
                    sinkExpr = .mutBorrow(loweredSink[0].expr)
                }
            } else {
                sinkExpr = loweredSink[0].expr
            }
            if ctx.callable.isAdaptsScope {
                ctx.callable.sawAdaptingOperation = true
                let unwrappedSink = sinkParamType.pointeeType ?? sinkParamType
                if let sinkInfo = unboxedCallableInfo(for: unwrappedSink, env: ctx.program.env) {
                    ctx.callable.adaptsCollector?.recordEffects(sinkInfo.effects)
                } else if let sig = unwrappedSink.functionSignature {
                    ctx.callable.adaptsCollector?.recordEffects(sig.effects)
                }
            }
            let sinkAnn = LilaAnnotations(forbiddenSideEffectTokens: [.globals])
            guard typeSatisfies(
                sinkParamType,
                .callable(
                    tier: .mut,
                    annotations: sinkAnn,
                    params: [LilaFunctionParam(type: elemType, isTake: true)],
                    returnType: .void
                ),
                ctx: ctx
            ) else {
                throw LilaCompileError.typeMismatch(
                    expected: "@banEffects(Globals) CallableMut(take \(elemType.descriptionName)) -> Void",
                    actual: sinkParamType.descriptionName
                )
            }
            let itemParam = LilaParam(name: "item", type: elemType, isTake: isNonCopyable(elemType, ctx: ctx))
            let loweredItem = try checkPointerAwareCallArguments(
                [args[2]],
                params: [itemParam],
                calleeEffects: reqEffects,
                ctx: &ctx
            )
            return (.intrinsicCall(name: op.rawValue, typeArgs: [elemType], args: [ctrl, sinkExpr, loweredItem[0].expr]), .bool)

        case .pipeArrayTakeAt:
            let ta = try requireTypeArgCount(1)
            try requireCount(2)
            let arrExpr = try checkMutArray(0, elementType: ta[0])
            let (idxExpr, idxType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard idxType == .int64 else {
                throw LilaCompileError.typeMismatch(expected: "Int", actual: idxType.descriptionName)
            }
            return (.intrinsicCall(name: op.rawValue, typeArgs: ta, args: [arrExpr, idxExpr]), ta[0])

        case .pipeOptionalPush:
            let ta = try requireTypeArgCount(1)
            try requireCount(2)
            let elemType = ta[0]
            let optType: LilaType = .generic(name: "Optional", args: [elemType])
            let (optExpr, actualOptType) = try checkExpr(args[0].expr, expectedType: optType, ctx: &ctx)
            guard isOptionalType(actualOptType, elementType: elemType) else {
                throw LilaCompileError.typeMismatch(
                    expected: optType.descriptionName,
                    actual: actualOptType.descriptionName
                )
            }
            let dstExpr = try checkMutArray(1, elementType: elemType)
            return (.intrinsicCall(name: op.rawValue, typeArgs: ta, args: [optExpr, dstExpr]), .bool)
        }
    }
}
