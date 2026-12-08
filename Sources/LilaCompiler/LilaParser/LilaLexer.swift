// LilaLexer.swift
//
// Token-stream lexer front-end (`LilaTokenKind`, `LilaToken`, `LilaTokenStream`,
// `LilaLexer`) producing tokens with exact `SourceSpan` metadata.

import Foundation

/// Token categories emitted by `LilaLexer`.
public enum LilaTokenKind: Equatable, Hashable, Sendable {
    case keyword(String)
    case identifier(String)
    case intLiteral(String)
    case floatLiteral(String)
    case stringLiteral(String)
    case docComment(String)
    case operatorSymbol(String)
    case lParen
    case rParen
    case lBrace
    case rBrace
    case lBracket
    case rBracket
    case comma
    case colon
    case semicolon
    case dot
    case at
    case question
    case newline
    case eof
}

/// A single lexical token paired with its `SourceSpan` and leading horizontal whitespace flag.
public struct LilaToken: Equatable, Sendable {
    public let kind: LilaTokenKind
    public let lexeme: String
    public let span: SourceSpan
    public let hadLeadingSpace: Bool

    public init(
        kind: LilaTokenKind,
        lexeme: String,
        span: SourceSpan,
        hadLeadingSpace: Bool = false
    ) {
        self.kind = kind
        self.lexeme = lexeme
        self.span = span
        self.hadLeadingSpace = hadLeadingSpace
    }
}

/// O(1) indexed cursor over a pre-lexed `[LilaToken]` array with checkpoint/restore support.
public struct LilaTokenStream: Sendable {
    public let tokens: [LilaToken]
    public private(set) var index: Int = 0

    public init(tokens: [LilaToken]) {
        self.tokens = tokens
    }

    public var isAtEnd: Bool {
        current.kind == .eof
    }

    public var current: LilaToken {
        peek(0)
    }

    public var currentSpan: SourceSpan {
        current.span
    }

    public func peek(_ offset: Int = 0) -> LilaToken {
        let target = index + offset
        if tokens.isEmpty {
            return LilaToken(kind: .eof, lexeme: "", span: SourceSpan(line: 1, column: 1))
        }
        if target < 0 {
            return tokens[0]
        }
        if target >= tokens.count {
            return tokens[tokens.count - 1]
        }
        return tokens[target]
    }

    @discardableResult
    public mutating func advance() -> LilaToken {
        let tok = current
        if index + 1 < tokens.count {
            index += 1
        }
        return tok
    }

    public func checkpoint() -> Int {
        index
    }

    public mutating func restore(_ mark: Int) {
        if tokens.isEmpty {
            index = 0
        } else {
            index = min(max(0, mark), tokens.count - 1)
        }
    }

    public mutating func skipNewlines() {
        while current.kind == .newline {
            advance()
        }
    }

    public mutating func match(_ kind: LilaTokenKind) -> Bool {
        if current.kind == kind {
            advance()
            return true
        }
        return false
    }

    public mutating func expect(_ kind: LilaTokenKind, message: String) throws -> LilaToken {
        guard current.kind == kind else {
            throw LilaParseError(message: message, span: current.span)
        }
        return advance()
    }
}

/// Token-stream lexer for LILA source strings, preserving exact `SourceSpan` locations.
public enum LilaLexer {
    private static let multiCharOperators: [String] = [
        "..<", ":=", "->", "=>", "..", "++", "==", "!=", "<=", ">=",
        "&&", "||", "+=", "-=", "*=", "/=", "%=",
    ]

    private static let singleCharOperators: Set<Character> = [
        "+", "-", "*", "/", "%", "<", ">", "=", "!", "&", "|", "^", "~", "#",
    ]

    /// Tokenizes `source` into `[LilaToken]` terminated by `.eof`.
    public static func tokenize(source: String, fileName: String? = nil) throws -> [LilaToken] {
        let lineIndex = SourceLineIndex(source: source)
        var tokens: [LilaToken] = []
        var cursor = source[...]
        var hadLeadingSpace = false

        func makeSpan(from start: Substring.Index, to end: Substring.Index) -> SourceSpan {
            lineIndex.span(from: start, to: end, in: source, file: fileName)
        }

        func appendToken(_ kind: LilaTokenKind, start: Substring.Index, end: Substring.Index) {
            let lexeme = String(source[start..<end])
            tokens.append(LilaToken(
                kind: kind,
                lexeme: lexeme,
                span: makeSpan(from: start, to: end),
                hadLeadingSpace: hadLeadingSpace
            ))
            hadLeadingSpace = false
        }

        while !cursor.isEmpty {
            let start = cursor.startIndex
            let ch = cursor.first!

            // Horizontal whitespace
            if ch == " " || ch == "\t" {
                hadLeadingSpace = true
                cursor = cursor.dropFirst()
                continue
            }

            // Newlines (\r\n, \n, \r, or Unicode newline)
            var nlIdx = start
            if LilaLexicon.advanceIfNewline(cursor, index: &nlIdx) {
                let lexeme = String(source[start..<nlIdx])
                tokens.append(LilaToken(
                    kind: .newline,
                    lexeme: lexeme,
                    span: makeSpan(from: start, to: nlIdx),
                    hadLeadingSpace: hadLeadingSpace
                ))
                hadLeadingSpace = false
                cursor = source[nlIdx...]
                continue
            }

            // Comments: line (`//`, `///`) and nested block (`/* ... */`, `/** ... */`)
            if cursor.hasPrefix("//") {
                var sub = cursor
                LilaLexicon.skipLineComment(&sub)
                let end = sub.startIndex
                let slice = source[start..<end]
                if slice.hasPrefix("///") {
                    let afterThree = slice.utf8.index(slice.startIndex, offsetBy: 3)
                    let isQuadSlash = afterThree < slice.endIndex && slice.utf8[afterThree] == 0x2F
                    if !isQuadSlash {
                        var docBody = slice[afterThree...]
                        if docBody.first == " " {
                            docBody = docBody.dropFirst()
                        }
                        tokens.append(LilaToken(
                            kind: .docComment(String(docBody)),
                            lexeme: String(slice),
                            span: makeSpan(from: start, to: end),
                            hadLeadingSpace: hadLeadingSpace
                        ))
                        hadLeadingSpace = false
                    }
                }
                cursor = sub
                continue
            }

            if cursor.hasPrefix("/*") {
                var sub = cursor
                let res = LilaLexicon.scanBlockComment(&sub)
                guard res.closed else {
                    let errSpan = makeSpan(from: res.errorPos, to: res.errorPos)
                    throw LilaParseError(message: "unterminated block comment", span: errSpan)
                }
                let end = sub.startIndex
                let slice = source[start..<end]
                if slice.hasPrefix("/**"), slice.hasSuffix("*/"), slice.utf8.count >= 5 {
                    let fourth = slice.utf8.index(slice.startIndex, offsetBy: 3)
                    if slice.utf8[fourth] != 0x2A {
                        let innerStart = slice.utf8.index(slice.startIndex, offsetBy: 3)
                        let innerEnd = slice.utf8.index(slice.endIndex, offsetBy: -2)
                        tokens.append(LilaToken(
                            kind: .docComment(String(slice[innerStart..<innerEnd])),
                            lexeme: String(slice),
                            span: makeSpan(from: start, to: end),
                            hadLeadingSpace: hadLeadingSpace
                        ))
                        hadLeadingSpace = false
                    }
                }
                cursor = sub
                continue
            }

            // Identifiers and keywords
            if let (word, rest) = LilaLexicon.peekWord(cursor) {
                let wordStr = String(word)
                let kind: LilaTokenKind = LilaLexicon.keywords.contains(wordStr)
                    ? .keyword(wordStr)
                    : .identifier(wordStr)
                appendToken(kind, start: start, end: rest.startIndex)
                cursor = rest
                continue
            }

            // Numeric literals (binary, octal, hex, decimal int, float)
            if LilaLexicon.isDigit(ch) {
                let (kind, afterNum) = try scanNumericToken(
                    from: cursor,
                    lineIndex: lineIndex,
                    source: source,
                    fileName: fileName
                )
                appendToken(kind, start: start, end: afterNum.startIndex)
                cursor = afterNum
                continue
            }

            // String literals
            if ch == "\"" {
                var sub = cursor
                let strVal: String
                do {
                    strVal = try StringLiteral().parse(&sub)
                } catch let err as LilaSyntaxError {
                    let errSpan = makeSpan(from: err.position, to: err.position)
                    throw LilaParseError(message: err.message, span: errSpan)
                }
                appendToken(.stringLiteral(strVal), start: start, end: sub.startIndex)
                cursor = sub
                continue
            }

            // Multi-character operators (longest match first)
            var matchedMultiOp: String? = nil
            for op in multiCharOperators where cursor.hasPrefix(op) {
                matchedMultiOp = op
                break
            }
            if let op = matchedMultiOp {
                let end = cursor.index(start, offsetBy: op.count)
                appendToken(.operatorSymbol(op), start: start, end: end)
                cursor = source[end...]
                continue
            }

            // Single-character delimiters
            let nextIdx = cursor.index(after: start)
            switch ch {
            case "(":
                appendToken(.lParen, start: start, end: nextIdx)
                cursor = source[nextIdx...]
            case ")":
                appendToken(.rParen, start: start, end: nextIdx)
                cursor = source[nextIdx...]
            case "{":
                appendToken(.lBrace, start: start, end: nextIdx)
                cursor = source[nextIdx...]
            case "}":
                appendToken(.rBrace, start: start, end: nextIdx)
                cursor = source[nextIdx...]
            case "[":
                appendToken(.lBracket, start: start, end: nextIdx)
                cursor = source[nextIdx...]
            case "]":
                appendToken(.rBracket, start: start, end: nextIdx)
                cursor = source[nextIdx...]
            case ",":
                appendToken(.comma, start: start, end: nextIdx)
                cursor = source[nextIdx...]
            case ":":
                appendToken(.colon, start: start, end: nextIdx)
                cursor = source[nextIdx...]
            case ";":
                appendToken(.semicolon, start: start, end: nextIdx)
                cursor = source[nextIdx...]
            case ".":
                appendToken(.dot, start: start, end: nextIdx)
                cursor = source[nextIdx...]
            case "@":
                appendToken(.at, start: start, end: nextIdx)
                cursor = source[nextIdx...]
            case "?":
                appendToken(.question, start: start, end: nextIdx)
                cursor = source[nextIdx...]
            default:
                if singleCharOperators.contains(ch) {
                    appendToken(.operatorSymbol(String(ch)), start: start, end: nextIdx)
                    cursor = source[nextIdx...]
                } else {
                    let errSpan = makeSpan(from: start, to: nextIdx)
                    throw LilaParseError(message: "unexpected character '\(ch)'", span: errSpan)
                }
            }
        }

        let eofSpan = lineIndex.span(from: source.endIndex, to: source.endIndex, in: source, file: fileName)
        tokens.append(LilaToken(kind: .eof, lexeme: "", span: eofSpan, hadLeadingSpace: hadLeadingSpace))
        return tokens
    }

    private static func scanDigits(
        in rest: Substring,
        isValidDigit: (Character) -> Bool,
        invalidMessage: String,
        startSpan: SourceSpan
    ) throws -> (digits: Substring, after: Substring) {
        guard let first = rest.first, isValidDigit(first) else {
            throw LilaParseError(message: invalidMessage, span: startSpan)
        }
        let scanned = rest.prefix(while: { isValidDigit($0) || $0 == "_" })
        if scanned.last == "_" {
            throw LilaParseError(message: invalidMessage, span: startSpan)
        }
        return (scanned, rest[scanned.endIndex...])
    }

    private static func scanNumericToken(
        from input: Substring,
        lineIndex: SourceLineIndex,
        source: String,
        fileName: String?
    ) throws -> (LilaTokenKind, Substring) {
        let start = input.startIndex
        let startSpan = lineIndex.span(from: start, to: start, in: source, file: fileName)

        func scanRadix(isValidDigit: (Character) -> Bool, invalidMessage: String) throws -> (LilaTokenKind, Substring) {
            let prefix = input.prefix(2)
            let afterPrefix = input.dropFirst(2)
            let (digits, afterInt) = try scanDigits(
                in: afterPrefix,
                isValidDigit: isValidDigit,
                invalidMessage: invalidMessage,
                startSpan: startSpan
            )
            if let next = afterInt.first, LilaLexicon.isIdentifierContinue(next) {
                throw LilaParseError(message: invalidMessage, span: startSpan)
            }
            return (.intLiteral(String(prefix) + String(digits)), afterInt)
        }

        if input.hasPrefix("0b") || input.hasPrefix("0B") {
            return try scanRadix(isValidDigit: LilaLexicon.isBinaryDigit, invalidMessage: "invalid binary integer literal")
        }
        if input.hasPrefix("0o") || input.hasPrefix("0O") {
            return try scanRadix(isValidDigit: LilaLexicon.isOctalDigit, invalidMessage: "invalid octal integer literal")
        }
        if input.hasPrefix("0x") || input.hasPrefix("0X") {
            return try scanRadix(isValidDigit: LilaLexicon.isHexDigit, invalidMessage: "invalid hexadecimal integer literal")
        }

        let (intDigits, afterInt) = try scanDigits(
            in: input,
            isValidDigit: LilaLexicon.isDigit,
            invalidMessage: "invalid integer literal",
            startSpan: startSpan
        )

        // Float literal (avoiding `..` range operator such as `1..5`).
        if afterInt.first == "." && !afterInt.hasPrefix("..") {
            let afterDot = afterInt.dropFirst()
            if let nextAfterDot = afterDot.first, LilaLexicon.isDigit(nextAfterDot) {
                let (fracDigits, afterFrac) = try scanDigits(
                    in: afterDot,
                    isValidDigit: LilaLexicon.isDigit,
                    invalidMessage: "invalid floating-point literal",
                    startSpan: startSpan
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
                    let (expDigits, afterExp) = try scanDigits(
                        in: expCursor,
                        isValidDigit: LilaLexicon.isDigit,
                        invalidMessage: "invalid floating-point literal",
                        startSpan: startSpan
                    )
                    exponentPart = "\(expChar)\(expSign)\(expDigits)"
                    cursor = afterExp
                }

                if let trailing = cursor.first, LilaLexicon.isIdentifierContinue(trailing) {
                    throw LilaParseError(message: "invalid floating-point literal", span: startSpan)
                }
                return (.floatLiteral("\(intDigits).\(fracDigits)\(exponentPart)"), cursor)
            }
        }

        if let next = afterInt.first, LilaLexicon.isIdentifierContinue(next) {
            throw LilaParseError(message: "invalid integer literal", span: startSpan)
        }
        return (.intLiteral(String(intDigits)), afterInt)
    }
}
