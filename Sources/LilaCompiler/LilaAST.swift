// LilaAST.swift
//
// AST for the LILA prototype subset (spec sections 2 and 3).
//
// Architecture invariant: nothing in this file knows about braces, indentation,
// newlines, semicolons or any other surface syntax. A block is simply `[LilaStmt]`,
// so the block syntax can change from `{ ... }` to indentation without touching the AST.

public enum LilaType: Equatable, Sendable {
    case int32
    case string
    case bool
    case custom(String)
}

extension LilaType {
    /// Maps a type name as written in source to its AST representation.
    /// Only the exact names `Int32`, `String` and `Bool` are primitive; they are not reserved words.
    init(name: String) {
        switch name {
        case "Int32": self = .int32
        case "String": self = .string
        case "Bool": self = .bool
        default: self = .custom(name)
        }
    }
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
}

public indirect enum LilaExpr: Equatable, Sendable {
    case integer(Int32)
    case string(String)
    case boolean(Bool)
    case variable(String)
    case binary(op: LilaBinaryOp, lhs: LilaExpr, rhs: LilaExpr)
}

public indirect enum LilaStmt: Equatable, Sendable {
    case letDecl(name: String, type: LilaType, value: LilaExpr)
    case varDecl(name: String, type: LilaType, value: LilaExpr)
    case builtInCall(name: String, arg: LilaExpr)
    case ifElse(cond: LilaExpr, thenBranch: [LilaStmt], elseBranch: [LilaStmt]?)
}
