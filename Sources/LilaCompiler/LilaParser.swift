// LilaParser.swift
//
// Scannerless parser for the LILA prototype, built on Point-Free's swift-parsing.
//
// Layering (top to bottom):
//   parseLila            entry point, error translation to line/column
//   StatementList        newline / ';' separated statements, ends at a "closer"
//   StatementParser      dispatches on the leading keyword
//   Let/Var/BuiltIn/If   individual statements (never mention braces)
//   BlockParser          the ONLY place that wraps a statement list in delimiters
//   ExpressionParser     one parser per precedence level
//   lexical parsers      Spaces, Keyword, Symbol, Name, literals
//
// Conventions:
//   * Every parser skips its OWN leading inline whitespace (spaces/tabs) and never
//     trailing whitespace, so parsers compose without hidden state.
//   * Newlines are never skipped implicitly. They are statement terminators, except inside
//     parentheses, where expression parsers are created with `multiline: true`.
//   * Parsers that are (mutually) recursive implement `parse` by hand instead of using
//     `body`, which avoids circular opaque return types.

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
    static let keywords: Set<String> = ["let", "var", "if", "else", "print", "println", "true", "false"]
    static let builtIns: Set<String> = ["print", "println"]

    /// BLOCK DELIMITERS: the single place that knows what opens and closes a block.
    ///
    /// Migration path to the off-side rule: add a pre-pass that rewrites indentation changes into
    /// two private-use characters (for example U+E000 for INDENT and U+E001 for DEDENT), then set
    /// these two constants to them. Statement parsing, the AST and the separator rules stay as is.
    static let blockOpen: Character = "{"
    static let blockClose: Character = "}"

    static func isInlineSpace(_ c: Character) -> Bool {
        c == " " || c == "\t"
    }

    static func isDigit(_ c: Character) -> Bool {
        guard let a = c.asciiValue else { return false }
        return a >= 48 && a <= 57
    }

    static func isIdentifierStart(_ c: Character) -> Bool {
        guard let a = c.asciiValue else { return false }
        return (a >= 65 && a <= 90) || (a >= 97 && a <= 122) || a == 95
    }

    static func isIdentifierContinue(_ c: Character) -> Bool {
        isIdentifierStart(c) || isDigit(c)
    }
}

struct OperatorEntry: Sendable {
    let symbol: String
    let op: LilaBinaryOp

    init(_ symbol: String, _ op: LilaBinaryOp) {
        self.symbol = symbol
        self.op = op
    }
}

/// Operator tables. Longer symbols must come before their prefixes (`++` before `+`, `<=` before `<`).
enum LilaOperators {
    static let multiplicative: [OperatorEntry] = [
        OperatorEntry("*", .multiply),
        OperatorEntry("/", .divide),
    ]
    static let additive: [OperatorEntry] = [
        OperatorEntry("++", .concat),
        OperatorEntry("+", .add),
        OperatorEntry("-", .subtract),
    ]
    static let comparison: [OperatorEntry] = [
        OperatorEntry("==", .equal),
        OperatorEntry("!=", .notEqual),
        OperatorEntry("<=", .lessThanOrEqual),
        OperatorEntry(">=", .greaterThanOrEqual),
        OperatorEntry("<", .lessThan),
        OperatorEntry(">", .greaterThan),
    ]
}

// MARK: - Whitespace and statement separators

/// Skips spaces and tabs. With `includesLineBreaks` it also skips newlines
/// (used only inside parentheses, where newlines are not significant).
struct Spaces: Parser {
    var includesLineBreaks = false

    var body: some Parser<Substring, Void> {
        Skip {
            Prefix<Substring> { [multiline = includesLineBreaks] c in
                LilaLexicon.isInlineSpace(c) || (multiline && c.isNewline)
            }
        }
    }
}

/// Statement terminators: line breaks (`\n`, `\r\n`) and `;`, with any amount of inline space
/// and any number of blank lines in between. Returns how many terminators were consumed
/// (zero is allowed, so callers decide whether a terminator is required).
struct StatementSeparators: Parser {
    func parse(_ input: inout Substring) throws -> Int {
        var count = 0
        while let c = input.first {
            if LilaLexicon.isInlineSpace(c) {
                input = input.dropFirst()
            } else if c.isNewline || c == ";" {
                count += 1
                input = input.dropFirst()
            } else {
                break
            }
        }
        return count
    }
}

/// Succeeds (consuming trailing inline space) only at the end of the source.
struct EndOfInput: Parser {
    func parse(_ input: inout Substring) throws {
        try Spaces().parse(&input)
        guard input.isEmpty else {
            throw LilaSyntaxError("unexpected input", at: input)
        }
    }
}

// MARK: - Block delimiters (the only parsers that know about `{` and `}`)

struct BlockOpen: Parser {
    func parse(_ input: inout Substring) throws {
        try Spaces().parse(&input)
        guard input.first == LilaLexicon.blockOpen else {
            throw LilaSyntaxError("expected '\(LilaLexicon.blockOpen)'", at: input)
        }
        input = input.dropFirst()
    }
}

struct BlockClose: Parser {
    func parse(_ input: inout Substring) throws {
        try Spaces().parse(&input)
        guard input.first == LilaLexicon.blockClose else {
            throw LilaSyntaxError("expected '\(LilaLexicon.blockClose)'", at: input)
        }
        input = input.dropFirst()
    }
}

/// `open statements close`, producing a plain statement list.
struct BlockParser: Parser {
    func parse(_ input: inout Substring) throws -> [LilaStmt] {
        try BlockOpen().parse(&input)
        let statements = try StatementList(statement: StatementParser(), closer: BlockClose()).parse(&input)
        try BlockClose().parse(&input)
        return statements
    }
}

// MARK: - Statement lists

/// Parses `terminators* (statement terminators+)* statement?` up to (but excluding) `closer`.
/// The closer is only used as a lookahead and is never consumed here.
/// The last statement before the closer does not need a terminator, but two statements
/// must always be separated by a newline or `;`, even after a closing brace.
struct StatementList<Statement: Parser, Closer: Parser>: Parser
where Statement.Input == Substring, Statement.Output == LilaStmt, Closer.Input == Substring {
    let statement: Statement
    let closer: Closer

    func parse(_ input: inout Substring) throws -> [LilaStmt] {
        var statements: [LilaStmt] = []
        _ = try StatementSeparators().parse(&input)
        while !isAtEnd(input) {
            statements.append(try statement.parse(&input))
            let separators = try StatementSeparators().parse(&input)
            if isAtEnd(input) { break }
            guard separators > 0 else {
                throw LilaSyntaxError("expected end of statement (newline or ';')", at: input)
            }
        }
        return statements
    }

    private func isAtEnd(_ input: Substring) -> Bool {
        var probe = input
        return (try? closer.parse(&probe)) != nil
    }
}

// MARK: - Lexical parsers

struct Keyword: Parser {
    let word: String

    init(_ word: String) {
        self.word = word
    }

    func parse(_ input: inout Substring) throws {
        let found = input.prefix(while: LilaLexicon.isIdentifierContinue)
        guard found == word[...] else {
            throw LilaSyntaxError("expected '\(word)'", at: input)
        }
        input = input[found.endIndex...]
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
        guard let first = input.first, LilaLexicon.isIdentifierStart(first) else {
            throw LilaSyntaxError("expected identifier", at: input)
        }
        let word = input.prefix(while: LilaLexicon.isIdentifierContinue)
        input = input[word.endIndex...]
        return String(word)
    }
}

/// An identifier that must not be a reserved keyword. `role` only shapes the error messages.
struct Name: Parser {
    var role = "identifier"

    func parse(_ input: inout Substring) throws -> String {
        var probe = input
        guard let first = probe.first, LilaLexicon.isIdentifierStart(first) else {
            throw LilaSyntaxError("expected \(role)", at: input)
        }
        let word = try Word().parse(&probe)
        guard !LilaLexicon.keywords.contains(word) else {
            throw LilaSyntaxError("'\(word)' is a reserved keyword and cannot be used as \(role)", at: input)
        }
        input = probe
        return word
    }
}

struct TypeAnnotation: Parser {
    var body: some Parser<Substring, LilaType> {
        Name(role: "type name").map { LilaType(name: $0) }
    }
}

/// Signed 32-bit integer literal. A leading `-` is accepted here, which is only reachable in
/// operand position: after an operand, `-` is consumed as the binary subtraction operator first.
struct IntegerLiteral: Parser {
    func parse(_ input: inout Substring) throws -> Int32 {
        var rest = input
        var isNegative = false
        if rest.first == "-" {
            isNegative = true
            rest = rest.dropFirst()
        }
        let digits = rest.prefix(while: LilaLexicon.isDigit)
        guard !digits.isEmpty else {
            throw LilaSyntaxError(
                isNegative
                    ? "'-' must be directly followed by an integer literal (unary minus on other expressions is not supported)"
                    : "expected integer literal",
                at: input
            )
        }
        if let next = rest[digits.endIndex...].first, LilaLexicon.isIdentifierContinue(next) {
            throw LilaSyntaxError("invalid integer literal", at: input)
        }
        guard let value = Int32((isNegative ? "-" : "") + String(digits)) else {
            throw LilaSyntaxError("integer literal is out of range for Int32", at: input)
        }
        input = rest[digits.endIndex...]
        return value
    }
}

/// Double-quoted string with the escapes `\n \t \r \0 \\ \"`. The AST stores the decoded value.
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

// MARK: - Expressions (one parser per precedence level)

/// `operand (op operand)*`, folded to the left. Used for the multiplicative and additive levels.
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
            guard let match = operators.first(where: { lookahead.hasPrefix($0.symbol) }) else {
                return lhs
            }
            lookahead = lookahead.dropFirst(match.symbol.count)
            let rhs = try operand.parse(&lookahead)
            input = lookahead
            lhs = .binary(op: match.op, lhs: lhs, rhs: rhs)
        }
    }
}

/// Lowest precedence level: comparison. Comparison operators are NON-associative:
/// `a < b < c` is rejected at parse time (it could never type-check).
struct ExpressionParser: Parser {
    var multiline = false

    func parse(_ input: inout Substring) throws -> LilaExpr {
        let multiplicative = LeftAssociative(
            operand: PrimaryParser(multiline: multiline),
            operators: LilaOperators.multiplicative,
            multiline: multiline
        )
        let additive = LeftAssociative(
            operand: multiplicative,
            operators: LilaOperators.additive,
            multiline: multiline
        )

        let lhs = try additive.parse(&input)

        var lookahead = input
        try Spaces(includesLineBreaks: multiline).parse(&lookahead)
        guard let match = LilaOperators.comparison.first(where: { lookahead.hasPrefix($0.symbol) }) else {
            return lhs
        }
        lookahead = lookahead.dropFirst(match.symbol.count)
        let rhs = try additive.parse(&lookahead)

        var afterRhs = lookahead
        try Spaces(includesLineBreaks: multiline).parse(&afterRhs)
        if LilaOperators.comparison.contains(where: { afterRhs.hasPrefix($0.symbol) }) {
            throw LilaSyntaxError("comparison operators cannot be chained; use parentheses", at: afterRhs)
        }

        input = lookahead
        return .binary(op: match.op, lhs: lhs, rhs: rhs)
    }
}

/// Highest precedence level: parenthesised expressions, literals and variables.
struct PrimaryParser: Parser {
    var multiline = false

    func parse(_ input: inout Substring) throws -> LilaExpr {
        try Spaces(includesLineBreaks: multiline).parse(&input)
        guard let first = input.first else {
            throw LilaSyntaxError("expected expression, found end of input", at: input)
        }

        if first == "(" {
            input = input.dropFirst()
            // Newlines are insignificant inside parentheses.
            let inner = try ExpressionParser(multiline: true).parse(&input)
            try Spaces(includesLineBreaks: true).parse(&input)
            try Symbol(")").parse(&input)
            return inner
        }
        if first == "\"" {
            return .string(try StringLiteral().parse(&input))
        }
        if first == "-" || LilaLexicon.isDigit(first) {
            return .integer(try IntegerLiteral().parse(&input))
        }
        if LilaLexicon.isIdentifierStart(first) {
            let start = input
            let word = try Word().parse(&input)
            switch word {
            case "true": return .boolean(true)
            case "false": return .boolean(false)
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

// MARK: - Statements

/// `name: Type := expr`, shared by `let` and `var`.
struct BindingClause: Parser {
    var body: some Parser<Substring, (String, LilaType, LilaExpr)> {
        Parse(input: Substring.self) {
            Spaces()
            Name(role: "variable name")
            Spaces()
            Symbol(":")
            Spaces()
            TypeAnnotation()
            Spaces()
            Symbol(":=")
            ExpressionParser()
        }
    }
}

struct LetDeclaration: Parser {
    var body: some Parser<Substring, LilaStmt> {
        Parse(input: Substring.self) {
            Spaces()
            Keyword("let")
            BindingClause()
        }
        .map { LilaStmt.letDecl(name: $0.0, type: $0.1, value: $0.2) }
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

struct BuiltInName: Parser {
    func parse(_ input: inout Substring) throws -> String {
        var probe = input
        let word = try Word().parse(&probe)
        guard LilaLexicon.builtIns.contains(word) else {
            throw LilaSyntaxError("expected 'print' or 'println'", at: input)
        }
        input = probe
        return word
    }
}

/// `print(expr)` and `println(expr)`.
struct BuiltInCall: Parser {
    var body: some Parser<Substring, LilaStmt> {
        Parse(input: Substring.self) {
            Spaces()
            BuiltInName()
            Spaces()
            Symbol("(")
            ExpressionParser(multiline: true)
            Spaces(includesLineBreaks: true)
            Symbol(")")
        }
        .map { LilaStmt.builtInCall(name: $0.0, arg: $0.1) }
    }
}

/// `if expr block` and `if expr block else block`.
/// `else` must be on the same line as the closing delimiter of the first block, because a line
/// break there terminates the `if` statement. Written by hand (no `body`) because it is recursive.
struct IfStatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("if").parse(&input)
        let condition = try ExpressionParser().parse(&input)
        let thenBranch = try BlockParser().parse(&input)

        var lookahead = input
        try Spaces().parse(&lookahead)
        guard (try? Keyword("else").parse(&lookahead)) != nil else {
            return .ifElse(cond: condition, thenBranch: thenBranch, elseBranch: nil)
        }

        var afterElse = lookahead
        try Spaces().parse(&afterElse)
        if (try? Keyword("if").parse(&afterElse)) != nil {
            throw LilaSyntaxError("'else if' is not supported; write 'else { if ... }'", at: lookahead)
        }

        let elseBranch = try BlockParser().parse(&lookahead)
        input = lookahead
        return .ifElse(cond: condition, thenBranch: thenBranch, elseBranch: elseBranch)
    }
}

/// Dispatches on the leading keyword, which gives precise error messages
/// instead of an aggregate "no alternative matched" failure.
struct StatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        var probe = input
        try Spaces().parse(&probe)
        guard let first = probe.first else {
            throw LilaSyntaxError("expected statement, found end of input", at: probe)
        }
        guard LilaLexicon.isIdentifierStart(first) else {
            throw LilaSyntaxError("expected statement, found '\(first)'", at: probe)
        }
        var wordProbe = probe
        let word = try Word().parse(&wordProbe)

        switch word {
        case "let": return try LetDeclaration().parse(&input)
        case "var": return try VarDeclaration().parse(&input)
        case "if": return try IfStatementParser().parse(&input)
        case "print", "println": return try BuiltInCall().parse(&input)
        case "else":
            throw LilaSyntaxError(
                "'else' must follow the closing '\(LilaLexicon.blockClose)' of an 'if' block on the same line",
                at: probe
            )
        default:
            throw LilaSyntaxError("expected statement, found '\(word)'", at: probe)
        }
    }
}

// MARK: - Entry point

/// Parses a LILA program into a list of top-level statements.
/// - Throws: `LilaParseError` with a 1-based line and column.
public func parseLila(source: String) throws -> [LilaStmt] {
    var input = source[...]
    do {
        return try StatementList(statement: StatementParser(), closer: EndOfInput()).parse(&input)
    } catch let error as LilaSyntaxError {
        throw LilaParseError(message: error.message, source: source, at: error.position)
    } catch {
        throw LilaParseError(message: String(describing: error), source: source, at: input.startIndex)
    }
}
