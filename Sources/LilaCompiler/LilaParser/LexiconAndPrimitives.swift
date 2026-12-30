// LexiconAndPrimitives.swift
//
// Lexical scanning (`LilaLexicon`), operator tables (`LilaOperators`), whitespace/comment
// and block delimiters, `StatementList`, annotations, type annotations, and literal parsers.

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
        "take", "view", "const", "sync", "link",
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

    /// Matches `keyword` at the start of `input` when followed by required whitespace and a character satisfying `followedBy`.
    /// When `advance` is true, consumes `keyword` and the following whitespace.
    static func matchContextualKeyword(
        _ keyword: String,
        in input: inout Substring,
        includesLineBreaks: Bool = false,
        advance: Bool = true,
        followedBy: (Character) -> Bool = isIdentifierStart
    ) -> Bool {
        guard let (word, afterWord) = peekWord(input), word == keyword else {
            return false
        }
        var probe = afterWord
        let beforeSpace = probe.startIndex
        guard skipSpacesNonThrowing(&probe, includesLineBreaks: includesLineBreaks),
              probe.startIndex > beforeSpace,
              let nextCh = probe.first,
              followedBy(nextCh) else {
            return false
        }
        if advance {
            input = probe
        }
        return true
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

        func appendDoc(_ body: String) {
            var lines = docLines ?? []
            lines.append(body)
            docLines = lines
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
                    if allowSameLineDoc || count > 0, let body = LilaLexicon.lineDocCommentBody(commentSlice) {
                        appendDoc(body)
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
                    if allowSameLineDoc || count > 0, let cleaned = LilaLexicon.blockDocCommentBody(commentSlice) {
                        appendDoc(cleaned)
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

    /// Extracts the normalized body of a `///` line doc comment, or returns `nil` for
    /// `////` divider comments and non-doc line comments.
    /// Strips the `///` marker and at most one following leading space.
    static func lineDocCommentBody(_ comment: Substring) -> String? {
        guard comment.hasPrefix("///") else { return nil }
        let afterThree = comment.utf8.index(comment.startIndex, offsetBy: 3)
        if afterThree < comment.endIndex && comment.utf8[afterThree] == slashByte {
            return nil
        }
        var body = comment[afterThree...]
        if body.first == " " {
            body = body.dropFirst()
        }
        return String(body)
    }

    /// Extracts the normalized body of a `/** ... */` block doc comment, or returns
    /// `nil` for `/***` banners and empty `/**/`.
    /// Each line drops leading horizontal whitespace before an optional leading `*`
    /// decoration (which is removed); lines without a `*` decoration keep their text
    /// and indentation verbatim.
    static func blockDocCommentBody(_ comment: Substring) -> String? {
        guard comment.hasPrefix("/**"), comment.hasSuffix("*/"), comment.utf8.count >= 5 else {
            return nil
        }
        let innerStart = comment.utf8.index(comment.startIndex, offsetBy: 3)
        if comment.utf8[innerStart] == starByte {
            return nil
        }
        let innerEnd = comment.utf8.index(comment.endIndex, offsetBy: -2)
        return cleanBlockDocComment(String(comment[innerStart..<innerEnd]))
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

struct ParserOperatorKey: Hashable {
    let op: LilaOperatorSymbol
    let arity: Int
}

func isAtBlockClose(_ input: Substring) -> Bool {
    var probe = input
    guard LilaLexicon.skipSpacesNonThrowing(&probe) else { return false }
    return probe.utf8.first == LilaLexicon.blockCloseByte
}

func parseOptionalGenericParams(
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

func parseOptionalConformances(_ input: inout Substring) throws -> [LilaTypespecRef] {
    var confProbe = input
    try Spaces(includesLineBreaks: false).parse(&confProbe)
    guard let (word, _) = LilaLexicon.peekWord(confProbe), word == "implements" else { return [] }
    return try ConformanceListParser().parse(&input)
}

func parseOptionalReturnTypeWithFlag(
    _ input: inout Substring,
    defaultInferred: Bool = false
) throws -> (type: LilaType, isExplicit: Bool) {
    var retProbe = input
    try Spaces(includesLineBreaks: false).parse(&retProbe)
    guard retProbe.hasPrefix("->") else { return (defaultInferred ? .inferred : .void, false) }
    retProbe = retProbe.dropFirst(2)
    try Spaces(includesLineBreaks: false).parse(&retProbe)
    let typeStart = retProbe.startIndex
    let typeMark = ParserSyntaxRecording.current?.mark() ?? 0
    let returnType = try TypeAnnotation().parse(&retProbe)
    ParserSyntaxRecording.current?.recordTypeUse(
        returnType,
        label: "return",
        from: typeStart,
        to: retProbe.startIndex,
        childrenFrom: typeMark
    )
    input = retProbe
    return (returnType, true)
}

func parseOptionalReturnType(_ input: inout Substring) throws -> LilaType {
    try parseOptionalReturnTypeWithFlag(&input).type
}

func parseFunctionBodyWithFlag(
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

func parseFunctionBody(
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

func parseRequiredOperatorReturnType(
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

func misplacedBracelessModuleMessage(_ path: [String]) -> String {
    "braceless module '\(path.joined(separator: "."))' is only allowed as the first declaration in a file"
}

func strictnessPlacementErrorMessage() -> String {
    "'@strictness' is only allowed as the first directive in a file or on an inline 'module' declaration"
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
        try BlockClose().parse(&input)
        return statements
    }
}

// MARK: - Statement lists

func isDocumentableStatement(_ stmt: LilaStmt) -> Bool {
    switch stmt.unwrappingAllow.stmt {
    case .funcDecl, .letDecl, .letDestructure, .structDecl, .unionDecl, .objectDecl,
         .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl,
         .moduleDecl, .moduleHeader:
        return true
    case .strictnessDirective, .documented, .allowWarnings, .openDecl, .varDecl,
         .assignment, .memberAssignment, .subscriptAssignment,
         .ifElse, .whileLoop, .forLoop, .forRangeLoop, .forEachLoop,
         .forEachPatternLoop, .breakStmt, .continueStmt, .returnStmt, .block, .matchStmt,
         .comptimeBlock, .comptimeIf, .comptimeMatch, .closureDecl, .stmtWithWhere, .expr:
        return false
    }
}

/// Parses `terminators* (statement terminators+)* statement?` up to (but excluding) `closer`.
struct StatementList<Statement: Parser, Closer: Parser & ClosingDelimiter>: Parser
where Statement.Input == Substring, Statement.Output == LilaStmt, Closer.Input == Substring {
    let statement: Statement
    let closer: Closer
    var captureDocComments = false
    var onStatementSpan: ((Int, Substring.Index, Substring.Index) -> Void)? = nil

    private func consumeSeparators(
        _ input: inout Substring,
        capturingDoc: Bool,
        allowSameLineDoc: Bool = false
    ) throws -> (count: Int, docComment: String?) {
        if capturingDoc {
            let res = LilaLexicon.scanStatementSeparatorsCapturingDoc(&input, allowSameLineDoc: allowSameLineDoc)
            if let errPos = res.errorPos {
                throw LilaSyntaxError("unterminated block comment", at: input[errPos...])
            }
            return (res.count, res.docComment)
        }
        return (try StatementSeparators().parse(&input), nil)
    }

    func parse(_ input: inout Substring) throws -> [LilaStmt] {
        var statements: [LilaStmt] = []
        var pendingDoc: String? = nil
        if captureDocComments {
            pendingDoc = try consumeSeparators(&input, capturingDoc: true, allowSameLineDoc: true).docComment
        } else {
            _ = try consumeSeparators(&input, capturingDoc: false)
        }
        while !closer.matchesAtStart(input) {
            let stmtStart = input.startIndex
            let recorder = ParserSyntaxRecording.current
            let recorderMark = recorder?.mark() ?? 0
            let parsed = try statement.parse(&input)
            let stmtEnd = input.startIndex
            recorder?.recordStmt(parsed, from: stmtStart, to: stmtEnd, childrenFrom: recorderMark)
            let stmtIndex = statements.count
            onStatementSpan?(stmtIndex, stmtStart, stmtEnd)
            if case .documented = parsed {
                statements.append(parsed)
            } else if let doc = pendingDoc, isDocumentableStatement(parsed) {
                statements.append(.documented(doc: doc, stmt: parsed))
            } else {
                statements.append(parsed)
            }
            let separators = try consumeSeparators(&input, capturingDoc: captureDocComments)
            if closer.matchesAtStart(input) { break }
            guard separators.count > 0 else {
                throw LilaSyntaxError("expected end of statement (newline or ';')", at: input)
            }
            pendingDoc = separators.docComment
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
        if let first = input.first, LilaLexicon.isDigit(first) || first == "-" {
            var probe = input
            let expr = try NumericLiteral().parse(&probe)
            if case .intLiteral(let raw) = expr,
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

/// Parses a comma-delimited list enclosed by `open` and `close`.
func parseDelimitedList<T>(
    _ input: inout Substring,
    open: String,
    close: Character,
    allowEmpty: Bool = true,
    emptyError: String? = nil,
    allowTrailingComma: Bool = true,
    trailingCommaError: String? = nil,
    missingSeparatorError: String,
    skipLeadingHorizontalSpaces: Bool = false,
    parseElement: (inout Substring) throws -> T
) throws -> [T] {
    if skipLeadingHorizontalSpaces {
        try Spaces(includesLineBreaks: false).parse(&input)
    }
    try Symbol(open).parse(&input)
    try Spaces(includesLineBreaks: true).parse(&input)
    if input.first == close {
        if !allowEmpty {
            throw LilaSyntaxError(emptyError ?? "list cannot be empty", at: input)
        }
        input = input.dropFirst()
        return []
    }
    var items: [T] = []
    while true {
        items.append(try parseElement(&input))
        try Spaces(includesLineBreaks: true).parse(&input)
        if input.first == "," {
            input = input.dropFirst()
            try Spaces(includesLineBreaks: true).parse(&input)
            if input.first == close {
                if !allowTrailingComma {
                    throw LilaSyntaxError(trailingCommaError ?? "unexpected trailing ','", at: input)
                }
                input = input.dropFirst()
                break
            }
        } else if input.first == close {
            input = input.dropFirst()
            break
        } else {
            throw LilaSyntaxError(missingSeparatorError, at: input)
        }
    }
    return items
}

/// `<Type1, Type2, ...>` non-empty generic type argument list.
struct TypeArgListParser: Parser {
    func parse(_ input: inout Substring) throws -> [LilaType] {
        let recorder = ParserSyntaxRecording.current
        let outerMark = recorder?.mark() ?? 0
        var argIndex = 0
        do {
            return try parseDelimitedList(
                &input,
                open: "<",
                close: ">",
                allowEmpty: false,
                emptyError: "generic type argument list cannot be empty",
                allowTrailingComma: false,
                trailingCommaError: "unexpected trailing ',' in type argument list",
                missingSeparatorError: "expected ',' or '>' in type argument list",
                skipLeadingHorizontalSpaces: true
            ) { cursor in
                let argStart = cursor.startIndex
                let argMark = recorder?.mark() ?? 0
                let parsed = try TypeArgParser().parse(&cursor)
                recorder?.recordTypeArgument(
                    parsed,
                    index: argIndex,
                    from: argStart,
                    to: cursor.startIndex,
                    childrenFrom: argMark
                )
                argIndex += 1
                return parsed
            }
        } catch {
            recorder?.rollback(to: outerMark)
            throw error
        }
    }
}

/// Parses `@strictness(easy | moderate | laborious)`.
func parseStrictnessAnnotation(_ input: inout Substring) throws -> LilaStrictnessLevel {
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

/// Returns `true` when `input` starts with `[public|private|fileprivate]? module <dotted_path> {`
/// with `{` on the same line. Only horizontal spacing/comments without line breaks are
/// allowed between the optional visibility and `module`, matching `ModuleDeclarationParser`.
func isInlineBracedModuleHeader(_ input: Substring) -> Bool {
    var cursor = input
    guard let (firstWord, rest) = LilaLexicon.peekWord(cursor) else { return false }
    if firstWord == "public" || firstWord == "private" || firstWord == "fileprivate" {
        cursor = rest
        guard LilaLexicon.skipSpacesNonThrowing(&cursor, includesLineBreaks: false) else { return false }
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

struct ParsedAnnotationBlock {
    let annotations: LilaAnnotations
    let docComment: String?
}

/// Parses one or more `@effects(...)` / `@banEffects(...)` / `@lifetime(...)` / `@allow(...)`
/// annotations before declarations, requirements, or function/`Invocation<R>` types.
struct AnnotationListParser: Parser {
    var allowNewlinesBetween = true
    var allowWarnings = true
    var stopAtStrictness = false

    func parse(_ input: inout Substring) throws -> LilaAnnotations {
        try parseWithDoc(&input).annotations
    }

    func parseWithDoc(_ input: inout Substring) throws -> ParsedAnnotationBlock {
        var sideEffects: LilaEffectSet? = nil
        var rawSideEffectTokens: [LilaEffect]? = nil
        var forbiddenSideEffectTokens: [LilaEffect]? = nil
        var duplicateTierTokens: [String] = []
        var adaptsEffects = false
        var adaptsCount = 0
        var lifetime: [LilaLifetimeSource]? = nil
        var rawNames: [String] = []
        var allowedWarnings = LilaAllowedWarnings.empty
        var capturedDoc: String? = nil

        while true {
            if allowNewlinesBetween {
                let sep = LilaLexicon.scanStatementSeparatorsCapturingDoc(&input, allowSameLineDoc: true)
                if let errPos = sep.errorPos {
                    throw LilaSyntaxError("unterminated block comment", at: input[errPos...])
                }
                if let doc = sep.docComment {
                    capturedDoc = doc
                }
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
                throw LilaSyntaxError("'@pure' was removed; use '@effects(Pure)'", at: annPos)

            case "sideEffects":
                throw LilaSyntaxError("'@sideEffects' was renamed to '@effects'", at: annPos)

            case "forbidSideEffects":
                throw LilaSyntaxError("'@forbidSideEffects' was renamed to '@banEffects'", at: annPos)

            case "effects":
                guard rawSideEffectTokens == nil else {
                    throw LilaSyntaxError("duplicate '@effects' annotation", at: annPos)
                }
                guard forbiddenSideEffectTokens == nil else {
                    throw LilaSyntaxError("'@effects' cannot be combined with '@banEffects'", at: annPos)
                }
                var cursor = afterWord
                let parsed = try parseSideEffectsArguments(&cursor, annPos: annPos, annotationName: "effects", allowTiers: true)
                sideEffects = parsed.effects
                rawSideEffectTokens = parsed.rawTokens
                duplicateTierTokens = parsed.duplicateTierTokens
                adaptsEffects = parsed.adaptsCount > 0
                adaptsCount = parsed.adaptsCount
                rawNames.append("effects")
                input = cursor

            case "banEffects":
                guard forbiddenSideEffectTokens == nil else {
                    throw LilaSyntaxError("duplicate '@banEffects' annotation", at: annPos)
                }
                guard rawSideEffectTokens == nil else {
                    throw LilaSyntaxError("'@banEffects' cannot be combined with '@effects'", at: annPos)
                }
                var cursor = afterWord
                let parsed = try parseSideEffectsArguments(&cursor, annPos: annPos, annotationName: "banEffects", allowTiers: false)
                sideEffects = LilaEffectSet.forbidding(parsed.effects)
                forbiddenSideEffectTokens = parsed.rawTokens
                rawNames.append("banEffects")
                input = cursor

            case "lifetime":
                guard lifetime == nil else {
                    throw LilaSyntaxError("duplicate '@lifetime' annotation", at: annPos)
                }
                var cursor = afterWord
                lifetime = try parseLifetimeArguments(&cursor)
                rawNames.append("lifetime")
                input = cursor

            case "allow":
                guard allowWarnings else {
                    throw LilaSyntaxError("'@allow(...)' is only allowed on declarations and statements", at: annPos)
                }
                var cursor = afterWord
                let parsedAllow = try parseAllowArguments(&cursor)
                allowedWarnings.formUnion(parsedAllow)
                // Do not append "allow" to `rawNames`: excluded from `reflect.annotations`.
                input = cursor

            case "strictness":
                if stopAtStrictness {
                    input = annPos
                    let annotations = LilaAnnotations(
                        sideEffects: sideEffects,
                        rawSideEffectTokens: rawSideEffectTokens,
                        forbiddenSideEffectTokens: forbiddenSideEffectTokens,
                        duplicateTierTokens: duplicateTierTokens,
                        adaptsEffects: adaptsEffects,
                        adaptsCount: adaptsCount,
                        lifetime: lifetime,
                        rawNames: rawNames,
                        allowedWarnings: allowedWarnings
                    )
                    return ParsedAnnotationBlock(annotations: annotations, docComment: capturedDoc)
                }
                var strictProbe = annPos
                _ = try parseStrictnessAnnotation(&strictProbe)
                throw LilaCompileError.strictnessNotAllowed(
                    "'@strictness' can only be applied at the top of a file or on an inline 'module' declaration"
                )

            default:
                throw LilaSyntaxError("unknown annotation '@\(annName)'", at: annPos)
            }
        }

        let annotations = LilaAnnotations(
            sideEffects: sideEffects,
            rawSideEffectTokens: rawSideEffectTokens,
            forbiddenSideEffectTokens: forbiddenSideEffectTokens,
            duplicateTierTokens: duplicateTierTokens,
            adaptsEffects: adaptsEffects,
            adaptsCount: adaptsCount,
            lifetime: lifetime,
            rawNames: rawNames,
            allowedWarnings: allowedWarnings
        )
        return ParsedAnnotationBlock(annotations: annotations, docComment: capturedDoc)
    }

    private func parseAllowArguments(_ cursor: inout Substring) throws -> LilaAllowedWarnings {
        try Spaces(includesLineBreaks: false).parse(&cursor)
        guard cursor.first == "(" else {
            throw LilaSyntaxError("expected '(' after '@allow'", at: cursor)
        }
        cursor = cursor.dropFirst()
        try Spaces(includesLineBreaks: true).parse(&cursor)
        guard cursor.first != ")" else {
            throw LilaSyntaxError("expected diagnostic ID in '@allow(...)'", at: cursor)
        }
        var result = LilaAllowedWarnings.empty
        while true {
            try Spaces(includesLineBreaks: true).parse(&cursor)
            let idStart = cursor
            guard let (rawID, afterID) = LilaLexicon.peekWord(cursor), !rawID.isEmpty else {
                throw LilaSyntaxError("expected diagnostic ID in '@allow(...)'", at: cursor)
            }
            let idEnd = afterID.startIndex
            switch LilaWarningID.parseAllowID(String(rawID)) {
            case .warning(let id):
                result.insert(id)
            case .renamed(let id, let to):
                throw LilaLocatedCompileError(
                    .allowRenamedWarning(id: id, to: to), at: idStart, end: idEnd
                )
            case .errorOnly(let id):
                throw LilaLocatedCompileError(.allowErrorOnlyDiagnostic(id: id), at: idStart, end: idEnd)
            case .unknown(let id):
                throw LilaLocatedCompileError(
                    .unknownAllowWarning(id: id, validIDs: LilaWarningID.allValidIDs),
                    at: idStart,
                    end: idEnd
                )
            }
            cursor = afterID
            try Spaces(includesLineBreaks: true).parse(&cursor)
            if cursor.first == "," {
                cursor = cursor.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&cursor)
                if cursor.first == ")" {
                    throw LilaSyntaxError("expected diagnostic ID after ',' in '@allow(...)'", at: cursor)
                }
                continue
            }
            guard cursor.first == ")" else {
                throw LilaSyntaxError("expected ',' or ')' in '@allow(...)'", at: cursor)
            }
            cursor = cursor.dropFirst()
            break
        }
        return result
    }

    private struct SideEffectArguments {
        let effects: LilaEffectSet
        let rawTokens: [LilaEffect]
        let duplicateTierTokens: [String]
        let adaptsCount: Int
    }

    private func parseSideEffectsArguments(
        _ cursor: inout Substring,
        annPos: Substring,
        annotationName: String,
        allowTiers: Bool
    ) throws -> SideEffectArguments {
        try Spaces(includesLineBreaks: false).parse(&cursor)
        guard cursor.first == "(" else {
            throw LilaSyntaxError("expected '(' after '@\(annotationName)'", at: cursor)
        }
        cursor = cursor.dropFirst()
        try Spaces(includesLineBreaks: true).parse(&cursor)
        guard cursor.first != ")" else {
            if allowTiers {
                throw LilaSyntaxError("expected side-effect category ('Pure', 'Contained', or ambient category) in '@\(annotationName)(...)'", at: cursor)
            } else {
                throw LilaSyntaxError("'@\(annotationName)' requires at least one ambient side-effect category", at: cursor)
            }
        }

        var sawPure = false
        var sawContained = false
        var adaptsCount = 0
        var duplicateTierTokens: [String] = []
        var rawTokens: [LilaEffect] = []
        while true {
            try Spaces(includesLineBreaks: true).parse(&cursor)
            let itemPos = cursor
            let head = try Name(role: "side-effect category").parse(&cursor)
            var segments = [head]
            var dotProbe = cursor
            while true {
                try Spaces(includesLineBreaks: false).parse(&dotProbe)
                if dotProbe.first == "." && !dotProbe.hasPrefix("..") {
                    dotProbe = dotProbe.dropFirst()
                    try Spaces(includesLineBreaks: false).parse(&dotProbe)
                    let sub = try Name(role: "side-effect subcategory").parse(&dotProbe)
                    segments.append(sub)
                    cursor = dotProbe
                } else {
                    break
                }
            }
            let fullName = segments.joined(separator: ".")

            if let first = segments.first, (first == "Outside" || first == "Concurrency"), segments.count > 1 {
                let childName = segments.dropFirst().joined(separator: ".")
                throw LilaSyntaxError("write '\(childName)' directly without the '\(first).' prefix", at: itemPos)
            }
            if fullName == "State" || fullName == "State.Read" || fullName == "State.Write" {
                throw LilaSyntaxError("'State' side effect was renamed to 'Globals'; use 'Globals', 'Globals.Read', or 'Globals.Write'", at: itemPos)
            }
            if fullName == "none" {
                if !allowTiers {
                    throw LilaSyntaxError("'@\(annotationName)(none)' is not allowed; list specific ambient side effects to forbid", at: itemPos)
                }
                throw LilaSyntaxError("'none' side effect was renamed to 'Contained'; use '@effects(Contained)'", at: itemPos)
            }

            if fullName == "Adapts" {
                adaptsCount += 1
            } else if fullName == "Pure" || fullName == "Contained" {
                if !allowTiers {
                    throw LilaSyntaxError("'@\(annotationName)(\(fullName))' is not allowed; list specific ambient side effects to forbid", at: itemPos)
                }
                if fullName == "Pure" {
                    if sawPure { duplicateTierTokens.append("Pure") }
                    sawPure = true
                } else {
                    if sawContained { duplicateTierTokens.append("Contained") }
                    sawContained = true
                }
            } else if let effect = LilaEffect(sourceName: fullName) {
                rawTokens.append(effect)
            } else {
                throw LilaSyntaxError("unknown side-effect category '\(fullName)'", at: itemPos)
            }

            try Spaces(includesLineBreaks: true).parse(&cursor)
            if cursor.first == "," {
                cursor = cursor.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&cursor)
                if cursor.first == ")" {
                    throw LilaSyntaxError("expected side-effect category after ',' in '@\(annotationName)(...)'", at: cursor)
                }
            } else if cursor.first == ")" {
                cursor = cursor.dropFirst()
                break
            } else {
                throw LilaSyntaxError("expected ',' or ')' in '@\(annotationName)(...)'", at: cursor)
            }
        }

        if annotationName == "banEffects" && adaptsCount > 0 {
            throw LilaCompileError.invalidAnnotation(
                "'Adapts' is not allowed inside '@banEffects(...)'"
            )
        }
        if annotationName == "effects" && adaptsCount > 0 && !sawPure && !sawContained && rawTokens.isEmpty {
            throw LilaCompileError.invalidAnnotation(
                "'Adapts' requires an explicit base effect set, e.g. '@effects(Contained, Adapts)' or '@effects(Pure, Adapts)'"
            )
        }
        if sawPure && sawContained {
            if adaptsCount > 0 {
                throw LilaCompileError.invalidAnnotation(
                    "'Pure' and 'Contained' cannot be combined"
                )
            }
            throw LilaSyntaxError("'Pure' cannot be combined with other side-effect categories", at: annPos)
        }
        if sawPure && !rawTokens.isEmpty {
            if adaptsCount > 0 {
                throw LilaCompileError.invalidAnnotation(
                    "'Pure' cannot be combined with other side-effect categories alongside 'Adapts'"
                )
            }
            throw LilaSyntaxError("'Pure' cannot be combined with other side-effect categories", at: annPos)
        }
        if sawContained && !rawTokens.isEmpty {
            if adaptsCount > 0 {
                throw LilaCompileError.invalidAnnotation(
                    "'Contained' cannot be combined with other side-effect categories alongside 'Adapts'"
                )
            }
            throw LilaSyntaxError("'Contained' cannot be combined with other side-effect categories", at: annPos)
        }
        let effects: LilaEffectSet
        if sawPure {
            effects = .pure
        } else if sawContained {
            effects = .contained
        } else {
            effects = LilaEffectSet(effects: rawTokens)
        }
        return SideEffectArguments(
            effects: effects,
            rawTokens: (sawPure || sawContained) ? [] : rawTokens,
            duplicateTierTokens: duplicateTierTokens,
            adaptsCount: adaptsCount
        )
    }

    private func parseLifetimeArguments(_ cursor: inout Substring) throws -> [LilaLifetimeSource] {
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
            if let (w, _) = LilaLexicon.peekWord(cursor), (w == "mut" || w == "copy"),
               LilaLexicon.matchContextualKeyword(String(w), in: &cursor, includesLineBreaks: true) {
                if w == "mut" {
                    isMutable = true
                } else {
                    isCopy = true
                }
                if let (w2, _) = LilaLexicon.peekWord(cursor), (w2 == "mut" || w2 == "copy"),
                   LilaLexicon.matchContextualKeyword(String(w2), in: &cursor, includesLineBreaks: true, advance: false) {
                    throw LilaSyntaxError("cannot combine '\(w)' and '\(w2)' on the same '@lifetime' source", at: cursor)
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
        return sources
    }
}

/// Parses concrete, generic, pointer, `Self`, and associated type projections (`T.Element`, `Box<Int>.Element`).
struct TypeAnnotation: Parser {
    static let pointerModifierWords: Set<String> = [
        "local", "single", "multiple", "sync", "const", "mut", "view", "link", "isolated", "ptr"
    ]

    private static func isFunctionTypeAfterParen(_ input: Substring) -> Bool {
        guard input.first == "(" else { return false }
        var cursor = input.dropFirst()
        var depth = 1
        while let ch = cursor.first, depth > 0 {
            if ch == "\"" {
                guard let afterString = skipStringLiteralContents(cursor) else { return false }
                cursor = afterString
            } else if cursor.hasPrefix("//") {
                LilaLexicon.skipLineComment(&cursor)
            } else if cursor.hasPrefix("/*") {
                let res = LilaLexicon.scanBlockComment(&cursor)
                guard res.closed else { return false }
            } else if ch == "(" {
                depth += 1
                cursor = cursor.dropFirst()
            } else if ch == ")" {
                depth -= 1
                cursor = cursor.dropFirst()
            } else {
                cursor = cursor.dropFirst()
            }
        }
        guard depth == 0 else { return false }
        var tail = cursor
        guard LilaLexicon.skipSpacesNonThrowing(&tail) else { return false }
        return tail.hasPrefix("->")
    }

    private static func skipStringLiteralContents(_ input: Substring) -> Substring? {
        guard input.first == "\"" else { return nil }
        var cursor = input.dropFirst()
        while let ch = cursor.first {
            if ch == "\\" {
                cursor = cursor.dropFirst()
                guard cursor.first != nil else { return nil }
                cursor = cursor.dropFirst()
            } else if ch == "\"" {
                return cursor.dropFirst()
            } else if ch.isNewline {
                return nil
            } else {
                cursor = cursor.dropFirst()
            }
        }
        return nil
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
        if prefix.contains("isolated") {
            throw LilaSyntaxError(
                "'isolated ptr' is not a valid pointer type; expected \(canonical)",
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
        let recorder = ParserSyntaxRecording.current
        let start = input.startIndex
        let mark = recorder?.mark() ?? 0
        do {
            let parsed = try parseImpl(&input)
            recorder?.recordType(parsed, from: start, to: input.startIndex, childrenFrom: mark)
            return parsed
        } catch {
            recorder?.rollback(to: mark)
            throw error
        }
    }

    private func parseImpl(_ input: inout Substring) throws -> LilaType {
        if input.first == "@" {
            return try parseAnnotatedType(&input)
        }
        if input.first == "(" {
            if Self.isFunctionTypeAfterParen(input) {
                return try parseFunctionType(&input, annotations: .empty)
            }
            return try parseParenthesizedType(&input)
        }
        if let (firstWord, _) = LilaLexicon.peekWord(input), Self.pointerModifierWords.contains(String(firstWord)) {
            if let pointerType = try parsePointerModifiedType(&input, firstWord: firstWord) {
                return pointerType
            }
        }
        return try parseNamedType(&input)
    }

    private func parseParenthesizedType(_ input: inout Substring) throws -> LilaType {
        let start = input
        input = input.dropFirst()
        try Spaces(includesLineBreaks: true).parse(&input)
        if input.first == ")" {
            input = input.dropFirst()
            throw LilaSyntaxError(
                "0-tuples do not exist in LILA; use 'Void' instead of '()'",
                at: start
            )
        }
        var elements: [LilaType] = []
        while true {
            elements.append(try TypeAnnotation().parse(&input))
            try Spaces(includesLineBreaks: true).parse(&input)
            if input.first == "," {
                input = input.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&input)
                if input.first == ")" {
                    input = input.dropFirst()
                    if elements.count == 1 {
                        throw LilaSyntaxError(
                            "1-tuples do not exist in LILA; remove the trailing comma in '(... ,)'",
                            at: start
                        )
                    }
                    return .tuple(elements)
                }
                continue
            }
            if input.first == ")" {
                input = input.dropFirst()
                if elements.count == 1 {
                    return elements[0]
                }
                return .tuple(elements)
            }
            throw LilaSyntaxError("expected ',' or ')' in parenthesized type", at: input)
        }
    }

    private func parseAnnotatedType(_ input: inout Substring) throws -> LilaType {
        let annotations = try AnnotationListParser(allowNewlinesBetween: false, allowWarnings: false).parse(&input)
        if annotations.adaptsEffects {
            throw LilaCompileError.invalidAnnotation(
                "'Adapts' is not allowed on function types or 'Invocation<R>'"
            )
        }
        try Spaces(includesLineBreaks: false).parse(&input)
        if input.first == "(" && Self.isFunctionTypeAfterParen(input) {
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
                effects: annotations.effectiveEffects(default: .unannotatedDefault)
            )
        }
        throw LilaSyntaxError("annotations in types can only be applied to function types '(...) -> R' or 'Invocation<R>'", at: input)
    }

    private static func rejectFunctionTypePointerModifier(_ modifier: Substring, at pos: Substring) throws {
        if modifier == "mut" {
            throw LilaSyntaxError(
                "'mut' cannot be applied to a local closure type; use 'view (...) -> R'",
                at: pos
            )
        }
        if modifier == "link" {
            throw LilaSyntaxError("'link' cannot be applied to a function type", at: pos)
        }
    }

    private func parsePointerModifiedType(
        _ input: inout Substring,
        firstWord: Substring
    ) throws -> LilaType? {
        if (firstWord == "view" || firstWord == "mut" || firstWord == "link"),
           LilaLexicon.matchContextualKeyword(
               String(firstWord),
               in: &input,
               followedBy: { LilaLexicon.isIdentifierStart($0) || $0 == "(" || $0 == "@" }
           ) {
            if firstWord == "mut", let (secondWord, _) = LilaLexicon.peekWord(input), secondWord == "ptr" {
                throw LilaSyntaxError(
                    "'mut ptr' is not allowed; specify aliasing and mutability, e.g. 'single mut ptr T' or 'sync mut ptr T' (or 'mut T' for a mutable borrow)",
                    at: input
                )
            }
            if firstWord == "link", let (secondWord, _) = LilaLexicon.peekWord(input), secondWord == "ptr" {
                throw LilaSyntaxError(
                    "'link ptr' is not allowed; write 'link T' (or 'multiple mut ptr T')",
                    at: input
                )
            }
            let ptrKind: LilaPointerKind
            switch firstWord {
            case "link": ptrKind = .multiple(isMutable: true)
            case "mut": ptrKind = .local(isMutable: true)
            default: ptrKind = .local(isMutable: false)
            }
            // Parse leading annotations before parsing the pointee so that
            // `mut`/`link` cannot bypass the function-type rejection via `view @pure (...) -> R`-style syntax.
            if input.first == "@" {
                let annotationStart = input
                let annotations = try AnnotationListParser(allowNewlinesBetween: false, allowWarnings: false).parse(&input)
                try Spaces(includesLineBreaks: false).parse(&input)
                if input.first == "(" && Self.isFunctionTypeAfterParen(input) {
                    try Self.rejectFunctionTypePointerModifier(firstWord, at: input)
                    let fnType = try parseFunctionType(&input, annotations: annotations)
                    if case .function(let p, let r, let e) = fnType {
                        return .pointer(.local(isMutable: false), .erasedClosure(params: p, returnType: r, effects: e))
                    }
                    return .pointer(.local(isMutable: false), fnType)
                }
                input = annotationStart
            }
            if input.first == "(" {
                if Self.isFunctionTypeAfterParen(input) {
                    try Self.rejectFunctionTypePointerModifier(firstWord, at: input)
                    let fnType = try parseFunctionType(&input, annotations: .empty)
                    if case .function(let p, let r, let e) = fnType {
                        return .pointer(.local(isMutable: false), .erasedClosure(params: p, returnType: r, effects: e))
                    }
                    return .pointer(.local(isMutable: false), fnType)
                }
                let inner = try TypeAnnotation().parse(&input)
                return .pointer(ptrKind, inner)
            }
            let pointee = try TypeAnnotation().parse(&input)
            return .pointer(ptrKind, pointee)
        }

        var scan = input
        var modifiers: [(word: String, pos: Substring)] = []
        while let (w, _) = LilaLexicon.peekWord(scan), Self.pointerModifierWords.contains(String(w)) {
            let wordPos = scan
            guard LilaLexicon.matchContextualKeyword(
                String(w),
                in: &scan,
                followedBy: { LilaLexicon.isIdentifierStart($0) || $0 == "(" || $0 == "@" }
            ) else {
                break
            }
            modifiers.append((String(w), wordPos))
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
            if kind == .single(isMutable: false) {
                let pointeeStart = input
                if input.first == "@" {
                    let annotations = try AnnotationListParser(allowNewlinesBetween: false, allowWarnings: false).parse(&input)
                    try Spaces(includesLineBreaks: false).parse(&input)
                    if input.first == "(" && Self.isFunctionTypeAfterParen(input) {
                        let fnType = try parseFunctionType(&input, annotations: annotations)
                        if case .function(let p, let r, let e) = fnType {
                            return .pointer(kind, .erasedClosure(params: p, returnType: r, effects: e))
                        }
                        return .pointer(kind, fnType)
                    }
                    input = pointeeStart
                } else if input.first == "(" && Self.isFunctionTypeAfterParen(input) {
                    let fnType = try parseFunctionType(&input, annotations: .empty)
                    if case .function(let p, let r, let e) = fnType {
                        return .pointer(kind, .erasedClosure(params: p, returnType: r, effects: e))
                    }
                    return .pointer(kind, fnType)
                }
            }
            let pointee = try TypeAnnotation().parse(&input)
            return .pointer(kind, pointee)
        }
        return nil
    }

    private func parseNamedType(_ input: inout Substring) throws -> LilaType {
        let basePos = input
        let nameStart = input.startIndex
        let baseName = try Name(role: "type name").parse(&input)
        ParserSyntaxRecording.current?.recordTypeName(baseName, from: nameStart, to: input.startIndex)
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
                ? .invocation(returnType: args[0], effects: .unannotatedDefault)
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

        while true {
            var dotProbe = input
            try Spaces(includesLineBreaks: false).parse(&dotProbe)
            guard dotProbe.first == "." && !dotProbe.hasPrefix("..") else {
                break
            }
            dotProbe = dotProbe.dropFirst()
            try Spaces(includesLineBreaks: false).parse(&dotProbe)
            let memberStart = dotProbe.startIndex
            let member = try Name(role: "associated type name").parse(&dotProbe)
            ParserSyntaxRecording.current?.recordTypeName(member, from: memberStart, to: dotProbe.startIndex)
            if !hasSeenGenericArgs, let chain = Self.dottedCustomChain(current) {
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

    private static func dottedCustomChain(_ type: LilaType) -> [String]? {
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
}

extension TypeAnnotation {
    /// `(T1, T2) -> R` — right-associative, so `() -> () -> Int` is a function returning a function.
    static func parseFunctionSignature(
        _ input: inout Substring,
        contextName: String = "function type",
        rejectLabels: Bool = false
    ) throws -> (params: [LilaFunctionParam], returnType: LilaType) {
        let start = input
        guard input.first == "(" else {
            throw LilaSyntaxError("expected '(' in \(contextName)", at: start)
        }
        input = input.dropFirst()
        var params: [LilaFunctionParam] = []
        try Spaces(includesLineBreaks: true).parse(&input)
        if input.first == ")" {
            input = input.dropFirst()
        } else {
            let recorder = ParserSyntaxRecording.current
            while true {
                try Spaces(includesLineBreaks: true).parse(&input)
                let paramStart = input.startIndex
                var isTake = false
                if let (word, afterWord) = LilaLexicon.peekWord(input), word == "take" {
                    var afterTake = afterWord
                    if LilaLexicon.skipSpacesNonThrowing(&afterTake, includesLineBreaks: true),
                       let nextChar = afterTake.first,
                       nextChar != ":", nextChar != ",", nextChar != ")", !afterTake.hasPrefix(":=") {
                        isTake = true
                        input = afterTake
                    }
                }
                var paramName = ""
                var nameProbe = input
                if let (word, afterWord) = LilaLexicon.peekWord(nameProbe),
                   !LilaLexicon.keywords.contains(String(word)) {
                    var afterName = afterWord
                    if LilaLexicon.skipSpacesNonThrowing(&afterName, includesLineBreaks: true),
                       afterName.first == ":" && !afterName.hasPrefix(":=") {
                        if rejectLabels {
                            throw LilaSyntaxError(
                                "parameter labels are not allowed in '\(contextName)' bounds",
                                at: nameProbe
                            )
                        }
                        paramName = String(word)
                        nameProbe = afterName.dropFirst()
                        try Spaces(includesLineBreaks: true).parse(&nameProbe)
                        if (try? TypeAnnotation().parse(&nameProbe)) != nil {
                            try Spaces(includesLineBreaks: true).parse(&nameProbe)
                            if nameProbe.hasPrefix(":=") {
                                nameProbe = nameProbe.dropFirst(2)
                                try Spaces(includesLineBreaks: true).parse(&nameProbe)
                                _ = try? ExpressionParser(multiline: true).parse(&nameProbe)
                                let err = LilaCompileError.disallowedDefaultParameter(
                                    context: "\(contextName)s",
                                    param: paramName
                                )
                                let span = recorder?.spanForIndices(from: paramStart, to: nameProbe.startIndex)
                                throw span.map { err.withSpan($0) } ?? err
                            }
                        }
                    }
                }
                let paramType = try TypeAnnotation().parse(&input)
                params.append(LilaFunctionParam(type: paramType, isTake: isTake))
                try Spaces(includesLineBreaks: true).parse(&input)
                if input.hasPrefix(":=") {
                    let defaultStart = input.startIndex
                    input = input.dropFirst(2)
                    try Spaces(includesLineBreaks: true).parse(&input)
                    _ = try? ExpressionParser(multiline: true).parse(&input)
                    let err = LilaCompileError.disallowedDefaultParameter(
                        context: "\(contextName)s",
                        param: paramName
                    )
                    let span = recorder?.spanForIndices(from: defaultStart, to: input.startIndex)
                    throw span.map { err.withSpan($0) } ?? err
                }
                if input.first == "," {
                    input = input.dropFirst()
                } else if input.first == ")" {
                    input = input.dropFirst()
                    break
                } else {
                    throw LilaSyntaxError("expected ',' or ')' in \(contextName)", at: input)
                }
            }
        }
        try Spaces(includesLineBreaks: false).parse(&input)
        guard input.hasPrefix("->") else {
            throw LilaSyntaxError("expected '->' and return type in \(contextName)", at: start)
        }
        input = input.dropFirst(2)
        try Spaces(includesLineBreaks: false).parse(&input)
        let returnType = try TypeAnnotation().parse(&input)
        return (params: params, returnType: returnType)
    }

    private func parseFunctionType(_ input: inout Substring, annotations: LilaAnnotations = .empty) throws -> LilaType {
        let sig = try Self.parseFunctionSignature(&input, contextName: "function type")
        return .function(
            params: sig.params,
            returnType: sig.returnType,
            effects: annotations.effectiveEffects(default: .unannotatedDefault)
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
    func parse(_ input: inout Substring) throws -> LilaExpr {
        let startInput = input
        var rest = input
        var isNegative = false
        if rest.first == "-" {
            isNegative = true
            rest = rest.dropFirst()
        }
        let sign = isNegative ? "-" : ""
        do {
            let result = try LilaNumericLiteralScanner.scan(rest)
            input = result.remaining
            switch result.kind {
            case .integer(let literal):
                return .intLiteral(sign + literal)
            case .float(let literal):
                return .floatLiteral(sign + literal)
            }
        } catch let error as LilaNumericLiteralScanError {
            throw LilaSyntaxError(error.message, at: startInput)
        }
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

