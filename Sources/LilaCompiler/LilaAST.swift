// LilaAST.swift
//
// AST for the LILA language.
//
// Architecture invariant: nothing in this file knows about braces, indentation,
// newlines, semicolons or any other surface syntax. A block is simply `[LilaStmt]`,
// so the block syntax can change from `{ ... }` to indentation without touching the AST.

public enum LilaType: Equatable, Hashable, Sendable {
    case int16
    case int32
    case int64
    case uint16
    case uint32
    case uint64
    case float32
    case float64
    case string
    case bool
    case void
    case custom(String)
}

extension LilaType {
    /// Built-in primitive and alias type names that cannot be redefined.
    public static let builtInTypeNames: Set<String> = [
        "Int", "Int16", "Int32", "Int64",
        "UInt16", "UInt32", "UInt64",
        "Float", "Float32", "Float64",
        "String", "Bool", "Void",
    ]

    /// Maps a type name as written in source to its AST representation.
    /// `Int` is an alias for `Int64` and `Float` is an alias for `Float64`.
    public init(name: String) {
        switch name {
        case "Int16": self = .int16
        case "Int32": self = .int32
        case "Int64", "Int": self = .int64
        case "UInt16": self = .uint16
        case "UInt32": self = .uint32
        case "UInt64": self = .uint64
        case "Float32": self = .float32
        case "Float64", "Float": self = .float64
        case "String": self = .string
        case "Bool": self = .bool
        case "Void": self = .void
        default: self = .custom(name)
        }
    }

    /// Canonical user-friendly name of the type for error messages and documentation.
    public var descriptionName: String {
        switch self {
        case .int16: return "Int16"
        case .int32: return "Int32"
        case .int64: return "Int64"
        case .uint16: return "UInt16"
        case .uint32: return "UInt32"
        case .uint64: return "UInt64"
        case .float32: return "Float32"
        case .float64: return "Float64"
        case .string: return "String"
        case .bool: return "Bool"
        case .void: return "Void"
        case .custom(let name): return name
        }
    }

    public var isSignedInteger: Bool {
        switch self {
        case .int16, .int32, .int64: return true
        default: return false
        }
    }

    public var isUnsignedInteger: Bool {
        switch self {
        case .uint16, .uint32, .uint64: return true
        default: return false
        }
    }

    public var isInteger: Bool {
        isSignedInteger || isUnsignedInteger
    }

    public var isFloat: Bool {
        switch self {
        case .float32, .float64: return true
        default: return false
        }
    }

    public var isNumeric: Bool {
        isInteger || isFloat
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

    public var symbol: String {
        switch self {
        case .add: return "+"
        case .subtract: return "-"
        case .multiply: return "*"
        case .divide: return "/"
        case .concat: return "++"
        case .equal: return "=="
        case .notEqual: return "!="
        case .lessThan: return "<"
        case .lessThanOrEqual: return "<="
        case .greaterThan: return ">"
        case .greaterThanOrEqual: return ">="
        case .logicalAnd: return "&&"
        case .logicalOr: return "||"
        }
    }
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
    case intLiteral(String)
    case floatLiteral(String)
    case int16(Int16)
    case int32(Int32)
    case int64(Int64)
    case uint16(UInt16)
    case uint32(UInt32)
    case uint64(UInt64)
    case float32(Float)
    case float64(Double)
    case numericConvert(target: LilaType, expr: LilaExpr)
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
    case letDecl(name: String, type: LilaType?, value: LilaExpr)
    case varDecl(name: String, type: LilaType?, value: LilaExpr)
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
    case newtypeDecl(name: String, underlyingType: LilaType)
    case aliasDecl(name: String, target: String)
    case expr(LilaExpr)
}
