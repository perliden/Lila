import Foundation
import LilaCompiler

func printError(_ message: String) {
    if let data = (message + "\n").data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

func runFile(path: String) {
    let fileURL = URL(fileURLWithPath: path)
    guard let data = try? Data(contentsOf: fileURL),
          let source = String(data: data, encoding: .utf8) else {
        printError("Error: Could not read file at '\(path)'")
        exit(1)
    }

    let interpreter = LilaInterpreter()
    do {
        let exitCode = try interpreter.run(source: source)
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

func runREPL() {
    print("LILA Interactive Interpreter (type 'exit' to quit)")
    let interpreter = LilaInterpreter()
    let environment = LilaEnvironment()

    while true {
        FileHandle.standardOutput.write(Data("lila> ".utf8))
        guard let line = readLine() else { break }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "exit" || trimmed == "quit" {
            break
        }
        if trimmed.isEmpty {
            continue
        }

        do {
            try interpreter.runInteractive(source: line, environment: environment)
        } catch let error as LilaParseError {
            print("Parse \(error.description)")
        } catch let error as LilaCompileError {
            print(error.description)
        } catch let error as LilaRuntimeError {
            print(error.description)
        } catch {
            print("Error: \(error)")
        }
    }
}

let arguments = CommandLine.arguments.dropFirst()

if let filePath = arguments.first {
    runFile(path: filePath)
} else {
    runREPL()
}
