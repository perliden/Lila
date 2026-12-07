// LilaParser.swift
//
// Scannerless parser for the LILA language, built on Point-Free's swift-parsing.
//
// Layering (top to bottom):
//   parseLila            entry point, error translation to line/column
//   StatementList        newline / ';' separated statements, ends at a "closer"
//   StatementParser      dispatches on the leading keyword or identifier
//   Let/Var/If/While...  individual statements (never mention braces)
//   BlockParser          the ONLY place that wraps a statement list in delimiters
//   ExpressionParser     precedence levels (Logical OR -> AND -> Comparison -> Additive -> Multiplicative -> Unary -> Postfix -> Atomic)
//   lexical parsers      Spaces, Keyword, Symbol, Name, literals
//
// Conventions:
//   * Every parser skips its OWN leading inline whitespace (spaces/tabs/comments) and never
//     trailing whitespace, so parsers compose without hidden state.
//   * Newlines are never skipped implicitly. They are statement terminators, except inside
//     parentheses and generic parameter/argument lists, where `multiline: true` is used.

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

// MARK: - Lexicon

enum LilaLexicon {
    static let keywords: Set<String> = [
        "let", "var", "if", "else", "true", "false",
        "while", "for", "in", "break", "continue", "fn", "return", "struct",
        "object", "public", "private", "fileprivate", "isolated", "mutating", "self", "init",
        "newtype", "alias", "typespec", "implements", "sealed", "operator", "comptime",
        "union", "match", "compileError", "module", "open", "invocation", "try", "where",
        "synchronized",
        "single", "multiple", "ptr", "mut",
        "div", "mod", "and", "or", "xor", "not",
        "bitAnd", "bitOr", "bitXor", "bitNot", "shl", "shr",
    ]

    /// Contextual keywords valid as value/parameter/field/method identifiers,
    /// but disallowed as user-defined type names (`struct view`, `alias const`, etc.).
    static let contextualTypeKeywords: Set<String> = [
        "take", "view", "const", "sync",
    ]

    static let blockOpen: Character = "{"
    static let blockClose: Character = "}"

    private static let spaceByte: UInt8 = 0x20
    private static let tabByte: UInt8 = 0x09
    private static let lfByte: UInt8 = 0x0A
    private static let crByte: UInt8 = 0x0D
    private static let semiByte: UInt8 = 0x3B
    private static let slashByte: UInt8 = 0x2F
    private static let starByte: UInt8 = 0x2A
    static let blockCloseByte: UInt8 = 0x7D // '}'

    static func isInlineSpace(_ c: Character) -> Bool {
        c == " " || c == "\t"
    }

    static func isDigit(_ c: Character) -> Bool {
        guard let a = c.asciiValue else { return false }
        return a >= 48 && a <= 57
    }

    static func isBinaryDigit(_ c: Character) -> Bool {
        c == "0" || c == "1"
    }

    static func isOctalDigit(_ c: Character) -> Bool {
        guard let a = c.asciiValue else { return false }
        return a >= 48 && a <= 55
    }

    static func isHexDigit(_ c: Character) -> Bool {
        guard let a = c.asciiValue else { return false }
        return (a >= 48 && a <= 57) || (a >= 65 && a <= 70) || (a >= 97 && a <= 102)
    }

    static func isASCIIIdentifierStart(_ b: UInt8) -> Bool {
        (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95
    }

    static func isASCIIIdentifierContinue(_ b: UInt8) -> Bool {
        isASCIIIdentifierStart(b) || (b >= 48 && b <= 57)
    }

    static func isIdentifierStart(_ c: Character) -> Bool {
        guard let a = c.asciiValue else { return false }
        return isASCIIIdentifierStart(a)
    }

    static func isIdentifierContinue(_ c: Character) -> Bool {
        guard let a = c.asciiValue else { return false }
        return isASCIIIdentifierContinue(a)
    }

    /// Reads an ASCII identifier token `[a-zA-Z_][a-zA-Z0-9_]*` without allocating or throwing.
    static func peekWord(_ input: Substring) -> (word: Substring, rest: Substring)? {
        let utf8 = input.utf8
        guard let first = utf8.first, isASCIIIdentifierStart(first) else {
            return nil
        }
        var idx = utf8.index(after: utf8.startIndex)
        while idx < utf8.endIndex && isASCIIIdentifierContinue(utf8[idx]) {
            idx = utf8.index(after: idx)
        }
        return (input[..<idx], input[idx...])
    }

    /// Advances `index` past one line break (`\r\n`, `\n`, `\r`, or Unicode newline) if at a newline.
    static func advanceIfNewline(_ s: Substring, index: inout Substring.Index) -> Bool {
        let utf8 = s.utf8
        guard index < utf8.endIndex else { return false }
        let b = utf8[index]
        if b == lfByte {
            index = utf8.index(after: index)
            return true
        }
        if b == crByte {
            var next = utf8.index(after: index)
            if next < utf8.endIndex && utf8[next] == lfByte {
                next = utf8.index(after: next)
            }
            index = next
            return true
        }
        if b >= 0x80 && s[index].isNewline {
            index = s.index(after: index)
            return true
        }
        return false
    }

    /// Skips a line comment `// ...` up to (but not consuming) the terminating newline.
    static func skipLineComment(_ input: inout Substring) {
        let utf8 = input.utf8
        var idx = utf8.index(input.startIndex, offsetBy: 2)
        while idx < utf8.endIndex {
            let b = utf8[idx]
            if b == lfByte || b == crByte {
                break
            }
            if b >= 0x80 {
                if input[idx].isNewline { break }
                idx = input.index(after: idx)
            } else {
                idx = utf8.index(after: idx)
            }
        }
        input = input[idx...]
    }

    /// Scans a block comment `/* ... */` without throwing, returning closure status and whether a newline appeared inside.
    static func scanBlockComment(_ input: inout Substring) -> (closed: Bool, hadNewline: Bool, errorPos: Substring.Index) {
        let startIndex = input.startIndex
        let utf8 = input.utf8
        guard input.hasPrefix("/*") else { return (true, false, startIndex) }
        var idx = utf8.index(startIndex, offsetBy: 2)
        var depth = 1
        var hadNewline = false

        while depth > 0 {
            if idx >= utf8.endIndex {
                return (false, hadNewline, startIndex)
            }
            let b = utf8[idx]
            if b == slashByte {
                let next = utf8.index(after: idx)
                if next < utf8.endIndex && utf8[next] == starByte {
                    depth += 1
                    idx = utf8.index(after: next)
                    continue
                }
                idx = next
            } else if b == starByte {
                let next = utf8.index(after: idx)
                if next < utf8.endIndex && utf8[next] == slashByte {
                    depth -= 1
                    idx = utf8.index(after: next)
                    continue
                }
                idx = next
            } else if advanceIfNewline(input, index: &idx) {
                hadNewline = true
            } else if b >= 0x80 {
                idx = input.index(after: idx)
            } else {
                idx = utf8.index(after: idx)
            }
        }
        input = input[idx...]
        return (true, hadNewline, startIndex)
    }

    /// Skips a block comment `/* ... */`, handling nesting. Returns whether a newline was encountered inside.
    static func skipBlockComment(_ input: inout Substring) throws -> Bool {
        let res = scanBlockComment(&input)
        guard res.closed else {
            throw LilaSyntaxError("unterminated block comment", at: input[res.errorPos...])
        }
        return res.hadNewline
    }

    enum SpaceScanResult {
        case ok
        case unterminatedBlockComment(Substring.Index)
    }

    /// Scans spaces, tabs, comments, and optionally newlines via UTF-8 byte iteration.
    static func scanSpaces(_ input: inout Substring, includesLineBreaks: Bool) -> SpaceScanResult {
        let utf8 = input.utf8
        var idx = utf8.startIndex
        while idx < utf8.endIndex {
            let b = utf8[idx]
            if b == spaceByte || b == tabByte {
                idx = utf8.index(after: idx)
            } else if includesLineBreaks && advanceIfNewline(input, index: &idx) {
                continue
            } else if b == slashByte {
                let next = utf8.index(after: idx)
                guard next < utf8.endIndex else { break }
                let b2 = utf8[next]
                if b2 == slashByte {
                    var sub = input[idx...]
                    skipLineComment(&sub)
                    idx = sub.startIndex
                    if includesLineBreaks {
                        _ = advanceIfNewline(input, index: &idx)
                    }
                } else if b2 == starByte {
                    var sub = input[idx...]
                    let res = scanBlockComment(&sub)
                    guard res.closed else {
                        return .unterminatedBlockComment(res.errorPos)
                    }
                    if !includesLineBreaks && res.hadNewline {
                        break
                    }
                    idx = sub.startIndex
                } else {
                    break
                }
            } else {
                break
            }
        }
        input = input[idx...]
        return .ok
    }

    @discardableResult
    static func skipSpacesNonThrowing(_ input: inout Substring, includesLineBreaks: Bool = false) -> Bool {
        if case .ok = scanSpaces(&input, includesLineBreaks: includesLineBreaks) {
            return true
        }
        return false
    }

    /// Scans statement terminators (`\n`, `\r\n`, `;`, multi-line block comments) plus spaces/comments.
    static func scanStatementSeparators(_ input: inout Substring) -> (count: Int, errorPos: Substring.Index?) {
        let utf8 = input.utf8
        var idx = utf8.startIndex
        var count = 0
        while idx < utf8.endIndex {
            let b = utf8[idx]
            if b == spaceByte || b == tabByte {
                idx = utf8.index(after: idx)
            } else if b == semiByte {
                count += 1
                idx = utf8.index(after: idx)
            } else if advanceIfNewline(input, index: &idx) {
                count += 1
            } else if b == slashByte {
                let next = utf8.index(after: idx)
                guard next < utf8.endIndex else { break }
                let b2 = utf8[next]
                if b2 == slashByte {
                    var sub = input[idx...]
                    skipLineComment(&sub)
                    idx = sub.startIndex
                } else if b2 == starByte {
                    var sub = input[idx...]
                    let res = scanBlockComment(&sub)
                    guard res.closed else {
                        return (count, res.errorPos)
                    }
                    if res.hadNewline {
                        count += 1
                    }
                    idx = sub.startIndex
                } else {
                    break
                }
            } else {
                break
            }
        }
        input = input[idx...]
        return (count, nil)
    }

    /// Scans statement terminators (`\n`, `\r\n`, `;`, multi-line block comments) plus spaces/comments,
    /// capturing an immediately preceding documentation comment (`///...` or `/** ... */`) if attached.
    static func scanStatementSeparatorsCapturingDoc(
        _ input: inout Substring,
        allowSameLineDoc: Bool
    ) -> (count: Int, docComment: String?, errorPos: Substring.Index?) {
        let utf8 = input.utf8
        var idx = utf8.startIndex
        var count = 0
        var docLines: [String]? = nil
        var consecutiveNewlinesAfterDoc = 0

        func clearDoc() {
            docLines = nil
            consecutiveNewlinesAfterDoc = 0
        }

        while idx < utf8.endIndex {
            let b = utf8[idx]
            if b == spaceByte || b == tabByte {
                idx = utf8.index(after: idx)
            } else if b == semiByte {
                count += 1
                clearDoc()
                idx = utf8.index(after: idx)
            } else if advanceIfNewline(input, index: &idx) {
                count += 1
                if docLines != nil {
                    consecutiveNewlinesAfterDoc += 1
                    if consecutiveNewlinesAfterDoc >= 2 {
                        clearDoc()
                    }
                }
            } else if b == slashByte {
                let next = utf8.index(after: idx)
                guard next < utf8.endIndex else { break }
                let b2 = utf8[next]
                if b2 == slashByte {
                    let commentStart = idx
                    var sub = input[idx...]
                    skipLineComment(&sub)
                    let commentEnd = sub.startIndex
                    let commentSlice = input[commentStart..<commentEnd]
                    let isLineDoc: Bool = {
                        guard allowSameLineDoc || count > 0 else { return false }
                        guard commentSlice.hasPrefix("///") else { return false }
                        let afterThree = commentSlice.utf8.index(commentSlice.startIndex, offsetBy: 3)
                        if afterThree < commentSlice.endIndex && commentSlice.utf8[afterThree] == slashByte {
                            return false
                        }
                        return true
                    }()
                    if isLineDoc {
                        let afterThree = commentSlice.utf8.index(commentSlice.startIndex, offsetBy: 3)
                        let body = String(commentSlice[afterThree...])
                        var lines = docLines ?? []
                        lines.append(body)
                        docLines = lines
                        consecutiveNewlinesAfterDoc = 0
                    } else {
                        clearDoc()
                    }
                    idx = commentEnd
                } else if b2 == starByte {
                    let commentStart = idx
                    var sub = input[idx...]
                    let res = scanBlockComment(&sub)
                    guard res.closed else {
                        return (count, nil, res.errorPos)
                    }
                    if res.hadNewline {
                        count += 1
                    }
                    let commentEnd = sub.startIndex
                    let commentSlice = input[commentStart..<commentEnd]
                    let isBlockDoc: Bool = {
                        guard allowSameLineDoc || count > 0 else { return false }
                        guard commentSlice.hasPrefix("/**"), commentSlice.hasSuffix("*/") else { return false }
                        guard commentSlice.utf8.count >= 5 else { return false }
                        let fourth = commentSlice.utf8.index(commentSlice.startIndex, offsetBy: 3)
                        if commentSlice.utf8[fourth] == starByte {
                            return false
                        }
                        return true
                    }()
                    if isBlockDoc {
                        let innerStart = commentSlice.utf8.index(commentSlice.startIndex, offsetBy: 3)
                        let innerEnd = commentSlice.utf8.index(commentSlice.endIndex, offsetBy: -2)
                        let rawBody = String(commentSlice[innerStart..<innerEnd])
                        let cleaned = cleanBlockDocComment(rawBody)
                        var lines = docLines ?? []
                        lines.append(cleaned)
                        docLines = lines
                        consecutiveNewlinesAfterDoc = 0
                    } else {
                        clearDoc()
                    }
                    idx = commentEnd
                } else {
                    break
                }
            } else {
                break
            }
        }
        input = input[idx...]
        let docComment = docLines.map { $0.joined(separator: "\n") }
        return (count, docComment, nil)
    }

    private static func cleanBlockDocComment(_ rawBody: String) -> String {
        let lines = rawBody.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        return lines.map { line -> String in
            var s = line
            while let first = s.first, first == " " || first == "\t" {
                s = s.dropFirst()
            }
            if s.first == "*" {
                return String(s.dropFirst())
            }
            return String(line)
        }.joined(separator: "\n")
    }
}

protocol ClosingDelimiter {
    func matchesAtStart(_ input: Substring) -> Bool
}

private struct ParserOperatorKey: Hashable {
    let op: LilaOperatorSymbol
    let arity: Int
}

private func isAtBlockClose(_ input: Substring) -> Bool {
    var probe = input
    guard LilaLexicon.skipSpacesNonThrowing(&probe) else { return false }
    return probe.utf8.first == LilaLexicon.blockCloseByte
}

private func parseOptionalGenericParams(
    _ input: inout Substring,
    allowComptime: Bool = true,
    allowConstraints: Bool = true
) throws -> [LilaTypeParam] {
    var gpProbe = input
    try Spaces(includesLineBreaks: false).parse(&gpProbe)
    guard gpProbe.first == "<" else { return [] }
    let params = try GenericParamListParser(
        allowComptime: allowComptime,
        allowConstraints: allowConstraints
    ).parse(&gpProbe)
    input = gpProbe
    return params
}

private func parseOptionalConformances(_ input: inout Substring) throws -> [LilaTypespecRef] {
    var confProbe = input
    try Spaces(includesLineBreaks: false).parse(&confProbe)
    guard let (word, _) = LilaLexicon.peekWord(confProbe), word == "implements" else { return [] }
    return try ConformanceListParser().parse(&input)
}

private func parseOptionalReturnTypeWithFlag(
    _ input: inout Substring,
    defaultInferred: Bool = false
) throws -> (type: LilaType, isExplicit: Bool) {
    var retProbe = input
    try Spaces(includesLineBreaks: false).parse(&retProbe)
    guard retProbe.hasPrefix("->") else { return (defaultInferred ? .inferred : .void, false) }
    retProbe = retProbe.dropFirst(2)
    try Spaces(includesLineBreaks: false).parse(&retProbe)
    let returnType = try TypeAnnotation().parse(&retProbe)
    input = retProbe
    return (returnType, true)
}

private func parseOptionalReturnType(_ input: inout Substring) throws -> LilaType {
    try parseOptionalReturnTypeWithFlag(&input).type
}

private func parseFunctionBodyWithFlag(
    _ input: inout Substring,
    hasExplicitReturnType: Bool,
    allowInferredReturnType: Bool = false
) throws -> (body: [LilaStmt], isSingleExprBody: Bool) {
    var probe = input
    try Spaces().parse(&probe)
    if probe.first == "=" && !probe.hasPrefix("==") {
        guard hasExplicitReturnType || allowInferredReturnType else {
            throw LilaSyntaxError("single-expression function must declare an explicit return type (e.g. '-> Void')", at: probe)
        }
        input = probe.dropFirst()
        try Spaces(includesLineBreaks: true).parse(&input)
        let expr = try ExpressionParser().parse(&input)
        return ([.returnStmt(expr)], true)
    }
    return (try BlockParser().parse(&input), false)
}

private func parseFunctionBody(
    _ input: inout Substring,
    hasExplicitReturnType: Bool,
    allowInferredReturnType: Bool = false
) throws -> [LilaStmt] {
    try parseFunctionBodyWithFlag(
        &input,
        hasExplicitReturnType: hasExplicitReturnType,
        allowInferredReturnType: allowInferredReturnType
    ).body
}

private func parseRequiredOperatorReturnType(
    _ input: inout Substring,
    missingArrowMessage: String
) throws -> LilaType {
    try Spaces(includesLineBreaks: false).parse(&input)
    guard input.hasPrefix("->") else {
        throw LilaSyntaxError(missingArrowMessage, at: input)
    }
    input = input.dropFirst(2)
    try Spaces(includesLineBreaks: false).parse(&input)
    return try TypeAnnotation().parse(&input)
}

struct OperatorEntry: Sendable {
    let symbol: String
    let op: LilaBinaryOp
    let isKeyword: Bool

    init(_ symbol: String, _ op: LilaBinaryOp) {
        self.symbol = symbol
        self.op = op
        self.isKeyword = symbol.first.map(LilaLexicon.isIdentifierStart) ?? false
    }
}

/// Operator tables. Longer symbols must come before their prefixes (`++` before `+`, `<=` before `<`).
enum LilaOperators {
    static let multiplicative: [OperatorEntry] = [
        OperatorEntry("*", .multiply),
        OperatorEntry("/", .divide),
        OperatorEntry("div", .intDivide),
        OperatorEntry("mod", .intModulo),
    ]
    static let additive: [OperatorEntry] = [
        OperatorEntry("++", .concat),
        OperatorEntry("+", .add),
        OperatorEntry("-", .subtract),
    ]
    static let shift: [OperatorEntry] = [
        OperatorEntry("shl", .shl),
        OperatorEntry("shr", .shr),
    ]
    static let bitAnd: [OperatorEntry] = [
        OperatorEntry("bitAnd", .bitAnd),
    ]
    static let bitXor: [OperatorEntry] = [
        OperatorEntry("bitXor", .bitXor),
    ]
    static let bitOr: [OperatorEntry] = [
        OperatorEntry("bitOr", .bitOr),
    ]
    static let comparison: [OperatorEntry] = [
        OperatorEntry("==", .equal),
        OperatorEntry("!=", .notEqual),
        OperatorEntry("<=", .lessThanOrEqual),
        OperatorEntry(">=", .greaterThanOrEqual),
        OperatorEntry("<", .lessThan),
        OperatorEntry(">", .greaterThan),
    ]
    static let logicalAnd: [OperatorEntry] = [
        OperatorEntry("and", .logicalAnd),
    ]
    static let logicalXor: [OperatorEntry] = [
        OperatorEntry("xor", .logicalXor),
    ]
    static let logicalOr: [OperatorEntry] = [
        OperatorEntry("or", .logicalOr),
    ]
}

// MARK: - Whitespace, comments and statement separators

/// Skips spaces, tabs, and comments. With `includesLineBreaks` it also skips newlines
/// (used inside parentheses and generic lists, where newlines are not significant).
struct Spaces: Parser {
    var includesLineBreaks = false

    func parse(_ input: inout Substring) throws {
        if case .unterminatedBlockComment(let pos) = LilaLexicon.scanSpaces(&input, includesLineBreaks: includesLineBreaks) {
            throw LilaSyntaxError("unterminated block comment", at: input[pos...])
        }
    }
}

/// Statement terminators: line breaks (`\n`, `\r\n`) and `;`, comments, with any amount of inline space
/// and any number of blank lines in between. Returns how many terminators were consumed.
struct StatementSeparators: Parser {
    func parse(_ input: inout Substring) throws -> Int {
        let res = LilaLexicon.scanStatementSeparators(&input)
        if let errPos = res.errorPos {
            throw LilaSyntaxError("unterminated block comment", at: input[errPos...])
        }
        return res.count
    }
}

/// Succeeds (consuming trailing inline space and comments) only at the end of the source.
struct EndOfInput: Parser, ClosingDelimiter {
    func parse(_ input: inout Substring) throws {
        try Spaces().parse(&input)
        guard input.isEmpty else {
            throw LilaSyntaxError("unexpected input", at: input)
        }
    }

    func matchesAtStart(_ input: Substring) -> Bool {
        var probe = input
        guard LilaLexicon.skipSpacesNonThrowing(&probe) else { return false }
        return probe.isEmpty
    }
}

// MARK: - Block delimiters

struct BlockOpen: Parser {
    func parse(_ input: inout Substring) throws {
        try Spaces().parse(&input)
        guard input.first == LilaLexicon.blockOpen else {
            throw LilaSyntaxError("expected '\(LilaLexicon.blockOpen)'", at: input)
        }
        input = input.dropFirst()
    }
}

struct BlockClose: Parser, ClosingDelimiter {
    func parse(_ input: inout Substring) throws {
        try Spaces().parse(&input)
        guard input.first == LilaLexicon.blockClose else {
            throw LilaSyntaxError("expected '\(LilaLexicon.blockClose)'", at: input)
        }
        input = input.dropFirst()
    }

    func matchesAtStart(_ input: Substring) -> Bool {
        isAtBlockClose(input)
    }
}

/// `open statements close`, producing a plain statement list.
struct BlockParser: Parser {
    var captureDocComments = false

    func parse(_ input: inout Substring) throws -> [LilaStmt] {
        try BlockOpen().parse(&input)
        let statements = try StatementList(
            statement: StatementParser(allowStatementWhere: true),
            closer: BlockClose(),
            captureDocComments: captureDocComments
        ).parse(&input)
        for rawStmt in statements {
            let stmt = rawStmt.unwrappingDoc.stmt
            if case .moduleHeader(_, let nestedPath) = stmt {
                throw LilaSyntaxError(
                    "braceless module '\(nestedPath.joined(separator: "."))' is only allowed as the first declaration in a file",
                    at: input
                )
            }
            if case .strictnessDirective = stmt {
                throw LilaCompileError.strictnessNotAllowed(
                    "'@strictness' is only allowed at the start of a file or on an inline 'module' declaration"
                )
            }
        }
        try BlockClose().parse(&input)
        return statements
    }
}

// MARK: - Statement lists

private func isDocumentableStatement(_ stmt: LilaStmt) -> Bool {
    switch stmt {
    case .funcDecl, .letDecl, .structDecl, .unionDecl, .objectDecl,
         .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl,
         .moduleDecl, .moduleHeader:
        return true
    default:
        return false
    }
}

/// Parses `terminators* (statement terminators+)* statement?` up to (but excluding) `closer`.
struct StatementList<Statement: Parser, Closer: Parser & ClosingDelimiter>: Parser
where Statement.Input == Substring, Statement.Output == LilaStmt, Closer.Input == Substring {
    let statement: Statement
    let closer: Closer
    var captureDocComments = false

    func parse(_ input: inout Substring) throws -> [LilaStmt] {
        var statements: [LilaStmt] = []
        var pendingDoc: String? = nil
        if captureDocComments {
            let res = LilaLexicon.scanStatementSeparatorsCapturingDoc(&input, allowSameLineDoc: true)
            if let errPos = res.errorPos {
                throw LilaSyntaxError("unterminated block comment", at: input[errPos...])
            }
            pendingDoc = res.docComment
        } else {
            _ = try StatementSeparators().parse(&input)
        }
        while !closer.matchesAtStart(input) {
            let parsed = try statement.parse(&input)
            if let doc = pendingDoc, isDocumentableStatement(parsed) {
                statements.append(.documented(doc: doc, stmt: parsed))
            } else {
                statements.append(parsed)
            }
            if captureDocComments {
                let res = LilaLexicon.scanStatementSeparatorsCapturingDoc(&input, allowSameLineDoc: false)
                if let errPos = res.errorPos {
                    throw LilaSyntaxError("unterminated block comment", at: input[errPos...])
                }
                if closer.matchesAtStart(input) { break }
                guard res.count > 0 else {
                    throw LilaSyntaxError("expected end of statement (newline or ';')", at: input)
                }
                pendingDoc = res.docComment
            } else {
                let separators = try StatementSeparators().parse(&input)
                if closer.matchesAtStart(input) { break }
                guard separators > 0 else {
                    throw LilaSyntaxError("expected end of statement (newline or ';')", at: input)
                }
            }
        }
        return statements
    }
}

// MARK: - Lexical parsers

struct Keyword: Parser {
    let word: String

    init(_ word: String) {
        self.word = word
    }

    func parse(_ input: inout Substring) throws {
        guard let (found, rest) = LilaLexicon.peekWord(input), found == word[...] else {
            throw LilaSyntaxError("expected '\(word)'", at: input)
        }
        input = rest
    }
}

struct Symbol: Parser {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    func parse(_ input: inout Substring) throws {
        guard input.hasPrefix(text) else {
            throw LilaSyntaxError("expected '\(text)'", at: input)
        }
        input = input.dropFirst(text.count)
    }
}

/// Raw identifier `[a-zA-Z_][a-zA-Z0-9_]*`, keywords included.
struct Word: Parser {
    func parse(_ input: inout Substring) throws -> String {
        guard let (found, rest) = LilaLexicon.peekWord(input) else {
            throw LilaSyntaxError("expected identifier", at: input)
        }
        input = rest
        return String(found)
    }
}

/// An identifier that must not be a reserved keyword.
struct Name: Parser {
    var role = "identifier"
    var disallowContextualTypeKeywords = false

    func parse(_ input: inout Substring) throws -> String {
        var probe = input
        guard let first = probe.first, LilaLexicon.isIdentifierStart(first) else {
            throw LilaSyntaxError("expected \(role)", at: input)
        }
        let word = try Word().parse(&probe)
        guard !LilaLexicon.keywords.contains(word) else {
            throw LilaSyntaxError("'\(word)' is a reserved keyword and cannot be used as \(role)", at: input)
        }
        if disallowContextualTypeKeywords && LilaLexicon.contextualTypeKeywords.contains(word) {
            throw LilaSyntaxError("'\(word)' cannot be used as \(role)", at: input)
        }
        input = probe
        return word
    }
}

/// A single generic argument: a type, or a compile-time constant (integer, Bool, or String literal).
/// Bare function names parse as ordinary names and are classified by the type checker.
struct TypeArgParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaType {
        if input.first == "\"" {
            return .constant(.string(try StringLiteral().parse(&input)))
        }
        if let first = input.first, first.isASCII, first.isNumber || first == "-" {
            var probe = input
            if let expr = try? NumericLiteral().parse(&probe),
               case .intLiteral(let raw) = expr,
               let value = LilaNumericLiteralParser.parseSigned(raw, as: Int64.self) {
                input = probe
                return .constant(.int(value))
            }
            throw LilaSyntaxError("expected a type or integer constant in generic argument list", at: input)
        }
        let word = input.prefix(while: LilaLexicon.isIdentifierContinue)
        if word == "true" || word == "false" {
            input = input[word.endIndex...]
            return .constant(.bool(word == "true"))
        }
        return try TypeAnnotation().parse(&input)
    }
}

/// `<Type1, Type2, ...>` non-empty generic type argument list.
struct TypeArgListParser: Parser {
    func parse(_ input: inout Substring) throws -> [LilaType] {
        try Spaces(includesLineBreaks: false).parse(&input)
        try Symbol("<").parse(&input)
        try Spaces(includesLineBreaks: true).parse(&input)
        if input.first == ">" {
            throw LilaSyntaxError("generic type argument list cannot be empty", at: input)
        }
        var args: [LilaType] = []
        while true {
            try Spaces(includesLineBreaks: true).parse(&input)
            let arg = try TypeArgParser().parse(&input)
            args.append(arg)
            try Spaces(includesLineBreaks: true).parse(&input)
            if input.first == "," {
                input = input.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&input)
                if input.first == ">" {
                    throw LilaSyntaxError("unexpected trailing ',' in type argument list", at: input)
                }
            } else if input.first == ">" {
                input = input.dropFirst()
                break
            } else {
                throw LilaSyntaxError("expected ',' or '>' in type argument list", at: input)
            }
        }
        return args
    }
}

/// Parses `@strictness(easy | moderate | laborious)`.
private func parseStrictnessAnnotation(_ input: inout Substring) throws -> LilaStrictnessLevel {
    let annPos = input
    guard input.first == "@" else {
        throw LilaSyntaxError("expected '@strictness'", at: annPos)
    }
    let afterAt = input.dropFirst()
    guard let (annName, afterWord) = LilaLexicon.peekWord(afterAt), annName == "strictness" else {
        throw LilaSyntaxError("expected '@strictness'", at: annPos)
    }
    var cursor = afterWord
    try Spaces(includesLineBreaks: false).parse(&cursor)
    guard cursor.first == "(" else {
        throw LilaSyntaxError("expected '(' after '@strictness'", at: cursor)
    }
    cursor = cursor.dropFirst()
    try Spaces(includesLineBreaks: false).parse(&cursor)
    guard cursor.first != ")" else {
        throw LilaSyntaxError("expected strictness level ('easy', 'moderate', or 'laborious') in '@strictness(...)'", at: cursor)
    }
    let levelPos = cursor
    let levelWord = try Word().parse(&cursor)
    guard let level = LilaStrictnessLevel(rawValue: levelWord) else {
        throw LilaSyntaxError("unknown strictness level '\(levelWord)' (expected 'easy', 'moderate', or 'laborious')", at: levelPos)
    }
    try Spaces(includesLineBreaks: false).parse(&cursor)
    guard cursor.first == ")" else {
        throw LilaSyntaxError("expected ')' after strictness level in '@strictness(...)'", at: cursor)
    }
    cursor = cursor.dropFirst()
    input = cursor
    return level
}

/// Returns `true` when `input` starts with `[public|private|fileprivate]? module <dotted_path> {` (with `{` on the same line).
private func isInlineBracedModuleHeader(_ input: Substring) -> Bool {
    var cursor = input
    guard let (firstWord, rest) = LilaLexicon.peekWord(cursor) else { return false }
    if firstWord == "public" || firstWord == "private" || firstWord == "fileprivate" {
        cursor = rest
        guard LilaLexicon.skipSpacesNonThrowing(&cursor, includesLineBreaks: true) else { return false }
        guard let (modWord, afterMod) = LilaLexicon.peekWord(cursor), modWord == "module" else { return false }
        cursor = afterMod
    } else if firstWord == "module" {
        cursor = rest
    } else {
        return false
    }
    guard LilaLexicon.skipSpacesNonThrowing(&cursor, includesLineBreaks: false) else { return false }
    guard let (_, afterSeg) = LilaLexicon.peekWord(cursor) else { return false }
    cursor = afterSeg
    while true {
        var dotProbe = cursor
        guard LilaLexicon.skipSpacesNonThrowing(&dotProbe, includesLineBreaks: false) else { return false }
        if dotProbe.first == "." {
            dotProbe = dotProbe.dropFirst()
            guard LilaLexicon.skipSpacesNonThrowing(&dotProbe, includesLineBreaks: false) else { return false }
            guard let (_, afterNext) = LilaLexicon.peekWord(dotProbe) else { return false }
            cursor = afterNext
        } else {
            break
        }
    }
    guard LilaLexicon.skipSpacesNonThrowing(&cursor, includesLineBreaks: false) else { return false }
    return cursor.first == LilaLexicon.blockOpen
}

/// Parses one or more `@pure` / `@sideEffects(...)` annotations before declarations or function types.
struct AnnotationListParser: Parser {
    var allowNewlinesBetween = true

    func parse(_ input: inout Substring) throws -> LilaAnnotations {
        let firstPos = input
        var sideEffects: LilaEffectSet? = nil
        var isPure = false
        var lifetime: [LilaLifetimeSource]? = nil
        var rawNames: [String] = []

        while true {
            if allowNewlinesBetween {
                _ = try StatementSeparators().parse(&input)
            } else {
                try Spaces(includesLineBreaks: false).parse(&input)
            }
            guard input.first == "@" else { break }

            let annPos = input
            let afterAt = input.dropFirst()
            guard let (annName, afterWord) = LilaLexicon.peekWord(afterAt) else {
                throw LilaSyntaxError("expected annotation name after '@'", at: annPos)
            }

            switch annName {
            case "pure":
                guard !isPure else {
                    throw LilaSyntaxError("duplicate '@pure' annotation", at: annPos)
                }
                var parenCheck = afterWord
                try Spaces(includesLineBreaks: false).parse(&parenCheck)
                if afterWord.first == "(" || (allowNewlinesBetween && parenCheck.first == "(") {
                    throw LilaSyntaxError("'@pure' does not take arguments", at: afterWord)
                }
                isPure = true
                rawNames.append("pure")
                input = afterWord

            case "sideEffects":
                guard sideEffects == nil else {
                    throw LilaSyntaxError("duplicate '@sideEffects' annotation", at: annPos)
                }
                var cursor = afterWord
                try Spaces(includesLineBreaks: false).parse(&cursor)
                guard cursor.first == "(" else {
                    throw LilaSyntaxError("expected '(' after '@sideEffects'", at: cursor)
                }
                cursor = cursor.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&cursor)
                guard cursor.first != ")" else {
                    throw LilaSyntaxError("expected side-effect category or 'none' in '@sideEffects(...)'", at: cursor)
                }

                var sawNone = false
                var effects = Set<LilaEffect>()
                while true {
                    try Spaces(includesLineBreaks: true).parse(&cursor)
                    let itemPos = cursor
                    let head = try Name(role: "side-effect category").parse(&cursor)
                    var fullName = head
                    var dotProbe = cursor
                    try Spaces(includesLineBreaks: false).parse(&dotProbe)
                    if dotProbe.first == "." && !dotProbe.hasPrefix("..") {
                        dotProbe = dotProbe.dropFirst()
                        try Spaces(includesLineBreaks: false).parse(&dotProbe)
                        let sub = try Name(role: "side-effect subcategory").parse(&dotProbe)
                        fullName += ".\(sub)"
                        cursor = dotProbe
                    }

                    if fullName == "none" {
                        sawNone = true
                    } else if let effect = LilaEffect(sourceName: fullName) {
                        effects.insert(effect)
                    } else {
                        throw LilaSyntaxError("unknown side-effect category '\(fullName)'", at: itemPos)
                    }

                    try Spaces(includesLineBreaks: true).parse(&cursor)
                    if cursor.first == "," {
                        cursor = cursor.dropFirst()
                        try Spaces(includesLineBreaks: true).parse(&cursor)
                        if cursor.first == ")" {
                            throw LilaSyntaxError("expected side-effect category after ',' in '@sideEffects(...)'", at: cursor)
                        }
                    } else if cursor.first == ")" {
                        cursor = cursor.dropFirst()
                        break
                    } else {
                        throw LilaSyntaxError("expected ',' or ')' in '@sideEffects(...)'", at: cursor)
                    }
                }

                guard !(sawNone && !effects.isEmpty) else {
                    throw LilaSyntaxError("'none' cannot be combined with other side-effect categories", at: annPos)
                }
                sideEffects = sawNone ? .none : LilaEffectSet(effects: effects)
                rawNames.append("sideEffects")
                input = cursor

            case "lifetime":
                guard lifetime == nil else {
                    throw LilaSyntaxError("duplicate '@lifetime' annotation", at: annPos)
                }
                var cursor = afterWord
                try Spaces(includesLineBreaks: false).parse(&cursor)
                guard cursor.first == "(" else {
                    throw LilaSyntaxError("expected '(' after '@lifetime'", at: cursor)
                }
                cursor = cursor.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&cursor)
                guard cursor.first != ")" else {
                    throw LilaSyntaxError("expected lifetime parameter in '@lifetime(...)'", at: cursor)
                }
                var sources: [LilaLifetimeSource] = []
                while true {
                    try Spaces(includesLineBreaks: true).parse(&cursor)
                    var isMutable = false
                    var isCopy = false
                    if let (w, afterW) = LilaLexicon.peekWord(cursor), w == "mut" || w == "copy" {
                        var afterMod = afterW
                        let beforeSpace = afterMod.startIndex
                        if LilaLexicon.skipSpacesNonThrowing(&afterMod, includesLineBreaks: true),
                           afterMod.startIndex > beforeSpace,
                           let nextCh = afterMod.first,
                           LilaLexicon.isIdentifierStart(nextCh) {
                            if w == "mut" {
                                isMutable = true
                            } else {
                                isCopy = true
                            }
                            cursor = afterMod
                            if let (w2, afterW2) = LilaLexicon.peekWord(cursor), w2 == "mut" || w2 == "copy" {
                                var afterMod2 = afterW2
                                let beforeSpace2 = afterMod2.startIndex
                                if LilaLexicon.skipSpacesNonThrowing(&afterMod2, includesLineBreaks: true),
                                   afterMod2.startIndex > beforeSpace2,
                                   let nextCh2 = afterMod2.first,
                                   LilaLexicon.isIdentifierStart(nextCh2) {
                                    throw LilaSyntaxError("cannot combine '\(w)' and '\(w2)' on the same '@lifetime' source", at: cursor)
                                }
                            }
                        }
                    }
                    let paramName: String
                    if let (w, afterW) = LilaLexicon.peekWord(cursor), w == "self" {
                        paramName = "self"
                        cursor = afterW
                    } else {
                        paramName = try Name(role: "lifetime parameter").parse(&cursor)
                    }
                    if paramName == "immortal" {
                        if isMutable || isCopy {
                            throw LilaSyntaxError("'mut' and 'copy' cannot be combined with 'immortal' in '@lifetime(...)'", at: cursor)
                        }
                        if !sources.isEmpty {
                            throw LilaSyntaxError("'immortal' cannot be combined with other '@lifetime' sources", at: cursor)
                        }
                        sources.append(.immortal)
                    } else {
                        if sources.contains(where: { $0.isImmortal }) {
                            throw LilaSyntaxError("'immortal' cannot be combined with other '@lifetime' sources", at: cursor)
                        }
                        sources.append(LilaLifetimeSource(isMutable: isMutable, isCopy: isCopy, paramName: paramName))
                    }
                    try Spaces(includesLineBreaks: true).parse(&cursor)
                    if cursor.first == "," {
                        if sources.contains(where: { $0.isImmortal }) {
                            throw LilaSyntaxError("'immortal' cannot be combined with other '@lifetime' sources", at: cursor)
                        }
                        cursor = cursor.dropFirst()
                        try Spaces(includesLineBreaks: true).parse(&cursor)
                        if cursor.first == ")" {
                            throw LilaSyntaxError("expected lifetime parameter after ',' in '@lifetime(...)'", at: cursor)
                        }
                    } else if cursor.first == ")" {
                        cursor = cursor.dropFirst()
                        break
                    } else {
                        throw LilaSyntaxError("expected ',' or ')' in '@lifetime(...)'", at: cursor)
                    }
                }
                lifetime = sources
                rawNames.append("lifetime")
                input = cursor

            case "strictness":
                var strictProbe = annPos
                _ = try parseStrictnessAnnotation(&strictProbe)
                throw LilaCompileError.strictnessNotAllowed(
                    "'@strictness' can only be applied at the top of a file or on an inline 'module' declaration"
                )

            default:
                throw LilaSyntaxError("unknown annotation '@\(annName)'", at: annPos)
            }
        }

        if isPure, let explicit = sideEffects, !explicit.isEmpty {
            throw LilaSyntaxError("'@pure' cannot be combined with non-empty '@sideEffects(\(explicit.description))'", at: firstPos)
        }

        return LilaAnnotations(sideEffects: sideEffects, isPure: isPure, lifetime: lifetime, rawNames: rawNames)
    }
}

/// Parses concrete, generic, pointer, `Self`, and associated type projections (`T.Element`, `Box<Int>.Element`).
struct TypeAnnotation: Parser {
    static let pointerModifierWords: Set<String> = [
        "local", "single", "multiple", "sync", "const", "mut", "view", "isolated", "ptr"
    ]

    private static func isFunctionTypeAfterParen(_ input: Substring) -> Bool {
        guard input.first == "(" else { return false }
        var idx = input.index(after: input.startIndex)
        var depth = 1
        while idx < input.endIndex && depth > 0 {
            let ch = input[idx]
            if ch == "(" { depth += 1 }
            else if ch == ")" { depth -= 1 }
            idx = input.index(after: idx)
        }
        guard depth == 0 else { return false }
        var tail = input[idx...]
        _ = LilaLexicon.skipSpacesNonThrowing(&tail)
        return tail.hasPrefix("->")
    }

    private static func parsePointerModifiers(
        _ modifiers: [(word: String, pos: Substring)]
    ) throws -> LilaPointerKind {
        let canonical = "(single | multiple | sync) (const | mut) ptr T"
        let words = modifiers.map(\.word)
        if words.first == "local" {
            throw LilaSyntaxError(
                "'local ... ptr' syntax has been replaced by 'view T' and 'mut T'",
                at: modifiers[0].pos
            )
        }
        guard modifiers.last?.word == "ptr" else {
            throw LilaSyntaxError(
                "invalid pointer modifier sequence '\(words.joined(separator: " "))'; expected \(canonical)",
                at: modifiers[0].pos
            )
        }
        let prefix = words.dropLast()
        if prefix == ["isolated"] {
            return .isolated
        }
        if prefix.contains("isolated") {
            throw LilaSyntaxError(
                "'isolated ptr' does not take extra modifiers; write 'isolated ptr T'",
                at: modifiers[0].pos
            )
        }
        guard prefix.count == 2 else {
            throw LilaSyntaxError(
                "pointer type '\(words.joined(separator: " "))' must specify both aliasing ('single', 'multiple', or 'sync') and mutability ('const' or 'mut'): \(canonical)",
                at: modifiers[0].pos
            )
        }
        let aliasing = prefix[0]
        let mutability = prefix[1]
        guard mutability == "const" || mutability == "mut" else {
            throw LilaSyntaxError(
                "expected 'const' or 'mut' before 'ptr' in '\(words.joined(separator: " "))'; expected \(canonical)",
                at: modifiers[1].pos
            )
        }
        let isMut = (mutability == "mut")
        switch aliasing {
        case "single":
            return .single(isMutable: isMut)
        case "multiple":
            return .multiple(isMutable: isMut)
        case "sync":
            return .sync(isMutable: isMut)
        default:
            throw LilaSyntaxError(
                "invalid pointer aliasing modifier '\(aliasing)'; expected 'single', 'multiple', or 'sync'",
                at: modifiers[0].pos
            )
        }
    }

    func parse(_ input: inout Substring) throws -> LilaType {
        if input.first == "@" {
            let annotations = try AnnotationListParser(allowNewlinesBetween: false).parse(&input)
            try Spaces(includesLineBreaks: false).parse(&input)
            if input.first == "(" {
                return try parseFunctionType(&input, annotations: annotations)
            }
            if let (word, afterWord) = LilaLexicon.peekWord(input), word == "Invocation" {
                let invPos = input
                input = afterWord
                var probe = input
                try Spaces(includesLineBreaks: false).parse(&probe)
                guard probe.first == "<" else {
                    throw LilaSyntaxError("'Invocation' requires a type argument, e.g. 'Invocation<R>'", at: invPos)
                }
                let args = try TypeArgListParser().parse(&probe)
                guard args.count == 1 else {
                    throw LilaSyntaxError("'Invocation' expects exactly 1 type argument, found \(args.count)", at: invPos)
                }
                input = probe
                return .invocation(
                    returnType: args[0],
                    effects: annotations.effectiveEffects(default: .none),
                    isPure: annotations.isPure
                )
            }
            throw LilaSyntaxError("annotations in types can only be applied to function types '(...) -> R' or 'Invocation<R>'", at: input)
        }
        if input.first == "(" {
            return try parseFunctionType(&input, annotations: .empty)
        }
        if let (firstWord, afterFirst) = LilaLexicon.peekWord(input), Self.pointerModifierWords.contains(String(firstWord)) {
            if firstWord == "view" || firstWord == "mut" {
                var afterBorrow = afterFirst
                let beforeSpace = afterBorrow.startIndex
                if LilaLexicon.skipSpacesNonThrowing(&afterBorrow),
                   afterBorrow.startIndex > beforeSpace,
                   let nextCh = afterBorrow.first,
                   LilaLexicon.isIdentifierStart(nextCh) || nextCh == "(" || nextCh == "@" {
                    if firstWord == "mut", let (secondWord, _) = LilaLexicon.peekWord(afterBorrow), secondWord == "ptr" {
                        throw LilaSyntaxError(
                            "'mut ptr' is not allowed; specify aliasing and mutability, e.g. 'single mut ptr T' or 'sync mut ptr T' (or 'mut T' for a mutable borrow)",
                            at: input
                        )
                    }
                    let isMut = (firstWord == "mut")
                    input = afterBorrow
                    if input.first == "(" {
                        if Self.isFunctionTypeAfterParen(input) {
                            if isMut {
                                throw LilaSyntaxError(
                                    "'mut' cannot be applied to a local closure type; use 'view (...) -> R'",
                                    at: input
                                )
                            }
                            let fnType = try parseFunctionType(&input, annotations: .empty)
                            return .pointer(.local(isMutable: false), fnType)
                        }
                        input = input.dropFirst()
                        try Spaces(includesLineBreaks: true).parse(&input)
                        let inner = try TypeAnnotation().parse(&input)
                        try Spaces(includesLineBreaks: true).parse(&input)
                        try Symbol(")").parse(&input)
                        return .pointer(.local(isMutable: isMut), inner)
                    }
                    let pointee = try TypeAnnotation().parse(&input)
                    return .pointer(.local(isMutable: isMut), pointee)
                }
            }

            var scan = input
            var modifiers: [(word: String, pos: Substring)] = []
            while let (w, afterW) = LilaLexicon.peekWord(scan), Self.pointerModifierWords.contains(String(w)) {
                var nextProbe = afterW
                let beforeSpace = nextProbe.startIndex
                if !LilaLexicon.skipSpacesNonThrowing(&nextProbe) || nextProbe.startIndex == beforeSpace {
                    break
                }
                guard let nextCh = nextProbe.first,
                      LilaLexicon.isIdentifierStart(nextCh) || nextCh == "(" || nextCh == "@" else {
                    break
                }
                modifiers.append((String(w), scan))
                scan = nextProbe
                if w == "ptr" {
                    break
                }
            }
            if modifiers.count == 1 && modifiers[0].word == "local" {
                input = scan
                let inner = try TypeAnnotation().parse(&input)
                return .localComposite(inner)
            }
            if !modifiers.isEmpty {
                input = scan
                let kind = try Self.parsePointerModifiers(modifiers)
                let pointee = try TypeAnnotation().parse(&input)
                return .pointer(kind, pointee)
            }
        }
        let basePos = input
        let baseName = try Name(role: "type name").parse(&input)
        var current = LilaType(name: baseName)

        var hasSeenGenericArgs = false
        var probe = input
        try Spaces(includesLineBreaks: false).parse(&probe)
        if baseName == "Invocation" || baseName == "LiThreadHandle" {
            guard probe.first == "<" else {
                throw LilaSyntaxError("'\(baseName)' requires a type argument, e.g. '\(baseName)<R>'", at: basePos)
            }
            let args = try TypeArgListParser().parse(&probe)
            guard args.count == 1 else {
                throw LilaSyntaxError("'\(baseName)' expects exactly 1 type argument, found \(args.count)", at: basePos)
            }
            input = probe
            current = (baseName == "Invocation")
                ? .invocation(returnType: args[0], effects: .none, isPure: false)
                : .threadHandle(returnType: args[0])
            hasSeenGenericArgs = true
        } else if probe.first == "<" {
            if baseName == "Self" {
                throw LilaSyntaxError("'Self' cannot take generic type arguments", at: basePos)
            }
            let args = try TypeArgListParser().parse(&probe)
            input = probe
            current = .generic(name: baseName, args: args)
            hasSeenGenericArgs = true
        }

        func dottedCustomChain(_ type: LilaType) -> [String]? {
            switch type {
            case .custom(let n):
                return [n]
            case .associated(let base, let member):
                guard let prefix = dottedCustomChain(base) else { return nil }
                return prefix + [member]
            default:
                return nil
            }
        }

        while true {
            var dotProbe = input
            try Spaces(includesLineBreaks: false).parse(&dotProbe)
            guard dotProbe.first == "." && !dotProbe.hasPrefix("..") else {
                break
            }
            dotProbe = dotProbe.dropFirst()
            try Spaces(includesLineBreaks: false).parse(&dotProbe)
            let member = try Name(role: "associated type name").parse(&dotProbe)
            if !hasSeenGenericArgs, let chain = dottedCustomChain(current) {
                var angleProbe = dotProbe
                try Spaces(includesLineBreaks: false).parse(&angleProbe)
                if angleProbe.first == "<" {
                    let args = try TypeArgListParser().parse(&angleProbe)
                    input = angleProbe
                    current = .generic(name: (chain + [member]).joined(separator: "."), args: args)
                    hasSeenGenericArgs = true
                    continue
                }
            }
            input = dotProbe
            current = .associated(base: current, member: member)
        }

        return current
    }
}

extension TypeAnnotation {
    /// `(T1, T2) -> R` — right-associative, so `() -> () -> Int` is a function returning a function.
    func parseFunctionType(_ input: inout Substring, annotations: LilaAnnotations = .empty) throws -> LilaType {
        let start = input
        input = input.dropFirst()
        var params: [LilaType] = []
        try Spaces(includesLineBreaks: true).parse(&input)
        if input.first == ")" {
            input = input.dropFirst()
        } else {
            while true {
                try Spaces(includesLineBreaks: true).parse(&input)
                params.append(try TypeAnnotation().parse(&input))
                try Spaces(includesLineBreaks: true).parse(&input)
                if input.first == "," {
                    input = input.dropFirst()
                } else if input.first == ")" {
                    input = input.dropFirst()
                    break
                } else {
                    throw LilaSyntaxError("expected ',' or ')' in function type", at: input)
                }
            }
        }
        try Spaces(includesLineBreaks: false).parse(&input)
        guard input.hasPrefix("->") else {
            throw LilaSyntaxError("expected '->' in function type", at: start)
        }
        input = input.dropFirst(2)
        try Spaces(includesLineBreaks: false).parse(&input)
        let returnType = try TypeAnnotation().parse(&input)
        return .function(
            params: params,
            returnType: returnType,
            effects: annotations.effectiveEffects(default: .none),
            isPure: annotations.isPure
        )
    }
}

/// Parses an operator token used in `operator <op>(...)` declarations.
struct OperatorSymbolParser: Parser {
    private static let symbols: [LilaOperatorSymbol] = [
        .concat,
        .equal,
        .notEqual,
        .lessThanOrEqual,
        .greaterThanOrEqual,
        .add,
        .subtract,
        .multiply,
        .divide,
        .lessThan,
        .greaterThan,
        .intDivide,
        .intModulo,
        .bitAnd,
        .bitXor,
        .bitOr,
        .bitNot,
        .shl,
        .shr,
        .not,
    ]

    func parse(_ input: inout Substring) throws -> LilaOperatorSymbol {
        try Spaces().parse(&input)
        if input.hasPrefix("!") && !input.hasPrefix("!=") {
            throw LilaSyntaxError("operator '!' is not supported in LILA; use 'operator not'", at: input)
        }
        for sym in Self.symbols where input.hasPrefix(sym.rawValue) {
            if sym == .divide && (input.hasPrefix("//") || input.hasPrefix("/*")) {
                continue
            }
            let after = input.dropFirst(sym.rawValue.count)
            if sym.rawValue.first.map(LilaLexicon.isIdentifierStart) == true {
                if let next = after.first, LilaLexicon.isIdentifierContinue(next) {
                    continue
                }
            }
            input = after
            return sym
        }
        throw LilaSyntaxError(
            "expected operator symbol ('+', '-', '*', '/', 'div', 'mod', '++', '==', '!=', '<', '<=', '>', '>=', 'not', 'bitAnd', 'bitOr', 'bitXor', 'bitNot', 'shl', 'shr')",
            at: input
        )
    }
}

/// Decimal, binary (`0b`), octal (`0o`), hexadecimal (`0x`) integer or floating-point literal
/// with optional interior underscore separators (range checking happens during type checking).
struct NumericLiteral: Parser {
    private static func scanDigits(
        in rest: Substring,
        isValidDigit: (Character) -> Bool,
        invalidMessage: String,
        startInput: Substring
    ) throws -> (digits: Substring, after: Substring) {
        guard let first = rest.first, isValidDigit(first) else {
            throw LilaSyntaxError(invalidMessage, at: startInput)
        }
        let scanned = rest.prefix(while: { isValidDigit($0) || $0 == "_" })
        if scanned.last == "_" {
            throw LilaSyntaxError(invalidMessage, at: startInput)
        }
        return (scanned, rest[scanned.endIndex...])
    }

    func parse(_ input: inout Substring) throws -> LilaExpr {
        let startInput = input
        var rest = input
        var isNegative = false
        if rest.first == "-" {
            isNegative = true
            rest = rest.dropFirst()
        }
        let sign = isNegative ? "-" : ""

        if rest.hasPrefix("0b") || rest.hasPrefix("0B") {
            let prefix = rest.prefix(2)
            let afterPrefix = rest.dropFirst(2)
            let (digits, afterInt) = try Self.scanDigits(
                in: afterPrefix,
                isValidDigit: LilaLexicon.isBinaryDigit,
                invalidMessage: "invalid binary integer literal",
                startInput: startInput
            )
            if let next = afterInt.first, LilaLexicon.isIdentifierContinue(next) {
                throw LilaSyntaxError("invalid binary integer literal", at: startInput)
            }
            input = afterInt
            return .intLiteral(sign + String(prefix) + String(digits))
        }

        if rest.hasPrefix("0o") || rest.hasPrefix("0O") {
            let prefix = rest.prefix(2)
            let afterPrefix = rest.dropFirst(2)
            let (digits, afterInt) = try Self.scanDigits(
                in: afterPrefix,
                isValidDigit: LilaLexicon.isOctalDigit,
                invalidMessage: "invalid octal integer literal",
                startInput: startInput
            )
            if let next = afterInt.first, LilaLexicon.isIdentifierContinue(next) {
                throw LilaSyntaxError("invalid octal integer literal", at: startInput)
            }
            input = afterInt
            return .intLiteral(sign + String(prefix) + String(digits))
        }

        if rest.hasPrefix("0x") || rest.hasPrefix("0X") {
            let prefix = rest.prefix(2)
            let afterPrefix = rest.dropFirst(2)
            let (digits, afterInt) = try Self.scanDigits(
                in: afterPrefix,
                isValidDigit: LilaLexicon.isHexDigit,
                invalidMessage: "invalid hexadecimal integer literal",
                startInput: startInput
            )
            if let next = afterInt.first, LilaLexicon.isIdentifierContinue(next) {
                throw LilaSyntaxError("invalid hexadecimal integer literal", at: startInput)
            }
            input = afterInt
            return .intLiteral(sign + String(prefix) + String(digits))
        }

        guard let firstDigit = rest.first, LilaLexicon.isDigit(firstDigit) else {
            throw LilaSyntaxError("expected numeric literal", at: startInput)
        }
        let (intDigits, afterInt) = try Self.scanDigits(
            in: rest,
            isValidDigit: LilaLexicon.isDigit,
            invalidMessage: "invalid integer literal",
            startInput: startInput
        )

        // Check for floating-point fractional part, avoiding `..` range operator (`1..5`).
        if afterInt.first == "." && !afterInt.hasPrefix("..") {
            let afterDot = afterInt.dropFirst()
            if let nextAfterDot = afterDot.first, LilaLexicon.isDigit(nextAfterDot) {
                let (fracDigits, afterFrac) = try Self.scanDigits(
                    in: afterDot,
                    isValidDigit: LilaLexicon.isDigit,
                    invalidMessage: "invalid floating-point literal",
                    startInput: startInput
                )
                var cursor = afterFrac

                var exponentPart = ""
                if let expChar = cursor.first, expChar == "e" || expChar == "E" {
                    var expCursor = cursor.dropFirst()
                    var expSign = ""
                    if let signChar = expCursor.first, signChar == "+" || signChar == "-" {
                        expSign = String(signChar)
                        expCursor = expCursor.dropFirst()
                    }
                    let (expDigits, afterExp) = try Self.scanDigits(
                        in: expCursor,
                        isValidDigit: LilaLexicon.isDigit,
                        invalidMessage: "invalid floating-point literal",
                        startInput: startInput
                    )
                    exponentPart = "\(expChar)\(expSign)\(expDigits)"
                    cursor = afterExp
                }

                if let trailing = cursor.first, LilaLexicon.isIdentifierContinue(trailing) {
                    throw LilaSyntaxError("invalid floating-point literal", at: startInput)
                }

                input = cursor
                return .floatLiteral("\(sign)\(intDigits).\(fracDigits)\(exponentPart)")
            }
        }

        if let next = afterInt.first, LilaLexicon.isIdentifierContinue(next) {
            throw LilaSyntaxError("invalid integer literal", at: startInput)
        }
        input = afterInt
        return .intLiteral(sign + String(intDigits))
    }
}

/// Double-quoted string with escapes `\n \t \r \0 \\ \"`.
struct StringLiteral: Parser {
    func parse(_ input: inout Substring) throws -> String {
        guard input.first == "\"" else {
            throw LilaSyntaxError("expected string literal", at: input)
        }
        var rest = input.dropFirst()
        var value = ""
        while let c = rest.first {
            if c == "\"" {
                input = rest.dropFirst()
                return value
            }
            if c.isNewline {
                throw LilaSyntaxError("unterminated string literal (strings cannot contain raw line breaks)", at: input)
            }
            if c == "\\" {
                rest = rest.dropFirst()
                guard let escaped = rest.first else { break }
                switch escaped {
                case "n": value.append("\n")
                case "t": value.append("\t")
                case "r": value.append("\r")
                case "0": value.append("\0")
                case "\\": value.append("\\")
                case "\"": value.append("\"")
                default:
                    throw LilaSyntaxError("unknown escape sequence '\\\(escaped)'", at: rest)
                }
                rest = rest.dropFirst()
            } else {
                value.append(c)
                rest = rest.dropFirst()
            }
        }
        throw LilaSyntaxError("unterminated string literal", at: input)
    }
}

// MARK: - Typespecs & Generics Parsers

/// `[Module.]Name [<TypeArgs>]`
struct TypespecRefParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaTypespecRef {
        try Spaces().parse(&input)
        var segments = [try Name(role: "typespec name").parse(&input)]
        while true {
            var dotProbe = input
            try Spaces(includesLineBreaks: false).parse(&dotProbe)
            if dotProbe.first == "." && !dotProbe.hasPrefix("..") {
                dotProbe = dotProbe.dropFirst()
                try Spaces(includesLineBreaks: false).parse(&dotProbe)
                segments.append(try Name(role: "typespec name").parse(&dotProbe))
                input = dotProbe
            } else {
                break
            }
        }
        let name = segments.joined(separator: ".")
        var typeArgs: [LilaType] = []
        var probe = input
        try Spaces(includesLineBreaks: false).parse(&probe)
        if probe.first == "<" {
            typeArgs = try TypeArgListParser().parse(&probe)
            input = probe
        }
        return LilaTypespecRef(name: name, typeArgs: typeArgs)
    }
}

/// `implements Spec1, Spec2<T>`
struct ConformanceListParser: Parser {
    func parse(_ input: inout Substring) throws -> [LilaTypespecRef] {
        try Spaces().parse(&input)
        try Keyword("implements").parse(&input)
        var refs: [LilaTypespecRef] = []
        while true {
            try Spaces().parse(&input)
            let ref = try TypespecRefParser().parse(&input)
            refs.append(ref)
            var commaProbe = input
            try Spaces(includesLineBreaks: false).parse(&commaProbe)
            if commaProbe.first == "," {
                commaProbe = commaProbe.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&commaProbe)
                input = commaProbe
            } else {
                break
            }
        }
        return refs
    }
}

/// `<T, U: Number, V: Container<T> & Iterable, comptime N: Int, comptime cmp: (T, T) -> Bool>`
///
/// Type parameters must precede compile-time parameters. Compile-time parameters always
/// carry a type annotation and never a typespec constraint.
struct GenericParamListParser: Parser {
    var allowComptime = true
    var allowConstraints = true

    func parse(_ input: inout Substring) throws -> [LilaTypeParam] {
        try Spaces(includesLineBreaks: false).parse(&input)
        try Symbol("<").parse(&input)
        try Spaces(includesLineBreaks: true).parse(&input)
        if input.first == ">" {
            throw LilaSyntaxError("generic parameter list cannot be empty", at: input)
        }
        var params: [LilaTypeParam] = []
        var seen = Set<String>()
        var sawComptime = false
        while true {
            try Spaces(includesLineBreaks: true).parse(&input)

            var isComptime = false
            if let (word, rest) = LilaLexicon.peekWord(input), word == "comptime" {
                guard allowComptime else {
                    throw LilaSyntaxError("compile-time parameters are not allowed in this declaration", at: input)
                }
                isComptime = true
                input = rest
                try Spaces(includesLineBreaks: true).parse(&input)
                sawComptime = true
            } else if sawComptime {
                throw LilaSyntaxError("type parameters must come before compile-time parameters", at: input)
            }

            let namePos = input
            let name = try Name(
                role: isComptime ? "compile-time parameter name" : "type parameter name",
                disallowContextualTypeKeywords: !isComptime
            ).parse(&input)
            guard !seen.contains(name) else {
                throw LilaSyntaxError("duplicate type parameter '\(name)'", at: namePos)
            }
            seen.insert(name)

            try Spaces(includesLineBreaks: true).parse(&input)
            if isComptime {
                guard input.first == ":", !input.hasPrefix(":=") else {
                    throw LilaSyntaxError("compile-time parameter '\(name)' requires a type annotation (':' Type)", at: input)
                }
                input = input.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&input)
                let declared = try TypeAnnotation().parse(&input)
                try Spaces(includesLineBreaks: true).parse(&input)
                params.append(.comptime(name: name, type: declared))
            } else {
                var constraint: LilaTypespecExpr? = nil
                if input.first == ":" {
                    if input.hasPrefix(":=") {
                        throw LilaSyntaxError("expected ':' constraint, not ':='", at: input)
                    }
                    guard allowConstraints else {
                        throw LilaSyntaxError("constraints are not supported on alias parameters; constrain the aliased type instead", at: input)
                    }
                    input = input.dropFirst()
                    try Spaces(includesLineBreaks: true).parse(&input)
                    constraint = try TypespecExprParser(multiline: true).parse(&input)
                    try Spaces(includesLineBreaks: true).parse(&input)
                }
                params.append(LilaTypeParam(name: name, constraint: constraint))
            }

            if input.first == "," {
                input = input.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&input)
                if input.first == ">" {
                    throw LilaSyntaxError("unexpected trailing ',' in generic parameter list", at: input)
                }
            } else if input.first == ">" {
                input = input.dropFirst()
                break
            } else {
                throw LilaSyntaxError("expected ',' or '>' in generic parameter list", at: input)
            }
        }
        return params
    }
}

/// Parses `object { ... }` behavioral typespec body requirements.
struct TypespecBodyParser: Parser {
    func parse(_ input: inout Substring) throws -> [LilaTypespecMember] {
        try Spaces().parse(&input)
        try Keyword("object").parse(&input)
        try BlockOpen().parse(&input)

        var members: [LilaTypespecMember] = []
        var seenNames = Set<String>()
        var seenOperators = Set<ParserOperatorKey>()

        _ = try StatementSeparators().parse(&input)
        while !isAtBlockClose(input) {
            try Spaces().parse(&input)
            var memberAnnotations = LilaAnnotations.empty
            if input.first == "@" {
                memberAnnotations = try AnnotationListParser(allowNewlinesBetween: true).parse(&input)
                try Spaces().parse(&input)
            }

            if let (firstWord, rest) = LilaLexicon.peekWord(input),
               firstWord == "public" || firstWord == "private" || firstWord == "fileprivate" || firstWord == "isolated" {
                if firstWord == "private" {
                    throw LilaSyntaxError("typespec requirements cannot be marked 'private'", at: input)
                }
                if firstWord == "fileprivate" {
                    throw LilaSyntaxError("typespec requirements cannot be marked 'fileprivate'", at: input)
                }
                if firstWord == "isolated" {
                    throw LilaSyntaxError("typespec requirements cannot be marked 'isolated'", at: input)
                }
                input = rest
                try Spaces().parse(&input)
            }

            guard let memberFirst = input.first, LilaLexicon.isIdentifierStart(memberFirst) else {
                throw LilaSyntaxError(
                    "expected typespec requirement ('type', 'let', 'var', 'fn', 'mutating fn', or 'operator')",
                    at: input
                )
            }
            var kwProbe = input
            let kw = try Word().parse(&kwProbe)

            switch kw {
            case "type":
                if !memberAnnotations.isEmpty {
                    throw LilaSyntaxError("annotations cannot be applied to associated type requirements", at: input)
                }
                input = kwProbe
                try Spaces().parse(&input)
                let pos = input
                let assocName = try Name(role: "associated type name", disallowContextualTypeKeywords: true).parse(&input)
                guard !seenNames.contains(assocName) else {
                    throw LilaSyntaxError("duplicate requirement '\(assocName)' in typespec", at: pos)
                }
                seenNames.insert(assocName)

                var constraint: LilaTypespecExpr? = nil
                var colonProbe = input
                try Spaces(includesLineBreaks: false).parse(&colonProbe)
                if colonProbe.first == ":" && !colonProbe.hasPrefix(":=") {
                    colonProbe = colonProbe.dropFirst()
                    try Spaces(includesLineBreaks: false).parse(&colonProbe)
                    constraint = try TypespecExprParser(multiline: false).parse(&colonProbe)
                    input = colonProbe
                }
                members.append(.associatedType(name: assocName, constraint: constraint))

            case "let", "var":
                if !memberAnnotations.isEmpty {
                    throw LilaSyntaxError("annotations cannot be applied to field requirements", at: input)
                }
                let isMutable = (kw == "var")
                input = kwProbe
                try Spaces().parse(&input)
                let pos = input
                let fieldName = try Name(role: "field name").parse(&input)
                guard !seenNames.contains(fieldName) else {
                    throw LilaSyntaxError("duplicate requirement '\(fieldName)' in typespec", at: pos)
                }
                seenNames.insert(fieldName)
                try Spaces().parse(&input)
                try Symbol(":").parse(&input)
                try Spaces().parse(&input)
                let fieldType = try TypeAnnotation().parse(&input)

                var defaultProbe = input
                try Spaces(includesLineBreaks: false).parse(&defaultProbe)
                if defaultProbe.hasPrefix(":=") {
                    throw LilaSyntaxError("typespec field requirement cannot have a default value", at: defaultProbe)
                }
                members.append(.field(isMutable: isMutable, name: fieldName, type: fieldType))

            case "mutating", "fn":
                var isMutating = false
                if kw == "mutating" {
                    isMutating = true
                    input = kwProbe
                    try Spaces().parse(&input)
                    if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "operator" {
                        throw LilaSyntaxError("'operator' cannot be marked 'mutating'", at: input)
                    }
                    try Keyword("fn").parse(&input)
                } else {
                    input = kwProbe
                }
                try Spaces().parse(&input)
                let pos = input
                if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "init" {
                    throw LilaSyntaxError("'init' cannot be declared in a typespec", at: pos)
                }
                let methodName = try Name(role: "method name").parse(&input)
                guard !seenNames.contains(methodName) else {
                    throw LilaSyntaxError("duplicate requirement '\(methodName)' in typespec", at: pos)
                }
                seenNames.insert(methodName)
                let params = try ParamListParser().parse(&input)
                let returnType = try parseOptionalReturnType(&input)
                var bodyProbe = input
                try Spaces(includesLineBreaks: false).parse(&bodyProbe)
                if bodyProbe.first == LilaLexicon.blockOpen {
                    throw LilaSyntaxError("typespec method requirement cannot have a body", at: bodyProbe)
                }
                members.append(.method(
                    annotations: memberAnnotations,
                    isMutating: isMutating,
                    name: methodName,
                    params: params,
                    returnType: returnType
                ))

            case "operator":
                input = kwProbe
                let opPos = input
                let op = try OperatorSymbolParser().parse(&input)
                let params = try ParamListParser().parse(&input)
                try validateOperatorSignature(op: op, paramCount: params.count, at: opPos)
                let key = ParserOperatorKey(op: op, arity: params.count)
                guard !seenOperators.contains(key) else {
                    throw LilaSyntaxError("duplicate operator requirement '\(op.rawValue)' in typespec", at: opPos)
                }
                seenOperators.insert(key)

                let returnType = try parseRequiredOperatorReturnType(
                    &input,
                    missingArrowMessage: "expected '->' and return type in operator requirement"
                )

                var bodyProbe = input
                try Spaces(includesLineBreaks: false).parse(&bodyProbe)
                if bodyProbe.first == LilaLexicon.blockOpen {
                    throw LilaSyntaxError("typespec operator requirement cannot have a body", at: bodyProbe)
                }
                members.append(.operatorReq(
                    annotations: memberAnnotations,
                    op: op,
                    params: params,
                    returnType: returnType
                ))

            default:
                throw LilaSyntaxError(
                    "expected typespec requirement ('type', 'let', 'var', 'fn', 'mutating fn', or 'operator'), found '\(kw)'",
                    at: input
                )
            }

            let separators = try StatementSeparators().parse(&input)
            if isAtBlockClose(input) { break }
            guard separators > 0 else {
                throw LilaSyntaxError("expected end of typespec requirement (newline or ';')", at: input)
            }
        }

        try BlockClose().parse(&input)
        return members
    }
}

private func validateOperatorSignature(op: LilaOperatorSymbol, paramCount: Int, at pos: Substring) throws {
    switch paramCount {
    case 1:
        guard op.allowsUnary else {
            throw LilaSyntaxError("operator '\(op.rawValue)' cannot be declared as unary (expected 2 parameters)", at: pos)
        }
    case 2:
        guard op.allowsBinary else {
            throw LilaSyntaxError("operator '\(op.rawValue)' cannot be declared as binary (expected 1 parameter)", at: pos)
        }
    default:
        throw LilaSyntaxError("operator '\(op.rawValue)' must take 1 (unary) or 2 (binary) parameters", at: pos)
    }
}

/// Parses typespec expressions: union (`|`) < intersection (`&`) < primary (`(...)`, `object { ... }`, `Name [<...>]`).
struct TypespecExprParser: Parser {
    var multiline = false

    func parse(_ input: inout Substring) throws -> LilaTypespecExpr {
        try parseUnion(&input)
    }

    private func parseUnion(_ input: inout Substring) throws -> LilaTypespecExpr {
        var lhs = try parseIntersection(&input)
        while true {
            var probe = input
            try Spaces(includesLineBreaks: multiline).parse(&probe)
            if probe.hasPrefix("||") {
                throw LilaSyntaxError("use '|' for typespec union, not '||'", at: probe)
            }
            guard probe.first == "|" else {
                return lhs
            }
            probe = probe.dropFirst()
            try Spaces(includesLineBreaks: true).parse(&probe)
            let rhs = try parseIntersection(&probe)
            input = probe
            lhs = .union(lhs, rhs)
        }
    }

    private func parseIntersection(_ input: inout Substring) throws -> LilaTypespecExpr {
        var lhs = try parsePrimary(&input)
        while true {
            var probe = input
            try Spaces(includesLineBreaks: multiline).parse(&probe)
            if probe.hasPrefix("&&") {
                throw LilaSyntaxError("use '&' for typespec intersection, not '&&'", at: probe)
            }
            guard probe.first == "&" else {
                return lhs
            }
            probe = probe.dropFirst()
            try Spaces(includesLineBreaks: true).parse(&probe)
            let rhs = try parsePrimary(&probe)
            input = probe
            lhs = .intersection(lhs, rhs)
        }
    }

    private func parsePrimary(_ input: inout Substring) throws -> LilaTypespecExpr {
        try Spaces(includesLineBreaks: multiline).parse(&input)
        if input.first == "(" {
            input = input.dropFirst()
            let inner = try TypespecExprParser(multiline: true).parse(&input)
            try Spaces(includesLineBreaks: true).parse(&input)
            try Symbol(")").parse(&input)
            return inner
        }
        if let (word, _) = LilaLexicon.peekWord(input), word == "object" {
            let members = try TypespecBodyParser().parse(&input)
            return .behavioral(members: members)
        }
        let ref = try TypespecRefParser().parse(&input)
        return .named(name: ref.name, typeArgs: ref.typeArgs)
    }
}

// MARK: - Expressions

private func parseCapturePath(_ input: inout Substring) throws -> [String] {
    var segments: [String] = []
    if let (w, afterW) = LilaLexicon.peekWord(input), w == "self" {
        segments.append("self")
        input = afterW
    } else {
        segments.append(try Name(role: "captured variable").parse(&input))
    }
    while true {
        var probe = input
        try Spaces(includesLineBreaks: false).parse(&probe)
        if probe.first == "." && !probe.hasPrefix("..") {
            probe = probe.dropFirst()
            try Spaces(includesLineBreaks: false).parse(&probe)
            segments.append(try Name(role: "captured member").parse(&probe))
            input = probe
        } else {
            break
        }
    }
    return segments
}

/// `[x, take p, alias := obj.field]` explicit closure capture list.
struct CaptureListParser: Parser {
    func parse(_ input: inout Substring) throws -> [LilaCaptureSpec] {
        try Spaces(includesLineBreaks: true).parse(&input)
        try Symbol("[").parse(&input)
        try Spaces(includesLineBreaks: true).parse(&input)
        if input.first == "]" {
            throw LilaSyntaxError("empty capture list '[]' is not allowed; omit '[]' for non-capturing closures", at: input)
        }
        var captures: [LilaCaptureSpec] = []
        while true {
            try Spaces(includesLineBreaks: true).parse(&input)
            if input.first == "]" {
                input = input.dropFirst()
                break
            }
            if let (word, afterWord) = LilaLexicon.peekWord(input), word == "take" {
                var afterTake = afterWord
                let beforeSpace = afterTake.startIndex
                if LilaLexicon.skipSpacesNonThrowing(&afterTake, includesLineBreaks: true),
                   afterTake.startIndex > beforeSpace,
                   let nextCh = afterTake.first,
                   LilaLexicon.isIdentifierStart(nextCh) {
                    input = afterTake
                    let path = try parseCapturePath(&input)
                    if path.count > 1 || path[0] == "self" {
                        throw LilaCompileError.pointerError(
                            "'take' in capture list can only move a bare variable, not '\(path.joined(separator: "."))'"
                        )
                    }
                    captures.append(.moveVar(path[0]))
                } else {
                    var aliasProbe = input
                    let aliasName = try Name(role: "capture alias").parse(&aliasProbe)
                    var afterAlias = aliasProbe
                    try Spaces(includesLineBreaks: false).parse(&afterAlias)
                    if afterAlias.hasPrefix(":=") {
                        input = afterAlias.dropFirst(2)
                        try Spaces(includesLineBreaks: true).parse(&input)
                        let path = try parseCapturePath(&input)
                        captures.append(.aliasPath(alias: aliasName, path: path))
                    } else {
                        let path = try parseCapturePath(&input)
                        captures.append(.copyPath(path))
                    }
                }
            } else {
                var aliasProbe = input
                if let aliasName = try? Name(role: "capture alias").parse(&aliasProbe) {
                    var afterAlias = aliasProbe
                    try Spaces(includesLineBreaks: false).parse(&afterAlias)
                    if afterAlias.hasPrefix(":=") {
                        input = afterAlias.dropFirst(2)
                        try Spaces(includesLineBreaks: true).parse(&input)
                        let path = try parseCapturePath(&input)
                        captures.append(.aliasPath(alias: aliasName, path: path))
                    } else {
                        let path = try parseCapturePath(&input)
                        captures.append(.copyPath(path))
                    }
                } else {
                    let path = try parseCapturePath(&input)
                    captures.append(.copyPath(path))
                }
            }
            try Spaces(includesLineBreaks: true).parse(&input)
            if input.first == "," {
                input = input.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&input)
                if input.first == "]" {
                    input = input.dropFirst()
                    break
                }
            } else if input.first == "]" {
                input = input.dropFirst()
                break
            } else {
                throw LilaSyntaxError("expected ',' or ']' in capture list", at: input)
            }
        }
        return captures
    }
}

private func parseClosureExpr(
    annotations: LilaAnnotations,
    multiline: Bool,
    input: inout Substring
) throws -> LilaExpr {
    try Spaces(includesLineBreaks: multiline).parse(&input)
    var captures: [LilaCaptureSpec] = []
    if input.first == "[" {
        captures = try CaptureListParser().parse(&input)
    }
    let params = try ParamListParser(allowInferredTypes: true).parse(&input)
    let (retType, hasExplicitRet) = try parseOptionalReturnTypeWithFlag(&input, defaultInferred: true)
    var bodyProbe = input
    try Spaces(includesLineBreaks: multiline).parse(&bodyProbe)
    if bodyProbe.first == "=" && !bodyProbe.hasPrefix("==") {
        input = bodyProbe.dropFirst()
        try Spaces(includesLineBreaks: true).parse(&input)
        let bodyExpr = try ExpressionParser(multiline: multiline).parse(&input)
        return .closureExpr(
            annotations: annotations,
            captures: captures,
            params: params,
            returnType: hasExplicitRet ? retType : nil,
            isSingleExprBody: true,
            body: [.returnStmt(bodyExpr)]
        )
    }
    input = bodyProbe
    let body = try BlockParser().parse(&input)
    return .closureExpr(
        annotations: annotations,
        captures: captures,
        params: params,
        returnType: hasExplicitRet ? retType : nil,
        isSingleExprBody: false,
        body: body
    )
}

/// Primary atomic expressions: literals, variables, and parenthesized expressions.
struct AtomicParser: Parser {
    var multiline = false

    func parse(_ input: inout Substring) throws -> LilaExpr {
        try Spaces(includesLineBreaks: multiline).parse(&input)
        guard let first = input.first else {
            throw LilaSyntaxError("expected expression, found end of input", at: input)
        }

        if first == "(" {
            input = input.dropFirst()
            let inner = try ExpressionParser(multiline: true).parse(&input)
            try Spaces(includesLineBreaks: true).parse(&input)
            try Symbol(")").parse(&input)
            return inner
        }
        if first == "[" {
            input = input.dropFirst()
            try Spaces(includesLineBreaks: true).parse(&input)
            var elements: [LilaExpr] = []
            if input.first == "]" {
                input = input.dropFirst()
                return .arrayLiteral(elements)
            }
            while true {
                let elem = try ExpressionParser(multiline: true).parse(&input)
                elements.append(elem)
                try Spaces(includesLineBreaks: true).parse(&input)
                if input.first == "," {
                    input = input.dropFirst()
                    try Spaces(includesLineBreaks: true).parse(&input)
                    if input.first == "]" {
                        input = input.dropFirst()
                        break
                    }
                } else if input.first == "]" {
                    input = input.dropFirst()
                    break
                } else {
                    throw LilaSyntaxError("expected ',' or ']' in array literal", at: input)
                }
            }
            return .arrayLiteral(elements)
        }
        if first == "@" {
            if LilaLexicon.peekWord(input.dropFirst())?.word == "strictness" {
                throw LilaCompileError.strictnessNotAllowed("'@strictness' cannot be used as an expression")
            }
            let annotations = try AnnotationListParser(allowNewlinesBetween: false).parse(&input)
            try Spaces(includesLineBreaks: multiline).parse(&input)
            try Keyword("fn").parse(&input)
            return try parseClosureExpr(annotations: annotations, multiline: multiline, input: &input)
        }
        if first == "\"" {
            return .string(try StringLiteral().parse(&input))
        }
        if first == "-" {
            let rest = input.dropFirst()
            if let next = rest.first, LilaLexicon.isDigit(next) {
                return try NumericLiteral().parse(&input)
            }
            throw LilaSyntaxError("expected expression, found '-'", at: input)
        }
        if LilaLexicon.isDigit(first) {
            return try NumericLiteral().parse(&input)
        }
        if LilaLexicon.isIdentifierStart(first) {
            let start = input
            let word = try Word().parse(&input)
            switch word {
            case "true": return .boolean(true)
            case "false": return .boolean(false)
            case "self": return .selfRef
            case "compileError":
                try Spaces().parse(&input)
                try Symbol("(").parse(&input)
                try Spaces(includesLineBreaks: true).parse(&input)
                let msgExpr = try ExpressionParser(multiline: true).parse(&input)
                try Spaces(includesLineBreaks: true).parse(&input)
                try Symbol(")").parse(&input)
                return .compileError(msgExpr)
            case "fn":
                return try parseClosureExpr(annotations: .empty, multiline: multiline, input: &input)
            case "match":
                input = start
                return try MatchExpressionParser().parse(&input)
            default:
                guard !LilaLexicon.keywords.contains(word) else {
                    throw LilaSyntaxError("keyword '\(word)' cannot be used as an expression", at: start)
                }
                return .variable(word)
            }
        }
        throw LilaSyntaxError("expected expression, found '\(first)'", at: input)
    }
}

/// Call arguments inside `( ... )`. Supports both labeled `name: expr` and positional `expr`.
struct CallArgsParser: Parser {
    func parse(_ input: inout Substring) throws -> [LilaCallArg] {
        try Symbol("(").parse(&input)
        try Spaces(includesLineBreaks: true).parse(&input)
        var args: [LilaCallArg] = []
        if input.first == ")" {
            input = input.dropFirst()
            return args
        }
        while true {
            try Spaces(includesLineBreaks: true).parse(&input)
            var label: String? = nil
            if let (nameSlice, afterWord) = LilaLexicon.peekWord(input) {
                let name = String(nameSlice)
                if !LilaLexicon.keywords.contains(name) {
                    var afterName = afterWord
                    if LilaLexicon.skipSpacesNonThrowing(&afterName),
                       afterName.first == ":" && !afterName.hasPrefix(":=") {
                        label = name
                        input = afterName.dropFirst()
                        try Spaces(includesLineBreaks: true).parse(&input)
                    }
                }
            }
            var marker: LilaArgMarker = .none
            if let (wordSlice, afterWord) = LilaLexicon.peekWord(input), wordSlice == "mut" || wordSlice == "take" {
                var afterMarker = afterWord
                let beforeSpace = afterMarker.startIndex
                if LilaLexicon.skipSpacesNonThrowing(&afterMarker),
                   afterMarker.startIndex > beforeSpace,
                   let nextChar = afterMarker.first {
                    if wordSlice == "mut",
                       LilaLexicon.isIdentifierStart(nextChar) || LilaLexicon.isDigit(nextChar) || nextChar == "\"" || nextChar == "(" || nextChar == "[" || nextChar == "@" {
                        marker = .mut
                        input = afterMarker
                    } else if wordSlice == "take", LilaLexicon.isIdentifierStart(nextChar) {
                        marker = .take
                        input = afterMarker
                    }
                }
            }
            let expr = try ExpressionParser(multiline: true).parse(&input)
            args.append(LilaCallArg(label: label, marker: marker, expr: expr))

            try Spaces(includesLineBreaks: true).parse(&input)
            if input.first == "," {
                input = input.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&input)
                if input.first == ")" {
                    input = input.dropFirst()
                    break
                }
            } else if input.first == ")" {
                input = input.dropFirst()
                break
            } else {
                throw LilaSyntaxError("expected ',' or ')' in argument list", at: input)
            }
        }
        return args
    }
}

/// Postfix operators: member access `.field`, generic calls `<T>(...)`, and calls `(...)`.
struct PostfixParser: Parser {
    var multiline = false

    private static func looksLikePostfixGenericArgs(_ input: Substring) -> Bool {
        let utf8 = input.utf8
        guard let first = utf8.first, first == 0x3C else { return false } // '<'
        var idx = utf8.index(after: utf8.startIndex)
        if idx < utf8.endIndex && utf8[idx] == 0x3D { return false } // '<='
        var angleDepth = 1
        var parenDepth = 0
        while idx < utf8.endIndex && angleDepth > 0 {
            let b = utf8[idx]
            switch b {
            case 0x28: // '('
                parenDepth += 1
            case 0x29: // ')'
                if parenDepth == 0 { return false }
                parenDepth -= 1
            case 0x3C: // '<'
                angleDepth += 1
            case 0x3E: // '>'
                let prevIsDash = idx > utf8.startIndex && utf8[utf8.index(before: idx)] == 0x2D
                if !prevIsDash {
                    angleDepth -= 1
                    if angleDepth == 0 {
                        idx = utf8.index(after: idx)
                        var tail = input[idx...]
                        guard LilaLexicon.skipSpacesNonThrowing(&tail) else { return false }
                        let next = tail.utf8.first
                        return next == 0x28 || (next == 0x2E && !tail.hasPrefix(".."))
                    }
                }
            case 0x22: // '"' string literal (e.g., comptime String generic arg)
                idx = utf8.index(after: idx)
                var terminated = false
                while idx < utf8.endIndex {
                    let sb = utf8[idx]
                    if sb == 0x5C { // '\'
                        idx = utf8.index(after: idx)
                        guard idx < utf8.endIndex else { return false }
                        idx = utf8.index(after: idx)
                    } else if sb == 0x22 { // '"'
                        terminated = true
                        break
                    } else if sb == 0x0A || sb == 0x0D {
                        return false
                    } else {
                        idx = utf8.index(after: idx)
                    }
                }
                guard terminated else { return false }
            case 0x2B, 0x2A, 0x26, 0x7C, 0x3D, 0x3B, 0x7B, 0x7D:
                // '+', '*', '&', '|', '=', ';', '{', '}' cannot appear inside postfix type arguments.
                return false
            case 0x2F: // '/' check comments vs division
                var sub = input[idx...]
                if sub.hasPrefix("//") {
                    LilaLexicon.skipLineComment(&sub)
                    idx = sub.startIndex
                    continue
                } else if sub.hasPrefix("/*") {
                    let res = LilaLexicon.scanBlockComment(&sub)
                    guard res.closed else { return false }
                    idx = sub.startIndex
                    continue
                } else {
                    return false
                }
            default:
                break
            }
            idx = utf8.index(after: idx)
        }
        return false
    }

    private static let reflectTypeArgMethods: Set<String> = [
        "name", "kind", "isStruct", "isObject", "isUnion", "isNewtype",
        "isFunction", "isPointer", "isArray", "pointee", "pointerAccess",
        "isPointerMutable", "elementType", "underlyingType", "isVoid", "isConcrete",
        "isInvocation", "isThreadHandle", "isSynchronized", "isIsolated", "isLocal",
        "hasDeinit", "isFrozen", "typeOf",
        "fields", "variants", "params", "args", "returnType",
        "annotations", "sideEffects", "hasAnnotation", "hasSideEffect", "isPure",
        "getFuncSideEffects", "getObjSideEffects",
    ]

    private static func parseReflectCallArgs(_ input: inout Substring, method: String) throws -> (targetType: LilaType?, args: [LilaExpr]) {
        if reflectTypeArgMethods.contains(method) {
            var typeProbe = input
            try Symbol("(").parse(&typeProbe)
            try Spaces(includesLineBreaks: true).parse(&typeProbe)
            if typeProbe.first != ")", let parsedType = try? TypeAnnotation().parse(&typeProbe) {
                try Spaces(includesLineBreaks: true).parse(&typeProbe)
                if typeProbe.first == ")" {
                    input = typeProbe.dropFirst()
                    return (parsedType, [])
                } else if typeProbe.first == "," {
                    typeProbe = typeProbe.dropFirst()
                    var extraArgs: [LilaExpr] = []
                    while true {
                        try Spaces(includesLineBreaks: true).parse(&typeProbe)
                        if typeProbe.first == ")" {
                            input = typeProbe.dropFirst()
                            return (parsedType, extraArgs)
                        }
                        extraArgs.append(try ExpressionParser(multiline: true).parse(&typeProbe))
                        try Spaces(includesLineBreaks: true).parse(&typeProbe)
                        if typeProbe.first == "," {
                            typeProbe = typeProbe.dropFirst()
                        } else if typeProbe.first == ")" {
                            input = typeProbe.dropFirst()
                            return (parsedType, extraArgs)
                        } else {
                            throw LilaSyntaxError("expected ',' or ')' in reflect argument list", at: typeProbe)
                        }
                    }
                }
            }
        }
        let regularArgs = try CallArgsParser().parse(&input)
        for arg in regularArgs where arg.label != nil {
            throw LilaSyntaxError("reflect.\(method) does not take labeled arguments", at: input)
        }
        return (nil, regularArgs.map(\.expr))
    }

    private static func extractDottedPath(_ expr: LilaExpr) -> [String]? {
        switch expr {
        case .variable(let name):
            return [name]
        case .memberAccess(let target, let member):
            guard let prefix = extractDottedPath(target) else { return nil }
            return prefix + [member]
        default:
            return nil
        }
    }

    func parse(_ input: inout Substring) throws -> LilaExpr {
        var expr = try AtomicParser(multiline: multiline).parse(&input)
        while true {
            var lookahead = input
            try Spaces(includesLineBreaks: false).parse(&lookahead)
            if lookahead.first == "(" {
                switch expr {
                case .variable(let name):
                    input = lookahead
                    let args = try CallArgsParser().parse(&input)
                    expr = .call(name: name, args: args)
                    continue
                case .memberAccess(.variable("reflect"), let member):
                    input = lookahead
                    let (targetType, reflectArgs) = try Self.parseReflectCallArgs(&input, method: member)
                    expr = .reflectCall(method: member, targetType: targetType, args: reflectArgs)
                    continue
                case .memberAccess(let target, let member):
                    input = lookahead
                    let args = try CallArgsParser().parse(&input)
                    expr = .methodCall(target: target, method: member, args: args)
                    continue
                case .call, .callValue, .methodCall, .genericCall, .subscriptAccess, .closureExpr:
                    input = lookahead
                    let args = try CallArgsParser().parse(&input)
                    expr = .callValue(callee: expr, args: args)
                    continue
                default:
                    break
                }
            } else if lookahead.first == "[" {
                lookahead = lookahead.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&lookahead)
                if lookahead.hasPrefix("..<") {
                    lookahead = lookahead.dropFirst(3)
                    let endExpr = try ExpressionParser(multiline: true).parse(&lookahead)
                    try Spaces(includesLineBreaks: true).parse(&lookahead)
                    try Symbol("]").parse(&lookahead)
                    input = lookahead
                    expr = .rangeSlice(target: expr, start: nil, end: endExpr, isInclusive: false)
                    continue
                } else if lookahead.hasPrefix("..") {
                    lookahead = lookahead.dropFirst(2)
                    try Spaces(includesLineBreaks: true).parse(&lookahead)
                    if lookahead.first == "]" {
                        lookahead = lookahead.dropFirst()
                        input = lookahead
                        expr = .rangeSlice(target: expr, start: nil, end: nil, isInclusive: true)
                        continue
                    } else {
                        let endExpr = try ExpressionParser(multiline: true).parse(&lookahead)
                        try Spaces(includesLineBreaks: true).parse(&lookahead)
                        try Symbol("]").parse(&lookahead)
                        input = lookahead
                        expr = .rangeSlice(target: expr, start: nil, end: endExpr, isInclusive: true)
                        continue
                    }
                } else {
                    let indexExpr = try ExpressionParser(multiline: true, allowOpenClosedRangeBeforeBracket: true).parse(&lookahead)
                    try Spaces(includesLineBreaks: true).parse(&lookahead)
                    try Symbol("]").parse(&lookahead)
                    input = lookahead
                    if case .rangeSlice(_, let openStart, nil, true) = indexExpr {
                        expr = .rangeSlice(target: expr, start: openStart, end: nil, isInclusive: true)
                    } else {
                        expr = .subscriptAccess(target: expr, index: indexExpr)
                    }
                    continue
                }
            } else if lookahead.first == "<" && !lookahead.hasPrefix("<=") {
                if let pathSegments = Self.extractDottedPath(expr), Self.looksLikePostfixGenericArgs(lookahead) {
                    let name = pathSegments.joined(separator: ".")
                    var genericProbe = lookahead
                    if let typeArgs = try? TypeArgListParser().parse(&genericProbe),
                       LilaLexicon.skipSpacesNonThrowing(&genericProbe) {
                        if genericProbe.first == "(" {
                            input = genericProbe
                            let args = try CallArgsParser().parse(&input)
                            expr = .genericCall(name: name, typeArgs: typeArgs, args: args)
                            continue
                        } else if genericProbe.first == "." && !genericProbe.hasPrefix("..") {
                            genericProbe = genericProbe.dropFirst()
                            try Spaces(includesLineBreaks: false).parse(&genericProbe)
                            let variant = try Name(role: "variant name").parse(&genericProbe)
                            var callProbe = genericProbe
                            try Spaces(includesLineBreaks: false).parse(&callProbe)
                            var args: [LilaCallArg]? = nil
                            if callProbe.first == "(" {
                                args = try CallArgsParser().parse(&callProbe)
                                genericProbe = callProbe
                            }
                            input = genericProbe
                            expr = .qualifiedVariant(typeName: name, typeArgs: typeArgs, variant: variant, args: args)
                            continue
                        }
                    }
                }
                break
            } else if lookahead.first == "." && !lookahead.hasPrefix("..") {
                lookahead = lookahead.dropFirst()
                try Spaces(includesLineBreaks: false).parse(&lookahead)
                let member = try Name(role: "member name").parse(&lookahead)
                input = lookahead
                expr = .memberAccess(target: expr, member: member)
                continue
            } else {
                break
            }
        }
        return expr
    }
}

/// Unary operators: `not`, `bitNot`, `-`, `comptime`, `try`, `invocation`, `take`, and `mut`.
struct UnaryParser: Parser {
    var multiline = false

    func parse(_ input: inout Substring) throws -> LilaExpr {
        var probe = input
        try Spaces(includesLineBreaks: multiline).parse(&probe)
        if probe.first == "!" {
            throw LilaSyntaxError(
                "the '!' operator is not supported in LILA; use 'not' for Boolean negation or 'bitNot' for bitwise NOT",
                at: probe
            )
        }
        if probe.first == "-" {
            let afterMinus = probe.dropFirst()
            if let next = afterMinus.first, LilaLexicon.isDigit(next) {
                return try PostfixParser(multiline: multiline).parse(&input)
            }
            probe = afterMinus
            let operand = try UnaryParser(multiline: multiline).parse(&probe)
            input = probe
            return .unary(op: .negate, expr: operand)
        }
        if let (word, afterWord) = LilaLexicon.peekWord(probe) {
            if word == "not" {
                var notCursor = afterWord
                let operand = try UnaryParser(multiline: multiline).parse(&notCursor)
                input = notCursor
                return .unary(op: .not, expr: operand)
            }
            if word == "bitNot" {
                var bitNotCursor = afterWord
                let operand = try UnaryParser(multiline: multiline).parse(&bitNotCursor)
                input = bitNotCursor
                return .unary(op: .bitNot, expr: operand)
            }
            if word == "comptime" {
                var comptimeCursor = afterWord
                let operand = try UnaryParser(multiline: multiline).parse(&comptimeCursor)
                input = comptimeCursor
                return .comptimeExpr(operand)
            }
            if word == "try" {
                var tryCursor = afterWord
                let operand = try UnaryParser(multiline: multiline).parse(&tryCursor)
                input = tryCursor
                return .tryExpr(operand, targetResultType: nil)
            }
            if word == "invocation" {
                var invCursor = afterWord
                let beforeSpace = invCursor.startIndex
                guard LilaLexicon.skipSpacesNonThrowing(&invCursor),
                      invCursor.startIndex > beforeSpace else {
                    throw LilaSyntaxError("expected function call after 'invocation'", at: probe)
                }
                let operand = try UnaryParser(multiline: multiline).parse(&invCursor)
                input = invCursor
                return .invocation(operand)
            }
            if word == "take" {
                var takeCursor = afterWord
                let beforeSpace = takeCursor.startIndex
                if LilaLexicon.skipSpacesNonThrowing(&takeCursor),
                   takeCursor.startIndex > beforeSpace,
                   let nextCh = takeCursor.first,
                   LilaLexicon.isIdentifierStart(nextCh) {
                    let operand = try UnaryParser(multiline: multiline).parse(&takeCursor)
                    input = takeCursor
                    return .take(operand)
                }
            }
            if word == "mut" {
                var mutCursor = afterWord
                let beforeSpace = mutCursor.startIndex
                if LilaLexicon.skipSpacesNonThrowing(&mutCursor),
                   mutCursor.startIndex > beforeSpace,
                   let nextCh = mutCursor.first,
                   LilaLexicon.isIdentifierStart(nextCh) || nextCh == "(" {
                    let operand = try UnaryParser(multiline: multiline).parse(&mutCursor)
                    input = mutCursor
                    return .mutBorrow(operand)
                }
            }
        }
        return try PostfixParser(multiline: multiline).parse(&input)
    }
}

/// `operand (op operand)*`, folded to the left.
struct LeftAssociative<Operand: Parser>: Parser
where Operand.Input == Substring, Operand.Output == LilaExpr {
    let operand: Operand
    let operators: [OperatorEntry]
    let multiline: Bool

    func parse(_ input: inout Substring) throws -> LilaExpr {
        var lhs = try operand.parse(&input)
        while true {
            var lookahead = input
            try Spaces(includesLineBreaks: multiline).parse(&lookahead)
            guard let match = operators.first(where: { entry in
                guard lookahead.hasPrefix(entry.symbol) else { return false }
                if entry.symbol == "/" && (lookahead.hasPrefix("//") || lookahead.hasPrefix("/*")) {
                    return false
                }
                if entry.isKeyword {
                    let after = lookahead.dropFirst(entry.symbol.count)
                    if let next = after.first, LilaLexicon.isIdentifierContinue(next) {
                        return false
                    }
                }
                return true
            }) else {
                return lhs
            }
            lookahead = lookahead.dropFirst(match.symbol.count)
            let rhs = try operand.parse(&lookahead)
            input = lookahead
            lhs = .binary(op: match.op, lhs: lhs, rhs: rhs)
        }
    }
}

/// Range expressions (`start..end`, `start..<end`), non-associative, below `bitOr` and above comparison.
struct RangeParser: Parser {
    var multiline = false
    var allowOpenClosedRangeBeforeBracket = false

    func parse(_ input: inout Substring) throws -> LilaExpr {
        let multiplicative = LeftAssociative(
            operand: UnaryParser(multiline: multiline),
            operators: LilaOperators.multiplicative,
            multiline: multiline
        )
        let additive = LeftAssociative(
            operand: multiplicative,
            operators: LilaOperators.additive,
            multiline: multiline
        )
        let shift = LeftAssociative(
            operand: additive,
            operators: LilaOperators.shift,
            multiline: multiline
        )
        let bitAnd = LeftAssociative(
            operand: shift,
            operators: LilaOperators.bitAnd,
            multiline: multiline
        )
        let bitXor = LeftAssociative(
            operand: bitAnd,
            operators: LilaOperators.bitXor,
            multiline: multiline
        )
        let bitOr = LeftAssociative(
            operand: bitXor,
            operators: LilaOperators.bitOr,
            multiline: multiline
        )

        let lhs = try bitOr.parse(&input)

        var lookahead = input
        try Spaces(includesLineBreaks: multiline).parse(&lookahead)
        let isInclusive: Bool
        if lookahead.hasPrefix("..<") {
            isInclusive = false
            lookahead = lookahead.dropFirst(3)
        } else if lookahead.hasPrefix("..") {
            isInclusive = true
            lookahead = lookahead.dropFirst(2)
        } else {
            return lhs
        }

        if allowOpenClosedRangeBeforeBracket && isInclusive {
            var closeProbe = lookahead
            try Spaces(includesLineBreaks: multiline).parse(&closeProbe)
            if closeProbe.first == "]" {
                input = closeProbe
                return .rangeSlice(target: .int64(0), start: lhs, end: nil, isInclusive: true)
            }
        }

        let rhs = try bitOr.parse(&lookahead)
        var afterRhs = lookahead
        try Spaces(includesLineBreaks: multiline).parse(&afterRhs)
        if afterRhs.hasPrefix("..") {
            throw LilaSyntaxError("range operators cannot be chained; use parentheses", at: afterRhs)
        }

        input = lookahead
        return .rangeExpr(start: lhs, end: rhs, isInclusive: isInclusive)
    }
}

/// Non-associative comparison expressions.
struct ComparisonParser: Parser {
    var multiline = false
    var allowOpenClosedRangeBeforeBracket = false

    func parse(_ input: inout Substring) throws -> LilaExpr {
        let range = RangeParser(multiline: multiline, allowOpenClosedRangeBeforeBracket: allowOpenClosedRangeBeforeBracket)
        let lhs = try range.parse(&input)
        if case .rangeSlice = lhs {
            return lhs
        }

        var lookahead = input
        try Spaces(includesLineBreaks: multiline).parse(&lookahead)
        guard let match = LilaOperators.comparison.first(where: { lookahead.hasPrefix($0.symbol) }) else {
            return lhs
        }
        lookahead = lookahead.dropFirst(match.symbol.count)
        let rhs = try range.parse(&lookahead)

        var afterRhs = lookahead
        try Spaces(includesLineBreaks: multiline).parse(&afterRhs)
        if LilaOperators.comparison.contains(where: { afterRhs.hasPrefix($0.symbol) }) {
            throw LilaSyntaxError("comparison operators cannot be chained; use parentheses", at: afterRhs)
        }

        input = lookahead
        return .binary(op: match.op, lhs: lhs, rhs: rhs)
    }
}

/// Top-level expression parser with full operator precedence hierarchy.
public struct ExpressionParser: Parser {
    public var multiline = false
    public var allowOpenClosedRangeBeforeBracket = false

    public init(multiline: Bool = false, allowOpenClosedRangeBeforeBracket: Bool = false) {
        self.multiline = multiline
        self.allowOpenClosedRangeBeforeBracket = allowOpenClosedRangeBeforeBracket
    }

    public func parse(_ input: inout Substring) throws -> LilaExpr {
        let comparison = ComparisonParser(
            multiline: multiline,
            allowOpenClosedRangeBeforeBracket: allowOpenClosedRangeBeforeBracket
        )
        let logicalAnd = LeftAssociative(
            operand: comparison,
            operators: LilaOperators.logicalAnd,
            multiline: multiline
        )
        let logicalXor = LeftAssociative(
            operand: logicalAnd,
            operators: LilaOperators.logicalXor,
            multiline: multiline
        )
        let logicalOr = LeftAssociative(
            operand: logicalXor,
            operators: LilaOperators.logicalOr,
            multiline: multiline
        )
        let expr = try logicalOr.parse(&input)
        var afterProbe = input
        try Spaces(includesLineBreaks: multiline).parse(&afterProbe)
        if afterProbe.hasPrefix("&&") {
            throw LilaSyntaxError(
                "the '&&' operator is not supported in LILA; use 'and' for Boolean AND or 'bitAnd' for bitwise AND",
                at: afterProbe
            )
        }
        if afterProbe.hasPrefix("||") {
            throw LilaSyntaxError(
                "the '||' operator is not supported in LILA; use 'or' for Boolean OR or 'bitOr' for bitwise OR",
                at: afterProbe
            )
        }
        return expr
    }
}

// MARK: - Statements

/// `name [: Type] := expr`, shared by `let` and `var`.
struct BindingClause: Parser {
    func parse(_ input: inout Substring) throws -> (String, LilaType?, LilaExpr) {
        try Spaces().parse(&input)
        let name = try Name(role: "variable name").parse(&input)
        try Spaces().parse(&input)
        var type: LilaType? = nil
        if input.first == ":" && !input.hasPrefix(":=") {
            input = input.dropFirst()
            try Spaces().parse(&input)
            type = try TypeAnnotation().parse(&input)
            try Spaces().parse(&input)
        }
        try Symbol(":=").parse(&input)
        let value = try ExpressionParser().parse(&input)
        return (name, type, value)
    }
}

struct LetDeclaration: Parser {
    var visibility: LilaVisibility = .private

    var body: some Parser<Substring, LilaStmt> {
        Parse(input: Substring.self) {
            Spaces()
            Keyword("let")
            BindingClause()
        }
        .map { LilaStmt.letDecl(visibility: visibility, name: $0.0, type: $0.1, value: $0.2) }
    }
}

struct VarDeclaration: Parser {
    var body: some Parser<Substring, LilaStmt> {
        Parse(input: Substring.self) {
            Spaces()
            Keyword("var")
            BindingClause()
        }
        .map { LilaStmt.varDecl(name: $0.0, type: $0.1, value: $0.2) }
    }
}

/// `if expr block`, `if expr block else block`, and `if expr block else if ...`.
struct IfStatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("if").parse(&input)
        let condition = try ExpressionParser().parse(&input)
        let thenBranch = try BlockParser().parse(&input)

        var lookahead = input
        try Spaces().parse(&lookahead)
        guard let (elseWord, restAfterElse) = LilaLexicon.peekWord(lookahead), elseWord == "else" else {
            return .ifElse(cond: condition, thenBranch: thenBranch, elseBranch: nil)
        }

        var afterElse = restAfterElse
        try Spaces().parse(&afterElse)
        if let (ifWord, _) = LilaLexicon.peekWord(afterElse), ifWord == "if" {
            let elseIfStmt = try IfStatementParser().parse(&afterElse)
            input = afterElse
            return .ifElse(cond: condition, thenBranch: thenBranch, elseBranch: [elseIfStmt])
        }

        var elseCursor = restAfterElse
        let elseBranch = try BlockParser().parse(&elseCursor)
        input = elseCursor
        return .ifElse(cond: condition, thenBranch: thenBranch, elseBranch: elseBranch)
    }
}

/// `while expr block`
struct WhileStatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("while").parse(&input)
        let condition = try ExpressionParser().parse(&input)
        let body = try BlockParser().parse(&input)
        return .whileLoop(cond: condition, body: body)
    }
}

/// `for [view | mut] varName in start..end` or `for [view | mut] varName in collection block`
struct ForStatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("for").parse(&input)
        try Spaces().parse(&input)
        var mode: LilaForEachMode = .value
        if let (w, afterW) = LilaLexicon.peekWord(input) {
            if w == "local" {
                var afterSpace = afterW
                let before = afterSpace.startIndex
                if LilaLexicon.skipSpacesNonThrowing(&afterSpace, includesLineBreaks: true),
                   afterSpace.startIndex > before,
                   let nextCh = afterSpace.first,
                   LilaLexicon.isIdentifierStart(nextCh),
                   LilaLexicon.peekWord(afterSpace)?.word != "in" {
                    throw LilaSyntaxError(
                        "'for local' has been replaced by 'for view' and 'for mut'",
                        at: input
                    )
                }
            } else if w == "view" {
                var afterSpace = afterW
                let before = afterSpace.startIndex
                if LilaLexicon.skipSpacesNonThrowing(&afterSpace, includesLineBreaks: true),
                   afterSpace.startIndex > before,
                   let nextCh = afterSpace.first,
                   LilaLexicon.isIdentifierStart(nextCh),
                   LilaLexicon.peekWord(afterSpace)?.word != "in" {
                    mode = .localBorrow
                    input = afterSpace
                }
            } else if w == "mut" {
                var afterSpace = afterW
                let before = afterSpace.startIndex
                if LilaLexicon.skipSpacesNonThrowing(&afterSpace, includesLineBreaks: true),
                   afterSpace.startIndex > before,
                   let nextCh = afterSpace.first,
                   LilaLexicon.isIdentifierStart(nextCh) {
                    mode = .localMutBorrow
                    input = afterSpace
                }
            }
        }
        let varName = try Name(role: "loop variable name").parse(&input)
        try Spaces().parse(&input)
        try Keyword("in").parse(&input)
        let firstExpr = try ExpressionParser().parse(&input)
        if case .rangeExpr(let start, let end, true) = firstExpr {
            if mode != .value {
                throw LilaSyntaxError("cannot use '\(mode == .localMutBorrow ? "for mut" : "for view")' over a scalar range", at: input)
            }
            let body = try BlockParser().parse(&input)
            return .forLoop(varName: varName, start: start, end: end, body: body)
        }
        if case .rangeExpr = firstExpr, mode != .value {
            throw LilaSyntaxError("cannot use '\(mode == .localMutBorrow ? "for mut" : "for view")' over a scalar range", at: input)
        }
        var probe = input
        try Spaces().parse(&probe)
        if probe.hasPrefix("..") {
            if mode != .value {
                throw LilaSyntaxError("cannot use '\(mode == .localMutBorrow ? "for mut" : "for view")' over a scalar range", at: probe)
            }
            input = probe.dropFirst(2)
            let end = try ExpressionParser().parse(&input)
            let body = try BlockParser().parse(&input)
            return .forLoop(varName: varName, start: firstExpr, end: end, body: body)
        }
        let body = try BlockParser().parse(&input)
        return .forEachLoop(varName: varName, mode: mode, collection: firstExpr, body: body)
    }
}

/// Parses a dotted module path `Seg1[.Seg2...]`.
private func parseDottedModulePath(_ input: inout Substring, role: String = "module name") throws -> [String] {
    var segments: [String] = []
    segments.append(try Name(role: role).parse(&input))
    while true {
        var probe = input
        try Spaces(includesLineBreaks: false).parse(&probe)
        if probe.first == "." && !probe.hasPrefix("..") {
            probe = probe.dropFirst()
            try Spaces(includesLineBreaks: false).parse(&probe)
            segments.append(try Name(role: "submodule name").parse(&probe))
            input = probe
        } else {
            break
        }
    }
    return segments
}

/// `[public] open Module[.Submodule...] [as Alias | { item1 [as alias1], ... }]`
struct OpenDeclarationParser: Parser {
    var isPublic: Bool = false

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("open").parse(&input)
        try Spaces(includesLineBreaks: false).parse(&input)
        let segments = try parseDottedModulePath(&input)

        var sameLineProbe = input
        try Spaces(includesLineBreaks: false).parse(&sameLineProbe)

        if let (nextWord, afterWord) = LilaLexicon.peekWord(sameLineProbe), nextWord == "as" {
            var afterAs = afterWord
            let beforeSpace = afterAs.startIndex
            try Spaces(includesLineBreaks: false).parse(&afterAs)
            guard afterAs.startIndex > beforeSpace else {
                throw LilaSyntaxError("expected whitespace and module alias after 'as'", at: sameLineProbe)
            }
            let aliasName = try Name(role: "module alias").parse(&afterAs)
            input = afterAs
            return .openDecl(isPublic: isPublic, path: segments, kind: .moduleAlias(aliasName))
        }

        if sameLineProbe.first == LilaLexicon.blockOpen {
            input = sameLineProbe.dropFirst()
            var items: [LilaOpenItem] = []
            try Spaces(includesLineBreaks: true).parse(&input)
            if input.first == LilaLexicon.blockClose {
                throw LilaSyntaxError("selective 'open' list cannot be empty", at: input)
            }
            while true {
                try Spaces(includesLineBreaks: true).parse(&input)
                if input.first == LilaLexicon.blockClose {
                    break
                }
                let itemName = try Name(role: "imported symbol").parse(&input)
                var itemAlias: String? = nil
                var aliasProbe = input
                try Spaces(includesLineBreaks: false).parse(&aliasProbe)
                if let (word, afterWord) = LilaLexicon.peekWord(aliasProbe), word == "as" {
                    var afterAs = afterWord
                    let beforeSpace = afterAs.startIndex
                    try Spaces(includesLineBreaks: false).parse(&afterAs)
                    guard afterAs.startIndex > beforeSpace else {
                        throw LilaSyntaxError("expected whitespace and symbol alias after 'as'", at: aliasProbe)
                    }
                    itemAlias = try Name(role: "symbol alias").parse(&afterAs)
                    input = afterAs
                }
                items.append(LilaOpenItem(name: itemName, alias: itemAlias))
                try Spaces(includesLineBreaks: true).parse(&input)
                if input.first == "," {
                    input = input.dropFirst()
                    try Spaces(includesLineBreaks: true).parse(&input)
                    if input.first == LilaLexicon.blockClose {
                        break
                    }
                } else {
                    break
                }
            }
            try BlockClose().parse(&input)
            return .openDecl(isPublic: isPublic, path: segments, kind: .selective(items))
        }

        var nextLineProbe = sameLineProbe
        try Spaces(includesLineBreaks: true).parse(&nextLineProbe)
        if nextLineProbe.first == LilaLexicon.blockOpen {
            throw LilaSyntaxError(
                "opening '{' of selective 'open' must be on the same line as 'open \(segments.joined(separator: "."))'",
                at: nextLineProbe
            )
        }

        input = sameLineProbe
        return .openDecl(isPublic: isPublic, path: segments, kind: .all)
    }
}

/// `[public|private] module Name[.Sub] [{ ... }]`
struct ModuleDeclarationParser: Parser {
    var visibility: LilaVisibility? = nil
    var strictness: LilaStrictnessLevel? = nil

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("module").parse(&input)
        try Spaces(includesLineBreaks: false).parse(&input)
        let segments = try parseDottedModulePath(&input)

        var sameLineProbe = input
        try Spaces(includesLineBreaks: false).parse(&sameLineProbe)
        if sameLineProbe.first == LilaLexicon.blockOpen {
            input = sameLineProbe
            let body = try BlockParser(captureDocComments: true).parse(&input)
            for rawStmt in body {
                let stmt = rawStmt.unwrappingDoc.stmt
                if case .moduleHeader(_, let nestedPath) = stmt {
                    throw LilaSyntaxError(
                        "braceless module '\(nestedPath.joined(separator: "."))' is only allowed at the start of a file",
                        at: input
                    )
                }
                if case .strictnessDirective = stmt {
                    throw LilaCompileError.strictnessNotAllowed(
                        "'@strictness' is only allowed at the start of a file or on an inline 'module' declaration"
                    )
                }
            }
            return .moduleDecl(visibility: visibility ?? .private, path: segments, body: body, strictness: strictness)
        }

        var nextLineProbe = sameLineProbe
        try Spaces(includesLineBreaks: true).parse(&nextLineProbe)
        if nextLineProbe.first == LilaLexicon.blockOpen {
            throw LilaSyntaxError(
                "opening '{' of module '\(segments.joined(separator: "."))' must be on the same line as 'module'",
                at: nextLineProbe
            )
        }

        input = sameLineProbe
        return .moduleHeader(visibility: visibility, path: segments)
    }
}

/// `break`
struct BreakStatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("break").parse(&input)
        return .breakStmt
    }
}

/// `continue`
struct ContinueStatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("continue").parse(&input)
        return .continueStmt
    }
}

/// `(p1: T1, p2: T2)` parameter list shared by free functions, methods, operators, and `init`.
struct ParamListParser: Parser {
    var allowInferredTypes: Bool = false

    func parse(_ input: inout Substring) throws -> [LilaParam] {
        try Spaces(includesLineBreaks: true).parse(&input)
        try Symbol("(").parse(&input)
        try Spaces(includesLineBreaks: true).parse(&input)
        var params: [LilaParam] = []
        var seenParams = Set<String>()
        if input.first != ")" {
            while true {
                try Spaces(includesLineBreaks: true).parse(&input)
                var isTake = false
                if let (word, afterWord) = LilaLexicon.peekWord(input), word == "take" {
                    var afterTake = afterWord
                    let beforeSpace = afterTake.startIndex
                    if LilaLexicon.skipSpacesNonThrowing(&afterTake, includesLineBreaks: true),
                       afterTake.startIndex > beforeSpace,
                       let nextCh = afterTake.first,
                       LilaLexicon.isIdentifierStart(nextCh) {
                        isTake = true
                        input = afterTake
                    }
                }
                var isComptime = false
                if let (word, afterWord) = LilaLexicon.peekWord(input), word == "comptime" {
                    var afterComptime = afterWord
                    let beforeSpace = afterComptime.startIndex
                    if LilaLexicon.skipSpacesNonThrowing(&afterComptime, includesLineBreaks: true),
                       afterComptime.startIndex > beforeSpace,
                       let nextCh = afterComptime.first,
                       LilaLexicon.isIdentifierStart(nextCh) {
                        if !isTake, let (nextWord, _) = LilaLexicon.peekWord(afterComptime), nextWord == "take" {
                            throw LilaSyntaxError(
                                "'comptime' must appear after 'take' (use 'take comptime <name>: <type>')",
                                at: input
                            )
                        }
                        isComptime = true
                        input = afterComptime
                    }
                }
                var isVar = false
                if let (word, afterWord) = LilaLexicon.peekWord(input), word == "var" {
                    var afterVar = afterWord
                    let beforeSpace = afterVar.startIndex
                    if LilaLexicon.skipSpacesNonThrowing(&afterVar, includesLineBreaks: true),
                       afterVar.startIndex > beforeSpace,
                       let nextCh = afterVar.first,
                       LilaLexicon.isIdentifierStart(nextCh) {
                        if isTake {
                            throw LilaSyntaxError("'var' cannot be combined with 'take' on a parameter", at: input)
                        }
                        if isComptime {
                            throw LilaSyntaxError("'var' cannot be combined with 'comptime' on a parameter", at: input)
                        }
                        isVar = true
                        input = afterVar
                    }
                }
                let pPos = input
                let pName = try Name(role: "parameter name").parse(&input)
                guard !seenParams.contains(pName) else {
                    throw LilaSyntaxError("duplicate parameter name '\(pName)'", at: pPos)
                }
                seenParams.insert(pName)
                try Spaces(includesLineBreaks: true).parse(&input)
                let pType: LilaType
                if input.first == ":" {
                    input = input.dropFirst()
                    try Spaces(includesLineBreaks: true).parse(&input)
                    if let (word, afterWord) = LilaLexicon.peekWord(input), word == "take" {
                        var afterTake = afterWord
                        let beforeSpace = afterTake.startIndex
                        if LilaLexicon.skipSpacesNonThrowing(&afterTake, includesLineBreaks: true),
                           afterTake.startIndex > beforeSpace,
                           let nextCh = afterTake.first,
                           LilaLexicon.isIdentifierStart(nextCh) || nextCh == "(" || nextCh == "@" {
                            throw LilaSyntaxError(
                                "'take' must appear before the parameter name (use 'take \(pName): <type>', form: take name: type)",
                                at: input
                            )
                        }
                    }
                    pType = try TypeAnnotation().parse(&input)
                } else if allowInferredTypes && !isComptime {
                    pType = .inferred
                } else {
                    throw LilaSyntaxError("expected ':'", at: input)
                }
                params.append(LilaParam(name: pName, type: pType, isTake: isTake, isComptime: isComptime, isMutable: isVar))
                try Spaces(includesLineBreaks: true).parse(&input)
                if input.first == "," {
                    input = input.dropFirst()
                    try Spaces(includesLineBreaks: true).parse(&input)
                    if input.first == ")" {
                        input = input.dropFirst()
                        break
                    }
                } else if input.first == ")" {
                    input = input.dropFirst()
                    break
                } else {
                    throw LilaSyntaxError("expected ',' or ')' in parameter list", at: input)
                }
            }
        } else {
            input = input.dropFirst()
        }
        return params
    }
}

/// Parses an optional trailing `where { ... }` or braceless `where <decl>` clause.
private func parseOptionalWhereClause(_ input: inout Substring) throws -> [LilaStmt] {
    let snapshot = input
    try Spaces(includesLineBreaks: true).parse(&input)
    guard let (word, afterWhere) = LilaLexicon.peekWord(input), word == "where" else {
        input = snapshot
        return []
    }
    input = afterWhere

    var sameLine = input
    try Spaces(includesLineBreaks: false).parse(&sameLine)
    let decls: [LilaStmt]
    if sameLine.first == LilaLexicon.blockOpen {
        input = sameLine.dropFirst()
        decls = try StatementList(statement: WhereDeclarationParser(), closer: BlockClose()).parse(&input)
        try BlockClose().parse(&input)
    } else {
        var newlineProbe = sameLine
        try Spaces(includesLineBreaks: true).parse(&newlineProbe)
        if newlineProbe.first == LilaLexicon.blockOpen {
            throw LilaSyntaxError(
                "opening '\(LilaLexicon.blockOpen)' of 'where' block must appear on the same line as 'where'",
                at: newlineProbe
            )
        }
        try Spaces(includesLineBreaks: true).parse(&input)
        let singleDecl = try WhereDeclarationParser().parse(&input)
        decls = [singleDecl]
    }

    var secondProbe = input
    try Spaces(includesLineBreaks: true).parse(&secondProbe)
    if let (nextWord, _) = LilaLexicon.peekWord(secondProbe), nextWord == "where" {
        throw LilaSyntaxError("a declaration may have at most one 'where' clause", at: secondProbe)
    }
    return decls
}

/// Parses one declaration inside a `where` module, enabling type inference on non-generic helpers
/// and rejecting direct visibility modifiers (`public`/`private`/`isolated`).
struct WhereDeclarationParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        var probe = input
        try Spaces().parse(&probe)
        guard let first = probe.first else {
            throw LilaSyntaxError("expected declaration inside 'where' module", at: probe)
        }

        if first == "@" {
            if LilaLexicon.peekWord(probe.dropFirst())?.word == "strictness" {
                _ = try parseStrictnessAnnotation(&probe)
                throw LilaCompileError.strictnessNotAllowed("'@strictness' is not allowed inside a 'where' module")
            }
            let annotations = try AnnotationListParser(allowNewlinesBetween: true).parse(&probe)
            input = probe
            if let (visWord, _) = LilaLexicon.peekWord(input),
               visWord == "public" || visWord == "private" || visWord == "fileprivate" || visWord == "isolated" {
                throw LilaCompileError.whereDeclNotAllowed(kind: "visibility modifier '\(visWord)'")
            }
            guard let targetFirst = input.first, LilaLexicon.isIdentifierStart(targetFirst),
                  let (targetWord, rest) = LilaLexicon.peekWord(input) else {
                throw LilaSyntaxError("expected 'fn', 'comptime fn', or 'object' after annotation", at: input)
            }
            switch targetWord {
            case "fn":
                return try FuncDeclarationParser(annotations: annotations, isComptime: false, inWhereModule: true).parse(&input)
            case "comptime":
                var afterComptime = rest
                try Spaces().parse(&afterComptime)
                guard LilaLexicon.peekWord(afterComptime)?.word == "fn" else {
                    throw LilaSyntaxError("annotations can only be applied to 'fn', 'comptime fn', or 'object' declarations", at: input)
                }
                return try FuncDeclarationParser(annotations: annotations, isComptime: true, inWhereModule: true).parse(&input)
            case "object":
                return try ObjectDeclarationParser(annotations: annotations).parse(&input)
            case "local":
                return try parseAfterLocalKeyword(visibility: .private, annotations: annotations, input: &input)
            case "synchronized":
                return try parseAfterSynchronizedKeyword(visibility: .private, annotations: annotations, input: &input)
            case "isolated":
                var afterIso = rest
                try Spaces().parse(&afterIso)
                let nextAfterIso = LilaLexicon.peekWord(afterIso)?.word
                if nextAfterIso == "object" || nextAfterIso == "synchronized" {
                    return try parseAfterIsolatedKeyword(visibility: .private, annotations: annotations, input: &input)
                }
                throw LilaCompileError.whereDeclNotAllowed(kind: "visibility modifier 'isolated'")
            default:
                throw LilaSyntaxError("annotations can only be applied to 'fn', 'comptime fn', or 'object' declarations", at: input)
            }
        }

        if LilaLexicon.isIdentifierStart(first) {
            var wordProbe = probe
            let word = try Word().parse(&wordProbe)
            if word == "public" || word == "private" || word == "fileprivate" {
                throw LilaCompileError.whereDeclNotAllowed(kind: "visibility modifier '\(word)'")
            }
            if word == "isolated" {
                var afterIso = wordProbe
                try Spaces().parse(&afterIso)
                let nextAfterIso = LilaLexicon.peekWord(afterIso)?.word
                if nextAfterIso == "object" || nextAfterIso == "synchronized" {
                    input = probe
                    return try parseAfterIsolatedKeyword(visibility: .private, annotations: .empty, input: &input)
                }
                throw LilaCompileError.whereDeclNotAllowed(kind: "visibility modifier 'isolated'")
            }
            switch word {
            case "fn":
                return try FuncDeclarationParser(inWhereModule: true).parse(&input)
            case "comptime":
                var afterComptime = wordProbe
                try Spaces().parse(&afterComptime)
                if LilaLexicon.peekWord(afterComptime)?.word == "fn" {
                    return try FuncDeclarationParser(annotations: .empty, isComptime: true, inWhereModule: true).parse(&input)
                }
                if afterComptime.first == LilaLexicon.blockOpen {
                    input = afterComptime
                    return .comptimeBlock(try BlockParser().parse(&input))
                }
            case "synchronized":
                input = probe
                return try parseAfterSynchronizedKeyword(visibility: .private, annotations: .empty, input: &input)
            default:
                break
            }
        }

        return try StatementParser().parse(&input)
    }
}

/// Parses an optional trailing statement-level `where { ... }` or braceless `where <fn_decl>` clause.
private func parseOptionalStatementWhereClause(_ input: inout Substring) throws -> [LilaStmt] {
    let snapshot = input
    try Spaces(includesLineBreaks: true).parse(&input)
    guard let (word, afterWhere) = LilaLexicon.peekWord(input), word == "where" else {
        input = snapshot
        return []
    }
    input = afterWhere

    var sameLine = input
    try Spaces(includesLineBreaks: false).parse(&sameLine)
    let decls: [LilaStmt]
    if sameLine.first == LilaLexicon.blockOpen {
        input = sameLine.dropFirst()
        decls = try StatementList(statement: StatementWhereDeclarationParser(), closer: BlockClose()).parse(&input)
        try BlockClose().parse(&input)
    } else {
        var newlineProbe = sameLine
        try Spaces(includesLineBreaks: true).parse(&newlineProbe)
        if newlineProbe.first == LilaLexicon.blockOpen {
            throw LilaSyntaxError(
                "opening '\(LilaLexicon.blockOpen)' of 'where' block must appear on the same line as 'where'",
                at: newlineProbe
            )
        }
        try Spaces(includesLineBreaks: true).parse(&input)
        let singleDecl = try StatementWhereDeclarationParser().parse(&input)
        decls = [singleDecl]
    }

    var secondProbe = input
    try Spaces(includesLineBreaks: true).parse(&secondProbe)
    if let (nextWord, _) = LilaLexicon.peekWord(secondProbe), nextWord == "where" {
        throw LilaSyntaxError("a statement may have at most one 'where' clause", at: secondProbe)
    }
    return decls
}

/// Parses one declaration inside a statement-level `where` clause (only `fn` closures/helpers in v1).
struct StatementWhereDeclarationParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        var probe = input
        try Spaces().parse(&probe)
        guard let first = probe.first else {
            throw LilaSyntaxError("expected 'fn' declaration inside statement 'where' clause", at: probe)
        }

        if first == "@" {
            if LilaLexicon.peekWord(probe.dropFirst())?.word == "strictness" {
                _ = try parseStrictnessAnnotation(&probe)
                throw LilaCompileError.strictnessNotAllowed("'@strictness' is not allowed inside a 'where' clause")
            }
            let annotations = try AnnotationListParser(allowNewlinesBetween: true).parse(&probe)
            input = probe
            if let (visWord, _) = LilaLexicon.peekWord(input),
               visWord == "public" || visWord == "private" || visWord == "fileprivate" || visWord == "isolated" {
                throw LilaCompileError.whereDeclNotAllowed(kind: "visibility modifier '\(visWord)'")
            }
            guard let (targetWord, _) = LilaLexicon.peekWord(input), targetWord == "fn" else {
                throw LilaSyntaxError("statement-level 'where' only supports 'fn' declarations in v1", at: input)
            }
            return try FuncDeclarationParser(annotations: annotations, isComptime: false, inStatementWhere: true).parse(&input)
        }

        if LilaLexicon.isIdentifierStart(first), let (word, _) = LilaLexicon.peekWord(probe) {
            if word == "public" || word == "private" || word == "fileprivate" || word == "isolated" {
                throw LilaCompileError.whereDeclNotAllowed(kind: "visibility modifier '\(word)'")
            }
            if word == "fn" {
                input = probe
                return try FuncDeclarationParser(inStatementWhere: true).parse(&input)
            }
            throw LilaSyntaxError("statement-level 'where' only supports 'fn' declarations in v1, found '\(word)'", at: probe)
        }

        throw LilaSyntaxError("expected 'fn' declaration inside statement 'where' clause", at: probe)
    }
}

/// `[public|private] [comptime] fn name [<T, ...> | [captures...]] (p1: T1, p2: T2) [-> TR] (block | = expr) [where ...]`
struct FuncDeclarationParser: Parser {
    var visibility: LilaVisibility = .private
    var annotations = LilaAnnotations.empty
    var isComptime = false
    var inWhereModule = false
    var inStatementWhere = false
    var allowClosure = true

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        if isComptime {
            try Keyword("comptime").parse(&input)
            try Spaces().parse(&input)
        }
        try Keyword("fn").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "function name").parse(&input)
        let typeParams = try parseOptionalGenericParams(&input)

        var capProbe = input
        try Spaces(includesLineBreaks: false).parse(&capProbe)
        var captures: [LilaCaptureSpec] = []
        if capProbe.first == "[" {
            if inWhereModule {
                throw LilaSyntaxError(
                    "closures with capture lists are not allowed in function-level 'where' modules",
                    at: capProbe
                )
            }
            if isComptime {
                throw LilaSyntaxError("'comptime fn' cannot declare a capture list", at: capProbe)
            }
            if !allowClosure || visibility != .private {
                throw LilaSyntaxError("closures cannot have visibility modifiers", at: capProbe)
            }
            if !typeParams.isEmpty {
                throw LilaSyntaxError("closures cannot declare generic type parameters in v1", at: capProbe)
            }
            input = capProbe
            captures = try CaptureListParser().parse(&input)
        }

        if !captures.isEmpty || inStatementWhere {
            if !typeParams.isEmpty {
                throw LilaSyntaxError("closures in statement-level 'where' cannot declare generic type parameters in v1", at: input)
            }
            let params = try ParamListParser(allowInferredTypes: true).parse(&input)
            let (returnType, hasExplicitReturnType) = try parseOptionalReturnTypeWithFlag(&input, defaultInferred: true)
            let (body, isSingleExprBody) = try parseFunctionBodyWithFlag(&input, hasExplicitReturnType: true, allowInferredReturnType: true)
            return .closureDecl(
                annotations: annotations,
                name: name,
                captures: captures,
                params: params,
                returnType: hasExplicitReturnType ? returnType : nil,
                isSingleExprBody: isSingleExprBody,
                body: body,
                whereDecls: []
            )
        }

        let allowInference = inWhereModule && typeParams.isEmpty
        let params = try ParamListParser(allowInferredTypes: allowInference).parse(&input)
        let (returnType, hasExplicitReturnType) = try parseOptionalReturnTypeWithFlag(&input, defaultInferred: allowInference)
        let body = try parseFunctionBody(&input, hasExplicitReturnType: hasExplicitReturnType, allowInferredReturnType: allowInference)
        let whereDecls = try parseOptionalWhereClause(&input)
        return .funcDecl(
            visibility: visibility,
            annotations: annotations,
            isComptime: isComptime,
            name: name,
            typeParams: typeParams,
            params: params,
            returnType: returnType,
            body: body,
            whereDecls: whereDecls
        )
    }
}

/// `return [expr]`
struct ReturnStatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("return").parse(&input)
        var probe = input
        try Spaces(includesLineBreaks: false).parse(&probe)
        if probe.isEmpty || probe.first?.isNewline == true || probe.first == ";" || probe.first == LilaLexicon.blockClose {
            input = probe
            return .returnStmt(nil)
        }
        let expr = try ExpressionParser().parse(&input)
        return .returnStmt(expr)
    }
}

/// `[public|private] struct Name [<T, ...>] [implements ...] { field1: Type1, field2: Type2 }`
struct StructDeclarationParser: Parser {
    var visibility: LilaVisibility = .private
    var isLocal: Bool = false

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try parseStruct(&input)
    }

    private func parseStruct(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("struct").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "struct name", disallowContextualTypeKeywords: true).parse(&input)
        let typeParams = try parseOptionalGenericParams(&input)
        let conformances = try parseOptionalConformances(&input)

        try BlockOpen().parse(&input)
        var fields: [LilaStructField] = []
        var seenFields = Set<String>()
        var deinitBody: [LilaStmt]? = nil
        _ = try StatementSeparators().parse(&input)
        while !isAtBlockClose(input) {
            try Spaces().parse(&input)
            let fieldPos = input
            if input.first == "@" {
                throw LilaSyntaxError("annotations cannot be applied to struct fields or 'deinit'", at: fieldPos)
            }
            if let (word, afterWord) = LilaLexicon.peekWord(input), word == "deinit" {
                var probe = afterWord
                try Spaces().parse(&probe)
                if probe.first == ":" && !probe.hasPrefix(":=") {
                    // Field literally named `deinit`
                } else if probe.first == "(" {
                    throw LilaSyntaxError("'deinit' takes no parameters", at: probe)
                } else if probe.hasPrefix("->") {
                    throw LilaSyntaxError("'deinit' cannot specify a return type", at: probe)
                } else if probe.first == LilaLexicon.blockOpen {
                    guard deinitBody == nil else {
                        throw LilaSyntaxError("duplicate 'deinit' block in struct '\(name)'", at: fieldPos)
                    }
                    input = probe
                    deinitBody = try BlockParser().parse(&input)
                    let separators = try StatementSeparators().parse(&input)
                    if isAtBlockClose(input) { break }
                    guard separators > 0 else {
                        throw LilaSyntaxError("expected ',', ';', or newline after 'deinit' block", at: input)
                    }
                    continue
                } else {
                    throw LilaSyntaxError("expected '{' after 'deinit'", at: probe)
                }
            }
            guard let first = input.first, LilaLexicon.isIdentifierStart(first) else {
                throw LilaSyntaxError("expected field declaration or '\(LilaLexicon.blockClose)'", at: input)
            }
            if let (word, afterWord) = LilaLexicon.peekWord(input) {
                if word == "isolated" {
                    var afterMod = afterWord
                    try Spaces().parse(&afterMod)
                    if LilaLexicon.peekWord(afterMod)?.word == "deinit" {
                        throw LilaSyntaxError("'deinit' cannot have a visibility modifier ('isolated')", at: fieldPos)
                    }
                    throw LilaSyntaxError("'isolated' can only be used on object fields, not struct fields", at: fieldPos)
                }
                if word == "public" || word == "private" || word == "fileprivate" || word == "mutating" {
                    var afterMod = afterWord
                    try Spaces().parse(&afterMod)
                    if LilaLexicon.peekWord(afterMod)?.word == "deinit" {
                        throw LilaSyntaxError("'deinit' cannot be marked '\(word)'", at: fieldPos)
                    }
                    if word == "fileprivate" {
                        throw LilaSyntaxError("'fileprivate' can only be used on module-level declarations, not struct fields", at: fieldPos)
                    }
                }
            }
            let fName = try Name(role: "field name").parse(&input)
            guard !seenFields.contains(fName) else {
                throw LilaSyntaxError("duplicate field name '\(fName)'", at: fieldPos)
            }
            seenFields.insert(fName)
            try Spaces().parse(&input)
            try Symbol(":").parse(&input)
            try Spaces().parse(&input)
            let fType = try TypeAnnotation().parse(&input)
            fields.append(LilaStructField(name: fName, type: fType))

            var commaProbe = input
            try Spaces(includesLineBreaks: false).parse(&commaProbe)
            var consumedComma = false
            if commaProbe.first == "," {
                input = commaProbe.dropFirst()
                consumedComma = true
            }
            let separators = try StatementSeparators().parse(&input)
            if isAtBlockClose(input) { break }
            guard consumedComma || separators > 0 else {
                throw LilaSyntaxError("expected ',', ';', or newline between struct fields", at: input)
            }
        }
        try BlockClose().parse(&input)
        return .structDecl(visibility: visibility, isLocal: isLocal, name: name, typeParams: typeParams, conformances: conformances, fields: fields, deinitBody: deinitBody)
    }
}

/// `[public|private] [synchronized | isolated | local] object Name [<T, ...>] [implements ...] { members }`
struct ObjectDeclarationParser: Parser {
    var visibility: LilaVisibility = .private
    var annotations = LilaAnnotations.empty
    var isSynchronized: Bool = false
    var isIsolated: Bool = false
    var isLocal: Bool = false

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try parseObject(&input)
    }

    private func parseObject(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("object").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "object name", disallowContextualTypeKeywords: true).parse(&input)
        let typeParams = try parseOptionalGenericParams(&input)
        let conformances = try parseOptionalConformances(&input)

        try BlockOpen().parse(&input)

        var associatedTypes: [LilaAssociatedTypeBinding] = []
        var fields: [LilaObjectField] = []
        var initializer: LilaObjectInit? = nil
        var deinitDecl: LilaObjectDeinit? = nil
        var methods: [LilaObjectMethod] = []
        var operators: [LilaOperatorDecl] = []
        var seenMembers = Set<String>()
        var seenAssocTypes = Set<String>()
        var seenOperators = Set<ParserOperatorKey>()

        let firstSep = LilaLexicon.scanStatementSeparatorsCapturingDoc(&input, allowSameLineDoc: true)
        if let errPos = firstSep.errorPos {
            throw LilaSyntaxError("unterminated block comment", at: input[errPos...])
        }
        var pendingDoc = firstSep.docComment
        while !isAtBlockClose(input) {
            try Spaces().parse(&input)
            var memberAnnotations = LilaAnnotations.empty
            if input.first == "@" {
                memberAnnotations = try AnnotationListParser(allowNewlinesBetween: true).parse(&input)
                try Spaces().parse(&input)
            }

            var explicitVisibility: LilaVisibility? = nil
            var visPos = input
            if let (firstWord, rest) = LilaLexicon.peekWord(input),
               firstWord == "public" || firstWord == "private" || firstWord == "fileprivate" || firstWord == "isolated" {
                visPos = input
                switch firstWord {
                case "public": explicitVisibility = .public
                case "private": explicitVisibility = .private
                case "fileprivate":
                    throw LilaSyntaxError("'fileprivate' can only be used on module-level declarations, not object members", at: input)
                case "isolated": explicitVisibility = .isolated
                default: break
                }
                input = rest
                try Spaces().parse(&input)
            }

            guard let memberFirst = input.first, LilaLexicon.isIdentifierStart(memberFirst) else {
                throw LilaSyntaxError(
                    "expected member declaration ('let', 'var', 'fn', 'mutating fn', 'operator', or 'type')",
                    at: input
                )
            }
            var kwProbe = input
            let kw = try Word().parse(&kwProbe)

            switch kw {
            case "public", "private", "isolated":
                throw LilaSyntaxError(
                    "'isolated', 'private', and 'public' are mutually exclusive visibility modifiers",
                    at: input
                )

            case "type":
                if !memberAnnotations.isEmpty {
                    throw LilaSyntaxError("annotations cannot be applied to associated type binding", at: input)
                }
                if explicitVisibility != nil {
                    throw LilaSyntaxError("visibility modifier cannot be used on associated type binding", at: input)
                }
                input = kwProbe
                try Spaces().parse(&input)
                let assocPos = input
                let assocName = try Name(role: "associated type name", disallowContextualTypeKeywords: true).parse(&input)
                guard !seenAssocTypes.contains(assocName) else {
                    throw LilaSyntaxError("duplicate associated type '\(assocName)' in object '\(name)'", at: assocPos)
                }
                seenAssocTypes.insert(assocName)
                try Spaces().parse(&input)
                guard input.first == "=" && !input.hasPrefix("==") else {
                    throw LilaSyntaxError("expected '=' in associated type binding", at: input)
                }
                input = input.dropFirst()
                try Spaces().parse(&input)
                let boundType = try TypeAnnotation().parse(&input)
                associatedTypes.append(LilaAssociatedTypeBinding(name: assocName, type: boundType))

            case "let", "var":
                if !memberAnnotations.isEmpty {
                    throw LilaSyntaxError("annotations cannot be applied to field requirements", at: input)
                }
                let isMutable = (kw == "var")
                input = kwProbe
                try Spaces().parse(&input)
                let fieldPos = input
                let fieldName = try Name(role: "field name").parse(&input)
                guard !seenMembers.contains(fieldName) else {
                    throw LilaSyntaxError("duplicate member name '\(fieldName)' in object '\(name)'", at: fieldPos)
                }
                seenMembers.insert(fieldName)
                try Spaces().parse(&input)
                try Symbol(":").parse(&input)
                try Spaces().parse(&input)
                let fieldType = try TypeAnnotation().parse(&input)

                var defaultValue: LilaExpr? = nil
                var defaultProbe = input
                try Spaces(includesLineBreaks: false).parse(&defaultProbe)
                if defaultProbe.hasPrefix(":=") {
                    defaultProbe = defaultProbe.dropFirst(2)
                    input = defaultProbe
                    defaultValue = try ExpressionParser().parse(&input)
                }

                fields.append(LilaObjectField(
                    visibility: explicitVisibility ?? .isolated,
                    isMutable: isMutable,
                    name: fieldName,
                    type: fieldType,
                    defaultValue: defaultValue,
                    docComment: pendingDoc
                ))

            case "mutating", "fn":
                if explicitVisibility == .isolated {
                    throw LilaSyntaxError("'isolated' can only be used on object fields, not methods or initializers", at: visPos)
                }
                var isMutating = false
                if kw == "mutating" {
                    isMutating = true
                    input = kwProbe
                    try Spaces().parse(&input)
                    if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "operator" {
                        throw LilaSyntaxError("'operator' cannot be marked 'mutating'", at: input)
                    }
                    if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "deinit" {
                        throw LilaSyntaxError("'deinit' cannot be marked 'mutating'", at: input)
                    }
                    try Keyword("fn").parse(&input)
                } else {
                    input = kwProbe
                }
                try Spaces().parse(&input)
                let memberPos = input
                if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "deinit" {
                    throw LilaSyntaxError("'deinit' cannot be declared with 'fn'; write 'deinit { ... }'", at: memberPos)
                }
                if let (nextWord, restAfterInit) = LilaLexicon.peekWord(input), nextWord == "init" {
                    if isMutating {
                        throw LilaSyntaxError("'init' cannot be marked 'mutating'", at: memberPos)
                    }
                    guard initializer == nil else {
                        throw LilaSyntaxError("duplicate 'init' in object '\(name)'", at: memberPos)
                    }
                    input = restAfterInit
                    let params = try ParamListParser().parse(&input)
                    var retProbe = input
                    try Spaces().parse(&retProbe)
                    if retProbe.hasPrefix("->") {
                        throw LilaSyntaxError("'init' cannot specify a return type", at: retProbe)
                    }
                    let body = try BlockParser().parse(&input)
                    let whereDecls = try parseOptionalWhereClause(&input)
                    initializer = LilaObjectInit(
                        annotations: memberAnnotations,
                        visibility: explicitVisibility ?? .public,
                        params: params,
                        body: body,
                        whereDecls: whereDecls,
                        docComment: pendingDoc
                    )
                } else {
                    let methodName = try Name(role: "method name").parse(&input)
                    guard !seenMembers.contains(methodName) else {
                        throw LilaSyntaxError("duplicate member name '\(methodName)' in object '\(name)'", at: memberPos)
                    }
                    seenMembers.insert(methodName)
                    let methodVis = explicitVisibility ?? .private
                    let params = try ParamListParser().parse(&input)
                    let (returnType, hasExplicitReturnType) = try parseOptionalReturnTypeWithFlag(&input)
                    let body = try parseFunctionBody(&input, hasExplicitReturnType: hasExplicitReturnType)
                    let whereDecls = try parseOptionalWhereClause(&input)
                    methods.append(LilaObjectMethod(
                        annotations: memberAnnotations,
                        visibility: methodVis,
                        isMutating: isMutating,
                        name: methodName,
                        params: params,
                        returnType: returnType,
                        body: body,
                        whereDecls: whereDecls,
                        docComment: pendingDoc
                    ))
                }

            case "deinit":
                if explicitVisibility != nil {
                    throw LilaSyntaxError("'deinit' cannot have a visibility modifier ('public', 'private', or 'isolated')", at: visPos)
                }
                if memberAnnotations.isPure {
                    throw LilaSyntaxError("'deinit' cannot be marked '@pure'", at: input)
                }
                guard deinitDecl == nil else {
                    throw LilaSyntaxError("duplicate 'deinit' block in object '\(name)'", at: input)
                }
                input = kwProbe
                try Spaces().parse(&input)
                if input.first == "(" {
                    throw LilaSyntaxError("'deinit' takes no parameters", at: input)
                }
                if input.hasPrefix("->") {
                    throw LilaSyntaxError("'deinit' cannot specify a return type", at: input)
                }
                let body = try BlockParser().parse(&input)
                let whereDecls = try parseOptionalWhereClause(&input)
                deinitDecl = LilaObjectDeinit(annotations: memberAnnotations, body: body, whereDecls: whereDecls)

            case "operator":
                if explicitVisibility == .isolated {
                    throw LilaSyntaxError("'isolated' can only be used on object fields, not operators", at: visPos)
                }
                input = kwProbe
                let opPos = input
                let op = try OperatorSymbolParser().parse(&input)
                let params = try ParamListParser().parse(&input)
                try validateOperatorSignature(op: op, paramCount: params.count, at: opPos)
                let key = ParserOperatorKey(op: op, arity: params.count)
                guard !seenOperators.contains(key) else {
                    throw LilaSyntaxError("duplicate operator '\(op.rawValue)' in object '\(name)'", at: opPos)
                }
                seenOperators.insert(key)

                let returnType = try parseRequiredOperatorReturnType(
                    &input,
                    missingArrowMessage: "expected '->' and return type in operator declaration"
                )
                let body = try parseFunctionBody(&input, hasExplicitReturnType: true)
                let whereDecls = try parseOptionalWhereClause(&input)
                operators.append(LilaOperatorDecl(
                    annotations: memberAnnotations,
                    visibility: explicitVisibility ?? .private,
                    op: op,
                    params: params,
                    returnType: returnType,
                    body: body,
                    whereDecls: whereDecls,
                    docComment: pendingDoc
                ))

            default:
                throw LilaSyntaxError(
                    "expected member declaration ('let', 'var', 'fn', 'mutating fn', 'operator', or 'type'), found '\(kw)'",
                    at: input
                )
            }

            let sep = LilaLexicon.scanStatementSeparatorsCapturingDoc(&input, allowSameLineDoc: false)
            if let errPos = sep.errorPos {
                throw LilaSyntaxError("unterminated block comment", at: input[errPos...])
            }
            if isAtBlockClose(input) { break }
            guard sep.count > 0 else {
                throw LilaSyntaxError("expected end of object member (newline or ';')", at: input)
            }
            pendingDoc = sep.docComment
        }

        try BlockClose().parse(&input)
        let whereDecls = try parseOptionalWhereClause(&input)
        return .objectDecl(
            visibility: visibility,
            annotations: annotations,
            isSynchronized: isSynchronized,
            isIsolated: isIsolated,
            isLocal: isLocal,
            name: name,
            typeParams: typeParams,
            conformances: conformances,
            associatedTypes: associatedTypes,
            fields: fields,
            initializer: initializer,
            deinitDecl: deinitDecl,
            methods: methods,
            operators: operators,
            whereDecls: whereDecls
        )
    }
}

/// `[public|private] newtype NewTypeName = ExistingType [implements ...]`
struct NewtypeDeclarationParser: Parser {
    var visibility: LilaVisibility = .private

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("newtype").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "newtype name", disallowContextualTypeKeywords: true).parse(&input)
        try Spaces().parse(&input)
        guard input.first == "=" && !input.hasPrefix("==") else {
            throw LilaSyntaxError("expected '=' in newtype declaration", at: input)
        }
        input = input.dropFirst()
        try Spaces().parse(&input)
        let underlying = try TypeAnnotation().parse(&input)
        let conformances = try parseOptionalConformances(&input)

        return .newtypeDecl(visibility: visibility, name: name, underlyingType: underlying, conformances: conformances)
    }
}

/// `[public|private] alias AliasName = ExistingName | GenericType<...>`
struct AliasDeclarationParser: Parser {
    var visibility: LilaVisibility = .private

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("alias").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "alias name", disallowContextualTypeKeywords: true).parse(&input)
        let aliasParams = try parseOptionalGenericParams(&input, allowComptime: true, allowConstraints: false)
        try Spaces().parse(&input)
        guard input.first == "=" && !input.hasPrefix("==") else {
            throw LilaSyntaxError("expected '=' in alias declaration", at: input)
        }
        input = input.dropFirst()
        try Spaces().parse(&input)
        if !aliasParams.isEmpty {
            let target = try TypeAnnotation().parse(&input)
            return .genericAliasDecl(visibility: visibility, name: name, typeParams: aliasParams, targetType: target)
        }
        var typeProbe = input
        if input.first == "(" || input.first == "@" {
            let fnType = try TypeAnnotation().parse(&input)
            return .aliasTypeDecl(visibility: visibility, name: name, targetType: fnType)
        }
        if let (firstWord, afterWord) = LilaLexicon.peekWord(input),
           TypeAnnotation.pointerModifierWords.contains(String(firstWord)) {
            var afterMod = afterWord
            let beforeSpace = afterMod.startIndex
            if LilaLexicon.skipSpacesNonThrowing(&afterMod, includesLineBreaks: false),
               afterMod.startIndex > beforeSpace,
               let nextCh = afterMod.first,
               LilaLexicon.isIdentifierStart(nextCh) || nextCh == "(" || nextCh == "@" {
                let ptrType = try TypeAnnotation().parse(&input)
                return .aliasTypeDecl(visibility: visibility, name: name, targetType: ptrType)
            }
        }
        let target = try Name(role: "alias target").parse(&input)
        var afterTarget = input
        try Spaces(includesLineBreaks: false).parse(&afterTarget)
        if afterTarget.first == "<" {
            let fullType = try TypeAnnotation().parse(&typeProbe)
            input = typeProbe
            return .aliasTypeDecl(visibility: visibility, name: name, targetType: fullType)
        }
        if afterTarget.first == "." && !afterTarget.hasPrefix("..") {
            var pathProbe = afterTarget
            var segments = [target]
            while pathProbe.first == "." && !pathProbe.hasPrefix("..") {
                pathProbe = pathProbe.dropFirst()
                try Spaces(includesLineBreaks: false).parse(&pathProbe)
                segments.append(try Name(role: "alias target").parse(&pathProbe))
                try Spaces(includesLineBreaks: false).parse(&pathProbe)
            }
            if pathProbe.first == "<" {
                let fullType = try TypeAnnotation().parse(&typeProbe)
                input = typeProbe
                return .aliasTypeDecl(visibility: visibility, name: name, targetType: fullType)
            }
            input = pathProbe
            return .aliasDecl(visibility: visibility, name: name, target: segments.joined(separator: "."))
        }
        return .aliasDecl(visibility: visibility, name: name, target: target)
    }
}

/// `[public|private] [sealed] typespec Name [<T, ...>] [for TypeA, TypeB] [= TypespecExpr]`
struct TypespecDeclarationParser: Parser {
    var visibility: LilaVisibility = .private
    var isSealed = false

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("typespec").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "typespec name", disallowContextualTypeKeywords: true).parse(&input)

        let typeParams = try parseOptionalGenericParams(&input, allowComptime: false)

        var permittedTypes: [String]? = nil
        var forProbe = input
        try Spaces(includesLineBreaks: false).parse(&forProbe)
        let forPos = forProbe
        if let (forWord, restAfterFor) = LilaLexicon.peekWord(forProbe), forWord == "for" {
            forProbe = restAfterFor
            guard isSealed else {
                throw LilaSyntaxError("'for' permitted-type list can only be used on a 'sealed typespec'", at: forPos)
            }
            var allowed: [String] = []
            var seen = Set<String>()
            while true {
                try Spaces(includesLineBreaks: false).parse(&forProbe)
                let pos = forProbe
                let tName = try parseDottedModulePath(&forProbe, role: "permitted type name").joined(separator: ".")
                if seen.contains(tName) {
                    throw LilaSyntaxError("duplicate type '\(tName)' in 'for' list", at: pos)
                }
                seen.insert(tName)
                allowed.append(tName)

                var commaProbe = forProbe
                try Spaces(includesLineBreaks: false).parse(&commaProbe)
                if commaProbe.first == "," {
                    commaProbe = commaProbe.dropFirst()
                    try Spaces(includesLineBreaks: true).parse(&commaProbe)
                    forProbe = commaProbe
                } else {
                    break
                }
            }
            input = forProbe
            permittedTypes = allowed
        }

        var eqProbe = input
        try Spaces(includesLineBreaks: false).parse(&eqProbe)
        var body: LilaTypespecExpr? = nil
        if eqProbe.first == "=" && !eqProbe.hasPrefix("==") {
            eqProbe = eqProbe.dropFirst()
            try Spaces(includesLineBreaks: true).parse(&eqProbe)
            body = try TypespecExprParser(multiline: false).parse(&eqProbe)
            input = eqProbe
        }

        return .typespecDecl(
            visibility: visibility,
            name: name,
            isSealed: isSealed,
            typeParams: typeParams,
            permittedTypes: permittedTypes,
            body: body
        )
    }
}

/// `[public|private] union Name [<T, ...>] [implements ...] = [|] Variant1(...) | Variant2 [{ ... }]`
struct UnionDeclarationParser: Parser {
    var visibility: LilaVisibility = .private
    var annotations: LilaAnnotations = .empty
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try parseUnion(&input)
    }

    private func parseUnion(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("union").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "union name", disallowContextualTypeKeywords: true).parse(&input)
        let typeParams = try parseOptionalGenericParams(&input)
        let conformances = try parseOptionalConformances(&input)

        try Spaces().parse(&input)
        guard input.first == "=" && !input.hasPrefix("==") else {
            throw LilaSyntaxError("expected '=' in union declaration", at: input)
        }
        input = input.dropFirst()
        try Spaces(includesLineBreaks: true).parse(&input)
        if input.hasPrefix("||") {
            throw LilaSyntaxError("use '|' for union variants, not '||'", at: input)
        }
        if input.first == "|" {
            input = input.dropFirst()
            try Spaces(includesLineBreaks: true).parse(&input)
        }

        var variants: [LilaUnionVariant] = []
        var seenVariants = Set<String>()
        while true {
            let variantPos = input
            let variantName = try Name(role: "variant name").parse(&input)
            guard !seenVariants.contains(variantName) else {
                throw LilaSyntaxError("duplicate variant '\(variantName)' in union '\(name)'", at: variantPos)
            }
            seenVariants.insert(variantName)

            var fields: [LilaStructField] = []
            var parenProbe = input
            try Spaces(includesLineBreaks: false).parse(&parenProbe)
            if parenProbe.first == "(" {
                input = parenProbe
                fields = try parseVariantFields(&input)
            }
            variants.append(LilaUnionVariant(name: variantName, fields: fields))

            var barProbe = input
            try Spaces(includesLineBreaks: true).parse(&barProbe)
            if barProbe.hasPrefix("||") {
                throw LilaSyntaxError("use '|' to separate union variants, not '||'", at: barProbe)
            }
            if barProbe.first == "|" {
                barProbe = barProbe.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&barProbe)
                input = barProbe
                continue
            }
            break
        }

        var associatedTypes: [LilaAssociatedTypeBinding] = []
        var methods: [LilaObjectMethod] = []
        var operators: [LilaOperatorDecl] = []
        var blockProbe = input
        try Spaces(includesLineBreaks: true).parse(&blockProbe)
        if blockProbe.first == LilaLexicon.blockOpen {
            input = blockProbe
            (associatedTypes, methods, operators) = try parseUnionMembers(
                unionName: name,
                variantNames: seenVariants,
                input: &input
            )
        }

        return .unionDecl(
            visibility: visibility,
            annotations: annotations,
            name: name,
            typeParams: typeParams,
            conformances: conformances,
            variants: variants,
            associatedTypes: associatedTypes,
            methods: methods,
            operators: operators
        )
    }

    private func parseUnionMembers(
        unionName: String,
        variantNames: Set<String>,
        input: inout Substring
    ) throws -> ([LilaAssociatedTypeBinding], [LilaObjectMethod], [LilaOperatorDecl]) {
        try BlockOpen().parse(&input)

        var associatedTypes: [LilaAssociatedTypeBinding] = []
        var methods: [LilaObjectMethod] = []
        var operators: [LilaOperatorDecl] = []
        var seenMembers = Set<String>()
        var seenAssocTypes = Set<String>()
        var seenOperators = Set<ParserOperatorKey>()

        let firstSep = LilaLexicon.scanStatementSeparatorsCapturingDoc(&input, allowSameLineDoc: true)
        if let errPos = firstSep.errorPos {
            throw LilaSyntaxError("unterminated block comment", at: input[errPos...])
        }
        var pendingDoc = firstSep.docComment
        while !isAtBlockClose(input) {
            try Spaces().parse(&input)
            var memberAnnotations = LilaAnnotations.empty
            if input.first == "@" {
                memberAnnotations = try AnnotationListParser(allowNewlinesBetween: true).parse(&input)
                try Spaces().parse(&input)
            }

            var explicitVisibility: LilaVisibility? = nil
            var visPos = input
            if let (firstWord, rest) = LilaLexicon.peekWord(input),
               firstWord == "public" || firstWord == "private" || firstWord == "fileprivate" || firstWord == "isolated" {
                visPos = input
                switch firstWord {
                case "public": explicitVisibility = .public
                case "private": explicitVisibility = .private
                case "fileprivate":
                    throw LilaSyntaxError("'fileprivate' can only be used on module-level declarations, not union members", at: input)
                case "isolated":
                    throw LilaSyntaxError("'isolated' is not supported on union members", at: input)
                default: break
                }
                input = rest
                try Spaces().parse(&input)
            }

            guard let memberFirst = input.first, LilaLexicon.isIdentifierStart(memberFirst) else {
                throw LilaSyntaxError(
                    "expected union member declaration ('fn', 'operator', or 'type')",
                    at: input
                )
            }
            var kwProbe = input
            let kw = try Word().parse(&kwProbe)

            switch kw {
            case "public", "private", "isolated":
                throw LilaSyntaxError(
                    "'isolated', 'private', and 'public' are mutually exclusive visibility modifiers",
                    at: input
                )

            case "type":
                if !memberAnnotations.isEmpty {
                    throw LilaSyntaxError("annotations cannot be applied to associated type binding", at: input)
                }
                if explicitVisibility != nil {
                    throw LilaSyntaxError("visibility modifier cannot be used on associated type binding", at: input)
                }
                input = kwProbe
                try Spaces().parse(&input)
                let assocPos = input
                let assocName = try Name(role: "associated type name", disallowContextualTypeKeywords: true).parse(&input)
                guard !seenAssocTypes.contains(assocName) else {
                    throw LilaSyntaxError("duplicate associated type '\(assocName)' in union '\(unionName)'", at: assocPos)
                }
                seenAssocTypes.insert(assocName)
                try Spaces().parse(&input)
                guard input.first == "=" && !input.hasPrefix("==") else {
                    throw LilaSyntaxError("expected '=' in associated type binding", at: input)
                }
                input = input.dropFirst()
                try Spaces().parse(&input)
                let boundType = try TypeAnnotation().parse(&input)
                associatedTypes.append(LilaAssociatedTypeBinding(name: assocName, type: boundType))

            case "let", "var":
                throw LilaSyntaxError("stored fields are not supported on unions; attach fields to variants instead", at: visPos)

            case "mutating":
                throw LilaSyntaxError("mutating methods are not supported on unions; union methods are read-only", at: input)

            case "deinit":
                throw LilaSyntaxError("'deinit' is not supported on unions", at: input)

            case "fn":
                input = kwProbe
                try Spaces().parse(&input)
                let memberPos = input
                if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "init" {
                    throw LilaSyntaxError("'init' is not supported on unions; construct variants directly", at: memberPos)
                }
                if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "deinit" {
                    throw LilaSyntaxError("'deinit' is not supported on unions", at: memberPos)
                }
                let methodName = try Name(role: "method name").parse(&input)
                guard !variantNames.contains(methodName) else {
                    throw LilaSyntaxError("method '\(methodName)' in union '\(unionName)' conflicts with variant '\(methodName)'", at: memberPos)
                }
                guard !seenMembers.contains(methodName) else {
                    throw LilaSyntaxError("duplicate member name '\(methodName)' in union '\(unionName)'", at: memberPos)
                }
                seenMembers.insert(methodName)
                let params = try ParamListParser().parse(&input)
                let (returnType, hasExplicitReturnType) = try parseOptionalReturnTypeWithFlag(&input)
                let body = try parseFunctionBody(&input, hasExplicitReturnType: hasExplicitReturnType)
                let whereDecls = try parseOptionalWhereClause(&input)
                methods.append(LilaObjectMethod(
                    annotations: memberAnnotations,
                    visibility: explicitVisibility ?? .private,
                    isMutating: false,
                    name: methodName,
                    params: params,
                    returnType: returnType,
                    body: body,
                    whereDecls: whereDecls,
                    docComment: pendingDoc
                ))

            case "operator":
                input = kwProbe
                let opPos = input
                let op = try OperatorSymbolParser().parse(&input)
                let params = try ParamListParser().parse(&input)
                try validateOperatorSignature(op: op, paramCount: params.count, at: opPos)
                let key = ParserOperatorKey(op: op, arity: params.count)
                guard !seenOperators.contains(key) else {
                    throw LilaSyntaxError("duplicate operator '\(op.rawValue)' in union '\(unionName)'", at: opPos)
                }
                seenOperators.insert(key)

                let returnType = try parseRequiredOperatorReturnType(
                    &input,
                    missingArrowMessage: "expected '->' and return type in operator declaration"
                )
                let body = try parseFunctionBody(&input, hasExplicitReturnType: true)
                let whereDecls = try parseOptionalWhereClause(&input)
                operators.append(LilaOperatorDecl(
                    annotations: memberAnnotations,
                    visibility: explicitVisibility ?? .private,
                    op: op,
                    params: params,
                    returnType: returnType,
                    body: body,
                    whereDecls: whereDecls,
                    docComment: pendingDoc
                ))

            default:
                throw LilaSyntaxError(
                    "expected union member declaration ('fn', 'operator', or 'type'), found '\(kw)'",
                    at: input
                )
            }

            let sep = LilaLexicon.scanStatementSeparatorsCapturingDoc(&input, allowSameLineDoc: false)
            if let errPos = sep.errorPos {
                throw LilaSyntaxError("unterminated block comment", at: input[errPos...])
            }
            if isAtBlockClose(input) { break }
            guard sep.count > 0 else {
                throw LilaSyntaxError("expected end of union member (newline or ';')", at: input)
            }
            pendingDoc = sep.docComment
        }

        try BlockClose().parse(&input)
        return (associatedTypes, methods, operators)
    }

    private func parseVariantFields(_ input: inout Substring) throws -> [LilaStructField] {
        try Symbol("(").parse(&input)
        try Spaces(includesLineBreaks: true).parse(&input)
        var fields: [LilaStructField] = []
        var seenFields = Set<String>()
        if input.first != ")" {
            while true {
                try Spaces(includesLineBreaks: true).parse(&input)
                let fieldPos = input
                let fieldName = try Name(role: "field name").parse(&input)
                guard !seenFields.contains(fieldName) else {
                    throw LilaSyntaxError("duplicate field name '\(fieldName)'", at: fieldPos)
                }
                seenFields.insert(fieldName)
                try Spaces(includesLineBreaks: true).parse(&input)
                try Symbol(":").parse(&input)
                try Spaces(includesLineBreaks: true).parse(&input)
                let fieldType = try TypeAnnotation().parse(&input)
                fields.append(LilaStructField(name: fieldName, type: fieldType))
                try Spaces(includesLineBreaks: true).parse(&input)
                if input.first == "," {
                    input = input.dropFirst()
                    try Spaces(includesLineBreaks: true).parse(&input)
                    if input.first == ")" {
                        input = input.dropFirst()
                        break
                    }
                } else if input.first == ")" {
                    input = input.dropFirst()
                    break
                } else {
                    throw LilaSyntaxError("expected ',' or ')' in variant field list", at: input)
                }
            }
        } else {
            input = input.dropFirst()
        }
        return fields
    }
}

/// Parses a match arm pattern: `_`, `true`, `false`, int/string literals, `Name`, `Variant(p1, p2)`, or `[Mod.]Union.Variant(p1, p2)`.
struct PatternParser: Parser {
    var multiline = false

    func parse(_ input: inout Substring) throws -> LilaPattern {
        try Spaces(includesLineBreaks: multiline).parse(&input)
        guard let first = input.first else {
            throw LilaSyntaxError("expected pattern", at: input)
        }
        if first == "\"" {
            return .stringLiteral(try StringLiteral().parse(&input))
        }
        if first == "-" || LilaLexicon.isDigit(first) {
            let start = input
            let expr = try NumericLiteral().parse(&input)
            guard case .intLiteral(let raw) = expr else {
                throw LilaSyntaxError("floating-point literals are not supported in patterns", at: start)
            }
            guard let val = LilaNumericLiteralParser.parseSigned(raw, as: Int64.self) else {
                throw LilaSyntaxError("integer literal '\(raw)' is out of range for pattern matching", at: start)
            }
            return .intLiteral(val)
        }
        guard LilaLexicon.isIdentifierStart(first) else {
            throw LilaSyntaxError("expected pattern", at: input)
        }
        var wordProbe = input
        let rawWord = try Word().parse(&wordProbe)
        if rawWord == "_" {
            input = wordProbe
            return .wildcard
        }
        if rawWord == "true" {
            input = wordProbe
            return .boolLiteral(true)
        }
        if rawWord == "false" {
            input = wordProbe
            return .boolLiteral(false)
        }

        var segments = [try Name(role: "pattern").parse(&input)]
        var probe = input
        try Spaces(includesLineBreaks: false).parse(&probe)

        while probe.first == "." && !probe.hasPrefix("..") {
            probe = probe.dropFirst()
            try Spaces(includesLineBreaks: false).parse(&probe)
            let seg = try Name(role: "variant name").parse(&probe)
            segments.append(seg)
            input = probe
            try Spaces(includesLineBreaks: false).parse(&probe)
        }

        if segments.count >= 2 {
            let typeName = segments.dropLast().joined(separator: ".")
            let variantName = segments.last!
            var subpatterns: [LilaPattern] = []
            if probe.first == "(" {
                subpatterns = try parseSubpatterns(&probe)
                input = probe
            }
            return .variant(typeName: typeName, name: variantName, subpatterns: subpatterns)
        } else if probe.first == "(" {
            let subpatterns = try parseSubpatterns(&probe)
            input = probe
            return .variant(typeName: nil, name: segments[0], subpatterns: subpatterns)
        }

        return .identifier(segments[0])
    }

    private func parseSubpatterns(_ input: inout Substring) throws -> [LilaPattern] {
        try Symbol("(").parse(&input)
        try Spaces(includesLineBreaks: true).parse(&input)
        var subs: [LilaPattern] = []
        if input.first == ")" {
            input = input.dropFirst()
            return subs
        }
        while true {
            subs.append(try PatternParser(multiline: true).parse(&input))
            try Spaces(includesLineBreaks: true).parse(&input)
            if input.first == "," {
                input = input.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&input)
                if input.first == ")" {
                    input = input.dropFirst()
                    break
                }
            } else if input.first == ")" {
                input = input.dropFirst()
                break
            } else {
                throw LilaSyntaxError("expected ',' or ')' in pattern", at: input)
            }
        }
        return subs
    }
}

private func parseOptionalMatchGuard(_ input: inout Substring) throws -> LilaExpr? {
    try Spaces().parse(&input)
    if let (word, afterIf) = LilaLexicon.peekWord(input), word == "if" {
        input = afterIf
        let guardExpr = try ExpressionParser(multiline: false).parse(&input)
        try Spaces().parse(&input)
        return guardExpr
    }
    return nil
}

private func consumeMatchArmSeparator(_ input: inout Substring) throws -> Bool {
    let separators = try StatementSeparators().parse(&input)
    var commaProbe = input
    try Spaces(includesLineBreaks: false).parse(&commaProbe)
    var consumedComma = false
    if commaProbe.first == "," {
        input = commaProbe.dropFirst()
        _ = try StatementSeparators().parse(&input)
        consumedComma = true
    }
    if isAtBlockClose(input) { return false }
    guard separators > 0 || consumedComma else {
        throw LilaSyntaxError("expected newline, ';', or ',' between match arms", at: input)
    }
    return true
}

/// `match expr { Pattern [if guard] => { ... } | expr ... }`
struct MatchStatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("match").parse(&input)
        let subject = try ExpressionParser().parse(&input)
        try BlockOpen().parse(&input)

        var arms: [LilaMatchArm] = []
        _ = try StatementSeparators().parse(&input)
        while !isAtBlockClose(input) {
            let pattern = try PatternParser(multiline: false).parse(&input)
            let guardExpr = try parseOptionalMatchGuard(&input)
            try Symbol("=>").parse(&input)
            try Spaces().parse(&input)
            let body: [LilaStmt]
            if input.first == LilaLexicon.blockOpen {
                body = try BlockParser().parse(&input)
            } else {
                let expr = try ExpressionParser(multiline: false).parse(&input)
                body = [.expr(expr)]
            }
            arms.append(LilaMatchArm(pattern: pattern, guardExpr: guardExpr, body: body))
            if try !consumeMatchArmSeparator(&input) { break }
        }

        try BlockClose().parse(&input)
        return .matchStmt(subject: subject, arms: arms)
    }
}

/// `match expr { Pattern [if guard] => expr | { ... } ... }` in expression position.
struct MatchExpressionParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaExpr {
        try Spaces().parse(&input)
        try Keyword("match").parse(&input)
        let subject = try ExpressionParser(multiline: false).parse(&input)
        try BlockOpen().parse(&input)

        var arms: [LilaMatchExprArm] = []
        _ = try StatementSeparators().parse(&input)
        while !isAtBlockClose(input) {
            let pattern = try PatternParser(multiline: false).parse(&input)
            let guardExpr = try parseOptionalMatchGuard(&input)
            try Symbol("=>").parse(&input)
            try Spaces().parse(&input)
            let statements: [LilaStmt]
            let valueExpr: LilaExpr?
            if input.first == LilaLexicon.blockOpen {
                let blockStmts = try BlockParser().parse(&input)
                if let last = blockStmts.last, case .expr(let tailExpr) = last {
                    statements = Array(blockStmts.dropLast())
                    valueExpr = tailExpr
                } else {
                    statements = blockStmts
                    valueExpr = nil
                }
            } else {
                statements = []
                valueExpr = try ExpressionParser(multiline: false).parse(&input)
            }
            arms.append(LilaMatchExprArm(pattern: pattern, guardExpr: guardExpr, statements: statements, valueExpr: valueExpr))
            if try !consumeMatchArmSeparator(&input) { break }
        }

        try BlockClose().parse(&input)
        return .matchExpr(subject: subject, arms: arms)
    }
}

private func parseAfterSynchronizedKeyword(
    visibility: LilaVisibility,
    annotations: LilaAnnotations,
    input: inout Substring
) throws -> LilaStmt {
    try Spaces().parse(&input)
    try Keyword("synchronized").parse(&input)
    try Spaces().parse(&input)
    if input.first == "@" {
        throw LilaSyntaxError("annotations must appear before 'synchronized' (e.g. '@sideEffects(none) synchronized object ...')", at: input)
    }
    guard let nextFirst = input.first, LilaLexicon.isIdentifierStart(nextFirst),
          let (nextWord, _) = LilaLexicon.peekWord(input) else {
        throw LilaSyntaxError("'synchronized' can only modify 'object'", at: input)
    }
    switch nextWord {
    case "public", "private", "fileprivate":
        throw LilaSyntaxError("'\(nextWord)' must appear before 'synchronized' (e.g. '@sideEffects(none) \(nextWord) synchronized object ...')", at: input)
    case "isolated":
        throw LilaSyntaxError("'synchronized' and 'isolated' cannot be combined on the same 'object' declaration", at: input)
    case "local":
        throw LilaSyntaxError("'synchronized' and 'local' cannot be combined on the same 'object' declaration", at: input)
    case "object":
        return try ObjectDeclarationParser(visibility: visibility, annotations: annotations, isSynchronized: true).parse(&input)
    default:
        throw LilaSyntaxError("'synchronized' can only modify 'object'", at: input)
    }
}

private func parseAfterIsolatedKeyword(
    visibility: LilaVisibility,
    annotations: LilaAnnotations,
    input: inout Substring
) throws -> LilaStmt {
    try Spaces().parse(&input)
    try Keyword("isolated").parse(&input)
    try Spaces().parse(&input)
    if input.first == "@" {
        throw LilaSyntaxError("annotations must appear before 'isolated' (e.g. '@sideEffects(none) isolated object ...')", at: input)
    }
    guard let nextFirst = input.first, LilaLexicon.isIdentifierStart(nextFirst),
          let (nextWord, _) = LilaLexicon.peekWord(input) else {
        throw LilaSyntaxError("'isolated' can only modify 'object' or 'ptr'", at: input)
    }
    switch nextWord {
    case "public", "private", "fileprivate":
        throw LilaSyntaxError("'\(nextWord)' must appear before 'isolated' (e.g. '\(nextWord) isolated object ...')", at: input)
    case "synchronized":
        throw LilaSyntaxError("'isolated' and 'synchronized' cannot be combined on the same 'object' declaration", at: input)
    case "local":
        throw LilaSyntaxError("'isolated' and 'local' cannot be combined on the same 'object' declaration", at: input)
    case "object":
        return try ObjectDeclarationParser(visibility: visibility, annotations: annotations, isSynchronized: false, isIsolated: true).parse(&input)
    default:
        throw LilaSyntaxError("'isolated' can only modify 'object' or 'ptr'", at: input)
    }
}

private func parseAfterLocalKeyword(
    visibility: LilaVisibility,
    annotations: LilaAnnotations,
    input: inout Substring
) throws -> LilaStmt {
    try Spaces().parse(&input)
    try Keyword("local").parse(&input)
    try Spaces().parse(&input)
    if input.first == "@" {
        throw LilaSyntaxError("annotations must appear before 'local' (e.g. '@sideEffects(none) local object ...')", at: input)
    }
    guard let nextFirst = input.first, LilaLexicon.isIdentifierStart(nextFirst),
          let (nextWord, _) = LilaLexicon.peekWord(input) else {
        throw LilaSyntaxError("'local' can only modify 'object' or 'struct' declarations", at: input)
    }
    switch nextWord {
    case "public", "private", "fileprivate":
        throw LilaSyntaxError("'\(nextWord)' must appear before 'local' (e.g. '\(nextWord) local object ...')", at: input)
    case "synchronized", "isolated":
        throw LilaSyntaxError("'local' cannot be combined with '\(nextWord)' on the same declaration", at: input)
    case "object":
        return try ObjectDeclarationParser(visibility: visibility, annotations: annotations, isLocal: true).parse(&input)
    case "struct":
        if !annotations.isEmpty {
            throw LilaSyntaxError("annotations cannot be applied to 'struct' declarations", at: input)
        }
        return try StructDeclarationParser(visibility: visibility, isLocal: true).parse(&input)
    default:
        throw LilaSyntaxError("'local' can only modify 'object' or 'struct' declarations", at: input)
    }
}

private func isAnonymousClosureStart(afterFn: Substring) -> Bool {
    var probe = afterFn
    _ = LilaLexicon.skipSpacesNonThrowing(&probe, includesLineBreaks: true)
    return probe.first == "(" || probe.first == "["
}

private func isStatementWhereEligible(_ stmt: LilaStmt) -> Bool {
    switch stmt {
    case .letDecl, .varDecl, .assignment, .memberAssignment, .subscriptAssignment, .expr:
        return true
    case .returnStmt(let expr):
        return expr != nil
    default:
        return false
    }
}

private func startsExpressionContinuation(_ input: Substring) -> Bool {
    guard let first = input.first else { return false }
    if first == "(" || first == "[" { return true }
    if first == "." && !input.hasPrefix("..") { return true }
    if first == "+" || first == "-" || first == "*" || first == "/" || first == "<" || first == ">" {
        return true
    }
    if input.hasPrefix("==") || input.hasPrefix("!=") { return true }
    if let (word, _) = LilaLexicon.peekWord(input) {
        switch word {
        case "div", "mod", "shl", "shr", "bitAnd", "bitXor", "bitOr", "and", "xor", "or":
            return true
        default:
            return false
        }
    }
    return false
}

/// Statement dispatcher.
struct StatementParser: Parser {
    var allowStatementWhere: Bool = false

    func parse(_ input: inout Substring) throws -> LilaStmt {
        let parsed = try parseCore(&input)
        if allowStatementWhere && isStatementWhereEligible(parsed) {
            let whereDecls = try parseOptionalStatementWhereClause(&input)
            if !whereDecls.isEmpty {
                return .stmtWithWhere(stmt: parsed, whereDecls: whereDecls)
            }
        }
        return parsed
    }

    private func parseCore(_ input: inout Substring) throws -> LilaStmt {
        var probe = input
        try Spaces().parse(&probe)
        guard let first = probe.first else {
            throw LilaSyntaxError("expected statement, found end of input", at: probe)
        }

        if first == LilaLexicon.blockOpen {
            input = probe
            return .block(try BlockParser().parse(&input))
        }

        if first == "@" {
            if LilaLexicon.peekWord(probe.dropFirst())?.word == "strictness" {
                let level = try parseStrictnessAnnotation(&probe)
                var sameLineProbe = probe
                try Spaces(includesLineBreaks: false).parse(&sameLineProbe)
                if sameLineProbe.first == "@" {
                    if LilaLexicon.peekWord(sameLineProbe.dropFirst())?.word == "strictness" {
                        throw LilaSyntaxError("duplicate '@strictness' annotation", at: sameLineProbe)
                    }
                    throw LilaCompileError.strictnessNotAllowed("'@strictness' cannot be combined with declaration annotations")
                }

                var nextProbe = probe
                try Spaces(includesLineBreaks: true).parse(&nextProbe)
                if nextProbe.first == "@", LilaLexicon.peekWord(nextProbe.dropFirst())?.word == "strictness" {
                    throw LilaSyntaxError("duplicate '@strictness' annotation", at: nextProbe)
                }

                if isInlineBracedModuleHeader(nextProbe) {
                    input = nextProbe
                    var visibility: LilaVisibility? = nil
                    if let (visWord, afterVis) = LilaLexicon.peekWord(input),
                       visWord == "public" || visWord == "private" || visWord == "fileprivate" {
                        switch visWord {
                        case "public": visibility = .public
                        case "private": visibility = .private
                        case "fileprivate": visibility = .fileprivate
                        default: break
                        }
                        input = afterVis
                        try Spaces().parse(&input)
                    }
                    return try ModuleDeclarationParser(visibility: visibility, strictness: level).parse(&input)
                }

                if let slFirst = sameLineProbe.first, !slFirst.isNewline, slFirst != ";", slFirst != LilaLexicon.blockClose {
                    throw LilaCompileError.strictnessNotAllowed(
                        "'@strictness' can only be applied at the top of a file or on an inline 'module' declaration"
                    )
                }

                input = probe
                return .strictnessDirective(level)
            }
            let savedInput = input
            let annotations = try AnnotationListParser(allowNewlinesBetween: true).parse(&probe)
            var checkTarget = probe
            var hasExplicitVis = false
            if let (visWord, afterVis) = LilaLexicon.peekWord(checkTarget),
               visWord == "public" || visWord == "private" || visWord == "fileprivate" {
                hasExplicitVis = true
                checkTarget = afterVis
                try Spaces().parse(&checkTarget)
            }
            if !hasExplicitVis,
               let (tw, afterFn) = LilaLexicon.peekWord(checkTarget), tw == "fn",
               isAnonymousClosureStart(afterFn: afterFn) {
                input = savedInput
            } else {
                input = probe
                var visibility: LilaVisibility = .private
                if let (visWord, afterVis) = LilaLexicon.peekWord(input),
                   visWord == "public" || visWord == "private" || visWord == "fileprivate" {
                    switch visWord {
                    case "public": visibility = .public
                    case "private": visibility = .private
                    case "fileprivate": visibility = .fileprivate
                    default: break
                    }
                    input = afterVis
                    try Spaces().parse(&input)
                }
                guard let targetFirst = input.first, LilaLexicon.isIdentifierStart(targetFirst),
                      let (targetWord, rest) = LilaLexicon.peekWord(input) else {
                    throw LilaSyntaxError("expected 'fn', 'comptime fn', 'object', or 'union' after annotation", at: input)
                }
                switch targetWord {
                case "fn":
                    return try FuncDeclarationParser(visibility: visibility, annotations: annotations, isComptime: false, allowClosure: !hasExplicitVis).parse(&input)
                case "comptime":
                    var afterComptime = rest
                    try Spaces().parse(&afterComptime)
                    guard LilaLexicon.peekWord(afterComptime)?.word == "fn" else {
                        throw LilaSyntaxError("annotations can only be applied to 'fn', 'comptime fn', 'object', or 'union' declarations", at: input)
                    }
                    return try FuncDeclarationParser(visibility: visibility, annotations: annotations, isComptime: true).parse(&input)
                case "object":
                    return try ObjectDeclarationParser(visibility: visibility, annotations: annotations).parse(&input)
                case "union":
                    return try UnionDeclarationParser(visibility: visibility, annotations: annotations).parse(&input)
                case "synchronized":
                    return try parseAfterSynchronizedKeyword(visibility: visibility, annotations: annotations, input: &input)
                case "isolated":
                    return try parseAfterIsolatedKeyword(visibility: visibility, annotations: annotations, input: &input)
                case "local":
                    return try parseAfterLocalKeyword(visibility: visibility, annotations: annotations, input: &input)
                default:
                    throw LilaSyntaxError("annotations can only be applied to 'fn', 'comptime fn', 'object', or 'union' declarations", at: input)
                }
            }
        }

        if LilaLexicon.isIdentifierStart(first) {
            var wordProbe = probe
            let word = try Word().parse(&wordProbe)

            if word == "public" || word == "private" || word == "fileprivate" {
                let visibility: LilaVisibility
                switch word {
                case "public": visibility = .public
                case "fileprivate": visibility = .fileprivate
                default: visibility = .private
                }
                input = wordProbe
                try Spaces().parse(&input)
                if input.first == "@" {
                    throw LilaSyntaxError("annotations must appear before '\(word)' (e.g. '@pure \(word) fn ...')", at: input)
                }
                guard let targetFirst = input.first, LilaLexicon.isIdentifierStart(targetFirst) else {
                    throw LilaSyntaxError("expected declaration after '\(word)'", at: input)
                }
                var targetProbe = input
                let targetWord = try Word().parse(&targetProbe)
                switch targetWord {
                case "public", "private", "fileprivate":
                    throw LilaSyntaxError("duplicate or conflicting visibility modifier '\(targetWord)'", at: input)
                case "isolated":
                    var afterIso = targetProbe
                    try Spaces().parse(&afterIso)
                    let nextAfterIso = LilaLexicon.peekWord(afterIso)?.word
                    if nextAfterIso == "object" || nextAfterIso == "synchronized" {
                        return try parseAfterIsolatedKeyword(visibility: visibility, annotations: .empty, input: &input)
                    }
                    throw LilaSyntaxError("duplicate or conflicting visibility modifier '\(targetWord)'", at: input)
                case "open":
                    guard visibility == .public else {
                        throw LilaSyntaxError("'open' cannot be marked '\(word)'", at: input)
                    }
                    return try OpenDeclarationParser(isPublic: true).parse(&input)
                case "let":
                    return try LetDeclaration(visibility: visibility).parse(&input)
                case "fn":
                    return try FuncDeclarationParser(visibility: visibility, allowClosure: false).parse(&input)
                case "comptime":
                    var afterComptime = targetProbe
                    try Spaces().parse(&afterComptime)
                    if LilaLexicon.peekWord(afterComptime)?.word == "fn" {
                        return try FuncDeclarationParser(visibility: visibility, annotations: .empty, isComptime: true).parse(&input)
                    }
                    throw LilaSyntaxError("'\(word)' cannot modify 'comptime' block; only 'comptime fn' may have a visibility modifier", at: input)
                case "struct":
                    return try StructDeclarationParser(visibility: visibility).parse(&input)
                case "union":
                    return try UnionDeclarationParser(visibility: visibility).parse(&input)
                case "object":
                    return try ObjectDeclarationParser(visibility: visibility).parse(&input)
                case "local":
                    return try parseAfterLocalKeyword(visibility: visibility, annotations: .empty, input: &input)
                case "synchronized":
                    return try parseAfterSynchronizedKeyword(visibility: visibility, annotations: .empty, input: &input)
                case "newtype":
                    return try NewtypeDeclarationParser(visibility: visibility).parse(&input)
                case "alias":
                    return try AliasDeclarationParser(visibility: visibility).parse(&input)
                case "typespec":
                    return try TypespecDeclarationParser(visibility: visibility, isSealed: false).parse(&input)
                case "sealed":
                    try Spaces().parse(&targetProbe)
                    guard let sealedNext = targetProbe.first, LilaLexicon.isIdentifierStart(sealedNext) else {
                        throw LilaSyntaxError("'sealed' must precede 'typespec'", at: targetProbe)
                    }
                    var nextProbe = targetProbe
                    let sealedTarget = try Word().parse(&nextProbe)
                    guard sealedTarget == "typespec" else {
                        throw LilaSyntaxError("'sealed' can only modify 'typespec'", at: targetProbe)
                    }
                    input = targetProbe
                    return try TypespecDeclarationParser(visibility: visibility, isSealed: true).parse(&input)
                case "module":
                    return try ModuleDeclarationParser(visibility: visibility).parse(&input)
                default:
                    throw LilaSyntaxError("'\(word)' cannot modify '\(targetWord)'", at: input)
                }
            }

            switch word {
            case "let": return try LetDeclaration().parse(&input)
            case "var": return try VarDeclaration().parse(&input)
            case "if": return try IfStatementParser().parse(&input)
            case "while": return try WhileStatementParser().parse(&input)
            case "for": return try ForStatementParser().parse(&input)
            case "break": return try BreakStatementParser().parse(&input)
            case "continue": return try ContinueStatementParser().parse(&input)
            case "fn":
                if isAnonymousClosureStart(afterFn: wordProbe) {
                    break
                }
                return try FuncDeclarationParser().parse(&input)
            case "comptime":
                var afterComptime = wordProbe
                try Spaces().parse(&afterComptime)
                if LilaLexicon.peekWord(afterComptime)?.word == "fn" {
                    return try FuncDeclarationParser(annotations: .empty, isComptime: true).parse(&input)
                }
                if afterComptime.first == LilaLexicon.blockOpen {
                    input = afterComptime
                    return .comptimeBlock(try BlockParser().parse(&input))
                }
                break
            case "compileError":
                break
            case "return": return try ReturnStatementParser().parse(&input)
            case "struct": return try StructDeclarationParser().parse(&input)
            case "union": return try UnionDeclarationParser().parse(&input)
            case "match":
                var matchProbe = input
                let matchStmt = try MatchStatementParser().parse(&matchProbe)
                var afterMatch = matchProbe
                try Spaces().parse(&afterMatch)
                if startsExpressionContinuation(afterMatch) {
                    break
                }
                input = matchProbe
                return matchStmt
            case "object": return try ObjectDeclarationParser().parse(&input)
            case "local":
                var afterLocal = wordProbe
                try Spaces().parse(&afterLocal)
                if let nextAfterLocal = LilaLexicon.peekWord(afterLocal)?.word,
                   nextAfterLocal == "object" || nextAfterLocal == "struct"
                    || nextAfterLocal == "synchronized" || nextAfterLocal == "isolated"
                    || nextAfterLocal == "public" || nextAfterLocal == "private" || nextAfterLocal == "fileprivate" {
                    return try parseAfterLocalKeyword(visibility: .private, annotations: .empty, input: &input)
                }
                break
            case "synchronized": return try parseAfterSynchronizedKeyword(visibility: .private, annotations: .empty, input: &input)
            case "isolated":
                var afterIso = wordProbe
                try Spaces().parse(&afterIso)
                let nextAfterIso = LilaLexicon.peekWord(afterIso)?.word
                if nextAfterIso == "object" || nextAfterIso == "synchronized" {
                    return try parseAfterIsolatedKeyword(visibility: .private, annotations: .empty, input: &input)
                }
                throw LilaSyntaxError("'isolated' can only be used on fields inside an 'object' declaration, on 'isolated object', or in 'isolated ptr'", at: probe)
            case "newtype": return try NewtypeDeclarationParser().parse(&input)
            case "alias": return try AliasDeclarationParser().parse(&input)
            case "typespec": return try TypespecDeclarationParser(isSealed: false).parse(&input)
            case "module": return try ModuleDeclarationParser(visibility: nil).parse(&input)
            case "open": return try OpenDeclarationParser().parse(&input)
            case "sealed":
                try Spaces().parse(&wordProbe)
                guard let nextFirst = wordProbe.first, LilaLexicon.isIdentifierStart(nextFirst) else {
                    throw LilaSyntaxError("'sealed' must precede 'typespec'", at: wordProbe)
                }
                var nextProbe = wordProbe
                let targetKw = try Word().parse(&nextProbe)
                switch targetKw {
                case "typespec":
                    input = wordProbe
                    return try TypespecDeclarationParser(isSealed: true).parse(&input)
                default:
                    throw LilaSyntaxError("'sealed' can only modify 'typespec'", at: wordProbe)
                }
            case "mutating":
                throw LilaSyntaxError("'mutating' can only be used inside a type or 'typespec' declaration", at: probe)
            case "implements":
                throw LilaSyntaxError("'implements' can only be used in type declarations", at: probe)
            case "deinit":
                throw LilaSyntaxError("'deinit' can only be used inside a 'struct' or 'object' declaration", at: probe)
            case "operator":
                throw LilaSyntaxError("'operator' can only be used inside 'typespec' or 'object'", at: probe)
            case "else":
                throw LilaSyntaxError(
                    "'else' must follow the closing '\(LilaLexicon.blockClose)' of an 'if' block on the same line",
                    at: probe
                )
            case "where":
                throw LilaSyntaxError(
                    "'where' must immediately follow a callable or object declaration",
                    at: probe
                )
            default:
                break
            }
        }

        let expr = try ExpressionParser().parse(&input)
        var afterExpr = input
        try Spaces().parse(&afterExpr)
        if afterExpr.hasPrefix(":=") {
            afterExpr = afterExpr.dropFirst(2)
            input = afterExpr
            let val = try ExpressionParser().parse(&input)
            if case .variable(let name) = expr {
                return .assignment(name: name, value: val)
            } else if case .memberAccess(let target, let member) = expr {
                return .memberAssignment(target: target, member: member, value: val)
            } else if case .subscriptAccess(let target, let index) = expr {
                return .subscriptAssignment(target: target, index: index, value: val)
            } else if case .rangeSlice = expr {
                throw LilaSyntaxError("cannot assign to a read-only bracket slice; use '.mutSlice(...)' for mutable sub-views", at: probe)
            } else if case .selfRef = expr {
                throw LilaSyntaxError("cannot assign directly to 'self'", at: probe)
            } else {
                throw LilaSyntaxError("invalid assignment target", at: probe)
            }
        }
        return .expr(expr)
    }
}

// MARK: - Entry point

private func validateModuleHeaderPlacement(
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
