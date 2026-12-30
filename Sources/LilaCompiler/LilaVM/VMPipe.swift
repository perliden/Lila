// VMPipe.swift
//
// Runtime state and intrinsic handlers for `std.parallel.pipe`:
// - `VMPipeControlBox`: cancellation flag, first worker trap capture, sink trap
//   capture, registered internal channels, and abort waiter hooks.
// - `spawnPipeWorker`: trap-capturing worker wrapper mirroring `spawnUncheckedThread`
//   without raising coordinator-level fatal errors.
// - Abortable receive, abortable receive+push, guarded sink call, O(1) array
//   move-drain (`__pipeArrayTakeAt`), and optional move-push (`__pipeOptionalPush`).

import Foundation

/// Lock-protected shared cancellation and trap state for one `std.parallel.pipe` chain.
///
/// Thread-safe (`@unchecked Sendable`): every mutable field is read and written
/// exclusively while holding `lock`. Channel locks are never acquired while
/// holding `lock` (callers snapshot arrays/callbacks and invoke them after unlock).
public final class VMPipeControlBox: @unchecked Sendable {
    private struct RegisteredChannel {
        let state: VMChannelState
        let elementType: LilaType
    }

    private let lock = NSLock()
    private var cancelled: Bool = false
    private var firstTrap: Error?
    private var sinkTrap: Error?
    private var registeredChannels: [RegisteredChannel] = []
    private var registeredIDs: Set<ObjectIdentifier> = []
    private var nextWaiterID: UInt64 = 1
    private var abortWaiters: [UInt64: @Sendable () -> Void] = [:]

    public init() {}

    func cancel() {
        lock.lock()
        cancelled = true
        let channels = registeredChannels
        let waiters = Array(abortWaiters.values)
        abortWaiters.removeAll(keepingCapacity: true)
        lock.unlock()

        for entry in channels {
            entry.state.abort()
        }
        for waiter in waiters {
            waiter()
        }
    }

    func isCancelled() -> Bool {
        lock.lock()
        let flag = cancelled
        lock.unlock()
        return flag
    }

    func registerChannel(_ state: VMChannelState, elementType: LilaType) {
        let id = ObjectIdentifier(state)
        lock.lock()
        if registeredIDs.insert(id).inserted {
            registeredChannels.append(RegisteredChannel(state: state, elementType: elementType))
        }
        let alreadyCancelled = cancelled
        lock.unlock()
        if alreadyCancelled {
            state.abort()
        }
    }

    func registerAbortWaiter(_ callback: @escaping @Sendable () -> Void) -> UInt64? {
        lock.lock()
        if cancelled {
            lock.unlock()
            return nil
        }
        let id = nextWaiterID
        nextWaiterID &+= 1
        abortWaiters[id] = callback
        lock.unlock()
        return id
    }

    func unregisterAbortWaiter(_ id: UInt64) {
        lock.lock()
        abortWaiters.removeValue(forKey: id)
        lock.unlock()
    }

    func recordFirstTrap(_ error: Error) {
        lock.lock()
        if firstTrap == nil {
            firstTrap = error
        }
        lock.unlock()
    }

    func recordSinkTrap(_ error: Error) {
        lock.lock()
        if sinkTrap == nil {
            sinkTrap = error
        }
        lock.unlock()
    }

    func trapToThrow() -> Error? {
        lock.lock()
        let err = sinkTrap ?? firstTrap
        lock.unlock()
        return err
    }

    func drainAbortedChannels() -> [(elementType: LilaType, values: [VMValue])] {
        lock.lock()
        let snapshot = registeredChannels
        lock.unlock()
        var results: [(elementType: LilaType, values: [VMValue])] = []
        for entry in snapshot {
            let drained = entry.state.drainBufferedIfAborted()
            if !drained.isEmpty {
                results.append((entry.elementType, drained))
            }
        }
        return results
    }
}

extension LilaVM {
    func handlePipeIntrinsic(
        op: IRPipeIntrinsic,
        typeArgs: [LilaType],
        args: [VMValue],
        dstReg: IRReg,
        frame: VMCallFrame
    ) throws -> VMSuspension? {
        if mode.isComptime {
            throw LilaCompileError.comptimeUnsupportedOperation("'\(op.rawValue)' cannot execute at compile time")
        }
        switch op {
        case .pipeControlCreate:
            frame.registers[dstReg] = .pipeControlHandle(VMPipeControlBox())

        case .pipeControlCancel:
            let ctrl = try extractPipeControl(args[0])
            ctrl.cancel()
            frame.registers[dstReg] = .void

        case .pipeControlIsCancelled:
            let ctrl = try extractPipeControl(args[0])
            frame.registers[dstReg] = .bool(ctrl.isCancelled())

        case .pipeControlThrowIfTrapped:
            let ctrl = try extractPipeControl(args[0])
            if let err = ctrl.trapToThrow() {
                throw err
            }
            frame.registers[dstReg] = .void

        case .pipeControlDrainAborted:
            let ctrl = try extractPipeControl(args[0])
            let batches = ctrl.drainAbortedChannels()
            frame.registers[dstReg] = .void
            for batch in batches {
                try scheduleDroppedPipeValues(batch.values, elementType: batch.elementType)
            }

        case .pipeControlRegisterChannel:
            let elemType = try pipeElementType(typeArgs, op: op)
            let ctrl = try extractPipeControl(args[0])
            let ep = try extractPipeChannelEndpoint(from: args[1])
            ctrl.registerChannel(ep.state, elementType: elemType)
            frame.registers[dstReg] = .void

        case .pipeControlAttachLastReceiverCancel:
            let ctrl = try extractPipeControl(args[0])
            let ep = try extractPipeChannelEndpoint(from: args[1])
            ep.state.setOnLastReceiverDrop(ctrl)
            frame.registers[dstReg] = .void

        case .pipeRecvAbortable:
            let ctrl = try extractPipeControl(args[0])
            let ep = try extractPipeChannelEndpoint(from: args[1])
            return .pipeRecvAbortable(control: ctrl, endpoint: ep, typeArgs: typeArgs, dstReg: dstReg)

        case .pipeRecvAbortablePush:
            let ctrl = try extractPipeControl(args[0])
            let ep = try extractPipeChannelEndpoint(from: args[1])
            return .pipeRecvAbortablePush(control: ctrl, endpoint: ep, arrayArg: args[2], typeArgs: typeArgs, dstReg: dstReg)

        case .pipeSpawn:
            let ctrl = try extractPipeControl(args[0])
            frame.registers[dstReg] = try spawnPipeWorker(control: ctrl, invocationArg: args[1])

        case .pipeCallSinkGuarded:
            let ctrl = try extractPipeControl(args[0])
            return .pipeCallSink(control: ctrl, sink: args[1], item: args[2], dstReg: dstReg)

        case .pipeArrayTakeAt:
            frame.registers[dstReg] = try pipeArrayTakeAt(arrayArg: args[0], indexArg: args[1])

        case .pipeOptionalPush:
            frame.registers[dstReg] = .bool(try pipeOptionalPush(optArg: args[0], arrayArg: args[1]))
        }
        return nil
    }

    // MARK: - Suspension Handlers

    func executePipeRecvAbortableSuspension(
        control: VMPipeControlBox,
        endpoint: VMChannelEndpoint,
        typeArgs: [LilaType]
    ) async throws -> VMValue {
        let elementType = try pipeElementType(typeArgs, op: .pipeRecvAbortable)
        let outcome = try await endpoint.state.blockingRecvAbortable(
            endpoint: endpoint,
            thread: LilaTaskContext.threadName,
            control: control
        )
        guard let metadata = typeMetadata.channelMetadata(for: elementType) else {
            throw LilaRuntimeError.invalidControlFlow(
                "missing precomputed channel metadata for element type '\(elementType.descriptionName)'"
            )
        }
        return try VMChannelResultBuilder(metadata: metadata, elementType: elementType).recvResult(outcome)
    }

    func executePipeRecvAbortablePushSuspension(
        control: VMPipeControlBox,
        endpoint: VMChannelEndpoint,
        arrayArg: VMValue,
        typeArgs: [LilaType]
    ) async throws -> VMValue {
        _ = try pipeElementType(typeArgs, op: .pipeRecvAbortablePush)
        let outcome = try await endpoint.state.blockingRecvAbortable(
            endpoint: endpoint,
            thread: LilaTaskContext.threadName,
            control: control
        )
        switch outcome {
        case .value(let val):
            try pipeArrayAppendValue(val, into: arrayArg)
            return .bool(true)
        case .closed:
            return .bool(false)
        }
    }

    func executePipeCallSinkSuspension(
        control: VMPipeControlBox,
        sink: VMValue,
        item: VMValue
    ) async throws -> VMValue {
        guard case .runtime(let outputHandler) = mode else {
            throw LilaCompileError.comptimeUnsupportedOperation("'__pipeCallSinkGuarded' cannot execute at compile time")
        }
        let sinkValue = try unwrapPointerOrSelf(sink)
        let fnID: IRFuncID
        let captures: [VMCaptureCell]
        let callArgs: [VMValue]
        switch sinkValue {
        case .function(let id):
            fnID = id
            captures = []
            callArgs = [item]
        case .closure(let id, let caps):
            fnID = id
            captures = caps
            callArgs = [item]
        case .structVal(let sid, _):
            guard module.structs.indices.contains(sid),
                  let target = module.structs[sid].callableTarget else {
                throw LilaRuntimeError.typeMismatch(expected: "callable", actual: sinkValue.typeName(in: module))
            }
            fnID = target.funcID
            captures = []
            if target.takesSelf {
                let firstIsPtr: Bool = {
                    guard module.functions.indices.contains(fnID),
                          let firstParam = module.functions[fnID].params.first else {
                        return false
                    }
                    if case .pointer = firstParam.type {
                        return true
                    }
                    return false
                }()
                callArgs = [firstIsPtr ? sink : sinkValue, item]
            } else {
                callArgs = [item]
            }
        default:
            throw LilaRuntimeError.typeMismatch(expected: "function", actual: sinkValue.typeName(in: module))
        }
        let childVM = LilaVM(
            module: module,
            mode: .runtime(output: outputHandler),
            globals: globals,
            runtimeHost: runtimeHost,
            channelDebugOwnerTracking: channelDebugOwnerTracking
        )
        do {
            _ = try await childVM.runAsync(funcID: fnID, captures: captures, args: callArgs)
            return .bool(true)
        } catch {
            control.recordSinkTrap(error)
            control.cancel()
            return .bool(false)
        }
    }

    // MARK: - Trap-Capturing Pipe Worker

    private func spawnPipeWorker(control: VMPipeControlBox, invocationArg: VMValue) throws -> VMValue {
        guard case .runtime(let outputHandler) = mode else {
            throw LilaCompileError.comptimeUnsupportedOperation("'__pipeSpawn' cannot execute at compile time")
        }
        let (fnID, caps, invArgs, invBox) = try consumeInvocationArg(invocationArg)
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
        let handleBox = VMThreadHandleBox(returnType: invBox.returnType, threadName: threadName)
        let sharedModule = module
        let sharedGlobals = globals
        let sharedRuntimeHost = runtimeHost
        let sharedChannelDebugOwnerTracking = channelDebugOwnerTracking

        let task = Task.detached(priority: nil) { () async throws -> VMValue in
            return await LilaTaskContext.$coordinator.withValue(coordinator) {
                await LilaTaskContext.$threadName.withValue(threadName) {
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
                        let borrowedDrops = workerVM.collectInvocationBorrowedDrops(funcID: fnID, args: invArgs)
                        if !borrowedDrops.isEmpty {
                            for borrowed in borrowedDrops {
                                workerVM.enqueueDrop(borrowed.value, type: borrowed.type)
                            }
                            try await workerVM.drainDropsAsync()
                        }
                        _ = handleBox.finish(with: result)
                        return result
                    } catch {
                        // Record the first trap cleanly, cancel the entire pipeline, and mark the
                        // worker handle finished with Void so terminals join all workers before
                        // re-raising the captured trap deterministically on the calling thread.
                        control.recordFirstTrap(error)
                        control.cancel()
                        let borrowedDrops = workerVM.collectInvocationBorrowedDrops(funcID: fnID, args: invArgs)
                        if !borrowedDrops.isEmpty {
                            for borrowed in borrowedDrops {
                                workerVM.enqueueDrop(borrowed.value, type: borrowed.type)
                            }
                            try? await workerVM.drainDropsAsync()
                        }
                        _ = handleBox.finish(with: .void)
                        return .void
                    }
                }
            }
        }
        handleBox.attachTask(task)
        coordinator.registerCancelableTask(id: threadId) { task.cancel() }
        return .pointer(kind: .single(isMutable: false), target: .heapBox(VMHeapBox(.threadHandle(handleBox))))
    }

    // MARK: - Array Move-Drain & Optional Move-Push Helpers

    func pipeArrayTakeAt(arrayArg: VMValue, indexArg: VMValue) throws -> VMValue {
        guard case .int64(let idx) = indexArg else {
            throw LilaRuntimeError.typeMismatch(expected: "Int64", actual: indexArg.typeName(in: module))
        }
        let target = try extractMutableArrayTarget(arrayArg)
        let objVal = try Self.readPointerTarget(target)
        let (tid, fields, region, storageIdx, lenIdx, _) = try unpackArrayFields(objVal)
        guard case .int64(let len) = fields[lenIdx] else {
            throw LilaRuntimeError.invalidControlFlow("Array length field is not Int64")
        }
        guard idx >= 0 && idx < len else {
            throw LilaRuntimeError.trap("pipeArrayTakeAt index \(idx) out of bounds for length \(len)")
        }
        guard case .buffer(var elems, let cap, let identity) = fields[storageIdx],
              idx < Int64(elems.count),
              let taken = elems[Int(idx)] else {
            throw LilaRuntimeError.trap("pipeArrayTakeAt uninitialized slot at index \(idx)")
        }
        elems[Int(idx)] = nil
        var updatedFields = fields
        updatedFields[storageIdx] = .buffer(elements: elems, capacity: cap, identity: identity)
        try Self.writePointerTarget(target, value: .objectVal(typeID: tid, fields: updatedFields, region: region))
        return taken
    }

    private func pipeOptionalPush(optArg: VMValue, arrayArg: VMValue) throws -> Bool {
        let optVal = try unwrapPointerOrSelf(optArg)
        guard case .unionVal(let uid, let variantIdx, let fields) = optVal,
              let info = typeMetadata.unionInfo(for: uid),
              info.variantNames.indices.contains(variantIdx) else {
            throw LilaRuntimeError.typeMismatch(expected: "Optional<T>", actual: optVal.typeName(in: module))
        }
        if info.variantNames[variantIdx] == "Some" && !fields.isEmpty {
            try pipeArrayAppendValue(fields[0], into: arrayArg)
            return true
        }
        return false
    }

    private func pipeArrayAppendValue(_ value: VMValue, into arrayArg: VMValue) throws {
        let target = try extractMutableArrayTarget(arrayArg)
        let objVal = try Self.readPointerTarget(target)
        let (tid, fields, region, storageIdx, lenIdx, capIdx) = try unpackArrayFields(objVal)
        guard case .int64(let len) = fields[lenIdx],
              case .int64(let cap) = fields[capIdx],
              case .buffer(var elems, var bufCap, let identity) = fields[storageIdx] else {
            throw LilaRuntimeError.invalidControlFlow("malformed Array object fields in pipe helper")
        }
        let targetLen = Int(len)
        if targetLen >= Int(cap) || targetLen >= elems.count {
            var newCap = max(4, max(Int(cap), elems.count))
            while newCap <= targetLen {
                newCap *= 2
            }
            if elems.count < newCap {
                elems.append(contentsOf: repeatElement(nil, count: newCap - elems.count))
            }
            bufCap = newCap
            var updatedFields = fields
            elems[targetLen] = value
            updatedFields[storageIdx] = .buffer(elements: elems, capacity: bufCap, identity: identity)
            updatedFields[lenIdx] = .int64(len + 1)
            updatedFields[capIdx] = .int64(Int64(newCap))
            try Self.writePointerTarget(target, value: .objectVal(typeID: tid, fields: updatedFields, region: region))
            return
        }
        elems[targetLen] = value
        var updatedFields = fields
        updatedFields[storageIdx] = .buffer(elements: elems, capacity: bufCap, identity: identity)
        updatedFields[lenIdx] = .int64(len + 1)
        try Self.writePointerTarget(target, value: .objectVal(typeID: tid, fields: updatedFields, region: region))
    }

    private func extractMutableArrayTarget(_ arg: VMValue) throws -> VMPointerTarget {
        guard case .pointer(_, let target) = arg else {
            throw LilaRuntimeError.typeMismatch(expected: "mut Array<T>", actual: arg.typeName(in: module))
        }
        if case .ref(let ref) = target, case .pointer(_, let innerTarget) = try Self.readRefStatic(ref) {
            return innerTarget
        }
        return target
    }

    private func unpackArrayFields(
        _ value: VMValue
    ) throws -> (tid: IRTypeID, fields: [VMValue], region: VMRegionHeap?, storageIdx: Int, lenIdx: Int, capIdx: Int) {
        guard case .objectVal(let tid, let fields, let region) = value,
              let info = typeMetadata.objectInfo(for: tid),
              case .array(let storageField, let lengthField, let capacityField) = info.displayKind,
              let sIdx = storageField, let lIdx = lengthField, let cIdx = capacityField,
              fields.indices.contains(sIdx), fields.indices.contains(lIdx), fields.indices.contains(cIdx) else {
            throw LilaRuntimeError.typeMismatch(expected: "Array<T>", actual: value.typeName(in: module))
        }
        return (tid, fields, region, sIdx, lIdx, cIdx)
    }

    private func pipeElementType(_ typeArgs: [LilaType], op: IRPipeIntrinsic) throws -> LilaType {
        guard typeArgs.count == 1, let elementType = typeArgs.first else {
            throw LilaRuntimeError.invalidControlFlow(
                "pipe intrinsic '\(op.rawValue)' requires exactly one element type argument"
            )
        }
        return elementType
    }

    private func extractPipeControl(_ arg: VMValue) throws -> VMPipeControlBox {
        let unwrapped = try unwrapPointerOrSelf(arg)
        guard case .pipeControlHandle(let box) = unwrapped else {
            throw LilaRuntimeError.typeMismatch(expected: "__PipeControlHandle", actual: unwrapped.typeName(in: module))
        }
        return box
    }

    private func extractPipeChannelEndpoint(from arg: VMValue) throws -> VMChannelEndpoint {
        switch arg {
        case .channelHandle(let box):
            return box.endpoint
        case .pointer(_, let target):
            let val = try Self.readPointerTarget(target)
            return try extractPipeChannelEndpoint(from: val)
        case .objectVal(let tid, let fields, _):
            guard let info = typeMetadata.objectInfo(for: tid),
                  let handleIndex = info.handleField,
                  fields.indices.contains(handleIndex),
                  case .channelHandle(let box) = fields[handleIndex] else {
                throw LilaRuntimeError.typeMismatch(expected: "MpmcReceiver<T>", actual: arg.typeName(in: module))
            }
            return box.endpoint
        default:
            throw LilaRuntimeError.typeMismatch(expected: "MpmcReceiver<T>", actual: arg.typeName(in: module))
        }
    }

    private func scheduleDroppedPipeValues(_ dropped: [VMValue], elementType: LilaType) throws {
        guard !dropped.isEmpty else { return }
        let irElementType: IRType?
        do {
            irElementType = try module.layouts.lowerType(elementType)
        } catch {
            throw LilaRuntimeError.invalidControlFlow(
                "cannot drop pipe channel element type '\(elementType.descriptionName)': \(error)"
            )
        }
        for value in dropped.reversed() {
            enqueueDrop(value, type: irElementType)
        }
        try drainDrops()
    }
}
