// LilaTypeChecker.swift
//
// Compile-time type checker, alias/newtype resolver, typespec verifier,
// generic monomorphizer, and AST lowerer for LILA.
// Runs before LilaInterpreter so that all type errors, typespec conformance
// checks, generic constraints, literal range checks, mixed-type arithmetic,
// newtype nominal distinctions, and alias resolution/cycle errors are caught
// statically, while typespecs, aliases, newtypes, and generics are erased/monomorphized
// before runtime.

import Foundation

// MARK: - Compile-Time Errors

public enum LilaCompileError: Error, Equatable, Sendable, CustomStringConvertible {
    case undefinedVariable(String)
    case duplicateVariable(String)
    case duplicateDeclaration(String)
    case duplicateMember(type: String, member: String)
    case duplicateParameter(String)
    case duplicateArgumentLabel(type: String, label: String)
    case cannotAssignToImmutableVariable(String)
    case undefinedFunction(String)
    case undefinedType(String)
    case undefinedMember(type: String, member: String)
    case argumentCountMismatch(expected: Int, actual: Int)
    case missingStructField(structName: String, fieldName: String)
    case unknownStructField(structName: String, fieldName: String)
    case missingObjectField(objectName: String, fieldName: String)
    case unknownObjectField(objectName: String, fieldName: String)
    case typeMismatch(expected: String, actual: String)
    case mixedTypeArithmetic(op: String, lhs: String, rhs: String)
    case integerLiteralOutOfRange(literal: String, type: String)
    case invalidFloatLiteral(String)
    case invalidConversion(from: String, to: String)
    case circularNewtype(String)
    case circularAlias(String)
    case unresolvedAliasTarget(alias: String, target: String)
    case invalidAliasTarget(alias: String, target: String, reason: String)
    case cannotRedefineBuiltInType(String)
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
    case voidVariable(String)
    case recursiveValueType(String)

    // Step 5: Typespecs & Generics
    case cannotRedefineBuiltInTypespec(String)
    case circularTypespec(String)
    case undefinedTypespec(String)
    case expectedTypespec(String)
    case typespecUsedAsConcreteType(String)
    case cannotExtendSealedType(type: String)
    case cannotImplementSealedTypespec(typespec: String, type: String)
    case cannotImplementUnionTypespec(typespec: String)
    case duplicateConformance(type: String, typespec: String)
    case conflictingConformance(type: String, typespec: String, reason: String)
    case conformanceViolation(type: String, typespec: String, reason: String)
    case constraintNotSatisfied(type: String, constraint: String, param: String)
    case duplicateTypeParameter(String)
    case genericArgumentCountMismatch(name: String, expected: Int, actual: Int)
    case cannotInferTypeArgument(param: String, target: String)
    case selfTypeOutsideTypeContext
    case undefinedAssociatedType(type: String, member: String)
    case cannotRedefineBuiltInOperator(type: String, op: String)
    case invalidOperatorDeclaration(String)
    case anonymousBehavioralConstraintNotAllowed
    case genericRecursionLimitExceeded(String)
    case comptimeArgumentRequired(param: String, target: String)
    case invalidComptimeArgument(param: String, expected: String, actual: String)
    case invalidComptimeParameter(name: String, reason: String)

    // Step 7: Unions & Pattern Matching
    case invalidMatchTarget(String)
    case invalidMatchVariant(union: String, variant: String)
    case matchVariantArityMismatch(variant: String, expected: Int, actual: Int)
    case nonExhaustiveMatch(union: String, missing: [String])
    case unreachableMatchArm(pattern: String)
    case ambiguousVariant(variant: String, unions: [String])
    case duplicateVariant(union: String, variant: String)
    case missingVariantField(union: String, variant: String, field: String)
    case unknownVariantField(union: String, variant: String, field: String)

    // Side Effects, Purity & Compile-Time Execution
    case sideEffectNotPermitted(operation: String, required: String, allowed: String)
    case pureViolation(reason: String)
    case methodExceedsObjectEffects(object: String, member: String, memberEffects: String, objectEffects: String)
    case comptimeError(String)
    case comptimeLimitExceeded(String)
    case comptimeUnsupportedOperation(String)
    case comptimeOnlyTypeUsedAtRuntime(String)
    case invalidAnnotation(String)

    // Standard Library & Collections
    case moduleNotFound(String)
    case circularImport([String])
    case invalidImport(String)
    case invalidArrayLiteral(String)
    case invalidSubscript(String)

    // Pointers, Access & Lifetime
    case pointerError(code: LilaPointerDiagnosticCode, message: String)

    public var description: String {
        switch self {
        case .undefinedVariable(let name):
            return "compile error: undefined variable '\(name)'"
        case .duplicateVariable(let name):
            return "compile error: variable '\(name)' has already been declared in this scope"
        case .duplicateDeclaration(let name):
            return "compile error: '\(name)' has already been declared in this scope"
        case .duplicateMember(let type, let member):
            return "compile error: duplicate member '\(member)' in '\(type)'"
        case .duplicateParameter(let name):
            return "compile error: duplicate parameter name '\(name)'"
        case .duplicateArgumentLabel(let type, let label):
            return "compile error: duplicate argument label '\(label)' in constructor for '\(type)'"
        case .cannotAssignToImmutableVariable(let name):
            return "compile error: cannot assign to immutable variable '\(name)'"
        case .undefinedFunction(let name):
            return "compile error: undefined function '\(name)'"
        case .undefinedType(let name):
            return "compile error: undefined type '\(name)'"
        case .undefinedMember(let type, let member):
            return "compile error: type '\(type)' has no member '\(member)'"
        case .argumentCountMismatch(let expected, let actual):
            return "compile error: argument count mismatch: expected \(expected), found \(actual)"
        case .missingStructField(let structName, let fieldName):
            return "compile error: missing field '\(fieldName)' for struct '\(structName)'"
        case .unknownStructField(let structName, let fieldName):
            return "compile error: unknown field '\(fieldName)' for struct '\(structName)'"
        case .missingObjectField(let objectName, let fieldName):
            return "compile error: missing field '\(fieldName)' for object '\(objectName)'"
        case .unknownObjectField(let objectName, let fieldName):
            return "compile error: unknown field '\(fieldName)' for object '\(objectName)'"
        case .typeMismatch(let expected, let actual):
            return "compile error: type mismatch: expected '\(expected)', found '\(actual)'"
        case .mixedTypeArithmetic(let op, let lhs, let rhs):
            return "compile error: mixed-type arithmetic with '\(op)' is not allowed between '\(lhs)' and '\(rhs)'; use an explicit conversion"
        case .integerLiteralOutOfRange(let literal, let type):
            return "compile error: integer literal '\(literal)' is out of range for type '\(type)'"
        case .invalidFloatLiteral(let literal):
            return "compile error: invalid floating-point literal '\(literal)'"
        case .invalidConversion(let from, let to):
            return "compile error: cannot convert value of type '\(from)' to '\(to)'"
        case .circularNewtype(let name):
            return "compile error: circular newtype definition involving '\(name)'"
        case .circularAlias(let name):
            return "compile error: circular alias definition involving '\(name)'"
        case .unresolvedAliasTarget(let alias, let target):
            return "compile error: alias '\(alias)' refers to unresolved symbol '\(target)'"
        case .invalidAliasTarget(let alias, let target, let reason):
            return "compile error: invalid target '\(target)' for alias '\(alias)': \(reason)"
        case .cannotRedefineBuiltInType(let name):
            return "compile error: cannot redefine built-in type '\(name)'"
        case .invalidControlFlow(let msg):
            return "compile error: \(msg)"
        case .returnOutsideFunction:
            return "compile error: return outside of function"
        case .missingEntryPoint(let name):
            return "compile error: missing entry point '\(name)'"
        case .invalidEntryPoint(let msg):
            return "compile error: invalid entry point: \(msg)"
        case .invalidTopLevelStatement(let msg):
            return "compile error: executable statement '\(msg)' is not allowed at the top level; code must be placed inside a function such as 'main'"
        case .selfOutsideObject:
            return "compile error: 'self' can only be used inside an object method or initializer"
        case .inaccessibleMember(let type, let member):
            return "compile error: member '\(member)' of object '\(type)' is private"
        case .cannotAssignToImmutableField(let type, let field):
            return "compile error: cannot assign to immutable 'let' field '\(field)' of object '\(type)'"
        case .mutatingInNonMutatingMethod(let member):
            return "compile error: cannot mutate 'self' via '\(member)' inside a non-mutating method"
        case .cannotMutateTemporary(let method):
            return "compile error: cannot call mutating method '\(method)' on a temporary value"
        case .voidVariable(let name):
            return "compile error: variable '\(name)' cannot have type 'Void'"
        case .recursiveValueType(let name):
            return "compile error: recursive value type '\(name)' has infinite size (use a union to introduce indirection)"
        case .cannotRedefineBuiltInTypespec(let name):
            return "compile error: cannot redefine built-in typespec '\(name)'"
        case .circularTypespec(let name):
            return "compile error: circular typespec definition involving '\(name)'"
        case .undefinedTypespec(let name):
            return "compile error: undefined typespec '\(name)'"
        case .expectedTypespec(let name):
            return "compile error: '\(name)' is a concrete type, not a typespec"
        case .typespecUsedAsConcreteType(let name):
            return "compile error: typespec '\(name)' cannot be used as a concrete value type; use it as a generic constraint"
        case .cannotExtendSealedType(let type):
            return "compile error: cannot extend sealed type '\(type)'"
        case .cannotImplementSealedTypespec(let typespec, let type):
            return "compile error: type '\(type)' is not permitted to implement sealed typespec '\(typespec)'"
        case .cannotImplementUnionTypespec(let typespec):
            return "compile error: type cannot directly implement union typespec '\(typespec)'; implement one of its member typespecs instead"
        case .duplicateConformance(let type, let typespec):
            return "compile error: type '\(type)' has duplicate conformance to '\(typespec)'"
        case .conflictingConformance(let type, let typespec, let reason):
            return "compile error: conflicting conformance of '\(type)' to '\(typespec)': \(reason)"
        case .conformanceViolation(let type, let typespec, let reason):
            return "compile error: type '\(type)' does not satisfy typespec '\(typespec)': \(reason)"
        case .constraintNotSatisfied(let type, let constraint, let param):
            return "compile error: type '\(type)' does not satisfy constraint '\(constraint)' for type parameter '\(param)'"
        case .duplicateTypeParameter(let name):
            return "compile error: duplicate type parameter '\(name)'"
        case .genericArgumentCountMismatch(let name, let expected, let actual):
            return "compile error: generic argument count mismatch for '\(name)': expected \(expected), found \(actual)"
        case .cannotInferTypeArgument(let param, let target):
            return "compile error: cannot infer type argument for parameter '\(param)' of '\(target)'"
        case .selfTypeOutsideTypeContext:
            return "compile error: 'Self' can only be used inside a typespec, object, union, extend, or implements declaration"
        case .undefinedAssociatedType(let type, let member):
            return "compile error: type '\(type)' has no associated type '\(member)'"
        case .cannotRedefineBuiltInOperator(let type, let op):
            return "compile error: cannot redefine built-in operator '\(op)' on built-in type '\(type)'"
        case .invalidOperatorDeclaration(let msg):
            return "compile error: invalid operator declaration: \(msg)"
        case .anonymousBehavioralConstraintNotAllowed:
            return "compile error: anonymous 'object { ... }' behavioral constraint is not allowed inline; declare a named 'typespec' instead"
        case .genericRecursionLimitExceeded(let name):
            return "compile error: generic instantiation recursion limit exceeded for '\(name)'"
        case .comptimeArgumentRequired(let param, let target):
            return "compile error: compile-time parameter '\(param)' of '\(target)' cannot be inferred and must be supplied explicitly (e.g. '\(target)<...>(...)')"
        case .invalidComptimeArgument(let param, let expected, let actual):
            return "compile error: invalid argument for generic parameter '\(param)': expected \(expected), found '\(actual)'"
        case .invalidComptimeParameter(let name, let reason):
            return "compile error: invalid compile-time parameter '\(name)': \(reason)"
        case .invalidMatchTarget(let type):
            return "compile error: cannot match on value of non-union type '\(type)'"
        case .invalidMatchVariant(let union, let variant):
            return "compile error: union '\(union)' has no variant '\(variant)'"
        case .matchVariantArityMismatch(let variant, let expected, let actual):
            return "compile error: pattern for variant '\(variant)' expects \(expected) field(s), found \(actual)"
        case .nonExhaustiveMatch(let union, let missing):
            return "compile error: match on '\(union)' is not exhaustive; missing variant(s): \(missing.joined(separator: ", "))"
        case .unreachableMatchArm(let pattern):
            return "compile error: unreachable match branch '\(pattern)'"
        case .ambiguousVariant(let variant, let unions):
            return "compile error: variant '\(variant)' is ambiguous across unions: \(unions.joined(separator: ", "))"
        case .duplicateVariant(let union, let variant):
            return "compile error: duplicate variant '\(variant)' in union '\(union)'"
        case .missingVariantField(let union, let variant, let field):
            return "compile error: missing field '\(field)' for variant '\(union).\(variant)'"
        case .unknownVariantField(let union, let variant, let field):
            return "compile error: unknown field '\(field)' for variant '\(union).\(variant)'"
        case .sideEffectNotPermitted(let operation, let required, let allowed):
            return "compile error: side effect '\(required)' in \(operation) is not permitted by '@sideEffects(\(allowed))'"
        case .pureViolation(let reason):
            return "compile error: @pure violation: \(reason)"
        case .methodExceedsObjectEffects(let object, let member, let memberEffects, let objectEffects):
            return "compile error: '\(object).\(member)' declares '@sideEffects(\(memberEffects))', exceeding object's '@sideEffects(\(objectEffects))'"
        case .comptimeError(let msg):
            return "compile error: \(msg)"
        case .comptimeLimitExceeded(let msg):
            return "compile error: compile-time execution limit exceeded: \(msg)"
        case .comptimeUnsupportedOperation(let msg):
            return "compile error: unsupported compile-time operation: \(msg)"
        case .comptimeOnlyTypeUsedAtRuntime(let msg):
            return "compile error: \(msg)"
        case .invalidAnnotation(let msg):
            return "compile error: invalid annotation: \(msg)"
        case .moduleNotFound(let name):
            return "compile error: module '\(name)' not found"
        case .circularImport(let cycle):
            return "compile error: circular import detected: \(cycle.joined(separator: " -> "))"
        case .invalidImport(let msg):
            return "compile error: invalid import: \(msg)"
        case .invalidArrayLiteral(let msg):
            return "compile error: \(msg)"
        case .invalidSubscript(let msg):
            return "compile error: \(msg)"
        case .pointerError(let code, let message):
            return "compile error [\(code.rawValue)]: \(message)"
        }
    }
}

// MARK: - Type Checker Symbol Tables

public struct OperatorKey: Equatable, Hashable, Sendable {
    public let op: LilaOperatorSymbol
    public let arity: Int

    public init(op: LilaOperatorSymbol, arity: Int) {
        self.op = op
        self.arity = arity
    }
}

public struct CheckedVarBinding: Equatable, Sendable {
    public let type: LilaType
    public let isMutable: Bool
    public let localOrigin: LilaTypeChecker.AccessPath?

    public init(type: LilaType, isMutable: Bool, localOrigin: LilaTypeChecker.AccessPath? = nil) {
        self.type = type
        self.isMutable = isMutable
        self.localOrigin = localOrigin
    }
}

public struct CheckedFunctionSig: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let isComptime: Bool
    public let canonicalName: String
    public let typeParams: [LilaTypeParam]
    public let params: [LilaParam]
    public let returnType: LilaType
    public let rawBody: [LilaStmt]?
    public let comptimeBody: [LilaStmt]?
    public let definingScopeDepth: Int

    public init(
        annotations: LilaAnnotations = .empty,
        isComptime: Bool = false,
        canonicalName: String,
        typeParams: [LilaTypeParam] = [],
        params: [LilaParam],
        returnType: LilaType,
        rawBody: [LilaStmt]? = nil,
        comptimeBody: [LilaStmt]? = nil,
        definingScopeDepth: Int = 0
    ) {
        self.annotations = annotations
        self.isComptime = isComptime
        self.canonicalName = canonicalName
        self.typeParams = typeParams
        self.params = params
        self.returnType = returnType
        self.rawBody = rawBody
        self.comptimeBody = comptimeBody
        self.definingScopeDepth = definingScopeDepth
    }
}

public struct CheckedStructDef: Equatable, Sendable {
    public let name: String
    public let isSealed: Bool
    public let typeParams: [LilaTypeParam]
    public let conformances: [LilaTypespecRef]
    public let fields: [LilaStructField]
    public let deinitBody: [LilaStmt]?
    public let definingScopeDepth: Int

    public init(
        name: String,
        isSealed: Bool = false,
        typeParams: [LilaTypeParam] = [],
        conformances: [LilaTypespecRef] = [],
        fields: [LilaStructField],
        deinitBody: [LilaStmt]? = nil,
        definingScopeDepth: Int = 0
    ) {
        self.name = name
        self.isSealed = isSealed
        self.typeParams = typeParams
        self.conformances = conformances
        self.fields = fields
        self.deinitBody = deinitBody
        self.definingScopeDepth = definingScopeDepth
    }
}

public struct CheckedUnionDef: Equatable, Sendable {
    public let name: String
    public let isSealed: Bool
    public let typeParams: [LilaTypeParam]
    public let conformances: [LilaTypespecRef]
    public let variants: [LilaUnionVariant]
    public let definingScopeDepth: Int

    public init(
        name: String,
        isSealed: Bool = false,
        typeParams: [LilaTypeParam] = [],
        conformances: [LilaTypespecRef] = [],
        variants: [LilaUnionVariant],
        definingScopeDepth: Int = 0
    ) {
        self.name = name
        self.isSealed = isSealed
        self.typeParams = typeParams
        self.conformances = conformances
        self.variants = variants
        self.definingScopeDepth = definingScopeDepth
    }
}

public struct CheckedObjectDef: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let name: String
    public let isSealed: Bool
    public let typeParams: [LilaTypeParam]
    public let conformances: [LilaTypespecRef]
    public let associatedTypes: [String: LilaType]
    public let fields: [LilaObjectField]
    public let initializer: LilaObjectInit?
    public let methods: [String: LilaObjectMethod]
    public let operators: [OperatorKey: LilaOperatorDecl]
    public let rawMethods: [LilaObjectMethod]
    public let rawOperators: [LilaOperatorDecl]
    public let definingScopeDepth: Int

    public init(
        annotations: LilaAnnotations = .empty,
        name: String,
        isSealed: Bool = false,
        typeParams: [LilaTypeParam] = [],
        conformances: [LilaTypespecRef] = [],
        associatedTypes: [String: LilaType] = [:],
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        methods: [String: LilaObjectMethod],
        operators: [OperatorKey: LilaOperatorDecl] = [:],
        rawMethods: [LilaObjectMethod] = [],
        rawOperators: [LilaOperatorDecl] = [],
        definingScopeDepth: Int = 0
    ) {
        self.annotations = annotations
        self.name = name
        self.isSealed = isSealed
        self.typeParams = typeParams
        self.conformances = conformances
        self.associatedTypes = associatedTypes
        self.fields = fields
        self.initializer = initializer
        self.methods = methods
        self.operators = operators
        self.rawMethods = rawMethods
        self.rawOperators = rawOperators
        self.definingScopeDepth = definingScopeDepth
    }
}

public struct CheckedNewtypeDef: Equatable, Sendable {
    public let name: String
    public let isSealed: Bool
    public let immediateUnderlying: LilaType
    public let baseRuntimeType: LilaType
    public let conformances: [LilaTypespecRef]

    public init(
        name: String,
        isSealed: Bool = false,
        immediateUnderlying: LilaType,
        baseRuntimeType: LilaType,
        conformances: [LilaTypespecRef] = []
    ) {
        self.name = name
        self.isSealed = isSealed
        self.immediateUnderlying = immediateUnderlying
        self.baseRuntimeType = baseRuntimeType
        self.conformances = conformances
    }
}

public struct CheckedTypespecDef: Equatable, Sendable {
    public let name: String
    public let isBuiltIn: Bool
    public let isSealed: Bool
    public let typeParams: [LilaTypeParam]
    public let permittedTypes: Set<String>?
    public let body: LilaTypespecExpr?

    public init(
        name: String,
        isBuiltIn: Bool = false,
        isSealed: Bool = false,
        typeParams: [LilaTypeParam] = [],
        permittedTypes: Set<String>? = nil,
        body: LilaTypespecExpr? = nil
    ) {
        self.name = name
        self.isBuiltIn = isBuiltIn
        self.isSealed = isSealed
        self.typeParams = typeParams
        self.permittedTypes = permittedTypes
        self.body = body
    }
}

public struct CheckedExtensionDef: Equatable, Sendable {
    public let id: Int
    public let typeParams: [LilaTypeParam]
    public let targetType: LilaType
    public let conformances: [LilaTypespecRef]
    public let associatedTypes: [String: LilaType]
    public let methods: [String: LilaObjectMethod]
    public let operators: [OperatorKey: LilaOperatorDecl]
    public let rawMethods: [LilaObjectMethod]
    public let rawOperators: [LilaOperatorDecl]
    public let definingScopeDepth: Int
}

/// A resolved generic alias: `alias PairOf<T> = Pair<T, T>`. The target is already resolved
/// and refers to the alias parameters as `.custom(name)`.
public struct CheckedGenericAlias: Equatable, Sendable {
    public let name: String
    public let typeParams: [LilaTypeParam]
    public let target: LilaType
}

extension LilaTypeParam {
    /// Marker used in `activeTypeParams` for compile-time parameters; its single type argument
    /// is the declared type of the parameter.
    static let comptimeMarker = "#comptime"

    /// Entry stored in `CheckContext.activeTypeParams` for this parameter.
    var activeEntry: LilaTypespecExpr? {
        if let t = comptimeType { return .named(name: Self.comptimeMarker, typeArgs: [t]) }
        return constraint
    }
}

public struct LilaTypeScope: Equatable, Sendable {
    public var variables: [String: CheckedVarBinding] = [:]
    public var functions: [String: CheckedFunctionSig] = [:]
    public var functionAliases: [String: CheckedFunctionSig] = [:]
    public var structs: [String: CheckedStructDef] = [:]
    public var unions: [String: CheckedUnionDef] = [:]
    public var objects: [String: CheckedObjectDef] = [:]
    public var newtypes: [String: CheckedNewtypeDef] = [:]
    public var typeAliases: [String: LilaType] = [:]
    public var typespecs: [String: CheckedTypespecDef] = [:]
    public var typespecAliases: [String: String] = [:]
    public var genericAliases: [String: CheckedGenericAlias] = [:]
    public var extensions: [CheckedExtensionDef] = []
    public var extensionsByBase: [String: [CheckedExtensionDef]] = [:]

    public init() {}

    mutating func addExtension(_ ext: CheckedExtensionDef) {
        extensions.append(ext)
        let baseKey = LilaTypeChecker.baseTypeName(of: ext.targetType) ?? ""
        extensionsByBase[baseKey, default: []].append(ext)
    }

    func hasDeclarationNamed(_ name: String) -> Bool {
        functions[name] != nil ||
        functionAliases[name] != nil ||
        structs[name] != nil ||
        unions[name] != nil ||
        objects[name] != nil ||
        newtypes[name] != nil ||
        typeAliases[name] != nil ||
        typespecs[name] != nil ||
        typespecAliases[name] != nil ||
        genericAliases[name] != nil
    }
}

/// Persistent type-checking environment supporting nested lexical scopes,
/// built-in sealed typespecs, monomorphized instantiations, and REPL state.
public struct LilaTypeEnv: Equatable, Sendable {
    public static let builtInTypespecs: [String: CheckedTypespecDef] = [
        "SignedInt": CheckedTypespecDef(
            name: "SignedInt",
            isBuiltIn: true,
            isSealed: true,
            typeParams: [],
            permittedTypes: ["Int16", "Int32", "Int64"],
            body: nil
        ),
        "UnsignedInt": CheckedTypespecDef(
            name: "UnsignedInt",
            isBuiltIn: true,
            isSealed: true,
            typeParams: [],
            permittedTypes: ["UInt16", "UInt32", "UInt64"],
            body: nil
        ),
        "Integer": CheckedTypespecDef(
            name: "Integer",
            isBuiltIn: true,
            isSealed: true,
            typeParams: [],
            permittedTypes: nil,
            body: .union(.named(name: "SignedInt", typeArgs: []), .named(name: "UnsignedInt", typeArgs: []))
        ),
        "FloatingPoint": CheckedTypespecDef(
            name: "FloatingPoint",
            isBuiltIn: true,
            isSealed: true,
            typeParams: [],
            permittedTypes: ["Float32", "Float64"],
            body: nil
        ),
        "Number": CheckedTypespecDef(
            name: "Number",
            isBuiltIn: true,
            isSealed: true,
            typeParams: [],
            permittedTypes: nil,
            body: .union(.named(name: "Integer", typeArgs: []), .named(name: "FloatingPoint", typeArgs: []))
        ),
    ]

    public var scopes: [LilaTypeScope]
    public var nextUniqueID: Int
    public var instantiatedStructs: [String: CheckedStructDef] = [:]
    public var instantiatedUnions: [String: CheckedUnionDef] = [:]
    public var instantiatedObjects: [String: CheckedObjectDef] = [:]
    public var instantiatedFunctions: [String: CheckedFunctionSig] = [:]
    public var instantiatedExtMethods: Set<String> = []
    public var instantiatedExtOperators: Set<String> = []
    /// Functions referenced by compile-time function arguments, keyed by canonical name, so that
    /// monomorphization can find them even after scopes have been truncated.
    public var comptimeFunctions: [String: CheckedFunctionSig] = [:]
    public var loadedModules: Set<String> = []
    public var isImplicitReflectionArray: Bool = false

    public init() {
        self.scopes = [LilaTypeScope()]
        self.nextUniqueID = 1
    }

    mutating func pushScope() {
        scopes.append(LilaTypeScope())
    }

    mutating func popScope() {
        if scopes.count > 1 {
            scopes.removeLast()
        }
    }

    mutating func freshCanonicalName(for name: String) -> String {
        let id = nextUniqueID
        nextUniqueID += 1
        return "\(name)#\(id)"
    }

    mutating func freshExtensionID() -> Int {
        let id = nextUniqueID
        nextUniqueID += 1
        return id
    }

    var currentDepth: Int {
        scopes.count - 1
    }

    func lookupVariable(_ name: String) -> CheckedVarBinding? {
        for scope in scopes.reversed() {
            if let v = scope.variables[name] { return v }
        }
        return nil
    }

    func lookupVariableWithDepth(_ name: String) -> (binding: CheckedVarBinding, depth: Int)? {
        for idx in stride(from: scopes.count - 1, through: 0, by: -1) {
            if let v = scopes[idx].variables[name] {
                return (v, idx)
            }
        }
        return nil
    }

    func lookupFunctionOrAlias(_ name: String) -> CheckedFunctionSig? {
        for scope in scopes.reversed() {
            if let fn = scope.functions[name] { return fn }
            if let alias = scope.functionAliases[name] { return alias }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        return nil
    }

    func lookupGenericAlias(_ name: String) -> CheckedGenericAlias? {
        for scope in scopes.reversed() {
            if let ga = scope.genericAliases[name] { return ga }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        return nil
    }

    /// Finds a function by canonical name (or source name at its declaration).
    func lookupFunctionByCanonical(_ name: String) -> CheckedFunctionSig? {
        if let f = instantiatedFunctions[name] { return f }
        if let f = comptimeFunctions[name] { return f }
        for scope in scopes.reversed() {
            if let f = scope.functions[name] { return f }
            if let f = scope.functionAliases[name] { return f }
        }
        for scope in scopes.reversed() {
            if let f = scope.functions.values.first(where: { $0.canonicalName == name }) { return f }
        }
        return nil
    }

    /// Looks up a function that a bare name refers to in generic-argument position
    /// (nil when the name denotes a type, typespec, or nothing).
    func lookupFunctionForConstant(_ name: String) -> CheckedFunctionSig? {
        for scope in scopes.reversed() {
            if let fn = scope.functions[name] { return fn }
            if let fn = scope.functionAliases[name] { return fn }
            if scope.hasDeclarationNamed(name) || scope.variables[name] != nil { return nil }
        }
        return nil
    }

    /// Resolves one generic argument: a type, a compile-time constant, or a bare function name.
    func resolveGenericArg(
        _ type: LilaType,
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        allowImplicitArray: Bool = false
    ) throws -> LilaType {
        if case .custom(let name) = type, activeTypeParams[name] == nil,
           let fn = lookupFunctionForConstant(name) {
            guard fn.typeParams.isEmpty else {
                throw LilaCompileError.invalidComptimeArgument(
                    param: name,
                    expected: "a non-generic function",
                    actual: "generic function '\(name)'"
                )
            }
            return .constant(.function(fn.canonicalName))
        }
        return try resolveType(type, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray)
    }

    /// Substitutes `args` for the alias parameters and returns the aliased type.
    static func expandGenericAlias(_ alias: CheckedGenericAlias, args: [LilaType]) throws -> LilaType {
        guard args.count == alias.typeParams.count else {
            throw LilaCompileError.genericArgumentCountMismatch(name: alias.name, expected: alias.typeParams.count, actual: args.count)
        }
        var map: [String: LilaType] = [:]
        for (i, tp) in alias.typeParams.enumerated() {
            switch tp.kind {
            case .type:
                if case .constant = args[i] {
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: "a type", actual: args[i].descriptionName)
                }
            case .comptimeValue(let declared):
                switch args[i] {
                case .constant(.int(let v)):
                    guard LilaTypeChecker.integerConstant(v, fitsIn: declared) else {
                        throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: "a compile-time \(declared.descriptionName) value", actual: args[i].descriptionName)
                    }
                case .constant(.bool):
                    guard declared == .bool else {
                        throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: "a compile-time \(declared.descriptionName) value", actual: args[i].descriptionName)
                    }
                case .constant(.string):
                    guard declared == .string else {
                        throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: "a compile-time \(declared.descriptionName) value", actual: args[i].descriptionName)
                    }
                case .custom: break
                default:
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: "a compile-time \(declared.descriptionName) value", actual: args[i].descriptionName)
                }
            case .comptimeFunction(let declared):
                switch args[i] {
                case .constant(.function), .custom: break
                default:
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: "a function of type \(declared.descriptionName)", actual: args[i].descriptionName)
                }
            }
            map[tp.name] = args[i]
        }
        return LilaTypeChecker.substituteTypeRaw(alias.target, map: map, selfType: nil)
    }

    func lookupStruct(_ name: String) -> CheckedStructDef? {
        if let mono = instantiatedStructs[name] { return mono }
        for scope in scopes.reversed() {
            if let s = scope.structs[name] { return s }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        return nil
    }

    func lookupUnion(_ name: String) -> CheckedUnionDef? {
        if let mono = instantiatedUnions[name] { return mono }
        for scope in scopes.reversed() {
            if let u = scope.unions[name] { return u }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        return nil
    }

    func lookupVariants(named variantName: String) -> [(union: CheckedUnionDef, variant: LilaUnionVariant)] {
        var results: [(union: CheckedUnionDef, variant: LilaUnionVariant)] = []
        var shadowed = Set<String>()
        for scope in scopes.reversed() {
            for uName in scope.unions.keys.sorted() where !shadowed.contains(uName) {
                if let uDef = scope.unions[uName],
                   let v = uDef.variants.first(where: { $0.name == variantName }) {
                    results.append((uDef, v))
                }
            }
            for k in scope.unions.keys { shadowed.insert(k) }
            for k in scope.structs.keys { shadowed.insert(k) }
            for k in scope.objects.keys { shadowed.insert(k) }
            for k in scope.newtypes.keys { shadowed.insert(k) }
            for k in scope.typeAliases.keys { shadowed.insert(k) }
            for k in scope.typespecs.keys { shadowed.insert(k) }
            for k in scope.typespecAliases.keys { shadowed.insert(k) }
            for k in scope.genericAliases.keys { shadowed.insert(k) }
            for k in scope.functions.keys { shadowed.insert(k) }
            for k in scope.functionAliases.keys { shadowed.insert(k) }
        }
        return results
    }

    func lookupObject(_ name: String) -> CheckedObjectDef? {
        if let mono = instantiatedObjects[name] { return mono }
        for scope in scopes.reversed() {
            if let o = scope.objects[name] { return o }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        return nil
    }

    func lookupNewtype(_ name: String) -> CheckedNewtypeDef? {
        for scope in scopes.reversed() {
            if let n = scope.newtypes[name] { return n }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        return nil
    }

    func lookupTypeAlias(_ name: String) -> LilaType? {
        for scope in scopes.reversed() {
            if let t = scope.typeAliases[name] { return t }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        return nil
    }

    func lookupTypespec(_ name: String) -> CheckedTypespecDef? {
        for scope in scopes.reversed() {
            if let resolvedName = scope.typespecAliases[name] {
                return lookupTypespec(resolvedName)
            }
            if let ts = scope.typespecs[name] { return ts }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        return Self.builtInTypespecs[name]
    }

    func resolveTypespecName(_ name: String) -> String? {
        for scope in scopes.reversed() {
            if let resolvedName = scope.typespecAliases[name] {
                return resolvedName
            }
            if scope.typespecs[name] != nil {
                return name
            }
            if scope.hasDeclarationNamed(name) { return nil }
        }
        if Self.builtInTypespecs[name] != nil {
            return name
        }
        return nil
    }

    func allExtensions() -> [CheckedExtensionDef] {
        scopes.flatMap(\.extensions)
    }

    func extensions(forBase baseName: String) -> [CheckedExtensionDef] {
        var result: [CheckedExtensionDef] = []
        for scope in scopes {
            if let list = scope.extensionsByBase[baseName] {
                result.append(contentsOf: list)
            }
        }
        return result
    }

    func hasFunctionInAnyOuterScope(_ name: String) -> Bool {
        guard scopes.count > 1 else { return false }
        for scope in scopes.dropLast().reversed() {
            if scope.functions[name] != nil || scope.functionAliases[name] != nil {
                return true
            }
        }
        return false
    }

    /// Resolves type aliases to their canonical nominal type, rejecting typespecs used as value types.
    func resolveType(
        _ type: LilaType,
        activeTypeParams: [String: LilaTypespecExpr?] = [:],
        allowImplicitArray: Bool = false
    ) throws -> LilaType {
        switch type {
        case .int16, .int32, .int64, .uint16, .uint32, .uint64, .float32, .float64, .string, .bool, .void, .selfType:
            return type
        case .constant:
            return type
        case .buffer(let elem):
            return .buffer(try resolveType(elem, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray))
        case .pointer(let kind, let pointee):
            return .pointer(kind, try resolveType(pointee, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray))
        case .custom(let name):
            if name == "Array" && isImplicitReflectionArray && !allowImplicitArray {
                throw LilaCompileError.undefinedType(name)
            }
            if activeTypeParams.keys.contains(name) {
                return .custom(name)
            }
            for scope in scopes.reversed() {
                if let ga = scope.genericAliases[name] {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: ga.typeParams.count, actual: 0)
                }
                if let resolvedAlias = scope.typeAliases[name] {
                    return resolvedAlias
                }
                if scope.typespecs[name] != nil || scope.typespecAliases[name] != nil {
                    throw LilaCompileError.typespecUsedAsConcreteType(name)
                }
                if scope.newtypes[name] != nil {
                    return .custom(name)
                }
                if let st = scope.structs[name] {
                    if !st.typeParams.isEmpty {
                        throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: st.typeParams.count, actual: 0)
                    }
                    return .custom(name)
                }
                if let obj = scope.objects[name] {
                    if !obj.typeParams.isEmpty {
                        throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: obj.typeParams.count, actual: 0)
                    }
                    return .custom(name)
                }
                if let u = scope.unions[name] {
                    if !u.typeParams.isEmpty {
                        throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: u.typeParams.count, actual: 0)
                    }
                    return .custom(name)
                }
                if scope.functions[name] != nil || scope.functionAliases[name] != nil || scope.variables[name] != nil {
                    throw LilaCompileError.undefinedType(name)
                }
            }
            if Self.builtInTypespecs[name] != nil {
                throw LilaCompileError.typespecUsedAsConcreteType(name)
            }
            throw LilaCompileError.undefinedType(name)
        case .generic(let name, let args):
            if name == "Array" && isImplicitReflectionArray && !allowImplicitArray {
                throw LilaCompileError.undefinedType(name)
            }
            let resolvedArgs = try args.map {
                try resolveGenericArg($0, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray)
            }
            if name == "__Buffer" {
                guard resolvedArgs.count == 1 else {
                    throw LilaCompileError.genericArgumentCountMismatch(name: "__Buffer", expected: 1, actual: resolvedArgs.count)
                }
                if resolvedArgs[0] == .void {
                    throw LilaCompileError.voidVariable("__Buffer element")
                }
                return .buffer(resolvedArgs[0])
            }
            for scope in scopes.reversed() {
                if let ga = scope.genericAliases[name] {
                    return try Self.expandGenericAlias(ga, args: resolvedArgs)
                }
                if scope.typespecs[name] != nil || scope.typespecAliases[name] != nil {
                    throw LilaCompileError.typespecUsedAsConcreteType(name)
                }
                if scope.structs[name] != nil || scope.objects[name] != nil || scope.unions[name] != nil {
                    return .generic(name: name, args: resolvedArgs)
                }
                if scope.typeAliases[name] != nil || scope.newtypes[name] != nil {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: args.count)
                }
                if scope.hasDeclarationNamed(name) {
                    throw LilaCompileError.undefinedType(name)
                }
            }
            if Self.builtInTypespecs[name] != nil {
                throw LilaCompileError.typespecUsedAsConcreteType(name)
            }
            throw LilaCompileError.undefinedType(name)
        case .associated(let base, let member):
            return .associated(
                base: try resolveType(base, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray),
                member: member
            )
        case .function(let params, let returnType, let effects, let isPure):
            return .function(
                params: try params.map { try resolveType($0, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray) },
                returnType: try resolveType(returnType, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray),
                effects: effects,
                isPure: isPure
            )
        case .reflectDescriptor:
            return type
        }
    }

    /// Erases a resolved nominal type (newtypes and monomorphized generic instances) down to its runtime representation.
    func eraseToRuntimeType(_ type: LilaType) -> LilaType {
        switch type {
        case .custom(let name):
            if let nt = lookupNewtype(name) {
                return eraseToRuntimeType(nt.baseRuntimeType)
            }
            return type
        case .generic:
            return .custom(LilaTypeChecker.mangleType(type))
        case .buffer(let elem):
            return .buffer(eraseToRuntimeType(elem))
        case .pointer(let kind, let pointee):
            return .pointer(kind, eraseToRuntimeType(pointee))
        default:
            return type
        }
    }

    /// Returns `true` if `candidate` is a newtype whose underlying chain contains `ancestor`.
    func isNewtypeDescendant(_ candidate: LilaType, of ancestor: LilaType) -> Bool {
        var current = candidate
        var visited = Set<String>()
        while case .custom(let name) = current, let nt = lookupNewtype(name) {
            if visited.contains(name) { break }
            visited.insert(name)
            if nt.immediateUnderlying == ancestor {
                return true
            }
            current = nt.immediateUnderlying
        }
        return false
    }
}

// MARK: - Type Checker & Lowerer

public enum LilaTypeChecker {
    private enum VisitingKind {
        case newtype
        case alias
        case typespec
    }

    private enum ResolvedScopeSymbol {
        case type(LilaType)
        case typespec(String)
        case localRawFunction(name: String)
        case existingFunction(CheckedFunctionSig)
    }

    private struct RawTypespecDecl {
        let name: String
        let isSealed: Bool
        let typeParams: [LilaTypeParam]
        let permittedTypes: [String]?
        let body: LilaTypespecExpr?
    }

    private struct RawStructDecl {
        let isSealed: Bool
        let typeParams: [LilaTypeParam]
        let conformances: [LilaTypespecRef]
        let fields: [LilaStructField]
        let deinitBody: [LilaStmt]?
    }

    private struct RawUnionDecl {
        let isSealed: Bool
        let typeParams: [LilaTypeParam]
        let conformances: [LilaTypespecRef]
        let variants: [LilaUnionVariant]
    }

    private struct RawObjectDecl {
        let annotations: LilaAnnotations
        let isSealed: Bool
        let typeParams: [LilaTypeParam]
        let conformances: [LilaTypespecRef]
        let associatedTypes: [LilaAssociatedTypeBinding]
        let fields: [LilaObjectField]
        let initializer: LilaObjectInit?
        let methods: [LilaObjectMethod]
        let operators: [LilaOperatorDecl]
    }

    private struct RawNewtypeDecl {
        let isSealed: Bool
        let underlyingType: LilaType
        let conformances: [LilaTypespecRef]
    }

    private struct RawFuncDecl {
        let annotations: LilaAnnotations
        let isComptime: Bool
        let typeParams: [LilaTypeParam]
        let params: [LilaParam]
        let returnType: LilaType
        let body: [LilaStmt]
    }

    private struct RawExtendDecl {
        let typeParams: [LilaTypeParam]
        let targetType: LilaType
        let conformances: [LilaTypespecRef]
        let associatedTypes: [LilaAssociatedTypeBinding]
        let methods: [LilaObjectMethod]
        let operators: [LilaOperatorDecl]
    }

    private struct RawScopeDecls {
        var typespecs: [String: RawTypespecDecl] = [:]
        var structs: [String: RawStructDecl] = [:]
        var unions: [String: RawUnionDecl] = [:]
        var objects: [String: RawObjectDecl] = [:]
        var funcs: [String: RawFuncDecl] = [:]
        var newtypes: [String: RawNewtypeDecl] = [:]
        var aliases: [String: String] = [:]
        var aliasTypes: [String: LilaType] = [:]
        var genericAliases: [String: (typeParams: [LilaTypeParam], target: LilaType)] = [:]
        var genericAliasOrder: [String] = []
        var extends: [RawExtendDecl] = []
        var varNames: Set<String> = []
        var typespecOrder: [String] = []
        var newtypeOrder: [String] = []
        var aliasOrder: [String] = []
        var aliasTypeOrder: [String] = []
        var structOrder: [String] = []
        var unionOrder: [String] = []
        var objectOrder: [String] = []
        var funcOrder: [String] = []

        func hasLocalDeclaration(_ name: String) -> Bool {
            typespecs[name] != nil || structs[name] != nil || unions[name] != nil || objects[name] != nil ||
            funcs[name] != nil || newtypes[name] != nil || aliases[name] != nil ||
            aliasTypes[name] != nil || genericAliases[name] != nil || varNames.contains(name)
        }
    }

    final class CapabilitiesCache: @unchecked Sendable {
        struct Key: Hashable {
            let type: LilaType
            let bound: LilaTypespecExpr?
        }

        private var entries: [Key: TypeCapabilities] = [:]

        func get(_ key: Key) -> TypeCapabilities? { entries[key] }
        func set(_ value: TypeCapabilities, for key: Key) { entries[key] = value }
        func clear() { entries.removeAll(keepingCapacity: true) }
    }

    struct SavedContextState {
        let currentReturnType: LilaType?
        let currentObjectType: String?
        let currentSelfType: LilaType?
        let selfMode: LilaSelfMode?
        let loopDepth: Int
        let activeTypeParams: [String: LilaTypespecExpr?]
        let currentAssociatedTypes: [String: LilaType]
        let isInExternalExtension: Bool
        let currentAllowedEffects: LilaEffectSet
        let currentIsPure: Bool
        let currentParamNames: Set<String>
        let currentParamScopeDepth: Int?
        let isInComptimeContext: Bool
        let allowImplicitReflectionArray: Bool
        let movedVariables: Set<VarKey>
        let activeLoopMovedCheck: (bodyScopeDepth: Int, baseline: Set<VarKey>)?
    }

    struct CheckContext {
        var env: LilaTypeEnv
        var currentReturnType: LilaType? = nil
        var currentObjectType: String? = nil
        var currentSelfType: LilaType? = nil
        var selfMode: LilaSelfMode? = nil
        var loopDepth: Int = 0
        var activeTypeParams: [String: LilaTypespecExpr?] = [:]
        var currentAssociatedTypes: [String: LilaType] = [:]
        var isInExternalExtension: Bool = false
        var currentAllowedEffects: LilaEffectSet = .all
        var currentIsPure: Bool = false
        var currentParamNames: Set<String> = []
        var currentParamScopeDepth: Int? = nil
        var isInComptimeContext: Bool = false
        var allowImplicitReflectionArray: Bool = false
        var movedVariables: Set<VarKey> = []
        var activeLoopMovedCheck: (bodyScopeDepth: Int, baseline: Set<VarKey>)? = nil
        var emittedMonoDeclsByDepth: [Int: [LilaStmt]] = [:]
        var activeMonoKeys: [String] = []
        /// While true, function constants that cannot be resolved yet (functions are declared
        /// later in the same pass) postpone instantiation instead of failing.
        var deferFunctionConstants: Bool = false
        var didDeferInstantiation: Bool = false
        var capabilitiesCache = CapabilitiesCache()

        func saveState() -> SavedContextState {
            SavedContextState(
                currentReturnType: currentReturnType,
                currentObjectType: currentObjectType,
                currentSelfType: currentSelfType,
                selfMode: selfMode,
                loopDepth: loopDepth,
                activeTypeParams: activeTypeParams,
                currentAssociatedTypes: currentAssociatedTypes,
                isInExternalExtension: isInExternalExtension,
                currentAllowedEffects: currentAllowedEffects,
                currentIsPure: currentIsPure,
                currentParamNames: currentParamNames,
                currentParamScopeDepth: currentParamScopeDepth,
                isInComptimeContext: isInComptimeContext,
                allowImplicitReflectionArray: allowImplicitReflectionArray,
                movedVariables: movedVariables,
                activeLoopMovedCheck: activeLoopMovedCheck
            )
        }

        mutating func restoreState(_ state: SavedContextState) {
            currentReturnType = state.currentReturnType
            currentObjectType = state.currentObjectType
            currentSelfType = state.currentSelfType
            selfMode = state.selfMode
            loopDepth = state.loopDepth
            activeTypeParams = state.activeTypeParams
            currentAssociatedTypes = state.currentAssociatedTypes
            isInExternalExtension = state.isInExternalExtension
            currentAllowedEffects = state.currentAllowedEffects
            currentIsPure = state.currentIsPure
            currentParamNames = state.currentParamNames
            currentParamScopeDepth = state.currentParamScopeDepth
            isInComptimeContext = state.isInComptimeContext
            allowImplicitReflectionArray = state.allowImplicitReflectionArray
            movedVariables = state.movedVariables
            activeLoopMovedCheck = state.activeLoopMovedCheck
        }

        mutating func withSavedState<R>(_ body: (inout CheckContext) throws -> R) rethrows -> R {
            let saved = saveState()
            defer { restoreState(saved) }
            return try body(&self)
        }
    }

    private struct LValueInfo {
        let type: LilaType
        let canAssignLetField: Bool
    }

    // MARK: Public Entry Points

    /// Type-checks and lowers a complete LILA program, validating top-level declarations and `main()`.
    public static func checkProgram(
        _ statements: [LilaStmt],
        stdlibPath: String? = nil
    ) throws -> (statements: [LilaStmt], mainName: String, mainReturnType: LilaType) {
        for stmt in statements {
            switch stmt {
            case .importDecl, .letDecl, .varDecl, .funcDecl, .structDecl, .unionDecl, .objectDecl, .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl, .extendDecl, .comptimeBlock:
                continue
            case .ifElse:
                throw LilaCompileError.invalidTopLevelStatement("if")
            case .matchStmt:
                throw LilaCompileError.invalidTopLevelStatement("match")
            case .whileLoop:
                throw LilaCompileError.invalidTopLevelStatement("while")
            case .forLoop, .forEachLoop:
                throw LilaCompileError.invalidTopLevelStatement("for")
            case .breakStmt:
                throw LilaCompileError.invalidTopLevelStatement("break")
            case .continueStmt:
                throw LilaCompileError.invalidTopLevelStatement("continue")
            case .returnStmt:
                throw LilaCompileError.invalidTopLevelStatement("return")
            case .assignment(let name, _):
                throw LilaCompileError.invalidTopLevelStatement("assignment to '\(name)'")
            case .memberAssignment:
                throw LilaCompileError.invalidTopLevelStatement("member assignment")
            case .subscriptAssignment:
                throw LilaCompileError.invalidTopLevelStatement("subscript assignment")
            case .builtInCall(let name, _):
                throw LilaCompileError.invalidTopLevelStatement("call to '\(name)'")
            case .expr:
                throw LilaCompileError.invalidTopLevelStatement("expression statement")
            }
        }

        var env = LilaTypeEnv()
        let expandedStatements = try LilaModuleLoader.resolveImports(
            in: statements,
            loadedModules: &env.loadedModules,
            stdlibPath: stdlibPath
        )

        var ctx = CheckContext(env: env)
        var lowered = try checkStatementList(expandedStatements, isTopLevelProgram: true, ctx: &ctx)

        guard let mainSig = ctx.env.lookupFunctionOrAlias("main") else {
            throw LilaCompileError.missingEntryPoint("main")
        }
        guard !mainSig.isComptime else {
            throw LilaCompileError.invalidEntryPoint("entry point 'main' cannot be 'comptime'")
        }
        guard mainSig.typeParams.isEmpty else {
            throw LilaCompileError.invalidEntryPoint("entry point 'main' cannot be generic")
        }
        guard mainSig.params.isEmpty else {
            throw LilaCompileError.invalidEntryPoint("entry point 'main' must take no parameters")
        }
        guard mainSig.returnType == .void || mainSig.returnType == .int32 || mainSig.returnType == .int64 else {
            throw LilaCompileError.invalidEntryPoint(
                "entry point 'main' must return 'Void', 'Int32', or 'Int', found '\(mainSig.returnType.descriptionName)'"
            )
        }

        lowered = try LilaComptimeEvaluator.evaluatePass(statements: lowered, typeEnv: ctx.env)
        return (lowered, mainSig.canonicalName, mainSig.returnType)
    }

    /// Type-checks and lowers interactive REPL statements against an existing `LilaTypeEnv`.
    public static func checkInteractive(
        _ statements: [LilaStmt],
        in typeEnv: LilaTypeEnv,
        stdlibPath: String? = nil
    ) throws -> (statements: [LilaStmt], nextTypeEnv: LilaTypeEnv) {
        var nextEnv = typeEnv
        for stmt in statements {
            if case .importDecl(let path) = stmt {
                if path == ["Collections"] || path == ["Collections", "Array"] {
                    nextEnv.isImplicitReflectionArray = false
                }
            }
        }
        let expanded = try LilaModuleLoader.resolveImports(
            in: statements,
            loadedModules: &nextEnv.loadedModules,
            stdlibPath: stdlibPath
        )
        var ctx = CheckContext(env: nextEnv)
        var lowered = try checkStatementList(expanded, isInteractiveRoot: true, ctx: &ctx)
        lowered = try LilaComptimeEvaluator.evaluatePass(statements: lowered, typeEnv: ctx.env)
        return (lowered, ctx.env)
    }

    // MARK: Side-Effect, Purity & Type Assignability Helpers

    static func isTypeAssignable(_ actual: LilaType, to expected: LilaType) -> Bool {
        if actual == expected { return true }
        if case .function(let aParams, let aRet, let aEffects, let aPure) = actual,
           case .function(let eParams, let eRet, let eEffects, let ePure) = expected {
            guard aParams.count == eParams.count else { return false }
            for (ap, ep) in zip(aParams, eParams) {
                if !isTypeAssignable(ep, to: ap) { return false }
            }
            guard isTypeAssignable(aRet, to: eRet) else { return false }
            return aEffects.isSubset(of: eEffects) && (!ePure || aPure)
        }
        return false
    }

    static func containsComptimeOnlyType(_ type: LilaType) -> Bool {
        switch type {
        case .reflectDescriptor:
            return true
        case .buffer(let elem):
            return containsComptimeOnlyType(elem)
        case .pointer(_, let pointee):
            return containsComptimeOnlyType(pointee)
        case .generic(_, let args):
            return args.contains(where: containsComptimeOnlyType)
        case .associated(let base, _):
            return containsComptimeOnlyType(base)
        case .function(let params, let ret, _, _):
            return params.contains(where: containsComptimeOnlyType) || containsComptimeOnlyType(ret)
        default:
            return false
        }
    }

    static func forbidComptimeOnlyTypeAtRuntime(
        _ type: LilaType,
        contextDesc: String,
        allowComptimeOnly: Bool = false
    ) throws {
        if !allowComptimeOnly && containsComptimeOnlyType(type) {
            throw LilaCompileError.comptimeOnlyTypeUsedAtRuntime(
                "compile-time reflection type '\(type.descriptionName)' cannot be used in \(contextDesc)"
            )
        }
    }

    static func validateAnnotations(
        _ annotations: LilaAnnotations,
        context: String,
        isComptime: Bool = false,
        isMutating: Bool = false
    ) throws {
        if isComptime, let se = annotations.sideEffects, se != .none {
            throw LilaCompileError.invalidAnnotation(
                "compile-time function '\(context)' cannot declare '@sideEffects(\(se.description))'"
            )
        }
        if annotations.isPure, let se = annotations.sideEffects, se != .none {
            throw LilaCompileError.invalidAnnotation(
                "\(context) cannot combine '@pure' with '@sideEffects(\(se.description))'"
            )
        }
        if isMutating && annotations.isPure {
            throw LilaCompileError.pureViolation(reason: "mutating method '\(context)' cannot be marked '@pure'")
        }
    }

    static func validateAndResolveObjectMemberEffects(
        annotations: LilaAnnotations,
        objectName: String,
        memberName: String,
        objectDefault: LilaEffectSet,
        objectIsPure: Bool,
        isMutating: Bool = false
    ) throws -> (effects: LilaEffectSet, isPure: Bool) {
        try validateAnnotations(
            annotations,
            context: "\(objectName).\(memberName)",
            isMutating: isMutating || (objectIsPure && isMutating)
        )
        if objectIsPure && isMutating {
            throw LilaCompileError.pureViolation(reason: "mutating method '\(objectName).\(memberName)' is not allowed on '@pure' object")
        }
        if annotations.isPure || objectIsPure {
            if let explicit = annotations.sideEffects, explicit != .none {
                throw LilaCompileError.methodExceedsObjectEffects(
                    object: objectName,
                    member: memberName,
                    memberEffects: explicit.description,
                    objectEffects: objectDefault.description
                )
            }
            return (.none, true)
        }
        if let explicit = annotations.sideEffects {
            guard explicit.isSubset(of: objectDefault) else {
                throw LilaCompileError.methodExceedsObjectEffects(
                    object: objectName,
                    member: memberName,
                    memberEffects: explicit.description,
                    objectEffects: objectDefault.description
                )
            }
            return (explicit, false)
        }
        return (objectDefault, false)
    }

    static func requireEffects(_ required: LilaEffectSet, operation: String, ctx: CheckContext) throws {
        if ctx.isInComptimeContext {
            if required != .none {
                throw LilaCompileError.comptimeUnsupportedOperation(
                    "\(operation) performs '\(required.description)' which is not allowed at compile time"
                )
            }
            return
        }
        if ctx.currentIsPure && required != .none {
            throw LilaCompileError.pureViolation(reason: "cannot perform '\(required.description)' via \(operation)")
        }
        guard required.isSubset(of: ctx.currentAllowedEffects) else {
            throw LilaCompileError.sideEffectNotPermitted(
                operation: operation,
                required: required.description,
                allowed: ctx.currentAllowedEffects.description
            )
        }
    }

    static func requirePureCall(calleeIsPure: Bool, operation: String, ctx: CheckContext) throws {
        if ctx.currentIsPure && !calleeIsPure {
            throw LilaCompileError.pureViolation(reason: "pure function cannot call non-pure \(operation)")
        }
    }

    static func checkVariableAccessEffects(
        name: String,
        depth: Int,
        binding: CheckedVarBinding,
        isWrite: Bool,
        ctx: CheckContext
    ) throws {
        if depth == 0 && binding.isMutable {
            let verb = isWrite ? "modify" : "read"
            if ctx.isInComptimeContext {
                throw LilaCompileError.comptimeUnsupportedOperation(
                    "cannot \(verb) mutable global variable '\(name)' at compile time"
                )
            }
            if ctx.currentReturnType != nil {
                try requireEffects(
                    LilaEffectSet(effects: [.state]),
                    operation: "\(isWrite ? "modifying" : "reading") mutable global variable '\(name)'",
                    ctx: ctx
                )
            }
        }
        if isWrite && ctx.currentIsPure,
           let paramDepth = ctx.currentParamScopeDepth,
           depth == paramDepth,
           ctx.currentParamNames.contains(name) {
            throw LilaCompileError.pureViolation(reason: "pure function cannot modify parameter '\(name)'")
        }
    }

    // MARK: Multi-Pass Scope Resolution

    private static func checkStatementList(
        _ statements: [LilaStmt],
        isTopLevelProgram: Bool = false,
        isInteractiveRoot: Bool = false,
        ctx: inout CheckContext
    ) throws -> [LilaStmt] {
        if !isTopLevelProgram && !isInteractiveRoot {
            let hasDecls = statements.contains { stmt in
                switch stmt {
                case .typespecDecl, .structDecl, .unionDecl, .objectDecl, .funcDecl,
                     .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .extendDecl:
                    return true
                default:
                    return false
                }
            }
            if !hasDecls {
                return try checkExecutableStatementsOnly(statements, ctx: &ctx)
            }
        }
        return try checkStatementListWithDeclarations(
            statements,
            isTopLevelProgram: isTopLevelProgram,
            isInteractiveRoot: isInteractiveRoot,
            ctx: &ctx
        )
    }

    private static func checkExecutableStatementsOnly(
        _ statements: [LilaStmt],
        ctx: inout CheckContext
    ) throws -> [LilaStmt] {
        let scopeIdx = ctx.env.scopes.count - 1
        var loweredStatements: [LilaStmt] = []
        for stmt in statements {
            if let lowered = try checkStatement(stmt, ctx: &ctx) {
                if let pendingMonos = ctx.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx), !pendingMonos.isEmpty {
                    loweredStatements.append(contentsOf: pendingMonos)
                }
                loweredStatements.append(lowered)
            } else if let pendingMonos = ctx.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx), !pendingMonos.isEmpty {
                loweredStatements.append(contentsOf: pendingMonos)
            }
        }
        let remainingMonos = ctx.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx) ?? []
        return loweredStatements + remainingMonos
    }

    private static func checkStatementListWithDeclarations(
        _ statements: [LilaStmt],
        isTopLevelProgram: Bool,
        isInteractiveRoot: Bool,
        ctx: inout CheckContext
    ) throws -> [LilaStmt] {
        // Pass 1: Collect raw declarations in the current scope.
        var raw = RawScopeDecls()
        var declaredSymbols = Set<String>()
        let scopeIdx = ctx.env.scopes.count - 1
        let currentScope = ctx.env.scopes[scopeIdx]

        func registerSymbol(_ name: String) throws {
            if LilaType.builtInTypeNames.contains(name) {
                throw LilaCompileError.cannotRedefineBuiltInType(name)
            }
            if LilaType.builtInTypespecNames.contains(name) {
                throw LilaCompileError.cannotRedefineBuiltInTypespec(name)
            }
            if declaredSymbols.contains(name) || raw.varNames.contains(name) ||
               currentScope.hasDeclarationNamed(name) || currentScope.variables[name] != nil {
                throw LilaCompileError.duplicateDeclaration(name)
            }
            declaredSymbols.insert(name)
        }

        for stmt in statements {
            switch stmt {
            case .typespecDecl(let name, let isSealed, let typeParams, let permittedTypes, let body):
                try registerSymbol(name)
                raw.typespecs[name] = RawTypespecDecl(
                    name: name,
                    isSealed: isSealed,
                    typeParams: typeParams,
                    permittedTypes: permittedTypes,
                    body: body
                )
                raw.typespecOrder.append(name)

            case .structDecl(let name, let isSealed, let typeParams, let conformances, let fields, let deinitBody):
                try registerSymbol(name)
                raw.structs[name] = RawStructDecl(
                    isSealed: isSealed,
                    typeParams: typeParams,
                    conformances: conformances,
                    fields: fields,
                    deinitBody: deinitBody
                )
                raw.structOrder.append(name)

            case .unionDecl(let name, let isSealed, let typeParams, let conformances, let variants):
                try registerSymbol(name)
                raw.unions[name] = RawUnionDecl(
                    isSealed: isSealed,
                    typeParams: typeParams,
                    conformances: conformances,
                    variants: variants
                )
                raw.unionOrder.append(name)

            case .objectDecl(let annotations, let name, let isSealed, let typeParams, let conformances, let assocTypes, let fields, let initializer, let methods, let operators):
                try registerSymbol(name)
                raw.objects[name] = RawObjectDecl(
                    annotations: annotations,
                    isSealed: isSealed,
                    typeParams: typeParams,
                    conformances: conformances,
                    associatedTypes: assocTypes,
                    fields: fields,
                    initializer: initializer,
                    methods: methods,
                    operators: operators
                )
                raw.objectOrder.append(name)

            case .funcDecl(let annotations, let isComptime, let name, let typeParams, let params, let returnType, let body):
                try registerSymbol(name)
                raw.funcs[name] = RawFuncDecl(
                    annotations: annotations,
                    isComptime: isComptime,
                    typeParams: typeParams,
                    params: params,
                    returnType: returnType,
                    body: body
                )
                raw.funcOrder.append(name)

            case .newtypeDecl(let name, let isSealed, let underlyingType, let conformances):
                try registerSymbol(name)
                raw.newtypes[name] = RawNewtypeDecl(isSealed: isSealed, underlyingType: underlyingType, conformances: conformances)
                raw.newtypeOrder.append(name)

            case .aliasDecl(let name, let target):
                try registerSymbol(name)
                raw.aliases[name] = target
                raw.aliasOrder.append(name)

            case .aliasTypeDecl(let name, let targetType):
                try registerSymbol(name)
                raw.aliasTypes[name] = targetType
                raw.aliasTypeOrder.append(name)

            case .genericAliasDecl(let name, let typeParams, let targetType):
                try registerSymbol(name)
                raw.genericAliases[name] = (typeParams, targetType)
                raw.genericAliasOrder.append(name)

            case .extendDecl(let typeParams, let targetType, let conformances, let assocTypes, let methods, let operators):
                raw.extends.append(RawExtendDecl(
                    typeParams: typeParams,
                    targetType: targetType,
                    conformances: conformances,
                    associatedTypes: assocTypes,
                    methods: methods,
                    operators: operators
                ))

            case .letDecl(let name, _, _), .varDecl(let name, _, _):
                if declaredSymbols.contains(name) || currentScope.hasDeclarationNamed(name) {
                    throw LilaCompileError.duplicateDeclaration(name)
                }
                raw.varNames.insert(name)

            default:
                break
            }
        }

        // Pass 2: Resolve newtypes, aliases, aliasTypes, and typespecs with cycle detection.
        var resolvedAliases: [String: ResolvedScopeSymbol] = [:]
        var resolvedAliasTypes: [String: LilaType] = [:]
        var resolvedNewtypes: [String: CheckedNewtypeDef] = [:]
        var resolvedTypespecs: [String: CheckedTypespecDef] = [:]
        var resolvedGenericAliases: [String: CheckedGenericAlias] = [:]
        var visiting: [(name: String, kind: VisitingKind)] = []

        func resolveTypeInRaw(
            _ type: LilaType,
            typeParamNames: Set<String> = [],
            assocNames: Set<String> = [],
            allowSelf: Bool = false,
            allowUnappliedGeneric: Bool = false
        ) throws -> LilaType {
            switch type {
            case .int16, .int32, .int64, .uint16, .uint32, .uint64, .float32, .float64, .string, .bool, .void:
                return type

            case .selfType:
                guard allowSelf else {
                    throw LilaCompileError.selfTypeOutsideTypeContext
                }
                return .selfType

            case .buffer(let elem):
                return .buffer(try resolveTypeInRaw(
                    elem,
                    typeParamNames: typeParamNames,
                    assocNames: assocNames,
                    allowSelf: allowSelf
                ))

            case .pointer(let kind, let pointee):
                return .pointer(kind, try resolveTypeInRaw(
                    pointee,
                    typeParamNames: typeParamNames,
                    assocNames: assocNames,
                    allowSelf: allowSelf
                ))

            case .custom(let targetName):
                if targetName == "Array" && ctx.env.isImplicitReflectionArray && !ctx.allowImplicitReflectionArray {
                    throw LilaCompileError.undefinedType(targetName)
                }
                if typeParamNames.contains(targetName) || ctx.activeTypeParams.keys.contains(targetName) {
                    return .custom(targetName)
                }
                if assocNames.contains(targetName) {
                    return .associated(base: .selfType, member: targetName)
                }
                if let bound = ctx.currentAssociatedTypes[targetName] {
                    return bound
                }
                if let hit = visiting.first(where: { $0.name == targetName }), hit.kind == .typespec {
                    throw LilaCompileError.typespecUsedAsConcreteType(targetName)
                }
                let sym = try resolveSymbolName(targetName, originatingAlias: nil, allowUnappliedGeneric: allowUnappliedGeneric)
                switch sym {
                case .type(let t):
                    return t
                case .typespec(let tsName):
                    throw LilaCompileError.typespecUsedAsConcreteType(tsName)
                case .localRawFunction, .existingFunction:
                    throw LilaCompileError.undefinedType(targetName)
                }

            case .constant:
                return type

            case .generic(let baseName, let args):
                if baseName == "Array" && ctx.env.isImplicitReflectionArray && !ctx.allowImplicitReflectionArray {
                    throw LilaCompileError.undefinedType(baseName)
                }
                let resolvedArgs = try args.map {
                    try resolveGenericArgInRaw($0, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: allowSelf)
                }
                if baseName == "__Buffer" {
                    guard resolvedArgs.count == 1 else {
                        throw LilaCompileError.genericArgumentCountMismatch(name: "__Buffer", expected: 1, actual: resolvedArgs.count)
                    }
                    if resolvedArgs[0] == .void {
                        throw LilaCompileError.voidVariable("__Buffer element")
                    }
                    return .buffer(resolvedArgs[0])
                }
                if raw.genericAliases[baseName] != nil {
                    return try LilaTypeEnv.expandGenericAlias(try resolveRawGenericAlias(baseName), args: resolvedArgs)
                }
                if !raw.hasLocalDeclaration(baseName), let outer = ctx.env.lookupGenericAlias(baseName) {
                    return try LilaTypeEnv.expandGenericAlias(outer, args: resolvedArgs)
                }
                if let hit = visiting.first(where: { $0.name == baseName }), hit.kind == .typespec {
                    throw LilaCompileError.typespecUsedAsConcreteType(baseName)
                }
                let sym = try resolveSymbolName(baseName, originatingAlias: nil, allowUnappliedGeneric: true)
                switch sym {
                case .type(.custom(let resolvedBase)):
                    if raw.structs[resolvedBase] == nil && raw.objects[resolvedBase] == nil && raw.unions[resolvedBase] == nil &&
                       ctx.env.lookupStruct(resolvedBase) == nil && ctx.env.lookupObject(resolvedBase) == nil && ctx.env.lookupUnion(resolvedBase) == nil {
                        throw LilaCompileError.genericArgumentCountMismatch(name: resolvedBase, expected: 0, actual: args.count)
                    }
                    return .generic(name: resolvedBase, args: resolvedArgs)
                case .type(let other):
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: other.descriptionName,
                        expected: 0,
                        actual: args.count
                    )
                case .typespec(let tsName):
                    throw LilaCompileError.typespecUsedAsConcreteType(tsName)
                case .localRawFunction, .existingFunction:
                    throw LilaCompileError.undefinedType(baseName)
                }

            case .associated(let base, let member):
                let resolvedBase = try resolveTypeInRaw(
                    base,
                    typeParamNames: typeParamNames,
                    assocNames: assocNames,
                    allowSelf: allowSelf
                )
                return .associated(base: resolvedBase, member: member)

            case .function(let params, let returnType, let effects, let isPure):
                return .function(
                    params: try params.map {
                        try resolveTypeInRaw($0, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: allowSelf)
                    },
                    returnType: try resolveTypeInRaw(returnType, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: allowSelf),
                    effects: effects,
                    isPure: isPure
                )

            case .reflectDescriptor:
                return type
            }
        }

        /// Resolves a generic argument, additionally accepting a bare function name as a compile-time constant.
        func resolveGenericArgInRaw(
            _ arg: LilaType,
            typeParamNames: Set<String>,
            assocNames: Set<String>,
            allowSelf: Bool
        ) throws -> LilaType {
            if case .custom(let n) = arg,
               !typeParamNames.contains(n), !ctx.activeTypeParams.keys.contains(n),
               !assocNames.contains(n), ctx.currentAssociatedTypes[n] == nil,
               raw.genericAliases[n] == nil,
               let sym = try? resolveSymbolName(n, originatingAlias: nil) {
                switch sym {
                case .localRawFunction(let fname):
                    guard raw.funcs[fname]?.typeParams.isEmpty == true else {
                        throw LilaCompileError.invalidComptimeArgument(param: n, expected: "a non-generic function", actual: "generic function '\(n)'")
                    }
                    return .constant(.function(fname))
                case .existingFunction(let sig):
                    guard sig.typeParams.isEmpty else {
                        throw LilaCompileError.invalidComptimeArgument(param: n, expected: "a non-generic function", actual: "generic function '\(n)'")
                    }
                    return .constant(.function(sig.canonicalName))
                default:
                    break
                }
            }
            return try resolveTypeInRaw(arg, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: allowSelf)
        }

        func resolveRawGenericAlias(_ name: String) throws -> CheckedGenericAlias {
            if let cached = resolvedGenericAliases[name] { return cached }
            if visiting.contains(where: { $0.name == name }) {
                throw LilaCompileError.circularAlias(name)
            }
            let rawAlias = raw.genericAliases[name]!
            visiting.append((name, .alias))
            defer { visiting.removeLast() }
            let params = try resolveTypeParamsInRaw(rawAlias.typeParams)
            let target = try resolveTypeInRaw(rawAlias.target, typeParamNames: Set(params.map(\.name)))
            let def = CheckedGenericAlias(name: name, typeParams: params, target: target)
            resolvedGenericAliases[name] = def
            return def
        }

        func resolveTypespecNameInRaw(_ name: String) throws -> String {
            let sym: ResolvedScopeSymbol
            do {
                sym = try resolveSymbolName(name, originatingAlias: nil)
            } catch LilaCompileError.undefinedType(let missing) {
                throw LilaCompileError.undefinedTypespec(missing)
            }
            switch sym {
            case .typespec(let tsName):
                return tsName
            case .type(let t):
                throw LilaCompileError.expectedTypespec(t.descriptionName)
            case .localRawFunction, .existingFunction:
                throw LilaCompileError.undefinedTypespec(name)
            }
        }

        func resolveTypespecExprInRaw(
            _ expr: LilaTypespecExpr,
            typeParamNames: Set<String>,
            allowBehavioral: Bool
        ) throws -> LilaTypespecExpr {
            switch expr {
            case .named(let name, let args):
                let resolvedName = try resolveTypespecNameInRaw(name)
                let resolvedArgs = try args.map {
                    try resolveTypeInRaw($0, typeParamNames: typeParamNames, allowSelf: true)
                }
                return .named(name: resolvedName, typeArgs: resolvedArgs)

            case .behavioral(let members):
                guard allowBehavioral else {
                    throw LilaCompileError.anonymousBehavioralConstraintNotAllowed
                }
                let assocNames = Set(members.compactMap { member -> String? in
                    if case .associatedType(let name, _) = member { return name }
                    return nil
                })
                var seenAssoc = Set<String>()
                var seenMembers = Set<String>()
                var seenOperators = Set<OperatorKey>()
                let resolvedMembers: [LilaTypespecMember] = try members.map { member in
                    switch member {
                    case .associatedType(let name, let constraint):
                        if seenAssoc.contains(name) {
                            throw LilaCompileError.duplicateMember(type: "typespec", member: name)
                        }
                        seenAssoc.insert(name)
                        let resC = try constraint.map {
                            try resolveTypespecExprInRaw($0, typeParamNames: typeParamNames, allowBehavioral: false)
                        }
                        return .associatedType(name: name, constraint: resC)

                    case .field(let isMutable, let name, let type):
                        if seenMembers.contains(name) {
                            throw LilaCompileError.duplicateMember(type: "typespec", member: name)
                        }
                        seenMembers.insert(name)
                        let resType = try resolveTypeInRaw(type, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: true)
                        if resType == .void {
                            throw LilaCompileError.voidVariable(name)
                        }
                        return .field(isMutable: isMutable, name: name, type: resType)

                    case .method(let annotations, let isMutating, let name, let params, let ret):
                        if seenMembers.contains(name) {
                            throw LilaCompileError.duplicateMember(type: "typespec", member: name)
                        }
                        seenMembers.insert(name)
                        try validateAnnotations(annotations, context: "typespec method '\(name)'", isMutating: isMutating)
                        var seenP = Set<String>()
                        let resParams = try params.map { p in
                            if seenP.contains(p.name) {
                                throw LilaCompileError.duplicateParameter(p.name)
                            }
                            seenP.insert(p.name)
                            let pt = try resolveTypeInRaw(p.type, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: true)
                            if pt == .void {
                                throw LilaCompileError.voidVariable(p.name)
                            }
                            try forbidComptimeOnlyTypeAtRuntime(pt, contextDesc: "typespec method '\(name)'")
                            return LilaParam(name: p.name, type: pt)
                        }
                        let resRet = try resolveTypeInRaw(ret, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: true)
                        try forbidComptimeOnlyTypeAtRuntime(resRet, contextDesc: "typespec method '\(name)'")
                        return .method(annotations: annotations, isMutating: isMutating, name: name, params: resParams, returnType: resRet)

                    case .operatorReq(let annotations, let op, let params, let ret):
                        let opKey = OperatorKey(op: op, arity: params.count)
                        if seenOperators.contains(opKey) {
                            throw LilaCompileError.duplicateMember(type: "typespec", member: "operator \(op.rawValue)")
                        }
                        seenOperators.insert(opKey)
                        try validateAnnotations(annotations, context: "typespec operator '\(op.rawValue)'")
                        var seenP = Set<String>()
                        let resParams = try params.map { p in
                            if seenP.contains(p.name) {
                                throw LilaCompileError.duplicateParameter(p.name)
                            }
                            seenP.insert(p.name)
                            let pt = try resolveTypeInRaw(p.type, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: true)
                            if pt == .void {
                                throw LilaCompileError.voidVariable(p.name)
                            }
                            try forbidComptimeOnlyTypeAtRuntime(pt, contextDesc: "typespec operator '\(op.rawValue)'")
                            return LilaParam(name: p.name, type: pt)
                        }
                        if !resParams.contains(where: { $0.type == .selfType }) {
                            throw LilaCompileError.invalidOperatorDeclaration(
                                "at least one parameter of operator '\(op.rawValue)' in a typespec must have type 'Self'"
                            )
                        }
                        let resRet = try resolveTypeInRaw(ret, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: true)
                        if resRet == .void {
                            throw LilaCompileError.invalidOperatorDeclaration(
                                "operator '\(op.rawValue)' cannot return 'Void'"
                            )
                        }
                        try forbidComptimeOnlyTypeAtRuntime(resRet, contextDesc: "typespec operator '\(op.rawValue)'")
                        return .operatorReq(annotations: annotations, op: op, params: resParams, returnType: resRet)
                    }
                }
                return .behavioral(members: resolvedMembers)

            case .intersection(let lhs, let rhs):
                return .intersection(
                    try resolveTypespecExprInRaw(lhs, typeParamNames: typeParamNames, allowBehavioral: allowBehavioral),
                    try resolveTypespecExprInRaw(rhs, typeParamNames: typeParamNames, allowBehavioral: allowBehavioral)
                )

            case .union(let lhs, let rhs):
                return .union(
                    try resolveTypespecExprInRaw(lhs, typeParamNames: typeParamNames, allowBehavioral: allowBehavioral),
                    try resolveTypespecExprInRaw(rhs, typeParamNames: typeParamNames, allowBehavioral: allowBehavioral)
                )
            }
        }

        func resolveTypeParamsInRaw(_ rawParams: [LilaTypeParam]) throws -> [LilaTypeParam] {
            var seen = Set<String>()
            let allNames = Set(rawParams.map(\.name)).union(ctx.activeTypeParams.keys)
            return try rawParams.map { tp in
                if seen.contains(tp.name) {
                    throw LilaCompileError.duplicateTypeParameter(tp.name)
                }
                seen.insert(tp.name)
                switch tp.kind {
                case .type:
                    break
                case .comptimeValue(let declared):
                    let rt = try resolveTypeInRaw(declared, typeParamNames: allNames)
                    guard rt.isInteger || rt == .bool || rt == .string else {
                        throw LilaCompileError.invalidComptimeParameter(
                            name: tp.name,
                            reason: "compile-time value parameters must have an integer, Bool, or String type, found '\(rt.descriptionName)'"
                        )
                    }
                    return LilaTypeParam(name: tp.name, kind: .comptimeValue(rt))
                case .comptimeFunction(let declared):
                    let rt = try resolveTypeInRaw(declared, typeParamNames: allNames)
                    return LilaTypeParam(name: tp.name, kind: .comptimeFunction(rt))
                }
                let resConstraint = try tp.constraint.map {
                    try resolveTypespecExprInRaw($0, typeParamNames: allNames, allowBehavioral: false)
                }
                return LilaTypeParam(name: tp.name, constraint: resConstraint)
            }
        }

        func resolveSymbolName(
            _ name: String,
            originatingAlias: String?,
            allowUnappliedGeneric: Bool = false
        ) throws -> ResolvedScopeSymbol {
            if let hit = visiting.first(where: { $0.name == name }) {
                switch hit.kind {
                case .newtype:
                    throw LilaCompileError.circularNewtype(name)
                case .alias:
                    throw LilaCompileError.circularAlias(name)
                case .typespec:
                    throw LilaCompileError.circularTypespec(name)
                }
            }

            if let ga = raw.genericAliases[name] {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: ga.typeParams.count, actual: 0)
            }

            if let aliasTarget = raw.aliases[name] {
                if let cached = resolvedAliases[name] {
                    return cached
                }
                visiting.append((name, .alias))
                defer { visiting.removeLast() }
                let resolved = try resolveSymbolName(aliasTarget, originatingAlias: name)
                resolvedAliases[name] = resolved
                return resolved
            }

            if let rawAliasType = raw.aliasTypes[name] {
                if let cached = resolvedAliasTypes[name] {
                    return .type(cached)
                }
                visiting.append((name, .alias))
                defer { visiting.removeLast() }
                let resolved = try resolveTypeInRaw(rawAliasType)
                resolvedAliasTypes[name] = resolved
                return .type(resolved)
            }

            if let rawNt = raw.newtypes[name] {
                if resolvedNewtypes[name] != nil {
                    return .type(.custom(name))
                }
                visiting.append((name, .newtype))
                defer { visiting.removeLast() }
                let resolvedUnderlying: LilaType
                do {
                    resolvedUnderlying = try resolveTypeInRaw(rawNt.underlyingType)
                } catch LilaCompileError.unresolvedAliasTarget(_, let target) {
                    throw LilaCompileError.undefinedType(target)
                } catch LilaCompileError.invalidAliasTarget(_, let target, _) {
                    throw LilaCompileError.undefinedType(target)
                }
                let baseRuntime: LilaType
                if case .custom(let uName) = resolvedUnderlying {
                    if let innerNt = resolvedNewtypes[uName] {
                        baseRuntime = innerNt.baseRuntimeType
                    } else if let outerNt = ctx.env.lookupNewtype(uName) {
                        baseRuntime = outerNt.baseRuntimeType
                    } else {
                        baseRuntime = resolvedUnderlying
                    }
                } else {
                    baseRuntime = resolvedUnderlying
                }
                if resolvedUnderlying == .void || baseRuntime == .void {
                    throw LilaCompileError.voidVariable(name)
                }
                resolvedNewtypes[name] = CheckedNewtypeDef(
                    name: name,
                    isSealed: rawNt.isSealed,
                    immediateUnderlying: resolvedUnderlying,
                    baseRuntimeType: baseRuntime,
                    conformances: rawNt.conformances
                )
                return .type(.custom(name))
            }

            if let rawSpec = raw.typespecs[name] {
                if resolvedTypespecs[name] != nil {
                    return .typespec(name)
                }
                visiting.append((name, .typespec))
                defer { visiting.removeLast() }

                let resolvedParams = try resolveTypeParamsInRaw(rawSpec.typeParams)
                let paramNames = Set(resolvedParams.map(\.name)).union(ctx.activeTypeParams.keys)

                var resolvedPermitted: Set<String>? = nil
                if let permitted = rawSpec.permittedTypes {
                    var set = Set<String>()
                    for pName in permitted {
                        let resolvedPerm = try resolveTypeInRaw(LilaType(name: pName), allowUnappliedGeneric: true)
                        if let base = baseTypeName(of: resolvedPerm) {
                            set.insert(base)
                        } else {
                            set.insert(pName)
                        }
                    }
                    resolvedPermitted = set
                }

                let resolvedBody = try rawSpec.body.map {
                    try resolveTypespecExprInRaw($0, typeParamNames: paramNames, allowBehavioral: true)
                }
                resolvedTypespecs[name] = CheckedTypespecDef(
                    name: name,
                    isBuiltIn: false,
                    isSealed: rawSpec.isSealed,
                    typeParams: resolvedParams,
                    permittedTypes: resolvedPermitted,
                    body: resolvedBody
                )
                return .typespec(name)
            }

            if let st = raw.structs[name] {
                if !allowUnappliedGeneric && !st.typeParams.isEmpty {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: st.typeParams.count, actual: 0)
                }
                return .type(.custom(name))
            }
            if let obj = raw.objects[name] {
                if !allowUnappliedGeneric && !obj.typeParams.isEmpty {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: obj.typeParams.count, actual: 0)
                }
                return .type(.custom(name))
            }
            if let u = raw.unions[name] {
                if !allowUnappliedGeneric && !u.typeParams.isEmpty {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: u.typeParams.count, actual: 0)
                }
                return .type(.custom(name))
            }

            if raw.funcs[name] != nil {
                return .localRawFunction(name: name)
            }

            if raw.varNames.contains(name) {
                if let aliasName = originatingAlias {
                    throw LilaCompileError.invalidAliasTarget(
                        alias: aliasName,
                        target: name,
                        reason: "variables and constants cannot be aliased"
                    )
                }
                throw LilaCompileError.undefinedType(name)
            }

            if ctx.activeTypeParams.keys.contains(name) {
                if comptimeParamType(name, ctx: ctx) != nil {
                    if let aliasName = originatingAlias {
                        throw LilaCompileError.invalidAliasTarget(
                            alias: aliasName,
                            target: name,
                            reason: "variables and constants cannot be aliased"
                        )
                    }
                    throw LilaCompileError.undefinedType(name)
                }
                return .type(.custom(name))
            }

            for scope in ctx.env.scopes.reversed() {
                if let ga = scope.genericAliases[name] {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: ga.typeParams.count, actual: 0)
                }
                if scope.variables[name] != nil {
                    if let aliasName = originatingAlias {
                        throw LilaCompileError.invalidAliasTarget(
                            alias: aliasName,
                            target: name,
                            reason: "variables and constants cannot be aliased"
                        )
                    }
                    throw LilaCompileError.undefinedType(name)
                }
                if let typeAlias = scope.typeAliases[name] {
                    return .type(typeAlias)
                }
                if let specAlias = scope.typespecAliases[name] {
                    return .typespec(specAlias)
                }
                if scope.typespecs[name] != nil {
                    return .typespec(name)
                }
                if scope.newtypes[name] != nil {
                    return .type(.custom(name))
                }
                if let st = scope.structs[name] {
                    if !allowUnappliedGeneric && !st.typeParams.isEmpty {
                        throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: st.typeParams.count, actual: 0)
                    }
                    return .type(.custom(name))
                }
                if let obj = scope.objects[name] {
                    if !allowUnappliedGeneric && !obj.typeParams.isEmpty {
                        throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: obj.typeParams.count, actual: 0)
                    }
                    return .type(.custom(name))
                }
                if let u = scope.unions[name] {
                    if !allowUnappliedGeneric && !u.typeParams.isEmpty {
                        throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: u.typeParams.count, actual: 0)
                    }
                    return .type(.custom(name))
                }
                if let fn = scope.functions[name] {
                    return .existingFunction(fn)
                }
                if let fnAlias = scope.functionAliases[name] {
                    return .existingFunction(fnAlias)
                }
            }

            if LilaType.builtInTypespecNames.contains(name) {
                return .typespec(name)
            }

            if LilaType.builtInTypeNames.contains(name) {
                return .type(LilaType(name: name))
            }

            if let aliasName = originatingAlias {
                throw LilaCompileError.unresolvedAliasTarget(alias: aliasName, target: name)
            }
            throw LilaCompileError.undefinedType(name)
        }

        for tsName in raw.typespecOrder {
            _ = try resolveSymbolName(tsName, originatingAlias: nil)
        }
        for ntName in raw.newtypeOrder {
            _ = try resolveSymbolName(ntName, originatingAlias: nil)
        }
        for aliasName in raw.aliasOrder {
            _ = try resolveSymbolName(aliasName, originatingAlias: aliasName)
        }
        for aliasTypeName in raw.aliasTypeOrder {
            _ = try resolveSymbolName(aliasTypeName, originatingAlias: aliasTypeName)
        }
        for gaName in raw.genericAliasOrder {
            _ = try resolveRawGenericAlias(gaName)
        }

        // Commit resolved typespecs, newtypes, and aliases into current scope before Pass 3.
        var introducedLocalTypespec = !resolvedTypespecs.isEmpty
        for (name, tsDef) in resolvedTypespecs {
            ctx.env.scopes[scopeIdx].typespecs[name] = tsDef
        }
        for (name, ntDef) in resolvedNewtypes {
            ctx.env.scopes[scopeIdx].newtypes[name] = ntDef
        }
        for (name, gaDef) in resolvedGenericAliases {
            ctx.env.scopes[scopeIdx].genericAliases[name] = gaDef
        }
        let savedDeferFunctionConstants = ctx.deferFunctionConstants
        defer {
            ctx.deferFunctionConstants = savedDeferFunctionConstants
            if !isTopLevelProgram && !isInteractiveRoot && introducedLocalTypespec {
                ctx.capabilitiesCache.clear()
            }
        }
        ctx.deferFunctionConstants = true
        ctx.didDeferInstantiation = false
        var pendingLocalFunctionAliases: [(aliasName: String, targetName: String)] = []
        for aliasName in raw.aliasOrder {
            guard let resolved = resolvedAliases[aliasName] else { continue }
            switch resolved {
            case .type(let resolvedType):
                ctx.env.scopes[scopeIdx].typeAliases[aliasName] = resolvedType
            case .typespec(let resolvedSpec):
                ctx.env.scopes[scopeIdx].typespecAliases[aliasName] = resolvedSpec
                introducedLocalTypespec = true
            case .localRawFunction(let targetName):
                pendingLocalFunctionAliases.append((aliasName, targetName))
            case .existingFunction(let sig):
                ctx.env.scopes[scopeIdx].functionAliases[aliasName] = sig
            }
        }
        if introducedLocalTypespec {
            ctx.capabilitiesCache.clear()
        }
        for (aliasName, resolvedType) in resolvedAliasTypes {
            ctx.env.scopes[scopeIdx].typeAliases[aliasName] = resolvedType
        }

        // Helper for Pass 3: resolve type while checking Self / activeTypeParams / currentAssociatedTypes
        func resolveTypeWithActiveContext(_ type: LilaType, allowSelf: Bool = false) throws -> LilaType {
            let resolved = try resolveTypeInRaw(
                type,
                typeParamNames: Set(ctx.activeTypeParams.keys),
                assocNames: Set(ctx.currentAssociatedTypes.keys),
                allowSelf: allowSelf
            )
            return try resolveAssociatedType(resolved, ctx: ctx)
        }

        func resolveConformancesInRaw(
            _ refs: [LilaTypespecRef],
            allowSelf: Bool
        ) throws -> [LilaTypespecRef] {
            try refs.map { ref in
                let resolvedSpecName = try resolveTypespecNameInRaw(ref.name)
                let resolvedArgs = try ref.typeArgs.map {
                    try resolveTypeWithActiveContext($0, allowSelf: allowSelf)
                }
                return LilaTypespecRef(name: resolvedSpecName, typeArgs: resolvedArgs)
            }
        }

        // Pass 3.1: Resolve struct headers.
        for structName in raw.structOrder {
            let rawStruct = raw.structs[structName]!
            let resolvedTypeParams = try resolveTypeParamsInRaw(rawStruct.typeParams)
            let (resolvedFields, resolvedConformances) = try {
                let savedState = ctx.saveState()
                defer { ctx.restoreState(savedState) }
                for tp in resolvedTypeParams { ctx.activeTypeParams[tp.name] = tp.activeEntry }
                let selfType: LilaType = resolvedTypeParams.isEmpty
                    ? .custom(structName)
                    : .generic(name: structName, args: resolvedTypeParams.map { .custom($0.name) })
                ctx.currentSelfType = selfType

                var seenFields = Set<String>()
                let fields = try rawStruct.fields.map { field in
                    if seenFields.contains(field.name) {
                        throw LilaCompileError.duplicateMember(type: structName, member: field.name)
                    }
                    seenFields.insert(field.name)
                    let t = try resolveTypeWithActiveContext(field.type, allowSelf: false)
                    if t == .void || ctx.env.eraseToRuntimeType(t) == .void {
                        throw LilaCompileError.voidVariable(field.name)
                    }
                    try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "struct field '\(structName).\(field.name)'")
                    return LilaStructField(name: field.name, type: t)
                }
                let conformances = try resolveConformancesInRaw(rawStruct.conformances, allowSelf: true)
                return (fields, conformances)
            }()

            ctx.env.scopes[scopeIdx].structs[structName] = CheckedStructDef(
                name: structName,
                isSealed: rawStruct.isSealed,
                typeParams: resolvedTypeParams,
                conformances: resolvedConformances,
                fields: resolvedFields,
                deinitBody: rawStruct.deinitBody,
                definingScopeDepth: scopeIdx
            )
        }

        // Pass 3.1b: Resolve union headers.
        for unionName in raw.unionOrder {
            let rawUnion = raw.unions[unionName]!
            let resolvedTypeParams = try resolveTypeParamsInRaw(rawUnion.typeParams)
            let (resolvedVariants, resolvedConformances) = try {
                let savedState = ctx.saveState()
                defer { ctx.restoreState(savedState) }
                for tp in resolvedTypeParams { ctx.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
                let selfType: LilaType = resolvedTypeParams.isEmpty
                    ? .custom(unionName)
                    : .generic(name: unionName, args: resolvedTypeParams.map { .custom($0.name) })
                ctx.currentSelfType = selfType

                var seenVariants = Set<String>()
                let variants = try rawUnion.variants.map { variant in
                    if seenVariants.contains(variant.name) {
                        throw LilaCompileError.duplicateVariant(union: unionName, variant: variant.name)
                    }
                    seenVariants.insert(variant.name)
                    var seenFields = Set<String>()
                    let resolvedFields = try variant.fields.map { field in
                        if seenFields.contains(field.name) {
                            throw LilaCompileError.duplicateMember(type: "\(unionName).\(variant.name)", member: field.name)
                        }
                        seenFields.insert(field.name)
                        let t = try substituteType(
                            try resolveTypeWithActiveContext(field.type, allowSelf: true),
                            map: [:],
                            selfType: selfType,
                            ctx: ctx
                        )
                        if t == .void || ctx.env.eraseToRuntimeType(t) == .void {
                            throw LilaCompileError.voidVariable(field.name)
                        }
                        try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "union variant field '\(unionName).\(variant.name).\(field.name)'")
                        return LilaStructField(name: field.name, type: t)
                    }
                    return LilaUnionVariant(name: variant.name, fields: resolvedFields)
                }
                let conformances = try resolveConformancesInRaw(rawUnion.conformances, allowSelf: true)
                return (variants, conformances)
            }()

            ctx.env.scopes[scopeIdx].unions[unionName] = CheckedUnionDef(
                name: unionName,
                isSealed: rawUnion.isSealed,
                typeParams: resolvedTypeParams,
                conformances: resolvedConformances,
                variants: resolvedVariants,
                definingScopeDepth: scopeIdx
            )
        }

        // Pass 3.2: Resolve object headers (associated types -> fields -> init -> methods -> operators -> conformances).
        for objectName in raw.objectOrder {
            let rawObj = raw.objects[objectName]!
            try validateAnnotations(rawObj.annotations, context: "object '\(objectName)'")
            let objDefault = rawObj.annotations.effectiveEffects(default: .none)
            let resolvedTypeParams = try resolveTypeParamsInRaw(rawObj.typeParams)
            let savedState = ctx.saveState()
            defer { ctx.restoreState(savedState) }
            for tp in resolvedTypeParams { ctx.activeTypeParams[tp.name] = tp.activeEntry }
            let selfType: LilaType = resolvedTypeParams.isEmpty
                ? .custom(objectName)
                : .generic(name: objectName, args: resolvedTypeParams.map { .custom($0.name) })
            ctx.currentSelfType = selfType

            var assocMap: [String: LilaType] = [:]
            for binding in rawObj.associatedTypes {
                if assocMap[binding.name] != nil {
                    throw LilaCompileError.duplicateMember(type: objectName, member: binding.name)
                }
                let resolvedAssoc = try resolveTypeInRaw(
                    binding.type,
                    typeParamNames: Set(ctx.activeTypeParams.keys),
                    allowSelf: false
                )
                if resolvedAssoc == .void || ctx.env.eraseToRuntimeType(resolvedAssoc) == .void {
                    throw LilaCompileError.voidVariable(binding.name)
                }
                assocMap[binding.name] = resolvedAssoc
            }
            ctx.currentAssociatedTypes = assocMap

            var seenMembers = Set<String>()
            let resolvedFields = try rawObj.fields.map { field in
                if seenMembers.contains(field.name) {
                    throw LilaCompileError.duplicateMember(type: objectName, member: field.name)
                }
                seenMembers.insert(field.name)
                let t = try substituteType(
                    try resolveTypeWithActiveContext(field.type, allowSelf: true),
                    map: [:],
                    selfType: selfType,
                    ctx: ctx
                )
                if t == .void || ctx.env.eraseToRuntimeType(t) == .void {
                    throw LilaCompileError.voidVariable(field.name)
                }
                try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "object field '\(objectName).\(field.name)'")
                return LilaObjectField(
                    visibility: field.visibility,
                    isMutable: field.isMutable,
                    name: field.name,
                    type: t,
                    defaultValue: field.defaultValue
                )
            }

            let resolvedInit: LilaObjectInit?
            if let initDef = rawObj.initializer {
                _ = try validateAndResolveObjectMemberEffects(
                    annotations: initDef.annotations,
                    objectName: objectName,
                    memberName: "init",
                    objectDefault: objDefault,
                    objectIsPure: rawObj.annotations.isPure
                )
                var seenParams = Set<String>()
                let resolvedParams = try initDef.params.map { param in
                    if seenParams.contains(param.name) {
                        throw LilaCompileError.duplicateParameter(param.name)
                    }
                    seenParams.insert(param.name)
                    let t = try substituteType(
                        try resolveTypeWithActiveContext(param.type, allowSelf: true),
                        map: [:],
                        selfType: selfType,
                        ctx: ctx
                    )
                    if t == .void || ctx.env.eraseToRuntimeType(t) == .void {
                        throw LilaCompileError.voidVariable(param.name)
                    }
                    try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "initializer of '\(objectName)'")
                    return LilaParam(name: param.name, type: t, isTakes: param.isTakes)
                }
                resolvedInit = LilaObjectInit(
                    annotations: initDef.annotations,
                    visibility: initDef.visibility,
                    params: resolvedParams,
                    body: initDef.body
                )
            } else {
                resolvedInit = nil
            }

            var methodMap: [String: LilaObjectMethod] = [:]
            var resolvedRawMethods: [LilaObjectMethod] = []
            for method in rawObj.methods {
                if seenMembers.contains(method.name) {
                    throw LilaCompileError.duplicateMember(type: objectName, member: method.name)
                }
                seenMembers.insert(method.name)
                _ = try validateAndResolveObjectMemberEffects(
                    annotations: method.annotations,
                    objectName: objectName,
                    memberName: method.name,
                    objectDefault: objDefault,
                    objectIsPure: rawObj.annotations.isPure,
                    isMutating: method.isMutating
                )
                var seenParams = Set<String>()
                let resolvedParams = try method.params.map { param in
                    if seenParams.contains(param.name) {
                        throw LilaCompileError.duplicateParameter(param.name)
                    }
                    seenParams.insert(param.name)
                    let t = try substituteType(
                        try resolveTypeWithActiveContext(param.type, allowSelf: true),
                        map: [:],
                        selfType: selfType,
                        ctx: ctx
                    )
                    if t == .void || ctx.env.eraseToRuntimeType(t) == .void {
                        throw LilaCompileError.voidVariable(param.name)
                    }
                    try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "method '\(objectName).\(method.name)'")
                    return LilaParam(name: param.name, type: t, isTakes: param.isTakes)
                }
                let resolvedRet = try substituteType(
                    try resolveTypeWithActiveContext(method.returnType, allowSelf: true),
                    map: [:],
                    selfType: selfType,
                    ctx: ctx
                )
                try forbidComptimeOnlyTypeAtRuntime(resolvedRet, contextDesc: "method '\(objectName).\(method.name)'")
                let m = LilaObjectMethod(
                    annotations: method.annotations,
                    visibility: method.visibility,
                    isMutating: method.isMutating,
                    name: method.name,
                    params: resolvedParams,
                    returnType: resolvedRet,
                    body: method.body
                )
                methodMap[method.name] = m
                resolvedRawMethods.append(m)
            }

            var operatorMap: [OperatorKey: LilaOperatorDecl] = [:]
            var resolvedRawOperators: [LilaOperatorDecl] = []
            for opDecl in rawObj.operators {
                let key = OperatorKey(op: opDecl.op, arity: opDecl.params.count)
                if operatorMap[key] != nil {
                    throw LilaCompileError.duplicateMember(type: objectName, member: "operator \(opDecl.op.rawValue)")
                }
                _ = try validateAndResolveObjectMemberEffects(
                    annotations: opDecl.annotations,
                    objectName: objectName,
                    memberName: "operator \(opDecl.op.rawValue)",
                    objectDefault: objDefault,
                    objectIsPure: rawObj.annotations.isPure
                )
                var seenParams = Set<String>()
                let resolvedParams = try opDecl.params.map { param in
                    if seenParams.contains(param.name) {
                        throw LilaCompileError.duplicateParameter(param.name)
                    }
                    seenParams.insert(param.name)
                    let t = try substituteType(
                        try resolveTypeWithActiveContext(param.type, allowSelf: true),
                        map: [:],
                        selfType: selfType,
                        ctx: ctx
                    )
                    if t == .void || ctx.env.eraseToRuntimeType(t) == .void {
                        throw LilaCompileError.voidVariable(param.name)
                    }
                    try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "operator '\(opDecl.op.rawValue)' on '\(objectName)'")
                    return LilaParam(name: param.name, type: t, isTakes: param.isTakes)
                }
                if !resolvedParams.contains(where: { $0.type == selfType }) {
                    throw LilaCompileError.invalidOperatorDeclaration(
                        "at least one parameter of operator '\(opDecl.op.rawValue)' on '\(objectName)' must have type 'Self'"
                    )
                }
                let resolvedRet = try substituteType(
                    try resolveTypeWithActiveContext(opDecl.returnType, allowSelf: true),
                    map: [:],
                    selfType: selfType,
                    ctx: ctx
                )
                if resolvedRet == .void || ctx.env.eraseToRuntimeType(resolvedRet) == .void {
                    throw LilaCompileError.invalidOperatorDeclaration(
                        "operator '\(opDecl.op.rawValue)' cannot return 'Void'"
                    )
                }
                try forbidComptimeOnlyTypeAtRuntime(resolvedRet, contextDesc: "operator '\(opDecl.op.rawValue)' on '\(objectName)'")
                let resolvedOp = LilaOperatorDecl(
                    annotations: opDecl.annotations,
                    visibility: opDecl.visibility,
                    op: opDecl.op,
                    params: resolvedParams,
                    returnType: resolvedRet,
                    body: opDecl.body
                )
                operatorMap[key] = resolvedOp
                resolvedRawOperators.append(resolvedOp)
            }

            let resolvedConformances = try resolveConformancesInRaw(rawObj.conformances, allowSelf: true)

            ctx.env.scopes[scopeIdx].objects[objectName] = CheckedObjectDef(
                annotations: rawObj.annotations,
                name: objectName,
                isSealed: rawObj.isSealed,
                typeParams: resolvedTypeParams,
                conformances: resolvedConformances,
                associatedTypes: assocMap,
                fields: resolvedFields,
                initializer: resolvedInit,
                methods: methodMap,
                operators: operatorMap,
                rawMethods: resolvedRawMethods,
                rawOperators: resolvedRawOperators,
                definingScopeDepth: scopeIdx
            )
        }

        // Pass 3.2b: Reject directly or mutually recursive non-union value types (structs/objects/newtypes).
        var provenAcyclicValueTypes = Set<LilaType>()
        func checkValueTypeAcyclic(
            _ type: LilaType,
            visiting: inout Set<LilaType>,
            depth: Int,
            rootName: String,
            opaqueParams: Set<String>
        ) throws {
            let resolved: LilaType
            if case .custom(let n) = type, !opaqueParams.contains(n), let nt = ctx.env.lookupNewtype(n) {
                resolved = nt.baseRuntimeType
            } else {
                resolved = type
            }
            if opaqueParams.isEmpty && provenAcyclicValueTypes.contains(resolved) {
                return
            }
            let typeName: String
            let typeArgs: [LilaType]
            switch resolved {
            case .custom(let n):
                if opaqueParams.contains(n) {
                    return
                }
                typeName = n
                typeArgs = []
            case .generic(let n, let args):
                typeName = n
                typeArgs = args
            default:
                return
            }
            if ctx.env.lookupUnion(typeName) != nil {
                return
            }
            let rawFieldTypes: [LilaType]
            let typeParams: [LilaTypeParam]
            if let st = ctx.env.lookupStruct(typeName) {
                rawFieldTypes = st.fields.map(\.type)
                typeParams = st.typeParams
            } else if let obj = ctx.env.lookupObject(typeName) {
                rawFieldTypes = obj.fields.map(\.type)
                typeParams = obj.typeParams
            } else {
                return
            }
            if visiting.contains(resolved) || depth >= 64 {
                throw LilaCompileError.recursiveValueType(depth >= 64 ? rootName : typeName)
            }
            visiting.insert(resolved)
            defer { visiting.remove(resolved) }

            let subMap: [String: LilaType]?
            if !typeParams.isEmpty && typeArgs.count == typeParams.count {
                var map: [String: LilaType] = [:]
                for (tp, arg) in zip(typeParams, typeArgs) {
                    map[tp.name] = arg
                }
                subMap = map
            } else {
                subMap = nil
            }
            for rawFieldType in rawFieldTypes {
                let fieldType = subMap.map { substituteTypeRaw(rawFieldType, map: $0, selfType: resolved) } ?? rawFieldType
                try checkValueTypeAcyclic(
                    fieldType,
                    visiting: &visiting,
                    depth: depth + 1,
                    rootName: rootName,
                    opaqueParams: opaqueParams
                )
            }
            if opaqueParams.isEmpty && visiting.count == 1 {
                provenAcyclicValueTypes.insert(resolved)
            }
        }
        for structName in raw.structOrder {
            if let st = ctx.env.scopes[scopeIdx].structs[structName] {
                let startType: LilaType = st.typeParams.isEmpty
                    ? .custom(structName)
                    : .generic(name: structName, args: st.typeParams.map { .custom($0.name) })
                let opaque = Set(ctx.activeTypeParams.keys).union(st.typeParams.map(\.name))
                var visiting = Set<LilaType>()
                try checkValueTypeAcyclic(startType, visiting: &visiting, depth: 0, rootName: structName, opaqueParams: opaque)
            }
        }
        for objectName in raw.objectOrder {
            if let obj = ctx.env.scopes[scopeIdx].objects[objectName] {
                let startType: LilaType = obj.typeParams.isEmpty
                    ? .custom(objectName)
                    : .generic(name: objectName, args: obj.typeParams.map { .custom($0.name) })
                let opaque = Set(ctx.activeTypeParams.keys).union(obj.typeParams.map(\.name))
                var visiting = Set<LilaType>()
                try checkValueTypeAcyclic(startType, visiting: &visiting, depth: 0, rootName: objectName, opaqueParams: opaque)
            }
        }

        // Pass 3.3: Resolve newtype conformances.
        for ntName in raw.newtypeOrder {
            guard let nt = ctx.env.scopes[scopeIdx].newtypes[ntName] else { continue }
            let savedState = ctx.saveState()
            defer { ctx.restoreState(savedState) }
            ctx.currentSelfType = .custom(ntName)
            let resolvedConformances = try resolveConformancesInRaw(nt.conformances, allowSelf: true)
            ctx.env.scopes[scopeIdx].newtypes[ntName] = CheckedNewtypeDef(
                name: nt.name,
                isSealed: nt.isSealed,
                immediateUnderlying: nt.immediateUnderlying,
                baseRuntimeType: nt.baseRuntimeType,
                conformances: resolvedConformances
            )
        }

        // Pass 3.4: Resolve `extend` declarations and check sealed-type restrictions.
        var newExtensions: [CheckedExtensionDef] = []
        for rawExt in raw.extends {
            let resolvedTypeParams = try resolveTypeParamsInRaw(rawExt.typeParams)
            let savedState = ctx.saveState()
            defer { ctx.restoreState(savedState) }
            for tp in resolvedTypeParams { ctx.activeTypeParams[tp.name] = tp.activeEntry }

            let resolvedTarget = try resolveTypeWithActiveContext(rawExt.targetType, allowSelf: false)
            if resolvedTarget == .void || ctx.env.eraseToRuntimeType(resolvedTarget) == .void {
                throw LilaCompileError.cannotExtendSealedType(type: "Void")
            }
            if case .function = resolvedTarget {
                throw LilaCompileError.invalidOperatorDeclaration("cannot extend function type '\(resolvedTarget.descriptionName)'")
            }
            if case .custom(let tName) = resolvedTarget, ctx.activeTypeParams.keys.contains(tName) {
                throw LilaCompileError.invalidOperatorDeclaration("cannot extend bare type parameter '\(tName)'")
            }
            let referencedInTarget = collectCustomTypeNames(in: resolvedTarget)
            for tp in resolvedTypeParams where !referencedInTarget.contains(tp.name) {
                throw LilaCompileError.cannotInferTypeArgument(
                    param: tp.name,
                    target: "extend \(resolvedTarget.descriptionName)"
                )
            }

            // Sealed target type check
            if let base = baseTypeName(of: resolvedTarget) {
                if let nt = ctx.env.lookupNewtype(base), nt.isSealed {
                    throw LilaCompileError.cannotExtendSealedType(type: base)
                }
                if let st = ctx.env.lookupStruct(base), st.isSealed {
                    throw LilaCompileError.cannotExtendSealedType(type: base)
                }
                if let u = ctx.env.lookupUnion(base), u.isSealed {
                    throw LilaCompileError.cannotExtendSealedType(type: base)
                }
                if let obj = ctx.env.lookupObject(base), obj.isSealed {
                    throw LilaCompileError.cannotExtendSealedType(type: base)
                }
            }

            // If target is generic (e.g. `extend<T> Box<T>` or `extend Box<Int>`), validate generic arity.
            if case .generic(let baseName, let tArgs) = resolvedTarget {
                let expectedCount = ctx.env.lookupObject(baseName)?.typeParams.count
                    ?? ctx.env.lookupStruct(baseName)?.typeParams.count
                    ?? ctx.env.lookupUnion(baseName)?.typeParams.count ?? 0
                if tArgs.count != expectedCount {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: baseName,
                        expected: expectedCount,
                        actual: tArgs.count
                    )
                }
            }

            ctx.currentSelfType = resolvedTarget

            var assocMap: [String: LilaType] = [:]
            for binding in rawExt.associatedTypes {
                if assocMap[binding.name] != nil {
                    throw LilaCompileError.duplicateMember(type: resolvedTarget.descriptionName, member: binding.name)
                }
                let resolvedAssoc = try resolveTypeInRaw(
                    binding.type,
                    typeParamNames: Set(ctx.activeTypeParams.keys),
                    allowSelf: false
                )
                if resolvedAssoc == .void || ctx.env.eraseToRuntimeType(resolvedAssoc) == .void {
                    throw LilaCompileError.voidVariable(binding.name)
                }
                assocMap[binding.name] = resolvedAssoc
            }
            ctx.currentAssociatedTypes = assocMap

            var methodMap: [String: LilaObjectMethod] = [:]
            var resolvedMethods: [LilaObjectMethod] = []
            for method in rawExt.methods {
                if methodMap[method.name] != nil {
                    throw LilaCompileError.duplicateMember(type: resolvedTarget.descriptionName, member: method.name)
                }
                try validateAnnotations(method.annotations, context: "extension method '\(method.name)'")
                var seenParams = Set<String>()
                let resolvedParams = try method.params.map { param in
                    if seenParams.contains(param.name) {
                        throw LilaCompileError.duplicateParameter(param.name)
                    }
                    seenParams.insert(param.name)
                    let t = try substituteType(
                        try resolveTypeWithActiveContext(param.type, allowSelf: true),
                        map: [:],
                        selfType: resolvedTarget,
                        ctx: ctx
                    )
                    if t == .void || ctx.env.eraseToRuntimeType(t) == .void {
                        throw LilaCompileError.voidVariable(param.name)
                    }
                    try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "extension method '\(method.name)'")
                    return LilaParam(name: param.name, type: t, isTakes: param.isTakes)
                }
                let resolvedRet = try substituteType(
                    try resolveTypeWithActiveContext(method.returnType, allowSelf: true),
                    map: [:],
                    selfType: resolvedTarget,
                    ctx: ctx
                )
                try forbidComptimeOnlyTypeAtRuntime(resolvedRet, contextDesc: "extension method '\(method.name)'")
                let m = LilaObjectMethod(
                    annotations: method.annotations,
                    visibility: .public,
                    isMutating: false,
                    name: method.name,
                    params: resolvedParams,
                    returnType: resolvedRet,
                    body: method.body
                )
                methodMap[method.name] = m
                resolvedMethods.append(m)
            }

            var operatorMap: [OperatorKey: LilaOperatorDecl] = [:]
            var resolvedOperators: [LilaOperatorDecl] = []
            for opDecl in rawExt.operators {
                let key = OperatorKey(op: opDecl.op, arity: opDecl.params.count)
                if operatorMap[key] != nil {
                    throw LilaCompileError.duplicateMember(
                        type: resolvedTarget.descriptionName,
                        member: "operator \(opDecl.op.rawValue)"
                    )
                }
                try validateAnnotations(opDecl.annotations, context: "extension operator '\(opDecl.op.rawValue)'")
                var seenParams = Set<String>()
                let resolvedParams = try opDecl.params.map { param in
                    if seenParams.contains(param.name) {
                        throw LilaCompileError.duplicateParameter(param.name)
                    }
                    seenParams.insert(param.name)
                    let t = try substituteType(
                        try resolveTypeWithActiveContext(param.type, allowSelf: true),
                        map: [:],
                        selfType: resolvedTarget,
                        ctx: ctx
                    )
                    if t == .void || ctx.env.eraseToRuntimeType(t) == .void {
                        throw LilaCompileError.voidVariable(param.name)
                    }
                    try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "extension operator '\(opDecl.op.rawValue)'")
                    return LilaParam(name: param.name, type: t, isTakes: param.isTakes)
                }
                if !resolvedParams.contains(where: { $0.type == resolvedTarget }) {
                    throw LilaCompileError.invalidOperatorDeclaration(
                        "at least one parameter of operator '\(opDecl.op.rawValue)' in 'extend \(resolvedTarget.descriptionName)' must have type 'Self'"
                    )
                }
                let resolvedRet = try substituteType(
                    try resolveTypeWithActiveContext(opDecl.returnType, allowSelf: true),
                    map: [:],
                    selfType: resolvedTarget,
                    ctx: ctx
                )
                if resolvedRet == .void || ctx.env.eraseToRuntimeType(resolvedRet) == .void {
                    throw LilaCompileError.invalidOperatorDeclaration(
                        "operator '\(opDecl.op.rawValue)' cannot return 'Void'"
                    )
                }
                try forbidComptimeOnlyTypeAtRuntime(resolvedRet, contextDesc: "extension operator '\(opDecl.op.rawValue)'")
                if isConcreteType(resolvedTarget, ctx: ctx),
                   builtInOperatorSignature(for: resolvedTarget, op: opDecl.op, arity: opDecl.params.count, env: ctx.env) != nil {
                    if case .custom(let cName) = resolvedTarget,
                       (ctx.env.lookupStruct(cName) != nil || ctx.env.lookupUnion(cName) != nil || ctx.env.lookupObject(cName) != nil || ctx.env.lookupNewtype(cName) != nil) {
                        // Custom `struct`/`union`/`object`/`newtype` may override `==`/`!=` via extend.
                    } else if case .generic = resolvedTarget {
                        // Generic `struct`/`union`/`object` may override `==`/`!=` via extend.
                    } else {
                        throw LilaCompileError.cannotRedefineBuiltInOperator(
                            type: resolvedTarget.descriptionName,
                            op: opDecl.op.rawValue
                        )
                    }
                }
                let resolvedOp = LilaOperatorDecl(
                    annotations: opDecl.annotations,
                    visibility: .public,
                    op: opDecl.op,
                    params: resolvedParams,
                    returnType: resolvedRet,
                    body: opDecl.body
                )
                operatorMap[key] = resolvedOp
                resolvedOperators.append(resolvedOp)
            }

            let resolvedConformances = try resolveConformancesInRaw(rawExt.conformances, allowSelf: true)

            let extDef = CheckedExtensionDef(
                id: ctx.env.freshExtensionID(),
                typeParams: resolvedTypeParams,
                targetType: resolvedTarget,
                conformances: resolvedConformances,
                associatedTypes: assocMap,
                methods: methodMap,
                operators: operatorMap,
                rawMethods: resolvedMethods,
                rawOperators: resolvedOperators,
                definingScopeDepth: scopeIdx
            )
            ctx.env.scopes[scopeIdx].addExtension(extDef)
            newExtensions.append(extDef)
        }

        // Pass 3.5: Validate generic type applications across typespecs/aliases/newtypes/structs/objects/extensions,
        // and verify ALL typespec conformances.
        for (_, tsDef) in resolvedTypespecs {
            let paramMap = Dictionary(uniqueKeysWithValues: tsDef.typeParams.map { ($0.name, $0.activeEntry) })
            for tp in tsDef.typeParams {
                if let c = tp.constraint {
                    try validateTypespecExprGenerics(c, activeTypeParams: paramMap, ctx: &ctx)
                }
            }
            if let body = tsDef.body {
                try validateTypespecExprGenerics(body, activeTypeParams: paramMap, ctx: &ctx)
            }
        }
        for (_, aliasType) in resolvedAliasTypes {
            try ensureTypeReady(aliasType, ctx: &ctx)
        }
        for gaName in raw.genericAliasOrder {
            if let ga = ctx.env.scopes[scopeIdx].genericAliases[gaName] {
                try ctx.withSavedState { ctx in
                    for tp in ga.typeParams { ctx.activeTypeParams[tp.name] = tp.activeEntry }
                    try ensureTypeReady(ga.target, ctx: &ctx)
                }
            }
        }
        for ntName in raw.newtypeOrder {
            if let nt = ctx.env.scopes[scopeIdx].newtypes[ntName] {
                try ensureTypeReady(nt.immediateUnderlying, ctx: &ctx)
            }
        }
        for structName in raw.structOrder {
            if let st = ctx.env.scopes[scopeIdx].structs[structName] {
                try ctx.withSavedState { ctx in
                    for tp in st.typeParams { ctx.activeTypeParams[tp.name] = tp.activeEntry }
                    for f in st.fields {
                        try validatePointerType(f.type, position: .field(owner: structName, name: f.name), isTakes: false, ctx: ctx)
                        try ensureTypeReady(f.type, ctx: &ctx)
                    }
                }
            }
        }
        for unionName in raw.unionOrder {
            if let u = ctx.env.scopes[scopeIdx].unions[unionName] {
                try ctx.withSavedState { ctx in
                    for tp in u.typeParams { ctx.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
                    for v in u.variants {
                        for f in v.fields {
                            try validatePointerType(f.type, position: .field(owner: "\(unionName).\(v.name)", name: f.name), isTakes: false, ctx: ctx)
                            try ensureTypeReady(f.type, ctx: &ctx)
                        }
                    }
                }
            }
        }
        for objectName in raw.objectOrder {
            if let obj = ctx.env.scopes[scopeIdx].objects[objectName] {
                try ctx.withSavedState { ctx in
                    for tp in obj.typeParams { ctx.activeTypeParams[tp.name] = tp.activeEntry }
                    for (_, assocT) in obj.associatedTypes { try ensureTypeReady(assocT, ctx: &ctx) }
                    for f in obj.fields {
                        try validatePointerType(f.type, position: .field(owner: objectName, name: f.name), isTakes: false, ctx: ctx)
                        try ensureTypeReady(f.type, ctx: &ctx)
                    }
                    if let initDef = obj.initializer {
                        for p in initDef.params {
                            try validatePointerType(p.type, position: .param(callable: "\(objectName).init", name: p.name), isTakes: p.isTakes, ctx: ctx)
                            try ensureTypeReady(p.type, ctx: &ctx)
                        }
                    }
                    for m in obj.rawMethods {
                        for p in m.params {
                            try validatePointerType(p.type, position: .param(callable: "\(objectName).\(m.name)", name: p.name), isTakes: p.isTakes, ctx: ctx)
                            try ensureTypeReady(p.type, ctx: &ctx)
                        }
                        try validatePointerType(m.returnType, position: .returnType(callable: "\(objectName).\(m.name)"), isTakes: false, ctx: ctx)
                        try ensureTypeReady(m.returnType, ctx: &ctx)
                    }
                    for op in obj.rawOperators {
                        for p in op.params {
                            try validatePointerType(p.type, position: .param(callable: "operator \(op.op.rawValue)", name: p.name), isTakes: p.isTakes, ctx: ctx)
                            try ensureTypeReady(p.type, ctx: &ctx)
                        }
                        try validatePointerType(op.returnType, position: .returnType(callable: "operator \(op.op.rawValue)"), isTakes: false, ctx: ctx)
                        try ensureTypeReady(op.returnType, ctx: &ctx)
                    }
                }
            }
        }
        for ext in newExtensions {
            try ctx.withSavedState { ctx in
                for tp in ext.typeParams { ctx.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
                try ensureTypeReady(ext.targetType, ctx: &ctx)
                for (_, assocT) in ext.associatedTypes { try ensureTypeReady(assocT, ctx: &ctx) }
                for m in ext.rawMethods {
                    for p in m.params {
                        try validatePointerType(p.type, position: .param(callable: m.name, name: p.name), isTakes: p.isTakes, ctx: ctx)
                        try ensureTypeReady(p.type, ctx: &ctx)
                    }
                    try validatePointerType(m.returnType, position: .returnType(callable: m.name), isTakes: false, ctx: ctx)
                    try ensureTypeReady(m.returnType, ctx: &ctx)
                }
                for op in ext.rawOperators {
                    for p in op.params {
                        try validatePointerType(p.type, position: .param(callable: "operator \(op.op.rawValue)", name: p.name), isTakes: p.isTakes, ctx: ctx)
                        try ensureTypeReady(p.type, ctx: &ctx)
                    }
                    try validatePointerType(op.returnType, position: .returnType(callable: "operator \(op.op.rawValue)"), isTakes: false, ctx: ctx)
                    try ensureTypeReady(op.returnType, ctx: &ctx)
                }
            }
        }

        // Verify all declared conformances & uniqueness rules
        try verifyAllConformances(
            newtypeNames: raw.newtypeOrder,
            structNames: raw.structOrder,
            unionNames: raw.unionOrder,
            objectNames: raw.objectOrder,
            newExtensions: newExtensions,
            scopeIdx: scopeIdx,
            ctx: &ctx
        )

        // Pass 3.6: Resolve function signatures.
        for funcName in raw.funcOrder {
            let rawFn = raw.funcs[funcName]!
            try validateAnnotations(rawFn.annotations, context: "func '\(funcName)'", isComptime: rawFn.isComptime)
            let resolvedTypeParams = try resolveTypeParamsInRaw(rawFn.typeParams)
            let (resolvedParams, resolvedRet) = try {
                let savedState = ctx.saveState()
                defer { ctx.restoreState(savedState) }
                for tp in resolvedTypeParams { ctx.activeTypeParams[tp.name] = tp.activeEntry }

                var seenParams = Set(resolvedTypeParams.filter(\.isComptime).map(\.name))
                let params = try rawFn.params.map { param in
                    if seenParams.contains(param.name) {
                        throw LilaCompileError.duplicateParameter(param.name)
                    }
                    seenParams.insert(param.name)
                    let t = try resolveTypeWithActiveContext(param.type, allowSelf: false)
                    if t == .void || ctx.env.eraseToRuntimeType(t) == .void {
                        throw LilaCompileError.voidVariable(param.name)
                    }
                    try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "function '\(funcName)'", allowComptimeOnly: rawFn.isComptime)
                    try validatePointerType(t, position: .param(callable: funcName, name: param.name), isTakes: param.isTakes, ctx: ctx)
                    try ensureTypeReady(t, ctx: &ctx)
                    return LilaParam(name: param.name, type: t, isTakes: param.isTakes)
                }
                let ret = try resolveTypeWithActiveContext(rawFn.returnType, allowSelf: false)
                try forbidComptimeOnlyTypeAtRuntime(ret, contextDesc: "function '\(funcName)'", allowComptimeOnly: rawFn.isComptime)
                try validatePointerType(ret, position: .returnType(callable: funcName), isTakes: false, ctx: ctx)
                try ensureTypeReady(ret, ctx: &ctx)
                return (params, ret)
            }()

            let canonicalName: String
            if ctx.env.currentDepth > 0 && ctx.env.hasFunctionInAnyOuterScope(funcName) {
                canonicalName = ctx.env.freshCanonicalName(for: funcName)
            } else {
                canonicalName = funcName
            }
            ctx.env.scopes[scopeIdx].functions[funcName] = CheckedFunctionSig(
                annotations: rawFn.annotations,
                isComptime: rawFn.isComptime,
                canonicalName: canonicalName,
                typeParams: resolvedTypeParams,
                params: resolvedParams,
                returnType: resolvedRet,
                rawBody: resolvedTypeParams.isEmpty ? nil : rawFn.body,
                definingScopeDepth: scopeIdx
            )
        }

        // Pass 3.7: Resolve local function aliases.
        for entry in pendingLocalFunctionAliases {
            guard let sig = ctx.env.scopes[scopeIdx].functions[entry.targetName] else {
                throw LilaCompileError.unresolvedAliasTarget(alias: entry.aliasName, target: entry.targetName)
            }
            ctx.env.scopes[scopeIdx].functionAliases[entry.aliasName] = sig
        }

        // Function constants are now resolvable; complete any instantiation postponed above.
        ctx.deferFunctionConstants = savedDeferFunctionConstants
        if ctx.didDeferInstantiation {
            ctx.didDeferInstantiation = false
            for funcName in raw.funcOrder {
                guard let sig = ctx.env.scopes[scopeIdx].functions[funcName], sig.typeParams.isEmpty else { continue }
                for p in sig.params { try ensureTypeReady(p.type, ctx: &ctx) }
                try ensureTypeReady(sig.returnType, ctx: &ctx)
            }
            for structName in raw.structOrder {
                if let st = ctx.env.scopes[scopeIdx].structs[structName], st.typeParams.isEmpty {
                    for f in st.fields { try ensureTypeReady(f.type, ctx: &ctx) }
                }
            }
            for unionName in raw.unionOrder {
                if let u = ctx.env.scopes[scopeIdx].unions[unionName], u.typeParams.isEmpty {
                    for v in u.variants {
                        for f in v.fields { try ensureTypeReady(f.type, ctx: &ctx) }
                    }
                }
            }
            for objectName in raw.objectOrder {
                if let obj = ctx.env.scopes[scopeIdx].objects[objectName], obj.typeParams.isEmpty {
                    for (_, assocT) in obj.associatedTypes { try ensureTypeReady(assocT, ctx: &ctx) }
                    for f in obj.fields { try ensureTypeReady(f.type, ctx: &ctx) }
                    if let initDef = obj.initializer {
                        for p in initDef.params { try ensureTypeReady(p.type, ctx: &ctx) }
                    }
                    for m in obj.rawMethods {
                        for p in m.params { try ensureTypeReady(p.type, ctx: &ctx) }
                        try ensureTypeReady(m.returnType, ctx: &ctx)
                    }
                    for op in obj.rawOperators {
                        for p in op.params { try ensureTypeReady(p.type, ctx: &ctx) }
                        try ensureTypeReady(op.returnType, ctx: &ctx)
                    }
                }
            }
            for ntName in raw.newtypeOrder {
                if let nt = ctx.env.scopes[scopeIdx].newtypes[ntName] {
                    try ensureTypeReady(nt.immediateUnderlying, ctx: &ctx)
                }
            }
            for gaName in raw.genericAliasOrder {
                if let ga = ctx.env.scopes[scopeIdx].genericAliases[gaName] {
                    try ctx.withSavedState { ctx in
                        for tp in ga.typeParams { ctx.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
                        try ensureTypeReady(ga.target, ctx: &ctx)
                    }
                }
            }
            for ext in newExtensions {
                try ctx.withSavedState { ctx in
                    for tp in ext.typeParams { ctx.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
                    try ensureTypeReady(ext.targetType, ctx: &ctx)
                    for (_, assocT) in ext.associatedTypes { try ensureTypeReady(assocT, ctx: &ctx) }
                    for m in ext.rawMethods {
                        for p in m.params { try ensureTypeReady(p.type, ctx: &ctx) }
                        try ensureTypeReady(m.returnType, ctx: &ctx)
                    }
                    for op in ext.rawOperators {
                        for p in op.params { try ensureTypeReady(p.type, ctx: &ctx) }
                        try ensureTypeReady(op.returnType, ctx: &ctx)
                    }
                }
            }
            for (_, aliasType) in resolvedAliasTypes {
                try ensureTypeReady(aliasType, ctx: &ctx)
            }
        }

        // Pass 4: Type-check and lower statements.
        if isTopLevelProgram {
            var loweredGlobals: [LilaStmt] = []
            for stmt in statements {
                switch stmt {
                case .letDecl, .varDecl:
                    if let lowered = try checkStatement(stmt, ctx: &ctx) {
                        loweredGlobals.append(lowered)
                    }
                default:
                    break
                }
            }
            var loweredDecls: [LilaStmt] = []
            var extIdx = 0
            for stmt in statements {
                switch stmt {
                case .letDecl, .varDecl:
                    continue
                case .extendDecl:
                    let ext = newExtensions[extIdx]
                    extIdx += 1
                    try checkAndLowerExtension(ext, ctx: &ctx)
                default:
                    if let lowered = try checkStatement(stmt, ctx: &ctx) {
                        loweredDecls.append(lowered)
                    }
                }
            }
            let topMonos = ctx.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx) ?? []
            return loweredDecls + topMonos + loweredGlobals
        }

        var loweredStatements: [LilaStmt] = []
        var extIdx = 0
        for stmt in statements {
            if case .extendDecl = stmt {
                let ext = newExtensions[extIdx]
                extIdx += 1
                try checkAndLowerExtension(ext, ctx: &ctx)
                continue
            }
            if let lowered = try checkStatement(stmt, ctx: &ctx) {
                if !isInteractiveRoot, let pendingMonos = ctx.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx), !pendingMonos.isEmpty {
                    loweredStatements.append(contentsOf: pendingMonos)
                }
                loweredStatements.append(lowered)
            } else if !isInteractiveRoot, let pendingMonos = ctx.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx), !pendingMonos.isEmpty {
                loweredStatements.append(contentsOf: pendingMonos)
            }
        }
        let remainingMonos = ctx.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx) ?? []
        if isInteractiveRoot {
            return remainingMonos + loweredStatements
        }
        return loweredStatements + remainingMonos
    }

    private static func validateTypespecExprGenerics(
        _ expr: LilaTypespecExpr,
        activeTypeParams: [String: LilaTypespecExpr?],
        ctx: inout CheckContext
    ) throws {
        switch expr {
        case .named(let name, let args):
            if let def = ctx.env.lookupTypespec(name) {
                guard args.count == def.typeParams.count else {
                    throw LilaCompileError.genericArgumentCountMismatch(
                        name: name,
                        expected: def.typeParams.count,
                        actual: args.count
                    )
                }
                try ctx.withSavedState { ctx in
                    for (k, v) in activeTypeParams { ctx.activeTypeParams[k] = v }
                    for arg in args { try ensureTypeReady(arg, ctx: &ctx) }
                }
            }
        case .behavioral(let members):
            try ctx.withSavedState { ctx in
                for (k, v) in activeTypeParams { ctx.activeTypeParams[k] = v }
                for m in members {
                    switch m {
                    case .associatedType(_, let constraint):
                        if let c = constraint {
                            try validateTypespecExprGenerics(c, activeTypeParams: activeTypeParams, ctx: &ctx)
                        }
                    case .field(_, _, let t):
                        try ensureTypeReady(t, ctx: &ctx)
                    case .method(_, _, _, let params, let ret):
                        for p in params { try ensureTypeReady(p.type, ctx: &ctx) }
                        try ensureTypeReady(ret, ctx: &ctx)
                    case .operatorReq(_, _, let params, let ret):
                        for p in params { try ensureTypeReady(p.type, ctx: &ctx) }
                        try ensureTypeReady(ret, ctx: &ctx)
                    }
                }
            }
        case .intersection(let l, let r), .union(let l, let r):
            try validateTypespecExprGenerics(l, activeTypeParams: activeTypeParams, ctx: &ctx)
            try validateTypespecExprGenerics(r, activeTypeParams: activeTypeParams, ctx: &ctx)
        }
    }

    // MARK: Statement Checking & Lowering

    private static func checkStatement(
        _ stmt: LilaStmt,
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        switch stmt {
        case .importDecl:
            throw LilaCompileError.invalidImport("'import' declarations are only allowed at the top level")

        case .letDecl(let name, let rawType, let valueExpr):
            return try checkVarBinding(name: name, rawType: rawType, valueExpr: valueExpr, isMutable: false, ctx: &ctx)

        case .varDecl(let name, let rawType, let valueExpr):
            return try checkVarBinding(name: name, rawType: rawType, valueExpr: valueExpr, isMutable: true, ctx: &ctx)

        case .assignment(let name, let valueExpr):
            guard let (binding, depth) = ctx.env.lookupVariableWithDepth(name) else {
                throw LilaCompileError.undefinedVariable(name)
            }
            guard binding.isMutable else {
                throw LilaCompileError.cannotAssignToImmutableVariable(name)
            }
            try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: true, ctx: ctx)
            let expectedExprType = binding.type.pointeeType ?? binding.type
            let (checkedVal, valType) = try checkExpr(valueExpr, expectedType: expectedExprType, ctx: &ctx)
            let (finalVal, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: valueExpr,
                loweredValue: checkedVal,
                inferredType: valType,
                targetType: binding.type,
                isMutableBinding: true,
                contextDesc: "assignment to '\(name)'",
                ctx: &ctx
            )
            ctx.movedVariables.remove(VarKey(scopeDepth: depth, name: name))
            return .assignment(name: name, value: finalVal)

        case .memberAssignment(let target, let member, let valueExpr):
            let lvalue = try checkMutableLValue(target, operation: .fieldAssignment(member), ctx: &ctx)
            let targetType = lvalue.type
            if isAbstractType(targetType, ctx: ctx) {
                let caps = capabilities(for: targetType, ctx: ctx)
                guard let fieldCap = caps.fields[member] else {
                    throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
                }
                guard fieldCap.isMutable else {
                    throw LilaCompileError.cannotAssignToImmutableField(type: targetType.descriptionName, field: member)
                }
                let (loweredVal, valType) = try checkExpr(valueExpr, expectedType: fieldCap.type, ctx: &ctx)
                guard isTypeAssignable(valType, to: fieldCap.type) else {
                    throw LilaCompileError.typeMismatch(expected: fieldCap.type.descriptionName, actual: valType.descriptionName)
                }
                let (loweredTarget, _) = try checkExpr(target, expectedType: nil, ctx: &ctx)
                return .memberAssignment(target: loweredTarget, member: member, value: loweredVal)
            }
            if let structDef = try lookupCheckedStruct(for: targetType, ctx: &ctx) {
                guard let fieldDef = structDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
                }
                let expectedFieldExprType = fieldDef.type.pointeeType ?? fieldDef.type
                let (checkedVal, valType) = try checkExpr(valueExpr, expectedType: expectedFieldExprType, ctx: &ctx)
                let (finalVal, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: valueExpr,
                    loweredValue: checkedVal,
                    inferredType: valType,
                    targetType: fieldDef.type,
                    isMutableBinding: true,
                    contextDesc: "field assignment '\(structDef.name).\(member)'",
                    ctx: &ctx
                )
                let (loweredTarget, _) = try checkExpr(target, expectedType: nil, ctx: &ctx)
                return .memberAssignment(target: loweredTarget, member: member, value: finalVal)
            } else if let objDef = try lookupCheckedObject(for: targetType, ctx: &ctx) {
                guard let fieldDef = objDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
                }
                if fieldDef.visibility == .private && ctx.currentObjectType != objDef.name {
                    throw LilaCompileError.inaccessibleMember(type: targetType.descriptionName, member: member)
                }
                if !fieldDef.isMutable && !lvalue.canAssignLetField {
                    throw LilaCompileError.cannotAssignToImmutableField(type: targetType.descriptionName, field: member)
                }
                let expectedFieldExprType = fieldDef.type.pointeeType ?? fieldDef.type
                let (checkedVal, valType) = try checkExpr(valueExpr, expectedType: expectedFieldExprType, ctx: &ctx)
                let (finalVal, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: valueExpr,
                    loweredValue: checkedVal,
                    inferredType: valType,
                    targetType: fieldDef.type,
                    isMutableBinding: true,
                    contextDesc: "field assignment '\(objDef.name).\(member)'",
                    ctx: &ctx
                )
                let (loweredTarget, _) = try checkExpr(target, expectedType: nil, ctx: &ctx)
                return .memberAssignment(target: loweredTarget, member: member, value: finalVal)
            } else {
                throw LilaCompileError.typeMismatch(expected: "struct or object", actual: targetType.descriptionName)
            }

        case .subscriptAssignment(let targetExpr, let indexExpr, let valueExpr):
            _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod("set"), ctx: &ctx)
            let (loweredCall, _) = try checkExpr(
                .methodCall(target: targetExpr, method: "set", args: [LilaCallArg(expr: indexExpr), LilaCallArg(expr: valueExpr)]),
                expectedType: nil,
                ctx: &ctx
            )
            return .expr(loweredCall)

        case .builtInCall(let name, let argExpr):
            try requireEffects(LilaEffectSet(effects: [.ioConsole]), operation: "'\(name)'", ctx: ctx)
            let (loweredArg, argType) = try checkExpr(argExpr, expectedType: nil, ctx: &ctx)
            guard argType != .void && ctx.env.eraseToRuntimeType(argType) != .void else {
                throw LilaCompileError.typeMismatch(expected: "non-Void value", actual: "Void")
            }
            if case .function = ctx.env.eraseToRuntimeType(argType) {
                throw LilaCompileError.typeMismatch(expected: "printable value", actual: argType.descriptionName)
            }
            return .builtInCall(name: name, arg: loweredArg)

        case .ifElse(let condExpr, let thenBranch, let elseBranch):
            let (loweredCond, condType) = try checkExpr(condExpr, expectedType: .bool, ctx: &ctx)
            guard condType == .bool else {
                throw LilaCompileError.typeMismatch(expected: "Bool", actual: condType.descriptionName)
            }
            let beforeBranches = ctx.movedVariables
            ctx.env.pushScope()
            let loweredThen = try checkStatementList(thenBranch, ctx: &ctx)
            ctx.env.popScope()
            let afterThen = ctx.movedVariables.filter { $0.scopeDepth < ctx.env.scopes.count }
            let thenExits = branchAlwaysExits(thenBranch)

            var loweredElse: [LilaStmt]? = nil
            var afterElse = beforeBranches
            var elseExits = false
            if let elseBranch = elseBranch {
                ctx.movedVariables = beforeBranches
                ctx.env.pushScope()
                loweredElse = try checkStatementList(elseBranch, ctx: &ctx)
                ctx.env.popScope()
                afterElse = ctx.movedVariables.filter { $0.scopeDepth < ctx.env.scopes.count }
                elseExits = branchAlwaysExits(elseBranch)
            }
            if thenExits && elseExits {
                ctx.movedVariables = afterThen.intersection(afterElse)
            } else if thenExits {
                ctx.movedVariables = afterElse
            } else if elseExits {
                ctx.movedVariables = afterThen
            } else {
                ctx.movedVariables = afterThen.union(afterElse)
            }
            return .ifElse(cond: loweredCond, thenBranch: loweredThen, elseBranch: loweredElse)

        case .whileLoop(let condExpr, let body):
            let (loweredCond, condType) = try checkExpr(condExpr, expectedType: .bool, ctx: &ctx)
            guard condType == .bool else {
                throw LilaCompileError.typeMismatch(expected: "Bool", actual: condType.descriptionName)
            }
            let beforeLoop = ctx.movedVariables
            let savedLoopCheck = ctx.activeLoopMovedCheck
            ctx.env.pushScope()
            let bodyScopeDepth = ctx.env.scopes.count - 1
            ctx.loopDepth += 1
            ctx.activeLoopMovedCheck = (bodyScopeDepth: bodyScopeDepth, baseline: beforeLoop)
            let loweredBody = try checkStatementList(body, ctx: &ctx)
            ctx.activeLoopMovedCheck = savedLoopCheck
            ctx.loopDepth -= 1
            ctx.env.popScope()
            let afterBody = ctx.movedVariables.filter { $0.scopeDepth < bodyScopeDepth }
            let newlyMovedOuter = afterBody.subtracting(beforeLoop)
            if let movedKey = newlyMovedOuter.sorted(by: { $0.name < $1.name }).first,
               !branchAlwaysExits(body) {
                throw LilaCompileError.pointerError(
                    code: .LP001,
                    message: "variable '\(movedKey.name)' declared outside loop cannot be moved via 'takes' inside the loop without reassignment before the end of the iteration"
                )
            }
            ctx.movedVariables = beforeLoop.union(afterBody)
            return .whileLoop(cond: loweredCond, body: loweredBody)

        case .forLoop(let varName, let startExpr, let endExpr, let body):
            let (loweredStart, startType, loweredEnd, endType) = try checkNumericPair(startExpr, endExpr, expectedHint: nil, ctx: &ctx)
            guard isIntegerOrAbstractInteger(startType, ctx: ctx) else {
                throw LilaCompileError.typeMismatch(expected: "integer", actual: startType.descriptionName)
            }
            guard startType == endType else {
                throw LilaCompileError.typeMismatch(expected: startType.descriptionName, actual: endType.descriptionName)
            }
            let beforeLoop = ctx.movedVariables
            let savedLoopCheck = ctx.activeLoopMovedCheck
            ctx.env.pushScope()
            let scopeIdx = ctx.env.scopes.count - 1
            ctx.env.scopes[scopeIdx].variables[varName] = CheckedVarBinding(type: startType, isMutable: false)
            ctx.loopDepth += 1
            ctx.activeLoopMovedCheck = (bodyScopeDepth: scopeIdx, baseline: beforeLoop)
            let loweredBody = try checkStatementList(body, ctx: &ctx)
            ctx.activeLoopMovedCheck = savedLoopCheck
            ctx.loopDepth -= 1
            ctx.env.popScope()
            let afterBody = ctx.movedVariables.filter { $0.scopeDepth < scopeIdx }
            let newlyMovedOuter = afterBody.subtracting(beforeLoop)
            if let movedKey = newlyMovedOuter.sorted(by: { $0.name < $1.name }).first,
               !branchAlwaysExits(body) {
                throw LilaCompileError.pointerError(
                    code: .LP001,
                    message: "variable '\(movedKey.name)' declared outside loop cannot be moved via 'takes' inside the loop without reassignment before the end of the iteration"
                )
            }
            ctx.movedVariables = beforeLoop.union(afterBody)
            return .forLoop(varName: varName, start: loweredStart, end: loweredEnd, body: loweredBody)

        case .forEachLoop(let varName, let collectionExpr, let body):
            let (checkedColl, collType) = try checkExpr(collectionExpr, expectedType: nil, ctx: &ctx)
            let collVar = ctx.env.freshCanonicalName(for: "$__iter_coll")
            let lenVar = ctx.env.freshCanonicalName(for: "$__iter_len")
            let idxVar = ctx.env.freshCanonicalName(for: "$__iter_idx")

            ctx.env.pushScope()
            let outerScopeIdx = ctx.env.scopes.count - 1
            ctx.env.scopes[outerScopeIdx].variables[collVar] = CheckedVarBinding(type: collType, isMutable: false)

            let checkedCountCall: LilaExpr
            let countType: LilaType
            do {
                (checkedCountCall, countType) = try checkExpr(
                    .methodCall(target: .variable(collVar), method: "count", args: []),
                    expectedType: .int64,
                    ctx: &ctx
                )
            } catch {
                ctx.env.popScope()
                throw error
            }
            guard countType == .int64 else {
                ctx.env.popScope()
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: countType.descriptionName)
            }

            ctx.env.scopes[outerScopeIdx].variables[lenVar] = CheckedVarBinding(type: .int64, isMutable: false)
            ctx.env.scopes[outerScopeIdx].variables[idxVar] = CheckedVarBinding(type: .int64, isMutable: false)

            let checkedGetCall: LilaExpr
            let elemType: LilaType
            do {
                (checkedGetCall, elemType) = try checkExpr(
                    .methodCall(target: .variable(collVar), method: "get", args: [LilaCallArg(expr: .variable(idxVar))]),
                    expectedType: nil,
                    ctx: &ctx
                )
            } catch {
                ctx.env.popScope()
                throw error
            }

            ctx.env.pushScope()
            let bodyScopeIdx = ctx.env.scopes.count - 1
            ctx.env.scopes[bodyScopeIdx].variables[varName] = CheckedVarBinding(type: elemType, isMutable: false)
            ctx.loopDepth += 1
            let loweredBody: [LilaStmt]
            do {
                loweredBody = try checkStatementList(body, ctx: &ctx)
            } catch {
                ctx.loopDepth -= 1
                ctx.env.popScope()
                ctx.env.popScope()
                throw error
            }
            ctx.loopDepth -= 1
            ctx.env.popScope()
            ctx.env.popScope()

            let erasedCollType = ctx.env.eraseToRuntimeType(collType)
            let erasedElemType = ctx.env.eraseToRuntimeType(elemType)
            let loopStmt: LilaStmt = .forLoop(
                varName: idxVar,
                start: .int64(0),
                end: .binary(op: .subtract, lhs: .variable(lenVar), rhs: .int64(1)),
                body: [
                    .letDecl(name: varName, type: erasedElemType, value: checkedGetCall),
                ] + loweredBody
            )
            let guardedLoop: LilaStmt = .ifElse(
                cond: .binary(op: .greaterThan, lhs: .variable(lenVar), rhs: .int64(0)),
                thenBranch: [loopStmt],
                elseBranch: nil
            )
            return .ifElse(
                cond: .boolean(true),
                thenBranch: [
                    .letDecl(name: collVar, type: erasedCollType, value: checkedColl),
                    .letDecl(name: lenVar, type: .int64, value: checkedCountCall),
                    guardedLoop,
                ],
                elseBranch: nil
            )

        case .breakStmt:
            guard ctx.loopDepth > 0 else {
                throw LilaCompileError.invalidControlFlow("break outside of loop")
            }
            return .breakStmt

        case .continueStmt:
            guard ctx.loopDepth > 0 else {
                throw LilaCompileError.invalidControlFlow("continue outside of loop")
            }
            if let loopCheck = ctx.activeLoopMovedCheck {
                let newlyMovedOuter = ctx.movedVariables
                    .filter { $0.scopeDepth < loopCheck.bodyScopeDepth }
                    .subtracting(loopCheck.baseline)
                if let movedKey = newlyMovedOuter.sorted(by: { $0.name < $1.name }).first {
                    throw LilaCompileError.pointerError(
                        code: .LP001,
                        message: "variable '\(movedKey.name)' declared outside loop cannot remain moved at 'continue' without reassignment"
                    )
                }
            }
            return .continueStmt

        case .returnStmt(let expr):
            guard let expectedRet = ctx.currentReturnType else {
                throw LilaCompileError.returnOutsideFunction
            }
            if let expr = expr {
                let expectedExprType = expectedRet.pointeeType ?? expectedRet
                let (checkedExpr, exprType) = try checkExpr(expr, expectedType: expectedExprType, ctx: &ctx)
                let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: expr,
                    loweredValue: checkedExpr,
                    inferredType: exprType,
                    targetType: expectedRet,
                    isMutableBinding: false,
                    contextDesc: "return statement",
                    ctx: &ctx
                )
                return .returnStmt(finalExpr)
            } else {
                guard expectedRet == .void else {
                    throw LilaCompileError.typeMismatch(expected: expectedRet.descriptionName, actual: "Void")
                }
                return .returnStmt(nil)
            }

        case .funcDecl(let annotations, let isComptime, let name, _, _, _, let body):
            let scopeIdx = ctx.env.scopes.count - 1
            guard let sig = ctx.env.scopes[scopeIdx].functions[name] else {
                throw LilaCompileError.undefinedFunction(name)
            }
            return try ctx.withSavedState { ctx in
                let isTopLevelMain = (name == "main" && scopeIdx == 0)
                let defaultEffects: LilaEffectSet = isTopLevelMain ? .all : .none
                ctx.currentReturnType = sig.returnType
                ctx.currentObjectType = nil
                ctx.currentSelfType = nil
                ctx.selfMode = nil
                ctx.loopDepth = 0
                ctx.currentAssociatedTypes = [:]
                ctx.isInExternalExtension = false
                ctx.isInComptimeContext = isComptime
                ctx.currentAllowedEffects = isComptime ? .none : annotations.effectiveEffects(default: defaultEffects)
                ctx.currentIsPure = annotations.isPure

                if !sig.typeParams.isEmpty {
                    // Abstract check generic function body at declaration time.
                    for tp in sig.typeParams { ctx.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
                    ctx.env.pushScope()
                    defer { ctx.env.popScope() }
                    let bodyScopeIdx = ctx.env.scopes.count - 1
                    bindComptimeParams(sig.typeParams, scopeIdx: bodyScopeIdx, ctx: &ctx)
                    ctx.currentParamNames = Set(sig.params.map(\.name))
                    ctx.currentParamScopeDepth = bodyScopeIdx
                    for param in sig.params {
                        let isLocal = param.type.pointerKind?.isLocal ?? false
                        ctx.env.scopes[bodyScopeIdx].variables[param.name] = CheckedVarBinding(type: param.type, isMutable: !isLocal)
                    }
                    _ = try checkStatementList(body, ctx: &ctx)
                    return nil
                }

                ctx.env.pushScope()
                defer { ctx.env.popScope() }
                let bodyScopeIdx = ctx.env.scopes.count - 1
                ctx.currentParamNames = Set(sig.params.map(\.name))
                ctx.currentParamScopeDepth = bodyScopeIdx
                for param in sig.params {
                    let isLocal = param.type.pointerKind?.isLocal ?? false
                    ctx.env.scopes[bodyScopeIdx].variables[param.name] = CheckedVarBinding(type: param.type, isMutable: !isLocal)
                }
                let loweredBody = try checkStatementList(body, ctx: &ctx)
                if isComptime {
                    let storedSig = CheckedFunctionSig(
                        annotations: sig.annotations,
                        isComptime: true,
                        canonicalName: sig.canonicalName,
                        typeParams: sig.typeParams,
                        params: sig.params,
                        returnType: sig.returnType,
                        rawBody: sig.rawBody,
                        comptimeBody: loweredBody,
                        definingScopeDepth: sig.definingScopeDepth
                    )
                    ctx.env.comptimeFunctions[sig.canonicalName] = storedSig
                    return nil
                }
                let erasedParams = sig.params.map { LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTakes: $0.isTakes) }
                let erasedRet = ctx.env.eraseToRuntimeType(sig.returnType)
                return .funcDecl(
                    annotations: annotations,
                    isComptime: false,
                    name: sig.canonicalName,
                    typeParams: [],
                    params: erasedParams,
                    returnType: erasedRet,
                    body: loweredBody
                )
            }

        case .structDecl(let name, _, _, _, _, _):
            let scopeIdx = ctx.env.scopes.count - 1
            guard let def = ctx.env.scopes[scopeIdx].structs[name] else {
                throw LilaCompileError.undefinedType(name)
            }
            if !def.typeParams.isEmpty {
                return nil
            }
            var loweredDeinit: [LilaStmt]? = nil
            if let rawDeinit = def.deinitBody {
                loweredDeinit = try ctx.withSavedState { ctx in
                    ctx.currentReturnType = .void
                    ctx.currentObjectType = nil
                    ctx.currentSelfType = .custom(name)
                    ctx.selfMode = .mutating
                    ctx.loopDepth = 0
                    ctx.currentAllowedEffects = .all
                    ctx.currentIsPure = false
                    ctx.isInComptimeContext = false
                    ctx.env.pushScope()
                    defer { ctx.env.popScope() }
                    let deinitScopeIdx = ctx.env.scopes.count - 1
                    for field in def.fields {
                        ctx.env.scopes[deinitScopeIdx].variables[field.name] = CheckedVarBinding(type: field.type, isMutable: true)
                    }
                    return try checkStatementList(rawDeinit, ctx: &ctx)
                }
            }
            let erasedFields = def.fields.map { LilaStructField(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type)) }
            return .structDecl(name: name, isSealed: false, typeParams: [], conformances: [], fields: erasedFields, deinitBody: loweredDeinit)

        case .unionDecl(let name, _, _, _, _):
            let scopeIdx = ctx.env.scopes.count - 1
            guard let def = ctx.env.scopes[scopeIdx].unions[name] else {
                throw LilaCompileError.undefinedType(name)
            }
            if !def.typeParams.isEmpty {
                return nil
            }
            let erasedVariants = def.variants.map { variant in
                LilaUnionVariant(
                    name: variant.name,
                    fields: variant.fields.map { LilaStructField(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type)) }
                )
            }
            return .unionDecl(name: name, isSealed: false, typeParams: [], conformances: [], variants: erasedVariants)

        case .matchStmt(let subjectExpr, let arms):
            return try checkMatchStatement(subjectExpr: subjectExpr, arms: arms, ctx: &ctx)

        case .objectDecl(let annotations, let name, _, _, _, _, _, _, let originalMethods, let originalOperators):
            let scopeIdx = ctx.env.scopes.count - 1
            guard let def = ctx.env.scopes[scopeIdx].objects[name] else {
                throw LilaCompileError.undefinedType(name)
            }
            let objDefault = annotations.effectiveEffects(default: LilaEffectSet.none)
            let objIsPure = annotations.isPure
            return try ctx.withSavedState { ctx in
                if !def.typeParams.isEmpty {
                    for tp in def.typeParams { ctx.activeTypeParams[tp.name] = tp.activeEntry }
                }
                let selfType: LilaType = def.typeParams.isEmpty
                    ? .custom(name)
                    : .generic(name: name, args: def.typeParams.map { .custom($0.name) })
                ctx.currentAssociatedTypes = def.associatedTypes
                ctx.isInExternalExtension = false
                ctx.isInComptimeContext = false

                // Compile-time parameters are visible (as constants) throughout the abstract body check.
                ctx.env.pushScope()
                defer { ctx.env.popScope() }
                bindComptimeParams(def.typeParams, scopeIdx: ctx.env.scopes.count - 1, ctx: &ctx)

                var loweredFields: [LilaObjectField] = []
                for field in def.fields {
                    var loweredDefault: LilaExpr? = nil
                    if let defaultExpr = field.defaultValue {
                        ctx.currentObjectType = nil
                        ctx.currentSelfType = nil
                        ctx.selfMode = nil
                        ctx.currentAllowedEffects = .none
                        ctx.currentIsPure = true
                        let (checkedDefault, defaultType) = try checkExpr(defaultExpr, expectedType: field.type, ctx: &ctx)
                        guard isTypeAssignable(defaultType, to: field.type) else {
                            throw LilaCompileError.typeMismatch(expected: field.type.descriptionName, actual: defaultType.descriptionName)
                        }
                        loweredDefault = checkedDefault
                    }
                    loweredFields.append(LilaObjectField(
                        visibility: field.visibility,
                        isMutable: field.isMutable,
                        name: field.name,
                        type: ctx.env.eraseToRuntimeType(field.type),
                        defaultValue: loweredDefault
                    ))
                }

                var loweredInit: LilaObjectInit? = nil
                if let initDef = def.initializer {
                    ctx.currentReturnType = .void
                    ctx.currentObjectType = name
                    ctx.currentSelfType = selfType
                    ctx.selfMode = .initializing
                    ctx.loopDepth = 0
                    ctx.currentIsPure = initDef.annotations.isPure || objIsPure
                    ctx.currentAllowedEffects = ctx.currentIsPure ? .none : initDef.annotations.effectiveEffects(default: objDefault)
                    ctx.env.pushScope()
                    defer { ctx.env.popScope() }
                    let initScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentParamNames = Set(initDef.params.map(\.name))
                    ctx.currentParamScopeDepth = initScopeIdx
                    for param in initDef.params {
                        ctx.env.scopes[initScopeIdx].variables[param.name] = CheckedVarBinding(type: param.type, isMutable: true)
                    }
                    let loweredInitBody = try checkStatementList(initDef.body, ctx: &ctx)
                    let erasedInitParams = initDef.params.map {
                        LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type))
                    }
                    loweredInit = LilaObjectInit(
                        annotations: initDef.annotations,
                        visibility: initDef.visibility,
                        params: erasedInitParams,
                        body: loweredInitBody
                    )
                }

                var loweredMethods: [LilaObjectMethod] = []
                for rawMethod in originalMethods {
                    guard let methodDef = def.methods[rawMethod.name] else { continue }
                    ctx.currentReturnType = methodDef.returnType
                    ctx.currentObjectType = name
                    ctx.currentSelfType = selfType
                    ctx.selfMode = methodDef.isMutating ? .mutating : .readOnly
                    ctx.loopDepth = 0
                    ctx.currentIsPure = methodDef.annotations.isPure || objIsPure
                    ctx.currentAllowedEffects = ctx.currentIsPure ? .none : methodDef.annotations.effectiveEffects(default: objDefault)
                    ctx.env.pushScope()
                    defer { ctx.env.popScope() }
                    let mScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentParamNames = Set(methodDef.params.map(\.name))
                    ctx.currentParamScopeDepth = mScopeIdx
                    for param in methodDef.params {
                        ctx.env.scopes[mScopeIdx].variables[param.name] = CheckedVarBinding(type: param.type, isMutable: true)
                    }
                    let loweredBody = try checkStatementList(methodDef.body, ctx: &ctx)
                    let erasedParams = methodDef.params.map {
                        LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type))
                    }
                    loweredMethods.append(LilaObjectMethod(
                        annotations: methodDef.annotations,
                        visibility: methodDef.visibility,
                        isMutating: methodDef.isMutating,
                        name: methodDef.name,
                        params: erasedParams,
                        returnType: ctx.env.eraseToRuntimeType(methodDef.returnType),
                        body: loweredBody
                    ))
                }

                var loweredOpMethods: [LilaObjectMethod] = []
                for rawOp in originalOperators {
                    let key = OperatorKey(op: rawOp.op, arity: rawOp.params.count)
                    guard let opDef = def.operators[key] else { continue }
                    ctx.currentReturnType = opDef.returnType
                    ctx.currentObjectType = name
                    ctx.currentSelfType = selfType
                    ctx.selfMode = nil
                    ctx.loopDepth = 0
                    ctx.currentIsPure = opDef.annotations.isPure || objIsPure
                    ctx.currentAllowedEffects = ctx.currentIsPure ? .none : opDef.annotations.effectiveEffects(default: objDefault)
                    ctx.env.pushScope()
                    defer { ctx.env.popScope() }
                    let oScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentParamNames = Set(opDef.params.map(\.name))
                    ctx.currentParamScopeDepth = oScopeIdx
                    for param in opDef.params {
                        ctx.env.scopes[oScopeIdx].variables[param.name] = CheckedVarBinding(type: param.type, isMutable: true)
                    }
                    let loweredBody = try checkStatementList(opDef.body, ctx: &ctx)
                    if def.typeParams.isEmpty {
                        loweredOpMethods.append(lowerObjectOperatorToMethod(opDef, selfType: selfType, env: ctx.env, checkedBody: loweredBody))
                    }
                }

                if !def.typeParams.isEmpty {
                    return nil
                }
                return .objectDecl(
                    annotations: annotations,
                    name: name,
                    isSealed: false,
                    typeParams: [],
                    conformances: [],
                    associatedTypes: [],
                    fields: loweredFields,
                    initializer: loweredInit,
                    methods: loweredMethods + loweredOpMethods,
                    operators: []
                )
            }

        case .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl, .extendDecl:
            return nil

        case .comptimeBlock(let body):
            ctx.env.pushScope()
            defer { ctx.env.popScope() }
            let loweredBody = try ctx.withSavedState { ctx -> [LilaStmt] in
                if !ctx.isInComptimeContext {
                    ctx.currentReturnType = nil
                    ctx.loopDepth = 0
                }
                ctx.isInComptimeContext = true
                ctx.currentAllowedEffects = .none
                ctx.currentIsPure = false
                return try checkStatementList(body, ctx: &ctx)
            }
            return .comptimeBlock(loweredBody)

        case .expr(let expr):
            let (loweredExpr, _) = try checkExpr(expr, expectedType: nil, ctx: &ctx)
            return .expr(loweredExpr)
        }
    }

    private static func lowerObjectOperatorToMethod(
        _ opDef: LilaOperatorDecl,
        selfType: LilaType,
        env: LilaTypeEnv,
        checkedBody: [LilaStmt]
    ) -> LilaObjectMethod {
        let erasedSelf = env.eraseToRuntimeType(selfType)
        let erasedRet = env.eraseToRuntimeType(opDef.returnType)
        let methodName = objectOperatorMethodName(op: opDef.op, arity: opDef.params.count)
        if opDef.params.count == 1 {
            let p0 = opDef.params[0]
            let prefix: LilaStmt = .varDecl(name: p0.name, type: erasedSelf, value: .selfRef)
            return LilaObjectMethod(
                annotations: opDef.annotations,
                visibility: opDef.visibility,
                isMutating: false,
                name: methodName,
                params: [],
                returnType: erasedRet,
                body: [prefix] + checkedBody
            )
        } else {
            let selfIdx = (opDef.params[0].type == selfType) ? 0 : 1
            let otherIdx = 1 - selfIdx
            let selfParam = opDef.params[selfIdx]
            let otherParam = opDef.params[otherIdx]
            let prefix: LilaStmt = .varDecl(name: selfParam.name, type: erasedSelf, value: .selfRef)
            return LilaObjectMethod(
                annotations: opDef.annotations,
                visibility: opDef.visibility,
                isMutating: false,
                name: methodName,
                params: [LilaParam(name: otherParam.name, type: env.eraseToRuntimeType(otherParam.type))],
                returnType: erasedRet,
                body: [prefix] + checkedBody
            )
        }
    }

    static func objectOperatorMethodName(op: LilaOperatorSymbol, arity: Int) -> String {
        "__op_\(op.mangledName)_\(arity)"
    }

    static func extMethodFuncName(target: LilaType, method: String) -> String {
        "__ext_\(mangleType(target))_\(method)"
    }

    static func extOperatorFuncName(target: LilaType, op: LilaOperatorSymbol, arity: Int) -> String {
        "__op_ext_\(mangleType(target))_\(op.mangledName)_\(arity)"
    }

    private static func checkAndLowerExtension(_ ext: CheckedExtensionDef, ctx: inout CheckContext) throws {
        try ctx.withSavedState { ctx in
            for tp in ext.typeParams { ctx.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
            ctx.currentObjectType = nil
            ctx.currentSelfType = ext.targetType
            ctx.currentAssociatedTypes = ext.associatedTypes
            ctx.isInExternalExtension = true
            ctx.loopDepth = 0

            for methodDef in ext.rawMethods {
                ctx.currentReturnType = methodDef.returnType
                ctx.selfMode = .readOnly
                ctx.isInComptimeContext = false
                ctx.currentIsPure = methodDef.annotations.isPure
                ctx.currentAllowedEffects = methodDef.annotations.effectiveEffects(default: .none)
                ctx.env.pushScope()
                defer { ctx.env.popScope() }
                let mScopeIdx = ctx.env.scopes.count - 1
                ctx.currentParamNames = Set(methodDef.params.map(\.name))
                ctx.currentParamScopeDepth = mScopeIdx
                for param in methodDef.params {
                    ctx.env.scopes[mScopeIdx].variables[param.name] = CheckedVarBinding(type: param.type, isMutable: true)
                }
                let loweredBody = try checkStatementList(methodDef.body, ctx: &ctx)

                if ext.typeParams.isEmpty {
                    let fnName = extMethodFuncName(target: ext.targetType, method: methodDef.name)
                    if !ctx.env.instantiatedExtMethods.contains(fnName) {
                        ctx.env.instantiatedExtMethods.insert(fnName)
                        let erasedTarget = ctx.env.eraseToRuntimeType(ext.targetType)
                        let erasedParams = methodDef.params.map {
                            LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type))
                        }
                        let erasedRet = ctx.env.eraseToRuntimeType(methodDef.returnType)
                        let rewrittenBody = replaceSelfRef(in: loweredBody, withVar: "$__self")
                        ctx.emittedMonoDeclsByDepth[ext.definingScopeDepth, default: []].append(
                            .funcDecl(
                                annotations: methodDef.annotations,
                                isComptime: false,
                                name: fnName,
                                typeParams: [],
                                params: [LilaParam(name: "$__self", type: erasedTarget)] + erasedParams,
                                returnType: erasedRet,
                                body: rewrittenBody
                            )
                        )
                    }
                }
            }

            for opDef in ext.rawOperators {
                ctx.currentReturnType = opDef.returnType
                ctx.selfMode = nil
                ctx.isInComptimeContext = false
                ctx.currentIsPure = opDef.annotations.isPure
                ctx.currentAllowedEffects = opDef.annotations.effectiveEffects(default: .none)
                ctx.env.pushScope()
                defer { ctx.env.popScope() }
                let oScopeIdx = ctx.env.scopes.count - 1
                ctx.currentParamNames = Set(opDef.params.map(\.name))
                ctx.currentParamScopeDepth = oScopeIdx
                for param in opDef.params {
                    ctx.env.scopes[oScopeIdx].variables[param.name] = CheckedVarBinding(type: param.type, isMutable: true)
                }
                let loweredBody = try checkStatementList(opDef.body, ctx: &ctx)

                if ext.typeParams.isEmpty {
                    let fnName = extOperatorFuncName(target: ext.targetType, op: opDef.op, arity: opDef.params.count)
                    if !ctx.env.instantiatedExtOperators.contains(fnName) {
                        ctx.env.instantiatedExtOperators.insert(fnName)
                        let erasedParams = opDef.params.map {
                            LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type))
                        }
                        let erasedRet = ctx.env.eraseToRuntimeType(opDef.returnType)
                        ctx.emittedMonoDeclsByDepth[ext.definingScopeDepth, default: []].append(
                            .funcDecl(
                                annotations: opDef.annotations,
                                isComptime: false,
                                name: fnName,
                                typeParams: [],
                                params: erasedParams,
                                returnType: erasedRet,
                                body: loweredBody
                            )
                        )
                    }
                }
            }
        }
    }

    private static func checkVarBinding(
        name: String,
        rawType: LilaType?,
        valueExpr: LilaExpr,
        isMutable: Bool,
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        let scopeIdx = ctx.env.scopes.count - 1
        if LilaType.builtInTypeNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInType(name)
        }
        if LilaType.builtInTypespecNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInTypespec(name)
        }
        if ctx.env.scopes[scopeIdx].variables[name] != nil {
            throw LilaCompileError.duplicateVariable(name)
        }
        let resolvedAnnotation: LilaType? = try rawType.map { rawT in
            let r = try ctx.env.resolveType(rawT, activeTypeParams: ctx.activeTypeParams)
            let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
            let assocResolved = try resolveAssociatedType(selfResolved, ctx: ctx)
            return try substituteType(assocResolved, map: [:], selfType: ctx.currentSelfType, ctx: ctx)
        }
        if let t = resolvedAnnotation {
            if t == .void || ctx.env.eraseToRuntimeType(t) == .void {
                throw LilaCompileError.voidVariable(name)
            }
            try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "variable '\(name)'", allowComptimeOnly: ctx.isInComptimeContext)
            try validatePointerType(t, position: .variable(name: name), isTakes: false, ctx: ctx)
            try ensureTypeReady(t, ctx: &ctx)
        }
        let expectedExprType = resolvedAnnotation?.pointeeType ?? resolvedAnnotation
        let (checkedVal, inferredType) = try checkExpr(valueExpr, expectedType: expectedExprType, ctx: &ctx)
        let (loweredVal, finalType, localOrigin) = try checkAndLowerPointerValueTransfer(
            rawValueExpr: valueExpr,
            loweredValue: checkedVal,
            inferredType: inferredType,
            targetType: resolvedAnnotation,
            isMutableBinding: isMutable,
            contextDesc: "variable '\(name)'",
            ctx: &ctx
        )
        if resolvedAnnotation == nil {
            if finalType == .void || ctx.env.eraseToRuntimeType(finalType) == .void {
                throw LilaCompileError.voidVariable(name)
            }
            try forbidComptimeOnlyTypeAtRuntime(finalType, contextDesc: "variable '\(name)'", allowComptimeOnly: ctx.isInComptimeContext)
        }

        ctx.env.scopes[scopeIdx].variables[name] = CheckedVarBinding(type: finalType, isMutable: isMutable, localOrigin: localOrigin)
        let erasedType = ctx.env.eraseToRuntimeType(finalType)
        return isMutable
            ? .varDecl(name: name, type: erasedType, value: loweredVal)
            : .letDecl(name: name, type: erasedType, value: loweredVal)
    }

    // MARK: Mutability Verification

    private enum LValueOperation {
        case fieldAssignment(String)
        case mutatingMethod(String)
    }

    private static func checkMutableLValue(
        _ target: LilaExpr,
        operation: LValueOperation,
        ctx: inout CheckContext
    ) throws -> LValueInfo {
        switch target {
        case .selfRef:
            guard let selfMode = ctx.selfMode, let selfType = ctx.currentSelfType else {
                throw LilaCompileError.selfOutsideObject
            }
            switch operation {
            case .fieldAssignment(let member):
                guard selfMode != .readOnly else {
                    throw LilaCompileError.mutatingInNonMutatingMethod(member: member)
                }
                if ctx.currentIsPure && selfMode != .initializing {
                    throw LilaCompileError.pureViolation(reason: "pure function cannot mutate 'self' field '\(member)'")
                }
                return LValueInfo(type: selfType, canAssignLetField: selfMode == .initializing)
            case .mutatingMethod(let method):
                guard selfMode != .readOnly else {
                    throw LilaCompileError.mutatingInNonMutatingMethod(member: method)
                }
                if ctx.currentIsPure {
                    throw LilaCompileError.pureViolation(reason: "pure function cannot call mutating method '\(method)' on 'self'")
                }
                return LValueInfo(type: selfType, canAssignLetField: false)
            }

        case .variable(let name):
            guard let (binding, depth) = ctx.env.lookupVariableWithDepth(name) else {
                throw LilaCompileError.undefinedVariable(name)
            }
            if ctx.movedVariables.contains(VarKey(scopeDepth: depth, name: name)) {
                throw LilaCompileError.pointerError(code: .LP001, message: "use of moved variable '\(name)' after 'takes'")
            }
            if case .pointer(let ptrKind, let pointee) = binding.type {
                guard ptrKind.isMutable else {
                    throw LilaCompileError.pointerError(
                        code: .LP003,
                        message: "cannot mutate through read-only pointer '\(name)' ('\(ptrKind.modifierDescription)')"
                    )
                }
                try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: true, ctx: ctx)
                return LValueInfo(type: pointee, canAssignLetField: false)
            }
            guard binding.isMutable else {
                throw LilaCompileError.cannotAssignToImmutableVariable(name)
            }
            try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: true, ctx: ctx)
            return LValueInfo(type: binding.type, canAssignLetField: false)

        case .memberAccess(let innerTarget, let member):
            // Check if the field itself is a mutable pointer accessed through a read-only container
            let innerInfo: LValueInfo
            do {
                innerInfo = try checkMutableLValue(innerTarget, operation: operation, ctx: &ctx)
            } catch let outerErr {
                if let (innerExpr, innerType) = try? checkExpr(innerTarget, expectedType: nil, ctx: &ctx) {
                    _ = innerExpr
                    let derefType = innerType.pointeeType ?? innerType
                    if let st = try? lookupCheckedStruct(for: derefType, ctx: &ctx),
                       let f = st.fields.first(where: { $0.name == member }),
                       case .pointer(let pKind, let pointee) = f.type {
                        if !pKind.isMutable {
                            throw LilaCompileError.pointerError(
                                code: .LP003,
                                message: "cannot mutate through read-only pointer field '\(member)' ('\(pKind.modifierDescription)')"
                            )
                        }
                        return LValueInfo(type: pointee, canAssignLetField: false)
                    }
                    if let obj = try? lookupCheckedObject(for: derefType, ctx: &ctx),
                       let f = obj.fields.first(where: { $0.name == member }),
                       case .pointer(let pKind, let pointee) = f.type {
                        if f.visibility == .private && ctx.currentObjectType != obj.name {
                            throw LilaCompileError.inaccessibleMember(type: derefType.descriptionName, member: member)
                        }
                        if !pKind.isMutable {
                            throw LilaCompileError.pointerError(
                                code: .LP003,
                                message: "cannot mutate through read-only pointer field '\(member)' ('\(pKind.modifierDescription)')"
                            )
                        }
                        return LValueInfo(type: pointee, canAssignLetField: false)
                    }
                }
                throw outerErr
            }
            if isAbstractType(innerInfo.type, ctx: ctx) {
                let caps = capabilities(for: innerInfo.type, ctx: ctx)
                guard let fieldCap = caps.fields[member] else {
                    throw LilaCompileError.undefinedMember(type: innerInfo.type.descriptionName, member: member)
                }
                if case .pointer(let pKind, let pointee) = fieldCap.type {
                    guard pKind.isMutable else {
                        throw LilaCompileError.pointerError(
                            code: .LP003,
                            message: "cannot mutate through read-only pointer field '\(member)'"
                        )
                    }
                    return LValueInfo(type: pointee, canAssignLetField: false)
                }
                guard fieldCap.isMutable || innerInfo.canAssignLetField else {
                    throw LilaCompileError.cannotAssignToImmutableField(type: innerInfo.type.descriptionName, field: member)
                }
                return LValueInfo(type: fieldCap.type, canAssignLetField: false)
            }
            if let structDef = try lookupCheckedStruct(for: innerInfo.type, ctx: &ctx) {
                guard let fieldDef = structDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: innerInfo.type.descriptionName, member: member)
                }
                if case .pointer(let pKind, let pointee) = fieldDef.type {
                    guard pKind.isMutable else {
                        throw LilaCompileError.pointerError(
                            code: .LP003,
                            message: "cannot mutate through read-only pointer field '\(member)'"
                        )
                    }
                    return LValueInfo(type: pointee, canAssignLetField: false)
                }
                return LValueInfo(type: fieldDef.type, canAssignLetField: false)
            } else if let objDef = try lookupCheckedObject(for: innerInfo.type, ctx: &ctx) {
                guard let fieldDef = objDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: innerInfo.type.descriptionName, member: member)
                }
                if fieldDef.visibility == .private && ctx.currentObjectType != objDef.name {
                    throw LilaCompileError.inaccessibleMember(type: innerInfo.type.descriptionName, member: member)
                }
                if case .pointer(let pKind, let pointee) = fieldDef.type {
                    guard pKind.isMutable else {
                        throw LilaCompileError.pointerError(
                            code: .LP003,
                            message: "cannot mutate through read-only pointer field '\(member)'"
                        )
                    }
                    return LValueInfo(type: pointee, canAssignLetField: false)
                }
                guard fieldDef.isMutable || innerInfo.canAssignLetField else {
                    throw LilaCompileError.cannotAssignToImmutableField(type: innerInfo.type.descriptionName, field: member)
                }
                return LValueInfo(type: fieldDef.type, canAssignLetField: false)
            } else {
                throw LilaCompileError.typeMismatch(expected: "struct or object", actual: innerInfo.type.descriptionName)
            }

        default:
            switch operation {
            case .fieldAssignment:
                throw LilaCompileError.cannotMutateTemporary(method: "assignment")
            case .mutatingMethod(let method):
                throw LilaCompileError.cannotMutateTemporary(method: method)
            }
        }
    }

    // MARK: Expression Checking & Lowering

    private static func isAbstractType(_ type: LilaType, ctx: CheckContext) -> Bool {
        switch type {
        case .custom(let name):
            return ctx.activeTypeParams[name] != nil
        case .associated(let base, _):
            return isAbstractType(base, ctx: ctx)
        default:
            return false
        }
    }

    private static func isNumericOrAbstractNumeric(_ type: LilaType, ctx: CheckContext) -> Bool {
        if type.isNumeric { return true }
        if isAbstractType(type, ctx: ctx) {
            return capabilities(for: type, ctx: ctx).isNumeric
        }
        return false
    }

    private static func isIntegerOrAbstractInteger(_ type: LilaType, ctx: CheckContext) -> Bool {
        if type.isInteger { return true }
        if isAbstractType(type, ctx: ctx) {
            return capabilities(for: type, ctx: ctx).isInteger
        }
        return false
    }

    private static func isSignedNumericOrAbstract(_ type: LilaType, ctx: CheckContext) -> Bool {
        if type.isSignedInteger || type.isFloat { return true }
        if isAbstractType(type, ctx: ctx) {
            let caps = capabilities(for: type, ctx: ctx)
            return caps.isSignedInteger || caps.isFloat
        }
        return false
    }

    private static func isUntypedNumericExpr(_ expr: LilaExpr) -> Bool {
        switch expr {
        case .intLiteral, .floatLiteral:
            return true
        case .unary(.negate, let inner):
            return isUntypedNumericExpr(inner)
        case .binary(let op, let lhs, let rhs):
            switch op {
            case .add, .subtract, .multiply, .divide:
                return isUntypedNumericExpr(lhs) && isUntypedNumericExpr(rhs)
            default:
                return false
            }
        default:
            return false
        }
    }

    private static func checkNumericPair(
        _ lhsExpr: LilaExpr,
        _ rhsExpr: LilaExpr,
        expectedHint: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType, LilaExpr, LilaType) {
        let lhsUntyped = isUntypedNumericExpr(lhsExpr)
        let rhsUntyped = isUntypedNumericExpr(rhsExpr)

        if !lhsUntyped && rhsUntyped {
            let (lExpr, lType) = try checkExpr(lhsExpr, expectedType: nil, ctx: &ctx)
            let hint = isNumericOrAbstractNumeric(lType, ctx: ctx) ? lType : expectedHint
            let (rExpr, rType) = try checkExpr(rhsExpr, expectedType: hint, ctx: &ctx)
            return (lExpr, lType, rExpr, rType)
        } else if lhsUntyped && !rhsUntyped {
            let (rExpr, rType) = try checkExpr(rhsExpr, expectedType: nil, ctx: &ctx)
            let hint = isNumericOrAbstractNumeric(rType, ctx: ctx) ? rType : expectedHint
            let (lExpr, lType) = try checkExpr(lhsExpr, expectedType: hint, ctx: &ctx)
            return (lExpr, lType, rExpr, rType)
        } else if lhsUntyped && rhsUntyped {
            let hint = (expectedHint.map { isNumericOrAbstractNumeric($0, ctx: ctx) } == true) ? expectedHint : nil
            let (lExpr, lType) = try checkExpr(lhsExpr, expectedType: hint, ctx: &ctx)
            let (rExpr, rType) = try checkExpr(rhsExpr, expectedType: hint, ctx: &ctx)
            return (lExpr, lType, rExpr, rType)
        } else {
            let (lExpr, lType) = try checkExpr(lhsExpr, expectedType: nil, ctx: &ctx)
            let (rExpr, rType) = try checkExpr(rhsExpr, expectedType: nil, ctx: &ctx)
            return (lExpr, lType, rExpr, rType)
        }
    }

    static func checkExpr(
        _ expr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        switch expr {
        case .intLiteral(let raw):
            if let exp = expectedType, isAbstractType(exp, ctx: ctx) {
                let caps = capabilities(for: exp, ctx: ctx)
                if caps.isInteger {
                    if caps.isUnsignedInteger {
                        guard UInt64(raw) != nil else {
                            throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: exp.descriptionName)
                        }
                    } else if Int64(raw) == nil && UInt64(raw) == nil {
                        throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: exp.descriptionName)
                    }
                    return (.intLiteral(raw), exp)
                }
            }
            let targetType = (expectedType?.isInteger == true) ? expectedType! : .int64
            switch targetType {
            case .int16:
                guard let v = Int16(raw) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.int16(v), .int16)
            case .int32:
                guard let v = Int32(raw) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.int32(v), .int32)
            case .int64:
                guard let v = Int64(raw) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.int64(v), .int64)
            case .uint16:
                guard let v = UInt16(raw) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.uint16(v), .uint16)
            case .uint32:
                guard let v = UInt32(raw) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.uint32(v), .uint32)
            case .uint64:
                guard let v = UInt64(raw) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.uint64(v), .uint64)
            default:
                guard let v = Int64(raw) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: "Int64")
                }
                return (.int64(v), .int64)
            }

        case .floatLiteral(let raw):
            if let exp = expectedType, isAbstractType(exp, ctx: ctx) {
                let caps = capabilities(for: exp, ctx: ctx)
                if caps.isFloat {
                    guard let d = Double(raw), d.isFinite else {
                        throw LilaCompileError.invalidFloatLiteral(raw)
                    }
                    return (.floatLiteral(raw), exp)
                }
            }
            if expectedType == .float32 {
                guard let f = Float(raw), f.isFinite else {
                    throw LilaCompileError.invalidFloatLiteral(raw)
                }
                return (.float32(f), .float32)
            } else {
                guard let d = Double(raw), d.isFinite else {
                    throw LilaCompileError.invalidFloatLiteral(raw)
                }
                return (.float64(d), .float64)
            }

        case .int16(let v): return (.int16(v), .int16)
        case .int32(let v): return (.int32(v), .int32)
        case .int64(let v): return (.int64(v), .int64)
        case .uint16(let v): return (.uint16(v), .uint16)
        case .uint32(let v): return (.uint32(v), .uint32)
        case .uint64(let v): return (.uint64(v), .uint64)
        case .float32(let v): return (.float32(v), .float32)
        case .float64(let v): return (.float64(v), .float64)

        case .numericConvert(let target, let inner):
            let (checkedInner, _) = try checkExpr(inner, expectedType: nil, ctx: &ctx)
            return (.numericConvert(target: target, expr: checkedInner), target)

        case .string(let s):
            return (.string(s), .string)

        case .boolean(let b):
            return (.boolean(b), .bool)

        case .variable(let name):
            if let (binding, depth) = ctx.env.lookupVariableWithDepth(name) {
                if ctx.movedVariables.contains(VarKey(scopeDepth: depth, name: name)) {
                    throw LilaCompileError.pointerError(
                        code: .LP001,
                        message: "use of moved variable '\(name)' after 'takes'"
                    )
                }
                try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: false, ctx: ctx)
                return (.variable(name), binding.type)
            }
            // A bare named function used as a value (no special syntax required).
            if let fn = ctx.env.lookupFunctionOrAlias(name) {
                guard fn.typeParams.isEmpty else {
                    throw LilaCompileError.typeMismatch(expected: "non-generic function", actual: "generic function '\(name)'")
                }
                if fn.isComptime && !ctx.isInComptimeContext {
                    throw LilaCompileError.comptimeUnsupportedOperation(
                        "compile-time function '\(name)' cannot be used as a runtime value"
                    )
                }
                let fnEff = effectiveEffects(for: fn)
                let fnType = LilaType.function(
                    params: fn.params.map(\.type),
                    returnType: fn.returnType,
                    effects: fnEff,
                    isPure: fn.annotations.isPure
                )
                return (.functionRef(fn.canonicalName), fnType)
            }
            if let (uDef, variant) = try resolveUnqualifiedVariant(name: name, expectedType: expectedType, ctx: &ctx) {
                return try checkUnionVariantConstruction(
                    unionDef: uDef,
                    variant: variant,
                    explicitTypeArgs: nil,
                    args: [],
                    expectedType: expectedType,
                    ctx: &ctx
                )
            }
            throw LilaCompileError.undefinedVariable(name)

        case .functionRef(let canonical):
            guard let fn = ctx.env.lookupFunctionByCanonical(canonical) else {
                throw LilaCompileError.undefinedFunction(canonical)
            }
            if fn.isComptime && !ctx.isInComptimeContext {
                throw LilaCompileError.comptimeUnsupportedOperation(
                    "compile-time function '\(canonical)' cannot be used as a runtime value"
                )
            }
            let fnEff = effectiveEffects(for: fn)
            let fnType = LilaType.function(
                params: fn.params.map(\.type),
                returnType: fn.returnType,
                effects: fnEff,
                isPure: fn.annotations.isPure
            )
            return (expr, fnType)

        case .callValue(let calleeExpr, let args):
            let (loweredCallee, calleeType) = try checkExpr(calleeExpr, expectedType: nil, ctx: &ctx)
            guard case .function(let paramTypes, let returnType, let effects, let isPure) = calleeType else {
                throw LilaCompileError.typeMismatch(expected: "function", actual: calleeType.descriptionName)
            }
            try requireEffects(effects, operation: "calling function value", ctx: ctx)
            try requirePureCall(calleeIsPure: isPure, operation: "function value", ctx: ctx)
            if let label = args.first(where: { $0.label != nil })?.label {
                throw LilaCompileError.typeMismatch(expected: "unlabeled argument (function types have no parameter names)", actual: label)
            }
            let params = paramTypes.enumerated().map { LilaParam(name: "_\($0.offset)", type: $0.element) }
            let loweredArgs = try checkCallArguments(args, params: params, ctx: &ctx)
            // A compile-time function argument is known statically: call it directly (no indirection).
            if case .functionRef(let canonical) = loweredCallee {
                return (.call(name: canonical, args: loweredArgs), returnType)
            }
            return (.callValue(callee: loweredCallee, args: loweredArgs), returnType)

        case .selfRef:
            guard let selfType = ctx.currentSelfType, ctx.selfMode != nil else {
                throw LilaCompileError.selfOutsideObject
            }
            return (.selfRef, selfType)

        case .unary(let op, let operandExpr):
            switch op {
            case .not:
                let (loweredOperand, operandType) = try checkExpr(operandExpr, expectedType: .bool, ctx: &ctx)
                if let custom = try resolveCustomUnaryOperator(op: .not, operandExpr: loweredOperand, operandType: operandType, ctx: &ctx) {
                    return custom
                }
                guard operandType == .bool || (isAbstractType(operandType, ctx: ctx) && capabilities(for: operandType, ctx: ctx).isBool) else {
                    throw LilaCompileError.typeMismatch(expected: "Bool", actual: operandType.descriptionName)
                }
                return (.unary(op: .not, expr: loweredOperand), operandType)

            case .negate:
                if case .intLiteral(let raw) = operandExpr, !raw.hasPrefix("-") {
                    if expectedType == nil || expectedType!.isSignedInteger || expectedType!.isUnsignedInteger {
                        return try checkExpr(.intLiteral("-" + raw), expectedType: expectedType, ctx: &ctx)
                    }
                    if let exp = expectedType, isAbstractType(exp, ctx: ctx), capabilities(for: exp, ctx: ctx).isInteger {
                        return try checkExpr(.intLiteral("-" + raw), expectedType: exp, ctx: &ctx)
                    }
                }
                let (loweredOperand, operandType) = try checkExpr(operandExpr, expectedType: expectedType, ctx: &ctx)
                if let custom = try resolveCustomUnaryOperator(op: .subtract, operandExpr: loweredOperand, operandType: operandType, ctx: &ctx) {
                    return custom
                }
                guard isSignedNumericOrAbstract(operandType, ctx: ctx) else {
                    throw LilaCompileError.typeMismatch(expected: "signed numeric type", actual: operandType.descriptionName)
                }
                return (.unary(op: .negate, expr: loweredOperand), operandType)
            }

        case .binary(let op, let lhsExpr, let rhsExpr):
            switch op {
            case .add, .subtract, .multiply, .divide:
                let (lExpr, lType, rExpr, rType) = try checkNumericPair(lhsExpr, rhsExpr, expectedHint: expectedType, ctx: &ctx)
                if let custom = try resolveCustomBinaryOperator(op: LilaOperatorSymbol(binaryOp: op), lhs: lExpr, lhsType: lType, rhs: rExpr, rhsType: rType, ctx: &ctx) {
                    return custom
                }
                guard isNumericOrAbstractNumeric(lType, ctx: ctx) && isNumericOrAbstractNumeric(rType, ctx: ctx) else {
                    if !isNumericOrAbstractNumeric(lType, ctx: ctx) {
                        throw LilaCompileError.typeMismatch(expected: "numeric", actual: lType.descriptionName)
                    } else {
                        throw LilaCompileError.typeMismatch(expected: lType.descriptionName, actual: rType.descriptionName)
                    }
                }
                guard lType == rType else {
                    throw LilaCompileError.mixedTypeArithmetic(
                        op: op.symbol,
                        lhs: lType.descriptionName,
                        rhs: rType.descriptionName
                    )
                }
                return (.binary(op: op, lhs: lExpr, rhs: rExpr), lType)

            case .concat:
                let (lExpr, lType) = try checkExpr(lhsExpr, expectedType: nil, ctx: &ctx)
                let (rExpr, rType) = try checkExpr(rhsExpr, expectedType: nil, ctx: &ctx)
                if let custom = try resolveCustomBinaryOperator(op: .concat, lhs: lExpr, lhsType: lType, rhs: rExpr, rhsType: rType, ctx: &ctx) {
                    return custom
                }
                guard lType == .string else {
                    throw LilaCompileError.typeMismatch(expected: "String", actual: lType.descriptionName)
                }
                guard rType == .string else {
                    throw LilaCompileError.typeMismatch(expected: "String", actual: rType.descriptionName)
                }
                return (.binary(op: .concat, lhs: lExpr, rhs: rExpr), .string)

            case .equal, .notEqual:
                let (lExpr, lType, rExpr, rType) = try checkEqualityPair(lhsExpr, rhsExpr, ctx: &ctx)
                if let custom = try resolveCustomBinaryOperator(op: LilaOperatorSymbol(binaryOp: op), lhs: lExpr, lhsType: lType, rhs: rExpr, rhsType: rType, ctx: &ctx) {
                    return custom
                }
                guard lType != .void && ctx.env.eraseToRuntimeType(lType) != .void else {
                    throw LilaCompileError.typeMismatch(expected: "non-Void value", actual: "Void")
                }
                if containsFunctionType(lType, env: ctx.env) || containsComptimeOnlyType(lType) {
                    throw LilaCompileError.typeMismatch(expected: "comparable value (function equality is not supported)", actual: lType.descriptionName)
                }
                guard lType == rType else {
                    throw LilaCompileError.typeMismatch(expected: lType.descriptionName, actual: rType.descriptionName)
                }
                return (.binary(op: op, lhs: lExpr, rhs: rExpr), .bool)

            case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
                let (lExpr, lType, rExpr, rType) = try checkNumericPair(lhsExpr, rhsExpr, expectedHint: nil, ctx: &ctx)
                if let custom = try resolveCustomBinaryOperator(op: LilaOperatorSymbol(binaryOp: op), lhs: lExpr, lhsType: lType, rhs: rExpr, rhsType: rType, ctx: &ctx) {
                    return custom
                }
                guard isNumericOrAbstractNumeric(lType, ctx: ctx) else {
                    throw LilaCompileError.typeMismatch(expected: "numeric", actual: lType.descriptionName)
                }
                guard lType == rType else {
                    throw LilaCompileError.typeMismatch(expected: lType.descriptionName, actual: rType.descriptionName)
                }
                return (.binary(op: op, lhs: lExpr, rhs: rExpr), .bool)

            case .logicalAnd, .logicalOr:
                let (lExpr, lType) = try checkExpr(lhsExpr, expectedType: .bool, ctx: &ctx)
                guard lType == .bool else {
                    throw LilaCompileError.typeMismatch(expected: "Bool", actual: lType.descriptionName)
                }
                let (rExpr, rType) = try checkExpr(rhsExpr, expectedType: .bool, ctx: &ctx)
                guard rType == .bool else {
                    throw LilaCompileError.typeMismatch(expected: "Bool", actual: rType.descriptionName)
                }
                return (.binary(op: op, lhs: lExpr, rhs: rExpr), .bool)
            }

        case .call(let name, let args):
            return try checkCall(name: name, explicitTypeArgs: nil, args: args, expectedType: expectedType, ctx: &ctx)

        case .genericCall(let name, let typeArgs, let args):
            return try checkCall(name: name, explicitTypeArgs: typeArgs, args: args, expectedType: expectedType, ctx: &ctx)

        case .memberAccess(let targetExpr, let member):
            if case .variable(let typeName) = targetExpr,
               ctx.env.lookupVariable(typeName) == nil,
               ctx.env.lookupFunctionOrAlias(typeName) == nil,
               let (uDef, aliasTypeArgs) = resolveUnionReference(typeName, ctx: ctx) {
                guard let variant = uDef.variants.first(where: { $0.name == member }) else {
                    throw LilaCompileError.invalidMatchVariant(union: uDef.name, variant: member)
                }
                return try checkUnionVariantConstruction(
                    unionDef: uDef,
                    variant: variant,
                    explicitTypeArgs: aliasTypeArgs,
                    args: [],
                    expectedType: expectedType,
                    ctx: &ctx
                )
            }
            let (loweredTarget, rawTargetType) = try checkExpr(targetExpr, expectedType: nil, ctx: &ctx)
            let targetType = rawTargetType.pointeeType ?? rawTargetType
            if isAbstractType(targetType, ctx: ctx) {
                let caps = capabilities(for: targetType, ctx: ctx)
                guard let fieldCap = caps.fields[member] else {
                    throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
                }
                return (.memberAccess(target: loweredTarget, member: member), fieldCap.type)
            }
            if let structDef = try lookupCheckedStruct(for: targetType, ctx: &ctx) {
                guard let fieldDef = structDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
                }
                return (.memberAccess(target: loweredTarget, member: member), fieldDef.type)
            } else if let objDef = try lookupCheckedObject(for: targetType, ctx: &ctx) {
                guard let fieldDef = objDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
                }
                if fieldDef.visibility == .private && ctx.currentObjectType != objDef.name {
                    throw LilaCompileError.inaccessibleMember(type: targetType.descriptionName, member: member)
                }
                return (.memberAccess(target: loweredTarget, member: member), fieldDef.type)
            } else {
                throw LilaCompileError.typeMismatch(expected: "struct or object", actual: targetType.descriptionName)
            }

        case .methodCall(let targetExpr, let methodName, let args):
            if case .variable(let typeName) = targetExpr,
               ctx.env.lookupVariable(typeName) == nil,
               ctx.env.lookupFunctionOrAlias(typeName) == nil,
               let (uDef, aliasTypeArgs) = resolveUnionReference(typeName, ctx: ctx) {
                guard let variant = uDef.variants.first(where: { $0.name == methodName }) else {
                    throw LilaCompileError.invalidMatchVariant(union: uDef.name, variant: methodName)
                }
                return try checkUnionVariantConstruction(
                    unionDef: uDef,
                    variant: variant,
                    explicitTypeArgs: aliasTypeArgs,
                    args: args,
                    expectedType: expectedType,
                    ctx: &ctx
                )
            }
            let (loweredTarget, rawTargetType) = try checkExpr(targetExpr, expectedType: nil, ctx: &ctx)
            let targetType = rawTargetType.pointeeType ?? rawTargetType

            // 0. Compile-time reflection descriptor methods
            if case .reflectDescriptor(let rType) = targetType {
                guard ctx.isInComptimeContext else {
                    throw LilaCompileError.comptimeOnlyTypeUsedAtRuntime(
                        "reflection descriptor '\(rType.descriptionName)' cannot be used outside 'comptime'"
                    )
                }
                return try checkReflectDescriptorMethod(
                    rType,
                    targetExpr: loweredTarget,
                    method: methodName,
                    args: args,
                    ctx: &ctx
                )
            }

            // 1. Abstract type parameter / associated type method call
            if isAbstractType(targetType, ctx: ctx) {
                let caps = capabilities(for: targetType, ctx: ctx)
                guard let candidateMethods = caps.methods[methodName], !candidateMethods.isEmpty else {
                    throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: methodName)
                }
                let method = candidateMethods.first(where: { !$0.isMutating }) ?? candidateMethods[0]
                let reqEffects = method.annotations.effectiveEffects(default: .none)
                try requireEffects(reqEffects, operation: "method '\(targetType.descriptionName).\(methodName)'", ctx: ctx)
                try requirePureCall(calleeIsPure: method.annotations.isPure, operation: "method '\(targetType.descriptionName).\(methodName)'", ctx: ctx)
                if method.isMutating {
                    _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod(methodName), ctx: &ctx)
                }
                let loweredArgs = try checkCallArguments(args, params: method.params, ctx: &ctx)
                return (.methodCall(target: loweredTarget, method: methodName, args: loweredArgs), method.returnType)
            }

            // 2. Concrete or generic object own method
            if let objDef = try lookupCheckedObject(for: targetType, ctx: &ctx), let method = objDef.methods[methodName] {
                if method.visibility == .private && ctx.currentObjectType != objDef.name {
                    throw LilaCompileError.inaccessibleMember(type: targetType.descriptionName, member: methodName)
                }
                let (mEffects, mPure) = effectiveMemberEffects(method.annotations, on: objDef)
                try requireEffects(mEffects, operation: "method '\(targetType.descriptionName).\(methodName)'", ctx: ctx)
                try requirePureCall(calleeIsPure: mPure, operation: "method '\(targetType.descriptionName).\(methodName)'", ctx: ctx)
                if method.isMutating {
                    _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod(methodName), ctx: &ctx)
                }
                let loweredArgs = try checkCallArguments(args, params: method.params, ctx: &ctx, stripMismatchedLabels: false)
                return (.methodCall(target: loweredTarget, method: methodName, args: loweredArgs), method.returnType)
            }

            // 2b. Field holding a function value: `obj.callback(args)`
            if let fieldType = try functionFieldType(of: targetType, member: methodName, ctx: &ctx), case .function = fieldType {
                return try checkExpr(
                    .callValue(callee: .memberAccess(target: targetExpr, member: methodName), args: args),
                    expectedType: expectedType,
                    ctx: &ctx
                )
            }

            // 3. Extension method on any type (primitive, newtype, struct, object)
            if let (ext, bindings) = findMatchingExtensionMethod(targetType: targetType, methodName: methodName, ctx: ctx) {
                let method = ext.methods[methodName]!
                let mEffects = method.annotations.effectiveEffects(default: .none)
                try requireEffects(mEffects, operation: "extension method '\(targetType.descriptionName).\(methodName)'", ctx: ctx)
                try requirePureCall(calleeIsPure: method.annotations.isPure, operation: "extension method '\(targetType.descriptionName).\(methodName)'", ctx: ctx)
                let subParams = try method.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: bindings, selfType: targetType, ctx: ctx))
                }
                let subRet = try substituteType(method.returnType, map: bindings, selfType: targetType, ctx: ctx)
                let loweredArgs = try checkCallArguments(args, params: subParams, ctx: &ctx, stripMismatchedLabels: true)
                let fnName = try ensureExtensionMethodReady(ext: ext, bindings: bindings, targetType: targetType, method: method, ctx: &ctx)
                return (.call(name: fnName, args: [LilaCallArg(label: nil, expr: loweredTarget)] + loweredArgs), subRet)
            }

            if (try? lookupCheckedStruct(for: targetType, ctx: &ctx)) != nil {
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: methodName)
            }
            if (try? lookupCheckedUnionInfo(for: targetType, ctx: &ctx)) != nil {
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: methodName)
            }
            if let objDef = try lookupCheckedObject(for: targetType, ctx: &ctx) {
                _ = objDef
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: methodName)
            }
            throw LilaCompileError.typeMismatch(expected: "object", actual: targetType.descriptionName)

        case .qualifiedVariant(let typeName, let rawTypeArgs, let variantName, let rawArgs):
            let resolvedTypeArgs = try rawTypeArgs.map {
                let r = try ctx.env.resolveGenericArg($0, activeTypeParams: ctx.activeTypeParams)
                let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
                return try resolveAssociatedType(selfResolved, ctx: ctx)
            }
            let unionDef: CheckedUnionDef
            let finalTypeArgs: [LilaType]
            if let ga = ctx.env.lookupGenericAlias(typeName) {
                let expanded = try LilaTypeEnv.expandGenericAlias(ga, args: resolvedTypeArgs)
                switch expanded {
                case .generic(let base, let args):
                    guard let u = ctx.env.lookupUnion(base) else {
                        throw LilaCompileError.undefinedType(expanded.descriptionName)
                    }
                    unionDef = u
                    finalTypeArgs = args
                case .custom(let base):
                    guard let u = ctx.env.lookupUnion(base) else {
                        throw LilaCompileError.undefinedType(expanded.descriptionName)
                    }
                    unionDef = u
                    finalTypeArgs = []
                default:
                    throw LilaCompileError.undefinedType(expanded.descriptionName)
                }
            } else if let u = ctx.env.lookupUnion(typeName) {
                unionDef = u
                finalTypeArgs = resolvedTypeArgs
            } else {
                throw LilaCompileError.undefinedType(typeName)
            }
            guard let variant = unionDef.variants.first(where: { $0.name == variantName }) else {
                throw LilaCompileError.invalidMatchVariant(union: unionDef.name, variant: variantName)
            }
            return try checkUnionVariantConstruction(
                unionDef: unionDef,
                variant: variant,
                explicitTypeArgs: finalTypeArgs,
                args: rawArgs ?? [],
                expectedType: expectedType,
                ctx: &ctx
            )

        case .constructUnion(let typeName, _, _):
            return (expr, .custom(typeName))

        case .arrayLiteral(let elements):
            return try checkArrayLiteral(elements, expectedType: expectedType, ctx: &ctx)

        case .subscriptAccess(let targetExpr, let indexExpr):
            return try checkExpr(
                .methodCall(target: targetExpr, method: "get", args: [LilaCallArg(expr: indexExpr)]),
                expectedType: expectedType,
                ctx: &ctx
            )

        case .intrinsicCall(let name, let typeArgs, _):
            switch name {
            case "__bufAlloc", "__bufSet", "__bufClear":
                return (expr, .buffer(typeArgs[0]))
            case "__bufGet":
                return (expr, typeArgs[0])
            case "__trap":
                return (expr, .void)
            default:
                throw LilaCompileError.undefinedFunction(name)
            }

        case .constructBuffer(let elements, _):
            if let first = elements.first {
                let (_, elemType) = try checkExpr(first, expectedType: nil, ctx: &ctx)
                return (expr, .buffer(elemType))
            }
            return (expr, .buffer(.void))

        case .constructObjectDirect(let typeName, _):
            return (expr, .custom(typeName))

        case .comptimeExpr(let inner):
            let (loweredInner, innerType) = try ctx.withSavedState { ctx -> (LilaExpr, LilaType) in
                ctx.isInComptimeContext = true
                ctx.currentAllowedEffects = .none
                ctx.currentIsPure = false
                return try checkExpr(inner, expectedType: expectedType, ctx: &ctx)
            }
            if containsComptimeOnlyType(innerType) {
                throw LilaCompileError.comptimeOnlyTypeUsedAtRuntime(
                    "compile-time reflection descriptor '\(innerType.descriptionName)' cannot escape 'comptime' expression"
                )
            }
            return (.comptimeExpr(loweredInner), innerType)

        case .compileError(let msgExpr):
            guard ctx.isInComptimeContext else {
                throw LilaCompileError.comptimeUnsupportedOperation("'compileError' can only be used in a 'comptime' context")
            }
            let (loweredMsg, msgType) = try checkExpr(msgExpr, expectedType: .string, ctx: &ctx)
            guard msgType == .string else {
                throw LilaCompileError.typeMismatch(expected: "String", actual: msgType.descriptionName)
            }
            return (.compileError(loweredMsg), .void)

        case .reflectCall(let method, let targetType, let args):
            return try checkReflectCall(method: method, targetType: targetType, args: args, ctx: &ctx)

        case .takes(let inner):
            guard case .variable(let varName) = inner else {
                if case .memberAccess = inner {
                    _ = try checkExpr(inner, expectedType: nil, ctx: &ctx)
                }
                throw LilaCompileError.pointerError(
                    code: .LP010,
                    message: "'takes' can only be applied to a whole variable of 'single' pointer type"
                )
            }
            guard let (binding, depth) = ctx.env.lookupVariableWithDepth(varName) else {
                throw LilaCompileError.undefinedVariable(varName)
            }
            if ctx.movedVariables.contains(VarKey(scopeDepth: depth, name: varName)) {
                throw LilaCompileError.pointerError(
                    code: .LP001,
                    message: "use of moved variable '\(varName)' after 'takes'"
                )
            }
            try checkVariableAccessEffects(name: varName, depth: depth, binding: binding, isWrite: false, ctx: ctx)
            guard case .pointer(let kind, _) = binding.type else {
                throw LilaCompileError.pointerError(
                    code: .LP010,
                    message: "'takes' requires a 'single ptr' or 'single mut ptr' variable, found '\(binding.type.descriptionName)'"
                )
            }
            if kind.isLocal {
                throw LilaCompileError.pointerError(
                    code: .LP005,
                    message: "local access '\(varName)' cannot escape via 'takes'"
                )
            }
            guard case .single = kind else {
                throw LilaCompileError.pointerError(
                    code: .LP010,
                    message: "'takes' requires a 'single ptr' or 'single mut ptr' variable, found '\(binding.type.descriptionName)'"
                )
            }
            ctx.movedVariables.insert(VarKey(scopeDepth: depth, name: varName))
            return (.takes(.variable(varName)), binding.type)

        case .allocPointer(let kind, let value):
            let (checkedVal, valType) = try checkExpr(value, expectedType: expectedType?.pointeeType, ctx: &ctx)
            return (.allocPointer(kind: kind, value: checkedVal), .pointer(kind, valType))
        }
    }

    static func effectiveEffects(for sig: CheckedFunctionSig) -> LilaEffectSet {
        if sig.isComptime { return .none }
        let defaultEff: LilaEffectSet = (sig.canonicalName == "main" && sig.definingScopeDepth == 0) ? .all : .none
        return sig.annotations.effectiveEffects(default: defaultEff)
    }

    static func effectiveMemberEffects(_ ann: LilaAnnotations, on obj: CheckedObjectDef) -> (effects: LilaEffectSet, isPure: Bool) {
        if ann.isPure || obj.annotations.isPure {
            return (.none, true)
        }
        let objDefault = obj.annotations.effectiveEffects(default: .none)
        return (ann.effectiveEffects(default: objDefault), false)
    }

    private static func ensureReflectionArrayLoaded(ctx: inout CheckContext) throws {
        if ctx.env.lookupObject("Array") != nil {
            return
        }
        var tempLoaded = ctx.env.loadedModules
        var loadingStack: [String] = []
        let arrayStmts = try LilaModuleLoader.loadModule(
            path: ["Collections", "Array"],
            loadedModules: &tempLoaded,
            loadingStack: &loadingStack
        )
        let savedTail = Array(ctx.env.scopes.dropFirst())
        ctx.env.scopes = [ctx.env.scopes[0]]
        defer {
            ctx.env.scopes.append(contentsOf: savedTail)
        }
        _ = try ctx.withSavedState { ctx -> [LilaStmt] in
            ctx.activeTypeParams = [:]
            ctx.currentReturnType = nil
            ctx.currentObjectType = nil
            ctx.currentSelfType = nil
            ctx.selfMode = nil
            ctx.loopDepth = 0
            ctx.currentAssociatedTypes = [:]
            ctx.isInExternalExtension = false
            ctx.isInComptimeContext = false
            ctx.allowImplicitReflectionArray = true
            return try checkStatementListWithDeclarations(
                arrayStmts,
                isTopLevelProgram: false,
                isInteractiveRoot: false,
                ctx: &ctx
            )
        }
        ctx.env.loadedModules = tempLoaded
        ctx.env.isImplicitReflectionArray = true
    }

    private static func checkArrayLiteral(
        _ elements: [LilaExpr],
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let arrayVisible = ctx.env.lookupObject("Array") != nil &&
            (!ctx.env.isImplicitReflectionArray || ctx.allowImplicitReflectionArray)

        if let exp = expectedType, case .generic(let baseName, let typeArgs) = exp {
            if baseName == "FixedArray" {
                guard ctx.env.lookupObject("FixedArray") != nil else {
                    throw LilaCompileError.undefinedType("FixedArray")
                }
                guard typeArgs.count == 2,
                      case .constant(.int(let n)) = typeArgs[1] else {
                    throw LilaCompileError.invalidArrayLiteral(
                        "invalid FixedArray type arguments in '\(exp.descriptionName)'"
                    )
                }
                let elemType = typeArgs[0]
                guard n >= 0 else {
                    throw LilaCompileError.invalidArrayLiteral(
                        "FixedArray size must be non-negative, found \(n)"
                    )
                }
                guard Int64(elements.count) == n else {
                    throw LilaCompileError.invalidArrayLiteral(
                        "FixedArray<\(elemType.descriptionName), \(n)> expects \(n) element(s), found \(elements.count)"
                    )
                }
                var loweredElems: [LilaExpr] = []
                for el in elements {
                    let (checkedEl, elType) = try checkExpr(el, expectedType: elemType, ctx: &ctx)
                    guard isTypeAssignable(elType, to: elemType) else {
                        throw LilaCompileError.typeMismatch(expected: elemType.descriptionName, actual: elType.descriptionName)
                    }
                    loweredElems.append(checkedEl)
                }
                try ensureTypeReady(exp, ctx: &ctx)
                let mangled = mangleType(exp)
                return (
                    .constructObjectDirect(
                        typeName: mangled,
                        fields: [
                            LilaFieldInit(name: "storage", expr: .constructBuffer(elements: loweredElems, capacity: elements.count)),
                        ]
                    ),
                    exp
                )
            }

            if baseName == "Array" {
                guard arrayVisible else {
                    throw LilaCompileError.undefinedType("Array")
                }
                guard typeArgs.count == 1 else {
                    throw LilaCompileError.genericArgumentCountMismatch(name: "Array", expected: 1, actual: typeArgs.count)
                }
                let elemType = typeArgs[0]
                var loweredElems: [LilaExpr] = []
                for el in elements {
                    let (checkedEl, elType) = try checkExpr(el, expectedType: elemType, ctx: &ctx)
                    guard isTypeAssignable(elType, to: elemType) else {
                        throw LilaCompileError.typeMismatch(expected: elemType.descriptionName, actual: elType.descriptionName)
                    }
                    loweredElems.append(checkedEl)
                }
                try ensureTypeReady(exp, ctx: &ctx)
                let mangled = mangleType(exp)
                return (
                    .constructObjectDirect(
                        typeName: mangled,
                        fields: [
                            LilaFieldInit(name: "storage", expr: .constructBuffer(elements: loweredElems, capacity: elements.count)),
                            LilaFieldInit(name: "len", expr: .int64(Int64(elements.count))),
                            LilaFieldInit(name: "cap", expr: .int64(Int64(elements.count))),
                        ]
                    ),
                    exp
                )
            }
        }

        if let exp = expectedType {
            throw LilaCompileError.typeMismatch(expected: exp.descriptionName, actual: "array literal")
        }

        guard arrayVisible else {
            throw LilaCompileError.undefinedType("Array")
        }
        guard !elements.isEmpty else {
            throw LilaCompileError.invalidArrayLiteral(
                "cannot infer element type of empty array literal; add an explicit type annotation"
            )
        }

        let seedIdx = elements.firstIndex(where: { !isUntypedNumericExpr($0) }) ?? 0
        let (_, elemType) = try checkExpr(elements[seedIdx], expectedType: nil, ctx: &ctx)
        guard elemType != .void && ctx.env.eraseToRuntimeType(elemType) != .void else {
            throw LilaCompileError.invalidArrayLiteral("array element cannot have type 'Void'")
        }
        var loweredElems: [LilaExpr] = []
        for el in elements {
            let (checkedEl, elType) = try checkExpr(el, expectedType: elemType, ctx: &ctx)
            guard isTypeAssignable(elType, to: elemType) else {
                throw LilaCompileError.typeMismatch(expected: elemType.descriptionName, actual: elType.descriptionName)
            }
            loweredElems.append(checkedEl)
        }

        let arrType = LilaType.generic(name: "Array", args: [elemType])
        try ensureTypeReady(arrType, ctx: &ctx)
        let mangled = mangleType(arrType)
        return (
            .constructObjectDirect(
                typeName: mangled,
                fields: [
                    LilaFieldInit(name: "storage", expr: .constructBuffer(elements: loweredElems, capacity: elements.count)),
                    LilaFieldInit(name: "len", expr: .int64(Int64(elements.count))),
                    LilaFieldInit(name: "cap", expr: .int64(Int64(elements.count))),
                ]
            ),
            arrType
        )
    }

    private static func checkReflectCall(
        method: String,
        targetType rawTargetType: LilaType?,
        args rawArgs: [LilaExpr],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        guard ctx.isInComptimeContext else {
            throw LilaCompileError.comptimeUnsupportedOperation("'reflect.\(method)' can only be used in a 'comptime' context")
        }
        try ensureReflectionArrayLoaded(ctx: &ctx)

        func makeReflectArrayType(_ elemType: LilaType) throws -> LilaType {
            let arrType = LilaType.generic(name: "Array", args: [elemType])
            try ctx.withSavedState { ctx in
                ctx.allowImplicitReflectionArray = true
                try ensureTypeReady(arrType, ctx: &ctx)
            }
            return arrType
        }

        func resolveTargetType(_ t: LilaType) throws -> LilaType {
            let r = try ctx.env.resolveType(t, activeTypeParams: ctx.activeTypeParams)
            let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
            return try resolveAssociatedType(selfResolved, ctx: ctx)
        }

        func resolveTargetAsFunctionExpr(_ t: LilaType?) throws -> (LilaExpr, LilaType)? {
            guard case .custom(let name) = t else { return nil }
            if let paramT = comptimeParamType(name, ctx: ctx), case .function = paramT {
                return (.variable(name), paramT)
            }
            if ctx.activeTypeParams[name] == nil {
                if let (binding, depth) = ctx.env.lookupVariableWithDepth(name), case .function = binding.type {
                    try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: false, ctx: ctx)
                    return (.variable(name), binding.type)
                }
                if let fn = ctx.env.lookupFunctionOrAlias(name) {
                    guard fn.typeParams.isEmpty else {
                        throw LilaCompileError.typeMismatch(expected: "non-generic function", actual: "generic function '\(name)'")
                    }
                    let fnEff = effectiveEffects(for: fn)
                    let fnType = LilaType.function(
                        params: fn.params.map(\.type),
                        returnType: fn.returnType,
                        effects: fnEff,
                        isPure: fn.annotations.isPure
                    )
                    return (.functionRef(fn.canonicalName), fnType)
                }
            }
            return nil
        }

        switch method {
        case "name", "kind", "isStruct", "isObject", "isUnion", "isNewtype", "fields", "variants", "getObjSideEffects":
            guard let rawT = rawTargetType else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: rawArgs.count)
            }
            guard rawArgs.isEmpty else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: 1 + rawArgs.count)
            }
            let resolvedT = try resolveTargetType(rawT)
            let retType: LilaType
            switch method {
            case "name", "kind": retType = .string
            case "isStruct", "isObject", "isUnion", "isNewtype": retType = .bool
            case "fields": retType = try makeReflectArrayType(.reflectDescriptor(.fieldInfo))
            case "variants": retType = try makeReflectArrayType(.reflectDescriptor(.variantInfo))
            case "getObjSideEffects": retType = try makeReflectArrayType(.string)
            default: retType = .void
            }
            return (.reflectCall(method: method, targetType: resolvedT, args: []), retType)

        case "params", "args", "returnType", "getFuncSideEffects":
            let fnExpr: LilaExpr
            let fnType: LilaType
            if let resolvedPair = try resolveTargetAsFunctionExpr(rawTargetType) {
                guard rawArgs.isEmpty else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1, actual: 1 + rawArgs.count)
                }
                (fnExpr, fnType) = resolvedPair
            } else if rawTargetType == nil {
                guard rawArgs.count == 1 else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1, actual: rawArgs.count)
                }
                (fnExpr, fnType) = try checkExpr(rawArgs[0], expectedType: nil, ctx: &ctx)
            } else {
                throw LilaCompileError.typeMismatch(expected: "function", actual: rawTargetType!.descriptionName)
            }
            guard case .function = fnType else {
                throw LilaCompileError.typeMismatch(expected: "function", actual: fnType.descriptionName)
            }
            let retType: LilaType
            switch method {
            case "params", "args": retType = try makeReflectArrayType(.reflectDescriptor(.paramInfo))
            case "returnType": retType = .string
            case "getFuncSideEffects": retType = try makeReflectArrayType(.string)
            default: retType = .void
            }
            return (.reflectCall(method: method, targetType: nil, args: [fnExpr]), retType)

        case "annotations", "sideEffects", "isPure", "hasAnnotation", "hasSideEffect":
            let expectedExtra = (method == "hasAnnotation" || method == "hasSideEffect") ? 1 : 0
            let resolvedTargetType: LilaType?
            var outArgs: [LilaExpr] = []
            if let fnPair = try resolveTargetAsFunctionExpr(rawTargetType) {
                guard rawArgs.count == expectedExtra else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1 + expectedExtra, actual: 1 + rawArgs.count)
                }
                resolvedTargetType = nil
                outArgs.append(fnPair.0)
                if expectedExtra == 1 {
                    let (strExpr, strType) = try checkExpr(rawArgs[0], expectedType: .string, ctx: &ctx)
                    guard strType == .string else {
                        throw LilaCompileError.typeMismatch(expected: "String", actual: strType.descriptionName)
                    }
                    outArgs.append(strExpr)
                }
            } else if let rawT = rawTargetType {
                guard rawArgs.count == expectedExtra else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1 + expectedExtra, actual: 1 + rawArgs.count)
                }
                resolvedTargetType = try resolveTargetType(rawT)
                if expectedExtra == 1 {
                    let (strExpr, strType) = try checkExpr(rawArgs[0], expectedType: .string, ctx: &ctx)
                    guard strType == .string else {
                        throw LilaCompileError.typeMismatch(expected: "String", actual: strType.descriptionName)
                    }
                    outArgs.append(strExpr)
                }
            } else {
                guard rawArgs.count == 1 + expectedExtra else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1 + expectedExtra, actual: rawArgs.count)
                }
                resolvedTargetType = nil
                let (firstExpr, firstType) = try checkExpr(rawArgs[0], expectedType: nil, ctx: &ctx)
                guard case .function = firstType else {
                    throw LilaCompileError.typeMismatch(expected: "function or type", actual: firstType.descriptionName)
                }
                outArgs.append(firstExpr)
                if expectedExtra == 1 {
                    let (strExpr, strType) = try checkExpr(rawArgs[1], expectedType: .string, ctx: &ctx)
                    guard strType == .string else {
                        throw LilaCompileError.typeMismatch(expected: "String", actual: strType.descriptionName)
                    }
                    outArgs.append(strExpr)
                }
            }
            let retType: LilaType
            switch method {
            case "annotations", "sideEffects":
                retType = try makeReflectArrayType(.string)
            case "isPure", "hasAnnotation", "hasSideEffect":
                retType = .bool
            default:
                retType = .void
            }
            return (.reflectCall(method: method, targetType: resolvedTargetType, args: outArgs), retType)

        default:
            throw LilaCompileError.undefinedMember(type: "reflect", member: method)
        }
    }

    private static func checkReflectDescriptorMethod(
        _ rType: LilaReflectType,
        targetExpr: LilaExpr,
        method: String,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if let label = args.first(where: { $0.label != nil })?.label {
            throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: label)
        }
        func noArgs(_ ret: LilaType) throws -> (LilaExpr, LilaType) {
            guard args.isEmpty else {
                throw LilaCompileError.argumentCountMismatch(expected: 0, actual: args.count)
            }
            return (.methodCall(target: targetExpr, method: method, args: []), ret)
        }
        func oneArg(expected: LilaType, returning ret: LilaType) throws -> (LilaExpr, LilaType) {
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            let (checkedArg, argType) = try checkExpr(args[0].expr, expectedType: expected, ctx: &ctx)
            guard argType == expected else {
                throw LilaCompileError.typeMismatch(expected: expected.descriptionName, actual: argType.descriptionName)
            }
            return (.methodCall(target: targetExpr, method: method, args: [LilaCallArg(expr: checkedArg)]), ret)
        }

        switch (rType, method) {
        case (.fieldInfo, "name"), (.fieldInfo, "typeName"): return try noArgs(.string)
        case (.fieldInfo, "isMutable"), (.fieldInfo, "isPublic"): return try noArgs(.bool)
        case (.variantInfo, "name"): return try noArgs(.string)
        case (.variantInfo, "fieldCount"): return try noArgs(.int64)
        case (.variantInfo, "fieldName"), (.variantInfo, "fieldType"): return try oneArg(expected: .int64, returning: .string)
        case (.paramInfo, "name"), (.paramInfo, "typeName"): return try noArgs(.string)
        default:
            throw LilaCompileError.undefinedMember(type: rType.descriptionName, member: method)
        }
    }

    // MARK: Custom Operator Lookup & Lowering

    private static func resolveCustomUnaryOperator(
        op: LilaOperatorSymbol,
        operandExpr: LilaExpr,
        operandType: LilaType,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType)? {
        let key = OperatorKey(op: op, arity: 1)

        if isAbstractType(operandType, ctx: ctx) {
            let caps = capabilities(for: operandType, ctx: ctx)
            if let sigs = caps.operators[key] {
                for sig in sigs where sig.params == [operandType] {
                    let reqEffects = sig.annotations.effectiveEffects(default: .none)
                    try requireEffects(reqEffects, operation: "operator '\(op.rawValue)' on '\(operandType.descriptionName)'", ctx: ctx)
                    try requirePureCall(calleeIsPure: sig.annotations.isPure, operation: "operator '\(op.rawValue)'", ctx: ctx)
                    return (.unary(op: op.unaryOp!, expr: operandExpr), sig.returnType)
                }
            }
            return nil
        }

        if let objDef = try lookupCheckedObject(for: operandType, ctx: &ctx), let opDecl = objDef.operators[key] {
            if opDecl.visibility == .private && ctx.currentObjectType != objDef.name {
                throw LilaCompileError.inaccessibleMember(type: operandType.descriptionName, member: "operator \(op.rawValue)")
            }
            let (opEff, opPure) = effectiveMemberEffects(opDecl.annotations, on: objDef)
            try requireEffects(opEff, operation: "operator '\(op.rawValue)' on '\(operandType.descriptionName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: opPure, operation: "operator '\(op.rawValue)'", ctx: ctx)
            let methodName = objectOperatorMethodName(op: op, arity: 1)
            return (.methodCall(target: operandExpr, method: methodName, args: []), opDecl.returnType)
        }

        if let (ext, bindings) = findMatchingExtensionOperator(targetType: operandType, key: key, ctx: ctx) {
            let opDecl = ext.operators[key]!
            let subParam = try substituteType(opDecl.params[0].type, map: bindings, selfType: operandType, ctx: ctx)
            if subParam == operandType {
                let opEff = opDecl.annotations.effectiveEffects(default: .none)
                try requireEffects(opEff, operation: "extension operator '\(op.rawValue)' on '\(operandType.descriptionName)'", ctx: ctx)
                try requirePureCall(calleeIsPure: opDecl.annotations.isPure, operation: "extension operator '\(op.rawValue)'", ctx: ctx)
                let subRet = try substituteType(opDecl.returnType, map: bindings, selfType: operandType, ctx: ctx)
                let fnName = try ensureExtensionOperatorReady(ext: ext, bindings: bindings, targetType: operandType, opDecl: opDecl, ctx: &ctx)
                return (.call(name: fnName, args: [LilaCallArg(expr: operandExpr)]), subRet)
            }
        }
        return nil
    }

    private static func resolveCustomBinaryOperator(
        op: LilaOperatorSymbol,
        lhs: LilaExpr,
        lhsType: LilaType,
        rhs: LilaExpr,
        rhsType: LilaType,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType)? {
        let key = OperatorKey(op: op, arity: 2)

        // Abstract types: look up operator capability from typespec bounds
        if isAbstractType(lhsType, ctx: ctx) || isAbstractType(rhsType, ctx: ctx) {
            if isAbstractType(lhsType, ctx: ctx) {
                let caps = capabilities(for: lhsType, ctx: ctx)
                if let sigs = caps.operators[key] {
                    for sig in sigs where sig.params == [lhsType, rhsType] {
                        let reqEffects = sig.annotations.effectiveEffects(default: .none)
                        try requireEffects(reqEffects, operation: "operator '\(op.rawValue)'", ctx: ctx)
                        try requirePureCall(calleeIsPure: sig.annotations.isPure, operation: "operator '\(op.rawValue)'", ctx: ctx)
                        return (.binary(op: op.binaryOp!, lhs: lhs, rhs: rhs), sig.returnType)
                    }
                }
            }
            if isAbstractType(rhsType, ctx: ctx) {
                let caps = capabilities(for: rhsType, ctx: ctx)
                if let sigs = caps.operators[key] {
                    for sig in sigs where sig.params == [lhsType, rhsType] {
                        let reqEffects = sig.annotations.effectiveEffects(default: .none)
                        try requireEffects(reqEffects, operation: "operator '\(op.rawValue)'", ctx: ctx)
                        try requirePureCall(calleeIsPure: sig.annotations.isPure, operation: "operator '\(op.rawValue)'", ctx: ctx)
                        return (.binary(op: op.binaryOp!, lhs: lhs, rhs: rhs), sig.returnType)
                    }
                }
            }
            return nil
        }

        // Check `object`-declared operator on lhs, then rhs
        if let objDef = try lookupCheckedObject(for: lhsType, ctx: &ctx),
           let opDecl = objDef.operators[key],
           opDecl.params[0].type == lhsType && opDecl.params[1].type == rhsType {
            if opDecl.visibility == .private && ctx.currentObjectType != objDef.name {
                throw LilaCompileError.inaccessibleMember(type: lhsType.descriptionName, member: "operator \(op.rawValue)")
            }
            let (opEff, opPure) = effectiveMemberEffects(opDecl.annotations, on: objDef)
            try requireEffects(opEff, operation: "operator '\(op.rawValue)' on '\(lhsType.descriptionName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: opPure, operation: "operator '\(op.rawValue)'", ctx: ctx)
            let methodName = objectOperatorMethodName(op: op, arity: 2)
            return (.methodCall(target: lhs, method: methodName, args: [LilaCallArg(expr: rhs)]), opDecl.returnType)
        }
        if let objDef = try lookupCheckedObject(for: rhsType, ctx: &ctx),
           let opDecl = objDef.operators[key],
           opDecl.params[0].type == lhsType && opDecl.params[1].type == rhsType {
            if opDecl.visibility == .private && ctx.currentObjectType != objDef.name {
                throw LilaCompileError.inaccessibleMember(type: rhsType.descriptionName, member: "operator \(op.rawValue)")
            }
            let (opEff, opPure) = effectiveMemberEffects(opDecl.annotations, on: objDef)
            try requireEffects(opEff, operation: "operator '\(op.rawValue)' on '\(rhsType.descriptionName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: opPure, operation: "operator '\(op.rawValue)'", ctx: ctx)
            let methodName = objectOperatorMethodName(op: op, arity: 2)
            return (.methodCall(target: rhs, method: methodName, args: [LilaCallArg(expr: lhs)]), opDecl.returnType)
        }

        // Check `extend`-declared operator on lhs, then rhs
        for candidateType in [lhsType, rhsType] {
            if let (ext, bindings) = findMatchingExtensionOperator(targetType: candidateType, key: key, ctx: ctx) {
                let opDecl = ext.operators[key]!
                let p0 = try substituteType(opDecl.params[0].type, map: bindings, selfType: candidateType, ctx: ctx)
                let p1 = try substituteType(opDecl.params[1].type, map: bindings, selfType: candidateType, ctx: ctx)
                if p0 == lhsType && p1 == rhsType {
                    let opEff = opDecl.annotations.effectiveEffects(default: .none)
                    try requireEffects(opEff, operation: "extension operator '\(op.rawValue)'", ctx: ctx)
                    try requirePureCall(calleeIsPure: opDecl.annotations.isPure, operation: "extension operator '\(op.rawValue)'", ctx: ctx)
                    let subRet = try substituteType(opDecl.returnType, map: bindings, selfType: candidateType, ctx: ctx)
                    let fnName = try ensureExtensionOperatorReady(ext: ext, bindings: bindings, targetType: candidateType, opDecl: opDecl, ctx: &ctx)
                    return (.call(name: fnName, args: [LilaCallArg(expr: lhs), LilaCallArg(expr: rhs)]), subRet)
                }
            }
        }

        return nil
    }

    private static func findMatchingExtensionMethod(
        targetType: LilaType,
        methodName: String,
        ctx: CheckContext
    ) -> (CheckedExtensionDef, [String: LilaType])? {
        let candidates = baseTypeName(of: targetType).map(ctx.env.extensions(forBase:)) ?? ctx.env.allExtensions()
        for ext in candidates {
            if ext.methods[methodName] != nil,
               let bindings = matchExtension(ext, targetType: targetType, ctx: ctx) {
                return (ext, bindings)
            }
        }
        return nil
    }

    private static func findMatchingExtensionOperator(
        targetType: LilaType,
        key: OperatorKey,
        ctx: CheckContext
    ) -> (CheckedExtensionDef, [String: LilaType])? {
        let candidates = baseTypeName(of: targetType).map(ctx.env.extensions(forBase:)) ?? ctx.env.allExtensions()
        for ext in candidates {
            if ext.operators[key] != nil,
               let bindings = matchExtension(ext, targetType: targetType, ctx: ctx) {
                return (ext, bindings)
            }
        }
        return nil
    }

    // MARK: Extension & Generic Monomorphization

    private static func ensureExtensionMethodReady(
        ext: CheckedExtensionDef,
        bindings: [String: LilaType],
        targetType: LilaType,
        method: LilaObjectMethod,
        ctx: inout CheckContext
    ) throws -> String {
        let fnName = extMethodFuncName(target: targetType, method: method.name)
        if ctx.env.instantiatedExtMethods.contains(fnName) {
            return fnName
        }
        ctx.env.instantiatedExtMethods.insert(fnName)
        try ensureTypeReady(targetType, ctx: &ctx)

        let depth = min(ext.definingScopeDepth, ctx.env.scopes.count - 1)
        let savedScopes = Array(ctx.env.scopes.dropFirst(depth + 1))
        ctx.env.scopes = Array(ctx.env.scopes.prefix(depth + 1))
        defer { ctx.env.scopes.append(contentsOf: savedScopes) }

        let (subParams, subRet, loweredBody) = try ctx.withSavedState { ctx -> ([LilaParam], LilaType, [LilaStmt]) in
            ctx.activeTypeParams = [:]
            ctx.currentObjectType = nil
            ctx.currentSelfType = targetType
            ctx.currentAssociatedTypes = allAssociatedTypes(for: targetType, ctx: ctx)
            ctx.isInExternalExtension = true
            ctx.selfMode = .readOnly
            ctx.loopDepth = 0
            ctx.isInComptimeContext = false
            ctx.currentIsPure = method.annotations.isPure
            ctx.currentAllowedEffects = method.annotations.effectiveEffects(default: .none)

            let params = try method.params.map {
                LilaParam(name: $0.name, type: try substituteType($0.type, map: bindings, selfType: targetType, ctx: ctx))
            }
            let ret = try substituteType(method.returnType, map: bindings, selfType: targetType, ctx: ctx)
            ctx.currentReturnType = ret

            let subBody = try method.body.map { try substituteStmt($0, map: bindings, selfType: targetType, ctx: ctx) }
            ctx.env.pushScope()
            defer { ctx.env.popScope() }
            let mScopeIdx = ctx.env.scopes.count - 1
            ctx.currentParamNames = Set(params.map(\.name))
            ctx.currentParamScopeDepth = mScopeIdx
            for p in params {
                ctx.env.scopes[mScopeIdx].variables[p.name] = CheckedVarBinding(type: p.type, isMutable: true)
            }
            let body = try checkStatementList(subBody, ctx: &ctx)
            return (params, ret, body)
        }

        let erasedTarget = ctx.env.eraseToRuntimeType(targetType)
        let erasedParams = subParams.map { LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type)) }
        let erasedRet = ctx.env.eraseToRuntimeType(subRet)
        let rewrittenBody = replaceSelfRef(in: loweredBody, withVar: "$__self")
        ctx.emittedMonoDeclsByDepth[ext.definingScopeDepth, default: []].append(
            .funcDecl(
                annotations: method.annotations,
                isComptime: false,
                name: fnName,
                typeParams: [],
                params: [LilaParam(name: "$__self", type: erasedTarget)] + erasedParams,
                returnType: erasedRet,
                body: rewrittenBody
            )
        )
        return fnName
    }

    private static func ensureExtensionOperatorReady(
        ext: CheckedExtensionDef,
        bindings: [String: LilaType],
        targetType: LilaType,
        opDecl: LilaOperatorDecl,
        ctx: inout CheckContext
    ) throws -> String {
        let fnName = extOperatorFuncName(target: targetType, op: opDecl.op, arity: opDecl.params.count)
        if ctx.env.instantiatedExtOperators.contains(fnName) {
            return fnName
        }
        ctx.env.instantiatedExtOperators.insert(fnName)
        try ensureTypeReady(targetType, ctx: &ctx)

        let depth = min(ext.definingScopeDepth, ctx.env.scopes.count - 1)
        let savedScopes = Array(ctx.env.scopes.dropFirst(depth + 1))
        ctx.env.scopes = Array(ctx.env.scopes.prefix(depth + 1))
        defer { ctx.env.scopes.append(contentsOf: savedScopes) }

        let (subParams, subRet, loweredBody) = try ctx.withSavedState { ctx -> ([LilaParam], LilaType, [LilaStmt]) in
            ctx.activeTypeParams = [:]
            ctx.currentObjectType = nil
            ctx.currentSelfType = targetType
            ctx.currentAssociatedTypes = allAssociatedTypes(for: targetType, ctx: ctx)
            ctx.isInExternalExtension = true
            ctx.selfMode = nil
            ctx.loopDepth = 0
            ctx.isInComptimeContext = false
            ctx.currentIsPure = opDecl.annotations.isPure
            ctx.currentAllowedEffects = opDecl.annotations.effectiveEffects(default: .none)

            let params = try opDecl.params.map {
                LilaParam(name: $0.name, type: try substituteType($0.type, map: bindings, selfType: targetType, ctx: ctx))
            }
            let ret = try substituteType(opDecl.returnType, map: bindings, selfType: targetType, ctx: ctx)
            ctx.currentReturnType = ret

            let subBody = try opDecl.body.map { try substituteStmt($0, map: bindings, selfType: targetType, ctx: ctx) }
            ctx.env.pushScope()
            defer { ctx.env.popScope() }
            let oScopeIdx = ctx.env.scopes.count - 1
            ctx.currentParamNames = Set(params.map(\.name))
            ctx.currentParamScopeDepth = oScopeIdx
            for p in params {
                ctx.env.scopes[oScopeIdx].variables[p.name] = CheckedVarBinding(type: p.type, isMutable: true)
            }
            let body = try checkStatementList(subBody, ctx: &ctx)
            return (params, ret, body)
        }

        let erasedParams = subParams.map { LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type)) }
        let erasedRet = ctx.env.eraseToRuntimeType(subRet)
        ctx.emittedMonoDeclsByDepth[ext.definingScopeDepth, default: []].append(
            .funcDecl(
                annotations: opDecl.annotations,
                isComptime: false,
                name: fnName,
                typeParams: [],
                params: erasedParams,
                returnType: erasedRet,
                body: loweredBody
            )
        )
        return fnName
    }

    static func ensureTypeReady(_ type: LilaType, ctx: inout CheckContext) throws {
        if case .generic = type {
            let quickMangled = mangleType(type)
            if ctx.env.instantiatedStructs[quickMangled] != nil ||
               ctx.env.instantiatedUnions[quickMangled] != nil ||
               ctx.env.instantiatedObjects[quickMangled] != nil {
                return
            }
        }
        switch type {
        case .function(let params, let returnType, _, _):
            for param in params {
                try ensureTypeReady(param, ctx: &ctx)
            }
            if returnType != .void {
                try ensureTypeReady(returnType, ctx: &ctx)
            }
            return
        case .associated(let base, _):
            try ensureTypeReady(base, ctx: &ctx)
            return
        case .buffer(let elem):
            try ensureTypeReady(elem, ctx: &ctx)
            return
        case .pointer(let kind, let pointee):
            try ensureTypeReady(pointee, ctx: &ctx)
            if case .multiple = kind {
                try validateMultiplePtrResourceBoundary(pointee: pointee, pointerType: type, ctx: ctx)
            }
            return
        case .generic:
            break
        default:
            return
        }
        guard case .generic(let baseName, let args) = type else {
            return
        }
        for arg in args {
            try ensureTypeReady(arg, ctx: &ctx)
        }
        guard try registerComptimeFunctions(in: args, ctx: &ctx) else { return }
        // Only monomorphize when all arguments are concrete.
        guard args.allSatisfy({ isConcreteType($0, ctx: ctx) }) else {
            // Still verify generic arity and constraint satisfaction abstractly!
            if let st = ctx.env.lookupStruct(baseName) {
                try verifyTypeArgsAgainstParams(name: baseName, typeParams: st.typeParams, args: args, selfType: type, ctx: ctx)
            } else if let u = ctx.env.lookupUnion(baseName) {
                try verifyTypeArgsAgainstParams(name: baseName, typeParams: u.typeParams, args: args, selfType: type, ctx: ctx)
            } else if let obj = ctx.env.lookupObject(baseName) {
                try verifyTypeArgsAgainstParams(name: baseName, typeParams: obj.typeParams, args: args, selfType: type, ctx: ctx)
            } else {
                throw LilaCompileError.undefinedType(baseName)
            }
            return
        }

        let mangled = mangleType(type)

        if let stDef = ctx.env.lookupStruct(baseName), !stDef.typeParams.isEmpty {
            try verifyTypeArgsAgainstParams(name: baseName, typeParams: stDef.typeParams, args: args, selfType: type, ctx: ctx)
            if ctx.env.instantiatedStructs[mangled] != nil { return }
            if ctx.activeMonoKeys.contains(mangled) { return }
            guard ctx.activeMonoKeys.count < 64 else {
                throw LilaCompileError.genericRecursionLimitExceeded(mangled)
            }
            ctx.activeMonoKeys.append(mangled)
            defer { ctx.activeMonoKeys.removeLast() }

            var map: [String: LilaType] = [:]
            for (i, tp) in stDef.typeParams.enumerated() { map[tp.name] = args[i] }
            let monoFields = try stDef.fields.map {
                LilaStructField(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx))
            }
            let monoDef = CheckedStructDef(
                name: mangled,
                isSealed: stDef.isSealed,
                typeParams: [],
                conformances: [],
                fields: monoFields,
                deinitBody: stDef.deinitBody,
                definingScopeDepth: stDef.definingScopeDepth
            )
            ctx.env.instantiatedStructs[mangled] = monoDef
            for f in monoFields { try ensureTypeReady(f.type, ctx: &ctx) }
            let erasedFields = monoFields.map { LilaStructField(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type)) }
            ctx.emittedMonoDeclsByDepth[stDef.definingScopeDepth, default: []].append(
                .structDecl(name: mangled, isSealed: false, typeParams: [], conformances: [], fields: erasedFields, deinitBody: stDef.deinitBody)
            )
            return
        }

        if let uDef = ctx.env.lookupUnion(baseName), !uDef.typeParams.isEmpty {
            try verifyTypeArgsAgainstParams(name: baseName, typeParams: uDef.typeParams, args: args, selfType: type, ctx: ctx)
            if ctx.env.instantiatedUnions[mangled] != nil { return }
            if ctx.activeMonoKeys.contains(mangled) { return }
            guard ctx.activeMonoKeys.count < 64 else {
                throw LilaCompileError.genericRecursionLimitExceeded(mangled)
            }
            ctx.activeMonoKeys.append(mangled)
            defer { ctx.activeMonoKeys.removeLast() }

            var map: [String: LilaType] = [:]
            for (i, tp) in uDef.typeParams.enumerated() { map[tp.name] = args[i] }
            let monoVariants = try uDef.variants.map { variant in
                LilaUnionVariant(
                    name: variant.name,
                    fields: try variant.fields.map {
                        LilaStructField(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx))
                    }
                )
            }
            let monoDef = CheckedUnionDef(
                name: mangled,
                isSealed: uDef.isSealed,
                typeParams: [],
                conformances: [],
                variants: monoVariants,
                definingScopeDepth: uDef.definingScopeDepth
            )
            // Register BEFORE recursing into variant fields so recursive generic unions terminate cleanly.
            ctx.env.instantiatedUnions[mangled] = monoDef
            for v in monoVariants {
                for f in v.fields {
                    try ensureTypeReady(f.type, ctx: &ctx)
                }
            }
            let erasedVariants = monoVariants.map { variant in
                LilaUnionVariant(
                    name: variant.name,
                    fields: variant.fields.map { LilaStructField(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type)) }
                )
            }
            ctx.emittedMonoDeclsByDepth[uDef.definingScopeDepth, default: []].append(
                .unionDecl(name: mangled, isSealed: false, typeParams: [], conformances: [], variants: erasedVariants)
            )
            return
        }

        if let objDef = ctx.env.lookupObject(baseName), !objDef.typeParams.isEmpty {
            try verifyTypeArgsAgainstParams(name: baseName, typeParams: objDef.typeParams, args: args, selfType: type, ctx: ctx)
            if ctx.env.instantiatedObjects[mangled] != nil { return }
            if ctx.activeMonoKeys.contains(mangled) { return }
            guard ctx.activeMonoKeys.count < 64 else {
                throw LilaCompileError.genericRecursionLimitExceeded(mangled)
            }
            ctx.activeMonoKeys.append(mangled)
            defer { ctx.activeMonoKeys.removeLast() }

            var map: [String: LilaType] = [:]
            for (i, tp) in objDef.typeParams.enumerated() { map[tp.name] = args[i] }
            map = withComptimeValueTypes(map, typeParams: objDef.typeParams)

            var subAssoc: [String: LilaType] = [:]
            for (k, v) in objDef.associatedTypes {
                subAssoc[k] = try substituteType(v, map: map, selfType: type, ctx: ctx)
            }
            let subFields = try objDef.fields.map { f in
                LilaObjectField(
                    visibility: f.visibility,
                    isMutable: f.isMutable,
                    name: f.name,
                    type: try substituteType(f.type, map: map, selfType: type, ctx: ctx),
                    defaultValue: try f.defaultValue.map { try substituteExpr($0, map: map, selfType: type, ctx: ctx) }
                )
            }
            let subInit: LilaObjectInit? = try objDef.initializer.map { initDef in
                let p = try initDef.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx))
                }
                let b = try initDef.body.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                return LilaObjectInit(annotations: initDef.annotations, visibility: initDef.visibility, params: p, body: b)
            }
            var subMethodMap: [String: LilaObjectMethod] = [:]
            var subMethodList: [LilaObjectMethod] = []
            for m in objDef.rawMethods {
                let p = try m.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx))
                }
                let ret = try substituteType(m.returnType, map: map, selfType: type, ctx: ctx)
                let b = try m.body.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                let sm = LilaObjectMethod(
                    annotations: m.annotations,
                    visibility: m.visibility,
                    isMutating: m.isMutating,
                    name: m.name,
                    params: p,
                    returnType: ret,
                    body: b
                )
                subMethodMap[m.name] = sm
                subMethodList.append(sm)
            }
            var subOperatorMap: [OperatorKey: LilaOperatorDecl] = [:]
            var subOperatorList: [LilaOperatorDecl] = []
            for opDecl in objDef.rawOperators {
                let p = try opDecl.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx))
                }
                let ret = try substituteType(opDecl.returnType, map: map, selfType: type, ctx: ctx)
                let b = try opDecl.body.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                let sop = LilaOperatorDecl(
                    annotations: opDecl.annotations,
                    visibility: opDecl.visibility,
                    op: opDecl.op,
                    params: p,
                    returnType: ret,
                    body: b
                )
                subOperatorMap[OperatorKey(op: opDecl.op, arity: p.count)] = sop
                subOperatorList.append(sop)
            }

            // Register signature BEFORE checking bodies so self-recursive references work.
            ctx.env.instantiatedObjects[mangled] = CheckedObjectDef(
                annotations: objDef.annotations,
                name: mangled,
                isSealed: objDef.isSealed,
                typeParams: [],
                conformances: [],
                associatedTypes: subAssoc,
                fields: subFields,
                initializer: subInit,
                methods: subMethodMap,
                operators: subOperatorMap,
                definingScopeDepth: objDef.definingScopeDepth
            )

            let depth = min(objDef.definingScopeDepth, ctx.env.scopes.count - 1)
            let savedScopes = Array(ctx.env.scopes.dropFirst(depth + 1))
            ctx.env.scopes = Array(ctx.env.scopes.prefix(depth + 1))
            defer { ctx.env.scopes.append(contentsOf: savedScopes) }

            let objDefault = objDef.annotations.effectiveEffects(default: .none)
            let objIsPure = objDef.annotations.isPure
            let isComptimeOnlyMono = containsComptimeOnlyType(type)
            let allowImplicitArr = (baseName == "Array" && ctx.env.isImplicitReflectionArray)
            let (loweredFields, loweredInit, loweredMethods, loweredOpMethods) = try ctx.withSavedState {
                ctx -> ([LilaObjectField], LilaObjectInit?, [LilaObjectMethod], [LilaObjectMethod]) in
                ctx.activeTypeParams = [:]
                ctx.currentAssociatedTypes = subAssoc
                ctx.isInExternalExtension = false
                ctx.isInComptimeContext = isComptimeOnlyMono
                ctx.allowImplicitReflectionArray = allowImplicitArr

                var fieldsOut: [LilaObjectField] = []
                for field in subFields {
                    try ensureTypeReady(field.type, ctx: &ctx)
                    var loweredDefault: LilaExpr? = nil
                    if let defaultExpr = field.defaultValue {
                        ctx.currentObjectType = nil
                        ctx.currentSelfType = nil
                        ctx.selfMode = nil
                        ctx.currentAllowedEffects = .none
                        ctx.currentIsPure = true
                        let (checkedDefault, defaultType) = try checkExpr(defaultExpr, expectedType: field.type, ctx: &ctx)
                        guard isTypeAssignable(defaultType, to: field.type) else {
                            throw LilaCompileError.typeMismatch(expected: field.type.descriptionName, actual: defaultType.descriptionName)
                        }
                        loweredDefault = checkedDefault
                    }
                    fieldsOut.append(LilaObjectField(
                        visibility: field.visibility,
                        isMutable: field.isMutable,
                        name: field.name,
                        type: ctx.env.eraseToRuntimeType(field.type),
                        defaultValue: loweredDefault
                    ))
                }

                var initOut: LilaObjectInit? = nil
                if let initDef = subInit {
                    ctx.currentReturnType = .void
                    ctx.currentObjectType = mangled
                    ctx.currentSelfType = type
                    ctx.selfMode = .initializing
                    ctx.loopDepth = 0
                    ctx.currentIsPure = initDef.annotations.isPure || objIsPure
                    ctx.currentAllowedEffects = ctx.currentIsPure ? .none : initDef.annotations.effectiveEffects(default: objDefault)
                    ctx.env.pushScope()
                    defer { ctx.env.popScope() }
                    let initScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentParamNames = Set(initDef.params.map(\.name))
                    ctx.currentParamScopeDepth = initScopeIdx
                    for param in initDef.params {
                        try ensureTypeReady(param.type, ctx: &ctx)
                        ctx.env.scopes[initScopeIdx].variables[param.name] = CheckedVarBinding(type: param.type, isMutable: true)
                    }
                    let loweredBody = try checkStatementList(initDef.body, ctx: &ctx)
                    let erasedParams = initDef.params.map { LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type)) }
                    initOut = LilaObjectInit(
                        annotations: initDef.annotations,
                        visibility: initDef.visibility,
                        params: erasedParams,
                        body: loweredBody
                    )
                }

                var methodsOut: [LilaObjectMethod] = []
                for m in subMethodList {
                    ctx.currentReturnType = m.returnType
                    ctx.currentObjectType = mangled
                    ctx.currentSelfType = type
                    ctx.selfMode = m.isMutating ? .mutating : .readOnly
                    ctx.loopDepth = 0
                    ctx.currentIsPure = m.annotations.isPure || objIsPure
                    ctx.currentAllowedEffects = ctx.currentIsPure ? .none : m.annotations.effectiveEffects(default: objDefault)
                    ctx.env.pushScope()
                    defer { ctx.env.popScope() }
                    let mScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentParamNames = Set(m.params.map(\.name))
                    ctx.currentParamScopeDepth = mScopeIdx
                    for param in m.params {
                        try ensureTypeReady(param.type, ctx: &ctx)
                        ctx.env.scopes[mScopeIdx].variables[param.name] = CheckedVarBinding(type: param.type, isMutable: true)
                    }
                    try ensureTypeReady(m.returnType, ctx: &ctx)
                    let loweredBody = try checkStatementList(m.body, ctx: &ctx)
                    let erasedParams = m.params.map { LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type)) }
                    methodsOut.append(LilaObjectMethod(
                        annotations: m.annotations,
                        visibility: m.visibility,
                        isMutating: m.isMutating,
                        name: m.name,
                        params: erasedParams,
                        returnType: ctx.env.eraseToRuntimeType(m.returnType),
                        body: loweredBody
                    ))
                }

                var opMethodsOut: [LilaObjectMethod] = []
                for opDecl in subOperatorList {
                    ctx.currentReturnType = opDecl.returnType
                    ctx.currentObjectType = mangled
                    ctx.currentSelfType = type
                    ctx.selfMode = nil
                    ctx.loopDepth = 0
                    ctx.currentIsPure = opDecl.annotations.isPure || objIsPure
                    ctx.currentAllowedEffects = ctx.currentIsPure ? .none : opDecl.annotations.effectiveEffects(default: objDefault)
                    ctx.env.pushScope()
                    defer { ctx.env.popScope() }
                    let oScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentParamNames = Set(opDecl.params.map(\.name))
                    ctx.currentParamScopeDepth = oScopeIdx
                    for param in opDecl.params {
                        try ensureTypeReady(param.type, ctx: &ctx)
                        ctx.env.scopes[oScopeIdx].variables[param.name] = CheckedVarBinding(type: param.type, isMutable: true)
                    }
                    try ensureTypeReady(opDecl.returnType, ctx: &ctx)
                    let loweredBody = try checkStatementList(opDecl.body, ctx: &ctx)
                    opMethodsOut.append(lowerObjectOperatorToMethod(opDecl, selfType: type, env: ctx.env, checkedBody: loweredBody))
                }

                return (fieldsOut, initOut, methodsOut, opMethodsOut)
            }

            ctx.emittedMonoDeclsByDepth[objDef.definingScopeDepth, default: []].append(
                .objectDecl(
                    annotations: objDef.annotations,
                    name: mangled,
                    isSealed: false,
                    typeParams: [],
                    conformances: [],
                    associatedTypes: [],
                    fields: loweredFields,
                    initializer: loweredInit,
                    methods: loweredMethods + loweredOpMethods,
                    operators: []
                )
            )
            return
        }

        if let stDef = ctx.env.lookupStruct(baseName) {
            throw LilaCompileError.genericArgumentCountMismatch(name: baseName, expected: stDef.typeParams.count, actual: args.count)
        }
        if let uDef = ctx.env.lookupUnion(baseName) {
            throw LilaCompileError.genericArgumentCountMismatch(name: baseName, expected: uDef.typeParams.count, actual: args.count)
        }
        if let objDef = ctx.env.lookupObject(baseName) {
            throw LilaCompileError.genericArgumentCountMismatch(name: baseName, expected: objDef.typeParams.count, actual: args.count)
        }
        throw LilaCompileError.undefinedType(baseName)
    }

    private static func verifyTypeArgsAgainstParams(
        name: String,
        typeParams: [LilaTypeParam],
        args: [LilaType],
        selfType: LilaType?,
        ctx: CheckContext
    ) throws {
        guard args.count == typeParams.count else {
            throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: typeParams.count, actual: args.count)
        }
        var map: [String: LilaType] = [:]
        for (i, tp) in typeParams.enumerated() {
            if tp.kind == .type, (args[i] == .void || ctx.env.eraseToRuntimeType(args[i]) == .void) {
                throw LilaCompileError.typeMismatch(expected: "non-Void type", actual: "Void")
            }
            map[tp.name] = args[i]
        }
        for (i, tp) in typeParams.enumerated() {
            try verifyGenericArg(tp, arg: args[i], map: map, ctx: ctx)
            if tp.kind == .type, let constraint = tp.constraint {
                let subConstraint = substituteTypespecExprRaw(constraint, map: map, selfType: selfType)
                if !typeSatisfies(args[i], subConstraint, ctx: ctx) {
                    throw LilaCompileError.constraintNotSatisfied(
                        type: args[i].descriptionName,
                        constraint: subConstraint.descriptionName,
                        param: tp.name
                    )
                }
            }
        }
    }

    /// Declared type of the compile-time parameter `name` if it is active in `ctx`.
    static func comptimeParamType(_ name: String, ctx: CheckContext) -> LilaType? {
        if let entry = ctx.activeTypeParams[name],
           case .named(let n, let targs)? = entry,
           n == LilaTypeParam.comptimeMarker {
            return targs.first
        }
        return nil
    }

    static func integerConstant(_ v: Int64, fitsIn type: LilaType) -> Bool {
        switch type {
        case .int16: return v >= Int64(Int16.min) && v <= Int64(Int16.max)
        case .int32: return v >= Int64(Int32.min) && v <= Int64(Int32.max)
        case .int64: return true
        case .uint16: return v >= 0 && v <= Int64(UInt16.max)
        case .uint32: return v >= 0 && v <= Int64(UInt32.max)
        case .uint64: return v >= 0
        default: return false
        }
    }

    /// Checks that one generic argument matches the category (and declared type) of its parameter.
    private static func verifyGenericArg(
        _ tp: LilaTypeParam,
        arg: LilaType,
        map: [String: LilaType],
        ctx: CheckContext
    ) throws {
        func isAbstractComptime(_ t: LilaType) -> LilaType? {
            if case .custom(let n) = t { return comptimeParamType(n, ctx: ctx) }
            return nil
        }
        switch tp.kind {
        case .type:
            if case .constant = arg {
                throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: "a type", actual: arg.descriptionName)
            }
            if isAbstractComptime(arg) != nil {
                throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: "a type", actual: arg.descriptionName)
            }

        case .comptimeValue(let declared):
            let expectation = "a compile-time \(declared.descriptionName) value"
            switch arg {
            case .constant(.int(let v)):
                guard integerConstant(v, fitsIn: declared) else {
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: expectation, actual: arg.descriptionName)
                }
            case .constant(.bool):
                guard declared == .bool else {
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: expectation, actual: arg.descriptionName)
                }
            case .constant(.string):
                guard declared == .string else {
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: expectation, actual: arg.descriptionName)
                }
            default:
                guard let t = isAbstractComptime(arg), t == declared else {
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: expectation, actual: arg.descriptionName)
                }
            }

        case .comptimeFunction(let declared):
            let expected = substituteTypeRaw(declared, map: map, selfType: nil)
            let expectation = "a function of type \(expected.descriptionName)"
            switch arg {
            case .constant(.function(let fname)):
                guard let sig = ctx.env.lookupFunctionByCanonical(fname) else {
                    if ctx.deferFunctionConstants { return }
                    throw LilaCompileError.undefinedFunction(fname)
                }
                guard sig.typeParams.isEmpty else {
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: "a non-generic function", actual: "generic function '\(fname)'")
                }
                guard !sig.isComptime else {
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: "a runtime function", actual: "compile-time function '\(fname)'")
                }
                let actual = LilaType.function(
                    params: sig.params.map(\.type),
                    returnType: sig.returnType,
                    effects: effectiveEffects(for: sig),
                    isPure: sig.annotations.isPure
                )
                guard isTypeAssignable(actual, to: expected) else {
                    throw LilaCompileError.invalidComptimeArgument(
                        param: tp.name,
                        expected: expectation,
                        actual: "'\(fname)' of type \(actual.descriptionName)"
                    )
                }
            default:
                guard let t = isAbstractComptime(arg), isTypeAssignable(t, to: expected) else {
                    throw LilaCompileError.invalidComptimeArgument(param: tp.name, expected: expectation, actual: arg.descriptionName)
                }
            }
        }
    }

    /// Registers the functions named by compile-time function arguments so monomorphization can
    /// find them after scopes are truncated. Returns `false` when a function is not yet declared
    /// and resolution is being deferred.
    @discardableResult
    static func registerComptimeFunctions(in types: [LilaType], ctx: inout CheckContext) throws -> Bool {
        for t in types {
            switch t {
            case .constant(.function(let n)):
                if ctx.env.comptimeFunctions[n] == nil {
                    if let sig = ctx.env.lookupFunctionByCanonical(n) {
                        ctx.env.comptimeFunctions[n] = sig
                    } else if ctx.deferFunctionConstants {
                        ctx.didDeferInstantiation = true
                        return false
                    } else {
                        throw LilaCompileError.undefinedFunction(n)
                    }
                }
            case .generic(_, let args):
                if try !registerComptimeFunctions(in: args, ctx: &ctx) { return false }
            case .function(let params, let ret, _, _):
                if try !registerComptimeFunctions(in: params + [ret], ctx: &ctx) { return false }
            default:
                break
            }
        }
        return true
    }

    /// Adds `#type:<name>` entries (declared types of integer compile-time parameters) so that
    /// substituted references to the parameter keep their declared type.
    static func withComptimeValueTypes(_ map: [String: LilaType], typeParams: [LilaTypeParam]) -> [String: LilaType] {
        var result = map
        for tp in typeParams {
            if case .comptimeValue(let t) = tp.kind { result["#type:" + tp.name] = t }
        }
        return result
    }

    /// Declares compile-time parameters as immutable variables for abstract body checking.
    static func bindComptimeParams(_ params: [LilaTypeParam], scopeIdx: Int, ctx: inout CheckContext) {
        for tp in params {
            if let t = tp.comptimeType {
                ctx.env.scopes[scopeIdx].variables[tp.name] = CheckedVarBinding(type: t, isMutable: false)
            }
        }
    }

    /// Returns the declared type of a visible struct/object field, if any.
    private static func functionFieldType(of type: LilaType, member: String, ctx: inout CheckContext) throws -> LilaType? {
        if isAbstractType(type, ctx: ctx) {
            return capabilities(for: type, ctx: ctx).fields[member]?.type
        }
        if let structDef = try lookupCheckedStruct(for: type, ctx: &ctx) {
            return structDef.fields.first(where: { $0.name == member })?.type
        }
        if let objDef = try lookupCheckedObject(for: type, ctx: &ctx),
           let field = objDef.fields.first(where: { $0.name == member }) {
            if field.visibility == .private && ctx.currentObjectType != objDef.name {
                throw LilaCompileError.inaccessibleMember(type: type.descriptionName, member: member)
            }
            return field.type
        }
        return nil
    }

    private static func lookupCheckedStruct(for type: LilaType, ctx: inout CheckContext) throws -> CheckedStructDef? {
        switch type {
        case .custom(let name):
            return ctx.env.lookupStruct(name)
        case .generic(let baseName, let args):
            guard let stDef = ctx.env.lookupStruct(baseName), !stDef.typeParams.isEmpty else {
                return nil
            }
            if args.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
                try ensureTypeReady(type, ctx: &ctx)
                return ctx.env.instantiatedStructs[mangleType(type)]
            }
            var map: [String: LilaType] = [:]
            for (i, tp) in stDef.typeParams.enumerated() where i < args.count {
                map[tp.name] = args[i]
            }
            let subFields = try stDef.fields.map {
                LilaStructField(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx))
            }
            return CheckedStructDef(
                name: stDef.name,
                isSealed: stDef.isSealed,
                typeParams: stDef.typeParams,
                conformances: stDef.conformances,
                fields: subFields,
                definingScopeDepth: stDef.definingScopeDepth
            )
        default:
            return nil
        }
    }

    private static func lookupCheckedObject(for type: LilaType, ctx: inout CheckContext) throws -> CheckedObjectDef? {
        switch type {
        case .custom(let name):
            return ctx.env.lookupObject(name)
        case .generic(let baseName, let args):
            guard let objDef = ctx.env.lookupObject(baseName), !objDef.typeParams.isEmpty else {
                return nil
            }
            if args.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
                try ensureTypeReady(type, ctx: &ctx)
                return ctx.env.instantiatedObjects[mangleType(type)]
            }
            var map: [String: LilaType] = [:]
            for (i, tp) in objDef.typeParams.enumerated() where i < args.count {
                map[tp.name] = args[i]
            }
            let subFields = try objDef.fields.map {
                LilaObjectField(
                    visibility: $0.visibility,
                    isMutable: $0.isMutable,
                    name: $0.name,
                    type: try substituteType($0.type, map: map, selfType: type, ctx: ctx),
                    defaultValue: $0.defaultValue
                )
            }
            var subMethods: [String: LilaObjectMethod] = [:]
            for (mName, m) in objDef.methods {
                let p = try m.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx))
                }
                let r = try substituteType(m.returnType, map: map, selfType: type, ctx: ctx)
                subMethods[mName] = LilaObjectMethod(
                    visibility: m.visibility,
                    isMutating: m.isMutating,
                    name: m.name,
                    params: p,
                    returnType: r,
                    body: m.body
                )
            }
            var subOps: [OperatorKey: LilaOperatorDecl] = [:]
            for (k, opDecl) in objDef.operators {
                let p = try opDecl.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx))
                }
                let r = try substituteType(opDecl.returnType, map: map, selfType: type, ctx: ctx)
                subOps[k] = LilaOperatorDecl(visibility: opDecl.visibility, op: opDecl.op, params: p, returnType: r, body: opDecl.body)
            }
            return CheckedObjectDef(
                name: objDef.name,
                isSealed: objDef.isSealed,
                typeParams: objDef.typeParams,
                conformances: objDef.conformances,
                associatedTypes: objDef.associatedTypes,
                fields: subFields,
                initializer: objDef.initializer,
                methods: subMethods,
                operators: subOps,
                definingScopeDepth: objDef.definingScopeDepth
            )
        default:
            return nil
        }
    }

    private static func lookupCheckedUnionInfo(
        for type: LilaType,
        ctx: inout CheckContext
    ) throws -> (def: CheckedUnionDef, baseName: String, runtimeName: String)? {
        switch type {
        case .custom(let name):
            guard let uDef = ctx.env.lookupUnion(name) else { return nil }
            return (uDef, uDef.name, uDef.name)
        case .generic(let baseName, let args):
            guard let uDef = ctx.env.lookupUnion(baseName), !uDef.typeParams.isEmpty else {
                return nil
            }
            let mangled = mangleType(type)
            if args.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
                try ensureTypeReady(type, ctx: &ctx)
                guard let mono = ctx.env.instantiatedUnions[mangled] else { return nil }
                return (mono, baseName, mangled)
            }
            var map: [String: LilaType] = [:]
            for (i, tp) in uDef.typeParams.enumerated() where i < args.count {
                map[tp.name] = args[i]
            }
            let subVariants = try uDef.variants.map { variant in
                LilaUnionVariant(
                    name: variant.name,
                    fields: try variant.fields.map {
                        LilaStructField(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx))
                    }
                )
            }
            let abstractUnion = CheckedUnionDef(
                name: uDef.name,
                isSealed: uDef.isSealed,
                typeParams: uDef.typeParams,
                conformances: uDef.conformances,
                variants: subVariants,
                definingScopeDepth: uDef.definingScopeDepth
            )
            return (abstractUnion, baseName, mangled)
        default:
            return nil
        }
    }

    // MARK: Call / Constructor / Conversion Checking

    private static func checkCall(
        name: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if let rawTypeArgs = explicitTypeArgs {
            let resolvedTypeArgs = try rawTypeArgs.map {
                let r = try ctx.env.resolveGenericArg($0, activeTypeParams: ctx.activeTypeParams)
                let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
                return try resolveAssociatedType(selfResolved, ctx: ctx)
            }
            return try checkCallWithResolvedTypeArgs(
                name: name,
                explicitTypeArgs: resolvedTypeArgs,
                args: args,
                expectedType: expectedType,
                ctx: &ctx
            )
        }
        return try checkCallWithResolvedTypeArgs(
            name: name,
            explicitTypeArgs: nil,
            args: args,
            expectedType: expectedType,
            ctx: &ctx
        )
    }

    private static func checkCallWithResolvedTypeArgs(
        name: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if ctx.activeTypeParams.keys.contains(name), comptimeParamType(name, ctx: ctx) == nil {
            throw LilaCompileError.undefinedFunction(name)
        }

        if name == "Array" && ctx.env.isImplicitReflectionArray && !ctx.allowImplicitReflectionArray {
            throw LilaCompileError.undefinedFunction(name)
        }

        if name == "__bufAlloc" || name == "__bufGet" || name == "__bufSet" || name == "__bufClear" || name == "__trap" {
            return try checkIntrinsicCall(name: name, explicitTypeArgs: explicitTypeArgs, args: args, ctx: &ctx)
        }

        // Calling a variable (or parameter) holding a function value.
        if let binding = ctx.env.lookupVariable(name), case .function = binding.type {
            if let typeArgs = explicitTypeArgs {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
            }
            return try checkExpr(.callValue(callee: .variable(name), args: args), expectedType: expectedType, ctx: &ctx)
        }

        if LilaType.builtInTypeNames.contains(name) {
            if let typeArgs = explicitTypeArgs {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
            }
            return try checkTypeCall(targetType: LilaType(name: name), args: args, ctx: &ctx)
        }

        if LilaType.builtInTypespecNames.contains(name) {
            throw LilaCompileError.typespecUsedAsConcreteType(name)
        }

        for scope in ctx.env.scopes.reversed() {
            if scope.typespecs[name] != nil || scope.typespecAliases[name] != nil {
                throw LilaCompileError.typespecUsedAsConcreteType(name)
            }
            if let ga = scope.genericAliases[name] {
                guard let explicit = explicitTypeArgs else {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: ga.typeParams.count, actual: 0)
                }
                let target = try LilaTypeEnv.expandGenericAlias(ga, args: explicit)
                return try checkTypeCall(targetType: target, args: args, ctx: &ctx)
            }
            if let aliasedType = scope.typeAliases[name] {
                if let typeArgs = explicitTypeArgs {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
                }
                return try checkTypeCall(targetType: aliasedType, args: args, ctx: &ctx)
            }
            if scope.newtypes[name] != nil {
                if let typeArgs = explicitTypeArgs {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
                }
                return try checkTypeCall(targetType: .custom(name), args: args, ctx: &ctx)
            }
            if let st = scope.structs[name] {
                if st.typeParams.isEmpty {
                    if let typeArgs = explicitTypeArgs {
                        throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
                    }
                    return try checkTypeCall(targetType: .custom(name), args: args, ctx: &ctx)
                }
                return try checkGenericStructCall(stDef: st, explicitTypeArgs: explicitTypeArgs, args: args, expectedType: expectedType, ctx: &ctx)
            }
            if let u = scope.unions[name] {
                if let variant = u.variants.first(where: { $0.name == name }) {
                    return try checkUnionVariantConstruction(
                        unionDef: u,
                        variant: variant,
                        explicitTypeArgs: explicitTypeArgs,
                        args: args,
                        expectedType: expectedType,
                        ctx: &ctx
                    )
                }
                throw LilaCompileError.undefinedFunction(name)
            }
            if let obj = scope.objects[name] {
                if obj.typeParams.isEmpty {
                    if let typeArgs = explicitTypeArgs {
                        throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
                    }
                    return try checkTypeCall(targetType: .custom(name), args: args, ctx: &ctx)
                }
                return try checkGenericObjectCall(objDef: obj, explicitTypeArgs: explicitTypeArgs, args: args, expectedType: expectedType, ctx: &ctx)
            }
            if let fn = scope.functions[name] {
                if fn.typeParams.isEmpty {
                    if let typeArgs = explicitTypeArgs {
                        throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
                    }
                    if fn.isComptime && !ctx.isInComptimeContext {
                        throw LilaCompileError.comptimeUnsupportedOperation(
                            "compile-time function '\(name)' can only be called inside a 'comptime' context"
                        )
                    }
                    let fnEff = effectiveEffects(for: fn)
                    try requireEffects(fnEff, operation: "calling '\(name)'", ctx: ctx)
                    try requirePureCall(calleeIsPure: fn.annotations.isPure || fn.isComptime, operation: "'\(name)'", ctx: ctx)
                    let loweredArgs = try checkCallArguments(args, params: fn.params, ctx: &ctx)
                    return (.call(name: fn.canonicalName, args: loweredArgs), fn.returnType)
                }
                return try checkGenericFunctionCall(sig: fn, explicitTypeArgs: explicitTypeArgs, args: args, expectedType: expectedType, ctx: &ctx)
            }
            if let fnAlias = scope.functionAliases[name] {
                if fnAlias.typeParams.isEmpty {
                    if let typeArgs = explicitTypeArgs {
                        throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
                    }
                    if fnAlias.isComptime && !ctx.isInComptimeContext {
                        throw LilaCompileError.comptimeUnsupportedOperation(
                            "compile-time function '\(name)' can only be called inside a 'comptime' context"
                        )
                    }
                    let fnEff = effectiveEffects(for: fnAlias)
                    try requireEffects(fnEff, operation: "calling '\(name)'", ctx: ctx)
                    try requirePureCall(calleeIsPure: fnAlias.annotations.isPure || fnAlias.isComptime, operation: "'\(name)'", ctx: ctx)
                    let loweredArgs = try checkCallArguments(args, params: fnAlias.params, ctx: &ctx)
                    return (.call(name: fnAlias.canonicalName, args: loweredArgs), fnAlias.returnType)
                }
                return try checkGenericFunctionCall(sig: fnAlias, explicitTypeArgs: explicitTypeArgs, args: args, expectedType: expectedType, ctx: &ctx)
            }
        }

        if name == "print" || name == "println" {
            if let typeArgs = explicitTypeArgs {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
            }
            try requireEffects(LilaEffectSet(effects: [.ioConsole]), operation: "'\(name)'", ctx: ctx)
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            guard args[0].label == nil else {
                throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: args[0].label!)
            }
            let (loweredArg, argType) = try checkExpr(args[0].expr, expectedType: nil, ctx: &ctx)
            guard argType != .void && ctx.env.eraseToRuntimeType(argType) != .void else {
                throw LilaCompileError.typeMismatch(expected: "non-Void value", actual: "Void")
            }
            if case .function = ctx.env.eraseToRuntimeType(argType) {
                throw LilaCompileError.typeMismatch(expected: "printable value", actual: argType.descriptionName)
            }
            return (.call(name: name, args: [LilaCallArg(label: nil, expr: loweredArg)]), .void)
        }

        if let (uDef, variant) = try resolveUnqualifiedVariant(name: name, expectedType: expectedType, ctx: &ctx) {
            return try checkUnionVariantConstruction(
                unionDef: uDef,
                variant: variant,
                explicitTypeArgs: explicitTypeArgs,
                args: args,
                expectedType: expectedType,
                ctx: &ctx
            )
        }

        throw LilaCompileError.undefinedFunction(name)
    }

    private static func checkIntrinsicCall(
        name: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if let label = args.first(where: { $0.label != nil })?.label {
            throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: label)
        }
        switch name {
        case "__trap":
            if let ta = explicitTypeArgs, !ta.isEmpty {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: ta.count)
            }
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            let (msgExpr, msgType) = try checkExpr(args[0].expr, expectedType: .string, ctx: &ctx)
            guard msgType == .string else {
                throw LilaCompileError.typeMismatch(expected: "String", actual: msgType.descriptionName)
            }
            return (.intrinsicCall(name: name, typeArgs: [], args: [msgExpr]), .void)

        case "__bufAlloc":
            guard let ta = explicitTypeArgs, ta.count == 1 else {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: explicitTypeArgs?.count ?? 0)
            }
            let elemType = ta[0]
            guard elemType != .void && ctx.env.eraseToRuntimeType(elemType) != .void else {
                throw LilaCompileError.voidVariable("__Buffer element")
            }
            try forbidComptimeOnlyTypeAtRuntime(elemType, contextDesc: "__bufAlloc", allowComptimeOnly: ctx.isInComptimeContext)
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            let (capExpr, capType) = try checkExpr(args[0].expr, expectedType: .int64, ctx: &ctx)
            guard capType == .int64 else {
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: capType.descriptionName)
            }
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [capExpr]), .buffer(elemType))

        case "__bufGet", "__bufClear":
            guard let ta = explicitTypeArgs, ta.count == 1 else {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: explicitTypeArgs?.count ?? 0)
            }
            let elemType = ta[0]
            guard args.count == 2 else {
                throw LilaCompileError.argumentCountMismatch(expected: 2, actual: args.count)
            }
            let expectedBuf = LilaType.buffer(elemType)
            let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedBuf, ctx: &ctx)
            guard bufType == expectedBuf else {
                throw LilaCompileError.typeMismatch(expected: expectedBuf.descriptionName, actual: bufType.descriptionName)
            }
            let (idxExpr, idxType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard idxType == .int64 else {
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: idxType.descriptionName)
            }
            let retType: LilaType = (name == "__bufGet") ? elemType : expectedBuf
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, idxExpr]), retType)

        case "__bufSet":
            guard let ta = explicitTypeArgs, ta.count == 1 else {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: explicitTypeArgs?.count ?? 0)
            }
            let elemType = ta[0]
            guard args.count == 3 else {
                throw LilaCompileError.argumentCountMismatch(expected: 3, actual: args.count)
            }
            let expectedBuf = LilaType.buffer(elemType)
            let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedBuf, ctx: &ctx)
            guard bufType == expectedBuf else {
                throw LilaCompileError.typeMismatch(expected: expectedBuf.descriptionName, actual: bufType.descriptionName)
            }
            let (idxExpr, idxType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard idxType == .int64 else {
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: idxType.descriptionName)
            }
            let (valExpr, valType) = try checkExpr(args[2].expr, expectedType: elemType, ctx: &ctx)
            guard isTypeAssignable(valType, to: elemType) else {
                throw LilaCompileError.typeMismatch(expected: elemType.descriptionName, actual: valType.descriptionName)
            }
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, idxExpr, valExpr]), expectedBuf)

        default:
            throw LilaCompileError.undefinedFunction(name)
        }
    }

    private static func checkGenericFunctionCall(
        sig: CheckedFunctionSig,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if sig.isComptime && !ctx.isInComptimeContext {
            throw LilaCompileError.comptimeUnsupportedOperation(
                "compile-time function '\(sig.canonicalName)' can only be called inside a 'comptime' context"
            )
        }
        let fnEff = effectiveEffects(for: sig)
        try requireEffects(fnEff, operation: "calling '\(sig.canonicalName)'", ctx: ctx)
        try requirePureCall(calleeIsPure: sig.annotations.isPure || sig.isComptime, operation: "'\(sig.canonicalName)'", ctx: ctx)
        guard args.count == sig.params.count else {
            throw LilaCompileError.argumentCountMismatch(expected: sig.params.count, actual: args.count)
        }
        for (i, param) in sig.params.enumerated() {
            if let label = args[i].label, label != param.name {
                throw LilaCompileError.typeMismatch(expected: param.name, actual: label)
            }
        }

        let paramTypes = sig.params.map(\.type)
        let (bindings, preChecked) = try inferTypeArguments(
            targetName: sig.canonicalName,
            typeParams: sig.typeParams,
            explicitTypeArgs: explicitTypeArgs,
            paramTypes: paramTypes,
            argExprs: args.map(\.expr),
            returnPattern: sig.returnType,
            expectedReturnType: expectedType,
            ctx: &ctx
        )

        let typeArgs = sig.typeParams.map { bindings[$0.name]! }
        try registerComptimeFunctions(in: typeArgs, ctx: &ctx)
        try verifyTypeArgsAgainstParams(
            name: sig.canonicalName,
            typeParams: sig.typeParams,
            args: typeArgs,
            selfType: nil,
            ctx: ctx
        )

        let subParams = try sig.params.map {
            LilaParam(name: $0.name, type: try substituteType($0.type, map: bindings, selfType: nil, ctx: ctx), isTakes: $0.isTakes)
        }
        let subRet = try substituteType(sig.returnType, map: bindings, selfType: nil, ctx: ctx)

        let loweredArgs = try checkPointerAwareCallArguments(
            args,
            params: subParams,
            preChecked: preChecked,
            ctx: &ctx
        )

        // If inside an abstract generic context or any type arg is still abstract, keep `.genericCall`.
        if !ctx.activeTypeParams.isEmpty || !typeArgs.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
            return (.genericCall(name: sig.canonicalName, typeArgs: typeArgs, args: loweredArgs), subRet)
        }

        // Monomorphize concrete specialization
        let monoName = "\(sig.canonicalName)__mono<\(typeArgs.map(mangleType).joined(separator: ","))>"
        if ctx.env.instantiatedFunctions[monoName] == nil {
            guard !ctx.activeMonoKeys.contains(monoName) else {
                // Recursive call to currently monomorphizing function
                return (.call(name: monoName, args: loweredArgs), subRet)
            }
            guard ctx.activeMonoKeys.count < 64 else {
                throw LilaCompileError.genericRecursionLimitExceeded(monoName)
            }
            ctx.activeMonoKeys.append(monoName)
            defer { ctx.activeMonoKeys.removeLast() }

            for ta in typeArgs { try ensureTypeReady(ta, ctx: &ctx) }
            try ensureTypeReady(subRet, ctx: &ctx)
            for p in subParams { try ensureTypeReady(p.type, ctx: &ctx) }

            ctx.env.instantiatedFunctions[monoName] = CheckedFunctionSig(
                annotations: sig.annotations,
                isComptime: sig.isComptime,
                canonicalName: monoName,
                typeParams: [],
                params: subParams,
                returnType: subRet,
                rawBody: nil,
                definingScopeDepth: sig.definingScopeDepth
            )

            let depth = min(sig.definingScopeDepth, ctx.env.scopes.count - 1)
            let savedScopes = Array(ctx.env.scopes.dropFirst(depth + 1))
            ctx.env.scopes = Array(ctx.env.scopes.prefix(depth + 1))
            defer { ctx.env.scopes.append(contentsOf: savedScopes) }

            let loweredBody = try ctx.withSavedState { ctx -> [LilaStmt] in
                ctx.activeTypeParams = [:]
                ctx.currentReturnType = subRet
                ctx.currentObjectType = nil
                ctx.currentSelfType = nil
                ctx.selfMode = nil
                ctx.loopDepth = 0
                ctx.currentAssociatedTypes = [:]
                ctx.isInExternalExtension = false
                ctx.isInComptimeContext = sig.isComptime
                ctx.currentIsPure = sig.annotations.isPure
                ctx.currentAllowedEffects = sig.isComptime ? .none : sig.annotations.effectiveEffects(default: .none)

                let rawBody = sig.rawBody ?? []
                let bodyMap = withComptimeValueTypes(bindings, typeParams: sig.typeParams)
                let subBody = try rawBody.map { try substituteStmt($0, map: bodyMap, selfType: nil, ctx: ctx) }

                ctx.env.pushScope()
                defer { ctx.env.popScope() }
                let bodyScopeIdx = ctx.env.scopes.count - 1
                ctx.currentParamNames = Set(subParams.map(\.name))
                ctx.currentParamScopeDepth = bodyScopeIdx
                for param in subParams {
                    ctx.env.scopes[bodyScopeIdx].variables[param.name] = CheckedVarBinding(type: param.type, isMutable: true)
                }
                return try checkStatementList(subBody, ctx: &ctx)
            }

            if sig.isComptime {
                let fullSig = CheckedFunctionSig(
                    annotations: sig.annotations,
                    isComptime: true,
                    canonicalName: monoName,
                    typeParams: [],
                    params: subParams,
                    returnType: subRet,
                    rawBody: nil,
                    comptimeBody: loweredBody,
                    definingScopeDepth: sig.definingScopeDepth
                )
                ctx.env.comptimeFunctions[monoName] = fullSig
                ctx.env.instantiatedFunctions[monoName] = fullSig
            } else {
                let erasedParams = subParams.map { LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type)) }
                let erasedRet = ctx.env.eraseToRuntimeType(subRet)
                // Emit where every function referenced by compile-time arguments is also visible.
                var emitDepth = sig.definingScopeDepth
                for ta in typeArgs {
                    if case .constant(.function(let fname)) = ta, let fsig = ctx.env.comptimeFunctions[fname] {
                        emitDepth = max(emitDepth, fsig.definingScopeDepth)
                    }
                }
                ctx.emittedMonoDeclsByDepth[emitDepth, default: []].append(
                    .funcDecl(
                        annotations: sig.annotations,
                        isComptime: false,
                        name: monoName,
                        typeParams: [],
                        params: erasedParams,
                        returnType: erasedRet,
                        body: loweredBody
                    )
                )
            }
        }

        return (.call(name: monoName, args: loweredArgs), subRet)
    }

    private static func checkGenericStructCall(
        stDef: CheckedStructDef,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let name = stDef.name
        if let explicit = explicitTypeArgs,
           explicit.count == stDef.typeParams.count,
           args.count == 1,
           args[0].label == nil,
           !isUntypedNumericExpr(args[0].expr) {
            let instantiated = LilaType.generic(name: name, args: explicit)
            let (checkedArg, argType) = try checkExpr(args[0].expr, expectedType: nil, ctx: &ctx)
            if ctx.env.isNewtypeDescendant(argType, of: instantiated) {
                try verifyTypeArgsAgainstParams(name: name, typeParams: stDef.typeParams, args: explicit, selfType: instantiated, ctx: ctx)
                if ctx.activeTypeParams.isEmpty && explicit.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
                    try ensureTypeReady(instantiated, ctx: &ctx)
                }
                return (checkedArg, instantiated)
            }
        }
        let paramTypes = try matchStructArgTypes(stDef: stDef, args: args)
        let selfPattern = LilaType.generic(name: name, args: stDef.typeParams.map { .custom($0.name) })
        let (bindings, _) = try inferTypeArguments(
            targetName: name,
            typeParams: stDef.typeParams,
            explicitTypeArgs: explicitTypeArgs,
            paramTypes: paramTypes,
            argExprs: args.map(\.expr),
            returnPattern: selfPattern,
            expectedReturnType: expectedType,
            ctx: &ctx
        )

        let typeArgs = stDef.typeParams.map { bindings[$0.name]! }
        try registerComptimeFunctions(in: typeArgs, ctx: &ctx)
        let instantiatedType = LilaType.generic(name: name, args: typeArgs)
        try verifyTypeArgsAgainstParams(
            name: name,
            typeParams: stDef.typeParams,
            args: typeArgs,
            selfType: instantiatedType,
            ctx: ctx
        )

        if !ctx.activeTypeParams.isEmpty || !typeArgs.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
            let subFields = try stDef.fields.map {
                LilaStructField(name: $0.name, type: try substituteType($0.type, map: bindings, selfType: instantiatedType, ctx: ctx))
            }
            let abstractStruct = CheckedStructDef(
                name: name,
                isSealed: stDef.isSealed,
                typeParams: [],
                conformances: [],
                fields: subFields,
                definingScopeDepth: stDef.definingScopeDepth
            )
            let loweredArgs = try checkStructConstructor(structDef: abstractStruct, args: args, ctx: &ctx)
            return (.genericCall(name: name, typeArgs: typeArgs, args: loweredArgs), instantiatedType)
        }

        try ensureTypeReady(instantiatedType, ctx: &ctx)
        let mangled = mangleType(instantiatedType)
        guard let monoDef = ctx.env.instantiatedStructs[mangled] else {
            throw LilaCompileError.undefinedType(mangled)
        }
        let loweredArgs = try checkStructConstructor(structDef: monoDef, args: args, ctx: &ctx)
        return (.call(name: mangled, args: loweredArgs), instantiatedType)
    }

    private static func checkGenericObjectCall(
        objDef: CheckedObjectDef,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let name = objDef.name
        if let explicit = explicitTypeArgs,
           explicit.count == objDef.typeParams.count,
           args.count == 1,
           args[0].label == nil,
           !isUntypedNumericExpr(args[0].expr) {
            let instantiated = LilaType.generic(name: name, args: explicit)
            let (checkedArg, argType) = try checkExpr(args[0].expr, expectedType: nil, ctx: &ctx)
            if ctx.env.isNewtypeDescendant(argType, of: instantiated) {
                try verifyTypeArgsAgainstParams(name: name, typeParams: objDef.typeParams, args: explicit, selfType: instantiated, ctx: ctx)
                if ctx.activeTypeParams.isEmpty && explicit.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
                    try ensureTypeReady(instantiated, ctx: &ctx)
                }
                return (checkedArg, instantiated)
            }
        }
        let paramTypes = try matchObjectArgTypes(objDef: objDef, args: args)
        let selfPattern = LilaType.generic(name: name, args: objDef.typeParams.map { .custom($0.name) })
        let (bindings, _) = try inferTypeArguments(
            targetName: name,
            typeParams: objDef.typeParams,
            explicitTypeArgs: explicitTypeArgs,
            paramTypes: paramTypes,
            argExprs: args.map(\.expr),
            returnPattern: selfPattern,
            expectedReturnType: expectedType,
            ctx: &ctx
        )

        let typeArgs = objDef.typeParams.map { bindings[$0.name]! }
        try registerComptimeFunctions(in: typeArgs, ctx: &ctx)
        let instantiatedType = LilaType.generic(name: name, args: typeArgs)
        try verifyTypeArgsAgainstParams(
            name: name,
            typeParams: objDef.typeParams,
            args: typeArgs,
            selfType: instantiatedType,
            ctx: ctx
        )

        if !ctx.activeTypeParams.isEmpty || !typeArgs.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
            let subFields = try objDef.fields.map {
                LilaObjectField(
                    visibility: $0.visibility,
                    isMutable: $0.isMutable,
                    name: $0.name,
                    type: try substituteType($0.type, map: bindings, selfType: instantiatedType, ctx: ctx),
                    defaultValue: $0.defaultValue
                )
            }
            let subInit: LilaObjectInit? = try objDef.initializer.map { initDef in
                let p = try initDef.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: bindings, selfType: instantiatedType, ctx: ctx))
                }
                return LilaObjectInit(annotations: initDef.annotations, visibility: initDef.visibility, params: p, body: initDef.body)
            }
            let abstractObj = CheckedObjectDef(
                annotations: objDef.annotations,
                name: name,
                isSealed: objDef.isSealed,
                typeParams: [],
                conformances: [],
                associatedTypes: objDef.associatedTypes,
                fields: subFields,
                initializer: subInit,
                methods: objDef.methods,
                operators: objDef.operators,
                definingScopeDepth: objDef.definingScopeDepth
            )
            let loweredArgs = try checkObjectConstructor(objDef: abstractObj, args: args, ctx: &ctx)
            return (.genericCall(name: name, typeArgs: typeArgs, args: loweredArgs), instantiatedType)
        }

        try ensureTypeReady(instantiatedType, ctx: &ctx)
        let mangled = mangleType(instantiatedType)
        guard let monoDef = ctx.env.instantiatedObjects[mangled] else {
            throw LilaCompileError.undefinedType(mangled)
        }
        let loweredArgs = try checkObjectConstructor(objDef: monoDef, args: args, ctx: &ctx)
        return (.call(name: mangled, args: loweredArgs), instantiatedType)
    }

    private static func matchStructArgTypes(stDef: CheckedStructDef, args: [LilaCallArg]) throws -> [LilaType] {
        let hasLabels = args.contains { $0.label != nil }
        if hasLabels {
            var seen = Set<String>()
            var result: [LilaType] = []
            for arg in args {
                guard let label = arg.label else {
                    throw LilaCompileError.unknownStructField(structName: stDef.name, fieldName: "(positional)")
                }
                guard let fieldDef = stDef.fields.first(where: { $0.name == label }) else {
                    throw LilaCompileError.unknownStructField(structName: stDef.name, fieldName: label)
                }
                if seen.contains(label) {
                    throw LilaCompileError.duplicateArgumentLabel(type: stDef.name, label: label)
                }
                seen.insert(label)
                result.append(fieldDef.type)
            }
            return result
        } else {
            guard args.count == stDef.fields.count else {
                throw LilaCompileError.argumentCountMismatch(expected: stDef.fields.count, actual: args.count)
            }
            return stDef.fields.map(\.type)
        }
    }

    private static func matchObjectArgTypes(objDef: CheckedObjectDef, args: [LilaCallArg]) throws -> [LilaType] {
        if let initDef = objDef.initializer {
            guard args.count == initDef.params.count else {
                throw LilaCompileError.argumentCountMismatch(expected: initDef.params.count, actual: args.count)
            }
            for (i, p) in initDef.params.enumerated() {
                if let label = args[i].label, label != p.name {
                    throw LilaCompileError.typeMismatch(expected: p.name, actual: label)
                }
            }
            return initDef.params.map(\.type)
        } else {
            let hasLabels = args.contains { $0.label != nil }
            if hasLabels {
                var seen = Set<String>()
                var result: [LilaType] = []
                for arg in args {
                    guard let label = arg.label else {
                        throw LilaCompileError.unknownObjectField(objectName: objDef.name, fieldName: "(positional)")
                    }
                    guard let fieldDef = objDef.fields.first(where: { $0.name == label }) else {
                        throw LilaCompileError.unknownObjectField(objectName: objDef.name, fieldName: label)
                    }
                    if seen.contains(label) {
                        throw LilaCompileError.duplicateArgumentLabel(type: objDef.name, label: label)
                    }
                    seen.insert(label)
                    result.append(fieldDef.type)
                }
                return result
            } else {
                guard args.count <= objDef.fields.count else {
                    throw LilaCompileError.argumentCountMismatch(expected: objDef.fields.count, actual: args.count)
                }
                return objDef.fields.prefix(args.count).map(\.type)
            }
        }
    }

    private static func inferTypeArguments(
        targetName: String,
        typeParams: [LilaTypeParam],
        explicitTypeArgs: [LilaType]?,
        paramTypes: [LilaType],
        argExprs: [LilaExpr],
        returnPattern: LilaType,
        expectedReturnType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (bindings: [String: LilaType], preChecked: [(LilaExpr, LilaType)?]) {
        var preChecked: [(LilaExpr, LilaType)?] = Array(repeating: nil, count: argExprs.count)

        if let explicit = explicitTypeArgs {
            guard explicit.count == typeParams.count else {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: targetName,
                    expected: typeParams.count,
                    actual: explicit.count
                )
            }
            var bindings: [String: LilaType] = [:]
            for (i, tp) in typeParams.enumerated() {
                bindings[tp.name] = explicit[i]
            }
            return (bindings, preChecked)
        }

        let paramNames = Set(typeParams.map(\.name))
        var bindings: [String: LilaType] = [:]

        // Phase 0: Unify expected return/constructed type first so nested/unqualified variants get context
        if let exp = expectedReturnType {
            var tempBindings = bindings
            if unifyType(pattern: returnPattern, concrete: exp, typeParamNames: paramNames, bindings: &tempBindings) {
                bindings = tempBindings
            }
        }

        // Phase A: Non-untyped-numeric argument unification (deferring args that need inference from later args)
        var deferredIndices: [Int] = []
        for i in 0..<argExprs.count where i < paramTypes.count {
            if !isUntypedNumericExpr(argExprs[i]) {
                let subPat = substituteTypeRaw(paramTypes[i], map: bindings, selfType: nil)
                let hint: LilaType? = (!containsAnyTypeParam(subPat, paramNames) && (isConcreteType(subPat, ctx: ctx) || isAbstractType(subPat, ctx: ctx))) ? subPat : nil
                do {
                    let (checkedExpr, actualType) = try checkExpr(argExprs[i], expectedType: hint, ctx: &ctx)
                    preChecked[i] = (checkedExpr, actualType)
                    _ = unifyType(pattern: paramTypes[i], concrete: actualType, typeParamNames: paramNames, bindings: &bindings)
                } catch LilaCompileError.cannotInferTypeArgument, LilaCompileError.ambiguousVariant {
                    deferredIndices.append(i)
                }
            }
        }

        // Phase C: Untyped numeric literal arguments
        for i in 0..<argExprs.count where i < paramTypes.count && preChecked[i] == nil && isUntypedNumericExpr(argExprs[i]) {
            let subPat = substituteTypeRaw(paramTypes[i], map: bindings, selfType: nil)
            let hint: LilaType? = (!containsAnyTypeParam(subPat, paramNames) && (subPat.isNumeric || isAbstractType(subPat, ctx: ctx))) ? subPat : nil
            let (checkedExpr, actualType) = try checkExpr(argExprs[i], expectedType: hint, ctx: &ctx)
            preChecked[i] = (checkedExpr, actualType)
            _ = unifyType(pattern: paramTypes[i], concrete: actualType, typeParamNames: paramNames, bindings: &bindings)
        }

        // Phase A2: Retry deferred arguments now that bindings from other arguments and numeric literals are available
        while !deferredIndices.isEmpty {
            var remaining: [Int] = []
            var progressed = false
            for i in deferredIndices {
                let subPat = substituteTypeRaw(paramTypes[i], map: bindings, selfType: nil)
                let hint: LilaType? = (!containsAnyTypeParam(subPat, paramNames) && (isConcreteType(subPat, ctx: ctx) || isAbstractType(subPat, ctx: ctx))) ? subPat : nil
                do {
                    let (checkedExpr, actualType) = try checkExpr(argExprs[i], expectedType: hint, ctx: &ctx)
                    preChecked[i] = (checkedExpr, actualType)
                    _ = unifyType(pattern: paramTypes[i], concrete: actualType, typeParamNames: paramNames, bindings: &bindings)
                    progressed = true
                } catch LilaCompileError.cannotInferTypeArgument, LilaCompileError.ambiguousVariant {
                    remaining.append(i)
                }
            }
            if !progressed {
                let firstIdx = remaining[0]
                let subPat = substituteTypeRaw(paramTypes[firstIdx], map: bindings, selfType: nil)
                let hint: LilaType? = (!containsAnyTypeParam(subPat, paramNames) && (isConcreteType(subPat, ctx: ctx) || isAbstractType(subPat, ctx: ctx))) ? subPat : nil
                _ = try checkExpr(argExprs[firstIdx], expectedType: hint, ctx: &ctx)
                break
            }
            deferredIndices = remaining
        }

        // Phase D: Infer remaining unbound params from constraints of bound params (e.g., `<E, C: Container<E>>`)
        var progressed = true
        while progressed {
            progressed = false
            for tp in typeParams {
                guard let bound = bindings[tp.name], let constraint = tp.constraint else { continue }
                var refs: [LilaTypespecRef] = []
                collectNamedRefs(in: constraint, into: &refs)
                for ref in refs where !ref.typeArgs.isEmpty {
                    let matches = findConformanceTypeArgs(of: bound, to: ref.name, ctx: ctx)
                    if matches.count == 1, matches[0].count == ref.typeArgs.count {
                        for (patArg, concArg) in zip(ref.typeArgs, matches[0]) {
                            let beforeCount = bindings.count
                            _ = unifyType(pattern: patArg, concrete: concArg, typeParamNames: paramNames, bindings: &bindings)
                            if bindings.count > beforeCount {
                                progressed = true
                            }
                        }
                    }
                }
            }
        }

        // Phase E: Verify every type parameter was bound
        for tp in typeParams {
            guard bindings[tp.name] != nil else {
                if tp.isComptime {
                    throw LilaCompileError.comptimeArgumentRequired(param: tp.name, target: targetName)
                }
                throw LilaCompileError.cannotInferTypeArgument(param: tp.name, target: targetName)
            }
        }

        return (bindings, preChecked)
    }

    private static func containsAnyTypeParam(_ type: LilaType, _ paramNames: Set<String>) -> Bool {
        switch type {
        case .custom(let name):
            return paramNames.contains(name)
        case .generic(_, let args):
            return args.contains { containsAnyTypeParam($0, paramNames) }
        case .buffer(let elem):
            return containsAnyTypeParam(elem, paramNames)
        case .associated(let base, _):
            return containsAnyTypeParam(base, paramNames)
        case .function(let params, let ret, _, _):
            return params.contains { containsAnyTypeParam($0, paramNames) } || containsAnyTypeParam(ret, paramNames)
        default:
            return false
        }
    }

    private static func collectNamedRefs(in expr: LilaTypespecExpr, into refs: inout [LilaTypespecRef]) {
        switch expr {
        case .named(let name, let args):
            refs.append(LilaTypespecRef(name: name, typeArgs: args))
        case .intersection(let l, let r):
            collectNamedRefs(in: l, into: &refs)
            collectNamedRefs(in: r, into: &refs)
        case .union, .behavioral:
            break
        }
    }

    private static func checkTypeCall(
        targetType: LilaType,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if targetType.isNumeric {
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            guard args[0].label == nil else {
                throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: args[0].label!)
            }
            let argExpr = args[0].expr
            let checkedArg: LilaExpr
            let argType: LilaType

            if case .intLiteral(let raw) = argExpr {
                if let v64 = Int64(raw) {
                    checkedArg = .int64(v64)
                    argType = .int64
                } else if let u64 = UInt64(raw) {
                    checkedArg = .uint64(u64)
                    argType = .uint64
                } else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: "UInt64")
                }
            } else {
                (checkedArg, argType) = try checkExpr(argExpr, expectedType: nil, ctx: &ctx)
            }

            if ctx.env.isNewtypeDescendant(argType, of: targetType) {
                return (checkedArg, targetType)
            }
            if argType.isNumeric {
                return (.numericConvert(target: targetType, expr: checkedArg), targetType)
            }
            throw LilaCompileError.invalidConversion(from: argType.descriptionName, to: targetType.descriptionName)
        }

        if targetType == .string || targetType == .bool || targetType == .void {
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            guard args[0].label == nil else {
                throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: args[0].label!)
            }
            let (checkedArg, argType) = try checkExpr(args[0].expr, expectedType: nil, ctx: &ctx)
            if ctx.env.isNewtypeDescendant(argType, of: targetType) {
                return (checkedArg, targetType)
            }
            throw LilaCompileError.invalidConversion(from: argType.descriptionName, to: targetType.descriptionName)
        }

        // Generic type alias (e.g., `alias IntBox = Box<Int>` -> `IntBox(42)`)
        if case .generic(let baseName, let typeArgs) = targetType {
            if let st = ctx.env.lookupStruct(baseName) {
                return try checkGenericStructCall(stDef: st, explicitTypeArgs: typeArgs, args: args, expectedType: nil, ctx: &ctx)
            }
            if let obj = ctx.env.lookupObject(baseName) {
                return try checkGenericObjectCall(objDef: obj, explicitTypeArgs: typeArgs, args: args, expectedType: nil, ctx: &ctx)
            }
            if let uDef = ctx.env.lookupUnion(baseName),
               typeArgs.count == uDef.typeParams.count,
               args.count == 1,
               args[0].label == nil,
               !isUntypedNumericExpr(args[0].expr) {
                let (checkedArg, argType) = try checkExpr(args[0].expr, expectedType: nil, ctx: &ctx)
                if ctx.env.isNewtypeDescendant(argType, of: targetType) {
                    try verifyTypeArgsAgainstParams(name: baseName, typeParams: uDef.typeParams, args: typeArgs, selfType: targetType, ctx: ctx)
                    if ctx.activeTypeParams.isEmpty && typeArgs.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
                        try ensureTypeReady(targetType, ctx: &ctx)
                    }
                    return (checkedArg, targetType)
                }
            }
            throw LilaCompileError.undefinedType(targetType.descriptionName)
        }

        guard case .custom(let typeName) = targetType else {
            throw LilaCompileError.undefinedType(targetType.descriptionName)
        }

        if let ntDef = ctx.env.lookupNewtype(typeName) {
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            guard args[0].label == nil else {
                throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: args[0].label!)
            }
            let rawArgExpr = args[0].expr
            let baseErased = ctx.env.eraseToRuntimeType(ntDef.baseRuntimeType)
            let hint: LilaType? = (isUntypedNumericExpr(rawArgExpr) && baseErased.isNumeric)
                ? baseErased
                : nil
            let (checkedArg, argType) = try checkExpr(rawArgExpr, expectedType: hint, ctx: &ctx)

            let valid = (argType == targetType) ||
                        ctx.env.isNewtypeDescendant(targetType, of: argType) ||
                        ctx.env.isNewtypeDescendant(argType, of: targetType)
            guard valid else {
                throw LilaCompileError.invalidConversion(from: argType.descriptionName, to: typeName)
            }
            return (checkedArg, targetType)
        }

        if let structDef = ctx.env.lookupStruct(typeName) {
            if args.count == 1 && args[0].label == nil && !isUntypedNumericExpr(args[0].expr) {
                let (checkedArg, argType) = try checkExpr(args[0].expr, expectedType: nil, ctx: &ctx)
                if ctx.env.isNewtypeDescendant(argType, of: targetType) {
                    return (checkedArg, targetType)
                }
            }
            let loweredArgs = try checkStructConstructor(structDef: structDef, args: args, ctx: &ctx)
            return (.call(name: typeName, args: loweredArgs), targetType)
        }

        if let objDef = ctx.env.lookupObject(typeName) {
            if args.count == 1 && args[0].label == nil && !isUntypedNumericExpr(args[0].expr) {
                let (checkedArg, argType) = try checkExpr(args[0].expr, expectedType: nil, ctx: &ctx)
                if ctx.env.isNewtypeDescendant(argType, of: targetType) {
                    return (checkedArg, targetType)
                }
            }
            let loweredArgs = try checkObjectConstructor(objDef: objDef, args: args, ctx: &ctx)
            return (.call(name: typeName, args: loweredArgs), targetType)
        }

        if ctx.env.lookupUnion(typeName) != nil {
            if args.count == 1 && args[0].label == nil && !isUntypedNumericExpr(args[0].expr) {
                let (checkedArg, argType) = try checkExpr(args[0].expr, expectedType: nil, ctx: &ctx)
                if ctx.env.isNewtypeDescendant(argType, of: targetType) {
                    return (checkedArg, targetType)
                }
            }
        }

        throw LilaCompileError.undefinedType(typeName)
    }

    private static func checkCallArguments(
        _ args: [LilaCallArg],
        params: [LilaParam],
        ctx: inout CheckContext,
        stripMismatchedLabels: Bool = false
    ) throws -> [LilaCallArg] {
        return try checkPointerAwareCallArguments(
            args,
            params: params,
            preChecked: nil,
            ctx: &ctx,
            stripMismatchedLabels: stripMismatchedLabels
        )
    }

    private static func checkStructConstructor(
        structDef: CheckedStructDef,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> [LilaCallArg] {
        let name = structDef.name
        let hasLabels = args.contains { $0.label != nil }
        var loweredArgs: [LilaCallArg] = []

        if hasLabels {
            var seenFields = Set<String>()
            for arg in args {
                guard let label = arg.label else {
                    throw LilaCompileError.unknownStructField(structName: name, fieldName: "(positional)")
                }
                guard arg.marker == .none else {
                    throw LilaCompileError.pointerError(code: .LP015, message: "unexpected marker in struct constructor '\(name)'")
                }
                guard let fieldDef = structDef.fields.first(where: { $0.name == label }) else {
                    throw LilaCompileError.unknownStructField(structName: name, fieldName: label)
                }
                if seenFields.contains(label) {
                    throw LilaCompileError.duplicateArgumentLabel(type: name, label: label)
                }
                let expectedExprType = fieldDef.type.pointeeType ?? fieldDef.type
                let (checkedExpr, valType) = try checkExpr(arg.expr, expectedType: expectedExprType, ctx: &ctx)
                let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: arg.expr,
                    loweredValue: checkedExpr,
                    inferredType: valType,
                    targetType: fieldDef.type,
                    isMutableBinding: true,
                    contextDesc: "struct field '\(name).\(label)'",
                    ctx: &ctx
                )
                seenFields.insert(label)
                loweredArgs.append(LilaCallArg(label: label, expr: finalExpr))
            }
            for fieldDef in structDef.fields {
                if !seenFields.contains(fieldDef.name) {
                    throw LilaCompileError.missingStructField(structName: name, fieldName: fieldDef.name)
                }
            }
        } else {
            guard args.count == structDef.fields.count else {
                throw LilaCompileError.argumentCountMismatch(expected: structDef.fields.count, actual: args.count)
            }
            for (i, fieldDef) in structDef.fields.enumerated() {
                guard args[i].marker == .none else {
                    throw LilaCompileError.pointerError(code: .LP015, message: "unexpected marker in struct constructor '\(name)'")
                }
                let expectedExprType = fieldDef.type.pointeeType ?? fieldDef.type
                let (checkedExpr, valType) = try checkExpr(args[i].expr, expectedType: expectedExprType, ctx: &ctx)
                let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: args[i].expr,
                    loweredValue: checkedExpr,
                    inferredType: valType,
                    targetType: fieldDef.type,
                    isMutableBinding: true,
                    contextDesc: "struct field '\(name).\(fieldDef.name)'",
                    ctx: &ctx
                )
                loweredArgs.append(LilaCallArg(label: nil, expr: finalExpr))
            }
        }
        return loweredArgs
    }

    private static func checkObjectConstructor(
        objDef: CheckedObjectDef,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> [LilaCallArg] {
        let name = objDef.name
        if let initDef = objDef.initializer {
            if initDef.visibility == .private && ctx.currentObjectType != name {
                throw LilaCompileError.inaccessibleMember(type: name, member: "init")
            }
            let (initEffects, initPure) = effectiveMemberEffects(initDef.annotations, on: objDef)
            try requireEffects(initEffects, operation: "initializer of '\(name)'", ctx: ctx)
            try requirePureCall(calleeIsPure: initPure, operation: "initializer of '\(name)'", ctx: ctx)
            return try checkCallArguments(args, params: initDef.params, ctx: &ctx)
        } else {
            var initialized = Set<String>()
            for field in objDef.fields where field.defaultValue != nil {
                initialized.insert(field.name)
            }
            var loweredArgs: [LilaCallArg] = []
            let hasLabels = args.contains { $0.label != nil }
            if hasLabels {
                var seenLabels = Set<String>()
                for arg in args {
                    guard let label = arg.label else {
                        throw LilaCompileError.unknownObjectField(objectName: name, fieldName: "(positional)")
                    }
                    guard let fieldDef = objDef.fields.first(where: { $0.name == label }) else {
                        throw LilaCompileError.unknownObjectField(objectName: name, fieldName: label)
                    }
                    if seenLabels.contains(label) {
                        throw LilaCompileError.duplicateArgumentLabel(type: name, label: label)
                    }
                    seenLabels.insert(label)
                    let (checkedExpr, valType) = try checkExpr(arg.expr, expectedType: fieldDef.type, ctx: &ctx)
                    guard isTypeAssignable(valType, to: fieldDef.type) else {
                        throw LilaCompileError.typeMismatch(expected: fieldDef.type.descriptionName, actual: valType.descriptionName)
                    }
                    initialized.insert(label)
                    loweredArgs.append(LilaCallArg(label: label, expr: checkedExpr))
                }
            } else {
                guard args.count <= objDef.fields.count else {
                    throw LilaCompileError.argumentCountMismatch(expected: objDef.fields.count, actual: args.count)
                }
                for (i, arg) in args.enumerated() {
                    let fieldDef = objDef.fields[i]
                    let (checkedExpr, valType) = try checkExpr(arg.expr, expectedType: fieldDef.type, ctx: &ctx)
                    guard isTypeAssignable(valType, to: fieldDef.type) else {
                        throw LilaCompileError.typeMismatch(expected: fieldDef.type.descriptionName, actual: valType.descriptionName)
                    }
                    initialized.insert(fieldDef.name)
                    loweredArgs.append(LilaCallArg(label: nil, expr: checkedExpr))
                }
            }
            for fieldDef in objDef.fields {
                if !initialized.contains(fieldDef.name) {
                    throw LilaCompileError.missingObjectField(objectName: name, fieldName: fieldDef.name)
                }
            }
            return loweredArgs
        }
    }

    // MARK: Self Replacement for Lowered Extension Methods

    private static func replaceSelfRef(in stmts: [LilaStmt], withVar varName: String) -> [LilaStmt] {
        stmts.map { replaceSelfRef(in: $0, withVar: varName) }
    }

    private static func replaceSelfRef(in stmt: LilaStmt, withVar varName: String) -> LilaStmt {
        switch stmt {
        case .letDecl(let n, let t, let v):
            return .letDecl(name: n, type: t, value: replaceSelfRef(in: v, withVar: varName))
        case .varDecl(let n, let t, let v):
            return .varDecl(name: n, type: t, value: replaceSelfRef(in: v, withVar: varName))
        case .assignment(let n, let v):
            return .assignment(name: n, value: replaceSelfRef(in: v, withVar: varName))
        case .memberAssignment(let target, let member, let v):
            return .memberAssignment(target: replaceSelfRef(in: target, withVar: varName), member: member, value: replaceSelfRef(in: v, withVar: varName))
        case .subscriptAssignment(let target, let index, let v):
            return .subscriptAssignment(
                target: replaceSelfRef(in: target, withVar: varName),
                index: replaceSelfRef(in: index, withVar: varName),
                value: replaceSelfRef(in: v, withVar: varName)
            )
        case .forEachLoop(let v, let coll, let b):
            return .forEachLoop(varName: v, collection: replaceSelfRef(in: coll, withVar: varName), body: replaceSelfRef(in: b, withVar: varName))
        case .builtInCall(let n, let arg):
            return .builtInCall(name: n, arg: replaceSelfRef(in: arg, withVar: varName))
        case .ifElse(let c, let t, let e):
            return .ifElse(
                cond: replaceSelfRef(in: c, withVar: varName),
                thenBranch: replaceSelfRef(in: t, withVar: varName),
                elseBranch: e.map { replaceSelfRef(in: $0, withVar: varName) }
            )
        case .matchStmt(let subject, let arms):
            return .matchStmt(
                subject: replaceSelfRef(in: subject, withVar: varName),
                arms: arms.map { LilaMatchArm(pattern: $0.pattern, body: replaceSelfRef(in: $0.body, withVar: varName)) }
            )
        case .whileLoop(let c, let b):
            return .whileLoop(cond: replaceSelfRef(in: c, withVar: varName), body: replaceSelfRef(in: b, withVar: varName))
        case .forLoop(let v, let s, let e, let b):
            return .forLoop(
                varName: v,
                start: replaceSelfRef(in: s, withVar: varName),
                end: replaceSelfRef(in: e, withVar: varName),
                body: replaceSelfRef(in: b, withVar: varName)
            )
        case .returnStmt(let e):
            return .returnStmt(e.map { replaceSelfRef(in: $0, withVar: varName) })
        case .funcDecl(let ann, let isCt, let n, let tp, let p, let r, let b):
            return .funcDecl(annotations: ann, isComptime: isCt, name: n, typeParams: tp, params: p, returnType: r, body: replaceSelfRef(in: b, withVar: varName))
        case .comptimeBlock(let b):
            return .comptimeBlock(replaceSelfRef(in: b, withVar: varName))
        case .expr(let e):
            return .expr(replaceSelfRef(in: e, withVar: varName))
        default:
            return stmt
        }
    }

    private static func replaceSelfRef(in expr: LilaExpr, withVar varName: String) -> LilaExpr {
        switch expr {
        case .selfRef:
            return .variable(varName)
        case .numericConvert(let t, let inner):
            return .numericConvert(target: t, expr: replaceSelfRef(in: inner, withVar: varName))
        case .unary(let op, let inner):
            return .unary(op: op, expr: replaceSelfRef(in: inner, withVar: varName))
        case .binary(let op, let l, let r):
            return .binary(op: op, lhs: replaceSelfRef(in: l, withVar: varName), rhs: replaceSelfRef(in: r, withVar: varName))
        case .call(let n, let args):
            return .call(name: n, args: args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: replaceSelfRef(in: $0.expr, withVar: varName)) })
        case .genericCall(let n, let ta, let args):
            return .genericCall(name: n, typeArgs: ta, args: args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: replaceSelfRef(in: $0.expr, withVar: varName)) })
        case .memberAccess(let t, let m):
            return .memberAccess(target: replaceSelfRef(in: t, withVar: varName), member: m)
        case .methodCall(let t, let m, let args):
            return .methodCall(
                target: replaceSelfRef(in: t, withVar: varName),
                method: m,
                args: args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: replaceSelfRef(in: $0.expr, withVar: varName)) }
            )
        case .callValue(let callee, let args):
            return .callValue(
                callee: replaceSelfRef(in: callee, withVar: varName),
                args: args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: replaceSelfRef(in: $0.expr, withVar: varName)) }
            )
        case .qualifiedVariant(let tn, let ta, let v, let args):
            return .qualifiedVariant(
                typeName: tn,
                typeArgs: ta,
                variant: v,
                args: args?.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: replaceSelfRef(in: $0.expr, withVar: varName)) }
            )
        case .constructUnion(let tn, let v, let args):
            return .constructUnion(
                typeName: tn,
                variant: v,
                args: args.map { LilaCallArg(label: $0.label, marker: $0.marker, expr: replaceSelfRef(in: $0.expr, withVar: varName)) }
            )
        case .arrayLiteral(let elems):
            return .arrayLiteral(elems.map { replaceSelfRef(in: $0, withVar: varName) })
        case .subscriptAccess(let t, let idx):
            return .subscriptAccess(target: replaceSelfRef(in: t, withVar: varName), index: replaceSelfRef(in: idx, withVar: varName))
        case .intrinsicCall(let n, let ta, let args):
            return .intrinsicCall(name: n, typeArgs: ta, args: args.map { replaceSelfRef(in: $0, withVar: varName) })
        case .constructBuffer(let elems, let cap):
            return .constructBuffer(elements: elems.map { replaceSelfRef(in: $0, withVar: varName) }, capacity: cap)
        case .constructObjectDirect(let tn, let fields):
            return .constructObjectDirect(typeName: tn, fields: fields.map { LilaFieldInit(name: $0.name, expr: replaceSelfRef(in: $0.expr, withVar: varName)) })
        case .comptimeExpr(let inner):
            return .comptimeExpr(replaceSelfRef(in: inner, withVar: varName))
        case .compileError(let msg):
            return .compileError(replaceSelfRef(in: msg, withVar: varName))
        case .reflectCall(let m, let t, let args):
            return .reflectCall(method: m, targetType: t, args: args.map { replaceSelfRef(in: $0, withVar: varName) })
        case .takes(let inner):
            return .takes(replaceSelfRef(in: inner, withVar: varName))
        case .allocPointer(let kind, let value):
            return .allocPointer(kind: kind, value: replaceSelfRef(in: value, withVar: varName))
        default:
            return expr
        }
    }

    // MARK: Unions & Pattern Matching

    private static func checkEqualityPair(
        _ lhsExpr: LilaExpr,
        _ rhsExpr: LilaExpr,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType, LilaExpr, LilaType) {
        if isUntypedNumericExpr(lhsExpr) || isUntypedNumericExpr(rhsExpr) {
            return try checkNumericPair(lhsExpr, rhsExpr, expectedHint: nil, ctx: &ctx)
        }
        do {
            let (lExpr, lType) = try checkExpr(lhsExpr, expectedType: nil, ctx: &ctx)
            let (rExpr, rType) = try checkExpr(rhsExpr, expectedType: lType, ctx: &ctx)
            return (lExpr, lType, rExpr, rType)
        } catch LilaCompileError.cannotInferTypeArgument, LilaCompileError.ambiguousVariant {
            let (rExpr, rType) = try checkExpr(rhsExpr, expectedType: nil, ctx: &ctx)
            let (lExpr, lType) = try checkExpr(lhsExpr, expectedType: rType, ctx: &ctx)
            return (lExpr, lType, rExpr, rType)
        }
    }

    private static func resolveUnionReference(
        _ typeName: String,
        ctx: CheckContext
    ) -> (unionDef: CheckedUnionDef, explicitTypeArgs: [LilaType]?)? {
        for scope in ctx.env.scopes.reversed() {
            if let u = scope.unions[typeName] {
                return (u, nil)
            }
            if let aliasType = scope.typeAliases[typeName] {
                switch aliasType {
                case .custom(let base):
                    if let u = ctx.env.lookupUnion(base) {
                        return (u, nil)
                    }
                case .generic(let base, let args):
                    if let u = ctx.env.lookupUnion(base) {
                        return (u, args)
                    }
                default:
                    break
                }
                return nil
            }
            if scope.hasDeclarationNamed(typeName) {
                return nil
            }
        }
        return nil
    }

    private static func resolveUnqualifiedVariant(
        name: String,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (CheckedUnionDef, LilaUnionVariant)? {
        if let exp = expectedType {
            let baseUnionName: String?
            switch exp {
            case .custom(let uName): baseUnionName = uName
            case .generic(let uName, _): baseUnionName = uName
            default: baseUnionName = nil
            }
            if let uName = baseUnionName,
               let uDef = ctx.env.lookupUnion(uName),
               let variant = uDef.variants.first(where: { $0.name == name }) {
                return (uDef, variant)
            }
        }
        let candidates = ctx.env.lookupVariants(named: name)
        if candidates.isEmpty {
            return nil
        }
        if candidates.count > 1 {
            throw LilaCompileError.ambiguousVariant(variant: name, unions: candidates.map { $0.union.name })
        }
        return candidates[0]
    }

    private static func matchVariantArguments(
        unionName: String,
        variant: LilaUnionVariant,
        args: [LilaCallArg]
    ) throws -> (argFieldTypes: [LilaType], canonicalIndices: [Int]) {
        let hasLabels = args.contains { $0.label != nil }
        if hasLabels {
            var seenLabels = Set<String>()
            var argFieldTypes: [LilaType] = []
            var canonicalIndices: [Int] = []
            for arg in args {
                guard let label = arg.label else {
                    throw LilaCompileError.unknownVariantField(union: unionName, variant: variant.name, field: "(positional)")
                }
                guard let idx = variant.fields.firstIndex(where: { $0.name == label }) else {
                    throw LilaCompileError.unknownVariantField(union: unionName, variant: variant.name, field: label)
                }
                if seenLabels.contains(label) {
                    throw LilaCompileError.duplicateArgumentLabel(type: "\(unionName).\(variant.name)", label: label)
                }
                seenLabels.insert(label)
                argFieldTypes.append(variant.fields[idx].type)
                canonicalIndices.append(idx)
            }
            for field in variant.fields where !seenLabels.contains(field.name) {
                throw LilaCompileError.missingVariantField(union: unionName, variant: variant.name, field: field.name)
            }
            return (argFieldTypes, canonicalIndices)
        } else {
            guard args.count == variant.fields.count else {
                throw LilaCompileError.argumentCountMismatch(expected: variant.fields.count, actual: args.count)
            }
            return (variant.fields.map(\.type), Array(0..<variant.fields.count))
        }
    }

    private static func checkUnionVariantConstruction(
        unionDef: CheckedUnionDef,
        variant: LilaUnionVariant,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let (argFieldTypes, canonicalIndices) = try matchVariantArguments(
            unionName: unionDef.name,
            variant: variant,
            args: args
        )

        if unionDef.typeParams.isEmpty {
            if let explicit = explicitTypeArgs {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: unionDef.name,
                    expected: 0,
                    actual: explicit.count
                )
            }
            var orderedArgs = Array(repeating: LilaCallArg(label: nil, expr: .boolean(false)), count: variant.fields.count)
            for i in 0..<args.count {
                let fieldType = argFieldTypes[i]
                let (checkedExpr, valType) = try checkExpr(args[i].expr, expectedType: fieldType, ctx: &ctx)
                guard isTypeAssignable(valType, to: fieldType) else {
                    throw LilaCompileError.typeMismatch(expected: fieldType.descriptionName, actual: valType.descriptionName)
                }
                orderedArgs[canonicalIndices[i]] = LilaCallArg(label: nil, expr: checkedExpr)
            }
            return (.constructUnion(typeName: unionDef.name, variant: variant.name, args: orderedArgs), .custom(unionDef.name))
        }

        let selfPattern = LilaType.generic(name: unionDef.name, args: unionDef.typeParams.map { .custom($0.name) })
        let (bindings, preChecked) = try inferTypeArguments(
            targetName: unionDef.name,
            typeParams: unionDef.typeParams,
            explicitTypeArgs: explicitTypeArgs,
            paramTypes: argFieldTypes,
            argExprs: args.map(\.expr),
            returnPattern: selfPattern,
            expectedReturnType: expectedType,
            ctx: &ctx
        )

        let typeArgs = unionDef.typeParams.map { bindings[$0.name]! }
        try registerComptimeFunctions(in: typeArgs, ctx: &ctx)
        let instantiatedType = LilaType.generic(name: unionDef.name, args: typeArgs)
        try verifyTypeArgsAgainstParams(
            name: unionDef.name,
            typeParams: unionDef.typeParams,
            args: typeArgs,
            selfType: instantiatedType,
            ctx: ctx
        )

        var orderedArgs = Array(repeating: LilaCallArg(label: nil, expr: .boolean(false)), count: variant.fields.count)
        for i in 0..<args.count {
            let subFieldType = try substituteType(argFieldTypes[i], map: bindings, selfType: instantiatedType, ctx: ctx)
            let (checkedExpr, valType): (LilaExpr, LilaType)
            if let cached = preChecked[i] {
                (checkedExpr, valType) = cached
            } else {
                (checkedExpr, valType) = try checkExpr(args[i].expr, expectedType: subFieldType, ctx: &ctx)
            }
            guard isTypeAssignable(valType, to: subFieldType) else {
                throw LilaCompileError.typeMismatch(expected: subFieldType.descriptionName, actual: valType.descriptionName)
            }
            orderedArgs[canonicalIndices[i]] = LilaCallArg(label: nil, expr: checkedExpr)
        }

        if ctx.activeTypeParams.isEmpty && typeArgs.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
            try ensureTypeReady(instantiatedType, ctx: &ctx)
        }
        let runtimeName = mangleType(instantiatedType)
        return (.constructUnion(typeName: runtimeName, variant: variant.name, args: orderedArgs), instantiatedType)
    }

    private static func checkMatchStatement(
        subjectExpr: LilaExpr,
        arms: [LilaMatchArm],
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        let (loweredSubject, subjectType) = try checkExpr(subjectExpr, expectedType: nil, ctx: &ctx)
        guard (try lookupCheckedUnionInfo(for: subjectType, ctx: &ctx)) != nil else {
            throw LilaCompileError.invalidMatchTarget(subjectType.descriptionName)
        }

        var matrix: [[LilaPattern]] = []
        var loweredArms: [LilaMatchArm] = []
        let beforeArms = ctx.movedVariables
        var joinedAfterArms: Set<VarKey>? = nil

        for arm in arms {
            var seenBindings = Set<String>()
            let (loweredPattern, bindings) = try checkPattern(
                arm.pattern,
                expectedType: subjectType,
                isTopLevel: true,
                seenBindings: &seenBindings,
                ctx: &ctx
            )

            if try !isPatternUseful(row: [loweredPattern], against: matrix, types: [subjectType], ctx: &ctx) {
                throw LilaCompileError.unreachableMatchArm(pattern: patternDescription(arm.pattern))
            }
            matrix.append([loweredPattern])

            ctx.movedVariables = beforeArms
            ctx.env.pushScope()
            let armScopeIdx = ctx.env.scopes.count - 1
            for (bName, bType) in bindings {
                ctx.env.scopes[armScopeIdx].variables[bName] = CheckedVarBinding(type: bType, isMutable: false)
            }
            let loweredBody = try checkStatementList(arm.body, ctx: &ctx)
            ctx.env.popScope()
            let afterArm = ctx.movedVariables.filter { $0.scopeDepth < ctx.env.scopes.count }
            if !branchAlwaysExits(arm.body) {
                joinedAfterArms = joinedAfterArms?.union(afterArm) ?? afterArm
            }

            loweredArms.append(LilaMatchArm(pattern: loweredPattern, body: loweredBody))
        }
        ctx.movedVariables = joinedAfterArms ?? beforeArms

        if try isPatternUseful(row: [.wildcard], against: matrix, types: [subjectType], ctx: &ctx) {
            let missing = try missingMatchPatterns(against: matrix, type: subjectType, ctx: &ctx)
            throw LilaCompileError.nonExhaustiveMatch(union: subjectType.descriptionName, missing: missing)
        }

        return .matchStmt(subject: loweredSubject, arms: loweredArms)
    }

    private static func verifyPatternQualifier(
        _ qualifier: String,
        expectedType: LilaType,
        baseName: String,
        ctx: CheckContext
    ) throws {
        if qualifier == baseName {
            return
        }
        if let aliasTarget = ctx.env.lookupTypeAlias(qualifier) {
            if aliasTarget == expectedType {
                return
            }
            throw LilaCompileError.typeMismatch(expected: expectedType.descriptionName, actual: qualifier)
        }
        if ctx.env.lookupUnion(qualifier) != nil ||
           ctx.env.lookupStruct(qualifier) != nil ||
           ctx.env.lookupObject(qualifier) != nil ||
           ctx.env.lookupNewtype(qualifier) != nil ||
           LilaType.builtInTypeNames.contains(qualifier) {
            throw LilaCompileError.typeMismatch(expected: expectedType.descriptionName, actual: qualifier)
        }
        throw LilaCompileError.undefinedType(qualifier)
    }

    private static func checkPattern(
        _ pattern: LilaPattern,
        expectedType: LilaType,
        isTopLevel: Bool,
        seenBindings: inout Set<String>,
        ctx: inout CheckContext
    ) throws -> (LilaPattern, [(String, LilaType)]) {
        switch pattern {
        case .wildcard:
            return (.wildcard, [])

        case .binding(let name):
            if isTopLevel {
                return try checkPattern(.identifier(name), expectedType: expectedType, isTopLevel: true, seenBindings: &seenBindings, ctx: &ctx)
            }
            if seenBindings.contains(name) {
                throw LilaCompileError.duplicateVariable(name)
            }
            seenBindings.insert(name)
            return (.binding(name), [(name, expectedType)])

        case .identifier(let name):
            if isTopLevel {
                guard let info = try lookupCheckedUnionInfo(for: expectedType, ctx: &ctx) else {
                    throw LilaCompileError.invalidMatchTarget(expectedType.descriptionName)
                }
                guard let variant = info.def.variants.first(where: { $0.name == name }) else {
                    throw LilaCompileError.invalidMatchVariant(union: info.baseName, variant: name)
                }
                guard variant.fields.isEmpty else {
                    throw LilaCompileError.matchVariantArityMismatch(
                        variant: name,
                        expected: variant.fields.count,
                        actual: 0
                    )
                }
                return (.variant(typeName: info.runtimeName, name: name, subpatterns: []), [])
            } else {
                if let info = try lookupCheckedUnionInfo(for: expectedType, ctx: &ctx),
                   let variant = info.def.variants.first(where: { $0.name == name }) {
                    guard variant.fields.isEmpty else {
                        throw LilaCompileError.matchVariantArityMismatch(
                            variant: name,
                            expected: variant.fields.count,
                            actual: 0
                        )
                    }
                    return (.variant(typeName: info.runtimeName, name: name, subpatterns: []), [])
                }
                if seenBindings.contains(name) {
                    throw LilaCompileError.duplicateVariable(name)
                }
                seenBindings.insert(name)
                return (.binding(name), [(name, expectedType)])
            }

        case .variant(let qualifier, let vName, let subpatterns):
            guard let info = try lookupCheckedUnionInfo(for: expectedType, ctx: &ctx) else {
                throw LilaCompileError.invalidMatchTarget(expectedType.descriptionName)
            }
            if let q = qualifier {
                try verifyPatternQualifier(q, expectedType: expectedType, baseName: info.baseName, ctx: ctx)
            }
            guard let variant = info.def.variants.first(where: { $0.name == vName }) else {
                throw LilaCompileError.invalidMatchVariant(union: info.baseName, variant: vName)
            }
            guard subpatterns.count == variant.fields.count else {
                throw LilaCompileError.matchVariantArityMismatch(
                    variant: vName,
                    expected: variant.fields.count,
                    actual: subpatterns.count
                )
            }
            var loweredSubs: [LilaPattern] = []
            var allBindings: [(String, LilaType)] = []
            for (subpat, field) in zip(subpatterns, variant.fields) {
                let (loweredSub, subBindings) = try checkPattern(
                    subpat,
                    expectedType: field.type,
                    isTopLevel: false,
                    seenBindings: &seenBindings,
                    ctx: &ctx
                )
                loweredSubs.append(loweredSub)
                allBindings.append(contentsOf: subBindings)
            }
            return (.variant(typeName: info.runtimeName, name: vName, subpatterns: loweredSubs), allBindings)
        }
    }

    private static func isIrrefutable(_ pattern: LilaPattern) -> Bool {
        switch pattern {
        case .wildcard, .binding, .identifier:
            return true
        case .variant:
            return false
        }
    }

    private static func isPatternUseful(
        row: [LilaPattern],
        against matrix: [[LilaPattern]],
        types: [LilaType],
        ctx: inout CheckContext
    ) throws -> Bool {
        if row.isEmpty {
            return matrix.isEmpty
        }
        let p0 = row[0]
        let pRest = Array(row.dropFirst())
        let t0 = types[0]
        let tRest = Array(types.dropFirst())

        if let info = try lookupCheckedUnionInfo(for: t0, ctx: &ctx) {
            let variants = info.def.variants
            if case .variant(_, let vName, let subpats) = p0 {
                guard let variant = variants.first(where: { $0.name == vName }) else {
                    return false
                }
                let arity = variant.fields.count
                let specMatrix = specializeMatrix(matrix, forVariant: vName, arity: arity)
                let specRow = subpats + pRest
                let specTypes = variant.fields.map(\.type) + tRest
                return try isPatternUseful(row: specRow, against: specMatrix, types: specTypes, ctx: &ctx)
            }

            // p0 is wildcard/binding
            var presentVariants = Set<String>()
            for mRow in matrix {
                if case .variant(_, let vName, _) = mRow[0] {
                    presentVariants.insert(vName)
                }
            }
            if presentVariants.count == variants.count {
                for variant in variants {
                    let arity = variant.fields.count
                    let wildSubs = Array(repeating: LilaPattern.wildcard, count: arity)
                    let specMatrix = specializeMatrix(matrix, forVariant: variant.name, arity: arity)
                    let specRow = wildSubs + pRest
                    let specTypes = variant.fields.map(\.type) + tRest
                    if try isPatternUseful(row: specRow, against: specMatrix, types: specTypes, ctx: &ctx) {
                        return true
                    }
                }
                return false
            } else {
                let defaultMatrix = matrix.compactMap { mRow -> [LilaPattern]? in
                    isIrrefutable(mRow[0]) ? Array(mRow.dropFirst()) : nil
                }
                return try isPatternUseful(row: pRest, against: defaultMatrix, types: tRest, ctx: &ctx)
            }
        }

        // Non-union column: only wildcard/binding patterns can exist
        let defaultMatrix = matrix.compactMap { mRow -> [LilaPattern]? in
            isIrrefutable(mRow[0]) ? Array(mRow.dropFirst()) : nil
        }
        return try isPatternUseful(row: pRest, against: defaultMatrix, types: tRest, ctx: &ctx)
    }

    private static func specializeMatrix(
        _ matrix: [[LilaPattern]],
        forVariant vName: String,
        arity: Int
    ) -> [[LilaPattern]] {
        matrix.compactMap { mRow -> [LilaPattern]? in
            let rest = Array(mRow.dropFirst())
            switch mRow[0] {
            case .variant(_, let name, let subs):
                return name == vName ? (subs + rest) : nil
            case .wildcard, .binding, .identifier:
                return Array(repeating: LilaPattern.wildcard, count: arity) + rest
            }
        }
    }

    private static func missingMatchPatterns(
        against matrix: [[LilaPattern]],
        type: LilaType,
        ctx: inout CheckContext
    ) throws -> [String] {
        guard let info = try lookupCheckedUnionInfo(for: type, ctx: &ctx) else {
            return ["_"]
        }
        var missing: [String] = []
        for variant in info.def.variants {
            let wildSubs = Array(repeating: LilaPattern.wildcard, count: variant.fields.count)
            let vPat = LilaPattern.variant(typeName: nil, name: variant.name, subpatterns: wildSubs)
            guard try isPatternUseful(row: [vPat], against: matrix, types: [type], ctx: &ctx) else {
                continue
            }
            let explicitlyMentioned = matrix.contains { row in
                if case .variant(_, variant.name, _) = row[0] { return true }
                return false
            }
            if !explicitlyMentioned || variant.fields.isEmpty {
                missing.append(variant.name)
            } else {
                let specMatrix = specializeMatrix(matrix, forVariant: variant.name, arity: variant.fields.count)
                var fieldDisplays: [String] = []
                for (idx, field) in variant.fields.enumerated() {
                    let colMatrix = specMatrix.map { [$0[idx]] }
                    if (try? lookupCheckedUnionInfo(for: field.type, ctx: &ctx)) != nil,
                       try isPatternUseful(row: [.wildcard], against: colMatrix, types: [field.type], ctx: &ctx) {
                        let subMissing = try missingMatchPatterns(against: colMatrix, type: field.type, ctx: &ctx)
                        fieldDisplays.append(subMissing.first ?? "_")
                    } else {
                        fieldDisplays.append("_")
                    }
                }
                missing.append("\(variant.name)(\(fieldDisplays.joined(separator: ", ")))")
            }
        }
        return missing
    }

    /// Returns `true` if `type` is a function type or structurally contains a function type.
    static func containsFunctionType(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        var visited = Set<LilaType>()
        return containsFunctionType(type, env: env, visited: &visited)
    }

    private static func containsFunctionType(
        _ type: LilaType,
        env: LilaTypeEnv,
        visited: inout Set<LilaType>
    ) -> Bool {
        switch type {
        case .function:
            return true
        case .custom(let name):
            if visited.contains(type) { return false }
            visited.insert(type)
            if let nt = env.lookupNewtype(name) {
                return containsFunctionType(nt.baseRuntimeType, env: env, visited: &visited)
            }
            if let st = env.lookupStruct(name) {
                return st.fields.contains { containsFunctionType($0.type, env: env, visited: &visited) }
            }
            if let obj = env.lookupObject(name) {
                return obj.fields.contains { containsFunctionType($0.type, env: env, visited: &visited) }
            }
            if let u = env.lookupUnion(name) {
                return u.variants.contains { variant in
                    variant.fields.contains { containsFunctionType($0.type, env: env, visited: &visited) }
                }
            }
            return false
        case .generic(let name, let args):
            if visited.contains(type) { return false }
            visited.insert(type)
            if let st = env.lookupStruct(name) {
                let subMap = Dictionary(zip(st.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                return st.fields.contains { field in
                    let subType = substituteTypeRaw(field.type, map: subMap, selfType: type)
                    return containsFunctionType(subType, env: env, visited: &visited)
                }
            }
            if let obj = env.lookupObject(name) {
                let subMap = Dictionary(zip(obj.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                return obj.fields.contains { field in
                    let subType = substituteTypeRaw(field.type, map: subMap, selfType: type)
                    return containsFunctionType(subType, env: env, visited: &visited)
                }
            }
            if let u = env.lookupUnion(name) {
                let subMap = Dictionary(zip(u.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                return u.variants.contains { variant in
                    variant.fields.contains { field in
                        let subType = substituteTypeRaw(field.type, map: subMap, selfType: type)
                        return containsFunctionType(subType, env: env, visited: &visited)
                    }
                }
            }
            return false
        case .buffer(let elem):
            return containsFunctionType(elem, env: env, visited: &visited)
        case .pointer(_, let pointee):
            return containsFunctionType(pointee, env: env, visited: &visited)
        default:
            return false
        }
    }

    private static func containsSelfType(_ type: LilaType) -> Bool {
        switch type {
        case .selfType:
            return true
        case .generic(_, let args):
            return args.contains(where: containsSelfType)
        case .buffer(let elem):
            return containsSelfType(elem)
        case .pointer(_, let pointee):
            return containsSelfType(pointee)
        case .associated(let base, _):
            return containsSelfType(base)
        case .function(let params, let returnType, _, _):
            return params.contains(where: containsSelfType) || containsSelfType(returnType)
        default:
            return false
        }
    }

    private static func resolveSelfTypeIfValid(_ type: LilaType, ctx: CheckContext) throws -> LilaType {
        guard containsSelfType(type) else { return type }
        guard let selfType = ctx.currentSelfType else {
            throw LilaCompileError.selfTypeOutsideTypeContext
        }
        return substituteTypeRaw(type, map: [:], selfType: selfType)
    }

    private static func collectCustomTypeNames(in type: LilaType) -> Set<String> {
        switch type {
        case .custom(let name):
            return [name]
        case .generic(let name, let args):
            var names: Set<String> = [name]
            for arg in args { names.formUnion(collectCustomTypeNames(in: arg)) }
            return names
        case .buffer(let elem):
            return collectCustomTypeNames(in: elem)
        case .pointer(_, let pointee):
            return collectCustomTypeNames(in: pointee)
        case .associated(let base, _):
            return collectCustomTypeNames(in: base)
        case .function(let params, let ret, _, _):
            var names = collectCustomTypeNames(in: ret)
            for p in params { names.formUnion(collectCustomTypeNames(in: p)) }
            return names
        default:
            return []
        }
    }

    private static func patternDescription(_ pattern: LilaPattern) -> String {
        switch pattern {
        case .wildcard:
            return "_"
        case .identifier(let n), .binding(let n):
            return n
        case .variant(let typeName, let name, let subs):
            let prefix = typeName.map { "\($0)." } ?? ""
            if subs.isEmpty {
                return "\(prefix)\(name)"
            }
            return "\(prefix)\(name)(\(subs.map(patternDescription).joined(separator: ", ")))"
        }
    }
}
