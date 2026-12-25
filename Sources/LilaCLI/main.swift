import Foundation
import LilaCompiler

private func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

private func loadSourceFiles(paths: [String]) -> (files: [LilaSourceFile], sourceRoot: String?) {
    do {
        return try LilaModuleLoader.loadSourceFiles(from: paths)
    } catch {
        printError("\(error)")
        exit(1)
    }
}

private func formatCLIError(_ error: Error) -> String {
    switch error {
    case let e as LilaParseError:
        return "Parse \(e.description)"
    case let e as LilaCompileError:
        if let span = e.span { return "\(span): \(e.description)" }
        return e.description
    case let e as LilaRuntimeError:
        if let span = e.span { return "\(span): \(e.description)" }
        return e.description
    default:
        return "Error: \(error)"
    }
}

private func unknownStrictnessMessage(_ raw: String) -> String {
    "Error: unknown strictness level '\(raw)' (expected 'easy', 'moderate', or 'laborious')"
}

private func parseStrictnessValue(_ raw: String) -> LilaStrictnessLevel {
    guard let level = LilaStrictnessLevel(rawValue: raw) else {
        printError(unknownStrictnessMessage(raw))
        exit(1)
    }
    return level
}

private func requireSourcePaths(from args: ArraySlice<String>, subcommand: String) -> [String] {
    let paths = Array(args)
    guard !paths.isEmpty else {
        printError("Error: 'lila \(subcommand)' requires at least one source file")
        exit(1)
    }
    return paths
}

private func runFiles(paths: [String], strictness: LilaStrictnessLevel, buildMode: LilaBuildMode, programArgs: [String] = []) async {
    let loaded = loadSourceFiles(paths: paths)
    let host = LilaRuntimeHost.standard(programArgs: programArgs)
    let runner = LilaRunner(strictness: strictness, buildMode: buildMode, runtimeHost: host, warningHandler: { printError($0.description) })
    do {
        let exitCode = try await runner.run(files: loaded.files, sourceRoot: loaded.sourceRoot)
        if exitCode != 0 {
            exit(exitCode)
        }
    } catch {
        printError(formatCLIError(error))
        exit(1)
    }
}

private func checkFiles(paths: [String], strictness: LilaStrictnessLevel, buildMode: LilaBuildMode) {
    let loaded = loadSourceFiles(paths: paths)
    do {
        let warnings = try LilaRunner.checkOnlyWithWarnings(
            files: loaded.files,
            sourceRoot: loaded.sourceRoot,
            strictness: strictness,
            buildMode: buildMode
        )
        for warning in warnings {
            printError(warning.description)
        }
    } catch {
        printError(formatCLIError(error))
        exit(1)
    }
}

private func dumpIRFiles(paths: [String], includeBytecode: Bool, strictness: LilaStrictnessLevel, buildMode: LilaBuildMode) {
    let loaded = loadSourceFiles(paths: paths)
    do {
        let dumped = try LilaRunner.dumpIR(
            files: loaded.files,
            includeBytecode: includeBytecode,
            sourceRoot: loaded.sourceRoot,
            strictness: strictness,
            buildMode: buildMode
        )
        print(dumped)
    } catch {
        printError(formatCLIError(error))
        exit(1)
    }
}

private func emitCFiles(
    paths: [String],
    outputPath: String?,
    strictness: LilaStrictnessLevel,
    buildMode: LilaBuildMode
) {
    let loaded = loadSourceFiles(paths: paths)
    do {
        let cSource = try LilaCBackend.emitC(
            files: loaded.files,
            sourceRoot: loaded.sourceRoot,
            strictness: strictness,
            buildMode: buildMode
        )
        if let outputPath {
            try cSource.write(toFile: outputPath, atomically: true, encoding: .utf8)
        } else {
            FileHandle.standardOutput.write(Data(cSource.utf8))
        }
    } catch {
        printError(formatCLIError(error))
        exit(1)
    }
}

private func buildCFiles(
    paths: [String],
    outputPath: String?,
    compiler: String?,
    keepCFile: Bool,
    strictness: LilaStrictnessLevel,
    buildMode: LilaBuildMode
) {
    let loaded = loadSourceFiles(paths: paths)
    let resolvedOutput = outputPath ?? defaultBinaryOutputPath(for: paths)
    let outputURL = URL(fileURLWithPath: resolvedOutput)
    let options = LilaCBuildOptions(
        compiler: compiler,
        outputPath: resolvedOutput,
        optimizationLevel: buildMode == .release ? "-O2" : nil,
        keepCFile: keepCFile
    )
    do {
        try LilaCBackend.compileProgram(
            files: loaded.files,
            outputURL: outputURL,
            sourceRoot: loaded.sourceRoot,
            strictness: strictness,
            buildMode: buildMode,
            options: options
        )
    } catch {
        printError(formatCLIError(error))
        exit(1)
    }
}

private func defaultBinaryOutputPath(for paths: [String]) -> String {
    guard paths.count == 1 else { return "a.out" }
    let url = URL(fileURLWithPath: paths[0])
    let base = url.deletingPathExtension().lastPathComponent
    return base.isEmpty ? "a.out" : base
}

private func printUsage() {
    let usage = """
    Usage:
      lila                                    Start the interactive REPL
      lila run [options] <files-or-dirs...>   Compile and run a program (directories scanned recursively for '.lila' files)
      lila check [options] <files-or-dirs...> Type-check source files without running (entry file optional)
      lila dump-ir [--bytecode] <files-or-dirs...>
                                              Print lowered LilaIR (and disassembled bytecode with --bytecode)
      lila emit-c [options] <files-or-dirs...>
                                              Emit C11 source to stdout (or -o <file>)
      lila build [options] <files-or-dirs...> Compile to a native executable via the C backend
      lila cache stats                        Show in-process/disk compilation cache statistics
      lila cache clear                        Clear in-process and on-disk compilation caches
      lila <files-or-dirs...>                 Shorthand for 'lila run <files-or-dirs...>'

    Options:
      --strictness=easy|moderate|laborious    Set compiler strictness level (default: easy)
      -O, --release                           Build in release mode (strips Debug.println with warning)
      --debug                                 Build in debug mode (default; enables Debug.println on stderr)
      --bytecode                              Include disassembled register bytecode in 'dump-ir'
      -o, --output <path>                     Output file path for 'emit-c' or 'build'
      --cc <compiler>                         C compiler executable for 'build' (default: $CC or 'cc')
      --keep-c                                Keep generated '.c' file alongside output in 'build'
      --timings                               Print opt-in compiler phase timings to stderr on exit
      -h, --help                              Show this help message and exit
    """
    print(usage)
}

/// Returns `true` when the cleaned (comment- and string-aware) source ends with a
/// standalone `where` keyword that is still awaiting its declaration or expression.
private func endsWithIncompleteWhere(_ cleaned: String) -> Bool {
    let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasSuffix("where") else { return false }
    guard let prevChar = trimmed.dropLast("where".count).last else { return true }
    return !(prevChar.isLetter || prevChar.isNumber || prevChar == "_")
}

/// Returns `true` when the cleaned (comment- and string-aware) source ends with a
/// trailing forward pipe operator `|>` awaiting its right-hand call expression.
private func endsWithIncompletePipe(_ cleaned: String) -> Bool {
    cleaned.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("|>")
}

private func needsMoreREPLInput(_ source: String) -> Bool {
    let completeness = LilaLexer.inputCompleteness(source)
    if completeness.isIncomplete {
        return true
    }
    return endsWithIncompleteWhere(completeness.cleanedSource)
        || endsWithIncompletePipe(completeness.cleanedSource)
}

private func handleStrictnessCommand(_ trimmed: String, currentStrictness: inout LilaStrictnessLevel) {
    let rest = trimmed.dropFirst(":strictness".count).trimmingCharacters(in: .whitespacesAndNewlines)
    if rest.isEmpty {
        print("Strictness: \(currentStrictness.rawValue)")
    } else if let nextLevel = LilaStrictnessLevel(rawValue: rest) {
        currentStrictness = nextLevel
        print("Strictness set to \(currentStrictness.rawValue)")
    } else {
        printError(unknownStrictnessMessage(rest))
    }
}

private func runREPL(strictness: LilaStrictnessLevel, buildMode: LilaBuildMode) async {
    print("LILA Interactive REPL (type 'exit' to quit, ':cancel' to abort multi-line input, ':strictness' to view/set strictness)")
    var currentStrictness = strictness
    let runner = LilaRunner(strictness: strictness, buildMode: buildMode, warningHandler: { printError($0.description) })
    let session = LilaREPLSession()
    var buffer = ""

    func executeBuffer(_ code: String, strictnessLevel: LilaStrictnessLevel) async {
        do {
            try await runner.runInteractive(source: code, session: session, strictness: strictnessLevel)
        } catch {
            printError(formatCLIError(error))
        }
    }

    while true {
        let prompt = buffer.isEmpty ? "lila> " : "...   "
        FileHandle.standardOutput.write(Data(prompt.utf8))
        guard let line = readLine() else {
            if !buffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                await executeBuffer(buffer, strictnessLevel: currentStrictness)
            }
            break
        }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if buffer.isEmpty && (trimmed == "exit" || trimmed == "quit") {
            break
        }
        if buffer.isEmpty && (trimmed == ":strictness" || trimmed.hasPrefix(":strictness ")) {
            handleStrictnessCommand(trimmed, currentStrictness: &currentStrictness)
            continue
        }
        if !buffer.isEmpty && trimmed == ":cancel" {
            buffer = ""
            continue
        }
        if buffer.isEmpty && trimmed.isEmpty {
            continue
        }

        if buffer.isEmpty {
            buffer = line
        } else {
            buffer += "\n" + line
        }

        if needsMoreREPLInput(buffer) {
            continue
        }

        let code = buffer
        buffer = ""
        await executeBuffer(code, strictnessLevel: currentStrictness)
    }
}

private struct ParsedArguments {
    var strictness: LilaStrictnessLevel = .easy
    var buildMode: LilaBuildMode = .debug
    var includeBytecode = false
    var outputPath: String? = nil
    var compiler: String? = nil
    var keepCFile = false
    var timings = false
    var positional: [String] = []
    var forwardedProgramArgs: [String] = []
}

private func parseArguments(_ rawArgs: [String]) -> ParsedArguments {
    var parsed = ParsedArguments()
    var argIdx = 0
    while argIdx < rawArgs.count {
        let arg = rawArgs[argIdx]
        if arg == "--" {
            parsed.forwardedProgramArgs = Array(rawArgs.dropFirst(argIdx + 1))
            break
        } else if arg == "-h" || arg == "--help" {
            printUsage()
            exit(0)
        } else if arg == "--bytecode" {
            parsed.includeBytecode = true
        } else if arg == "--keep-c" {
            parsed.keepCFile = true
        } else if arg == "--timings" {
            parsed.timings = true
        } else if arg == "-O" || arg == "--release" {
            parsed.buildMode = .release
        } else if arg == "--debug" {
            parsed.buildMode = .debug
        } else if arg.hasPrefix("--output=") {
            parsed.outputPath = String(arg.dropFirst("--output=".count))
        } else if arg == "-o" || arg == "--output" {
            guard argIdx + 1 < rawArgs.count else {
                printError("Error: '\(arg)' requires an output path")
                exit(1)
            }
            argIdx += 1
            parsed.outputPath = rawArgs[argIdx]
        } else if arg.hasPrefix("--cc=") {
            parsed.compiler = String(arg.dropFirst("--cc=".count))
        } else if arg == "--cc" {
            guard argIdx + 1 < rawArgs.count else {
                printError("Error: '--cc' requires a compiler path or name")
                exit(1)
            }
            argIdx += 1
            parsed.compiler = rawArgs[argIdx]
        } else if arg.hasPrefix("--strictness=") {
            let val = String(arg.dropFirst("--strictness=".count))
            parsed.strictness = parseStrictnessValue(val)
        } else if arg == "--strictness" {
            guard argIdx + 1 < rawArgs.count else {
                printError("Error: '--strictness' requires a value ('easy', 'moderate', or 'laborious')")
                exit(1)
            }
            argIdx += 1
            parsed.strictness = parseStrictnessValue(rawArgs[argIdx])
        } else if arg.hasPrefix("-") {
            printError("Error: unknown option '\(arg)' (use '--help' for usage)")
            exit(1)
        } else {
            parsed.positional.append(arg)
        }
        argIdx += 1
    }
    return parsed
}

private let args = parseArguments(Array(CommandLine.arguments.dropFirst()))
if args.timings {
    LilaPerformanceProfiler.shared.setEnabled(true)
    LilaPerformanceProfiler.shared.enableDumpOnExit()
}

if args.positional.isEmpty {
    await runREPL(strictness: args.strictness, buildMode: args.buildMode)
} else {
    switch args.positional[0] {
    case "run":
        let paths = requireSourcePaths(from: args.positional.dropFirst(), subcommand: "run")
        await runFiles(paths: paths, strictness: args.strictness, buildMode: args.buildMode, programArgs: args.forwardedProgramArgs)
    case "check":
        let paths = requireSourcePaths(from: args.positional.dropFirst(), subcommand: "check")
        checkFiles(paths: paths, strictness: args.strictness, buildMode: args.buildMode)
    case "dump-ir":
        let paths = requireSourcePaths(from: args.positional.dropFirst(), subcommand: "dump-ir")
        dumpIRFiles(paths: paths, includeBytecode: args.includeBytecode, strictness: args.strictness, buildMode: args.buildMode)
    case "emit-c":
        let paths = requireSourcePaths(from: args.positional.dropFirst(), subcommand: "emit-c")
        emitCFiles(paths: paths, outputPath: args.outputPath, strictness: args.strictness, buildMode: args.buildMode)
    case "cache":
        let cache = LilaCompilationCache.shared
        switch args.positional.dropFirst().first ?? "stats" {
        case "stats":
            print(cache.formatStats())
            if let directory = cache.currentDiskCacheDirectory() {
                print("disk_cache_dir=\(directory.path)")
                if let summary = cache.diskCacheSummary() {
                    print("disk_cache_files=\(summary.entries) disk_cache_bytes=\(summary.bytes)")
                }
            } else {
                print("disk_cache_dir=<disabled>")
            }
        case "clear":
            cache.reset()
            cache.clearDiskCache()
            print("Compilation cache cleared.")
        default:
            printError("Error: unknown cache subcommand (expected 'stats' or 'clear')")
            exit(1)
        }
    case "build":
        let paths = requireSourcePaths(from: args.positional.dropFirst(), subcommand: "build")
        buildCFiles(
            paths: paths,
            outputPath: args.outputPath,
            compiler: args.compiler,
            keepCFile: args.keepCFile,
            strictness: args.strictness,
            buildMode: args.buildMode
        )
    default:
        await runFiles(paths: args.positional, strictness: args.strictness, buildMode: args.buildMode, programArgs: args.forwardedProgramArgs)
    }
}
