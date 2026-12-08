// LilaParser.swift
//
// Public parser entry point (`parseLila`), parse/syntax error types
// (`LilaSyntaxError`, `LilaParseError`), and module header placement validation.

import Parsing

// MARK: - Errors

/// Internal error carrying the exact position of the problem.
struct LilaSyntaxError: Error {
    let message: String
    let position: Substring.Index

    init(_ message: String, at input: Substring) {
        self.message = message
        self.position = input.startIndex
    }
}

/// Public error with a human friendly location (1-based line and column).
public struct LilaParseError: Error, Equatable, Sendable, CustomStringConvertible {
    public let message: String
    public let line: Int
    public let column: Int

    public var description: String {
        "line \(line), column \(column): \(message)"
    }

    init(message: String, source: String, at index: String.Index) {
        var line = 1
        var column = 1
        for character in source[source.startIndex..<index] {
            if character.isNewline {
                line += 1
                column = 1
            } else {
                column += 1
            }
        }
        self.message = message
        self.line = line
        self.column = column
    }
}


// MARK: - Entry point

func validateModuleHeaderPlacement(
    in statements: [LilaStmt],
    allowLeadingHeader: Bool,
    source: String,
    at position: String.Index
) throws {
    let sawStrictnessAtZero: Bool = {
        guard allowLeadingHeader, let first = statements.first?.unwrappingDoc.stmt else { return false }
        if case .strictnessDirective = first { return true }
        return false
    }()

    for (idx, rawStmt) in statements.enumerated() {
        let stmt = rawStmt.unwrappingDoc.stmt
        switch stmt {
        case .strictnessDirective:
            guard allowLeadingHeader && idx == 0 else {
                throw LilaCompileError.strictnessNotAllowed(
                    "'@strictness' is only allowed as the first directive in a file or on an inline 'module' declaration"
                )
            }
        case .moduleHeader(_, let path):
            let allowedIdx = sawStrictnessAtZero ? 1 : 0
            guard allowLeadingHeader && idx == allowedIdx else {
                throw LilaParseError(
                    message: "braceless module '\(path.joined(separator: "."))' is only allowed as the first declaration in a file",
                    source: source,
                    at: position
                )
            }
        case .moduleDecl(_, _, let body, _):
            try validateModuleHeaderPlacement(in: body, allowLeadingHeader: false, source: source, at: position)
        default:
            break
        }
    }
}

/// Parses a LILA program into a list of top-level statements.
public func parseLila(source: String) throws -> [LilaStmt] {
    var input = source[...]
    do {
        let statements = try StatementList(
            statement: StatementParser(),
            closer: EndOfInput(),
            captureDocComments: true
        ).parse(&input)
        try validateModuleHeaderPlacement(in: statements, allowLeadingHeader: true, source: source, at: input.startIndex)
        return statements
    } catch let error as LilaParseError {
        throw error
    } catch let error as LilaCompileError {
        throw error
    } catch let error as LilaSyntaxError {
        throw LilaParseError(message: error.message, source: source, at: error.position)
    } catch {
        throw LilaParseError(message: String(describing: error), source: source, at: input.startIndex)
    }
}
