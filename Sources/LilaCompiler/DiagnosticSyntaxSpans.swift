// DiagnosticSyntaxSpans.swift
//
// Parser-produced per-expression/per-statement source spans. The parser records
// a compact syntax tree (source span + normalized structural signature + child
// nodes) in this side table so diagnostic localization can resolve the exact
// offending occurrence without enlarging `LilaExpr`/`LilaStmt` or relying on
// token-anchor guesses.

import Foundation

/// A parser-recorded syntax occurrence with its exact source span.
public struct SyntaxSpanNode: Equatable, Sendable {
    public let span: SourceSpan
    /// Normalized structural signature (identifiers are reduced to their final path component,
    /// internal monomorphization/freshness suffixes are stripped).
    public let signature: String
    public let isStatement: Bool
    public let children: [SyntaxSpanNode]

    public init(
        span: SourceSpan,
        signature: String,
        isStatement: Bool,
        children: [SyntaxSpanNode] = []
    ) {
        self.span = span
        self.signature = signature
        self.isStatement = isStatement
        self.children = children
    }

    /// Source-ordered flat list of this node and all descendants. Parents sort
    /// before children sharing the same start offset (longer span first).
    public func flattened() -> [SyntaxSpanNode] {
        var result: [SyntaxSpanNode] = []
        func visit(_ node: SyntaxSpanNode) {
            result.append(SyntaxSpanNode(
                span: node.span,
                signature: node.signature,
                isStatement: node.isStatement,
                children: []
            ))
            for child in node.children { visit(child) }
        }
        visit(self)
        return result.sorted { lhs, rhs in
            if lhs.span.utf8Offset != rhs.span.utf8Offset {
                return lhs.span.utf8Offset < rhs.span.utf8Offset
            }
            if lhs.span.length != rhs.span.length {
                return lhs.span.length > rhs.span.length
            }
            if lhs.isStatement != rhs.isStatement {
                return lhs.isStatement && !rhs.isStatement
            }
            return lhs.signature < rhs.signature
        }
    }
}

/// Normalized structural signatures used to match type-checker AST values
/// (post module-resolution) against parser-recorded source occurrences.
enum LilaSyntaxSignature {
    static func shortName(_ raw: String) -> String {
        var name = raw
        if let r = name.range(of: "__mono<") {
            name = String(name[..<r.lowerBound])
        }
        if let r = name.range(of: ".__inv<") {
            name = String(name[..<r.lowerBound])
        }
        if let r = name.range(of: "__inv<") {
            name = String(name[..<r.lowerBound])
        }
        if let hash = name.lastIndex(of: "#") {
            let suffix = name[name.index(after: hash)...]
            if !suffix.isEmpty && suffix.allSatisfy({ $0.isNumber }) {
                name = String(name[..<hash])
            }
        }
        let comps = name.split(separator: ".", omittingEmptySubsequences: true)
        if let last = comps.last, !last.isEmpty {
            name = String(last)
        }
        return name
    }

    private static func normalizedIntegerLiteral(_ raw: String) -> String {
        let cleaned = raw.replacingOccurrences(of: "_", with: "")
        if let value = Int64(cleaned) { return String(value) }
        if let value = UInt64(cleaned) { return String(value) }
        return cleaned
    }

    private static func normalizedFloatLiteral(_ raw: String) -> String {
        let cleaned = raw.replacingOccurrences(of: "_", with: "")
        if let value = Double(cleaned) {
            return String(value.bitPattern)
        }
        return cleaned
    }

    static func exprSignature(_ expr: LilaExpr) -> String {
        switch expr {
        case .intLiteral(let raw):
            return "numi(\(normalizedIntegerLiteral(raw)))"
        case .floatLiteral(let raw):
            return "numf(\(normalizedFloatLiteral(raw)))"
        case .int8(let v): return "numi(\(v))"
        case .int16(let v): return "numi(\(v))"
        case .int32(let v): return "numi(\(v))"
        case .int64(let v): return "numi(\(v))"
        case .uint8(let v): return "numi(\(v))"
        case .uint16(let v): return "numi(\(v))"
        case .uint32(let v): return "numi(\(v))"
        case .uint64(let v): return "numi(\(v))"
        case .float32(let v): return "numf(\(Double(v).bitPattern))"
        case .float64(let v): return "numf(\(v.bitPattern))"
        case .string(let s): return "string(\(s))"
        case .boolean(let b): return "bool(\(b))"
        case .variable(let name): return "var(\(shortName(name)))"
        case .selfRef: return "self"
        case .functionRef(let name): return "fnref(\(shortName(name)))"
        case .unary(let op, let inner):
            return "unary(\(op),\(exprSignature(inner)))"
        case .binary(let op, let lhs, let rhs):
            return "binary(\(op.symbol),\(exprSignature(lhs)),\(exprSignature(rhs)))"
        case .numericConvert(let target, let inner):
            return "convert(\(target.mangledName),\(exprSignature(inner)))"
        case .call(let name, let args):
            return "invoke(\(shortName(name)),[\(args.map { exprSignature($0.expr) }.joined(separator: ","))])"
        case .genericCall(let name, let typeArgs, let args):
            return "gcall(\(shortName(name)),\(typeArgs.count),[\(args.map { exprSignature($0.expr) }.joined(separator: ","))])"
        case .memberAccess(let target, let member):
            return "member(\(exprSignature(target)).\(member))"
        case .methodCall(_, let method, let args):
            return "invoke(\(shortName(method)),[\(args.map { exprSignature($0.expr) }.joined(separator: ","))])"
        case .callValue(let callee, let args):
            return "callValue(\(exprSignature(callee)),[\(args.map { exprSignature($0.expr) }.joined(separator: ","))])"
        case .qualifiedVariant(let typeName, let typeArgs, let variant, let args):
            let argSig = args.map { $0.map { arg in exprSignature(arg.expr) }.joined(separator: ",") } ?? ""
            return "qvar(\(shortName(typeName)),\(typeArgs.count),\(variant),[\(argSig)])"
        case .variantCandidates(let unions, let variant, let args):
            let argSig = args.map { $0.map { arg in exprSignature(arg.expr) }.joined(separator: ",") } ?? ""
            return "varCand(\(unions.map(shortName).joined(separator: "|")),\(variant),[\(argSig)])"
        case .constructUnion(let typeName, let variant, let args):
            return "constructUnion(\(shortName(typeName)),\(variant),[\(args.map { exprSignature($0.expr) }.joined(separator: ","))])"
        case .tupleLiteral(let elements):
            return "tuple([\(elements.map(exprSignature).joined(separator: ","))])"
        case .arrayLiteral(let elements), .unopenedArrayLiteral(let elements):
            return "array([\(elements.map(exprSignature).joined(separator: ","))])"
        case .subscriptAccess(let target, let index):
            return "subscript(\(exprSignature(target)),\(exprSignature(index)))"
        case .rangeExpr(let start, let end, let inclusive):
            return "range(\(exprSignature(start)),\(exprSignature(end)),\(inclusive))"
        case .rangeSlice(let target, let start, let end, let inclusive):
            let s = start.map(exprSignature) ?? "_"
            let e = end.map(exprSignature) ?? "_"
            return "slice(\(exprSignature(target)),\(s),\(e),\(inclusive))"
        case .intrinsicCall(let name, let typeArgs, let args):
            return "intrinsic(\(shortName(name)),\(typeArgs.count),[\(args.map(exprSignature).joined(separator: ","))])"
        case .constructBuffer(let elements, let capacity):
            return "buffer(\(capacity),[\(elements.map(exprSignature).joined(separator: ","))])"
        case .constructObjectDirect(let typeName, let fields):
            return "constructObj(\(shortName(typeName)),[\(fields.map { "\($0.name):\(exprSignature($0.expr))" }.joined(separator: ","))])"
        case .comptimeExpr(let inner):
            return "comptime(\(exprSignature(inner)))"
        case .compileError(let msg):
            return "compileError(\(exprSignature(msg)))"
        case .reflectCall(let method, let targetType, let args):
            return "reflect(\(method),\(targetType?.mangledName ?? "_"),[\(args.map(exprSignature).joined(separator: ","))])"
        case .take(let inner):
            return "take(\(exprSignature(inner)))"
        case .mutBorrow(let inner):
            return "mut(\(exprSignature(inner)))"
        case .allocPointer(let kind, let value):
            return "alloc(\(String(describing: kind)),\(exprSignature(value)))"
        case .convertPointer(let kind, let inner):
            return "convertPtr(\(String(describing: kind)),\(exprSignature(inner)))"
        case .invocation(let inner):
            return "invocation(\(exprSignature(inner)))"
        case .createInvocation(let name, let args, _):
            return "createInv(\(shortName(name)),[\(args.map(exprSignature).joined(separator: ","))])"
        case .tryExpr(let inner, _):
            return "try(\(exprSignature(inner)))"
        case .closureExpr(_, let captures, let params, let returnType, let isSingle, let body):
            return "closure(\(captures.count),\(params.count),\(returnType?.mangledName ?? "_"),\(isSingle),[\(stmtList(body))])"
        case .loweredClosure(let name, _, let captures, let params, let returnType, let body):
            return "loweredClosure(\(shortName(name)),\(captures.count),\(params.count),\(returnType.mangledName),[\(stmtList(body))])"
        case .optionalTake(let target, let unionType):
            return "optionalTake(\(exprSignature(target)),\(unionType.mangledName))"
        }
    }

    static func stmtList(_ stmts: [LilaStmt]) -> String {
        stmts.map(stmtSignature).joined(separator: ";")
    }

    static func stmtSignature(_ stmt: LilaStmt) -> String {
        switch stmt {
        case .strictnessDirective(let level): return "strictness(\(level.rawValue))"
        case .documented(let doc, let inner): return "doc(\(doc.count),\(stmtSignature(inner)))"
        case .moduleHeader(let vis, let path): return "moduleHeader(\(vis?.displayName ?? "_"),\(path.joined(separator: ".")))"
        case .moduleDecl(let vis, let path, let body, _): return "moduleDecl(\(vis.displayName),\(path.joined(separator: ".")),[\(stmtList(body))])"
        case .openDecl(let isPublic, let path, _): return "open(\(isPublic),\(path.joined(separator: ".")))"
        case .letDecl(let vis, let name, let type, let value):
            return "let(\(vis.displayName),\(shortName(name)),\(type?.mangledName ?? "_"),\(exprSignature(value)))"
        case .letDestructure(let vis, let pattern, let type, let value):
            return "letDestructure(\(vis.displayName),\(pattern),\(type?.mangledName ?? "_"),\(exprSignature(value)))"
        case .varDecl(let name, let type, let value):
            return "var(\(shortName(name)),\(type?.mangledName ?? "_"),\(exprSignature(value)))"
        case .assignment(let name, let value): return "assign(\(shortName(name)),\(exprSignature(value)))"
        case .memberAssignment(let target, let member, let value):
            return "memberAssign(\(exprSignature(target)),\(member),\(exprSignature(value)))"
        case .subscriptAssignment(let target, let index, let value):
            return "subscriptAssign(\(exprSignature(target)),\(exprSignature(index)),\(exprSignature(value)))"
        case .ifElse(let cond, let thenBranch, let elseBranch, _):
            return "if(\(exprSignature(cond)),[\(stmtList(thenBranch))],[\(elseBranch.map(stmtList) ?? "")])"
        case .whileLoop(let cond, let body): return "while(\(exprSignature(cond)),[\(stmtList(body))])"
        case .forLoop(let name, let start, let end, let body):
            return "for(\(name),\(exprSignature(start)),\(exprSignature(end)),[\(stmtList(body))])"
        case .forRangeLoop(let name, let start, let end, let inclusive, let body):
            return "forRange(\(name),\(exprSignature(start)),\(exprSignature(end)),\(inclusive),[\(stmtList(body))])"
        case .forEachLoop(let name, let mode, let coll, let body):
            return "forEach(\(name),\(mode),\(exprSignature(coll)),[\(stmtList(body))])"
        case .forEachPatternLoop(let pattern, let mode, let coll, let body):
            return "forEachPattern(\(pattern),\(mode),\(exprSignature(coll)),[\(stmtList(body))])"
        case .breakStmt: return "break"
        case .continueStmt: return "continue"
        case .funcDecl(let vis, let ann, let isComptime, let name, let typeParams, let params, let ret, let isSingle, let body, let whereDecls):
            return "func(\(vis.displayName),\(ann.rawNames.joined(separator: ",")),\(isComptime),\(shortName(name)),\(typeParams.count),\(params.count),\(ret.mangledName),\(isSingle),[\(stmtList(body))],[\(stmtList(whereDecls))])"
        case .returnStmt(let expr): return "return(\(expr.map(exprSignature) ?? "_"))"
        case .block(let body): return "block([\(stmtList(body))])"
        case .structDecl(let vis, _, let name, let typeParams, _, let fields, let deinitBody):
            return "struct(\(vis.displayName),\(shortName(name)),\(typeParams.count),\(fields.count),[\(deinitBody.map(stmtList) ?? "")])"
        case .unionDecl(let vis, let ann, let name, let typeParams, _, let variants, _, let methods, let ops):
            return "union(\(vis.displayName),\(ann.rawNames.joined(separator: ",")),\(shortName(name)),\(typeParams.count),\(variants.count),\(methods.count),\(ops.count))"
        case .matchStmt(let subject, let arms):
            return "match(\(exprSignature(subject)),\(arms.count))"
        case .objectDecl(let vis, let ann, _, _, _, let name, let typeParams, _, _, let fields, _, _, let methods, let ops, let whereDecls):
            return "object(\(vis.displayName),\(ann.rawNames.joined(separator: ",")),\(shortName(name)),\(typeParams.count),\(fields.count),\(methods.count),\(ops.count),[\(stmtList(whereDecls))])"
        case .newtypeDecl(let vis, let name, let underlying, _):
            return "newtype(\(vis.displayName),\(shortName(name)),\(underlying.mangledName))"
        case .aliasDecl(let vis, let name, let target):
            return "alias(\(vis.displayName),\(shortName(name)),\(shortName(target)))"
        case .aliasTypeDecl(let vis, let name, let targetType):
            return "aliasType(\(vis.displayName),\(shortName(name)),\(targetType.mangledName))"
        case .genericAliasDecl(let vis, let name, let typeParams, let targetType):
            return "genericAlias(\(vis.displayName),\(shortName(name)),\(typeParams.count),\(targetType.mangledName))"
        case .typespecDecl(let vis, let name, let isSealed, let typeParams, _, let body):
            return "typespec(\(vis.displayName),\(shortName(name)),\(isSealed),\(typeParams.count),\(body?.descriptionName ?? "_"))"
        case .comptimeBlock(let body): return "comptimeBlock([\(stmtList(body))])"
        case .closureDecl(let ann, let name, let captures, let params, let ret, let isSingle, let body, let whereDecls):
            return "closureDecl(\(ann.rawNames.joined(separator: ",")),\(shortName(name)),\(captures.count),\(params.count),\(ret?.mangledName ?? "_"),\(isSingle),[\(stmtList(body))],[\(stmtList(whereDecls))])"
        case .stmtWithWhere(let inner, let whereDecls):
            return "withWhere(\(stmtSignature(inner)),[\(stmtList(whereDecls))])"
        case .expr(let expr): return "expr(\(LilaSyntaxSignature.exprSignature(expr)))"
        }
    }
}

/// Records parser syntax occurrences while parsing a single source file.
final class ParserSyntaxRecorder: @unchecked Sendable {
    let source: String
    let file: String?
    let lineIndex: SourceLineIndex
    private var frames: [SyntaxSpanNode] = []
    private var statementNodes: [SyntaxSpanNode] = []

    init(source: String, file: String?) {
        self.source = source
        self.file = file
        self.lineIndex = SourceLineIndex(source: source)
    }

    func mark() -> Int {
        frames.count
    }

    /// Records a single statement node around an already-parsed statement.
    func recordStatement(
        _ stmt: LilaStmt,
        from start: String.Index,
        to end: String.Index,
        childrenFrom mark: Int
    ) {
        recordStmt(stmt, from: start, to: end, childrenFrom: mark)
    }

    func currentChildrenStart() -> Int {
        max(0, frames.count - 1)
    }

    func currentTopSpanStart() -> String.Index? {
        guard let last = frames.last else { return nil }
        return source.utf8.index(
            source.utf8.startIndex,
            offsetBy: last.span.utf8Offset
        ).samePosition(in: source)
    }

    /// UTF-8 offset of a substring index in `source`.
    private func offset(of index: String.Index) -> Int {
        let utf8Index = index.samePosition(in: source.utf8) ?? source.utf8.endIndex
        return source.utf8.distance(from: source.utf8.startIndex, to: utf8Index)
    }

    /// Advances over whitespace/comments so a span starts at the first syntax token.
    private func trimmedStartIndex(from start: String.Index, to end: String.Index) -> String.Index {
        guard let utf8Start = start.samePosition(in: source.utf8),
              let utf8End = end.samePosition(in: source.utf8) else { return start }
        let bytes = source.utf8
        var idx = utf8Start
        while idx < utf8End {
            let b = bytes[idx]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                idx = bytes.index(after: idx)
                continue
            }
            if b == 0x2F, bytes.index(after: idx) < utf8End { // '/'
                let next = bytes.index(after: idx)
                if bytes[next] == 0x2F { // line comment
                    idx = bytes.index(after: next)
                    while idx < utf8End && bytes[idx] != 0x0A && bytes[idx] != 0x0D {
                        idx = bytes.index(after: idx)
                    }
                    continue
                }
                if bytes[next] == 0x2A { // block comment
                    var depth = 1
                    idx = bytes.index(after: next)
                    while idx < utf8End && depth > 0 {
                        if bytes[idx] == 0x2F, bytes.index(after: idx) < utf8End,
                           bytes[bytes.index(after: idx)] == 0x2A {
                            depth += 1
                            idx = bytes.index(after: bytes.index(after: idx))
                        } else if bytes[idx] == 0x2A, bytes.index(after: idx) < utf8End,
                                  bytes[bytes.index(after: idx)] == 0x2F {
                            depth -= 1
                            idx = bytes.index(after: bytes.index(after: idx))
                        } else {
                            idx = bytes.index(after: idx)
                        }
                    }
                    continue
                }
            }
            break
        }
        return idx.samePosition(in: source) ?? start
    }

    func spanForIndices(from start: String.Index, to end: String.Index) -> SourceSpan {
        makeSpan(from: start, to: end)
    }

    private func makeSpan(from start: String.Index, to end: String.Index) -> SourceSpan {
        let trimmedStart = trimmedStartIndex(from: start, to: end)
        let s = offset(of: trimmedStart)
        let e = max(s, offset(of: end))
        let startPos = lineIndex.position(atUTF8Offset: s)
        let endPos = lineIndex.position(atUTF8Offset: e)
        return SourceSpan(
            file: file,
            line: startPos.line,
            column: startPos.column,
            length: e - s,
            endLine: endPos.line,
            endColumn: endPos.column,
            utf8Offset: s
        )
    }

    private func appendNode(_ node: SyntaxSpanNode, childrenFrom mark: Int) {
        let startMark = min(max(0, mark), frames.count)
        let children = Array(frames[startMark...])
        frames.removeSubrange(startMark...)
        frames.append(SyntaxSpanNode(
            span: node.span,
            signature: node.signature,
            isStatement: node.isStatement,
            children: children
        ))
    }

    func recordExpr(
        _ expr: LilaExpr,
        from start: String.Index,
        to end: String.Index,
        childrenFrom mark: Int
    ) {
        let sig = LilaSyntaxSignature.exprSignature(expr)
        let span = makeSpan(from: start, to: end)
        let startMark = min(max(0, mark), frames.count)
        if frames.count == startMark + 1 {
            let child = frames[startMark]
            if !child.isStatement && child.signature == sig {
                frames[startMark] = SyntaxSpanNode(
                    span: span,
                    signature: sig,
                    isStatement: false,
                    children: child.children
                )
                return
            }
        }
        appendNode(SyntaxSpanNode(span: span, signature: sig, isStatement: false), childrenFrom: startMark)
    }

    func recordStmt(
        _ stmt: LilaStmt,
        from start: String.Index,
        to end: String.Index,
        childrenFrom mark: Int
    ) {
        let sig = LilaSyntaxSignature.stmtSignature(stmt)
        let span = makeSpan(from: start, to: end)
        let startMark = min(max(0, mark), frames.count)
        if frames.count == startMark + 1 {
            let child = frames[startMark]
            if child.isStatement && child.signature == sig {
                let updated = SyntaxSpanNode(span: span, signature: sig, isStatement: true, children: child.children)
                frames[startMark] = updated
                statementNodes.append(updated)
                return
            }
        }
        let children = Array(frames[startMark...])
        frames.removeSubrange(startMark...)
        let node = SyntaxSpanNode(span: span, signature: sig, isStatement: true, children: children)
        frames.append(node)
        statementNodes.append(node)
    }

    /// Clears the transient frame stack after parsing, returning the outer
    /// statement frames that remain.
    func drainRootFrames() -> [SyntaxSpanNode] {
        defer { frames.removeAll() }
        return frames
    }

    func buildStatementSpanMap() -> [SourceSpan: [SyntaxSpanNode]] {
        var map: [SourceSpan: [SyntaxSpanNode]] = [:]
        for node in statementNodes {
            map[node.span] = node.flattened()
        }
        return map
    }

    var recordedStatements: [SyntaxSpanNode] { statementNodes }
}

enum ParserSyntaxRecording {
    @TaskLocal static var current: ParserSyntaxRecorder?
}

/// Mutable per-declaration occurrence lookup state threaded through type checking.
struct DiagnosticSyntaxContext: Equatable, Sendable {
    let rootSpan: SourceSpan?
    let nodes: [SyntaxSpanNode]
    var consumed: Set<Int> = []
    var lastBySignature: [String: SourceSpan] = [:]

    init(rootSpan: SourceSpan?, nodes: [SyntaxSpanNode]) {
        self.rootSpan = rootSpan
        self.nodes = nodes
    }

    private mutating func findSpan(
        signature: String,
        isStatement: Bool,
        consume: Bool
    ) -> SourceSpan? {
        if let idx = nodes.indices.first(where: {
            !consumed.contains($0)
                && nodes[$0].isStatement == isStatement
                && nodes[$0].signature == signature
        }) {
            if consume { consumed.insert(idx) }
            let span = nodes[idx].span
            lastBySignature[signature] = span
            return span
        }
        return lastBySignature[signature]
    }

    mutating func resolve(expr: LilaExpr?, consume: Bool = false) -> SourceSpan? {
        guard let expr else { return nil }
        let sig = LilaSyntaxSignature.exprSignature(expr)
        if let span = findSpan(signature: sig, isStatement: false, consume: consume) {
            return span
        }
        if case .comptimeExpr(let inner) = expr {
            let innerSig = LilaSyntaxSignature.exprSignature(inner)
            return findSpan(signature: innerSig, isStatement: false, consume: consume)
        }
        return nil
    }

    mutating func resolve(stmt: LilaStmt?, consume: Bool = false) -> SourceSpan? {
        guard let stmt else { return nil }
        let sig = LilaSyntaxSignature.stmtSignature(stmt)
        if let span = findSpan(signature: sig, isStatement: true, consume: consume) {
            return span
        }
        if case .documented(_, let inner) = stmt {
            return findSpan(signature: LilaSyntaxSignature.stmtSignature(inner), isStatement: true, consume: consume)
        }
        return nil
    }

    /// Fallback for checker-transformed expressions whose signature no longer matches
    /// the parser node: choose the smallest unconsumed expression span enclosing all
    /// already-resolved direct child expression spans.
    mutating func resolveEnclosing(childSpans: [SourceSpan], consume: Bool = true) -> SourceSpan? {
        guard !childSpans.isEmpty else { return nil }
        let minStart = childSpans.map(\.utf8Offset).min() ?? 0
        let maxEnd = childSpans.map { $0.utf8Offset + $0.length }.max() ?? minStart
        let maxChildLength = childSpans.map(\.length).max() ?? 0
        var bestIndex: Int? = nil
        var bestLength = Int.max
        for idx in nodes.indices where !consumed.contains(idx) {
            let node = nodes[idx]
            guard !node.isStatement else { continue }
            let nodeStart = node.span.utf8Offset
            let nodeEnd = nodeStart + node.span.length
            guard nodeStart <= minStart, nodeEnd >= maxEnd, node.span.length > maxChildLength else { continue }
            if node.span.length < bestLength {
                bestLength = node.span.length
                bestIndex = idx
            }
        }
        guard let bestIndex else { return nil }
        if consume { consumed.insert(bestIndex) }
        return nodes[bestIndex].span
    }

    mutating func resolveDeclHeaderSpan(expr: LilaExpr?, stmt: LilaStmt?) -> SourceSpan? {
        if let span = resolve(expr: expr, consume: false) { return span }
        if let span = resolve(stmt: stmt, consume: false) { return span }
        return rootSpan
    }
}

/// Resolves a canonical declaration name (including monomorphized/where/fresh suffixes)
/// to its original parsed declaration span.
func resolveSyntaxDeclarationSpan(name: String, declSpans: [String: SourceSpan]) -> SourceSpan? {
    if let direct = declSpans[name] { return direct }
    var base = name
    for marker in ["__mono<", "__inv<", ".__inv<"] {
        if let r = base.range(of: marker) {
            base = String(base[..<r.lowerBound])
        }
    }
    if let direct = declSpans[base] { return direct }
    if let whereRange = base.range(of: ".where.") {
        let enclosing = String(base[..<whereRange.lowerBound])
        if let direct = declSpans[enclosing] { return direct }
    }
    if let hash = base.lastIndex(of: "#") {
        let suffix = base[base.index(after: hash)...]
        if !suffix.isEmpty && suffix.allSatisfy({ $0.isNumber }) {
            let stripped = String(base[..<hash])
            if let direct = declSpans[stripped] { return direct }
        }
    }
    return nil
}

/// Extracts the declaration name attached to a statement (if any), ignoring
/// documentation wrappers.
func syntaxDeclarationName(in stmt: LilaStmt) -> String? {
    switch stmt {
    case .documented(_, let inner):
        return syntaxDeclarationName(in: inner)
    case .stmtWithWhere(let inner, _):
        return syntaxDeclarationName(in: inner)
    case .letDecl(_, let name, _, _), .varDecl(let name, _, _):
        return name
    case .letDestructure(_, let pattern, _, _):
        func firstBinding(_ p: LilaPattern) -> String? {
            switch p {
            case .identifier(let n), .binding(let n), .mutableBinding(let n): return n
            case .tuple(let subs), .variant(_, _, let subs):
                for sub in subs { if let n = firstBinding(sub) { return n } }
                return nil
            case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
                return nil
            }
        }
        return firstBinding(pattern)
    case .funcDecl(_, _, _, let name, _, _, _, _, _, _),
         .structDecl(_, _, let name, _, _, _, _),
         .unionDecl(_, _, let name, _, _, _, _, _, _),
         .objectDecl(_, _, _, _, _, let name, _, _, _, _, _, _, _, _, _),
         .newtypeDecl(_, let name, _, _),
         .aliasDecl(_, let name, _),
         .aliasTypeDecl(_, let name, _),
         .genericAliasDecl(_, let name, _, _),
         .typespecDecl(_, let name, _, _, _, _),
         .closureDecl(_, let name, _, _, _, _, _, _):
        return name
    case .strictnessDirective, .moduleHeader, .moduleDecl, .openDecl,
         .assignment, .memberAssignment, .subscriptAssignment, .ifElse, .whileLoop,
         .forLoop, .forRangeLoop, .forEachLoop, .forEachPatternLoop, .breakStmt,
         .continueStmt, .returnStmt, .block, .matchStmt, .comptimeBlock, .expr:
        return nil
    }
}

/// Returns the parser-recorded syntax occurrences for a declaration, resolving
/// monomorphization/freshness/where suffixes against the module tree's declaration spans.
func syntaxNodes(forDeclarationName name: String, in tree: LilaModuleTree?) -> [SyntaxSpanNode]? {
    guard let tree,
          let span = resolveSyntaxDeclarationSpan(name: name, declSpans: tree.declSpans),
          let nodes = tree.syntaxNodesByStatementSpan[span] else {
        return nil
    }
    return nodes
}

/// Fallback lookup for a statement with no declaration name (e.g. a top-level
/// `comptime { ... }` block) by matching its normalized statement signature
/// against parser-recorded statement occurrences.
func syntaxNodes(forStatement stmt: LilaStmt, in tree: LilaModuleTree?) -> [SyntaxSpanNode]? {
    guard let tree, !tree.syntaxNodesByStatementSpan.isEmpty else { return nil }
    let signature = LilaSyntaxSignature.stmtSignature(stmt)
    let orderedKeys = tree.syntaxNodesByStatementSpan.keys.sorted { lhs, rhs in
        if lhs.utf8Offset != rhs.utf8Offset { return lhs.utf8Offset < rhs.utf8Offset }
        if lhs.length != rhs.length { return lhs.length > rhs.length }
        return (lhs.file ?? "") < (rhs.file ?? "")
    }
    for span in orderedKeys {
        guard let nodes = tree.syntaxNodesByStatementSpan[span] else { continue }
        if nodes.contains(where: { $0.isStatement && $0.signature == signature }) {
            return nodes
        }
    }
    return nil
}
