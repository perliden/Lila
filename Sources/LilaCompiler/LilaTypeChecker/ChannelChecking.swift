// ChannelChecking.swift
//
// Type checking for the compiler-private `__channel*` / `__channelOneShot*`
// stdlib intrinsics plus structural endpoint detection used by equality,
// printing, and effect checks.

import Foundation

extension LilaTypeChecker {
    private static let channelEndpointTypeNames: Set<String> = [
        LilaStdlibNames.oneShotSender,
        LilaStdlibNames.oneShotReceiver,
        LilaStdlibNames.channelSender,
        LilaStdlibNames.channelReceiver,
        LilaStdlibNames.mpscSender,
        LilaStdlibNames.mpscReceiver,
        LilaStdlibNames.mpmcSender,
        LilaStdlibNames.mpmcReceiver,
    ]

    static func isMoveSliceType(_ type: LilaType) -> Bool {
        switch type {
        case .generic(let name, _):
            return name == LilaStdlibNames.moveSlice
        case .custom(let name):
            return IRLayoutSpecialClassifier.matchesGenericName(name, base: LilaStdlibNames.moveSlice)
        default:
            return false
        }
    }

    static func channelEndpointBaseName(of type: LilaType) -> String? {
        let rawName: String
        switch type {
        case .generic(let name, _):
            rawName = name
        case .custom(let name):
            rawName = name
        default:
            return nil
        }
        if channelEndpointTypeNames.contains(rawName) {
            return rawName
        }
        if let range = rawName.range(of: "__mono<"),
           channelEndpointTypeNames.contains(String(rawName[..<range.lowerBound])) {
            return String(rawName[..<range.lowerBound])
        }
        return nil
    }

    static func isChannelEndpointType(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> Bool {
        var visited = Set<LilaType>()
        return containsChannelEndpointType(
            type,
            env: env,
            activeTypeParams: activeTypeParams,
            visited: &visited
        )
    }

    static func containsChannelEndpointType(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?] = [:]
    ) -> Bool {
        var visited = Set<LilaType>()
        return containsChannelEndpointType(type, env: env, activeTypeParams: activeTypeParams, visited: &visited)
    }

    private static func containsChannelEndpointType(
        _ type: LilaType,
        env: LilaTypeEnv,
        activeTypeParams: [String: LilaTypespecExpr?],
        visited: inout Set<LilaType>
    ) -> Bool {
        if channelEndpointBaseName(of: type) != nil {
            return true
        }
        switch type {
        case .pointer(_, let inner), .buffer(let inner), .moveRoot(let inner), .channelHandle(let inner),
             .localComposite(let inner), .invocation(let inner, _), .threadHandle(let inner):
            return containsChannelEndpointType(inner, env: env, activeTypeParams: activeTypeParams, visited: &visited)
        case .tuple(let elements):
            return elements.contains {
                containsChannelEndpointType($0, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            }
        case .function(let params, let returnType, _),
             .erasedClosure(let params, let returnType, _):
            return params.contains {
                containsChannelEndpointType($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            } || containsChannelEndpointType(returnType, env: env, activeTypeParams: activeTypeParams, visited: &visited)
        case .associated(let base, _):
            return containsChannelEndpointType(base, env: env, activeTypeParams: activeTypeParams, visited: &visited)
        case .custom(let name):
            if activeTypeParams[name] != nil { return false }
            guard visited.insert(type).inserted else { return false }
            if let alias = env.lookupTypeAlias(name) {
                return containsChannelEndpointType(alias, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            }
            if let nt = env.lookupNewtype(name) {
                return containsChannelEndpointType(nt.baseRuntimeType, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            }
            if let st = env.instantiatedStructs[name] ?? env.lookupStruct(name) {
                return st.fields.contains {
                    containsChannelEndpointType($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited)
                }
            }
            if let obj = env.instantiatedObjects[name] ?? env.lookupObject(name) {
                return obj.fields.contains {
                    containsChannelEndpointType($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited)
                }
            }
            if let u = env.instantiatedUnions[name] ?? env.lookupUnion(name) {
                return u.variants.contains { variant in
                    variant.fields.contains {
                        containsChannelEndpointType($0.type, env: env, activeTypeParams: activeTypeParams, visited: &visited)
                    }
                }
            }
            return false
        case .generic(let baseName, let args):
            guard visited.insert(type).inserted else { return false }
            if let st = env.instantiatedStructs[mangleType(type)] ?? env.lookupStruct(baseName) {
                let map = typeParamSubstitutionMap(st.typeParams, args: args)
                return st.fields.contains {
                    containsChannelEndpointType(
                        substituteTypeRaw($0.type, map: map, selfType: type),
                        env: env,
                        activeTypeParams: activeTypeParams,
                        visited: &visited
                    )
                }
            }
            if let obj = env.instantiatedObjects[mangleType(type)] ?? env.lookupObject(baseName) {
                let map = typeParamSubstitutionMap(obj.typeParams, args: args)
                return obj.fields.contains {
                    containsChannelEndpointType(
                        substituteTypeRaw($0.type, map: map, selfType: type),
                        env: env,
                        activeTypeParams: activeTypeParams,
                        visited: &visited
                    )
                }
            }
            if let u = env.instantiatedUnions[mangleType(type)] ?? env.lookupUnion(baseName) {
                let map = typeParamSubstitutionMap(u.typeParams, args: args)
                var allFields: [LilaStructField] = []
                for variant in u.variants {
                    allFields.append(contentsOf: variant.fields)
                }
                return allFields.contains {
                    containsChannelEndpointType(
                        substituteTypeRaw($0.type, map: map, selfType: type),
                        env: env,
                        activeTypeParams: activeTypeParams,
                        visited: &visited
                    )
                }
            }
            return args.contains {
                containsChannelEndpointType($0, env: env, activeTypeParams: activeTypeParams, visited: &visited)
            }
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .constant, .reflectDescriptor, .inferred, .pipeControlHandle, .pendingHandle:
            return false
        }
    }

    // MARK: - Channel Intrinsics

    private static func channelIntrinsicEffects(_ op: IRChannelIntrinsic) -> LilaEffectSet {
        switch op {
        case .channelOneShotCreate, .channelBounded, .channelRendezvous,
             .channelMpscBounded, .channelMpscRendezvous,
             .channelMpmcBounded, .channelMpmcRendezvous:
            return .channels
        case .channelOneShotSend, .channelTrySend, .channelCloseSender,
             .channelSenderIsClosed, .channelMpscCloneSender, .channelMpmcCloneSender:
            return .channelsSend
        case .channelOneShotRecv, .channelTryRecv, .channelCloseReceiver,
             .channelReceiverIsClosed, .channelMpmcCloneReceiver:
            return .channelsRecv
        case .channelSend:
            return [.channelsSend, .blocking]
        case .channelRecv:
            return [.channelsRecv, .blocking]
        }
    }

    static func channelReceiverElementType(of type: LilaType, env: LilaTypeEnv) -> LilaType? {
        let base = unwrapPointerPointee(type)
        switch base {
        case .generic(let name, let args):
            if LilaStdlibNames.channelReceiverTypeNames.contains(name), args.count == 1 {
                return args[0]
            }
            return nil
        case .custom(let name):
            guard LilaStdlibNames.channelReceiverTypeNames.contains(where: {
                IRLayoutSpecialClassifier.matchesGenericName(name, base: $0)
            }) else {
                return nil
            }
            if let obj = env.instantiatedObjects[name] ?? env.lookupObject(name) {
                for field in obj.fields {
                    if case .channelHandle(let elem) = field.type {
                        return elem
                    }
                }
            }
            return nil
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer, .associated,
             .tuple, .function, .erasedClosure, .invocation, .threadHandle,
             .constant, .reflectDescriptor, .localComposite, .inferred:
            return nil
        }
    }

    static func checkChannelIntrinsicCall(
        op: IRChannelIntrinsic,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        guard let typeArgs = explicitTypeArgs, typeArgs.count == 1, let elementType = typeArgs.first else {
            throw LilaCompileError.genericArgumentCountMismatch(
                name: op.rawValue,
                expected: 1,
                actual: explicitTypeArgs?.count ?? 0
            )
        }
        try requireEffects(
            channelIntrinsicEffects(op),
            operation: "calling '\(op.rawValue)'",
            ctx: &ctx
        )
        try requirePureCall(calleeIsPure: false, operation: "'\(op.rawValue)'", ctx: &ctx)

        let handleType: LilaType = .channelHandle(elementType)
        let sendResultType: LilaType = .generic(name: LilaStdlibNames.channelsSendResult, args: [elementType])
        let trySendResultType: LilaType = .generic(name: LilaStdlibNames.channelsTrySendResult, args: [elementType])
        let recvResultType: LilaType = .generic(name: LilaStdlibNames.channelsRecvResult, args: [elementType])
        let tryRecvResultType: LilaType = .generic(name: LilaStdlibNames.channelsTryRecvResult, args: [elementType])

        func requireCount(_ expected: Int) throws {
            guard args.count == expected else {
                throw LilaCompileError.argumentCountMismatch(expected: expected, actual: args.count)
            }
        }
        func checkHandle(_ index: Int) throws -> LilaExpr {
            let (expr, type) = try checkExpr(args[index].expr, expectedType: handleType, ctx: &ctx)
            guard type == handleType else {
                throw LilaCompileError.typeMismatch(
                    expected: handleType.descriptionName,
                    actual: type.descriptionName
                )
            }
            return expr
        }
        func checkCapacity(_ index: Int) throws -> LilaExpr {
            let (expr, type) = try checkExpr(args[index].expr, expectedType: .int64, ctx: &ctx)
            guard type == .int64 else {
                throw LilaCompileError.typeMismatch(expected: "Int", actual: type.descriptionName)
            }
            return expr
        }
        func checkEndpointPointer(_ index: Int, expectedBase: String) throws -> LilaExpr {
            let (expr, type, _) = try checkExprFull(args[index].expr, expectedType: nil, ctx: &ctx)
            guard endpointPointerMatches(type, expectedBase: expectedBase, elementType: elementType) else {
                throw LilaCompileError.typeMismatch(
                    expected: "single mut ptr \(expectedBase)<\(elementType.descriptionName)>",
                    actual: type.descriptionName
                )
            }
            return expr
        }
        func checkSendValue(_ index: Int) throws -> LilaExpr {
            let raw = args[index]
            guard raw.marker == .none || raw.marker == .take else {
                throw LilaCompileError.pointerError(
                    "channel send intrinsic '\(op.rawValue)' expects an unmarked or 'take' value argument"
                )
            }
            let effectiveRawExpr: LilaExpr = (raw.marker == .take) ? .take(raw.expr) : raw.expr
            let (valExpr, valType, valIso) = try checkExprFull(effectiveRawExpr, expectedType: elementType, ctx: &ctx)
            if let origin = valIso {
                throw DiagnosticBuilder.isolatedEscape(origin: origin, action: "cannot be sent into a channel")
            }
            if containsLocalType(valType, ctx: ctx) {
                throw LilaCompileError.pointerError(
                    "local type '\(valType.descriptionName)' cannot be sent through a channel"
                )
            }
            let (finalVal, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: effectiveRawExpr,
                loweredValue: valExpr,
                inferredType: valType,
                targetType: elementType,
                isMutableBinding: true,
                contextDesc: "__channelSend",
                ctx: &ctx
            )
            return finalVal
        }

        let expr: LilaExpr
        let resultType: LilaType
        switch op {
        case .channelOneShotCreate, .channelRendezvous, .channelMpscRendezvous, .channelMpmcRendezvous:
            try requireCount(0)
            expr = .intrinsicCall(name: op.rawValue, typeArgs: typeArgs, args: [])
            resultType = .tuple([handleType, handleType])

        case .channelBounded, .channelMpscBounded, .channelMpmcBounded:
            try requireCount(1)
            let cap = try checkCapacity(0)
            expr = .intrinsicCall(name: op.rawValue, typeArgs: typeArgs, args: [cap])
            resultType = .tuple([handleType, handleType])

        case .channelSend:
            try requireCount(2)
            let handle = try checkHandle(0)
            let value = try checkSendValue(1)
            expr = .intrinsicCall(name: op.rawValue, typeArgs: typeArgs, args: [handle, value])
            resultType = sendResultType

        case .channelTrySend:
            try requireCount(2)
            let handle = try checkHandle(0)
            let value = try checkSendValue(1)
            expr = .intrinsicCall(name: op.rawValue, typeArgs: typeArgs, args: [handle, value])
            resultType = trySendResultType

        case .channelOneShotSend:
            try requireCount(2)
            let tx = try checkEndpointPointer(0, expectedBase: LilaStdlibNames.oneShotSender)
            let value = try checkSendValue(1)
            expr = .intrinsicCall(name: op.rawValue, typeArgs: typeArgs, args: [tx, value])
            resultType = sendResultType

        case .channelRecv:
            try requireCount(1)
            let handle = try checkHandle(0)
            expr = .intrinsicCall(name: op.rawValue, typeArgs: typeArgs, args: [handle])
            resultType = recvResultType

        case .channelOneShotRecv:
            try requireCount(1)
            let rx = try checkEndpointPointer(0, expectedBase: LilaStdlibNames.oneShotReceiver)
            expr = .intrinsicCall(name: op.rawValue, typeArgs: typeArgs, args: [rx])
            resultType = recvResultType

        case .channelTryRecv:
            try requireCount(1)
            let handle = try checkHandle(0)
            expr = .intrinsicCall(name: op.rawValue, typeArgs: typeArgs, args: [handle])
            resultType = tryRecvResultType

        case .channelCloseSender, .channelCloseReceiver, .channelSenderIsClosed, .channelReceiverIsClosed:
            try requireCount(1)
            let handle = try checkHandle(0)
            expr = .intrinsicCall(name: op.rawValue, typeArgs: typeArgs, args: [handle])
            resultType = (op == .channelSenderIsClosed || op == .channelReceiverIsClosed) ? .bool : .void

        case .channelMpscCloneSender, .channelMpmcCloneSender, .channelMpmcCloneReceiver:
            try requireCount(1)
            let handle = try checkHandle(0)
            expr = .intrinsicCall(name: op.rawValue, typeArgs: typeArgs, args: [handle])
            resultType = handleType

        }
        return (expr, resultType)
    }

    private static func endpointPointerMatches(
        _ type: LilaType,
        expectedBase: String,
        elementType: LilaType
    ) -> Bool {
        guard case .pointer(.single(isMutable: true), let pointee) = type else {
            return false
        }
        switch pointee {
        case .generic(let base, let args):
            return base == expectedBase && args.count == 1 && args[0] == elementType
        case .custom(let name):
            let expected = mangleType(.generic(name: expectedBase, args: [elementType]))
            return name == expected || name.hasPrefix("\(expectedBase)__mono<")
        default:
            return false
        }
    }
}
