// LilaInterpreter.swift
//
// Tree-walk interpreter for the LILA prototype subset.
// Executes the AST produced by LilaParser.

import Foundation

// MARK: - Runtime Values

/// Runtime value representation for LILA.
public enum LilaValue: Equatable, Sendable, CustomStringConvertible {
    case integer(Int32)
    case string(String)
    case boolean(Bool)

    public var description: String {
        switch self {
        case .integer(let v): return String(v)
        case .string(let v): return v
        case .boolean(let v): return String(v)
        }
    }

    public var typeName: String {
        switch self {
        case .integer: return "Int32"
        case .string: return "String"
        case .boolean: return "Bool"
        }
    }
}

// MARK: - Runtime Errors

public enum LilaRuntimeError: Error, Equatable, Sendable, CustomStringConvertible {
    case undefinedVariable(String)
    case duplicateVariable(String)
    case typeMismatch(expected: String, actual: String)
    case divisionByZero
    case integerOverflow

    public var description: String {
        switch self {
        case .undefinedVariable(let name):
            return "runtime error: undefined variable '\(name)'"
        case .duplicateVariable(let name):
            return "runtime error: variable '\(name)' has already been declared in this scope"
        case .typeMismatch(let expected, let actual):
            return "runtime error: type mismatch: expected '\(expected)', found '\(actual)'"
        case .divisionByZero:
            return "runtime error: division by zero"
        case .integerOverflow:
            return "runtime error: integer arithmetic overflow"
        }
    }
}

// MARK: - Type Matching

extension LilaType {
    /// Checks whether a runtime value matches this declared type.
    public func matches(value: LilaValue) -> Bool {
        switch (self, value) {
        case (.int32, .integer): return true
        case (.string, .string): return true
        case (.bool, .boolean): return true
        default: return false
        }
    }

    /// User-friendly name of the type for error messages.
    public var descriptionName: String {
        switch self {
        case .int32: return "Int32"
        case .string: return "String"
        case .bool: return "Bool"
        case .custom(let name): return name
        }
    }
}

// MARK: - Environment / Scoping

/// Stored information for a variable binding in an environment.
public struct LilaBinding: Equatable, Sendable {
    public let value: LilaValue
    public let type: LilaType
    public let isMutable: Bool

    public init(value: LilaValue, type: LilaType, isMutable: Bool) {
        self.value = value
        self.type = type
        self.isMutable = isMutable
    }
}

/// Lexical scope environment chain.
public final class LilaEnvironment: @unchecked Sendable {
    private var bindings: [String: LilaBinding] = [:]
    public let parent: LilaEnvironment?

    public init(parent: LilaEnvironment? = nil) {
        self.parent = parent
    }

    /// Defines a new variable in the current local scope.
    /// Throws `duplicateVariable` if already defined in the same scope.
    /// Throws `typeMismatch` if the value does not match the annotated type.
    public func define(name: String, value: LilaValue, type: LilaType, isMutable: Bool) throws {
        if bindings[name] != nil {
            throw LilaRuntimeError.duplicateVariable(name)
        }
        guard type.matches(value: value) else {
            throw LilaRuntimeError.typeMismatch(expected: type.descriptionName, actual: value.typeName)
        }
        bindings[name] = LilaBinding(value: value, type: type, isMutable: isMutable)
    }

    /// Looks up a variable binding by name, traversing up the parent chain if necessary.
    public func lookup(name: String) -> LilaBinding? {
        if let binding = bindings[name] {
            return binding
        }
        return parent?.lookup(name: name)
    }

    /// Looks up a variable's value, or throws `undefinedVariable`.
    public func lookupValue(name: String) throws -> LilaValue {
        guard let binding = lookup(name: name) else {
            throw LilaRuntimeError.undefinedVariable(name)
        }
        return binding.value
    }
}

// MARK: - Interpreter

public final class LilaInterpreter: Sendable {
    public typealias OutputHandler = @Sendable (String) -> Void

    private let outputHandler: OutputHandler

    public init(output: @escaping OutputHandler = { Swift.print($0, terminator: "") }) {
        self.outputHandler = output
    }

    /// Evaluates an expression within a given environment.
    public func evaluate(expr: LilaExpr, in env: LilaEnvironment) throws -> LilaValue {
        switch expr {
        case .integer(let n):
            return .integer(n)

        case .string(let s):
            return .string(s)

        case .boolean(let b):
            return .boolean(b)

        case .variable(let name):
            return try env.lookupValue(name: name)

        case .binary(let op, let lhsExpr, let rhsExpr):
            let lhs = try evaluate(expr: lhsExpr, in: env)
            let rhs = try evaluate(expr: rhsExpr, in: env)
            return try evaluateBinary(op: op, lhs: lhs, rhs: rhs)
        }
    }

    /// Executes a single statement within a given environment.
    public func execute(statement: LilaStmt, in env: LilaEnvironment) throws {
        switch statement {
        case .letDecl(let name, let type, let valueExpr):
            let value = try evaluate(expr: valueExpr, in: env)
            try env.define(name: name, value: value, type: type, isMutable: false)

        case .varDecl(let name, let type, let valueExpr):
            let value = try evaluate(expr: valueExpr, in: env)
            try env.define(name: name, value: value, type: type, isMutable: true)

        case .builtInCall(let name, let argExpr):
            let value = try evaluate(expr: argExpr, in: env)
            switch name {
            case "print":
                outputHandler(value.description)
            case "println":
                outputHandler(value.description + "\n")
            default:
                throw LilaRuntimeError.undefinedVariable(name)
            }

        case .ifElse(let condExpr, let thenBranch, let elseBranch):
            let condValue = try evaluate(expr: condExpr, in: env)
            guard case .boolean(let conditionMet) = condValue else {
                throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: condValue.typeName)
            }

            if conditionMet {
                let childEnv = LilaEnvironment(parent: env)
                for stmt in thenBranch {
                    try execute(statement: stmt, in: childEnv)
                }
            } else if let elseBranch = elseBranch {
                let childEnv = LilaEnvironment(parent: env)
                for stmt in elseBranch {
                    try execute(statement: stmt, in: childEnv)
                }
            }
        }
    }

    /// Executes a list of statements in sequence in the given environment.
    public func run(statements: [LilaStmt], environment: LilaEnvironment = LilaEnvironment()) throws {
        for stmt in statements {
            try execute(statement: stmt, in: environment)
        }
    }

    /// Parses and executes LILA source code.
    public func run(source: String, environment: LilaEnvironment = LilaEnvironment()) throws {
        let statements = try parseLila(source: source)
        try run(statements: statements, environment: environment)
    }

    /// Convenience utility to run a program and capture its output as a string.
    public static func runAndCaptureOutput(source: String, environment: LilaEnvironment = LilaEnvironment()) throws -> String {
        final class OutputCollector: @unchecked Sendable {
            var buffer = ""
            let lock = NSLock()

            func append(_ text: String) {
                lock.lock()
                defer { lock.unlock() }
                buffer.append(text)
            }
        }

        let collector = OutputCollector()
        let interpreter = LilaInterpreter { text in
            collector.append(text)
        }
        try interpreter.run(source: source, environment: environment)
        return collector.buffer
    }

    // MARK: - Binary Operations Helper

    private func evaluateBinary(op: LilaBinaryOp, lhs: LilaValue, rhs: LilaValue) throws -> LilaValue {
        switch op {
        case .add:
            guard case .integer(let l) = lhs, case .integer(let r) = rhs else {
                throw LilaRuntimeError.typeMismatch(expected: "Int32", actual: lhs.isInt ? rhs.typeName : lhs.typeName)
            }
            let (result, overflow) = l.addingReportingOverflow(r)
            guard !overflow else { throw LilaRuntimeError.integerOverflow }
            return .integer(result)

        case .subtract:
            guard case .integer(let l) = lhs, case .integer(let r) = rhs else {
                throw LilaRuntimeError.typeMismatch(expected: "Int32", actual: lhs.isInt ? rhs.typeName : lhs.typeName)
            }
            let (result, overflow) = l.subtractingReportingOverflow(r)
            guard !overflow else { throw LilaRuntimeError.integerOverflow }
            return .integer(result)

        case .multiply:
            guard case .integer(let l) = lhs, case .integer(let r) = rhs else {
                throw LilaRuntimeError.typeMismatch(expected: "Int32", actual: lhs.isInt ? rhs.typeName : lhs.typeName)
            }
            let (result, overflow) = l.multipliedReportingOverflow(by: r)
            guard !overflow else { throw LilaRuntimeError.integerOverflow }
            return .integer(result)

        case .divide:
            guard case .integer(let l) = lhs, case .integer(let r) = rhs else {
                throw LilaRuntimeError.typeMismatch(expected: "Int32", actual: lhs.isInt ? rhs.typeName : lhs.typeName)
            }
            guard r != 0 else { throw LilaRuntimeError.divisionByZero }
            let (result, overflow) = l.dividedReportingOverflow(by: r)
            guard !overflow else { throw LilaRuntimeError.integerOverflow }
            return .integer(result)

        case .concat:
            guard case .string(let l) = lhs, case .string(let r) = rhs else {
                throw LilaRuntimeError.typeMismatch(expected: "String", actual: lhs.isString ? rhs.typeName : lhs.typeName)
            }
            return .string(l + r)

        case .equal:
            guard lhs.typeName == rhs.typeName else {
                throw LilaRuntimeError.typeMismatch(expected: lhs.typeName, actual: rhs.typeName)
            }
            return .boolean(lhs == rhs)

        case .notEqual:
            guard lhs.typeName == rhs.typeName else {
                throw LilaRuntimeError.typeMismatch(expected: lhs.typeName, actual: rhs.typeName)
            }
            return .boolean(lhs != rhs)

        case .lessThan:
            guard case .integer(let l) = lhs, case .integer(let r) = rhs else {
                throw LilaRuntimeError.typeMismatch(expected: "Int32", actual: lhs.isInt ? rhs.typeName : lhs.typeName)
            }
            return .boolean(l < r)

        case .lessThanOrEqual:
            guard case .integer(let l) = lhs, case .integer(let r) = rhs else {
                throw LilaRuntimeError.typeMismatch(expected: "Int32", actual: lhs.isInt ? rhs.typeName : lhs.typeName)
            }
            return .boolean(l <= r)

        case .greaterThan:
            guard case .integer(let l) = lhs, case .integer(let r) = rhs else {
                throw LilaRuntimeError.typeMismatch(expected: "Int32", actual: lhs.isInt ? rhs.typeName : lhs.typeName)
            }
            return .boolean(l > r)

        case .greaterThanOrEqual:
            guard case .integer(let l) = lhs, case .integer(let r) = rhs else {
                throw LilaRuntimeError.typeMismatch(expected: "Int32", actual: lhs.isInt ? rhs.typeName : lhs.typeName)
            }
            return .boolean(l >= r)
        }
    }
}

private extension LilaValue {
    var isInt: Bool {
        if case .integer = self { return true }
        return false
    }

    var isString: Bool {
        if case .string = self { return true }
        return false
    }
}
