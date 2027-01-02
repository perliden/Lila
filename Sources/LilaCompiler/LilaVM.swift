// LilaVM.swift
//
// Unified register-based virtual machine executing LilaBytecode in both:
// - `.runtime` mode (async, IO, pointers, LiThreads, synchronized objects)
// - `.comptime` mode (synchronous, step/depth budgeted, reflect.*, compileError, lazy globals)

import Foundation

/// Not internally synchronized and not `Sendable`: each REPL state is private
/// state of its owning `LilaREPLSession` actor, which serializes compile and
/// execution turns (one compile/execute turn at a time). `globals` itself is
/// lock-protected but snapshot/restore requires exclusive access to the state.
public final class LilaVMReplState {
    public let lowerer: LilaIRLowerer
    public var bytecode: BytecodeModule
    public let globals: VMGlobalStorage

    public struct Snapshot {
        let lowererSnap: LilaIRLowerer.Snapshot
        let bytecode: BytecodeModule
        let globalValues: (values: [VMValue?], moved: [Bool])
    }

    public init() {
        self.lowerer = LilaIRLowerer()
        self.bytecode = BytecodeModule()
        self.globals = VMGlobalStorage()
    }

    public func snapshot() -> Snapshot {
        Snapshot(
            lowererSnap: lowerer.snapshot(),
            bytecode: bytecode,
            globalValues: globals.snapshot()
        )
    }

    public func restore(_ snap: Snapshot) {
        lowerer.restore(snap.lowererSnap)
        bytecode = snap.bytecode
        globals.restore(snap.globalValues)
    }
}

// MARK: - Comptime Host Bridge

public protocol ComptimeVMHostProtocol: AnyObject, Sendable {
    func evaluateReflect(method: String, targetType: LilaType?, args: [VMValue], module: BytecodeModule) throws -> VMValue
    func evaluateReflectMethod(target: VMValue, method: String, args: [VMValue], module: BytecodeModule) throws -> VMValue
}

/// Optional host capability for comptime runs that execute host-sensitive or
/// nondeterministic intrinsics. Compilation caches consult this after evaluation
/// so host-dependent lowered programs are never reused across host states.
protocol ComptimeHostSensitivityObserving: AnyObject {
    func recordHostSensitiveStateObservation()
}

/// Internal fast path used by the VM to pass precomputed numeric type metadata
/// into comptime reflection without rebuilding it on each call.
protocol VMTypeMetadataAwareComptimeHost: AnyObject {
    func evaluateReflect(
        method: String,
        targetType: LilaType?,
        args: [VMValue],
        module: BytecodeModule,
        metadata: VMTypeMetadata
    ) throws -> VMValue
    func evaluateReflectMethod(
        target: VMValue,
        method: String,
        args: [VMValue],
        module: BytecodeModule,
        metadata: VMTypeMetadata
    ) throws -> VMValue
}


// MARK: - LilaVM

/// Not internally synchronized and not `Sendable`: each VM instance is confined
/// to the single task that executes it (`runSync` or `runAsync`). Only its
/// `globals` storage is shared, and that storage is lock-protected; spawned
/// threads construct their own `LilaVM` instead of sharing one instance.
public final class LilaVM {
    public internal(set) var module: BytecodeModule
    var typeMetadata: VMTypeMetadata
    public let mode: VMExecutionMode
    public let globals: VMGlobalStorage
    public let runtimeHost: LilaRuntimeHost
    let channelDebugOwnerTracking: Bool
    let diagnosticSourceIndex: DiagnosticSourceIndex

    var callStack: [VMCallFrame] = []
    var dropStack: [DropAction] = []
    var regionStack: [VMRegionHeap] = []
    var stepCounter: UInt64 = 0
    var currentBatchControl: VMParallelBatchControl?
    var currentBatchChunkIndex: Int = 0

    // Comptime budget & lazy global state
    var remainingSteps: Int
    let maxStepsLimit: Int
    let maxCallDepth: Int
    /// Observed host/nondeterministic/effectful side effect during comptime
    /// execution (used to suppress memoization of impure compile-time units).
    var comptimeObservedExternalSideEffect: Bool = false
    var evaluatingGlobals: Set<IRGlobalID> = []
    var initializedGlobalGroups: Set<Int> = []
    var evaluatingGlobalGroups: Set<Int> = []

    enum DropAction {
        case dropValue(VMValue, type: IRType?)
        case dropBuffer(elements: [VMValue?], layout: IRBufferLayout, remaining: Int)
        case dropFieldsAfterDeinit(box: VMHeapBox, isStruct: Bool, typeID: IRTypeID)
        case disposeRegion(VMRegionHeap)
    }

    enum VMSuspension {
        case yield
        case lockMonitor(VMSynchronizedBox, String)
        case joinThread(VMThreadHandleBox, IRReg)
        case channelSend(endpoint: VMChannelEndpoint, value: VMValue, typeArgs: [LilaType], dstReg: IRReg)
        case channelRecv(endpoint: VMChannelEndpoint, typeArgs: [LilaType], dstReg: IRReg)
        case pipeRecvAbortable(control: VMPipeControlBox, endpoint: VMChannelEndpoint, typeArgs: [LilaType], dstReg: IRReg)
        case pipeRecvAbortablePush(control: VMPipeControlBox, endpoint: VMChannelEndpoint, arrayArg: VMValue, typeArgs: [LilaType], dstReg: IRReg)
        case pipeCallSink(control: VMPipeControlBox, sink: VMValue, item: VMValue, dstReg: IRReg)
        case parallelOffload(task: VMParallelTaskBox, dstReg: IRReg)
        case parallelRunInline(task: VMParallelTaskBox, dstReg: IRReg)
        case parallelWait(task: VMParallelTaskBox, dstReg: IRReg)
        case parallelPendingDrop(task: VMParallelTaskBox, dstReg: IRReg)
        case parallelScoped(request: VMParallelScopedRequest, dstReg: IRReg)
        case parallelScopedTasks(jobs: [(VMValue, LilaType)], returnTypes: [LilaType]?, dstReg: IRReg)
        case parallelBatch(request: VMParallelBatchRequest, dstReg: IRReg)
    }

    enum StepResult {
        case completed(VMValue)
        case suspend(VMSuspension)
    }

    public init(
        module: BytecodeModule,
        mode: VMExecutionMode,
        globals: VMGlobalStorage? = nil,
        runtimeHost: LilaRuntimeHost? = nil,
        channelDebugOwnerTracking: Bool = true,
        sourceFiles: [String: String] = [:],
        sourceTokens: [String: [LilaToken]] = [:]
    ) {
        self.module = module
        self.typeMetadata = VMTypeMetadata(module: module)
        self.mode = mode
        self.globals = globals ?? VMGlobalStorage(count: module.globals.count)
        self.diagnosticSourceIndex = DiagnosticSourceIndex(sources: sourceFiles, tokens: sourceTokens)
        self.globals.ensureCapacity(module.globals.count)
        self.channelDebugOwnerTracking = channelDebugOwnerTracking
        if let runtimeHost {
            self.runtimeHost = runtimeHost
        } else if case .runtime(let output) = mode {
            self.runtimeHost = LilaRuntimeHost(output: output)
        } else {
            self.runtimeHost = LilaRuntimeHost()
        }
        if case .comptime(_, let maxSteps, let maxDepth) = mode {
            self.remainingSteps = maxSteps
            self.maxStepsLimit = maxSteps
            self.maxCallDepth = maxDepth
        } else {
            self.remainingSteps = Int.max
            self.maxStepsLimit = Int.max
            self.maxCallDepth = Int.max
        }
    }

    public func updateModule(_ newModule: BytecodeModule) {
        self.module = newModule
        self.typeMetadata = VMTypeMetadata(module: newModule)
        self.globals.ensureCapacity(newModule.globals.count)
    }

    // MARK: - Public Execution Entry Points

    /// Runs a function synchronously in `.comptime` mode.
    public func runSync(funcID: IRFuncID, captures: [VMCaptureCell] = [], args: [VMValue] = []) throws -> VMValue {
        try pushEntryFrame(funcID: funcID, captures: captures, args: args)
        defer { cleanupFramesOnError() }
        while true {
            switch try runUntilSuspend() {
            case .completed(let val):
                return val
            case .suspend:
                throw LilaCompileError.comptimeUnsupportedOperation("async suspension is not allowed at compile time")
            }
        }
    }

    /// Runs a function asynchronously in `.runtime` mode.
    public func runAsync(funcID: IRFuncID, captures: [VMCaptureCell] = [], args: [VMValue] = []) async throws -> VMValue {
        try pushEntryFrame(funcID: funcID, captures: captures, args: args)
        do {
            return try await driveAsyncLoop(checkFatalOnJoin: true)
        } catch {
            await cleanupFramesOnErrorAsync()
            throw error
        }
    }

    private func driveAsyncLoop(checkFatalOnJoin: Bool) async throws -> VMValue {
        while true {
            switch try runUntilSuspend() {
            case .completed(let val):
                return val
            case .suspend(let suspension):
                try await handleSuspension(suspension, checkFatalOnJoin: checkFatalOnJoin)
            }
        }
    }

    private func handleSuspension(_ suspension: VMSuspension, checkFatalOnJoin: Bool) async throws {
        switch suspension {
        case .yield:
            await Task.yield()
        case .lockMonitor(let box, let threadName):
            await box.monitor.lock(for: threadName)
            if let frame = callStack.last {
                frame.heldMonitors.append(box)
            }
        case .joinThread(let handleBox, let dstReg):
            let joinedVal = try await awaitThreadJoin(handleBox, checkFatalOnJoin: checkFatalOnJoin)
            if let frame = callStack.last {
                frame.registers[dstReg] = joinedVal
            }
        case .channelSend(let endpoint, let value, let typeArgs, let dstReg):
            let result = try await executeChannelSendSuspension(
                endpoint: endpoint,
                value: value,
                typeArgs: typeArgs
            )
            if let frame = callStack.last {
                frame.registers[dstReg] = result
            }
        case .channelRecv(let endpoint, let typeArgs, let dstReg):
            let result = try await executeChannelRecvSuspension(
                endpoint: endpoint,
                typeArgs: typeArgs
            )
            if let frame = callStack.last {
                frame.registers[dstReg] = result
            }
        case .pipeRecvAbortable(let control, let endpoint, let typeArgs, let dstReg):
            let result = try await executePipeRecvAbortableSuspension(
                control: control,
                endpoint: endpoint,
                typeArgs: typeArgs
            )
            if let frame = callStack.last {
                frame.registers[dstReg] = result
            }
        case .pipeRecvAbortablePush(let control, let endpoint, let arrayArg, let typeArgs, let dstReg):
            let result = try await executePipeRecvAbortablePushSuspension(
                control: control,
                endpoint: endpoint,
                arrayArg: arrayArg,
                typeArgs: typeArgs
            )
            if let frame = callStack.last {
                frame.registers[dstReg] = result
            }
        case .pipeCallSink(let control, let sink, let item, let dstReg):
            let result = try await executePipeCallSinkSuspension(
                control: control,
                sink: sink,
                item: item
            )
            if let frame = callStack.last {
                frame.registers[dstReg] = result
            }
        case .parallelOffload(let task, let dstReg):
            let result = await executeParallelOffloadSuspension(task: task)
            if let frame = callStack.last {
                frame.registers[dstReg] = result
            }
        case .parallelRunInline(let task, let dstReg):
            let result = await executeParallelRunInlineSuspension(task: task)
            if let frame = callStack.last {
                frame.registers[dstReg] = result
            }
        case .parallelWait(let task, let dstReg):
            await executeParallelWaitSuspension(task: task)
            if let frame = callStack.last {
                frame.registers[dstReg] = .void
            }
        case .parallelPendingDrop(let task, let dstReg):
            await executeParallelPendingDropSuspension(task: task)
            if let frame = callStack.last {
                frame.registers[dstReg] = .void
            }
        case .parallelScoped(let request, let dstReg):
            let result = try await executeParallelScopedSuspension(request: request)
            if let frame = callStack.last {
                frame.registers[dstReg] = result
            }
        case .parallelScopedTasks(let jobs, let returnTypes, let dstReg):
            let result = try await executeParallelScopedTasksSuspension(jobs: jobs, returnTypes: returnTypes)
            if let frame = callStack.last {
                frame.registers[dstReg] = result
            }
        case .parallelBatch(let request, let dstReg):
            let result = try await executeParallelBatchSuspension(request: request)
            if let frame = callStack.last {
                frame.registers[dstReg] = result
            }
        }
    }

    private func awaitThreadJoin(_ handleBox: VMThreadHandleBox, checkFatalOnJoin: Bool) async throws -> VMValue {
        switch try handleBox.beginJoin() {
        case .immediate(let value):
            return value
        case .awaitTask(let task):
            defer { handleBox.endJoin() }
            do {
                return try await task.value
            } catch {
                if checkFatalOnJoin {
                    try LilaTaskContext.coordinator?.checkFatalError()
                }
                throw error
            }
        }
    }

    func drainDropsAsync() async throws {
        try drainDrops()
        while !callStack.isEmpty {
            _ = try await driveAsyncLoop(checkFatalOnJoin: false)
        }
    }

    /// Initializes all top-level globals and invokes `mainFuncID` in `.runtime` mode.
    public func runProgram() async throws -> Int32 {
        var initializedGroups = Set<Int>()
        for gid in module.globalInitOrder {
            let g = module.globals[gid]
            if let groupID = g.initGroupID {
                guard !initializedGroups.contains(groupID) else { continue }
                if let initFn = g.initFunc {
                    _ = try await runAsync(funcID: initFn)
                }
                initializedGroups.insert(groupID)
                continue
            }
            if let initFn = g.initFunc {
                let val = try await runAsync(funcID: initFn)
                globals.set(gid, value: val)
            }
        }
        guard let mainID = module.mainFuncID else {
            throw LilaRuntimeError.missingEntryPoint("main")
        }
        let mainResult = try await runAsync(funcID: mainID)
        try LilaTaskContext.coordinator?.checkFatalError()
        if case .int32(let code) = mainResult {
            return code
        }
        if case .int64(let code) = mainResult {
            guard let exitCode = Int32(exactly: code) else {
                throw LilaRuntimeError.conversionOverflow(from: "Int64", to: "Int32")
            }
            return exitCode
        }
        if case .void = mainResult {
            return 0
        }
        throw LilaRuntimeError.typeMismatch(
            expected: "Int32, Int64, or Void",
            actual: mainResult.typeName(in: module)
        )
    }

    private func pushEntryFrame(funcID: IRFuncID, captures: [VMCaptureCell], args: [VMValue]) throws {
        callStack.removeAll(keepingCapacity: true)
        dropStack.removeAll(keepingCapacity: true)
        regionStack.removeAll(keepingCapacity: true)
        guard funcID >= 0 && funcID < module.functions.count else {
            throw LilaRuntimeError.undefinedFunction("unknown function")
        }
        let fn = module.functions[funcID]
        let frame = VMCallFrame(funcID: funcID, function: fn, captures: captures, dstReg: nil)
        guard args.count == fn.paramRegisters.count else {
            throw LilaRuntimeError.argumentCountMismatch(expected: fn.paramRegisters.count, actual: args.count)
        }
        for (idx, reg) in fn.paramRegisters.enumerated() {
            frame.registers[reg] = args[idx]
        }
        if fn.isIsolatedObjectMethod, !args.isEmpty, let region = try extractRegion(from: args[0]) {
            regionStack.append(region)
            frame.pushedRegionCount += 1
        }
        callStack.append(frame)
    }

    /// Unlocks held monitors innermost-first and returns guarded register values
    /// in drop order (innermost frame/register last).
    private func unlockHeldMonitorsAndCollectGuardedValues() -> [(VMValue, IRType?)] {
        let threadName = LilaTaskContext.threadName
        var guardedValues: [(VMValue, IRType?)] = []
        for frame in callStack.reversed() {
            for mon in frame.heldMonitors.reversed() {
                mon.monitor.unlock(for: threadName)
            }
            for entry in frame.guardedDrops.reversed() {
                if let flagReg = entry.flagReg, case .bool(true) = frame.registers[flagReg] {
                    continue
                }
                let localType: IRType? = frame.function.localTypes.indices.contains(entry.reg)
                    ? frame.function.localTypes[entry.reg]
                    : nil
                guardedValues.append((frame.registers[entry.reg], localType))
            }
        }
        return guardedValues
    }

    private func resetErrorStacks() {
        callStack.removeAll(keepingCapacity: true)
        dropStack.removeAll(keepingCapacity: true)
        regionStack.removeAll(keepingCapacity: true)
        evaluatingGlobals.removeAll(keepingCapacity: true)
        evaluatingGlobalGroups.removeAll(keepingCapacity: true)
    }

    private func cleanupFramesOnError() {
        _ = unlockHeldMonitorsAndCollectGuardedValues()
        resetErrorStacks()
    }

    private func cleanupFramesOnErrorAsync() async {
        let guardedValues = unlockHeldMonitorsAndCollectGuardedValues()
        resetErrorStacks()

        guard !guardedValues.isEmpty else { return }
        // Push in reverse of wanted drop order so LIFO dropStack pops nearest-first
        for (val, type) in guardedValues.reversed() {
            enqueueDrop(val, type: type)
        }
        do {
            try await drainDropsAsync()
        } catch {
            cleanupFramesOnError()
        }
    }

}
