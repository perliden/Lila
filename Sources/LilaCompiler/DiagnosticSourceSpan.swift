// DiagnosticSourceSpan.swift
//
// Token-accurate source-span localization for compile-time and runtime
// diagnostics. Uses the lexer's exact token spans plus a compact anchor
// projection of the offending expression/statement so diagnostics can point at
// the offending token/expression without enlarging AST value frames.

import Foundation

struct DiagnosticSourceFile {
    let source: String
    let tokens: [LilaToken]

    // Line indexes are only needed when token-anchor localization actually
    // runs, so DiagnosticSourceIndex does not eagerly copy/index every source
    // (including the entire stdlib) on each compilation.
    init(source: String, tokens: [LilaToken]) {
        self.source = source
        self.tokens = tokens
    }
}

/// Immutable per-compilation source/token lookup used by the checker and VM.
/// Backed by the module tree's overlay dictionaries so constructing an index does
/// not materialize/copy the entire stdlib source/token map; files are resolved
/// lazily only when a diagnostic is actually localized.
final class DiagnosticSourceIndex: Sendable {
    private let sources: LilaOverlayDictionary<String, String>
    private let tokens: LilaOverlayDictionary<String, [LilaToken]>

    init(sources: [String: String], tokens: [String: [LilaToken]]) {
        self.sources = LilaOverlayDictionary(sources)
        self.tokens = LilaOverlayDictionary(tokens)
    }

    init(moduleTree: LilaModuleTree) {
        self.sources = moduleTree.fileSources
        self.tokens = moduleTree.fileTokens
    }

    static let empty = DiagnosticSourceIndex(sources: [:], tokens: [:])

    var files: [String: DiagnosticSourceFile] {
        var built: [String: DiagnosticSourceFile] = [:]
        for (file, source) in sources {
            guard let fileTokens = tokens[file], !fileTokens.isEmpty else { continue }
            built[file] = DiagnosticSourceFile(source: source, tokens: fileTokens)
        }
        return built
    }

    private func file(for region: SourceSpan) -> DiagnosticSourceFile? {
        if let file = region.file {
            guard let source = sources[file],
                  let fileTokens = tokens[file], !fileTokens.isEmpty else {
                return nil
            }
            return DiagnosticSourceFile(source: source, tokens: fileTokens)
        }
        if let source = sources["main.lila"],
           let fileTokens = tokens["main.lila"], !fileTokens.isEmpty {
            return DiagnosticSourceFile(source: source, tokens: fileTokens)
        }
        var bestFile: String?
        var bestSource: String?
        var bestTokens: [LilaToken]?
        for (file, source) in sources {
            guard let fileTokens = tokens[file], !fileTokens.isEmpty else { continue }
            if let currentTokens = bestTokens {
                if fileTokens.count < currentTokens.count ||
                    (fileTokens.count == currentTokens.count && file < (bestFile ?? "")) {
                    bestFile = file
                    bestSource = source
                    bestTokens = fileTokens
                }
            } else {
                bestFile = file
                bestSource = source
                bestTokens = fileTokens
            }
        }
        guard let source = bestSource, let fileTokens = bestTokens else { return nil }
        return DiagnosticSourceFile(source: source, tokens: fileTokens)
    }

    private static func normalizeNumeric(_ raw: String) -> String {
        raw.replacingOccurrences(of: "_", with: "").lowercased()
    }

    private func regionTokenIndices(in file: DiagnosticSourceFile, region: SourceSpan) -> [Int] {
        let start = region.utf8Offset
        let end = region.utf8Offset + region.length
        var result: [Int] = []
        result.reserveCapacity(64)
        for (idx, tok) in file.tokens.enumerated() {
            if tok.kind == .eof { break }
            if tok.kind == .newline || tok.kind == .docComment("") { continue }
            if case .docComment = tok.kind { continue }
            let tokStart = tok.span.utf8Offset
            let tokEnd = tokStart + tok.span.length
            if region.length > 0 {
                if tokStart >= start && tokEnd <= end {
                    result.append(idx)
                }
            } else if tok.span.line == region.line && tok.span.column >= region.column {
                result.append(idx)
            }
        }
        return result
    }

    func locate(expr: LilaExpr, in region: SourceSpan, searchStartOffset: Int?) -> SourceSpan? {
        let anchors = Self.anchors(for: expr)
        return locate(anchors: anchors, in: region, searchStartOffset: searchStartOffset, allowPartial: true)
    }

    func locate(stmt: LilaStmt, in region: SourceSpan, searchStartOffset: Int?) -> SourceSpan? {
        let anchors = Self.anchors(for: stmt)
        return locate(anchors: anchors, in: region, searchStartOffset: searchStartOffset, allowPartial: true)
    }

    /// Last-resort locator for declaration/header diagnostics that are raised
    /// before an expression is checked: match quoted identifiers/type names or
    /// literals from the diagnostic message against tokens in the region.
    func locate(diagnosticMessage message: String, in region: SourceSpan, searchStartOffset: Int?) -> SourceSpan? {
        var segments: [String] = []
        var current = ""
        var inQuote = false
        for ch in message {
            if ch == "'" {
                if inQuote {
                    if !current.isEmpty { segments.append(current) }
                    current = ""
                }
                inQuote.toggle()
            } else if inQuote {
                current.append(ch)
            }
        }
        for segment in segments {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let anchors = Self.anchors(fromDiagnosticSegment: trimmed)
            guard !anchors.isEmpty else { continue }
            if let span = locate(
                anchors: anchors,
                in: region,
                searchStartOffset: searchStartOffset,
                allowPartial: true
            ) {
                return span
            }
            for anchor in anchors {
                if let span = locate(
                    anchors: [anchor],
                    in: region,
                    searchStartOffset: searchStartOffset,
                    allowPartial: false
                ) {
                    return span
                }
            }
        }
        return nil
    }

    private static func anchors(fromDiagnosticSegment segment: String) -> [DiagnosticAnchor] {
        if segment.allSatisfy({ $0.isNumber }) {
            return [DiagnosticAnchor(.number(normalizeNumeric(segment)))]
        }
        if let first = segment.first, first == "-", segment.dropFirst().allSatisfy({ $0.isNumber }) {
            return [DiagnosticAnchor(.symbol("-")), DiagnosticAnchor(.number(normalizeNumeric(String(segment.dropFirst()))))]
        }
        var identifier = ""
        var fallback: [DiagnosticAnchor] = []
        for ch in segment {
            if ch.isLetter || ch.isNumber || ch == "_" {
                identifier.append(ch)
            } else {
                if !identifier.isEmpty {
                    fallback.append(DiagnosticAnchor(.word(identifier)))
                    identifier = ""
                }
            }
        }
        if !identifier.isEmpty {
            fallback.append(DiagnosticAnchor(.word(identifier)))
        }
        return fallback
    }

    private func locate(
        anchors: [DiagnosticAnchor],
        in region: SourceSpan,
        searchStartOffset: Int?,
        allowPartial: Bool
    ) -> SourceSpan? {
        guard !anchors.isEmpty, let file = file(for: region) else { return nil }
        let indices = regionTokenIndices(in: file, region: region)
        guard !indices.isEmpty else { return nil }
        let tokens = file.tokens

        func tryMatch(startPos: Int) -> (endPos: Int, skipped: Int)? {
            var ai = 0
            var pos = startPos
            var skipped = 0
            while ai < anchors.count && pos < indices.count {
                let tok = tokens[indices[pos]]
                if anchors[ai].matches(tok) {
                    ai += 1
                    if ai == anchors.count {
                        return (indices[pos], skipped)
                    }
                } else {
                    skipped += 1
                }
                pos += 1
            }
            return nil
        }

        func score(startIdx: Int, endIdx: Int, skipped: Int) -> Int {
            var score = -skipped * 12
            if let searchStartOffset, tokens[startIdx].span.utf8Offset >= searchStartOffset {
                score += 10
            }
            let startLine = tokens[startIdx].span.line
            let endLine = tokens[endIdx].span.endLine
            if endLine > startLine {
                score -= (endLine - startLine) * 30
            }
            if startIdx > 0 {
                let prev = tokens[startIdx - 1]
                switch prev.kind {
                case .operatorSymbol(":="), .operatorSymbol("="),
                     .keyword("return"), .lParen, .comma, .lBracket,
                     .operatorSymbol("+"), .operatorSymbol("-"), .operatorSymbol("*"),
                     .operatorSymbol("/"), .operatorSymbol("=="), .operatorSymbol("!="),
                     .operatorSymbol("|>"):
                    score += 14
                case .keyword("let"), .keyword("var"), .keyword("fn"),
                     .keyword("for"), .keyword("in"), .keyword("struct"),
                     .keyword("object"), .keyword("union"), .keyword("newtype"),
                     .keyword("typespec"):
                    score -= 24
                case .colon:
                    score += 6
                default:
                    break
                }
            }
            if endIdx + 1 < tokens.count {
                let next = tokens[endIdx + 1]
                switch next.kind {
                case .colon, .operatorSymbol(":="):
                    score -= 12
                default:
                    break
                }
            }
            return score
        }

        var best: (start: Int, end: Int, score: Int)?
        for pos in 0..<indices.count {
            let tok = tokens[indices[pos]]
            guard anchors[0].matches(tok) else { continue }
            guard let match = tryMatch(startPos: pos) else { continue }
            let s = score(startIdx: indices[pos], endIdx: match.endPos, skipped: match.skipped)
            if best == nil || s > best!.score || (s == best!.score && indices[pos] < best!.start) {
                best = (indices[pos], match.endPos, s)
            }
        }
        if best == nil && allowPartial, let firstAnchor = anchors.first {
            for pos in 0..<indices.count {
                let tok = tokens[indices[pos]]
                if firstAnchor.matches(tok) {
                    let s = score(startIdx: indices[pos], endIdx: indices[pos], skipped: 0)
                    if best == nil || s > best!.score {
                        best = (indices[pos], indices[pos], s)
                    }
                }
            }
        }
        guard let best else { return nil }
        let startSpan = tokens[best.start].span
        let endSpan = tokens[best.end].span
        var endOffset = endSpan.utf8Offset + endSpan.length
        var endLine = endSpan.endLine
        var endColumn = endSpan.endColumn
        // Include immediately following closing delimiters for call/subscript expressions.
        if Self.endsWithClosingDelimiter(anchors: anchors) {
            var probe = best.end + 1
            while probe < tokens.count {
                let next = tokens[probe]
                if case .rParen = next.kind {
                    endOffset = next.span.utf8Offset + next.span.length
                    endLine = next.span.endLine
                    endColumn = next.span.endColumn
                    probe += 1
                    continue
                }
                if case .rBracket = next.kind {
                    endOffset = next.span.utf8Offset + next.span.length
                    endLine = next.span.endLine
                    endColumn = next.span.endColumn
                    probe += 1
                    continue
                }
                break
            }
        }
        return SourceSpan(
            file: startSpan.file ?? region.file,
            line: startSpan.line,
            column: startSpan.column,
            length: max(0, endOffset - startSpan.utf8Offset),
            endLine: endLine,
            endColumn: endColumn,
            utf8Offset: startSpan.utf8Offset
        )
    }

    private static func endsWithClosingDelimiter(anchors: [DiagnosticAnchor]) -> Bool {
        anchors.last?.closingDelimiter == true
    }

    // MARK: - Expression Anchor Projection

    struct DiagnosticAnchor {
        enum Kind: Equatable {
            case word(String)
            case number(String)
            case string(String)
            case symbol(String)
        }

        let kind: Kind
        let closingDelimiter: Bool

        init(_ kind: Kind, closingDelimiter: Bool = false) {
            self.kind = kind
            self.closingDelimiter = closingDelimiter
        }

        func matches(_ token: LilaToken) -> Bool {
            switch kind {
            case .word(let value):
                switch token.kind {
                case .identifier, .keyword, .operatorSymbol:
                    return token.lexeme == value
                default:
                    return false
                }
            case .number(let value):
                switch token.kind {
                case .intLiteral(let raw), .floatLiteral(let raw):
                    return DiagnosticSourceIndex.normalizeNumeric(raw) == value
                default:
                    return false
                }
            case .string(let value):
                if case .stringLiteral(let raw) = token.kind { return raw == value }
                return false
            case .symbol(let value):
                switch token.kind {
                case .stringLiteral, .docComment, .newline, .eof:
                    return false
                default:
                    return token.lexeme == value
                }
            }
        }
    }

    private static func lastPathComponent(_ name: String) -> String {
        let display = LilaDiagnosticFormatting.displayName(name)
        let baseBeforeGeneric = display.split(separator: "<", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? display
        return baseBeforeGeneric.split(separator: ".").last.map(String.init) ?? baseBeforeGeneric
    }

    private static func numericAnchors(_ raw: String) -> [DiagnosticAnchor] {
        if raw.hasPrefix("-") {
            let rest = String(raw.dropFirst())
            return [DiagnosticAnchor(.symbol("-"))] + numericAnchors(rest)
        }
        let norm = normalizeNumeric(raw)
        return [DiagnosticAnchor(.number(norm))]
    }

    private static func anchors(for expr: LilaExpr) -> [DiagnosticAnchor] {
        switch expr {
        case .intLiteral(let raw):
            return numericAnchors(raw)
        case .floatLiteral(let raw):
            return numericAnchors(raw)
        case .int8(let v): return numericAnchors(String(v))
        case .int16(let v): return numericAnchors(String(v))
        case .int32(let v): return numericAnchors(String(v))
        case .int64(let v): return numericAnchors(String(v))
        case .uint8(let v): return numericAnchors(String(v))
        case .uint16(let v): return numericAnchors(String(v))
        case .uint32(let v): return numericAnchors(String(v))
        case .uint64(let v): return numericAnchors(String(v))
        case .float32(let v): return numericAnchors(String(v))
        case .float64(let v): return numericAnchors(String(v))
        case .string(let s):
            return [DiagnosticAnchor(.string(s))]
        case .interpolatedString(let parts):
            var result = [DiagnosticAnchor(.word("fmt"))]
            for part in parts {
                switch part {
                case .literal(let text): result.append(DiagnosticAnchor(.string(text)))
                case .expression(let inner, _): result.append(contentsOf: anchors(for: inner))
                }
            }
            return result
        case .boolean(let b):
            return [DiagnosticAnchor(.word(b ? "true" : "false"))]
        case .selfRef:
            return [DiagnosticAnchor(.word("self"))]
        case .variable(let name):
            if name.hasPrefix("$__") || name.hasPrefix("__") { return [] }
            return [DiagnosticAnchor(.word(lastPathComponent(name)))]
        case .functionRef(let name):
            return [DiagnosticAnchor(.word(lastPathComponent(name)))]
        case .methodReference(let key):
            return [DiagnosticAnchor(.word(lastPathComponent(key)))]
        case .memberAccess(let target, let member):
            var result = anchors(for: target)
            if !member.isEmpty && member.allSatisfy({ $0.isNumber }) {
                result.append(DiagnosticAnchor(.number(member)))
            } else {
                result.append(DiagnosticAnchor(.word(member)))
            }
            return result
        case .methodCall(let target, let method, let args),
             .genericMethodCall(let target, let method, _, let args):
            var result = anchors(for: target)
            result.append(DiagnosticAnchor(.word(method)))
            for arg in args { result.append(contentsOf: anchors(for: arg.expr)) }
            if let last = result.indices.last { result[last] = DiagnosticAnchor(result[last].kind, closingDelimiter: true) }
            return result
        case .qualifiedGenericCall(let typeName, _, let method, _, let args):
            var result = [DiagnosticAnchor(.word(typeName)), DiagnosticAnchor(.word(method))]
            for arg in args { result.append(contentsOf: anchors(for: arg.expr)) }
            if let last = result.indices.last { result[last] = DiagnosticAnchor(result[last].kind, closingDelimiter: true) }
            return result
        case .call(let name, let args):
            if name.hasPrefix("__") { return args.flatMap { anchors(for: $0.expr) } }
            var result = [DiagnosticAnchor(.word(lastPathComponent(name)))]
            for arg in args { result.append(contentsOf: anchors(for: arg.expr)) }
            if let last = result.indices.last { result[last] = DiagnosticAnchor(result[last].kind, closingDelimiter: true) }
            return result
        case .genericCall(let name, _, let args):
            if name.hasPrefix("__") { return args.flatMap { anchors(for: $0.expr) } }
            var result = [DiagnosticAnchor(.word(lastPathComponent(name)))]
            for arg in args { result.append(contentsOf: anchors(for: arg.expr)) }
            if let last = result.indices.last { result[last] = DiagnosticAnchor(result[last].kind, closingDelimiter: true) }
            return result
        case .callValue(let callee, let args):
            var result = anchors(for: callee)
            for arg in args { result.append(contentsOf: anchors(for: arg.expr)) }
            if let last = result.indices.last { result[last] = DiagnosticAnchor(result[last].kind, closingDelimiter: true) }
            return result
        case .unary(let op, let operand):
            let symbol: String
            switch op {
            case .negate: symbol = "-"
            case .not: symbol = "not"
            case .bitNot: symbol = "bitNot"
            }
            return [DiagnosticAnchor(.symbol(symbol))] + anchors(for: operand)
        case .binary(let op, let lhs, let rhs):
            return anchors(for: lhs) + [DiagnosticAnchor(.symbol(op.symbol))] + anchors(for: rhs)
        case .numericConvert(let target, let inner):
            let name = lastPathComponent(target.descriptionName)
            return [DiagnosticAnchor(.word(name))] + anchors(for: inner)
        case .tupleLiteral(let elements), .arrayLiteral(let elements), .unopenedArrayLiteral(let elements):
            return elements.flatMap { anchors(for: $0) }
        case .subscriptAccess(let target, let index):
            var result = anchors(for: target) + anchors(for: index)
            if let last = result.indices.last { result[last] = DiagnosticAnchor(result[last].kind, closingDelimiter: true) }
            return result
        case .rangeExpr(let start, let end, let isInclusive):
            return anchors(for: start) + [DiagnosticAnchor(.symbol(isInclusive ? ".." : "..<"))] + anchors(for: end)
        case .rangeSlice(let target, let start, let end, _):
            return anchors(for: target) + (start.map { anchors(for: $0) } ?? []) + (end.map { anchors(for: $0) } ?? [])
        case .intrinsicCall(_, _, let args), .constructBuffer(let args, _):
            return args.flatMap { anchors(for: $0) }
        case .constructObjectDirect(_, let fields):
            return fields.flatMap { anchors(for: $0.expr) }
        case .comptimeExpr(let inner):
            return [DiagnosticAnchor(.word("comptime"))] + anchors(for: inner)
        case .compileError(let msg):
            return [DiagnosticAnchor(.word("compileError"))] + anchors(for: msg)
        case .reflectCall(let method, _, let args):
            return [DiagnosticAnchor(.word("reflect")), DiagnosticAnchor(.word(method))] + args.flatMap { anchors(for: $0) }
        case .take(let inner):
            return [DiagnosticAnchor(.word("take"))] + anchors(for: inner)
        case .mutBorrow(let inner):
            return [DiagnosticAnchor(.word("mut"))] + anchors(for: inner)
        case .allocPointer(_, let value):
            return anchors(for: value)
        case .convertPointer(_, let inner):
            return anchors(for: inner)
        case .invocation(let inner):
            return [DiagnosticAnchor(.word("invocation"))] + anchors(for: inner)
        case .createInvocation(_, let args, _, _):
            return args.flatMap { anchors(for: $0) }
        case .tryExpr(let inner, _):
            return [DiagnosticAnchor(.word("try"))] + anchors(for: inner)
        case .qualifiedVariant(_, _, let variant, let args):
            return [DiagnosticAnchor(.word(variant))] + (args?.flatMap { anchors(for: $0.expr) } ?? [])
        case .variantCandidates(_, let variant, let args):
            return [DiagnosticAnchor(.word(variant))] + (args?.flatMap { anchors(for: $0.expr) } ?? [])
        case .constructUnion(_, let variant, let args):
            return [DiagnosticAnchor(.word(variant))] + args.flatMap { anchors(for: $0.expr) }
        case .optionalTake(let target, _):
            return anchors(for: target)
        case .closureExpr(_, _, _, _, _, let body):
            return statementAnchors(body)
        case .loweredClosure(_, _, _, _, _, let body):
            return statementAnchors(body)
        }
    }

    private static func statementAnchors(_ stmts: [LilaStmt]) -> [DiagnosticAnchor] {
        for stmt in stmts {
            let anchors = anchors(for: stmt)
            if !anchors.isEmpty { return anchors }
        }
        return []
    }

    private static func anchors(for stmt: LilaStmt) -> [DiagnosticAnchor] {
        switch stmt {
        case .documented(_, let inner):
            return anchors(for: inner)
        case .allowWarnings(let payload):
            return anchors(for: payload.stmt)
        case .letDecl(_, let name, _, let value):
            return [DiagnosticAnchor(.word(name))] + anchors(for: value)
        case .letDestructure(_, let pattern, _, let value):
            return patternAnchors(pattern) + anchors(for: value)
        case .varDecl(let name, _, let value):
            return [DiagnosticAnchor(.word(name))] + anchors(for: value)
        case .assignment(let name, let value):
            return [DiagnosticAnchor(.word(name))] + anchors(for: value)
        case .memberAssignment(let target, let member, let value):
            var result = anchors(for: target) + [DiagnosticAnchor(.word(member))]
            result.append(contentsOf: anchors(for: value))
            return result
        case .subscriptAssignment(let target, let index, let value):
            return anchors(for: target) + anchors(for: index) + anchors(for: value)
        case .ifElse(let cond, _, _, _), .whileLoop(let cond, _):
            return anchors(for: cond)
        case .forLoop(_, let start, let end, _), .forRangeLoop(_, let start, let end, _, _):
            return anchors(for: start) + anchors(for: end)
        case .forEachLoop(_, _, let collection, _), .forEachPatternLoop(_, _, let collection, _):
            return anchors(for: collection)
        case .returnStmt(let expr):
            return expr.map { anchors(for: $0) } ?? []
        case .expr(let expr):
            return anchors(for: expr)
        case .stmtWithWhere(let inner, _):
            return anchors(for: inner)
        case .block(let body), .comptimeBlock(let body):
            return statementAnchors(body)
        case .closureDecl(_, let name, _, _, _, _, _, _):
            return [DiagnosticAnchor(.word(name))]
        case .funcDecl(_, _, _, let name, _, _, _, _, _, _):
            return [DiagnosticAnchor(.word(name))]
        case .matchStmt(let subject, _):
            return anchors(for: subject)
        case .comptimeIf(let payload):
            return payload.branches.first.map { anchors(for: $0.condition) } ?? []
        case .comptimeMatch(let payload):
            return anchors(for: payload.subject)
        case .strictnessDirective, .moduleHeader, .moduleDecl, .openDecl, .breakStmt, .continueStmt,
             .structDecl, .unionDecl, .objectDecl, .newtypeDecl, .aliasDecl,
             .aliasTypeDecl, .genericAliasDecl, .typespecDecl:
            return []
        }
    }

    private static func patternAnchors(_ pattern: LilaPattern) -> [DiagnosticAnchor] {
        switch pattern {
        case .identifier(let name), .binding(let name), .mutableBinding(let name):
            return [DiagnosticAnchor(.word(name))]
        case .tuple(let subs):
            return subs.flatMap(patternAnchors)
        case .variant(_, let name, let subs):
            return [DiagnosticAnchor(.word(name))] + subs.flatMap(patternAnchors)
        case .intLiteral(let v):
            return numericAnchors(String(v))
        case .boolLiteral(let b):
            return [DiagnosticAnchor(.word(b ? "true" : "false"))]
        case .stringLiteral(let s):
            return [DiagnosticAnchor(.string(s))]
        case .wildcard:
            return [DiagnosticAnchor(.word("_"))]
        }
    }

    // MARK: - Runtime Trap Localization

    /// Returns the token span of the instruction/trap that failed inside the
    /// named function, searching all retained source files.
    func locateRuntimeFailure(
        functionName: String,
        error: LilaRuntimeError,
        op: BytecodeOp,
        occurrence: Int = 1,
        argumentHints: [String] = []
    ) -> SourceSpan? {
        let display = LilaDiagnosticFormatting.callableDisplayName(functionName)
        let simpleName = Self.lastPathComponent(display)
        guard !simpleName.isEmpty else { return nil }
        for file in files.values.sorted(by: { ($0.tokens.first?.span.file ?? "") < ($1.tokens.first?.span.file ?? "") }) {
            if let bodyRange = functionBodyRange(named: simpleName, operatorDisplay: display, in: file) {
                let isIndexTrap: Bool = {
                    if case .trap(let msg) = error.kind { return msg.contains("index out of bounds") }
                    return false
                }()
                if isIndexTrap {
                    for hint in argumentHints {
                        let anchors = [DiagnosticAnchor(.symbol("["))] + Self.numericAnchors(hint)
                        if let span = locateInTokenIndices(
                            anchors: anchors,
                            file: file,
                            indices: bodyRange,
                            occurrence: 1,
                            requireSubscriptBracket: true
                        ) {
                            return span
                        }
                    }
                    if let span = locateInTokenIndices(
                        anchors: [DiagnosticAnchor(.symbol("["))],
                        file: file,
                        indices: bodyRange,
                        occurrence: occurrence,
                        requireSubscriptBracket: true
                    ) {
                        return span
                    }
                }
                let anchors = runtimeAnchors(error: error, op: op, functionDisplay: display)
                let requireAdjacent: Bool = {
                    if case .numericConvert = op { return true }
                    return false
                }()
                if !anchors.isEmpty,
                   let span = locateInTokenIndices(
                       anchors: anchors,
                       file: file,
                       indices: bodyRange,
                       occurrence: occurrence,
                       requireAdjacent: requireAdjacent
                   ) {
                    return span
                }
                if let first = bodyRange.first, let last = bodyRange.last {
                    let s = file.tokens[first].span
                    let e = file.tokens[last].span
                    return SourceSpan(
                        file: s.file,
                        line: s.line,
                        column: s.column,
                        length: max(0, (e.utf8Offset + e.length) - s.utf8Offset),
                        endLine: e.endLine,
                        endColumn: e.endColumn,
                        utf8Offset: s.utf8Offset
                    )
                }
            }
        }
        return nil
    }

    private func functionBodyRange(named name: String, operatorDisplay: String, in file: DiagnosticSourceFile) -> [Int]? {
        let tokens = file.tokens
        if let opRange = operatorDisplay.range(of: "operator ") {
            let symbol = String(operatorDisplay[opRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            for idx in 0..<tokens.count {
                if tokens[idx].lexeme == "operator" {
                    if idx + 1 < tokens.count, tokens[idx + 1].lexeme == symbol {
                        return braceRange(startingAfter: idx + 1, tokens: tokens)
                    }
                }
            }
        }
        for idx in 0..<tokens.count {
            if tokens[idx].kind == .keyword("fn"),
               idx + 1 < tokens.count,
               tokens[idx + 1].lexeme == name {
                return braceRange(startingAfter: idx + 1, tokens: tokens)
            }
        }
        for idx in 0..<tokens.count where tokens[idx].lexeme == name {
            if let range = braceRange(startingAfter: idx, tokens: tokens) { return range }
        }
        return nil
    }

    private func braceRange(startingAfter start: Int, tokens: [LilaToken]) -> [Int]? {
        var idx = start + 1
        while idx < tokens.count {
            if case .lBrace = tokens[idx].kind { break }
            if case .rBrace = tokens[idx].kind { return nil }
            switch tokens[idx].kind {
            case .keyword("fn"), .keyword("object"), .keyword("struct"), .keyword("union"):
                if idx > start + 2 { return nil }
            default:
                break
            }
            idx += 1
        }
        guard idx < tokens.count else { return nil }
        var depth = 0
        var result: [Int] = []
        let bodyStart = idx + 1
        while idx < tokens.count {
            let tok = tokens[idx]
            switch tok.kind {
            case .lBrace:
                depth += 1
                if depth > 1 { result.append(idx) }
            case .rBrace:
                depth -= 1
                if depth == 0 {
                    return result.isEmpty ? nil : result
                }
                result.append(idx)
            default:
                if depth >= 1, idx >= bodyStart { result.append(idx) }
            }
            idx += 1
        }
        return nil
    }

    private func runtimeAnchors(error: LilaRuntimeError, op: BytecodeOp, functionDisplay: String) -> [DiagnosticAnchor] {
        if case .binary(_, let binOp, _, _) = op {
            return [DiagnosticAnchor(.symbol(binOp.symbol))]
        }
        if case .unary(_, let unaryOp, _) = op {
            switch unaryOp {
            case .negate: return [DiagnosticAnchor(.symbol("-"))]
            case .not: return [DiagnosticAnchor(.word("not"))]
            case .bitNot: return [DiagnosticAnchor(.word("bitNot"))]
            }
        }
        if case .numericConvert(_, let target, _) = op {
            return [
                DiagnosticAnchor(.word(Self.lastPathComponent(target.lilaDiagnosticName))),
                DiagnosticAnchor(.symbol("(")),
            ]
        }
        if case .intrinsic(_, let intrinsicOp, _, _) = op {
            let bracketOps: [IRIntrinsic] = [
                .bufGet, .bufSetMut, .bufSet, .bufClear, .bufClearMut, .bufAt, .bufAtMut, .bufSwap
            ]
            if bracketOps.contains(intrinsicOp) {
                return [DiagnosticAnchor(.symbol("["))]
            }
            if intrinsicOp == .trap {
                if case .trap(let msg) = error.kind {
                    if msg.contains("index out of bounds") {
                        return [DiagnosticAnchor(.symbol("["))]
                    }
                    return [DiagnosticAnchor(.string(msg)), DiagnosticAnchor(.word("panic")), DiagnosticAnchor(.word("trap"))]
                }
                return [DiagnosticAnchor(.word("panic")), DiagnosticAnchor(.word("trap"))]
            }
            return []
        }
        switch error.kind {
        case .divisionByZero:
            return [DiagnosticAnchor(.symbol("/")), DiagnosticAnchor(.word("div")), DiagnosticAnchor(.word("mod"))]
        case .integerOverflow:
            return [DiagnosticAnchor(.symbol("+")), DiagnosticAnchor(.symbol("-")), DiagnosticAnchor(.symbol("*")), DiagnosticAnchor(.word("div"))]
        case .conversionOverflow(_, let to):
            return [DiagnosticAnchor(.word(Self.lastPathComponent(to)))]
        case .invalidShiftAmount(_, let type, _):
            return [DiagnosticAnchor(.word("shl")), DiagnosticAnchor(.word("shr")), DiagnosticAnchor(.word(Self.lastPathComponent(type)))]
        case .trap(let msg):
            return [DiagnosticAnchor(.string(msg)), DiagnosticAnchor(.word("panic"))]
        case .undefinedVariable, .cannotAssignToImmutableVariable, .undefinedFunction,
             .argumentCountMismatch, .typeMismatch, .invalidControlFlow,
             .missingEntryPoint, .cannotAssignToImmutableField, .uninitializedField,
             .threadError:
            return []
        }
    }

    private func locateInTokenIndices(
        anchors: [DiagnosticAnchor],
        file: DiagnosticSourceFile,
        indices: [Int],
        occurrence: Int = 1,
        requireSubscriptBracket: Bool = false,
        requireAdjacent: Bool = false
    ) -> SourceSpan? {
        guard !anchors.isEmpty, !indices.isEmpty else { return nil }
        let tokens = file.tokens
        struct Candidate {
            let startToken: Int
            let endToken: Int
            let tokenOffset: Int
        }
        var candidates: [Candidate] = []
        for start in 0..<indices.count {
            let tokenIdx = indices[start]
            guard anchors[0].matches(tokens[tokenIdx]) else { continue }
            if requireSubscriptBracket, anchors.first?.kind == .symbol("["), tokenIdx > 0 {
                switch tokens[tokenIdx - 1].kind {
                case .identifier, .rParen, .rBracket:
                    break
                default:
                    continue
                }
            }
            var ai = 0
            var matchedLast = tokenIdx
            if requireAdjacent {
                var pos = start
                while ai < anchors.count && pos < indices.count {
                    if anchors[ai].matches(tokens[indices[pos]]) {
                        ai += 1
                        matchedLast = indices[pos]
                        pos += 1
                    } else {
                        break
                    }
                }
            } else {
                for pos in start..<indices.count where ai < anchors.count {
                    if anchors[ai].matches(tokens[indices[pos]]) {
                        ai += 1
                        matchedLast = indices[pos]
                        if ai == anchors.count { break }
                    }
                }
            }
            guard ai == anchors.count else { continue }
            candidates.append(Candidate(startToken: tokenIdx, endToken: matchedLast, tokenOffset: tokens[tokenIdx].span.utf8Offset))
        }
        guard !candidates.isEmpty else { return nil }
        let sorted = candidates.sorted { lhs, rhs in
            if lhs.tokenOffset != rhs.tokenOffset { return lhs.tokenOffset < rhs.tokenOffset }
            return lhs.startToken < rhs.startToken
        }
        let pickIndex = min(max(0, occurrence - 1), sorted.count - 1)
        let best = sorted[pickIndex]
        let startSpan = tokens[best.startToken].span
        let endSpan = tokens[best.endToken].span
        let startOffset = startSpan.utf8Offset
        let endOffset = endSpan.utf8Offset + endSpan.length
        return SourceSpan(
            file: startSpan.file,
            line: startSpan.line,
            column: startSpan.column,
            length: max(0, endOffset - startOffset),
            endLine: endSpan.endLine,
            endColumn: endSpan.endColumn,
            utf8Offset: startOffset
        )
    }

}
