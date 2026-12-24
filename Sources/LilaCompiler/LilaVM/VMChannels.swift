// VMChannels.swift
//
// Runtime state machines for `std.channels`:
// - OneShot, 1:1 SPSC, and N:1 MPSC endpoints backed by one lock-protected state.
// - FIFO sender/receiver waiter queues with cooperative task cancellation.
// - Deterministic FIFO draining of unread payloads on receiver close.
// - Debug-only endpoint owner tracking and park-time self-deadlock detection.
//
// Continuations are always resumed strictly after the channel lock has been
// released, matching the monitor protocol in `LilaRuntime.swift`.

import Foundation

enum VMChannelFamily: Sendable {
    case oneShot
    case spsc
    case mpsc
    case mpmc
}

enum VMChannelRole: Sendable {
    case sender
    case receiver
}

enum VMChannelSendOutcome: Sendable {
    case sent
    case disconnected(VMValue)
}

enum VMChannelTrySendOutcome: Sendable {
    case sent
    case full(VMValue)
    case disconnected(VMValue)
}

enum VMChannelRecvOutcome: Sendable {
    case value(VMValue)
    case closed
}

enum VMChannelTryRecvOutcome: Sendable {
    case value(VMValue)
    case empty
    case closed
}

enum VMChannelWaitOutcome: Sendable {
    case send(VMChannelSendOutcome)
    case recv(VMChannelRecvOutcome)
}

/// Opaque runtime handle value stored in each stdlib endpoint object's private field.
public final class VMChannelHandleBox: @unchecked Sendable {
    let endpoint: VMChannelEndpoint
    let elementType: LilaType

    init(endpoint: VMChannelEndpoint, elementType: LilaType) {
        self.endpoint = endpoint
        self.elementType = elementType
    }
}

/// One endpoint handle. Mutable fields (`isAlive`, `ownerThread`) are guarded by
/// the owning state's lock; `state` is immutable.
final class VMChannelEndpoint: @unchecked Sendable {
    let family: VMChannelFamily
    let role: VMChannelRole
    let state: VMChannelState
    var isAlive: Bool = true
    var ownerThread: String?

    init(family: VMChannelFamily, role: VMChannelRole, state: VMChannelState) {
        self.family = family
        self.role = role
        self.state = state
    }

    func clearOwner() {
        state.clearOwner(of: self)
    }
}

/// Base state of one parked waiter. `continuation`, `resolved`, and `cancelled`
/// are guarded by the owning state's lock.
private class VMChannelWaiter: @unchecked Sendable {
    var continuation: CheckedContinuation<VMChannelWaitOutcome, Error>?
    var resolved: Bool = false
    var cancelled: Bool = false
    var aborted: Bool = false
}

/// Blocked sender holding its unsent payload while waiting for room/handoff.
/// Sendability is unchecked because mutable fields are guarded by its state's lock.
private final class VMChannelSenderWaiter: VMChannelWaiter, @unchecked Sendable {
    let payload: VMValue

    init(payload: VMValue) {
        self.payload = payload
    }
}

/// Blocked receiver with no payload; fields share the base class state lock.
private final class VMChannelReceiverWaiter: VMChannelWaiter, @unchecked Sendable {}

/// A continuation resume prepared under the state lock and executed after unlock.
private struct VMChannelPendingResume {
    let continuation: CheckedContinuation<VMChannelWaitOutcome, Error>
    let outcome: VMChannelWaitOutcome
}

private enum VMChannelSendStep {
    case immediate(VMChannelSendOutcome)
    case park
    case deadlock(String)
    case invalid(String)
}

private enum VMChannelRecvStep {
    case immediate(VMChannelRecvOutcome)
    case park
    case deadlock(String)
    case invalid(String)
}

/// Lock-protected channel state shared by all endpoints of one channel.
final class VMChannelState: @unchecked Sendable {
    let family: VMChannelFamily
    let capacity: Int
    let debugOwnerTracking: Bool
    private let lock = NSLock()

    private var senderEndpoints: [VMChannelEndpoint] = []
    private var receiverEndpoints: [VMChannelEndpoint] = []
    private var senderCount: Int = 0
    private var receiverCount: Int = 0
    private var senderClosed: Bool = false
    private var receiverClosed: Bool = false
    private var aborted: Bool = false
    private var onLastReceiverDrop: VMPipeControlBox?

    // Bounded/rendezvous channel storage (capacity > 0 only).
    private var ring: [VMValue?] = []
    private var head: Int = 0
    private var bufferedCount: Int = 0

    // OneShot storage.
    private enum OneShotPhase {
        case empty
        case full(VMValue)
        case spent
        case closed
    }
    private var oneShotPhase: OneShotPhase = .empty

    private var senderWaiters: [VMChannelSenderWaiter] = []
    private var receiverWaiters: [VMChannelReceiverWaiter] = []

    init(family: VMChannelFamily, capacity: Int, debugOwnerTracking: Bool) {
        self.family = family
        self.capacity = capacity
        // Debug self-deadlock tracking is intentionally disabled on `mpmc`.
        self.debugOwnerTracking = debugOwnerTracking && family != .mpmc
        if family != .oneShot && capacity > 0 {
            ring = Array(repeating: nil, count: capacity)
        }
    }

    // MARK: - Endpoint Registration

    func createEndpoint(role: VMChannelRole, ownerThread: String) -> VMChannelEndpoint {
        lock.lock()
        let endpoint = registerEndpointLocked(role: role, ownerThread: ownerThread)
        lock.unlock()
        return endpoint
    }

    private func registerEndpointLocked(role: VMChannelRole, ownerThread: String) -> VMChannelEndpoint {
        let endpoint = VMChannelEndpoint(family: family, role: role, state: self)
        endpoint.ownerThread = debugOwnerTracking ? ownerThread : nil
        switch role {
        case .sender:
            senderEndpoints.append(endpoint)
            senderCount += 1
        case .receiver:
            receiverEndpoints.append(endpoint)
            receiverCount += 1
        }
        return endpoint
    }

    func cloneSenderEndpoint(from endpoint: VMChannelEndpoint, thread: String) throws -> VMChannelEndpoint {
        lock.lock()
        guard (endpoint.family == .mpsc || endpoint.family == .mpmc), endpoint.role == .sender, endpoint.isAlive else {
            lock.unlock()
            throw LilaRuntimeError.invalidControlFlow("cannot clone a closed or non-MPSC/MPMC sender endpoint")
        }
        bindOwnerLocked(endpoint, thread: thread)
        let cloned = registerEndpointLocked(role: .sender, ownerThread: thread)
        lock.unlock()
        return cloned
    }

    func cloneReceiverEndpoint(from endpoint: VMChannelEndpoint, thread: String) throws -> VMChannelEndpoint {
        lock.lock()
        guard endpoint.family == .mpmc, endpoint.role == .receiver, endpoint.isAlive else {
            lock.unlock()
            throw LilaRuntimeError.invalidControlFlow("cannot clone a closed or non-MPMC receiver endpoint")
        }
        bindOwnerLocked(endpoint, thread: thread)
        let cloned = registerEndpointLocked(role: .receiver, ownerThread: thread)
        lock.unlock()
        return cloned
    }

    func clearOwner(of endpoint: VMChannelEndpoint) {
        lock.lock()
        if debugOwnerTracking {
            endpoint.ownerThread = nil
        }
        lock.unlock()
    }

    private func bindOwnerLocked(_ endpoint: VMChannelEndpoint, thread: String) {
        guard debugOwnerTracking, endpoint.ownerThread == nil else { return }
        endpoint.ownerThread = thread
    }

    // MARK: - Sender-side Operations

    func oneShotSend(endpoint: VMChannelEndpoint, value: VMValue, thread: String) throws -> VMChannelSendOutcome {
        lock.lock()
        guard family == .oneShot, endpoint.role == .sender, endpoint.isAlive else {
            lock.unlock()
            throw LilaRuntimeError.invalidControlFlow("invalid one-shot sender endpoint")
        }
        bindOwnerLocked(endpoint, thread: thread)
        if receiverClosed || aborted {
            lock.unlock()
            return .disconnected(value)
        }
        switch oneShotPhase {
        case .empty:
            var pending: [VMChannelPendingResume] = []
            if let waiter = popFirstReceiverWaiterLocked() {
                oneShotPhase = .spent
                pending.append(contentsOf: makeRecvResume(waiter, outcome: .value(value)))
            } else {
                oneShotPhase = .full(value)
            }
            lock.unlock()
            resumePending(pending)
            return .sent
        case .full, .spent, .closed:
            lock.unlock()
            return .disconnected(value)
        }
    }

    func blockingSend(endpoint: VMChannelEndpoint, value: VMValue, thread: String) async throws -> VMChannelSendOutcome {
        let waiter = VMChannelSenderWaiter(payload: value)
        let result: VMChannelWaitOutcome = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if waiter.cancelled {
                    waiter.resolved = true
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                var pending: [VMChannelPendingResume] = []
                let step = sendStepLocked(
                    endpoint: endpoint,
                    waiter: waiter,
                    value: value,
                    thread: thread,
                    pending: &pending
                )
                switch step {
                case .immediate(let outcome):
                    waiter.resolved = true
                    lock.unlock()
                    resumePending(pending)
                    continuation.resume(returning: .send(outcome))
                case .park:
                    waiter.continuation = continuation
                    lock.unlock()
                    resumePending(pending)
                case .deadlock(let message):
                    waiter.resolved = true
                    lock.unlock()
                    resumePending(pending)
                    continuation.resume(throwing: LilaRuntimeError.trap(message))
                case .invalid(let message):
                    waiter.resolved = true
                    lock.unlock()
                    resumePending(pending)
                    continuation.resume(throwing: LilaRuntimeError.invalidControlFlow(message))
                }
            }
        } onCancel: {
            cancel(waiter)
        }
        guard case .send(let outcome) = result else {
            throw LilaRuntimeError.invalidControlFlow("channel sender waiter received receiver outcome")
        }
        return outcome
    }

    func trySend(endpoint: VMChannelEndpoint, value: VMValue, thread: String) throws -> VMChannelTrySendOutcome {
        var pending: [VMChannelPendingResume] = []
        lock.lock()
        guard family != .oneShot, endpoint.role == .sender else {
            lock.unlock()
            throw LilaRuntimeError.invalidControlFlow("invalid channel sender endpoint")
        }
        bindOwnerLocked(endpoint, thread: thread)
        if receiverClosed || aborted {
            lock.unlock()
            return .disconnected(value)
        }
        let outcome: VMChannelTrySendOutcome
        switch family {
        case .oneShot:
            lock.unlock()
            throw LilaRuntimeError.invalidControlFlow("one-shot channels use one-shot send")
        case .spsc, .mpsc, .mpmc:
            if capacity == 0 {
                if let waiter = popFirstReceiverWaiterLocked() {
                    pending.append(contentsOf: makeRecvResume(waiter, outcome: .value(value)))
                    outcome = .sent
                } else {
                    outcome = .full(value)
                }
            } else if bufferedCount < capacity {
                if let waiter = popFirstReceiverWaiterLocked() {
                    pending.append(contentsOf: makeRecvResume(waiter, outcome: .value(value)))
                } else {
                    appendBufferLocked(value)
                }
                outcome = .sent
            } else {
                outcome = .full(value)
            }
        }
        lock.unlock()
        resumePending(pending)
        return outcome
    }

    private func sendStepLocked(
        endpoint: VMChannelEndpoint,
        waiter: VMChannelSenderWaiter,
        value: VMValue,
        thread: String,
        pending: inout [VMChannelPendingResume]
    ) -> VMChannelSendStep {
        guard family != .oneShot, endpoint.role == .sender, endpoint.isAlive else {
            return .invalid("invalid or closed channel sender endpoint")
        }
        bindOwnerLocked(endpoint, thread: thread)
        if receiverClosed || aborted {
            return .immediate(.disconnected(value))
        }
        if capacity == 0 {
            if let receiver = popFirstReceiverWaiterLocked() {
                pending.append(contentsOf: makeRecvResume(receiver, outcome: .value(value)))
                return .immediate(.sent)
            }
            if let message = sendSelfDeadlockMessageLocked(thread: thread) {
                return .deadlock(message)
            }
            senderWaiters.append(waiter)
            return .park
        }
        if bufferedCount < capacity {
            if let receiver = popFirstReceiverWaiterLocked() {
                pending.append(contentsOf: makeRecvResume(receiver, outcome: .value(value)))
            } else {
                appendBufferLocked(value)
            }
            return .immediate(.sent)
        }
        if let message = sendSelfDeadlockMessageLocked(thread: thread) {
            return .deadlock(message)
        }
        senderWaiters.append(waiter)
        return .park
    }

    // MARK: - Receiver-side Operations

    func blockingRecv(endpoint: VMChannelEndpoint, thread: String) async throws -> VMChannelRecvOutcome {
        let waiter = VMChannelReceiverWaiter()
        let result: VMChannelWaitOutcome = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if waiter.cancelled {
                    waiter.resolved = true
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                var pending: [VMChannelPendingResume] = []
                let step = recvStepLocked(
                    endpoint: endpoint,
                    waiter: waiter,
                    thread: thread,
                    pending: &pending
                )
                switch step {
                case .immediate(let outcome):
                    waiter.resolved = true
                    lock.unlock()
                    resumePending(pending)
                    continuation.resume(returning: .recv(outcome))
                case .park:
                    waiter.continuation = continuation
                    lock.unlock()
                    resumePending(pending)
                case .deadlock(let message):
                    waiter.resolved = true
                    lock.unlock()
                    resumePending(pending)
                    continuation.resume(throwing: LilaRuntimeError.trap(message))
                case .invalid(let message):
                    waiter.resolved = true
                    lock.unlock()
                    resumePending(pending)
                    continuation.resume(throwing: LilaRuntimeError.invalidControlFlow(message))
                }
            }
        } onCancel: {
            cancel(waiter)
        }
        guard case .recv(let outcome) = result else {
            throw LilaRuntimeError.invalidControlFlow("channel receiver waiter received sender outcome")
        }
        return outcome
    }

    func tryRecv(endpoint: VMChannelEndpoint, thread: String) throws -> VMChannelTryRecvOutcome {
        var pending: [VMChannelPendingResume] = []
        lock.lock()
        guard endpoint.role == .receiver else {
            lock.unlock()
            throw LilaRuntimeError.invalidControlFlow("invalid channel receiver endpoint")
        }
        bindOwnerLocked(endpoint, thread: thread)
        let outcome: VMChannelTryRecvOutcome
        if aborted {
            outcome = .closed
        } else if family == .oneShot {
            switch oneShotPhase {
            case .empty:
                outcome = .empty
            case .full(let value):
                oneShotPhase = .spent
                outcome = .value(value)
            case .spent, .closed:
                outcome = .closed
            }
        } else if capacity == 0 {
            if let sender = popFirstSenderWaiterLocked() {
                pending.append(contentsOf: makeSendResume(sender, outcome: .sent))
                outcome = .value(sender.payload)
            } else if senderClosed {
                outcome = .closed
            } else {
                outcome = .empty
            }
        } else if bufferedCount > 0 {
            let value = popBufferLocked()
            admitWaitingSenderLocked(pending: &pending)
            outcome = .value(value)
        } else if senderClosed {
            outcome = .closed
        } else {
            outcome = .empty
        }
        lock.unlock()
        resumePending(pending)
        return outcome
    }

    private func recvStepLocked(
        endpoint: VMChannelEndpoint,
        waiter: VMChannelReceiverWaiter,
        thread: String,
        pending: inout [VMChannelPendingResume]
    ) -> VMChannelRecvStep {
        guard endpoint.role == .receiver, endpoint.isAlive else {
            return .invalid("invalid or closed channel receiver endpoint")
        }
        bindOwnerLocked(endpoint, thread: thread)
        if aborted {
            return .immediate(.closed)
        }
        if family == .oneShot {
            switch oneShotPhase {
            case .full(let value):
                oneShotPhase = .spent
                return .immediate(.value(value))
            case .spent, .closed:
                return .immediate(.closed)
            case .empty:
                if let message = recvSelfDeadlockMessageLocked(thread: thread) {
                    return .deadlock(message)
                }
                receiverWaiters.append(waiter)
                return .park
            }
        }
        if capacity == 0 {
            if let sender = popFirstSenderWaiterLocked() {
                pending.append(contentsOf: makeSendResume(sender, outcome: .sent))
                return .immediate(.value(sender.payload))
            }
            if senderClosed {
                return .immediate(.closed)
            }
            if let message = recvSelfDeadlockMessageLocked(thread: thread) {
                return .deadlock(message)
            }
            receiverWaiters.append(waiter)
            return .park
        }
        if bufferedCount > 0 {
            let value = popBufferLocked()
            admitWaitingSenderLocked(pending: &pending)
            return .immediate(.value(value))
        }
        if senderClosed {
            return .immediate(.closed)
        }
        if let message = recvSelfDeadlockMessageLocked(thread: thread) {
            return .deadlock(message)
        }
        receiverWaiters.append(waiter)
        return .park
    }

    // MARK: - Closing & Queries

    func closeSender(endpoint: VMChannelEndpoint) {
        var pending: [VMChannelPendingResume] = []
        lock.lock()
        guard endpoint.role == .sender, endpoint.isAlive else {
            lock.unlock()
            return
        }
        endpoint.isAlive = false
        senderEndpoints.removeAll { $0 === endpoint }
        if family == .oneShot {
            senderCount = 0
            senderClosed = true
            if case .empty = oneShotPhase {
                oneShotPhase = .closed
                wakeReceiverWaitersLocked(outcome: .closed, pending: &pending)
            }
        } else {
            senderCount -= 1
            if senderCount <= 0 {
                senderCount = 0
                senderClosed = true
                wakeReceiverWaitersLocked(outcome: .closed, pending: &pending)
            }
        }
        lock.unlock()
        resumePending(pending)
    }

    func closeReceiver(endpoint: VMChannelEndpoint) -> [VMValue] {
        var pending: [VMChannelPendingResume] = []
        var dropped: [VMValue] = []
        lock.lock()
        guard endpoint.role == .receiver, endpoint.isAlive else {
            lock.unlock()
            return []
        }
        endpoint.isAlive = false
        receiverEndpoints.removeAll { $0 === endpoint }
        receiverCount -= 1
        if family == .mpmc && receiverCount > 0 {
            lock.unlock()
            return []
        }
        receiverCount = 0
        receiverClosed = true
        let lastReceiverCtrl = onLastReceiverDrop
        onLastReceiverDrop = nil
        if family == .oneShot {
            if case .full(let value) = oneShotPhase {
                dropped.append(value)
            }
            oneShotPhase = .closed
            wakeReceiverWaitersLocked(outcome: .closed, pending: &pending)
            // A parked sender is not possible for OneShot (send never blocks), but
            // resolve any defensive waiter with its payload intact.
            wakeSenderWaitersDisconnectedLocked(pending: &pending)
        } else {
            while bufferedCount > 0 {
                dropped.append(popBufferLocked())
            }
            wakeSenderWaitersDisconnectedLocked(pending: &pending)
            wakeReceiverWaitersLocked(outcome: .closed, pending: &pending)
        }
        lock.unlock()
        resumePending(pending)
        lastReceiverCtrl?.cancel()
        return dropped
    }

    func senderIsClosed(endpoint: VMChannelEndpoint, thread: String) throws -> Bool {
        lock.lock()
        guard endpoint.role == .sender else {
            lock.unlock()
            throw LilaRuntimeError.invalidControlFlow("invalid channel sender endpoint")
        }
        bindOwnerLocked(endpoint, thread: thread)
        let closed = receiverClosed
        lock.unlock()
        return closed
    }

    func receiverIsClosed(endpoint: VMChannelEndpoint, thread: String) throws -> Bool {
        lock.lock()
        guard endpoint.role == .receiver else {
            lock.unlock()
            throw LilaRuntimeError.invalidControlFlow("invalid channel receiver endpoint")
        }
        bindOwnerLocked(endpoint, thread: thread)
        let closed = (family == .mpmc) ? ((senderClosed || aborted) && bufferedCount == 0) : (senderClosed || aborted)
        lock.unlock()
        return closed
    }

    // MARK: - Pipeline Cancellation & Abort Hooks

    func abort() {
        var pending: [VMChannelPendingResume] = []
        lock.lock()
        aborted = true
        wakeSenderWaitersDisconnectedLocked(pending: &pending)
        wakeReceiverWaitersLocked(outcome: .closed, pending: &pending)
        lock.unlock()
        resumePending(pending)
    }

    func drainBufferedIfAborted() -> [VMValue] {
        var dropped: [VMValue] = []
        lock.lock()
        guard aborted else {
            lock.unlock()
            return []
        }
        if family == .oneShot {
            if case .full(let value) = oneShotPhase {
                dropped.append(value)
            }
            oneShotPhase = .closed
        } else {
            while bufferedCount > 0 {
                dropped.append(popBufferLocked())
            }
        }
        lock.unlock()
        return dropped
    }

    func setOnLastReceiverDrop(_ control: VMPipeControlBox) {
        lock.lock()
        let alreadyClosed = receiverClosed
        if !alreadyClosed {
            onLastReceiverDrop = control
        }
        lock.unlock()
        if alreadyClosed {
            control.cancel()
        }
    }

    func blockingRecvAbortable(
        endpoint: VMChannelEndpoint,
        thread: String,
        control: VMPipeControlBox
    ) async throws -> VMChannelRecvOutcome {
        let waiter = VMChannelReceiverWaiter()
        guard let tokenID = control.registerAbortWaiter({ [weak self] in
            self?.abortReceiverWaiter(waiter)
        }) else {
            return .closed
        }
        defer { control.unregisterAbortWaiter(tokenID) }

        let result: VMChannelWaitOutcome = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if waiter.aborted {
                    waiter.resolved = true
                    lock.unlock()
                    continuation.resume(returning: .recv(.closed))
                    return
                }
                if waiter.cancelled {
                    waiter.resolved = true
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                var pending: [VMChannelPendingResume] = []
                let step = recvStepLocked(
                    endpoint: endpoint,
                    waiter: waiter,
                    thread: thread,
                    pending: &pending
                )
                switch step {
                case .immediate(let outcome):
                    waiter.resolved = true
                    lock.unlock()
                    resumePending(pending)
                    continuation.resume(returning: .recv(outcome))
                case .park:
                    waiter.continuation = continuation
                    lock.unlock()
                    resumePending(pending)
                case .deadlock(let message):
                    waiter.resolved = true
                    lock.unlock()
                    resumePending(pending)
                    continuation.resume(throwing: LilaRuntimeError.trap(message))
                case .invalid(let message):
                    waiter.resolved = true
                    lock.unlock()
                    resumePending(pending)
                    continuation.resume(throwing: LilaRuntimeError.invalidControlFlow(message))
                }
            }
        } onCancel: {
            cancel(waiter)
        }
        guard case .recv(let outcome) = result else {
            throw LilaRuntimeError.invalidControlFlow("channel abortable receiver waiter received sender outcome")
        }
        return outcome
    }

    private func abortReceiverWaiter(_ waiter: VMChannelReceiverWaiter) {
        var continuation: CheckedContinuation<VMChannelWaitOutcome, Error>?
        lock.lock()
        waiter.aborted = true
        if !waiter.resolved, let index = receiverWaiters.firstIndex(where: { $0 === waiter }) {
            receiverWaiters.remove(at: index)
            waiter.resolved = true
            continuation = waiter.continuation
            waiter.continuation = nil
        }
        lock.unlock()
        continuation?.resume(returning: .recv(.closed))
    }

    // MARK: - Waiter & Buffer Helpers (lock held by caller)

    private func appendBufferLocked(_ value: VMValue) {
        guard capacity > 0 else { return }
        let index = (head + bufferedCount) % capacity
        ring[index] = value
        bufferedCount += 1
    }

    private func popBufferLocked() -> VMValue {
        let value = ring[head] ?? .void
        ring[head] = nil
        head = (head + 1) % capacity
        bufferedCount -= 1
        return value
    }

    private func admitWaitingSenderLocked(pending: inout [VMChannelPendingResume]) {
        guard let sender = popFirstSenderWaiterLocked() else { return }
        appendBufferLocked(sender.payload)
        pending.append(contentsOf: makeSendResume(sender, outcome: .sent))
    }

    private func popFirstSenderWaiterLocked() -> VMChannelSenderWaiter? {
        guard !senderWaiters.isEmpty else { return nil }
        return senderWaiters.removeFirst()
    }

    private func popFirstReceiverWaiterLocked() -> VMChannelReceiverWaiter? {
        guard !receiverWaiters.isEmpty else { return nil }
        return receiverWaiters.removeFirst()
    }

    private func makeSendResume(
        _ waiter: VMChannelSenderWaiter,
        outcome: VMChannelSendOutcome
    ) -> [VMChannelPendingResume] {
        waiter.resolved = true
        guard let continuation = waiter.continuation else { return [] }
        waiter.continuation = nil
        return [VMChannelPendingResume(continuation: continuation, outcome: .send(outcome))]
    }

    private func makeRecvResume(
        _ waiter: VMChannelReceiverWaiter,
        outcome: VMChannelRecvOutcome
    ) -> [VMChannelPendingResume] {
        waiter.resolved = true
        guard let continuation = waiter.continuation else { return [] }
        waiter.continuation = nil
        return [VMChannelPendingResume(continuation: continuation, outcome: .recv(outcome))]
    }

    private func wakeReceiverWaitersLocked(
        outcome: VMChannelRecvOutcome,
        pending: inout [VMChannelPendingResume]
    ) {
        while let waiter = popFirstReceiverWaiterLocked() {
            pending.append(contentsOf: makeRecvResume(waiter, outcome: outcome))
        }
    }

    private func wakeSenderWaitersDisconnectedLocked(pending: inout [VMChannelPendingResume]) {
        while let waiter = popFirstSenderWaiterLocked() {
            pending.append(contentsOf: makeSendResume(waiter, outcome: .disconnected(waiter.payload)))
        }
    }

    private func resumePending(_ pending: [VMChannelPendingResume]) {
        for item in pending {
            item.continuation.resume(returning: item.outcome)
        }
    }

    private func cancel(_ waiter: VMChannelWaiter) {
        var continuation: CheckedContinuation<VMChannelWaitOutcome, Error>?
        lock.lock()
        if waiter.resolved {
            lock.unlock()
            return
        }
        waiter.cancelled = true
        var removed = false
        if let index = senderWaiters.firstIndex(where: { $0 === waiter }) {
            senderWaiters.remove(at: index)
            removed = true
        } else if let index = receiverWaiters.firstIndex(where: { $0 === waiter }) {
            receiverWaiters.remove(at: index)
            removed = true
        }
        if removed {
            waiter.resolved = true
            continuation = waiter.continuation
            waiter.continuation = nil
        }
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }

    // MARK: - Debug Self-Deadlock Checks (lock held by caller)

    private func sendSelfDeadlockMessageLocked(thread: String) -> String? {
        guard debugOwnerTracking,
              let receiver = receiverEndpoints.first,
              receiver.isAlive,
              receiver.ownerThread == thread else {
            return nil
        }
        return "debug self-deadlock detected: sender on '\(thread)' would block while the paired receiver endpoint is still live on the same thread"
    }

    private func recvSelfDeadlockMessageLocked(thread: String) -> String? {
        guard debugOwnerTracking else { return nil }
        let liveSenders = senderEndpoints.filter(\.isAlive)
        let isSelfDeadlock: Bool
        if family == .mpsc {
            isSelfDeadlock = !liveSenders.isEmpty && liveSenders.allSatisfy { $0.ownerThread == thread }
        } else {
            isSelfDeadlock = liveSenders.contains { $0.ownerThread == thread }
        }
        guard isSelfDeadlock else { return nil }
        return "debug self-deadlock detected: receiver on '\(thread)' would block while a paired sender endpoint is still live on the same thread"
    }
}
