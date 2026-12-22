// ExpressionParsers.swift
//
// Precedence-climbing expression parsers from capture lists and atomic primaries
// through postfix, unary, binary, range, comparison, and `ExpressionParser`.

import Parsing

// MARK: - Parser Span Recording Helpers

@inline(__always)
private func parserRecorder() -> ParserSyntaxRecorder? {
    ParserSyntaxRecording.current
}

@inline(__always)
private func parserChildMark() -> Int {
    ParserSyntaxRecording.current?.currentChildrenStart() ?? 0
}

@inline(__always)
private func recordParsedExpr(
    _ value: LilaExpr,
    start: Substring.Index,
    end: Substring.Index,
    mark: Int
) -> LilaExpr {
    ParserSyntaxRecording.current?.recordExpr(value, from: start, to: end, childrenFrom: mark)
    return value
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
        return try parseDelimitedList(
            &input,
            open: "[",
            close: "]",
            allowEmpty: false,
            emptyError: "empty capture list '[]' is not allowed; omit '[]' for non-capturing closures",
            allowTrailingComma: true,
            missingSeparatorError: "expected ',' or ']' in capture list"
        ) { cursor in
            if LilaLexicon.matchContextualKeyword("take", in: &cursor, includesLineBreaks: true) {
                let path = try parseCapturePath(&cursor)
                if path.count > 1 || path[0] == "self" {
                    throw LilaCompileError.pointerError(
                        "'take' in capture list can only move a bare variable, not '\(path.joined(separator: "."))'"
                    )
                }
                return .moveVar(path[0])
            }
            var aliasProbe = cursor
            if let aliasName = try? Name(role: "capture alias").parse(&aliasProbe) {
                var afterAlias = aliasProbe
                try Spaces(includesLineBreaks: false).parse(&afterAlias)
                if afterAlias.hasPrefix(":=") {
                    cursor = afterAlias.dropFirst(2)
                    try Spaces(includesLineBreaks: true).parse(&cursor)
                    let path = try parseCapturePath(&cursor)
                    return .aliasPath(alias: aliasName, path: path)
                }
            }
            let path = try parseCapturePath(&cursor)
            return .copyPath(path)
        }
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
    let returnType: LilaType? = hasExplicitRet ? retType : nil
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
            returnType: returnType,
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
        returnType: returnType,
        isSingleExprBody: false,
        body: body
    )
}

/// Primary atomic expressions: literals, variables, and parenthesized expressions.
private struct AtomicParser: Parser {
    var multiline = false

    func parse(_ input: inout Substring) throws -> LilaExpr {
        try Spaces(includesLineBreaks: multiline).parse(&input)
        let nodeStart = input.startIndex
        let nodeMark = parserRecorder()?.mark() ?? 0
        guard let first = input.first else {
            throw LilaSyntaxError("expected expression, found end of input", at: input)
        }

        if first == "(" {
            let openPos = input
            input = input.dropFirst()
            try Spaces(includesLineBreaks: true).parse(&input)
            if input.first == ")" {
                input = input.dropFirst()
                throw LilaSyntaxError(
                    "0-tuples do not exist in LILA; '()' is not a valid expression (use 'Void' for no value)",
                    at: openPos
                )
            }
            var elements: [LilaExpr] = [try ExpressionParser(multiline: true).parse(&input)]
            try Spaces(includesLineBreaks: true).parse(&input)
            if input.first == "," {
                input = input.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&input)
                if input.first == ")" {
                    input = input.dropFirst()
                    throw LilaSyntaxError(
                        "1-tuples do not exist in LILA; remove the trailing comma in '(... ,)'",
                        at: openPos
                    )
                }
                while true {
                    elements.append(try ExpressionParser(multiline: true).parse(&input))
                    try Spaces(includesLineBreaks: true).parse(&input)
                    if input.first == "," {
                        input = input.dropFirst()
                        try Spaces(includesLineBreaks: true).parse(&input)
                        if input.first == ")" {
                            input = input.dropFirst()
                            break
                        }
                        continue
                    }
                    if input.first == ")" {
                        input = input.dropFirst()
                        break
                    }
                    throw LilaSyntaxError("expected ',' or ')' in tuple literal", at: input)
                }
                return recordParsedExpr(.tupleLiteral(elements), start: nodeStart, end: input.startIndex, mark: nodeMark)
            }
            if input.first == ")" {
                input = input.dropFirst()
                return recordParsedExpr(elements[0], start: nodeStart, end: input.startIndex, mark: nodeMark)
            }
            throw LilaSyntaxError("expected ',' or ')' in parenthesized expression", at: input)
        }
        if first == "[" {
            let elements = try parseDelimitedList(
                &input,
                open: "[",
                close: "]",
                allowEmpty: true,
                allowTrailingComma: true,
                missingSeparatorError: "expected ',' or ']' in array literal"
            ) { try ExpressionParser(multiline: true).parse(&$0) }
            return recordParsedExpr(.arrayLiteral(elements), start: nodeStart, end: input.startIndex, mark: nodeMark)
        }
        if first == "@" {
            if LilaLexicon.peekWord(input.dropFirst())?.word == "strictness" {
                throw LilaCompileError.strictnessNotAllowed("'@strictness' cannot be used as an expression")
            }
            let annPos = input
            let annotations = try AnnotationListParser(allowNewlinesBetween: false).parse(&input)
            if annotations.isForbidSideEffects {
                throw LilaSyntaxError(
                    "'@forbidSideEffects(...)' is only allowed on typespec requirements, function types, Invocation<R>, type declaration headers, and top-level 'fn main()'",
                    at: annPos
                )
            }
            try Spaces(includesLineBreaks: multiline).parse(&input)
            try Keyword("fn").parse(&input)
            let closure = try parseClosureExpr(annotations: annotations, multiline: multiline, input: &input)
            return recordParsedExpr(closure, start: nodeStart, end: input.startIndex, mark: nodeMark)
        }
        if first == "\"" {
            let lit = try StringLiteral().parse(&input)
            return recordParsedExpr(.string(lit), start: nodeStart, end: input.startIndex, mark: nodeMark)
        }
        if first == "-" {
            let rest = input.dropFirst()
            if let next = rest.first, LilaLexicon.isDigit(next) {
                let lit = try NumericLiteral().parse(&input)
                return recordParsedExpr(lit, start: nodeStart, end: input.startIndex, mark: nodeMark)
            }
            throw LilaSyntaxError("expected expression, found '-'", at: input)
        }
        if LilaLexicon.isDigit(first) {
            let lit = try NumericLiteral().parse(&input)
            return recordParsedExpr(lit, start: nodeStart, end: input.startIndex, mark: nodeMark)
        }
        if LilaLexicon.isIdentifierStart(first) {
            let start = input
            let word = try Word().parse(&input)
            switch word {
            case "true":
                return recordParsedExpr(.boolean(true), start: nodeStart, end: input.startIndex, mark: nodeMark)
            case "false":
                return recordParsedExpr(.boolean(false), start: nodeStart, end: input.startIndex, mark: nodeMark)
            case "self":
                return recordParsedExpr(.selfRef, start: nodeStart, end: input.startIndex, mark: nodeMark)
            case "compileError":
                try Spaces().parse(&input)
                try Symbol("(").parse(&input)
                try Spaces(includesLineBreaks: true).parse(&input)
                let msgExpr = try ExpressionParser(multiline: true).parse(&input)
                try Spaces(includesLineBreaks: true).parse(&input)
                try Symbol(")").parse(&input)
                return recordParsedExpr(.compileError(msgExpr), start: nodeStart, end: input.startIndex, mark: nodeMark)
            case "fn":
                let closure = try parseClosureExpr(annotations: .empty, multiline: multiline, input: &input)
                return recordParsedExpr(closure, start: nodeStart, end: input.startIndex, mark: nodeMark)
            case "match":
                throw LilaSyntaxError(
                    "'match' is a statement in LILA and cannot be used as an expression; place 'return' or an assignment to an outer 'var' inside each arm, or extract a 'where' helper",
                    at: start
                )
            default:
                guard !LilaLexicon.keywords.contains(word) else {
                    throw LilaSyntaxError("keyword '\(word)' cannot be used as an expression", at: start)
                }
                return recordParsedExpr(.variable(word), start: nodeStart, end: input.startIndex, mark: nodeMark)
            }
        }
        throw LilaSyntaxError("expected expression, found '\(first)'", at: input)
    }
}

/// Call arguments inside `( ... )`. Supports both labeled `name: expr` and positional `expr`.
private struct CallArgsParser: Parser {
    func parse(_ input: inout Substring) throws -> [LilaCallArg] {
        try parseDelimitedList(
            &input,
            open: "(",
            close: ")",
            allowEmpty: true,
            allowTrailingComma: true,
            missingSeparatorError: "expected ',' or ')' in argument list"
        ) { cursor in
            var label: String? = nil
            if let (nameSlice, afterWord) = LilaLexicon.peekWord(cursor) {
                let name = String(nameSlice)
                if !LilaLexicon.keywords.contains(name) {
                    var afterName = afterWord
                    if LilaLexicon.skipSpacesNonThrowing(&afterName),
                       afterName.first == ":" && !afterName.hasPrefix(":=") {
                        label = name
                        cursor = afterName.dropFirst()
                        try Spaces(includesLineBreaks: true).parse(&cursor)
                    }
                }
            }
            var marker: LilaArgMarker = .none
            if LilaLexicon.matchContextualKeyword(
                "mut",
                in: &cursor,
                followedBy: { LilaLexicon.isIdentifierStart($0) || LilaLexicon.isDigit($0) || $0 == "\"" || $0 == "(" || $0 == "[" || $0 == "@" }
            ) {
                marker = .mut
            } else if LilaLexicon.matchContextualKeyword("take", in: &cursor) {
                marker = .take
            }
            let expr = try ExpressionParser(multiline: true).parse(&cursor)
            return LilaCallArg(label: label, marker: marker, expr: expr)
        }
    }
}

/// Postfix operators: member access `.field`, generic calls `<T>(...)`, and calls `(...)`.
private struct PostfixParser: Parser {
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
        "isInvocation", "isThreadHandle", "isSynchronized", "isIsolated", "isEscapable", "isLocal",
        "isCopyable", "hasDeinit", "isNoDeinit", "isFrozen", "deinitSideEffects", "typeOf",
        "isTuple", "tupleArity", "tupleElement",
        "fields", "variants", "params", "args", "returnType",
        "annotations", "sideEffects", "hasAnnotation", "hasSideEffect", "isPure",
        "getFuncSideEffects", "getObjSideEffects",
    ]

    private static func parseReflectCallArgs(_ input: inout Substring, method: String) throws -> (targetType: LilaType?, args: [LilaExpr]) {
        let callStart = input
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
            throw LilaSyntaxError("reflect.\(method) does not take labeled arguments", at: callStart)
        }
        return (nil, regularArgs.map(\.expr))
    }

    private static func extractDottedPath(_ expr: LilaExpr) -> [String]? {
        var segments: [String] = []
        var current = expr
        while true {
            switch current {
            case .variable(let name):
                segments.append(name)
                return Array(segments.reversed())
            case .memberAccess(let target, let member):
                segments.append(member)
                current = target
            default:
                return nil
            }
        }
    }

    /// Parses `[...]` postfix indexing/slicing with `input` positioned at `[`.
    /// On return `input` is positioned just after the closing `]`.
    private static func parseBracketPostfix(target: LilaExpr, input: inout Substring) throws -> LilaExpr {
        input = input.dropFirst()
        try Spaces(includesLineBreaks: true).parse(&input)
        if input.hasPrefix("..<") {
            input = input.dropFirst(3)
            let endExpr = try ExpressionParser(multiline: true).parse(&input)
            try Spaces(includesLineBreaks: true).parse(&input)
            try Symbol("]").parse(&input)
            return .rangeSlice(target: target, start: nil, end: endExpr, isInclusive: false)
        }
        if input.hasPrefix("..") {
            input = input.dropFirst(2)
            try Spaces(includesLineBreaks: true).parse(&input)
            if input.first == "]" {
                input = input.dropFirst()
                return .rangeSlice(target: target, start: nil, end: nil, isInclusive: true)
            }
            let endExpr = try ExpressionParser(multiline: true).parse(&input)
            try Spaces(includesLineBreaks: true).parse(&input)
            try Symbol("]").parse(&input)
            return .rangeSlice(target: target, start: nil, end: endExpr, isInclusive: true)
        }
        var indexParser = ExpressionParser(
            multiline: true,
            allowOpenClosedRangeBeforeBracket: true
        )
        var openEndedRangeStart: LilaExpr? = nil
        indexParser.onOpenEndedRange = { start in
            openEndedRangeStart = start
        }
        let indexExpr = try indexParser.parse(&input)
        try Spaces(includesLineBreaks: true).parse(&input)
        try Symbol("]").parse(&input)
        if let start = openEndedRangeStart,
           case .rangeSlice(.int64(0), _, nil, true) = indexExpr {
            return .rangeSlice(target: target, start: start, end: nil, isInclusive: true)
        }
        return .subscriptAccess(target: target, index: indexExpr)
    }

    /// Parses `<TypeArgs>(...)` or `<TypeArgs>.Variant(...)` postfix forms. Returns `nil`
    /// without consuming `input` when the `<` is a comparison operator instead.
    private static func parseGenericPostfix(target: LilaExpr, input: inout Substring) throws -> LilaExpr? {
        guard let pathSegments = extractDottedPath(target),
              looksLikePostfixGenericArgs(input) else {
            return nil
        }
        let name = pathSegments.joined(separator: ".")
        var genericProbe = input
        guard let typeArgs = try? TypeArgListParser().parse(&genericProbe),
              LilaLexicon.skipSpacesNonThrowing(&genericProbe) else {
            return nil
        }
        if genericProbe.first == "(" {
            input = genericProbe
            let args = try CallArgsParser().parse(&input)
            return .genericCall(name: name, typeArgs: typeArgs, args: args)
        }
        if genericProbe.first == "." && !genericProbe.hasPrefix("..") {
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
            return .qualifiedVariant(typeName: name, typeArgs: typeArgs, variant: variant, args: args)
        }
        return nil
    }

    func parse(_ input: inout Substring) throws -> LilaExpr {
        let exprStart = input.startIndex
        var expr = try AtomicParser(multiline: multiline).parse(&input)
        while true {
            var lookahead = input
            try Spaces(includesLineBreaks: false).parse(&lookahead)
            if lookahead.first == "(" {
                switch expr {
                case .variable(let name):
                    input = lookahead
                    let childMark = parserChildMark()
                    let args = try CallArgsParser().parse(&input)
                    expr = recordParsedExpr(.call(name: name, args: args), start: exprStart, end: input.startIndex, mark: childMark)
                    continue
                case .memberAccess(.variable("reflect"), let member):
                    input = lookahead
                    let childMark = parserChildMark()
                    let (targetType, reflectArgs) = try Self.parseReflectCallArgs(&input, method: member)
                    expr = recordParsedExpr(.reflectCall(method: member, targetType: targetType, args: reflectArgs), start: exprStart, end: input.startIndex, mark: childMark)
                    continue
                case .memberAccess(let target, let member):
                    input = lookahead
                    let childMark = parserChildMark()
                    let args = try CallArgsParser().parse(&input)
                    expr = recordParsedExpr(.methodCall(target: target, method: member, args: args), start: exprStart, end: input.startIndex, mark: childMark)
                    continue
                case .call, .callValue, .methodCall, .genericCall, .subscriptAccess, .closureExpr:
                    input = lookahead
                    let childMark = parserChildMark()
                    let args = try CallArgsParser().parse(&input)
                    expr = recordParsedExpr(.callValue(callee: expr, args: args), start: exprStart, end: input.startIndex, mark: childMark)
                    continue
                default:
                    break
                }
            } else if lookahead.first == "[" {
                let childMark = parserChildMark()
                let newExpr = try Self.parseBracketPostfix(target: expr, input: &lookahead)
                input = lookahead
                expr = recordParsedExpr(newExpr, start: exprStart, end: input.startIndex, mark: childMark)
                continue
            } else if lookahead.first == "<" && !lookahead.hasPrefix("<=") {
                let childMark = parserChildMark()
                guard let genericExpr = try Self.parseGenericPostfix(target: expr, input: &lookahead) else {
                    break
                }
                input = lookahead
                expr = recordParsedExpr(genericExpr, start: exprStart, end: input.startIndex, mark: childMark)
                continue
            } else if lookahead.first == "." && !lookahead.hasPrefix("..") {
                lookahead = lookahead.dropFirst()
                try Spaces(includesLineBreaks: false).parse(&lookahead)
                if let firstMemberChar = lookahead.first, LilaLexicon.isDigit(firstMemberChar) {
                    let digitStart = lookahead
                    var digits = ""
                    while let ch = lookahead.first, ch.isASCII, ch.isNumber {
                        digits.append(ch)
                        lookahead = lookahead.dropFirst()
                    }
                    if let next = lookahead.first,
                       LilaLexicon.isIdentifierStart(next) || LilaLexicon.isDigit(next) || next == "_" {
                        throw LilaSyntaxError(
                            "tuple indices must be plain non-negative base-10 integer literals",
                            at: digitStart
                        )
                    }
                    input = lookahead
                    let childMark = parserChildMark()
                    expr = recordParsedExpr(.memberAccess(target: expr, member: digits), start: exprStart, end: input.startIndex, mark: childMark)
                    continue
                }
                let member = try Name(role: "member name").parse(&lookahead)
                input = lookahead
                let childMark = parserChildMark()
                expr = recordParsedExpr(.memberAccess(target: expr, member: member), start: exprStart, end: input.startIndex, mark: childMark)
                continue
            } else {
                break
            }
        }
        return expr
    }
}

/// Unary operators: `not`, `bitNot`, `-`, `comptime`, `try`, `invocation`, `take`, and `mut`.
private struct UnaryParser: Parser {
    var multiline = false

    /// Parses the operand of a prefix operator starting at `start`, committing `input`
    /// only after the operand parse succeeds.
    private static func parseOperand(
        multiline: Bool,
        from start: Substring,
        input: inout Substring
    ) throws -> LilaExpr {
        var cursor = start
        let operand = try UnaryParser(multiline: multiline).parse(&cursor)
        input = cursor
        return operand
    }

    func parse(_ input: inout Substring) throws -> LilaExpr {
        var probe = input
        try Spaces(includesLineBreaks: multiline).parse(&probe)
        let nodeStart = probe.startIndex
        let nodeMark = parserRecorder()?.mark() ?? 0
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
            let operand = try Self.parseOperand(multiline: multiline, from: afterMinus, input: &input)
            return recordParsedExpr(.unary(op: .negate, expr: operand), start: nodeStart, end: input.startIndex, mark: nodeMark)
        }
        if let (word, afterWord) = LilaLexicon.peekWord(probe) {
            switch word {
            case "not":
                let operand = try Self.parseOperand(multiline: multiline, from: afterWord, input: &input)
                return recordParsedExpr(.unary(op: .not, expr: operand), start: nodeStart, end: input.startIndex, mark: nodeMark)
            case "bitNot":
                let operand = try Self.parseOperand(multiline: multiline, from: afterWord, input: &input)
                return recordParsedExpr(.unary(op: .bitNot, expr: operand), start: nodeStart, end: input.startIndex, mark: nodeMark)
            case "comptime":
                let operand = try Self.parseOperand(multiline: multiline, from: afterWord, input: &input)
                return recordParsedExpr(.comptimeExpr(operand), start: nodeStart, end: input.startIndex, mark: nodeMark)
            case "try":
                let operand = try Self.parseOperand(multiline: multiline, from: afterWord, input: &input)
                return recordParsedExpr(.tryExpr(operand, targetResultType: nil), start: nodeStart, end: input.startIndex, mark: nodeMark)
            case "invocation":
                var invCursor = afterWord
                let beforeSpace = invCursor.startIndex
                guard LilaLexicon.skipSpacesNonThrowing(&invCursor),
                      invCursor.startIndex > beforeSpace else {
                    throw LilaSyntaxError("expected function call after 'invocation'", at: probe)
                }
                let operand = try Self.parseOperand(multiline: multiline, from: invCursor, input: &input)
                return recordParsedExpr(.invocation(operand), start: nodeStart, end: input.startIndex, mark: nodeMark)
            case "take":
                if LilaLexicon.matchContextualKeyword("take", in: &probe) {
                    let operand = try Self.parseOperand(multiline: multiline, from: probe, input: &input)
                    return recordParsedExpr(.take(operand), start: nodeStart, end: input.startIndex, mark: nodeMark)
                }
            case "mut":
                if LilaLexicon.matchContextualKeyword(
                    "mut",
                    in: &probe,
                    followedBy: { LilaLexicon.isIdentifierStart($0) || $0 == "(" }
                ) {
                    let operand = try Self.parseOperand(multiline: multiline, from: probe, input: &input)
                    return recordParsedExpr(.mutBorrow(operand), start: nodeStart, end: input.startIndex, mark: nodeMark)
                }
            default:
                break
            }
        }
        return try PostfixParser(multiline: multiline).parse(&input)
    }
}

/// `operand (op operand)*`, folded to the left.
private struct LeftAssociative<Operand: Parser>: Parser
where Operand.Input == Substring, Operand.Output == LilaExpr {
    let operand: Operand
    let operators: [OperatorEntry]
    let multiline: Bool

    func parse(_ input: inout Substring) throws -> LilaExpr {
        let nodeStart = input.startIndex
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
            let childMark = parserChildMark()
            lookahead = lookahead.dropFirst(match.symbol.count)
            let rhs = try operand.parse(&lookahead)
            input = lookahead
            lhs = recordParsedExpr(
                .binary(op: match.op, lhs: lhs, rhs: rhs),
                start: nodeStart,
                end: input.startIndex,
                mark: childMark
            )
        }
    }
}

/// Range expressions (`start..end`, `start..<end`), non-associative, below `bitOr` and above comparison.
private struct RangeParser: Parser {
    var multiline = false
    var allowOpenClosedRangeBeforeBracket = false
    var onOpenEndedRange: ((LilaExpr) -> Void)? = nil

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

        let nodeStart = input.startIndex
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
                onOpenEndedRange?(lhs)
                let childMark = parserChildMark()
                return recordParsedExpr(
                    .rangeSlice(target: .int64(0), start: lhs, end: nil, isInclusive: true),
                    start: nodeStart,
                    end: input.startIndex,
                    mark: childMark
                )
            }
        }

        let childMark = parserChildMark()
        let rhs = try bitOr.parse(&lookahead)
        var afterRhs = lookahead
        try Spaces(includesLineBreaks: multiline).parse(&afterRhs)
        if afterRhs.hasPrefix("..") {
            throw LilaSyntaxError("range operators cannot be chained; use parentheses", at: afterRhs)
        }

        input = lookahead
        return recordParsedExpr(
            .rangeExpr(start: lhs, end: rhs, isInclusive: isInclusive),
            start: nodeStart,
            end: input.startIndex,
            mark: childMark
        )
    }
}

/// Non-associative comparison expressions.
private struct ComparisonParser: Parser {
    var multiline = false
    var allowOpenClosedRangeBeforeBracket = false
    var onOpenEndedRange: ((LilaExpr) -> Void)? = nil

    func parse(_ input: inout Substring) throws -> LilaExpr {
        let range = RangeParser(
            multiline: multiline,
            allowOpenClosedRangeBeforeBracket: allowOpenClosedRangeBeforeBracket,
            onOpenEndedRange: onOpenEndedRange
        )
        let nodeStart = input.startIndex
        let lhs = try range.parse(&input)
        if case .rangeSlice = lhs {
            return lhs
        }

        var lookahead = input
        try Spaces(includesLineBreaks: multiline).parse(&lookahead)
        guard let match = LilaOperators.comparison.first(where: { lookahead.hasPrefix($0.symbol) }) else {
            return lhs
        }
        let childMark = parserChildMark()
        lookahead = lookahead.dropFirst(match.symbol.count)
        let rhs = try range.parse(&lookahead)

        var afterRhs = lookahead
        try Spaces(includesLineBreaks: multiline).parse(&afterRhs)
        if LilaOperators.comparison.contains(where: { afterRhs.hasPrefix($0.symbol) }) {
            throw LilaSyntaxError("comparison operators cannot be chained; use parentheses", at: afterRhs)
        }

        input = lookahead
        return recordParsedExpr(
            .binary(op: match.op, lhs: lhs, rhs: rhs),
            start: nodeStart,
            end: input.startIndex,
            mark: childMark
        )
    }
}

/// Top-level expression parser with full operator precedence hierarchy.
public struct ExpressionParser: Parser {
    public var multiline = false
    public var allowOpenClosedRangeBeforeBracket = false
    /// Parser-only hook reporting an open-ended `start..]` range so bracket parsing
    /// does not need to overload the `.rangeSlice` sentinel AST node.
    fileprivate var onOpenEndedRange: ((LilaExpr) -> Void)? = nil

    public init(multiline: Bool = false, allowOpenClosedRangeBeforeBracket: Bool = false) {
        self.multiline = multiline
        self.allowOpenClosedRangeBeforeBracket = allowOpenClosedRangeBeforeBracket
    }

    public func parse(_ input: inout Substring) throws -> LilaExpr {
        let comparison = ComparisonParser(
            multiline: multiline,
            allowOpenClosedRangeBeforeBracket: allowOpenClosedRangeBeforeBracket,
            onOpenEndedRange: onOpenEndedRange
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

