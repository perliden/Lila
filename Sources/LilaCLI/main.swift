import Foundation
import LilaCompiler

func printError(_ message: String) {
    if let data = (message + "\n").data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

func runFile(path: String) async {
    let fileURL = URL(fileURLWithPath: path)
    guard let data = try? Data(contentsOf: fileURL),
          let source = String(data: data, encoding: .utf8) else {
        printError("Error: Could not read file at '\(path)'")
        exit(1)
    }

    let interpreter = LilaInterpreter()
    do {
        let exitCode = try await interpreter.run(source: source)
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

func printUsage() {
    let usage = """
    Usage: lila [options] [file]

    Options:
      -h, --help    Show this help message and exit

    With no file argument, starts the interactive REPL (type 'exit' or 'quit' to leave, ':cancel' to clear a multi-line buffer).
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

    return braceDepth > 0 || parenDepth > 0 || blockCommentDepth > 0 || inString
}

func runREPL() async {
    print("LILA Interactive Interpreter (type 'exit' to quit, ':cancel' to abort multi-line input)")
    let interpreter = LilaInterpreter()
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

if arguments.count > 1 {
    printError("Error: expected at most one input file, found \(arguments.count)")
    exit(1)
}

if let filePath = arguments.first {
    await runFile(path: filePath)
} else {
    await runREPL()
}
