// LilaNumericLiteralScanner.swift
//
// Shared lexical scanner for integer and floating-point numeric literals used by
// both `LilaLexer` (token spans) and `NumericLiteral` (parser expression nodes).

import Foundation

struct LilaNumericLiteralScanError: Error {
    let message: String
}

struct LilaNumericLiteralScanResult {
    enum Kind {
        case integer(String)
        case float(String)
    }

    let kind: Kind
    let remaining: Substring
}

enum LilaNumericLiteralScanner {
    private static func scanDigits(
        in rest: Substring,
        isValidDigit: (Character) -> Bool,
        invalidMessage: String
    ) throws -> (digits: Substring, after: Substring) {
        guard let first = rest.first, isValidDigit(first) else {
            throw LilaNumericLiteralScanError(message: invalidMessage)
        }
        let scanned = rest.prefix(while: { isValidDigit($0) || $0 == "_" })
        if scanned.last == "_" {
            throw LilaNumericLiteralScanError(message: invalidMessage)
        }
        return (scanned, rest[scanned.endIndex...])
    }

    private static func scanRadix(
        _ input: Substring,
        isValidDigit: (Character) -> Bool,
        invalidMessage: String
    ) throws -> LilaNumericLiteralScanResult {
        let prefix = input.prefix(2)
        let afterPrefix = input.dropFirst(2)
        let (digits, afterInt) = try scanDigits(
            in: afterPrefix,
            isValidDigit: isValidDigit,
            invalidMessage: invalidMessage
        )
        if let next = afterInt.first, LilaLexicon.isIdentifierContinue(next) {
            throw LilaNumericLiteralScanError(message: invalidMessage)
        }
        let literal = String(prefix) + String(digits)
        return LilaNumericLiteralScanResult(kind: .integer(literal), remaining: afterInt)
    }

    private static func scanExponent(from cursor: Substring) throws -> (String, Substring) {
        guard let expChar = cursor.first, expChar == "e" || expChar == "E" else {
            return ("", cursor)
        }
        var expCursor = cursor.dropFirst()
        var expSign = ""
        if let signChar = expCursor.first, signChar == "+" || signChar == "-" {
            expSign = String(signChar)
            expCursor = expCursor.dropFirst()
        }
        let (expDigits, afterExp) = try scanDigits(
            in: expCursor,
            isValidDigit: LilaLexicon.isDigit,
            invalidMessage: "invalid floating-point literal"
        )
        return ("\(expChar)\(expSign)\(expDigits)", afterExp)
    }

    static func scan(_ input: Substring) throws -> LilaNumericLiteralScanResult {
        if input.hasPrefix("0b") || input.hasPrefix("0B") {
            return try scanRadix(
                input,
                isValidDigit: LilaLexicon.isBinaryDigit,
                invalidMessage: "invalid binary integer literal"
            )
        }
        if input.hasPrefix("0o") || input.hasPrefix("0O") {
            return try scanRadix(
                input,
                isValidDigit: LilaLexicon.isOctalDigit,
                invalidMessage: "invalid octal integer literal"
            )
        }
        if input.hasPrefix("0x") || input.hasPrefix("0X") {
            return try scanRadix(
                input,
                isValidDigit: LilaLexicon.isHexDigit,
                invalidMessage: "invalid hexadecimal integer literal"
            )
        }

        guard let first = input.first, LilaLexicon.isDigit(first) else {
            throw LilaNumericLiteralScanError(message: "expected numeric literal")
        }
        let (intDigits, afterInt) = try scanDigits(
            in: input,
            isValidDigit: LilaLexicon.isDigit,
            invalidMessage: "invalid integer literal"
        )

        // Float literal (avoiding `..` range operator such as `1..5`).
        if afterInt.first == ".", !afterInt.hasPrefix("..") {
            let afterDot = afterInt.dropFirst()
            if let nextAfterDot = afterDot.first, LilaLexicon.isDigit(nextAfterDot) {
                let (fracDigits, afterFrac) = try scanDigits(
                    in: afterDot,
                    isValidDigit: LilaLexicon.isDigit,
                    invalidMessage: "invalid floating-point literal"
                )
                let (exponentPart, cursor) = try scanExponent(from: afterFrac)
                if let trailing = cursor.first, LilaLexicon.isIdentifierContinue(trailing) {
                    throw LilaNumericLiteralScanError(message: "invalid floating-point literal")
                }
                let literal = "\(intDigits).\(fracDigits)\(exponentPart)"
                return LilaNumericLiteralScanResult(kind: .float(literal), remaining: cursor)
            }
        }

        if let next = afterInt.first, LilaLexicon.isIdentifierContinue(next) {
            throw LilaNumericLiteralScanError(message: "invalid integer literal")
        }
        return LilaNumericLiteralScanResult(kind: .integer(String(intDigits)), remaining: afterInt)
    }
}
