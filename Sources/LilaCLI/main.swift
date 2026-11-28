import Foundation
import LilaCompiler

func printError(_ message: String) {
    if let data = (message + "\n").data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

func loadSourceFiles(paths: [String]) -> [LilaSourceFile] {
    var files: [LilaSourceFile] = []
    for path in paths {
        let fileURL = URL(fileURLWithPath: path)
        guard let data = try? Data(contentsOf: fileURL),
              let source = String(data: data, encoding: .utf8) else {
            printError("Error: Could not read file at '\(path)'")
            exit(1)
        }
        files.append(LilaSourceFile(name: path, source: source))
    }
    return files
}

func runFiles(paths: [String]) async {
    let files = loadSourceFiles(paths: paths)
    let interpreter = LilaInterpreter(warningHandler: { printError($0.description) })
    do {
        let exitCode = try await interpreter.run(files: files)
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

func checkFiles(paths: [String]) {
    let files = loadSourceFiles(paths: paths)
    do {
        let warnings = try LilaInterpreter.checkOnlyWithWarnings(files: files)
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

func printUsage() {
    let usage = """
    Usage:
      lila                      Start the interactive REPL
      lila run <files...>       Compile and run a program from one or more source files
      lila check <files...>     Type-check source files without running (entry file optional)
      lila <files...>           Shorthand for 'lila run <files...>'

    Options:
      -h, --help                Show this help message and exit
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

func runREPL() async {
    print("LILA Interactive Interpreter (type 'exit' to quit, ':cancel' to abort multi-line input)")
    let interpreter = LilaInterpreter(warningHandler: { printError($0.description) })
    let environment = LilaEnvironment()
    var buffer = ""

    func executeBuffer(_ code: String) async {
        do {
            try await interpreter.runInteractive(source: code, environment: environment)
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
                await executeBuffer(buffer)
            }
            break
        }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if buffer.isEmpty && (trimmed == "exit" || trimmed == "quit") {
            break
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
        await executeBuffer(code)
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())

if arguments.contains("-h") || arguments.contains("--help") {
    printUsage()
    exit(0)
}

if let badFlag = arguments.first(where: { $0.hasPrefix("-") }) {
    printError("Error: unknown option '\(badFlag)' (use '--help' for usage)")
    exit(1)
}

if arguments.isEmpty {
    await runREPL()
} else if arguments[0] == "run" {
    let paths = Array(arguments.dropFirst())
    guard !paths.isEmpty else {
        printError("Error: 'lila run' requires at least one source file")
        exit(1)
    }
    await runFiles(paths: paths)
} else if arguments[0] == "check" {
    let paths = Array(arguments.dropFirst())
    guard !paths.isEmpty else {
        printError("Error: 'lila check' requires at least one source file")
        exit(1)
    }
    checkFiles(paths: paths)
} else {
    await runFiles(paths: arguments)
}
