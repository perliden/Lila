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
    case moveRootOfElement
    case optionalString
    case arrayOfString
    case resultStringFsError
    case resultVoidFsError
    case resultArrayStringFsError
    case constPointerToElement
    case mutablePointerToElement
    case constPointerToBufferOfElement
    case mutablePointerToBufferOfElement
    case pointerToThreadHandle
    case bufferOfElementIfValue
    case channelHandle
    case channelHandlePair
    case pipeControlHandle
    case pendingHandle
    case arrayOfSecondTypeArg
    case tupleOfFirstHalfTypeArgs
    case namedUnion(String)
}

struct IntrinsicDescriptor: Sendable {
    let result: IntrinsicResultShape
    let bufferArgumentMode: IntrinsicBufferArgumentMode?
}

/// Fixed-arity scalar intrinsic signature (parameter types, result type, effects),
/// shared by type checking and future C/native backend stub generation.
public struct LilaIntrinsicSignature: Equatable, Sendable {
    public let params: [LilaType]
    public let returnType: LilaType
    public let effects: LilaEffectSet

    public init(_ params: [LilaType], _ returnType: LilaType, _ effects: LilaEffectSet = .pure) {
        self.params = params
        self.returnType = returnType
        self.effects = LilaEffectSet.normalizedAmbient(effects)
    }
}

/// Typed result contract for stdlib intrinsics that return structured values
/// rather than positional status/payload envelopes.
///
/// Every case describes a structured Lila value that is materialized directly by
/// the runtime:
/// - `.optionalString` -> `Optional<String>` (`Some(value)` / `None`);
/// - `.stringArray` -> `Array<String>`;
/// - `.resultStringFsError` -> `Result<String, std.fs.FsError>`;
/// - `.resultVoidFsError` -> `Result<Void, std.fs.FsError>`;
/// - `.resultArrayStringFsError` -> `Result<Array<String>, std.fs.FsError>`.
///
/// Filesystem errors use `LilaFsErrorCode` numeric variant tags, which match the
/// declaration order of `std.fs.FsError` (see the parity test in
/// `LilaIRBoundaryAuditTests`).
public enum IntrinsicTypedResultContract: Equatable, Sendable {
    case optionalString
    case stringArray
    case resultStringFsError
    case resultVoidFsError
    case resultArrayStringFsError
}

extension IRIntrinsic {
    /// Fixed-arity scalar stdlib signature, or `nil` for generic buffer/channel/VM intrinsics.
    public var scalarSignature: LilaIntrinsicSignature? {
        switch self {
        case .trap:
            return LilaIntrinsicSignature([.string], .void)

        case .strLen, .strByteLen:
            return LilaIntrinsicSignature([.string], .int64)
        case .strCharAt:
            return LilaIntrinsicSignature([.string, .int64], .string)
        case .strSlice, .strValidateUtf8Range, .strByteSlice:
            return LilaIntrinsicSignature([.string, .int64, .int64], self == .strValidateUtf8Range ? .void : .string)
        case .strCodePointAt:
            return LilaIntrinsicSignature([.string, .int64], .int64)
        case .strFromCodePoint:
            return LilaIntrinsicSignature([.int64], .string)
        case .strIndexOf:
            return LilaIntrinsicSignature([.string, .string, .int64], .int64)
        case .strLastIndexOf:
            return LilaIntrinsicSignature([.string, .string], .int64)
        case .strToLower, .strToUpper, .strTrim, .strTrimStart, .strTrimEnd:
            return LilaIntrinsicSignature([.string], .string)

        case .floatToString:
            return LilaIntrinsicSignature([.float64], .string)
        case .parseFloatValid:
            return LilaIntrinsicSignature([.string], .bool)
        case .parseFloatValue:
            return LilaIntrinsicSignature([.string], .float64)

        case .mathSqrt, .mathCbrt, .mathSin, .mathCos, .mathTan, .mathAsin, .mathAcos,
             .mathAtan, .mathExp, .mathLn, .mathLog10, .mathLog2,
             .mathFloor, .mathCeil, .mathRound, .mathTrunc:
            return LilaIntrinsicSignature([.float64], .float64)
        case .mathPow, .mathAtan2, .mathHypot, .mathFmod:
            return LilaIntrinsicSignature([.float64, .float64], .float64)
        case .mathIsNaN, .mathIsInfinite, .mathIsFinite:
            return LilaIntrinsicSignature([.float64], .bool)

        case .rngNext, .rngMix:
            return LilaIntrinsicSignature([.uint64], .uint64)
        case .rngToUnitFloat:
            return LilaIntrinsicSignature([.uint64], .float64)

        case .ioWrite, .ioWriteLine, .ioWriteErr, .ioWriteErrLine:
            return LilaIntrinsicSignature([.string], .void, .ioConsole)
        case .ioReadLine:
            return LilaIntrinsicSignature([], .generic(name: "Optional", args: [.string]), [.ioConsole, .blocking])
        case .ioFlush:
            return LilaIntrinsicSignature([], .void, .ioConsole)

        case .fsReadText:
            return LilaIntrinsicSignature([.string], Self.fsResultType(.string), [.ioFileSystem, .blocking])
        case .fsWriteText, .fsAppendText:
            return LilaIntrinsicSignature([.string, .string], Self.fsResultType(.void), [.ioFileSystem, .blocking])
        case .fsExists, .fsIsFile, .fsIsDir:
            return LilaIntrinsicSignature([.string], .bool, [.ioFileSystem, .blocking])
        case .fsRemoveFile, .fsRemoveDir, .fsCreateDirAll:
            return LilaIntrinsicSignature([.string], Self.fsResultType(.void), [.ioFileSystem, .blocking])
        case .fsListDir:
            return LilaIntrinsicSignature(
                [.string],
                Self.fsResultType(.generic(name: LilaStdlibNames.array, args: [.string])),
                [.ioFileSystem, .blocking]
            )

        case .envGet:
            return LilaIntrinsicSignature([.string], .generic(name: "Optional", args: [.string]), .environment)
        case .envSet:
            return LilaIntrinsicSignature([.string, .string], .bool, .environment)
        case .envUnset:
            return LilaIntrinsicSignature([.string], .bool, .environment)
        case .envArgs:
            return LilaIntrinsicSignature([], .generic(name: LilaStdlibNames.array, args: [.string]), .environment)
        case .envCwd:
            return LilaIntrinsicSignature([], Self.fsResultType(.string), .environment)
        case .envSetCwd:
            return LilaIntrinsicSignature([.string], Self.fsResultType(.void), .environment)

        case .timeNowUnixNanos, .timeMonotonicNanos:
            return LilaIntrinsicSignature([], .int64, .time)
        case .timeSleepMillis:
            return LilaIntrinsicSignature([.int64], .void, [.time, .blocking])
        case .randUInt64:
            return LilaIntrinsicSignature([], .uint64, .random)

        // Compiler-generated debug hooks, generic buffer/format/call intrinsics,
        // and channel-family intrinsics are checked/dispatched separately.
        case .debugPrintln, .debugNoOp,
             .bufAlloc, .bufGet, .bufSet, .bufSetMut, .bufClear, .bufClearMut, .bufLen,
             .bufAt, .bufAtMut, .bufSwap, .bufResize, .bufTake,
             .bufShiftRight, .bufShiftLeft, .bufMutDup, .bufEmpty,
             .bufEmptyVal, .moveRootDetach, .moveRootEmpty, .moveRootTake, .moveRootClear, .moveRootAt,
             .formatValue, .builtinCompare, .builtinHash,
             .executeInvocation, .spawnUnchecked, .joinThread,
             .channelOneShotCreate, .channelBounded, .channelRendezvous,
             .channelMpscBounded, .channelMpscRendezvous,
             .channelMpmcBounded, .channelMpmcRendezvous,
             .channelOneShotSend, .channelOneShotRecv,
             .channelSend, .channelTrySend, .channelRecv, .channelTryRecv,
             .channelCloseSender, .channelCloseReceiver,
             .channelSenderIsClosed, .channelReceiverIsClosed,
             .channelMpscCloneSender, .channelMpmcCloneSender, .channelMpmcCloneReceiver,
             .pipeControlCreate, .pipeControlCancel, .pipeControlIsCancelled,
             .pipeControlThrowIfTrapped, .pipeControlDrainAborted,
             .pipeControlRegisterChannel, .pipeControlAttachLastReceiverCancel,
             .pipeRecvAbortable, .pipeRecvAbortablePush,
             .pipeSpawn, .pipeCallSinkGuarded,
             .pipeArrayTakeAt, .pipeOptionalPush,
             .bufEmptyVal, .moveRootDetach, .moveRootEmpty, .moveRootTake, .moveRootClear, .moveRootAt,
             .parallelOffload, .parallelRunInline, .parallelWait, .parallelHasTrap,
             .parallelRethrow, .parallelTakeResult, .parallelPendingDrop,
             .parallelWorkerCount, .parallelArrayTakeAt,
             .parallelScopedMapChunks,
             .parallelScopedForEachChunkMut,
             .parallelScopedMap,
             .parallelScopedForEachMut,
             .parallelScopedJoin,
             .parallelScopedRun,
             .parallelBatchSlice,
             .parallelBatchMove,
             .parallelBatchShouldStop,
             .parallelBatchMarkDecisive:
            return nil
        }
    }

    /// Stable lookup table of scalar stdlib intrinsic signatures keyed by IR name.
    public static let scalarIntrinsicTable: [String: LilaIntrinsicSignature] = {
        var table: [String: LilaIntrinsicSignature] = [:]
        for op in IRIntrinsic.allCases {
            if let sig = op.scalarSignature {
                table[op.rawValue] = sig
            }
        }
        return table
    }()

    private static func fsResultType(_ okType: LilaType) -> LilaType {
        .generic(name: "Result", args: [okType, .custom(LilaStdlibNames.fsError)])
    }

    /// Structured result contract for intrinsics with typed union/optional/array results.
    public var typedResultContract: IntrinsicTypedResultContract? {
        switch self {
        case .ioReadLine, .envGet:
            return .optionalString
        case .envArgs:
            return .stringArray
        case .fsReadText, .envCwd:
            return .resultStringFsError
        case .fsWriteText, .fsAppendText, .fsRemoveFile, .fsRemoveDir,
             .fsCreateDirAll, .envSetCwd:
            return .resultVoidFsError
        case .fsListDir:
            return .resultArrayStringFsError
        case .trap,
             .bufAlloc, .bufGet, .bufSet, .bufSetMut, .bufClear, .bufClearMut, .bufLen,
             .bufAt, .bufAtMut, .bufSwap, .bufResize, .bufTake,
             .bufShiftRight, .bufShiftLeft, .bufMutDup, .bufEmpty,
             .bufEmptyVal, .moveRootDetach, .moveRootEmpty, .moveRootTake, .moveRootClear, .moveRootAt,
             .formatValue, .builtinCompare, .builtinHash,
             .executeInvocation, .spawnUnchecked, .joinThread,
             .debugPrintln, .debugNoOp,
             .strLen, .strByteLen, .strCharAt, .strSlice,
             .strValidateUtf8Range, .strByteSlice, .strCodePointAt, .strFromCodePoint,
             .strIndexOf, .strLastIndexOf, .strToLower, .strToUpper,
             .strTrim, .strTrimStart, .strTrimEnd,
             .floatToString, .parseFloatValid, .parseFloatValue,
             .mathSqrt, .mathCbrt, .mathPow, .mathSin, .mathCos, .mathTan,
             .mathAsin, .mathAcos, .mathAtan, .mathAtan2, .mathHypot,
             .mathExp, .mathLn, .mathLog10, .mathLog2,
             .mathFloor, .mathCeil, .mathRound, .mathTrunc, .mathFmod,
             .mathIsNaN, .mathIsInfinite, .mathIsFinite,
             .rngNext, .rngMix, .rngToUnitFloat,
             .ioWrite, .ioWriteLine, .ioWriteErr, .ioWriteErrLine, .ioFlush,
             .fsExists, .fsIsFile, .fsIsDir,
             .envSet, .envUnset,
             .timeNowUnixNanos, .timeMonotonicNanos, .timeSleepMillis, .randUInt64,
             .channelOneShotCreate, .channelBounded, .channelRendezvous,
             .channelMpscBounded, .channelMpscRendezvous,
             .channelMpmcBounded, .channelMpmcRendezvous,
             .channelOneShotSend, .channelOneShotRecv,
             .channelSend, .channelTrySend, .channelRecv, .channelTryRecv,
             .channelCloseSender, .channelCloseReceiver,
             .channelSenderIsClosed, .channelReceiverIsClosed,
             .channelMpscCloneSender, .channelMpmcCloneSender, .channelMpmcCloneReceiver,
             .pipeControlCreate, .pipeControlCancel, .pipeControlIsCancelled,
             .pipeControlThrowIfTrapped, .pipeControlDrainAborted,
             .pipeControlRegisterChannel, .pipeControlAttachLastReceiverCancel,
             .pipeRecvAbortable, .pipeRecvAbortablePush,
             .pipeSpawn, .pipeCallSinkGuarded,
             .pipeArrayTakeAt, .pipeOptionalPush,
             .bufEmptyVal, .moveRootDetach, .moveRootEmpty, .moveRootTake, .moveRootClear, .moveRootAt,
             .parallelOffload, .parallelRunInline, .parallelWait, .parallelHasTrap,
             .parallelRethrow, .parallelTakeResult, .parallelPendingDrop,
             .parallelWorkerCount, .parallelArrayTakeAt,
             .parallelScopedMapChunks,
             .parallelScopedForEachChunkMut,
             .parallelScopedMap,
             .parallelScopedForEachMut,
             .parallelScopedJoin,
             .parallelScopedRun,
             .parallelBatchSlice,
             .parallelBatchMove,
             .parallelBatchShouldStop,
             .parallelBatchMarkDecisive:
            return nil
        }
    }

    /// Names that may be invoked from stdlib `.lila` source (excludes compiler-synthesized
    /// intrinsics such as `__builtinCompare`, `__executeInvocation`, and debug hooks).
    public static func isSourceCallableStdlibIntrinsicName(_ name: String) -> Bool {
        guard let op = IRIntrinsic(rawValue: name) else { return false }
        switch op {
        case .builtinCompare, .builtinHash,
             .executeInvocation, .spawnUnchecked, .joinThread,
             .debugPrintln, .debugNoOp:
            return false
        case .trap,
             .bufAlloc, .bufGet, .bufSet, .bufSetMut, .bufClear, .bufClearMut, .bufLen,
             .bufAt, .bufAtMut, .bufSwap, .bufResize, .bufTake,
             .bufShiftRight, .bufShiftLeft, .bufMutDup, .bufEmpty,
             .formatValue,
             .strLen, .strByteLen, .strCharAt, .strSlice,
             .strValidateUtf8Range, .strByteSlice, .strCodePointAt, .strFromCodePoint,
             .strIndexOf, .strLastIndexOf, .strToLower, .strToUpper,
             .strTrim, .strTrimStart, .strTrimEnd,
             .floatToString, .parseFloatValid, .parseFloatValue,
             .mathSqrt, .mathCbrt, .mathPow, .mathSin, .mathCos, .mathTan,
             .mathAsin, .mathAcos, .mathAtan, .mathAtan2, .mathHypot,
             .mathExp, .mathLn, .mathLog10, .mathLog2,
             .mathFloor, .mathCeil, .mathRound, .mathTrunc, .mathFmod,
             .mathIsNaN, .mathIsInfinite, .mathIsFinite,
             .rngNext, .rngMix, .rngToUnitFloat,
             .ioWrite, .ioWriteLine, .ioWriteErr, .ioWriteErrLine, .ioReadLine, .ioFlush,
             .fsReadText, .fsWriteText, .fsAppendText, .fsExists, .fsIsFile, .fsIsDir,
             .fsRemoveFile, .fsRemoveDir, .fsCreateDirAll, .fsListDir,
             .envGet, .envSet, .envUnset, .envArgs, .envCwd, .envSetCwd,
             .timeNowUnixNanos, .timeMonotonicNanos, .timeSleepMillis, .randUInt64,
             .channelOneShotCreate, .channelBounded, .channelRendezvous,
             .channelMpscBounded, .channelMpscRendezvous,
             .channelMpmcBounded, .channelMpmcRendezvous,
             .channelOneShotSend, .channelOneShotRecv,
             .channelSend, .channelTrySend, .channelRecv, .channelTryRecv,
             .channelCloseSender, .channelCloseReceiver,
             .channelSenderIsClosed, .channelReceiverIsClosed,
             .channelMpscCloneSender, .channelMpmcCloneSender, .channelMpmcCloneReceiver,
             .pipeControlCreate, .pipeControlCancel, .pipeControlIsCancelled,
             .pipeControlThrowIfTrapped, .pipeControlDrainAborted,
             .pipeControlRegisterChannel, .pipeControlAttachLastReceiverCancel,
             .pipeRecvAbortable, .pipeRecvAbortablePush,
             .pipeSpawn, .pipeCallSinkGuarded,
             .pipeArrayTakeAt, .pipeOptionalPush,
             .bufEmptyVal, .moveRootDetach, .moveRootEmpty, .moveRootTake, .moveRootClear, .moveRootAt,
             .parallelOffload, .parallelRunInline, .parallelWait, .parallelHasTrap,
             .parallelRethrow, .parallelTakeResult, .parallelPendingDrop,
             .parallelWorkerCount, .parallelArrayTakeAt,
             .parallelScopedMapChunks,
             .parallelScopedForEachChunkMut,
             .parallelScopedMap,
             .parallelScopedForEachMut,
             .parallelScopedJoin,
             .parallelScopedRun,
             .parallelBatchSlice,
             .parallelBatchMove,
             .parallelBatchShouldStop,
             .parallelBatchMarkDecisive:
            return true
        }
    }
}

extension IRIntrinsic {
    /// True when executing this intrinsic can observe host/runtime state or
    /// nondeterminism (host IO/env/time/random/fs/threads/channels/pipelines).
    /// Pure scalar intrinsics (including deterministic SplitMix64 helpers) stay false.
    var isHostSensitiveOrNondeterministic: Bool {
        if channelKind != nil || pipeKind != nil || parallelKind != nil {
            return true
        }
        if let signature = scalarSignature {
            return !signature.effects.isPure
        }
        switch self {
        case .debugPrintln, .executeInvocation, .spawnUnchecked, .joinThread,
             .ioWrite, .ioWriteLine, .ioWriteErr, .ioWriteErrLine, .ioReadLine, .ioFlush,
             .fsReadText, .fsWriteText, .fsAppendText, .fsExists, .fsIsFile, .fsIsDir,
             .fsRemoveFile, .fsRemoveDir, .fsCreateDirAll, .fsListDir,
             .envGet, .envSet, .envUnset, .envArgs, .envCwd, .envSetCwd,
             .timeNowUnixNanos, .timeMonotonicNanos, .timeSleepMillis, .randUInt64,
             .channelOneShotCreate, .channelBounded, .channelRendezvous,
             .channelMpscBounded, .channelMpscRendezvous,
             .channelMpmcBounded, .channelMpmcRendezvous,
             .channelOneShotSend, .channelOneShotRecv,
             .channelSend, .channelTrySend, .channelRecv, .channelTryRecv,
             .channelCloseSender, .channelCloseReceiver,
             .channelSenderIsClosed, .channelReceiverIsClosed,
             .channelMpscCloneSender, .channelMpmcCloneSender, .channelMpmcCloneReceiver,
             .pipeControlCreate, .pipeControlCancel, .pipeControlIsCancelled,
             .pipeControlThrowIfTrapped, .pipeControlDrainAborted,
             .pipeControlRegisterChannel, .pipeControlAttachLastReceiverCancel,
             .pipeRecvAbortable, .pipeRecvAbortablePush,
             .pipeSpawn, .pipeCallSinkGuarded,
             .pipeArrayTakeAt, .pipeOptionalPush,
             .bufEmptyVal, .moveRootDetach, .moveRootEmpty, .moveRootTake, .moveRootClear, .moveRootAt,
             .parallelOffload, .parallelRunInline, .parallelWait, .parallelHasTrap,
             .parallelRethrow, .parallelTakeResult, .parallelPendingDrop,
             .parallelWorkerCount, .parallelArrayTakeAt,
             .parallelScopedMapChunks,
             .parallelScopedForEachChunkMut,
             .parallelScopedMap,
             .parallelScopedForEachMut,
             .parallelScopedJoin,
             .parallelScopedRun,
             .parallelBatchSlice,
             .parallelBatchMove,
             .parallelBatchShouldStop,
             .parallelBatchMarkDecisive:
            return true
        case .trap, .bufAlloc, .bufGet, .bufSet, .bufSetMut, .bufClear, .bufClearMut, .bufLen,
             .bufAt, .bufAtMut, .bufSwap, .bufResize, .bufTake,
             .bufShiftRight, .bufShiftLeft, .bufMutDup, .bufEmpty,
             .bufEmptyVal, .moveRootDetach, .moveRootEmpty, .moveRootTake, .moveRootClear, .moveRootAt,
             .formatValue, .builtinCompare, .builtinHash, .debugNoOp,
             .strLen, .strByteLen, .strCharAt, .strSlice,
             .strValidateUtf8Range, .strByteSlice, .strCodePointAt, .strFromCodePoint,
             .strIndexOf, .strLastIndexOf, .strToLower, .strToUpper,
             .strTrim, .strTrimStart, .strTrimEnd,
             .floatToString, .parseFloatValid, .parseFloatValue,
             .mathSqrt, .mathCbrt, .mathPow, .mathSin, .mathCos, .mathTan,
             .mathAsin, .mathAcos, .mathAtan, .mathAtan2, .mathHypot,
             .mathExp, .mathLn, .mathLog10, .mathLog2,
             .mathFloor, .mathCeil, .mathRound, .mathTrunc, .mathFmod,
             .mathIsNaN, .mathIsInfinite, .mathIsFinite,
             .rngNext, .rngMix, .rngToUnitFloat:
            return false
        }
    }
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
        case .bufEmptyVal:
            return IntrinsicDescriptor(result: .bufferOfElement, bufferArgumentMode: nil)
        case .moveRootDetach:
            return IntrinsicDescriptor(result: .moveRootOfElement, bufferArgumentMode: nil)
        case .moveRootEmpty:
            return IntrinsicDescriptor(result: .moveRootOfElement, bufferArgumentMode: nil)
        case .moveRootTake:
            return IntrinsicDescriptor(result: .element, bufferArgumentMode: nil)
        case .moveRootClear:
            return IntrinsicDescriptor(result: .void, bufferArgumentMode: nil)
        case .moveRootAt:
            return IntrinsicDescriptor(result: .constPointerToElement, bufferArgumentMode: nil)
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
        case .ioReadLine, .envGet:
            return IntrinsicDescriptor(result: .optionalString, bufferArgumentMode: nil)
        case .envArgs:
            return IntrinsicDescriptor(result: .arrayOfString, bufferArgumentMode: nil)
        case .fsReadText, .envCwd:
            return IntrinsicDescriptor(result: .resultStringFsError, bufferArgumentMode: nil)
        case .fsWriteText, .fsAppendText, .fsRemoveFile, .fsRemoveDir,
             .fsCreateDirAll, .envSetCwd:
            return IntrinsicDescriptor(result: .resultVoidFsError, bufferArgumentMode: nil)
        case .fsListDir:
            return IntrinsicDescriptor(result: .resultArrayStringFsError, bufferArgumentMode: nil)
        case .fsExists, .fsIsFile, .fsIsDir, .envSet, .envUnset:
            return IntrinsicDescriptor(result: .bool, bufferArgumentMode: nil)
        case .timeNowUnixNanos, .timeMonotonicNanos:
            return IntrinsicDescriptor(result: .int64, bufferArgumentMode: nil)
        case .channelOneShotCreate, .channelBounded, .channelRendezvous,
             .channelMpscBounded, .channelMpscRendezvous,
             .channelMpmcBounded, .channelMpmcRendezvous:
            return IntrinsicDescriptor(result: .channelHandlePair, bufferArgumentMode: nil)
        case .channelMpscCloneSender, .channelMpmcCloneSender, .channelMpmcCloneReceiver:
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
        case .pipeControlCreate:
            return IntrinsicDescriptor(result: .pipeControlHandle, bufferArgumentMode: nil)
        case .pipeControlCancel, .pipeControlThrowIfTrapped, .pipeControlDrainAborted,
             .pipeControlRegisterChannel, .pipeControlAttachLastReceiverCancel:
            return IntrinsicDescriptor(result: .void, bufferArgumentMode: nil)
        case .pipeControlIsCancelled, .pipeRecvAbortablePush, .pipeCallSinkGuarded, .pipeOptionalPush:
            return IntrinsicDescriptor(result: .bool, bufferArgumentMode: nil)
        case .pipeRecvAbortable:
            return IntrinsicDescriptor(result: .namedUnion(LilaStdlibNames.channelsRecvResult), bufferArgumentMode: nil)
        case .pipeSpawn:
            return IntrinsicDescriptor(result: .pointerToThreadHandle, bufferArgumentMode: nil)
        case .pipeArrayTakeAt:
            return IntrinsicDescriptor(result: .element, bufferArgumentMode: nil)
        case .parallelOffload, .parallelRunInline:
            return IntrinsicDescriptor(result: .pendingHandle, bufferArgumentMode: nil)
        case .parallelWait, .parallelRethrow, .parallelPendingDrop,
             .parallelScopedForEachChunkMut,
             .parallelScopedForEachMut,
             .parallelScopedRun,
             .parallelBatchMarkDecisive:
            return IntrinsicDescriptor(result: .void, bufferArgumentMode: nil)
        case .parallelHasTrap,
             .parallelBatchShouldStop:
            return IntrinsicDescriptor(result: .bool, bufferArgumentMode: nil)
        case .parallelTakeResult, .parallelArrayTakeAt:
            return IntrinsicDescriptor(result: .element, bufferArgumentMode: nil)
        case .parallelWorkerCount:
            return IntrinsicDescriptor(result: .int64, bufferArgumentMode: nil)
        case .parallelScopedMapChunks,
             .parallelScopedMap,
             .parallelBatchSlice,
             .parallelBatchMove:
            return IntrinsicDescriptor(result: .arrayOfSecondTypeArg, bufferArgumentMode: nil)
        case .parallelScopedJoin:
            return IntrinsicDescriptor(result: .tupleOfFirstHalfTypeArgs, bufferArgumentMode: nil)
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
        case .moveRootOfElement:
            return .moveRoot(try requireElementType(typeArgs))
        case .optionalString:
            return .generic(name: "Optional", args: [.string])
        case .arrayOfString:
            return .generic(name: LilaStdlibNames.array, args: [.string])
        case .resultStringFsError:
            return Self.fsResultType(.string)
        case .resultVoidFsError:
            return Self.fsResultType(.void)
        case .resultArrayStringFsError:
            return Self.fsResultType(.generic(name: LilaStdlibNames.array, args: [.string]))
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
        case .pipeControlHandle:
            return .pipeControlHandle
        case .pendingHandle:
            return .pendingHandle
        case .arrayOfSecondTypeArg:
            guard typeArgs.count >= 2 else {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: rawValue,
                    expected: 2,
                    actual: typeArgs.count
                )
            }
            return .generic(name: LilaStdlibNames.array, args: [typeArgs[1]])
        case .tupleOfFirstHalfTypeArgs:
            guard typeArgs.count >= 4, typeArgs.count % 2 == 0 else {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: rawValue,
                    expected: 4,
                    actual: typeArgs.count
                )
            }
            let half = typeArgs.count / 2
            return .tuple(Array(typeArgs.prefix(half)))
        case .namedUnion(let baseName):
            return .generic(name: baseName, args: [try requireElementType(typeArgs)])
        }
    }
}
