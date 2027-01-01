// LoweredAST.swift
//
// Strictly lowered, post-type-checking AST (`LoweredStmt`, `LoweredExpr`, `LoweredExprKind`)
// paired with a checked-expression type side-table (`CheckedExprTypeTable` keyed by `LoweredExprID`).
//
// Surface-only syntax (`.forEachLoop`, `.subscriptAssignment`, `.arrayLiteral`, `.rangeExpr`,
// `.rangeSlice`, `.closureExpr`, `.genericCall`, `.qualifiedVariant`, `.variantCandidates`,
// `.invocation`, `.closureDecl`, `.stmtWithWhere`, `.documented`, `.moduleHeader`, `.moduleDecl`,
// `.openDecl`, `.strictnessDirective`, compile-time type aliases/newtypes/typespecs, and `.forLoop`)
// does not exist in `LoweredAST`, guaranteeing by construction that unlowered variants never
// reach `LilaIRLowerer` or `CaptureAnalyzer`.

public struct LoweredExprID: Hashable, Sendable, CustomStringConvertible {
    public let rawValue: Int

    public init(_ rawValue: Int) {
        self.rawValue = rawValue
    }

    public var description: String {
        "#\(rawValue)"
    }
}

/// Checked-expression type side table keyed by `LoweredExprID`.
/// `maxID` tracks the largest recorded `rawValue` (`-1` when empty) and stays in sync via
/// `record`/`merge`; `merge` overwrites existing entries for the same ID.
public struct CheckedExprTypeTable: Equatable, Sendable {
    public private(set) var types: [LoweredExprID: LilaType] = [:]
    public private(set) var maxID: Int = -1

    public init() {}

    public subscript(id: LoweredExprID) -> LilaType? {
        types[id]
    }

    public mutating func record(_ type: LilaType, for id: LoweredExprID) {
        types[id] = type
        if id.rawValue > maxID {
            maxID = id.rawValue
        }
    }

    public mutating func merge(_ other: CheckedExprTypeTable) {
        for (id, ty) in other.types {
            types[id] = ty
        }
        if other.maxID > maxID {
            maxID = other.maxID
        }
    }

    public var count: Int { types.count }
    public var isEmpty: Bool { types.isEmpty }
}

/// Exact parser-produced source spans keyed by `LoweredExprID`.
public struct CheckedExprSpanTable: Equatable, Sendable {
    public private(set) var spans: [LoweredExprID: SourceSpan] = [:]
    public private(set) var maxID: Int = -1

    public init() {}

    public subscript(id: LoweredExprID) -> SourceSpan? {
        spans[id]
    }

    public mutating func record(_ span: SourceSpan, for id: LoweredExprID) {
        spans[id] = span
        if id.rawValue > maxID {
            maxID = id.rawValue
        }
    }

    public mutating func merge(_ other: CheckedExprSpanTable) {
        for (id, span) in other.spans {
            spans[id] = span
        }
        if other.maxID > maxID {
            maxID = other.maxID
        }
    }

    public var count: Int { spans.count }
    public var isEmpty: Bool { spans.isEmpty }
}

public struct LoweredCallArg: Equatable, Sendable {
    public let label: String?
    public let marker: LilaArgMarker
    public let expr: LoweredExpr
    public let isDefault: Bool

    public init(
        label: String? = nil,
        marker: LilaArgMarker = .none,
        expr: LoweredExpr,
        isDefault: Bool = false
    ) {
        self.label = label
        self.marker = marker
        self.expr = expr
        self.isDefault = isDefault
    }
}

public struct LoweredFieldInit: Equatable, Sendable {
    public let name: String
    public let expr: LoweredExpr

    public init(name: String, expr: LoweredExpr) {
        self.name = name
        self.expr = expr
    }
}

public struct LoweredClosureCapture: Equatable, Sendable {
    public let name: String
    public let type: LilaType
    public let initExpr: LoweredExpr
    public let isOwnedMove: Bool
    public let isMutable: Bool

    public init(name: String, type: LilaType, initExpr: LoweredExpr, isOwnedMove: Bool, isMutable: Bool = false) {
        self.name = name
        self.type = type
        self.initExpr = initExpr
        self.isOwnedMove = isOwnedMove
        self.isMutable = isMutable
    }
}

/// A lowered `match` arm. Unlike surface `LilaMatchArm.==` (which ignores type-checker
/// metadata), synthesized equality includes `borrowedBindings` because IR lowering uses the
/// borrowed/owned binding distinction to emit different code for otherwise identical arms.
public struct LoweredMatchArm: Equatable, Sendable {
    public let pattern: LilaPattern
    public let guardExpr: LoweredExpr?
    public let body: [LoweredStmt]
    public let borrowedBindings: [String: LilaType]

    public init(
        pattern: LilaPattern,
        guardExpr: LoweredExpr? = nil,
        body: [LoweredStmt],
        borrowedBindings: [String: LilaType] = [:]
    ) {
        self.pattern = pattern
        self.guardExpr = guardExpr
        self.body = body
        self.borrowedBindings = borrowedBindings
    }
}

public struct LoweredObjectField: Equatable, Sendable {
    public let visibility: LilaVisibility
    public let isMutable: Bool
    public let name: String
    public let type: LilaType
    public let defaultValue: LoweredExpr?
    public let docComment: String?

    public init(
        visibility: LilaVisibility = .isolated,
        isMutable: Bool,
        name: String,
        type: LilaType,
        defaultValue: LoweredExpr? = nil,
        docComment: String? = nil
    ) {
        self.visibility = visibility
        self.isMutable = isMutable
        self.name = name
        self.type = type
        self.defaultValue = defaultValue
        self.docComment = docComment
    }
}

public struct LoweredObjectInit: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let visibility: LilaVisibility
    public let params: [LilaParam]
    public let body: [LoweredStmt]
    public let docComment: String?

    public init(
        annotations: LilaAnnotations = .empty,
        visibility: LilaVisibility = .public,
        params: [LilaParam],
        body: [LoweredStmt],
        docComment: String? = nil
    ) {
        self.annotations = annotations
        self.visibility = visibility
        self.params = params
        self.body = body
        self.docComment = docComment
    }
}

public struct LoweredObjectDeinit: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let body: [LoweredStmt]

    public init(annotations: LilaAnnotations = .empty, body: [LoweredStmt]) {
        self.annotations = annotations
        self.body = body
    }
}

public struct LoweredObjectMethod: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let visibility: LilaVisibility
    public let isMutating: Bool
    public let isConsuming: Bool
    public let isStatic: Bool
    public let isStaticConstant: Bool
    public let name: String
    public let params: [LilaParam]
    public let returnType: LilaType
    public let body: [LoweredStmt]
    public let docComment: String?

    public init(
        annotations: LilaAnnotations = .empty,
        visibility: LilaVisibility = .private,
        isMutating: Bool = false,
        isConsuming: Bool = false,
        isStatic: Bool = false,
        isStaticConstant: Bool = false,
        name: String,
        params: [LilaParam],
        returnType: LilaType,
        body: [LoweredStmt],
        docComment: String? = nil
    ) {
        self.annotations = annotations
        self.visibility = visibility
        self.isMutating = isMutating
        self.isConsuming = isConsuming
        self.isStatic = isStatic
        self.isStaticConstant = isStaticConstant
        self.name = name
        self.params = params
        self.returnType = returnType
        self.body = body
        self.docComment = docComment
    }
}

public struct LoweredExpr: Equatable, Sendable {
    public let id: LoweredExprID
    public let kind: LoweredExprKind

    public init(id: LoweredExprID, kind: LoweredExprKind) {
        self.id = id
        self.kind = kind
    }
}

public indirect enum LoweredExprKind: Equatable, Sendable {
    case intLiteral(String)
    case floatLiteral(String)
    case int8(Int8)
    case int16(Int16)
    case int32(Int32)
    case int64(Int64)
    case uint8(UInt8)
    case uint16(UInt16)
    case uint32(UInt32)
    case uint64(UInt64)
    case float32(Float)
    case float64(Double)
    case numericConvert(target: LilaType, expr: LoweredExpr)
    case string(String)
    case boolean(Bool)
    case variable(String)
    case selfRef
    case unary(op: LilaUnaryOp, expr: LoweredExpr)
    case binary(op: LilaBinaryOp, lhs: LoweredExpr, rhs: LoweredExpr)
    case call(name: String, args: [LoweredCallArg])
    case memberAccess(target: LoweredExpr, member: String)
    case methodCall(target: LoweredExpr, method: String, args: [LoweredCallArg])
    case callValue(callee: LoweredExpr, args: [LoweredCallArg])
    case functionRef(String)
    case methodReference(String)
    case constructUnion(typeName: String, variant: String, args: [LoweredCallArg])
    case intrinsicCall(name: String, typeArgs: [LilaType], args: [LoweredExpr])
    case constructBuffer(elements: [LoweredExpr], capacity: Int)
    case constructObjectDirect(typeName: String, fields: [LoweredFieldInit])
    case constructTuple(type: LilaType, elements: [LoweredExpr])
    case comptimeExpr(LoweredExpr)
    case compileError(LoweredExpr)
    case reflectCall(method: String, targetType: LilaType?, args: [LoweredExpr])
    case take(LoweredExpr)
    case mutBorrow(LoweredExpr)
    case allocPointer(kind: LilaPointerKind, value: LoweredExpr)
    case convertPointer(kind: LilaPointerKind, expr: LoweredExpr)
    case createInvocation(functionName: String, args: [LoweredExpr], movedVars: [LilaMovedArgInfo], defaultArgIndices: [Int])
    case tryExpr(LoweredExpr, targetResultType: String?)
    case loweredClosure(
        name: String,
        annotations: LilaAnnotations,
        captures: [LoweredClosureCapture],
        params: [LilaParam],
        returnType: LilaType,
        body: [LoweredStmt]
    )
    case optionalTake(target: LoweredExpr, unionType: LilaType)
}

public indirect enum LoweredStmt: Equatable, Sendable {
    case letDecl(visibility: LilaVisibility, name: String, type: LilaType, value: LoweredExpr)
    case letDestructure(
        visibility: LilaVisibility,
        pattern: LilaPattern,
        type: LilaType,
        value: LoweredExpr,
        bindingTypes: [String: LilaType]
    )
    case varDecl(name: String, type: LilaType, value: LoweredExpr)
    case assignment(name: String, value: LoweredExpr)
    case memberAssignment(target: LoweredExpr, member: String, value: LoweredExpr)
    case ifElse(cond: LoweredExpr, thenBranch: [LoweredStmt], elseBranch: [LoweredStmt]?)
    case whileLoop(cond: LoweredExpr, body: [LoweredStmt])
    case forRangeLoop(varName: String, start: LoweredExpr, end: LoweredExpr, isInclusive: Bool, body: [LoweredStmt])
    case breakStmt
    case continueStmt
    case funcDecl(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        isComptime: Bool,
        name: String,
        params: [LilaParam],
        returnType: LilaType,
        body: [LoweredStmt]
    )
    case returnStmt(LoweredExpr?)
    case block([LoweredStmt])
    case structDecl(
        visibility: LilaVisibility,
        isLocal: Bool,
        name: String,
        fields: [LilaStructField],
        deinitBody: [LoweredStmt]?
    )
    case unionDecl(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        name: String,
        variants: [LilaUnionVariant],
        methods: [LoweredObjectMethod]
    )
    case matchStmt(subject: LoweredExpr, arms: [LoweredMatchArm])
    case objectDecl(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        isSynchronized: Bool,
        isIsolated: Bool,
        isLocal: Bool,
        name: String,
        fields: [LoweredObjectField],
        initializer: LoweredObjectInit?,
        deinitDecl: LoweredObjectDeinit?,
        methods: [LoweredObjectMethod]
    )
    case comptimeBlock([LoweredStmt])
    case expr(LoweredExpr)
}

/// Provenance of a top-level lowered statement, used to isolate declaration
/// units from synthetic helpers and to keep relocatable IR chunking scoped to
/// declarations whose origin makes them safe to share across programs.
public struct LilaLoweredStatementOrigin: Equatable, Sendable {
    public let name: String?
    public let kind: String
    public let isStdlib: Bool
    public let isStdlibSpecialization: Bool

    public init(
        name: String?,
        kind: String,
        isStdlib: Bool,
        isStdlibSpecialization: Bool = false
    ) {
        self.name = name
        self.kind = kind
        self.isStdlib = isStdlib
        self.isStdlibSpecialization = isStdlibSpecialization
    }
}

/// Links a synthesized unboxed callable struct (`__LilaClosure_N` or `__LilaFnItem_*`)
/// to its lowered direct-call target function name and whether it takes a self argument.
public struct LoweredCallableStructTarget: Equatable, Hashable, Sendable {
    public let funcName: String
    public let takesSelf: Bool
    public let tier: CallableTier

    public init(funcName: String, takesSelf: Bool, tier: CallableTier = .call) {
        self.funcName = funcName
        self.takesSelf = takesSelf
        self.tier = tier
    }
}

public struct LoweredProgram: Equatable, Sendable {
    public let statements: [LoweredStmt]
    public let exprTypes: CheckedExprTypeTable
    public let exprSpans: CheckedExprSpanTable
    public let mainName: String?
    public let mainReturnType: LilaType
    /// Deterministic compilation identity used to key whole-module IR caches.
    /// Nil marks the program uncacheable (for example when comptime evaluation
    /// observed host/nondeterministic state).
    public var cacheKey: String? = nil
    /// Deterministic content fingerprint of this lowered program, computed when
    /// whole-module caching is enabled and the program is host-deterministic.
    var cacheIdentity: String? = nil
    /// Aligned with top-level `statements`; empty when provenance is unavailable.
    public var declarationOrigins: [LilaLoweredStatementOrigin] = []
    /// Content-derived stdlib snapshot identity for per-declaration chunk keys.
    public var stdlibSnapshotID: String = ""
    /// Build-mode/platform/schema identity for per-declaration chunk keys.
    public var buildKey: String = ""
    /// Synthesized unboxed callable struct names mapped to their direct-call targets.
    public var callableStructTargets: [String: LoweredCallableStructTarget] = [:]

    public init(
        statements: [LoweredStmt],
        exprTypes: CheckedExprTypeTable,
        exprSpans: CheckedExprSpanTable = CheckedExprSpanTable(),
        mainName: String?,
        mainReturnType: LilaType,
        cacheKey: String? = nil,
        callableStructTargets: [String: LoweredCallableStructTarget] = [:]
    ) {
        self.statements = statements
        self.exprTypes = exprTypes
        self.exprSpans = exprSpans
        self.mainName = mainName
        self.mainReturnType = mainReturnType
        self.cacheKey = cacheKey
        self.callableStructTargets = callableStructTargets
    }

    /// Materializes the content-derived cache key for backends that consult
    /// IR/bytecode/C caches. Safe to call repeatedly; no-op when the program is
    /// uncacheable or already keyed.
    @discardableResult
    public mutating func materializeCacheKeys() -> String? {
        LilaLoweredProgramIdentity.materializeCacheKeys(&self)
    }

    public static func == (lhs: LoweredProgram, rhs: LoweredProgram) -> Bool {
        lhs.statements == rhs.statements
            && lhs.exprTypes == rhs.exprTypes
            && lhs.exprSpans == rhs.exprSpans
            && lhs.mainName == rhs.mainName
            && lhs.mainReturnType == rhs.mainReturnType
    }
}

public protocol LoweredASTVisitor {
    /// Visits a statement before its children. Return `false` to skip `stmt.walkChildren(&self)`.
    mutating func visitStmt(_ stmt: LoweredStmt) throws -> Bool
    /// Visits an expression before its children. Return `false` to skip `expr.walkChildren(&self)`.
    mutating func visitExpr(_ expr: LoweredExpr) throws -> Bool
}

extension LoweredASTVisitor {
    public mutating func visitStmt(_ stmt: LoweredStmt) throws -> Bool { true }
    public mutating func visitExpr(_ expr: LoweredExpr) throws -> Bool { true }

    public mutating func walk(_ stmt: LoweredStmt) throws {
        if try visitStmt(stmt) {
            try stmt.walkChildren(&self)
        }
    }

    public mutating func walk(_ stmts: [LoweredStmt]) throws {
        for stmt in stmts {
            try walk(stmt)
        }
    }

    public mutating func walk(_ expr: LoweredExpr) throws {
        if try visitExpr(expr) {
            try expr.walkChildren(&self)
        }
    }
}

extension LoweredStmt {
    public func walkChildren(_ visitor: inout some LoweredASTVisitor) throws {
        switch self {
        case .breakStmt, .continueStmt:
            break
        case .letDecl(_, _, _, let value),
             .varDecl(_, _, let value),
             .assignment(_, let value):
            try visitor.walk(value)
        case .letDestructure(_, _, _, let value, _):
            try visitor.walk(value)
        case .memberAssignment(let target, _, let value):
            try visitor.walk(target)
            try visitor.walk(value)
        case .ifElse(let cond, let thenBranch, let elseBranch):
            try visitor.walk(cond)
            try visitor.walk(thenBranch)
            if let elseBranch {
                try visitor.walk(elseBranch)
            }
        case .whileLoop(let cond, let body):
            try visitor.walk(cond)
            try visitor.walk(body)
        case .forRangeLoop(_, let start, let end, _, let body):
            try visitor.walk(start)
            try visitor.walk(end)
            try visitor.walk(body)
        case .funcDecl(_, _, _, _, _, _, let body):
            try visitor.walk(body)
        case .returnStmt(let expr):
            if let expr {
                try visitor.walk(expr)
            }
        case .block(let body), .comptimeBlock(let body):
            try visitor.walk(body)
        case .structDecl(_, _, _, _, let deinitBody):
            if let deinitBody {
                try visitor.walk(deinitBody)
            }
        case .unionDecl(_, _, _, _, let methods):
            for method in methods {
                try visitor.walk(method.body)
            }
        case .matchStmt(let subject, let arms):
            try visitor.walk(subject)
            for arm in arms {
                if let g = arm.guardExpr {
                    try visitor.walk(g)
                }
                try visitor.walk(arm.body)
            }
        case .objectDecl(_, _, _, _, _, _, let fields, let initializer, let deinitDecl, let methods):
            try walkObjectDeclChildren(
                &visitor,
                fields: fields,
                initializer: initializer,
                deinitDecl: deinitDecl,
                methods: methods
            )
        case .expr(let expr):
            try visitor.walk(expr)
        }
    }

    /// Extracted from `walkChildren` so the recursive lowering walker's dispatcher frame
    /// does not reserve slots for all of the object declaration's child payloads under `-Onone`.
    private func walkObjectDeclChildren(
        _ visitor: inout some LoweredASTVisitor,
        fields: [LoweredObjectField],
        initializer: LoweredObjectInit?,
        deinitDecl: LoweredObjectDeinit?,
        methods: [LoweredObjectMethod]
    ) throws {
        for field in fields {
            if let def = field.defaultValue {
                try visitor.walk(def)
            }
        }
        if let initializer {
            try visitor.walk(initializer.body)
        }
        if let deinitDecl {
            try visitor.walk(deinitDecl.body)
        }
        for method in methods {
            try visitor.walk(method.body)
        }
    }
}

extension LoweredExpr {
    public func walkChildren(_ visitor: inout some LoweredASTVisitor) throws {
        switch kind {
        case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64, .float32, .float64,
             .string, .boolean, .variable, .selfRef, .functionRef, .methodReference:
            break
        case .numericConvert(_, let inner),
             .unary(_, let inner),
             .memberAccess(let inner, _),
             .comptimeExpr(let inner),
             .compileError(let inner),
             .take(let inner),
             .mutBorrow(let inner),
             .allocPointer(_, let inner),
             .convertPointer(_, let inner),
             .tryExpr(let inner, _),
             .optionalTake(let inner, _):
            try visitor.walk(inner)
        case .binary(_, let lhs, let rhs):
            try visitor.walk(lhs)
            try visitor.walk(rhs)
        case .call(_, let args), .constructUnion(_, _, let args):
            for arg in args {
                try visitor.walk(arg.expr)
            }
        case .methodCall(let target, _, let args):
            try visitor.walk(target)
            for arg in args {
                try visitor.walk(arg.expr)
            }
        case .callValue(let callee, let args):
            try visitor.walk(callee)
            for arg in args {
                try visitor.walk(arg.expr)
            }
        case .intrinsicCall(_, _, let args),
             .reflectCall(_, _, let args),
             .createInvocation(_, let args, _, _):
            for arg in args {
                try visitor.walk(arg)
            }
        case .constructBuffer(let elements, _):
            for el in elements {
                try visitor.walk(el)
            }
        case .constructObjectDirect(_, let fields):
            for field in fields {
                try visitor.walk(field.expr)
            }
        case .constructTuple(_, let elements):
            for element in elements {
                try visitor.walk(element)
            }
        case .loweredClosure(_, _, let captures, _, _, let body):
            for cap in captures {
                try visitor.walk(cap.initExpr)
            }
            try visitor.walk(body)
        }
    }
}
