// ASTDeclarations.swift
//
// AST declaration, signature, parameter, field, pattern-arm, typespec,
// module/open, and capture descriptors (`LilaParam`, `LilaObjectMethod`, etc.).

public enum LilaArgMarker: Equatable, Hashable, Sendable {
    case none
    case mut
    case take
}

public struct LilaCallArg: Equatable, Sendable {
    public let label: String?
    public let marker: LilaArgMarker
    public let expr: LilaExpr

    public init(label: String? = nil, marker: LilaArgMarker = .none, expr: LilaExpr) {
        self.label = label
        self.marker = marker
        self.expr = expr
    }
}

public struct LilaParam: Equatable, Hashable, Sendable {
    public let name: String
    public let type: LilaType
    public let isTake: Bool
    public let isComptime: Bool
    public let isMutable: Bool

    public init(
        name: String,
        type: LilaType,
        isTake: Bool = false,
        isComptime: Bool = false,
        isMutable: Bool = false
    ) {
        self.name = name
        self.type = type
        self.isTake = isTake
        self.isComptime = isComptime
        self.isMutable = isMutable
    }
}

public struct LilaMovedArgInfo: Equatable, Hashable, Sendable {
    public let index: Int
    public let varName: String

    public init(index: Int, varName: String) {
        self.index = index
        self.varName = varName
    }
}

public struct LilaStructField: Equatable, Sendable {
    public let name: String
    public let type: LilaType

    public init(name: String, type: LilaType) {
        self.name = name
        self.type = type
    }
}

public struct LilaUnionVariant: Equatable, Sendable {
    public let name: String
    public let fields: [LilaStructField]

    public init(name: String, fields: [LilaStructField] = []) {
        self.name = name
        self.fields = fields
    }
}

public indirect enum LilaPattern: Equatable, Sendable {
    case wildcard
    case identifier(String)
    case binding(String)
    case intLiteral(Int64)
    case boolLiteral(Bool)
    case stringLiteral(String)
    case variant(typeName: String?, name: String, subpatterns: [LilaPattern])
}

public struct LilaMatchArm: Equatable, Sendable {
    public let pattern: LilaPattern
    public let guardExpr: LilaExpr?
    public let body: [LilaStmt]
    public let visibleModuleNames: Set<String>
    public let borrowedBindings: [String: LilaType]

    public init(
        pattern: LilaPattern,
        guardExpr: LilaExpr? = nil,
        body: [LilaStmt],
        visibleModuleNames: Set<String> = [],
        borrowedBindings: [String: LilaType] = [:]
    ) {
        self.pattern = pattern
        self.guardExpr = guardExpr
        self.body = body
        self.visibleModuleNames = visibleModuleNames
        self.borrowedBindings = borrowedBindings
    }

    public static func == (lhs: LilaMatchArm, rhs: LilaMatchArm) -> Bool {
        lhs.pattern == rhs.pattern && lhs.guardExpr == rhs.guardExpr && lhs.body == rhs.body
    }
}

public struct LilaMatchExprArm: Equatable, Sendable {
    public let pattern: LilaPattern
    public let guardExpr: LilaExpr?
    public let statements: [LilaStmt]
    public let valueExpr: LilaExpr?
    public let visibleModuleNames: Set<String>
    public let borrowedBindings: [String: LilaType]

    public init(
        pattern: LilaPattern,
        guardExpr: LilaExpr? = nil,
        statements: [LilaStmt] = [],
        valueExpr: LilaExpr?,
        visibleModuleNames: Set<String> = [],
        borrowedBindings: [String: LilaType] = [:]
    ) {
        self.pattern = pattern
        self.guardExpr = guardExpr
        self.statements = statements
        self.valueExpr = valueExpr
        self.visibleModuleNames = visibleModuleNames
        self.borrowedBindings = borrowedBindings
    }

    public static func == (lhs: LilaMatchExprArm, rhs: LilaMatchExprArm) -> Bool {
        lhs.pattern == rhs.pattern
            && lhs.guardExpr == rhs.guardExpr
            && lhs.statements == rhs.statements
            && lhs.valueExpr == rhs.valueExpr
    }
}

public enum LilaVisibility: Equatable, Sendable {
    case `public`
    case `private`
    case `fileprivate`
    case isolated

    public var displayName: String {
        switch self {
        case .public: return "public"
        case .private: return "private"
        case .fileprivate: return "fileprivate"
        case .isolated: return "isolated"
        }
    }
}

public struct LilaObjectField: Equatable, Sendable {
    public let visibility: LilaVisibility
    public let isMutable: Bool
    public let name: String
    public let type: LilaType
    public let defaultValue: LilaExpr?
    public let docComment: String?

    public init(
        visibility: LilaVisibility = .isolated,
        isMutable: Bool,
        name: String,
        type: LilaType,
        defaultValue: LilaExpr? = nil,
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

public struct LilaObjectInit: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let visibility: LilaVisibility
    public let params: [LilaParam]
    public let body: [LilaStmt]
    public let whereDecls: [LilaStmt]
    public let docComment: String?

    public init(
        annotations: LilaAnnotations = .empty,
        visibility: LilaVisibility = .public,
        params: [LilaParam],
        body: [LilaStmt],
        whereDecls: [LilaStmt] = [],
        docComment: String? = nil
    ) {
        self.annotations = annotations
        self.visibility = visibility
        self.params = params
        self.body = body
        self.whereDecls = whereDecls
        self.docComment = docComment
    }
}

public struct LilaObjectDeinit: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let body: [LilaStmt]
    public let whereDecls: [LilaStmt]

    public init(
        annotations: LilaAnnotations = .empty,
        body: [LilaStmt],
        whereDecls: [LilaStmt] = []
    ) {
        self.annotations = annotations
        self.body = body
        self.whereDecls = whereDecls
    }
}

public struct LilaObjectMethod: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let visibility: LilaVisibility
    public let isMutating: Bool
    public let name: String
    public let params: [LilaParam]
    public let returnType: LilaType
    public let body: [LilaStmt]
    public let whereDecls: [LilaStmt]
    public let docComment: String?

    public init(
        annotations: LilaAnnotations = .empty,
        visibility: LilaVisibility = .private,
        isMutating: Bool = false,
        name: String,
        params: [LilaParam],
        returnType: LilaType,
        body: [LilaStmt],
        whereDecls: [LilaStmt] = [],
        docComment: String? = nil
    ) {
        self.annotations = annotations
        self.visibility = visibility
        self.isMutating = isMutating
        self.name = name
        self.params = params
        self.returnType = returnType
        self.body = body
        self.whereDecls = whereDecls
        self.docComment = docComment
    }
}

public struct LilaTypespecRef: Equatable, Hashable, Sendable {
    public let name: String
    public let typeArgs: [LilaType]

    public init(name: String, typeArgs: [LilaType] = []) {
        self.name = name
        self.typeArgs = typeArgs
    }

    public var descriptionName: String {
        if typeArgs.isEmpty { return name }
        return "\(name)<\(typeArgs.map(\.descriptionName).joined(separator: ", "))>"
    }
}

public enum LilaTypespecMember: Equatable, Hashable, Sendable {
    case method(annotations: LilaAnnotations, isMutating: Bool, name: String, params: [LilaParam], returnType: LilaType)
    case field(isMutable: Bool, name: String, type: LilaType)
    case operatorReq(annotations: LilaAnnotations, op: LilaOperatorSymbol, params: [LilaParam], returnType: LilaType)
    case associatedType(name: String, constraint: LilaTypespecExpr?)

    public static func method(
        isMutating: Bool,
        name: String,
        params: [LilaParam],
        returnType: LilaType
    ) -> LilaTypespecMember {
        .method(annotations: .empty, isMutating: isMutating, name: name, params: params, returnType: returnType)
    }

    public static func operatorReq(
        op: LilaOperatorSymbol,
        params: [LilaParam],
        returnType: LilaType
    ) -> LilaTypespecMember {
        .operatorReq(annotations: .empty, op: op, params: params, returnType: returnType)
    }
}

public indirect enum LilaTypespecExpr: Equatable, Hashable, Sendable {
    case named(name: String, typeArgs: [LilaType])
    case behavioral(members: [LilaTypespecMember])
    case intersection(LilaTypespecExpr, LilaTypespecExpr)
    case union(LilaTypespecExpr, LilaTypespecExpr)

    public var descriptionName: String {
        switch self {
        case .named(let name, let typeArgs):
            if typeArgs.isEmpty { return name }
            return "\(name)<\(typeArgs.map(\.descriptionName).joined(separator: ", "))>"
        case .behavioral:
            return "object { ... }"
        case .intersection(let lhs, let rhs):
            return "\(lhs.descriptionName) & \(rhs.descriptionName)"
        case .union(let lhs, let rhs):
            return "\(lhs.descriptionName) | \(rhs.descriptionName)"
        }
    }
}

/// Category of a generic parameter. Kept as an enum so further categories can be added later.
public enum LilaGenericParamKind: Equatable, Hashable, Sendable {
    /// An ordinary type parameter (`T`, `T: Number`).
    case type
    /// A compile-time value parameter with its declared type (`comptime capacity: Int`).
    case comptimeValue(LilaType)
    /// A compile-time function parameter with its declared function type
    /// (`comptime compare: (T, T) -> Bool`).
    case comptimeFunction(LilaType)
}

public struct LilaTypeParam: Equatable, Hashable, Sendable {
    public let name: String
    public let constraint: LilaTypespecExpr?
    public let kind: LilaGenericParamKind

    public init(name: String, constraint: LilaTypespecExpr? = nil, kind: LilaGenericParamKind = .type) {
        self.name = name
        self.constraint = constraint
        self.kind = kind
    }

    /// Creates a compile-time parameter, classifying it as a function or value parameter by its type.
    public static func comptime(name: String, type: LilaType) -> LilaTypeParam {
        if case .function = type {
            return LilaTypeParam(name: name, kind: .comptimeFunction(type))
        }
        return LilaTypeParam(name: name, kind: .comptimeValue(type))
    }

    public var isComptime: Bool { kind != .type }

    /// Declared type of a compile-time parameter (`nil` for type parameters).
    public var comptimeType: LilaType? {
        switch kind {
        case .type: return nil
        case .comptimeValue(let t), .comptimeFunction(let t): return t
        }
    }
}

public struct LilaAssociatedTypeBinding: Equatable, Hashable, Sendable {
    public let name: String
    public let type: LilaType

    public init(name: String, type: LilaType) {
        self.name = name
        self.type = type
    }
}

public struct LilaOperatorDecl: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let visibility: LilaVisibility
    public let op: LilaOperatorSymbol
    public let params: [LilaParam]
    public let returnType: LilaType
    public let body: [LilaStmt]
    public let whereDecls: [LilaStmt]
    public let docComment: String?

    public init(
        annotations: LilaAnnotations = .empty,
        visibility: LilaVisibility = .private,
        op: LilaOperatorSymbol,
        params: [LilaParam],
        returnType: LilaType,
        body: [LilaStmt],
        whereDecls: [LilaStmt] = [],
        docComment: String? = nil
    ) {
        self.annotations = annotations
        self.visibility = visibility
        self.op = op
        self.params = params
        self.returnType = returnType
        self.body = body
        self.whereDecls = whereDecls
        self.docComment = docComment
    }
}

public struct LilaFieldInit: Equatable, Sendable {
    public let name: String
    public let expr: LilaExpr

    public init(name: String, expr: LilaExpr) {
        self.name = name
        self.expr = expr
    }
}

/// An entry in a closure's explicit capture list `[x, take p, alias := path]`.
public enum LilaCaptureSpec: Equatable, Sendable {
    case copyPath([String])
    case moveVar(String)
    case aliasPath(alias: String, path: [String])
}

/// A type-checked, lowered capture slot bound when constructing a closure at runtime.
public struct LilaLoweredCapture: Equatable, Sendable {
    public let name: String
    public let type: LilaType
    public let initExpr: LilaExpr
    public let isOwnedMove: Bool

    public init(name: String, type: LilaType, initExpr: LilaExpr, isOwnedMove: Bool) {
        self.name = name
        self.type = type
        self.initExpr = initExpr
        self.isOwnedMove = isOwnedMove
    }
}


/// A named LILA source file passed to the compiler or interpreter.
public struct LilaSourceFile: Equatable, Sendable {
    public let name: String
    public let source: String
    public let filePath: String?

    public init(name: String, source: String, filePath: String? = nil) {
        self.name = name
        self.source = source
        self.filePath = filePath
    }
}

/// A parsed LILA source file.
public struct LilaParsedFile: Equatable, Sendable {
    public let name: String
    public let statements: [LilaStmt]
    public let filePath: String?
    public let spans: SourceSpanTable

    public init(
        name: String,
        statements: [LilaStmt],
        filePath: String? = nil,
        spans: SourceSpanTable = .empty
    ) {
        self.name = name
        self.statements = statements
        self.filePath = filePath
        self.spans = spans
    }
}

public struct LilaOpenItem: Equatable, Sendable {
    public let name: String
    public let alias: String?

    public init(name: String, alias: String? = nil) {
        self.name = name
        self.alias = alias
    }
}

public enum LilaOpenKind: Equatable, Sendable {
    case all
    case moduleAlias(String)
    case selective([LilaOpenItem])
}

public enum LilaForEachMode: Equatable, Hashable, Sendable {
    case value
    case localBorrow
    case localMutBorrow
}


public enum LilaSelfMode: Equatable, Sendable {
    case readOnly
    case mutating
    case initializing
    case deinitializing
}
