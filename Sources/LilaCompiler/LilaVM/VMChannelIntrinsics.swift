// VMChannelIntrinsics.swift
//
// Lowered `std.channels` intrinsic execution: channel construction, blocking
// send/receive suspension, non-blocking operations, close/drain, and debug
// endpoint-owner transfer clearing.

import Foundation

/// Builds the stdlib result-union VM values for a monomorphized element type `T`
/// using numeric union/variant IDs precomputed in `VMTypeMetadata`.
struct VMChannelResultBuilder {
    let metadata: VMChannelElementMetadata
    let elementType: LilaType

    private func missing(_ base: String) -> LilaRuntimeError {
        .invalidControlFlow(
            "missing channel result union layout '\(base)<\(elementType.descriptionName)>'"
        )
    }

    func sendResult(_ outcome: VMChannelSendOutcome) throws -> VMValue {
        guard let send = metadata.send else {
            throw missing(LilaStdlibNames.channelsSendResult)
        }
        switch outcome {
        case .sent:
            return .unionVal(typeID: send.unionID, variantIndex: send.sentVariant, fields: [])
        case .disconnected(let value):
            return .unionVal(typeID: send.unionID, variantIndex: send.disconnectedVariant, fields: [value])
        }
    }

    func trySendResult(_ outcome: VMChannelTrySendOutcome) throws -> VMValue {
        guard let trySend = metadata.trySend else {
            throw missing(LilaStdlibNames.channelsTrySendResult)
        }
        switch outcome {
        case .sent:
            return .unionVal(typeID: trySend.unionID, variantIndex: trySend.sentVariant, fields: [])
        case .full(let value):
            return .unionVal(typeID: trySend.unionID, variantIndex: trySend.fullVariant, fields: [value])
        case .disconnected(let value):
            return .unionVal(typeID: trySend.unionID, variantIndex: trySend.disconnectedVariant, fields: [value])
        }
    }

    func recvResult(_ outcome: VMChannelRecvOutcome) throws -> VMValue {
        guard let recv = metadata.recv else {
            throw missing(LilaStdlibNames.channelsRecvResult)
        }
        switch outcome {
        case .value(let value):
            return .unionVal(typeID: recv.unionID, variantIndex: recv.valueVariant, fields: [value])
        case .closed:
            return .unionVal(typeID: recv.unionID, variantIndex: recv.closedVariant, fields: [])
        }
    }

    func tryRecvResult(_ outcome: VMChannelTryRecvOutcome) throws -> VMValue {
        guard let tryRecv = metadata.tryRecv else {
            throw missing(LilaStdlibNames.channelsTryRecvResult)
        }
        switch outcome {
        case .value(let value):
            return .unionVal(typeID: tryRecv.unionID, variantIndex: tryRecv.valueVariant, fields: [value])
        case .empty:
            return .unionVal(typeID: tryRecv.unionID, variantIndex: tryRecv.emptyVariant, fields: [])
        case .closed:
            return .unionVal(typeID: tryRecv.unionID, variantIndex: tryRecv.closedVariant, fields: [])
        }
    }
}

extension LilaVM {
    // MARK: - Channel Intrinsic Execution

    func handleChannelIntrinsic(
        op: IRChannelIntrinsic,
        typeArgs: [LilaType],
        args: [VMValue],
        dstReg: IRReg,
        frame: VMCallFrame
    ) throws -> VMSuspension? {
        if mode.isComptime {
            throw LilaCompileError.comptimeUnsupportedOperation("'\(op.rawValue)' cannot execute at compile time")
        }
        let elementType = try channelElementType(typeArgs, op: op)
        let builder = try channelResultBuilder(for: elementType, op: op)
        switch op {
        case .channelOneShotCreate:
            try requireArgCount(args, 0, op: op)
            frame.registers[dstReg] = try createChannelPair(
                family: .oneShot,
                capacity: 0,
                elementType: elementType
            )

        case .channelBounded:
            try requireArgCount(args, 1, op: op)
            let capacity = try requireInt64Arg(args, at: 0, op: op)
            frame.registers[dstReg] = try createChannelPair(
                family: .spsc,
                capacity: try checkedCapacity(capacity),
                elementType: elementType
            )

        case .channelRendezvous:
            try requireArgCount(args, 0, op: op)
            frame.registers[dstReg] = try createChannelPair(
                family: .spsc,
                capacity: 0,
                elementType: elementType
            )

        case .channelMpscBounded:
            try requireArgCount(args, 1, op: op)
            let capacity = try requireInt64Arg(args, at: 0, op: op)
            frame.registers[dstReg] = try createChannelPair(
                family: .mpsc,
                capacity: try checkedCapacity(capacity),
                elementType: elementType
            )

        case .channelMpscRendezvous:
            try requireArgCount(args, 0, op: op)
            frame.registers[dstReg] = try createChannelPair(
                family: .mpsc,
                capacity: 0,
                elementType: elementType
            )

        case .channelMpmcBounded:
            try requireArgCount(args, 1, op: op)
            let capacity = try requireInt64Arg(args, at: 0, op: op)
            frame.registers[dstReg] = try createChannelPair(
                family: .mpmc,
                capacity: try checkedCapacity(capacity),
                elementType: elementType
            )

        case .channelMpmcRendezvous:
            try requireArgCount(args, 0, op: op)
            frame.registers[dstReg] = try createChannelPair(
                family: .mpmc,
                capacity: 0,
                elementType: elementType
            )

        case .channelOneShotSend:
            try requireArgCount(args, 2, op: op)
            let endpoint = try extractChannelEndpoint(from: args[0])
            clearChannelOwnerIDsIfNeeded(in: args[1])
            let outcome = try endpoint.state.oneShotSend(
                endpoint: endpoint,
                value: args[1],
                thread: LilaTaskContext.threadName
            )
            frame.registers[dstReg] = try builder.sendResult(outcome)

        case .channelOneShotRecv:
            try requireArgCount(args, 1, op: op)
            let endpoint = try extractChannelEndpoint(from: args[0])
            return .channelRecv(endpoint: endpoint, typeArgs: typeArgs, dstReg: dstReg)

        case .channelSend:
            try requireArgCount(args, 2, op: op)
            let endpoint = try extractChannelEndpoint(from: args[0])
            clearChannelOwnerIDsIfNeeded(in: args[1])
            return .channelSend(endpoint: endpoint, value: args[1], typeArgs: typeArgs, dstReg: dstReg)

        case .channelTrySend:
            try requireArgCount(args, 2, op: op)
            let endpoint = try extractChannelEndpoint(from: args[0])
            clearChannelOwnerIDsIfNeeded(in: args[1])
            let outcome = try endpoint.state.trySend(
                endpoint: endpoint,
                value: args[1],
                thread: LilaTaskContext.threadName
            )
            frame.registers[dstReg] = try builder.trySendResult(outcome)

        case .channelRecv:
            try requireArgCount(args, 1, op: op)
            let endpoint = try extractChannelEndpoint(from: args[0])
            return .channelRecv(endpoint: endpoint, typeArgs: typeArgs, dstReg: dstReg)

        case .channelTryRecv:
            try requireArgCount(args, 1, op: op)
            let endpoint = try extractChannelEndpoint(from: args[0])
            let outcome = try endpoint.state.tryRecv(
                endpoint: endpoint,
                thread: LilaTaskContext.threadName
            )
            frame.registers[dstReg] = try builder.tryRecvResult(outcome)

        case .channelCloseSender:
            try requireArgCount(args, 1, op: op)
            let endpoint = try extractChannelEndpoint(from: args[0])
            endpoint.state.closeSender(endpoint: endpoint)
            frame.registers[dstReg] = .void

        case .channelCloseReceiver:
            try requireArgCount(args, 1, op: op)
            let endpoint = try extractChannelEndpoint(from: args[0])
            let dropped = endpoint.state.closeReceiver(endpoint: endpoint)
            frame.registers[dstReg] = .void
            try scheduleDroppedChannelValues(dropped, elementType: elementType)

        case .channelSenderIsClosed:
            try requireArgCount(args, 1, op: op)
            let endpoint = try extractChannelEndpoint(from: args[0])
            frame.registers[dstReg] = .bool(try endpoint.state.senderIsClosed(
                endpoint: endpoint,
                thread: LilaTaskContext.threadName
            ))

        case .channelReceiverIsClosed:
            try requireArgCount(args, 1, op: op)
            let endpoint = try extractChannelEndpoint(from: args[0])
            frame.registers[dstReg] = .bool(try endpoint.state.receiverIsClosed(
                endpoint: endpoint,
                thread: LilaTaskContext.threadName
            ))

        case .channelMpscCloneSender, .channelMpmcCloneSender:
            try requireArgCount(args, 1, op: op)
            let endpoint = try extractChannelEndpoint(from: args[0])
            let cloned = try endpoint.state.cloneSenderEndpoint(
                from: endpoint,
                thread: LilaTaskContext.threadName
            )
            frame.registers[dstReg] = .channelHandle(
                VMChannelHandleBox(endpoint: cloned, elementType: elementType)
            )

        case .channelMpmcCloneReceiver:
            try requireArgCount(args, 1, op: op)
            let endpoint = try extractChannelEndpoint(from: args[0])
            let cloned = try endpoint.state.cloneReceiverEndpoint(
                from: endpoint,
                thread: LilaTaskContext.threadName
            )
            frame.registers[dstReg] = .channelHandle(
                VMChannelHandleBox(endpoint: cloned, elementType: elementType)
            )

        }
        return nil
    }

    func executeChannelSendSuspension(
        endpoint: VMChannelEndpoint,
        value: VMValue,
        typeArgs: [LilaType]
    ) async throws -> VMValue {
        let elementType = try channelElementType(typeArgs, op: .channelSend)
        let outcome = try await endpoint.state.blockingSend(
            endpoint: endpoint,
            value: value,
            thread: LilaTaskContext.threadName
        )
        return try channelResultBuilder(for: elementType, op: .channelSend).sendResult(outcome)
    }

    func executeChannelRecvSuspension(
        endpoint: VMChannelEndpoint,
        typeArgs: [LilaType]
    ) async throws -> VMValue {
        let elementType = try channelElementType(typeArgs, op: .channelRecv)
        let outcome = try await endpoint.state.blockingRecv(
            endpoint: endpoint,
            thread: LilaTaskContext.threadName
        )
        return try channelResultBuilder(for: elementType, op: .channelRecv).recvResult(outcome)
    }

    // MARK: - Helpers

    private func channelElementType(_ typeArgs: [LilaType], op: IRChannelIntrinsic) throws -> LilaType {
        guard typeArgs.count == 1, let elementType = typeArgs.first else {
            throw LilaRuntimeError.invalidControlFlow(
                "channel intrinsic '\(op.rawValue)' requires exactly one element type argument"
            )
        }
        return elementType
    }

    private func channelResultBuilder(
        for elementType: LilaType,
        op: IRChannelIntrinsic
    ) throws -> VMChannelResultBuilder {
        guard let metadata = typeMetadata.channelMetadata(for: elementType) else {
            throw LilaRuntimeError.invalidControlFlow(
                "missing precomputed channel metadata for element type '\(elementType.descriptionName)' in '\(op.rawValue)'"
            )
        }
        return VMChannelResultBuilder(metadata: metadata, elementType: elementType)
    }

    private func requireArgCount(_ args: [VMValue], _ expected: Int, op: IRChannelIntrinsic) throws {
        guard args.count == expected else {
            throw LilaRuntimeError.argumentCountMismatch(expected: expected, actual: args.count)
        }
    }

    private func requireInt64Arg(_ args: [VMValue], at index: Int, op: IRChannelIntrinsic) throws -> Int64 {
        guard index < args.count, case .int64(let value) = args[index] else {
            throw LilaRuntimeError.typeMismatch(expected: "Int64", actual: args[index].typeName(in: module))
        }
        return value
    }

    private func checkedCapacity(_ raw: Int64) throws -> Int {
        guard raw >= 0 else {
            throw LilaRuntimeError.trap("channel capacity must be non-negative, found \(raw)")
        }
        guard let capacity = Int(exactly: raw) else {
            throw LilaRuntimeError.trap("channel capacity \(raw) is out of range")
        }
        return capacity
    }

    private func createChannelPair(
        family: VMChannelFamily,
        capacity: Int,
        elementType: LilaType
    ) throws -> VMValue {
        let state = VMChannelState(
            family: family,
            capacity: capacity,
            debugOwnerTracking: channelDebugOwnerTracking
        )
        let thread = LilaTaskContext.threadName
        let sender = state.createEndpoint(role: .sender, ownerThread: thread)
        let receiver = state.createEndpoint(role: .receiver, ownerThread: thread)
        let tupleType: LilaType = .tuple([.channelHandle(elementType), .channelHandle(elementType)])
        guard let metadata = typeMetadata.channelMetadata(for: elementType),
              let tupleID = metadata.handleTupleStructID else {
            throw LilaRuntimeError.invalidControlFlow(
                "missing channel handle tuple layout '\(tupleType.descriptionName)'"
            )
        }
        return .structVal(typeID: tupleID, fields: [
            .channelHandle(VMChannelHandleBox(endpoint: sender, elementType: elementType)),
            .channelHandle(VMChannelHandleBox(endpoint: receiver, elementType: elementType)),
        ])
    }

    private func extractChannelEndpoint(from arg: VMValue) throws -> VMChannelEndpoint {
        switch arg {
        case .channelHandle(let box):
            return box.endpoint
        case .pointer(let kind, let target):
            guard case .single = kind else {
                throw LilaRuntimeError.typeMismatch(
                    expected: "live single ptr channel endpoint",
                    actual: arg.typeName(in: module)
                )
            }
            switch target {
            case .heapBox(let box):
                guard !box.isCleanedUp else {
                    throw LilaRuntimeError.invalidControlFlow("use of cleaned-up channel endpoint pointer")
                }
                return try extractChannelEndpointFromValue(box.value)
            case .ref(let ref):
                return try extractChannelEndpointFromValue(Self.readRefStatic(ref))
            case .regionSlot(let slot):
                guard let value = slot.region.readSlotIfAlive(slot.slotID) else {
                    throw LilaRuntimeError.invalidControlFlow("channel endpoint pointer targets reclaimed link slot")
                }
                return try extractChannelEndpointFromValue(value)
            }
        default:
            throw LilaRuntimeError.typeMismatch(
                expected: "channel endpoint handle",
                actual: arg.typeName(in: module)
            )
        }
    }

    private func extractChannelEndpointFromValue(_ value: VMValue) throws -> VMChannelEndpoint {
        switch value {
        case .channelHandle(let box):
            return box.endpoint
        case .objectVal(let tid, let fields, _):
            guard tid >= 0, tid < module.objects.count else {
                throw LilaRuntimeError.invalidControlFlow("invalid channel endpoint object type id \(tid)")
            }
            guard let objectInfo = typeMetadata.objectInfo(for: tid) else {
                throw LilaRuntimeError.invalidControlFlow("invalid channel endpoint object type id \(tid)")
            }
            guard let handleIndex = objectInfo.handleField, handleIndex < fields.count,
                  case .channelHandle(let box) = fields[handleIndex] else {
                throw LilaRuntimeError.typeMismatch(
                    expected: "channel endpoint object with 'handle' field",
                    actual: LilaDiagnosticFormatting.displayName(objectInfo.name)
                )
            }
            return box.endpoint
        default:
            throw LilaRuntimeError.typeMismatch(
                expected: "channel endpoint object",
                actual: value.typeName(in: module)
            )
        }
    }

    private func scheduleDroppedChannelValues(_ dropped: [VMValue], elementType: LilaType) throws {
        guard !dropped.isEmpty else { return }
        let irElementType: IRType?
        do {
            irElementType = try module.layouts.lowerType(elementType)
        } catch {
            throw LilaRuntimeError.invalidControlFlow(
                "cannot drop channel element type '\(elementType.descriptionName)': \(error)"
            )
        }
        // dropStack is LIFO; push reversed so destructors run in FIFO arrival order.
        for value in dropped.reversed() {
            enqueueDrop(value, type: irElementType)
        }
        try drainDrops()
    }

    /// Debug-only recursive clearing of recorded endpoint owners when a value
    /// crosses into `std.threads.launch` or a channel send.
    func clearChannelOwnerIDsIfNeeded(in root: VMValue) {
        guard channelDebugOwnerTracking else { return }
        var visitedBoxes = Set<ObjectIdentifier>()
        var visitedCells = Set<ObjectIdentifier>()

        func walk(_ value: VMValue) {
            switch value {
            case .channelHandle(let box):
                box.endpoint.clearOwner()
            case .structVal(_, let fields), .objectVal(_, let fields, _), .unionVal(_, _, let fields):
                for field in fields { walk(field) }
            case .buffer(let elements, _, _):
                for element in elements {
                    if let element { walk(element) }
                }
            case .moveRoot(let box):
                box.lock.lock()
                let elems = box.elements
                box.lock.unlock()
                for element in elems {
                    if let element { walk(element) }
                }
            case .pointer(_, let target):
                if case .heapBox(let box) = target,
                   !box.isCleanedUp,
                   visitedBoxes.insert(ObjectIdentifier(box)).inserted {
                    walk(box.value)
                }
            case .closure(_, let captures):
                for cell in captures {
                    if visitedCells.insert(ObjectIdentifier(cell)).inserted {
                        walk(cell.value)
                    }
                }
            case .captureCell(let cell):
                if visitedCells.insert(ObjectIdentifier(cell)).inserted {
                    walk(cell.value)
                }
            case .syncObject(_, let box):
                for field in box.snapshotFields() { walk(field) }
            case .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64,
                 .string, .bool, .void, .uninitialized,
                 .invocation, .threadHandle, .ref, .function,
                 .reflectFieldInfo, .reflectVariantInfo, .reflectParamInfo,
                 .reflectType, .invocationInfo, .methodReference, .pipeControlHandle, .pendingHandle:
                break
            }
        }
        walk(root)
    }
}
