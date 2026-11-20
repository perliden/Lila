// LilaAST.swift
//
// AST for the LILA language.
//
// Architecture invariant: nothing in this file knows about braces, indentation,
// newlines, semicolons or any other surface syntax. A block is simply `[LilaStmt]`,
// so the block syntax can change from `{ ... }` to indentation without touching the AST.

public enum LilaType: Equatable, Sendable {
    case int32
    case string
    case bool
    case void
    case custom(String)
}

extension LilaType {
    /// Maps a type name as written in source to its AST representation.
    /// Only the exact names `Int32`, `String`, `Bool` and `Void` are primitive; they are not reserved words.
    public init(name: String) {
        switch name {
        case "Int32": self = .int32
        case "String": self = .string
        case "Bool": self = .bool
        case "Void": self = .void
        default: self = .custom(name)
        }
    }

    /// User-friendly name of the type for error messages and documentation.
    public var descriptionName: String {
        switch self {
        case .int32: return "Int32"
        case .string: return "String"
        case .bool: return "Bool"
        case .void: return "Void"
        case .custom(let name): return name
        }
    }
}

public enum LilaUnaryOp: Equatable, Sendable {
    case negate
    case not
}

public enum LilaBinaryOp: Equatable, Sendable {
    case add
    case subtract
    case multiply
    case divide
    case concat
    case equal
    case notEqual
    case lessThan
    case lessThanOrEqual
    case greaterThan
    case greaterThanOrEqual
    case logicalAnd
    case logicalOr
}

public struct LilaCallArg: Equatable, Sendable {
    public let label: String?
    public let expr: LilaExpr

    public init(label: String? = nil, expr: LilaExpr) {
        self.label = label
        self.expr = expr
    }
}

public struct LilaParam: Equatable, Sendable {
    public let name: String
    public let type: LilaType

    public init(name: String, type: LilaType) {
        self.name = name
        self.type = type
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

public enum LilaVisibility: Equatable, Sendable {
    case `public`
    case `private`
}

public struct LilaObjectField: Equatable, Sendable {
    public let visibility: LilaVisibility
    public let isMutable: Bool
    public let name: String
    public let type: LilaType
    public let defaultValue: LilaExpr?

    public init(
        visibility: LilaVisibility = .private,
        isMutable: Bool,
        name: String,
        type: LilaType,
        defaultValue: LilaExpr? = nil
    ) {
        self.visibility = visibility
        self.isMutable = isMutable
        self.name = name
        self.type = type
        self.defaultValue = defaultValue
    }
}

public struct LilaObjectInit: Equatable, Sendable {
    public let visibility: LilaVisibility
    public let params: [LilaParam]
    public let body: [LilaStmt]

    public init(visibility: LilaVisibility = .public, params: [LilaParam], body: [LilaStmt]) {
        self.visibility = visibility
        self.params = params
        self.body = body
    }
}

public struct LilaObjectMethod: Equatable, Sendable {
    public let visibility: LilaVisibility
    public let isMutating: Bool
    public let name: String
    public let params: [LilaParam]
    public let returnType: LilaType
    public let body: [LilaStmt]

    public init(
        visibility: LilaVisibility = .private,
        isMutating: Bool = false,
        name: String,
        params: [LilaParam],
        returnType: LilaType,
        body: [LilaStmt]
    ) {
        self.visibility = visibility
        self.isMutating = isMutating
        self.name = name
        self.params = params
        self.returnType = returnType
        self.body = body
    }
}

public indirect enum LilaExpr: Equatable, Sendable {
    case integer(Int32)
    case string(String)
    case boolean(Bool)
    case variable(String)
    case selfRef
    case unary(op: LilaUnaryOp, expr: LilaExpr)
    case binary(op: LilaBinaryOp, lhs: LilaExpr, rhs: LilaExpr)
    case call(name: String, args: [LilaCallArg])
    case memberAccess(target: LilaExpr, member: String)
    case methodCall(target: LilaExpr, method: String, args: [LilaCallArg])
}

public indirect enum LilaStmt: Equatable, Sendable {
    case letDecl(name: String, type: LilaType, value: LilaExpr)
    case varDecl(name: String, type: LilaType, value: LilaExpr)
    case assignment(name: String, value: LilaExpr)
    case memberAssignment(target: LilaExpr, member: String, value: LilaExpr)
    case builtInCall(name: String, arg: LilaExpr)
    case ifElse(cond: LilaExpr, thenBranch: [LilaStmt], elseBranch: [LilaStmt]?)
    case whileLoop(cond: LilaExpr, body: [LilaStmt])
    case forLoop(varName: String, start: LilaExpr, end: LilaExpr, body: [LilaStmt])
    case breakStmt
    case continueStmt
    case funcDecl(name: String, params: [LilaParam], returnType: LilaType, body: [LilaStmt])
    case returnStmt(LilaExpr?)
    case structDecl(name: String, fields: [LilaStructField])
    case objectDecl(name: String, fields: [LilaObjectField], initializer: LilaObjectInit?, methods: [LilaObjectMethod])
    case expr(LilaExpr)
}
