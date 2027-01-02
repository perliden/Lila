// IRIntrinsicDTOs.swift
//
// IR intrinsic, parallel intrinsic, pipe intrinsic, and channel intrinsic DTOs.

import Foundation

// MARK: - DTO Records

indirect enum LilaCacheIRIntrinsicDTO: Codable, Equatable, Hashable, Sendable {
    case trap
    case bufAlloc
    case bufGet
    case bufSet
    case bufSetMut
    case bufClear
    case bufClearMut
    case bufLen
    case bufAt
    case bufAtMut
    case bufSwap
    case bufResize
    case bufTake
    case bufShiftRight
    case bufShiftLeft
    case bufMutDup
    case bufEmpty
    case bufEmptyVal
    case moveRootDetach
    case moveRootEmpty
    case moveRootTake
    case moveRootClear
    case moveRootAt
    case formatValue
    case builtinCompare
    case builtinHash
    case executeInvocation
    case spawnUnchecked
    case joinThread
    case strLen
    case strByteLen
    case strCharAt
    case strSlice
    case strValidateUtf8Range
    case strByteSlice
    case strCodePointAt
    case strFromCodePoint
    case strIndexOf
    case strLastIndexOf
    case strToLower
    case strToUpper
    case strTrim
    case strTrimStart
    case strTrimEnd
    case floatToString
    case parseFloatValid
    case parseFloatValue
    case mathSqrt
    case mathCbrt
    case mathPow
    case mathSin
    case mathCos
    case mathTan
    case mathAsin
    case mathAcos
    case mathAtan
    case mathAtan2
    case mathHypot
    case mathExp
    case mathLn
    case mathLog10
    case mathLog2
    case mathFloor
    case mathCeil
    case mathRound
    case mathTrunc
    case mathFmod
    case mathIsNaN
    case mathIsInfinite
    case mathIsFinite
    case rngNext
    case rngMix
    case rngToUnitFloat
    case ioWrite
    case ioWriteLine
    case ioWriteErr
    case ioWriteErrLine
    case ioReadLine
    case ioFlush
    case debugPrintln
    case debugNoOp
    case fsReadText
    case fsWriteText
    case fsAppendText
    case fsExists
    case fsIsFile
    case fsIsDir
    case fsRemoveFile
    case fsRemoveDir
    case fsCreateDirAll
    case fsListDir
    case envGet
    case envSet
    case envUnset
    case envArgs
    case envCwd
    case envSetCwd
    case timeNowUnixNanos
    case timeMonotonicNanos
    case timeSleepMillis
    case randUInt64
    case channelOneShotCreate
    case channelBounded
    case channelRendezvous
    case channelMpscBounded
    case channelMpscRendezvous
    case channelMpmcBounded
    case channelMpmcRendezvous
    case channelOneShotSend
    case channelOneShotRecv
    case channelSend
    case channelTrySend
    case channelRecv
    case channelTryRecv
    case channelCloseSender
    case channelCloseReceiver
    case channelSenderIsClosed
    case channelReceiverIsClosed
    case channelMpscCloneSender
    case channelMpmcCloneSender
    case channelMpmcCloneReceiver
    case pipeControlCreate
    case pipeControlCancel
    case pipeControlIsCancelled
    case pipeControlThrowIfTrapped
    case pipeControlDrainAborted
    case pipeControlRegisterChannel
    case pipeControlAttachLastReceiverCancel
    case pipeRecvAbortable
    case pipeRecvAbortablePush
    case pipeSpawn
    case pipeCallSinkGuarded
    case pipeArrayTakeAt
    case pipeOptionalPush
    case parallelOffload
    case parallelRunInline
    case parallelWait
    case parallelHasTrap
    case parallelRethrow
    case parallelTakeResult
    case parallelPendingDrop
    case parallelWorkerCount
    case parallelArrayTakeAt
    case parallelScopedMapChunks
    case parallelScopedForEachChunkMut
    case parallelScopedMap
    case parallelScopedForEachMut
    case parallelScopedJoin
    case parallelScopedRun
    case parallelBatchSlice
    case parallelBatchMove
    case parallelBatchShouldStop
    case parallelBatchMarkDecisive
}

indirect enum LilaCacheIRParallelIntrinsicDTO: Codable, Equatable, Hashable, Sendable {
    case parallelOffload
    case parallelRunInline
    case parallelWait
    case parallelHasTrap
    case parallelRethrow
    case parallelTakeResult
    case parallelPendingDrop
    case parallelWorkerCount
    case parallelArrayTakeAt
    case parallelScopedMapChunks
    case parallelScopedForEachChunkMut
    case parallelScopedMap
    case parallelScopedForEachMut
    case parallelScopedJoin
    case parallelScopedRun
    case parallelBatchSlice
    case parallelBatchMove
    case parallelBatchShouldStop
    case parallelBatchMarkDecisive
}

indirect enum LilaCacheIRPipeIntrinsicDTO: Codable, Equatable, Hashable, Sendable {
    case pipeControlCreate
    case pipeControlCancel
    case pipeControlIsCancelled
    case pipeControlThrowIfTrapped
    case pipeControlDrainAborted
    case pipeControlRegisterChannel
    case pipeControlAttachLastReceiverCancel
    case pipeRecvAbortable
    case pipeRecvAbortablePush
    case pipeSpawn
    case pipeCallSinkGuarded
    case pipeArrayTakeAt
    case pipeOptionalPush
}

indirect enum LilaCacheIRChannelIntrinsicDTO: Codable, Equatable, Hashable, Sendable {
    case channelOneShotCreate
    case channelBounded
    case channelRendezvous
    case channelMpscBounded
    case channelMpscRendezvous
    case channelMpmcBounded
    case channelMpmcRendezvous
    case channelOneShotSend
    case channelOneShotRecv
    case channelSend
    case channelTrySend
    case channelRecv
    case channelTryRecv
    case channelCloseSender
    case channelCloseReceiver
    case channelSenderIsClosed
    case channelReceiverIsClosed
    case channelMpscCloneSender
    case channelMpmcCloneSender
    case channelMpmcCloneReceiver
}

// MARK: - Mapping Codecs

extension IRIntrinsic {
    func toCacheDTO() -> LilaCacheIRIntrinsicDTO {
        switch self {
        case .trap:
            return .trap
        case .bufAlloc:
            return .bufAlloc
        case .bufGet:
            return .bufGet
        case .bufSet:
            return .bufSet
        case .bufSetMut:
            return .bufSetMut
        case .bufClear:
            return .bufClear
        case .bufClearMut:
            return .bufClearMut
        case .bufLen:
            return .bufLen
        case .bufAt:
            return .bufAt
        case .bufAtMut:
            return .bufAtMut
        case .bufSwap:
            return .bufSwap
        case .bufResize:
            return .bufResize
        case .bufTake:
            return .bufTake
        case .bufShiftRight:
            return .bufShiftRight
        case .bufShiftLeft:
            return .bufShiftLeft
        case .bufMutDup:
            return .bufMutDup
        case .bufEmpty:
            return .bufEmpty
        case .bufEmptyVal:
            return .bufEmptyVal
        case .moveRootDetach:
            return .moveRootDetach
        case .moveRootEmpty:
            return .moveRootEmpty
        case .moveRootTake:
            return .moveRootTake
        case .moveRootClear:
            return .moveRootClear
        case .moveRootAt:
            return .moveRootAt
        case .formatValue:
            return .formatValue
        case .builtinCompare:
            return .builtinCompare
        case .builtinHash:
            return .builtinHash
        case .executeInvocation:
            return .executeInvocation
        case .spawnUnchecked:
            return .spawnUnchecked
        case .joinThread:
            return .joinThread
        case .strLen:
            return .strLen
        case .strByteLen:
            return .strByteLen
        case .strCharAt:
            return .strCharAt
        case .strSlice:
            return .strSlice
        case .strValidateUtf8Range:
            return .strValidateUtf8Range
        case .strByteSlice:
            return .strByteSlice
        case .strCodePointAt:
            return .strCodePointAt
        case .strFromCodePoint:
            return .strFromCodePoint
        case .strIndexOf:
            return .strIndexOf
        case .strLastIndexOf:
            return .strLastIndexOf
        case .strToLower:
            return .strToLower
        case .strToUpper:
            return .strToUpper
        case .strTrim:
            return .strTrim
        case .strTrimStart:
            return .strTrimStart
        case .strTrimEnd:
            return .strTrimEnd
        case .floatToString:
            return .floatToString
        case .parseFloatValid:
            return .parseFloatValid
        case .parseFloatValue:
            return .parseFloatValue
        case .mathSqrt:
            return .mathSqrt
        case .mathCbrt:
            return .mathCbrt
        case .mathPow:
            return .mathPow
        case .mathSin:
            return .mathSin
        case .mathCos:
            return .mathCos
        case .mathTan:
            return .mathTan
        case .mathAsin:
            return .mathAsin
        case .mathAcos:
            return .mathAcos
        case .mathAtan:
            return .mathAtan
        case .mathAtan2:
            return .mathAtan2
        case .mathHypot:
            return .mathHypot
        case .mathExp:
            return .mathExp
        case .mathLn:
            return .mathLn
        case .mathLog10:
            return .mathLog10
        case .mathLog2:
            return .mathLog2
        case .mathFloor:
            return .mathFloor
        case .mathCeil:
            return .mathCeil
        case .mathRound:
            return .mathRound
        case .mathTrunc:
            return .mathTrunc
        case .mathFmod:
            return .mathFmod
        case .mathIsNaN:
            return .mathIsNaN
        case .mathIsInfinite:
            return .mathIsInfinite
        case .mathIsFinite:
            return .mathIsFinite
        case .rngNext:
            return .rngNext
        case .rngMix:
            return .rngMix
        case .rngToUnitFloat:
            return .rngToUnitFloat
        case .ioWrite:
            return .ioWrite
        case .ioWriteLine:
            return .ioWriteLine
        case .ioWriteErr:
            return .ioWriteErr
        case .ioWriteErrLine:
            return .ioWriteErrLine
        case .ioReadLine:
            return .ioReadLine
        case .ioFlush:
            return .ioFlush
        case .debugPrintln:
            return .debugPrintln
        case .debugNoOp:
            return .debugNoOp
        case .fsReadText:
            return .fsReadText
        case .fsWriteText:
            return .fsWriteText
        case .fsAppendText:
            return .fsAppendText
        case .fsExists:
            return .fsExists
        case .fsIsFile:
            return .fsIsFile
        case .fsIsDir:
            return .fsIsDir
        case .fsRemoveFile:
            return .fsRemoveFile
        case .fsRemoveDir:
            return .fsRemoveDir
        case .fsCreateDirAll:
            return .fsCreateDirAll
        case .fsListDir:
            return .fsListDir
        case .envGet:
            return .envGet
        case .envSet:
            return .envSet
        case .envUnset:
            return .envUnset
        case .envArgs:
            return .envArgs
        case .envCwd:
            return .envCwd
        case .envSetCwd:
            return .envSetCwd
        case .timeNowUnixNanos:
            return .timeNowUnixNanos
        case .timeMonotonicNanos:
            return .timeMonotonicNanos
        case .timeSleepMillis:
            return .timeSleepMillis
        case .randUInt64:
            return .randUInt64
        case .channelOneShotCreate:
            return .channelOneShotCreate
        case .channelBounded:
            return .channelBounded
        case .channelRendezvous:
            return .channelRendezvous
        case .channelMpscBounded:
            return .channelMpscBounded
        case .channelMpscRendezvous:
            return .channelMpscRendezvous
        case .channelMpmcBounded:
            return .channelMpmcBounded
        case .channelMpmcRendezvous:
            return .channelMpmcRendezvous
        case .channelOneShotSend:
            return .channelOneShotSend
        case .channelOneShotRecv:
            return .channelOneShotRecv
        case .channelSend:
            return .channelSend
        case .channelTrySend:
            return .channelTrySend
        case .channelRecv:
            return .channelRecv
        case .channelTryRecv:
            return .channelTryRecv
        case .channelCloseSender:
            return .channelCloseSender
        case .channelCloseReceiver:
            return .channelCloseReceiver
        case .channelSenderIsClosed:
            return .channelSenderIsClosed
        case .channelReceiverIsClosed:
            return .channelReceiverIsClosed
        case .channelMpscCloneSender:
            return .channelMpscCloneSender
        case .channelMpmcCloneSender:
            return .channelMpmcCloneSender
        case .channelMpmcCloneReceiver:
            return .channelMpmcCloneReceiver
        case .pipeControlCreate:
            return .pipeControlCreate
        case .pipeControlCancel:
            return .pipeControlCancel
        case .pipeControlIsCancelled:
            return .pipeControlIsCancelled
        case .pipeControlThrowIfTrapped:
            return .pipeControlThrowIfTrapped
        case .pipeControlDrainAborted:
            return .pipeControlDrainAborted
        case .pipeControlRegisterChannel:
            return .pipeControlRegisterChannel
        case .pipeControlAttachLastReceiverCancel:
            return .pipeControlAttachLastReceiverCancel
        case .pipeRecvAbortable:
            return .pipeRecvAbortable
        case .pipeRecvAbortablePush:
            return .pipeRecvAbortablePush
        case .pipeSpawn:
            return .pipeSpawn
        case .pipeCallSinkGuarded:
            return .pipeCallSinkGuarded
        case .pipeArrayTakeAt:
            return .pipeArrayTakeAt
        case .pipeOptionalPush:
            return .pipeOptionalPush
        case .parallelOffload:
            return .parallelOffload
        case .parallelRunInline:
            return .parallelRunInline
        case .parallelWait:
            return .parallelWait
        case .parallelHasTrap:
            return .parallelHasTrap
        case .parallelRethrow:
            return .parallelRethrow
        case .parallelTakeResult:
            return .parallelTakeResult
        case .parallelPendingDrop:
            return .parallelPendingDrop
        case .parallelWorkerCount:
            return .parallelWorkerCount
        case .parallelArrayTakeAt:
            return .parallelArrayTakeAt
        case .parallelScopedMapChunks:
            return .parallelScopedMapChunks
        case .parallelScopedForEachChunkMut:
            return .parallelScopedForEachChunkMut
        case .parallelScopedMap:
            return .parallelScopedMap
        case .parallelScopedForEachMut:
            return .parallelScopedForEachMut
        case .parallelScopedJoin:
            return .parallelScopedJoin
        case .parallelScopedRun:
            return .parallelScopedRun
        case .parallelBatchSlice:
            return .parallelBatchSlice
        case .parallelBatchMove:
            return .parallelBatchMove
        case .parallelBatchShouldStop:
            return .parallelBatchShouldStop
        case .parallelBatchMarkDecisive:
            return .parallelBatchMarkDecisive
        }
    }
}

extension LilaCacheIRIntrinsicDTO {
    func toModel() -> IRIntrinsic {
        switch self {
        case .trap:
            return .trap
        case .bufAlloc:
            return .bufAlloc
        case .bufGet:
            return .bufGet
        case .bufSet:
            return .bufSet
        case .bufSetMut:
            return .bufSetMut
        case .bufClear:
            return .bufClear
        case .bufClearMut:
            return .bufClearMut
        case .bufLen:
            return .bufLen
        case .bufAt:
            return .bufAt
        case .bufAtMut:
            return .bufAtMut
        case .bufSwap:
            return .bufSwap
        case .bufResize:
            return .bufResize
        case .bufTake:
            return .bufTake
        case .bufShiftRight:
            return .bufShiftRight
        case .bufShiftLeft:
            return .bufShiftLeft
        case .bufMutDup:
            return .bufMutDup
        case .bufEmpty:
            return .bufEmpty
        case .bufEmptyVal:
            return .bufEmptyVal
        case .moveRootDetach:
            return .moveRootDetach
        case .moveRootEmpty:
            return .moveRootEmpty
        case .moveRootTake:
            return .moveRootTake
        case .moveRootClear:
            return .moveRootClear
        case .moveRootAt:
            return .moveRootAt
        case .formatValue:
            return .formatValue
        case .builtinCompare:
            return .builtinCompare
        case .builtinHash:
            return .builtinHash
        case .executeInvocation:
            return .executeInvocation
        case .spawnUnchecked:
            return .spawnUnchecked
        case .joinThread:
            return .joinThread
        case .strLen:
            return .strLen
        case .strByteLen:
            return .strByteLen
        case .strCharAt:
            return .strCharAt
        case .strSlice:
            return .strSlice
        case .strValidateUtf8Range:
            return .strValidateUtf8Range
        case .strByteSlice:
            return .strByteSlice
        case .strCodePointAt:
            return .strCodePointAt
        case .strFromCodePoint:
            return .strFromCodePoint
        case .strIndexOf:
            return .strIndexOf
        case .strLastIndexOf:
            return .strLastIndexOf
        case .strToLower:
            return .strToLower
        case .strToUpper:
            return .strToUpper
        case .strTrim:
            return .strTrim
        case .strTrimStart:
            return .strTrimStart
        case .strTrimEnd:
            return .strTrimEnd
        case .floatToString:
            return .floatToString
        case .parseFloatValid:
            return .parseFloatValid
        case .parseFloatValue:
            return .parseFloatValue
        case .mathSqrt:
            return .mathSqrt
        case .mathCbrt:
            return .mathCbrt
        case .mathPow:
            return .mathPow
        case .mathSin:
            return .mathSin
        case .mathCos:
            return .mathCos
        case .mathTan:
            return .mathTan
        case .mathAsin:
            return .mathAsin
        case .mathAcos:
            return .mathAcos
        case .mathAtan:
            return .mathAtan
        case .mathAtan2:
            return .mathAtan2
        case .mathHypot:
            return .mathHypot
        case .mathExp:
            return .mathExp
        case .mathLn:
            return .mathLn
        case .mathLog10:
            return .mathLog10
        case .mathLog2:
            return .mathLog2
        case .mathFloor:
            return .mathFloor
        case .mathCeil:
            return .mathCeil
        case .mathRound:
            return .mathRound
        case .mathTrunc:
            return .mathTrunc
        case .mathFmod:
            return .mathFmod
        case .mathIsNaN:
            return .mathIsNaN
        case .mathIsInfinite:
            return .mathIsInfinite
        case .mathIsFinite:
            return .mathIsFinite
        case .rngNext:
            return .rngNext
        case .rngMix:
            return .rngMix
        case .rngToUnitFloat:
            return .rngToUnitFloat
        case .ioWrite:
            return .ioWrite
        case .ioWriteLine:
            return .ioWriteLine
        case .ioWriteErr:
            return .ioWriteErr
        case .ioWriteErrLine:
            return .ioWriteErrLine
        case .ioReadLine:
            return .ioReadLine
        case .ioFlush:
            return .ioFlush
        case .debugPrintln:
            return .debugPrintln
        case .debugNoOp:
            return .debugNoOp
        case .fsReadText:
            return .fsReadText
        case .fsWriteText:
            return .fsWriteText
        case .fsAppendText:
            return .fsAppendText
        case .fsExists:
            return .fsExists
        case .fsIsFile:
            return .fsIsFile
        case .fsIsDir:
            return .fsIsDir
        case .fsRemoveFile:
            return .fsRemoveFile
        case .fsRemoveDir:
            return .fsRemoveDir
        case .fsCreateDirAll:
            return .fsCreateDirAll
        case .fsListDir:
            return .fsListDir
        case .envGet:
            return .envGet
        case .envSet:
            return .envSet
        case .envUnset:
            return .envUnset
        case .envArgs:
            return .envArgs
        case .envCwd:
            return .envCwd
        case .envSetCwd:
            return .envSetCwd
        case .timeNowUnixNanos:
            return .timeNowUnixNanos
        case .timeMonotonicNanos:
            return .timeMonotonicNanos
        case .timeSleepMillis:
            return .timeSleepMillis
        case .randUInt64:
            return .randUInt64
        case .channelOneShotCreate:
            return .channelOneShotCreate
        case .channelBounded:
            return .channelBounded
        case .channelRendezvous:
            return .channelRendezvous
        case .channelMpscBounded:
            return .channelMpscBounded
        case .channelMpscRendezvous:
            return .channelMpscRendezvous
        case .channelMpmcBounded:
            return .channelMpmcBounded
        case .channelMpmcRendezvous:
            return .channelMpmcRendezvous
        case .channelOneShotSend:
            return .channelOneShotSend
        case .channelOneShotRecv:
            return .channelOneShotRecv
        case .channelSend:
            return .channelSend
        case .channelTrySend:
            return .channelTrySend
        case .channelRecv:
            return .channelRecv
        case .channelTryRecv:
            return .channelTryRecv
        case .channelCloseSender:
            return .channelCloseSender
        case .channelCloseReceiver:
            return .channelCloseReceiver
        case .channelSenderIsClosed:
            return .channelSenderIsClosed
        case .channelReceiverIsClosed:
            return .channelReceiverIsClosed
        case .channelMpscCloneSender:
            return .channelMpscCloneSender
        case .channelMpmcCloneSender:
            return .channelMpmcCloneSender
        case .channelMpmcCloneReceiver:
            return .channelMpmcCloneReceiver
        case .pipeControlCreate:
            return .pipeControlCreate
        case .pipeControlCancel:
            return .pipeControlCancel
        case .pipeControlIsCancelled:
            return .pipeControlIsCancelled
        case .pipeControlThrowIfTrapped:
            return .pipeControlThrowIfTrapped
        case .pipeControlDrainAborted:
            return .pipeControlDrainAborted
        case .pipeControlRegisterChannel:
            return .pipeControlRegisterChannel
        case .pipeControlAttachLastReceiverCancel:
            return .pipeControlAttachLastReceiverCancel
        case .pipeRecvAbortable:
            return .pipeRecvAbortable
        case .pipeRecvAbortablePush:
            return .pipeRecvAbortablePush
        case .pipeSpawn:
            return .pipeSpawn
        case .pipeCallSinkGuarded:
            return .pipeCallSinkGuarded
        case .pipeArrayTakeAt:
            return .pipeArrayTakeAt
        case .pipeOptionalPush:
            return .pipeOptionalPush
        case .parallelOffload:
            return .parallelOffload
        case .parallelRunInline:
            return .parallelRunInline
        case .parallelWait:
            return .parallelWait
        case .parallelHasTrap:
            return .parallelHasTrap
        case .parallelRethrow:
            return .parallelRethrow
        case .parallelTakeResult:
            return .parallelTakeResult
        case .parallelPendingDrop:
            return .parallelPendingDrop
        case .parallelWorkerCount:
            return .parallelWorkerCount
        case .parallelArrayTakeAt:
            return .parallelArrayTakeAt
        case .parallelScopedMapChunks:
            return .parallelScopedMapChunks
        case .parallelScopedForEachChunkMut:
            return .parallelScopedForEachChunkMut
        case .parallelScopedMap:
            return .parallelScopedMap
        case .parallelScopedForEachMut:
            return .parallelScopedForEachMut
        case .parallelScopedJoin:
            return .parallelScopedJoin
        case .parallelScopedRun:
            return .parallelScopedRun
        case .parallelBatchSlice:
            return .parallelBatchSlice
        case .parallelBatchMove:
            return .parallelBatchMove
        case .parallelBatchShouldStop:
            return .parallelBatchShouldStop
        case .parallelBatchMarkDecisive:
            return .parallelBatchMarkDecisive
        }
    }
}

extension IRParallelIntrinsic {
    func toCacheDTO() -> LilaCacheIRParallelIntrinsicDTO {
        switch self {
        case .parallelOffload: return .parallelOffload
        case .parallelRunInline: return .parallelRunInline
        case .parallelWait: return .parallelWait
        case .parallelHasTrap: return .parallelHasTrap
        case .parallelRethrow: return .parallelRethrow
        case .parallelTakeResult: return .parallelTakeResult
        case .parallelPendingDrop: return .parallelPendingDrop
        case .parallelWorkerCount: return .parallelWorkerCount
        case .parallelArrayTakeAt: return .parallelArrayTakeAt
        case .parallelScopedMapChunks: return .parallelScopedMapChunks
        case .parallelScopedForEachChunkMut: return .parallelScopedForEachChunkMut
        case .parallelScopedMap: return .parallelScopedMap
        case .parallelScopedForEachMut: return .parallelScopedForEachMut
        case .parallelScopedJoin: return .parallelScopedJoin
        case .parallelScopedRun: return .parallelScopedRun
        case .parallelBatchSlice: return .parallelBatchSlice
        case .parallelBatchMove: return .parallelBatchMove
        case .parallelBatchShouldStop: return .parallelBatchShouldStop
        case .parallelBatchMarkDecisive: return .parallelBatchMarkDecisive
        }
    }
}

extension LilaCacheIRParallelIntrinsicDTO {
    func toModel() -> IRParallelIntrinsic {
        switch self {
        case .parallelOffload: return .parallelOffload
        case .parallelRunInline: return .parallelRunInline
        case .parallelWait: return .parallelWait
        case .parallelHasTrap: return .parallelHasTrap
        case .parallelRethrow: return .parallelRethrow
        case .parallelTakeResult: return .parallelTakeResult
        case .parallelPendingDrop: return .parallelPendingDrop
        case .parallelWorkerCount: return .parallelWorkerCount
        case .parallelArrayTakeAt: return .parallelArrayTakeAt
        case .parallelScopedMapChunks: return .parallelScopedMapChunks
        case .parallelScopedForEachChunkMut: return .parallelScopedForEachChunkMut
        case .parallelScopedMap: return .parallelScopedMap
        case .parallelScopedForEachMut: return .parallelScopedForEachMut
        case .parallelScopedJoin: return .parallelScopedJoin
        case .parallelScopedRun: return .parallelScopedRun
        case .parallelBatchSlice: return .parallelBatchSlice
        case .parallelBatchMove: return .parallelBatchMove
        case .parallelBatchShouldStop: return .parallelBatchShouldStop
        case .parallelBatchMarkDecisive: return .parallelBatchMarkDecisive
        }
    }
}

extension IRPipeIntrinsic {
    func toCacheDTO() -> LilaCacheIRPipeIntrinsicDTO {
        switch self {
        case .pipeControlCreate:
            return .pipeControlCreate
        case .pipeControlCancel:
            return .pipeControlCancel
        case .pipeControlIsCancelled:
            return .pipeControlIsCancelled
        case .pipeControlThrowIfTrapped:
            return .pipeControlThrowIfTrapped
        case .pipeControlDrainAborted:
            return .pipeControlDrainAborted
        case .pipeControlRegisterChannel:
            return .pipeControlRegisterChannel
        case .pipeControlAttachLastReceiverCancel:
            return .pipeControlAttachLastReceiverCancel
        case .pipeRecvAbortable:
            return .pipeRecvAbortable
        case .pipeRecvAbortablePush:
            return .pipeRecvAbortablePush
        case .pipeSpawn:
            return .pipeSpawn
        case .pipeCallSinkGuarded:
            return .pipeCallSinkGuarded
        case .pipeArrayTakeAt:
            return .pipeArrayTakeAt
        case .pipeOptionalPush:
            return .pipeOptionalPush
        }
    }
}

extension LilaCacheIRPipeIntrinsicDTO {
    func toModel() -> IRPipeIntrinsic {
        switch self {
        case .pipeControlCreate:
            return .pipeControlCreate
        case .pipeControlCancel:
            return .pipeControlCancel
        case .pipeControlIsCancelled:
            return .pipeControlIsCancelled
        case .pipeControlThrowIfTrapped:
            return .pipeControlThrowIfTrapped
        case .pipeControlDrainAborted:
            return .pipeControlDrainAborted
        case .pipeControlRegisterChannel:
            return .pipeControlRegisterChannel
        case .pipeControlAttachLastReceiverCancel:
            return .pipeControlAttachLastReceiverCancel
        case .pipeRecvAbortable:
            return .pipeRecvAbortable
        case .pipeRecvAbortablePush:
            return .pipeRecvAbortablePush
        case .pipeSpawn:
            return .pipeSpawn
        case .pipeCallSinkGuarded:
            return .pipeCallSinkGuarded
        case .pipeArrayTakeAt:
            return .pipeArrayTakeAt
        case .pipeOptionalPush:
            return .pipeOptionalPush
        }
    }
}

extension IRChannelIntrinsic {
    func toCacheDTO() -> LilaCacheIRChannelIntrinsicDTO {
        switch self {
        case .channelOneShotCreate:
            return .channelOneShotCreate
        case .channelBounded:
            return .channelBounded
        case .channelRendezvous:
            return .channelRendezvous
        case .channelMpscBounded:
            return .channelMpscBounded
        case .channelMpscRendezvous:
            return .channelMpscRendezvous
        case .channelMpmcBounded:
            return .channelMpmcBounded
        case .channelMpmcRendezvous:
            return .channelMpmcRendezvous
        case .channelOneShotSend:
            return .channelOneShotSend
        case .channelOneShotRecv:
            return .channelOneShotRecv
        case .channelSend:
            return .channelSend
        case .channelTrySend:
            return .channelTrySend
        case .channelRecv:
            return .channelRecv
        case .channelTryRecv:
            return .channelTryRecv
        case .channelCloseSender:
            return .channelCloseSender
        case .channelCloseReceiver:
            return .channelCloseReceiver
        case .channelSenderIsClosed:
            return .channelSenderIsClosed
        case .channelReceiverIsClosed:
            return .channelReceiverIsClosed
        case .channelMpscCloneSender:
            return .channelMpscCloneSender
        case .channelMpmcCloneSender:
            return .channelMpmcCloneSender
        case .channelMpmcCloneReceiver:
            return .channelMpmcCloneReceiver
        }
    }
}

extension LilaCacheIRChannelIntrinsicDTO {
    func toModel() -> IRChannelIntrinsic {
        switch self {
        case .channelOneShotCreate:
            return .channelOneShotCreate
        case .channelBounded:
            return .channelBounded
        case .channelRendezvous:
            return .channelRendezvous
        case .channelMpscBounded:
            return .channelMpscBounded
        case .channelMpscRendezvous:
            return .channelMpscRendezvous
        case .channelMpmcBounded:
            return .channelMpmcBounded
        case .channelMpmcRendezvous:
            return .channelMpmcRendezvous
        case .channelOneShotSend:
            return .channelOneShotSend
        case .channelOneShotRecv:
            return .channelOneShotRecv
        case .channelSend:
            return .channelSend
        case .channelTrySend:
            return .channelTrySend
        case .channelRecv:
            return .channelRecv
        case .channelTryRecv:
            return .channelTryRecv
        case .channelCloseSender:
            return .channelCloseSender
        case .channelCloseReceiver:
            return .channelCloseReceiver
        case .channelSenderIsClosed:
            return .channelSenderIsClosed
        case .channelReceiverIsClosed:
            return .channelReceiverIsClosed
        case .channelMpscCloneSender:
            return .channelMpscCloneSender
        case .channelMpmcCloneSender:
            return .channelMpmcCloneSender
        case .channelMpmcCloneReceiver:
            return .channelMpmcCloneReceiver
        }
    }
}
