// LilaParser.swift
//
// Public parser entry point (`parseLila`), parse/syntax error types
// (`LilaSyntaxError`, `LilaParseError`), and module header placement validation.

/// Minimal parser protocol shared across the hand-written recursive-descent
/// parser components.
public protocol Parser<Input, Output> {
    associatedtype Input
    associatedtype Output
    func parse(_ input: inout Input) throws -> Output
}

// MARK: - Errors

/// Internal error carrying the exact position of the problem.
struct LilaSyntaxError: Error {
    let message: String
    let position: Substring.Index
    let end: Substring.Index?

    init(_ message: String, at input: Substring, end: Substring.Index? = nil) {
        self.message = message
        self.position = input.startIndex
        self.end = end
    }
}

/// Internal error carrying a typed `LilaCompileError` and exact parser source indices.
struct LilaLocatedCompileError: Error {
    let error: LilaCompileError
    let position: Substring.Index
    let end: Substring.Index?

    init(_ error: LilaCompileError, at input: Substring, end: Substring.Index? = nil) {
        self.error = error
        self.position = input.startIndex
        self.end = end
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

    init(message: String, source: String, at index: String.Index, end: String.Index? = nil, file: String? = nil) {
        let lineIndex = SourceLineIndex(source: source)
        let pos = lineIndex.position(at: index, in: source)
        self.message = message
        self.line = pos.line
        self.column = pos.column
        self.file = file
        if let end {
            self.span = lineIndex.span(from: index, to: end, in: source, file: file)
        } else {
            self.span = SourceSpan(
                file: file,
                line: pos.line,
                column: pos.column,
                utf8Offset: pos.utf8Offset
            )
        }
    }
}


// MARK: - Entry point

private func validateModuleHeaderPlacement(
    in statements: [LilaStmt],
    statementStartIndices: [String.Index],
    allowLeadingHeader: Bool,
    source: String,
    file: String? = nil
) throws {
    guard statements.count == statementStartIndices.count else {
        throw LilaCompileError.invalidControlFlow(
            "parser recorded \(statementStartIndices.count) statement starts for \(statements.count) statements"
        )
    }
    let sawStrictnessAtZero: Bool = {
        guard allowLeadingHeader, let first = statements.first?.unwrappingDocAndAllow.stmt else { return false }
        if case .strictnessDirective = first { return true }
        return false
    }()

    for (idx, rawStmt) in statements.enumerated() {
        let (_, allowed, stmt) = rawStmt.unwrappingDocAndAllow
        switch stmt {
        case .strictnessDirective:
            if !allowed.isEmpty {
                let lineIndex = SourceLineIndex(source: source)
                let span = lineIndex.span(from: statementStartIndices[idx], to: statementStartIndices[idx], in: source, file: file)
                throw LilaCompileError.allowNotAllowed(
                    "'@allow(...)' cannot be used at file level; apply it to a specific declaration or statement"
                ).withSpan(span)
            }
            guard allowLeadingHeader && idx == 0 else {
                throw LilaCompileError.strictnessNotAllowed(strictnessPlacementErrorMessage())
            }
        case .moduleHeader(_, let path):
            if !allowed.isEmpty {
                let lineIndex = SourceLineIndex(source: source)
                let span = lineIndex.span(from: statementStartIndices[idx], to: statementStartIndices[idx], in: source, file: file)
                throw LilaCompileError.allowNotAllowed(
                    "'@allow(...)' cannot be used at file level; apply it to a specific declaration or statement"
                ).withSpan(span)
            }
            let allowedIdx = sawStrictnessAtZero ? 1 : 0
            guard allowLeadingHeader && idx == allowedIdx else {
                throw LilaParseError(
                    message: misplacedBracelessModuleMessage(path),
                    source: source,
                    at: statementStartIndices[idx],
                    file: file
                )
            }
        case .documented, .allowWarnings:
            // `unwrappingDocAndAllow` above peels all doc/allow wrappers.
            break
        case .moduleDecl:
            // Inline module bodies are validated while parsing (BlockParser /
            // ModuleDeclarationParser), so only top-level headers reach this pass.
            break
        case .openDecl, .letDecl, .letDestructure, .varDecl, .assignment, .memberAssignment,
             .subscriptAssignment, .ifElse, .whileLoop, .forLoop, .forRangeLoop,
             .forEachLoop, .forEachPatternLoop, .breakStmt, .continueStmt, .funcDecl, .returnStmt,
             .block, .structDecl, .unionDecl, .matchStmt, .objectDecl,
             .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl,
             .typespecDecl, .comptimeBlock, .comptimeIf, .comptimeMatch, .closureDecl, .stmtWithWhere, .expr:
            break
        }
    }
}

/// Parses top-level statements and validates module-header placement. Errors are
/// translated by the callers so the fallback span can use the advanced `input`.
private func parseStatements(
    source: String,
    fileName: String?,
    input: inout Substring,
    onStatementSpan: ((Int, String.Index, String.Index) -> Void)? = nil
) throws -> [LilaStmt] {
    var statementStartIndices: [String.Index] = []
    let statements = try StatementList(
        statement: StatementParser(allowsTopLevelDirectives: true),
        closer: EndOfInput(),
        captureDocComments: true,
        onStatementSpan: { idx, start, end in
            statementStartIndices.append(start)
            onStatementSpan?(idx, start, end)
        }
    ).parse(&input)
    try validateModuleHeaderPlacement(
        in: statements,
        statementStartIndices: statementStartIndices,
        allowLeadingHeader: true,
        source: source,
        file: fileName
    )
    return statements
}

/// Normalizes parser errors into `LilaParseError` while preserving already
/// public/typed errors and translating internal syntax errors with their span.
private func translateParserError(
    _ error: Error,
    source: String,
    fallbackIndex: String.Index,
    fileName: String?
) -> Error {
    if let located = error as? LilaLocatedCompileError {
        let lineIndex = SourceLineIndex(source: source)
        let span: SourceSpan
        if let end = located.end {
            span = lineIndex.span(from: located.position, to: end, in: source, file: fileName)
        } else {
            let pos = lineIndex.position(at: located.position, in: source)
            span = SourceSpan(file: fileName, line: pos.line, column: pos.column, utf8Offset: pos.utf8Offset)
        }
        return located.error.withSpan(span)
    }
    if error is LilaParseError || error is LilaCompileError {
        return error
    }
    if let syntaxError = error as? LilaSyntaxError {
        return LilaParseError(
            message: syntaxError.message,
            source: source,
            at: syntaxError.position,
            end: syntaxError.end,
            file: fileName
        )
    }
    return LilaParseError(message: String(describing: error), source: source, at: fallbackIndex, file: fileName)
}

/// Parses a LILA program into a list of top-level statements, also returning a
/// statement `SourceSpanTable` and pre-lexed `[LilaToken]` stream.
public func parseLilaWithSpans(
    source: String,
    fileName: String? = nil
) throws -> (statements: [LilaStmt], spans: SourceSpanTable, tokens: [LilaToken]) {
    if let cached = LilaParsedFileCache.lookup(source: source, fileName: fileName) {
        return (cached.statements, cached.spans, cached.tokens)
    }
    var topLevelSpans: [Int: SourceSpan] = [:]
    var input = source[...]
    do {
        let lineIndex = SourceLineIndex(source: source)
        let recorder = ParserSyntaxRecorder(source: source, file: fileName, lineIndex: lineIndex)
        let statements = try LilaPerformanceProfiler.shared.measure(.parse) {
            try ParserSyntaxRecording.$current.withValue(recorder) {
                try parseStatements(
                    source: source,
                    fileName: fileName,
                    input: &input,
                    onStatementSpan: { idx, start, end in
                        topLevelSpans[idx] = recorder.spanForIndices(from: start, to: end)
                    }
                )
            }
        }
        let tokens = try LilaPerformanceProfiler.shared.measure(.lex) {
            try LilaLexer.tokenize(source: source, fileName: fileName, lineIndex: lineIndex)
        }
        let spanTable = SourceSpanTable(
            file: fileName,
            topLevelSpans: topLevelSpans,
            syntaxNodesByStatementSpan: recorder.buildStatementSpanMap()
        )
        let result = LilaCachedParseResult(statements: statements, spans: spanTable, tokens: tokens)
        LilaParsedFileCache.store(source: source, fileName: fileName, result: result)
        return (statements, spanTable, tokens)
    } catch {
        throw translateParserError(error, source: source, fallbackIndex: input.startIndex, fileName: fileName)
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
        return try parseStatements(source: source, fileName: fileName, input: &input)
    } catch {
        throw translateParserError(error, source: source, fallbackIndex: input.startIndex, fileName: fileName)
    }
}
