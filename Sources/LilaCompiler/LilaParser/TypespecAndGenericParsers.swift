// TypespecAndGenericParsers.swift
//
// Parsers for typespec references, conformance lists, generic parameter lists,
// typespec bodies, and typespec expressions (`TypespecExprParser`).

import Parsing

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
        var seen = Set<String>()
        var sawComptime = false
        return try parseDelimitedList(
            &input,
            open: "<",
            close: ">",
            allowEmpty: false,
            emptyError: "generic parameter list cannot be empty",
            allowTrailingComma: false,
            trailingCommaError: "unexpected trailing ',' in generic parameter list",
            missingSeparatorError: "expected ',' or '>' in generic parameter list",
            skipLeadingHorizontalSpaces: true
        ) { cursor in
            var allowsLocal = false
            if let (word, rest) = LilaLexicon.peekWord(cursor), word == "local", rest.first == "?" {
                allowsLocal = true
                cursor = rest.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&cursor)
            }

            var isComptime = false
            if let (word, rest) = LilaLexicon.peekWord(cursor), word == "comptime" {
                if allowsLocal {
                    throw LilaSyntaxError("'local?' cannot be applied to a 'comptime' parameter", at: cursor)
                }
                guard allowComptime else {
                    throw LilaSyntaxError("compile-time parameters are not allowed in this declaration", at: cursor)
                }
                isComptime = true
                cursor = rest
                try Spaces(includesLineBreaks: true).parse(&cursor)
                sawComptime = true
                if let (nextW, nextRest) = LilaLexicon.peekWord(cursor), nextW == "local", nextRest.first == "?" {
                    throw LilaSyntaxError("'local?' cannot be applied to a 'comptime' parameter", at: cursor)
                }
            } else if sawComptime {
                throw LilaSyntaxError("type parameters must come before compile-time parameters", at: cursor)
            }

            let namePos = cursor
            let name = try Name(
                role: isComptime ? "compile-time parameter name" : "type parameter name",
                disallowContextualTypeKeywords: !isComptime
            ).parse(&cursor)
            guard !seen.contains(name) else {
                throw LilaSyntaxError("duplicate type parameter '\(name)'", at: namePos)
            }
            seen.insert(name)

            try Spaces(includesLineBreaks: true).parse(&cursor)
            if isComptime {
                guard cursor.first == ":", !cursor.hasPrefix(":=") else {
                    throw LilaSyntaxError("compile-time parameter '\(name)' requires a type annotation (':' Type)", at: cursor)
                }
                cursor = cursor.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&cursor)
                let declared = try TypeAnnotation().parse(&cursor)
                return .comptime(name: name, type: declared)
            } else {
                var constraint: LilaTypespecExpr? = nil
                if cursor.first == ":" {
                    if cursor.hasPrefix(":=") {
                        throw LilaSyntaxError("expected ':' constraint, not ':='", at: cursor)
                    }
                    guard allowConstraints else {
                        throw LilaSyntaxError("constraints are not supported on alias parameters; constrain the aliased type instead", at: cursor)
                    }
                    cursor = cursor.dropFirst()
                    try Spaces(includesLineBreaks: true).parse(&cursor)
                    constraint = try TypespecExprParser(multiline: true).parse(&cursor)
                }
                return LilaTypeParam(name: name, constraint: constraint, allowsLocal: allowsLocal)
            }
        }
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

func validateOperatorSignature(op: LilaOperatorSymbol, paramCount: Int, at pos: Substring) throws {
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

