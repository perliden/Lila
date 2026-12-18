// StatementAndDeclParsers.swift
//
// Individual statement and declaration parsers (`let`/`var`, control flow, `func`,
// `struct`, `object`, `union`, `typespec`, `where`, `match`, and `StatementParser`).

import Parsing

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
    var visibility: LilaVisibility = .private

    var body: some Parser<Substring, LilaStmt> {
        Parse(input: Substring.self) {
            Spaces()
            Keyword("let")
            BindingClause()
        }
        .map { LilaStmt.letDecl(visibility: visibility, name: $0.0, type: $0.1, value: $0.2) }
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

/// `if expr block`, `if expr block else block`, and `if expr block else if ...`.
struct IfStatementParser: Parser {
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
struct WhileStatementParser: Parser {
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("while").parse(&input)
        let condition = try ExpressionParser().parse(&input)
        let body = try BlockParser().parse(&input)
        return .whileLoop(cond: condition, body: body)
    }
}

/// `for [view | mut | var] varName in start..end` or `for [view | mut | var] varName in collection block`
struct ForStatementParser: Parser {
    private static func modeLabel(_ mode: LilaForEachMode) -> String {
        switch mode {
        case .value: return "for"
        case .mutableValue: return "for var"
        case .localBorrow: return "for view"
        case .localMutBorrow: return "for mut"
        }
    }

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("for").parse(&input)
        try Spaces().parse(&input)
        var mode: LilaForEachMode = .value
        if let (w, _) = LilaLexicon.peekWord(input) {
            if w == "local" {
                var peekProbe = input
                if LilaLexicon.matchContextualKeyword("local", in: &peekProbe, includesLineBreaks: true),
                   LilaLexicon.peekWord(peekProbe)?.word != "in" {
                    throw LilaSyntaxError(
                        "'for local' has been replaced by 'for view' and 'for mut'",
                        at: input
                    )
                }
            } else if w == "var" {
                var peekProbe = input
                if LilaLexicon.matchContextualKeyword("var", in: &peekProbe, includesLineBreaks: true),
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
                if LilaLexicon.matchContextualKeyword("view", in: &peekProbe, includesLineBreaks: true),
                   LilaLexicon.peekWord(peekProbe)?.word != "in" {
                    if LilaLexicon.peekWord(peekProbe)?.word == "var" {
                        throw LilaSyntaxError("cannot combine 'for var' with 'view' or 'mut'", at: peekProbe)
                    }
                    mode = .localBorrow
                    input = peekProbe
                }
            } else if w == "mut", LilaLexicon.matchContextualKeyword("mut", in: &input, includesLineBreaks: true) {
                if LilaLexicon.peekWord(input)?.word == "var" {
                    throw LilaSyntaxError("cannot combine 'for var' with 'view' or 'mut'", at: input)
                }
                mode = .localMutBorrow
            }
        }
        let varName = try Name(role: "loop variable name").parse(&input)
        try Spaces().parse(&input)
        try Keyword("in").parse(&input)
        let firstExpr = try ExpressionParser().parse(&input)
        if case .rangeExpr(let start, let end, true) = firstExpr {
            if mode != .value {
                throw LilaSyntaxError("cannot use '\(Self.modeLabel(mode))' over a scalar range", at: input)
            }
            let body = try BlockParser().parse(&input)
            return .forLoop(varName: varName, start: start, end: end, body: body)
        }
        if case .rangeExpr = firstExpr, mode != .value {
            throw LilaSyntaxError("cannot use '\(Self.modeLabel(mode))' over a scalar range", at: input)
        }
        var probe = input
        try Spaces().parse(&probe)
        if probe.hasPrefix("..") {
            if mode != .value {
                throw LilaSyntaxError("cannot use '\(Self.modeLabel(mode))' over a scalar range", at: probe)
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
func parseDottedModulePath(_ input: inout Substring, role: String = "module name") throws -> [String] {
    var segments: [String] = []
    segments.append(try Name(role: role).parse(&input))
    while true {
        var probe = input
        try Spaces(includesLineBreaks: false).parse(&probe)
        if probe.first == "." && !probe.hasPrefix("..") {
            probe = probe.dropFirst()
            try Spaces(includesLineBreaks: false).parse(&probe)
            segments.append(try Name(role: "submodule name").parse(&probe))
            input = probe
        } else {
            break
        }
    }
    return segments
}

/// `[public] open Module[.Submodule...] [as Alias | { item1 [as alias1], ... }]`
struct OpenDeclarationParser: Parser {
    var isPublic: Bool = false

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("open").parse(&input)
        try Spaces(includesLineBreaks: false).parse(&input)
        let segments = try parseDottedModulePath(&input)

        var sameLineProbe = input
        try Spaces(includesLineBreaks: false).parse(&sameLineProbe)

        if let (nextWord, afterWord) = LilaLexicon.peekWord(sameLineProbe), nextWord == "as" {
            var afterAs = afterWord
            let beforeSpace = afterAs.startIndex
            try Spaces(includesLineBreaks: false).parse(&afterAs)
            guard afterAs.startIndex > beforeSpace else {
                throw LilaSyntaxError("expected whitespace and module alias after 'as'", at: sameLineProbe)
            }
            let aliasName = try Name(role: "module alias").parse(&afterAs)
            input = afterAs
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
                    let beforeSpace = afterAs.startIndex
                    try Spaces(includesLineBreaks: false).parse(&afterAs)
                    guard afterAs.startIndex > beforeSpace else {
                        throw LilaSyntaxError("expected whitespace and symbol alias after 'as'", at: aliasProbe)
                    }
                    itemAlias = try Name(role: "symbol alias").parse(&afterAs)
                    cursor = afterAs
                }
                return LilaOpenItem(name: itemName, alias: itemAlias)
            }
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
        return .openDecl(isPublic: isPublic, path: segments, kind: .all)
    }
}

/// `[public|private] module Name[.Sub] [{ ... }]`
struct ModuleDeclarationParser: Parser {
    var visibility: LilaVisibility? = nil
    var strictness: LilaStrictnessLevel? = nil

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("module").parse(&input)
        try Spaces(includesLineBreaks: false).parse(&input)
        let segments = try parseDottedModulePath(&input)

        var sameLineProbe = input
        try Spaces(includesLineBreaks: false).parse(&sameLineProbe)
        if sameLineProbe.first == LilaLexicon.blockOpen {
            input = sameLineProbe
            let body = try BlockParser(captureDocComments: true).parse(&input)
            for rawStmt in body {
                let stmt = rawStmt.unwrappingDoc.stmt
                if case .moduleHeader(_, let nestedPath) = stmt {
                    throw LilaSyntaxError(
                        "braceless module '\(nestedPath.joined(separator: "."))' is only allowed at the start of a file",
                        at: input
                    )
                }
                if case .strictnessDirective = stmt {
                    throw LilaCompileError.strictnessNotAllowed(
                        "'@strictness' is only allowed at the start of a file or on an inline 'module' declaration"
                    )
                }
            }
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

        input = sameLineProbe
        return .moduleHeader(visibility: visibility, path: segments)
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
    var allowInferredTypes: Bool = false

    func parse(_ input: inout Substring) throws -> [LilaParam] {
        try Spaces(includesLineBreaks: true).parse(&input)
        var seenParams = Set<String>()
        return try parseDelimitedList(
            &input,
            open: "(",
            close: ")",
            allowEmpty: true,
            allowTrailingComma: true,
            missingSeparatorError: "expected ',' or ')' in parameter list"
        ) { cursor in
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
            let pName = try Name(role: "parameter name").parse(&cursor)
            guard !seenParams.contains(pName) else {
                throw LilaSyntaxError("duplicate parameter name '\(pName)'", at: pPos)
            }
            seenParams.insert(pName)
            try Spaces(includesLineBreaks: true).parse(&cursor)
            let pType: LilaType
            if cursor.first == ":" {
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
            return LilaParam(name: pName, type: pType, isTake: isTake, isComptime: isComptime, isMutable: isVar)
        }
    }
}

/// Shared implementation for declaration-level and statement-level `where` clauses.
func parseOptionalWhereBlock<ItemParser: Parser>(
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
func parseOptionalWhereClause(_ input: inout Substring) throws -> [LilaStmt] {
    try parseOptionalWhereBlock(&input, ownerKind: "declaration", itemParser: WhereDeclarationParser())
}

/// Parses one declaration inside a `where` module, enabling type inference on non-generic helpers
/// and rejecting direct visibility modifiers (`public`/`private`/`isolated`).
struct WhereDeclarationParser: Parser {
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
            let annotations = try AnnotationListParser(allowNewlinesBetween: true).parse(&probe)
            input = probe
            if let (visWord, _) = LilaLexicon.peekWord(input),
               visWord == "public" || visWord == "private" || visWord == "fileprivate" {
                throw LilaCompileError.whereDeclNotAllowed(kind: "visibility modifier '\(visWord)'")
            }
            guard let targetFirst = input.first, LilaLexicon.isIdentifierStart(targetFirst),
                  let (targetWord, rest) = LilaLexicon.peekWord(input) else {
                throw LilaSyntaxError("expected 'fn', 'comptime fn', or 'object' after annotation", at: input)
            }
            switch targetWord {
            case "fn":
                return try FuncDeclarationParser(annotations: annotations, isComptime: false, inWhereModule: true).parse(&input)
            case "comptime":
                var afterComptime = rest
                try Spaces().parse(&afterComptime)
                guard LilaLexicon.peekWord(afterComptime)?.word == "fn" else {
                    throw LilaSyntaxError("annotations can only be applied to 'fn', 'comptime fn', or 'object' declarations", at: input)
                }
                return try FuncDeclarationParser(annotations: annotations, isComptime: true, inWhereModule: true).parse(&input)
            case "object":
                return try ObjectDeclarationParser(annotations: annotations).parse(&input)
            case "local":
                return try parseAfterLocalKeyword(visibility: .private, annotations: annotations, input: &input)
            case "synchronized":
                return try parseAfterSynchronizedKeyword(visibility: .private, annotations: annotations, input: &input)
            case "isolated":
                var afterIso = rest
                try Spaces().parse(&afterIso)
                let nextAfterIso = LilaLexicon.peekWord(afterIso)?.word
                if nextAfterIso == "object" || nextAfterIso == "synchronized" {
                    return try parseAfterIsolatedKeyword(visibility: .private, annotations: annotations, input: &input)
                }
                throw LilaCompileError.whereDeclNotAllowed(kind: "visibility modifier 'isolated'")
            default:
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
func parseOptionalStatementWhereClause(_ input: inout Substring) throws -> [LilaStmt] {
    try parseOptionalWhereBlock(&input, ownerKind: "statement", itemParser: StatementWhereDeclarationParser())
}

/// Parses one declaration inside a statement-level `where` clause (only `fn` closures/helpers in v1).
struct StatementWhereDeclarationParser: Parser {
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
            let annotations = try AnnotationListParser(allowNewlinesBetween: true).parse(&probe)
            input = probe
            if let (visWord, _) = LilaLexicon.peekWord(input),
               visWord == "public" || visWord == "private" || visWord == "fileprivate" {
                throw LilaCompileError.whereDeclNotAllowed(kind: "visibility modifier '\(visWord)'")
            }
            guard let (targetWord, _) = LilaLexicon.peekWord(input), targetWord == "fn" else {
                throw LilaSyntaxError("statement-level 'where' only supports 'fn' declarations in v1", at: input)
            }
            return try FuncDeclarationParser(annotations: annotations, isComptime: false, inStatementWhere: true).parse(&input)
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

/// `[public|private] [comptime] fn name [<T, ...> | [captures...]] (p1: T1, p2: T2) [-> TR] (block | = expr) [where ...]`
struct FuncDeclarationParser: Parser {
    var visibility: LilaVisibility = .private
    var annotations = LilaAnnotations.empty
    var isComptime = false
    var inWhereModule = false
    var inStatementWhere = false
    var allowClosure = true

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        if isComptime {
            try Keyword("comptime").parse(&input)
            try Spaces().parse(&input)
        }
        try Keyword("fn").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "function name").parse(&input)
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
            if !typeParams.isEmpty {
                throw LilaSyntaxError("closures in statement-level 'where' cannot declare generic type parameters in v1", at: input)
            }
            let params = try ParamListParser(allowInferredTypes: true).parse(&input)
            let (returnType, hasExplicitReturnType) = try parseOptionalReturnTypeWithFlag(&input, defaultInferred: true)
            let (body, isSingleExprBody) = try parseFunctionBodyWithFlag(&input, hasExplicitReturnType: true, allowInferredReturnType: true)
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

        let allowInference = inWhereModule && typeParams.isEmpty
        let params = try ParamListParser(allowInferredTypes: allowInference).parse(&input)
        let (returnType, hasExplicitReturnType) = try parseOptionalReturnTypeWithFlag(&input, defaultInferred: allowInference)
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
struct ReturnStatementParser: Parser {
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
struct StructDeclarationParser: Parser {
    var visibility: LilaVisibility = .private
    var isLocal: Bool = false

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try parseStruct(&input)
    }

    private func parseStruct(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("struct").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "struct name", disallowContextualTypeKeywords: true).parse(&input)
        let typeParams = try parseOptionalGenericParams(&input)
        let conformances = try parseOptionalConformances(&input)

        try BlockOpen().parse(&input)
        var fields: [LilaStructField] = []
        var seenFields = Set<String>()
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
            let fName = try Name(role: "field name").parse(&input)
            guard !seenFields.contains(fName) else {
                throw LilaSyntaxError("duplicate field name '\(fName)'", at: fieldPos)
            }
            seenFields.insert(fName)
            try Spaces().parse(&input)
            try Symbol(":").parse(&input)
            try Spaces().parse(&input)
            let fType = try TypeAnnotation().parse(&input)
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

/// `[public|private] [synchronized | isolated | local] object Name [<T, ...>] [implements ...] { members }`
struct ObjectDeclarationParser: Parser {
    var visibility: LilaVisibility = .private
    var annotations = LilaAnnotations.empty
    var isSynchronized: Bool = false
    var isIsolated: Bool = false
    var isLocal: Bool = false

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try parseObject(&input)
    }

    private func parseObject(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("object").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "object name", disallowContextualTypeKeywords: true).parse(&input)
        let typeParams = try parseOptionalGenericParams(&input)
        let conformances = try parseOptionalConformances(&input)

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
            if input.first == "@" {
                memberAnnotations = try AnnotationListParser(allowNewlinesBetween: true).parse(&input)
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
                if !memberAnnotations.isEmpty {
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
                if !memberAnnotations.isEmpty {
                    throw LilaSyntaxError("annotations cannot be applied to field requirements", at: input)
                }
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
                    visibility: explicitVisibility ?? .isolated,
                    isMutable: isMutable,
                    name: fieldName,
                    type: fieldType,
                    defaultValue: defaultValue,
                    docComment: pendingDoc
                ))

            case "mutating", "fn":
                var isMutating = false
                if kw == "mutating" {
                    isMutating = true
                    input = kwProbe
                    try Spaces().parse(&input)
                    if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "operator" {
                        throw LilaSyntaxError("'operator' cannot be marked 'mutating'", at: input)
                    }
                    if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "deinit" {
                        throw LilaSyntaxError("'deinit' cannot be marked 'mutating'", at: input)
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
                    guard initializer == nil else {
                        throw LilaSyntaxError("duplicate 'init' in object '\(name)'", at: memberPos)
                    }
                    input = restAfterInit
                    let params = try ParamListParser().parse(&input)
                    var retProbe = input
                    try Spaces().parse(&retProbe)
                    if retProbe.hasPrefix("->") {
                        throw LilaSyntaxError("'init' cannot specify a return type", at: retProbe)
                    }
                    let body = try BlockParser().parse(&input)
                    let whereDecls = try parseOptionalWhereClause(&input)
                    initializer = LilaObjectInit(
                        annotations: memberAnnotations,
                        visibility: explicitVisibility ?? .public,
                        params: params,
                        body: body,
                        whereDecls: whereDecls,
                        docComment: pendingDoc
                    )
                } else {
                    let methodName = try Name(role: "method name").parse(&input)
                    guard !seenMembers.contains(methodName) else {
                        throw LilaSyntaxError("duplicate member name '\(methodName)' in object '\(name)'", at: memberPos)
                    }
                    seenMembers.insert(methodName)
                    let methodVis = explicitVisibility ?? ((isIsolated || isSynchronized) ? .isolated : .private)
                    let params = try ParamListParser().parse(&input)
                    let (returnType, hasExplicitReturnType) = try parseOptionalReturnTypeWithFlag(&input)
                    let (body, isSingleExprBody) = try parseFunctionBodyWithFlag(&input, hasExplicitReturnType: hasExplicitReturnType)
                    let whereDecls = try parseOptionalWhereClause(&input)
                    methods.append(LilaObjectMethod(
                        annotations: memberAnnotations,
                        visibility: methodVis,
                        isMutating: isMutating,
                        name: methodName,
                        params: params,
                        returnType: returnType,
                        isSingleExprBody: isSingleExprBody,
                        body: body,
                        whereDecls: whereDecls,
                        docComment: pendingDoc
                    ))
                }

            case "deinit":
                if explicitVisibility != nil {
                    throw LilaSyntaxError("'deinit' cannot have a visibility modifier ('public', 'private', or 'isolated')", at: visPos)
                }
                if memberAnnotations.isPure {
                    throw LilaSyntaxError("'deinit' cannot be marked '@pure'", at: input)
                }
                guard deinitDecl == nil else {
                    throw LilaSyntaxError("duplicate 'deinit' block in object '\(name)'", at: input)
                }
                input = kwProbe
                try Spaces().parse(&input)
                if input.first == "(" {
                    throw LilaSyntaxError("'deinit' takes no parameters", at: input)
                }
                if input.hasPrefix("->") {
                    throw LilaSyntaxError("'deinit' cannot specify a return type", at: input)
                }
                let body = try BlockParser().parse(&input)
                let whereDecls = try parseOptionalWhereClause(&input)
                deinitDecl = LilaObjectDeinit(annotations: memberAnnotations, body: body, whereDecls: whereDecls)

            case "operator":
                if explicitVisibility == .isolated {
                    throw LilaSyntaxError("'isolated' cannot be used on 'operator' declarations", at: visPos)
                }
                input = kwProbe
                let opPos = input
                let op = try OperatorSymbolParser().parse(&input)
                let params = try ParamListParser().parse(&input)
                try validateOperatorSignature(op: op, paramCount: params.count, at: opPos)
                let key = ParserOperatorKey(op: op, arity: params.count)
                guard !seenOperators.contains(key) else {
                    throw LilaSyntaxError("duplicate operator '\(op.rawValue)' in object '\(name)'", at: opPos)
                }
                seenOperators.insert(key)

                let returnType = try parseRequiredOperatorReturnType(
                    &input,
                    missingArrowMessage: "expected '->' and return type in operator declaration"
                )
                let (body, isSingleExprBody) = try parseFunctionBodyWithFlag(&input, hasExplicitReturnType: true)
                let whereDecls = try parseOptionalWhereClause(&input)
                operators.append(LilaOperatorDecl(
                    annotations: memberAnnotations,
                    visibility: explicitVisibility ?? .private,
                    op: op,
                    params: params,
                    returnType: returnType,
                    isSingleExprBody: isSingleExprBody,
                    body: body,
                    whereDecls: whereDecls,
                    docComment: pendingDoc
                ))

            default:
                throw LilaSyntaxError(
                    "expected member declaration ('let', 'var', 'fn', 'mutating fn', 'operator', or 'type'), found '\(kw)'",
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
struct NewtypeDeclarationParser: Parser {
    var visibility: LilaVisibility = .private

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("newtype").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "newtype name", disallowContextualTypeKeywords: true).parse(&input)
        try Spaces().parse(&input)
        guard input.first == "=" && !input.hasPrefix("==") else {
            throw LilaSyntaxError("expected '=' in newtype declaration", at: input)
        }
        input = input.dropFirst()
        try Spaces().parse(&input)
        let underlying = try TypeAnnotation().parse(&input)
        let conformances = try parseOptionalConformances(&input)

        return .newtypeDecl(visibility: visibility, name: name, underlyingType: underlying, conformances: conformances)
    }
}

/// `[public|private] alias AliasName = ExistingName | GenericType<...>`
struct AliasDeclarationParser: Parser {
    var visibility: LilaVisibility = .private

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("alias").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "alias name", disallowContextualTypeKeywords: true).parse(&input)
        let aliasParams = try parseOptionalGenericParams(&input, allowComptime: true, allowConstraints: false)
        try Spaces().parse(&input)
        guard input.first == "=" && !input.hasPrefix("==") else {
            throw LilaSyntaxError("expected '=' in alias declaration", at: input)
        }
        input = input.dropFirst()
        try Spaces().parse(&input)
        if !aliasParams.isEmpty {
            let target = try TypeAnnotation().parse(&input)
            return .genericAliasDecl(visibility: visibility, name: name, typeParams: aliasParams, targetType: target)
        }
        var typeProbe = input
        if input.first == "(" || input.first == "@" {
            let fnType = try TypeAnnotation().parse(&input)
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
            let ptrType = try TypeAnnotation().parse(&input)
            return .aliasTypeDecl(visibility: visibility, name: name, targetType: ptrType)
        }
        let target = try Name(role: "alias target").parse(&input)
        var afterTarget = input
        try Spaces(includesLineBreaks: false).parse(&afterTarget)
        if afterTarget.first == "<" {
            let fullType = try TypeAnnotation().parse(&typeProbe)
            input = typeProbe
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
                let fullType = try TypeAnnotation().parse(&typeProbe)
                input = typeProbe
                return .aliasTypeDecl(visibility: visibility, name: name, targetType: fullType)
            }
            input = pathProbe
            return .aliasDecl(visibility: visibility, name: name, target: segments.joined(separator: "."))
        }
        return .aliasDecl(visibility: visibility, name: name, target: target)
    }
}

/// `[public|private] [sealed] typespec Name [<T, ...>] [for TypeA, TypeB] [= TypespecExpr]`
struct TypespecDeclarationParser: Parser {
    var visibility: LilaVisibility = .private
    var isSealed = false

    func parse(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("typespec").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "typespec name", disallowContextualTypeKeywords: true).parse(&input)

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

/// `[public|private] union Name [<T, ...>] [implements ...] = [|] Variant1(...) | Variant2 [{ ... }]`
struct UnionDeclarationParser: Parser {
    var visibility: LilaVisibility = .private
    var annotations: LilaAnnotations = .empty
    func parse(_ input: inout Substring) throws -> LilaStmt {
        try parseUnion(&input)
    }

    private func parseUnion(_ input: inout Substring) throws -> LilaStmt {
        try Spaces().parse(&input)
        try Keyword("union").parse(&input)
        try Spaces().parse(&input)
        let name = try Name(role: "union name", disallowContextualTypeKeywords: true).parse(&input)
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

        var associatedTypes: [LilaAssociatedTypeBinding] = []
        var methods: [LilaObjectMethod] = []
        var operators: [LilaOperatorDecl] = []
        var blockProbe = input
        try Spaces(includesLineBreaks: true).parse(&blockProbe)
        if blockProbe.first == LilaLexicon.blockOpen {
            input = blockProbe
            (associatedTypes, methods, operators) = try parseUnionMembers(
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
            associatedTypes: associatedTypes,
            methods: methods,
            operators: operators
        )
    }

    private func parseUnionMembers(
        unionName: String,
        variantNames: Set<String>,
        input: inout Substring
    ) throws -> ([LilaAssociatedTypeBinding], [LilaObjectMethod], [LilaOperatorDecl]) {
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
            if input.first == "@" {
                memberAnnotations = try AnnotationListParser(allowNewlinesBetween: true).parse(&input)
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
                if !memberAnnotations.isEmpty {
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
                    throw LilaSyntaxError("duplicate associated type '\(assocName)' in union '\(unionName)'", at: assocPos)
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
                throw LilaSyntaxError("stored fields are not supported on unions; attach fields to variants instead", at: visPos)

            case "mutating":
                throw LilaSyntaxError("mutating methods are not supported on unions; union methods are read-only", at: input)

            case "deinit":
                throw LilaSyntaxError("'deinit' is not supported on unions", at: input)

            case "fn":
                input = kwProbe
                try Spaces().parse(&input)
                let memberPos = input
                if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "init" {
                    throw LilaSyntaxError("'init' is not supported on unions; construct variants directly", at: memberPos)
                }
                if let (nextWord, _) = LilaLexicon.peekWord(input), nextWord == "deinit" {
                    throw LilaSyntaxError("'deinit' is not supported on unions", at: memberPos)
                }
                let methodName = try Name(role: "method name").parse(&input)
                guard !variantNames.contains(methodName) else {
                    throw LilaSyntaxError("method '\(methodName)' in union '\(unionName)' conflicts with variant '\(methodName)'", at: memberPos)
                }
                guard !seenMembers.contains(methodName) else {
                    throw LilaSyntaxError("duplicate member name '\(methodName)' in union '\(unionName)'", at: memberPos)
                }
                seenMembers.insert(methodName)
                let params = try ParamListParser().parse(&input)
                let (returnType, hasExplicitReturnType) = try parseOptionalReturnTypeWithFlag(&input)
                let (body, isSingleExprBody) = try parseFunctionBodyWithFlag(&input, hasExplicitReturnType: hasExplicitReturnType)
                let whereDecls = try parseOptionalWhereClause(&input)
                methods.append(LilaObjectMethod(
                    annotations: memberAnnotations,
                    visibility: explicitVisibility ?? .private,
                    isMutating: false,
                    name: methodName,
                    params: params,
                    returnType: returnType,
                    isSingleExprBody: isSingleExprBody,
                    body: body,
                    whereDecls: whereDecls,
                    docComment: pendingDoc
                ))

            case "operator":
                input = kwProbe
                let opPos = input
                let op = try OperatorSymbolParser().parse(&input)
                let params = try ParamListParser().parse(&input)
                try validateOperatorSignature(op: op, paramCount: params.count, at: opPos)
                let key = ParserOperatorKey(op: op, arity: params.count)
                guard !seenOperators.contains(key) else {
                    throw LilaSyntaxError("duplicate operator '\(op.rawValue)' in union '\(unionName)'", at: opPos)
                }
                seenOperators.insert(key)

                let returnType = try parseRequiredOperatorReturnType(
                    &input,
                    missingArrowMessage: "expected '->' and return type in operator declaration"
                )
                let (body, isSingleExprBody) = try parseFunctionBodyWithFlag(&input, hasExplicitReturnType: true)
                let whereDecls = try parseOptionalWhereClause(&input)
                operators.append(LilaOperatorDecl(
                    annotations: memberAnnotations,
                    visibility: explicitVisibility ?? .private,
                    op: op,
                    params: params,
                    returnType: returnType,
                    isSingleExprBody: isSingleExprBody,
                    body: body,
                    whereDecls: whereDecls,
                    docComment: pendingDoc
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
        return (associatedTypes, methods, operators)
    }

    private func parseVariantFields(_ input: inout Substring) throws -> [LilaStructField] {
        var seenFields = Set<String>()
        return try parseDelimitedList(
            &input,
            open: "(",
            close: ")",
            allowEmpty: true,
            allowTrailingComma: true,
            missingSeparatorError: "expected ',' or ')' in variant field list"
        ) { cursor in
            let fieldPos = cursor
            let fieldName = try Name(role: "field name").parse(&cursor)
            guard !seenFields.contains(fieldName) else {
                throw LilaSyntaxError("duplicate field name '\(fieldName)'", at: fieldPos)
            }
            seenFields.insert(fieldName)
            try Spaces(includesLineBreaks: true).parse(&cursor)
            try Symbol(":").parse(&cursor)
            try Spaces(includesLineBreaks: true).parse(&cursor)
            let fieldType = try TypeAnnotation().parse(&cursor)
            return LilaStructField(name: fieldName, type: fieldType)
        }
    }
}

/// Parses a match arm pattern: `_`, `true`, `false`, int/string literals, `Name`, `Variant(p1, p2)`, or `[Mod.]Union.Variant(p1, p2)`.
struct PatternParser: Parser {
    var multiline = false
    var allowVarBinding = false

    func parse(_ input: inout Substring) throws -> LilaPattern {
        try Spaces(includesLineBreaks: multiline).parse(&input)
        guard let first = input.first else {
            throw LilaSyntaxError("expected pattern", at: input)
        }
        if first == "\"" {
            return .stringLiteral(try StringLiteral().parse(&input))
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
        throw LilaSyntaxError("annotations must appear before '\(keyword)' (e.g. '@sideEffects(none) \(keyword) object ...')", at: input)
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
        if !annotations.isEmpty {
            throw LilaSyntaxError("annotations cannot be applied to 'struct' declarations", at: input)
        }
        return try StructDeclarationParser(visibility: visibility, isLocal: isLocal).parse(&input)
    default:
        throw LilaSyntaxError(invalidTargetMessage, at: input)
    }
}

func parseAfterSynchronizedKeyword(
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

func parseAfterIsolatedKeyword(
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

func parseAfterLocalKeyword(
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

func isAnonymousClosureStart(afterFn: Substring) -> Bool {
    var probe = afterFn
    _ = LilaLexicon.skipSpacesNonThrowing(&probe, includesLineBreaks: true)
    return probe.first == "(" || probe.first == "["
}

func isStatementWhereEligible(_ stmt: LilaStmt) -> Bool {
    switch stmt {
    case .letDecl, .varDecl, .assignment, .memberAssignment, .subscriptAssignment, .expr:
        return true
    case .returnStmt(let expr):
        return expr != nil
    default:
        return false
    }
}

/// Statement dispatcher.
struct StatementParser: Parser {
    var allowStatementWhere: Bool = false

    func parse(_ input: inout Substring) throws -> LilaStmt {
        let parsed = try parseCore(&input)
        if allowStatementWhere && isStatementWhereEligible(parsed) {
            let whereDecls = try parseOptionalStatementWhereClause(&input)
            if !whereDecls.isEmpty {
                return .stmtWithWhere(stmt: parsed, whereDecls: whereDecls)
            }
        }
        return parsed
    }

    private func parseCore(_ input: inout Substring) throws -> LilaStmt {
        var probe = input
        try Spaces().parse(&probe)
        guard let first = probe.first else {
            throw LilaSyntaxError("expected statement, found end of input", at: probe)
        }

        if first == LilaLexicon.blockOpen {
            input = probe
            return .block(try BlockParser().parse(&input))
        }

        if first == "@" {
            if LilaLexicon.peekWord(probe.dropFirst())?.word == "strictness" {
                let level = try parseStrictnessAnnotation(&probe)
                var sameLineProbe = probe
                try Spaces(includesLineBreaks: false).parse(&sameLineProbe)
                if sameLineProbe.first == "@" {
                    if LilaLexicon.peekWord(sameLineProbe.dropFirst())?.word == "strictness" {
                        throw LilaSyntaxError("duplicate '@strictness' annotation", at: sameLineProbe)
                    }
                    throw LilaCompileError.strictnessNotAllowed("'@strictness' cannot be combined with declaration annotations")
                }

                var nextProbe = probe
                try Spaces(includesLineBreaks: true).parse(&nextProbe)
                if nextProbe.first == "@", LilaLexicon.peekWord(nextProbe.dropFirst())?.word == "strictness" {
                    throw LilaSyntaxError("duplicate '@strictness' annotation", at: nextProbe)
                }

                if isInlineBracedModuleHeader(nextProbe) {
                    input = nextProbe
                    var visibility: LilaVisibility? = nil
                    if let (visWord, afterVis) = LilaLexicon.peekWord(input),
                       visWord == "public" || visWord == "private" || visWord == "fileprivate" {
                        switch visWord {
                        case "public": visibility = .public
                        case "private": visibility = .private
                        case "fileprivate": visibility = .fileprivate
                        default: break
                        }
                        input = afterVis
                        try Spaces().parse(&input)
                    }
                    return try ModuleDeclarationParser(visibility: visibility, strictness: level).parse(&input)
                }

                if let slFirst = sameLineProbe.first, !slFirst.isNewline, slFirst != ";", slFirst != LilaLexicon.blockClose {
                    throw LilaCompileError.strictnessNotAllowed(
                        "'@strictness' can only be applied at the top of a file or on an inline 'module' declaration"
                    )
                }

                input = probe
                return .strictnessDirective(level)
            }
            let savedInput = input
            let annotations = try AnnotationListParser(allowNewlinesBetween: true).parse(&probe)
            var checkTarget = probe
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
            } else {
                input = probe
                var visibility: LilaVisibility = .private
                if let (visWord, afterVis) = LilaLexicon.peekWord(input),
                   visWord == "public" || visWord == "private" || visWord == "fileprivate" {
                    switch visWord {
                    case "public": visibility = .public
                    case "private": visibility = .private
                    case "fileprivate": visibility = .fileprivate
                    default: break
                    }
                    input = afterVis
                    try Spaces().parse(&input)
                }
                guard let targetFirst = input.first, LilaLexicon.isIdentifierStart(targetFirst),
                      let (targetWord, rest) = LilaLexicon.peekWord(input) else {
                    throw LilaSyntaxError("expected 'fn', 'comptime fn', 'object', or 'union' after annotation", at: input)
                }
                switch targetWord {
                case "fn":
                    return try FuncDeclarationParser(visibility: visibility, annotations: annotations, isComptime: false, allowClosure: !hasExplicitVis).parse(&input)
                case "comptime":
                    var afterComptime = rest
                    try Spaces().parse(&afterComptime)
                    guard LilaLexicon.peekWord(afterComptime)?.word == "fn" else {
                        throw LilaSyntaxError("annotations can only be applied to 'fn', 'comptime fn', 'object', or 'union' declarations", at: input)
                    }
                    return try FuncDeclarationParser(visibility: visibility, annotations: annotations, isComptime: true).parse(&input)
                case "object":
                    return try ObjectDeclarationParser(visibility: visibility, annotations: annotations).parse(&input)
                case "union":
                    return try UnionDeclarationParser(visibility: visibility, annotations: annotations).parse(&input)
                case "synchronized":
                    return try parseAfterSynchronizedKeyword(visibility: visibility, annotations: annotations, input: &input)
                case "isolated":
                    return try parseAfterIsolatedKeyword(visibility: visibility, annotations: annotations, input: &input)
                case "local":
                    return try parseAfterLocalKeyword(visibility: visibility, annotations: annotations, input: &input)
                default:
                    throw LilaSyntaxError("annotations can only be applied to 'fn', 'comptime fn', 'object', or 'union' declarations", at: input)
                }
            }
        }

        if LilaLexicon.isIdentifierStart(first) {
            var wordProbe = probe
            let word = try Word().parse(&wordProbe)

            if word == "public" || word == "private" || word == "fileprivate" {
                let visibility: LilaVisibility
                switch word {
                case "public": visibility = .public
                case "fileprivate": visibility = .fileprivate
                default: visibility = .private
                }
                input = wordProbe
                try Spaces().parse(&input)
                if input.first == "@" {
                    throw LilaSyntaxError("annotations must appear before '\(word)' (e.g. '@pure \(word) fn ...')", at: input)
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
                    if LilaLexicon.peekWord(afterComptime)?.word == "fn" {
                        return try FuncDeclarationParser(visibility: visibility, annotations: .empty, isComptime: true).parse(&input)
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
                    try Spaces().parse(&targetProbe)
                    guard let sealedNext = targetProbe.first, LilaLexicon.isIdentifierStart(sealedNext) else {
                        throw LilaSyntaxError("'sealed' must precede 'typespec'", at: targetProbe)
                    }
                    var nextProbe = targetProbe
                    let sealedTarget = try Word().parse(&nextProbe)
                    guard sealedTarget == "typespec" else {
                        throw LilaSyntaxError("'sealed' can only modify 'typespec'", at: targetProbe)
                    }
                    input = targetProbe
                    return try TypespecDeclarationParser(visibility: visibility, isSealed: true).parse(&input)
                case "module":
                    return try ModuleDeclarationParser(visibility: visibility).parse(&input)
                default:
                    throw LilaSyntaxError("'\(word)' cannot modify '\(targetWord)'", at: input)
                }
            }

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
                    break
                }
                return try FuncDeclarationParser().parse(&input)
            case "comptime":
                var afterComptime = wordProbe
                try Spaces().parse(&afterComptime)
                if LilaLexicon.peekWord(afterComptime)?.word == "fn" {
                    return try FuncDeclarationParser(annotations: .empty, isComptime: true).parse(&input)
                }
                if afterComptime.first == LilaLexicon.blockOpen {
                    input = afterComptime
                    return .comptimeBlock(try BlockParser().parse(&input))
                }
                break
            case "compileError":
                break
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
                break
            case "synchronized": return try parseAfterSynchronizedKeyword(visibility: .private, annotations: .empty, input: &input)
            case "isolated":
                var afterIso = wordProbe
                try Spaces().parse(&afterIso)
                let nextAfterIso = LilaLexicon.peekWord(afterIso)?.word
                if nextAfterIso == "object" || nextAfterIso == "synchronized" {
                    return try parseAfterIsolatedKeyword(visibility: .private, annotations: .empty, input: &input)
                }
                throw LilaSyntaxError("'isolated' can only be used on object fields/methods or on 'isolated object'", at: probe)
            case "newtype": return try NewtypeDeclarationParser().parse(&input)
            case "alias": return try AliasDeclarationParser().parse(&input)
            case "typespec": return try TypespecDeclarationParser(isSealed: false).parse(&input)
            case "module": return try ModuleDeclarationParser(visibility: nil).parse(&input)
            case "open": return try OpenDeclarationParser().parse(&input)
            case "sealed":
                try Spaces().parse(&wordProbe)
                guard let nextFirst = wordProbe.first, LilaLexicon.isIdentifierStart(nextFirst) else {
                    throw LilaSyntaxError("'sealed' must precede 'typespec'", at: wordProbe)
                }
                var nextProbe = wordProbe
                let targetKw = try Word().parse(&nextProbe)
                switch targetKw {
                case "typespec":
                    input = wordProbe
                    return try TypespecDeclarationParser(isSealed: true).parse(&input)
                default:
                    throw LilaSyntaxError("'sealed' can only modify 'typespec'", at: wordProbe)
                }
            case "mutating":
                throw LilaSyntaxError("'mutating' can only be used inside a type or 'typespec' declaration", at: probe)
            case "implements":
                throw LilaSyntaxError("'implements' can only be used in type declarations", at: probe)
            case "deinit":
                throw LilaSyntaxError("'deinit' can only be used inside a 'struct' or 'object' declaration", at: probe)
            case "operator":
                throw LilaSyntaxError("'operator' can only be used inside 'typespec' or 'object'", at: probe)
            case "else":
                throw LilaSyntaxError(
                    "'else' must follow the closing '\(LilaLexicon.blockClose)' of an 'if' block on the same line",
                    at: probe
                )
            case "where":
                throw LilaSyntaxError(
                    "'where' must immediately follow a callable or object declaration",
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
            } else if case .subscriptAccess(let target, let index) = expr {
                return .subscriptAssignment(target: target, index: index, value: val)
            } else if case .rangeSlice = expr {
                throw LilaSyntaxError("cannot assign to a read-only bracket slice; use '.mutSlice(...)' for mutable sub-views", at: probe)
            } else if case .selfRef = expr {
                throw LilaSyntaxError("cannot assign directly to 'self'", at: probe)
            } else {
                throw LilaSyntaxError("invalid assignment target", at: probe)
            }
        }
        return .expr(expr)
    }
}

