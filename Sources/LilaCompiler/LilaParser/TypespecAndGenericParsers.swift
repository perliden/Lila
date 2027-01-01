// TypespecAndGenericParsers.swift
//
// Parsers for typespec references, conformance lists, generic parameter lists,
// typespec bodies, and typespec expressions (`TypespecExprParser`).

// MARK: - Typespecs & Generics Parsers

/// `[Module.]Name [<TypeArgs>]`
private struct TypespecRefParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaTypespecRef {
        try Spaces().parse(&input)
        let firstStart = input.startIndex
        let firstName = try Name(role: "typespec name").parse(&input)
        ParserSyntaxRecording.current?.recordTypeName(firstName, from: firstStart, to: input.startIndex)
        var segments = [firstName]
        while true {
            var dotProbe = input
            try Spaces(includesLineBreaks: false).parse(&dotProbe)
            if dotProbe.first == "." && !dotProbe.hasPrefix("..") {
                dotProbe = dotProbe.dropFirst()
                try Spaces(includesLineBreaks: false).parse(&dotProbe)
                let memberStart = dotProbe.startIndex
                let memberName = try Name(role: "typespec name").parse(&dotProbe)
                ParserSyntaxRecording.current?.recordTypeName(memberName, from: memberStart, to: dotProbe.startIndex)
                segments.append(memberName)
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
            if let (word, afterWord) = LilaLexicon.peekWord(input),
               word == "Callable" || word == "CallableMut" || word == "CallableOnce" {
                var probe = afterWord
                try Spaces(includesLineBreaks: false).parse(&probe)
                if probe.first == "(" {
                    throw LilaCompileError.cannotImplementSealedTypespec(typespec: String(word), type: "<declaration>")
                }
            }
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
            let nameStart = cursor.startIndex
            let name = try Name(
                role: isComptime ? "compile-time parameter name" : "type parameter name",
                disallowContextualTypeKeywords: !isComptime
            ).parse(&cursor)
            ParserSyntaxRecording.current?.recordOccurrence(
                kind: .typeParameterName,
                signature: LilaSyntaxSignature.typeNameSignature(name),
                from: nameStart,
                to: cursor.startIndex
            )
            guard seen.insert(name).inserted else {
                throw LilaSyntaxError("duplicate type parameter '\(name)'", at: namePos)
            }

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
private struct TypespecBodyParser: Parser {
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

            try parseRequirementVisibility(&input)

            var isStaticRequirement = false
            if let (word, rest) = LilaLexicon.peekWord(input), word == "static" {
                let staticPos = input
                let afterStatic = rest.drop(while: { $0 == " " || $0 == "\t" })
                guard let (nextWord, _) = LilaLexicon.peekWord(afterStatic),
                      nextWord == "let" || nextWord == "fn" else {
                    throw LilaSyntaxError(
                        "typespec 'static' requirements support only 'let' and 'fn'",
                        at: staticPos
                    )
                }
                input = rest
                try Spaces().parse(&input)
                isStaticRequirement = true
            }

            guard let memberFirst = input.first, LilaLexicon.isIdentifierStart(memberFirst) else {
                throw LilaSyntaxError(
                    "expected typespec requirement ('type', 'let', 'var', 'fn', 'mutating fn', 'take fn', 'static let', 'static fn', or 'operator')",
                    at: input
                )
            }
            var kwProbe = input
            let kw = try Word().parse(&kwProbe)

            let member: LilaTypespecMember
            if isStaticRequirement {
                switch kw {
                case "let":
                    member = try parseStaticConstantRequirement(
                        &input, kwProbe: kwProbe, annotations: memberAnnotations, seenNames: &seenNames
                    )
                case "fn":
                    member = try parseStaticMethodRequirement(
                        &input, kwProbe: kwProbe, annotations: memberAnnotations, seenNames: &seenNames
                    )
                default:
                    throw LilaSyntaxError(
                        "typespec 'static' requirements support only 'let' and 'fn', found '\(kw)'",
                        at: input
                    )
                }
            } else {
                switch kw {
                case "type":
                    member = try parseAssociatedTypeRequirement(
                        &input, kwProbe: kwProbe, annotations: memberAnnotations, seenNames: &seenNames
                    )
                case "let", "var":
                    member = try parseFieldRequirement(
                        &input,
                        keyword: kw,
                        kwProbe: kwProbe,
                        annotations: memberAnnotations,
                        memberIndex: members.count,
                        seenNames: &seenNames
                    )
                case "mutating", "take", "fn":
                    member = try parseMethodRequirement(
                        &input, keyword: kw, kwProbe: kwProbe, annotations: memberAnnotations, seenNames: &seenNames
                    )
                case "operator":
                    member = try parseOperatorRequirement(
                        &input, kwProbe: kwProbe, annotations: memberAnnotations, seenOperators: &seenOperators
                    )
                default:
                    throw LilaSyntaxError(
                        "expected typespec requirement ('type', 'let', 'var', 'fn', 'mutating fn', 'take fn', 'static let', 'static fn', or 'operator'), found '\(kw)'",
                        at: input
                    )
                }
            }
            members.append(member)

            let separators = try StatementSeparators().parse(&input)
            if isAtBlockClose(input) { break }
            guard separators > 0 else {
                throw LilaSyntaxError("expected end of typespec requirement (newline or ';')", at: input)
            }
        }

        try BlockClose().parse(&input)
        return members
    }

    /// Consumes an allowed `public` modifier and rejects visibilities that
    /// cannot appear on typespec requirements.
    private func parseRequirementVisibility(_ input: inout Substring) throws {
        guard let (modifier, rest) = LilaLexicon.peekWord(input) else { return }
        switch modifier {
        case "public":
            input = rest
            try Spaces().parse(&input)
        case "private", "fileprivate", "isolated":
            throw LilaSyntaxError("typespec requirements cannot be marked '\(modifier)'", at: input)
        default:
            break
        }
    }

    /// Parses a requirement name and rejects duplicates across associated types,
    /// fields, and methods (all of which share `seenNames`).
    private func parseUniqueRequirementName(
        _ input: inout Substring,
        role: String,
        disallowContextualTypeKeywords: Bool = false,
        seenNames: inout Set<String>
    ) throws -> String {
        let pos = input
        let nameStart = input.startIndex
        let name = try Name(
            role: role,
            disallowContextualTypeKeywords: disallowContextualTypeKeywords
        ).parse(&input)
        ParserSyntaxRecording.current?.recordDeclarationName(
            kind: "member",
            name: name,
            from: nameStart,
            to: input.startIndex
        )
        guard seenNames.insert(name).inserted else {
            throw LilaSyntaxError("duplicate requirement '\(name)' in typespec", at: pos, end: input.startIndex)
        }
        return name
    }

    private func parseAssociatedTypeRequirement(
        _ input: inout Substring,
        kwProbe: Substring,
        annotations: LilaAnnotations,
        seenNames: inout Set<String>
    ) throws -> LilaTypespecMember {
        if annotations.hasNonAllowAnnotations {
            throw LilaSyntaxError("annotations cannot be applied to associated type requirements", at: input)
        }
        input = kwProbe
        try Spaces().parse(&input)
        let assocName = try parseUniqueRequirementName(
            &input,
            role: "associated type name",
            disallowContextualTypeKeywords: true,
            seenNames: &seenNames
        )

        var constraint: LilaTypespecExpr? = nil
        var colonProbe = input
        try Spaces(includesLineBreaks: false).parse(&colonProbe)
        if colonProbe.first == ":" && !colonProbe.hasPrefix(":=") {
            colonProbe = colonProbe.dropFirst()
            try Spaces(includesLineBreaks: false).parse(&colonProbe)
            constraint = try TypespecExprParser(multiline: false).parse(&colonProbe)
            input = colonProbe
        }
        return .associatedType(name: assocName, constraint: constraint)
    }

    private func parseFieldRequirement(
        _ input: inout Substring,
        keyword: String,
        kwProbe: Substring,
        annotations: LilaAnnotations,
        memberIndex: Int,
        seenNames: inout Set<String>
    ) throws -> LilaTypespecMember {
        if annotations.hasNonAllowAnnotations {
            throw LilaSyntaxError("annotations cannot be applied to field requirements", at: input)
        }
        let isMutable = (keyword == "var")
        let recorder = ParserSyntaxRecording.current
        let fieldStart = kwProbe.startIndex
        let fieldMark = recorder?.mark() ?? 0
        input = kwProbe
        try Spaces().parse(&input)
        let fieldNameStart = input.startIndex
        let fieldName = try parseUniqueRequirementName(
            &input, role: "field name", seenNames: &seenNames
        )
        recorder?.recordFieldName(fieldName, from: fieldNameStart, to: input.startIndex)
        try Spaces().parse(&input)
        try Symbol(":").parse(&input)
        try Spaces().parse(&input)
        let fieldType = try TypeAnnotation().parse(&input)
        recorder?.recordField(
            index: memberIndex,
            name: fieldName,
            from: fieldStart,
            to: input.startIndex,
            childrenFrom: fieldMark
        )

        var defaultProbe = input
        try Spaces(includesLineBreaks: false).parse(&defaultProbe)
        if defaultProbe.hasPrefix(":=") {
            throw LilaSyntaxError("typespec field requirement cannot have a default value", at: defaultProbe)
        }
        return .field(isMutable: isMutable, name: fieldName, type: fieldType)
    }

    private func parseStaticConstantRequirement(
        _ input: inout Substring,
        kwProbe: Substring,
        annotations: LilaAnnotations,
        seenNames: inout Set<String>
    ) throws -> LilaTypespecMember {
        if annotations.hasNonAllowAnnotations {
            throw LilaSyntaxError("annotations cannot be applied to static constant requirements", at: input)
        }
        input = kwProbe
        try Spaces().parse(&input)
        let nameStart = input.startIndex
        let name = try parseUniqueRequirementName(
            &input, role: "static constant name", seenNames: &seenNames
        )
        ParserSyntaxRecording.current?.recordDeclarationName(
            kind: "member",
            name: name,
            from: nameStart,
            to: input.startIndex
        )
        try Spaces().parse(&input)
        try Symbol(":").parse(&input)
        try Spaces().parse(&input)
        let type = try TypeAnnotation().parse(&input)
        var defaultProbe = input
        try Spaces(includesLineBreaks: false).parse(&defaultProbe)
        if defaultProbe.hasPrefix(":=") {
            throw LilaSyntaxError("typespec static constant requirement cannot have a value", at: defaultProbe)
        }
        return .staticConstant(name: name, type: type)
    }

    private func parseOptionalDefaultImplementation(
        _ input: inout Substring,
        hasExplicitReturnType: Bool,
        context: String
    ) throws -> LilaTypespecDefaultBody? {
        var probe = input
        try Spaces(includesLineBreaks: false).parse(&probe)
        let startsBlock = probe.first == LilaLexicon.blockOpen
        let startsExpr = probe.first == "=" && !probe.hasPrefix("==")
        guard startsBlock || startsExpr else { return nil }
        if startsExpr && !hasExplicitReturnType {
            throw LilaSyntaxError("typespec default '\(context)' expression body must declare an explicit return type", at: probe)
        }
        let (body, isSingleExprBody) = try parseFunctionBodyWithFlag(
            &input,
            hasExplicitReturnType: hasExplicitReturnType
        )
        var whereProbe = input
        try Spaces(includesLineBreaks: false).parse(&whereProbe)
        if let (word, _) = LilaLexicon.peekWord(whereProbe), word == "where" {
            throw LilaSyntaxError("typespec default '\(context)' cannot have a method-level 'where' clause", at: whereProbe)
        }
        return LilaTypespecDefaultBody(body: body, isSingleExprBody: isSingleExprBody)
    }

    private func parseStaticMethodRequirement(
        _ input: inout Substring,
        kwProbe: Substring,
        annotations: LilaAnnotations,
        seenNames: inout Set<String>
    ) throws -> LilaTypespecMember {
        input = kwProbe
        try Spaces().parse(&input)
        let pos = input
        if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "init" {
            throw LilaSyntaxError("'init' cannot be declared in a typespec", at: pos)
        }
        let nameStart = input.startIndex
        let name = try parseUniqueRequirementName(
            &input, role: "method name", seenNames: &seenNames
        )
        let recorder = ParserSyntaxRecording.current
        recorder?.recordDeclarationName(
            kind: "method",
            name: name,
            from: nameStart,
            to: input.startIndex
        )
        let headerStart = kwProbe.startIndex
        let headerMark = recorder?.mark() ?? 0
        let typeParams = try parseOptionalGenericParams(&input, allowComptime: true, allowConstraints: true)
        let params = try ParamListParser(defaultDisallowedContext: "typespec requirements").parse(&input)
        let (returnType, hasExplicitReturnType) = try parseOptionalReturnTypeWithFlag(&input)
        recorder?.recordDeclarationHeader(
            kind: "method",
            name: name,
            from: headerStart,
            to: input.startIndex,
            childrenFrom: headerMark
        )
        let defaultImpl = try parseOptionalDefaultImplementation(
            &input,
            hasExplicitReturnType: hasExplicitReturnType,
            context: "static fn \(name)"
        )
        return .staticMethod(
            annotations: annotations,
            name: name,
            typeParams: typeParams,
            params: params,
            returnType: returnType,
            defaultImpl: defaultImpl
        )
    }

    private func parseMethodRequirement(
        _ input: inout Substring,
        keyword: String,
        kwProbe: Substring,
        annotations: LilaAnnotations,
        seenNames: inout Set<String>
    ) throws -> LilaTypespecMember {
        var isMutating = false
        var isConsuming = false
        if keyword == "mutating" {
            isMutating = true
            input = kwProbe
            try Spaces().parse(&input)
            if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "take" {
                throw LilaSyntaxError("'mutating' and 'take' cannot be combined on a method", at: input)
            }
            if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "operator" {
                throw LilaSyntaxError("'operator' cannot be marked 'mutating'", at: input)
            }
            try Keyword("fn").parse(&input)
        } else if keyword == "take" {
            isConsuming = true
            input = kwProbe
            try Spaces().parse(&input)
            if input.first == "@" {
                throw LilaSyntaxError("annotations must appear before 'take' (e.g. '@allow(...) take fn ...')", at: input)
            }
            if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "mutating" {
                throw LilaSyntaxError("'take' and 'mutating' cannot be combined on a method", at: input)
            }
            if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "operator" {
                throw LilaSyntaxError("'operator' cannot be marked 'take'", at: input)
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
        let methodNameStart = input.startIndex
        let methodName = try parseUniqueRequirementName(
            &input, role: "method name", seenNames: &seenNames
        )
        let recorder = ParserSyntaxRecording.current
        recorder?.recordDeclarationName(
            kind: "method",
            name: methodName,
            from: methodNameStart,
            to: input.startIndex
        )
        let headerStart = kwProbe.startIndex
        let headerMark = recorder?.mark() ?? 0
        let typeParams = try parseOptionalGenericParams(&input, allowComptime: true, allowConstraints: true)
        let params = try ParamListParser(defaultDisallowedContext: "typespec requirements").parse(&input)
        let (returnType, hasExplicitReturnType) = try parseOptionalReturnTypeWithFlag(&input)
        recorder?.recordDeclarationHeader(
            kind: "method",
            name: methodName,
            from: headerStart,
            to: input.startIndex,
            childrenFrom: headerMark
        )
        let defaultImpl = try parseOptionalDefaultImplementation(
            &input,
            hasExplicitReturnType: hasExplicitReturnType,
            context: "fn \(methodName)"
        )
        return .method(
            annotations: annotations,
            isMutating: isMutating,
            isConsuming: isConsuming,
            name: methodName,
            typeParams: typeParams,
            params: params,
            returnType: returnType,
            defaultImpl: defaultImpl
        )
    }

    private func parseOperatorRequirement(
        _ input: inout Substring,
        kwProbe: Substring,
        annotations: LilaAnnotations,
        seenOperators: inout Set<ParserOperatorKey>
    ) throws -> LilaTypespecMember {
        input = kwProbe
        let opPos = input
        let opStart = input.startIndex
        let op = try OperatorSymbolParser().parse(&input)
        ParserSyntaxRecording.current?.recordDeclarationName(
            kind: "operator",
            name: "operator \(op.rawValue)",
            from: opStart,
            to: input.startIndex
        )
        var genericProbe = input
        try Spaces(includesLineBreaks: false).parse(&genericProbe)
        if genericProbe.first == "<" {
            throw LilaSyntaxError(
                "typespec operator requirement '\(op.rawValue)' cannot declare generic type parameters",
                at: genericProbe
            )
        }
        let params = try ParamListParser(defaultDisallowedContext: "typespec requirements").parse(&input)
        try validateOperatorSignature(op: op, paramCount: params.count, at: opPos)
        let key = ParserOperatorKey(op: op, arity: params.count)
        guard seenOperators.insert(key).inserted else {
            throw LilaSyntaxError("duplicate operator requirement '\(op.rawValue)' in typespec", at: opPos)
        }

        let returnType = try parseRequiredOperatorReturnType(
            &input,
            missingArrowMessage: "expected '->' and return type in operator requirement"
        )

        let defaultImpl = try parseOptionalDefaultImplementation(
            &input,
            hasExplicitReturnType: true,
            context: "operator \(op.rawValue)"
        )
        return .operatorReq(
            annotations: annotations,
            op: op,
            params: params,
            returnType: returnType,
            defaultImpl: defaultImpl
        )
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
        try parseBinaryChain(
            &input,
            single: "|",
            doubled: "||",
            doubledError: "use '|' for typespec union, not '||'",
            parseOperand: parseIntersection,
            combine: { .union($0, $1) }
        )
    }

    private func parseIntersection(_ input: inout Substring) throws -> LilaTypespecExpr {
        try parseBinaryChain(
            &input,
            single: "&",
            doubled: "&&",
            doubledError: "use '&' for typespec intersection, not '&&'",
            parseOperand: parsePrimary,
            combine: { .intersection($0, $1) }
        )
    }

    /// Parses a left-associative chain of `single` operators, rejecting `doubled`
    /// (which belongs to value-expression syntax) with a dedicated diagnostic.
    private func parseBinaryChain(
        _ input: inout Substring,
        single: Character,
        doubled: String,
        doubledError: String,
        parseOperand: (inout Substring) throws -> LilaTypespecExpr,
        combine: (LilaTypespecExpr, LilaTypespecExpr) -> LilaTypespecExpr
    ) throws -> LilaTypespecExpr {
        var lhs = try parseOperand(&input)
        while true {
            var probe = input
            try Spaces(includesLineBreaks: multiline).parse(&probe)
            if probe.hasPrefix(doubled) {
                throw LilaSyntaxError(doubledError, at: probe)
            }
            guard probe.first == single else {
                return lhs
            }
            probe = probe.dropFirst()
            try Spaces(includesLineBreaks: true).parse(&probe)
            let rhs = try parseOperand(&probe)
            input = probe
            lhs = combine(lhs, rhs)
        }
    }

    private func parsePrimary(_ input: inout Substring) throws -> LilaTypespecExpr {
        try Spaces(includesLineBreaks: multiline).parse(&input)
        if input.first == "@" {
            let annotations = try AnnotationListParser(allowNewlinesBetween: false, allowWarnings: false).parse(&input)
            try Spaces(includesLineBreaks: false).parse(&input)
            guard let (word, afterWord) = LilaLexicon.peekWord(input),
                  let tier = Self.callableTier(for: word) else {
                throw LilaSyntaxError(
                    "annotations in typespec bounds can only be applied to 'Callable(...) -> R', 'CallableMut(...) -> R', or 'CallableOnce(...) -> R'",
                    at: input
                )
            }
            if annotations.adaptsEffects {
                throw LilaCompileError.invalidAnnotation(
                    "'Adapts' is not allowed on '\(tier.displayName)' bounds"
                )
            }
            if let badAnnotation = annotations.rawNames.first(where: { $0 != "effects" && $0 != "banEffects" }) {
                throw LilaSyntaxError(
                    "unsupported annotation '@\(badAnnotation)' on '\(tier.displayName)'; only '@effects(...)' and '@banEffects(...)' are allowed",
                    at: input
                )
            }
            input = afterWord
            try Spaces(includesLineBreaks: false).parse(&input)
            let sig = try TypeAnnotation.parseFunctionSignature(&input, contextName: tier.displayName, rejectLabels: true)
            return .callable(tier: tier, annotations: annotations, params: sig.params, returnType: sig.returnType)
        }
        if let (word, afterWord) = LilaLexicon.peekWord(input),
           let tier = Self.callableTier(for: word) {
            input = afterWord
            try Spaces(includesLineBreaks: false).parse(&input)
            let sig = try TypeAnnotation.parseFunctionSignature(&input, contextName: tier.displayName, rejectLabels: true)
            return .callable(tier: tier, annotations: .empty, params: sig.params, returnType: sig.returnType)
        }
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

    private static func callableTier(for word: Substring) -> CallableTier? {
        switch word {
        case "Callable": return .call
        case "CallableMut": return .mut
        case "CallableOnce": return .once
        default: return nil
        }
    }
}
