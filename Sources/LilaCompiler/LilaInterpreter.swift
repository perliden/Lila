// LilaInterpreter.swift
//
// Tree-walk interpreter for the LILA language.
// Executes the AST produced by LilaParser.

import Foundation

// MARK: - Runtime Values

/// Runtime value representation for LILA.
public enum LilaValue: Equatable, Sendable, CustomStringConvertible {
    case integer(Int32)
    case string(String)
    case boolean(Bool)
    case void
    case structInstance(type: String, fields: [String: LilaValue])
    case objectInstance(type: String, fields: [String: LilaValue])

    public var description: String {
        switch self {
        case .integer(let v):
            return String(v)
        case .string(let v):
            return v
        case .boolean(let v):
            return String(v)
        case .void:
            return ""
        case .structInstance(let type, let fields), .objectInstance(let type, let fields):
            let sortedFields = fields.sorted(by: { $0.key < $1.key })
            let fieldStrs = sortedFields.map { "\($0.key): \($0.value.description)" }
            return "\(type)(\(fieldStrs.joined(separator: ", ")))"
        }
    }

    public var typeName: String {
        switch self {
        case .integer: return "Int32"
        case .string: return "String"
        case .boolean: return "Bool"
        case .void: return "Void"
        case .structInstance(let type, _), .objectInstance(let type, _): return type
        }
    }
}

// MARK: - Runtime Errors

public enum LilaRuntimeError: Error, Equatable, Sendable, CustomStringConvertible {
    case undefinedVariable(String)
    case duplicateVariable(String)
    case cannotAssignToImmutableVariable(String)
    case undefinedFunction(String)
    case undefinedType(String)
    case undefinedMember(type: String, member: String)
    case argumentCountMismatch(expected: Int, actual: Int)
    case missingStructField(structName: String, fieldName: String)
    case unknownStructField(structName: String, fieldName: String)
    case typeMismatch(expected: String, actual: String)
    case divisionByZero
    case integerOverflow
    case invalidControlFlow(String)
    case returnOutsideFunction
    case missingEntryPoint(String)
    case invalidEntryPoint(String)
    case invalidTopLevelStatement(String)
    case selfOutsideObject
    case inaccessibleMember(type: String, member: String)
    case cannotAssignToImmutableField(type: String, field: String)
    case mutatingInNonMutatingMethod(member: String)
    case cannotMutateTemporary(method: String)
    case uninitializedField(type: String, field: String)
    case missingObjectField(objectName: String, fieldName: String)
    case unknownObjectField(objectName: String, fieldName: String)

    public var description: String {
        switch self {
        case .undefinedVariable(let name):
            return "runtime error: undefined variable '\(name)'"
        case .duplicateVariable(let name):
            return "runtime error: variable '\(name)' has already been declared in this scope"
        case .cannotAssignToImmutableVariable(let name):
            return "runtime error: cannot assign to immutable variable '\(name)'"
        case .undefinedFunction(let name):
            return "runtime error: undefined function '\(name)'"
        case .undefinedType(let name):
            return "runtime error: undefined type '\(name)'"
        case .undefinedMember(let type, let member):
            return "runtime error: type '\(type)' has no member '\(member)'"
        case .argumentCountMismatch(let expected, let actual):
            return "runtime error: argument count mismatch: expected \(expected), found \(actual)"
        case .missingStructField(let structName, let fieldName):
            return "runtime error: missing field '\(fieldName)' for struct '\(structName)'"
        case .unknownStructField(let structName, let fieldName):
            return "runtime error: unknown field '\(fieldName)' for struct '\(structName)'"
        case .typeMismatch(let expected, let actual):
            return "runtime error: type mismatch: expected '\(expected)', found '\(actual)'"
        case .divisionByZero:
            return "runtime error: division by zero"
        case .integerOverflow:
            return "runtime error: integer arithmetic overflow"
        case .invalidControlFlow(let msg):
            return "runtime error: \(msg)"
        case .returnOutsideFunction:
            return "runtime error: return outside of function"
        case .missingEntryPoint(let name):
            return "runtime error: missing entry point '\(name)'"
        case .invalidEntryPoint(let msg):
            return "runtime error: invalid entry point: \(msg)"
        case .invalidTopLevelStatement(let msg):
            return "runtime error: executable statement '\(msg)' is not allowed at the top level; code must be placed inside a function such as 'main'"
        case .selfOutsideObject:
            return "runtime error: 'self' can only be used inside an object method or initializer"
        case .inaccessibleMember(let type, let member):
            return "runtime error: member '\(member)' of object '\(type)' is private"
        case .cannotAssignToImmutableField(let type, let field):
            return "runtime error: cannot assign to immutable 'let' field '\(field)' of object '\(type)'"
        case .mutatingInNonMutatingMethod(let member):
            return "runtime error: cannot mutate 'self' via '\(member)' inside a non-mutating method"
        case .cannotMutateTemporary(let method):
            return "runtime error: cannot call mutating method '\(method)' on a temporary value"
        case .uninitializedField(let type, let field):
            return "runtime error: field '\(field)' of object '\(type)' is not initialized"
        case .missingObjectField(let objectName, let fieldName):
            return "runtime error: missing field '\(fieldName)' for object '\(objectName)'"
        case .unknownObjectField(let objectName, let fieldName):
            return "runtime error: unknown field '\(fieldName)' for object '\(objectName)'"
        }
    }
}

// MARK: - Control Flow Signals

enum LilaControlFlow: Error {
    case breakSignal
    case continueSignal
    case returnSignal(LilaValue)
}

// MARK: - Type Matching

extension LilaType {
    /// Checks whether a runtime value matches this declared type.
    public func matches(value: LilaValue) -> Bool {
        switch (self, value) {
        case (.int32, .integer): return true
        case (.string, .string): return true
        case (.bool, .boolean): return true
        case (.void, .void): return true
        case (.custom(let expectedName), .structInstance(let actualName, _)),
             (.custom(let expectedName), .objectInstance(let actualName, _)):
            return expectedName == actualName
        default: return false
        }
    }
}

// MARK: - Environment / Scoping

/// Stored information for a variable binding in an environment.
public struct LilaBinding: Equatable, Sendable {
    public var value: LilaValue
    public let type: LilaType
    public let isMutable: Bool

    public init(value: LilaValue, type: LilaType, isMutable: Bool) {
        self.value = value
        self.type = type
        self.isMutable = isMutable
    }
}

public struct LilaStructDef: Equatable, Sendable {
    public let name: String
    public let fields: [LilaStructField]

    public init(name: String, fields: [LilaStructField]) {
        self.name = name
        self.fields = fields
    }
}

public final class LilaObjectDef: @unchecked Sendable {
    public let name: String
    public let fields: [LilaObjectField]
    public let initializer: LilaObjectInit?
    public let methods: [String: LilaObjectMethod]
    public let closureEnv: LilaEnvironment

    public init(
        name: String,
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        methods: [LilaObjectMethod],
        closureEnv: LilaEnvironment
    ) {
        self.name = name
        self.fields = fields
        self.initializer = initializer
        var methodMap: [String: LilaObjectMethod] = [:]
        for method in methods {
            methodMap[method.name] = method
        }
        self.methods = methodMap
        self.closureEnv = closureEnv
    }
}

public enum LilaSelfMode: Equatable, Sendable {
    case readOnly
    case mutating
    case initializing
}

public final class LilaSelfContext: @unchecked Sendable {
    public let objectDef: LilaObjectDef
    public var fields: [String: LilaValue]
    public let mode: LilaSelfMode
    public var assignedLetFields: Set<String> = []

    public init(objectDef: LilaObjectDef, fields: [String: LilaValue], mode: LilaSelfMode) {
        self.objectDef = objectDef
        self.fields = fields
        self.mode = mode
    }

    public var asValue: LilaValue {
        .objectInstance(type: objectDef.name, fields: fields)
    }
}

public final class LilaFunction: @unchecked Sendable {
    public let name: String
    public let params: [LilaParam]
    public let returnType: LilaType
    public let body: [LilaStmt]
    public let closureEnv: LilaEnvironment

    public init(name: String, params: [LilaParam], returnType: LilaType, body: [LilaStmt], closureEnv: LilaEnvironment) {
        self.name = name
        self.params = params
        self.returnType = returnType
        self.body = body
        self.closureEnv = closureEnv
    }
}

/// Lexical scope environment chain.
public final class LilaEnvironment: @unchecked Sendable {
    private var bindings: [String: LilaBinding] = [:]
    private var functions: [String: LilaFunction] = [:]
    private var structs: [String: LilaStructDef] = [:]
    private var objects: [String: LilaObjectDef] = [:]
    public let parent: LilaEnvironment?
    public let selfContext: LilaSelfContext?

    public init(parent: LilaEnvironment? = nil, selfContext: LilaSelfContext? = nil) {
        self.parent = parent
        self.selfContext = selfContext
    }

    /// Defines a new variable in the current local scope.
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

    /// Assigns a new value to an existing variable.
    public func assign(name: String, value: LilaValue) throws {
        if let binding = bindings[name] {
            guard binding.isMutable else {
                throw LilaRuntimeError.cannotAssignToImmutableVariable(name)
            }
            guard binding.type.matches(value: value) else {
                throw LilaRuntimeError.typeMismatch(expected: binding.type.descriptionName, actual: value.typeName)
            }
            bindings[name] = LilaBinding(value: value, type: binding.type, isMutable: true)
            return
        }
        guard let parent = parent else {
            throw LilaRuntimeError.undefinedVariable(name)
        }
        try parent.assign(name: name, value: value)
    }

    /// Assigns a new value to a member field on an existing struct or object variable.
    public func assignMember(variable: String, member: String, value: LilaValue, callerObjectType: String? = nil) throws {
        if let binding = bindings[variable] {
            switch binding.value {
            case .structInstance(let typeName, var fields):
                guard binding.isMutable else {
                    throw LilaRuntimeError.cannotAssignToImmutableVariable(variable)
                }
                guard let structDef = lookupStruct(name: typeName) else {
                    throw LilaRuntimeError.undefinedType(typeName)
                }
                guard let fieldDef = structDef.fields.first(where: { $0.name == member }) else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                }
                guard fieldDef.type.matches(value: value) else {
                    throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: value.typeName)
                }
                fields[member] = value
                bindings[variable] = LilaBinding(
                    value: .structInstance(type: typeName, fields: fields),
                    type: binding.type,
                    isMutable: true
                )
            case .objectInstance(let typeName, var fields):
                guard let objectDef = lookupObject(name: typeName) else {
                    throw LilaRuntimeError.undefinedType(typeName)
                }
                guard let fieldDef = objectDef.fields.first(where: { $0.name == member }) else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                }
                guard fieldDef.visibility == .public || callerObjectType == typeName else {
                    throw LilaRuntimeError.inaccessibleMember(type: typeName, member: member)
                }
                guard binding.isMutable else {
                    throw LilaRuntimeError.cannotAssignToImmutableVariable(variable)
                }
                guard fieldDef.isMutable else {
                    throw LilaRuntimeError.cannotAssignToImmutableField(type: typeName, field: member)
                }
                guard fieldDef.type.matches(value: value) else {
                    throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: value.typeName)
                }
                fields[member] = value
                bindings[variable] = LilaBinding(
                    value: .objectInstance(type: typeName, fields: fields),
                    type: binding.type,
                    isMutable: true
                )
            default:
                throw LilaRuntimeError.typeMismatch(expected: "struct or object", actual: binding.value.typeName)
            }
            return
        }
        guard let parent = parent else {
            throw LilaRuntimeError.undefinedVariable(variable)
        }
        try parent.assignMember(variable: variable, member: member, value: value, callerObjectType: callerObjectType)
    }

    /// Registers a function definition.
    public func defineFunction(_ fn: LilaFunction) {
        functions[fn.name] = fn
    }

    /// Looks up a function definition by name.
    public func lookupFunction(name: String) -> LilaFunction? {
        if let fn = functions[name] {
            return fn
        }
        return parent?.lookupFunction(name: name)
    }

    /// Registers a struct definition.
    public func defineStruct(_ def: LilaStructDef) {
        structs[def.name] = def
    }

    /// Looks up a struct definition by name.
    public func lookupStruct(name: String) -> LilaStructDef? {
        if let s = structs[name] {
            return s
        }
        return parent?.lookupStruct(name: name)
    }

    /// Registers an object definition.
    public func defineObject(_ def: LilaObjectDef) {
        objects[def.name] = def
    }

    /// Looks up an object definition by name.
    public func lookupObject(name: String) -> LilaObjectDef? {
        if let obj = objects[name] {
            return obj
        }
        return parent?.lookupObject(name: name)
    }

    /// Looks up the enclosing `self` context inside an object method or initializer.
    public func lookupSelfContext() -> LilaSelfContext? {
        selfContext ?? parent?.lookupSelfContext()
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

        case .selfRef:
            guard let selfCtx = env.lookupSelfContext() else {
                throw LilaRuntimeError.selfOutsideObject
            }
            return selfCtx.asValue

        case .unary(let op, let operandExpr):
            let val = try evaluate(expr: operandExpr, in: env)
            switch op {
            case .not:
                guard case .boolean(let b) = val else {
                    throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: val.typeName)
                }
                return .boolean(!b)
            case .negate:
                guard case .integer(let n) = val else {
                    throw LilaRuntimeError.typeMismatch(expected: "Int32", actual: val.typeName)
                }
                let (res, overflow) = (0 as Int32).subtractingReportingOverflow(n)
                guard !overflow else { throw LilaRuntimeError.integerOverflow }
                return .integer(res)
            }

        case .binary(let op, let lhsExpr, let rhsExpr):
            if op == .logicalAnd {
                let lhs = try evaluate(expr: lhsExpr, in: env)
                guard case .boolean(let l) = lhs else {
                    throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: lhs.typeName)
                }
                if !l { return .boolean(false) }
                let rhs = try evaluate(expr: rhsExpr, in: env)
                guard case .boolean(let r) = rhs else {
                    throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: rhs.typeName)
                }
                return .boolean(r)
            }
            if op == .logicalOr {
                let lhs = try evaluate(expr: lhsExpr, in: env)
                guard case .boolean(let l) = lhs else {
                    throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: lhs.typeName)
                }
                if l { return .boolean(true) }
                let rhs = try evaluate(expr: rhsExpr, in: env)
                guard case .boolean(let r) = rhs else {
                    throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: rhs.typeName)
                }
                return .boolean(r)
            }
            let lhs = try evaluate(expr: lhsExpr, in: env)
            let rhs = try evaluate(expr: rhsExpr, in: env)
            return try evaluateBinary(op: op, lhs: lhs, rhs: rhs)

        case .call(let name, let args):
            // 1. Check if name is a struct constructor
            if let def = env.lookupStruct(name: name) {
                var fieldsDict: [String: LilaValue] = [:]
                let hasLabels = args.contains { $0.label != nil }
                if hasLabels {
                    for arg in args {
                        guard let label = arg.label else {
                            throw LilaRuntimeError.unknownStructField(structName: name, fieldName: "(positional)")
                        }
                        guard let fieldDef = def.fields.first(where: { $0.name == label }) else {
                            throw LilaRuntimeError.unknownStructField(structName: name, fieldName: label)
                        }
                        let val = try evaluate(expr: arg.expr, in: env)
                        guard fieldDef.type.matches(value: val) else {
                            throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: val.typeName)
                        }
                        fieldsDict[label] = val
                    }
                    for fieldDef in def.fields {
                        if fieldsDict[fieldDef.name] == nil {
                            throw LilaRuntimeError.missingStructField(structName: name, fieldName: fieldDef.name)
                        }
                    }
                } else {
                    guard args.count == def.fields.count else {
                        throw LilaRuntimeError.argumentCountMismatch(expected: def.fields.count, actual: args.count)
                    }
                    for (i, fieldDef) in def.fields.enumerated() {
                        let val = try evaluate(expr: args[i].expr, in: env)
                        guard fieldDef.type.matches(value: val) else {
                            throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: val.typeName)
                        }
                        fieldsDict[fieldDef.name] = val
                    }
                }
                return .structInstance(type: name, fields: fieldsDict)
            }

            // 2. Check if name is an object constructor
            if let objectDef = env.lookupObject(name: name) {
                return try instantiateObject(objectDef, args: args, callerEnv: env)
            }

            // 3. Check if name is a user-defined function
            if let fn = env.lookupFunction(name: name) {
                let evaluatedArgs = try evaluateCallArguments(args, params: fn.params, callerEnv: env)
                let callEnv = LilaEnvironment(parent: fn.closureEnv)
                for (i, param) in fn.params.enumerated() {
                    try callEnv.define(name: param.name, value: evaluatedArgs[i], type: param.type, isMutable: true)
                }
                return try executeCallableBody(fn.body, returnType: fn.returnType, in: callEnv)
            }

            // 4. Built-in print/println
            if name == "print" || name == "println" {
                guard args.count == 1 else {
                    throw LilaRuntimeError.argumentCountMismatch(expected: 1, actual: args.count)
                }
                let val = try evaluate(expr: args[0].expr, in: env)
                if name == "print" {
                    outputHandler(val.description)
                } else {
                    outputHandler(val.description + "\n")
                }
                return .void
            }

            throw LilaRuntimeError.undefinedFunction(name)

        case .memberAccess(let targetExpr, let member):
            let targetVal = try evaluate(expr: targetExpr, in: env)
            switch targetVal {
            case .structInstance(let typeName, let fields):
                guard let memberVal = fields[member] else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                }
                return memberVal
            case .objectInstance(let typeName, let fields):
                guard let objectDef = env.lookupObject(name: typeName) else {
                    throw LilaRuntimeError.undefinedType(typeName)
                }
                guard let fieldDef = objectDef.fields.first(where: { $0.name == member }) else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                }
                if fieldDef.visibility == .private && env.lookupSelfContext()?.objectDef.name != typeName {
                    throw LilaRuntimeError.inaccessibleMember(type: typeName, member: member)
                }
                guard let memberVal = fields[member] else {
                    throw LilaRuntimeError.uninitializedField(type: typeName, field: member)
                }
                return memberVal
            default:
                throw LilaRuntimeError.typeMismatch(expected: "struct or object", actual: targetVal.typeName)
            }

        case .methodCall(let targetExpr, let methodName, let args):
            let targetVal = try evaluate(expr: targetExpr, in: env)
            switch targetVal {
            case .structInstance(let typeName, _):
                throw LilaRuntimeError.undefinedMember(type: typeName, member: methodName)
            case .objectInstance(let typeName, let fields):
                guard let objectDef = env.lookupObject(name: typeName) else {
                    throw LilaRuntimeError.undefinedType(typeName)
                }
                guard let method = objectDef.methods[methodName] else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: methodName)
                }
                if method.visibility == .private && env.lookupSelfContext()?.objectDef.name != typeName {
                    throw LilaRuntimeError.inaccessibleMember(type: typeName, member: methodName)
                }
                if method.isMutating {
                    try verifyMutableTarget(targetExpr, methodName: methodName, in: env)
                }
                let evaluatedArgs = try evaluateCallArguments(args, params: method.params, callerEnv: env)
                let methodSelfCtx = LilaSelfContext(
                    objectDef: objectDef,
                    fields: fields,
                    mode: method.isMutating ? .mutating : .readOnly
                )
                let callEnv = LilaEnvironment(parent: objectDef.closureEnv, selfContext: methodSelfCtx)
                for (i, param) in method.params.enumerated() {
                    try callEnv.define(name: param.name, value: evaluatedArgs[i], type: param.type, isMutable: true)
                }
                let returnVal = try executeCallableBody(method.body, returnType: method.returnType, in: callEnv)
                if method.isMutating {
                    try writeBackSelf(target: targetExpr, newValue: methodSelfCtx.asValue, in: env)
                }
                return returnVal
            default:
                throw LilaRuntimeError.typeMismatch(expected: "object", actual: targetVal.typeName)
            }
        }
    }

    private func evaluateCallArguments(
        _ args: [LilaCallArg],
        params: [LilaParam],
        callerEnv: LilaEnvironment
    ) throws -> [LilaValue] {
        guard args.count == params.count else {
            throw LilaRuntimeError.argumentCountMismatch(expected: params.count, actual: args.count)
        }
        var evaluatedArgs: [LilaValue] = []
        for (i, param) in params.enumerated() {
            let arg = args[i]
            if let label = arg.label, label != param.name {
                throw LilaRuntimeError.typeMismatch(expected: param.name, actual: label)
            }
            let val = try evaluate(expr: arg.expr, in: callerEnv)
            guard param.type.matches(value: val) else {
                throw LilaRuntimeError.typeMismatch(expected: param.type.descriptionName, actual: val.typeName)
            }
            evaluatedArgs.append(val)
        }
        return evaluatedArgs
    }

    private func executeCallableBody(_ body: [LilaStmt], returnType: LilaType, in callEnv: LilaEnvironment) throws -> LilaValue {
        do {
            for stmt in body {
                try execute(statement: stmt, in: callEnv)
            }
            if returnType != .void {
                throw LilaRuntimeError.typeMismatch(expected: returnType.descriptionName, actual: "Void")
            }
            return .void
        } catch LilaControlFlow.returnSignal(let returnVal) {
            guard returnType.matches(value: returnVal) else {
                throw LilaRuntimeError.typeMismatch(expected: returnType.descriptionName, actual: returnVal.typeName)
            }
            return returnVal
        } catch LilaControlFlow.breakSignal {
            throw LilaRuntimeError.invalidControlFlow("break outside of loop")
        } catch LilaControlFlow.continueSignal {
            throw LilaRuntimeError.invalidControlFlow("continue outside of loop")
        }
    }

    private func instantiateObject(
        _ objectDef: LilaObjectDef,
        args: [LilaCallArg],
        callerEnv: LilaEnvironment
    ) throws -> LilaValue {
        let name = objectDef.name
        var initialFields: [String: LilaValue] = [:]
        for field in objectDef.fields {
            if let defaultExpr = field.defaultValue {
                let val = try evaluate(expr: defaultExpr, in: objectDef.closureEnv)
                guard field.type.matches(value: val) else {
                    throw LilaRuntimeError.typeMismatch(expected: field.type.descriptionName, actual: val.typeName)
                }
                initialFields[field.name] = val
            }
        }

        if let initDef = objectDef.initializer {
            if initDef.visibility == .private && callerEnv.lookupSelfContext()?.objectDef.name != name {
                throw LilaRuntimeError.inaccessibleMember(type: name, member: "init")
            }
            let evaluatedArgs = try evaluateCallArguments(args, params: initDef.params, callerEnv: callerEnv)
            let initSelfCtx = LilaSelfContext(objectDef: objectDef, fields: initialFields, mode: .initializing)
            let initEnv = LilaEnvironment(parent: objectDef.closureEnv, selfContext: initSelfCtx)
            for (i, param) in initDef.params.enumerated() {
                try initEnv.define(name: param.name, value: evaluatedArgs[i], type: param.type, isMutable: true)
            }
            _ = try executeCallableBody(initDef.body, returnType: .void, in: initEnv)
            for field in objectDef.fields {
                if initSelfCtx.fields[field.name] == nil {
                    throw LilaRuntimeError.uninitializedField(type: name, field: field.name)
                }
            }
            return initSelfCtx.asValue
        } else {
            var fieldsDict = initialFields
            let hasLabels = args.contains { $0.label != nil }
            if hasLabels {
                for arg in args {
                    guard let label = arg.label else {
                        throw LilaRuntimeError.unknownObjectField(objectName: name, fieldName: "(positional)")
                    }
                    guard let fieldDef = objectDef.fields.first(where: { $0.name == label }) else {
                        throw LilaRuntimeError.unknownObjectField(objectName: name, fieldName: label)
                    }
                    let val = try evaluate(expr: arg.expr, in: callerEnv)
                    guard fieldDef.type.matches(value: val) else {
                        throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: val.typeName)
                    }
                    fieldsDict[label] = val
                }
            } else {
                guard args.count <= objectDef.fields.count else {
                    throw LilaRuntimeError.argumentCountMismatch(expected: objectDef.fields.count, actual: args.count)
                }
                for (i, arg) in args.enumerated() {
                    let fieldDef = objectDef.fields[i]
                    let val = try evaluate(expr: arg.expr, in: callerEnv)
                    guard fieldDef.type.matches(value: val) else {
                        throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: val.typeName)
                    }
                    fieldsDict[fieldDef.name] = val
                }
            }
            for fieldDef in objectDef.fields {
                if fieldsDict[fieldDef.name] == nil {
                    throw LilaRuntimeError.missingObjectField(objectName: name, fieldName: fieldDef.name)
                }
            }
            return .objectInstance(type: name, fields: fieldsDict)
        }
    }

    private func verifyMutableTarget(_ target: LilaExpr, methodName: String, in env: LilaEnvironment) throws {
        switch target {
        case .selfRef:
            guard let selfCtx = env.lookupSelfContext() else {
                throw LilaRuntimeError.selfOutsideObject
            }
            guard selfCtx.mode != .readOnly else {
                throw LilaRuntimeError.mutatingInNonMutatingMethod(member: methodName)
            }
        case .variable(let name):
            guard let binding = env.lookup(name: name) else {
                throw LilaRuntimeError.undefinedVariable(name)
            }
            guard binding.isMutable else {
                throw LilaRuntimeError.cannotAssignToImmutableVariable(name)
            }
        case .memberAccess(let innerTarget, let member):
            try verifyMutableTarget(innerTarget, methodName: methodName, in: env)
            let parentVal = try evaluate(expr: innerTarget, in: env)
            if case .objectInstance(let typeName, _) = parentVal {
                guard let objectDef = env.lookupObject(name: typeName) else {
                    throw LilaRuntimeError.undefinedType(typeName)
                }
                guard let fieldDef = objectDef.fields.first(where: { $0.name == member }) else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                }
                if fieldDef.visibility == .private && env.lookupSelfContext()?.objectDef.name != typeName {
                    throw LilaRuntimeError.inaccessibleMember(type: typeName, member: member)
                }
                guard fieldDef.isMutable else {
                    throw LilaRuntimeError.cannotAssignToImmutableField(type: typeName, field: member)
                }
            }
        default:
            throw LilaRuntimeError.cannotMutateTemporary(method: methodName)
        }
    }

    private func writeBackSelf(target: LilaExpr, newValue: LilaValue, in env: LilaEnvironment) throws {
        switch target {
        case .selfRef:
            guard let callerSelfCtx = env.lookupSelfContext() else {
                throw LilaRuntimeError.selfOutsideObject
            }
            guard case .objectInstance(_, let updatedFields) = newValue else {
                throw LilaRuntimeError.typeMismatch(expected: callerSelfCtx.objectDef.name, actual: newValue.typeName)
            }
            callerSelfCtx.fields = updatedFields
        case .variable(let name):
            try env.assign(name: name, value: newValue)
        case .memberAccess(let innerTarget, let innerMember):
            try assignMemberTarget(target: innerTarget, member: innerMember, value: newValue, in: env)
        default:
            throw LilaRuntimeError.cannotMutateTemporary(method: "self")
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

        case .assignment(let name, let valueExpr):
            let value = try evaluate(expr: valueExpr, in: env)
            try env.assign(name: name, value: value)

        case .memberAssignment(let target, let member, let valueExpr):
            let value = try evaluate(expr: valueExpr, in: env)
            try assignMemberTarget(target: target, member: member, value: value, in: env)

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

        case .whileLoop(let condExpr, let body):
            while true {
                let condVal = try evaluate(expr: condExpr, in: env)
                guard case .boolean(let conditionMet) = condVal else {
                    throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: condVal.typeName)
                }
                if !conditionMet { break }
                let loopEnv = LilaEnvironment(parent: env)
                do {
                    for stmt in body {
                        try execute(statement: stmt, in: loopEnv)
                    }
                } catch LilaControlFlow.breakSignal {
                    break
                } catch LilaControlFlow.continueSignal {
                    continue
                }
            }

        case .forLoop(let varName, let startExpr, let endExpr, let body):
            let startVal = try evaluate(expr: startExpr, in: env)
            guard case .integer(let startInt) = startVal else {
                throw LilaRuntimeError.typeMismatch(expected: "Int32", actual: startVal.typeName)
            }
            let endVal = try evaluate(expr: endExpr, in: env)
            guard case .integer(let endInt) = endVal else {
                throw LilaRuntimeError.typeMismatch(expected: "Int32", actual: endVal.typeName)
            }

            if startInt <= endInt {
                var current = startInt
                while true {
                    let loopEnv = LilaEnvironment(parent: env)
                    try loopEnv.define(name: varName, value: .integer(current), type: .int32, isMutable: false)
                    var shouldBreak = false
                    do {
                        for stmt in body {
                            try execute(statement: stmt, in: loopEnv)
                        }
                    } catch LilaControlFlow.breakSignal {
                        shouldBreak = true
                    } catch LilaControlFlow.continueSignal {
                        // continue to next step
                    }
                    if shouldBreak || current == endInt { break }
                    current += 1
                }
            }

        case .breakStmt:
            throw LilaControlFlow.breakSignal

        case .continueStmt:
            throw LilaControlFlow.continueSignal

        case .funcDecl(let name, let params, let returnType, let body):
            let fn = LilaFunction(name: name, params: params, returnType: returnType, body: body, closureEnv: env)
            env.defineFunction(fn)

        case .returnStmt(let expr):
            let val: LilaValue
            if let expr = expr {
                val = try evaluate(expr: expr, in: env)
            } else {
                val = .void
            }
            throw LilaControlFlow.returnSignal(val)

        case .structDecl(let name, let fields):
            let def = LilaStructDef(name: name, fields: fields)
            env.defineStruct(def)

        case .objectDecl(let name, let fields, let initializer, let methods):
            let def = LilaObjectDef(
                name: name,
                fields: fields,
                initializer: initializer,
                methods: methods,
                closureEnv: env
            )
            env.defineObject(def)

        case .expr(let expr):
            _ = try evaluate(expr: expr, in: env)
        }
    }

    private func assignMemberTarget(target: LilaExpr, member: String, value: LilaValue, in env: LilaEnvironment) throws {
        let callerObjectType = env.lookupSelfContext()?.objectDef.name
        switch target {
        case .selfRef:
            guard let selfCtx = env.lookupSelfContext() else {
                throw LilaRuntimeError.selfOutsideObject
            }
            let typeName = selfCtx.objectDef.name
            guard let fieldDef = selfCtx.objectDef.fields.first(where: { $0.name == member }) else {
                throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
            }
            guard fieldDef.type.matches(value: value) else {
                throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: value.typeName)
            }
            switch selfCtx.mode {
            case .readOnly:
                throw LilaRuntimeError.mutatingInNonMutatingMethod(member: member)
            case .mutating:
                guard fieldDef.isMutable else {
                    throw LilaRuntimeError.cannotAssignToImmutableField(type: typeName, field: member)
                }
                selfCtx.fields[member] = value
            case .initializing:
                if !fieldDef.isMutable {
                    if selfCtx.assignedLetFields.contains(member) {
                        throw LilaRuntimeError.cannotAssignToImmutableField(type: typeName, field: member)
                    }
                    selfCtx.assignedLetFields.insert(member)
                }
                selfCtx.fields[member] = value
            }

        case .variable(let name):
            try env.assignMember(variable: name, member: member, value: value, callerObjectType: callerObjectType)

        case .memberAccess(let innerTarget, let innerMember):
            let currentVal = try evaluate(expr: target, in: env)
            let updatedVal: LilaValue
            switch currentVal {
            case .structInstance(let typeName, var fields):
                guard let structDef = env.lookupStruct(name: typeName) else {
                    throw LilaRuntimeError.undefinedType(typeName)
                }
                guard let fieldDef = structDef.fields.first(where: { $0.name == member }) else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                }
                guard fieldDef.type.matches(value: value) else {
                    throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: value.typeName)
                }
                fields[member] = value
                updatedVal = .structInstance(type: typeName, fields: fields)

            case .objectInstance(let typeName, var fields):
                guard let objectDef = env.lookupObject(name: typeName) else {
                    throw LilaRuntimeError.undefinedType(typeName)
                }
                guard let fieldDef = objectDef.fields.first(where: { $0.name == member }) else {
                    throw LilaRuntimeError.undefinedMember(type: typeName, member: member)
                }
                if fieldDef.visibility == .private && callerObjectType != typeName {
                    throw LilaRuntimeError.inaccessibleMember(type: typeName, member: member)
                }
                guard fieldDef.isMutable else {
                    throw LilaRuntimeError.cannotAssignToImmutableField(type: typeName, field: member)
                }
                guard fieldDef.type.matches(value: value) else {
                    throw LilaRuntimeError.typeMismatch(expected: fieldDef.type.descriptionName, actual: value.typeName)
                }
                fields[member] = value
                updatedVal = .objectInstance(type: typeName, fields: fields)

            default:
                throw LilaRuntimeError.typeMismatch(expected: "struct or object", actual: currentVal.typeName)
            }
            try assignMemberTarget(target: innerTarget, member: innerMember, value: updatedVal, in: env)

        default:
            throw LilaRuntimeError.undefinedVariable("invalid assignment target")
        }
    }

    /// Executes a program starting from global declarations, then invokes `main()`.
    /// - Returns: The integer exit code returned by `main()` (or 0 if `main()` returns `Void`).
    @discardableResult
    public func run(statements: [LilaStmt], environment: LilaEnvironment = LilaEnvironment()) throws -> Int32 {
        // 1. Validate top-level statements: only declarations allowed
        for stmt in statements {
            switch stmt {
            case .letDecl, .varDecl, .funcDecl, .structDecl, .objectDecl:
                continue
            case .ifElse:
                throw LilaRuntimeError.invalidTopLevelStatement("if")
            case .whileLoop:
                throw LilaRuntimeError.invalidTopLevelStatement("while")
            case .forLoop:
                throw LilaRuntimeError.invalidTopLevelStatement("for")
            case .breakStmt:
                throw LilaRuntimeError.invalidTopLevelStatement("break")
            case .continueStmt:
                throw LilaRuntimeError.invalidTopLevelStatement("continue")
            case .returnStmt:
                throw LilaRuntimeError.invalidTopLevelStatement("return")
            case .assignment(let name, _):
                throw LilaRuntimeError.invalidTopLevelStatement("assignment to '\(name)'")
            case .memberAssignment:
                throw LilaRuntimeError.invalidTopLevelStatement("member assignment")
            case .builtInCall(let name, _):
                throw LilaRuntimeError.invalidTopLevelStatement("call to '\(name)'")
            case .expr:
                throw LilaRuntimeError.invalidTopLevelStatement("expression statement")
            }
        }

        // 2. Execute top-level declarations in order
        do {
            for stmt in statements {
                try execute(statement: stmt, in: environment)
            }
        } catch LilaControlFlow.breakSignal {
            throw LilaRuntimeError.invalidControlFlow("break outside of loop")
        } catch LilaControlFlow.continueSignal {
            throw LilaRuntimeError.invalidControlFlow("continue outside of loop")
        } catch LilaControlFlow.returnSignal {
            throw LilaRuntimeError.returnOutsideFunction
        }

        // 3. Ensure 'main' entry point exists
        guard let mainFn = environment.lookupFunction(name: "main") else {
            throw LilaRuntimeError.missingEntryPoint("main")
        }

        // 4. Validate 'main' parameters
        guard mainFn.params.isEmpty else {
            throw LilaRuntimeError.invalidEntryPoint("entry point 'main' must take no parameters")
        }

        // 5. Validate 'main' return type
        guard mainFn.returnType == .void || mainFn.returnType == .int32 else {
            throw LilaRuntimeError.invalidEntryPoint("entry point 'main' must return 'Void' or 'Int32', found '\(mainFn.returnType.descriptionName)'")
        }

        // 6. Invoke 'main'
        let mainCallResult = try evaluate(expr: .call(name: "main", args: []), in: environment)

        // 7. Return exit code
        if case .integer(let code) = mainCallResult {
            return code
        }
        return 0
    }

    /// Parses and executes a LILA program.
    @discardableResult
    public func run(source: String, environment: LilaEnvironment = LilaEnvironment()) throws -> Int32 {
        let statements = try parseLila(source: source)
        return try run(statements: statements, environment: environment)
    }

    /// Interactive REPL execution: executes statements and expressions directly without requiring `func main()`.
    @discardableResult
    public func runInteractive(source: String, environment: LilaEnvironment) throws -> LilaValue? {
        let statements = try parseLila(source: source)
        var lastValue: LilaValue? = nil
        do {
            for stmt in statements {
                if case .expr(let expr) = stmt {
                    let val = try evaluate(expr: expr, in: environment)
                    lastValue = val
                    if val != .void {
                        outputHandler(val.description + "\n")
                    }
                } else {
                    try execute(statement: stmt, in: environment)
                }
            }
        } catch LilaControlFlow.breakSignal {
            throw LilaRuntimeError.invalidControlFlow("break outside of loop")
        } catch LilaControlFlow.continueSignal {
            throw LilaRuntimeError.invalidControlFlow("continue outside of loop")
        } catch LilaControlFlow.returnSignal {
            throw LilaRuntimeError.returnOutsideFunction
        }
        return lastValue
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
        _ = try interpreter.run(source: source, environment: environment)
        return collector.buffer
    }

    /// Convenience utility to run code in interactive mode and capture output and result.
    public static func runInteractiveAndCaptureOutput(source: String, environment: LilaEnvironment = LilaEnvironment()) throws -> (output: String, value: LilaValue?) {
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
        let val = try interpreter.runInteractive(source: source, environment: environment)
        return (collector.buffer, val)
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

        case .logicalAnd, .logicalOr:
            fatalError("logical operators are evaluated with short-circuiting")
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
