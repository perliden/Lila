import Foundation
import LilaCompiler

func printError(_ message: String) {
    if let data = (message + "\n").data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

func loadSourceFiles(paths: [String]) -> (files: [LilaSourceFile], sourceRoot: String?) {
    do {
        return try LilaModuleLoader.loadSourceFiles(from: paths)
    } catch {
        printError("\(error)")
        exit(1)
    }
}

func runFiles(paths: [String], backend: LilaExecutionBackend, strictness: LilaStrictnessLevel, programArgs: [String] = []) async {
    let loaded = loadSourceFiles(paths: paths)
    let host = LilaRuntimeHost.standard(programArgs: programArgs)
    let interpreter = LilaInterpreter(backend: backend, strictness: strictness, runtimeHost: host, warningHandler: { printError($0.description) })
    do {
        let exitCode = try await interpreter.run(files: loaded.files, sourceRoot: loaded.sourceRoot)
        if exitCode != 0 {
            exit(exitCode)
        }
    } catch let error as LilaParseError {
        printError("Parse \(error.description)")
        exit(1)
    } catch let error as LilaCompileError {
        printError(error.description)
        exit(1)
    } catch let error as LilaRuntimeError {
        printError(error.description)
        exit(1)
    } catch {
        printError("Error: \(error)")
        exit(1)
    }
}

func checkFiles(paths: [String], backend: LilaExecutionBackend, strictness: LilaStrictnessLevel) {
    let loaded = loadSourceFiles(paths: paths)
    do {
        let warnings = try LilaInterpreter.checkOnlyWithWarnings(
            files: loaded.files,
            sourceRoot: loaded.sourceRoot,
            backend: backend,
            strictness: strictness
        )
        for warning in warnings {
            printError(warning.description)
        }
    } catch let error as LilaParseError {
        printError("Parse \(error.description)")
        exit(1)
    } catch let error as LilaCompileError {
        printError(error.description)
        exit(1)
    } catch {
        printError("Error: \(error)")
        exit(1)
    }
}

func dumpIRFiles(paths: [String], includeBytecode: Bool, strictness: LilaStrictnessLevel) {
    let loaded = loadSourceFiles(paths: paths)
    do {
        let dumped = try LilaInterpreter.dumpIR(
            files: loaded.files,
            includeBytecode: includeBytecode,
            sourceRoot: loaded.sourceRoot,
            strictness: strictness
        )
        print(dumped)
    } catch let error as LilaParseError {
        printError("Parse \(error.description)")
        exit(1)
    } catch let error as LilaCompileError {
        printError(error.description)
        exit(1)
    } catch {
        printError("Error: \(error)")
        exit(1)
    }
}

func printUsage() {
    let usage = """
    Usage:
      lila                                    Start the interactive REPL
      lila run [options] <files-or-dirs...>   Compile and run a program (directories scanned recursively for '.lila' files)
      lila check [options] <files-or-dirs...> Type-check source files without running (entry file optional)
      lila dump-ir [--bytecode] <files-or-dirs...>
                                              Print lowered LilaIR (and disassembled bytecode with --bytecode)
      lila <files-or-dirs...>                 Shorthand for 'lila run <files-or-dirs...>'

    Options:
      --backend=vm|tree-walk                  Select execution backend (default: vm)
      --strictness=beginner|strict|laborious  Set compiler strictness level (default: beginner)
      --bytecode                              Include disassembled register bytecode in 'dump-ir'
      -h, --help                              Show this help message and exit
    """
    print(usage)
}

func needsMoreREPLInput(_ source: String) -> Bool {
    var braceDepth = 0
    var parenDepth = 0
    var blockCommentDepth = 0
    var inString = false
    var inLineComment = false
    var escaped = false

    let chars = Array(source)
    var i = 0
    while i < chars.count {
        let c = chars[i]
        let next: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil

        if inLineComment {
            if c.isNewline {
                inLineComment = false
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
            if escaped {
                escaped = false
            } else if c == "\\" {
                escaped = true
            } else if c == "\"" {
                inString = false
            } else if c.isNewline {
                // Unterminated string ends at newline so parser reports the error immediately.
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
        if c == "\"" {
            inString = true
        } else if c == "{" {
            braceDepth += 1
        } else if c == "}" {
            braceDepth = max(0, braceDepth - 1)
        } else if c == "(" {
            parenDepth += 1
        } else if c == ")" {
            parenDepth = max(0, parenDepth - 1)
        }
        i += 1
    }

    if braceDepth > 0 || parenDepth > 0 || blockCommentDepth > 0 || inString {
        return true
    }
    return endsWithStandaloneWhereKeyword(source)
}

func endsWithStandaloneWhereKeyword(_ source: String) -> Bool {
    // Strip trailing comments and whitespace cleanly without full parse.
    var cleaned = ""
    let chars = Array(source)
    var i = 0
    var inLineComment = false
    var blockCommentDepth = 0
    var inString = false
    var escaped = false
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
            if c == "/" && next == "*" { blockCommentDepth += 1; i += 2; continue }
            if c == "*" && next == "/" { blockCommentDepth -= 1; i += 2; continue }
            i += 1
            continue
        }
        if inString {
            cleaned.append(c)
            if escaped { escaped = false }
            else if c == "\\" { escaped = true }
            else if c == "\"" || c.isNewline { inString = false }
            i += 1
            continue
        }
        if c == "/" && next == "/" { inLineComment = true; i += 2; continue }
        if c == "/" && next == "*" { blockCommentDepth += 1; i += 2; continue }
        if c == "\"" { inString = true }
        cleaned.append(c)
        i += 1
    }
    let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasSuffix("where") else { return false }
    let prefixCount = trimmed.count - "where".count
    if prefixCount == 0 { return true }
    let prevChar = trimmed[trimmed.index(trimmed.startIndex, offsetBy: prefixCount - 1)]
    return !(prevChar.isLetter || prevChar.isNumber || prevChar == "_")
}

func runREPL(backend: LilaExecutionBackend, strictness: LilaStrictnessLevel) async {
    print("LILA Interactive Interpreter (type 'exit' to quit, ':cancel' to abort multi-line input, ':strictness' to view/set strictness)")
    var currentStrictness = strictness
    let interpreter = LilaInterpreter(backend: backend, strictness: strictness, warningHandler: { printError($0.description) })
    let environment = LilaEnvironment()
    var buffer = ""

    func executeBuffer(_ code: String, strictnessLevel: LilaStrictnessLevel) async {
        do {
            try await interpreter.runInteractive(source: code, environment: environment, strictness: strictnessLevel)
        } catch let error as LilaParseError {
            printError("Parse \(error.description)")
        } catch let error as LilaCompileError {
            printError(error.description)
        } catch let error as LilaRuntimeError {
            printError(error.description)
        } catch {
            printError("Error: \(error)")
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
            let rest = trimmed.dropFirst(":strictness".count).trimmingCharacters(in: .whitespacesAndNewlines)
            if rest.isEmpty {
                print("Strictness: \(currentStrictness.rawValue)")
            } else if let nextLevel = LilaStrictnessLevel(rawValue: rest) {
                currentStrictness = nextLevel
                print("Strictness set to \(currentStrictness.rawValue)")
            } else {
                printError("Error: unknown strictness level '\(rest)' (expected 'beginner', 'strict', or 'laborious')")
            }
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

let rawArgs = Array(CommandLine.arguments.dropFirst())

if rawArgs.contains("-h") || rawArgs.contains("--help") {
    printUsage()
    exit(0)
}

var selectedBackend: LilaExecutionBackend = .vm
var selectedStrictness: LilaStrictnessLevel = .beginner
var includeBytecode = false
var positionalArgs: [String] = []
var forwardedProgramArgs: [String] = []

func parseStrictnessValue(_ raw: String) -> LilaStrictnessLevel {
    guard let s = LilaStrictnessLevel(rawValue: raw) else {
        printError("Error: unknown strictness level '\(raw)' (expected 'beginner', 'strict', or 'laborious')")
        exit(1)
    }
    return s
}

var argIdx = 0
while argIdx < rawArgs.count {
    let arg = rawArgs[argIdx]
    if arg == "--" {
        forwardedProgramArgs = Array(rawArgs.dropFirst(argIdx + 1))
        break
    } else if arg == "--bytecode" {
        includeBytecode = true
    } else if arg.hasPrefix("--backend=") {
        let val = String(arg.dropFirst("--backend=".count))
        guard let b = LilaExecutionBackend(rawValue: val) else {
            printError("Error: unknown backend '\(val)' (expected 'vm' or 'tree-walk')")
            exit(1)
        }
        selectedBackend = b
    } else if arg.hasPrefix("--strictness=") {
        let val = String(arg.dropFirst("--strictness=".count))
        selectedStrictness = parseStrictnessValue(val)
    } else if arg == "--strictness" {
        guard argIdx + 1 < rawArgs.count else {
            printError("Error: '--strictness' requires a value ('beginner', 'strict', or 'laborious')")
            exit(1)
        }
        argIdx += 1
        selectedStrictness = parseStrictnessValue(rawArgs[argIdx])
    } else if arg.hasPrefix("-") {
        printError("Error: unknown option '\(arg)' (use '--help' for usage)")
        exit(1)
    } else {
        positionalArgs.append(arg)
    }
    argIdx += 1
}

if positionalArgs.isEmpty {
    await runREPL(backend: selectedBackend, strictness: selectedStrictness)
} else if positionalArgs[0] == "run" {
    let paths = Array(positionalArgs.dropFirst())
    guard !paths.isEmpty else {
        printError("Error: 'lila run' requires at least one source file")
        exit(1)
    }
    await runFiles(paths: paths, backend: selectedBackend, strictness: selectedStrictness, programArgs: forwardedProgramArgs)
} else if positionalArgs[0] == "check" {
    let paths = Array(positionalArgs.dropFirst())
    guard !paths.isEmpty else {
        printError("Error: 'lila check' requires at least one source file")
        exit(1)
    }
    checkFiles(paths: paths, backend: selectedBackend, strictness: selectedStrictness)
} else if positionalArgs[0] == "dump-ir" {
    let paths = Array(positionalArgs.dropFirst())
    guard !paths.isEmpty else {
        printError("Error: 'lila dump-ir' requires at least one source file")
        exit(1)
    }
    dumpIRFiles(paths: paths, includeBytecode: includeBytecode, strictness: selectedStrictness)
} else {
    await runFiles(paths: positionalArgs, backend: selectedBackend, strictness: selectedStrictness, programArgs: forwardedProgramArgs)
}
