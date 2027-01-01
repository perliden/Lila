// StatementAndDeclParsers.swift
//
// Individual statement and declaration parsers (`let`/`var`, control flow, `func`,
// `struct`, `object`, `union`, `typespec`, `where`, `match`, and `StatementParser`).

// MARK: - Statements

/// `name [: Type] := expr`, shared by `let` and `var`.
private struct BindingClause: Parser {
    var declarationKind: String = "let"

    func parse(_ input: inout Substring) throws -> (String, LilaType?, LilaExpr) {
        try Spaces().parse(&input)
        let nameStart = input.startIndex
        let name = try Name(role: "variable name").parse(&input)
        let recorder = ParserSyntaxRecording.current
        recorder?.recordDeclarationName(
            kind: declarationKind,
            name: name,
            from: nameStart,
            to: input.startIndex
        )
        try Spaces().parse(&input)
        var type: LilaType? = nil
        if input.first == ":" && !input.hasPrefix(":=") {
            input = input.dropFirst()
            try Spaces().parse(&input)
            let typeStart = input.startIndex
            let typeMark = recorder?.mark() ?? 0
            let parsedType = try TypeAnnotation().parse(&input)
            recorder?.recordTypeUse(
                parsedType,
                label: declarationKind,
                from: typeStart,
                to: input.startIndex,
                childrenFrom: typeMark
            )
            type = parsedType
            try Spaces().parse(&input)
        }
        try Symbol(":=").parse(&input)
        let value = try ExpressionParser().parse(&input)
        return (name, type, value)
    }
}

private struct LetDeclaration: Parser {
    var visibility: LilaVisibility = .private

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("let").parse(&input)
        var probe = input
        try Spaces().parse(&probe)
        if probe.first == "(" {
            input = probe
            let pattern = try PatternParser(multiline: true, allowVarBinding: true).parse(&input)
            try Spaces().parse(&input)
            var type: LilaType? = nil
            if input.first == ":" && !input.hasPrefix(":=") {
                input = input.dropFirst()
                try Spaces().parse(&input)
                let typeStart = input.startIndex
                let typeMark = ParserSyntaxRecording.current?.mark() ?? 0
                let parsedType = try TypeAnnotation().parse(&input)
                ParserSyntaxRecording.current?.recordTypeUse(
                    parsedType,
                    label: "let",
                    from: typeStart,
                    to: input.startIndex,
                    childrenFrom: typeMark
                )
                type = parsedType
                try Spaces().parse(&input)
            }
            try Symbol(":=").parse(&input)
            let value = try ExpressionParser().parse(&input)
            return .letDestructure(visibility: visibility, pattern: pattern, type: type, value: value)
        }
        let (name, type, value) = try BindingClause(declarationKind: "let").parse(&input)
        return .letDecl(visibility: visibility, name: name, type: type, value: value)
    }
}

private struct VarDeclaration: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        var probe = input
        try Spaces().parse(&probe)
        try Keyword("var").parse(&probe)
        var afterVar = probe
        try Spaces().parse(&afterVar)
        if afterVar.first == "(" {
            throw LilaSyntaxError(
                "'var (a, b) := ...' destructuring is not allowed; use 'let (var a, var b) := ...' (or per-element 'var' in a pattern)",
                at: afterVar
            )
        }
        input = probe
        let (name, type, value) = try BindingClause(declarationKind: "var").parse(&input)
        return .varDecl(name: name, type: type, value: value)
    }
}

/// `comptime if expr block ('else' 'if' expr block)* ('else' block)?`
private struct ComptimeIfStatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        let stmtStart = input.startIndex
        try Keyword("comptime").parse(&input)
        try Spaces().parse(&input)
        try Keyword("if").parse(&input)

        var branches: [ComptimeIfBranch] = []
        var elseBranch: [LilaStmt]? = nil
        let recorder = ParserSyntaxRecording.current

        try Spaces().parse(&input)
        let firstCondStart = input.startIndex
        let firstCond = try ExpressionParser().parse(&input)
        let firstCondSpan = recorder?.spanForIndices(from: firstCondStart, to: input.startIndex)
        let firstBody = try BlockParser().parse(&input)
        branches.append(ComptimeIfBranch(condition: firstCond, body: firstBody, conditionSpan: firstCondSpan))

        while true {
            var lookahead = input
            try Spaces().parse(&lookahead)
            guard let (elseWord, restAfterElse) = LilaLexicon.peekWord(lookahead), elseWord == "else" else {
                break
            }

            var afterElse = restAfterElse
            try Spaces().parse(&afterElse)
            if let (nextWord, _) = LilaLexicon.peekWord(afterElse) {
                if nextWord == "comptime" {
                    throw LilaSyntaxError(
                        "Unexpected 'comptime' after 'else'; write 'else if <cond> { ... }' (which is implicitly compile-time inside 'comptime if')",
                        at: afterElse
                    )
                }
                if nextWord == "if" {
                    try Keyword("if").parse(&afterElse)
                    try Spaces().parse(&afterElse)
                    let condStart = afterElse.startIndex
                    let cond = try ExpressionParser().parse(&afterElse)
                    let condSpan = recorder?.spanForIndices(from: condStart, to: afterElse.startIndex)
                    let body = try BlockParser().parse(&afterElse)
                    branches.append(ComptimeIfBranch(condition: cond, body: body, conditionSpan: condSpan))
                    input = afterElse
                    continue
                }
            }

            var newlineProbe = restAfterElse
            try Spaces(includesLineBreaks: true).parse(&newlineProbe)
            if afterElse.first != LilaLexicon.blockOpen,
               let (nextWord, _) = LilaLexicon.peekWord(newlineProbe),
               nextWord == "if" {
                throw LilaSyntaxError("'if' must appear on the same line as 'else'", at: newlineProbe)
            }

            var elseCursor = restAfterElse
            elseBranch = try BlockParser().parse(&elseCursor)
            input = elseCursor
            break
        }

        let stmtSpan = recorder?.spanForIndices(from: stmtStart, to: input.startIndex)
        return .comptimeIf(ComptimeIfPayload(branches: branches, elseBranch: elseBranch, stmtSpan: stmtSpan))
    }
}

/// `comptime match expr { Pattern [if guard] => { stmt* } | stmt ... }`
private struct ComptimeMatchStatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        let stmtStart = input.startIndex
        try Keyword("comptime").parse(&input)
        try Spaces().parse(&input)
        try Keyword("match").parse(&input)
        try Spaces().parse(&input)
        let recorder = ParserSyntaxRecording.current
        let subjectStart = input.startIndex
        let subject = try ExpressionParser().parse(&input)
        let subjectSpan = recorder?.spanForIndices(from: subjectStart, to: input.startIndex)
        try BlockOpen().parse(&input)

        var arms: [LilaMatchArm] = []
        var patternSpans: [SourceSpan?] = []
        var guardSpans: [SourceSpan?] = []
        _ = try StatementSeparators().parse(&input)
        while !isAtBlockClose(input) {
            try Spaces().parse(&input)
            let patStart = input.startIndex
            let pattern = try PatternParser(multiline: false, allowVarBinding: true).parse(&input)
            let patSpan = recorder?.spanForIndices(from: patStart, to: input.startIndex)

            var guardSpan: SourceSpan? = nil
            try Spaces().parse(&input)
            var guardExpr: LilaExpr? = nil
            if let (word, afterIf) = LilaLexicon.peekWord(input), word == "if" {
                var guardCursor = afterIf
                try Spaces().parse(&guardCursor)
                let gStart = guardCursor.startIndex
                guardExpr = try ExpressionParser(multiline: false).parse(&guardCursor)
                guardSpan = recorder?.spanForIndices(from: gStart, to: guardCursor.startIndex)
                try Spaces().parse(&guardCursor)
                input = guardCursor
            }

            try Symbol("=>").parse(&input)
            try Spaces().parse(&input)
            let body: [LilaStmt]
            if input.first == LilaLexicon.blockOpen {
                body = try BlockParser().parse(&input)
            } else {
                body = [try StatementParser(allowStatementWhere: true).parse(&input)]
            }
            arms.append(LilaMatchArm(pattern: pattern, guardExpr: guardExpr, body: body))
            patternSpans.append(patSpan)
            guardSpans.append(guardSpan)
            if try !consumeMatchArmSeparator(&input) { break }
        }

        try BlockClose().parse(&input)
        let stmtSpan = recorder?.spanForIndices(from: stmtStart, to: input.startIndex)
        return .comptimeMatch(ComptimeMatchPayload(
            subject: subject,
            arms: arms,
            stmtSpan: stmtSpan,
            subjectSpan: subjectSpan,
            armPatternSpans: patternSpans,
            armGuardSpans: guardSpans
        ))
    }
}

/// `if expr block`, `if expr block else block`, and `if expr block else if ...`.
private struct IfStatementParser: Parser {
    let isElseIf: Bool

    init(isElseIf: Bool = false) {
        self.isElseIf = isElseIf
    }

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("if").parse(&input)
        let condition = try ExpressionParser().parse(&input)
        let thenBranch = try BlockParser().parse(&input)

        var lookahead = input
        try Spaces().parse(&lookahead)
        guard let (elseWord, restAfterElse) = LilaLexicon.peekWord(lookahead), elseWord == "else" else {
            return .ifElse(cond: condition, thenBranch: thenBranch, elseBranch: nil, isElseIf: isElseIf)
        }

        var afterElse = restAfterElse
        try Spaces().parse(&afterElse)
        if afterElse.first == "@" {
            throw LilaSyntaxError("annotations (including '@allow(...)') cannot be placed on 'else if'; place them on the enclosing 'if', a block, or a statement inside the branch", at: afterElse)
        }
        if let (ifWord, _) = LilaLexicon.peekWord(afterElse), ifWord == "if" {
            let elseIfStmt = try IfStatementParser(isElseIf: true).parse(&afterElse)
            input = afterElse
            return .ifElse(cond: condition, thenBranch: thenBranch, elseBranch: [elseIfStmt], isElseIf: isElseIf)
        }

        var elseCursor = restAfterElse
        let elseBranch = try BlockParser().parse(&elseCursor)
        input = elseCursor
        return .ifElse(cond: condition, thenBranch: thenBranch, elseBranch: elseBranch, isElseIf: isElseIf)
    }
}

/// `while expr block`
private struct WhileStatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("while").parse(&input)
        let condition = try ExpressionParser().parse(&input)
        let body = try BlockParser().parse(&input)
        return .whileLoop(cond: condition, body: body)
    }
}

/// `for [view | mut | var] varName in start..end` or `for [view | mut | var] varName in collection block`
private struct ForStatementParser: Parser {
    private static func modeLabel(_ mode: LilaForEachMode) -> String {
        switch mode {
        case .value: return "for"
        case .mutableValue: return "for var"
        case .localBorrow: return "for view"
        case .localMutBorrow: return "for mut"
        }
    }

    private static func scalarRangeError(mode: LilaForEachMode, at position: Substring) -> LilaSyntaxError {
        LilaSyntaxError("cannot use '\(modeLabel(mode))' over a scalar range", at: position)
    }

    private func parseLoopMode(_ input: inout Substring) throws -> LilaForEachMode {
        var mode: LilaForEachMode = .value
        if let (w, _) = LilaLexicon.peekWord(input) {
            if w == "local" {
                var peekProbe = input
                if LilaLexicon.matchContextualKeyword("local", in: &peekProbe, includesLineBreaks: true, followedBy: { LilaLexicon.isIdentifierStart($0) || $0 == "(" }),
                   LilaLexicon.peekWord(peekProbe)?.word != "in" {
                    throw LilaSyntaxError(
                        "'for local' has been replaced by 'for view' and 'for mut'",
                        at: input
                    )
                }
            } else if w == "var" {
                var peekProbe = input
                if LilaLexicon.matchContextualKeyword("var", in: &peekProbe, includesLineBreaks: true, followedBy: { LilaLexicon.isIdentifierStart($0) || $0 == "(" }),
                   LilaLexicon.peekWord(peekProbe)?.word != "in" {
                    if let (nextW, _) = LilaLexicon.peekWord(peekProbe),
                       nextW == "view" || nextW == "mut" {
                        throw LilaSyntaxError("cannot combine 'for var' with 'view' or 'mut'", at: peekProbe)
                    }
                    mode = .mutableValue
                    input = peekProbe
                }
            } else if w == "view" {
                var peekProbe = input
                if LilaLexicon.matchContextualKeyword("view", in: &peekProbe, includesLineBreaks: true, followedBy: { LilaLexicon.isIdentifierStart($0) || $0 == "(" }),
                   LilaLexicon.peekWord(peekProbe)?.word != "in" {
                    if LilaLexicon.peekWord(peekProbe)?.word == "var" {
                        throw LilaSyntaxError("cannot combine 'for var' with 'view' or 'mut'", at: peekProbe)
                    }
                    mode = .localBorrow
                    input = peekProbe
                }
            } else if w == "mut", LilaLexicon.matchContextualKeyword("mut", in: &input, includesLineBreaks: true, followedBy: { LilaLexicon.isIdentifierStart($0) || $0 == "(" }) {
                if LilaLexicon.peekWord(input)?.word == "var" {
                    throw LilaSyntaxError("cannot combine 'for var' with 'view' or 'mut'", at: input)
                }
                mode = .localMutBorrow
            }
        }
        return mode
    }

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("for").parse(&input)
        try Spaces().parse(&input)
        let mode = try parseLoopMode(&input)
        if input.first == "(" {
            if mode == .mutableValue {
                throw LilaSyntaxError(
                    "cannot use 'for var' with tuple destructuring; use per-element 'var' in 'for (var a, var b)'",
                    at: input
                )
            }
            let pattern = try PatternParser(multiline: true, allowVarBinding: true).parse(&input)
            try Spaces().parse(&input)
            try Keyword("in").parse(&input)
            let firstExpr = try ExpressionParser().parse(&input)
            if case .rangeExpr = firstExpr {
                throw LilaSyntaxError(
                    "cannot destructure a tuple in a scalar range 'for' loop",
                    at: input
                )
            }
            var probe = input
            try Spaces().parse(&probe)
            if probe.hasPrefix("..") {
                throw LilaSyntaxError(
                    "cannot destructure a tuple in a scalar range 'for' loop",
                    at: probe
                )
            }
            let body = try BlockParser().parse(&input)
            return .forEachPatternLoop(pattern: pattern, mode: mode, collection: firstExpr, body: body)
        }
        let varName = try Name(role: "loop variable name").parse(&input)
        try Spaces().parse(&input)
        try Keyword("in").parse(&input)
        let firstExpr = try ExpressionParser().parse(&input)
        if case .rangeExpr(let start, let end, true) = firstExpr {
            if mode != .value {
                throw Self.scalarRangeError(mode: mode, at: input)
            }
            let body = try BlockParser().parse(&input)
            return .forLoop(varName: varName, start: start, end: end, body: body)
        }
        if case .rangeExpr = firstExpr, mode != .value {
            throw Self.scalarRangeError(mode: mode, at: input)
        }
        var probe = input
        try Spaces().parse(&probe)
        if probe.hasPrefix("..") {
            if mode != .value {
                throw Self.scalarRangeError(mode: mode, at: probe)
            }
            input = probe.dropFirst(2)
            let end = try ExpressionParser().parse(&input)
            let body = try BlockParser().parse(&input)
            return .forLoop(varName: varName, start: firstExpr, end: end, body: body)
        }
        let body = try BlockParser().parse(&input)
        return .forEachLoop(varName: varName, mode: mode, collection: firstExpr, body: body)
    }
}

/// Parses a dotted module path `Seg1[.Seg2...]`.
private func parseDottedModulePath(_ input: inout Substring, role: String = "module name") throws -> [String] {
    var segments: [String] = []
    let firstStart = input.startIndex
    let firstName = try Name(role: role).parse(&input)
    ParserSyntaxRecording.current?.recordDeclarationName(
        kind: "module",
        name: firstName,
        from: firstStart,
        to: input.startIndex
    )
    segments.append(firstName)
    while true {
        var probe = input
        try Spaces(includesLineBreaks: false).parse(&probe)
        if probe.first == "." && !probe.hasPrefix("..") {
            probe = probe.dropFirst()
            try Spaces(includesLineBreaks: false).parse(&probe)
            let segmentStart = probe.startIndex
            let segmentName = try Name(role: "submodule name").parse(&probe)
            ParserSyntaxRecording.current?.recordDeclarationName(
                kind: "module",
                name: segmentName,
                from: segmentStart,
                to: probe.startIndex
            )
            segments.append(segmentName)
            input = probe
        } else {
            break
        }
    }
    return segments
}

/// Parses the alias identifier after an `as` keyword, requiring at least one whitespace character.
private func parseAliasAfterAs(
    _ afterAs: inout Substring,
    role: String,
    missingWhitespaceError: String,
    at errorPosition: Substring
) throws -> String {
    let beforeSpace = afterAs.startIndex
    try Spaces(includesLineBreaks: false).parse(&afterAs)
    guard afterAs.startIndex > beforeSpace else {
        throw LilaSyntaxError(missingWhitespaceError, at: errorPosition)
    }
    return try Name(role: role).parse(&afterAs)
}

/// `[public] open Module[.Submodule...] [as Alias | { item1 [as alias1], ... }]`
private struct OpenDeclarationParser: Parser {
    var isPublic: Bool = false

    func parse(_ input: inout Substring) throws -> LilaStmt {
        let declStart = input.startIndex
        let recorder = ParserSyntaxRecording.current
        let declMark = recorder?.mark() ?? 0
        try Spaces().parse(&input)
        try Keyword("open").parse(&input)
        try Spaces(includesLineBreaks: false).parse(&input)
        let pathStart = input.startIndex
        let segments = try parseDottedModulePath(&input)
        recorder?.recordModulePath(
            segments,
            from: pathStart,
            to: input.startIndex
        )
        recorder?.recordDeclarationName(
            kind: "open",
            name: segments.joined(separator: "."),
            from: pathStart,
            to: input.startIndex
        )
        let headerEnd = input.startIndex

        var sameLineProbe = input
        try Spaces(includesLineBreaks: false).parse(&sameLineProbe)

        if let (nextWord, afterWord) = LilaLexicon.peekWord(sameLineProbe), nextWord == "as" {
            var afterAs = afterWord
            let aliasName = try parseAliasAfterAs(
                &afterAs,
                role: "module alias",
                missingWhitespaceError: "expected whitespace and module alias after 'as'",
                at: sameLineProbe
            )
            input = afterAs
            recorder?.recordDeclarationHeader(
                kind: "open",
                name: segments.joined(separator: "."),
                from: declStart,
                to: input.startIndex,
                childrenFrom: declMark
            )
            return .openDecl(isPublic: isPublic, path: segments, kind: .moduleAlias(aliasName))
        }

        if sameLineProbe.first == LilaLexicon.blockOpen {
            input = sameLineProbe
            let items = try parseDelimitedList(
                &input,
                open: String(LilaLexicon.blockOpen),
                close: LilaLexicon.blockClose,
                allowEmpty: false,
                emptyError: "selective 'open' list cannot be empty",
                allowTrailingComma: true,
                missingSeparatorError: "expected '\(LilaLexicon.blockClose)'"
            ) { cursor in
                let itemName = try Name(role: "imported symbol").parse(&cursor)
                var itemAlias: String? = nil
                var aliasProbe = cursor
                try Spaces(includesLineBreaks: false).parse(&aliasProbe)
                if let (word, afterWord) = LilaLexicon.peekWord(aliasProbe), word == "as" {
                    var afterAs = afterWord
                    itemAlias = try parseAliasAfterAs(
                        &afterAs,
                        role: "symbol alias",
                        missingWhitespaceError: "expected whitespace and symbol alias after 'as'",
                        at: aliasProbe
                    )
                    cursor = afterAs
                }
                return LilaOpenItem(name: itemName, alias: itemAlias)
            }
            recorder?.recordDeclarationHeader(
                kind: "open",
                name: segments.joined(separator: "."),
                from: declStart,
                to: input.startIndex,
                childrenFrom: declMark
            )
            return .openDecl(isPublic: isPublic, path: segments, kind: .selective(items))
        }

        var nextLineProbe = sameLineProbe
        try Spaces(includesLineBreaks: true).parse(&nextLineProbe)
        if nextLineProbe.first == LilaLexicon.blockOpen {
            throw LilaSyntaxError(
                "opening '{' of selective 'open' must be on the same line as 'open \(segments.joined(separator: "."))'",
                at: nextLineProbe
            )
        }

        input = sameLineProbe
        recorder?.recordDeclarationHeader(
            kind: "open",
            name: segments.joined(separator: "."),
            from: declStart,
            to: headerEnd,
            childrenFrom: declMark
        )
        return .openDecl(isPublic: isPublic, path: segments, kind: .all)
    }
}

/// `[public|private] module Name[.Sub] [{ ... }]`
private struct ModuleDeclarationParser: Parser {
    var visibility: LilaVisibility? = nil
    var strictness: LilaStrictnessLevel? = nil

    func parse(_ input: inout Substring) throws -> LilaStmt {
        let declStart = input.startIndex
        let declMark = ParserSyntaxRecording.current?.mark() ?? 0
        try Spaces().parse(&input)
        try Keyword("module").parse(&input)
        try Spaces(includesLineBreaks: false).parse(&input)
        let pathStart = input.startIndex
        let segments = try parseDottedModulePath(&input)
        let recorder = ParserSyntaxRecording.current
        recorder?.recordModulePath(
            segments,
            from: pathStart,
            to: input.startIndex
        )
        if !segments.isEmpty {
            recorder?.recordDeclarationName(
                kind: "module",
                name: segments.joined(separator: "."),
                from: pathStart,
                to: input.startIndex
            )
        }
        let headerEnd = input.startIndex

        var sameLineProbe = input
        try Spaces(includesLineBreaks: false).parse(&sameLineProbe)
        if sameLineProbe.first == LilaLexicon.blockOpen {
            recorder?.recordDeclarationHeader(
                kind: "module",
                name: segments.joined(separator: "."),
                from: declStart,
                to: headerEnd,
                childrenFrom: declMark
            )
            input = sameLineProbe
            let body = try BlockParser(captureDocComments: true).parse(&input)
            return .moduleDecl(visibility: visibility ?? .private, path: segments, body: body, strictness: strictness)
        }

        var nextLineProbe = sameLineProbe
        try Spaces(includesLineBreaks: true).parse(&nextLineProbe)
        if nextLineProbe.first == LilaLexicon.blockOpen {
            throw LilaSyntaxError(
                "opening '{' of module '\(segments.joined(separator: "."))' must be on the same line as 'module'",
                at: nextLineProbe
            )
        }

        recorder?.recordDeclarationHeader(
            kind: "module",
            name: segments.joined(separator: "."),
            from: declStart,
            to: headerEnd,
            childrenFrom: declMark
        )
        input = sameLineProbe
        return .moduleHeader(visibility: visibility, path: segments)
    }
}

/// `break`
private struct BreakStatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("break").parse(&input)
        return .breakStmt
    }
}

/// `continue`
private struct ContinueStatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("continue").parse(&input)
        return .continueStmt
    }
}

/// `(p1: T1, p2: T2 := default)` parameter list shared by free functions, methods, operators, and `init`.
struct ParamListParser: Parser {
    var allowInferredTypes: Bool = false
    var defaultDisallowedContext: String? = nil

    func parse(_ input: inout Substring) throws -> [LilaParam] {
        try Spaces(includesLineBreaks: true).parse(&input)
        var seenParams = Set<String>()
        let recorder = ParserSyntaxRecording.current
        var paramIndex = 0
        return try parseDelimitedList(
            &input,
            open: "(",
            close: ")",
            allowEmpty: true,
            allowTrailingComma: true,
            missingSeparatorError: "expected ',' or ')' in parameter list"
        ) { cursor in
            let paramStart = cursor.startIndex
            let paramMark = recorder?.mark() ?? 0
            let currentIndex = paramIndex
            paramIndex += 1
            let isTake = LilaLexicon.matchContextualKeyword("take", in: &cursor, includesLineBreaks: true)
            var isComptime = false
            var comptimeProbe = cursor
            if LilaLexicon.matchContextualKeyword("comptime", in: &comptimeProbe, includesLineBreaks: true) {
                if !isTake, let (nextWord, _) = LilaLexicon.peekWord(comptimeProbe), nextWord == "take" {
                    throw LilaSyntaxError(
                        "'comptime' must appear after 'take' (use 'take comptime <name>: <type>')",
                        at: cursor
                    )
                }
                isComptime = true
                cursor = comptimeProbe
            }
            var isVar = false
            var varProbe = cursor
            if LilaLexicon.matchContextualKeyword("var", in: &varProbe, includesLineBreaks: true) {
                if isTake {
                    throw LilaSyntaxError("'var' cannot be combined with 'take' on a parameter", at: cursor)
                }
                if isComptime {
                    throw LilaSyntaxError("'var' cannot be combined with 'comptime' on a parameter", at: cursor)
                }
                isVar = true
                cursor = varProbe
            }
            let pPos = cursor
            let pNameStart = cursor.startIndex
            let pName = try Name(role: "parameter name").parse(&cursor)
            recorder?.recordParameterName(pName, from: pNameStart, to: cursor.startIndex)
            guard !seenParams.contains(pName) else {
                throw LilaSyntaxError("duplicate parameter name '\(pName)'", at: pPos, end: cursor.startIndex)
            }
            seenParams.insert(pName)
            try Spaces(includesLineBreaks: true).parse(&cursor)
            let pType: LilaType
            if cursor.first == ":" && !cursor.hasPrefix(":=") {
                cursor = cursor.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&cursor)
                if LilaLexicon.matchContextualKeyword(
                    "take",
                    in: &cursor,
                    includesLineBreaks: true,
                    advance: false,
                    followedBy: { LilaLexicon.isIdentifierStart($0) || $0 == "(" || $0 == "@" }
                ) {
                    throw LilaSyntaxError(
                        "'take' must appear before the parameter name (use 'take \(pName): <type>', form: take name: type)",
                        at: cursor
                    )
                }
                pType = try TypeAnnotation().parse(&cursor)
            } else if allowInferredTypes && !isComptime {
                pType = .inferred
            } else {
                throw LilaSyntaxError("expected ':'", at: cursor)
            }
            var defaultValue: LilaExpr? = nil
            var defaultProbe = cursor
            try Spaces(includesLineBreaks: true).parse(&defaultProbe)
            if defaultProbe.hasPrefix(":=") {
                cursor = defaultProbe.dropFirst(2)
                try Spaces(includesLineBreaks: true).parse(&cursor)
                let parsedDefault = try ExpressionParser(multiline: true).parse(&cursor)
                let span = recorder?.spanForIndices(from: paramStart, to: cursor.startIndex)
                let disallowedReason: String?
                if let defaultDisallowedContext {
                    disallowedReason = defaultDisallowedContext
                } else if pType == .inferred {
                    disallowedReason = "untyped where parameters"
                } else if isTake && isComptime {
                    disallowedReason = "take comptime parameters"
                } else if isVar {
                    disallowedReason = "mut parameters"
                } else if case .pointer(.local(isMutable: true), _) = pType {
                    disallowedReason = "mut parameters"
                } else {
                    disallowedReason = nil
                }
                if let disallowedReason {
                    let err = LilaCompileError.disallowedDefaultParameter(context: disallowedReason, param: pName)
                    throw span.map { err.withSpan($0) } ?? err
                }
                defaultValue = parsedDefault
            }
            recorder?.recordParameter(
                index: currentIndex,
                name: pName,
                from: paramStart,
                to: cursor.startIndex,
                childrenFrom: paramMark
            )
            return LilaParam(
                name: pName,
                type: pType,
                isTake: isTake,
                isComptime: isComptime,
                isMutable: isVar,
                defaultValue: defaultValue
            )
        }
    }
}

/// Shared implementation for declaration-level and statement-level `where` clauses.
private func parseOptionalWhereBlock<ItemParser: Parser>(
    _ input: inout Substring,
    ownerKind: String,
    itemParser: ItemParser
) throws -> [LilaStmt] where ItemParser.Input == Substring, ItemParser.Output == LilaStmt {
    let snapshot = input
    try Spaces(includesLineBreaks: true).parse(&input)
    guard let (word, afterWhere) = LilaLexicon.peekWord(input), word == "where" else {
        input = snapshot
        return []
    }
    input = afterWhere

    var sameLine = input
    try Spaces(includesLineBreaks: false).parse(&sameLine)
    let decls: [LilaStmt]
    if sameLine.first == LilaLexicon.blockOpen {
        input = sameLine.dropFirst()
        decls = try StatementList(statement: itemParser, closer: BlockClose()).parse(&input)
        try BlockClose().parse(&input)
    } else {
        var newlineProbe = sameLine
        try Spaces(includesLineBreaks: true).parse(&newlineProbe)
        if newlineProbe.first == LilaLexicon.blockOpen {
            throw LilaSyntaxError(
                "opening '\(LilaLexicon.blockOpen)' of 'where' block must appear on the same line as 'where'",
                at: newlineProbe
            )
        }
        try Spaces(includesLineBreaks: true).parse(&input)
        let singleDecl = try itemParser.parse(&input)
        decls = [singleDecl]
    }

    var secondProbe = input
    try Spaces(includesLineBreaks: true).parse(&secondProbe)
    if let (nextWord, _) = LilaLexicon.peekWord(secondProbe), nextWord == "where" {
        throw LilaSyntaxError("a \(ownerKind) may have at most one 'where' clause", at: secondProbe)
    }
    return decls
}

/// Parses an optional trailing `where { ... }` or braceless `where <decl>` clause.
private func parseOptionalWhereClause(_ input: inout Substring) throws -> [LilaStmt] {
    try parseOptionalWhereBlock(&input, ownerKind: "declaration", itemParser: WhereDeclarationParser())
}

private func wrapWhereWithAllowAndDoc(
    _ stmt: LilaStmt,
    allowedWarnings: LilaAllowedWarnings,
    docComment: String?
) -> LilaStmt {
    var result = stmt
    if !allowedWarnings.isEmpty {
        result = .allowWarnings(AllowWarningsPayload(allowedWarnings: allowedWarnings, stmt: result))
    }
    if let doc = docComment, isDocumentableStatement(result) {
        result = .documented(doc: doc, stmt: result)
    }
    return result
}

/// Parses one declaration inside a `where` module, enabling type inference on non-generic helpers
/// and rejecting direct visibility modifiers (`public`/`private`/`isolated`).
private struct WhereDeclarationParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        var probe = input
        try Spaces().parse(&probe)
        guard let first = probe.first else {
            throw LilaSyntaxError("expected declaration inside 'where' module", at: probe)
        }

        if first == "@" {
            if LilaLexicon.peekWord(probe.dropFirst())?.word == "strictness" {
                _ = try parseStrictnessAnnotation(&probe)
                throw LilaCompileError.strictnessNotAllowed("'@strictness' is not allowed inside a 'where' module")
            }
            let block = try AnnotationListParser(allowNewlinesBetween: true).parseWithDoc(&probe)
            let annotations = block.annotations
            input = probe
            if let (visWord, _) = LilaLexicon.peekWord(input),
               visWord == "public" || visWord == "private" || visWord == "fileprivate" {
                if !annotations.isEmpty {
                    throw LilaSyntaxError("annotations cannot precede forbidden visibility modifier '\(visWord)'", at: input)
                }
                throw LilaCompileError.whereDeclNotAllowed(kind: "visibility modifier '\(visWord)'")
            }
            guard let targetFirst = input.first, LilaLexicon.isIdentifierStart(targetFirst),
                  let (targetWord, rest) = LilaLexicon.peekWord(input) else {
                throw LilaSyntaxError("expected declaration after annotation", at: input)
            }
            switch targetWord {
            case "fn":
                let stmt = try FuncDeclarationParser(annotations: annotations, isComptime: false, inWhereModule: true).parse(&input)
                return wrapWhereWithAllowAndDoc(stmt, allowedWarnings: .empty, docComment: block.docComment)
            case "comptime":
                var afterComptime = rest
                try Spaces().parse(&afterComptime)
                if LilaLexicon.peekWord(afterComptime)?.word == "fn" {
                    let stmt = try FuncDeclarationParser(annotations: annotations, isComptime: true, inWhereModule: true).parse(&input)
                    return wrapWhereWithAllowAndDoc(stmt, allowedWarnings: .empty, docComment: block.docComment)
                }
                if !annotations.hasNonAllowAnnotations, afterComptime.first == LilaLexicon.blockOpen {
                    input = afterComptime
                    return wrapWhereWithAllowAndDoc(.comptimeBlock(try BlockParser().parse(&input)), allowedWarnings: annotations.allowedWarnings, docComment: block.docComment)
                }
                throw LilaSyntaxError("annotations can only be applied to 'fn', 'comptime fn', or 'object' declarations", at: input)
            case "object":
                let stmt = try ObjectDeclarationParser(annotations: annotations).parse(&input)
                return wrapWhereWithAllowAndDoc(stmt, allowedWarnings: .empty, docComment: block.docComment)
            case "local":
                let stmt = try parseAfterLocalKeyword(visibility: .private, annotations: annotations, input: &input)
                return wrapWhereWithAllowAndDoc(stmt, allowedWarnings: annotations.hasNonAllowAnnotations ? .empty : annotations.allowedWarnings, docComment: block.docComment)
            case "synchronized":
                let stmt = try parseAfterSynchronizedKeyword(visibility: .private, annotations: annotations, input: &input)
                return wrapWhereWithAllowAndDoc(stmt, allowedWarnings: .empty, docComment: block.docComment)
            case "isolated":
                var afterIso = rest
                try Spaces().parse(&afterIso)
                let nextAfterIso = LilaLexicon.peekWord(afterIso)?.word
                if nextAfterIso == "object" || nextAfterIso == "synchronized" {
                    let stmt = try parseAfterIsolatedKeyword(visibility: .private, annotations: annotations, input: &input)
                    return wrapWhereWithAllowAndDoc(stmt, allowedWarnings: .empty, docComment: block.docComment)
                }
                throw LilaCompileError.whereDeclNotAllowed(kind: "visibility modifier 'isolated'")
            default:
                if !annotations.hasNonAllowAnnotations {
                    let inner = try StatementParser().parse(&input)
                    return wrapWhereWithAllowAndDoc(inner, allowedWarnings: annotations.allowedWarnings, docComment: block.docComment)
                }
                throw LilaSyntaxError("annotations can only be applied to 'fn', 'comptime fn', or 'object' declarations", at: input)
            }
        }

        if LilaLexicon.isIdentifierStart(first) {
            var wordProbe = probe
            let word = try Word().parse(&wordProbe)
            if word == "public" || word == "private" || word == "fileprivate" {
                throw LilaCompileError.whereDeclNotAllowed(kind: "visibility modifier '\(word)'")
            }
            if word == "isolated" {
                var afterIso = wordProbe
                try Spaces().parse(&afterIso)
                let nextAfterIso = LilaLexicon.peekWord(afterIso)?.word
                if nextAfterIso == "object" || nextAfterIso == "synchronized" {
                    input = probe
                    return try parseAfterIsolatedKeyword(visibility: .private, annotations: .empty, input: &input)
                }
                throw LilaCompileError.whereDeclNotAllowed(kind: "visibility modifier 'isolated'")
            }
            switch word {
            case "fn":
                return try FuncDeclarationParser(inWhereModule: true).parse(&input)
            case "comptime":
                var afterComptime = wordProbe
                try Spaces().parse(&afterComptime)
                if LilaLexicon.peekWord(afterComptime)?.word == "fn" {
                    return try FuncDeclarationParser(annotations: .empty, isComptime: true, inWhereModule: true).parse(&input)
                }
                if afterComptime.first == LilaLexicon.blockOpen {
                    input = afterComptime
                    return .comptimeBlock(try BlockParser().parse(&input))
                }
            case "synchronized":
                input = probe
                return try parseAfterSynchronizedKeyword(visibility: .private, annotations: .empty, input: &input)
            default:
                break
            }
        }

        return try StatementParser().parse(&input)
    }
}

/// Parses an optional trailing statement-level `where { ... }` or braceless `where <fn_decl>` clause.
private func parseOptionalStatementWhereClause(_ input: inout Substring) throws -> [LilaStmt] {
    try parseOptionalWhereBlock(&input, ownerKind: "statement", itemParser: StatementWhereDeclarationParser())
}

/// Parses one declaration inside a statement-level `where` clause (only `fn` closures/helpers in v1).
private struct StatementWhereDeclarationParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        var probe = input
        try Spaces().parse(&probe)
        guard let first = probe.first else {
            throw LilaSyntaxError("expected 'fn' declaration inside statement 'where' clause", at: probe)
        }

        if first == "@" {
            if LilaLexicon.peekWord(probe.dropFirst())?.word == "strictness" {
                _ = try parseStrictnessAnnotation(&probe)
                throw LilaCompileError.strictnessNotAllowed("'@strictness' is not allowed inside a 'where' clause")
            }
            let block = try AnnotationListParser(allowNewlinesBetween: true).parseWithDoc(&probe)
            let annotations = block.annotations
            input = probe
            if let (visWord, _) = LilaLexicon.peekWord(input),
               visWord == "public" || visWord == "private" || visWord == "fileprivate" {
                throw LilaCompileError.whereDeclNotAllowed(kind: "visibility modifier '\(visWord)'")
            }
            guard let (targetWord, _) = LilaLexicon.peekWord(input), targetWord == "fn" else {
                throw LilaSyntaxError("statement-level 'where' only supports 'fn' declarations in v1", at: input)
            }
            let stmt = try FuncDeclarationParser(annotations: annotations, isComptime: false, inStatementWhere: true).parse(&input)
            return wrapWhereWithAllowAndDoc(stmt, allowedWarnings: .empty, docComment: block.docComment)
        }

        if LilaLexicon.isIdentifierStart(first), let (word, _) = LilaLexicon.peekWord(probe) {
            if word == "public" || word == "private" || word == "fileprivate" || word == "isolated" {
                throw LilaCompileError.whereDeclNotAllowed(kind: "visibility modifier '\(word)'")
            }
            if word == "fn" {
                input = probe
                return try FuncDeclarationParser(inStatementWhere: true).parse(&input)
            }
            throw LilaSyntaxError("statement-level 'where' only supports 'fn' declarations in v1, found '\(word)'", at: probe)
        }

        throw LilaSyntaxError("expected 'fn' declaration inside statement 'where' clause", at: probe)
    }
}

private let forbidSideEffectsPlacementMessage =
    "'@banEffects(...)' is only allowed on typespec requirements, function types, Invocation<R>, type declaration headers, and top-level 'fn main()'"

/// `[public|private] [comptime] fn name [<T, ...> | [captures...]] (p1: T1, p2: T2) [-> TR] (block | = expr) [where ...]`
private struct FuncDeclarationParser: Parser {
    var visibility: LilaVisibility = .private
    var annotations = LilaAnnotations.empty
    var isComptime = false
    var inWhereModule = false
    var inStatementWhere = false
    var allowClosure = true

    func parse(_ input: inout Substring) throws -> LilaStmt {
        let declPos = input
        let declStart = input.startIndex
        let recorder = ParserSyntaxRecording.current
        let declMark = recorder?.mark() ?? 0
        try Spaces().parse(&input)
        if isComptime {
            try Keyword("comptime").parse(&input)
            try Spaces().parse(&input)
        }
        try Keyword("fn").parse(&input)
        try Spaces().parse(&input)
        let nameStart = input.startIndex
        let name = try Name(role: "function name").parse(&input)
        recorder?.recordDeclarationName(
            kind: "func",
            name: name,
            from: nameStart,
            to: input.startIndex
        )
        let typeParams = try parseOptionalGenericParams(&input)

        var capProbe = input
        try Spaces(includesLineBreaks: false).parse(&capProbe)
        var captures: [LilaCaptureSpec] = []
        if capProbe.first == "[" {
            if inWhereModule {
                throw LilaSyntaxError(
                    "closures with capture lists are not allowed in function-level 'where' modules",
                    at: capProbe
                )
            }
            if isComptime {
                throw LilaSyntaxError("'comptime fn' cannot declare a capture list", at: capProbe)
            }
            if !allowClosure || visibility != .private {
                throw LilaSyntaxError("closures cannot have visibility modifiers", at: capProbe)
            }
            if !typeParams.isEmpty {
                throw LilaSyntaxError("closures cannot declare generic type parameters in v1", at: capProbe)
            }
            input = capProbe
            captures = try CaptureListParser().parse(&input)
        }

        if !captures.isEmpty || inStatementWhere {
            if annotations.isForbidSideEffects {
                throw LilaSyntaxError(forbidSideEffectsPlacementMessage, at: declPos)
            }
            if annotations.adaptsEffects {
                throw LilaCompileError.invalidAnnotation("'Adapts' is not allowed on closure declarations")
            }
            if !typeParams.isEmpty {
                throw LilaSyntaxError("closures in statement-level 'where' cannot declare generic type parameters in v1", at: input)
            }
            let params = try ParamListParser(allowInferredTypes: true, defaultDisallowedContext: "closures").parse(&input)
            let (returnType, hasExplicitReturnType) = try parseOptionalReturnTypeWithFlag(&input, defaultInferred: true)
            recorder?.recordDeclarationHeader(
                kind: "func",
                name: name,
                from: declStart,
                to: input.startIndex,
                childrenFrom: declMark
            )
            let (body, isSingleExprBody) = try parseFunctionBodyWithFlag(
                &input,
                hasExplicitReturnType: hasExplicitReturnType,
                allowInferredReturnType: true
            )
            return .closureDecl(
                annotations: annotations,
                name: name,
                captures: captures,
                params: params,
                returnType: hasExplicitReturnType ? returnType : nil,
                isSingleExprBody: isSingleExprBody,
                body: body,
                whereDecls: []
            )
        }

        if annotations.isForbidSideEffects && (isComptime || inWhereModule || name != "main") {
            throw LilaSyntaxError(forbidSideEffectsPlacementMessage, at: declPos)
        }

        let allowInference = inWhereModule && typeParams.isEmpty
        let params = try ParamListParser(allowInferredTypes: allowInference).parse(&input)
        let (returnType, hasExplicitReturnType) = try parseOptionalReturnTypeWithFlag(&input, defaultInferred: allowInference)
        recorder?.recordDeclarationHeader(
            kind: "func",
            name: name,
            from: declStart,
            to: input.startIndex,
            childrenFrom: declMark
        )
        let (body, isSingleExprBody) = try parseFunctionBodyWithFlag(&input, hasExplicitReturnType: hasExplicitReturnType, allowInferredReturnType: allowInference)
        let whereDecls = try parseOptionalWhereClause(&input)
        return .funcDecl(
            visibility: visibility,
            annotations: annotations,
            isComptime: isComptime,
            name: name,
            typeParams: typeParams,
            params: params,
            returnType: returnType,
            isSingleExprBody: isSingleExprBody,
            body: body,
            whereDecls: whereDecls
        )
    }
}

/// `return [expr]`
private struct ReturnStatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("return").parse(&input)
        var probe = input
        try Spaces(includesLineBreaks: false).parse(&probe)
        if probe.isEmpty || probe.first?.isNewline == true || probe.first == ";" || probe.first == "," || probe.first == LilaLexicon.blockClose {
            input = probe
            return .returnStmt(nil)
        }
        let expr = try ExpressionParser().parse(&input)
        return .returnStmt(expr)
    }
}

/// `[public|private] struct Name [<T, ...>] [implements ...] { field1: Type1, field2: Type2 }`
private struct StructDeclarationParser: Parser {
    var visibility: LilaVisibility = .private
    var isLocal: Bool = false

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try parseStruct(&input)
    }

    private func parseStruct(_ input: inout Substring) throws -> LilaStmt {
        let declStart = input.startIndex
        let recorder = ParserSyntaxRecording.current
        let declMark = recorder?.mark() ?? 0
        try Spaces().parse(&input)
        try Keyword("struct").parse(&input)
        try Spaces().parse(&input)
        let nameStart = input.startIndex
        let name = try Name(role: "struct name", disallowContextualTypeKeywords: true).parse(&input)
        recorder?.recordDeclarationName(kind: "struct", name: name, from: nameStart, to: input.startIndex)
        let typeParams = try parseOptionalGenericParams(&input)
        let conformances = try parseOptionalConformances(&input)
        recorder?.recordDeclarationHeader(
            kind: "struct",
            name: name,
            from: declStart,
            to: input.startIndex,
            childrenFrom: declMark
        )

        try BlockOpen().parse(&input)
        var fields: [LilaStructField] = []
        var seenFields = Set<String>()
        var fieldIndex = 0
        var deinitBody: [LilaStmt]? = nil
        _ = try StatementSeparators().parse(&input)
        while !isAtBlockClose(input) {
            try Spaces().parse(&input)
            let fieldPos = input
            if input.first == "@" {
                throw LilaSyntaxError("annotations cannot be applied to struct fields or 'deinit'", at: fieldPos)
            }
            if let (word, afterWord) = LilaLexicon.peekWord(input), word == "deinit" {
                var probe = afterWord
                try Spaces().parse(&probe)
                if probe.first == ":" && !probe.hasPrefix(":=") {
                    // Field literally named `deinit`
                } else if probe.first == "(" {
                    throw LilaSyntaxError("'deinit' takes no parameters", at: probe)
                } else if probe.hasPrefix("->") {
                    throw LilaSyntaxError("'deinit' cannot specify a return type", at: probe)
                } else if probe.first == LilaLexicon.blockOpen {
                    guard deinitBody == nil else {
                        throw LilaSyntaxError("duplicate 'deinit' block in struct '\(name)'", at: fieldPos)
                    }
                    input = probe
                    deinitBody = try BlockParser().parse(&input)
                    let separators = try StatementSeparators().parse(&input)
                    if isAtBlockClose(input) { break }
                    guard separators > 0 else {
                        throw LilaSyntaxError("expected ',', ';', or newline after 'deinit' block", at: input)
                    }
                    continue
                } else {
                    throw LilaSyntaxError("expected '{' after 'deinit'", at: probe)
                }
            }
            guard let first = input.first, LilaLexicon.isIdentifierStart(first) else {
                throw LilaSyntaxError("expected field declaration or '\(LilaLexicon.blockClose)'", at: input)
            }
            if let (word, afterWord) = LilaLexicon.peekWord(input) {
                if word == "isolated" {
                    var afterMod = afterWord
                    try Spaces().parse(&afterMod)
                    if LilaLexicon.peekWord(afterMod)?.word == "deinit" {
                        throw LilaSyntaxError("'deinit' cannot have a visibility modifier ('isolated')", at: fieldPos)
                    }
                    throw LilaSyntaxError("'isolated' can only be used on object fields, not struct fields", at: fieldPos)
                }
                if word == "public" || word == "private" || word == "fileprivate" || word == "mutating" {
                    var afterMod = afterWord
                    try Spaces().parse(&afterMod)
                    if LilaLexicon.peekWord(afterMod)?.word == "deinit" {
                        throw LilaSyntaxError("'deinit' cannot be marked '\(word)'", at: fieldPos)
                    }
                    if word == "fileprivate" {
                        throw LilaSyntaxError("'fileprivate' can only be used on module-level declarations, not struct fields", at: fieldPos)
                    }
                }
            }
            let fieldMark = recorder?.mark() ?? 0
            let fNameStart = input.startIndex
            let fName = try Name(role: "field name").parse(&input)
            recorder?.recordFieldName(fName, from: fNameStart, to: input.startIndex)
            guard !seenFields.contains(fName) else {
                throw LilaSyntaxError("duplicate field name '\(fName)'", at: fieldPos, end: input.startIndex)
            }
            seenFields.insert(fName)
            try Spaces().parse(&input)
            try Symbol(":").parse(&input)
            try Spaces().parse(&input)
            let fType = try TypeAnnotation().parse(&input)
            recorder?.recordField(
                index: fieldIndex,
                name: fName,
                from: fieldPos.startIndex,
                to: input.startIndex,
                childrenFrom: fieldMark
            )
            fieldIndex += 1
            fields.append(LilaStructField(name: fName, type: fType))

            var commaProbe = input
            try Spaces(includesLineBreaks: false).parse(&commaProbe)
            var consumedComma = false
            if commaProbe.first == "," {
                input = commaProbe.dropFirst()
                consumedComma = true
            }
            let separators = try StatementSeparators().parse(&input)
            if isAtBlockClose(input) { break }
            guard consumedComma || separators > 0 else {
                throw LilaSyntaxError("expected ',', ';', or newline between struct fields", at: input)
            }
        }
        try BlockClose().parse(&input)
        return .structDecl(visibility: visibility, isLocal: isLocal, name: name, typeParams: typeParams, conformances: conformances, fields: fields, deinitBody: deinitBody)
    }
}

private func parseAssociatedTypeBindingMember(
    ownerKind: String,
    ownerName: String,
    keywordProbe kwProbe: Substring,
    annotations: LilaAnnotations,
    explicitVisibility: LilaVisibility?,
    seenAssocTypes: inout Set<String>,
    input: inout Substring
) throws -> LilaAssociatedTypeBinding {
    if annotations.hasNonAllowAnnotations {
        throw LilaSyntaxError("annotations cannot be applied to associated type binding", at: input)
    }
    if explicitVisibility != nil {
        throw LilaSyntaxError("visibility modifier cannot be used on associated type binding", at: input)
    }
    input = kwProbe
    try Spaces().parse(&input)
    let assocPos = input
    let assocName = try Name(role: "associated type name", disallowContextualTypeKeywords: true).parse(&input)
    guard !seenAssocTypes.contains(assocName) else {
        throw LilaSyntaxError("duplicate associated type '\(assocName)' in \(ownerKind) '\(ownerName)'", at: assocPos)
    }
    seenAssocTypes.insert(assocName)
    try Spaces().parse(&input)
    guard input.first == "=" && !input.hasPrefix("==") else {
        throw LilaSyntaxError("expected '=' in associated type binding", at: input)
    }
    input = input.dropFirst()
    try Spaces().parse(&input)
    let boundType = try TypeAnnotation().parse(&input)
    return LilaAssociatedTypeBinding(name: assocName, type: boundType, allowedWarnings: annotations.allowedWarnings)
}

private func parseOperatorDeclarationMember(
    ownerKind: String,
    ownerName: String,
    keywordProbe kwProbe: Substring,
    annotations: LilaAnnotations,
    explicitVisibility: LilaVisibility?,
    seenOperators: inout Set<ParserOperatorKey>,
    docComment: String?,
    input: inout Substring
) throws -> LilaOperatorDecl {
    if annotations.isForbidSideEffects {
        throw LilaSyntaxError(forbidSideEffectsPlacementMessage, at: input)
    }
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
    try Spaces().parse(&genericProbe)
    if genericProbe.first == "<" {
        throw LilaSyntaxError("custom operators cannot declare generic type parameters", at: genericProbe)
    }
    let params = try ParamListParser(defaultDisallowedContext: "operators").parse(&input)
    try validateOperatorSignature(op: op, paramCount: params.count, at: opPos)
    let key = ParserOperatorKey(op: op, arity: params.count)
    guard !seenOperators.contains(key) else {
        throw LilaSyntaxError("duplicate operator '\(op.rawValue)' in \(ownerKind) '\(ownerName)'", at: opPos)
    }
    seenOperators.insert(key)

    let returnType = try parseRequiredOperatorReturnType(
        &input,
        missingArrowMessage: "expected '->' and return type in operator declaration"
    )
    let (body, isSingleExprBody) = try parseFunctionBodyWithFlag(&input, hasExplicitReturnType: true)
    let whereDecls = try parseOptionalWhereClause(&input)
    return LilaOperatorDecl(
        annotations: annotations,
        visibility: explicitVisibility ?? .private,
        op: op,
        params: params,
        returnType: returnType,
        isSingleExprBody: isSingleExprBody,
        body: body,
        whereDecls: whereDecls,
        docComment: docComment
    )
}

private func parseObjectFieldMember(
    isMutable: Bool,
    keywordProbe kwProbe: Substring,
    ownerName: String,
    annotations: LilaAnnotations,
    explicitVisibility: LilaVisibility?,
    fieldIndex: Int,
    seenMembers: inout Set<String>,
    docComment: String?,
    input: inout Substring
) throws -> LilaObjectField {
    if annotations.hasNonAllowAnnotations {
        throw LilaSyntaxError("annotations cannot be applied to field requirements", at: input)
    }
    input = kwProbe
    try Spaces().parse(&input)
    let fieldPos = input
    let recorder = ParserSyntaxRecording.current
    let fieldMark = recorder?.mark() ?? 0
    let fieldNameStart = input.startIndex
    let fieldName = try Name(role: "field name").parse(&input)
    recorder?.recordFieldName(fieldName, from: fieldNameStart, to: input.startIndex)
    guard !seenMembers.contains(fieldName) else {
        throw LilaSyntaxError("duplicate member name '\(fieldName)' in object '\(ownerName)'", at: fieldPos, end: input.startIndex)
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
    recorder?.recordField(
        index: fieldIndex,
        name: fieldName,
        from: fieldPos.startIndex,
        to: input.startIndex,
        childrenFrom: fieldMark
    )

    return LilaObjectField(
        visibility: explicitVisibility ?? .isolated,
        isMutable: isMutable,
        name: fieldName,
        type: fieldType,
        defaultValue: defaultValue,
        docComment: docComment,
        allowedWarnings: annotations.allowedWarnings
    )
}

private enum ObjectCallableMember {
    case initializer(LilaObjectInit)
    case method(LilaObjectMethod)
}

/// `static let name: Type := expr` inside a type body.
private func parseStaticObjectConstant(
    ownerName: String,
    annotations: LilaAnnotations,
    explicitVisibility: LilaVisibility?,
    seenMembers: inout Set<String>,
    docComment: String?,
    input: inout Substring
) throws -> LilaObjectMethod {
    if annotations.hasNonAllowAnnotations {
        throw LilaSyntaxError("only '@allow(...)' annotations may be applied to a static constant", at: input)
    }
    input = input.dropFirst(3) // "let"
    try Spaces().parse(&input)
    let memberPos = input
    let name = try Name(role: "static constant name").parse(&input)
    guard !seenMembers.contains(name) else {
        throw LilaSyntaxError("duplicate member name '\(name)' in '\(ownerName)'", at: memberPos, end: input.startIndex)
    }
    guard name != "init" && name != "deinit" && name != "Self" else {
        throw LilaSyntaxError("static constant cannot be named '\(name)'", at: memberPos, end: input.startIndex)
    }
    seenMembers.insert(name)
    try Spaces().parse(&input)
    try Symbol(":").parse(&input)
    try Spaces().parse(&input)
    let type = try TypeAnnotation().parse(&input)
    try Spaces().parse(&input)
    guard input.hasPrefix(":=") else {
        throw LilaSyntaxError("a static constant requires an explicit ':=' initializer", at: input)
    }
    input = input.dropFirst(2)
    let value = try ExpressionParser().parse(&input)
    return LilaObjectMethod(
        annotations: annotations,
        visibility: explicitVisibility ?? .private,
        receiverKind: .readOnly,
        name: name,
        params: [],
        returnType: type,
        isSingleExprBody: true,
        body: [.returnStmt(value)],
        docComment: docComment,
        isStatic: true,
        isStaticConstant: true
    )
}

/// `static fn name [<...>](...) -> Ret { ... }` inside a type body.
private func parseStaticObjectFunction(
    ownerName: String,
    annotations: LilaAnnotations,
    explicitVisibility: LilaVisibility?,
    seenMembers: inout Set<String>,
    docComment: String?,
    input: inout Substring
) throws -> LilaObjectMethod {
    let header = input
    let parsed = try FuncDeclarationParser(
        visibility: explicitVisibility ?? .private,
        annotations: annotations,
        allowClosure: false
    ).parse(&input)
    guard case .funcDecl(_, let parsedAnnotations, let isComptime, let name, let typeParams, let params, let returnType, let isSingleExprBody, let body, let whereDecls) = parsed else {
        throw LilaSyntaxError("expected a static function declaration", at: header)
    }
    if isComptime {
        throw LilaSyntaxError("'static comptime fn' is not supported; an ordinary static fn is already evaluable during comptime", at: header)
    }
    guard !seenMembers.contains(name) else {
        throw LilaSyntaxError("duplicate member name '\(name)' in '\(ownerName)'", at: header)
    }
    guard name != "init" && name != "deinit" && name != "Self" else {
        throw LilaSyntaxError("static function cannot be named '\(name)'", at: header)
    }
    seenMembers.insert(name)
    return LilaObjectMethod(
        annotations: parsedAnnotations,
        visibility: explicitVisibility ?? .private,
        receiverKind: .readOnly,
        name: name,
        params: params,
        returnType: returnType,
        isSingleExprBody: isSingleExprBody,
        body: body,
        whereDecls: whereDecls,
        docComment: docComment,
        isStatic: true,
        typeParams: typeParams
    )
}

private func parseObjectCallableMember(
    keyword: String,
    keywordProbe kwProbe: Substring,
    ownerName: String,
    annotations: LilaAnnotations,
    explicitVisibility: LilaVisibility?,
    visibilityPosition visPos: Substring,
    isIsolated: Bool,
    isSynchronized: Bool,
    hasExistingInitializer: Bool,
    seenMembers: inout Set<String>,
    docComment: String?,
    input: inout Substring
) throws -> ObjectCallableMember {
    if annotations.isForbidSideEffects {
        throw LilaSyntaxError(forbidSideEffectsPlacementMessage, at: input)
    }
    let recorder = ParserSyntaxRecording.current
    let headerStart = input.startIndex
    let headerMark = recorder?.mark() ?? 0
    var isMutating = false
    var isConsuming = false
    if keyword == "mutating" {
        isMutating = true
        input = kwProbe
        try Spaces().parse(&input)
        if input.first == "@" {
            throw LilaSyntaxError("annotations must appear before 'mutating' (e.g. '@allow(...) mutating fn ...')", at: input)
        }
        if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "take" {
            throw LilaSyntaxError("'mutating' and 'take' cannot be combined on a method", at: input)
        }
        if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "operator" {
            throw LilaSyntaxError("'operator' cannot be marked 'mutating'", at: input)
        }
        if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "deinit" {
            throw LilaSyntaxError("'deinit' cannot be marked 'mutating'", at: input)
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
        if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "deinit" {
            throw LilaSyntaxError("'deinit' cannot be marked 'take'", at: input)
        }
        try Keyword("fn").parse(&input)
    } else {
        input = kwProbe
    }
    try Spaces().parse(&input)
    let memberPos = input
    if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "deinit" {
        throw LilaSyntaxError("'deinit' cannot be declared with 'fn'; write 'deinit { ... }'", at: memberPos)
    }
    if let (nextWord, restAfterInit) = LilaLexicon.peekWord(input), nextWord == "init" {
        if explicitVisibility == .isolated {
            throw LilaSyntaxError("'isolated' cannot be used on 'init'", at: visPos)
        }
        if isMutating {
            throw LilaSyntaxError("'init' cannot be marked 'mutating'", at: memberPos)
        }
        if isConsuming {
            throw LilaSyntaxError("'init' cannot be marked 'take'", at: memberPos)
        }
        guard !hasExistingInitializer else {
            throw LilaSyntaxError("duplicate 'init' in object '\(ownerName)'", at: memberPos, end: restAfterInit.startIndex)
        }
        recorder?.recordDeclarationName(
            kind: "init",
            name: "init",
            from: memberPos.startIndex,
            to: restAfterInit.startIndex
        )
        input = restAfterInit
        var genericProbe = input
        try Spaces().parse(&genericProbe)
        if genericProbe.first == "<" {
            throw LilaSyntaxError("'init' cannot declare generic type parameters", at: genericProbe)
        }
        let params = try ParamListParser().parse(&input)
        recorder?.recordDeclarationHeader(
            kind: "init",
            name: "init",
            from: headerStart,
            to: input.startIndex,
            childrenFrom: headerMark
        )
        var retProbe = input
        try Spaces().parse(&retProbe)
        if retProbe.hasPrefix("->") {
            throw LilaSyntaxError("'init' cannot specify a return type", at: retProbe)
        }
        let body = try BlockParser().parse(&input)
        let whereDecls = try parseOptionalWhereClause(&input)
        return .initializer(LilaObjectInit(
            annotations: annotations,
            visibility: explicitVisibility ?? .public,
            params: params,
            body: body,
            whereDecls: whereDecls,
            docComment: docComment
        ))
    }
    let methodNameStart = input.startIndex
    let methodName = try Name(role: "method name").parse(&input)
    recorder?.recordDeclarationName(
        kind: "method",
        name: methodName,
        from: methodNameStart,
        to: input.startIndex
    )
    guard !seenMembers.contains(methodName) else {
        throw LilaSyntaxError("duplicate member name '\(methodName)' in object '\(ownerName)'", at: memberPos, end: input.startIndex)
    }
    seenMembers.insert(methodName)
    let methodVis = explicitVisibility ?? ((isIsolated || isSynchronized) ? .isolated : .private)
    let methodTypeParams = try parseOptionalGenericParams(&input, allowComptime: true, allowConstraints: true)
    let params = try ParamListParser().parse(&input)
    let (returnType, hasExplicitReturnType) = try parseOptionalReturnTypeWithFlag(&input)
    recorder?.recordDeclarationHeader(
        kind: "method",
        name: methodName,
        from: headerStart,
        to: input.startIndex,
        childrenFrom: headerMark
    )
    let (body, isSingleExprBody) = try parseFunctionBodyWithFlag(&input, hasExplicitReturnType: hasExplicitReturnType)
    let whereDecls = try parseOptionalWhereClause(&input)
    return .method(LilaObjectMethod(
        annotations: annotations,
        visibility: methodVis,
        receiverKind: MethodReceiverKind.from(isMutating: isMutating, isConsuming: isConsuming),
        name: methodName,
        params: params,
        returnType: returnType,
        isSingleExprBody: isSingleExprBody,
        body: body,
        whereDecls: whereDecls,
        docComment: docComment,
        typeParams: methodTypeParams
    ))
}

private func parseObjectDeinitMember(
    keywordProbe kwProbe: Substring,
    ownerName: String,
    annotations: LilaAnnotations,
    explicitVisibility: LilaVisibility?,
    visibilityPosition visPos: Substring,
    hasExistingDeinit: Bool,
    input: inout Substring
) throws -> LilaObjectDeinit {
    if explicitVisibility != nil {
        throw LilaSyntaxError("'deinit' cannot have a visibility modifier ('public', 'private', or 'isolated')", at: visPos)
    }
    if annotations.isPure {
        throw LilaSyntaxError("'deinit' cannot be marked '@effects(Pure)'", at: input)
    }
    if annotations.isForbidSideEffects {
        throw LilaSyntaxError(forbidSideEffectsPlacementMessage, at: input)
    }
    guard !hasExistingDeinit else {
        throw LilaSyntaxError("duplicate 'deinit' block in object '\(ownerName)'", at: input)
    }
    input = kwProbe
    try Spaces().parse(&input)
    if input.first == "<" {
        throw LilaSyntaxError("'deinit' cannot declare generic type parameters", at: input)
    }
    if input.first == "(" {
        throw LilaSyntaxError("'deinit' takes no parameters", at: input)
    }
    if input.hasPrefix("->") {
        throw LilaSyntaxError("'deinit' cannot specify a return type", at: input)
    }
    let body = try BlockParser().parse(&input)
    let whereDecls = try parseOptionalWhereClause(&input)
    return LilaObjectDeinit(annotations: annotations, body: body, whereDecls: whereDecls)
}

/// `[public|private] [synchronized | isolated | local] object Name [<T, ...>] [implements ...] { members }`
private struct ObjectDeclarationParser: Parser {
    var visibility: LilaVisibility = .private
    var annotations = LilaAnnotations.empty
    var isSynchronized: Bool = false
    var isIsolated: Bool = false
    var isLocal: Bool = false

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try parseObject(&input)
    }

    private func parseObject(_ input: inout Substring) throws -> LilaStmt {
        let declStart = input.startIndex
        let recorder = ParserSyntaxRecording.current
        let declMark = recorder?.mark() ?? 0
        try Spaces().parse(&input)
        try Keyword("object").parse(&input)
        try Spaces().parse(&input)
        let nameStart = input.startIndex
        let name = try Name(role: "object name", disallowContextualTypeKeywords: true).parse(&input)
        recorder?.recordDeclarationName(kind: "object", name: name, from: nameStart, to: input.startIndex)
        let typeParams = try parseOptionalGenericParams(&input)
        let conformances = try parseOptionalConformances(&input)
        recorder?.recordDeclarationHeader(
            kind: "object",
            name: name,
            from: declStart,
            to: input.startIndex,
            childrenFrom: declMark
        )

        try BlockOpen().parse(&input)

        var associatedTypes: [LilaAssociatedTypeBinding] = []
        var fields: [LilaObjectField] = []
        var initializer: LilaObjectInit? = nil
        var deinitDecl: LilaObjectDeinit? = nil
        var methods: [LilaObjectMethod] = []
        var operators: [LilaOperatorDecl] = []
        var seenMembers = Set<String>()
        var seenAssocTypes = Set<String>()
        var seenOperators = Set<ParserOperatorKey>()

        let firstSep = LilaLexicon.scanStatementSeparatorsCapturingDoc(&input, allowSameLineDoc: true)
        if let errPos = firstSep.errorPos {
            throw LilaSyntaxError("unterminated block comment", at: input[errPos...])
        }
        var pendingDoc = firstSep.docComment
        while !isAtBlockClose(input) {
            try Spaces().parse(&input)
            var memberAnnotations = LilaAnnotations.empty
            var memberDoc = pendingDoc
            if input.first == "@" {
                let parsedAnn = try AnnotationListParser(allowNewlinesBetween: true).parseWithDoc(&input)
                memberAnnotations = parsedAnn.annotations
                if let trailingDoc = parsedAnn.docComment {
                    memberDoc = trailingDoc
                }
                try Spaces().parse(&input)
            }

            var explicitVisibility: LilaVisibility? = nil
            var visPos = input
            if let (firstWord, rest) = LilaLexicon.peekWord(input),
               firstWord == "public" || firstWord == "private" || firstWord == "fileprivate" || firstWord == "isolated" {
                visPos = input
                switch firstWord {
                case "public": explicitVisibility = .public
                case "private": explicitVisibility = .private
                case "fileprivate":
                    throw LilaSyntaxError("'fileprivate' can only be used on module-level declarations, not object members", at: input)
                case "isolated": explicitVisibility = .isolated
                default: break
                }
                input = rest
                try Spaces().parse(&input)
                if input.first == "@" {
                    throw LilaSyntaxError("annotations must appear before '\(firstWord)' (e.g. '@allow(...) \(firstWord) ...')", at: input)
                }
            }

            var isStaticMember = false
            if let (word, rest) = LilaLexicon.peekWord(input), word == "static" {
                if explicitVisibility == .isolated {
                    throw LilaSyntaxError("'static' cannot be combined with 'isolated'", at: input)
                }
                isStaticMember = true
                input = rest
                try Spaces().parse(&input)
            }
            if isStaticMember {
                let staticPos = input
                guard let (staticKind, _) = LilaLexicon.peekWord(input) else {
                    throw LilaSyntaxError("expected 'let' or 'fn' after 'static'", at: input)
                }
                switch staticKind {
                case "let":
                    methods.append(try parseStaticObjectConstant(
                        ownerName: name,
                        annotations: memberAnnotations,
                        explicitVisibility: explicitVisibility,
                        seenMembers: &seenMembers,
                        docComment: memberDoc,
                        input: &input
                    ))
                case "fn":
                    methods.append(try parseStaticObjectFunction(
                        ownerName: name,
                        annotations: memberAnnotations,
                        explicitVisibility: explicitVisibility,
                        seenMembers: &seenMembers,
                        docComment: memberDoc,
                        input: &input
                    ))
                default:
                    throw LilaSyntaxError("'static' supports only 'let' and 'fn', found '\(staticKind)'", at: staticPos)
                }
                pendingDoc = LilaLexicon.scanStatementSeparatorsCapturingDoc(&input, allowSameLineDoc: true).docComment
                continue
            }

            guard let memberFirst = input.first, LilaLexicon.isIdentifierStart(memberFirst) else {
                throw LilaSyntaxError(
                    "expected member declaration ('let', 'var', 'fn', 'mutating fn', 'operator', or 'type')",
                    at: input
                )
            }
            var kwProbe = input
            let kw = try Word().parse(&kwProbe)

            switch kw {
            case "public", "private", "isolated":
                throw LilaSyntaxError(
                    "'isolated', 'private', and 'public' are mutually exclusive visibility modifiers",
                    at: input
                )

            case "type":
                associatedTypes.append(try parseAssociatedTypeBindingMember(
                    ownerKind: "object",
                    ownerName: name,
                    keywordProbe: kwProbe,
                    annotations: memberAnnotations,
                    explicitVisibility: explicitVisibility,
                    seenAssocTypes: &seenAssocTypes,
                    input: &input
                ))

            case "let", "var":
                fields.append(try parseObjectFieldMember(
                    isMutable: kw == "var",
                    keywordProbe: kwProbe,
                    ownerName: name,
                    annotations: memberAnnotations,
                    explicitVisibility: explicitVisibility,
                    fieldIndex: fields.count,
                    seenMembers: &seenMembers,
                    docComment: memberDoc,
                    input: &input
                ))

            case "mutating", "take", "fn":
                switch try parseObjectCallableMember(
                    keyword: kw,
                    keywordProbe: kwProbe,
                    ownerName: name,
                    annotations: memberAnnotations,
                    explicitVisibility: explicitVisibility,
                    visibilityPosition: visPos,
                    isIsolated: isIsolated,
                    isSynchronized: isSynchronized,
                    hasExistingInitializer: initializer != nil,
                    seenMembers: &seenMembers,
                    docComment: memberDoc,
                    input: &input
                ) {
                case .initializer(let initDecl):
                    initializer = initDecl
                case .method(let method):
                    methods.append(method)
                }

            case "deinit":
                deinitDecl = try parseObjectDeinitMember(
                    keywordProbe: kwProbe,
                    ownerName: name,
                    annotations: memberAnnotations,
                    explicitVisibility: explicitVisibility,
                    visibilityPosition: visPos,
                    hasExistingDeinit: deinitDecl != nil,
                    input: &input
                )

            case "operator":
                if explicitVisibility == .isolated {
                    throw LilaSyntaxError("'isolated' cannot be used on 'operator' declarations", at: visPos)
                }
                operators.append(try parseOperatorDeclarationMember(
                    ownerKind: "object",
                    ownerName: name,
                    keywordProbe: kwProbe,
                    annotations: memberAnnotations,
                    explicitVisibility: explicitVisibility,
                    seenOperators: &seenOperators,
                    docComment: memberDoc,
                    input: &input
                ))

            default:
                throw LilaSyntaxError(
                    "expected member declaration ('let', 'var', 'fn', 'mutating fn', 'take fn', 'operator', or 'type'), found '\(kw)'",
                    at: input
                )
            }

            let sep = LilaLexicon.scanStatementSeparatorsCapturingDoc(&input, allowSameLineDoc: false)
            if let errPos = sep.errorPos {
                throw LilaSyntaxError("unterminated block comment", at: input[errPos...])
            }
            if isAtBlockClose(input) { break }
            guard sep.count > 0 else {
                throw LilaSyntaxError("expected end of object member (newline or ';')", at: input)
            }
            pendingDoc = sep.docComment
        }

        try BlockClose().parse(&input)
        let whereDecls = try parseOptionalWhereClause(&input)
        return .objectDecl(
            visibility: visibility,
            annotations: annotations,
            isSynchronized: isSynchronized,
            isIsolated: isIsolated,
            isLocal: isLocal,
            name: name,
            typeParams: typeParams,
            conformances: conformances,
            associatedTypes: associatedTypes,
            fields: fields,
            initializer: initializer,
            deinitDecl: deinitDecl,
            methods: methods,
            operators: operators,
            whereDecls: whereDecls
        )
    }
}

/// `[public|private] newtype NewTypeName = ExistingType [implements ...]`
private struct NewtypeDeclarationParser: Parser {
    var visibility: LilaVisibility = .private

    func parse(_ input: inout Substring) throws -> LilaStmt {
        let declStart = input.startIndex
        let recorder = ParserSyntaxRecording.current
        let declMark = recorder?.mark() ?? 0
        try Spaces().parse(&input)
        try Keyword("newtype").parse(&input)
        try Spaces().parse(&input)
        let nameStart = input.startIndex
        let name = try Name(role: "newtype name", disallowContextualTypeKeywords: true).parse(&input)
        recorder?.recordDeclarationName(kind: "newtype", name: name, from: nameStart, to: input.startIndex)
        try Spaces().parse(&input)
        guard input.first == "=" && !input.hasPrefix("==") else {
            throw LilaSyntaxError("expected '=' in newtype declaration", at: input)
        }
        input = input.dropFirst()
        try Spaces().parse(&input)
        let typeStart = input.startIndex
        let typeMark = recorder?.mark() ?? 0
        let underlying = try TypeAnnotation().parse(&input)
        recorder?.recordTypeUse(
            underlying,
            label: "newtype",
            from: typeStart,
            to: input.startIndex,
            childrenFrom: typeMark
        )
        let conformances = try parseOptionalConformances(&input)
        recorder?.recordDeclarationHeader(
            kind: "newtype",
            name: name,
            from: declStart,
            to: input.startIndex,
            childrenFrom: declMark
        )

        return .newtypeDecl(visibility: visibility, name: name, underlyingType: underlying, conformances: conformances)
    }
}

/// `[public|private] alias AliasName = ExistingName | GenericType<...>`
private struct AliasDeclarationParser: Parser {
    var visibility: LilaVisibility = .private

    func parse(_ input: inout Substring) throws -> LilaStmt {
        let declStart = input.startIndex
        let recorder = ParserSyntaxRecording.current
        let declMark = recorder?.mark() ?? 0
        try Spaces().parse(&input)
        try Keyword("alias").parse(&input)
        try Spaces().parse(&input)
        let nameStart = input.startIndex
        let name = try Name(role: "alias name", disallowContextualTypeKeywords: true).parse(&input)
        recorder?.recordDeclarationName(kind: "alias", name: name, from: nameStart, to: input.startIndex)
        let aliasParams = try parseOptionalGenericParams(&input, allowComptime: true, allowConstraints: false)
        try Spaces().parse(&input)
        guard input.first == "=" && !input.hasPrefix("==") else {
            throw LilaSyntaxError("expected '=' in alias declaration", at: input)
        }
        input = input.dropFirst()
        try Spaces().parse(&input)
        if !aliasParams.isEmpty {
            let typeStart = input.startIndex
            let typeMark = recorder?.mark() ?? 0
            let target = try TypeAnnotation().parse(&input)
            recorder?.recordTypeUse(
                target,
                label: "alias",
                from: typeStart,
                to: input.startIndex,
                childrenFrom: typeMark
            )
            recorder?.recordDeclarationHeader(
                kind: "alias",
                name: name,
                from: declStart,
                to: input.startIndex,
                childrenFrom: declMark
            )
            return .genericAliasDecl(visibility: visibility, name: name, typeParams: aliasParams, targetType: target)
        }
        var typeProbe = input
        if input.first == "(" || input.first == "@" {
            let typeStart = input.startIndex
            let typeMark = recorder?.mark() ?? 0
            let fnType = try TypeAnnotation().parse(&input)
            recorder?.recordTypeUse(
                fnType,
                label: "alias",
                from: typeStart,
                to: input.startIndex,
                childrenFrom: typeMark
            )
            recorder?.recordDeclarationHeader(
                kind: "alias",
                name: name,
                from: declStart,
                to: input.startIndex,
                childrenFrom: declMark
            )
            return .aliasTypeDecl(visibility: visibility, name: name, targetType: fnType)
        }
        if let (firstWord, _) = LilaLexicon.peekWord(input),
           TypeAnnotation.pointerModifierWords.contains(String(firstWord)),
           LilaLexicon.matchContextualKeyword(
               String(firstWord),
               in: &input,
               advance: false,
               followedBy: { LilaLexicon.isIdentifierStart($0) || $0 == "(" || $0 == "@" }
           ) {
            let typeStart = input.startIndex
            let typeMark = recorder?.mark() ?? 0
            let ptrType = try TypeAnnotation().parse(&input)
            recorder?.recordTypeUse(
                ptrType,
                label: "alias",
                from: typeStart,
                to: input.startIndex,
                childrenFrom: typeMark
            )
            recorder?.recordDeclarationHeader(
                kind: "alias",
                name: name,
                from: declStart,
                to: input.startIndex,
                childrenFrom: declMark
            )
            return .aliasTypeDecl(visibility: visibility, name: name, targetType: ptrType)
        }
        let targetStart = input.startIndex
        let target = try Name(role: "alias target").parse(&input)
        var afterTarget = input
        try Spaces(includesLineBreaks: false).parse(&afterTarget)
        if afterTarget.first == "<" {
            let typeStart = input.startIndex
            let typeMark = recorder?.mark() ?? 0
            let fullType = try TypeAnnotation().parse(&typeProbe)
            input = typeProbe
            recorder?.recordTypeUse(
                fullType,
                label: "alias",
                from: typeStart,
                to: input.startIndex,
                childrenFrom: typeMark
            )
            recorder?.recordDeclarationHeader(
                kind: "alias",
                name: name,
                from: declStart,
                to: input.startIndex,
                childrenFrom: declMark
            )
            return .aliasTypeDecl(visibility: visibility, name: name, targetType: fullType)
        }
        if afterTarget.first == "." && !afterTarget.hasPrefix("..") {
            var pathProbe = afterTarget
            var segments = [target]
            while pathProbe.first == "." && !pathProbe.hasPrefix("..") {
                pathProbe = pathProbe.dropFirst()
                try Spaces(includesLineBreaks: false).parse(&pathProbe)
                segments.append(try Name(role: "alias target").parse(&pathProbe))
                try Spaces(includesLineBreaks: false).parse(&pathProbe)
            }
            if pathProbe.first == "<" {
                let typeStart = input.startIndex
                let typeMark = recorder?.mark() ?? 0
                let fullType = try TypeAnnotation().parse(&typeProbe)
                input = typeProbe
                recorder?.recordTypeUse(
                    fullType,
                    label: "alias",
                    from: typeStart,
                    to: input.startIndex,
                    childrenFrom: typeMark
                )
                recorder?.recordDeclarationHeader(
                    kind: "alias",
                    name: name,
                    from: declStart,
                    to: input.startIndex,
                    childrenFrom: declMark
                )
                return .aliasTypeDecl(visibility: visibility, name: name, targetType: fullType)
            }
            input = pathProbe
            let joined = segments.joined(separator: ".")
            recorder?.recordAliasTarget(joined, from: targetStart, to: input.startIndex)
            recorder?.recordDeclarationHeader(
                kind: "alias",
                name: name,
                from: declStart,
                to: input.startIndex,
                childrenFrom: declMark
            )
            return .aliasDecl(visibility: visibility, name: name, target: joined)
        }
        recorder?.recordAliasTarget(target, from: targetStart, to: input.startIndex)
        recorder?.recordDeclarationHeader(
            kind: "alias",
            name: name,
            from: declStart,
            to: input.startIndex,
            childrenFrom: declMark
        )
        return .aliasDecl(visibility: visibility, name: name, target: target)
    }
}

/// `[public|private] [sealed] typespec Name [<T, ...>] [for TypeA, TypeB] [= TypespecExpr]`
private struct TypespecDeclarationParser: Parser {
    var visibility: LilaVisibility = .private
    var isSealed = false

    func parse(_ input: inout Substring) throws -> LilaStmt {
        let declStart = input.startIndex
        let recorder = ParserSyntaxRecording.current
        let declMark = recorder?.mark() ?? 0
        try Spaces().parse(&input)
        try Keyword("typespec").parse(&input)
        try Spaces().parse(&input)
        let nameStart = input.startIndex
        let name = try Name(role: "typespec name", disallowContextualTypeKeywords: true).parse(&input)
        recorder?.recordDeclarationName(kind: "typespec", name: name, from: nameStart, to: input.startIndex)

        let typeParams = try parseOptionalGenericParams(&input, allowComptime: false)

        var permittedTypes: [String]? = nil
        var forProbe = input
        try Spaces(includesLineBreaks: false).parse(&forProbe)
        let forPos = forProbe
        if let (forWord, restAfterFor) = LilaLexicon.peekWord(forProbe), forWord == "for" {
            forProbe = restAfterFor
            guard isSealed else {
                throw LilaSyntaxError("'for' permitted-type list can only be used on a 'sealed typespec'", at: forPos)
            }
            var allowed: [String] = []
            var seen = Set<String>()
            while true {
                try Spaces(includesLineBreaks: false).parse(&forProbe)
                let pos = forProbe
                let tName = try parseDottedModulePath(&forProbe, role: "permitted type name").joined(separator: ".")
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

        recorder?.recordDeclarationHeader(
            kind: "typespec",
            name: name,
            from: declStart,
            to: input.startIndex,
            childrenFrom: declMark
        )
        return .typespecDecl(
            visibility: visibility,
            name: name,
            isSealed: isSealed,
            typeParams: typeParams,
            permittedTypes: permittedTypes,
            body: body
        )
    }
}

private struct UnionMemberDeclarations {
    var associatedTypes: [LilaAssociatedTypeBinding] = []
    var methods: [LilaObjectMethod] = []
    var operators: [LilaOperatorDecl] = []
}

private func parseUnionMethodMember(
    isConsuming: Bool,
    keywordProbe kwProbe: Substring,
    unionName: String,
    variantNames: Set<String>,
    annotations: LilaAnnotations,
    explicitVisibility: LilaVisibility?,
    seenMembers: inout Set<String>,
    docComment: String?,
    input: inout Substring
) throws -> LilaObjectMethod {
    if annotations.isForbidSideEffects {
        throw LilaSyntaxError(forbidSideEffectsPlacementMessage, at: input)
    }
    input = kwProbe
    if isConsuming {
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
        if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "deinit" {
            throw LilaSyntaxError("'deinit' cannot be marked 'take'", at: input)
        }
        try Keyword("fn").parse(&input)
    }
    try Spaces().parse(&input)
    let memberPos = input
    if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "init" {
        throw LilaSyntaxError("'init' is not supported on unions; construct variants directly", at: memberPos)
    }
    if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "deinit" {
        throw LilaSyntaxError("'deinit' is not supported on unions", at: memberPos)
    }
    let methodNameStart = input.startIndex
    let methodName = try Name(role: "method name").parse(&input)
    ParserSyntaxRecording.current?.recordDeclarationName(
        kind: "method",
        name: methodName,
        from: methodNameStart,
        to: input.startIndex
    )
    guard !variantNames.contains(methodName) else {
        throw LilaSyntaxError("method '\(methodName)' in union '\(unionName)' conflicts with variant '\(methodName)'", at: memberPos)
    }
    guard !seenMembers.contains(methodName) else {
        throw LilaSyntaxError("duplicate member name '\(methodName)' in union '\(unionName)'", at: memberPos, end: input.startIndex)
    }
    seenMembers.insert(methodName)
    let methodTypeParams = try parseOptionalGenericParams(&input, allowComptime: true, allowConstraints: true)
    let params = try ParamListParser().parse(&input)
    let (returnType, hasExplicitReturnType) = try parseOptionalReturnTypeWithFlag(&input)
    let (body, isSingleExprBody) = try parseFunctionBodyWithFlag(&input, hasExplicitReturnType: hasExplicitReturnType)
    let whereDecls = try parseOptionalWhereClause(&input)
    return LilaObjectMethod(
        annotations: annotations,
        visibility: explicitVisibility ?? .private,
        receiverKind: isConsuming ? .consuming : .readOnly,
        name: methodName,
        params: params,
        returnType: returnType,
        isSingleExprBody: isSingleExprBody,
        body: body,
        whereDecls: whereDecls,
        docComment: docComment,
        typeParams: methodTypeParams
    )
}

/// `[public|private] union Name [<T, ...>] [implements ...] = [|] Variant1(...) | Variant2 [{ ... }]`
private struct UnionDeclarationParser: Parser {
    var visibility: LilaVisibility = .private
    var annotations: LilaAnnotations = .empty
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try parseUnion(&input)
    }

    private func parseUnion(_ input: inout Substring) throws -> LilaStmt {
        let declStart = input.startIndex
        let recorder = ParserSyntaxRecording.current
        let declMark = recorder?.mark() ?? 0
        try Spaces().parse(&input)
        try Keyword("union").parse(&input)
        try Spaces().parse(&input)
        let nameStart = input.startIndex
        let name = try Name(role: "union name", disallowContextualTypeKeywords: true).parse(&input)
        recorder?.recordDeclarationName(kind: "union", name: name, from: nameStart, to: input.startIndex)
        let typeParams = try parseOptionalGenericParams(&input)
        let conformances = try parseOptionalConformances(&input)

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
        recorder?.recordDeclarationHeader(
            kind: "union",
            name: name,
            from: declStart,
            to: input.startIndex,
            childrenFrom: declMark
        )

        var variants: [LilaUnionVariant] = []
        var seenVariants = Set<String>()
        while true {
            let variantPos = input
            let variantStart = input.startIndex
            let variantName = try Name(role: "variant name").parse(&input)
            recorder?.recordDeclarationName(
                kind: "variant",
                name: variantName,
                from: variantStart,
                to: input.startIndex
            )
            guard !seenVariants.contains(variantName) else {
                throw LilaSyntaxError("duplicate variant '\(variantName)' in union '\(name)'", at: variantPos, end: input.startIndex)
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

        var members = UnionMemberDeclarations()
        var blockProbe = input
        try Spaces(includesLineBreaks: true).parse(&blockProbe)
        if blockProbe.first == LilaLexicon.blockOpen {
            input = blockProbe
            members = try parseUnionMembers(
                unionName: name,
                variantNames: seenVariants,
                input: &input
            )
        }

        return .unionDecl(
            visibility: visibility,
            annotations: annotations,
            name: name,
            typeParams: typeParams,
            conformances: conformances,
            variants: variants,
            associatedTypes: members.associatedTypes,
            methods: members.methods,
            operators: members.operators
        )
    }

    private func parseUnionMembers(
        unionName: String,
        variantNames: Set<String>,
        input: inout Substring
    ) throws -> UnionMemberDeclarations {
        try BlockOpen().parse(&input)

        var associatedTypes: [LilaAssociatedTypeBinding] = []
        var methods: [LilaObjectMethod] = []
        var operators: [LilaOperatorDecl] = []
        var seenMembers = Set<String>()
        var seenAssocTypes = Set<String>()
        var seenOperators = Set<ParserOperatorKey>()

        let firstSep = LilaLexicon.scanStatementSeparatorsCapturingDoc(&input, allowSameLineDoc: true)
        if let errPos = firstSep.errorPos {
            throw LilaSyntaxError("unterminated block comment", at: input[errPos...])
        }
        var pendingDoc = firstSep.docComment
        while !isAtBlockClose(input) {
            try Spaces().parse(&input)
            var memberAnnotations = LilaAnnotations.empty
            var memberDoc = pendingDoc
            if input.first == "@" {
                let parsedAnn = try AnnotationListParser(allowNewlinesBetween: true).parseWithDoc(&input)
                memberAnnotations = parsedAnn.annotations
                if let trailingDoc = parsedAnn.docComment {
                    memberDoc = trailingDoc
                }
                try Spaces().parse(&input)
            }

            var explicitVisibility: LilaVisibility? = nil
            var visPos = input
            if let (firstWord, rest) = LilaLexicon.peekWord(input),
               firstWord == "public" || firstWord == "private" || firstWord == "fileprivate" || firstWord == "isolated" {
                visPos = input
                switch firstWord {
                case "public": explicitVisibility = .public
                case "private": explicitVisibility = .private
                case "fileprivate":
                    throw LilaSyntaxError("'fileprivate' can only be used on module-level declarations, not union members", at: input)
                case "isolated":
                    throw LilaSyntaxError("'isolated' is not supported on union members", at: input)
                default: break
                }
                input = rest
                try Spaces().parse(&input)
                if input.first == "@" {
                    throw LilaSyntaxError("annotations must appear before '\(firstWord)' (e.g. '@allow(...) \(firstWord) ...')", at: input)
                }
            }

            if let (word, rest) = LilaLexicon.peekWord(input), word == "static" {
                input = rest
                try Spaces().parse(&input)
                guard let (staticKind, _) = LilaLexicon.peekWord(input) else {
                    throw LilaSyntaxError("expected 'let' or 'fn' after 'static'", at: input)
                }
                switch staticKind {
                case "let":
                    methods.append(try parseStaticObjectConstant(
                        ownerName: unionName,
                        annotations: memberAnnotations,
                        explicitVisibility: explicitVisibility,
                        seenMembers: &seenMembers,
                        docComment: memberDoc,
                        input: &input
                    ))
                case "fn":
                    let method = try parseStaticObjectFunction(
                        ownerName: unionName,
                        annotations: memberAnnotations,
                        explicitVisibility: explicitVisibility,
                        seenMembers: &seenMembers,
                        docComment: memberDoc,
                        input: &input
                    )
                    guard !variantNames.contains(method.name) else {
                        throw LilaSyntaxError("static member '\(method.name)' conflicts with union variant", at: input)
                    }
                    methods.append(method)
                default:
                    throw LilaSyntaxError("'static' supports only 'let' and 'fn', found '\(staticKind)'", at: input)
                }
                pendingDoc = LilaLexicon.scanStatementSeparatorsCapturingDoc(&input, allowSameLineDoc: true).docComment
                continue
            }

            guard let memberFirst = input.first, LilaLexicon.isIdentifierStart(memberFirst) else {
                throw LilaSyntaxError(
                    "expected union member declaration ('fn', 'operator', or 'type')",
                    at: input
                )
            }
            var kwProbe = input
            let kw = try Word().parse(&kwProbe)

            switch kw {
            case "public", "private", "isolated":
                throw LilaSyntaxError(
                    "'isolated', 'private', and 'public' are mutually exclusive visibility modifiers",
                    at: input
                )

            case "type":
                associatedTypes.append(try parseAssociatedTypeBindingMember(
                    ownerKind: "union",
                    ownerName: unionName,
                    keywordProbe: kwProbe,
                    annotations: memberAnnotations,
                    explicitVisibility: explicitVisibility,
                    seenAssocTypes: &seenAssocTypes,
                    input: &input
                ))

            case "let", "var":
                throw LilaSyntaxError("stored fields are not supported on unions; attach fields to variants instead", at: visPos)

            case "mutating":
                throw LilaSyntaxError("mutating methods are not supported on unions; union methods are read-only", at: input)

            case "deinit":
                throw LilaSyntaxError("'deinit' is not supported on unions", at: input)

            case "take", "fn":
                methods.append(try parseUnionMethodMember(
                    isConsuming: kw == "take",
                    keywordProbe: kwProbe,
                    unionName: unionName,
                    variantNames: variantNames,
                    annotations: memberAnnotations,
                    explicitVisibility: explicitVisibility,
                    seenMembers: &seenMembers,
                    docComment: memberDoc,
                    input: &input
                ))

            case "operator":
                operators.append(try parseOperatorDeclarationMember(
                    ownerKind: "union",
                    ownerName: unionName,
                    keywordProbe: kwProbe,
                    annotations: memberAnnotations,
                    explicitVisibility: explicitVisibility,
                    seenOperators: &seenOperators,
                    docComment: memberDoc,
                    input: &input
                ))

            default:
                throw LilaSyntaxError(
                    "expected union member declaration ('fn', 'operator', or 'type'), found '\(kw)'",
                    at: input
                )
            }

            let sep = LilaLexicon.scanStatementSeparatorsCapturingDoc(&input, allowSameLineDoc: false)
            if let errPos = sep.errorPos {
                throw LilaSyntaxError("unterminated block comment", at: input[errPos...])
            }
            if isAtBlockClose(input) { break }
            guard sep.count > 0 else {
                throw LilaSyntaxError("expected end of union member (newline or ';')", at: input)
            }
            pendingDoc = sep.docComment
        }

        try BlockClose().parse(&input)
        return UnionMemberDeclarations(
            associatedTypes: associatedTypes,
            methods: methods,
            operators: operators
        )
    }

    private func parseVariantFields(_ input: inout Substring) throws -> [LilaStructField] {
        var seenFields = Set<String>()
        let recorder = ParserSyntaxRecording.current
        var fieldIndex = 0
        return try parseDelimitedList(
            &input,
            open: "(",
            close: ")",
            allowEmpty: true,
            allowTrailingComma: true,
            missingSeparatorError: "expected ',' or ')' in variant field list"
        ) { cursor in
            let fieldPos = cursor
            let fieldStart = cursor.startIndex
            let fieldMark = recorder?.mark() ?? 0
            let fieldNameStart = cursor.startIndex
            let fieldName = try Name(role: "field name").parse(&cursor)
            recorder?.recordFieldName(fieldName, from: fieldNameStart, to: cursor.startIndex)
            guard !seenFields.contains(fieldName) else {
                throw LilaSyntaxError("duplicate field name '\(fieldName)'", at: fieldPos, end: cursor.startIndex)
            }
            seenFields.insert(fieldName)
            try Spaces(includesLineBreaks: true).parse(&cursor)
            try Symbol(":").parse(&cursor)
            try Spaces(includesLineBreaks: true).parse(&cursor)
            let fieldType = try TypeAnnotation().parse(&cursor)
            recorder?.recordField(
                index: fieldIndex,
                name: fieldName,
                from: fieldStart,
                to: cursor.startIndex,
                childrenFrom: fieldMark
            )
            fieldIndex += 1
            return LilaStructField(name: fieldName, type: fieldType)
        }
    }
}

/// Parses a match arm pattern: `_`, `true`, `false`, int/string literals, `Name`, `Variant(p1, p2)`, or `[Mod.]Union.Variant(p1, p2)`.
private struct PatternParser: Parser {
    var multiline = false
    var allowVarBinding = false

    func parse(_ input: inout Substring) throws -> LilaPattern {
        try Spaces(includesLineBreaks: multiline).parse(&input)
        guard let first = input.first else {
            throw LilaSyntaxError("expected pattern", at: input)
        }
        if first == "@" {
            throw LilaSyntaxError("annotations (including '@allow(...)') are not allowed on patterns; place '@allow(...)' on the 'match' statement or arm body", at: input)
        }
        if first == "(" {
            return try parseTuplePattern(&input)
        }
        if first == "\"" {
            return .stringLiteral(try StringLiteral().parse(&input))
        }
        if let (word, afterWord) = LilaLexicon.peekWord(input),
           word == "fmt", afterWord.first == "\"" {
            throw LilaSyntaxError(
                "fmt\"...\" interpolated strings are not allowed in match patterns; use a plain \"...\" string literal",
                at: input
            )
        }
        if first == "-" || LilaLexicon.isDigit(first) {
            let start = input
            let expr = try NumericLiteral().parse(&input)
            guard case .intLiteral(let raw) = expr else {
                throw LilaSyntaxError("floating-point literals are not supported in patterns", at: start)
            }
            guard let val = LilaNumericLiteralParser.parseSigned(raw, as: Int64.self) else {
                throw LilaSyntaxError("integer literal '\(raw)' is out of range for pattern matching", at: start)
            }
            return .intLiteral(val)
        }
        guard LilaLexicon.isIdentifierStart(first) else {
            throw LilaSyntaxError("expected pattern", at: input)
        }
        var wordProbe = input
        let rawWord = try Word().parse(&wordProbe)
        if rawWord == "var" {
            guard allowVarBinding else {
                throw LilaSyntaxError("'var' pattern binding is only allowed inside a union variant subpattern", at: input)
            }
            input = wordProbe
            try Spaces(includesLineBreaks: multiline).parse(&input)
            let namePos = input
            if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "_" {
                throw LilaSyntaxError("'var' pattern prefix requires a binding identifier, not '_'", at: namePos)
            }
            let boundName = try Name(role: "mutable pattern binding").parse(&input)
            var afterProbe = input
            try Spaces(includesLineBreaks: false).parse(&afterProbe)
            if afterProbe.first == "(" || (afterProbe.first == "." && !afterProbe.hasPrefix("..")) {
                throw LilaSyntaxError("'var' pattern prefix can only be applied to a binding identifier, not a nested variant", at: namePos)
            }
            return .mutableBinding(boundName)
        }
        if rawWord == "_" {
            input = wordProbe
            return .wildcard
        }
        if rawWord == "true" {
            input = wordProbe
            return .boolLiteral(true)
        }
        if rawWord == "false" {
            input = wordProbe
            return .boolLiteral(false)
        }

        var segments = [try Name(role: "pattern").parse(&input)]
        var probe = input
        try Spaces(includesLineBreaks: false).parse(&probe)

        while probe.first == "." && !probe.hasPrefix("..") {
            probe = probe.dropFirst()
            try Spaces(includesLineBreaks: false).parse(&probe)
            let seg = try Name(role: "variant name").parse(&probe)
            segments.append(seg)
            input = probe
            try Spaces(includesLineBreaks: false).parse(&probe)
        }

        if segments.count >= 2 {
            let typeName = segments.dropLast().joined(separator: ".")
            let variantName = segments.last!
            var subpatterns: [LilaPattern] = []
            if probe.first == "(" {
                subpatterns = try parseSubpatterns(&probe)
                input = probe
            }
            return .variant(typeName: typeName, name: variantName, subpatterns: subpatterns)
        } else if probe.first == "(" {
            let subpatterns = try parseSubpatterns(&probe)
            input = probe
            return .variant(typeName: nil, name: segments[0], subpatterns: subpatterns)
        }

        return .identifier(segments[0])
    }

    private func parseTuplePattern(_ input: inout Substring) throws -> LilaPattern {
        let start = input
        input = input.dropFirst()
        try Spaces(includesLineBreaks: true).parse(&input)
        if input.first == ")" {
            input = input.dropFirst()
            throw LilaSyntaxError("0-tuples do not exist in LILA; '()' is not a valid pattern", at: start)
        }
        var patterns: [LilaPattern] = []
        while true {
            patterns.append(try PatternParser(multiline: true, allowVarBinding: true).parse(&input))
            try Spaces(includesLineBreaks: true).parse(&input)
            if input.first == "," {
                input = input.dropFirst()
                try Spaces(includesLineBreaks: true).parse(&input)
                if input.first == ")" {
                    input = input.dropFirst()
                    if patterns.count == 1 {
                        throw LilaSyntaxError(
                            "1-tuples do not exist in LILA; remove the trailing comma in the pattern",
                            at: start
                        )
                    }
                    return .tuple(patterns)
                }
                continue
            }
            if input.first == ")" {
                input = input.dropFirst()
                if patterns.count == 1 {
                    return patterns[0]
                }
                return .tuple(patterns)
            }
            throw LilaSyntaxError("expected ',' or ')' in tuple pattern", at: input)
        }
    }

    private func parseSubpatterns(_ input: inout Substring) throws -> [LilaPattern] {
        try parseDelimitedList(
            &input,
            open: "(",
            close: ")",
            allowEmpty: true,
            allowTrailingComma: true,
            missingSeparatorError: "expected ',' or ')' in pattern"
        ) { try PatternParser(multiline: true, allowVarBinding: true).parse(&$0) }
    }
}

private func parseOptionalMatchGuard(_ input: inout Substring) throws -> LilaExpr? {
    try Spaces().parse(&input)
    if let (word, afterIf) = LilaLexicon.peekWord(input), word == "if" {
        input = afterIf
        let guardExpr = try ExpressionParser(multiline: false).parse(&input)
        try Spaces().parse(&input)
        return guardExpr
    }
    return nil
}

private func consumeMatchArmSeparator(_ input: inout Substring) throws -> Bool {
    let separators = try StatementSeparators().parse(&input)
    var commaProbe = input
    try Spaces(includesLineBreaks: false).parse(&commaProbe)
    var consumedComma = false
    if commaProbe.first == "," {
        input = commaProbe.dropFirst()
        _ = try StatementSeparators().parse(&input)
        consumedComma = true
    }
    if isAtBlockClose(input) { return false }
    guard separators > 0 || consumedComma else {
        throw LilaSyntaxError("expected newline, ';', or ',' between match arms", at: input)
    }
    return true
}

/// `match expr { Pattern [if guard] => { stmt* } | stmt ... }`
private struct MatchStatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("match").parse(&input)
        let subject = try ExpressionParser().parse(&input)
        try BlockOpen().parse(&input)

        var arms: [LilaMatchArm] = []
        _ = try StatementSeparators().parse(&input)
        while !isAtBlockClose(input) {
            let pattern = try PatternParser(multiline: false).parse(&input)
            let guardExpr = try parseOptionalMatchGuard(&input)
            try Symbol("=>").parse(&input)
            try Spaces().parse(&input)
            let body: [LilaStmt]
            if input.first == LilaLexicon.blockOpen {
                body = try BlockParser().parse(&input)
            } else {
                body = [try StatementParser(allowStatementWhere: true).parse(&input)]
            }
            arms.append(LilaMatchArm(pattern: pattern, guardExpr: guardExpr, body: body))
            if try !consumeMatchArmSeparator(&input) { break }
        }

        try BlockClose().parse(&input)
        return .matchStmt(subject: subject, arms: arms)
    }
}

private func parseObjectModifierKeyword(
    _ keyword: String,
    visibility: LilaVisibility,
    annotations: LilaAnnotations,
    invalidTargetMessage: String,
    allowStruct: Bool = false,
    isSynchronized: Bool = false,
    isIsolated: Bool = false,
    isLocal: Bool = false,
    disallowedCombinations: [(String, String)] = [],
    input: inout Substring
) throws -> LilaStmt {
    try Spaces().parse(&input)
    try Keyword(keyword).parse(&input)
    try Spaces().parse(&input)
    if input.first == "@" {
        throw LilaSyntaxError("annotations must appear before '\(keyword)' (e.g. '@effects(Contained) \(keyword) object ...')", at: input)
    }
    guard let nextFirst = input.first, LilaLexicon.isIdentifierStart(nextFirst),
          let (nextWord, _) = LilaLexicon.peekWord(input) else {
        throw LilaSyntaxError(invalidTargetMessage, at: input)
    }
    if nextWord == "public" || nextWord == "private" || nextWord == "fileprivate" {
        throw LilaSyntaxError("'\(nextWord)' must appear before '\(keyword)' (e.g. '\(nextWord) \(keyword) object ...')", at: input)
    }
    for (forbidden, message) in disallowedCombinations where nextWord == forbidden {
        throw LilaSyntaxError(message, at: input)
    }
    switch nextWord {
    case "object":
        return try ObjectDeclarationParser(
            visibility: visibility,
            annotations: annotations,
            isSynchronized: isSynchronized,
            isIsolated: isIsolated,
            isLocal: isLocal
        ).parse(&input)
    case "struct" where allowStruct:
        if annotations.hasNonAllowAnnotations {
            throw LilaSyntaxError("annotations cannot be applied to 'struct' declarations", at: input)
        }
        return try StructDeclarationParser(visibility: visibility, isLocal: isLocal).parse(&input)
    default:
        throw LilaSyntaxError(invalidTargetMessage, at: input)
    }
}

private func parseAfterSynchronizedKeyword(
    visibility: LilaVisibility,
    annotations: LilaAnnotations,
    input: inout Substring
) throws -> LilaStmt {
    try parseObjectModifierKeyword(
        "synchronized",
        visibility: visibility,
        annotations: annotations,
        invalidTargetMessage: "'synchronized' can only modify 'object'",
        isSynchronized: true,
        disallowedCombinations: [
            ("isolated", "'synchronized' and 'isolated' cannot be combined on the same 'object' declaration"),
            ("local", "'synchronized' and 'local' cannot be combined on the same 'object' declaration"),
        ],
        input: &input
    )
}

private func parseAfterIsolatedKeyword(
    visibility: LilaVisibility,
    annotations: LilaAnnotations,
    input: inout Substring
) throws -> LilaStmt {
    try parseObjectModifierKeyword(
        "isolated",
        visibility: visibility,
        annotations: annotations,
        invalidTargetMessage: "'isolated' can only modify 'object'",
        isIsolated: true,
        disallowedCombinations: [
            ("synchronized", "'isolated' and 'synchronized' cannot be combined on the same 'object' declaration"),
            ("local", "'isolated' and 'local' cannot be combined on the same 'object' declaration"),
        ],
        input: &input
    )
}

private func parseAfterLocalKeyword(
    visibility: LilaVisibility,
    annotations: LilaAnnotations,
    input: inout Substring
) throws -> LilaStmt {
    try parseObjectModifierKeyword(
        "local",
        visibility: visibility,
        annotations: annotations,
        invalidTargetMessage: "'local' can only modify 'object' or 'struct' declarations",
        allowStruct: true,
        isLocal: true,
        disallowedCombinations: [
            ("synchronized", "'local' cannot be combined with 'synchronized' on the same declaration"),
            ("isolated", "'local' cannot be combined with 'isolated' on the same declaration"),
        ],
        input: &input
    )
}

private func isAnonymousClosureStart(afterFn: Substring) -> Bool {
    var probe = afterFn
    _ = LilaLexicon.skipSpacesNonThrowing(&probe, includesLineBreaks: true)
    return probe.first == "(" || probe.first == "["
}

private func isStatementWhereEligible(_ stmt: LilaStmt) -> Bool {
    switch stmt.unwrappingAllow.stmt {
    case .letDecl, .letDestructure, .varDecl, .assignment, .memberAssignment, .subscriptAssignment, .expr:
        return true
    case .returnStmt(let expr):
        return expr != nil
    case .strictnessDirective, .documented, .allowWarnings, .moduleHeader, .moduleDecl, .openDecl,
         .ifElse, .whileLoop, .forLoop, .forRangeLoop, .forEachLoop, .forEachPatternLoop,
         .breakStmt, .continueStmt, .funcDecl, .block, .structDecl, .unionDecl,
         .matchStmt, .objectDecl, .newtypeDecl, .aliasDecl, .aliasTypeDecl,
         .genericAliasDecl, .typespecDecl, .comptimeBlock, .comptimeIf, .comptimeMatch, .closureDecl, .stmtWithWhere:
        return false
    }
}

private func visibilityModifierValue(_ word: String) -> LilaVisibility? {
    switch word {
    case "public": return .public
    case "private": return .private
    case "fileprivate": return .fileprivate
    case "isolated": return .isolated
    default: return nil
    }
}

/// Consumes an optional `public`/`private`/`fileprivate` modifier (never `isolated`) plus trailing spaces.
private func parseOptionalDeclarationVisibility(_ input: inout Substring) throws -> LilaVisibility? {
    guard let (word, afterVis) = LilaLexicon.peekWord(input),
          let visibility = visibilityModifierValue(String(word)),
          visibility != .isolated else {
        return nil
    }
    input = afterVis
    try Spaces().parse(&input)
    return visibility
}

private func parseSealedTypespecDeclaration(
    visibility: LilaVisibility?,
    afterSealed probe: Substring,
    input: inout Substring
) throws -> LilaStmt {
    var targetProbe = probe
    try Spaces().parse(&targetProbe)
    guard let first = targetProbe.first, LilaLexicon.isIdentifierStart(first) else {
        throw LilaSyntaxError("'sealed' must precede 'typespec'", at: targetProbe)
    }
    var nextProbe = targetProbe
    let target = try Word().parse(&nextProbe)
    guard target == "typespec" else {
        throw LilaSyntaxError("'sealed' can only modify 'typespec'", at: targetProbe)
    }
    input = targetProbe
    return try TypespecDeclarationParser(visibility: visibility ?? .private, isSealed: true).parse(&input)
}

/// Statement dispatcher.
struct StatementParser: Parser {
    var allowStatementWhere: Bool = false
    /// Only the file-level `StatementList` may produce `.moduleHeader` or
    /// `.strictnessDirective`; all nested statement parsers reject them at the
    /// statement's own start span.
    var allowsTopLevelDirectives: Bool = false

    func parse(_ input: inout Substring) throws -> LilaStmt {
        var startProbe = input
        let skipped = LilaLexicon.skipSpacesNonThrowing(&startProbe)
        if !skipped {
            startProbe = input
        }
        let parsed = try parseCore(&input, afterSpaces: skipped ? startProbe : nil)
        let (_, _, unwrapped) = parsed.unwrappingDocAndAllow
        if !allowsTopLevelDirectives {
            switch unwrapped {
            case .moduleHeader(_, let path):
                throw LilaSyntaxError(misplacedBracelessModuleMessage(path), at: startProbe)
            case .strictnessDirective:
                throw LilaCompileError.strictnessNotAllowed(strictnessPlacementErrorMessage())
            default:
                break
            }
        }
        if allowStatementWhere && isStatementWhereEligible(parsed) {
            let whereDecls = try parseOptionalStatementWhereClause(&input)
            if !whereDecls.isEmpty {
                switch parsed {
                case .allowWarnings(let payload):
                    return .allowWarnings(AllowWarningsPayload(
                        allowedWarnings: payload.allowedWarnings,
                        stmt: .stmtWithWhere(stmt: payload.stmt, whereDecls: whereDecls)
                    ))
                default:
                    return .stmtWithWhere(stmt: parsed, whereDecls: whereDecls)
                }
            }
        }
        switch unwrapped {
        case .comptimeIf, .comptimeMatch:
            var whereProbe = input
            try Spaces(includesLineBreaks: true).parse(&whereProbe)
            if let (nextWord, _) = LilaLexicon.peekWord(whereProbe), nextWord == "where" {
                let kind = (unwrapped.isComptimeIf) ? "comptime if" : "comptime match"
                throw LilaSyntaxError(
                    "'where' cannot be attached directly to '\(kind)'; attach 'where' to the enclosing declaration or to a statement inside a branch",
                    at: whereProbe
                )
            }
        default:
            break
        }
        return parsed
    }

    private func parseCore(_ input: inout Substring, afterSpaces preSkipped: Substring?) throws -> LilaStmt {
        let probe: Substring
        if let preSkipped {
            probe = preSkipped
        } else {
            var skippedProbe = input
            try Spaces().parse(&skippedProbe)
            probe = skippedProbe
        }
        guard let first = probe.first else {
            throw LilaSyntaxError("expected statement, found end of input", at: probe)
        }

        if first == LilaLexicon.blockOpen {
            input = probe
            return .block(try BlockParser().parse(&input))
        }

        if first == "@" {
            if let stmt = try parseAtPrefixedStatement(&input, afterSpaces: probe) {
                return stmt
            }
        } else if LilaLexicon.isIdentifierStart(first) {
            if let stmt = try parseIdentifierStatement(&input, afterSpaces: probe) {
                return stmt
            }
        }

        return try parseExpressionOrAssignment(&input, statementStart: probe)
    }

    private func parseAtPrefixedStatement(_ input: inout Substring, afterSpaces probe: Substring) throws -> LilaStmt? {
        if LilaLexicon.peekWord(probe.dropFirst())?.word == "strictness" {
            return try parseStrictnessDirectiveStatement(&input, afterSpaces: probe)
        }
        return try parseAnnotatedDeclarationStatement(&input, afterSpaces: probe)
    }

    private func parseStrictnessDirectiveStatement(_ input: inout Substring, afterSpaces probe: Substring) throws -> LilaStmt {
        var strictnessCursor = probe
        let level = try parseStrictnessAnnotation(&strictnessCursor)
        var sameLineProbe = strictnessCursor
        try Spaces(includesLineBreaks: false).parse(&sameLineProbe)
        if sameLineProbe.first == "@" {
            if LilaLexicon.peekWord(sameLineProbe.dropFirst())?.word == "strictness" {
                throw LilaSyntaxError("duplicate '@strictness' annotation", at: sameLineProbe)
            }
            if LilaLexicon.peekWord(sameLineProbe.dropFirst())?.word == "allow" {
                var afterAllow = sameLineProbe
                let block = try AnnotationListParser(allowNewlinesBetween: true, stopAtStrictness: true).parseWithDoc(&afterAllow)
                if isInlineBracedModuleHeader(afterAllow), !block.annotations.hasNonAllowAnnotations {
                    input = afterAllow
                    let visibility = try parseOptionalDeclarationVisibility(&input)
                    let modStmt = try ModuleDeclarationParser(visibility: visibility, strictness: level).parse(&input)
                    return wrapAnnotatedStmt(modStmt, allowedWarnings: block.annotations.allowedWarnings, docComment: block.docComment)
                }
            }
            throw LilaCompileError.strictnessNotAllowed("'@strictness' cannot be combined with declaration annotations")
        }

        var nextProbe = strictnessCursor
        try Spaces(includesLineBreaks: true).parse(&nextProbe)
        if nextProbe.first == "@", LilaLexicon.peekWord(nextProbe.dropFirst())?.word == "strictness" {
            throw LilaSyntaxError("duplicate '@strictness' annotation", at: nextProbe)
        }

        if isInlineBracedModuleHeader(nextProbe) {
            input = nextProbe
            let visibility = try parseOptionalDeclarationVisibility(&input)
            return try ModuleDeclarationParser(visibility: visibility, strictness: level).parse(&input)
        }

        if nextProbe.first == "@", LilaLexicon.peekWord(nextProbe.dropFirst())?.word == "allow" {
            var afterAllow = nextProbe
            let block = try AnnotationListParser(allowNewlinesBetween: true, stopAtStrictness: true).parseWithDoc(&afterAllow)
            if isInlineBracedModuleHeader(afterAllow), !block.annotations.hasNonAllowAnnotations {
                input = afterAllow
                let visibility = try parseOptionalDeclarationVisibility(&input)
                let modStmt = try ModuleDeclarationParser(visibility: visibility, strictness: level).parse(&input)
                return wrapAnnotatedStmt(modStmt, allowedWarnings: block.annotations.allowedWarnings, docComment: block.docComment)
            }
            // Otherwise `@strictness(...)` is the file-level directive and `@allow(...)` attaches to the following decl.
        }

        if let slFirst = sameLineProbe.first, !slFirst.isNewline, slFirst != ";", slFirst != LilaLexicon.blockClose {
            throw LilaCompileError.strictnessNotAllowed(
                "'@strictness' can only be applied at the top of a file or on an inline 'module' declaration"
            )
        }

        input = strictnessCursor
        return .strictnessDirective(level)
    }

    private func wrapAnnotatedStmt(
        _ stmt: LilaStmt,
        allowedWarnings: LilaAllowedWarnings,
        docComment: String?
    ) -> LilaStmt {
        var result = stmt
        if !allowedWarnings.isEmpty {
            result = .allowWarnings(AllowWarningsPayload(allowedWarnings: allowedWarnings, stmt: result))
        }
        if let doc = docComment, isDocumentableStatement(result) {
            result = .documented(doc: doc, stmt: result)
        }
        return result
    }

    private func parseAllowOnlyTarget(
        _ input: inout Substring,
        block: ParsedAnnotationBlock,
        annotationStart: Substring
    ) throws -> LilaStmt {
        let allowed = block.annotations.allowedWarnings
        let doc = block.docComment

        // File-level or empty `@allow(...)`
        if input.isEmpty || input.first == ";" || input.first == LilaLexicon.blockClose {
            throw LilaLocatedCompileError(
                .allowNotAllowed("'@allow(...)' cannot be used at file level; apply it to a specific declaration or statement"),
                at: annotationStart,
                end: input.startIndex
            )
        }

        // Check `@allow(...)` followed by `@strictness(...)`
        if input.first == "@", LilaLexicon.peekWord(input.dropFirst())?.word == "strictness" {
            var strictCursor = input
            let level = try parseStrictnessAnnotation(&strictCursor)
            var afterStrict = strictCursor
            let sep = LilaLexicon.scanStatementSeparatorsCapturingDoc(&afterStrict, allowSameLineDoc: true)
            if let errPos = sep.errorPos {
                throw LilaSyntaxError("unterminated block comment", at: afterStrict[errPos...])
            }
            if afterStrict.first == "@", LilaLexicon.peekWord(afterStrict.dropFirst())?.word == "strictness" {
                throw LilaSyntaxError("duplicate '@strictness' annotation", at: afterStrict)
            }
            if isInlineBracedModuleHeader(afterStrict) {
                input = afterStrict
                let visibility = try parseOptionalDeclarationVisibility(&input)
                let modStmt = try ModuleDeclarationParser(visibility: visibility, strictness: level).parse(&input)
                return wrapAnnotatedStmt(modStmt, allowedWarnings: allowed, docComment: sep.docComment ?? doc)
            }
            throw LilaLocatedCompileError(
                .allowNotAllowed("'@allow(...)' cannot be used at file level; apply it to a specific declaration or statement"),
                at: annotationStart,
                end: strictCursor.startIndex
            )
        }

        // Check braceless `module <path>` header
        var headerProbe = input
        if let (visW, afterVis) = LilaLexicon.peekWord(headerProbe),
           visW == "public" || visW == "private" || visW == "fileprivate" {
            headerProbe = afterVis
            try Spaces().parse(&headerProbe)
        }
        if LilaLexicon.peekWord(headerProbe)?.word == "module", !isInlineBracedModuleHeader(input) {
            throw LilaLocatedCompileError(
                .allowNotAllowed("'@allow(...)' cannot be used on a file-level 'module' header; apply it to a specific declaration, statement, or inline braced 'module Name { ... }'"),
                at: annotationStart,
                end: input.startIndex
            )
        }

        // Check anonymous closure expression
        if let (tw, afterFn) = LilaLexicon.peekWord(input), tw == "fn", isAnonymousClosureStart(afterFn: afterFn) {
            throw LilaSyntaxError("'@allow(...)' is not allowed on anonymous closure expressions", at: annotationStart)
        }

        // Declarations whose AST node carries `LilaAnnotations` directly get `allowedWarnings` merged in.
        if let targetFirst = input.first, LilaLexicon.isIdentifierStart(targetFirst) {
            var visCursor = input
            let explicitVis = try parseOptionalDeclarationVisibility(&visCursor)
            let visibility = explicitVis ?? .private
            if let (targetWord, rest) = LilaLexicon.peekWord(visCursor) {
                switch targetWord {
                case "fn":
                    input = visCursor
                    let fnStmt = try FuncDeclarationParser(
                        visibility: visibility,
                        annotations: block.annotations,
                        isComptime: false,
                        allowClosure: explicitVis == nil
                    ).parse(&input)
                    return wrapAnnotatedStmt(fnStmt, allowedWarnings: .empty, docComment: doc)
                case "comptime":
                    var afterComptime = rest
                    try Spaces().parse(&afterComptime)
                    if LilaLexicon.peekWord(afterComptime)?.word == "fn" {
                        input = visCursor
                        let fnStmt = try FuncDeclarationParser(visibility: visibility, annotations: block.annotations, isComptime: true).parse(&input)
                        return wrapAnnotatedStmt(fnStmt, allowedWarnings: .empty, docComment: doc)
                    }
                case "object":
                    input = visCursor
                    let objStmt = try ObjectDeclarationParser(visibility: visibility, annotations: block.annotations).parse(&input)
                    return wrapAnnotatedStmt(objStmt, allowedWarnings: .empty, docComment: doc)
                case "union":
                    input = visCursor
                    let unionStmt = try UnionDeclarationParser(visibility: visibility, annotations: block.annotations).parse(&input)
                    return wrapAnnotatedStmt(unionStmt, allowedWarnings: .empty, docComment: doc)
                case "synchronized":
                    input = visCursor
                    let objStmt = try parseAfterSynchronizedKeyword(visibility: visibility, annotations: block.annotations, input: &input)
                    return wrapAnnotatedStmt(objStmt, allowedWarnings: .empty, docComment: doc)
                case "isolated":
                    input = visCursor
                    let objStmt = try parseAfterIsolatedKeyword(visibility: visibility, annotations: block.annotations, input: &input)
                    return wrapAnnotatedStmt(objStmt, allowedWarnings: .empty, docComment: doc)
                case "local":
                    var afterLocal = rest
                    try Spaces().parse(&afterLocal)
                    if LilaLexicon.peekWord(afterLocal)?.word != "struct" {
                        input = visCursor
                        let objStmt = try parseAfterLocalKeyword(visibility: visibility, annotations: block.annotations, input: &input)
                        return wrapAnnotatedStmt(objStmt, allowedWarnings: .empty, docComment: doc)
                    }
                default:
                    break
                }
            }
        }

        // All other declarations (including `[public] open`, `struct`, `local struct`, `newtype`,
        // `alias`, `typespec`, `sealed typespec`, inline braced `module Name { ... }`) and statements.
        let inner = try StatementParser(allowStatementWhere: allowStatementWhere, allowsTopLevelDirectives: false).parse(&input)
        return wrapAnnotatedStmt(inner, allowedWarnings: allowed, docComment: doc)
    }

    private func parseAnnotatedDeclarationStatement(_ input: inout Substring, afterSpaces probe: Substring) throws -> LilaStmt? {
        let savedInput = input
        var annotationCursor = probe
        let block = try AnnotationListParser(allowNewlinesBetween: true, stopAtStrictness: true).parseWithDoc(&annotationCursor)
        let annotations = block.annotations

        if !annotations.hasNonAllowAnnotations {
            input = annotationCursor
            return try parseAllowOnlyTarget(&input, block: block, annotationStart: probe)
        }

        if annotationCursor.first == "@", LilaLexicon.peekWord(annotationCursor.dropFirst())?.word == "strictness" {
            throw LilaCompileError.strictnessNotAllowed("'@strictness' cannot be combined with declaration annotations")
        }

        var checkTarget = annotationCursor
        var hasExplicitVis = false
        if let (visWord, afterVis) = LilaLexicon.peekWord(checkTarget),
           visWord == "public" || visWord == "private" || visWord == "fileprivate" {
            hasExplicitVis = true
            checkTarget = afterVis
            try Spaces().parse(&checkTarget)
        }
        if !hasExplicitVis,
           let (tw, afterFn) = LilaLexicon.peekWord(checkTarget), tw == "fn",
           isAnonymousClosureStart(afterFn: afterFn) {
            input = savedInput
            return nil
        }

        input = annotationCursor
        var visibility: LilaVisibility = .private
        if let parsedVisibility = try parseOptionalDeclarationVisibility(&input) {
            visibility = parsedVisibility
        }
        guard let targetFirst = input.first, LilaLexicon.isIdentifierStart(targetFirst),
              let (targetWord, rest) = LilaLexicon.peekWord(input) else {
            throw LilaSyntaxError("expected 'fn', 'comptime fn', 'object', or 'union' after annotation", at: input)
        }
        let declStmt: LilaStmt
        switch targetWord {
        case "fn":
            declStmt = try FuncDeclarationParser(
                visibility: visibility,
                annotations: annotations,
                isComptime: false,
                allowClosure: !hasExplicitVis
            ).parse(&input)
        case "comptime":
            var afterComptime = rest
            try Spaces().parse(&afterComptime)
            guard LilaLexicon.peekWord(afterComptime)?.word == "fn" else {
                throw LilaSyntaxError(
                    "annotations can only be applied to 'fn', 'comptime fn', 'object', or 'union' declarations",
                    at: input
                )
            }
            declStmt = try FuncDeclarationParser(visibility: visibility, annotations: annotations, isComptime: true).parse(&input)
        case "object":
            declStmt = try ObjectDeclarationParser(visibility: visibility, annotations: annotations).parse(&input)
        case "union":
            declStmt = try UnionDeclarationParser(visibility: visibility, annotations: annotations).parse(&input)
        case "synchronized":
            declStmt = try parseAfterSynchronizedKeyword(visibility: visibility, annotations: annotations, input: &input)
        case "isolated":
            declStmt = try parseAfterIsolatedKeyword(visibility: visibility, annotations: annotations, input: &input)
        case "local":
            declStmt = try parseAfterLocalKeyword(visibility: visibility, annotations: annotations, input: &input)
        default:
            throw LilaSyntaxError(
                "annotations can only be applied to 'fn', 'comptime fn', 'object', or 'union' declarations",
                at: input
            )
        }
        return wrapAnnotatedStmt(declStmt, allowedWarnings: .empty, docComment: block.docComment)
    }

    private func parseIdentifierStatement(_ input: inout Substring, afterSpaces probe: Substring) throws -> LilaStmt? {
        var wordProbe = probe
        let word = try Word().parse(&wordProbe)
        if let visibility = visibilityModifierValue(word), visibility != .isolated {
            return try parseVisibilityPrefixedDeclaration(
                visibility: visibility,
                word: word,
                wordProbe: wordProbe,
                input: &input
            )
        }
        return try parseBareKeywordStatement(
            word: word,
            wordProbe: wordProbe,
            statementStart: probe,
            input: &input
        )
    }

    private func parseVisibilityPrefixedDeclaration(
        visibility: LilaVisibility,
        word: String,
        wordProbe: Substring,
        input: inout Substring
    ) throws -> LilaStmt {
        input = wordProbe
        try Spaces().parse(&input)
        if input.first == "@" {
            throw LilaSyntaxError("annotations must appear before '\(word)' (e.g. '@effects(Pure) \(word) fn ...')", at: input)
        }
        guard let targetFirst = input.first, LilaLexicon.isIdentifierStart(targetFirst) else {
            throw LilaSyntaxError("expected declaration after '\(word)'", at: input)
        }
        var targetProbe = input
        let targetWord = try Word().parse(&targetProbe)
        switch targetWord {
        case "public", "private", "fileprivate":
            throw LilaSyntaxError("duplicate or conflicting visibility modifier '\(targetWord)'", at: input)
        case "isolated":
            var afterIso = targetProbe
            try Spaces().parse(&afterIso)
            let nextAfterIso = LilaLexicon.peekWord(afterIso)?.word
            if nextAfterIso == "object" || nextAfterIso == "synchronized" {
                return try parseAfterIsolatedKeyword(visibility: visibility, annotations: .empty, input: &input)
            }
            throw LilaSyntaxError("duplicate or conflicting visibility modifier '\(targetWord)'", at: input)
        case "open":
            guard visibility == .public else {
                throw LilaSyntaxError("'open' cannot be marked '\(word)'", at: input)
            }
            return try OpenDeclarationParser(isPublic: true).parse(&input)
        case "let":
            return try LetDeclaration(visibility: visibility).parse(&input)
        case "fn":
            return try FuncDeclarationParser(visibility: visibility, allowClosure: false).parse(&input)
        case "comptime":
            var afterComptime = targetProbe
            try Spaces().parse(&afterComptime)
            if let nextWord = LilaLexicon.peekWord(afterComptime)?.word {
                if nextWord == "fn" {
                    return try FuncDeclarationParser(visibility: visibility, annotations: .empty, isComptime: true).parse(&input)
                }
                if nextWord == "if" || nextWord == "match" {
                    throw LilaSyntaxError("'\(word)' cannot modify 'comptime \(nextWord)'; only 'comptime fn' may have a visibility modifier", at: input)
                }
            }
            throw LilaSyntaxError("'\(word)' cannot modify 'comptime' block; only 'comptime fn' may have a visibility modifier", at: input)
        case "struct":
            return try StructDeclarationParser(visibility: visibility).parse(&input)
        case "union":
            return try UnionDeclarationParser(visibility: visibility).parse(&input)
        case "object":
            return try ObjectDeclarationParser(visibility: visibility).parse(&input)
        case "local":
            return try parseAfterLocalKeyword(visibility: visibility, annotations: .empty, input: &input)
        case "synchronized":
            return try parseAfterSynchronizedKeyword(visibility: visibility, annotations: .empty, input: &input)
        case "newtype":
            return try NewtypeDeclarationParser(visibility: visibility).parse(&input)
        case "alias":
            return try AliasDeclarationParser(visibility: visibility).parse(&input)
        case "typespec":
            return try TypespecDeclarationParser(visibility: visibility, isSealed: false).parse(&input)
        case "sealed":
            return try parseSealedTypespecDeclaration(visibility: visibility, afterSealed: targetProbe, input: &input)
        case "module":
            return try ModuleDeclarationParser(visibility: visibility).parse(&input)
        default:
            throw LilaSyntaxError("'\(word)' cannot modify '\(targetWord)'", at: input)
        }
    }

    private func parseBareKeywordStatement(
        word: String,
        wordProbe: Substring,
        statementStart: Substring,
        input: inout Substring
    ) throws -> LilaStmt? {
        switch word {
        case "let": return try LetDeclaration().parse(&input)
        case "var": return try VarDeclaration().parse(&input)
        case "if": return try IfStatementParser().parse(&input)
        case "while": return try WhileStatementParser().parse(&input)
        case "for": return try ForStatementParser().parse(&input)
        case "break": return try BreakStatementParser().parse(&input)
        case "continue": return try ContinueStatementParser().parse(&input)
        case "fn":
            if isAnonymousClosureStart(afterFn: wordProbe) {
                return nil
            }
            return try FuncDeclarationParser().parse(&input)
        case "comptime":
            var afterComptime = wordProbe
            try Spaces().parse(&afterComptime)
            if let nextWord = LilaLexicon.peekWord(afterComptime)?.word {
                if nextWord == "fn" {
                    return try FuncDeclarationParser(annotations: .empty, isComptime: true).parse(&input)
                }
                if nextWord == "if" {
                    return try ComptimeIfStatementParser().parse(&input)
                }
                if nextWord == "match" {
                    return try ComptimeMatchStatementParser().parse(&input)
                }
            }
            if afterComptime.first == LilaLexicon.blockOpen {
                input = afterComptime
                return .comptimeBlock(try BlockParser().parse(&input))
            }
            return nil
        case "compileError":
            return nil
        case "return": return try ReturnStatementParser().parse(&input)
        case "struct": return try StructDeclarationParser().parse(&input)
        case "union": return try UnionDeclarationParser().parse(&input)
        case "match":
            return try MatchStatementParser().parse(&input)
        case "object": return try ObjectDeclarationParser().parse(&input)
        case "local":
            var afterLocal = wordProbe
            try Spaces().parse(&afterLocal)
            if let nextAfterLocal = LilaLexicon.peekWord(afterLocal)?.word,
               nextAfterLocal == "object" || nextAfterLocal == "struct"
                || nextAfterLocal == "synchronized" || nextAfterLocal == "isolated"
                || nextAfterLocal == "public" || nextAfterLocal == "private" || nextAfterLocal == "fileprivate" {
                return try parseAfterLocalKeyword(visibility: .private, annotations: .empty, input: &input)
            }
            return nil
        case "synchronized":
            return try parseAfterSynchronizedKeyword(visibility: .private, annotations: .empty, input: &input)
        case "isolated":
            var afterIso = wordProbe
            try Spaces().parse(&afterIso)
            let nextAfterIso = LilaLexicon.peekWord(afterIso)?.word
            if nextAfterIso == "object" || nextAfterIso == "synchronized" {
                return try parseAfterIsolatedKeyword(visibility: .private, annotations: .empty, input: &input)
            }
            throw LilaSyntaxError("'isolated' can only be used on object fields/methods or on 'isolated object'", at: statementStart)
        case "newtype": return try NewtypeDeclarationParser().parse(&input)
        case "alias": return try AliasDeclarationParser().parse(&input)
        case "typespec": return try TypespecDeclarationParser(isSealed: false).parse(&input)
        case "module": return try ModuleDeclarationParser(visibility: nil).parse(&input)
        case "open": return try OpenDeclarationParser().parse(&input)
        case "sealed":
            return try parseSealedTypespecDeclaration(visibility: nil, afterSealed: wordProbe, input: &input)
        case "mutating":
            throw LilaSyntaxError("'mutating' can only be used inside a type or 'typespec' declaration", at: statementStart)
        case "implements":
            throw LilaSyntaxError("'implements' can only be used in type declarations", at: statementStart)
        case "deinit":
            throw LilaSyntaxError("'deinit' can only be used inside a 'struct' or 'object' declaration", at: statementStart)
        case "operator":
            throw LilaSyntaxError("'operator' can only be used inside 'typespec' or 'object'", at: statementStart)
        case "else":
            throw LilaSyntaxError(
                "'else' must follow the closing '\(LilaLexicon.blockClose)' of an 'if' block on the same line",
                at: statementStart
            )
        case "where":
            throw LilaSyntaxError(
                "'where' must immediately follow a callable or object declaration",
                at: statementStart
            )
        default:
            return nil
        }
    }

    private func parseExpressionOrAssignment(_ input: inout Substring, statementStart: Substring) throws -> LilaStmt {
        let expr = try ExpressionParser().parse(&input)
        var afterExpr = input
        try Spaces().parse(&afterExpr)
        if afterExpr.hasPrefix(":=") {
            afterExpr = afterExpr.dropFirst(2)
            input = afterExpr
            let val = try ExpressionParser().parse(&input)
            return try makeAssignmentStatement(target: expr, value: val, statementStart: statementStart)
        }
        return .expr(expr)
    }

    private func makeAssignmentStatement(
        target: LilaExpr,
        value: LilaExpr,
        statementStart: Substring
    ) throws -> LilaStmt {
        if case .variable(let name) = target {
            return .assignment(name: name, value: value)
        }
        if case .tupleLiteral = target {
            throw LilaSyntaxError(
                "tuple destructuring reassignment is not supported; use 'let' destructuring or assign elements individually",
                at: statementStart
            )
        }
        if case .memberAccess(let receiver, let member) = target {
            return .memberAssignment(target: receiver, member: member, value: value)
        }
        if case .subscriptAccess(let receiver, let index) = target {
            return .subscriptAssignment(target: receiver, index: index, value: value)
        }
        if case .rangeSlice = target {
            throw LilaSyntaxError(
                "cannot assign to a read-only bracket slice; use '.mutSlice(...)' for mutable sub-views",
                at: statementStart
            )
        }
        if case .selfRef = target {
            throw LilaSyntaxError("cannot assign directly to 'self'", at: statementStart)
        }
        throw LilaSyntaxError("invalid assignment target", at: statementStart)
    }
}
