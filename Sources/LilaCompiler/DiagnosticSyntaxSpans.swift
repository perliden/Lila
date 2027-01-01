// DiagnosticSyntaxSpans.swift
//
// Parser-produced per-expression/per-statement source spans. The parser records
// a compact syntax tree (source span + normalized structural signature + child
// nodes) in this side table so diagnostic localization can resolve the exact
// offending occurrence without enlarging `LilaExpr`/`LilaStmt` or relying on
// token-anchor guesses.

import Foundation

/// Parser syntax occurrence role recorded in the side table.
public enum SyntaxSpanKind: String, Equatable, Sendable {
    case expression
    case statement
    case type
    case typeName
    case typeArgument
    case typeUse
    case parameter
    case parameterName
    case callArgument
    case field
    case fieldName
    case declarationHeader
    case declarationName
    case aliasTarget
    case modulePath
    case typeParameterName
}

/// A parser-recorded syntax occurrence with its exact source span.
public struct SyntaxSpanNode: Equatable, Sendable {
    public let span: SourceSpan
    /// Normalized structural signature (identifiers are reduced to their final path component,
    /// internal monomorphization/freshness suffixes are stripped).
    public let signature: String
    public let isStatement: Bool
    public let kind: SyntaxSpanKind
    public let children: [SyntaxSpanNode]

    public init(
        span: SourceSpan,
        signature: String,
        isStatement: Bool,
        kind: SyntaxSpanKind? = nil,
        children: [SyntaxSpanNode] = []
    ) {
        self.span = span
        self.signature = signature
        self.isStatement = isStatement
        self.kind = kind ?? (isStatement ? .statement : .expression)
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
                kind: node.kind,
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
            if lhs.kind != rhs.kind {
                return lhs.kind.rawValue < rhs.kind.rawValue
            }
            return lhs.signature < rhs.signature
        }
    }
}

/// Normalized structural signatures used to match type-checker AST values
/// (post module-resolution) against parser-recorded source occurrences.
/// Ephemeral memo table for recursive expression/statement signatures during
/// checker/lowering resolution. Keyed by the heap box identity of indirect AST
/// enums; entries retain the AST node for the lifetime of the per-statement
/// context so box addresses cannot be recycled into stale cache hits.
final class LilaSyntaxSignatureCache: @unchecked Sendable {
    private struct Entry<Value> {
        let value: Value
        let signature: String
    }

    private var exprs: [UInt: Entry<LilaExpr>] = [:]
    private var stmts: [UInt: Entry<LilaStmt>] = [:]

    private func identity<T>(_ value: T) -> UInt? {
        let size = MemoryLayout<T>.size
        guard size == MemoryLayout<UInt>.size else { return nil }
        return withUnsafeBytes(of: value) { raw in
            var bits: UInt = 0
            for i in 0..<size {
                bits |= UInt(raw[i]) << UInt(i * 8)
            }
            return bits
        }
    }

    func exprSignature(for expr: LilaExpr) -> String? {
        guard let key = identity(expr), let entry = exprs[key] else { return nil }
        _ = entry.value
        return entry.signature
    }

    func storeExprSignature(_ signature: String, for expr: LilaExpr) {
        guard let key = identity(expr) else { return }
        exprs[key] = Entry(value: expr, signature: signature)
    }

    func stmtSignature(for stmt: LilaStmt) -> String? {
        guard let key = identity(stmt), let entry = stmts[key] else { return nil }
        _ = entry.value
        return entry.signature
    }

    func storeStmtSignature(_ signature: String, for stmt: LilaStmt) {
        guard let key = identity(stmt) else { return }
        stmts[key] = Entry(value: stmt, signature: signature)
    }
}

enum LilaSyntaxSignature {
    static func shortName(_ raw: String) -> String {
        // Fast path for ordinary names (no synthetic specialization suffix and
        // no `#hash_index` freshness suffix).
        if !raw.contains("__mono<") && !raw.contains("__inv<") && !raw.contains("#") {
            return lastPathComponent(raw)
        }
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
        return lastPathComponent(name)
    }

    private static func lastPathComponent(_ name: String) -> String {
        var end = name.endIndex
        while end > name.startIndex {
            let prefix = name[..<end]
            guard let dot = prefix.lastIndex(of: ".") else { break }
            let start = name.index(after: dot)
            if start < end {
                return String(name[start..<end])
            }
            end = dot
        }
        if end == name.startIndex && end != name.endIndex {
            // Only separators (e.g. ".") preserve the original spelling.
            return name
        }
        return String(name[..<end])
    }

    static func typeSignature(_ type: LilaType) -> String {
        switch type {
        case .int8: return "int8"
        case .int16: return "int16"
        case .int32: return "int32"
        case .int64: return "int64"
        case .uint8: return "uint8"
        case .uint16: return "uint16"
        case .uint32: return "uint32"
        case .uint64: return "uint64"
        case .float32: return "float32"
        case .float64: return "float64"
        case .string: return "string"
        case .bool: return "bool"
        case .void: return "void"
        case .selfType: return "self"
        case .custom(let name):
            return "custom(\(shortName(name)))"
        case .generic(let name, let args):
            return "generic(\(shortName(name)),[\(args.map(typeSignature).joined(separator: ","))])"
        case .buffer(let elem):
            return "buffer(\(typeSignature(elem)))"
        case .moveRoot(let elem):
            return "moveRoot(\(typeSignature(elem)))"
        case .channelHandle(let elem):
            return "channelHandle(\(typeSignature(elem)))"
        case .pipeControlHandle:
            return "pipeControlHandle"
        case .pendingHandle:
            return "pendingHandle"
        case .pointer(let kind, let pointee):
            let kindTag: String
            switch kind {
            case .single(false): kindTag = "singleConst"
            case .single(true): kindTag = "singleMut"
            case .multiple(false): kindTag = "multipleConst"
            case .multiple(true): kindTag = "multipleMut"
            case .sync(false): kindTag = "syncConst"
            case .sync(true): kindTag = "syncMut"
            case .local(false): kindTag = "view"
            case .local(true): kindTag = "mut"
            }
            return "pointer(\(kindTag),\(typeSignature(pointee)))"
        case .associated(let base, let member):
            return "associated(\(typeSignature(base)).\(member))"
        case .tuple(let elements):
            return "tuple([\(elements.map(typeSignature).joined(separator: ","))])"
        case .function(let params, let returnType, let effects),
             .erasedClosure(let params, let returnType, let effects):
            let effectTag = effects == .unannotatedDefault ? "_" : effects.canonicalString
            let paramSigs = params.map { ($0.isTake ? "take " : "") + typeSignature($0.type) }
            return "function([\(paramSigs.joined(separator: ","))],\(typeSignature(returnType)),\(effectTag))"
        case .invocation(let returnType, let effects):
            let effectTag = effects == .unannotatedDefault ? "_" : effects.canonicalString
            return "invocation(\(typeSignature(returnType)),\(effectTag))"
        case .threadHandle(let returnType):
            return "threadHandle(\(typeSignature(returnType)))"
        case .constant(let value):
            return "constant(\(constantSignature(value)))"
        case .reflectDescriptor(let descriptor):
            return "reflect(\(descriptor.descriptionName))"
        case .localComposite(let inner):
            return "localComposite(\(typeSignature(inner)))"
        case .inferred:
            return "inferred"
        }
    }

    private static func constantSignature(_ value: LilaConstValue) -> String {
        switch value {
        case .int(let v): return String(v)
        case .bool(let b): return b ? "true" : "false"
        case .string(let s): return s
        case .function(let name): return shortName(name)
        }
    }

    static func typeNodeSignature(_ type: LilaType) -> String {
        "type:\(typeSignature(type))"
    }

    static func typeNameSignature(_ name: String) -> String {
        "name:\(shortName(name))"
    }

    static func typeArgumentSignature(index: Int, type: LilaType) -> String {
        "arg:\(index):\(typeSignature(type))"
    }

    static func typeUseSignature(label: String, type: LilaType) -> String {
        "use:\(label):\(typeSignature(type))"
    }

    static func parameterSignature(index: Int, name: String) -> String {
        "param:\(index):\(shortName(name))"
    }

    static func parameterNameSignature(_ name: String) -> String {
        "paramName:\(shortName(name))"
    }

    static func callArgumentSignature(index: Int, label: String?) -> String {
        "callArg:\(index):\(label.map(shortName) ?? "_")"
    }

    static func fieldSignature(index: Int, name: String) -> String {
        "field:\(index):\(shortName(name))"
    }

    static func fieldNameSignature(_ name: String) -> String {
        "fieldName:\(shortName(name))"
    }

    static func declarationNameSignature(kind: String, name: String) -> String {
        "declName:\(kind):\(shortName(name))"
    }

    static func declarationHeaderSignature(kind: String, name: String) -> String {
        "declHeader:\(kind):\(shortName(name))"
    }

    static func aliasTargetSignature(_ target: String) -> String {
        "aliasTarget:\(shortName(target))"
    }

    static func modulePathSignature(_ path: [String]) -> String {
        "modulePath:\(path.map(shortName).joined(separator: "."))"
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
        exprSignature(expr, cache: nil)
    }

    static func exprSignature(_ expr: LilaExpr, cache: LilaSyntaxSignatureCache?) -> String {
        if let cache, let cached = cache.exprSignature(for: expr) {
            return cached
        }
        let signature = computeExprSignature(expr, cache: cache)
        cache?.storeExprSignature(signature, for: expr)
        return signature
    }

    private static func computeExprSignature(_ expr: LilaExpr, cache: LilaSyntaxSignatureCache?) -> String {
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
        case .interpolatedString(let parts):
            let body = parts.map { part -> String in
                switch part {
                case .literal(let text): return "lit(\(text))"
                case .expression(let inner, let isDebug):
                    return "\(isDebug ? "dbg" : "expr")(\(exprSignature(inner, cache: cache)))"
                }
            }.joined(separator: ",")
            return "fmt([\(body)])"
        case .boolean(let b): return "bool(\(b))"
        case .variable(let name): return "var(\(shortName(name)))"
        case .selfRef: return "self"
        case .functionRef(let name): return "fnref(\(shortName(name)))"
        case .methodReference(let key): return "methodref(\(shortName(key)))"
        case .unary(let op, let inner):
            return "unary(\(op),\(exprSignature(inner, cache: cache)))"
        case .binary(let op, let lhs, let rhs):
            return "binary(\(op.symbol),\(exprSignature(lhs, cache: cache)),\(exprSignature(rhs, cache: cache)))"
        case .numericConvert(let target, let inner):
            return "convert(\(target.mangledName),\(exprSignature(inner, cache: cache)))"
        case .call(let name, let args):
            return "invoke(\(shortName(name)),[\(args.map { exprSignature($0.expr, cache: cache) }.joined(separator: ","))])"
        case .genericCall(let name, let typeArgs, let args):
            return "gcall(\(shortName(name)),\(typeArgs.count),[\(args.map { exprSignature($0.expr, cache: cache) }.joined(separator: ","))])"
        case .memberAccess(let target, let member):
            return "member(\(exprSignature(target, cache: cache)).\(member))"
        case .methodCall(_, let method, let args):
            return "invoke(\(shortName(method)),[\(args.map { exprSignature($0.expr, cache: cache) }.joined(separator: ","))])"
        case .genericMethodCall(_, let method, let typeArgs, let args):
            return "gmethod(\(shortName(method)),\(typeArgs.count),[\(args.map { exprSignature($0.expr, cache: cache) }.joined(separator: ","))])"
        case .qualifiedGenericCall(let typeName, let typeArgs, let method, let methodTypeArgs, let args):
            return "qgmethod(\(shortName(typeName)),\(typeArgs.count),\(shortName(method)),\(methodTypeArgs.count),[\(args.map { exprSignature($0.expr, cache: cache) }.joined(separator: ","))])"
        case .callValue(let callee, let args):
            return "callValue(\(exprSignature(callee, cache: cache)),[\(args.map { exprSignature($0.expr, cache: cache) }.joined(separator: ","))])"
        case .qualifiedVariant(let typeName, let typeArgs, let variant, let args):
            let argSig = args.map { $0.map { arg in exprSignature(arg.expr, cache: cache) }.joined(separator: ",") } ?? ""
            return "qvar(\(shortName(typeName)),\(typeArgs.count),\(variant),[\(argSig)])"
        case .variantCandidates(let unions, let variant, let args):
            let argSig = args.map { $0.map { arg in exprSignature(arg.expr, cache: cache) }.joined(separator: ",") } ?? ""
            return "varCand(\(unions.map(shortName).joined(separator: "|")),\(variant),[\(argSig)])"
        case .constructUnion(let typeName, let variant, let args):
            return "constructUnion(\(shortName(typeName)),\(variant),[\(args.map { exprSignature($0.expr, cache: cache) }.joined(separator: ","))])"
        case .tupleLiteral(let elements):
            return "tuple([\(elements.map { exprSignature($0, cache: cache) }.joined(separator: ","))])"
        case .arrayLiteral(let elements), .unopenedArrayLiteral(let elements):
            return "array([\(elements.map { exprSignature($0, cache: cache) }.joined(separator: ","))])"
        case .subscriptAccess(let target, let index):
            return "subscript(\(exprSignature(target, cache: cache)),\(exprSignature(index, cache: cache)))"
        case .rangeExpr(let start, let end, let inclusive):
            return "range(\(exprSignature(start, cache: cache)),\(exprSignature(end, cache: cache)),\(inclusive))"
        case .rangeSlice(let target, let start, let end, let inclusive):
            let s = start.map { exprSignature($0, cache: cache) } ?? "_"
            let e = end.map { exprSignature($0, cache: cache) } ?? "_"
            return "slice(\(exprSignature(target, cache: cache)),\(s),\(e),\(inclusive))"
        case .intrinsicCall(let name, let typeArgs, let args):
            return "intrinsic(\(shortName(name)),\(typeArgs.count),[\(args.map { exprSignature($0, cache: cache) }.joined(separator: ","))])"
        case .constructBuffer(let elements, let capacity):
            return "buffer(\(capacity),[\(elements.map { exprSignature($0, cache: cache) }.joined(separator: ","))])"
        case .constructObjectDirect(let typeName, let fields):
            return "constructObj(\(shortName(typeName)),[\(fields.map { "\($0.name):\(exprSignature($0.expr, cache: cache))" }.joined(separator: ","))])"
        case .comptimeExpr(let inner):
            return "comptime(\(exprSignature(inner, cache: cache)))"
        case .compileError(let msg):
            return "compileError(\(exprSignature(msg, cache: cache)))"
        case .reflectCall(let method, let targetType, let args):
            return "reflect(\(method),\(targetType?.mangledName ?? "_"),[\(args.map { exprSignature($0, cache: cache) }.joined(separator: ","))])"
        case .take(let inner):
            return "take(\(exprSignature(inner, cache: cache)))"
        case .mutBorrow(let inner):
            return "mut(\(exprSignature(inner, cache: cache)))"
        case .allocPointer(let kind, let value):
            return "alloc(\(String(describing: kind)),\(exprSignature(value, cache: cache)))"
        case .convertPointer(let kind, let inner):
            return "convertPtr(\(String(describing: kind)),\(exprSignature(inner, cache: cache)))"
        case .invocation(let inner):
            return "invocation(\(exprSignature(inner, cache: cache)))"
        case .createInvocation(let name, let args, _, _):
            return "createInv(\(shortName(name)),[\(args.map { exprSignature($0, cache: cache) }.joined(separator: ","))])"
        case .tryExpr(let inner, _):
            return "try(\(exprSignature(inner, cache: cache)))"
        case .closureExpr(_, let captures, let params, let returnType, let isSingle, let body):
            let capSig = captures.map { cap -> String in
                switch cap {
                case .copyPath(let p): return "c:\(p.joined(separator: "."))"
                case .moveVar(let v): return "t:\(v)"
                case .mutVarCopy(let v): return "v:\(v)"
                case .mutBorrowPath(let p): return "m:\(p.joined(separator: "."))"
                case .aliasExpr(let a, let e, let isMut): return "\(isMut ? "va" : "a"):\(a)=\(exprSignature(e, cache: cache))"
                }
            }.joined(separator: ",")
            return "closure([\(capSig)],\(params.count),\(returnType?.mangledName ?? "_"),\(isSingle),[\(stmtList(body, cache: cache))])"
        case .loweredClosure(let name, _, let captures, let params, let returnType, let body):
            return "loweredClosure(\(shortName(name)),\(captures.count),\(params.count),\(returnType.mangledName),[\(stmtList(body, cache: cache))])"
        case .optionalTake(let target, let unionType):
            return "optionalTake(\(exprSignature(target, cache: cache)),\(unionType.mangledName))"
        }
    }

    static func stmtList(_ stmts: [LilaStmt]) -> String {
        stmtList(stmts, cache: nil)
    }

    static func stmtList(_ stmts: [LilaStmt], cache: LilaSyntaxSignatureCache?) -> String {
        stmts.map { stmtSignature($0, cache: cache) }.joined(separator: ";")
    }

    static func stmtSignature(_ stmt: LilaStmt) -> String {
        stmtSignature(stmt, cache: nil)
    }

    static func stmtSignature(_ stmt: LilaStmt, cache: LilaSyntaxSignatureCache?) -> String {
        if let cache, let cached = cache.stmtSignature(for: stmt) {
            return cached
        }
        let signature = computeStmtSignature(stmt, cache: cache)
        cache?.storeStmtSignature(signature, for: stmt)
        return signature
    }

    private static func computeStmtSignature(_ stmt: LilaStmt, cache: LilaSyntaxSignatureCache?) -> String {
        switch stmt {
        case .strictnessDirective(let level): return "strictness(\(level.rawValue))"
        case .documented(let doc, let inner): return "doc(\(doc.count),\(stmtSignature(inner, cache: cache)))"
        case .allowWarnings(let payload): return "allow(\(payload.allowedWarnings.rawValue),\(stmtSignature(payload.stmt, cache: cache)))"
        case .moduleHeader(let vis, let path): return "moduleHeader(\(vis?.displayName ?? "_"),\(path.joined(separator: ".")))"
        case .moduleDecl(let vis, let path, let body, _): return "moduleDecl(\(vis.displayName),\(path.joined(separator: ".")),[\(stmtList(body, cache: cache))])"
        case .openDecl(let isPublic, let path, _): return "open(\(isPublic),\(path.joined(separator: ".")))"
        case .letDecl(let vis, let name, let type, let value):
            return "let(\(vis.displayName),\(shortName(name)),\(type?.mangledName ?? "_"),\(exprSignature(value, cache: cache)))"
        case .letDestructure(let vis, let pattern, let type, let value):
            return "letDestructure(\(vis.displayName),\(pattern),\(type?.mangledName ?? "_"),\(exprSignature(value, cache: cache)))"
        case .varDecl(let name, let type, let value):
            return "var(\(shortName(name)),\(type?.mangledName ?? "_"),\(exprSignature(value, cache: cache)))"
        case .assignment(let name, let value): return "assign(\(shortName(name)),\(exprSignature(value, cache: cache)))"
        case .memberAssignment(let target, let member, let value):
            return "memberAssign(\(exprSignature(target, cache: cache)),\(member),\(exprSignature(value, cache: cache)))"
        case .subscriptAssignment(let target, let index, let value):
            return "subscriptAssign(\(exprSignature(target, cache: cache)),\(exprSignature(index, cache: cache)),\(exprSignature(value, cache: cache)))"
        case .ifElse(let cond, let thenBranch, let elseBranch, _):
            return "if(\(exprSignature(cond, cache: cache)),[\(stmtList(thenBranch, cache: cache))],[\(elseBranch.map { stmtList($0, cache: cache) } ?? "")])"
        case .whileLoop(let cond, let body): return "while(\(exprSignature(cond, cache: cache)),[\(stmtList(body, cache: cache))])"
        case .forLoop(let name, let start, let end, let body):
            return "for(\(name),\(exprSignature(start, cache: cache)),\(exprSignature(end, cache: cache)),[\(stmtList(body, cache: cache))])"
        case .forRangeLoop(let name, let start, let end, let inclusive, let body):
            return "forRange(\(name),\(exprSignature(start, cache: cache)),\(exprSignature(end, cache: cache)),\(inclusive),[\(stmtList(body, cache: cache))])"
        case .forEachLoop(let name, let mode, let coll, let body):
            return "forEach(\(name),\(mode),\(exprSignature(coll, cache: cache)),[\(stmtList(body, cache: cache))])"
        case .forEachPatternLoop(let pattern, let mode, let coll, let body):
            return "forEachPattern(\(pattern),\(mode),\(exprSignature(coll, cache: cache)),[\(stmtList(body, cache: cache))])"
        case .breakStmt: return "break"
        case .continueStmt: return "continue"
        case .funcDecl(let vis, let ann, let isComptime, let name, let typeParams, let params, let ret, let isSingle, let body, let whereDecls):
            return "func(\(vis.displayName),\(ann.rawNames.joined(separator: ",")),\(isComptime),\(shortName(name)),\(typeParams.count),\(params.count),\(ret.mangledName),\(isSingle),[\(stmtList(body, cache: cache))],[\(stmtList(whereDecls, cache: cache))])"
        case .returnStmt(let expr): return "return(\(expr.map { exprSignature($0, cache: cache) } ?? "_"))"
        case .block(let body): return "block([\(stmtList(body, cache: cache))])"
        case .structDecl(let vis, _, let name, let typeParams, _, let fields, let deinitBody):
            return "struct(\(vis.displayName),\(shortName(name)),\(typeParams.count),\(fields.count),[\(deinitBody.map { stmtList($0, cache: cache) } ?? "")])"
        case .unionDecl(let vis, let ann, let name, let typeParams, _, let variants, _, let methods, let ops):
            return "union(\(vis.displayName),\(ann.rawNames.joined(separator: ",")),\(shortName(name)),\(typeParams.count),\(variants.count),\(methods.count),\(ops.count))"
        case .matchStmt(let subject, let arms):
            return "match(\(exprSignature(subject, cache: cache)),\(arms.count))"
        case .objectDecl(let vis, let ann, _, _, _, let name, let typeParams, _, _, let fields, _, _, let methods, let ops, let whereDecls):
            return "object(\(vis.displayName),\(ann.rawNames.joined(separator: ",")),\(shortName(name)),\(typeParams.count),\(fields.count),\(methods.count),\(ops.count),[\(stmtList(whereDecls, cache: cache))])"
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
        case .comptimeBlock(let body): return "comptimeBlock([\(stmtList(body, cache: cache))])"
        case .comptimeIf(let payload):
            let branchSigs = payload.branches.map { "(\(exprSignature($0.condition, cache: cache)),[\(stmtList($0.body, cache: cache))])" }.joined(separator: ",")
            return "comptimeIf([\(branchSigs)],[\(payload.elseBranch.map { stmtList($0, cache: cache) } ?? "")])"
        case .comptimeMatch(let payload):
            return "comptimeMatch(\(exprSignature(payload.subject, cache: cache)),\(payload.arms.count))"
        case .closureDecl(let ann, let name, let captures, let params, let ret, let isSingle, let body, let whereDecls):
            return "closureDecl(\(ann.rawNames.joined(separator: ",")),\(shortName(name)),\(captures.count),\(params.count),\(ret?.mangledName ?? "_"),\(isSingle),[\(stmtList(body, cache: cache))],[\(stmtList(whereDecls, cache: cache))])"
        case .stmtWithWhere(let inner, let whereDecls):
            return "withWhere(\(stmtSignature(inner, cache: cache)),[\(stmtList(whereDecls, cache: cache))])"
        case .expr(let expr): return "expr(\(LilaSyntaxSignature.exprSignature(expr, cache: cache)))"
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
    private var offsetAnchorIndex: String.Index
    private var offsetAnchorValue: Int = 0

    init(source: String, file: String?, lineIndex: SourceLineIndex? = nil) {
        self.source = source
        self.file = file
        self.lineIndex = lineIndex ?? SourceLineIndex(source: source)
        self.offsetAnchorIndex = source.utf8.startIndex
    }

    func mark() -> Int {
        frames.count
    }

    /// Discards transient frames recorded since `mark` (used when a speculative parse fails).
    func rollback(to mark: Int) {
        let target = min(max(0, mark), frames.count)
        frames.removeSubrange(target...)
    }

    func recordOccurrence(
        kind: SyntaxSpanKind,
        signature: String,
        from start: String.Index,
        to end: String.Index
    ) {
        frames.append(SyntaxSpanNode(
            span: makeSpan(from: start, to: end),
            signature: signature,
            isStatement: false,
            kind: kind
        ))
    }

    func recordGroup(
        kind: SyntaxSpanKind,
        signature: String,
        from start: String.Index,
        to end: String.Index,
        childrenFrom mark: Int
    ) {
        appendNode(SyntaxSpanNode(
            span: makeSpan(from: start, to: end),
            signature: signature,
            isStatement: false,
            kind: kind
        ), childrenFrom: mark)
    }

    func recordType(
        _ type: LilaType,
        from start: String.Index,
        to end: String.Index,
        childrenFrom mark: Int
    ) {
        recordGroup(
            kind: .type,
            signature: LilaSyntaxSignature.typeNodeSignature(type),
            from: start,
            to: end,
            childrenFrom: mark
        )
    }

    func recordTypeName(_ name: String, from start: String.Index, to end: String.Index) {
        recordOccurrence(
            kind: .typeName,
            signature: LilaSyntaxSignature.typeNameSignature(name),
            from: start,
            to: end
        )
    }

    func recordTypeArgument(
        _ type: LilaType,
        index: Int,
        from start: String.Index,
        to end: String.Index,
        childrenFrom mark: Int
    ) {
        recordGroup(
            kind: .typeArgument,
            signature: LilaSyntaxSignature.typeArgumentSignature(index: index, type: type),
            from: start,
            to: end,
            childrenFrom: mark
        )
    }

    func recordTypeUse(
        _ type: LilaType,
        label: String,
        from start: String.Index,
        to end: String.Index,
        childrenFrom mark: Int
    ) {
        recordGroup(
            kind: .typeUse,
            signature: LilaSyntaxSignature.typeUseSignature(label: label, type: type),
            from: start,
            to: end,
            childrenFrom: mark
        )
    }

    func recordParameter(
        index: Int,
        name: String,
        from start: String.Index,
        to end: String.Index,
        childrenFrom mark: Int
    ) {
        recordGroup(
            kind: .parameter,
            signature: LilaSyntaxSignature.parameterSignature(index: index, name: name),
            from: start,
            to: end,
            childrenFrom: mark
        )
    }

    func recordParameterName(_ name: String, from start: String.Index, to end: String.Index) {
        recordOccurrence(
            kind: .parameterName,
            signature: LilaSyntaxSignature.parameterNameSignature(name),
            from: start,
            to: end
        )
    }

    func recordCallArgument(
        index: Int,
        label: String?,
        from start: String.Index,
        to end: String.Index,
        childrenFrom mark: Int
    ) {
        recordGroup(
            kind: .callArgument,
            signature: LilaSyntaxSignature.callArgumentSignature(index: index, label: label),
            from: start,
            to: end,
            childrenFrom: mark
        )
    }

    func recordField(
        index: Int,
        name: String,
        from start: String.Index,
        to end: String.Index,
        childrenFrom mark: Int
    ) {
        recordGroup(
            kind: .field,
            signature: LilaSyntaxSignature.fieldSignature(index: index, name: name),
            from: start,
            to: end,
            childrenFrom: mark
        )
    }

    func recordFieldName(_ name: String, from start: String.Index, to end: String.Index) {
        recordOccurrence(
            kind: .fieldName,
            signature: LilaSyntaxSignature.fieldNameSignature(name),
            from: start,
            to: end
        )
    }

    func recordDeclarationName(kind: String, name: String, from start: String.Index, to end: String.Index) {
        recordOccurrence(
            kind: .declarationName,
            signature: LilaSyntaxSignature.declarationNameSignature(kind: kind, name: name),
            from: start,
            to: end
        )
    }

    func recordDeclarationHeader(
        kind: String,
        name: String,
        from start: String.Index,
        to end: String.Index,
        childrenFrom mark: Int
    ) {
        recordGroup(
            kind: .declarationHeader,
            signature: LilaSyntaxSignature.declarationHeaderSignature(kind: kind, name: name),
            from: start,
            to: end,
            childrenFrom: mark
        )
    }

    func recordAliasTarget(_ target: String, from start: String.Index, to end: String.Index) {
        recordOccurrence(
            kind: .aliasTarget,
            signature: LilaSyntaxSignature.aliasTargetSignature(target),
            from: start,
            to: end
        )
    }

    func recordModulePath(_ path: [String], from start: String.Index, to end: String.Index) {
        recordOccurrence(
            kind: .modulePath,
            signature: LilaSyntaxSignature.modulePathSignature(path),
            from: start,
            to: end
        )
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

    /// UTF-8 offset of a substring index in `source`, advancing from the last
    /// recorded anchor when the parser moves forward (the normal case).
    private func offset(of index: String.Index) -> Int {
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
            kind: node.kind,
            children: children
        ))
    }

    /// Bottom-up signatures for common composite expression shapes avoid
    /// re-serializing the entire left/child subtree on every recorded node
    /// (left-associative binary chains, postfix member chains, unary wrappers).
    private func derivedExprSignature(
        _ expr: LilaExpr,
        children: ArraySlice<SyntaxSpanNode>
    ) -> String? {
        guard children.allSatisfy({ !$0.isStatement }) else { return nil }
        switch expr {
        case .binary(let op, _, _):
            guard children.count == 2 else { return nil }
            let ordered = Array(children)
            return "binary(\(op.symbol),\(ordered[0].signature),\(ordered[1].signature))"
        case .unary(let op, _):
            guard let child = children.last, children.count == 1 else { return nil }
            return "unary(\(op),\(child.signature))"
        case .memberAccess(_, let member):
            guard let child = children.last, children.count == 1 else { return nil }
            return "member(\(child.signature).\(member))"
        case .numericConvert(let target, _):
            guard let child = children.last, children.count == 1 else { return nil }
            return "convert(\(target.mangledName),\(child.signature))"
        case .comptimeExpr:
            guard let child = children.last, children.count == 1 else { return nil }
            return "comptime(\(child.signature))"
        case .take:
            guard let child = children.last, children.count == 1 else { return nil }
            return "take(\(child.signature))"
        case .mutBorrow:
            guard let child = children.last, children.count == 1 else { return nil }
            return "mut(\(child.signature))"
        case .tryExpr:
            guard let child = children.last, children.count == 1 else { return nil }
            return "try(\(child.signature))"
        case .invocation:
            guard let child = children.last, children.count == 1 else { return nil }
            return "invocation(\(child.signature))"
        case .allocPointer(let kind, _):
            guard let child = children.last, children.count == 1 else { return nil }
            return "alloc(\(String(describing: kind)),\(child.signature))"
        case .convertPointer(let kind, _):
            guard let child = children.last, children.count == 1 else { return nil }
            return "convertPtr(\(String(describing: kind)),\(child.signature))"
        case .optionalTake(_, let unionType):
            guard let child = children.last, children.count == 1 else { return nil }
            return "optionalTake(\(child.signature),\(unionType.mangledName))"
        default:
            return nil
        }
    }

    func recordExpr(
        _ expr: LilaExpr,
        from start: String.Index,
        to end: String.Index,
        childrenFrom mark: Int
    ) {
        let startMark = min(max(0, mark), frames.count)
        let sig = derivedExprSignature(expr, children: frames[startMark...])
            ?? LilaSyntaxSignature.exprSignature(expr)
        let span = makeSpan(from: start, to: end)
        if frames.count == startMark + 1 {
            let child = frames[startMark]
            if !child.isStatement && child.signature == sig {
                frames[startMark] = SyntaxSpanNode(
                    span: span,
                    signature: sig,
                    isStatement: false,
                    kind: .expression,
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
                let updated = SyntaxSpanNode(span: span, signature: sig, isStatement: true, kind: .statement, children: child.children)
                frames[startMark] = updated
                statementNodes.append(updated)
                return
            }
        }
        let children = Array(frames[startMark...])
        frames.removeSubrange(startMark...)
        let node = SyntaxSpanNode(span: span, signature: sig, isStatement: true, kind: .statement, children: children)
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
    private struct LookupKey: Hashable, Sendable {
        let isStatement: Bool
        let signature: String
    }

    let rootSpan: SourceSpan?
    let nodes: [SyntaxSpanNode]
    var consumed: Set<Int> = []
    var lastBySignature: [String: SourceSpan] = [:]
    private var lookupBySignature: [LookupKey: [Int]]? = nil
    private var signatureCache = LilaSyntaxSignatureCache()

    static func == (lhs: DiagnosticSyntaxContext, rhs: DiagnosticSyntaxContext) -> Bool {
        lhs.rootSpan == rhs.rootSpan
            && lhs.nodes == rhs.nodes
            && lhs.consumed == rhs.consumed
            && lhs.lastBySignature == rhs.lastBySignature
            && lhs.lookupBySignature == rhs.lookupBySignature
    }

    init(rootSpan: SourceSpan?, nodes: [SyntaxSpanNode]) {
        self.rootSpan = rootSpan
        self.nodes = nodes
    }

    private mutating func ensureLookupIndex() {
        guard lookupBySignature == nil else { return }
        var index: [LookupKey: [Int]] = [:]
        for (idx, node) in nodes.enumerated() {
            let key = LookupKey(isStatement: node.isStatement, signature: node.signature)
            index[key, default: []].append(idx)
        }
        lookupBySignature = index
    }

    private mutating func findSpan(
        signature: String,
        isStatement: Bool,
        consume: Bool
    ) -> SourceSpan? {
        ensureLookupIndex()
        let key = LookupKey(isStatement: isStatement, signature: signature)
        if let candidates = lookupBySignature?[key] {
            for idx in candidates where !consumed.contains(idx) {
                if consume { consumed.insert(idx) }
                let span = nodes[idx].span
                lastBySignature[signature] = span
                return span
            }
        }
        return lastBySignature[signature]
    }

    mutating func resolve(expr: LilaExpr?, consume: Bool = false) -> SourceSpan? {
        guard let expr else { return nil }
        let sig = LilaSyntaxSignature.exprSignature(expr, cache: signatureCache)
        if let span = findSpan(signature: sig, isStatement: false, consume: consume) {
            return span
        }
        if case .comptimeExpr(let inner) = expr {
            let innerSig = LilaSyntaxSignature.exprSignature(inner, cache: signatureCache)
            return findSpan(signature: innerSig, isStatement: false, consume: consume)
        }
        return nil
    }

    mutating func resolve(stmt: LilaStmt?, consume: Bool = false) -> SourceSpan? {
        guard let stmt else { return nil }
        let sig = LilaSyntaxSignature.stmtSignature(stmt, cache: signatureCache)
        if let span = findSpan(signature: sig, isStatement: true, consume: consume) {
            return span
        }
        if case .documented(_, let inner) = stmt {
            return findSpan(signature: LilaSyntaxSignature.stmtSignature(inner, cache: signatureCache), isStatement: true, consume: consume)
        }
        if case .allowWarnings(let payload) = stmt {
            return resolve(stmt: payload.stmt, consume: consume)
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

    // MARK: - Declaration Header / Type-Syntax Lookup

    private func nodeIsWithin(_ node: SyntaxSpanNode, container: SourceSpan?) -> Bool {
        guard let container else { return true }
        let outerStart = container.utf8Offset
        let outerEnd = outerStart + container.length
        let innerStart = node.span.utf8Offset
        let innerEnd = innerStart + node.span.length
        return innerStart >= outerStart && innerEnd <= outerEnd
    }

    private func sortedNodes(kind: SyntaxSpanKind, within container: SourceSpan?) -> [SyntaxSpanNode] {
        nodes.filter { $0.kind == kind && nodeIsWithin($0, container: container) }
            .sorted { lhs, rhs in
                if lhs.span.utf8Offset != rhs.span.utf8Offset {
                    return lhs.span.utf8Offset < rhs.span.utf8Offset
                }
                if lhs.span.length != rhs.span.length {
                    return lhs.span.length < rhs.span.length
                }
                return lhs.signature < rhs.signature
            }
    }

    private func declarationNameMatches(_ node: SyntaxSpanNode, kind: String?, shortName: String) -> Bool {
        guard node.kind == .declarationName else { return false }
        let parts = node.signature.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "declName", String(parts[2]) == shortName else { return false }
        if let kind { return String(parts[1]) == kind }
        return true
    }

    func declarationNameSpan(
        kind: String? = nil,
        name: String,
        within container: SourceSpan? = nil,
        occurrence: Int = 0
    ) -> SourceSpan? {
        let short = LilaSyntaxSignature.shortName(name)
        let matches = sortedNodes(kind: .declarationName, within: container).filter {
            declarationNameMatches($0, kind: kind, shortName: short)
        }
        guard !matches.isEmpty else { return nil }
        let idx = min(max(0, occurrence), matches.count - 1)
        return matches[idx].span
    }

    func declarationHeaderSpan(
        kind: String? = nil,
        name: String,
        within container: SourceSpan? = nil
    ) -> SourceSpan? {
        let short = LilaSyntaxSignature.shortName(name)
        let matches = sortedNodes(kind: .declarationHeader, within: container).filter { node in
            let parts = node.signature.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0] == "declHeader", String(parts[2]) == short else { return false }
            if let kind { return String(parts[1]) == kind }
            return true
        }
        return matches.first?.span
    }

    func parameterNameSpan(name: String, within container: SourceSpan? = nil, occurrence: Int = 0) -> SourceSpan? {
        let sig = LilaSyntaxSignature.parameterNameSignature(name)
        let matches = sortedNodes(kind: .parameterName, within: container).filter { $0.signature == sig }
        guard !matches.isEmpty else { return nil }
        let idx = min(max(0, occurrence), matches.count - 1)
        return matches[idx].span
    }

    func fieldNameSpan(name: String, within container: SourceSpan? = nil, occurrence: Int = 0) -> SourceSpan? {
        let sig = LilaSyntaxSignature.fieldNameSignature(name)
        let matches = sortedNodes(kind: .fieldName, within: container).filter { $0.signature == sig }
        guard !matches.isEmpty else { return nil }
        let idx = min(max(0, occurrence), matches.count - 1)
        return matches[idx].span
    }

    func parameterSpan(index: Int, name: String, within container: SourceSpan? = nil) -> SourceSpan? {
        let sig = LilaSyntaxSignature.parameterSignature(index: index, name: name)
        return sortedNodes(kind: .parameter, within: container).first { $0.signature == sig }?.span
    }

    func callArgumentSpan(index: Int, label: String?, within container: SourceSpan? = nil) -> SourceSpan? {
        let sig = LilaSyntaxSignature.callArgumentSignature(index: index, label: label)
        let candidates = sortedNodes(kind: .callArgument, within: container)
        if let container {
            let direct = candidates.first {
                $0.signature == sig &&
                $0.span.utf8Offset >= container.utf8Offset &&
                $0.span.utf8Offset + $0.span.length <= container.utf8Offset + container.length
            }
            if let direct { return direct.span }
        }
        return candidates.first { $0.signature == sig }?.span
    }

    func fieldSpan(index: Int, name: String, within container: SourceSpan? = nil) -> SourceSpan? {
        let sig = LilaSyntaxSignature.fieldSignature(index: index, name: name)
        return sortedNodes(kind: .field, within: container).first { $0.signature == sig }?.span
    }

    func typeUseSpan(label: String, type: LilaType? = nil, within container: SourceSpan? = nil) -> SourceSpan? {
        let uses = sortedNodes(kind: .typeUse, within: container)
        if let type {
            let exact = LilaSyntaxSignature.typeUseSignature(label: label, type: type)
            if let hit = uses.first(where: { $0.signature == exact }) { return hit.span }
        }
        let prefix = "use:\(label):"
        return uses.first(where: { $0.signature.hasPrefix(prefix) })?.span
    }

    func typeNameSpan(for name: String, within container: SourceSpan? = nil) -> SourceSpan? {
        let sig = LilaSyntaxSignature.typeNameSignature(name)
        return sortedNodes(kind: .typeName, within: container).first { $0.signature == sig }?.span
    }

    func typeNodeSpan(for type: LilaType, within container: SourceSpan? = nil) -> SourceSpan? {
        let sig = LilaSyntaxSignature.typeNodeSignature(type)
        return sortedNodes(kind: .type, within: container).first { $0.signature == sig }?.span
    }

    func aliasTargetSpan(target: String, within container: SourceSpan? = nil) -> SourceSpan? {
        let sig = LilaSyntaxSignature.aliasTargetSignature(target)
        if let exact = sortedNodes(kind: .aliasTarget, within: container).first(where: { $0.signature == sig }) {
            return exact.span
        }
        // Dotted alias targets are recorded under their final path component.
        return typeNameSpan(for: target, within: container)
    }

    private func outermostTypeNodeSpan(within container: SourceSpan?) -> SourceSpan? {
        let candidates = sortedNodes(kind: .type, within: container)
        guard let outer = candidates.min(by: { lhs, rhs in
            if lhs.span.utf8Offset != rhs.span.utf8Offset {
                return lhs.span.utf8Offset < rhs.span.utf8Offset
            }
            return lhs.span.length > rhs.span.length
        }) else { return nil }
        // Prefer the outermost recorded type node (nested arguments have smaller spans).
        let containing = candidates.filter { node in
            let outerStart = node.span.utf8Offset
            let outerEnd = outerStart + node.span.length
            let s = outer.span.utf8Offset
            let e = s + outer.span.length
            return outerStart <= s && e <= outerEnd
        }
        return (containing.max(by: { $0.span.length < $1.span.length }) ?? outer).span
    }

    private func typeBaseShortName(_ type: LilaType) -> String? {
        switch type {
        case .custom(let name), .generic(let name, _):
            return LilaSyntaxSignature.shortName(name)
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .buffer, .moveRoot, .channelHandle, .pipeControlHandle, .pendingHandle, .pointer,
             .associated, .tuple, .function, .erasedClosure, .invocation,
             .threadHandle, .constant, .reflectDescriptor,
             .localComposite, .inferred:
            return nil
        }
    }

    private func typeChildren(_ type: LilaType) -> [LilaType] {
        switch type {
        case .generic(_, let args):
            return args
        case .buffer(let elem), .moveRoot(let elem), .channelHandle(let elem), .localComposite(let elem):
            return [elem]
        case .pointer(_, let pointee):
            return [pointee]
        case .associated(let base, _):
            return [base]
        case .tuple(let elements):
            return elements
        case .function(let params, let returnType, _),
             .erasedClosure(let params, let returnType, _):
            return params.map(\.type) + [returnType]
        case .invocation(let returnType, _), .threadHandle(let returnType):
            return [returnType]
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .custom, .constant, .reflectDescriptor, .inferred, .moveRoot, .pipeControlHandle, .pendingHandle:
            return []
        }
    }

    private func findTypeOccurrenceSpan(
        in type: LilaType,
        matchingShortName short: String,
        within container: SourceSpan?
    ) -> SourceSpan? {
        let matchedNodeSpan = typeNodeSpan(for: type, within: container)
        if let base = typeBaseShortName(type), base == short {
            if let matchedNodeSpan { return matchedNodeSpan }
            if let nameSpan = typeNameSpan(for: short, within: container) { return nameSpan }
        }
        let childContainer = matchedNodeSpan ?? container
        for child in typeChildren(type) {
            if let span = findTypeOccurrenceSpan(
                in: child,
                matchingShortName: short,
                within: childContainer
            ) {
                return span
            }
        }
        return nil
    }

    private func typeOccurrenceSpan(for name: String, within container: SourceSpan?) -> SourceSpan? {
        let short = LilaSyntaxSignature.shortName(name)
        let nameNodes = sortedNodes(kind: .typeName, within: container)
            .filter { $0.signature == LilaSyntaxSignature.typeNameSignature(short) }
        for nameNode in nameNodes {
            let containingTypes = sortedNodes(kind: .type, within: container).filter { typeNode in
                let outerStart = typeNode.span.utf8Offset
                let outerEnd = outerStart + typeNode.span.length
                let innerStart = nameNode.span.utf8Offset
                let innerEnd = innerStart + nameNode.span.length
                return outerStart <= innerStart && innerEnd <= outerEnd
            }
            if let innermost = containingTypes.min(by: { $0.span.length < $1.span.length }) {
                return innermost.span
            }
            return nameNode.span
        }
        return nil
    }

    private func directTypeArguments(within container: SourceSpan, for type: LilaType) -> [SyntaxSpanNode] {
        let all = sortedNodes(kind: .typeArgument, within: container)
        let direct = all.filter { candidate in
            !all.contains(where: { other in
                if other.span == candidate.span {
                    return other.signature != candidate.signature && other.signature < candidate.signature
                }
                let oStart = other.span.utf8Offset
                let oEnd = oStart + other.span.length
                let cStart = candidate.span.utf8Offset
                let cEnd = cStart + candidate.span.length
                return oStart <= cStart && cEnd <= oEnd
            })
        }
        if !direct.isEmpty { return direct }
        if case .generic(_, let args) = type {
            let count = min(args.count, all.count)
            return Array(all.prefix(count))
        }
        return all
    }

    private func matchingArgumentSpan(
        for type: LilaType,
        actual: String,
        within container: SourceSpan?
    ) -> SourceSpan? {
        guard case .generic(_, let args) = type else { return nil }
        guard let typeSpan = typeNodeSpan(for: type, within: container) else { return nil }
        let argNodes = directTypeArguments(within: typeSpan, for: type)
        let normalizedActual = actual.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        if let idx = args.firstIndex(where: { arg in
            let desc = arg.descriptionName
            return desc == normalizedActual || desc == actual || "'\(desc)'" == actual
        }), argNodes.indices.contains(idx) {
            return argNodes[idx].span
        }
        return preferredArgumentSpan(for: type, within: container)
    }

    private func preferredArgumentSpan(for type: LilaType, within container: SourceSpan?) -> SourceSpan? {
        guard case .generic(_, let args) = type,
              let typeSpan = typeNodeSpan(for: type, within: container) else {
            return nil
        }
        let argNodes = directTypeArguments(within: typeSpan, for: type)
        guard !argNodes.isEmpty else { return nil }
        if let idx = args.lastIndex(where: { arg in
            if case .constant = arg { return true }
            return false
        }), argNodes.indices.contains(idx) {
            return argNodes[idx].span
        }
        return argNodes.last?.span
    }

    /// Resolves declaration-header, type-only, and token-level diagnostics to an exact
    /// parser-recorded occurrence span.
    func resolveHeaderSpan(
        for error: LilaCompileError,
        anchorType: LilaType? = nil,
        containerSpan: SourceSpan? = nil
    ) -> SourceSpan? {
        let container = containerSpan

        if case .undefinedType(let name) = error.kind {
            if let anchorType,
               let span = findTypeOccurrenceSpan(
                   in: anchorType,
                   matchingShortName: LilaSyntaxSignature.shortName(name),
                   within: container
               ) {
                return span
            }
            if let span = typeOccurrenceSpan(for: name, within: container) { return span }
            return typeNameSpan(for: name, within: container)
        }
        if case .undefinedTypespec(let name) = error.kind {
            if let span = typeOccurrenceSpan(for: name, within: container) { return span }
            return typeNameSpan(for: name, within: container)
                ?? declarationNameSpan(name: name, within: container)
        }
        if case .expectedTypespec(let name) = error.kind {
            return typeOccurrenceSpan(for: name, within: container)
                ?? typeNameSpan(for: name, within: container)
        }
        if case .typespecUsedAsConcreteType(let name) = error.kind {
            if let anchorType,
               let span = findTypeOccurrenceSpan(
                   in: anchorType,
                   matchingShortName: LilaSyntaxSignature.shortName(name),
                   within: container
               ) {
                return span
            }
            return typeOccurrenceSpan(for: name, within: container)
                ?? typeNameSpan(for: name, within: container)
        }
        if case .moduleUsedAsType(let name) = error.kind {
            return typeOccurrenceSpan(for: name, within: container)
                ?? typeNameSpan(for: name, within: container)
        }
        if case .genericArgumentCountMismatch(let name, _, _) = error.kind {
            if let anchorType {
                if let span = findTypeOccurrenceSpan(
                    in: anchorType,
                    matchingShortName: LilaSyntaxSignature.shortName(name),
                    within: container
                ) {
                    return span
                }
                if let span = typeNodeSpan(for: anchorType, within: container) {
                    return span
                }
                if let span = outermostTypeNodeSpan(within: container) {
                    return span
                }
            }
            if let span = typeOccurrenceSpan(for: name, within: container) { return span }
            if let span = typeNameSpan(for: name, within: container) { return span }
            return outermostTypeNodeSpan(within: container)
        }
        if case .invalidComptimeArgument(_, _, let actual) = error.kind {
            if let anchorType,
               let span = matchingArgumentSpan(for: anchorType, actual: actual, within: container) {
                return span
            }
            if let anchorType, let span = typeNodeSpan(for: anchorType, within: container) {
                return span
            }
            return outermostTypeNodeSpan(within: container)
        }
        if case .constraintNotSatisfied(let typeName, _, _) = error.kind {
            if let anchorType,
               let span = matchingArgumentSpan(for: anchorType, actual: typeName, within: container) {
                return span
            }
            if let span = typeNameSpan(for: typeName, within: container) { return span }
            if let anchorType, let span = typeNodeSpan(for: anchorType, within: container) { return span }
            return outermostTypeNodeSpan(within: container)
        }
        if case .comptimeError = error.kind {
            if let anchorType,
               let span = preferredArgumentSpan(for: anchorType, within: container) {
                return span
            }
            if let anchorType, let span = typeNodeSpan(for: anchorType, within: container) {
                return span
            }
            return nil
        }
        if case .duplicateParameter(let name) = error.kind {
            let matches = sortedNodes(kind: .parameterName, within: container).filter {
                $0.signature == LilaSyntaxSignature.parameterNameSignature(name)
            }
            if let last = matches.last { return last.span }
            return parameterNameSpan(name: name, within: container)
                ?? declarationNameSpan(name: name, within: container)
        }
        if case .duplicateTypeParameter(let name) = error.kind {
            if let span = sortedNodes(kind: .typeParameterName, within: container).last(where: {
                $0.signature == LilaSyntaxSignature.typeNameSignature(name) || $0.signature.hasSuffix(":\(name)")
            })?.span {
                return span
            }
            return declarationNameSpan(name: name, within: container)
                ?? typeNameSpan(for: name, within: container)
        }
        if case .duplicateDeclaration(let name) = error.kind {
            if let span = declarationNameSpan(name: name, within: container) { return span }
            if let span = fieldNameSpan(name: name, within: container) { return span }
            if let span = parameterNameSpan(name: name, within: container) { return span }
            return typeNameSpan(for: name, within: container)
        }
        if case .duplicateVariable(let name) = error.kind {
            return declarationNameSpan(name: name, within: container)
                ?? parameterNameSpan(name: name, within: container)
                ?? fieldNameSpan(name: name, within: container)
        }
        if case .duplicateMember(_, let member) = error.kind {
            let rawMember = member.hasPrefix("operator ")
                ? String(member.dropFirst("operator ".count))
                : member
            if let span = fieldNameSpan(name: rawMember, within: container) { return span }
            if let span = declarationNameSpan(name: rawMember, within: container) { return span }
            if let span = typeNameSpan(for: rawMember, within: container) { return span }
            return nil
        }
        if case .duplicateVariant(_, let variant) = error.kind {
            return declarationNameSpan(name: variant, within: container)
        }
        if case .cannotRedefineBuiltInType(let name) = error.kind {
            return declarationNameSpan(name: name, within: container)
                ?? typeNameSpan(for: name, within: container)
        }
        if case .cannotRedefineBuiltInTypespec(let name) = error.kind {
            return declarationNameSpan(name: name, within: container)
                ?? typeNameSpan(for: name, within: container)
        }
        if case .circularAlias(let name) = error.kind {
            return declarationNameSpan(name: name, within: container)
        }
        if case .circularNewtype(let name) = error.kind {
            return declarationNameSpan(name: name, within: container)
        }
        if case .circularTypespec(let name) = error.kind {
            return declarationNameSpan(name: name, within: container)
        }
        if case .unresolvedAliasTarget(_, let target) = error.kind {
            if let span = aliasTargetSpan(target: target, within: container) { return span }
            return typeOccurrenceSpan(for: target, within: container)
                ?? typeNameSpan(for: target, within: container)
        }
        if case .invalidAliasTarget(_, let target, _) = error.kind {
            if let span = aliasTargetSpan(target: target, within: container) { return span }
            return typeOccurrenceSpan(for: target, within: container)
                ?? typeNameSpan(for: target, within: container)
        }
        if case .invalidOpenPath = error.kind {
            return sortedNodes(kind: .modulePath, within: container).first?.span
        }
        if case .invalidOpenItem = error.kind {
            return sortedNodes(kind: .modulePath, within: container).first?.span
        }
        if case .inaccessibleModule = error.kind {
            return sortedNodes(kind: .modulePath, within: container).first?.span
        }
        if case .strictnessUnusedOpen = error.kind {
            if let header = sortedNodes(kind: .declarationHeader, within: container).first(where: {
                $0.signature.hasPrefix("declHeader:open:")
            }) {
                return header.span
            }
            return sortedNodes(kind: .modulePath, within: container).first?.span
        }
        if case .moduleLevelVarNotSupported(let name) = error.kind {
            return declarationNameSpan(name: name, within: container)
                ?? typeNameSpan(for: name, within: container)
        }
        if case .strictnessMissingDocumentation(_, let name) = error.kind {
            if let span = declarationNameSpan(name: name, within: container) { return span }
            if let span = declarationHeaderSpan(name: name, within: container) { return span }
            if let pathNode = sortedNodes(kind: .modulePath, within: container).first {
                return pathNode.span
            }
            return nil
        }
        if case .strictnessMissingSideEffects(let target, _) = error.kind {
            return declarationNameSpan(name: target, within: container)
                ?? declarationHeaderSpan(name: target, within: container)
        }
        if case .strictnessUnusedParameter(let name, _) = error.kind {
            let matches = sortedNodes(kind: .parameterName, within: container).filter {
                $0.signature == LilaSyntaxSignature.parameterNameSignature(name)
            }
            return matches.last?.span ?? parameterNameSpan(name: name, within: container)
        }
        if case .strictnessUnusedLocal(let name) = error.kind {
            return declarationNameSpan(name: name, within: container)
        }
        if case .strictnessUnnecessaryMutability(let target, _) = error.kind {
            return declarationNameSpan(name: target, within: container)
                ?? fieldNameSpan(name: target, within: container)
        }
        if case .publicSignatureExposesLessVisibleType(_, let typeName) = error.kind {
            return typeOccurrenceSpan(for: typeName, within: container)
                ?? typeNameSpan(for: typeName, within: container)
        }
        if case .voidVariable(let name) = error.kind {
            return declarationNameSpan(name: name, within: container)
                ?? fieldNameSpan(name: name, within: container)
                ?? parameterNameSpan(name: name, within: container)
                ?? typeNameSpan(for: name, within: container)
        }
        return nil
    }
}

/// Resolves a canonical declaration name (including monomorphized/where/fresh suffixes)
/// to its original parsed declaration span.
private func resolveSyntaxDeclarationSpan(
    name: String,
    lookup: (String) -> SourceSpan?
) -> SourceSpan? {
    if let direct = lookup(name) { return direct }
    var base = name
    for marker in ["__mono<", "__inv<", ".__inv<"] {
        if let r = base.range(of: marker) {
            base = String(base[..<r.lowerBound])
        }
    }
    if let direct = lookup(base) { return direct }
    if let whereRange = base.range(of: ".where.") {
        let enclosing = String(base[..<whereRange.lowerBound])
        if let direct = lookup(enclosing) { return direct }
    }
    if let hash = base.lastIndex(of: "#") {
        let suffix = base[base.index(after: hash)...]
        if !suffix.isEmpty && suffix.allSatisfy({ $0.isNumber }) {
            let stripped = String(base[..<hash])
            if let direct = lookup(stripped) { return direct }
        }
    }
    return nil
}

func resolveSyntaxDeclarationSpan(name: String, declSpans: [String: SourceSpan]) -> SourceSpan? {
    resolveSyntaxDeclarationSpan(name: name) { declSpans[$0] }
}

func resolveSyntaxDeclarationSpan(
    name: String,
    declSpans: LilaOverlayDictionary<String, SourceSpan>
) -> SourceSpan? {
    resolveSyntaxDeclarationSpan(name: name) { declSpans[$0] }
}

/// Extracts the declaration name attached to a statement (if any), ignoring
/// documentation wrappers.
func syntaxDeclarationName(in stmt: LilaStmt) -> String? {
    switch stmt {
    case .documented(_, let inner):
        return syntaxDeclarationName(in: inner)
    case .allowWarnings(let payload):
        return syntaxDeclarationName(in: payload.stmt)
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
         .continueStmt, .returnStmt, .block, .matchStmt, .comptimeBlock,
         .comptimeIf, .comptimeMatch, .expr:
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
    var matches: [(span: SourceSpan, nodes: [SyntaxSpanNode])] = []
    for (span, nodes) in tree.syntaxNodesByStatementSpan {
        if nodes.contains(where: { $0.isStatement && $0.signature == signature }) {
            matches.append((span, nodes))
        }
    }
    matches.sort { lhs, rhs in
        if lhs.span.utf8Offset != rhs.span.utf8Offset { return lhs.span.utf8Offset < rhs.span.utf8Offset }
        if lhs.span.length != rhs.span.length { return lhs.span.length > rhs.span.length }
        return (lhs.span.file ?? "") < (rhs.span.file ?? "")
    }
    return matches.first?.nodes
}

/// Builds a diagnostic syntax context for a named declaration using the module tree.
func syntaxDiagnosticContext(forDeclarationName name: String, in tree: LilaModuleTree?) -> DiagnosticSyntaxContext? {
    guard let tree,
          let span = resolveSyntaxDeclarationSpan(name: name, declSpans: tree.declSpans),
          let nodes = tree.syntaxNodesByStatementSpan[span] else {
        return nil
    }
    return DiagnosticSyntaxContext(rootSpan: span, nodes: nodes)
}

func syntaxDiagnosticContext(forStatementSpan span: SourceSpan, in tree: LilaModuleTree?) -> DiagnosticSyntaxContext? {
    guard let nodes = tree?.syntaxNodesByStatementSpan[span] else { return nil }
    return DiagnosticSyntaxContext(rootSpan: span, nodes: nodes)
}

func syntaxDiagnosticContext(forStatement stmt: LilaStmt, in tree: LilaModuleTree?) -> DiagnosticSyntaxContext? {
    guard let nodes = syntaxNodes(forStatement: stmt, in: tree) else { return nil }
    return DiagnosticSyntaxContext(rootSpan: nil, nodes: nodes)
}

func syntaxDiagnosticContext(forRawStatement stmt: LilaStmt, in tree: LilaModuleTree?) -> DiagnosticSyntaxContext? {
    let bare = stmt.unwrappingDoc.stmt
    if let name = syntaxDeclarationName(in: bare),
       let context = syntaxDiagnosticContext(forDeclarationName: name, in: tree) {
        return context
    }
    return syntaxDiagnosticContext(forStatement: bare, in: tree)
}

/// All unique parser-recorded syntax nodes in a module tree, in deterministic source order.
func allSyntaxNodes(in tree: LilaModuleTree) -> [SyntaxSpanNode] {
    var seen = Set<String>()
    var result: [SyntaxSpanNode] = []
    var entries: [(span: SourceSpan, nodes: [SyntaxSpanNode])] = []
    entries.reserveCapacity(tree.syntaxNodesByStatementSpan.count)
    for (rootSpan, nodes) in tree.syntaxNodesByStatementSpan {
        entries.append((rootSpan, nodes))
    }
    entries.sort { lhs, rhs in
        if lhs.span.utf8Offset != rhs.span.utf8Offset { return lhs.span.utf8Offset < rhs.span.utf8Offset }
        if lhs.span.length != rhs.span.length { return lhs.span.length > rhs.span.length }
        return (lhs.span.file ?? "") < (rhs.span.file ?? "")
    }
    for (_, nodes) in entries {
        for node in nodes {
            let key = "\(node.span.file ?? ""):\(node.span.utf8Offset):\(node.span.length):\(node.kind.rawValue):\(node.signature)"
            if seen.insert(key).inserted {
                result.append(node)
            }
        }
    }
    return result
}

/// Error-aware parser-node fallback used when a diagnostic escapes per-declaration contexts
/// (e.g. post-check audits or module-tree construction).
func resolveParserDiagnosticSpan(for error: LilaCompileError, in tree: LilaModuleTree?) -> SourceSpan? {
    guard let tree else { return nil }
    if case .publicSignatureExposesLessVisibleType(let decl, _) = error.kind,
       let context = syntaxDiagnosticContext(forDeclarationName: decl, in: tree),
       let span = context.resolveHeaderSpan(for: error) {
        return span
    }
    if case .strictnessMissingDocumentation(_, let name) = error.kind,
       let context = syntaxDiagnosticContext(forDeclarationName: name, in: tree),
       let span = context.resolveHeaderSpan(for: error) {
        return span
    }
    if case .strictnessMissingSideEffects(let target, _) = error.kind,
       let context = syntaxDiagnosticContext(forDeclarationName: target, in: tree),
       let span = context.resolveHeaderSpan(for: error) {
        return span
    }
    if case .duplicateDeclaration(let name) = error.kind,
       let context = syntaxDiagnosticContext(forDeclarationName: name, in: tree),
       let span = context.resolveHeaderSpan(for: error) {
        return span
    }
    if case .strictnessUnusedParameter(_, let callable) = error.kind,
       let context = syntaxDiagnosticContext(forDeclarationName: callable, in: tree),
       let span = context.resolveHeaderSpan(for: error) {
        return span
    }
    let allNodes = allSyntaxNodes(in: tree)
    guard !allNodes.isEmpty else { return nil }
    let context = DiagnosticSyntaxContext(rootSpan: nil, nodes: allNodes)
    return context.resolveHeaderSpan(for: error)
}

func attachParserDiagnosticSpanIfNeeded(
    _ error: LilaCompileError,
    context: DiagnosticSyntaxContext?,
    anchorType: LilaType? = nil,
    containerSpan: SourceSpan? = nil
) -> LilaCompileError {
    guard error.span == nil,
          let context,
          let span = context.resolveHeaderSpan(
              for: error,
              anchorType: anchorType,
              containerSpan: containerSpan
          ) else {
        return error
    }
    return error.withSpan(span)
}
