// LilaCBackend.swift
//
// Public entry point for transpiling finalized `IRModule` programs into standalone C11
// source and compiling them with the host C compiler (`cc`).

import Foundation

public enum LilaCBackendError: Error, Equatable, Sendable, CustomStringConvertible {
    case missingRuntimeDirectory
    case missingEntryPoint(String)
    case unsupportedConstruct(String)
    case unsupportedIntrinsic(String)
    case compilerInvocationFailed(exitCode: Int32, stderr: String)
    case ioError(String)

    public var description: String {
        switch self {
        case .missingRuntimeDirectory:
            return "C backend error: could not locate Runtime/C/lila_runtime.h (set LILA_C_RUNTIME_PATH)"
        case .missingEntryPoint(let name):
            return "C backend error: missing entry point '\(name)'"
        case .unsupportedConstruct(let detail):
            return "C backend error: unsupported construct: \(detail)"
        case .unsupportedIntrinsic(let name):
            return "C backend error: intrinsic '\(name)' is not yet supported by the C backend"
        case .compilerInvocationFailed(let exitCode, let stderr):
            return "C backend error: C compiler failed with exit code \(exitCode)\(stderr.isEmpty ? "" : ":\n\(stderr)")"
        case .ioError(let detail):
            return "C backend error: I/O error: \(detail)"
        }
    }
}

public struct LilaCBuildOptions: Sendable {
    public var compiler: String?
    public var outputPath: String?
    public var runtimePath: String?
    public var optimizationLevel: String?
    public var keepCFile: Bool

    public init(
        compiler: String? = nil,
        outputPath: String? = nil,
        runtimePath: String? = nil,
        optimizationLevel: String? = nil,
        keepCFile: Bool = false
    ) {
        self.compiler = compiler
        self.outputPath = outputPath
        self.runtimePath = runtimePath
        self.optimizationLevel = optimizationLevel
        self.keepCFile = keepCFile
    }
}

public struct LilaCRunResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Safe as `@unchecked Sendable`: all mutable state is guarded by `lock`;
/// cleanup touches only the dedicated temporary cache directory.
private final class LilaRuntimeObjectCacheMaintenance: @unchecked Sendable {
    static let shared = LilaRuntimeObjectCacheMaintenance()
    private static let maxEntries = 64

    private let lock = NSLock()
    private var preparedDirectories = Set<String>()

    func prepare(root: URL, activeDirectory: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !preparedDirectories.contains(activeDirectory.path) else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: activeDirectory, withIntermediateDirectories: true)
        } catch {
            throw LilaCBackendError.ioError(
                "failed creating runtime object cache '\(activeDirectory.path)': \(error)"
            )
        }
        let activeName = activeDirectory.lastPathComponent
        removeStaleVersions(root: root, keeping: activeName)
        prune(directory: activeDirectory, keeping: Self.maxEntries)
        preparedDirectories.insert(activeDirectory.path)
    }

    private func removeStaleVersions(root: URL, keeping activeName: String) {
        let fm = FileManager.default
        let children: [URL]
        do {
            children = try fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: []
            )
        } catch {
            // Best-effort maintenance; a missing/unreadable listing must not fail a build.
            return
        }
        for child in children {
            let name = child.lastPathComponent
            guard name != activeName,
                  name.hasPrefix("v"),
                  name.dropFirst().allSatisfy(\.isNumber),
                  (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            else { continue }
            do {
                try fm.removeItem(at: child)
            } catch {
                // Best-effort cleanup of an old version directory.
            }
        }
    }

    private func prune(directory: URL, keeping limit: Int) {
        let fm = FileManager.default
        let files: [URL]
        do {
            files = try fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: []
            )
        } catch {
            return
        }
        let regularFiles = files.filter { url in
            (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
        guard regularFiles.count > limit else { return }
        let sorted = regularFiles.sorted { lhs, rhs in
            let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            if lhsDate != rhsDate { return lhsDate < rhsDate }
            return lhs.path < rhs.path
        }
        for url in sorted.prefix(regularFiles.count - limit) {
            do {
                try fm.removeItem(at: url)
            } catch {
                // Best-effort eviction of an old runtime object.
            }
        }
    }
}

public enum LilaCBackend {
    /// Locates the `Runtime/C` directory containing `lila_runtime.h` and `lila_runtime.c`.
    public static func locateRuntimeDirectory(explicitPath: String? = nil) -> URL? {
        let fm = FileManager.default

        func isValidRuntime(_ url: URL) -> Bool {
            let header = url.appendingPathComponent("lila_runtime.h")
            let impl = url.appendingPathComponent("lila_runtime.c")
            return fm.fileExists(atPath: header.path) && fm.fileExists(atPath: impl.path)
        }

        if let explicitPath, !explicitPath.isEmpty {
            let url = URL(fileURLWithPath: explicitPath)
            if isValidRuntime(url) { return url }
        }

        if let envPath = ProcessInfo.processInfo.environment["LILA_C_RUNTIME_PATH"], !envPath.isEmpty {
            let url = URL(fileURLWithPath: envPath)
            if isValidRuntime(url) { return url }
        }

        func walkUp(from start: URL) -> URL? {
            var dir = start.standardizedFileURL
            while true {
                let candidate = dir.appendingPathComponent("Runtime/C")
                if isValidRuntime(candidate) {
                    return candidate
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path {
                    return nil
                }
                dir = parent
            }
        }

        if let found = walkUp(from: URL(fileURLWithPath: fm.currentDirectoryPath)) {
            return found
        }

        let sourceDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        if let found = walkUp(from: sourceDir) {
            return found
        }

        if let arg0 = CommandLine.arguments.first, !arg0.isEmpty {
            let exeDir = URL(fileURLWithPath: arg0).deletingLastPathComponent()
            if let found = walkUp(from: exeDir) {
                return found
            }
        }

        return nil
    }

    /// Emits complete, standalone C11 source for a lowered `IRModule`.
    public static func emitC(from irModule: IRModule, cacheKey: String? = nil) throws -> String {
        var artifactKey: String? = nil
        if let cacheKey, !cacheKey.isEmpty, LilaCompilationCache.shared.isEnabled {
            let key = "c|\(cacheKey)"
            if let cached = LilaCompilationCache.shared.lookupCArtifact(key: key) {
                return cached
            }
            artifactKey = key
        }
        let result = try LilaPerformanceProfiler.shared.measure(.cEmit) { () throws -> String in
            var module = irModule
            try module.finalizeABI()
            guard module.mainFuncID != nil else {
                throw LilaCBackendError.missingEntryPoint("main")
            }
            let context = try CBackendContext(module: module)
            let typeEmitter = CTypeAndHelperEmitter(context: context)
            let fnEmitter = CFunctionEmitter(context: context)

            // Emit functions first into a buffer so on-demand helper sets (eq/fmt/thunk/box/cell/slot)
            // are completely populated before emitting declarations and helper bodies.
            let bodyOutput = try fnEmitter.emitGlobalsFunctionsAndMain()
            let headerAndHelpers = try typeEmitter.emitTypesDeclarationsAndHelpers(
                closureThunkFuncIDs: fnEmitter.usedClosureThunkFuncIDs,
                rawFnThunkFuncIDs: fnEmitter.usedRawFnThunkFuncIDs,
                invocationFuncIDs: fnEmitter.usedInvocationFuncIDs
            )

            var lines: [String] = []
            lines.append("/* Generated by LilaCBackend (C11) */")
            lines.append("#include \"lila_runtime.h\"")
            lines.append("")
            lines.append(headerAndHelpers)
            lines.append("")
            lines.append(bodyOutput)
            lines.append("")
            return lines.joined(separator: "\n")
        }
        if let artifactKey = artifactKey {
            LilaCompilationCache.shared.storeCArtifact(key: artifactKey, artifact: result)
        }
        return result
    }

    /// Parses, type-checks, lowers, and emits C11 source for multi-file LILA input.
    public static func emitC(
        files: [LilaSourceFile],
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug
    ) throws -> String {
        let parsedFiles = try files.map { file in
            let fileName = file.filePath ?? file.name
            let (statements, spans, tokens) = try parseLilaWithSpans(source: file.source, fileName: fileName)
            return LilaParsedFile(
                name: file.name,
                statements: statements,
                filePath: file.filePath,
                spans: spans,
                source: file.source,
                tokens: tokens
            )
        }
        let checked = try LilaTypeChecker.checkAndLowerProgram(
            files: parsedFiles,
            requireEntryFile: true,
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
        return try emitC(from: irModule, cacheKey: keyedLowered.cacheKey)
    }

    /// Convenience overload to emit C11 source from a single source string.
    public static func emitC(
        source: String,
        stdlibPath: String? = nil,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug
    ) throws -> String {
        try emitC(
            files: [LilaSourceFile(name: "main.lila", source: source)],
            stdlibPath: stdlibPath,
            strictness: strictness,
            buildMode: buildMode
        )
    }

    /// Compiles emitted C11 source to a native executable using the host C compiler.
    public static func compileToBinary(
        cSource: String,
        outputURL: URL,
        options: LilaCBuildOptions = LilaCBuildOptions()
    ) throws {
        guard let runtimeDir = locateRuntimeDirectory(explicitPath: options.runtimePath) else {
            throw LilaCBackendError.missingRuntimeDirectory
        }
        let fm = FileManager.default
        let cFileURL: URL
        var tempDir: URL? = nil
        if options.keepCFile {
            cFileURL = outputURL.appendingPathExtension("c")
        } else {
            let dir = fm.temporaryDirectory.appendingPathComponent("lila-cbuild-\(UUID().uuidString)", isDirectory: true)
            try createDirectory(dir)
            tempDir = dir
            cFileURL = dir.appendingPathComponent("program.c")
        }
        defer {
            if let tempDir {
                do { try fm.removeItem(at: tempDir) } catch { _ = error }
            }
        }

        do {
            try cSource.write(to: cFileURL, atomically: true, encoding: .utf8)
        } catch {
            throw LilaCBackendError.ioError("failed writing C source to '\(cFileURL.path)': \(error)")
        }

        let compiler = options.compiler
            ?? ProcessInfo.processInfo.environment["CC"]
            ?? "cc"

        var commonFlags: [String] = [
            "-std=c11",
            "-Wall",
            "-Wextra",
            "-Wno-unused-label",
            "-Wno-unused-variable",
            "-Wno-unused-but-set-variable",
            "-Wno-unused-function",
            "-Wno-unused-parameter",
        ]
        if let opt = options.optimizationLevel, !opt.isEmpty {
            commonFlags.append(opt)
        }

        let runtimeObjectURL = try cachedRuntimeObjectURL(
            runtimeDir: runtimeDir,
            compiler: compiler,
            flags: commonFlags
        )
        var args = commonFlags
        args.append(contentsOf: [
            "-I", runtimeDir.path,
            cFileURL.path,
            runtimeObjectURL.path,
            "-o", outputURL.path,
            "-pthread",
            "-lm",
        ])

        let result = try runProcess(executable: compiler, arguments: args)
        if result.exitCode != 0 {
            throw LilaCBackendError.compilerInvocationFailed(exitCode: result.exitCode, stderr: result.stderr)
        }
    }

    /// Returns a compiled `lila_runtime.c` object shared by all builds whose
    /// runtime source, compiler command, target, and C flags match. The object
    /// is built once and published atomically so concurrent builds can reuse it.
    private static func cachedRuntimeObjectURL(
        runtimeDir: URL,
        compiler: String,
        flags: [String]
    ) throws -> URL {
        let fm = FileManager.default
        let runtimeCURL = runtimeDir.appendingPathComponent("lila_runtime.c")
        let runtimeHURL = runtimeDir.appendingPathComponent("lila_runtime.h")
        let runtimeSource: Data
        let runtimeHeader: Data
        do {
            runtimeSource = try Data(contentsOf: runtimeCURL)
            runtimeHeader = try Data(contentsOf: runtimeHURL)
        } catch {
            throw LilaCBackendError.ioError("failed reading C runtime sources: \(error)")
        }

        var hasher = LilaSHA256Hasher()
        hasher.update("lila-runtime-object-v1\n")
        hasher.update(LilaCacheConfig.platformName)
        hasher.update("\n")
        hasher.update(compiler)
        hasher.update("\n")
        hasher.update(flags.joined(separator: "\n"))
        hasher.update("\n")
        hasher.update(runtimeSource)
        hasher.update("\n")
        hasher.update(runtimeHeader)
        let key = hasher.finalizeHex()

        let cacheRoot = fm.temporaryDirectory.appendingPathComponent(
            "lila-runtime-objects",
            isDirectory: true
        )
        let cacheDirectory = cacheRoot.appendingPathComponent("v1", isDirectory: true)
        try LilaRuntimeObjectCacheMaintenance.shared.prepare(
            root: cacheRoot,
            activeDirectory: cacheDirectory
        )
        let objectURL = cacheDirectory.appendingPathComponent("\(key).o")
        if fm.fileExists(atPath: objectURL.path) {
            do {
                let attributes = try fm.attributesOfItem(atPath: objectURL.path)
                if let size = (attributes[.size] as? NSNumber)?.int64Value, size > 0 {
                    return objectURL
                }
            } catch {
                throw LilaCBackendError.ioError("failed inspecting runtime object '\(objectURL.path)': \(error)")
            }
        }

        let tempObjectURL = cacheDirectory.appendingPathComponent("\(key)-\(UUID().uuidString).o")
        defer {
            do { try fm.removeItem(at: tempObjectURL) } catch { _ = error }
        }
        var compileArgs = flags
        compileArgs.append(contentsOf: [
            "-I", runtimeDir.path,
            "-c", runtimeCURL.path,
            "-o", tempObjectURL.path,
            "-pthread",
        ])
        let result = try runProcess(executable: compiler, arguments: compileArgs)
        if result.exitCode != 0 {
            throw LilaCBackendError.compilerInvocationFailed(exitCode: result.exitCode, stderr: result.stderr)
        }
        let objectData: Data
        do {
            objectData = try Data(contentsOf: tempObjectURL)
        } catch {
            throw LilaCBackendError.ioError("failed reading compiled runtime object: \(error)")
        }
        do {
            try objectData.write(to: objectURL, options: .atomic)
        } catch {
            // Another process may have published the same object concurrently.
            if fm.fileExists(atPath: objectURL.path) {
                return objectURL
            }
            throw LilaCBackendError.ioError("failed publishing runtime object '\(objectURL.path)': \(error)")
        }
        return objectURL
    }

    /// Compiles LILA source files directly to a native executable.
    @discardableResult
    public static func compileProgram(
        files: [LilaSourceFile],
        outputURL: URL,
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        options: LilaCBuildOptions = LilaCBuildOptions()
    ) throws -> URL {
        let cSource = try emitC(
            files: files,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            strictness: strictness,
            buildMode: buildMode
        )
        try compileToBinary(cSource: cSource, outputURL: outputURL, options: options)
        return outputURL
    }

    /// Compiles and executes a multi-file LILA program via the C backend, capturing exit code and streams.
    public static func compileAndRun(
        files: [LilaSourceFile],
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        programArgs: [String] = [],
        stdinData: Data? = nil,
        options: LilaCBuildOptions = LilaCBuildOptions()
    ) throws -> LilaCRunResult {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("lila-crun-\(UUID().uuidString)", isDirectory: true)
        try createDirectory(tempDir)
        defer {
            do { try fm.removeItem(at: tempDir) } catch { _ = error }
        }
        let binaryURL = tempDir.appendingPathComponent("a.out")
        try compileProgram(
            files: files,
            outputURL: binaryURL,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            strictness: strictness,
            buildMode: buildMode,
            options: options
        )
        return try runProcess(executable: binaryURL.path, arguments: programArgs, stdinData: stdinData)
    }

    /// Convenience overload to compile and run a single source string via the C backend.
    public static func compileAndRun(
        source: String,
        stdlibPath: String? = nil,
        strictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        programArgs: [String] = [],
        stdinData: Data? = nil,
        options: LilaCBuildOptions = LilaCBuildOptions()
    ) throws -> LilaCRunResult {
        try compileAndRun(
            files: [LilaSourceFile(name: "main.lila", source: source)],
            stdlibPath: stdlibPath,
            strictness: strictness,
            buildMode: buildMode,
            programArgs: programArgs,
            stdinData: stdinData,
            options: options
        )
    }

    private static func createDirectory(_ url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw LilaCBackendError.ioError("failed creating directory '\(url.path)': \(error)")
        }
    }

    private static func runProcess(
        executable: String,
        arguments: [String],
        stdinData: Data? = nil
    ) throws -> LilaCRunResult {
        let process = Process()
        if executable.contains("/") {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [executable] + arguments
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        var stdinPipe: Pipe? = nil
        if stdinData != nil {
            let pipe = Pipe()
            process.standardInput = pipe
            stdinPipe = pipe
        }

        do {
            try process.run()
        } catch {
            throw LilaCBackendError.ioError("failed launching '\(executable)': \(error)")
        }

        if let stdinPipe, let stdinData {
            stdinPipe.fileHandleForWriting.write(stdinData)
            do { try stdinPipe.fileHandleForWriting.close() } catch { _ = error }
        }

        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return LilaCRunResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self)
        )
    }
}
