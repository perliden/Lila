// LilaRuntime.swift
//
// Runtime primitives, concurrency coordination, REPL session state,
// and the VM-backed execution driver (LilaRunner) for LILA.

import Foundation

// MARK: - Concurrency Synchronization & Task Context

/// Asynchronous FIFO reentrant monitor keyed by `LiThread` identity (`LilaTaskContext.threadName`).
public final class LilaReentrantMonitor: @unchecked Sendable {
    private let stateLock = NSLock()
    private var ownerThread: String? = nil
    private var recursionDepth: Int = 0
    private var waiters: [(thread: String, continuation: CheckedContinuation<Void, Never>)] = []

    public init() {}

    public func lock(for thread: String) async {
        let acquiredImmediately: Bool = {
            stateLock.lock()
            defer { stateLock.unlock() }
            if ownerThread == nil || ownerThread == thread {
                ownerThread = thread
                recursionDepth += 1
                return true
            }
            return false
        }()
        if acquiredImmediately { return }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            stateLock.lock()
            if ownerThread == nil || ownerThread == thread {
                ownerThread = thread
                recursionDepth += 1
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
final class LilaThreadCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var nextThreadId: Int = 0
    private var activeTaskCancels: [Int: @Sendable () -> Void] = [:]
    private var fatalError: Error? = nil

    func allocateThread() -> (id: Int, name: String) {
        lock.lock()
        defer { lock.unlock() }
        nextThreadId += 1
        let id = nextThreadId
        return (id, "LiThread-\(id)")
    }

    func registerCancelableTask(id: Int, cancel: @escaping @Sendable () -> Void) {
        lock.lock()
        let shouldCancel = (fatalError != nil)
        if !shouldCancel {
            activeTaskCancels[id] = cancel
        }
        lock.unlock()
        if shouldCancel {
            cancel()
        }
    }

    func unregisterTask(id: Int) {
        lock.lock()
        activeTaskCancels.removeValue(forKey: id)
        lock.unlock()
    }

    func recordFatalError(_ error: Error) {
        lock.lock()
        if fatalError == nil {
            fatalError = error
        }
        let cancels = Array(activeTaskCancels.values)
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
        let cancels = Array(activeTaskCancels.values)
        activeTaskCancels.removeAll()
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

public enum LilaRuntimeError: Error, Equatable, Sendable, CustomStringConvertible {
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

    public var description: String {
        switch self {
        case .undefinedVariable(let name):
            return "runtime error: undefined variable '\(name)'"
        case .cannotAssignToImmutableVariable(let name):
            return "runtime error: cannot assign to immutable variable '\(name)'"
        case .undefinedFunction(let name):
            return "runtime error: undefined function '\(name)'"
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
public final class LilaREPLSession: @unchecked Sendable {
    public var typeEnv: LilaTypeEnv
    let vmState: LilaVMReplState

    public init() {
        self.typeEnv = LilaTypeEnv()
        self.vmState = LilaVMReplState()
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
    public let runtimeHost: LilaRuntimeHost

    public init(
        strictness: LilaStrictnessLevel = .easy,
        output: @escaping OutputHandler = { Swift.print($0, terminator: "") },
        warningHandler: @escaping WarningHandler = { _ in }
    ) {
        self.strictness = strictness
        self.outputHandler = output
        self.warningHandler = warningHandler
        self.runtimeHost = LilaRuntimeHost(output: output)
    }

    public init(
        strictness: LilaStrictnessLevel = .easy,
        runtimeHost: LilaRuntimeHost,
        warningHandler: @escaping WarningHandler = { _ in }
    ) {
        self.strictness = strictness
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
            defaultStrictness: strictness
        )
        for warning in checked.warnings {
            warningHandler(warning)
        }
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
            defaultStrictness: strictness
        )
        for warning in checked.warnings {
            warningHandler(warning)
        }
        guard checked.mainName != nil else {
            throw LilaCompileError.missingEntryPoint("main")
        }
        return try await executeCheckedProgram(checked.lowered)
    }

    /// Parses and executes a LILA program.
    @discardableResult
    public func run(source: String) async throws -> Int32 {
        let statements = try parseLila(source: source)
        return try await run(statements: statements)
    }

    private func executeCheckedProgram(
        _ loweredProgram: LoweredProgram
    ) async throws -> Int32 {
        let coordinator = LilaThreadCoordinator()
        return try await LilaTaskContext.$coordinator.withValue(coordinator) {
            try await LilaTaskContext.$threadName.withValue("main") {
                defer { coordinator.cancelAllRemaining() }

                let irModule = try LilaIRLowerer.lowerProgram(loweredProgram)
                let bcModule = LilaBytecodeCompiler.compile(irModule)
                let vm = LilaVM(module: bcModule, mode: .runtime(output: outputHandler), runtimeHost: runtimeHost)
                return try await vm.runProgram()
            }
        }
    }

    /// Interactive REPL execution: executes statements and expressions directly without requiring `fn main()`.
    @discardableResult
    public func runInteractive(
        source: String,
        session: LilaREPLSession,
        strictness: LilaStrictnessLevel? = nil
    ) async throws -> VMValue? {
        let statements = try parseLila(source: source)
        let checked = try LilaTypeChecker.checkAndLowerInteractive(
            statements,
            in: session.typeEnv,
            defaultStrictness: strictness ?? self.strictness
        )
        for warning in checked.warnings {
            warningHandler(warning)
        }
        let coordinator = LilaThreadCoordinator()
        return try await LilaTaskContext.$coordinator.withValue(coordinator) {
            try await LilaTaskContext.$threadName.withValue("main") {
                defer { coordinator.cancelAllRemaining() }

                let state = session.vmState
                let snap = state.snapshot()
                var lastValue: VMValue? = nil
                do {
                    let turn = try state.lowerer.lowerInteractiveTurn(
                        statements: checked.lowered,
                        exprTypes: checked.exprTypes
                    )
                    LilaBytecodeCompiler.sync(from: turn.module, into: &state.bytecode)
                    state.globals.ensureCapacity(state.bytecode.globals.count)
                    if let entryID = turn.entryFuncID {
                        let vm = LilaVM(
                            module: state.bytecode,
                            mode: .runtime(output: outputHandler),
                            globals: state.globals,
                            runtimeHost: runtimeHost
                        )
                        let val = try await vm.runAsync(funcID: entryID)
                        if turn.printsLastExpr {
                            lastValue = val
                            if val != .void {
                                let str = val.format(in: state.bytecode) { ref in
                                    (try? LilaVM.readRefStatic(ref)) ?? .void
                                }
                                outputHandler(str + "\n")
                            }
                        }
                    }
                    try coordinator.checkFatalError()
                } catch {
                    state.restore(snap)
                    throw error
                }
                session.typeEnv = checked.nextTypeEnv
                return lastValue
            }
        }
    }

    // MARK: - Static Utilities

    private static func parseSourceFiles(_ files: [LilaSourceFile]) throws -> [LilaParsedFile] {
        try files.map {
            let fileName = $0.filePath ?? $0.name
            let (statements, spans, _) = try parseLilaWithSpans(source: $0.source, fileName: fileName)
            return LilaParsedFile(name: $0.name, statements: statements, filePath: $0.filePath, spans: spans)
        }
    }

    /// Parses and type-checks a set of LILA files without executing `main()` (entry file optional for library checks).
    public static func checkOnly(
        files: [LilaSourceFile],
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        strictness: LilaStrictnessLevel = .easy
    ) throws {
        _ = try checkOnlyWithWarnings(files: files, stdlibPath: stdlibPath, sourceRoot: sourceRoot, strictness: strictness)
    }

    /// Parses and type-checks a set of LILA files without executing `main()`, returning compile warnings.
    public static func checkOnlyWithWarnings(
        files: [LilaSourceFile],
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        strictness: LilaStrictnessLevel = .easy
    ) throws -> [LilaCompileWarning] {
        let parsedFiles = try Self.parseSourceFiles(files)
        let checked = try LilaTypeChecker.checkProgramWithWarnings(
            files: parsedFiles,
            requireEntryFile: false,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            defaultStrictness: strictness
        )
        return checked.warnings
    }

    /// Compiles files to typed CFG IR and optionally appends disassembled register bytecode.
    public static func dumpIR(
        files: [LilaSourceFile],
        includeBytecode: Bool = false,
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        strictness: LilaStrictnessLevel = .easy
    ) throws -> String {
        let parsedFiles = try Self.parseSourceFiles(files)
        let checked = try LilaTypeChecker.checkAndLowerProgram(
            files: parsedFiles,
            requireEntryFile: false,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            defaultStrictness: strictness
        )
        let irModule = try LilaIRLowerer.lowerProgram(checked.lowered)
        if includeBytecode {
            let bc = LilaBytecodeCompiler.compile(irModule)
            return irModule.dump() + "\n\n" + bc.disassemble()
        }
        return irModule.dump()
    }

    /// Compiles a single source string to typed CFG IR and optionally appends disassembled register bytecode.
    public static func dumpIR(
        source: String,
        includeBytecode: Bool = false,
        stdlibPath: String? = nil,
        strictness: LilaStrictnessLevel = .easy
    ) throws -> String {
        try dumpIR(files: [LilaSourceFile(name: "main.lila", source: source)], includeBytecode: includeBytecode, stdlibPath: stdlibPath, strictness: strictness)
    }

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

    private final class StdinLineFeed: @unchecked Sendable {
        private let state: LockedBox<(lines: [String], index: Int)>

        init(lines: [String]) {
            self.state = LockedBox((lines: lines, index: 0))
        }

        func nextLine() -> String? {
            state.withLock { s in
                guard s.index < s.lines.count else { return nil }
                let line = s.lines[s.index]
                s.index += 1
                return line
            }
        }
    }

    /// Convenience utility to run a multi-file program and capture its output as a string.
    public static func runAndCaptureOutput(
        files: [LilaSourceFile],
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        strictness: LilaStrictnessLevel = .easy
    ) async throws -> String {
        try await runAndCaptureOutputWithWarnings(
            files: files,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            strictness: strictness
        ).output
    }

    /// Convenience utility to run a multi-file program and capture both stdout output and compile warnings.
    public static func runAndCaptureOutputWithWarnings(
        files: [LilaSourceFile],
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        strictness: LilaStrictnessLevel = .easy
    ) async throws -> (output: String, warnings: [LilaCompileWarning]) {
        let collector = LockedBox("")
        let warningCollector = LockedBox<[LilaCompileWarning]>([])
        let runner = LilaRunner(
            strictness: strictness,
            output: { text in
                collector.withLock { $0.append(text) }
            },
            warningHandler: { warning in
                warningCollector.withLock { $0.append(warning) }
            }
        )
        _ = try await runner.run(
            files: files,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot
        )
        return (collector.read(), warningCollector.read())
    }

    /// Convenience utility to run a program and capture stdout, stderr, and mocked stdin/args.
    public static func runAndCaptureIO(
        source: String,
        stdinLines: [String] = [],
        programArgs: [String] = [],
        strictness: LilaStrictnessLevel = .easy
    ) async throws -> (stdout: String, stderr: String) {
        try await runAndCaptureIO(
            files: [LilaSourceFile(name: "main.lila", source: source)],
            stdinLines: stdinLines,
            programArgs: programArgs,
            strictness: strictness
        )
    }

    /// Convenience utility to run multi-file programs and capture stdout, stderr, and mocked stdin/args.
    public static func runAndCaptureIO(
        files: [LilaSourceFile],
        stdinLines: [String] = [],
        programArgs: [String] = [],
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        strictness: LilaStrictnessLevel = .easy
    ) async throws -> (stdout: String, stderr: String) {
        let outCollector = LockedBox("")
        let errCollector = LockedBox("")
        let stdinBox = StdinLineFeed(lines: stdinLines)
        let host = LilaRuntimeHost(
            output: { text in outCollector.withLock { $0.append(text) } },
            errorOutput: { text in errCollector.withLock { $0.append(text) } },
            readLineHandler: { stdinBox.nextLine() },
            flushHandler: {},
            programArgs: programArgs
        )
        let runner = LilaRunner(strictness: strictness, runtimeHost: host)
        _ = try await runner.run(
            files: files,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot
        )
        return (outCollector.read(), errCollector.read())
    }

    /// Convenience utility to run a program and capture its output as a string.
    public static func runAndCaptureOutput(
        source: String,
        strictness: LilaStrictnessLevel = .easy
    ) async throws -> String {
        try await runAndCaptureOutputWithWarnings(source: source, strictness: strictness).output
    }

    /// Convenience utility to run a program and capture both stdout output and compile warnings.
    public static func runAndCaptureOutputWithWarnings(
        source: String,
        strictness: LilaStrictnessLevel = .easy
    ) async throws -> (output: String, warnings: [LilaCompileWarning]) {
        let collector = LockedBox("")
        let warningCollector = LockedBox<[LilaCompileWarning]>([])
        let runner = LilaRunner(
            strictness: strictness,
            output: { text in
                collector.withLock { $0.append(text) }
            },
            warningHandler: { warning in
                warningCollector.withLock { $0.append(warning) }
            }
        )
        _ = try await runner.run(source: source)
        return (collector.read(), warningCollector.read())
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
