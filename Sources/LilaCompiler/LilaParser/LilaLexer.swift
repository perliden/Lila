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
    /// Raw source body (between the quotes) of an opted-in `fmt"..."` literal.
    case interpolatedString(String)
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
        if tokens.isEmpty {
            return LilaToken(kind: .eof, lexeme: "", span: SourceSpan(line: 1, column: 1))
        }
        // Avoid forming `index + offset` so extreme offsets cannot trap on overflow.
        if offset < 0 {
            if offset < -index { return tokens[0] }
            return tokens[index + offset]
        }
        let remaining = tokens.count - 1 - index
        if offset > remaining { return tokens[tokens.count - 1] }
        return tokens[index + offset]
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
        "..<", ":=", "->", "=>", "|>", "..", "++", "==", "!=", "<=", ">=",
        "&&", "||", "+=", "-=", "*=", "/=", "%=",
    ]

    private static let multiCharOperatorsByFirstCharacter: [Character: [String]] = {
        var grouped: [Character: [String]] = [:]
        for op in multiCharOperators {
            if let first = op.first {
                grouped[first, default: []].append(op)
            }
        }
        return grouped
    }()

    private static func isSingleCharOperator(_ ch: Character) -> Bool {
        switch ch {
        case "+", "-", "*", "/", "%", "<", ">", "=", "!", "&", "|", "^", "~", "#":
            return true
        default:
            return false
        }
    }

    /// Tokenizes `source` into `[LilaToken]` terminated by `.eof`.
    public static func tokenize(source: String, fileName: String? = nil) throws -> [LilaToken] {
        try tokenize(source: source, fileName: fileName, lineIndex: SourceLineIndex(source: source))
    }

    static func tokenize(
        source: String,
        fileName: String?,
        lineIndex: SourceLineIndex
    ) throws -> [LilaToken] {
        var tokens: [LilaToken] = []
        tokens.reserveCapacity(max(16, min(65536, source.utf8.count / 6)))
        var cursor = source[...]
        var hadLeadingSpace = false
        var offsetAnchorIndex = source.utf8.startIndex
        var offsetAnchorValue = 0

        func utf8Offset(of index: Substring.Index) -> Int {
            let target = index.samePosition(in: source.utf8) ?? source.utf8.endIndex
            if target >= offsetAnchorIndex {
                offsetAnchorValue += source.utf8.distance(from: offsetAnchorIndex, to: target)
                offsetAnchorIndex = target
                return offsetAnchorValue
            }
            let value = lineIndex.utf8Offset(of: target, in: source)
            offsetAnchorIndex = target
            offsetAnchorValue = value
            return value
        }

        func makeSpan(from start: Substring.Index, to end: Substring.Index) -> SourceSpan {
            let startPos = lineIndex.position(atUTF8Offset: utf8Offset(of: start))
            let endPos = lineIndex.position(atUTF8Offset: utf8Offset(of: end))
            guard endPos.utf8Offset >= startPos.utf8Offset else {
                return SourceSpan(
                    file: fileName,
                    line: startPos.line,
                    column: startPos.column,
                    utf8Offset: startPos.utf8Offset
                )
            }
            return SourceSpan(
                file: fileName,
                line: startPos.line,
                column: startPos.column,
                length: endPos.utf8Offset - startPos.utf8Offset,
                endLine: endPos.line,
                endColumn: endPos.column,
                utf8Offset: startPos.utf8Offset
            )
        }

        func appendToken(
            _ kind: LilaTokenKind,
            start: Substring.Index,
            end: Substring.Index,
            lexeme: String? = nil
        ) {
            let text = lexeme ?? String(source[start..<end])
            tokens.append(LilaToken(
                kind: kind,
                lexeme: text,
                span: makeSpan(from: start, to: end),
                hadLeadingSpace: hadLeadingSpace
            ))
            hadLeadingSpace = false
        }

        while let ch = cursor.first {
            let start = cursor.startIndex

            // Horizontal whitespace
            if ch == " " || ch == "\t" {
                hadLeadingSpace = true
                cursor = cursor.dropFirst()
                continue
            }

            // Newlines (\r\n, \n, \r, or Unicode newline)
            var nlIdx = start
            if LilaLexicon.advanceIfNewline(cursor, index: &nlIdx) {
                appendToken(.newline, start: start, end: nlIdx)
                cursor = source[nlIdx...]
                continue
            }

            // Comments: line (`//`, `///`) and nested block (`/* ... */`, `/** ... */`)
            if cursor.hasPrefix("//") {
                var sub = cursor
                LilaLexicon.skipLineComment(&sub)
                let end = sub.startIndex
                if let body = LilaLexicon.lineDocCommentBody(source[start..<end]) {
                    appendToken(.docComment(body), start: start, end: end)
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
                if let body = LilaLexicon.blockDocCommentBody(source[start..<end]) {
                    appendToken(.docComment(body), start: start, end: end)
                }
                cursor = sub
                continue
            }

            // Identifiers and keywords (and opted-in fmt"..." literals)
            if let (word, rest) = LilaLexicon.peekWord(cursor) {
                let wordStr = String(word)
                if wordStr == "fmt", rest.first == "\"" {
                    let bodyStart = rest.index(after: rest.startIndex)
                    do {
                        let afterLiteral = try scanInterpolatedStringLiteral(rest)
                        let bodyEnd = rest.index(before: afterLiteral.startIndex)
                        let body = String(source[bodyStart..<bodyEnd])
                        appendToken(.interpolatedString(body), start: start, end: afterLiteral.startIndex)
                        cursor = afterLiteral
                    } catch let err as LilaSyntaxError {
                        let errSpan = makeSpan(from: err.position, to: err.position)
                        throw LilaParseError(message: err.message, span: errSpan)
                    }
                    continue
                }
                let kind: LilaTokenKind = LilaLexicon.keywords.contains(wordStr)
                    ? .keyword(wordStr)
                    : .identifier(wordStr)
                appendToken(kind, start: start, end: rest.startIndex, lexeme: wordStr)
                cursor = rest
                continue
            }

            // Numeric literals (binary, octal, hex, decimal int, float)
            if LilaLexicon.isDigit(ch) {
                do {
                    let (kind, afterNum) = try scanNumericToken(from: cursor)
                    appendToken(kind, start: start, end: afterNum.startIndex)
                    cursor = afterNum
                } catch let error as LilaNumericLiteralScanError {
                    let errSpan = makeSpan(from: start, to: start)
                    throw LilaParseError(message: error.message, span: errSpan)
                }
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

            // Multi-character operators (longest match first within each initial character)
            if let candidates = multiCharOperatorsByFirstCharacter[ch],
               let op = candidates.first(where: { cursor.hasPrefix($0) }) {
                let end = cursor.index(start, offsetBy: op.count)
                appendToken(.operatorSymbol(op), start: start, end: end, lexeme: op)
                cursor = source[end...]
                continue
            }

            // Single-character delimiters and operators
            let nextIdx = cursor.index(after: start)
            if let kind = singleCharDelimiterKind(ch) {
                appendToken(kind, start: start, end: nextIdx)
                cursor = source[nextIdx...]
                continue
            }
            if isSingleCharOperator(ch) {
                let symbol = String(ch)
                appendToken(.operatorSymbol(symbol), start: start, end: nextIdx, lexeme: symbol)
                cursor = source[nextIdx...]
                continue
            }
            let errSpan = makeSpan(from: start, to: nextIdx)
            throw LilaParseError(message: "unexpected character '\(ch)'", span: errSpan)
        }

        let eofSpan = lineIndex.span(from: source.endIndex, to: source.endIndex, in: source, file: fileName)
        tokens.append(LilaToken(kind: .eof, lexeme: "", span: eofSpan, hadLeadingSpace: hadLeadingSpace))
        return tokens
    }


    /// Validates and skips a `fmt"..."` literal starting at its opening quote.
    /// Returns the remaining input positioned just after the closing quote.
    private static func scanInterpolatedStringLiteral(_ input: Substring) throws -> Substring {
        guard input.first == "\"" else {
            throw LilaSyntaxError("expected fmt string literal", at: input)
        }
        var cursor = input.dropFirst()
        func scanExpression(_ start: Substring) throws -> Substring {
            var exprCursor = start
            var braceDepth = 1
            while let ch = exprCursor.first {
                if ch == "\"" {
                    exprCursor = try scanPlainStringLiteral(exprCursor)
                    continue
                }
                if exprCursor.hasPrefix("//") {
                    LilaLexicon.skipLineComment(&exprCursor)
                    continue
                }
                if exprCursor.hasPrefix("/*") {
                    var sub = exprCursor
                    let res = LilaLexicon.scanBlockComment(&sub)
                    guard res.closed else {
                        throw LilaSyntaxError("unterminated block comment", at: exprCursor)
                    }
                    exprCursor = sub
                    continue
                }
                if let (word, afterWord) = LilaLexicon.peekWord(exprCursor),
                   word == "fmt", afterWord.first == "\"" {
                    exprCursor = try scanInterpolatedStringLiteral(afterWord)
                    continue
                }
                if ch == "{" {
                    braceDepth += 1
                } else if ch == "}" {
                    braceDepth -= 1
                    if braceDepth == 0 {
                        return exprCursor.dropFirst()
                    }
                }
                exprCursor = exprCursor.dropFirst()
            }
            throw LilaSyntaxError("unterminated interpolation in fmt string literal", at: input)
        }
        while let ch = cursor.first {
            if ch == "\"" {
                return cursor.dropFirst()
            }
            if ch.isNewline {
                throw LilaSyntaxError(
                    "unterminated fmt string literal (strings cannot contain raw line breaks)",
                    at: input
                )
            }
            if ch == "\\" {
                let escapeStart = cursor
                cursor = cursor.dropFirst()
                guard let escaped = cursor.first else {
                    throw LilaSyntaxError("unterminated fmt string literal", at: input)
                }
                switch escaped {
                case "n", "t", "r", "0", "\\", "\"":
                    break
                case "{", "}":
                    throw LilaSyntaxError(
                        "unknown escape sequence '\\(escaped)' in fmt string literal; use '{{' or '}}' to write a literal brace",
                        at: escapeStart
                    )
                default:
                    throw LilaSyntaxError("unknown escape sequence '\\(escaped)'", at: escapeStart)
                }
                cursor = cursor.dropFirst()
                continue
            }
            if ch == "{" {
                let bracePos = cursor
                cursor = cursor.dropFirst()
                if cursor.first == "{" {
                    cursor = cursor.dropFirst()
                    continue
                }
                if cursor.first == "}" {
                    throw LilaSyntaxError(
                        "empty interpolation '{}' is not allowed in fmt string literal",
                        at: bracePos
                    )
                }
                cursor = try scanExpression(cursor)
                continue
            }
            if ch == "}" {
                cursor = cursor.dropFirst()
                if cursor.first == "}" {
                    cursor = cursor.dropFirst()
                    continue
                }
                throw LilaSyntaxError(
                    "unmatched '}' in fmt string literal; use '}}' to write a literal '}'",
                    at: cursor
                )
            }
            cursor = cursor.dropFirst()
        }
        throw LilaSyntaxError("unterminated fmt string literal", at: input)
    }

    private static func scanPlainStringLiteral(_ input: Substring) throws -> Substring {
        var cursor = input.dropFirst()
        while let ch = cursor.first {
            if ch == "\"" { return cursor.dropFirst() }
            if ch.isNewline {
                throw LilaSyntaxError(
                    "unterminated string literal (strings cannot contain raw line breaks)",
                    at: input
                )
            }
            if ch == "\\" {
                cursor = cursor.dropFirst()
                guard cursor.first != nil else {
                    throw LilaSyntaxError("unterminated string literal", at: input)
                }
            }
            cursor = cursor.dropFirst()
        }
        throw LilaSyntaxError("unterminated string literal", at: input)
    }

    private static func singleCharDelimiterKind(_ ch: Character) -> LilaTokenKind? {
        switch ch {
        case "(": return .lParen
        case ")": return .rParen
        case "{": return .lBrace
        case "}": return .rBrace
        case "[": return .lBracket
        case "]": return .rBracket
        case ",": return .comma
        case ":": return .colon
        case ";": return .semicolon
        case ".": return .dot
        case "@": return .at
        case "?": return .question
        default: return nil
        }
    }

    private static func scanNumericToken(
        from input: Substring
    ) throws -> (LilaTokenKind, Substring) {
        let result = try LilaNumericLiteralScanner.scan(input)
        switch result.kind {
        case .integer(let literal):
            return (.intLiteral(literal), result.remaining)
        case .float(let literal):
            return (.floatLiteral(literal), result.remaining)
        }
    }

    /// Result of the shared lexer-level completeness probe used by the REPL to
    /// decide whether accumulated input should continue onto another line.
    public struct InputCompleteness: Equatable, Sendable {
        /// True when the source ends inside an unterminated string/block comment
        /// or with an unmatched opening grouping delimiter.
        public let isIncomplete: Bool
        /// Source with comments removed (used for trailing-keyword checks).
        public let cleanedSource: String
    }

    /// Scans `source` with the same lexical rules as `tokenize` (strings, escapes,
    /// nested block comments, delimiter nesting) without throwing. The returned
    /// `cleanedSource` omits comments so callers can inspect the trailing token.
    public static func inputCompleteness(_ source: String) -> InputCompleteness {
        var braceDepth = 0
        var parenDepth = 0
        var bracketDepth = 0
        var inString = false
        var escaped = false
        var cleaned = ""
        var cursor = source[...]
        while let ch = cursor.first {
            if inString {
                if ch == "\n" || ch == "\r" {
                    inString = false
                    escaped = false
                    cleaned.append(ch)
                    cursor = cursor.dropFirst()
                    continue
                }
                cleaned.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
                cursor = cursor.dropFirst()
                continue
            }
            if cursor.hasPrefix("//") {
                var sub = cursor
                LilaLexicon.skipLineComment(&sub)
                cursor = sub
                continue
            }
            if cursor.hasPrefix("/*") {
                var sub = cursor
                let res = LilaLexicon.scanBlockComment(&sub)
                guard res.closed else {
                    return InputCompleteness(isIncomplete: true, cleanedSource: cleaned)
                }
                cursor = sub
                continue
            }
            switch ch {
            case "\"":
                inString = true
            case "{":
                braceDepth += 1
            case "}":
                braceDepth = max(0, braceDepth - 1)
            case "(":
                parenDepth += 1
            case ")":
                parenDepth = max(0, parenDepth - 1)
            case "[":
                bracketDepth += 1
            case "]":
                bracketDepth = max(0, bracketDepth - 1)
            default:
                break
            }
            cleaned.append(ch)
            cursor = cursor.dropFirst()
        }
        let incomplete = braceDepth > 0 || parenDepth > 0 || bracketDepth > 0 || inString
        return InputCompleteness(isIncomplete: incomplete, cleanedSource: cleaned)
    }

}
