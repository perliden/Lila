// LilaIntrinsicMetadata.swift
//
// Shared intrinsic metadata used by `LoweredASTBuilder` (type pre-computation)
// and IR lowering so result types and buffer-argument wrapping cannot drift.

import Foundation

enum IntrinsicBufferArgumentMode: Sendable {
    case comptimeSafeMutRef
    case localPointer(isMutable: Bool)
}

enum IntrinsicResultShape: Sendable {
    case void
    case int64
    case uint64
    case bool
    case float64
    case string
    case element
    case bufferOfElement
    case bufferOfString
    case constPointerToElement
    case mutablePointerToElement
    case constPointerToBufferOfElement
    case mutablePointerToBufferOfElement
    case pointerToThreadHandle
    case bufferOfElementIfValue
    case channelHandle
    case channelHandlePair
    case namedUnion(String)
}

struct IntrinsicDescriptor: Sendable {
    let result: IntrinsicResultShape
    let bufferArgumentMode: IntrinsicBufferArgumentMode?
}

extension IRIntrinsic {
    private func requireElementType(_ typeArgs: [LilaType]) throws -> LilaType {
        guard let elem = typeArgs.first else {
            throw LilaIRLowererError.unsupportedConstruct(
                "compiler intrinsic '\(rawValue)' requires a type argument"
            )
        }
        return elem
    }

    var descriptor: IntrinsicDescriptor {
        switch self {
        case .trap:
            return IntrinsicDescriptor(result: .void, bufferArgumentMode: nil)
        case .bufAlloc, .bufClear:
            return IntrinsicDescriptor(result: .bufferOfElement, bufferArgumentMode: nil)
        case .bufGet:
            return IntrinsicDescriptor(result: .element, bufferArgumentMode: nil)
        case .bufSet:
            return IntrinsicDescriptor(result: .bufferOfElementIfValue, bufferArgumentMode: nil)
        case .bufSetMut:
            return IntrinsicDescriptor(result: .void, bufferArgumentMode: .comptimeSafeMutRef)
        case .bufClearMut:
            return IntrinsicDescriptor(result: .void, bufferArgumentMode: .comptimeSafeMutRef)
        case .bufLen:
            return IntrinsicDescriptor(result: .int64, bufferArgumentMode: nil)
        case .bufAt:
            return IntrinsicDescriptor(
                result: .constPointerToElement,
                bufferArgumentMode: .localPointer(isMutable: false)
            )
        case .bufAtMut:
            return IntrinsicDescriptor(
                result: .mutablePointerToElement,
                bufferArgumentMode: .localPointer(isMutable: true)
            )
        case .bufSwap, .bufResize, .bufShiftRight, .bufShiftLeft:
            return IntrinsicDescriptor(result: .void, bufferArgumentMode: .comptimeSafeMutRef)
        case .bufTake:
            return IntrinsicDescriptor(result: .element, bufferArgumentMode: .comptimeSafeMutRef)
        case .bufMutDup:
            return IntrinsicDescriptor(
                result: .mutablePointerToBufferOfElement,
                bufferArgumentMode: .localPointer(isMutable: true)
            )
        case .bufEmpty:
            return IntrinsicDescriptor(result: .constPointerToBufferOfElement, bufferArgumentMode: nil)
        case .formatValue:
            return IntrinsicDescriptor(result: .string, bufferArgumentMode: nil)
        case .builtinCompare:
            return IntrinsicDescriptor(result: .int64, bufferArgumentMode: nil)
        case .builtinHash:
            return IntrinsicDescriptor(result: .uint64, bufferArgumentMode: nil)
        case .executeInvocation, .joinThread:
            return IntrinsicDescriptor(result: .element, bufferArgumentMode: nil)
        case .spawnUnchecked:
            return IntrinsicDescriptor(result: .pointerToThreadHandle, bufferArgumentMode: nil)
        case .strLen, .strByteLen, .strCodePointAt, .strIndexOf, .strLastIndexOf:
            return IntrinsicDescriptor(result: .int64, bufferArgumentMode: nil)
        case .strCharAt, .strSlice, .strByteSlice, .strFromCodePoint,
             .strToLower, .strToUpper, .strTrim, .strTrimStart, .strTrimEnd:
            return IntrinsicDescriptor(result: .string, bufferArgumentMode: nil)
        case .strValidateUtf8Range:
            return IntrinsicDescriptor(result: .void, bufferArgumentMode: nil)
        case .floatToString:
            return IntrinsicDescriptor(result: .string, bufferArgumentMode: nil)
        case .parseFloatValid:
            return IntrinsicDescriptor(result: .bool, bufferArgumentMode: nil)
        case .parseFloatValue:
            return IntrinsicDescriptor(result: .float64, bufferArgumentMode: nil)
        case .mathSqrt, .mathCbrt, .mathPow, .mathSin, .mathCos, .mathTan,
             .mathAsin, .mathAcos, .mathAtan, .mathAtan2, .mathHypot,
             .mathExp, .mathLn, .mathLog10, .mathLog2, .mathFloor, .mathCeil,
             .mathRound, .mathTrunc, .mathFmod, .rngToUnitFloat:
            return IntrinsicDescriptor(result: .float64, bufferArgumentMode: nil)
        case .mathIsNaN, .mathIsInfinite, .mathIsFinite:
            return IntrinsicDescriptor(result: .bool, bufferArgumentMode: nil)
        case .rngNext, .rngMix, .randUInt64:
            return IntrinsicDescriptor(result: .uint64, bufferArgumentMode: nil)
        case .ioWrite, .ioWriteLine, .ioWriteErr, .ioWriteErrLine, .ioFlush, .timeSleepMillis,
             .debugPrintln, .debugNoOp:
            return IntrinsicDescriptor(result: .void, bufferArgumentMode: nil)
        case .ioReadLine, .fsReadText, .fsWriteText, .fsAppendText,
             .fsRemoveFile, .fsRemoveDir, .fsCreateDirAll, .fsListDir,
             .envGet, .envArgs, .envCwd, .envSetCwd:
            return IntrinsicDescriptor(result: .bufferOfString, bufferArgumentMode: nil)
        case .fsExists, .fsIsFile, .fsIsDir, .envSet, .envUnset:
            return IntrinsicDescriptor(result: .bool, bufferArgumentMode: nil)
        case .timeNowUnixNanos, .timeMonotonicNanos:
            return IntrinsicDescriptor(result: .int64, bufferArgumentMode: nil)
        case .channelOneShotCreate, .channelBounded, .channelRendezvous,
             .channelMpscBounded, .channelMpscRendezvous:
            return IntrinsicDescriptor(result: .channelHandlePair, bufferArgumentMode: nil)
        case .channelMpscCloneSender:
            return IntrinsicDescriptor(result: .channelHandle, bufferArgumentMode: nil)
        case .channelOneShotSend, .channelSend:
            return IntrinsicDescriptor(result: .namedUnion(LilaStdlibNames.channelsSendResult), bufferArgumentMode: nil)
        case .channelTrySend:
            return IntrinsicDescriptor(result: .namedUnion(LilaStdlibNames.channelsTrySendResult), bufferArgumentMode: nil)
        case .channelOneShotRecv, .channelRecv:
            return IntrinsicDescriptor(result: .namedUnion(LilaStdlibNames.channelsRecvResult), bufferArgumentMode: nil)
        case .channelTryRecv:
            return IntrinsicDescriptor(result: .namedUnion(LilaStdlibNames.channelsTryRecvResult), bufferArgumentMode: nil)
        case .channelCloseSender, .channelCloseReceiver:
            return IntrinsicDescriptor(result: .void, bufferArgumentMode: nil)
        case .channelSenderIsClosed, .channelReceiverIsClosed:
            return IntrinsicDescriptor(result: .bool, bufferArgumentMode: nil)
        }
    }

    func resultLilaType(typeArgs: [LilaType], firstArgIsPointer: Bool) throws -> LilaType {
        switch descriptor.result {
        case .void:
            return .void
        case .int64:
            return .int64
        case .uint64:
            return .uint64
        case .bool:
            return .bool
        case .float64:
            return .float64
        case .string:
            return .string
        case .element:
            return try requireElementType(typeArgs)
        case .bufferOfElement:
            return .buffer(try requireElementType(typeArgs))
        case .bufferOfString:
            return .buffer(.string)
        case .constPointerToElement:
            return .pointer(.local(isMutable: false), try requireElementType(typeArgs))
        case .mutablePointerToElement:
            return .pointer(.local(isMutable: true), try requireElementType(typeArgs))
        case .constPointerToBufferOfElement:
            return .pointer(.local(isMutable: false), .buffer(try requireElementType(typeArgs)))
        case .mutablePointerToBufferOfElement:
            return .pointer(.local(isMutable: true), .buffer(try requireElementType(typeArgs)))
        case .pointerToThreadHandle:
            let elem = try requireElementType(typeArgs)
            return .pointer(.single(isMutable: false), .threadHandle(returnType: elem))
        case .bufferOfElementIfValue:
            if firstArgIsPointer {
                return .void
            }
            return .buffer(try requireElementType(typeArgs))
        case .channelHandle:
            return .channelHandle(try requireElementType(typeArgs))
        case .channelHandlePair:
            let elem = try requireElementType(typeArgs)
            let handle = LilaType.channelHandle(elem)
            return .tuple([handle, handle])
        case .namedUnion(let baseName):
            return .generic(name: baseName, args: [try requireElementType(typeArgs)])
        }
    }
}
