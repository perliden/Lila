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
//     parentheses, where expression parsers are created with `multiline: true`.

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
        "let", "var", "if", "else", "print", "println", "true", "false",
        "while", "for", "in", "break", "continue", "func", "return", "struct",
        "object", "public", "private", "mutating", "self", "init",
        "newtype", "alias",
    ]
    static let builtIns: Set<String> = ["print", "println"]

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

    /// Skips a block comment `/* ... */`, handling nesting. Returns whether a newline was encountered inside.
    static func skipBlockComment(_ input: inout Substring) throws -> Bool {
        guard input.hasPrefix("/*") else { return false }
        let startIndex = input.startIndex
        var rest = input.dropFirst(2)
        var depth = 1
        var hadNewline = false

        while depth > 0 {
            if rest.isEmpty {
                throw LilaSyntaxError("unterminated block comment", at: input[startIndex...])
            }
            if rest.hasPrefix("/*") {
                depth += 1
                rest = rest.dropFirst(2)
            } else if rest.hasPrefix("*/") {
                depth -= 1
                rest = rest.dropFirst(2)
            } else {
                if let first = rest.first, first.isNewline {
                    hadNewline = true
                }
                rest = rest.dropFirst()
            }
        }
        input = rest
        return hadNewline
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
    static let logicalAnd: [OperatorEntry] = [
        OperatorEntry("&&", .logicalAnd),
    ]
    static let logicalOr: [OperatorEntry] = [
        OperatorEntry("||", .logicalOr),
    ]
}

// MARK: - Whitespace, comments and statement separators

/// Skips spaces, tabs, and comments. With `includesLineBreaks` it also skips newlines
/// (used inside parentheses, where newlines are not significant).
struct Spaces: Parser {
    var includesLineBreaks = false

    func parse(_ input: inout Substring) throws {
        while true {
            if let c = input.first, LilaLexicon.isInlineSpace(c) {
                input = input.dropFirst()
            } else if includesLineBreaks, let c = input.first, c.isNewline {
                input = input.dropFirst()
            } else if input.hasPrefix("//") {
                var rest = input.dropFirst(2)
                while let c = rest.first, !c.isNewline {
                    rest = rest.dropFirst()
                }
                if includesLineBreaks, let c = rest.first, c.isNewline {
                    rest = rest.dropFirst()
                }
                input = rest
            } else if input.hasPrefix("/*") {
                _ = try LilaLexicon.skipBlockComment(&input)
            } else {
                break
            }
        }
    }
}

/// Statement terminators: line breaks (`\n`, `\r\n`) and `;`, comments, with any amount of inline space
/// and any number of blank lines in between. Returns how many terminators were consumed.
struct StatementSeparators: Parser {
    func parse(_ input: inout Substring) throws -> Int {
        var count = 0
        while true {
            if let c = input.first, LilaLexicon.isInlineSpace(c) {
                input = input.dropFirst()
            } else if let c = input.first, c.isNewline || c == ";" {
                count += 1
                input = input.dropFirst()
            } else if input.hasPrefix("//") {
                var rest = input.dropFirst(2)
                while let c = rest.first, !c.isNewline {
                    rest = rest.dropFirst()
                }
                input = rest
            } else if input.hasPrefix("/*") {
                let hadNewline = try LilaLexicon.skipBlockComment(&input)
                if hadNewline {
                    count += 1
                }
            } else {
                break
            }
        }
        return count
    }
}

/// Succeeds (consuming trailing inline space and comments) only at the end of the source.
struct EndOfInput: Parser {
    func parse(_ input: inout Substring) throws {
        try Spaces().parse(&input)
        guard input.isEmpty else {
            throw LilaSyntaxError("unexpected input", at: input)
        }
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

/// An identifier that must not be a reserved keyword.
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

/// Decimal integer or floating-point literal (range checking happens during type checking).
struct NumericLiteral: Parser {
    func parse(_ input: inout Substring) throws -> LilaExpr {
        let startInput = input
        var rest = input
        var isNegative = false
        if rest.first == "-" {
            isNegative = true
            rest = rest.dropFirst()
        }
        let intDigits = rest.prefix(while: LilaLexicon.isDigit)
        guard !intDigits.isEmpty else {
            throw LilaSyntaxError("expected numeric literal", at: startInput)
        }
        let afterInt = rest[intDigits.endIndex...]

        // Check for floating-point fractional part, avoiding `..` range operator (`1..5`).
        if afterInt.first == "." && !afterInt.hasPrefix("..") {
            let afterDot = afterInt.dropFirst()
            if let nextAfterDot = afterDot.first, LilaLexicon.isDigit(nextAfterDot) {
                let fracDigits = afterDot.prefix(while: LilaLexicon.isDigit)
                var cursor = afterDot[fracDigits.endIndex...]

                var exponentPart = ""
                if let expChar = cursor.first, expChar == "e" || expChar == "E" {
                    var expCursor = cursor.dropFirst()
                    var expSign = ""
                    if let signChar = expCursor.first, signChar == "+" || signChar == "-" {
                        expSign = String(signChar)
                        expCursor = expCursor.dropFirst()
                    }
                    let expDigits = expCursor.prefix(while: LilaLexicon.isDigit)
                    guard !expDigits.isEmpty else {
                        throw LilaSyntaxError("invalid floating-point literal", at: startInput)
                    }
                    exponentPart = "\(expChar)\(expSign)\(expDigits)"
                    cursor = expCursor[expDigits.endIndex...]
                }

                if let trailing = cursor.first, LilaLexicon.isIdentifierContinue(trailing) {
                    throw LilaSyntaxError("invalid floating-point literal", at: startInput)
                }

                input = cursor
                let sign = isNegative ? "-" : ""
                return .floatLiteral("\(sign)\(intDigits).\(fracDigits)\(exponentPart)")
            }
        }

        if let next = afterInt.first, LilaLexicon.isIdentifierContinue(next) {
            throw LilaSyntaxError("invalid integer literal", at: startInput)
        }
        input = afterInt
        return .intLiteral((isNegative ? "-" : "") + String(intDigits))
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

// MARK: - Expressions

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
            var lookahead = input
            if let first = lookahead.first, LilaLexicon.isIdentifierStart(first) {
                if let name = try? Word().parse(&lookahead) {
                    var afterName = lookahead
                    try? Spaces(includesLineBreaks: false).parse(&afterName)
                    if afterName.first == ":" && !afterName.hasPrefix(":=") {
                        label = name
                        afterName = afterName.dropFirst()
                        input = afterName
                    }
                }
            }
            let expr = try ExpressionParser(multiline: true).parse(&input)
            args.append(LilaCallArg(label: label, expr: expr))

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

/// Postfix operators: member access `.field` and function/constructor calls `(...)`.
struct PostfixParser: Parser {
    var multiline = false

    func parse(_ input: inout Substring) throws -> LilaExpr {
        var expr = try AtomicParser(multiline: multiline).parse(&input)
        while true {
            var lookahead = input
            try Spaces(includesLineBreaks: false).parse(&lookahead)
            if lookahead.first == "(" {
                if case .variable(let name) = expr {
                    input = lookahead
                    let args = try CallArgsParser().parse(&input)
                    expr = .call(name: name, args: args)
                    continue
                } else if case .memberAccess(let target, let member) = expr {
                    input = lookahead
                    let args = try CallArgsParser().parse(&input)
                    expr = .methodCall(target: target, method: member, args: args)
                    continue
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

/// Unary operators: `!` and `-`.
struct UnaryParser: Parser {
    var multiline = false

    func parse(_ input: inout Substring) throws -> LilaExpr {
        var probe = input
        try Spaces(includesLineBreaks: multiline).parse(&probe)
        if probe.first == "!" {
            probe = probe.dropFirst()
            let operand = try UnaryParser(multiline: multiline).parse(&probe)
            input = probe
            return .unary(op: .not, expr: operand)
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

/// Non-associative comparison expressions.
struct ComparisonParser: Parser {
    var multiline = false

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

/// Top-level expression parser with full operator precedence hierarchy.
public struct ExpressionParser: Parser {
    public var multiline = false

    public init(multiline: Bool = false) {
        self.multiline = multiline
    }

    public func parse(_ input: inout Substring) throws -> LilaExpr {
        let comparison = ComparisonParser(multiline: multiline)
        let logicalAnd = LeftAssociative(
            operand: comparison,
            operators: LilaOperators.logicalAnd,
            multiline: multiline
        )
        let logicalOr = LeftAssociative(
            operand: logicalAnd,
            operators: LilaOperators.logicalOr,
            multiline: multiline
        )
        return try logicalOr.parse(&input)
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

/// `for varName in start..end block`
struct ForStatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("for").parse(&input)
        try Spaces().parse(&input)
        let varName = try Name(role: "loop variable name").parse(&input)
        try Spaces().parse(&input)
        try Keyword("in").parse(&input)
        let start = try ExpressionParser().parse(&input)
        try Spaces().parse(&input)
        try Symbol("..").parse(&input)
        let end = try ExpressionParser().parse(&input)
        let body = try BlockParser().parse(&input)
        return .forLoop(varName: varName, start: start, end: end, body: body)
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

/// `(p1: T1, p2: T2)` parameter list shared by free functions, methods, and `init`.
struct ParamListParser: Parser {
    func parse(_ input: inout Substring) throws -> [LilaParam] {
        try Spaces(includesLineBreaks: true).parse(&input)
        try Symbol("(").parse(&input)
        try Spaces(includesLineBreaks: true).parse(&input)
        var params: [LilaParam] = []
        var seenParams = Set<String>()
        if input.first != ")" {
            while true {
                try Spaces(includesLineBreaks: true).parse(&input)
                let pName = try Name(role: "parameter name").parse(&input)
                guard !seenParams.contains(pName) else {
                    throw LilaSyntaxError("duplicate parameter name '\(pName)'", at: input)
                }
                seenParams.insert(pName)
                try Spaces(includesLineBreaks: true).parse(&input)
                try Symbol(":").parse(&input)
                try Spaces(includesLineBreaks: true).parse(&input)
                let pType = try TypeAnnotation().parse(&input)
                params.append(LilaParam(name: pName, type: pType))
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

/// `func name(p1: T1, p2: T2) [-> TR] block`
struct FuncDeclarationParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("func").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "function name").parse(&input)
        let params = try ParamListParser().parse(&input)
        try Spaces().parse(&input)
        var returnType = LilaType.void
        if input.hasPrefix("->") {
            input = input.dropFirst(2)
            try Spaces().parse(&input)
            returnType = try TypeAnnotation().parse(&input)
        }
        let body = try BlockParser().parse(&input)
        return .funcDecl(name: name, params: params, returnType: returnType, body: body)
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

/// `struct Name { field1: Type1, field2: Type2 }`
/// Fields can be comma-separated, newline-separated, semicolon-separated, or mixed.
struct StructDeclarationParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("struct").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "struct name").parse(&input)
        try Spaces().parse(&input)
        try BlockOpen().parse(&input)
        var fields: [LilaStructField] = []
        var seenFields = Set<String>()
        while true {
            while true {
                if let c = input.first, LilaLexicon.isInlineSpace(c) || c.isNewline || c == ";" || c == "," {
                    input = input.dropFirst()
                } else if input.hasPrefix("//") {
                    var rest = input.dropFirst(2)
                    while let c = rest.first, !c.isNewline { rest = rest.dropFirst() }
                    input = rest
                } else if input.hasPrefix("/*") {
                    _ = try LilaLexicon.skipBlockComment(&input)
                } else {
                    break
                }
            }
            if input.first == LilaLexicon.blockClose {
                input = input.dropFirst()
                break
            }
            guard let first = input.first, LilaLexicon.isIdentifierStart(first) else {
                throw LilaSyntaxError("expected field declaration or '\(LilaLexicon.blockClose)'", at: input)
            }
            let fName = try Name(role: "field name").parse(&input)
            guard !seenFields.contains(fName) else {
                throw LilaSyntaxError("duplicate field name '\(fName)'", at: input)
            }
            seenFields.insert(fName)
            try Spaces().parse(&input)
            try Symbol(":").parse(&input)
            try Spaces().parse(&input)
            let fType = try TypeAnnotation().parse(&input)
            fields.append(LilaStructField(name: fName, type: fType))
        }
        return .structDecl(name: name, fields: fields)
    }
}

/// `object Name { members }`
/// Members may be fields (`[public|private] (let|var) name: Type [:= expr]`),
/// an explicit initializer (`[public|private] func init(...) { ... }`), or
/// methods (`[public|private] [mutating] func name(...) [-> Type] { ... }`).
struct ObjectDeclarationParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("object").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "object name").parse(&input)
        try BlockOpen().parse(&input)

        var fields: [LilaObjectField] = []
        var initializer: LilaObjectInit? = nil
        var methods: [LilaObjectMethod] = []
        var seenMembers = Set<String>()

        _ = try StatementSeparators().parse(&input)
        while !isAtBlockClose(input) {
            try Spaces().parse(&input)

            var explicitVisibility: LilaVisibility? = nil
            var visProbe = input
            if let first = visProbe.first, LilaLexicon.isIdentifierStart(first),
               let firstWord = try? Word().parse(&visProbe),
               firstWord == "public" || firstWord == "private" {
                explicitVisibility = (firstWord == "public") ? .public : .private
                input = visProbe
                try Spaces().parse(&input)
            }

            guard let memberFirst = input.first, LilaLexicon.isIdentifierStart(memberFirst) else {
                throw LilaSyntaxError("expected member declaration ('let', 'var', 'func', or 'mutating func')", at: input)
            }
            var kwProbe = input
            let kw = try Word().parse(&kwProbe)

            switch kw {
            case "let", "var":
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
                    visibility: explicitVisibility ?? .private,
                    isMutable: isMutable,
                    name: fieldName,
                    type: fieldType,
                    defaultValue: defaultValue
                ))

            case "mutating", "func":
                var isMutating = false
                if kw == "mutating" {
                    isMutating = true
                    input = kwProbe
                    try Spaces().parse(&input)
                    try Keyword("func").parse(&input)
                } else {
                    input = kwProbe
                }
                try Spaces().parse(&input)
                let memberPos = input
                var initProbe = input
                if let nextWord = try? Word().parse(&initProbe), nextWord == "init" {
                    if isMutating {
                        throw LilaSyntaxError("'init' cannot be marked 'mutating'", at: memberPos)
                    }
                    guard initializer == nil else {
                        throw LilaSyntaxError("duplicate 'init' in object '\(name)'", at: memberPos)
                    }
                    input = initProbe
                    let params = try ParamListParser().parse(&input)
                    var retProbe = input
                    try Spaces().parse(&retProbe)
                    if retProbe.hasPrefix("->") {
                        throw LilaSyntaxError("'init' cannot specify a return type", at: retProbe)
                    }
                    let body = try BlockParser().parse(&input)
                    initializer = LilaObjectInit(
                        visibility: explicitVisibility ?? .public,
                        params: params,
                        body: body
                    )
                } else {
                    let methodName = try Name(role: "method name").parse(&input)
                    guard !seenMembers.contains(methodName) else {
                        throw LilaSyntaxError("duplicate member name '\(methodName)' in object '\(name)'", at: memberPos)
                    }
                    seenMembers.insert(methodName)
                    let params = try ParamListParser().parse(&input)
                    try Spaces().parse(&input)
                    var returnType = LilaType.void
                    if input.hasPrefix("->") {
                        input = input.dropFirst(2)
                        try Spaces().parse(&input)
                        returnType = try TypeAnnotation().parse(&input)
                    }
                    let body = try BlockParser().parse(&input)
                    methods.append(LilaObjectMethod(
                        visibility: explicitVisibility ?? .private,
                        isMutating: isMutating,
                        name: methodName,
                        params: params,
                        returnType: returnType,
                        body: body
                    ))
                }

            default:
                throw LilaSyntaxError(
                    "expected member declaration ('let', 'var', 'func', or 'mutating func'), found '\(kw)'",
                    at: input
                )
            }

            let separators = try StatementSeparators().parse(&input)
            if isAtBlockClose(input) { break }
            guard separators > 0 else {
                throw LilaSyntaxError("expected end of object member (newline or ';')", at: input)
            }
        }

        try BlockClose().parse(&input)
        return .objectDecl(name: name, fields: fields, initializer: initializer, methods: methods)
    }

    private func isAtBlockClose(_ input: Substring) -> Bool {
        var probe = input
        return (try? BlockClose().parse(&probe)) != nil
    }
}

/// `newtype NewTypeName = ExistingType`
struct NewtypeDeclarationParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("newtype").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "newtype name").parse(&input)
        try Spaces().parse(&input)
        guard input.first == "=" && !input.hasPrefix("==") else {
            throw LilaSyntaxError("expected '=' in newtype declaration", at: input)
        }
        input = input.dropFirst()
        try Spaces().parse(&input)
        let underlying = try TypeAnnotation().parse(&input)
        return .newtypeDecl(name: name, underlyingType: underlying)
    }
}

/// `alias AliasName = ExistingName`
struct AliasDeclarationParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("alias").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "alias name").parse(&input)
        try Spaces().parse(&input)
        guard input.first == "=" && !input.hasPrefix("==") else {
            throw LilaSyntaxError("expected '=' in alias declaration", at: input)
        }
        input = input.dropFirst()
        try Spaces().parse(&input)
        let target = try Name(role: "alias target").parse(&input)
        return .aliasDecl(name: name, target: target)
    }
}

/// Statement dispatcher.
struct StatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        var probe = input
        try Spaces().parse(&probe)
        guard let first = probe.first else {
            throw LilaSyntaxError("expected statement, found end of input", at: probe)
        }

        if LilaLexicon.isIdentifierStart(first) {
            var wordProbe = probe
            let word = try Word().parse(&wordProbe)

            switch word {
            case "let": return try LetDeclaration().parse(&input)
            case "var": return try VarDeclaration().parse(&input)
            case "if": return try IfStatementParser().parse(&input)
            case "while": return try WhileStatementParser().parse(&input)
            case "for": return try ForStatementParser().parse(&input)
            case "break": return try BreakStatementParser().parse(&input)
            case "continue": return try ContinueStatementParser().parse(&input)
            case "func": return try FuncDeclarationParser().parse(&input)
            case "return": return try ReturnStatementParser().parse(&input)
            case "struct": return try StructDeclarationParser().parse(&input)
            case "object": return try ObjectDeclarationParser().parse(&input)
            case "newtype": return try NewtypeDeclarationParser().parse(&input)
            case "alias": return try AliasDeclarationParser().parse(&input)
            case "print", "println": return try BuiltInCall().parse(&input)
            case "public", "private", "mutating":
                throw LilaSyntaxError("'\(word)' can only be used inside an 'object' declaration", at: probe)
            case "else":
                throw LilaSyntaxError(
                    "'else' must follow the closing '\(LilaLexicon.blockClose)' of an 'if' block on the same line",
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

/// Parses a LILA program into a list of top-level statements.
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
