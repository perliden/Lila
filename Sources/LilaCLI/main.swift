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
    case let e as LilaParseError: return "Parse \(e.description)"
    case let e as LilaCompileError: return e.description
    case let e as LilaRuntimeError: return e.description
    default: return "Error: \(error)"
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

private func runFiles(paths: [String], strictness: LilaStrictnessLevel, programArgs: [String] = []) async {
    let loaded = loadSourceFiles(paths: paths)
    let host = LilaRuntimeHost.standard(programArgs: programArgs)
    let runner = LilaRunner(strictness: strictness, runtimeHost: host, warningHandler: { printError($0.description) })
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

private func checkFiles(paths: [String], strictness: LilaStrictnessLevel) {
    let loaded = loadSourceFiles(paths: paths)
    do {
        let warnings = try LilaRunner.checkOnlyWithWarnings(
            files: loaded.files,
            sourceRoot: loaded.sourceRoot,
            strictness: strictness
        )
        for warning in warnings {
            printError(warning.description)
        }
    } catch {
        printError(formatCLIError(error))
        exit(1)
    }
}

private func dumpIRFiles(paths: [String], includeBytecode: Bool, strictness: LilaStrictnessLevel) {
    let loaded = loadSourceFiles(paths: paths)
    do {
        let dumped = try LilaRunner.dumpIR(
            files: loaded.files,
            includeBytecode: includeBytecode,
            sourceRoot: loaded.sourceRoot,
            strictness: strictness
        )
        print(dumped)
    } catch {
        printError(formatCLIError(error))
        exit(1)
    }
}

private func printUsage() {
    let usage = """
    Usage:
      lila                                    Start the interactive REPL
      lila run [options] <files-or-dirs...>   Compile and run a program (directories scanned recursively for '.lila' files)
      lila check [options] <files-or-dirs...> Type-check source files without running (entry file optional)
      lila dump-ir [--bytecode] <files-or-dirs...>
                                              Print lowered LilaIR (and disassembled bytecode with --bytecode)
      lila <files-or-dirs...>                 Shorthand for 'lila run <files-or-dirs...>'

    Options:
      --strictness=easy|moderate|laborious    Set compiler strictness level (default: easy)
      --bytecode                              Include disassembled register bytecode in 'dump-ir'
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

private func needsMoreREPLInput(_ source: String) -> Bool {
    var braceDepth = 0
    var parenDepth = 0
    var bracketDepth = 0
    var blockCommentDepth = 0
    var inString = false
    var inLineComment = false
    var escaped = false
    var cleaned = ""

    let chars = Array(source)
    var i = 0
    while i < chars.count {
        let c = chars[i]
        let next: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil

        if inLineComment {
            if c.isNewline {
                inLineComment = false
                cleaned.append(c)
            }
            i += 1
            continue
        }

        if blockCommentDepth > 0 {
            if c == "/" && next == "*" {
                blockCommentDepth += 1
                i += 2
                continue
            }
            if c == "*" && next == "/" {
                blockCommentDepth -= 1
                i += 2
                continue
            }
            i += 1
            continue
        }

        if inString {
            cleaned.append(c)
            if c.isNewline {
                // Unterminated string ends at newline so parser reports the error immediately.
                inString = false
                escaped = false
            } else if escaped {
                escaped = false
            } else if c == "\\" {
                escaped = true
            } else if c == "\"" {
                inString = false
            }
            i += 1
            continue
        }

        if c == "/" && next == "/" {
            inLineComment = true
            i += 2
            continue
        }
        if c == "/" && next == "*" {
            blockCommentDepth += 1
            i += 2
            continue
        }
        switch c {
        case "\"":
            inString = true
        case "{":
            braceDepth += 1
        case "}":
            braceDepth = max(0, braceDepth - 1)
        case "(":
            parenDepth += 1
        case ")":
            parenDepth = max(0, parenDepth - 1)
        case "[":
            bracketDepth += 1
        case "]":
            bracketDepth = max(0, bracketDepth - 1)
        default:
            break
        }
        cleaned.append(c)
        i += 1
    }

    if braceDepth > 0 || parenDepth > 0 || bracketDepth > 0 || blockCommentDepth > 0 || inString {
        return true
    }
    return endsWithIncompleteWhere(cleaned)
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

private func runREPL(strictness: LilaStrictnessLevel) async {
    print("LILA Interactive REPL (type 'exit' to quit, ':cancel' to abort multi-line input, ':strictness' to view/set strictness)")
    var currentStrictness = strictness
    let runner = LilaRunner(strictness: strictness, warningHandler: { printError($0.description) })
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
    var includeBytecode = false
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

if args.positional.isEmpty {
    await runREPL(strictness: args.strictness)
} else {
    switch args.positional[0] {
    case "run":
        let paths = requireSourcePaths(from: args.positional.dropFirst(), subcommand: "run")
        await runFiles(paths: paths, strictness: args.strictness, programArgs: args.forwardedProgramArgs)
    case "check":
        let paths = requireSourcePaths(from: args.positional.dropFirst(), subcommand: "check")
        checkFiles(paths: paths, strictness: args.strictness)
    case "dump-ir":
        let paths = requireSourcePaths(from: args.positional.dropFirst(), subcommand: "dump-ir")
        dumpIRFiles(paths: paths, includeBytecode: args.includeBytecode, strictness: args.strictness)
    default:
        await runFiles(paths: args.positional, strictness: args.strictness, programArgs: args.forwardedProgramArgs)
    }
}
