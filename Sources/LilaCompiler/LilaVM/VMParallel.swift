// VMParallel.swift
//
// Runtime worker pool, Pending<R> task handle box, and scoped slice runner
// for `std.parallel` (Core `offload`/`collect` and Layers 1 & 2) in `LilaVM`.

import Foundation

/// Lock-protected lifecycle state for one `std.parallel.Pending<R>` task.
///
/// Thread-safe (`@unchecked Sendable`): every mutable field is read and written
/// exclusively while holding `lock`. Async waiters use `CheckedContinuation`s
/// resumed outside `lock` so cooperative worker threads never block.
public final class VMParallelTaskBox: @unchecked Sendable {
    enum State {
        case queued
        case running
        case completed
        case collected
        case cancelled
    }

    typealias WorkClosure = @Sendable () async -> Result<VMValue, Error>
    typealias DropClosure = @Sendable () async -> Void

    private let lock = NSLock()
    private var state: State = .queued
    private var work: WorkClosure?
    private var unconsumedDrop: DropClosure?
    private var result: VMValue?
    private var trapError: Error?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    let resultType: LilaType

    init(resultType: LilaType, work: @escaping WorkClosure, unconsumedDrop: @escaping DropClosure) {
        self.resultType = resultType
        self.work = work
        self.unconsumedDrop = unconsumedDrop
    }

    init(resultType: LilaType, completedResult: Result<VMValue, Error>) {
        self.resultType = resultType
        self.state = .completed
        switch completedResult {
        case .success(let val):
            self.result = val
        case .failure(let err):
            self.trapError = err
        }
    }

    func claimForExecution() -> WorkClosure? {
        lock.lock()
        guard state == .queued, let workFn = work else {
            lock.unlock()
            return nil
        }
        state = .running
        work = nil
        unconsumedDrop = nil
        lock.unlock()
        return workFn
    }

    func finish(with outcome: Result<VMValue, Error>) {
        lock.lock()
        switch outcome {
        case .success(let val):
            result = val
        case .failure(let err):
            trapError = err
        }
        state = .completed
        let toResume = waiters
        waiters.removeAll(keepingCapacity: false)
        lock.unlock()
        for waiter in toResume {
            waiter.resume()
        }
    }

    func waitUntilCompleted() async {
        // Claim queued work inline (claim-own-task: never steals unrelated tasks).
        if let workFn = claimForExecution() {
            let outcome = await workFn()
            finish(with: outcome)
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if state == .running {
                waiters.append(cont)
                lock.unlock()
                return
            }
            lock.unlock()
            cont.resume()
        }
    }

    func hasTrap() -> Bool {
        lock.lock()
        let flag = trapError != nil
        lock.unlock()
        return flag
    }

    func takeTrap() -> Error? {
        lock.lock()
        let err = trapError
        trapError = nil
        if state == .completed {
            state = .collected
        }
        lock.unlock()
        return err
    }

    func takeResult() -> VMValue? {
        lock.lock()
        guard state == .completed else {
            lock.unlock()
            return nil
        }
        let val = result
        result = nil
        state = .collected
        lock.unlock()
        return val
    }

    private enum DropStep {
        case done(unconsumed: DropClosure?, produced: VMValue?)
        case awaitRunning
    }

    private func beginDropLocked() -> DropStep {
        lock.lock()
        switch state {
        case .queued:
            let dropFn = unconsumedDrop
            state = .cancelled
            work = nil
            unconsumedDrop = nil
            let toResume = waiters
            waiters.removeAll(keepingCapacity: false)
            lock.unlock()
            for waiter in toResume {
                waiter.resume()
            }
            return .done(unconsumed: dropFn, produced: nil)
        case .running:
            lock.unlock()
            return .awaitRunning
        case .completed:
            let val = result
            result = nil
            trapError = nil
            state = .collected
            lock.unlock()
            return .done(unconsumed: nil, produced: val)
        case .collected, .cancelled:
            lock.unlock()
            return .done(unconsumed: nil, produced: nil)
        }
    }

    private func finishDropAfterWait() -> VMValue? {
        lock.lock()
        defer { lock.unlock() }
        guard state == .completed else { return nil }
        let val = result
        result = nil
        trapError = nil
        state = .collected
        return val
    }

    /// Transitions a task into a terminal dropped state, returning either the
    /// unconsumed invocation drop hook (when cancelled from `.queued`), the
    /// produced result to drop (when `.completed` or after awaiting `.running`),
    /// or `nil` when already collected/cancelled.
    func prepareDrop() async -> (unconsumed: DropClosure?, produced: VMValue?) {
        switch beginDropLocked() {
        case .done(let unconsumed, let produced):
            return (unconsumed, produced)
        case .awaitRunning:
            await waitUntilCompleted()
            return (nil, finishDropAfterWait())
        }
    }

    func prepareDropSync() -> (unconsumed: DropClosure?, produced: VMValue?) {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case .queued:
            let dropFn = unconsumedDrop
            state = .cancelled
            work = nil
            unconsumedDrop = nil
            return (dropFn, nil)
        case .completed:
            let val = result
            result = nil
            trapError = nil
            state = .collected
            return (nil, val)
        case .running, .collected, .cancelled:
            return (nil, nil)
        }
    }
}

/// Fixed core-sized cooperative worker pool with bounded queue and inline fallback.
///
/// Thread-safe (`@unchecked Sendable`): `queue`, `idleWaiters`, and `started`
/// are guarded exclusively by `lock`. Worker tasks only suspend on
/// `CheckedContinuation` when the queue is empty.
final class VMParallelPool: @unchecked Sendable {
    static let shared = VMParallelPool()

    let workerCount: Int
    let queueCapacity: Int

    private let lock = NSLock()
    private var started: Bool = false
    private var queue: [VMParallelTaskBox] = []
    private var head: Int = 0
    private var idleWaiters: [CheckedContinuation<VMParallelTaskBox, Never>] = []

    private init() {
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        self.workerCount = cores
        self.queueCapacity = max(64, cores * 16)
    }

    private func ensureStartedLocked() {
        guard !started else { return }
        started = true
        for _ in 0..<workerCount {
            Task.detached(priority: nil) { [self] in
                await self.workerLoop()
            }
        }
    }

    private func workerLoop() async {
        while true {
            let task = await dequeue()
            if let workFn = task.claimForExecution() {
                let outcome = await workFn()
                task.finish(with: outcome)
            }
        }
    }

    private func dequeue() async -> VMParallelTaskBox {
        await withCheckedContinuation { (cont: CheckedContinuation<VMParallelTaskBox, Never>) in
            lock.lock()
            if head < queue.count {
                let task = queue[head]
                head += 1
                if head >= queue.count {
                    queue.removeAll(keepingCapacity: true)
                    head = 0
                } else if head >= 64 && head * 2 >= queue.count {
                    queue.removeFirst(head)
                    head = 0
                }
                lock.unlock()
                cont.resume(returning: task)
                return
            }
            idleWaiters.append(cont)
            lock.unlock()
        }
    }

    /// Returns `true` if `task` was handed to an idle worker or queued;
    /// `false` if the bounded queue is full (caller executes inline).
    func tryEnqueue(_ task: VMParallelTaskBox) -> Bool {
        lock.lock()
        ensureStartedLocked()
        if let waiter = idleWaiters.popLast() {
            lock.unlock()
            waiter.resume(returning: task)
            return true
        }
        let activeCount = queue.count - head
        guard activeCount < queueCapacity else {
            lock.unlock()
            return false
        }
        queue.append(task)
        lock.unlock()
        return true
    }
}

/// Captures per-chunk results/errors safely across scoped worker tasks.
///
/// Thread-safe (`@unchecked Sendable`): all writes and reads are guarded by `lock`.
private final class VMScopedResultsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var chunkOutputs: [[VMValue]?]
    private var errors: [Error?]
    private var firstErrorIndex: Int?

    init(chunkCount: Int) {
        self.chunkOutputs = Array(repeating: nil, count: chunkCount)
        self.errors = Array(repeating: nil, count: chunkCount)
    }

    func setOutput(_ values: [VMValue], at chunkIndex: Int) {
        lock.lock()
        chunkOutputs[chunkIndex] = values
        lock.unlock()
    }

    func setError(_ error: Error, at chunkIndex: Int) {
        lock.lock()
        errors[chunkIndex] = error
        if let existing = firstErrorIndex {
            if chunkIndex < existing {
                firstErrorIndex = chunkIndex
            }
        } else {
            firstErrorIndex = chunkIndex
        }
        lock.unlock()
    }

    func hasErrorBefore(_ chunkIndex: Int) -> Bool {
        lock.lock()
        let flag = firstErrorIndex.map { $0 < chunkIndex } ?? false
        lock.unlock()
        return flag
    }

    func snapshot() -> (outputs: [[VMValue]?], errors: [Error?]) {
        lock.lock()
        let snap = (chunkOutputs, errors)
        lock.unlock()
        return snap
    }
}

struct VMParallelScopedRequest: @unchecked Sendable {
    enum Mode {
        case mapChunks
        case forEachChunkMut
        case map
        case forEachMut
    }

    let op: IRParallelIntrinsic
    let scopedMode: Mode
    let typeArgs: [LilaType]
    let sliceArg: VMValue
    let callbackArg: VMValue
    let ctxArg: VMValue?
    let partsArg: VMValue
}

private struct BalancedPartition {
    let start: Int
    let length: Int
}

private func computeBalancedPartitions(totalCount n: Int, effectiveParts p: Int) -> [BalancedPartition] {
    guard n > 0 else { return [] }
    let k = min(p, n)
    let base = n / k
    let rem = n % k
    var parts: [BalancedPartition] = []
    parts.reserveCapacity(k)
    for i in 0..<k {
        let len = base + (i < rem ? 1 : 0)
        let start = i * base + min(i, rem)
        parts.append(BalancedPartition(start: start, length: len))
    }
    return parts
}

extension LilaVM {
    private static func scopedMode(for op: IRParallelIntrinsic) -> VMParallelScopedRequest.Mode? {
        switch op {
        case .parallelScopedMapChunks, .parallelScopedMapChunksWith:
            return .mapChunks
        case .parallelScopedForEachChunkMut, .parallelScopedForEachChunkMutWith:
            return .forEachChunkMut
        case .parallelScopedMap, .parallelScopedMapWith:
            return .map
        case .parallelScopedForEachMut, .parallelScopedForEachMutWith:
            return .forEachMut
        case .parallelOffload, .parallelRunInline, .parallelWait, .parallelHasTrap,
             .parallelRethrow, .parallelTakeResult, .parallelPendingDrop,
             .parallelWorkerCount, .parallelArrayTakeAt:
            return nil
        }
    }

    private func hasWithCtx(_ op: IRParallelIntrinsic) -> Bool {
        switch op {
        case .parallelScopedMapChunksWith, .parallelScopedForEachChunkMutWith,
             .parallelScopedMapWith, .parallelScopedForEachMutWith:
            return true
        case .parallelOffload, .parallelRunInline, .parallelWait, .parallelHasTrap,
             .parallelRethrow, .parallelTakeResult, .parallelPendingDrop,
             .parallelWorkerCount, .parallelArrayTakeAt,
             .parallelScopedMapChunks, .parallelScopedForEachChunkMut,
             .parallelScopedMap, .parallelScopedForEachMut:
            return false
        }
    }

    func handleParallelIntrinsic(
        op: IRParallelIntrinsic,
        typeArgs: [LilaType],
        args: [VMValue],
        dstReg: IRReg,
        frame: VMCallFrame
    ) throws -> VMSuspension? {
        switch op {
        case .parallelWorkerCount:
            frame.registers[dstReg] = .int64(mode.isComptime ? 1 : Int64(VMParallelPool.shared.workerCount))
            return nil

        case .parallelArrayTakeAt:
            frame.registers[dstReg] = try pipeArrayTakeAt(arrayArg: args[0], indexArg: args[1])
            return nil

        case .parallelOffload:
            if mode.isComptime {
                let box = try runParallelInvocationComptime(invocationArg: args[0])
                frame.registers[dstReg] = .pendingHandle(box)
                return nil
            }
            let task = try makeParallelTask(invocationArg: args[0])
            return .parallelOffload(task: task, dstReg: dstReg)

        case .parallelRunInline:
            if mode.isComptime {
                let box = try runParallelInvocationComptime(invocationArg: args[0])
                frame.registers[dstReg] = .pendingHandle(box)
                return nil
            }
            let task = try makeParallelTask(invocationArg: args[0])
            return .parallelRunInline(task: task, dstReg: dstReg)

        case .parallelWait:
            let task = try extractParallelTask(args[0])
            if mode.isComptime {
                frame.registers[dstReg] = .void
                return nil
            }
            return .parallelWait(task: task, dstReg: dstReg)

        case .parallelHasTrap:
            let task = try extractParallelTask(args[0])
            frame.registers[dstReg] = .bool(task.hasTrap())
            return nil

        case .parallelRethrow:
            let task = try extractParallelTask(args[0])
            if let err = task.takeTrap() {
                throw err
            }
            throw trapOrComptime("parallel task trap unavailable")

        case .parallelTakeResult:
            let task = try extractParallelTask(args[0])
            guard let val = task.takeResult() else {
                throw trapOrComptime("parallel task result already collected or trapped")
            }
            frame.registers[dstReg] = val
            return nil

        case .parallelPendingDrop:
            let task = try extractParallelTask(args[0])
            if mode.isComptime {
                let (_, produced) = task.prepareDropSync()
                if let produced {
                    let irType = try? module.layouts.lowerType(task.resultType)
                    dropValuesIsolatedComptime([(produced, irType)])
                }
                frame.registers[dstReg] = .void
                return nil
            }
            return .parallelPendingDrop(task: task, dstReg: dstReg)

        case .parallelScopedMapChunks, .parallelScopedMapChunksWith,
             .parallelScopedForEachChunkMut, .parallelScopedForEachChunkMutWith,
             .parallelScopedMap, .parallelScopedMapWith,
             .parallelScopedForEachMut, .parallelScopedForEachMutWith:
            guard let sMode = Self.scopedMode(for: op) else {
                throw LilaRuntimeError.invalidControlFlow("missing scoped mode for '\(op.rawValue)'")
            }
            let withCtx = hasWithCtx(op)
            let req = VMParallelScopedRequest(
                op: op,
                scopedMode: sMode,
                typeArgs: typeArgs,
                sliceArg: args[0],
                callbackArg: args[1],
                ctxArg: withCtx ? args[2] : nil,
                partsArg: withCtx ? args[3] : args[2]
            )
            if mode.isComptime {
                frame.registers[dstReg] = try executeParallelScopedComptime(request: req)
                return nil
            }
            return .parallelScoped(request: req, dstReg: dstReg)
        }
    }

    // MARK: - Core / Layer 1 Helpers

    private func extractParallelTask(_ arg: VMValue) throws -> VMParallelTaskBox {
        let unwrapped = try unwrapPointerOrSelf(arg)
        guard case .pendingHandle(let box) = unwrapped else {
            throw LilaRuntimeError.typeMismatch(expected: "__PendingHandle", actual: unwrapped.typeName(in: module))
        }
        return box
    }

    private func makeParallelTask(invocationArg: VMValue) throws -> VMParallelTaskBox {
        let (fnID, caps, invArgs, invBox) = try consumeInvocationArg(invocationArg)
        if channelDebugOwnerTracking {
            for arg in invArgs {
                clearChannelOwnerIDsIfNeeded(in: arg)
            }
            for cell in caps {
                clearChannelOwnerIDsIfNeeded(in: cell.value)
            }
        }
        let sharedModule = module
        let sharedGlobals = globals
        let sharedRuntimeHost = runtimeHost
        let sharedChannelDebug = channelDebugOwnerTracking
        let sharedMode = mode
        let currentDepth = callStack.count
        let budgetSteps = remainingSteps
        let budgetMaxDepth = maxCallDepth

        let work: VMParallelTaskBox.WorkClosure = {
            if case .comptime(let host, _, _) = sharedMode {
                let childVM = LilaVM(
                    module: sharedModule,
                    mode: .comptime(host: host, maxSteps: budgetSteps, maxCallDepth: max(1, budgetMaxDepth - currentDepth)),
                    globals: sharedGlobals,
                    runtimeHost: sharedRuntimeHost,
                    channelDebugOwnerTracking: sharedChannelDebug
                )
                do {
                    let value = try childVM.runSync(funcID: fnID, captures: caps, args: invArgs)
                    let borrowedDrops = childVM.collectInvocationBorrowedDrops(funcID: fnID, args: invArgs)
                    if !borrowedDrops.isEmpty {
                        for b in borrowedDrops { childVM.enqueueDrop(b.value, type: b.type) }
                        try childVM.drainDrops()
                    }
                    return .success(value)
                } catch {
                    let borrowedDrops = childVM.collectInvocationBorrowedDrops(funcID: fnID, args: invArgs)
                    if !borrowedDrops.isEmpty {
                        for b in borrowedDrops { childVM.enqueueDrop(b.value, type: b.type) }
                        try? childVM.drainDrops()
                    }
                    return .failure(error)
                }
            }
            let childVM = LilaVM(
                module: sharedModule,
                mode: sharedMode,
                globals: sharedGlobals,
                runtimeHost: sharedRuntimeHost,
                channelDebugOwnerTracking: sharedChannelDebug
            )
            do {
                let value = try await childVM.runAsync(funcID: fnID, captures: caps, args: invArgs)
                let borrowedDrops = childVM.collectInvocationBorrowedDrops(funcID: fnID, args: invArgs)
                if !borrowedDrops.isEmpty {
                    for b in borrowedDrops { childVM.enqueueDrop(b.value, type: b.type) }
                    try await childVM.drainDropsAsync()
                }
                return .success(value)
            } catch {
                let borrowedDrops = childVM.collectInvocationBorrowedDrops(funcID: fnID, args: invArgs)
                if !borrowedDrops.isEmpty {
                    for b in borrowedDrops { childVM.enqueueDrop(b.value, type: b.type) }
                    try? await childVM.drainDropsAsync()
                }
                return .failure(error)
            }
        }

        let unconsumedDrop: VMParallelTaskBox.DropClosure = {
            let childVM = LilaVM(
                module: sharedModule,
                mode: sharedMode,
                globals: sharedGlobals,
                runtimeHost: sharedRuntimeHost,
                channelDebugOwnerTracking: sharedChannelDebug
            )
            let borrowedDrops = childVM.collectInvocationBorrowedDrops(funcID: fnID, args: invArgs)
            for b in borrowedDrops {
                childVM.enqueueDrop(b.value, type: b.type)
            }
            if sharedMode.isComptime {
                try? childVM.drainDrops()
            } else {
                try? await childVM.drainDropsAsync()
            }
        }

        return VMParallelTaskBox(resultType: invBox.returnType, work: work, unconsumedDrop: unconsumedDrop)
    }

    // MARK: - Core / Layer 1 Suspension Handlers

    func executeParallelOffloadSuspension(task: VMParallelTaskBox) async -> VMValue {
        if !VMParallelPool.shared.tryEnqueue(task) {
            if let workFn = task.claimForExecution() {
                let outcome = await workFn()
                task.finish(with: outcome)
            }
        }
        return .pendingHandle(task)
    }

    func executeParallelRunInlineSuspension(task: VMParallelTaskBox) async -> VMValue {
        if let workFn = task.claimForExecution() {
            let outcome = await workFn()
            task.finish(with: outcome)
        }
        return .pendingHandle(task)
    }

    func executeParallelWaitSuspension(task: VMParallelTaskBox) async {
        await task.waitUntilCompleted()
    }

    private func dropValuesIsolatedAsync(_ values: [(VMValue, IRType?)]) async {
        guard !values.isEmpty else { return }
        let dropVM = LilaVM(
            module: module,
            mode: mode,
            globals: globals,
            runtimeHost: runtimeHost,
            channelDebugOwnerTracking: channelDebugOwnerTracking
        )
        for (val, irType) in values {
            dropVM.enqueueDrop(val, type: irType)
        }
        try? await dropVM.drainDropsAsync()
    }

    private func dropValuesIsolatedComptime(_ values: [(VMValue, IRType?)]) {
        guard !values.isEmpty else { return }
        guard case .comptime(let host, _, _) = mode else { return }
        let dropVM = LilaVM(
            module: module,
            mode: .comptime(host: host, maxSteps: remainingSteps, maxCallDepth: max(1, maxCallDepth - callStack.count)),
            globals: globals,
            runtimeHost: runtimeHost,
            channelDebugOwnerTracking: channelDebugOwnerTracking
        )
        let startSteps = dropVM.remainingSteps
        for (val, irType) in values {
            dropVM.enqueueDrop(val, type: irType)
        }
        do {
            try dropVM.drainDrops()
            while !dropVM.callStack.isEmpty {
                _ = try dropVM.runUntilSuspend()
            }
        } catch {
            // Preserve the originating trap/error; best-effort cleanup matches drainDropsAsync.
        }
        let consumed = max(0, startSteps - dropVM.remainingSteps)
        remainingSteps = max(0, remainingSteps - consumed)
    }

    func executeParallelPendingDropSuspension(task: VMParallelTaskBox) async {
        let (unconsumed, produced) = await task.prepareDrop()
        if let unconsumed {
            await unconsumed()
        }
        if let produced {
            let irType = try? module.layouts.lowerType(task.resultType)
            await dropValuesIsolatedAsync([(produced, irType)])
        }
    }

    // MARK: - Comptime Invocation Override (Sync)

    private func runParallelInvocationComptime(invocationArg: VMValue) throws -> VMParallelTaskBox {
        guard case .comptime(let host, _, _) = mode else {
            throw LilaRuntimeError.invalidControlFlow("expected comptime mode")
        }
        let (fnID, caps, invArgs, invBox) = try consumeInvocationArg(invocationArg)
        let childVM = LilaVM(
            module: module,
            mode: .comptime(host: host, maxSteps: remainingSteps, maxCallDepth: max(1, maxCallDepth - callStack.count)),
            globals: globals,
            runtimeHost: runtimeHost,
            channelDebugOwnerTracking: channelDebugOwnerTracking
        )
        let startSteps = childVM.remainingSteps
        let outcome: Result<VMValue, Error>
        do {
            let value = try childVM.runSync(funcID: fnID, captures: caps, args: invArgs)
            let borrowedDrops = childVM.collectInvocationBorrowedDrops(funcID: fnID, args: invArgs)
            if !borrowedDrops.isEmpty {
                for b in borrowedDrops { childVM.enqueueDrop(b.value, type: b.type) }
                try childVM.drainDrops()
            }
            outcome = .success(value)
        } catch {
            let borrowedDrops = childVM.collectInvocationBorrowedDrops(funcID: fnID, args: invArgs)
            if !borrowedDrops.isEmpty {
                for b in borrowedDrops { childVM.enqueueDrop(b.value, type: b.type) }
                try? childVM.drainDrops()
            }
            outcome = .failure(error)
        }
        let consumed = max(0, startSteps - childVM.remainingSteps)
        remainingSteps = max(0, remainingSteps - consumed)
        return VMParallelTaskBox(resultType: invBox.returnType, completedResult: outcome)
    }

    // MARK: - Layer 2 Scoped Slice Execution

    private struct UnpackedSlice {
        let bufferRef: VMRef
        let offset: Int
        let len: Int
    }

    private func unpackSlice(_ sliceArg: VMValue, mutable: Bool) throws -> UnpackedSlice {
        let val = try unwrapPointerOrSelf(sliceArg)
        guard case .objectVal(let tid, let fields, _) = val,
              module.objects.indices.contains(tid) else {
            throw LilaRuntimeError.typeMismatch(
                expected: mutable ? "MutSlice<T>" : "Slice<T>",
                actual: val.typeName(in: module)
            )
        }
        let layout = module.objects[tid]
        guard let bufIdx = layout.fieldIndex(named: "buf"),
              let offIdx = layout.fieldIndex(named: "offset"),
              let lenIdx = layout.fieldIndex(named: "len"),
              fields.indices.contains(bufIdx),
              fields.indices.contains(offIdx),
              fields.indices.contains(lenIdx),
              case .int64(let off) = fields[offIdx],
              case .int64(let len) = fields[lenIdx],
              case .pointer(_, let bufTarget) = fields[bufIdx] else {
            throw LilaRuntimeError.invalidControlFlow("malformed \(mutable ? "MutSlice" : "Slice") fields")
        }
        return UnpackedSlice(bufferRef: bufTarget.asVMRef, offset: Int(off), len: Int(len))
    }

    private func makeSliceObject(
        elementType: LilaType,
        bufferRef: VMRef,
        offset: Int,
        len: Int,
        mutable: Bool
    ) throws -> VMValue {
        let baseName = mutable ? LilaStdlibNames.mutSlice : LilaStdlibNames.slice
        let mangled = LilaType.generic(name: baseName, args: [elementType]).mangledName
        guard let tid = module.layouts.objectIDByName[mangled],
              module.objects.indices.contains(tid) else {
            throw LilaRuntimeError.invalidControlFlow("missing layout for '\(mangled)'")
        }
        let layout = module.objects[tid]
        guard let bufIdx = layout.fieldIndex(named: "buf"),
              let offIdx = layout.fieldIndex(named: "offset"),
              let lenIdx = layout.fieldIndex(named: "len") else {
            throw LilaRuntimeError.invalidControlFlow("'\(mangled)' missing buf/offset/len fields")
        }
        var fields = Array(repeating: VMValue.uninitialized, count: layout.fields.count)
        fields[bufIdx] = .pointer(kind: .local(isMutable: mutable), target: .ref(bufferRef))
        fields[offIdx] = .int64(Int64(offset))
        fields[lenIdx] = .int64(Int64(len))
        return .objectVal(typeID: tid, fields: fields, region: nil)
    }

    private func makeOutputArrayObject(elementType: LilaType, elements: [VMValue]) throws -> VMValue {
        let mangled = LilaType.generic(name: LilaStdlibNames.array, args: [elementType]).mangledName
        guard let tid = module.layouts.objectIDByName[mangled],
              module.objects.indices.contains(tid) else {
            throw LilaRuntimeError.invalidControlFlow("missing layout for '\(mangled)'")
        }
        let layout = module.objects[tid]
        guard let storageIdx = layout.fieldIndex(named: "storage"),
              let lenIdx = layout.fieldIndex(named: "len"),
              let capIdx = layout.fieldIndex(named: "cap") else {
            throw LilaRuntimeError.invalidControlFlow("'\(mangled)' missing storage/len/cap fields")
        }
        let cap = max(4, elements.count)
        var slots: [VMValue?] = elements.map { Optional($0) }
        if slots.count < cap {
            slots.append(contentsOf: repeatElement(nil, count: cap - slots.count))
        }
        var fields = Array(repeating: VMValue.uninitialized, count: layout.fields.count)
        fields[storageIdx] = .buffer(elements: slots, capacity: cap)
        fields[lenIdx] = .int64(Int64(elements.count))
        fields[capIdx] = .int64(Int64(cap))
        return .objectVal(typeID: tid, fields: fields, region: nil)
    }

    private func validateAndResolveParts(
        request: VMParallelScopedRequest,
        isComptime: Bool
    ) throws -> Int {
        guard case .int64(let rawParts) = request.partsArg else {
            throw LilaRuntimeError.typeMismatch(expected: "Int", actual: request.partsArg.typeName(in: module))
        }
        switch request.scopedMode {
        case .mapChunks, .forEachChunkMut:
            guard rawParts >= 1 else {
                throw trapOrComptime("parts must be >= 1")
            }
            return Int(rawParts)
        case .map, .forEachMut:
            guard rawParts >= 0 else {
                throw trapOrComptime("parts must be >= 0")
            }
            if rawParts == 0 {
                return isComptime ? 1 : VMParallelPool.shared.workerCount
            }
            return Int(rawParts)
        }
    }

    private func extractCallback(_ arg: VMValue) throws -> (funcID: IRFuncID, captures: [VMCaptureCell]) {
        let val = try unwrapPointerOrSelf(arg)
        guard case .closure(let fnID, let caps) = val else {
            throw LilaRuntimeError.typeMismatch(expected: "function", actual: val.typeName(in: module))
        }
        return (fnID, caps)
    }

    private func runChunkWork(
        childVM: LilaVM,
        fnID: IRFuncID,
        caps: [VMCaptureCell],
        request: VMParallelScopedRequest,
        chunk: BalancedPartition,
        inType: LilaType,
        roBufRef: VMRef?,
        localMutBufBox: VMHeapBox?,
        isAsync: Bool
    ) async throws -> [VMValue] {
        switch request.scopedMode {
        case .mapChunks:
            guard let roBufRef else {
                throw LilaRuntimeError.invalidControlFlow("missing read-only buffer ref for mapChunks")
            }
            let subSlice = try makeSliceObject(
                elementType: inType,
                bufferRef: roBufRef,
                offset: chunk.start,
                len: chunk.length,
                mutable: false
            )
            var callArgs: [VMValue] = [subSlice]
            if let ctxArg = request.ctxArg { callArgs.append(ctxArg) }
            let outVal = isAsync
                ? try await childVM.runAsync(funcID: fnID, captures: caps, args: callArgs)
                : try childVM.runSync(funcID: fnID, captures: caps, args: callArgs)
            return [outVal]

        case .map:
            guard let roBufRef else {
                throw LilaRuntimeError.invalidControlFlow("missing read-only buffer ref for map")
            }
            var outputs: [VMValue] = []
            outputs.reserveCapacity(chunk.length)
            for offset in 0..<chunk.length {
                let elemPtr: VMValue = .pointer(
                    kind: .local(isMutable: false),
                    target: .ref(.bufferElement(parent: roBufRef, index: chunk.start + offset))
                )
                var callArgs: [VMValue] = [elemPtr]
                if let ctxArg = request.ctxArg { callArgs.append(ctxArg) }
                let outVal: VMValue
                do {
                    outVal = isAsync
                        ? try await childVM.runAsync(funcID: fnID, captures: caps, args: callArgs)
                        : try childVM.runSync(funcID: fnID, captures: caps, args: callArgs)
                } catch {
                    if let outType = request.typeArgs.count >= 2 ? request.typeArgs[1] : nil {
                        let irOut = try? module.layouts.lowerType(outType)
                        for v in outputs.reversed() { childVM.enqueueDrop(v, type: irOut) }
                        if isAsync { try? await childVM.drainDropsAsync() } else { try? childVM.drainDrops() }
                    }
                    throw error
                }
                outputs.append(outVal)
            }
            return outputs

        case .forEachChunkMut:
            guard let localMutBufBox else {
                throw LilaRuntimeError.invalidControlFlow("missing mutable chunk buffer for forEachChunkMut")
            }
            let subSlice = try makeSliceObject(
                elementType: inType,
                bufferRef: .heapBox(localMutBufBox),
                offset: 0,
                len: chunk.length,
                mutable: true
            )
            let sliceBox = VMHeapBox(subSlice)
            let slicePtr: VMValue = .pointer(kind: .local(isMutable: true), target: .heapBox(sliceBox))
            var callArgs: [VMValue] = [slicePtr]
            if let ctxArg = request.ctxArg { callArgs.append(ctxArg) }
            if isAsync {
                _ = try await childVM.runAsync(funcID: fnID, captures: caps, args: callArgs)
            } else {
                _ = try childVM.runSync(funcID: fnID, captures: caps, args: callArgs)
            }
            return []

        case .forEachMut:
            guard let localMutBufBox else {
                throw LilaRuntimeError.invalidControlFlow("missing mutable chunk buffer for forEachMut")
            }
            for offset in 0..<chunk.length {
                let elemPtr: VMValue = .pointer(
                    kind: .local(isMutable: true),
                    target: .ref(.bufferElement(parent: .heapBox(localMutBufBox), index: offset))
                )
                var callArgs: [VMValue] = [elemPtr]
                if let ctxArg = request.ctxArg { callArgs.append(ctxArg) }
                if isAsync {
                    _ = try await childVM.runAsync(funcID: fnID, captures: caps, args: callArgs)
                } else {
                    _ = try childVM.runSync(funcID: fnID, captures: caps, args: callArgs)
                }
            }
            return []
        }
    }

    private func splitMutableBufferChunks(
        slice: UnpackedSlice,
        partitions: [BalancedPartition]
    ) throws -> (origCap: Int, fullElems: [VMValue?], chunkBoxes: [VMHeapBox]) {
        let bufVal = try Self.readRefStatic(slice.bufferRef)
        guard case .buffer(let fullElems, let origCap, _) = bufVal else {
            throw LilaRuntimeError.invalidControlFlow("MutSlice backing ref is not a buffer")
        }
        var chunkBoxes: [VMHeapBox] = []
        chunkBoxes.reserveCapacity(partitions.count)
        for p in partitions {
            let start = slice.offset + p.start
            let end = start + p.length
            guard start >= 0 && end <= fullElems.count else {
                throw LilaRuntimeError.trap("scoped slice partition out of bounds")
            }
            let sliceElems = Array(fullElems[start..<end])
            chunkBoxes.append(VMHeapBox(.buffer(elements: sliceElems, capacity: p.length)))
        }
        return (origCap, fullElems, chunkBoxes)
    }

    private func writeBackMutableBufferChunks(
        slice: UnpackedSlice,
        partitions: [BalancedPartition],
        origCap: Int,
        fullElems: [VMValue?],
        chunkBoxes: [VMHeapBox]
    ) throws {
        var merged = fullElems
        for (i, p) in partitions.enumerated() {
            guard case .buffer(let updatedElems, _, _) = chunkBoxes[i].value else {
                throw LilaRuntimeError.invalidControlFlow("mutable chunk box corrupted")
            }
            let start = slice.offset + p.start
            for j in 0..<p.length {
                merged[start + j] = updatedElems[j]
            }
        }
        guard case .buffer(_, _, let identity) = try Self.readRefStatic(slice.bufferRef) else {
            throw LilaRuntimeError.invalidControlFlow("MutSlice backing ref is not a buffer")
        }
        try Self.writeRefStatic(
            slice.bufferRef,
            value: .buffer(elements: merged, capacity: origCap, identity: identity)
        )
    }

    private func executeParallelScopedComptime(request: VMParallelScopedRequest) throws -> VMValue {
        guard case .comptime(let host, _, _) = mode else {
            throw LilaRuntimeError.invalidControlFlow("expected comptime mode")
        }
        let partsCount = try validateAndResolveParts(request: request, isComptime: true)
        let isMut = (request.scopedMode == .forEachChunkMut || request.scopedMode == .forEachMut)
        let slice = try unpackSlice(request.sliceArg, mutable: isMut)
        let inType = request.typeArgs[0]
        let outType: LilaType? = (request.scopedMode == .mapChunks || request.scopedMode == .map) ? request.typeArgs[1] : nil
        if slice.len == 0 {
            if let outType {
                return try makeOutputArrayObject(elementType: outType, elements: [])
            }
            return .void
        }
        let partitions = computeBalancedPartitions(totalCount: slice.len, effectiveParts: partsCount)
        let (fnID, caps) = try extractCallback(request.callbackArg)

        let roBufRef: VMRef?
        let mutState: (origCap: Int, fullElems: [VMValue?], chunkBoxes: [VMHeapBox])?
        if isMut {
            roBufRef = nil
            mutState = try splitMutableBufferChunks(slice: slice, partitions: partitions)
        } else {
            let bufVal = try Self.readRefStatic(slice.bufferRef)
            roBufRef = .heapBox(VMHeapBox(bufVal))
            mutState = nil
        }

        var flatOutputs: [VMValue] = []
        var firstError: Error?
        for (i, part) in partitions.enumerated() {
            let shifted = isMut ? part : BalancedPartition(start: slice.offset + part.start, length: part.length)
            let childVM = LilaVM(
                module: module,
                mode: .comptime(host: host, maxSteps: remainingSteps, maxCallDepth: max(1, maxCallDepth - callStack.count)),
                globals: globals,
                runtimeHost: runtimeHost,
                channelDebugOwnerTracking: channelDebugOwnerTracking
            )
            let startSteps = childVM.remainingSteps
            do {
                let produced = try runChunkWorkSync(
                    childVM: childVM,
                    fnID: fnID,
                    caps: caps,
                    request: request,
                    chunk: shifted,
                    inType: inType,
                    roBufRef: roBufRef,
                    localMutBufBox: mutState?.chunkBoxes[i]
                )
                flatOutputs.append(contentsOf: produced)
            } catch {
                firstError = error
            }
            let consumed = max(0, startSteps - childVM.remainingSteps)
            remainingSteps = max(0, remainingSteps - consumed)
            if firstError != nil {
                break
            }
        }
        if let mutState {
            try writeBackMutableBufferChunks(
                slice: slice,
                partitions: partitions,
                origCap: mutState.origCap,
                fullElems: mutState.fullElems,
                chunkBoxes: mutState.chunkBoxes
            )
        }
        if let firstError {
            if let outType, !flatOutputs.isEmpty {
                let irOut = try? module.layouts.lowerType(outType)
                let toDrop: [(VMValue, IRType?)] = flatOutputs.reversed().map { ($0, irOut) }
                dropValuesIsolatedComptime(toDrop)
            }
            throw firstError
        }
        if let outType {
            return try makeOutputArrayObject(elementType: outType, elements: flatOutputs)
        }
        return .void
    }

    private func runChunkWorkSync(
        childVM: LilaVM,
        fnID: IRFuncID,
        caps: [VMCaptureCell],
        request: VMParallelScopedRequest,
        chunk: BalancedPartition,
        inType: LilaType,
        roBufRef: VMRef?,
        localMutBufBox: VMHeapBox?
    ) throws -> [VMValue] {
        switch request.scopedMode {
        case .mapChunks:
            guard let roBufRef else {
                throw LilaRuntimeError.invalidControlFlow("missing read-only buffer ref for mapChunks")
            }
            let subSlice = try makeSliceObject(elementType: inType, bufferRef: roBufRef, offset: chunk.start, len: chunk.length, mutable: false)
            var callArgs: [VMValue] = [subSlice]
            if let ctxArg = request.ctxArg { callArgs.append(ctxArg) }
            return [try childVM.runSync(funcID: fnID, captures: caps, args: callArgs)]
        case .map:
            guard let roBufRef else {
                throw LilaRuntimeError.invalidControlFlow("missing read-only buffer ref for map")
            }
            var outputs: [VMValue] = []
            outputs.reserveCapacity(chunk.length)
            for offset in 0..<chunk.length {
                let elemPtr: VMValue = .pointer(
                    kind: .local(isMutable: false),
                    target: .ref(.bufferElement(parent: roBufRef, index: chunk.start + offset))
                )
                var callArgs: [VMValue] = [elemPtr]
                if let ctxArg = request.ctxArg { callArgs.append(ctxArg) }
                outputs.append(try childVM.runSync(funcID: fnID, captures: caps, args: callArgs))
            }
            return outputs
        case .forEachChunkMut:
            guard let localMutBufBox else {
                throw LilaRuntimeError.invalidControlFlow("missing mutable chunk buffer for forEachChunkMut")
            }
            let subSlice = try makeSliceObject(elementType: inType, bufferRef: .heapBox(localMutBufBox), offset: 0, len: chunk.length, mutable: true)
            let slicePtr: VMValue = .pointer(kind: .local(isMutable: true), target: .heapBox(VMHeapBox(subSlice)))
            var callArgs: [VMValue] = [slicePtr]
            if let ctxArg = request.ctxArg { callArgs.append(ctxArg) }
            _ = try childVM.runSync(funcID: fnID, captures: caps, args: callArgs)
            return []
        case .forEachMut:
            guard let localMutBufBox else {
                throw LilaRuntimeError.invalidControlFlow("missing mutable chunk buffer for forEachMut")
            }
            for offset in 0..<chunk.length {
                let elemPtr: VMValue = .pointer(
                    kind: .local(isMutable: true),
                    target: .ref(.bufferElement(parent: .heapBox(localMutBufBox), index: offset))
                )
                var callArgs: [VMValue] = [elemPtr]
                if let ctxArg = request.ctxArg { callArgs.append(ctxArg) }
                _ = try childVM.runSync(funcID: fnID, captures: caps, args: callArgs)
            }
            return []
        }
    }

    func executeParallelScopedSuspension(request: VMParallelScopedRequest) async throws -> VMValue {
        let partsCount = try validateAndResolveParts(request: request, isComptime: false)
        let isMut = (request.scopedMode == .forEachChunkMut || request.scopedMode == .forEachMut)
        let slice = try unpackSlice(request.sliceArg, mutable: isMut)
        let inType = request.typeArgs[0]
        let outType: LilaType? = (request.scopedMode == .mapChunks || request.scopedMode == .map) ? request.typeArgs[1] : nil
        if slice.len == 0 {
            if let outType {
                return try makeOutputArrayObject(elementType: outType, elements: [])
            }
            return .void
        }
        let partitions = computeBalancedPartitions(totalCount: slice.len, effectiveParts: partsCount)
        let (fnID, caps) = try extractCallback(request.callbackArg)

        let roBufRef: VMRef?
        let mutState: (origCap: Int, fullElems: [VMValue?], chunkBoxes: [VMHeapBox])?
        if isMut {
            roBufRef = nil
            mutState = try splitMutableBufferChunks(slice: slice, partitions: partitions)
        } else {
            let bufVal = try Self.readRefStatic(slice.bufferRef)
            roBufRef = .heapBox(VMHeapBox(bufVal))
            mutState = nil
        }

        let k = partitions.count
        let resultsBox = VMScopedResultsBox(chunkCount: k)
        let sharedModule = module
        let sharedGlobals = globals
        let sharedRuntimeHost = runtimeHost
        let sharedChannelDebug = channelDebugOwnerTracking
        let sharedMode = mode

        func makeChunkTask(_ idx: Int) -> VMParallelTaskBox {
            let part = isMut ? partitions[idx] : BalancedPartition(start: slice.offset + partitions[idx].start, length: partitions[idx].length)
            let localBox = mutState?.chunkBoxes[idx]
            let work: VMParallelTaskBox.WorkClosure = {
                let childVM = LilaVM(
                    module: sharedModule,
                    mode: sharedMode,
                    globals: sharedGlobals,
                    runtimeHost: sharedRuntimeHost,
                    channelDebugOwnerTracking: sharedChannelDebug
                )
                do {
                    let produced = try await childVM.runChunkWork(
                        childVM: childVM,
                        fnID: fnID,
                        caps: caps,
                        request: request,
                        chunk: part,
                        inType: inType,
                        roBufRef: roBufRef,
                        localMutBufBox: localBox,
                        isAsync: true
                    )
                    resultsBox.setOutput(produced, at: idx)
                } catch {
                    resultsBox.setError(error, at: idx)
                }
                return .success(.void)
            }
            return VMParallelTaskBox(resultType: .void, work: work, unconsumedDrop: {})
        }

        var tasks: [VMParallelTaskBox] = []
        tasks.reserveCapacity(max(0, k - 1))
        for i in 0..<(k - 1) {
            let task = makeChunkTask(i)
            tasks.append(task)
            if !VMParallelPool.shared.tryEnqueue(task) {
                if let workFn = task.claimForExecution() {
                    let outcome = await workFn()
                    task.finish(with: outcome)
                }
            }
        }
        // Run final chunk inline on calling thread under trap capture.
        let lastTask = makeChunkTask(k - 1)
        if let workFn = lastTask.claimForExecution() {
            let outcome = await workFn()
            lastTask.finish(with: outcome)
        }
        // Unconditionally join all submitted chunks before returning or rethrowing.
        for i in 0..<(k - 1) {
            let task = tasks[i]
            if resultsBox.hasErrorBefore(i) {
                _ = await task.prepareDrop()
            } else {
                await task.waitUntilCompleted()
            }
        }

        if let mutState {
            try writeBackMutableBufferChunks(
                slice: slice,
                partitions: partitions,
                origCap: mutState.origCap,
                fullElems: mutState.fullElems,
                chunkBoxes: mutState.chunkBoxes
            )
        }

        let (chunkOutputs, errors) = resultsBox.snapshot()
        if let firstErrIdx = errors.firstIndex(where: { $0 != nil }), let firstErr = errors[firstErrIdx] {
            if let outType {
                let irOut = try? module.layouts.lowerType(outType)
                var toDrop: [(VMValue, IRType?)] = []
                for chunkIdx in stride(from: k - 1, through: 0, by: -1) {
                    if let produced = chunkOutputs[chunkIdx] {
                        for v in produced.reversed() {
                            toDrop.append((v, irOut))
                        }
                    }
                }
                await dropValuesIsolatedAsync(toDrop)
            }
            throw firstErr
        }

        if let outType {
            var flat: [VMValue] = []
            for produced in chunkOutputs {
                if let produced {
                    flat.append(contentsOf: produced)
                }
            }
            return try makeOutputArrayObject(elementType: outType, elements: flat)
        }
        return .void
    }
}
