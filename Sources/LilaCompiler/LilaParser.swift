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
        "let", "var", "if", "else", "print", "println", "true", "false",
        "while", "for", "in", "break", "continue", "func", "return", "struct",
        "object", "public", "private", "mutating", "self", "init",
        "newtype", "alias", "typespec", "implements", "extend", "sealed", "operator", "comptime",
        "union", "match",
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
/// (used inside parentheses and generic lists, where newlines are not significant).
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

/// A single generic argument: a type, or a compile-time constant (integer or Bool literal).
/// Bare function names parse as ordinary names and are classified by the type checker.
struct TypeArgParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaType {
        if let first = input.first, first.isASCII, first.isNumber || first == "-" {
            var probe = input
            var text = ""
            if probe.first == "-" {
                text = "-"
                probe = probe.dropFirst()
                try Spaces(includesLineBreaks: false).parse(&probe)
            }
            let digits = probe.prefix(while: { $0.isASCII && $0.isNumber })
            guard !digits.isEmpty, let value = Int64(text + digits) else {
                throw LilaSyntaxError("expected a type or integer constant in generic argument list", at: input)
            }
            input = probe[digits.endIndex...]
            return .constant(.int(value))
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

/// Parses concrete, generic, `Self`, and associated type projections (`T.Element`, `Box<Int>.Element`).
struct TypeAnnotation: Parser {
    func parse(_ input: inout Substring) throws -> LilaType {
        if input.first == "(" {
            return try parseFunctionType(&input)
        }
        let basePos = input
        let baseName = try Name(role: "type name").parse(&input)
        var current = LilaType(name: baseName)

        var probe = input
        try Spaces(includesLineBreaks: false).parse(&probe)
        if probe.first == "<" {
            if baseName == "Self" {
                throw LilaSyntaxError("'Self' cannot take generic type arguments", at: basePos)
            }
            let args = try TypeArgListParser().parse(&probe)
            input = probe
            current = .generic(name: baseName, args: args)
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
            input = dotProbe
            current = .associated(base: current, member: member)
        }

        return current
    }
}

extension TypeAnnotation {
    /// `(T1, T2) -> R` — right-associative, so `() -> () -> Int` is a function returning a function.
    func parseFunctionType(_ input: inout Substring) throws -> LilaType {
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
        return .function(params: params, returnType: returnType)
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
        .not,
    ]

    func parse(_ input: inout Substring) throws -> LilaOperatorSymbol {
        try Spaces().parse(&input)
        for sym in Self.symbols where input.hasPrefix(sym.rawValue) {
            input = input.dropFirst(sym.rawValue.count)
            return sym
        }
        throw LilaSyntaxError(
            "expected operator symbol ('+', '-', '*', '/', '++', '==', '!=', '<', '<=', '>', '>=', '!')",
            at: input
        )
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

// MARK: - Typespecs & Generics Parsers

/// `Name [<TypeArgs>]`
struct TypespecRefParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaTypespecRef {
        try Spaces().parse(&input)
        let name = try Name(role: "typespec name").parse(&input)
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
            let pos = input

            var isComptime = false
            var kwProbe = input
            if (try? Keyword("comptime").parse(&kwProbe)) != nil, kwProbe.first.map({ $0 == " " || $0 == "\t" || $0 == "\n" }) == true {
                guard allowComptime else {
                    throw LilaSyntaxError("compile-time parameters are not allowed in this declaration", at: input)
                }
                isComptime = true
                input = kwProbe
                try Spaces(includesLineBreaks: true).parse(&input)
                sawComptime = true
            } else if sawComptime {
                throw LilaSyntaxError("type parameters must come before compile-time parameters", at: input)
            }

            let namePos = input
            let name = try Name(role: isComptime ? "compile-time parameter name" : "type parameter name").parse(&input)
            guard !seen.contains(name) else {
                throw LilaSyntaxError("duplicate type parameter '\(name)'", at: namePos)
            }
            seen.insert(name)
            _ = pos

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
    private struct OperatorKey: Hashable {
        let op: LilaOperatorSymbol
        let arity: Int
    }

    func parse(_ input: inout Substring) throws -> [LilaTypespecMember] {
        try Spaces().parse(&input)
        try Keyword("object").parse(&input)
        try BlockOpen().parse(&input)

        var members: [LilaTypespecMember] = []
        var seenNames = Set<String>()
        var seenOperators = Set<OperatorKey>()

        _ = try StatementSeparators().parse(&input)
        while !isAtBlockClose(input) {
            try Spaces().parse(&input)

            var visProbe = input
            if let first = visProbe.first, LilaLexicon.isIdentifierStart(first),
               let firstWord = try? Word().parse(&visProbe),
               firstWord == "public" || firstWord == "private" {
                if firstWord == "private" {
                    throw LilaSyntaxError("typespec requirements cannot be marked 'private'", at: input)
                }
                input = visProbe
                try Spaces().parse(&input)
            }

            guard let memberFirst = input.first, LilaLexicon.isIdentifierStart(memberFirst) else {
                throw LilaSyntaxError(
                    "expected typespec requirement ('type', 'let', 'var', 'func', 'mutating func', or 'operator')",
                    at: input
                )
            }
            var kwProbe = input
            let kw = try Word().parse(&kwProbe)

            switch kw {
            case "type":
                input = kwProbe
                try Spaces().parse(&input)
                let pos = input
                let assocName = try Name(role: "associated type name").parse(&input)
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

            case "mutating", "func":
                var isMutating = false
                if kw == "mutating" {
                    isMutating = true
                    input = kwProbe
                    try Spaces().parse(&input)
                    var opProbe = input
                    if (try? Word().parse(&opProbe)) == "operator" {
                        throw LilaSyntaxError("'operator' cannot be marked 'mutating'", at: input)
                    }
                    try Keyword("func").parse(&input)
                } else {
                    input = kwProbe
                }
                try Spaces().parse(&input)
                let pos = input
                var initProbe = input
                if (try? Word().parse(&initProbe)) == "init" {
                    throw LilaSyntaxError("'init' cannot be declared in a typespec", at: pos)
                }
                let methodName = try Name(role: "method name").parse(&input)
                guard !seenNames.contains(methodName) else {
                    throw LilaSyntaxError("duplicate requirement '\(methodName)' in typespec", at: pos)
                }
                seenNames.insert(methodName)
                let params = try ParamListParser().parse(&input)
                var retProbe = input
                try Spaces(includesLineBreaks: false).parse(&retProbe)
                var returnType = LilaType.void
                if retProbe.hasPrefix("->") {
                    retProbe = retProbe.dropFirst(2)
                    try Spaces(includesLineBreaks: false).parse(&retProbe)
                    returnType = try TypeAnnotation().parse(&retProbe)
                    input = retProbe
                }
                var bodyProbe = input
                try Spaces(includesLineBreaks: false).parse(&bodyProbe)
                if bodyProbe.first == LilaLexicon.blockOpen {
                    throw LilaSyntaxError("typespec method requirement cannot have a body", at: bodyProbe)
                }
                members.append(.method(isMutating: isMutating, name: methodName, params: params, returnType: returnType))

            case "operator":
                input = kwProbe
                let opPos = input
                let op = try OperatorSymbolParser().parse(&input)
                let params = try ParamListParser().parse(&input)
                try validateOperatorSignature(op: op, paramCount: params.count, at: opPos)
                let key = OperatorKey(op: op, arity: params.count)
                guard !seenOperators.contains(key) else {
                    throw LilaSyntaxError("duplicate operator requirement '\(op.rawValue)' in typespec", at: opPos)
                }
                seenOperators.insert(key)

                try Spaces(includesLineBreaks: false).parse(&input)
                guard input.hasPrefix("->") else {
                    throw LilaSyntaxError("expected '->' and return type in operator requirement", at: input)
                }
                input = input.dropFirst(2)
                try Spaces(includesLineBreaks: false).parse(&input)
                let returnType = try TypeAnnotation().parse(&input)

                var bodyProbe = input
                try Spaces(includesLineBreaks: false).parse(&bodyProbe)
                if bodyProbe.first == LilaLexicon.blockOpen {
                    throw LilaSyntaxError("typespec operator requirement cannot have a body", at: bodyProbe)
                }
                members.append(.operatorReq(op: op, params: params, returnType: returnType))

            default:
                throw LilaSyntaxError(
                    "expected typespec requirement ('type', 'let', 'var', 'func', 'mutating func', or 'operator'), found '\(kw)'",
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

    private func isAtBlockClose(_ input: Substring) -> Bool {
        var probe = input
        return (try? BlockClose().parse(&probe)) != nil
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
        var wordProbe = input
        if let first = wordProbe.first, LilaLexicon.isIdentifierStart(first),
           let word = try? Word().parse(&wordProbe), word == "object" {
            let members = try TypespecBodyParser().parse(&input)
            return .behavioral(members: members)
        }
        let ref = try TypespecRefParser().parse(&input)
        return .named(name: ref.name, typeArgs: ref.typeArgs)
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

/// Postfix operators: member access `.field`, generic calls `<T>(...)`, and calls `(...)`.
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
                } else if case .call = expr {
                    input = lookahead
                    let args = try CallArgsParser().parse(&input)
                    expr = .callValue(callee: expr, args: args)
                    continue
                } else if case .callValue = expr {
                    input = lookahead
                    let args = try CallArgsParser().parse(&input)
                    expr = .callValue(callee: expr, args: args)
                    continue
                } else if case .methodCall = expr {
                    input = lookahead
                    let args = try CallArgsParser().parse(&input)
                    expr = .callValue(callee: expr, args: args)
                    continue
                }
                break
            } else if lookahead.first == "<" && !lookahead.hasPrefix("<=") {
                if case .variable(let name) = expr {
                    var genericProbe = lookahead
                    if let typeArgs = try? TypeArgListParser().parse(&genericProbe) {
                        try? Spaces(includesLineBreaks: false).parse(&genericProbe)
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

/// `(p1: T1, p2: T2)` parameter list shared by free functions, methods, operators, and `init`.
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

/// `func name [<T, ...>] (p1: T1, p2: T2) [-> TR] block`
struct FuncDeclarationParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("func").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "function name").parse(&input)
        var typeParams: [LilaTypeParam] = []
        var gpProbe = input
        try Spaces(includesLineBreaks: false).parse(&gpProbe)
        if gpProbe.first == "<" {
            typeParams = try GenericParamListParser().parse(&gpProbe)
            input = gpProbe
        }
        let params = try ParamListParser().parse(&input)
        try Spaces().parse(&input)
        var returnType = LilaType.void
        if input.hasPrefix("->") {
            input = input.dropFirst(2)
            try Spaces().parse(&input)
            returnType = try TypeAnnotation().parse(&input)
        }
        let body = try BlockParser().parse(&input)
        return .funcDecl(name: name, typeParams: typeParams, params: params, returnType: returnType, body: body)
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

/// `[sealed] struct Name [<T, ...>] [implements ...] { field1: Type1, field2: Type2 }`
struct StructDeclarationParser: Parser {
    var isSealed = false

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("struct").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "struct name").parse(&input)

        var typeParams: [LilaTypeParam] = []
        var gpProbe = input
        try Spaces(includesLineBreaks: false).parse(&gpProbe)
        if gpProbe.first == "<" {
            typeParams = try GenericParamListParser().parse(&gpProbe)
            input = gpProbe
        }

        var conformances: [LilaTypespecRef] = []
        var confProbe = input
        try Spaces(includesLineBreaks: false).parse(&confProbe)
        if (try? Keyword("implements").parse(&confProbe)) != nil {
            conformances = try ConformanceListParser().parse(&input)
        }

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
        return .structDecl(name: name, isSealed: isSealed, typeParams: typeParams, conformances: conformances, fields: fields)
    }
}

/// `[sealed] object Name [<T, ...>] [implements ...] { members }`
struct ObjectDeclarationParser: Parser {
    var isSealed = false

    private struct OperatorKey: Hashable {
        let op: LilaOperatorSymbol
        let arity: Int
    }

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("object").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "object name").parse(&input)

        var typeParams: [LilaTypeParam] = []
        var gpProbe = input
        try Spaces(includesLineBreaks: false).parse(&gpProbe)
        if gpProbe.first == "<" {
            typeParams = try GenericParamListParser().parse(&gpProbe)
            input = gpProbe
        }

        var conformances: [LilaTypespecRef] = []
        var confProbe = input
        try Spaces(includesLineBreaks: false).parse(&confProbe)
        if (try? Keyword("implements").parse(&confProbe)) != nil {
            conformances = try ConformanceListParser().parse(&input)
        }

        try BlockOpen().parse(&input)

        var associatedTypes: [LilaAssociatedTypeBinding] = []
        var fields: [LilaObjectField] = []
        var initializer: LilaObjectInit? = nil
        var methods: [LilaObjectMethod] = []
        var operators: [LilaOperatorDecl] = []
        var seenMembers = Set<String>()
        var seenAssocTypes = Set<String>()
        var seenOperators = Set<OperatorKey>()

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
                throw LilaSyntaxError(
                    "expected member declaration ('let', 'var', 'func', 'mutating func', 'operator', or 'type')",
                    at: input
                )
            }
            var kwProbe = input
            let kw = try Word().parse(&kwProbe)

            switch kw {
            case "type":
                if explicitVisibility != nil {
                    throw LilaSyntaxError("visibility modifier cannot be used on associated type binding", at: input)
                }
                input = kwProbe
                try Spaces().parse(&input)
                let assocPos = input
                let assocName = try Name(role: "associated type name").parse(&input)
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
                    var opProbe = input
                    if (try? Word().parse(&opProbe)) == "operator" {
                        throw LilaSyntaxError("'operator' cannot be marked 'mutating'", at: input)
                    }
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

            case "operator":
                input = kwProbe
                let opPos = input
                let op = try OperatorSymbolParser().parse(&input)
                let params = try ParamListParser().parse(&input)
                try validateOperatorSignature(op: op, paramCount: params.count, at: opPos)
                let key = OperatorKey(op: op, arity: params.count)
                guard !seenOperators.contains(key) else {
                    throw LilaSyntaxError("duplicate operator '\(op.rawValue)' in object '\(name)'", at: opPos)
                }
                seenOperators.insert(key)

                try Spaces().parse(&input)
                guard input.hasPrefix("->") else {
                    throw LilaSyntaxError("expected '->' and return type in operator declaration", at: input)
                }
                input = input.dropFirst(2)
                try Spaces().parse(&input)
                let returnType = try TypeAnnotation().parse(&input)
                let body = try BlockParser().parse(&input)
                operators.append(LilaOperatorDecl(
                    visibility: explicitVisibility ?? .private,
                    op: op,
                    params: params,
                    returnType: returnType,
                    body: body
                ))

            default:
                throw LilaSyntaxError(
                    "expected member declaration ('let', 'var', 'func', 'mutating func', 'operator', or 'type'), found '\(kw)'",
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
        return .objectDecl(
            name: name,
            isSealed: isSealed,
            typeParams: typeParams,
            conformances: conformances,
            associatedTypes: associatedTypes,
            fields: fields,
            initializer: initializer,
            methods: methods,
            operators: operators
        )
    }

    private func isAtBlockClose(_ input: Substring) -> Bool {
        var probe = input
        return (try? BlockClose().parse(&probe)) != nil
    }
}

/// `[sealed] newtype NewTypeName = ExistingType [implements ...]`
struct NewtypeDeclarationParser: Parser {
    var isSealed = false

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

        var conformances: [LilaTypespecRef] = []
        var confProbe = input
        try Spaces(includesLineBreaks: false).parse(&confProbe)
        if (try? Keyword("implements").parse(&confProbe)) != nil {
            conformances = try ConformanceListParser().parse(&input)
        }

        return .newtypeDecl(name: name, isSealed: isSealed, underlyingType: underlying, conformances: conformances)
    }
}

/// `alias AliasName = ExistingName | GenericType<...>`
struct AliasDeclarationParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("alias").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "alias name").parse(&input)
        var aliasParams: [LilaTypeParam] = []
        var gpProbe = input
        try Spaces(includesLineBreaks: false).parse(&gpProbe)
        if gpProbe.first == "<" {
            aliasParams = try GenericParamListParser(allowComptime: true).parse(&gpProbe)
            input = gpProbe
        }
        try Spaces().parse(&input)
        guard input.first == "=" && !input.hasPrefix("==") else {
            throw LilaSyntaxError("expected '=' in alias declaration", at: input)
        }
        input = input.dropFirst()
        try Spaces().parse(&input)
        if !aliasParams.isEmpty {
            let target = try TypeAnnotation().parse(&input)
            return .genericAliasDecl(name: name, typeParams: aliasParams, targetType: target)
        }
        var typeProbe = input
        if input.first == "(" {
            let fnType = try TypeAnnotation().parse(&input)
            return .aliasTypeDecl(name: name, targetType: fnType)
        }
        let target = try Name(role: "alias target").parse(&input)
        var afterTarget = input
        try Spaces(includesLineBreaks: false).parse(&afterTarget)
        if afterTarget.first == "<" || (afterTarget.first == "." && !afterTarget.hasPrefix("..")) {
            let fullType = try TypeAnnotation().parse(&typeProbe)
            input = typeProbe
            return .aliasTypeDecl(name: name, targetType: fullType)
        }
        return .aliasDecl(name: name, target: target)
    }
}

/// `[sealed] typespec Name [<T, ...>] [for TypeA, TypeB] [= TypespecExpr]`
struct TypespecDeclarationParser: Parser {
    var isSealed = false

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("typespec").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "typespec name").parse(&input)

        var typeParams: [LilaTypeParam] = []
        var gpProbe = input
        try Spaces(includesLineBreaks: false).parse(&gpProbe)
        if gpProbe.first == "<" {
            typeParams = try GenericParamListParser(allowComptime: false).parse(&gpProbe)
            input = gpProbe
        }

        var permittedTypes: [String]? = nil
        var forProbe = input
        try Spaces(includesLineBreaks: false).parse(&forProbe)
        if (try? Keyword("for").parse(&forProbe)) != nil {
            guard isSealed else {
                throw LilaSyntaxError("'for' permitted-type list can only be used on a 'sealed typespec'", at: forProbe)
            }
            var allowed: [String] = []
            var seen = Set<String>()
            while true {
                try Spaces(includesLineBreaks: false).parse(&forProbe)
                let pos = forProbe
                let tName = try Name(role: "permitted type name").parse(&forProbe)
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
            name: name,
            isSealed: isSealed,
            typeParams: typeParams,
            permittedTypes: permittedTypes,
            body: body
        )
    }
}

/// `extend [<T, ...>] TargetType implements Spec1, Spec2 [{ members }]`
struct ExtendDeclarationParser: Parser {
    private struct OperatorKey: Hashable {
        let op: LilaOperatorSymbol
        let arity: Int
    }

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("extend").parse(&input)
        try Spaces().parse(&input)

        var typeParams: [LilaTypeParam] = []
        if input.first == "<" {
            typeParams = try GenericParamListParser(allowComptime: false).parse(&input)
            try Spaces().parse(&input)
        }

        let targetType = try TypeAnnotation().parse(&input)
        let conformances = try ConformanceListParser().parse(&input)

        var associatedTypes: [LilaAssociatedTypeBinding] = []
        var methods: [LilaObjectMethod] = []
        var operators: [LilaOperatorDecl] = []
        var seenAssocTypes = Set<String>()
        var seenMethods = Set<String>()
        var seenOperators = Set<OperatorKey>()

        var bodyProbe = input
        try Spaces(includesLineBreaks: false).parse(&bodyProbe)
        if bodyProbe.first == LilaLexicon.blockOpen {
            try BlockOpen().parse(&bodyProbe)
            input = bodyProbe

            _ = try StatementSeparators().parse(&input)
            while !isAtBlockClose(input) {
                try Spaces().parse(&input)

                var visProbe = input
                if let first = visProbe.first, LilaLexicon.isIdentifierStart(first),
                   let firstWord = try? Word().parse(&visProbe),
                   firstWord == "public" || firstWord == "private" {
                    if firstWord == "private" {
                        throw LilaSyntaxError("members declared in 'extend' cannot be 'private'", at: input)
                    }
                    input = visProbe
                    try Spaces().parse(&input)
                }

                guard let memberFirst = input.first, LilaLexicon.isIdentifierStart(memberFirst) else {
                    throw LilaSyntaxError("expected 'type', 'func', or 'operator' in 'extend' block", at: input)
                }
                var kwProbe = input
                let kw = try Word().parse(&kwProbe)

                switch kw {
                case "type":
                    input = kwProbe
                    try Spaces().parse(&input)
                    let pos = input
                    let assocName = try Name(role: "associated type name").parse(&input)
                    guard !seenAssocTypes.contains(assocName) else {
                        throw LilaSyntaxError("duplicate associated type '\(assocName)' in 'extend'", at: pos)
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

                case "mutating":
                    throw LilaSyntaxError("'mutating' methods are not supported in 'extend'", at: input)

                case "let", "var":
                    throw LilaSyntaxError("stored fields cannot be added in 'extend'", at: input)

                case "func":
                    input = kwProbe
                    try Spaces().parse(&input)
                    let pos = input
                    var initProbe = input
                    if (try? Word().parse(&initProbe)) == "init" {
                        throw LilaSyntaxError("'init' cannot be declared in 'extend'", at: pos)
                    }
                    let methodName = try Name(role: "method name").parse(&input)
                    guard !seenMethods.contains(methodName) else {
                        throw LilaSyntaxError("duplicate method '\(methodName)' in 'extend'", at: pos)
                    }
                    seenMethods.insert(methodName)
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
                        visibility: .public,
                        isMutating: false,
                        name: methodName,
                        params: params,
                        returnType: returnType,
                        body: body
                    ))

                case "operator":
                    input = kwProbe
                    let opPos = input
                    let op = try OperatorSymbolParser().parse(&input)
                    let params = try ParamListParser().parse(&input)
                    try validateOperatorSignature(op: op, paramCount: params.count, at: opPos)
                    let key = OperatorKey(op: op, arity: params.count)
                    guard !seenOperators.contains(key) else {
                        throw LilaSyntaxError("duplicate operator '\(op.rawValue)' in 'extend'", at: opPos)
                    }
                    seenOperators.insert(key)

                    try Spaces().parse(&input)
                    guard input.hasPrefix("->") else {
                        throw LilaSyntaxError("expected '->' and return type in operator declaration", at: input)
                    }
                    input = input.dropFirst(2)
                    try Spaces().parse(&input)
                    let returnType = try TypeAnnotation().parse(&input)
                    let body = try BlockParser().parse(&input)
                    operators.append(LilaOperatorDecl(
                        visibility: .public,
                        op: op,
                        params: params,
                        returnType: returnType,
                        body: body
                    ))

                default:
                    throw LilaSyntaxError("expected 'type', 'func', or 'operator' in 'extend' block, found '\(kw)'", at: input)
                }

                let separators = try StatementSeparators().parse(&input)
                if isAtBlockClose(input) { break }
                guard separators > 0 else {
                    throw LilaSyntaxError("expected end of 'extend' member (newline or ';')", at: input)
                }
            }

            try BlockClose().parse(&input)
        }

        return .extendDecl(
            typeParams: typeParams,
            targetType: targetType,
            conformances: conformances,
            associatedTypes: associatedTypes,
            methods: methods,
            operators: operators
        )
    }

    private func isAtBlockClose(_ input: Substring) -> Bool {
        var probe = input
        return (try? BlockClose().parse(&probe)) != nil
    }
}

/// `[sealed] union Name [<T, ...>] [implements ...] = [|] Variant1(...) | Variant2`
struct UnionDeclarationParser: Parser {
    var isSealed = false

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("union").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "union name").parse(&input)

        var typeParams: [LilaTypeParam] = []
        var gpProbe = input
        try Spaces(includesLineBreaks: false).parse(&gpProbe)
        if gpProbe.first == "<" {
            typeParams = try GenericParamListParser().parse(&gpProbe)
            input = gpProbe
        }

        var conformances: [LilaTypespecRef] = []
        var confProbe = input
        try Spaces(includesLineBreaks: false).parse(&confProbe)
        if (try? Keyword("implements").parse(&confProbe)) != nil {
            conformances = try ConformanceListParser().parse(&input)
        }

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

        return .unionDecl(
            name: name,
            isSealed: isSealed,
            typeParams: typeParams,
            conformances: conformances,
            variants: variants
        )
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

/// Parses a match arm pattern: `_`, `Name`, `Variant(p1, p2)`, or `Union.Variant(p1, p2)`.
struct PatternParser: Parser {
    var multiline = false

    func parse(_ input: inout Substring) throws -> LilaPattern {
        try Spaces(includesLineBreaks: multiline).parse(&input)
        guard let first = input.first, LilaLexicon.isIdentifierStart(first) else {
            throw LilaSyntaxError("expected pattern", at: input)
        }
        var wordProbe = input
        let rawWord = try Word().parse(&wordProbe)
        if rawWord == "_" {
            input = wordProbe
            return .wildcard
        }

        let name = try Name(role: "pattern").parse(&input)
        var probe = input
        try Spaces(includesLineBreaks: false).parse(&probe)

        if probe.first == "." && !probe.hasPrefix("..") {
            probe = probe.dropFirst()
            try Spaces(includesLineBreaks: false).parse(&probe)
            let variantName = try Name(role: "variant name").parse(&probe)
            var parenProbe = probe
            try Spaces(includesLineBreaks: false).parse(&parenProbe)
            var subpatterns: [LilaPattern] = []
            if parenProbe.first == "(" {
                subpatterns = try parseSubpatterns(&parenProbe)
                probe = parenProbe
            }
            input = probe
            return .variant(typeName: name, name: variantName, subpatterns: subpatterns)
        } else if probe.first == "(" {
            let subpatterns = try parseSubpatterns(&probe)
            input = probe
            return .variant(typeName: nil, name: name, subpatterns: subpatterns)
        }

        return .identifier(name)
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

/// `match expr { Pattern => { ... } ... }`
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
            try Spaces().parse(&input)
            try Symbol("=>").parse(&input)
            let body = try BlockParser().parse(&input)
            arms.append(LilaMatchArm(pattern: pattern, body: body))

            let separators = try StatementSeparators().parse(&input)
            var commaProbe = input
            try Spaces(includesLineBreaks: false).parse(&commaProbe)
            var consumedComma = false
            if commaProbe.first == "," {
                input = commaProbe.dropFirst()
                _ = try StatementSeparators().parse(&input)
                consumedComma = true
            }
            if isAtBlockClose(input) { break }
            guard separators > 0 || consumedComma else {
                throw LilaSyntaxError("expected newline, ';', or ',' between match arms", at: input)
            }
        }

        try BlockClose().parse(&input)
        return .matchStmt(subject: subject, arms: arms)
    }

    private func isAtBlockClose(_ input: Substring) -> Bool {
        var probe = input
        return (try? BlockClose().parse(&probe)) != nil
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
            case "struct": return try StructDeclarationParser(isSealed: false).parse(&input)
            case "union": return try UnionDeclarationParser(isSealed: false).parse(&input)
            case "match": return try MatchStatementParser().parse(&input)
            case "object": return try ObjectDeclarationParser(isSealed: false).parse(&input)
            case "newtype": return try NewtypeDeclarationParser(isSealed: false).parse(&input)
            case "alias": return try AliasDeclarationParser().parse(&input)
            case "typespec": return try TypespecDeclarationParser(isSealed: false).parse(&input)
            case "extend": return try ExtendDeclarationParser().parse(&input)
            case "sealed":
                try Spaces().parse(&wordProbe)
                guard let nextFirst = wordProbe.first, LilaLexicon.isIdentifierStart(nextFirst) else {
                    throw LilaSyntaxError("'sealed' must precede 'typespec', 'object', 'struct', 'union', or 'newtype'", at: wordProbe)
                }
                var nextProbe = wordProbe
                let targetKw = try Word().parse(&nextProbe)
                switch targetKw {
                case "typespec":
                    input = wordProbe
                    return try TypespecDeclarationParser(isSealed: true).parse(&input)
                case "object":
                    input = wordProbe
                    return try ObjectDeclarationParser(isSealed: true).parse(&input)
                case "struct":
                    input = wordProbe
                    return try StructDeclarationParser(isSealed: true).parse(&input)
                case "union":
                    input = wordProbe
                    return try UnionDeclarationParser(isSealed: true).parse(&input)
                case "newtype":
                    input = wordProbe
                    return try NewtypeDeclarationParser(isSealed: true).parse(&input)
                default:
                    throw LilaSyntaxError("'sealed' can only modify 'typespec', 'object', 'struct', 'union', or 'newtype'", at: wordProbe)
                }
            case "print", "println": return try BuiltInCall().parse(&input)
            case "public", "private", "mutating":
                throw LilaSyntaxError("'\(word)' can only be used inside an 'object' declaration", at: probe)
            case "implements":
                throw LilaSyntaxError("'implements' can only be used in type or 'extend' declarations", at: probe)
            case "operator":
                throw LilaSyntaxError("'operator' can only be used inside 'typespec', 'object', or 'extend'", at: probe)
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
