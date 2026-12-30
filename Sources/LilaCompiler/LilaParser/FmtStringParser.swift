// FmtStringParser.swift
//
// Parses opted-in `fmt"..."` interpolated string literals with greedy brace
// escaping, full expression slots, and the single `:?` debug format specifier.

import Foundation

func parseInterpolatedStringExpr(_ input: inout Substring) throws -> LilaExpr {
    guard let (word, afterWord) = LilaLexicon.peekWord(input),
          word == "fmt",
          afterWord.first == "\"" else {
        throw LilaSyntaxError("expected fmt string literal", at: input)
    }
    let literalStart = input
    var cursor = afterWord.dropFirst()
    var parts: [LilaInterpolatedPart] = []
    var literal = ""

    func flushLiteral() {
        if !literal.isEmpty {
            parts.append(.literal(literal))
            literal = ""
        }
    }

    while let ch = cursor.first {
        if ch == "\"" {
            cursor = cursor.dropFirst()
            flushLiteral()
            input = cursor
            return .interpolatedString(parts)
        }
        if ch.isNewline {
            throw LilaSyntaxError(
                "unterminated fmt string literal (strings cannot contain raw line breaks)",
                at: literalStart
            )
        }
        if ch == "\\" {
            let escapePos = cursor
            cursor = cursor.dropFirst()
            guard let escaped = cursor.first else {
                throw LilaSyntaxError("unterminated fmt string literal", at: literalStart)
            }
            switch escaped {
            case "n": literal.append("\n")
            case "t": literal.append("\t")
            case "r": literal.append("\r")
            case "0": literal.append("\0")
            case "\\": literal.append("\\")
            case "\"": literal.append("\"")
            case "{":
                throw LilaSyntaxError(
                    "unknown escape sequence '\\{' in fmt string literal; use '{{' to write a literal '{'",
                    at: escapePos
                )
            case "}":
                throw LilaSyntaxError(
                    "unknown escape sequence '\\}' in fmt string literal; use '}}' to write a literal '}'",
                    at: escapePos
                )
            default:
                throw LilaSyntaxError("unknown escape sequence '\\\(escaped)'", at: escapePos)
            }
            cursor = cursor.dropFirst()
            continue
        }
        if ch == "{" {
            let bracePos = cursor
            cursor = cursor.dropFirst()
            if cursor.first == "{" {
                literal.append("{")
                cursor = cursor.dropFirst()
                continue
            }
            try Spaces(includesLineBreaks: true).parse(&cursor)
            if cursor.first == "}" {
                throw LilaSyntaxError(
                    "empty interpolation '{}' is not allowed in fmt string literal",
                    at: bracePos
                )
            }
            flushLiteral()
            let exprStart = cursor
            let expression = try ExpressionParser(multiline: true).parse(&cursor)
            switch expression {
            case .take:
                throw LilaSyntaxError(
                    "'take' is not allowed at the top level of a fmt interpolation slot",
                    at: exprStart
                )
            case .mutBorrow:
                throw LilaSyntaxError(
                    "'mut' is not allowed at the top level of a fmt interpolation slot",
                    at: exprStart
                )
            default:
                break
            }
            try Spaces(includesLineBreaks: true).parse(&cursor)
            var isDebug = false
            if cursor.first == ":" {
                let colonPos = cursor
                cursor = cursor.dropFirst()
                guard cursor.first == "?" else {
                    throw LilaSyntaxError(
                        "unsupported format specifier in fmt interpolation; only ':?' is supported",
                        at: colonPos
                    )
                }
                cursor = cursor.dropFirst()
                isDebug = true
                try Spaces(includesLineBreaks: true).parse(&cursor)
            }
            guard cursor.first == "}" else {
                throw LilaSyntaxError(
                    "expected '}' to close fmt interpolation",
                    at: cursor
                )
            }
            cursor = cursor.dropFirst()
            parts.append(.expression(expression, isDebug: isDebug))
            continue
        }
        if ch == "}" {
            let closePos = cursor
            cursor = cursor.dropFirst()
            if cursor.first == "}" {
                literal.append("}")
                cursor = cursor.dropFirst()
                continue
            }
            throw LilaSyntaxError(
                "unmatched '}' in fmt string literal; use '}}' to write a literal '}'",
                at: closePos
            )
        }
        literal.append(ch)
        cursor = cursor.dropFirst()
    }
    throw LilaSyntaxError("unterminated fmt string literal", at: literalStart)
}
