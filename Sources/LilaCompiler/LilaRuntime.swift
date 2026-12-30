// LilaRuntime.swift
//
// Runtime primitives, concurrency coordination, REPL session state,
// and the VM-backed execution driver (LilaRunner) for LILA.

import Foundation

// MARK: - Concurrency Synchronization & Task Context

/// Asynchronous FIFO reentrant monitor keyed by `LiThread` identity (`LilaTaskContext.threadName`).
/// Safe as `@unchecked Sendable`: `stateLock` guards all mutable state, and waiter continuations are
/// resumed only after `stateLock` has been released.
public final class LilaReentrantMonitor: @unchecked Sendable {
    private let stateLock = NSLock()
    private var ownerThread: String? = nil
    private var recursionDepth: Int = 0
    private var waiters: [(thread: String, continuation: CheckedContinuation<Void, Never>)] = []

    public init() {}

    /// Acquires the monitor for `thread` if it is unowned or already owned by `thread` (reentrant).
    /// Caller must hold `stateLock`.
    private func tryAcquireLocked(for thread: String) -> Bool {
        guard ownerThread == nil || ownerThread == thread else { return false }
        ownerThread = thread
        recursionDepth += 1
        return true
    }

    public func lock(for thread: String) async {
        let acquiredImmediately: Bool = {
            stateLock.lock()
            defer { stateLock.unlock() }
            return tryAcquireLocked(for: thread)
        }()
        if acquiredImmediately { return }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            stateLock.lock()
            if tryAcquireLocked(for: thread) {
                stateLock.unlock()
                continuation.resume()
            } else {
                waiters.append((thread: thread, continuation: continuation))
                stateLock.unlock()
            }
        }
    }

    public func unlock(for thread: String) {
        stateLock.lock()
        guard ownerThread == thread, recursionDepth > 0 else {
            stateLock.unlock()
            return
        }
        recursionDepth -= 1
        if recursionDepth > 0 {
            stateLock.unlock()
            return
        }
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            ownerThread = next.thread
            recursionDepth = 1
            stateLock.unlock()
            next.continuation.resume()
        } else {
            ownerThread = nil
            stateLock.unlock()
        }
    }
}

/// Shared coordinator for a single top-level program run: assigns thread names, tracks active worker tasks, and propagates fatal thread errors.
/// Safe as `@unchecked Sendable`: `lock` guards all mutable state, and cancel closures are invoked
/// only after `lock` has been released.
final class LilaThreadCoordinator: @unchecked Sendable {
    private enum TaskState {
        case reserved
        case active(@Sendable () -> Void)
        case cancelWhenRegistered
        case completedBeforeRegistration
    }

    private let lock = NSLock()
    private var nextThreadId: Int = 0
    private var taskStates: [Int: TaskState] = [:]
    private var fatalError: Error? = nil

    /// Removes active cancellations and queues cancellation for reserved slots.
    /// Caller must hold `lock`.
    private func takeCancelsLocked() -> [@Sendable () -> Void] {
        var cancels: [@Sendable () -> Void] = []
        for id in taskStates.keys.sorted() {
            guard let state = taskStates[id] else { continue }
            switch state {
            case .active(let cancel):
                cancels.append(cancel)
                taskStates.removeValue(forKey: id)
            case .reserved:
                taskStates[id] = .cancelWhenRegistered
            case .cancelWhenRegistered, .completedBeforeRegistration:
                break
            }
        }
        return cancels
    }

    func allocateThread() -> (id: Int, name: String) {
        lock.lock()
        defer { lock.unlock() }
        nextThreadId += 1
        let id = nextThreadId
        // Reserve the cancellation slot before the worker can run `unregisterTask(id:)`.
        taskStates[id] = .reserved
        return (id, "LiThread-\(id)")
    }

    func registerCancelableTask(id: Int, cancel: @escaping @Sendable () -> Void) {
        lock.lock()
        var shouldCancel = false
        switch taskStates[id] {
        case .reserved?, .active?, .none:
            if fatalError != nil {
                taskStates.removeValue(forKey: id)
                shouldCancel = true
            } else {
                taskStates[id] = .active(cancel)
            }
        case .cancelWhenRegistered?:
            taskStates.removeValue(forKey: id)
            shouldCancel = true
        case .completedBeforeRegistration?:
            taskStates.removeValue(forKey: id)
        }
        lock.unlock()
        if shouldCancel {
            cancel()
        }
    }

    func unregisterTask(id: Int) {
        lock.lock()
        if let state = taskStates[id] {
            switch state {
            case .reserved, .cancelWhenRegistered:
                taskStates[id] = .completedBeforeRegistration
            case .active:
                taskStates.removeValue(forKey: id)
            case .completedBeforeRegistration:
                break
            }
        }
        lock.unlock()
    }

    func recordFatalError(_ error: Error) {
        lock.lock()
        if fatalError == nil {
            fatalError = error
        }
        let cancels = takeCancelsLocked()
        lock.unlock()
        for cancel in cancels {
            cancel()
        }
    }

    func checkFatalError() throws {
        lock.lock()
        let err = fatalError
        lock.unlock()
        if let err {
            throw err
        }
    }

    func cancelAllRemaining() {
        lock.lock()
        let cancels = takeCancelsLocked()
        lock.unlock()
        for cancel in cancels {
            cancel()
        }
    }
}

enum LilaTaskContext {
    @TaskLocal static var threadName: String = "main"
    @TaskLocal static var coordinator: LilaThreadCoordinator?
}

// MARK: - Runtime Errors

public struct LilaRuntimeError: Error, Equatable, Sendable, CustomStringConvertible {
    public enum Kind: Equatable, Sendable {
        case undefinedVariable(String)
        case cannotAssignToImmutableVariable(String)
        case undefinedFunction(String)
        case argumentCountMismatch(expected: Int, actual: Int)
        case typeMismatch(expected: String, actual: String)
        case divisionByZero
        case integerOverflow
        case invalidShiftAmount(amount: String, type: String, bitWidth: Int)
        case conversionOverflow(from: String, to: String)
        case invalidControlFlow(String)
        case missingEntryPoint(String)
        case cannotAssignToImmutableField(type: String, field: String)
        case uninitializedField(type: String, field: String)
        case trap(String)
        case threadError(thread: String, message: String)
    }

    public let kind: Kind
    public let span: SourceSpan?

    public init(kind: Kind, span: SourceSpan? = nil) {
        self.kind = kind
        self.span = span
    }

    /// Returns a copy of this diagnostic with `span` attached.
    public func withSpan(_ span: SourceSpan) -> LilaRuntimeError {
        LilaRuntimeError(kind: kind, span: span)
    }

    public static func == (lhs: LilaRuntimeError, rhs: LilaRuntimeError) -> Bool {
        lhs.kind == rhs.kind
    }

    // MARK: Case Factories
    // Enum-style construction is preserved via static factories named after each kind case.

    public static func undefinedVariable(_ value: String) -> LilaRuntimeError { LilaRuntimeError(kind: .undefinedVariable(value)) }
    public static func cannotAssignToImmutableVariable(_ value: String) -> LilaRuntimeError { LilaRuntimeError(kind: .cannotAssignToImmutableVariable(value)) }
    public static func undefinedFunction(_ value: String) -> LilaRuntimeError { LilaRuntimeError(kind: .undefinedFunction(value)) }
    public static func argumentCountMismatch(expected: Int, actual: Int) -> LilaRuntimeError { LilaRuntimeError(kind: .argumentCountMismatch(expected: expected, actual: actual)) }
    public static func typeMismatch(expected: String, actual: String) -> LilaRuntimeError { LilaRuntimeError(kind: .typeMismatch(expected: expected, actual: actual)) }
    public static var divisionByZero: LilaRuntimeError { LilaRuntimeError(kind: .divisionByZero) }
    public static var integerOverflow: LilaRuntimeError { LilaRuntimeError(kind: .integerOverflow) }
    public static func invalidShiftAmount(amount: String, type: String, bitWidth: Int) -> LilaRuntimeError { LilaRuntimeError(kind: .invalidShiftAmount(amount: amount, type: type, bitWidth: bitWidth)) }
    public static func conversionOverflow(from: String, to: String) -> LilaRuntimeError { LilaRuntimeError(kind: .conversionOverflow(from: from, to: to)) }
    public static func invalidControlFlow(_ value: String) -> LilaRuntimeError { LilaRuntimeError(kind: .invalidControlFlow(value)) }
    public static func missingEntryPoint(_ value: String) -> LilaRuntimeError { LilaRuntimeError(kind: .missingEntryPoint(value)) }
    public static func cannotAssignToImmutableField(type: String, field: String) -> LilaRuntimeError { LilaRuntimeError(kind: .cannotAssignToImmutableField(type: type, field: field)) }
    public static func uninitializedField(type: String, field: String) -> LilaRuntimeError { LilaRuntimeError(kind: .uninitializedField(type: type, field: field)) }
    public static func trap(_ value: String) -> LilaRuntimeError { LilaRuntimeError(kind: .trap(value)) }
    public static func threadError(thread: String, message: String) -> LilaRuntimeError { LilaRuntimeError(kind: .threadError(thread: thread, message: message)) }

    public var description: String {
        LilaDiagnosticFormatting.canonicalMessage(rawDescription)
    }

    private var rawDescription: String {
        switch kind {
        case .undefinedVariable(let name):
            return "runtime error: undefined variable '\(LilaDiagnosticFormatting.displayName(name))'"
        case .cannotAssignToImmutableVariable(let name):
            return "runtime error: cannot assign to immutable variable '\(name)'"
        case .undefinedFunction(let name):
            let display = LilaDiagnosticFormatting.callableDisplayName(name)
            return display == "unknown function"
                ? "runtime error: undefined function"
                : "runtime error: undefined function '\(display)'"
        case .argumentCountMismatch(let expected, let actual):
            return "runtime error: argument count mismatch: expected \(expected), found \(actual)"
        case .typeMismatch(let expected, let actual):
            return "runtime error: type mismatch: expected '\(expected)', found '\(actual)'"
        case .divisionByZero:
            return "runtime error: division by zero"
        case .integerOverflow:
            return "runtime error: integer arithmetic overflow"
        case .invalidShiftAmount(let amount, let type, let bitWidth):
            return "runtime error: shift amount '\(amount)' is out of range for '\(type)' (valid range: 0..<\(bitWidth))"
        case .conversionOverflow(let from, let to):
            return "runtime error: numeric conversion from '\(from)' to '\(to)' overflowed"
        case .invalidControlFlow(let msg):
            return "runtime error: \(msg)"
        case .missingEntryPoint(let name):
            return "runtime error: missing entry point '\(name)'"
        case .cannotAssignToImmutableField(let type, let field):
            return "runtime error: cannot assign to immutable 'let' field '\(field)' of object '\(type)'"
        case .uninitializedField(let type, let field):
            return "runtime error: field '\(field)' of object '\(type)' is not initialized"
        case .trap(let msg):
            return "runtime error: \(msg)"
        case .threadError(let thread, let msg):
            return "runtime error in thread '\(thread)': \(msg)"
        }
    }
}

// MARK: - REPL Session

/// Persistent compile and VM state across interactive REPL turns.
///
/// Actor-isolated so `typeEnv` and `vmState` are private to the session. Turns
/// are also serialized non-reentrantly: because `runTurn` awaits VM execution,
/// a concurrent turn enters the actor during that suspension and waits in
/// `beginTurn()` instead of observing partially updated state.
public actor LilaREPLSession {
    private var typeEnv = LilaTypeEnv()
    private let vmState = LilaVMReplState()
    private var turnInProgress = false
    private var queuedTurnWaiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    /// Runs one complete parse/type-check/execute turn while holding exclusive
    /// access to the session state. On execution failure the VM state is rolled
    /// back to its pre-turn snapshot and `typeEnv` remains unchanged.
    func runTurn(
        source: String,
        strictness: LilaStrictnessLevel,
        buildMode: LilaBuildMode = .debug,
        outputHandler: @escaping LilaRuntimeHost.OutputHandler,
        warningHandler: @escaping LilaRunner.WarningHandler,
        runtimeHost: LilaRuntimeHost
    ) async throws -> VMValue? {
        await beginTurn()
        defer { endTurn() }

        let statements = try parseLila(source: source)
        let checked = try LilaTypeChecker.checkAndLowerInteractive(
            statements,
            in: typeEnv,
            defaultStrictness: strictness,
            buildMode: buildMode,
            runtimeHost: runtimeHost
        )
        for warning in checked.warnings {
            warningHandler(warning)
        }
        let coordinator = LilaThreadCoordinator()
        let lastValue = try await LilaTaskContext.$coordinator.withValue(coordinator) {
            try await LilaTaskContext.$threadName.withValue("main") {
                defer { coordinator.cancelAllRemaining() }
                return try await executeTurn(
                    lowered: checked.lowered,
                    exprTypes: checked.exprTypes,
                    callableStructTargets: LoweredASTBuilder.extractCallableStructTargets(from: checked.nextTypeEnv),
                    coordinator: coordinator,
                    outputHandler: outputHandler,
                    runtimeHost: runtimeHost,
                    buildMode: buildMode
                )
            }
        }
        typeEnv = checked.nextTypeEnv
        return lastValue
    }

    /// Waits until any in-flight turn has finished. Holding a continuation while
    /// `turnInProgress` stays true prevents actor reentrancy from starting a
    /// second turn during a suspended first turn.
    private func beginTurn() async {
        if !turnInProgress {
            turnInProgress = true
            return
        }
        await withCheckedContinuation { continuation in
            queuedTurnWaiters.append(continuation)
        }
    }

    private func endTurn() {
        if queuedTurnWaiters.isEmpty {
            turnInProgress = false
        } else {
            let next = queuedTurnWaiters.removeFirst()
            next.resume()
        }
    }

    /// Executes one already type-checked interactive turn, rolling back the
    /// session VM state on failure. Caller holds the turn serialization gate.
    private func executeTurn(
        lowered: [LoweredStmt],
        exprTypes: CheckedExprTypeTable,
        callableStructTargets: [String: LoweredCallableStructTarget],
        coordinator: LilaThreadCoordinator,
        outputHandler: @escaping LilaRuntimeHost.OutputHandler,
        runtimeHost: LilaRuntimeHost,
        buildMode: LilaBuildMode
    ) async throws -> VMValue? {
        let snap = vmState.snapshot()
        do {
            let turn = try vmState.lowerer.lowerInteractiveTurn(
                statements: lowered,
                exprTypes: exprTypes,
                callableStructTargets: callableStructTargets
            )
            LilaBytecodeCompiler.sync(from: turn.module, into: &vmState.bytecode)
            vmState.globals.ensureCapacity(vmState.bytecode.globals.count)
            var lastValue: VMValue? = nil
            if let entryID = turn.entryFuncID {
                let vm = LilaVM(
                    module: vmState.bytecode,
                    mode: .runtime(output: outputHandler),
                    globals: vmState.globals,
                    runtimeHost: runtimeHost,
                    channelDebugOwnerTracking: buildMode == .debug
                )
                let val = try await vm.runAsync(funcID: entryID)
                if turn.printsLastExpr {
                    lastValue = val
                    if val != .void {
                        let str = try val.format(in: vmState.bytecode, metadata: vm.typeMetadata) { ref in
                            try LilaVM.readRefStatic(ref)
                        }
                        outputHandler(str + "\n")
                    }
                }
            }
            try coordinator.checkFatalError()
            return lastValue
        } catch {
            vmState.restore(snap)
            throw error
        }
    }
}

// MARK: - LilaRunner

/// Compiles LILA programs through type checking, comptime evaluation, IR lowering,
/// bytecode compilation, and executes them on `LilaVM`.
public final class LilaRunner: Sendable {
    public typealias OutputHandler = LilaRuntimeHost.OutputHandler
    public typealias WarningHandler = @Sendable (LilaCompileWarning) -> Void

    private let outputHandler: OutputHandler
    private let warningHandler: WarningHandler
    public let strictness: LilaStrictnessLevel
    public let buildMode: LilaBuildMode
    public let runtimeHost: LilaRuntimeHost

    public init(
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        output: @escaping OutputHandler = { Swift.print($0, terminator: "") },
        warningHandler: @escaping WarningHandler = { _ in }
    ) {
        self.strictness = strictness
        self.buildMode = buildMode
        self.outputHandler = output
        self.warningHandler = warningHandler
        self.runtimeHost = LilaRuntimeHost(output: output)
    }

    public init(
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        runtimeHost: LilaRuntimeHost,
        warningHandler: @escaping WarningHandler = { _ in }
    ) {
        self.strictness = strictness
        self.buildMode = buildMode
        self.runtimeHost = runtimeHost
        self.outputHandler = runtimeHost.output
        self.warningHandler = warningHandler
    }

    /// Type-checks, lowers, and executes a program starting from global declarations, then invokes `main()`.
    /// - Returns: The integer exit code returned by `main()` (or 0 if `main()` returns `Void`).
    @discardableResult
    public func run(statements: [LilaStmt]) async throws -> Int32 {
        let checked = try LilaTypeChecker.checkAndLowerProgram(
            statements,
            defaultStrictness: strictness,
            buildMode: buildMode,
            runtimeHost: runtimeHost
        )
        emitWarnings(checked.warnings)
        return try await executeCheckedProgram(checked.lowered)
    }

    /// Parses, type-checks, lowers, and executes a multi-file LILA program.
    @discardableResult
    public func run(
        files: [LilaSourceFile],
        stdlibPath: String? = nil,
        sourceRoot: String? = nil
    ) async throws -> Int32 {
        let parsedFiles = try Self.parseSourceFiles(files)
        let checked = try LilaTypeChecker.checkAndLowerProgram(
            files: parsedFiles,
            requireEntryFile: true,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            defaultStrictness: strictness,
            buildMode: buildMode,
            runtimeHost: runtimeHost
        )
        emitWarnings(checked.warnings)
        guard checked.mainName != nil else {
            throw LilaCompileError.missingEntryPoint("main")
        }
        var sourceFiles: [String: String] = [:]
        var sourceTokens: [String: [LilaToken]] = [:]
        for parsed in parsedFiles {
            if let source = parsed.source {
                for key in [parsed.spans.file, parsed.filePath, parsed.name].compactMap({ $0 }) {
                    sourceFiles[key] = source
                    sourceTokens[key] = parsed.tokens
                }
            }
        }
        return try await executeCheckedProgram(
            checked.lowered,
            sourceFiles: sourceFiles,
            sourceTokens: sourceTokens
        )
    }

    /// Parses and executes a LILA program.
    @discardableResult
    public func run(source: String) async throws -> Int32 {
        let (statements, spans, tokens) = try parseLilaWithSpans(source: source)
        let checked = try LilaTypeChecker.checkAndLowerProgram(
            files: [LilaParsedFile(name: "main.lila", statements: statements, spans: spans, source: source, tokens: tokens)],
            requireEntryFile: true,
            defaultStrictness: strictness,
            buildMode: buildMode,
            runtimeHost: runtimeHost
        )
        emitWarnings(checked.warnings)
        guard checked.mainName != nil else {
            throw LilaCompileError.missingEntryPoint("main")
        }
        return try await executeCheckedProgram(
            checked.lowered,
            sourceFiles: ["main.lila": source],
            sourceTokens: ["main.lila": tokens]
        )
    }

    private func emitWarnings(_ warnings: [LilaCompileWarning]) {
        for warning in warnings {
            warningHandler(warning)
        }
    }

    private func executeCheckedProgram(
        _ loweredProgram: LoweredProgram,
        sourceFiles: [String: String] = [:],
        sourceTokens: [String: [LilaToken]] = [:]
    ) async throws -> Int32 {
        let coordinator = LilaThreadCoordinator()
        return try await LilaTaskContext.$coordinator.withValue(coordinator) {
            try await LilaTaskContext.$threadName.withValue("main") {
                defer { coordinator.cancelAllRemaining() }

                var keyedLowered = loweredProgram
                let contentIdentity = LilaLoweredProgramIdentity.materializeCacheKeys(&keyedLowered)
                let irModule = try LilaIRLowerer.lowerProgram(
                    loweredProgram,
                    precomputedContentIdentity: contentIdentity
                )
                let bcModule = LilaBytecodeCompiler.compile(irModule, cacheKey: keyedLowered.cacheKey)
                let vm = LilaVM(
                    module: bcModule,
                    mode: .runtime(output: outputHandler),
                    runtimeHost: runtimeHost,
                    channelDebugOwnerTracking: buildMode == .debug,
                    sourceFiles: sourceFiles,
                    sourceTokens: sourceTokens
                )
                return try await vm.runProgram()
            }
        }
    }

    /// Interactive REPL execution: executes statements and expressions directly without requiring `fn main()`.
    @discardableResult
    public func runInteractive(
        source: String,
        session: LilaREPLSession,
        strictness: LilaStrictnessLevel? = nil,
        buildMode: LilaBuildMode? = nil
    ) async throws -> VMValue? {
        return try await session.runTurn(
            source: source,
            strictness: strictness ?? self.strictness,
            buildMode: buildMode ?? self.buildMode,
            outputHandler: outputHandler,
            warningHandler: warningHandler,
            runtimeHost: runtimeHost
        )
    }

    // MARK: - Static Utilities

    private static func parseSourceFiles(_ files: [LilaSourceFile]) throws -> [LilaParsedFile] {
        try files.map {
            let fileName = $0.filePath ?? $0.name
            let (statements, spans, tokens) = try parseLilaWithSpans(source: $0.source, fileName: fileName)
            return LilaParsedFile(
                name: $0.name,
                statements: statements,
                filePath: $0.filePath,
                spans: spans,
                source: $0.source,
                tokens: tokens
            )
        }
    }

    /// Parses and type-checks a set of LILA files without executing `main()` (entry file optional for library checks).
    public static func checkOnly(
        files: [LilaSourceFile],
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug
    ) throws {
        _ = try checkOnlyWithWarnings(
            files: files,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            strictness: strictness,
            buildMode: buildMode
        )
    }

    /// Parses and type-checks a set of LILA files without executing `main()`, returning compile warnings.
    public static func checkOnlyWithWarnings(
        files: [LilaSourceFile],
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug
    ) throws -> [LilaCompileWarning] {
        let parsedFiles = try Self.parseSourceFiles(files)
        let checked = try LilaTypeChecker.checkProgramWithWarnings(
            files: parsedFiles,
            requireEntryFile: false,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            defaultStrictness: strictness,
            buildMode: buildMode
        )
        return checked.warnings
    }

    /// Compiles files to typed CFG IR and optionally appends disassembled register bytecode.
    public static func dumpIR(
        files: [LilaSourceFile],
        includeBytecode: Bool = false,
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug
    ) throws -> String {
        let parsedFiles = try Self.parseSourceFiles(files)
        let checked = try LilaTypeChecker.checkAndLowerProgram(
            files: parsedFiles,
            requireEntryFile: false,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            defaultStrictness: strictness,
            buildMode: buildMode
        )
        var keyedLowered = checked.lowered
        let contentIdentity = LilaLoweredProgramIdentity.materializeCacheKeys(&keyedLowered)
        let irModule = try LilaIRLowerer.lowerProgram(
            checked.lowered,
            precomputedContentIdentity: contentIdentity
        )
        if includeBytecode {
            let bc = LilaBytecodeCompiler.compile(irModule, cacheKey: keyedLowered.cacheKey)
            return irModule.dump() + "\n\n" + bc.disassemble()
        }
        return irModule.dump()
    }

    /// Compiles a single source string to typed CFG IR and optionally appends disassembled register bytecode.
    public static func dumpIR(
        source: String,
        includeBytecode: Bool = false,
        stdlibPath: String? = nil,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug
    ) throws -> String {
        try dumpIR(
            files: [LilaSourceFile(name: "main.lila", source: source)],
            includeBytecode: includeBytecode,
            stdlibPath: stdlibPath,
            strictness: strictness,
            buildMode: buildMode
        )
    }

    /// Safe as `@unchecked Sendable`: `lock` guards all reads and inout mutations of `value`.
    private final class LockedBox<Value>: @unchecked Sendable {
        private var value: Value
        private let lock = NSLock()

        init(_ initial: Value) {
            self.value = initial
        }

        func withLock<R>(_ body: (inout Value) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&value)
        }

        func read() -> Value {
            withLock { $0 }
        }
    }

    /// Safe as `@unchecked Sendable`: all mutable cursor state is confined to the lock-protected `state` box.
    private final class StdinLineFeed: @unchecked Sendable {
        private let state: LockedBox<(lines: [String], index: Int)>

        init(lines: [String]) {
            self.state = LockedBox((lines: lines, index: 0))
        }

        func nextLine() -> String? {
            state.withLock { cursor in
                guard cursor.index < cursor.lines.count else { return nil }
                let line = cursor.lines[cursor.index]
                cursor.index += 1
                return line
            }
        }
    }

    /// Convenience utility to run a multi-file program and capture its output as a string.
    public static func runAndCaptureOutput(
        files: [LilaSourceFile],
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug
    ) async throws -> String {
        try await runAndCaptureOutputWithWarnings(
            files: files,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            strictness: strictness,
            buildMode: buildMode
        ).output
    }

    /// Builds a runner capturing stdout and warnings into lock-protected collectors, runs `body`, and returns both.
    private static func captureOutputAndWarnings(
        strictness: LilaStrictnessLevel,
        buildMode: LilaBuildMode = .debug,
        run body: (LilaRunner) async throws -> Void
    ) async throws -> (output: String, warnings: [LilaCompileWarning]) {
        let collector = LockedBox("")
        let warningCollector = LockedBox<[LilaCompileWarning]>([])
        let runner = LilaRunner(
            strictness: strictness,
            buildMode: buildMode,
            output: { text in
                collector.withLock { $0.append(text) }
            },
            warningHandler: { warning in
                warningCollector.withLock { $0.append(warning) }
            }
        )
        try await body(runner)
        return (collector.read(), warningCollector.read())
    }

    /// Convenience utility to run a multi-file program and capture both stdout output and compile warnings.
    public static func runAndCaptureOutputWithWarnings(
        files: [LilaSourceFile],
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug
    ) async throws -> (output: String, warnings: [LilaCompileWarning]) {
        try await captureOutputAndWarnings(strictness: strictness, buildMode: buildMode) { runner in
            _ = try await runner.run(
                files: files,
                stdlibPath: stdlibPath,
                sourceRoot: sourceRoot
            )
        }
    }

    /// Convenience utility to run a program and capture stdout, stderr, and mocked stdin/args.
    public static func runAndCaptureIO(
        source: String,
        stdinLines: [String] = [],
        programArgs: [String] = [],
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug
    ) async throws -> (stdout: String, stderr: String) {
        try await runAndCaptureIO(
            files: [LilaSourceFile(name: "main.lila", source: source)],
            stdinLines: stdinLines,
            programArgs: programArgs,
            strictness: strictness,
            buildMode: buildMode
        )
    }

    /// Convenience utility to run multi-file programs and capture stdout, stderr, and mocked stdin/args.
    public static func runAndCaptureIO(
        files: [LilaSourceFile],
        stdinLines: [String] = [],
        programArgs: [String] = [],
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug
    ) async throws -> (stdout: String, stderr: String) {
        let captured = try await runAndCaptureIOWithWarnings(
            files: files,
            stdinLines: stdinLines,
            programArgs: programArgs,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            strictness: strictness,
            buildMode: buildMode
        )
        return (captured.stdout, captured.stderr)
    }

    /// Convenience utility to run a program and capture stdout, stderr, and compile warnings.
    public static func runAndCaptureIOWithWarnings(
        source: String,
        stdinLines: [String] = [],
        programArgs: [String] = [],
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug
    ) async throws -> (stdout: String, stderr: String, warnings: [LilaCompileWarning]) {
        try await runAndCaptureIOWithWarnings(
            files: [LilaSourceFile(name: "main.lila", source: source)],
            stdinLines: stdinLines,
            programArgs: programArgs,
            strictness: strictness,
            buildMode: buildMode
        )
    }

    /// Convenience utility to run multi-file programs and capture stdout, stderr, and compile warnings.
    public static func runAndCaptureIOWithWarnings(
        files: [LilaSourceFile],
        stdinLines: [String] = [],
        programArgs: [String] = [],
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug
    ) async throws -> (stdout: String, stderr: String, warnings: [LilaCompileWarning]) {
        let outCollector = LockedBox("")
        let errCollector = LockedBox("")
        let warningCollector = LockedBox<[LilaCompileWarning]>([])
        let stdinBox = StdinLineFeed(lines: stdinLines)
        let host = LilaRuntimeHost(
            output: { text in outCollector.withLock { $0.append(text) } },
            errorOutput: { text in errCollector.withLock { $0.append(text) } },
            readLineHandler: { stdinBox.nextLine() },
            flushHandler: {},
            programArgs: programArgs
        )
        let runner = LilaRunner(
            strictness: strictness,
            buildMode: buildMode,
            runtimeHost: host,
            warningHandler: { warning in warningCollector.withLock { $0.append(warning) } }
        )
        _ = try await runner.run(
            files: files,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot
        )
        return (outCollector.read(), errCollector.read(), warningCollector.read())
    }

    /// Convenience utility to run a program and capture its output as a string.
    public static func runAndCaptureOutput(
        source: String,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug
    ) async throws -> String {
        try await runAndCaptureOutputWithWarnings(
            source: source,
            strictness: strictness,
            buildMode: buildMode
        ).output
    }

    /// Convenience utility to run a program and capture both stdout output and compile warnings.
    public static func runAndCaptureOutputWithWarnings(
        source: String,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug
    ) async throws -> (output: String, warnings: [LilaCompileWarning]) {
        try await captureOutputAndWarnings(strictness: strictness, buildMode: buildMode) { runner in
            _ = try await runner.run(source: source)
        }
    }

    /// Convenience utility to run code in interactive mode and capture output and result.
    public static func runInteractiveAndCaptureOutput(
        source: String,
        session: LilaREPLSession = LilaREPLSession(),
        strictness: LilaStrictnessLevel = .easy
    ) async throws -> (output: String, value: VMValue?) {
        let collector = LockedBox("")
        let runner = LilaRunner(strictness: strictness) { text in
            collector.withLock { $0.append(text) }
        }
        let val = try await runner.runInteractive(source: source, session: session, strictness: strictness)
        return (collector.read(), val)
    }
}
