// ASTDeclarations.swift
//
// AST declaration, signature, parameter, field, pattern-arm, typespec,
// module/open, and capture descriptors (`LilaParam`, `LilaObjectMethod`, etc.).

public enum LilaArgMarker: Equatable, Hashable, Sendable {
    case none
    case mut
    case take
}

public enum LilaCallArgOrigin: Equatable, Hashable, Sendable {
    case source
    case defaultArg
    case typespecResolved
}

public struct LilaCallArg: Equatable, Sendable {
    public let label: String?
    public let marker: LilaArgMarker
    public let expr: LilaExpr
    public let origin: LilaCallArgOrigin

    public var isDefault: Bool { origin == .defaultArg }
    public var isTypespecResolved: Bool { origin == .typespecResolved }

    public init(
        label: String? = nil,
        marker: LilaArgMarker = .none,
        expr: LilaExpr,
        origin: LilaCallArgOrigin = .source
    ) {
        self.label = label
        self.marker = marker
        self.expr = expr
        self.origin = origin
    }
}

public struct LilaParam: Equatable, Hashable, Sendable {
    public let name: String
    public let type: LilaType
    public let isTake: Bool
    public let isComptime: Bool
    public let isMutable: Bool
    public let defaultValue: LilaExpr?
    /// True when a generic `take x: T` parameter was monomorphized to a concrete
    /// type; reflection keeps reporting `ReflectParamAccess.Take` for it.
    public let isGenericTake: Bool

    public init(
        name: String,
        type: LilaType,
        isTake: Bool = false,
        isComptime: Bool = false,
        isMutable: Bool = false,
        defaultValue: LilaExpr? = nil,
        isGenericTake: Bool = false
    ) {
        self.name = name
        self.type = type
        self.isTake = isTake
        self.isComptime = isComptime
        self.isMutable = isMutable
        self.defaultValue = defaultValue
        self.isGenericTake = isGenericTake
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(name)
        hasher.combine(type)
        hasher.combine(isTake)
        hasher.combine(isComptime)
        hasher.combine(isMutable)
        hasher.combine(defaultValue != nil)
        hasher.combine(isGenericTake)
    }

    public func withType(_ newType: LilaType) -> LilaParam {
        LilaParam(
            name: name,
            type: newType,
            isTake: isTake,
            isComptime: isComptime,
            isMutable: isMutable,
            defaultValue: defaultValue,
            isGenericTake: isGenericTake
        )
    }

    public func strippingDefault() -> LilaParam {
        LilaParam(
            name: name,
            type: type,
            isTake: isTake,
            isComptime: isComptime,
            isMutable: isMutable,
            defaultValue: nil,
            isGenericTake: isGenericTake
        )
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
    case mutableBinding(String)
    case intLiteral(Int64)
    case boolLiteral(Bool)
    case stringLiteral(String)
    case variant(typeName: String?, name: String, subpatterns: [LilaPattern])
    case tuple([LilaPattern])
}

public struct LilaMatchArm: Equatable, Sendable {
    public let pattern: LilaPattern
    public let guardExpr: LilaExpr?
    public let body: [LilaStmt]
    public let borrowedBindings: [String: LilaType]

    public init(
        pattern: LilaPattern,
        guardExpr: LilaExpr? = nil,
        body: [LilaStmt],
        borrowedBindings: [String: LilaType] = [:]
    ) {
        self.pattern = pattern
        self.guardExpr = guardExpr
        self.body = body
        self.borrowedBindings = borrowedBindings
    }

    public static func == (lhs: LilaMatchArm, rhs: LilaMatchArm) -> Bool {
        // Compare source structure only; `borrowedBindings` is type-checker metadata.
        // (Note: `LoweredMatchArm.==` includes its `borrowedBindings`.)
        lhs.pattern == rhs.pattern && lhs.guardExpr == rhs.guardExpr && lhs.body == rhs.body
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
    public let allowedWarnings: LilaAllowedWarnings

    public init(
        visibility: LilaVisibility = .isolated,
        isMutable: Bool,
        name: String,
        type: LilaType,
        defaultValue: LilaExpr? = nil,
        docComment: String? = nil,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) {
        self.visibility = visibility
        self.isMutable = isMutable
        self.name = name
        self.type = type
        self.defaultValue = defaultValue
        self.docComment = docComment
        self.allowedWarnings = allowedWarnings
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

public enum MethodReceiverKind: Equatable, Hashable, Sendable {
    case readOnly
    case mutating
    case consuming

    public var isMutating: Bool { self == .mutating }
    public var isConsuming: Bool { self == .consuming }

    public static func from(isMutating: Bool, isConsuming: Bool) -> MethodReceiverKind {
        if isConsuming { return .consuming }
        return isMutating ? .mutating : .readOnly
    }
}

public struct LilaObjectMethod: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let visibility: LilaVisibility
    public let receiverKind: MethodReceiverKind
    public var isMutating: Bool { receiverKind.isMutating }
    public var isConsuming: Bool { receiverKind.isConsuming }
    public let name: String
    public let params: [LilaParam]
    public let returnType: LilaType
    public let isSingleExprBody: Bool
    public let body: [LilaStmt]
    public let whereDecls: [LilaStmt]
    public let docComment: String?
    /// A type-scoped, receiverless member (`static fn` or a synthetic `static let`).
    public let isStatic: Bool
    /// A `static let` represented internally as a zero-argument static method.
    public let isStaticConstant: Bool
    public let typeParams: [LilaTypeParam]

    public init(
        annotations: LilaAnnotations = .empty,
        visibility: LilaVisibility = .private,
        receiverKind: MethodReceiverKind,
        name: String,
        params: [LilaParam],
        returnType: LilaType,
        isSingleExprBody: Bool = false,
        body: [LilaStmt],
        whereDecls: [LilaStmt] = [],
        docComment: String? = nil,
        isStatic: Bool = false,
        isStaticConstant: Bool = false,
        typeParams: [LilaTypeParam] = []
    ) {
        self.annotations = annotations
        self.visibility = visibility
        self.receiverKind = receiverKind
        self.name = name
        self.params = params
        self.returnType = returnType
        self.isSingleExprBody = isSingleExprBody
        self.body = body
        self.whereDecls = whereDecls
        self.docComment = docComment
        self.isStatic = isStatic
        self.isStaticConstant = isStaticConstant
        self.typeParams = typeParams
    }
}

/// Renders `Name<Arg, ...>` (or just `Name` without arguments), shared by the
/// typespec reference and expression descriptions so their formatting stays in sync.
private func genericDescriptionName(_ name: String, _ typeArgs: [LilaType]) -> String {
    if typeArgs.isEmpty { return name }
    return "\(name)<\(typeArgs.map(\.descriptionName).joined(separator: ", "))>"
}

public struct LilaTypespecRef: Equatable, Hashable, Sendable {
    public let name: String
    public let typeArgs: [LilaType]

    public init(name: String, typeArgs: [LilaType] = []) {
        self.name = name
        self.typeArgs = typeArgs
    }

    public var descriptionName: String {
        genericDescriptionName(name, typeArgs)
    }
}

public struct LilaTypespecDefaultBody: Equatable, Sendable {
    public var body: [LilaStmt]
    public var isSingleExprBody: Bool
    public var helperName: String?

    public init(body: [LilaStmt], isSingleExprBody: Bool, helperName: String? = nil) {
        self.body = body
        self.isSingleExprBody = isSingleExprBody
        self.helperName = helperName
    }

    public var hasBody: Bool { !body.isEmpty }
}

public enum LilaTypespecMember: Equatable, Sendable {
    case method(annotations: LilaAnnotations, isMutating: Bool, isConsuming: Bool, name: String, typeParams: [LilaTypeParam] = [], params: [LilaParam], returnType: LilaType, defaultImpl: LilaTypespecDefaultBody? = nil)
    case field(isMutable: Bool, name: String, type: LilaType)
    case operatorReq(annotations: LilaAnnotations, op: LilaOperatorSymbol, params: [LilaParam], returnType: LilaType, defaultImpl: LilaTypespecDefaultBody? = nil)
    case associatedType(name: String, constraint: LilaTypespecExpr?)
    case staticMethod(annotations: LilaAnnotations, name: String, typeParams: [LilaTypeParam] = [], params: [LilaParam], returnType: LilaType, defaultImpl: LilaTypespecDefaultBody? = nil)
    case staticConstant(name: String, type: LilaType)

    public static func method(
        isMutating: Bool,
        isConsuming: Bool = false,
        name: String,
        params: [LilaParam],
        returnType: LilaType
    ) -> LilaTypespecMember {
        .method(annotations: .empty, isMutating: isMutating, isConsuming: isConsuming, name: name, typeParams: [], params: params, returnType: returnType, defaultImpl: nil)
    }

    public static func operatorReq(
        op: LilaOperatorSymbol,
        params: [LilaParam],
        returnType: LilaType
    ) -> LilaTypespecMember {
        .operatorReq(annotations: .empty, op: op, params: params, returnType: returnType, defaultImpl: nil)
    }
}

extension LilaTypespecMember: Hashable {
    // Default bodies are implementation payloads. Ignoring them in the hash keeps
    // requirement identity stable while Equatable still compares the full member.
    public func hash(into hasher: inout Hasher) {
        switch self {
        case .method(let annotations, let isMutating, let isConsuming, let name, let typeParams, let params, let returnType, _):
            hasher.combine(0)
            hasher.combine(annotations)
            hasher.combine(isMutating)
            hasher.combine(isConsuming)
            hasher.combine(name)
            hasher.combine(typeParams)
            hasher.combine(params)
            hasher.combine(returnType)
        case .field(let isMutable, let name, let type):
            hasher.combine(1)
            hasher.combine(isMutable)
            hasher.combine(name)
            hasher.combine(type)
        case .operatorReq(let annotations, let op, let params, let returnType, _):
            hasher.combine(2)
            hasher.combine(annotations)
            hasher.combine(op)
            hasher.combine(params)
            hasher.combine(returnType)
        case .associatedType(let name, let constraint):
            hasher.combine(3)
            hasher.combine(name)
            hasher.combine(constraint)
        case .staticMethod(let annotations, let name, let typeParams, let params, let returnType, _):
            hasher.combine(4)
            hasher.combine(annotations)
            hasher.combine(name)
            hasher.combine(typeParams)
            hasher.combine(params)
            hasher.combine(returnType)
        case .staticConstant(let name, let type):
            hasher.combine(5)
            hasher.combine(name)
            hasher.combine(type)
        }
    }
}

public indirect enum LilaTypespecExpr: Equatable, Hashable, Sendable {
    case named(name: String, typeArgs: [LilaType])
    case behavioral(members: [LilaTypespecMember])
    case callable(tier: CallableTier, annotations: LilaAnnotations, params: [LilaFunctionParam], returnType: LilaType)
    case intersection(LilaTypespecExpr, LilaTypespecExpr)
    case union(LilaTypespecExpr, LilaTypespecExpr)

    public var descriptionName: String {
        switch self {
        case .named(let name, let typeArgs):
            return genericDescriptionName(name, typeArgs)
        case .behavioral:
            return "object { ... }"
        case .callable(let tier, let annotations, let params, let returnType):
            let sig = "\(tier.displayName)(\(params.map(\.descriptionName).joined(separator: ", "))) -> \(returnType.descriptionName)"
            if let forb = annotations.forbiddenSideEffectTokens, !forb.isEmpty {
                return "@banEffects(\(forb.map(\.displayName).joined(separator: ", "))) \(sig)"
            }
            if let eff = annotations.sideEffects {
                return LilaType.formatEffectPrefix(effects: eff, base: sig)
            }
            return sig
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
    public let allowsLocal: Bool

    public init(
        name: String,
        constraint: LilaTypespecExpr? = nil,
        kind: LilaGenericParamKind = .type,
        allowsLocal: Bool = false
    ) {
        self.name = name
        self.constraint = constraint
        self.kind = kind
        self.allowsLocal = allowsLocal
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
    public let allowedWarnings: LilaAllowedWarnings

    public init(
        name: String,
        type: LilaType,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) {
        self.name = name
        self.type = type
        self.allowedWarnings = allowedWarnings
    }
}

public struct LilaOperatorDecl: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let visibility: LilaVisibility
    public let op: LilaOperatorSymbol
    public let params: [LilaParam]
    public let returnType: LilaType
    public let isSingleExprBody: Bool
    public let body: [LilaStmt]
    public let whereDecls: [LilaStmt]
    public let docComment: String?

    public init(
        annotations: LilaAnnotations = .empty,
        visibility: LilaVisibility = .private,
        op: LilaOperatorSymbol,
        params: [LilaParam],
        returnType: LilaType,
        isSingleExprBody: Bool = false,
        body: [LilaStmt],
        whereDecls: [LilaStmt] = [],
        docComment: String? = nil
    ) {
        self.annotations = annotations
        self.visibility = visibility
        self.op = op
        self.params = params
        self.returnType = returnType
        self.isSingleExprBody = isSingleExprBody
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

/// An entry in a closure's explicit capture list `[x, var y, mut z, take p, alias := expr, var alias2 := expr]`.
public enum LilaCaptureSpec: Equatable, Sendable {
    case copyPath([String])
    case moveVar(String)
    case mutVarCopy(String)
    case mutBorrowPath([String])
    case aliasExpr(alias: String, expr: LilaExpr, isMutable: Bool)
}

/// A type-checked, lowered capture slot bound when constructing a closure at runtime.
public struct LilaLoweredCapture: Equatable, Sendable {
    public let name: String
    public let type: LilaType
    public let initExpr: LilaExpr
    public let isOwnedMove: Bool
    public let isMutable: Bool

    public init(name: String, type: LilaType, initExpr: LilaExpr, isOwnedMove: Bool, isMutable: Bool = false) {
        self.name = name
        self.type = type
        self.initExpr = initExpr
        self.isOwnedMove = isOwnedMove
        self.isMutable = isMutable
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
    /// Original source text retained for diagnostic source-span resolution.
    public let source: String?
    /// Pre-lexed token stream aligned with `source` (empty when synthesized).
    public let tokens: [LilaToken]

    public init(
        name: String,
        statements: [LilaStmt],
        filePath: String? = nil,
        spans: SourceSpanTable = .empty,
        source: String? = nil,
        tokens: [LilaToken] = []
    ) {
        self.name = name
        self.statements = statements
        self.filePath = filePath
        self.spans = spans
        self.source = source
        self.tokens = tokens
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
    case mutableValue
    case localBorrow
    case localMutBorrow
}

public enum LilaSelfMode: Equatable, Sendable {
    case readOnly
    case mutating
    case consuming
    case initializing
    case deinitializing
}
