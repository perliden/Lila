// VMIntrinsicsAndArithmetic.swift
//
// Runtime/comptime intrinsic dispatch (`handleIntrinsic`), reference read/write
// helpers, and arithmetic/unary/numeric conversion operations for `LilaVM`.

import Foundation

extension LilaVM {
    /// Runs a buffer read-modify-write under the buffer's shared identity lock.
    private func withLockedBufferTarget<T>(
        _ ptrTarget: VMPointerTarget,
        _ body: (VMValue) throws -> T
    ) throws -> T {
        let initial = try Self.readPointerTarget(ptrTarget)
        guard case .buffer(_, _, let identity) = initial else {
            return try body(initial)
        }
        identity.lock.lock()
        defer { identity.lock.unlock() }
        return try body(try Self.readPointerTarget(ptrTarget))
    }

    // MARK: - Intrinsics

    private func extractBufferPointerTarget(_ val: VMValue) throws -> VMPointerTarget {
        switch val {
        case .pointer(_, let target): return target
        case .ref(let r): return .ref(r)
        default:
            throw LilaRuntimeError.typeMismatch(expected: "mutable Array", actual: val.typeName(in: module))
        }
    }

    private func comptimeOrRuntime(_ comptimeMessage: String, runtime: @autoclosure () -> Error) -> Error {
        mode.isComptime ? LilaCompileError.comptimeError(comptimeMessage) : runtime()
    }

    private func recordComptimeHostSensitivity(_ op: IRIntrinsic) {
        guard mode.isComptime, op.isHostSensitiveOrNondeterministic,
              case .comptime(let host, _, _) = mode,
              let observer = host as? ComptimeHostSensitivityObserving else {
            return
        }
        observer.recordHostSensitiveStateObservation()
    }

    func trapOrComptime(_ message: String) -> Error {
        comptimeOrRuntime(message, runtime: LilaRuntimeError.trap(message))
    }

    private func integerOverflowError() -> Error {
        comptimeOrRuntime("integer overflow during compile-time evaluation", runtime: LilaRuntimeError.integerOverflow)
    }

    private func divisionByZeroError() -> Error {
        comptimeOrRuntime("division by zero during compile-time evaluation", runtime: LilaRuntimeError.divisionByZero)
    }

    func unwrapPointerOrSelf(_ val: VMValue) throws -> VMValue {
        if case .pointer(_, let target) = val {
            return try Self.readPointerTarget(target)
        }
        return val
    }

    private func requireBufferIndex(_ idx: Int64, count: Int) throws -> Int {
        guard idx >= 0 && idx < Int64(count) else {
            throw trapOrComptime("buffer index \(idx) out of bounds")
        }
        return Int(idx)
    }

    private func bufferElementIRType(_ typeArgs: [LilaType]) throws -> IRType? {
        guard let first = typeArgs.first else { return nil }
        return try module.layouts.lowerType(first)
    }

    /// Replaces one buffer slot, dropping any previous occupant before storing the new value.
    private func setBufferElement(
        _ elems: inout [VMValue?],
        at index: Int,
        to newValue: VMValue?,
        elementType: IRType?
    ) throws {
        if let oldVal = elems[index] {
            enqueueDrop(oldVal, type: elementType)
            try drainDrops()
        }
        elems[index] = newValue
    }

    private func mutateBufferAtTarget(
        _ ptrTarget: VMPointerTarget,
        index: Int64,
        newValue: VMValue?,
        elementType: IRType?
    ) throws {
        try withLockedBufferTarget(ptrTarget) { deref in
            guard case .buffer(var elems, let cap, let identity) = deref else {
                throw LilaRuntimeError.typeMismatch(expected: "Array<Int64>", actual: deref.typeName(in: module))
            }
            let i = try requireBufferIndex(index, count: elems.count)
            try setBufferElement(&elems, at: i, to: newValue, elementType: elementType)
            try Self.writePointerTarget(
                ptrTarget,
                value: .buffer(elements: elems, capacity: cap, identity: identity)
            )
        }
    }

    func consumeInvocationArg(_ val: VMValue) throws -> (fnID: IRFuncID, caps: [VMCaptureCell], args: [VMValue], invBox: VMInvocationBox) {
        guard case .pointer(_, let ptrTarget) = val,
              case .heapBox(let ptrBox) = ptrTarget,
              case .invocation(let invBox) = ptrBox.value else {
            throw LilaRuntimeError.typeMismatch(expected: "single const ptr Invocation", actual: val.typeName(in: module))
        }
        guard let (fnID, caps, invArgs) = invBox.consume() else {
            throw LilaRuntimeError.invalidControlFlow("invocation has already been consumed")
        }
        ptrBox.isCleanedUp = true
        return (fnID, caps, invArgs, invBox)
    }

    func handleIntrinsic(
        op: IRIntrinsic,
        typeArgs: [LilaType],
        args: [VMValue],
        dstReg: IRReg,
        frame: VMCallFrame
    ) throws -> VMSuspension? {
        recordComptimeHostSensitivity(op)
        if let channelOp = op.channelKind {
            return try handleChannelIntrinsic(
                op: channelOp,
                typeArgs: typeArgs,
                args: args,
                dstReg: dstReg,
                frame: frame
            )
        }
        if let pipeOp = op.pipeKind {
            return try handlePipeIntrinsic(
                op: pipeOp,
                typeArgs: typeArgs,
                args: args,
                dstReg: dstReg,
                frame: frame
            )
        }
        if let parallelOp = op.parallelKind {
            return try handleParallelIntrinsic(
                op: parallelOp,
                typeArgs: typeArgs,
                args: args,
                dstReg: dstReg,
                frame: frame
            )
        }
        switch op {
        case .trap:
            guard case .string(let msg) = args[0] else {
                throw LilaRuntimeError.typeMismatch(expected: "String", actual: args[0].typeName(in: module))
            }
            throw trapOrComptime(msg)

        case .debugPrintln:
            let val = try unwrapPointerOrSelf(args[0])
            guard case .string(let text) = val else {
                throw LilaRuntimeError.typeMismatch(expected: "String", actual: val.typeName(in: module))
            }
            if mode.isComptime {
                comptimeObservedExternalSideEffect = true
            }
            runtimeHost.errorOutput(text + "\n")
            frame.registers[dstReg] = .void

        case .debugNoOp:
            frame.registers[dstReg] = .void

        case .bufAlloc:
            guard case .int64(let cap) = args[0] else {
                throw LilaRuntimeError.typeMismatch(expected: "Int64", actual: args[0].typeName(in: module))
            }
            guard cap >= 0 else {
                throw trapOrComptime("negative buffer capacity \(cap)")
            }
            frame.registers[dstReg] = .buffer(elements: Array(repeating: nil, count: Int(cap)), capacity: Int(cap))

        case .bufGet:
            let bufVal = try unwrapPointerOrSelf(args[0])
            guard case .buffer(let elems, _, _) = bufVal, case .int64(let idx) = args[1] else {
                throw LilaRuntimeError.typeMismatch(expected: "Array<Int64>", actual: bufVal.typeName(in: module))
            }
            let i = try requireBufferIndex(idx, count: elems.count)
            guard let val = elems[i] else {
                throw trapOrComptime("read of uninitialized buffer element at index \(idx)")
            }
            frame.registers[dstReg] = val

        case .bufSetMut:
            let ptrTarget = try extractBufferPointerTarget(args[0])
            guard case .int64(let idx) = args[1] else {
                throw LilaRuntimeError.typeMismatch(expected: "Array<Int64>", actual: args[1].typeName(in: module))
            }
            let elementType = try bufferElementIRType(typeArgs)
            try mutateBufferAtTarget(ptrTarget, index: idx, newValue: args[2], elementType: elementType)
            frame.registers[dstReg] = .void

        case .bufSet:
            let elementType = try bufferElementIRType(typeArgs)
            if case .pointer(_, let ptrTarget) = args[0] {
                guard case .int64(let idx) = args[1] else {
                    throw LilaRuntimeError.typeMismatch(expected: "Array<Int64>", actual: args[1].typeName(in: module))
                }
                try mutateBufferAtTarget(ptrTarget, index: idx, newValue: args[2], elementType: elementType)
                frame.registers[dstReg] = .void
                return nil
            }
            guard case .buffer(var elems, let cap, let identity) = args[0], case .int64(let idx) = args[1] else {
                throw LilaRuntimeError.typeMismatch(expected: "Array<Int64>", actual: args[0].typeName(in: module))
            }
            let i = try requireBufferIndex(idx, count: elems.count)
            try setBufferElement(&elems, at: i, to: args[2], elementType: elementType)
            frame.registers[dstReg] = .buffer(elements: elems, capacity: cap, identity: identity)

        case .bufClear:
            guard case .buffer(var elems, let cap, let identity) = args[0], case .int64(let idx) = args[1] else {
                throw LilaRuntimeError.typeMismatch(expected: "Array<Int64>", actual: args[0].typeName(in: module))
            }
            let i = try requireBufferIndex(idx, count: elems.count)
            elems[i] = nil
            frame.registers[dstReg] = .buffer(elements: elems, capacity: cap, identity: identity)

        case .bufClearMut:
            let ptrTarget = try extractBufferPointerTarget(args[0])
            guard case .int64(let idx) = args[1] else {
                throw LilaRuntimeError.typeMismatch(expected: "Array<Int64>", actual: args[1].typeName(in: module))
            }
            let elementType = try bufferElementIRType(typeArgs)
            try mutateBufferAtTarget(ptrTarget, index: idx, newValue: nil, elementType: elementType)
            frame.registers[dstReg] = .void

        case .bufLen:
            let bufVal = try unwrapPointerOrSelf(args[0])
            guard case .buffer(_, let cap, _) = bufVal else {
                throw LilaRuntimeError.typeMismatch(expected: "Array", actual: bufVal.typeName(in: module))
            }
            frame.registers[dstReg] = .int64(Int64(cap))

        case .bufAt, .bufAtMut:
            guard case .pointer(let bufKind, let ptrTarget) = args[0] else {
                throw LilaRuntimeError.typeMismatch(expected: "view Array", actual: args[0].typeName(in: module))
            }
            let bufVal = try Self.readPointerTarget(ptrTarget)
            guard case .buffer(let elems, _, _) = bufVal, case .int64(let idx) = args[1] else {
                throw LilaRuntimeError.typeMismatch(expected: "Array<Int64>", actual: bufVal.typeName(in: module))
            }
            let i = try requireBufferIndex(idx, count: elems.count)
            guard elems[i] != nil else {
                throw trapOrComptime("borrow of uninitialized buffer element at index \(idx)")
            }
            let outMut = (op == .bufAtMut) && bufKind.isMutable
            frame.registers[dstReg] = .pointer(
                kind: .local(isMutable: outMut),
                target: .ref(.bufferElement(parent: ptrTarget.asVMRef, index: i))
            )

        case .bufSwap:
            try swapBufferElements(args: args)
            frame.registers[dstReg] = .void

        case .bufResize:
            try resizeBuffer(args: args)
            frame.registers[dstReg] = .void

        case .bufTake:
            frame.registers[dstReg] = try takeBufferElement(args: args)

        case .bufShiftRight:
            try shiftBufferRight(args: args)
            frame.registers[dstReg] = .void

        case .bufShiftLeft:
            try shiftBufferLeft(args: args)
            frame.registers[dstReg] = .void

        case .bufMutDup:
            frame.registers[dstReg] = args[0]

        case .bufEmpty:
            frame.registers[dstReg] = .pointer(
                kind: .local(isMutable: false),
                target: .heapBox(VMHeapBox(.buffer(elements: [], capacity: 0)))
            )

        case .bufEmptyVal:
            frame.registers[dstReg] = .buffer(elements: [], capacity: 0, identity: VMBufferIdentity.empty)

        case .moveRootDetach:
            frame.registers[dstReg] = try moveRootDetach(args: args)

        case .moveRootEmpty:
            frame.registers[dstReg] = .moveRoot(VMMoveRootBox.empty)

        case .moveRootTake:
            frame.registers[dstReg] = try moveRootTake(args: args)

        case .moveRootClear:
            try moveRootClear(args: args, typeArgs: typeArgs)

        case .moveRootAt:
            frame.registers[dstReg] = try moveRootAt(args: args)

        case .formatValue:
            let str = try args[0].format(in: module, metadata: typeMetadata) { ref in
                try Self.readRefStatic(ref)
            }
            frame.registers[dstReg] = .string(str)

        case .builtinCompare:
            let l = try unwrapPointerOrSelf(args[0])
            let r = try unwrapPointerOrSelf(args[1])
            guard let res = VMValue.builtInCompare(l, r) else {
                throw LilaRuntimeError.typeMismatch(expected: l.typeName(in: module), actual: r.typeName(in: module))
            }
            frame.registers[dstReg] = .int64(res)

        case .builtinHash:
            let v = try unwrapPointerOrSelf(args[0])
            guard let h = VMValue.builtInHash(v) else {
                throw LilaRuntimeError.typeMismatch(expected: "Hashable built-in value", actual: v.typeName(in: module))
            }
            frame.registers[dstReg] = .uint64(h)

        case .executeInvocation:
            if mode.isComptime {
                throw LilaCompileError.comptimeUnsupportedOperation("'__executeInvocation' cannot execute at compile time")
            }
            let (fnID, caps, invArgs, _) = try consumeInvocationArg(args[0])
            let borrowedDrops = collectInvocationBorrowedDrops(funcID: fnID, args: invArgs)
            try pushCallFrame(
                funcID: fnID,
                captures: caps,
                args: invArgs,
                dstReg: dstReg,
                invocationBorrowedDrops: borrowedDrops
            )

        case .spawnUnchecked:
            frame.registers[dstReg] = try spawnUncheckedThread(args: args, typeArgs: typeArgs)

        case .joinThread:
            if mode.isComptime {
                throw LilaCompileError.comptimeUnsupportedOperation("'__joinThread' cannot execute at compile time")
            }
            guard case .pointer(_, let ptrTarget) = args[0],
                  case .heapBox(let ptrBox) = ptrTarget,
                  case .threadHandle(let handleBox) = ptrBox.value else {
                throw LilaRuntimeError.typeMismatch(expected: "single const ptr LiThreadHandle", actual: args[0].typeName(in: module))
            }
            ptrBox.isCleanedUp = true
            return .joinThread(handleBox, dstReg)

        case .channelOneShotCreate, .channelBounded, .channelRendezvous,
             .channelMpscBounded, .channelMpscRendezvous,
             .channelMpmcBounded, .channelMpmcRendezvous,
             .channelOneShotSend, .channelOneShotRecv,
             .channelSend, .channelTrySend, .channelRecv, .channelTryRecv,
             .channelCloseSender, .channelCloseReceiver,
             .channelSenderIsClosed, .channelReceiverIsClosed,
             .channelMpscCloneSender, .channelMpmcCloneSender, .channelMpmcCloneReceiver:
            // Channel-family intrinsics are dispatched above via `op.channelKind`.
            throw LilaRuntimeError.invalidControlFlow("unhandled channel intrinsic '\(op.rawValue)'")

        case .pipeControlCreate, .pipeControlCancel, .pipeControlIsCancelled,
             .pipeControlThrowIfTrapped, .pipeControlDrainAborted,
             .pipeControlRegisterChannel, .pipeControlAttachLastReceiverCancel,
             .pipeRecvAbortable, .pipeRecvAbortablePush,
             .pipeSpawn, .pipeCallSinkGuarded,
             .pipeArrayTakeAt, .pipeOptionalPush:
            // Pipe-family intrinsics are dispatched above via `op.pipeKind`.
            throw LilaRuntimeError.invalidControlFlow("unhandled pipe intrinsic '\(op.rawValue)'")

        case .parallelOffload, .parallelRunInline, .parallelWait, .parallelHasTrap,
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
            // Parallel-family intrinsics are dispatched above via `op.parallelKind`.
            throw LilaRuntimeError.invalidControlFlow("unhandled parallel intrinsic '\(op.rawValue)'")

        case .strLen, .strByteLen, .strCharAt, .strSlice,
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
             .timeNowUnixNanos, .timeMonotonicNanos, .timeSleepMillis, .randUInt64:
            frame.registers[dstReg] = try executeScalarStdlibIntrinsic(op: op, args: args)
        }
        return nil
    }

    private func extractMoveRootBox(_ value: VMValue) throws -> VMMoveRootBox {
        let unwrapped = try unwrapPointerOrSelf(value)
        guard case .moveRoot(let box) = unwrapped else {
            throw LilaRuntimeError.typeMismatch(expected: "__MoveRoot<T>", actual: unwrapped.typeName(in: module))
        }
        return box
    }

    private func moveRootDetach(args: [VMValue]) throws -> VMValue {
        guard args.count == 1 else {
            throw LilaRuntimeError.invalidControlFlow("__moveRootDetach expects one argument")
        }
        let target = try extractMutableArrayTarget(args[0])
        let objVal = try Self.readPointerTarget(target)
        let (tid, fields, region, storageIdx, lenIdx, capIdx) = try unpackArrayFields(objVal)
        guard case .buffer(let elems, let cap, _) = fields[storageIdx] else {
            throw LilaRuntimeError.invalidControlFlow("Array storage field is not a buffer")
        }
        var updated = fields
        updated[storageIdx] = .buffer(elements: [], capacity: 0, identity: VMBufferIdentity())
        updated[lenIdx] = .int64(0)
        updated[capIdx] = .int64(0)
        try Self.writePointerTarget(target, value: .objectVal(typeID: tid, fields: updated, region: region))
        return .moveRoot(VMMoveRootBox(elements: elems, capacity: cap))
    }

    private func requireMoveRootIndex(_ idx: Int64, box: VMMoveRootBox) throws -> Int {
        guard idx >= 0, idx < Int64(box.capacity), idx < Int64(box.elements.count) else {
            throw trapOrComptime("move root index \(idx) out of bounds")
        }
        return Int(idx)
    }

    private func moveRootTake(args: [VMValue]) throws -> VMValue {
        guard args.count == 2 else {
            throw LilaRuntimeError.invalidControlFlow("__moveRootTake expects two arguments")
        }
        let box = try extractMoveRootBox(args[0])
        guard case .int64(let rawIdx) = args[1] else {
            throw LilaRuntimeError.typeMismatch(expected: "Int64", actual: args[1].typeName(in: module))
        }
        box.lock.lock()
        defer { box.lock.unlock() }
        let i = try requireMoveRootIndex(rawIdx, box: box)
        guard let val = box.elements[i] else {
            throw trapOrComptime("take from uninitialized move root slot at index \(rawIdx)")
        }
        box.elements[i] = nil
        return val
    }

    private func moveRootClear(args: [VMValue], typeArgs: [LilaType]) throws {
        guard args.count == 2 else {
            throw LilaRuntimeError.invalidControlFlow("__moveRootClear expects two arguments")
        }
        let box = try extractMoveRootBox(args[0])
        guard case .int64(let rawIdx) = args[1] else {
            throw LilaRuntimeError.typeMismatch(expected: "Int64", actual: args[1].typeName(in: module))
        }
        box.lock.lock()
        let i = try requireMoveRootIndex(rawIdx, box: box)
        let old = box.elements[i]
        box.elements[i] = nil
        box.lock.unlock()
        guard let old else { return }
        let irElemType: IRType?
        if let elemLila = typeArgs.first {
            do {
                irElemType = try module.layouts.lowerType(elemLila)
            } catch {
                throw LilaRuntimeError.invalidControlFlow(
                    "cannot lower move root element type '\(elemLila.descriptionName)': \(error)"
                )
            }
        } else {
            irElemType = nil
        }
        enqueueDrop(old, type: irElemType)
        try drainDrops()
    }

    private func moveRootAt(args: [VMValue]) throws -> VMValue {
        guard args.count == 2 else {
            throw LilaRuntimeError.invalidControlFlow("__moveRootAt expects two arguments")
        }
        let box = try extractMoveRootBox(args[0])
        guard case .int64(let rawIdx) = args[1] else {
            throw LilaRuntimeError.typeMismatch(expected: "Int64", actual: args[1].typeName(in: module))
        }
        box.lock.lock()
        let i = try requireMoveRootIndex(rawIdx, box: box)
        let live = box.elements[i] != nil
        box.lock.unlock()
        guard live else {
            throw trapOrComptime("borrow of uninitialized move root slot at index \(rawIdx)")
        }
        return .pointer(
            kind: .local(isMutable: false),
            target: .ref(.moveRootElement(box: box, index: i))
        )
    }

    private func swapBufferElements(args: [VMValue]) throws {
        let ptrTarget = try extractBufferPointerTarget(args[0])
        try withLockedBufferTarget(ptrTarget) { bufVal in
            guard case .buffer(var elems, let cap, let identity) = bufVal,
                  case .int64(let i) = args[1],
                  case .int64(let j) = args[2] else {
                throw LilaRuntimeError.typeMismatch(expected: "Array<Int64>, Int64", actual: bufVal.typeName(in: module))
            }
            guard i >= 0 && i < Int64(elems.count) && j >= 0 && j < Int64(elems.count) else {
                throw trapOrComptime("buffer swap indices \(i), \(j) out of bounds")
            }
            if i != j {
                elems.swapAt(Int(i), Int(j))
                try Self.writePointerTarget(
                    ptrTarget,
                    value: .buffer(elements: elems, capacity: cap, identity: identity)
                )
            }
        }
    }

    private func resizeBuffer(args: [VMValue]) throws {
        let ptrTarget = try extractBufferPointerTarget(args[0])
        try withLockedBufferTarget(ptrTarget) { deref in
            guard case .buffer(let elems, _, let identity) = deref,
                  case .int64(let len) = args[1],
                  case .int64(let newCap) = args[2] else {
                throw LilaRuntimeError.typeMismatch(expected: "Array<Int64>, Int64", actual: deref.typeName(in: module))
            }
            guard newCap >= 0 && len >= 0 && len <= Int64(elems.count) && len <= newCap else {
                throw trapOrComptime("invalid __bufResize parameters len=\(len) newCap=\(newCap)")
            }
            var newElems: [VMValue?] = Array(repeating: nil, count: Int(newCap))
            for k in 0..<Int(len) {
                newElems[k] = elems[k]
            }
            let newIdentity = (elems.isEmpty && newCap > 0) ? VMBufferIdentity() : identity
            try Self.writePointerTarget(
                ptrTarget,
                value: .buffer(elements: newElems, capacity: Int(newCap), identity: newIdentity)
            )
        }
    }

    private func takeBufferElement(args: [VMValue]) throws -> VMValue {
        let ptrTarget = try extractBufferPointerTarget(args[0])
        return try withLockedBufferTarget(ptrTarget) { bufVal in
            guard case .buffer(var elems, let cap, let identity) = bufVal,
                  case .int64(let idx) = args[1] else {
                throw LilaRuntimeError.typeMismatch(expected: "Array<Int64>, Int64", actual: bufVal.typeName(in: module))
            }
            guard idx >= 0 && idx < Int64(elems.count), let taken = elems[Int(idx)] else {
                throw trapOrComptime("buffer take index \(idx) out of bounds or uninitialized")
            }
            elems[Int(idx)] = nil
            try Self.writePointerTarget(
                ptrTarget,
                value: .buffer(elements: elems, capacity: cap, identity: identity)
            )
            return taken
        }
    }

    private func shiftBufferRight(args: [VMValue]) throws {
        let ptrTarget = try extractBufferPointerTarget(args[0])
        try withLockedBufferTarget(ptrTarget) { bufVal in
            guard case .buffer(var elems, let cap, let identity) = bufVal,
                  case .int64(let fromIdx) = args[1],
                  case .int64(let len) = args[2] else {
                throw LilaRuntimeError.typeMismatch(expected: "Array<Int64>, Int64", actual: bufVal.typeName(in: module))
            }
            guard fromIdx >= 0 && len >= fromIdx && len < Int64(elems.count) else {
                throw trapOrComptime("buffer shiftRight range \(fromIdx)..\(len) out of bounds")
            }
            var k = Int(len)
            while k > Int(fromIdx) {
                elems[k] = elems[k - 1]
                k -= 1
            }
            elems[Int(fromIdx)] = nil
            try Self.writePointerTarget(
                ptrTarget,
                value: .buffer(elements: elems, capacity: cap, identity: identity)
            )
        }
    }

    private func shiftBufferLeft(args: [VMValue]) throws {
        let ptrTarget = try extractBufferPointerTarget(args[0])
        try withLockedBufferTarget(ptrTarget) { bufVal in
            guard case .buffer(var elems, let cap, let identity) = bufVal,
                  case .int64(let fromIdx) = args[1],
                  case .int64(let len) = args[2] else {
                throw LilaRuntimeError.typeMismatch(expected: "Array<Int64>, Int64", actual: bufVal.typeName(in: module))
            }
            guard fromIdx >= 0 && len > fromIdx && len <= Int64(elems.count) else {
                throw trapOrComptime("buffer shiftLeft range \(fromIdx)..\(len) out of bounds")
            }
            var k = Int(fromIdx)
            while k + 1 < Int(len) {
                elems[k] = elems[k + 1]
                k += 1
            }
            elems[Int(len) - 1] = nil
            try Self.writePointerTarget(
                ptrTarget,
                value: .buffer(elements: elems, capacity: cap, identity: identity)
            )
        }
    }

    /// Spawns an unchecked worker task for a one-shot invocation payload.
    ///
    /// Transfer boundary invariants (the sole cross-task handoff for unchecked
    /// `Sendable` VM values/boxes):
    /// - `consumeInvocationArg` atomically consumes the invocation box under its
    ///   lock, so `fnID`, `caps`, and `invArgs` are moved exclusively into the
    ///   detached task; the parent marks the source heap box cleaned up and must
    ///   not touch those captures/args again.
    /// - `sharedModule` is immutable during this run, `sharedGlobals` is the
    ///   lock-protected `VMGlobalStorage`, and `sharedRuntimeHost` is Sendable.
    /// - `handleBox` is the lock-protected `VMThreadHandleBox` shared with the
    ///   joining parent, and `workerVM`/`cleanerVM` are created and used only
    ///   inside this task, so their mutable call stacks/frames never escape.
    /// - Results cross back only through `handleBox` methods or the coordinator,
    ///   never by sharing a worker `VMHeapBox`/`VMCaptureCell`/`VMCallFrame`.
    private func spawnUncheckedThread(args: [VMValue], typeArgs: [LilaType]) throws -> VMValue {
        guard case .runtime(let outputHandler) = mode else {
            throw LilaCompileError.comptimeUnsupportedOperation("'__spawnUnchecked' cannot execute at compile time")
        }
        let resolved = try resolveZeroArgTask(jobArg: args[0], expectedReturnType: typeArgs.first ?? .void)
        let fnID = resolved.funcID
        let caps = resolved.captures
        let invArgs = resolved.args
        let dropAfter = resolved.dropAfterRun
        if channelDebugOwnerTracking {
            for arg in invArgs {
                clearChannelOwnerIDsIfNeeded(in: arg)
            }
            for cell in caps {
                clearChannelOwnerIDsIfNeeded(in: cell.value)
            }
        }
        let coordinator = LilaTaskContext.coordinator ?? LilaThreadCoordinator()
        let (threadId, threadName) = coordinator.allocateThread()
        let handleBox = VMThreadHandleBox(returnType: resolved.returnType, threadName: threadName)
        // Hoist VM state so the detached task never implicitly captures the parent VM (`self`).
        let sharedModule = module
        let sharedGlobals = globals
        let sharedRuntimeHost = runtimeHost
        let sharedChannelDebugOwnerTracking = channelDebugOwnerTracking

        let task = Task.detached(priority: nil) { () async throws -> VMValue in
            return try await LilaTaskContext.$coordinator.withValue(coordinator) {
                try await LilaTaskContext.$threadName.withValue(threadName) {
                    defer { coordinator.unregisterTask(id: threadId) }
                    let workerVM = LilaVM(
                        module: sharedModule,
                        mode: .runtime(output: outputHandler),
                        globals: sharedGlobals,
                        runtimeHost: sharedRuntimeHost,
                        channelDebugOwnerTracking: sharedChannelDebugOwnerTracking
                    )
                    do {
                        let result = try await workerVM.runAsync(funcID: fnID, captures: caps, args: invArgs)
                        if !dropAfter.isEmpty {
                            for borrowed in dropAfter {
                                workerVM.enqueueDrop(borrowed.0, type: borrowed.1)
                            }
                            try await workerVM.drainDropsAsync()
                        }
                        if handleBox.finish(with: result) {
                            // Handle was already detached: run a cleanup drop for the orphaned result!
                            let cleanerVM = LilaVM(
                                module: sharedModule,
                                mode: .runtime(output: outputHandler),
                                globals: sharedGlobals,
                                runtimeHost: sharedRuntimeHost,
                                channelDebugOwnerTracking: sharedChannelDebugOwnerTracking
                            )
                            cleanerVM.enqueueDrop(result)
                            try await cleanerVM.drainDropsAsync()
                        }
                        return result
                    } catch is CancellationError {
                        let err = CancellationError()
                        handleBox.markFailed(with: err)
                        throw err
                    } catch {
                        let wrapped: LilaRuntimeError
                        let capturedSpan = (error as? LilaRuntimeError)?.span
                        if let existing = error as? LilaRuntimeError, case .threadError = existing.kind {
                            wrapped = existing
                        } else {
                            var newError = LilaRuntimeError.threadError(thread: threadName, message: String(describing: error))
                            if let capturedSpan {
                                newError = newError.withSpan(capturedSpan)
                            }
                            wrapped = newError
                        }
                        handleBox.markFailed(with: wrapped)
                        coordinator.recordFatalError(wrapped)
                        throw wrapped
                    }
                }
            }
        }
        handleBox.attachTask(task)
        coordinator.registerCancelableTask(id: threadId) { task.cancel() }
        return .pointer(kind: .single(isMutable: false), target: .heapBox(VMHeapBox(.threadHandle(handleBox))))
    }

    private func scalarValue(from argument: VMValue) throws -> LilaStdlibIntrinsics.ScalarValue {
        let unwrapped = try unwrapPointerOrSelf(argument)
        switch unwrapped {
        case .void: return .void
        case .bool(let b): return .bool(b)
        case .int64(let n): return .int64(n)
        case .uint64(let u): return .uint64(u)
        case .float64(let d): return .float64(d)
        case .string(let s): return .string(s)
        case .int8, .int16, .int32,
             .uint8, .uint16, .uint32,
             .float32, .uninitialized,
             .structVal, .objectVal, .syncObject, .unionVal, .buffer, .moveRoot, .channelHandle,
             .pointer, .invocation, .threadHandle, .ref, .captureCell,
             .function, .closure, .reflectFieldInfo, .reflectVariantInfo, .reflectParamInfo,
             .reflectType, .invocationInfo, .methodReference, .pipeControlHandle, .pendingHandle:
            throw LilaRuntimeError.typeMismatch(
                expected: "scalar intrinsic argument",
                actual: unwrapped.typeName(in: module)
            )
        }
    }

    private func materializeOptionalString(_ value: String?, op: IRIntrinsic) throws -> VMValue {
        guard let meta = typeMetadata.optionalString else {
            throw LilaRuntimeError.invalidControlFlow(
                "missing Optional<String> union layout while materializing intrinsic '\(op.rawValue)'"
            )
        }
        if let value {
            return .unionVal(typeID: meta.unionID, variantIndex: meta.someVariant, fields: [.string(value)])
        }
        return .unionVal(typeID: meta.unionID, variantIndex: meta.noneVariant, fields: [])
    }

    private func materializeArrayString(_ items: [String], op: IRIntrinsic) throws -> VMValue {
        guard let meta = typeMetadata.arrayStringObject,
              let objectInfo = typeMetadata.objectInfo(for: meta.objectID) else {
            throw LilaRuntimeError.invalidControlFlow(
                "missing Array<String> object layout while materializing intrinsic '\(op.rawValue)'"
            )
        }
        guard let lengthField = meta.lengthField, let capacityField = meta.capacityField else {
            throw LilaRuntimeError.invalidControlFlow(
                "malformed Array<String> object layout '\(objectInfo.name)': expected storage, len, and cap fields"
            )
        }
        var fields = Array<VMValue>(repeating: .void, count: objectInfo.fieldNames.count)
        guard meta.storageField >= 0 && meta.storageField < fields.count,
              lengthField >= 0 && lengthField < fields.count,
              capacityField >= 0 && capacityField < fields.count else {
            throw LilaRuntimeError.invalidControlFlow(
                "malformed Array<String> object layout '\(objectInfo.name)': field index out of bounds"
            )
        }
        fields[meta.storageField] = .buffer(
            elements: items.map { Optional(VMValue.string($0)) },
            capacity: items.count
        )
        fields[lengthField] = .int64(Int64(items.count))
        fields[capacityField] = .int64(Int64(items.count))
        return .objectVal(typeID: meta.objectID, fields: fields, region: nil)
    }

    private func materializeFsError(_ error: LilaFsError, path: String?, op: IRIntrinsic) throws -> VMValue {
        guard let unionID = typeMetadata.fsErrorUnionID,
              let unionInfo = typeMetadata.unionInfo(for: unionID) else {
            throw LilaRuntimeError.invalidControlFlow(
                "missing \(LilaStdlibNames.fsError) union layout while materializing intrinsic '\(op.rawValue)'"
            )
        }
        guard let variantIndex = typeMetadata.fsErrorVariantIndexByCode[error.code],
              variantIndex >= 0 && variantIndex < unionInfo.variantNames.count else {
            throw LilaRuntimeError.invalidControlFlow(
                "missing filesystem error variant mapping for \(error.code.variantName) in \(unionInfo.name)"
            )
        }
        let fieldValue: VMValue
        switch error.code {
        case .ioFailure:
            fieldValue = .string(error.detail)
        case .notFound, .permissionDenied, .alreadyExists,
             .isDirectory, .notDirectory, .invalidUtf8:
            fieldValue = .string(path ?? error.detail)
        }
        return .unionVal(typeID: unionID, variantIndex: variantIndex, fields: [fieldValue])
    }

    private func materializeFsResult(
        _ metadata: VMResultMetadata?,
        okFields: [VMValue],
        error: LilaFsError?,
        path: String?,
        op: IRIntrinsic
    ) throws -> VMValue {
        guard let metadata else {
            throw LilaRuntimeError.invalidControlFlow(
                "missing Result<T, FsError> union layout while materializing intrinsic '\(op.rawValue)'"
            )
        }
        if let error {
            let fsError = try materializeFsError(error, path: path, op: op)
            return .unionVal(
                typeID: metadata.unionID,
                variantIndex: metadata.errVariant,
                fields: [fsError]
            )
        }
        return .unionVal(
            typeID: metadata.unionID,
            variantIndex: metadata.okVariant,
            fields: okFields
        )
    }

    private func materializeFileSystemResult(
        _ result: LilaFsResult,
        path: String?,
        op: IRIntrinsic
    ) throws -> VMValue {
        switch result {
        case .failure(let error):
            switch op {
            case .fsReadText, .envCwd:
                return try materializeFsResult(
                    typeMetadata.resultStringFsError,
                    okFields: [],
                    error: error,
                    path: path,
                    op: op
                )
            case .fsWriteText, .fsAppendText, .fsRemoveFile, .fsRemoveDir,
                 .fsCreateDirAll, .envSetCwd:
                return try materializeFsResult(
                    typeMetadata.resultVoidFsError,
                    okFields: [],
                    error: error,
                    path: path,
                    op: op
                )
            case .fsListDir:
                return try materializeFsResult(
                    typeMetadata.resultArrayStringFsError,
                    okFields: [],
                    error: error,
                    path: path,
                    op: op
                )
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
                 .ioWrite, .ioWriteLine, .ioWriteErr, .ioWriteErrLine, .ioReadLine, .ioFlush,
                 .fsExists, .fsIsFile, .fsIsDir,
                 .envGet, .envSet, .envUnset, .envArgs,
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
                throw LilaRuntimeError.invalidControlFlow(
                    "intrinsic '\(op.rawValue)' returned an unexpected filesystem result"
                )
            }
        case .success:
            guard op == .fsWriteText || op == .fsAppendText || op == .fsRemoveFile
                    || op == .fsRemoveDir || op == .fsCreateDirAll else {
                throw LilaRuntimeError.invalidControlFlow(
                    "intrinsic '\(op.rawValue)' returned an unexpected void filesystem success"
                )
            }
            return try materializeFsResult(
                typeMetadata.resultVoidFsError,
                okFields: [],
                error: nil,
                path: path,
                op: op
            )
        case .text(let text):
            guard op == .fsReadText || op == .envCwd else {
                throw LilaRuntimeError.invalidControlFlow(
                    "intrinsic '\(op.rawValue)' returned an unexpected text filesystem result"
                )
            }
            return try materializeFsResult(
                typeMetadata.resultStringFsError,
                okFields: [.string(text)],
                error: nil,
                path: path,
                op: op
            )
        case .entries(let items):
            guard op == .fsListDir else {
                throw LilaRuntimeError.invalidControlFlow(
                    "intrinsic '\(op.rawValue)' returned an unexpected directory listing result"
                )
            }
            let arrayValue = try materializeArrayString(items, op: op)
            return try materializeFsResult(
                typeMetadata.resultArrayStringFsError,
                okFields: [arrayValue],
                error: nil,
                path: path,
                op: op
            )
        }
    }

    private func materializeScalarResult(
        _ scalar: LilaStdlibIntrinsics.ScalarValue,
        op: IRIntrinsic,
        scalarArgs: [LilaStdlibIntrinsics.ScalarValue]
    ) throws -> VMValue {
        switch scalar {
        case .void: return .void
        case .bool(let b): return .bool(b)
        case .int64(let n): return .int64(n)
        case .uint64(let u): return .uint64(u)
        case .float64(let d): return .float64(d)
        case .string(let s): return .string(s)
        case .optionalString(let value):
            return try materializeOptionalString(value, op: op)
        case .stringArray(let items):
            return try materializeArrayString(items, op: op)
        case .fileSystem(let result):
            var path: String? = nil
            if let first = scalarArgs.first, case .string(let s) = first {
                path = s
            }
            return try materializeFileSystemResult(result, path: path, op: op)
        case .currentDirectory(let result):
            guard op == .envCwd else {
                throw LilaRuntimeError.invalidControlFlow(
                    "intrinsic '\(op.rawValue)' returned an unexpected current-directory result"
                )
            }
            let path: String
            switch result {
            case .path(let value): path = value
            }
            return try materializeFsResult(
                typeMetadata.resultStringFsError,
                okFields: [.string(path)],
                error: nil,
                path: nil,
                op: op
            )
        case .operation(let result):
            guard op == .envSetCwd else {
                throw LilaRuntimeError.invalidControlFlow(
                    "intrinsic '\(op.rawValue)' returned an unexpected operation result"
                )
            }
            switch result {
            case .success:
                return try materializeFsResult(
                    typeMetadata.resultVoidFsError,
                    okFields: [],
                    error: nil,
                    path: nil,
                    op: op
                )
            case .failure(let message):
                let error = LilaFsError(code: .ioFailure, detail: message)
                return try materializeFsResult(
                    typeMetadata.resultVoidFsError,
                    okFields: [],
                    error: error,
                    path: nil,
                    op: op
                )
            }
        }
    }

    private func executeScalarStdlibIntrinsic(op: IRIntrinsic, args: [VMValue]) throws -> VMValue {
        let scalarArgs = try args.map { try scalarValue(from: $0) }
        let result: LilaStdlibIntrinsics.ScalarValue
        do {
            if let pureRes = try LilaStdlibIntrinsics.executePureScalarIntrinsic(op, args: scalarArgs) {
                result = pureRes
            } else if mode.isComptime {
                throw LilaCompileError.comptimeUnsupportedOperation("'\(op.rawValue)' cannot execute at compile time")
            } else if let effRes = try LilaStdlibIntrinsics.executeEffectfulScalarIntrinsic(
                op,
                args: scalarArgs,
                host: runtimeHost
            ) {
                result = effRes
            } else {
                throw LilaRuntimeError.undefinedFunction(op.rawValue)
            }
        } catch let trap as LilaIntrinsicTrap {
            switch trap {
            case .trapped(let msg):
                throw comptimeOrRuntime(msg, runtime: LilaRuntimeError.invalidControlFlow("runtime trap: \(msg)"))
            }
        }
        return try materializeScalarResult(result, op: op, scalarArgs: scalarArgs)
    }

    // MARK: - Ref Read/Write

    public static func readPointerTarget(_ target: VMPointerTarget) throws -> VMValue {
        switch target {
        case .heapBox(let b):
            return b.value
        case .regionSlot(let s):
            return try s.region.readSlot(s.slotID)
        case .ref(let r):
            return try readRefStatic(r)
        }
    }

    public static func writePointerTarget(_ target: VMPointerTarget, value: VMValue) throws {
        switch target {
        case .heapBox(let b):
            b.value = value
        case .regionSlot(let s):
            try s.region.writeSlot(s.slotID, value: value)
        case .ref(let r):
            try writeRefStatic(r, value: value)
        }
    }

    private static func rootFrameSlot(for ref: VMRef) -> VMRegisterSlot? {
        switch ref {
        case .frameReg(let frame, let reg):
            return frame.registers.slot(at: reg)
        case .field(let parent, _), .bufferElement(let parent, _):
            return rootFrameSlot(for: parent)
        case .global, .captureCell, .heapBox, .regionSlot, .syncBoxField, .moveRootElement:
            return nil
        }
    }

    public static func readRefStatic(_ ref: VMRef) throws -> VMValue {
        if let slot = rootFrameSlot(for: ref) {
            slot.pointerLock.lock()
            defer { slot.pointerLock.unlock() }
            return try readRefStaticUnlocked(ref)
        }
        return try readRefStaticUnlocked(ref)
    }

    private static func readRefStaticUnlocked(_ ref: VMRef) throws -> VMValue {
        switch ref {
        case .frameReg(let frame, let reg):
            return frame.registers[reg]
        case .global(let storage, let gid):
            return storage.get(gid) ?? .void
        case .captureCell(let cell):
            return cell.value
        case .heapBox(let box):
            return box.value
        case .regionSlot(let s):
            return try s.region.readSlot(s.slotID)
        case .syncBoxField(let box, let idx):
            return try box.getField(idx)
        case .field(let parent, let idx):
            return try readField(parent: parent, index: idx)
        case .bufferElement(let parent, let idx):
            return try readBufferElement(parent: parent, index: idx)
        case .moveRootElement(let box, let idx):
            box.lock.lock()
            defer { box.lock.unlock() }
            guard idx >= 0 && idx < box.elements.count, let val = box.elements[idx] else {
                throw LilaRuntimeError.trap("read of uninitialized move root element at index \(idx)")
            }
            return val
        }
    }

    private static func readField(parent: VMRef, index idx: Int) throws -> VMValue {
        let pVal = try readRefStatic(parent)
        switch pVal {
        case .structVal(_, let fields), .objectVal(_, let fields, _):
            guard idx >= 0 && idx < fields.count else {
                throw LilaRuntimeError.invalidControlFlow("field index \(idx) out of bounds")
            }
            return fields[idx]
        case .unionVal(_, _, let fields):
            guard idx >= 0 && idx < fields.count else {
                throw LilaRuntimeError.invalidControlFlow("field index \(idx) out of bounds")
            }
            return fields[idx]
        case .syncObject(_, let box):
            return try box.getField(idx)
        default:
            throw LilaRuntimeError.typeMismatch(expected: "struct or object", actual: "non-aggregate")
        }
    }

    private static func readBufferElement(parent: VMRef, index idx: Int) throws -> VMValue {
        let initial = try readRefStatic(parent)
        guard case .buffer(_, _, let identity) = initial else {
            throw LilaRuntimeError.trap("invalid buffer element borrow read at index \(idx)")
        }
        identity.lock.lock()
        defer { identity.lock.unlock() }
        let pVal = try readRefStatic(parent)
        guard case .buffer(let freshElems, _, _) = pVal,
              idx >= 0 && idx < freshElems.count,
              let val = freshElems[idx] else {
            throw LilaRuntimeError.trap("invalid buffer element borrow read at index \(idx)")
        }
        return val
    }

    public static func writeRefStatic(_ ref: VMRef, value: VMValue) throws {
        if let slot = rootFrameSlot(for: ref) {
            slot.pointerLock.lock()
            defer { slot.pointerLock.unlock() }
            return try writeRefStaticUnlocked(ref, value: value)
        }
        return try writeRefStaticUnlocked(ref, value: value)
    }

    private static func writeRefStaticUnlocked(_ ref: VMRef, value: VMValue) throws {
        switch ref {
        case .frameReg(let frame, let reg):
            frame.registers[reg] = value
        case .global(let storage, let gid):
            storage.set(gid, value: value)
        case .captureCell(let cell):
            cell.value = value
        case .heapBox(let box):
            box.value = value
        case .regionSlot(let s):
            try s.region.writeSlot(s.slotID, value: value)
        case .syncBoxField(let box, let idx):
            try box.setField(idx, value: value)
        case .field(let parent, let idx):
            try writeField(parent: parent, index: idx, value: value)
        case .bufferElement(let parent, let idx):
            try writeBufferElement(parent: parent, index: idx, value: value)
        case .moveRootElement(let box, let idx):
            box.lock.lock()
            defer { box.lock.unlock() }
            guard idx >= 0 && idx < box.elements.count else {
                throw LilaRuntimeError.trap("invalid move root element write at index \(idx)")
            }
            box.elements[idx] = value
        }
    }

    private static func writeField(parent: VMRef, index idx: Int, value: VMValue) throws {
        let pVal = try readRefStatic(parent)
        switch pVal {
        case .structVal(let tid, var fields):
            guard idx >= 0 && idx < fields.count else {
                throw LilaRuntimeError.invalidControlFlow("field index \(idx) out of bounds")
            }
            fields[idx] = value
            try writeRefStatic(parent, value: .structVal(typeID: tid, fields: fields))
        case .objectVal(let tid, var fields, let region):
            guard idx >= 0 && idx < fields.count else {
                throw LilaRuntimeError.invalidControlFlow("field index \(idx) out of bounds")
            }
            fields[idx] = value
            try writeRefStatic(parent, value: .objectVal(typeID: tid, fields: fields, region: region))
        case .unionVal(let tid, let variantIndex, var fields):
            guard idx >= 0 && idx < fields.count else {
                throw LilaRuntimeError.invalidControlFlow("field index \(idx) out of bounds")
            }
            fields[idx] = value
            try writeRefStatic(parent, value: .unionVal(typeID: tid, variantIndex: variantIndex, fields: fields))
        case .syncObject(_, let box):
            try box.setField(idx, value: value)
        default:
            throw LilaRuntimeError.typeMismatch(expected: "struct or object", actual: "non-aggregate")
        }
    }

    private static func writeBufferElement(parent: VMRef, index idx: Int, value: VMValue) throws {
        let initial = try readRefStatic(parent)
        guard case .buffer(_, _, let identity) = initial else {
            throw LilaRuntimeError.trap("invalid buffer element borrow write at index \(idx)")
        }
        identity.lock.lock()
        defer { identity.lock.unlock() }
        let pVal = try readRefStatic(parent)
        guard case .buffer(var elems, let cap, _) = pVal, idx >= 0 && idx < elems.count else {
            throw LilaRuntimeError.trap("invalid buffer element borrow write at index \(idx)")
        }
        elems[idx] = value
        try writeRefStatic(
            parent,
            value: .buffer(elements: elems, capacity: cap, identity: identity)
        )
    }

    // MARK: - Arithmetic, Unary & Numeric Conversion Helpers

    func vmValue(from c: IRConst) -> VMValue {
        switch c {
        case .int8(let v): return .int8(v)
        case .int16(let v): return .int16(v)
        case .int32(let v): return .int32(v)
        case .int64(let v): return .int64(v)
        case .uint8(let v): return .uint8(v)
        case .uint16(let v): return .uint16(v)
        case .uint32(let v): return .uint32(v)
        case .uint64(let v): return .uint64(v)
        case .float32(let v): return .float32(v)
        case .float64(let v): return .float64(v)
        case .string(let s): return .string(s)
        case .bool(let b): return .bool(b)
        case .void: return .void
        case .uninitialized: return .uninitialized
        case .invocationInfo(let d): return .invocationInfo(d.lilaInvocationDescriptor)
        case .methodReference(let key): return .methodReference(key)
        }
    }

    private func checkedNegate<T: SignedInteger & FixedWidthInteger>(_ n: T) throws -> T {
        let (res, ov) = (0 as T).subtractingReportingOverflow(n)
        if ov {
            throw integerOverflowError()
        }
        return res
    }

    func evalUnary(_ op: IRUnaryOp, _ val: VMValue) throws -> VMValue {
        switch op {
        case .not:
            guard case .bool(let b) = val else {
                throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: val.typeName(in: module))
            }
            return .bool(!b)
        case .bitNot:
            switch val {
            case .int8(let n): return .int8(~n)
            case .int16(let n): return .int16(~n)
            case .int32(let n): return .int32(~n)
            case .int64(let n): return .int64(~n)
            case .uint8(let n): return .uint8(~n)
            case .uint16(let n): return .uint16(~n)
            case .uint32(let n): return .uint32(~n)
            case .uint64(let n): return .uint64(~n)
            default:
                throw LilaRuntimeError.typeMismatch(expected: "integer", actual: val.typeName(in: module))
            }
        case .negate:
            switch val {
            case .int8(let n): return .int8(try checkedNegate(n))
            case .int16(let n): return .int16(try checkedNegate(n))
            case .int32(let n): return .int32(try checkedNegate(n))
            case .int64(let n): return .int64(try checkedNegate(n))
            case .float32(let f): return .float32(-f)
            case .float64(let d): return .float64(-d)
            default:
                throw LilaRuntimeError.typeMismatch(expected: "signed numeric type", actual: val.typeName(in: module))
            }
        }
    }

    private func checkedIntBinary<T: FixedWidthInteger>(_ op: IRBinaryOp, _ l: T, _ r: T, typeName: String) throws -> T {
        func shiftErr() -> Error {
            comptimeOrRuntime(
                "shift amount '\(r)' is out of range for '\(typeName)' (valid range: 0..<\(T.bitWidth))",
                runtime: LilaRuntimeError.invalidShiftAmount(amount: String(r), type: typeName, bitWidth: T.bitWidth)
            )
        }
        switch op {
        case .add:
            let (res, ov) = l.addingReportingOverflow(r)
            if ov { throw integerOverflowError() }
            return res
        case .subtract:
            let (res, ov) = l.subtractingReportingOverflow(r)
            if ov { throw integerOverflowError() }
            return res
        case .multiply:
            let (res, ov) = l.multipliedReportingOverflow(by: r)
            if ov { throw integerOverflowError() }
            return res
        case .intDivide:
            if r == 0 { throw divisionByZeroError() }
            let (res, ov) = l.dividedReportingOverflow(by: r)
            if ov { throw integerOverflowError() }
            return res
        case .intModulo:
            if r == 0 { throw divisionByZeroError() }
            let (res, ov) = l.remainderReportingOverflow(dividingBy: r)
            if ov { throw integerOverflowError() }
            return res
        case .bitAnd:
            return l & r
        case .bitOr:
            return l | r
        case .bitXor:
            return l ^ r
        case .shl:
            guard let shift = LilaIntegerOps.validateShiftAmount(r) else { throw shiftErr() }
            return LilaIntegerOps.logicalLeftShift(l, by: shift)
        case .shr:
            guard let shift = LilaIntegerOps.validateShiftAmount(r) else { throw shiftErr() }
            return LilaIntegerOps.logicalRightShift(l, by: shift)
        case .divide, .concat, .equal, .notEqual,
             .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual,
             .logicalAnd, .logicalOr, .logicalXor:
            throw LilaRuntimeError.invalidControlFlow("unexpected int op")
        }
    }

    private func floatBinary<T: FloatingPoint>(_ op: IRBinaryOp, _ l: T, _ r: T) throws -> T {
        switch op {
        case .add: return l + r
        case .subtract: return l - r
        case .multiply: return l * r
        case .divide:
            if r == 0 {
                throw divisionByZeroError()
            }
            return l / r
        case .intDivide, .intModulo, .concat, .equal, .notEqual,
             .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual,
             .logicalAnd, .logicalOr, .logicalXor,
             .bitAnd, .bitOr, .bitXor, .shl, .shr:
            throw LilaRuntimeError.invalidControlFlow("unexpected float op")
        }
    }

    private func compareValues<T: Comparable>(_ op: IRBinaryOp, _ l: T, _ r: T) -> Bool {
        switch op {
        case .lessThan: return l < r
        case .lessThanOrEqual: return l <= r
        case .greaterThan: return l > r
        case .greaterThanOrEqual: return l >= r
        case .add, .subtract, .multiply, .divide, .intDivide, .intModulo, .concat,
             .equal, .notEqual, .logicalAnd, .logicalOr, .logicalXor,
             .bitAnd, .bitOr, .bitXor, .shl, .shr:
            return false
        }
    }

    private func valuesAreEqual(_ lhs: VMValue, _ rhs: VMValue) throws -> Bool {
        try VMValue.equals(lhs, rhs, module: module, metadata: typeMetadata) { ref in
            try Self.readRefStatic(ref)
        }
    }

    private func applyIntegerBinary(_ op: IRBinaryOp, _ lhs: VMValue, _ rhs: VMValue) throws -> VMValue? {
        switch (lhs, rhs) {
        case (.int8(let l), .int8(let r)): return .int8(try checkedIntBinary(op, l, r, typeName: "Int8"))
        case (.int16(let l), .int16(let r)): return .int16(try checkedIntBinary(op, l, r, typeName: "Int16"))
        case (.int32(let l), .int32(let r)): return .int32(try checkedIntBinary(op, l, r, typeName: "Int32"))
        case (.int64(let l), .int64(let r)): return .int64(try checkedIntBinary(op, l, r, typeName: "Int64"))
        case (.uint8(let l), .uint8(let r)): return .uint8(try checkedIntBinary(op, l, r, typeName: "UInt8"))
        case (.uint16(let l), .uint16(let r)): return .uint16(try checkedIntBinary(op, l, r, typeName: "UInt16"))
        case (.uint32(let l), .uint32(let r)): return .uint32(try checkedIntBinary(op, l, r, typeName: "UInt32"))
        case (.uint64(let l), .uint64(let r)): return .uint64(try checkedIntBinary(op, l, r, typeName: "UInt64"))
        default: return nil
        }
    }

    func evalBinary(_ op: IRBinaryOp, _ lhs: VMValue, _ rhs: VMValue) throws -> VMValue {
        switch op {
        case .add, .subtract, .multiply:
            if let res = try applyIntegerBinary(op, lhs, rhs) { return res }
            switch (lhs, rhs) {
            case (.float32(let l), .float32(let r)): return .float32(try floatBinary(op, l, r))
            case (.float64(let l), .float64(let r)): return .float64(try floatBinary(op, l, r))
            default:
                throw LilaRuntimeError.typeMismatch(expected: lhs.typeName(in: module), actual: rhs.typeName(in: module))
            }
        case .divide:
            switch (lhs, rhs) {
            case (.float32(let l), .float32(let r)): return .float32(try floatBinary(op, l, r))
            case (.float64(let l), .float64(let r)): return .float64(try floatBinary(op, l, r))
            default:
                throw LilaRuntimeError.typeMismatch(expected: "FloatingPoint", actual: lhs.typeName(in: module))
            }
        case .intDivide, .intModulo, .bitAnd, .bitOr, .bitXor, .shl, .shr:
            if let res = try applyIntegerBinary(op, lhs, rhs) { return res }
            throw LilaRuntimeError.typeMismatch(expected: "integer", actual: lhs.typeName(in: module))
        case .logicalXor:
            guard case .bool(let l) = lhs, case .bool(let r) = rhs else {
                throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: lhs.typeName(in: module))
            }
            return .bool(l != r)
        case .concat:
            guard case .string(let l) = lhs, case .string(let r) = rhs else {
                throw LilaRuntimeError.typeMismatch(expected: "String", actual: lhs.typeName(in: module))
            }
            return .string(l + r)
        case .equal:
            return .bool(try valuesAreEqual(lhs, rhs))
        case .notEqual:
            return .bool(try !valuesAreEqual(lhs, rhs))
        case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
            switch (lhs, rhs) {
            case (.int8(let l), .int8(let r)): return .bool(compareValues(op, l, r))
            case (.int16(let l), .int16(let r)): return .bool(compareValues(op, l, r))
            case (.int32(let l), .int32(let r)): return .bool(compareValues(op, l, r))
            case (.int64(let l), .int64(let r)): return .bool(compareValues(op, l, r))
            case (.uint8(let l), .uint8(let r)): return .bool(compareValues(op, l, r))
            case (.uint16(let l), .uint16(let r)): return .bool(compareValues(op, l, r))
            case (.uint32(let l), .uint32(let r)): return .bool(compareValues(op, l, r))
            case (.uint64(let l), .uint64(let r)): return .bool(compareValues(op, l, r))
            case (.float32(let l), .float32(let r)): return .bool(compareValues(op, l, r))
            case (.float64(let l), .float64(let r)): return .bool(compareValues(op, l, r))
            default:
                throw LilaRuntimeError.typeMismatch(expected: "numeric", actual: lhs.typeName(in: module))
            }
        case .logicalAnd, .logicalOr:
            throw LilaRuntimeError.invalidControlFlow("logical ops are lowered to branches")
        }
    }

    private func convertInt<S: BinaryInteger, T: FixedWidthInteger>(_ src: S, from: String, to: T.Type, toName: String) throws -> T {
        guard let converted = T(exactly: src) else {
            throw comptimeOrRuntime("conversion overflow to '\(toName)'", runtime: LilaRuntimeError.conversionOverflow(from: from, to: toName))
        }
        return converted
    }

    private func numericDiagnosticName(_ target: IRType) -> String {
        target.lilaDiagnosticName
    }

    private func convertFloatToInt(_ d: Double, from: String, to target: IRType) throws -> VMValue {
        func ovErr() -> Error {
            let targetName = numericDiagnosticName(target)
            return comptimeOrRuntime(
                "conversion overflow to '\(targetName)'",
                runtime: LilaRuntimeError.conversionOverflow(from: from, to: targetName)
            )
        }
        guard d.isFinite else { throw ovErr() }
        let truncated = d.rounded(.towardZero)
        switch target {
        case .int8:
            guard truncated >= -128.0 && truncated <= 127.0 else { throw ovErr() }
            return .int8(Int8(truncated))
        case .int16:
            guard truncated >= -32768.0 && truncated <= 32767.0 else { throw ovErr() }
            return .int16(Int16(truncated))
        case .int32:
            guard truncated >= -2147483648.0 && truncated <= 2147483647.0 else { throw ovErr() }
            return .int32(Int32(truncated))
        case .int64:
            guard truncated >= -9223372036854775808.0 && truncated < 9223372036854775808.0 else { throw ovErr() }
            return .int64(Int64(truncated))
        case .uint8:
            guard d >= 0.0 && truncated <= 255.0 else { throw ovErr() }
            return .uint8(UInt8(truncated))
        case .uint16:
            guard d >= 0.0 && truncated <= 65535.0 else { throw ovErr() }
            return .uint16(UInt16(truncated))
        case .uint32:
            guard d >= 0.0 && truncated <= 4294967295.0 else { throw ovErr() }
            return .uint32(UInt32(truncated))
        case .uint64:
            guard d >= 0.0 && truncated < 18446744073709551616.0 else { throw ovErr() }
            return .uint64(UInt64(truncated))
        default:
            throw LilaRuntimeError.typeMismatch(expected: numericDiagnosticName(target), actual: from)
        }
    }

    private func convertFromInteger<S: BinaryInteger>(_ src: S, fromName: String, to target: IRType) throws -> VMValue {
        switch target {
        case .int8: return .int8(try convertInt(src, from: fromName, to: Int8.self, toName: "Int8"))
        case .int16: return .int16(try convertInt(src, from: fromName, to: Int16.self, toName: "Int16"))
        case .int32: return .int32(try convertInt(src, from: fromName, to: Int32.self, toName: "Int32"))
        case .int64: return .int64(try convertInt(src, from: fromName, to: Int64.self, toName: "Int64"))
        case .uint8: return .uint8(try convertInt(src, from: fromName, to: UInt8.self, toName: "UInt8"))
        case .uint16: return .uint16(try convertInt(src, from: fromName, to: UInt16.self, toName: "UInt16"))
        case .uint32: return .uint32(try convertInt(src, from: fromName, to: UInt32.self, toName: "UInt32"))
        case .uint64: return .uint64(try convertInt(src, from: fromName, to: UInt64.self, toName: "UInt64"))
        case .float32: return .float32(Float(src))
        case .float64: return .float64(Double(src))
        default:
            throw LilaRuntimeError.typeMismatch(expected: numericDiagnosticName(target), actual: fromName)
        }
    }

    func convertNumeric(_ value: VMValue, to target: IRType) throws -> VMValue {
        switch value {
        case .int8(let v):
            if target == .int8 { return value }
            return try convertFromInteger(v, fromName: "Int8", to: target)
        case .int16(let v):
            if target == .int16 { return value }
            return try convertFromInteger(v, fromName: "Int16", to: target)
        case .int32(let v):
            if target == .int32 { return value }
            return try convertFromInteger(v, fromName: "Int32", to: target)
        case .int64(let v):
            if target == .int64 { return value }
            return try convertFromInteger(v, fromName: "Int64", to: target)
        case .uint8(let v):
            if target == .uint8 { return value }
            return try convertFromInteger(v, fromName: "UInt8", to: target)
        case .uint16(let v):
            if target == .uint16 { return value }
            return try convertFromInteger(v, fromName: "UInt16", to: target)
        case .uint32(let v):
            if target == .uint32 { return value }
            return try convertFromInteger(v, fromName: "UInt32", to: target)
        case .uint64(let v):
            if target == .uint64 { return value }
            return try convertFromInteger(v, fromName: "UInt64", to: target)
        case .float32(let f):
            if target == .float32 { return value }
            if target == .float64 { return .float64(Double(f)) }
            return try convertFloatToInt(Double(f), from: "Float32", to: target)
        case .float64(let d):
            if target == .float64 { return value }
            if target == .float32 {
                let f = Float(d)
                if d.isFinite && !f.isFinite {
                    if mode.isComptime { throw LilaCompileError.comptimeError("conversion overflow to 'Float32'") }
                    throw LilaRuntimeError.conversionOverflow(from: "Float64", to: "Float32")
                }
                return .float32(f)
            }
            return try convertFloatToInt(d, from: "Float64", to: target)
        default:
            throw LilaRuntimeError.typeMismatch(expected: "numeric", actual: value.typeName(in: module))
        }
    }
}
