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

/// Public error with a human friendly location (1-based line and column) and optional file/span.
public struct LilaParseError: Error, Equatable, Sendable, CustomStringConvertible {
    public let message: String
    public let line: Int
    public let column: Int
    public let file: String?
    public let span: SourceSpan?

    public var description: String {
        if let file {
            return "\(file):\(line):\(column): \(message)"
        }
        return "line \(line), column \(column): \(message)"
    }

    public init(message: String, span: SourceSpan) {
        self.message = message
        self.line = span.line
        self.column = span.column
        self.file = span.file
        self.span = span
    }

    init(message: String, source: String, at index: String.Index, file: String? = nil) {
        let lineIndex = SourceLineIndex(source: source)
        let pos = lineIndex.position(at: index, in: source)
        self.message = message
        self.line = pos.line
        self.column = pos.column
        self.file = file
        self.span = SourceSpan(
            file: file,
            line: pos.line,
            column: pos.column,
            length: 0,
            endLine: pos.line,
            endColumn: pos.column,
            utf8Offset: pos.utf8Offset
        )
    }
}


// MARK: - Entry point

func validateModuleHeaderPlacement(
    in statements: [LilaStmt],
    allowLeadingHeader: Bool,
    source: String,
    at position: String.Index,
    file: String? = nil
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
                    at: position,
                    file: file
                )
            }
        case .moduleDecl(_, _, let body, _):
            try validateModuleHeaderPlacement(in: body, allowLeadingHeader: false, source: source, at: position, file: file)
        default:
            break
        }
    }
}

/// Parses a LILA program into a list of top-level statements, also returning a
/// statement `SourceSpanTable` and pre-lexed `[LilaToken]` stream.
public func parseLilaWithSpans(
    source: String,
    fileName: String? = nil
) throws -> (statements: [LilaStmt], spans: SourceSpanTable, tokens: [LilaToken]) {
    let lineIndex = SourceLineIndex(source: source)
    var topLevelSpans: [Int: SourceSpan] = [:]
    var input = source[...]
    do {
        let statements = try StatementList(
            statement: StatementParser(),
            closer: EndOfInput(),
            captureDocComments: true,
            onStatementSpan: { idx, start, end in
                topLevelSpans[idx] = lineIndex.span(from: start, to: end, in: source, file: fileName)
            }
        ).parse(&input)
        try validateModuleHeaderPlacement(
            in: statements,
            allowLeadingHeader: true,
            source: source,
            at: input.startIndex,
            file: fileName
        )
        let tokens = try LilaLexer.tokenize(source: source, fileName: fileName)
        let spanTable = SourceSpanTable(file: fileName, topLevelSpans: topLevelSpans)
        return (statements, spanTable, tokens)
    } catch let error as LilaParseError {
        throw error
    } catch let error as LilaCompileError {
        throw error
    } catch let error as LilaSyntaxError {
        throw LilaParseError(message: error.message, source: source, at: error.position, file: fileName)
    } catch {
        throw LilaParseError(message: String(describing: error), source: source, at: input.startIndex, file: fileName)
    }
}

/// Parses a LILA program into a list of top-level statements.
public func parseLila(source: String) throws -> [LilaStmt] {
    try parseLila(source: source, fileName: nil)
}

/// Parses a LILA program into a list of top-level statements, attributing errors to `fileName`.
public func parseLila(source: String, fileName: String?) throws -> [LilaStmt] {
    var input = source[...]
    do {
        let statements = try StatementList(
            statement: StatementParser(),
            closer: EndOfInput(),
            captureDocComments: true
        ).parse(&input)
        try validateModuleHeaderPlacement(
            in: statements,
            allowLeadingHeader: true,
            source: source,
            at: input.startIndex,
            file: fileName
        )
        return statements
    } catch let error as LilaParseError {
        throw error
    } catch let error as LilaCompileError {
        throw error
    } catch let error as LilaSyntaxError {
        throw LilaParseError(message: error.message, source: source, at: error.position, file: fileName)
    } catch {
        throw LilaParseError(message: String(describing: error), source: source, at: input.startIndex, file: fileName)
    }
}
