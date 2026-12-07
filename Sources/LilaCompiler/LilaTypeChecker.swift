// LilaTypeChecker.swift
//
// Compile-time type checker, alias/newtype resolver, typespec verifier,
// generic monomorphizer, and AST lowerer for LILA.
// Runs before IR lowering and LilaVM execution so that all type errors, typespec conformance
// checks, generic constraints, literal range checks, mixed-type arithmetic,
// newtype nominal distinctions, and alias resolution/cycle errors are caught
// statically, while typespecs, aliases, newtypes, and generics are erased/monomorphized
// before runtime.

import Foundation

// MARK: - Compile-Time Warnings & Errors

public struct LilaCompileWarning: Equatable, Hashable, Sendable, CustomStringConvertible {
    public let message: String

    public init(message: String) {
        self.message = message
    }

    public var description: String {
        "Warning: \(message)"
    }
}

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
    case invalidOperatorOperands(String)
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

    // Modules, Standard Library & Collections
    case moduleNotFound(String)
    case multipleEntryFiles([String])
    case noEntryFile
    case reservedModuleName(String)
    case privateFileLevelModule(String)
    case fileprivateNotAllowed(String)
    case moduleVisibilityConflict(module: String)
    case nameShadowsModule(name: String, module: String)
    case invalidOpenPath(String)
    case invalidOpenItem(module: String, item: String)
    case publicOpenNotAllowedInScope
    case circularReexport([String])
    case inaccessibleModule(String)
    case inaccessibleDeclaration(String)
    case publicSignatureExposesLessVisibleType(declaration: String, type: String)
    case intrinsicRestrictedToStdlib(String)
    case ambiguousName(name: String, candidates: [String])
    case circularConstant([String])
    case moduleLevelVarNotSupported(String)
    case moduleInsideFunction(String)
    case moduleUsedAsValue(String)
    case moduleUsedAsType(String)
    case invalidArrayLiteral(String)
    case invalidSubscript(String)

    // Pointers, Access & Lifetime
    case pointerError(String)

    // Object Isolation & Definite Initialization
    case isolationError(String)
    case uninitializedField(type: String, field: String)
    case selfUsedBeforeInit(type: String, uninitializedField: String)

    // Invocations & Concurrency
    case invalidInvocation(String)
    case invocationNotStaticallyUnique(String)

    // Result & Error Propagation (`try`)
    case tryOutsideResultFunction(enclosingReturnType: String?)
    case tryNonResultOperand(actual: String)
    case tryErrorTypeMismatch(expected: String, actual: String)

    // Function-Associated Modules (`where`)
    case whereDeclNotAllowed(kind: String)
    case whereDeclConflictsWithEnclosing(name: String, enclosing: String)
    case whereDeclConflictsWithParameter(name: String, param: String, enclosing: String)
    case cannotInferWhereParamType(funcName: String, paramName: String)
    case cannotInferWhereReturnType(funcName: String)
    case conflictingInferredType(funcName: String, subject: String, first: String, second: String)
    case whereExceedsEnclosingEffects(funcName: String, enclosing: String, declared: String, allowed: String)
    case cannotCaptureLocalVariable(name: String, whereContext: String)

    // Synchronized Objects
    case synchronizedObjectError(String)

    // Strictness Levels (`@strictness`)
    case strictnessNotAllowed(String)
    case strictnessUnusedLocal(name: String)
    case strictnessUnusedParameter(name: String, callable: String)
    case strictnessUnusedOpen(description: String)
    case strictnessUnnecessaryMutability(target: String, reason: String)
    case strictnessMissingDocumentation(kind: String, name: String)
    case strictnessTryForbidden
    case strictnessDiscardedResult(type: String)
    case strictnessUnexaminedResult(reason: String)
    case strictnessImplicitNewtypeConversion(from: String, to: String)

    // Closures
    case closureError(String)

    // Definite Return Analysis
    case missingReturn(function: String, expectedReturnType: String)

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
        case .invalidOperatorOperands(let msg):
            return "compile error: \(msg)"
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
            return "compile error: 'Self' can only be used inside a typespec, object, union, or implements declaration"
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
        case .multipleEntryFiles(let files):
            return "compile error: only the entry file may omit the module header; found multiple files without a header: \(files.joined(separator: ", "))"
        case .noEntryFile:
            return "compile error: no entry file (every file has a module header)"
        case .reservedModuleName(let name):
            return "compile error: module name '\(name)' is reserved for the standard library"
        case .privateFileLevelModule(let name):
            return "compile error: file-level module '\(name)' cannot be declared 'private'"
        case .fileprivateNotAllowed(let target):
            return "compile error: 'fileprivate' is not allowed on \(target)"
        case .moduleVisibilityConflict(let module):
            return "compile error: module '\(module)' is declared with conflicting visibility"
        case .nameShadowsModule(let name, let module):
            return "compile error: declaration or binding '\(name)' cannot share the name of visible module '\(module)'"
        case .invalidOpenPath(let path):
            return "compile error: cannot resolve 'open \(path)' through the lexical module hierarchy"
        case .invalidOpenItem(let module, let item):
            return "compile error: module '\(module)' has no exported member '\(item)'"
        case .publicOpenNotAllowedInScope:
            return "compile error: 'public open' is only allowed at module scope"
        case .circularReexport(let cycle):
            return "compile error: circular 'public open' re-export: \(cycle.joined(separator: " -> "))"
        case .inaccessibleModule(let name):
            return "compile error: module '\(name)' is private and not accessible from this scope"
        case .inaccessibleDeclaration(let name):
            return "compile error: declaration '\(name)' is private and not accessible from this scope"
        case .publicSignatureExposesLessVisibleType(let decl, let type):
            return "compile error: public declaration '\(decl)' exposes type '\(type)' with narrower effective visibility"
        case .intrinsicRestrictedToStdlib(let name):
            return "compile error: compiler intrinsic '\(name)' can only be used inside standard library modules"
        case .ambiguousName(let name, let candidates):
            return "compile error: ambiguous reference to '\(name)'; candidates: \(candidates.joined(separator: ", "))"
        case .circularConstant(let cycle):
            return "compile error: circular dependency between module-level constants: \(cycle.joined(separator: " -> "))"
        case .moduleLevelVarNotSupported(let name):
            return "compile error: mutable 'var' declaration '\(name)' is not allowed at module level"
        case .moduleInsideFunction(let name):
            return "compile error: module '\(name)' cannot be declared inside a function or block"
        case .moduleUsedAsValue(let name):
            return "compile error: module '\(name)' cannot be used as a value"
        case .moduleUsedAsType(let name):
            return "compile error: module '\(name)' cannot be used as a type"
        case .invalidArrayLiteral(let msg):
            return "compile error: \(msg)"
        case .invalidSubscript(let msg):
            return "compile error: \(msg)"
        case .pointerError(let message):
            return "compile error: \(message)"
        case .isolationError(let message):
            return "compile error: \(message)"
        case .uninitializedField(let type, let field):
            return "compile error: field '\(field)' of object '\(type)' used before being initialized"
        case .selfUsedBeforeInit(let type, let uninitializedField):
            return "compile error: 'self' cannot be used in '\(type).init' before field '\(uninitializedField)' is initialized"
        case .invalidInvocation(let msg):
            return "compile error: invalid invocation: \(msg)"
        case .invocationNotStaticallyUnique(let msg):
            return "compile error: \(msg)"
        case .tryOutsideResultFunction(let ret):
            if let ret {
                return "compile error: 'try' can only be used inside a function returning 'Result', found '\(ret)'"
            }
            return "compile error: 'try' can only be used inside a function returning 'Result'"
        case .tryNonResultOperand(let actual):
            return "compile error: 'try' requires a 'Result<T, E>' expression, found '\(actual)'"
        case .tryErrorTypeMismatch(let expected, let actual):
            return "compile error: incompatible error type in 'try': expected '\(expected)', found '\(actual)'"
        case .whereDeclNotAllowed(let kind):
            return "compile error: \(kind) is not allowed inside a 'where' module"
        case .whereDeclConflictsWithEnclosing(let name, let enclosing):
            return "compile error: 'where' declaration '\(name)' cannot have the same name as enclosing callable '\(enclosing)'"
        case .whereDeclConflictsWithParameter(let name, let param, let enclosing):
            return "compile error: 'where' declaration '\(name)' conflicts with parameter '\(param)' of enclosing callable '\(enclosing)'"
        case .cannotInferWhereParamType(let funcName, let paramName):
            return "compile error: cannot infer type for parameter '\(paramName)' of 'where' function '\(funcName)'; add an explicit type annotation or call it with a concrete argument"
        case .cannotInferWhereReturnType(let funcName):
            return "compile error: cannot infer return type for 'where' function '\(funcName)'; add an explicit return type"
        case .conflictingInferredType(let funcName, let subject, let first, let second):
            return "compile error: conflicting inferred types for \(subject) in 'where' function '\(funcName)': '\(first)' vs '\(second)'"
        case .whereExceedsEnclosingEffects(let funcName, let enclosing, let declared, let allowed):
            return "compile error: 'where' function '\(funcName)' requires '@sideEffects(\(declared))', exceeding enclosing '\(enclosing)' bound '@sideEffects(\(allowed))'"
        case .cannotCaptureLocalVariable(let name, let whereContext):
            return "compile error: 'where' module '\(whereContext)' cannot capture or reference enclosing parameter or local variable '\(name)'"
        case .synchronizedObjectError(let message):
            return "compile error: \(message)"
        case .strictnessNotAllowed(let message):
            return "compile error: \(message)"
        case .strictnessUnusedLocal(let name):
            return "compile error: [unusedLocal] unused local variable '\(name)'"
        case .strictnessUnusedParameter(let name, let callable):
            return "compile error: [unusedParameter] unused parameter '\(name)' in '\(callable)'"
        case .strictnessUnusedOpen(let description):
            return "compile error: [unusedOpen] unused '\(description)'"
        case .strictnessUnnecessaryMutability(let target, let reason):
            return "compile error: [unnecessaryMutability] '\(target)': \(reason)"
        case .strictnessMissingDocumentation(let kind, let name):
            return "compile error: [missingDocumentation] public \(kind) '\(name)' is missing documentation"
        case .strictnessTryForbidden:
            return "compile error: [tryForbidden] 'try' syntax is not permitted in 'laborious' strictness mode; use explicit 'match' on 'Result'"
        case .strictnessDiscardedResult(let type):
            return "compile error: [discardedResult] unused value of type '\(type)'"
        case .strictnessUnexaminedResult(let reason):
            return "compile error: [unexaminedResult] \(reason)"
        case .strictnessImplicitNewtypeConversion(let from, let to):
            return "compile error: [implicitNewtypeConversion] implicit conversion from '\(from)' to '\(to)' is not permitted in 'laborious' strictness mode; use explicit '\(to)(...)' conversion"
        case .closureError(let message):
            return "compile error: \(message)"
        case .missingReturn(let function, let expectedReturnType):
            return "compile error: missing return in '\(function)' expected to return '\(expectedReturnType)'"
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

public struct IsolationOrigin: Equatable, Hashable, Sendable {
    public let objectName: String
    public let fieldName: String
    public let pathDescription: String

    public init(objectName: String, fieldName: String, pathDescription: String) {
        self.objectName = objectName
        self.fieldName = fieldName
        self.pathDescription = pathDescription
    }
}

public struct InvocationArgDescriptor: Equatable, Hashable, Sendable {
    public let name: String
    public let type: LilaType
    public let access: String
    public let isMutable: Bool
    public let isTransferred: Bool

    public init(
        name: String,
        type: LilaType,
        access: String,
        isMutable: Bool,
        isTransferred: Bool
    ) {
        self.name = name
        self.type = type
        self.access = access
        self.isMutable = isMutable
        self.isTransferred = isTransferred
    }
}

public struct InvocationDescriptor: Equatable, Hashable, Sendable {
    public let targetCanonicalName: String
    public let targetDisplayName: String
    public let args: [InvocationArgDescriptor]
    public let returnType: LilaType
    public let annotations: LilaAnnotations
    public let effectiveEffects: LilaEffectSet
    public let isPure: Bool
    public let containsLocalAccess: Bool

    public init(
        targetCanonicalName: String,
        targetDisplayName: String,
        args: [InvocationArgDescriptor],
        returnType: LilaType,
        annotations: LilaAnnotations,
        effectiveEffects: LilaEffectSet,
        isPure: Bool,
        containsLocalAccess: Bool
    ) {
        self.targetCanonicalName = targetCanonicalName
        self.targetDisplayName = targetDisplayName
        self.args = args
        self.returnType = returnType
        self.annotations = annotations
        self.effectiveEffects = effectiveEffects
        self.isPure = isPure
        self.containsLocalAccess = containsLocalAccess
    }

    public var fingerprint: String {
        let argStr = args.map {
            "\($0.name):\(LilaTypeChecker.mangleType($0.type)):\($0.access):\($0.isMutable):\($0.isTransferred)"
        }.joined(separator: ",")
        let effStr = isPure ? "@pure" : (effectiveEffects == .none ? "" : "@\(effectiveEffects.names.joined(separator: "+"))")
        return "\(targetCanonicalName)(\(argStr))->\(LilaTypeChecker.mangleType(returnType))\(effStr)"
    }
}

public enum InvocationOrigin: Equatable, Hashable, Sendable {
    case unique(InvocationDescriptor)
    case unknown(reason: String)
}

public struct CheckedVarBinding: Equatable, Sendable {
    public let type: LilaType
    public let isMutable: Bool
    /// Origin path for borrowed / local-access bindings (used by `local multiple ptr` today
    /// and positioned for future tied return borrows `-> borrow T` and local `borrow` aliases).
    public let localOrigin: LilaTypeChecker.AccessPath?
    public let localProvenance: [LilaTypeChecker.ProvenanceRoot]
    public let isolationOrigin: IsolationOrigin?
    public let invocationOrigin: InvocationOrigin?
    public let containsLocalAccess: Bool
    public let isAbstractComptimeInvocation: Bool
    public let isTakeParam: Bool

    public init(
        type: LilaType,
        isMutable: Bool,
        localOrigin: LilaTypeChecker.AccessPath? = nil,
        localProvenance: [LilaTypeChecker.ProvenanceRoot] = [],
        isolationOrigin: IsolationOrigin? = nil,
        invocationOrigin: InvocationOrigin? = nil,
        containsLocalAccess: Bool = false,
        isAbstractComptimeInvocation: Bool = false,
        isTakeParam: Bool = false
    ) {
        self.type = type
        self.isMutable = isMutable
        self.localOrigin = localOrigin
        self.localProvenance = localProvenance
        self.isolationOrigin = isolationOrigin
        self.invocationOrigin = invocationOrigin
        self.containsLocalAccess = containsLocalAccess
        self.isAbstractComptimeInvocation = isAbstractComptimeInvocation
        self.isTakeParam = isTakeParam
    }

    /// Central factory for callable parameter bindings (immutable by default,
    /// unified borrow/local provenance for `view` and `mut` borrows).
    public static func parameterBinding(
        for param: LilaParam,
        invocationOrigin: InvocationOrigin? = nil,
        containsLocalAccess: Bool? = nil,
        isAbstractComptimeInvocation: Bool = false
    ) -> CheckedVarBinding {
        let hasLocalBorrow = containsLocalAccess ?? (param.type.pointerKind?.borrowKind != nil)
        return CheckedVarBinding(
            type: param.type,
            isMutable: param.isMutable,
            invocationOrigin: invocationOrigin,
            containsLocalAccess: hasLocalBorrow,
            isAbstractComptimeInvocation: isAbstractComptimeInvocation,
            isTakeParam: param.isTake
        )
    }
}

public struct CheckedFunctionSig: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let isComptime: Bool
    public let canonicalName: String
    public let callGraphID: String
    public let typeParams: [LilaTypeParam]
    public let params: [LilaParam]
    public let returnType: LilaType
    public let rawBody: [LilaStmt]?
    public let rawWhereDecls: [LilaStmt]?
    public let comptimeBody: [LilaStmt]?
    public let definingScopeDepth: Int

    public init(
        annotations: LilaAnnotations = .empty,
        isComptime: Bool = false,
        canonicalName: String,
        callGraphID: String? = nil,
        typeParams: [LilaTypeParam] = [],
        params: [LilaParam],
        returnType: LilaType,
        rawBody: [LilaStmt]? = nil,
        rawWhereDecls: [LilaStmt]? = nil,
        comptimeBody: [LilaStmt]? = nil,
        definingScopeDepth: Int = 0
    ) {
        self.annotations = annotations
        self.isComptime = isComptime
        self.canonicalName = canonicalName
        self.callGraphID = callGraphID ?? canonicalName
        self.typeParams = typeParams
        self.params = params
        self.returnType = returnType
        self.rawBody = rawBody
        self.rawWhereDecls = rawWhereDecls
        self.comptimeBody = comptimeBody
        self.definingScopeDepth = definingScopeDepth
    }
}

public struct CheckedStructDef: Equatable, Sendable {
    public let isLocal: Bool
    public let name: String
    public let typeParams: [LilaTypeParam]
    public let conformances: [LilaTypespecRef]
    public let fields: [LilaStructField]
    public let deinitBody: [LilaStmt]?
    public let definingScopeDepth: Int

    public init(
        isLocal: Bool = false,
        name: String,
        typeParams: [LilaTypeParam] = [],
        conformances: [LilaTypespecRef] = [],
        fields: [LilaStructField],
        deinitBody: [LilaStmt]? = nil,
        definingScopeDepth: Int = 0
    ) {
        self.isLocal = isLocal
        self.name = name
        self.typeParams = typeParams
        self.conformances = conformances
        self.fields = fields
        self.deinitBody = deinitBody
        self.definingScopeDepth = definingScopeDepth
    }
}

public struct CheckedUnionDef: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let name: String
    public let callGraphID: String
    public let typeParams: [LilaTypeParam]
    public let conformances: [LilaTypespecRef]
    public let associatedTypes: [String: LilaType]
    public let variants: [LilaUnionVariant]
    public let methods: [String: LilaObjectMethod]
    public let operators: [OperatorKey: LilaOperatorDecl]
    public let rawMethods: [LilaObjectMethod]
    public let rawOperators: [LilaOperatorDecl]
    public let definingScopeDepth: Int
    public let isBuiltIn: Bool

    public init(
        annotations: LilaAnnotations = .empty,
        name: String,
        callGraphID: String? = nil,
        typeParams: [LilaTypeParam] = [],
        conformances: [LilaTypespecRef] = [],
        associatedTypes: [String: LilaType] = [:],
        variants: [LilaUnionVariant],
        methods: [String: LilaObjectMethod] = [:],
        operators: [OperatorKey: LilaOperatorDecl] = [:],
        rawMethods: [LilaObjectMethod] = [],
        rawOperators: [LilaOperatorDecl] = [],
        definingScopeDepth: Int = 0,
        isBuiltIn: Bool = false
    ) {
        self.annotations = annotations
        self.name = name
        self.callGraphID = callGraphID ?? name
        self.typeParams = typeParams
        self.conformances = conformances
        self.associatedTypes = associatedTypes
        self.variants = variants
        self.methods = methods
        self.operators = operators
        self.rawMethods = rawMethods
        self.rawOperators = rawOperators
        self.definingScopeDepth = definingScopeDepth
        self.isBuiltIn = isBuiltIn
    }
}

public struct CheckedObjectDef: Equatable, Sendable {
    public let annotations: LilaAnnotations
    public let isLocal: Bool
    public let isSynchronized: Bool
    public let isIsolated: Bool
    public let name: String
    public let callGraphID: String
    public let typeParams: [LilaTypeParam]
    public let conformances: [LilaTypespecRef]
    public let associatedTypes: [String: LilaType]
    public let fields: [LilaObjectField]
    public let initializer: LilaObjectInit?
    public let deinitDecl: LilaObjectDeinit?
    public let methods: [String: LilaObjectMethod]
    public let operators: [OperatorKey: LilaOperatorDecl]
    public let rawMethods: [LilaObjectMethod]
    public let rawOperators: [LilaOperatorDecl]
    public let whereDecls: [LilaStmt]
    public let definingScopeDepth: Int

    public init(
        annotations: LilaAnnotations = .empty,
        isLocal: Bool = false,
        isSynchronized: Bool = false,
        isIsolated: Bool = false,
        name: String,
        callGraphID: String? = nil,
        typeParams: [LilaTypeParam] = [],
        conformances: [LilaTypespecRef] = [],
        associatedTypes: [String: LilaType] = [:],
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        deinitDecl: LilaObjectDeinit? = nil,
        methods: [String: LilaObjectMethod],
        operators: [OperatorKey: LilaOperatorDecl] = [:],
        rawMethods: [LilaObjectMethod] = [],
        rawOperators: [LilaOperatorDecl] = [],
        whereDecls: [LilaStmt] = [],
        definingScopeDepth: Int = 0
    ) {
        self.annotations = annotations
        self.isLocal = isLocal
        self.isSynchronized = isSynchronized
        self.isIsolated = isIsolated
        self.name = name
        self.callGraphID = callGraphID ?? name
        self.typeParams = typeParams
        self.conformances = conformances
        self.associatedTypes = associatedTypes
        self.fields = fields
        self.initializer = initializer
        self.deinitDecl = deinitDecl
        self.methods = methods
        self.operators = operators
        self.rawMethods = rawMethods
        self.rawOperators = rawOperators
        self.whereDecls = whereDecls
        self.definingScopeDepth = definingScopeDepth
    }
}

public struct SyncCallGraphTracker: Equatable, Sendable {
    public var syncContextNodes: Set<String> = []
    public var directViolations: [String: String] = [:]
    public var edges: [String: Set<String>] = [:]
    public var displayNames: [String: String] = [:]

    public init() {}

    public mutating func registerSyncContextNode(_ key: String, displayName: String) {
        syncContextNodes.insert(key)
        if displayNames[key] == nil {
            displayNames[key] = displayName
        }
    }

    public mutating func setDisplayName(_ displayName: String, for key: String) {
        if displayNames[key] == nil {
            displayNames[key] = displayName
        }
    }

    public mutating func recordDirectViolation(from callerKey: String?, reason: String) {
        guard let callerKey else { return }
        if directViolations[callerKey] == nil {
            directViolations[callerKey] = reason
        }
    }

    public mutating func recordEdge(from callerKey: String?, to calleeKey: String) {
        guard let callerKey else { return }
        edges[callerKey, default: []].insert(calleeKey)
    }
}

public struct CheckedNewtypeDef: Equatable, Sendable {
    public let name: String
    public let immediateUnderlying: LilaType
    public let baseRuntimeType: LilaType
    public let conformances: [LilaTypespecRef]

    public init(
        name: String,
        immediateUnderlying: LilaType,
        baseRuntimeType: LilaType,
        conformances: [LilaTypespecRef] = []
    ) {
        self.name = name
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

/// A resolved generic alias: `alias PairOf<T> = Pair<T, T>`. The target is already resolved
/// and refers to the alias parameters as `.custom(name)`.
public struct CheckedGenericAlias: Equatable, Sendable {
    public let name: String
    public let typeParams: [LilaTypeParam]
    public let target: LilaType
}

public struct CheckedGenericFunctionAlias: Equatable, Sendable {
    public let name: String
    public let canonicalName: String
    public let aliasTypeParams: [LilaTypeParam]
    public let targetFunction: CheckedFunctionSig
    public let targetTypeArgs: [LilaType]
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
    public var genericFunctionAliases: [String: CheckedGenericFunctionAlias] = [:]

    public init() {}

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
        genericAliases[name] != nil ||
        genericFunctionAliases[name] != nil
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
        "Equatable": CheckedTypespecDef(
            name: "Equatable",
            isBuiltIn: true,
            isSealed: false,
            typeParams: [],
            permittedTypes: nil,
            body: .behavioral(members: [
                .operatorReq(
                    op: .equal,
                    params: [LilaParam(name: "a", type: .selfType), LilaParam(name: "b", type: .selfType)],
                    returnType: .bool
                ),
                .operatorReq(
                    op: .notEqual,
                    params: [LilaParam(name: "a", type: .selfType), LilaParam(name: "b", type: .selfType)],
                    returnType: .bool
                ),
            ])
        ),
        "Comparable": CheckedTypespecDef(
            name: "Comparable",
            isBuiltIn: true,
            isSealed: false,
            typeParams: [],
            permittedTypes: nil,
            body: .behavioral(members: [
                .method(
                    isMutating: false,
                    name: "compare",
                    params: [LilaParam(name: "other", type: .selfType)],
                    returnType: .int64
                ),
            ])
        ),
        "Hashable": CheckedTypespecDef(
            name: "Hashable",
            isBuiltIn: true,
            isSealed: false,
            typeParams: [],
            permittedTypes: nil,
            body: .behavioral(members: [
                .method(
                    isMutating: false,
                    name: "hash",
                    params: [],
                    returnType: .uint64
                ),
            ])
        ),
        "NoDeinit": CheckedTypespecDef(
            name: "NoDeinit",
            isBuiltIn: true,
            isSealed: true,
            typeParams: [],
            permittedTypes: nil,
            body: nil
        ),
        "Frozen": CheckedTypespecDef(
            name: "Frozen",
            isBuiltIn: true,
            isSealed: true,
            typeParams: [],
            permittedTypes: nil,
            body: nil
        ),
    ]

    public var scopes: [LilaTypeScope]
    public var nextUniqueID: Int
    public var instantiatedStructs: [String: CheckedStructDef] = [:]
    public var instantiatedUnions: [String: CheckedUnionDef] = [:]
    public var instantiatedObjects: [String: CheckedObjectDef] = [:]
    /// Cached lowered declarations of monomorphized structs/unions/objects (reused by `comptime` across REPL turns).
    public var cachedMonoDecls: [String: LilaStmt] = [:]
    public var persistedNewtypes: [String: CheckedNewtypeDef] = [:]
    public var instantiatedFunctions: [String: CheckedFunctionSig] = [:]
    /// Functions referenced by compile-time function arguments, keyed by canonical name, so that
    /// monomorphization can find them even after scopes have been truncated.
    public var comptimeFunctions: [String: CheckedFunctionSig] = [:]
    /// Specialized `takes comptime` invocation descriptors keyed by specialized function canonical name -> [paramName: desc].
    public var specializedInvocationParams: [String: [String: InvocationDescriptor]] = [:]
    /// Specialized caller allowed side effects keyed by specialized function canonical name.
    public var specializedCallerEffects: [String: LilaEffectSet] = [:]
    /// Static invocation descriptors referenced directly in `reflect.*` calls inside `comptime` blocks.
    public var comptimeInvocationLiterals: [String: InvocationDescriptor] = [:]
    public var moduleTree: LilaModuleTree? = nil
    public var stdlibCanonicalNames: Set<String> = []
    public var cachedComptimeDecls: [LilaStmt] = []
    public var syncCallGraph = SyncCallGraphTracker()
    public var objectWhereScopes: [String: LilaTypeScope] = [:]

    public init() {
        var rootScope = LilaTypeScope()
        let pureAnn = LilaAnnotations(sideEffects: nil, isPure: true)
        let localPureVoidToT = LilaType.pointer(
            .local(isMutable: false),
            .function(params: [], returnType: .custom("T"), effects: .none, isPure: true)
        )
        let localPureEToT = LilaType.pointer(
            .local(isMutable: false),
            .function(params: [.custom("E")], returnType: .custom("T"), effects: .none, isPure: true)
        )
        let localPureTToBool = LilaType.pointer(
            .local(isMutable: false),
            .function(params: [.custom("T")], returnType: .bool, effects: .none, isPure: true)
        )
        let optTType = LilaType.generic(name: "Optional", args: [.custom("T")])
        let optEType = LilaType.generic(name: "Optional", args: [.custom("E")])

        let resultMethodsList: [LilaObjectMethod] = [
            LilaObjectMethod(
                annotations: pureAnn, visibility: .public, isMutating: false, name: "isOk",
                params: [], returnType: .bool,
                body: [.matchStmt(subject: .selfRef, arms: [
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Ok", subpatterns: [.wildcard]), body: [.returnStmt(.boolean(true))]),
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Err", subpatterns: [.wildcard]), body: [.returnStmt(.boolean(false))]),
                ])]
            ),
            LilaObjectMethod(
                annotations: pureAnn, visibility: .public, isMutating: false, name: "isErr",
                params: [], returnType: .bool,
                body: [.matchStmt(subject: .selfRef, arms: [
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Ok", subpatterns: [.wildcard]), body: [.returnStmt(.boolean(false))]),
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Err", subpatterns: [.wildcard]), body: [.returnStmt(.boolean(true))]),
                ])]
            ),
            LilaObjectMethod(
                annotations: pureAnn, visibility: .public, isMutating: false, name: "unwrapOr",
                params: [LilaParam(name: "fallback", type: .custom("T"))], returnType: .custom("T"),
                body: [.matchStmt(subject: .selfRef, arms: [
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Ok", subpatterns: [.identifier("v")]), body: [.returnStmt(.variable("v"))]),
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Err", subpatterns: [.wildcard]), body: [.returnStmt(.variable("fallback"))]),
                ])]
            ),
            LilaObjectMethod(
                annotations: pureAnn, visibility: .public, isMutating: false, name: "unwrapOrElse",
                params: [LilaParam(name: "f", type: localPureEToT)], returnType: .custom("T"),
                body: [.matchStmt(subject: .selfRef, arms: [
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Ok", subpatterns: [.identifier("v")]), body: [.returnStmt(.variable("v"))]),
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Err", subpatterns: [.identifier("e")]), body: [.returnStmt(.call(name: "f", args: [LilaCallArg(expr: .variable("e"))]))]),
                ])]
            ),
            LilaObjectMethod(
                annotations: pureAnn, visibility: .public, isMutating: false, name: "expect",
                params: [LilaParam(name: "message", type: .string)], returnType: .custom("T"),
                body: [.matchStmt(subject: .selfRef, arms: [
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Ok", subpatterns: [.identifier("v")]), body: [.returnStmt(.variable("v"))]),
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Err", subpatterns: [.wildcard]), body: [.expr(.call(name: "__trap", args: [LilaCallArg(expr: .variable("message"))]))]),
                ])]
            ),
            LilaObjectMethod(
                annotations: pureAnn, visibility: .public, isMutating: false, name: "ok",
                params: [], returnType: optTType,
                body: [.matchStmt(subject: .selfRef, arms: [
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Ok", subpatterns: [.identifier("v")]), body: [.returnStmt(.qualifiedVariant(typeName: "Optional", typeArgs: [.custom("T")], variant: "Some", args: [LilaCallArg(expr: .variable("v"))]))]),
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Err", subpatterns: [.wildcard]), body: [.returnStmt(.qualifiedVariant(typeName: "Optional", typeArgs: [.custom("T")], variant: "None", args: nil))]),
                ])]
            ),
            LilaObjectMethod(
                annotations: pureAnn, visibility: .public, isMutating: false, name: "err",
                params: [], returnType: optEType,
                body: [.matchStmt(subject: .selfRef, arms: [
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Ok", subpatterns: [.wildcard]), body: [.returnStmt(.qualifiedVariant(typeName: "Optional", typeArgs: [.custom("E")], variant: "None", args: nil))]),
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Err", subpatterns: [.identifier("e")]), body: [.returnStmt(.qualifiedVariant(typeName: "Optional", typeArgs: [.custom("E")], variant: "Some", args: [LilaCallArg(expr: .variable("e"))]))]),
                ])]
            ),
        ]
        rootScope.unions["Result"] = CheckedUnionDef(
            annotations: pureAnn,
            name: "Result",
            typeParams: [
                LilaTypeParam(name: "T"),
                LilaTypeParam(name: "E"),
            ],
            conformances: [],
            variants: [
                LilaUnionVariant(name: "Ok", fields: [LilaStructField(name: "value", type: .custom("T"))]),
                LilaUnionVariant(name: "Err", fields: [LilaStructField(name: "error", type: .custom("E"))]),
            ],
            methods: Dictionary(uniqueKeysWithValues: resultMethodsList.map { ($0.name, $0) }),
            rawMethods: resultMethodsList,
            definingScopeDepth: 0,
            isBuiltIn: true
        )

        let optionalMethodsList: [LilaObjectMethod] = [
            LilaObjectMethod(
                annotations: pureAnn, visibility: .public, isMutating: false, name: "isSome",
                params: [], returnType: .bool,
                body: [.matchStmt(subject: .selfRef, arms: [
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Some", subpatterns: [.wildcard]), body: [.returnStmt(.boolean(true))]),
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "None", subpatterns: []), body: [.returnStmt(.boolean(false))]),
                ])]
            ),
            LilaObjectMethod(
                annotations: pureAnn, visibility: .public, isMutating: false, name: "isNone",
                params: [], returnType: .bool,
                body: [.matchStmt(subject: .selfRef, arms: [
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Some", subpatterns: [.wildcard]), body: [.returnStmt(.boolean(false))]),
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "None", subpatterns: []), body: [.returnStmt(.boolean(true))]),
                ])]
            ),
            LilaObjectMethod(
                annotations: pureAnn, visibility: .public, isMutating: false, name: "unwrapOr",
                params: [LilaParam(name: "fallback", type: .custom("T"))], returnType: .custom("T"),
                body: [.matchStmt(subject: .selfRef, arms: [
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Some", subpatterns: [.identifier("v")]), body: [.returnStmt(.variable("v"))]),
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "None", subpatterns: []), body: [.returnStmt(.variable("fallback"))]),
                ])]
            ),
            LilaObjectMethod(
                annotations: pureAnn, visibility: .public, isMutating: false, name: "unwrapOrElse",
                params: [LilaParam(name: "fallbackFn", type: localPureVoidToT)], returnType: .custom("T"),
                body: [.matchStmt(subject: .selfRef, arms: [
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Some", subpatterns: [.identifier("v")]), body: [.returnStmt(.variable("v"))]),
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "None", subpatterns: []), body: [.returnStmt(.call(name: "fallbackFn", args: []))]),
                ])]
            ),
            LilaObjectMethod(
                annotations: pureAnn, visibility: .public, isMutating: false, name: "expect",
                params: [LilaParam(name: "message", type: .string)], returnType: .custom("T"),
                body: [.matchStmt(subject: .selfRef, arms: [
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Some", subpatterns: [.identifier("v")]), body: [.returnStmt(.variable("v"))]),
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "None", subpatterns: []), body: [.expr(.call(name: "__trap", args: [LilaCallArg(expr: .variable("message"))]))]),
                ])]
            ),
            LilaObjectMethod(
                annotations: pureAnn, visibility: .public, isMutating: false, name: "orElse",
                params: [LilaParam(name: "alt", type: optTType)], returnType: optTType,
                body: [.matchStmt(subject: .selfRef, arms: [
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Some", subpatterns: [.wildcard]), body: [.returnStmt(.selfRef)]),
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "None", subpatterns: []), body: [.returnStmt(.variable("alt"))]),
                ])]
            ),
            LilaObjectMethod(
                annotations: pureAnn, visibility: .public, isMutating: false, name: "filter",
                params: [LilaParam(name: "pred", type: localPureTToBool)], returnType: optTType,
                body: [.matchStmt(subject: .selfRef, arms: [
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "Some", subpatterns: [.identifier("v")]), body: [
                        .ifElse(cond: .call(name: "pred", args: [LilaCallArg(expr: .variable("v"))]), thenBranch: [.returnStmt(.selfRef)], elseBranch: nil),
                        .returnStmt(.qualifiedVariant(typeName: "Optional", typeArgs: [.custom("T")], variant: "None", args: nil)),
                    ]),
                    LilaMatchArm(pattern: .variant(typeName: nil, name: "None", subpatterns: []), body: [
                        .returnStmt(.qualifiedVariant(typeName: "Optional", typeArgs: [.custom("T")], variant: "None", args: nil)),
                    ]),
                ])]
            ),
        ]
        rootScope.unions["Optional"] = CheckedUnionDef(
            annotations: pureAnn,
            name: "Optional",
            typeParams: [
                LilaTypeParam(name: "T"),
            ],
            conformances: [],
            variants: [
                LilaUnionVariant(name: "Some", fields: [LilaStructField(name: "value", type: .custom("T"))]),
                LilaUnionVariant(name: "None", fields: []),
            ],
            methods: Dictionary(uniqueKeysWithValues: optionalMethodsList.map { ($0.name, $0) }),
            rawMethods: optionalMethodsList,
            definingScopeDepth: 0,
            isBuiltIn: true
        )
        rootScope.unions["ReflectPointerAccess"] = CheckedUnionDef(
            annotations: pureAnn,
            name: "ReflectPointerAccess",
            typeParams: [],
            conformances: [],
            variants: [
                LilaUnionVariant(name: "Single", fields: []),
                LilaUnionVariant(name: "Multiple", fields: []),
                LilaUnionVariant(name: "Sync", fields: []),
                LilaUnionVariant(name: "Local", fields: []),
                LilaUnionVariant(name: "NotAPointer", fields: []),
                LilaUnionVariant(name: "Isolated", fields: []),
            ],
            methods: [:],
            definingScopeDepth: 0,
            isBuiltIn: true
        )
        self.scopes = [rootScope]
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

    func lookupGenericFunctionAlias(_ name: String) -> CheckedGenericFunctionAlias? {
        for scope in scopes.reversed() {
            if let gfa = scope.genericFunctionAliases[name] { return gfa }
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
        allowImplicitArray: Bool = false,
        allowInternalBuffer: Bool = false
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
        return try resolveType(type, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray, allowInternalBuffer: allowInternalBuffer)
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
        for idx in stride(from: scopes.count - 1, through: 0, by: -1) {
            let scope = scopes[idx]
            for uName in scope.unions.keys.sorted() where !shadowed.contains(uName) {
                if idx == 0 && moduleTree != nil && uName.contains(".") {
                    continue
                }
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
        if let persisted = persistedNewtypes[name] { return persisted }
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
        allowImplicitArray: Bool = false,
        allowInternalBuffer: Bool = false
    ) throws -> LilaType {
        switch type {
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .float32, .float64, .string, .bool, .void, .selfType:
            return type
        case .constant:
            return type
        case .buffer(let elem):
            guard allowInternalBuffer else {
                throw LilaCompileError.intrinsicRestrictedToStdlib("__Buffer")
            }
            return .buffer(try resolveType(elem, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray, allowInternalBuffer: allowInternalBuffer))
        case .pointer(let kind, let pointee):
            return .pointer(kind, try resolveType(pointee, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray, allowInternalBuffer: allowInternalBuffer))
        case .localComposite(let inner):
            let resolvedInner = try resolveType(inner, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray, allowInternalBuffer: allowInternalBuffer)
            switch resolvedInner {
            case .selfType:
                return .localComposite(.selfType)
            case .custom(let name):
                let isLocal = instantiatedObjects[name]?.isLocal == true
                    || instantiatedStructs[name]?.isLocal == true
                    || lookupObject(name)?.isLocal == true
                    || lookupStruct(name)?.isLocal == true
                guard isLocal else {
                    throw LilaCompileError.pointerError("'local' modifier requires a 'local object' or 'local struct' type, found '\(resolvedInner.descriptionName)'"
                    )
                }
                return resolvedInner
            case .generic(let baseName, _):
                let mangled = LilaTypeChecker.mangleType(resolvedInner)
                let isLocal = instantiatedObjects[mangled]?.isLocal == true
                    || instantiatedStructs[mangled]?.isLocal == true
                    || lookupObject(baseName)?.isLocal == true
                    || lookupStruct(baseName)?.isLocal == true
                guard isLocal else {
                    throw LilaCompileError.pointerError("'local' modifier requires a 'local object' or 'local struct' type, found '\(resolvedInner.descriptionName)'"
                    )
                }
                return resolvedInner
            default:
                throw LilaCompileError.pointerError("'local' modifier requires a 'local object' or 'local struct' type, found '\(resolvedInner.descriptionName)'"
                )
            }
        case .custom(let name):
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
            let resolvedArgs = try args.map {
                try resolveGenericArg($0, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray, allowInternalBuffer: allowInternalBuffer)
            }
            if name == "__Buffer" {
                guard allowInternalBuffer else {
                    throw LilaCompileError.intrinsicRestrictedToStdlib("__Buffer")
                }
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
                base: try resolveType(base, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray, allowInternalBuffer: allowInternalBuffer),
                member: member
            )
        case .function(let params, let returnType, let effects, let isPure):
            return .function(
                params: try params.map { try resolveType($0, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray, allowInternalBuffer: allowInternalBuffer) },
                returnType: try resolveType(returnType, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray, allowInternalBuffer: allowInternalBuffer),
                effects: effects,
                isPure: isPure
            )
        case .invocation(let returnType, let effects, let isPure):
            return .invocation(
                returnType: try resolveType(returnType, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray, allowInternalBuffer: allowInternalBuffer),
                effects: effects,
                isPure: isPure
            )
        case .threadHandle(let returnType):
            return .threadHandle(
                returnType: try resolveType(returnType, activeTypeParams: activeTypeParams, allowImplicitArray: allowImplicitArray, allowInternalBuffer: allowInternalBuffer)
            )
        case .reflectDescriptor, .inferred:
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
        case .invocation(let returnType, let effects, let isPure):
            return .invocation(returnType: eraseToRuntimeType(returnType), effects: effects, isPure: isPure)
        case .threadHandle(let returnType):
            return .threadHandle(returnType: eraseToRuntimeType(returnType))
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

    /// Returns the immediate underlying type when `type` is a nominal `newtype`, or `nil` otherwise.
    func immediateNewtypeUnderlying(_ type: LilaType) -> LilaType? {
        guard case .custom(let name) = type, let nt = lookupNewtype(name) else {
            return nil
        }
        return nt.immediateUnderlying
    }

    /// Returns `true` when `actual` and `expected` differ and one is a `newtype`
    /// whose immediate underlying type is compatible with the other.
    /// Unrelated newtypes and multi-step nested newtype chains return `false`.
    func isImmediateNewtypeConversion(from actual: LilaType, to expected: LilaType) -> Bool {
        guard actual != expected else { return false }
        if case .custom(let targetName) = expected,
           let nt = lookupNewtype(targetName),
           LilaTypeChecker.isTypeAssignable(actual, to: nt.immediateUnderlying) {
            return true
        }
        if case .custom(let sourceName) = actual,
           let nt = lookupNewtype(sourceName),
           LilaTypeChecker.isTypeAssignable(nt.immediateUnderlying, to: expected) {
            return true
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

    private enum GenericFunctionAliasTarget {
        case localRaw(name: String)
        case existing(CheckedFunctionSig)
    }

    private struct PendingGenericFunctionAlias {
        let name: String
        let aliasTypeParams: [LilaTypeParam]
        let target: GenericFunctionAliasTarget
        let targetTypeArgs: [LilaType]
    }

    private enum ResolvedScopeSymbol {
        case type(LilaType)
        case typespec(String)
        case localRawFunction(name: String)
        case existingFunction(CheckedFunctionSig)
        case pendingGenericFunctionAlias(name: String)
        case existingGenericFunctionAlias(CheckedGenericFunctionAlias)
    }

    private struct RawTypespecDecl {
        let name: String
        let isSealed: Bool
        let typeParams: [LilaTypeParam]
        let permittedTypes: [String]?
        let body: LilaTypespecExpr?
    }

    private struct RawStructDecl {
        let isLocal: Bool
        let typeParams: [LilaTypeParam]
        let conformances: [LilaTypespecRef]
        let fields: [LilaStructField]
        let deinitBody: [LilaStmt]?
    }

    private struct RawUnionDecl {
        let annotations: LilaAnnotations
        let typeParams: [LilaTypeParam]
        let conformances: [LilaTypespecRef]
        let variants: [LilaUnionVariant]
        let associatedTypes: [LilaAssociatedTypeBinding]
        let methods: [LilaObjectMethod]
        let operators: [LilaOperatorDecl]
    }

    private struct RawObjectDecl {
        let annotations: LilaAnnotations
        let isLocal: Bool
        let isSynchronized: Bool
        let isIsolated: Bool
        let typeParams: [LilaTypeParam]
        let conformances: [LilaTypespecRef]
        let associatedTypes: [LilaAssociatedTypeBinding]
        let fields: [LilaObjectField]
        let initializer: LilaObjectInit?
        let deinitDecl: LilaObjectDeinit?
        let methods: [LilaObjectMethod]
        let operators: [LilaOperatorDecl]
        let whereDecls: [LilaStmt]
    }

    private struct RawNewtypeDecl {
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
        let whereDecls: [LilaStmt]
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

    struct InitDefiniteState: Equatable {
        let objectName: String
        let allFieldNames: [String]
        let letFieldNames: Set<String>
        var definitelyInitialized: Set<String>
        var maybeAssignedLetFields: Set<String>

        func firstUninitializedField() -> String? {
            allFieldNames.first { !definitelyInitialized.contains($0) }
        }
    }

    struct WhereCaptureGuard: Equatable {
        let minAllowedScopeDepth: Int
        let enclosingDisplayName: String
    }

    struct WhereCheckContext: Equatable {
        let enclosingDisplayName: String
        let enclosingAllowedEffects: LilaEffectSet
        let enclosingIsPure: Bool
    }

    struct SavedContextState {
        let currentReturnType: LilaType?
        let currentObjectType: String?
        let currentSelfType: LilaType?
        let selfMode: LilaSelfMode?
        let loopDepth: Int
        let activeTypeParams: [String: LilaTypespecExpr?]
        let currentAssociatedTypes: [String: LilaType]
        let currentAllowedEffects: LilaEffectSet
        let currentIsPure: Bool
        let currentParamNames: Set<String>
        let currentParamScopeDepth: Int?
        let isInComptimeContext: Bool
        let isInComptimeBlockOrExpr: Bool
        let tryExpectedErrorType: LilaType?
        let currentMatchVisibleModuleNames: Set<String>
        let movedVariables: Set<VarKey>
        let bufTakeVariables: Set<VarKey>
        let activeLoopMovedCheck: (bodyScopeDepth: Int, baseline: Set<VarKey>)?
        let initState: InitDefiniteState?
        let activeLoopInitCheck: (baselineMaybeLet: Set<String>, baselineDefInit: Set<String>)?
        let isolatedVariables: [VarKey: IsolationOrigin]
        let escapedVariables: [VarKey: String]
        let currentCallableScopeDepth: Int?
        let isInStructDeinit: Bool
        let structDeinitFields: Set<String>
        let structDeinitFieldScopeDepth: Int?
        let enclosingLocalSelfContext: Bool
        let iteratedPaths: [AccessPath]
        let isCheckingAbstractComptimeFunction: Bool
        let isInsideStdlib: Bool
        let isInsideStdThreadsModule: Bool
        let lastExprInvocationOrigin: InvocationOrigin?
        let lastExprContainsLocalAccess: Bool
        let lastExprIsAbstractComptimeInvocation: Bool
        let whereCaptureGuard: WhereCaptureGuard?
        let whereCheckContext: WhereCheckContext?
        let currentCallableKey: String?
        let currentSyncObjectName: String?
        let isInsideSyncContext: Bool
        let currentIsolatedObjectName: String?
        let isInIsolatedMutableContext: Bool
        let isCheckingConfinedGenericContainer: Bool
        let currentStrictness: LilaStrictnessLevel
        let currentMethodMutatedSelf: Bool
        let isCheckingMonomorphizedCopy: Bool
        let currentLoopBodyScopeDepth: Int?
        let isCheckingLocalClosureArg: Bool
        let closureCapturedVarNames: Set<String>
        let closureCapturedPaths: [[String]: String]
        let closureInferredImpure: Bool
        let closureInferredReturnTypes: [LilaType]?
        let pendingStatementWhereDecls: [String: PendingStmtWhereDecl]
        let emittedStatementWhereStmts: [LilaStmt]
        let pendingWhereMovedVars: Set<String>
        let activeBorrowLocks: [ActiveBorrowLock]
        let lastExprProvenance: [ProvenanceRoot]
        let currentCallableLifetime: [LilaLifetimeSource]?
    }

    struct PendingStmtWhereDecl {
        let mangledName: String
        let decl: LilaStmt
        var isUsedAsDirectCallArg: Bool = false
        var isUsedOutsideDirectCallArg: Bool = false
        var expectedLocalType: LilaType? = nil
        var resolvedStmt: LilaStmt? = nil
        var resolvedType: LilaType? = nil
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
        var currentAllowedEffects: LilaEffectSet = .all
        var currentIsPure: Bool = false
        var currentParamNames: Set<String> = []
        var currentParamScopeDepth: Int? = nil
        var isInComptimeContext: Bool = false
        var isInComptimeBlockOrExpr: Bool = false
        var tryExpectedErrorType: LilaType? = nil
        var currentMatchVisibleModuleNames: Set<String> = []
        var movedVariables: Set<VarKey> = []
        var bufTakeVariables: Set<VarKey> = []
        var activeLoopMovedCheck: (bodyScopeDepth: Int, baseline: Set<VarKey>)? = nil
        var initState: InitDefiniteState? = nil
        var activeLoopInitCheck: (baselineMaybeLet: Set<String>, baselineDefInit: Set<String>)? = nil
        var isolatedVariables: [VarKey: IsolationOrigin] = [:]
        var escapedVariables: [VarKey: String] = [:]
        var currentCallableScopeDepth: Int? = nil
        var isInStructDeinit: Bool = false
        var structDeinitFields: Set<String> = []
        var structDeinitFieldScopeDepth: Int? = nil
        var enclosingLocalSelfContext: Bool = false
        var iteratedPaths: [AccessPath] = []
        var isCheckingAbstractComptimeFunction: Bool = false
        var isInsideStdlib: Bool = false
        var isInsideStdThreadsModule: Bool = false
        var lastExprInvocationOrigin: InvocationOrigin? = nil
        var lastExprContainsLocalAccess: Bool = false
        var lastExprIsAbstractComptimeInvocation: Bool = false
        var whereCaptureGuard: WhereCaptureGuard? = nil
        var whereCheckContext: WhereCheckContext? = nil
        var currentCallableKey: String? = nil
        var currentSyncObjectName: String? = nil
        var isInsideSyncContext: Bool = false
        var currentIsolatedObjectName: String? = nil
        var isInIsolatedMutableContext: Bool = false
        var isCheckingConfinedGenericContainer: Bool = false
        var currentStrictness: LilaStrictnessLevel = .easy
        var entryStrictness: LilaStrictnessLevel = .easy
        var declStrictness: [String: LilaStrictnessLevel] = [:]
        var topLevelComptimeStrictness: [Int: LilaStrictnessLevel] = [:]
        var currentMethodMutatedSelf: Bool = false
        var isCheckingMonomorphizedCopy: Bool = false
        var currentLoopBodyScopeDepth: Int? = nil
        var strictness = LilaStrictnessTracker()
        var emittedMonoDeclsByDepth: [Int: [LilaStmt]] = [:]
        var activeMonoKeys: [String] = []
        /// While true, function constants that cannot be resolved yet (functions are declared
        /// later in the same pass) postpone instantiation instead of failing.
        var deferFunctionConstants: Bool = false
        var didDeferInstantiation: Bool = false
        var capabilitiesCache = CapabilitiesCache()
        var isCheckingLocalClosureArg: Bool = false
        var closureCapturedVarNames: Set<String> = []
        var closureCapturedPaths: [[String]: String] = [:]
        var closureInferredImpure: Bool = false
        var closureInferredReturnTypes: [LilaType]? = nil
        var pendingStatementWhereDecls: [String: PendingStmtWhereDecl] = [:]
        var emittedStatementWhereStmts: [LilaStmt] = []
        var pendingWhereMovedVars: Set<String> = []
        var closureCounter: Int = 0
        var activeBorrowLocks: [ActiveBorrowLock] = []
        var lastExprProvenance: [ProvenanceRoot] = []
        var isCheckingMemberAccessBase: Bool = false
        var currentCallableLifetime: [LilaLifetimeSource]? = nil

        mutating func popScope() {
            let poppedDepth = env.scopes.count - 1
            if !isCheckingMonomorphizedCopy {
                strictness.finalizeScopes(atOrAbove: poppedDepth, suppress: false)
            }
            env.popScope()
            let count = env.scopes.count
            isolatedVariables = isolatedVariables.filter { $0.key.scopeDepth < count }
            escapedVariables = escapedVariables.filter { $0.key.scopeDepth < count }
            bufTakeVariables = bufTakeVariables.filter { $0.scopeDepth < count }
            activeBorrowLocks.removeAll { $0.ownerScopeDepth >= count }
        }

        func saveState() -> SavedContextState {
            SavedContextState(
                currentReturnType: currentReturnType,
                currentObjectType: currentObjectType,
                currentSelfType: currentSelfType,
                selfMode: selfMode,
                loopDepth: loopDepth,
                activeTypeParams: activeTypeParams,
                currentAssociatedTypes: currentAssociatedTypes,
                currentAllowedEffects: currentAllowedEffects,
                currentIsPure: currentIsPure,
                currentParamNames: currentParamNames,
                currentParamScopeDepth: currentParamScopeDepth,
                isInComptimeContext: isInComptimeContext,
                isInComptimeBlockOrExpr: isInComptimeBlockOrExpr,
                tryExpectedErrorType: tryExpectedErrorType,
                currentMatchVisibleModuleNames: currentMatchVisibleModuleNames,
                movedVariables: movedVariables,
                bufTakeVariables: bufTakeVariables,
                activeLoopMovedCheck: activeLoopMovedCheck,
                initState: initState,
                activeLoopInitCheck: activeLoopInitCheck,
                isolatedVariables: isolatedVariables,
                escapedVariables: escapedVariables,
                currentCallableScopeDepth: currentCallableScopeDepth,
                isInStructDeinit: isInStructDeinit,
                structDeinitFields: structDeinitFields,
                structDeinitFieldScopeDepth: structDeinitFieldScopeDepth,
                enclosingLocalSelfContext: enclosingLocalSelfContext,
                iteratedPaths: iteratedPaths,
                isCheckingAbstractComptimeFunction: isCheckingAbstractComptimeFunction,
                isInsideStdlib: isInsideStdlib,
                isInsideStdThreadsModule: isInsideStdThreadsModule,
                lastExprInvocationOrigin: lastExprInvocationOrigin,
                lastExprContainsLocalAccess: lastExprContainsLocalAccess,
                lastExprIsAbstractComptimeInvocation: lastExprIsAbstractComptimeInvocation,
                whereCaptureGuard: whereCaptureGuard,
                whereCheckContext: whereCheckContext,
                currentCallableKey: currentCallableKey,
                currentSyncObjectName: currentSyncObjectName,
                isInsideSyncContext: isInsideSyncContext,
                currentIsolatedObjectName: currentIsolatedObjectName,
                isInIsolatedMutableContext: isInIsolatedMutableContext,
                isCheckingConfinedGenericContainer: isCheckingConfinedGenericContainer,
                currentStrictness: currentStrictness,
                currentMethodMutatedSelf: currentMethodMutatedSelf,
                isCheckingMonomorphizedCopy: isCheckingMonomorphizedCopy,
                currentLoopBodyScopeDepth: currentLoopBodyScopeDepth,
                isCheckingLocalClosureArg: isCheckingLocalClosureArg,
                closureCapturedVarNames: closureCapturedVarNames,
                closureCapturedPaths: closureCapturedPaths,
                closureInferredImpure: closureInferredImpure,
                closureInferredReturnTypes: closureInferredReturnTypes,
                pendingStatementWhereDecls: pendingStatementWhereDecls,
                emittedStatementWhereStmts: emittedStatementWhereStmts,
                pendingWhereMovedVars: pendingWhereMovedVars,
                activeBorrowLocks: activeBorrowLocks,
                lastExprProvenance: lastExprProvenance,
                currentCallableLifetime: currentCallableLifetime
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
            currentAllowedEffects = state.currentAllowedEffects
            currentIsPure = state.currentIsPure
            currentParamNames = state.currentParamNames
            currentParamScopeDepth = state.currentParamScopeDepth
            isInComptimeContext = state.isInComptimeContext
            isInComptimeBlockOrExpr = state.isInComptimeBlockOrExpr
            tryExpectedErrorType = state.tryExpectedErrorType
            currentMatchVisibleModuleNames = state.currentMatchVisibleModuleNames
            movedVariables = state.movedVariables
            bufTakeVariables = state.bufTakeVariables
            activeLoopMovedCheck = state.activeLoopMovedCheck
            initState = state.initState
            activeLoopInitCheck = state.activeLoopInitCheck
            isolatedVariables = state.isolatedVariables
            escapedVariables = state.escapedVariables
            currentCallableScopeDepth = state.currentCallableScopeDepth
            isInStructDeinit = state.isInStructDeinit
            structDeinitFields = state.structDeinitFields
            structDeinitFieldScopeDepth = state.structDeinitFieldScopeDepth
            enclosingLocalSelfContext = state.enclosingLocalSelfContext
            iteratedPaths = state.iteratedPaths
            isCheckingAbstractComptimeFunction = state.isCheckingAbstractComptimeFunction
            isInsideStdlib = state.isInsideStdlib
            isInsideStdThreadsModule = state.isInsideStdThreadsModule
            lastExprInvocationOrigin = state.lastExprInvocationOrigin
            lastExprContainsLocalAccess = state.lastExprContainsLocalAccess
            lastExprIsAbstractComptimeInvocation = state.lastExprIsAbstractComptimeInvocation
            whereCaptureGuard = state.whereCaptureGuard
            whereCheckContext = state.whereCheckContext
            currentCallableKey = state.currentCallableKey
            currentSyncObjectName = state.currentSyncObjectName
            isInsideSyncContext = state.isInsideSyncContext
            currentIsolatedObjectName = state.currentIsolatedObjectName
            isInIsolatedMutableContext = state.isInIsolatedMutableContext
            isCheckingConfinedGenericContainer = state.isCheckingConfinedGenericContainer
            currentStrictness = state.currentStrictness
            currentMethodMutatedSelf = state.currentMethodMutatedSelf
            isCheckingMonomorphizedCopy = state.isCheckingMonomorphizedCopy
            currentLoopBodyScopeDepth = state.currentLoopBodyScopeDepth
            isCheckingLocalClosureArg = state.isCheckingLocalClosureArg
            closureCapturedVarNames = state.closureCapturedVarNames
            closureCapturedPaths = state.closureCapturedPaths
            closureInferredImpure = state.closureInferredImpure
            closureInferredReturnTypes = state.closureInferredReturnTypes
            pendingStatementWhereDecls = state.pendingStatementWhereDecls
            emittedStatementWhereStmts = state.emittedStatementWhereStmts
            pendingWhereMovedVars = state.pendingWhereMovedVars
            activeBorrowLocks = state.activeBorrowLocks
            lastExprProvenance = state.lastExprProvenance
            currentCallableLifetime = state.currentCallableLifetime
        }

        mutating func resetStatementWhereState() {
            pendingStatementWhereDecls = [:]
            emittedStatementWhereStmts = []
            pendingWhereMovedVars = []
        }

        mutating func withSavedState<R>(_ body: (inout CheckContext) throws -> R) rethrows -> R {
            let saved = saveState()
            defer { restoreState(saved) }
            return try body(&self)
        }

        mutating func withMonomorphizedBody<R>(_ body: (inout CheckContext) throws -> R) rethrows -> R {
            let savedStrictness = strictness
            strictness = LilaStrictnessTracker()
            defer { strictness = savedStrictness }
            return try withSavedState { ctx in
                ctx.isCheckingMonomorphizedCopy = true
                ctx.resetStatementWhereState()
                ctx.whereCaptureGuard = nil
                ctx.whereCheckContext = nil
                ctx.closureCapturedVarNames = []
                ctx.closureCapturedPaths = [:]
                ctx.isCheckingLocalClosureArg = false
                ctx.currentIsolatedObjectName = nil
                ctx.isInIsolatedMutableContext = false
                ctx.isCheckingConfinedGenericContainer = false
                return try body(&ctx)
            }
        }
    }

    private struct LValueInfo {
        let type: LilaType
        let canAssignLetField: Bool
    }

    static func markTargetRootMutated(_ expr: LilaExpr, ctx: inout CheckContext) {
        var current = expr
        while true {
            switch current {
            case .memberAccess(let inner, _):
                current = inner
            case .subscriptAccess(let inner, _):
                current = inner
            case .variable(let name):
                if let (_, depth) = ctx.env.lookupVariableWithDepth(name) {
                    ctx.strictness.markVariableMutated(scopeDepth: depth, name: name)
                }
                return
            case .selfRef:
                if ctx.selfMode == .mutating {
                    ctx.currentMethodMutatedSelf = true
                }
                return
            default:
                return
            }
        }
    }

    // MARK: Public Entry Points

    /// Type-checks and lowers a complete single-file LILA program, validating top-level declarations and `main()`.
    public static func checkProgram(
        _ statements: [LilaStmt],
        stdlibPath: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy
    ) throws -> (statements: [LilaStmt], mainName: String, mainReturnType: LilaType) {
        let checked = try checkProgramWithWarnings(
            statements,
            stdlibPath: stdlibPath,
            defaultStrictness: defaultStrictness
        )
        return (checked.statements, checked.mainName, checked.mainReturnType)
    }

    public static func checkProgramWithWarnings(
        _ statements: [LilaStmt],
        stdlibPath: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy
    ) throws -> (statements: [LilaStmt], mainName: String, mainReturnType: LilaType, warnings: [LilaCompileWarning]) {
        let checked = try checkProgramWithWarnings(
            files: [LilaParsedFile(name: "main.lila", statements: statements)],
            requireEntryFile: true,
            stdlibPath: stdlibPath,
            defaultStrictness: defaultStrictness
        )
        guard let mainName = checked.mainName else {
            throw LilaCompileError.missingEntryPoint("main")
        }
        return (checked.statements, mainName, checked.mainReturnType, checked.warnings)
    }

    /// Type-checks and lowers a multi-file LILA program, validating modules, visibility, and optionally `main()`.
    public static func checkProgram(
        files: [LilaParsedFile],
        requireEntryFile: Bool = true,
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy
    ) throws -> (statements: [LilaStmt], mainName: String?, mainReturnType: LilaType) {
        let checked = try checkProgramWithWarnings(
            files: files,
            requireEntryFile: requireEntryFile,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            defaultStrictness: defaultStrictness
        )
        return (checked.statements, checked.mainName, checked.mainReturnType)
    }

    public static func checkProgramWithWarnings(
        files: [LilaParsedFile],
        requireEntryFile: Bool = true,
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy
    ) throws -> (statements: [LilaStmt], mainName: String?, mainReturnType: LilaType, warnings: [LilaCompileWarning]) {
        let resolved = try LilaModuleSystem.compileFiles(
            files,
            requireEntryFile: requireEntryFile,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            defaultStrictness: defaultStrictness
        )

        var env = LilaTypeEnv()
        env.moduleTree = resolved.moduleTree
        env.stdlibCanonicalNames = resolved.stdlibCanonicalNames
        var ctx = CheckContext(env: env)
        ctx.declStrictness = resolved.declStrictness
        ctx.entryStrictness = resolved.entryStrictness
        ctx.currentStrictness = resolved.entryStrictness
        let comptimeOffset = resolved.moduleConstStmts.count + resolved.entryGlobalStmts.count
        for (idx, level) in resolved.comptimeBlockStrictness {
            ctx.topLevelComptimeStrictness[comptimeOffset + idx] = level
        }

        let allInputDecls = resolved.moduleConstStmts + resolved.entryGlobalStmts + resolved.otherDeclStmts
        var lowered = try checkStatementList(
            allInputDecls,
            isTopLevelProgram: true,
            ctx: &ctx
        )
        ctx.strictness.finalizeScopes(atOrAbove: 0, suppress: false)

        try verifyPublicSignatures(
            tree: resolved.moduleTree,
            env: ctx.env,
            canonicalAliasTargets: resolved.canonicalAliasTargets
        )
        try verifySynchronizedDeadlockFreedom(env: ctx.env)

        if let strictErr = ctx.strictness.errors.first {
            throw strictErr
        }

        var mainName: String? = nil
        var mainReturnType: LilaType = .void
        if requireEntryFile {
            guard let mainSig = ctx.env.scopes[0].functions["main"] else {
                if let entryID = resolved.moduleTree.entryModuleID,
                   let decl = resolved.moduleTree.nodes[entryID].declarations["main"],
                   decl.kind != .funcDecl {
                    throw LilaCompileError.invalidEntryPoint("'main' must be a 'fn' declared directly at the top level of the entry file")
                }
                if ctx.env.scopes[0].functionAliases["main"] != nil {
                    throw LilaCompileError.invalidEntryPoint("'main' must be a 'fn' declared directly at the top level of the entry file")
                }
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
            mainName = mainSig.canonicalName
            mainReturnType = mainSig.returnType
        }

        lowered = try LilaVMComptimeEvaluator.evaluatePass(statements: lowered, typeEnv: ctx.env)
        return (lowered, mainName, mainReturnType, resolved.warnings + ctx.strictness.warnings)
    }

    /// Type-checks and lowers interactive REPL statements against an existing `LilaTypeEnv`.
    public static func checkInteractive(
        _ statements: [LilaStmt],
        in typeEnv: LilaTypeEnv,
        stdlibPath: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy
    ) throws -> (statements: [LilaStmt], nextTypeEnv: LilaTypeEnv) {
        let checked = try checkInteractiveWithWarnings(
            statements,
            in: typeEnv,
            stdlibPath: stdlibPath,
            defaultStrictness: defaultStrictness
        )
        return (checked.statements, checked.nextTypeEnv)
    }

    public static func checkInteractiveWithWarnings(
        _ statements: [LilaStmt],
        in typeEnv: LilaTypeEnv,
        stdlibPath: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy
    ) throws -> (statements: [LilaStmt], nextTypeEnv: LilaTypeEnv, warnings: [LilaCompileWarning]) {
        let (preludeProg, turnProg) = try LilaModuleSystem.compileInteractiveTurn(
            statements,
            into: typeEnv.moduleTree,
            stdlibPath: stdlibPath,
            defaultStrictness: defaultStrictness
        )

        var ctx = CheckContext(env: typeEnv)
        var warnings: [LilaCompileWarning] = []
        var preludeLowered: [LilaStmt] = []
        if let preludeProg {
            warnings.append(contentsOf: preludeProg.warnings)
            ctx.env.moduleTree = preludeProg.moduleTree
            ctx.env.stdlibCanonicalNames.formUnion(preludeProg.stdlibCanonicalNames)
            ctx.declStrictness.merge(preludeProg.declStrictness) { _, new in new }
            ctx.entryStrictness = preludeProg.entryStrictness
            ctx.currentStrictness = preludeProg.entryStrictness
            let preludeOffset = preludeProg.moduleConstStmts.count + preludeProg.entryGlobalStmts.count
            ctx.topLevelComptimeStrictness = Dictionary(
                uniqueKeysWithValues: preludeProg.comptimeBlockStrictness.map { (preludeOffset + $0.key, $0.value) }
            )
            let preludeAll = preludeProg.moduleConstStmts + preludeProg.entryGlobalStmts + preludeProg.otherDeclStmts
            preludeLowered = try checkStatementList(
                preludeAll,
                isInteractiveRoot: true,
                ctx: &ctx
            )
            try verifyPublicSignatures(
                tree: preludeProg.moduleTree,
                env: ctx.env,
                canonicalAliasTargets: preludeProg.canonicalAliasTargets
            )
        }

        warnings.append(contentsOf: turnProg.warnings)
        ctx.env.moduleTree = turnProg.moduleTree
        ctx.env.stdlibCanonicalNames.formUnion(turnProg.stdlibCanonicalNames)
        ctx.declStrictness.merge(turnProg.declStrictness) { _, new in new }
        ctx.entryStrictness = turnProg.entryStrictness
        ctx.currentStrictness = turnProg.entryStrictness
        let turnOffset = turnProg.moduleConstStmts.count + turnProg.entryGlobalStmts.count
        ctx.topLevelComptimeStrictness = Dictionary(
            uniqueKeysWithValues: turnProg.comptimeBlockStrictness.map { (turnOffset + $0.key, $0.value) }
        )
        let turnAll = turnProg.moduleConstStmts + turnProg.entryGlobalStmts + turnProg.otherDeclStmts
        var lowered = try checkStatementList(turnAll, isInteractiveRoot: true, ctx: &ctx)
        try verifyPublicSignatures(
            tree: turnProg.moduleTree,
            env: ctx.env,
            canonicalAliasTargets: turnProg.canonicalAliasTargets
        )
        try verifySynchronizedDeadlockFreedom(env: ctx.env)
        if let strictErr = ctx.strictness.errors.first {
            throw strictErr
        }
        lowered = preludeLowered + lowered
        for stmt in lowered {
            if case .funcDecl(_, _, isComptime: true, _, _, _, _, _, _) = stmt {
                ctx.env.cachedComptimeDecls.append(stmt)
            }
        }
        lowered = try LilaVMComptimeEvaluator.evaluatePass(statements: lowered, typeEnv: ctx.env)
        for stmt in lowered {
            switch stmt {
            case .letDecl, .funcDecl, .structDecl, .unionDecl, .objectDecl:
                ctx.env.cachedComptimeDecls.append(stmt)
            default:
                break
            }
        }
        return (lowered, ctx.env, warnings + ctx.strictness.warnings)
    }

    // MARK: §3.1 Public Signature Effective-Visibility Verification

    private static func verifyPublicSignatures(
        tree: LilaModuleTree,
        env: LilaTypeEnv,
        canonicalAliasTargets: [String: String]
    ) throws {
        let topScope = env.scopes[0]

        func checkType(_ type: LilaType, inDecl declName: String, required: EffectiveVisibility) throws {
            switch type {
            case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void, .selfType, .constant, .reflectDescriptor, .inferred:
                return
            case .buffer(let elem):
                try checkType(elem, inDecl: declName, required: required)
            case .pointer(_, let pointee):
                try checkType(pointee, inDecl: declName, required: required)
            case .localComposite(let inner):
                try checkType(inner, inDecl: declName, required: required)
            case .associated(let base, _):
                try checkType(base, inDecl: declName, required: required)
            case .function(let params, let ret, _, _):
                for p in params { try checkType(p, inDecl: declName, required: required) }
                try checkType(ret, inDecl: declName, required: required)
            case .invocation(let ret, _, _), .threadHandle(let ret):
                try checkType(ret, inDecl: declName, required: required)
            case .custom(let typeName):
                if let info = tree.declVisibilityMap[typeName] {
                    let typeEff = tree.effectiveVisibility(owner: info.ownerModule, visibility: info.visibility, fileID: info.fileID)
                    if !tree.isEffectiveVisibility(typeEff, atLeastAsWideAs: required) {
                        throw LilaCompileError.publicSignatureExposesLessVisibleType(declaration: declName, type: typeName)
                    }
                }
            case .generic(let baseName, let args):
                try checkType(.custom(baseName), inDecl: declName, required: required)
                for a in args {
                    try checkType(a, inDecl: declName, required: required)
                }
            }
        }

        func checkTypespecRef(_ ref: LilaTypespecRef, inDecl declName: String, required: EffectiveVisibility) throws {
            try checkType(.custom(ref.name), inDecl: declName, required: required)
            for a in ref.typeArgs {
                try checkType(a, inDecl: declName, required: required)
            }
        }

        func checkTypespecExpr(_ expr: LilaTypespecExpr, inDecl declName: String, required: EffectiveVisibility) throws {
            switch expr {
            case .named(let name, let args):
                try checkType(.custom(name), inDecl: declName, required: required)
                for a in args {
                    try checkType(a, inDecl: declName, required: required)
                }
            case .behavioral(let members):
                for m in members {
                    switch m {
                    case .associatedType(_, let c):
                        if let c { try checkTypespecExpr(c, inDecl: declName, required: required) }
                    case .field(_, _, let t):
                        try checkType(t, inDecl: declName, required: required)
                    case .method(_, _, _, let params, let ret):
                        for p in params { try checkType(p.type, inDecl: declName, required: required) }
                        try checkType(ret, inDecl: declName, required: required)
                    case .operatorReq(_, _, let params, let ret):
                        for p in params { try checkType(p.type, inDecl: declName, required: required) }
                        try checkType(ret, inDecl: declName, required: required)
                    }
                }
            case .intersection(let l, let r), .union(let l, let r):
                try checkTypespecExpr(l, inDecl: declName, required: required)
                try checkTypespecExpr(r, inDecl: declName, required: required)
            }
        }

        func checkTypeParams(_ params: [LilaTypeParam], inDecl declName: String, required: EffectiveVisibility) throws {
            for tp in params {
                if let c = tp.constraint {
                    try checkTypespecExpr(c, inDecl: declName, required: required)
                }
                if let ct = tp.comptimeType {
                    try checkType(ct, inDecl: declName, required: required)
                }
            }
        }

        for (canon, info) in tree.declVisibilityMap where info.visibility == .public || info.visibility == .private {
            let req = tree.effectiveVisibility(owner: info.ownerModule, visibility: info.visibility, fileID: info.fileID)

            if let fn = topScope.functions[canon] {
                try checkTypeParams(fn.typeParams, inDecl: canon, required: req)
                for p in fn.params { try checkType(p.type, inDecl: canon, required: req) }
                try checkType(fn.returnType, inDecl: canon, required: req)
            } else if let binding = topScope.variables[canon] {
                try checkType(binding.type, inDecl: canon, required: req)
            } else if let st = topScope.structs[canon] {
                try checkTypeParams(st.typeParams, inDecl: canon, required: req)
                for c in st.conformances { try checkTypespecRef(c, inDecl: canon, required: req) }
                for f in st.fields { try checkType(f.type, inDecl: canon, required: req) }
            } else if let u = topScope.unions[canon] {
                try checkTypeParams(u.typeParams, inDecl: canon, required: req)
                for c in u.conformances { try checkTypespecRef(c, inDecl: canon, required: req) }
                for (_, assocT) in u.associatedTypes {
                    try checkType(assocT, inDecl: canon, required: req)
                }
                for v in u.variants {
                    for f in v.fields { try checkType(f.type, inDecl: canon, required: req) }
                }
                for m in u.rawMethods where m.visibility == .public {
                    for p in m.params { try checkType(p.type, inDecl: canon, required: req) }
                    try checkType(m.returnType, inDecl: canon, required: req)
                }
                for op in u.rawOperators where op.visibility == .public {
                    for p in op.params { try checkType(p.type, inDecl: canon, required: req) }
                    try checkType(op.returnType, inDecl: canon, required: req)
                }
            } else if let obj = topScope.objects[canon] {
                try checkTypeParams(obj.typeParams, inDecl: canon, required: req)
                for c in obj.conformances { try checkTypespecRef(c, inDecl: canon, required: req) }
                for (_, assocT) in obj.associatedTypes {
                    try checkType(assocT, inDecl: canon, required: req)
                }
                for f in obj.fields where f.visibility == .public {
                    try checkType(f.type, inDecl: canon, required: req)
                }
                if let initDef = obj.initializer, initDef.visibility == .public {
                    for p in initDef.params { try checkType(p.type, inDecl: canon, required: req) }
                }
                for m in obj.rawMethods where m.visibility == .public {
                    for p in m.params { try checkType(p.type, inDecl: canon, required: req) }
                    try checkType(m.returnType, inDecl: canon, required: req)
                }
                for op in obj.rawOperators where op.visibility == .public {
                    for p in op.params { try checkType(p.type, inDecl: canon, required: req) }
                    try checkType(op.returnType, inDecl: canon, required: req)
                }
            } else if let nt = topScope.newtypes[canon] {
                try checkType(nt.immediateUnderlying, inDecl: canon, required: req)
                for c in nt.conformances { try checkTypespecRef(c, inDecl: canon, required: req) }
            } else if let ts = topScope.typespecs[canon] {
                try checkTypeParams(ts.typeParams, inDecl: canon, required: req)
                if let permitted = ts.permittedTypes {
                    for pName in permitted { try checkType(.custom(pName), inDecl: canon, required: req) }
                }
                if let body = ts.body {
                    try checkTypespecExpr(body, inDecl: canon, required: req)
                }
            } else if let aliasType = topScope.typeAliases[canon] {
                try checkType(aliasType, inDecl: canon, required: req)
            } else if let ga = topScope.genericAliases[canon] {
                try checkTypeParams(ga.typeParams, inDecl: canon, required: req)
                try checkType(ga.target, inDecl: canon, required: req)
            } else if let tsTarget = topScope.typespecAliases[canon] {
                try checkType(.custom(tsTarget), inDecl: canon, required: req)
            } else if topScope.functionAliases[canon] != nil, let targetCanon = canonicalAliasTargets[canon] {
                try checkType(.custom(targetCanon), inDecl: canon, required: req)
            } else if let gfa = topScope.genericFunctionAliases[canon] {
                try checkType(.custom(gfa.targetFunction.canonicalName), inDecl: canon, required: req)
                try checkTypeParams(gfa.aliasTypeParams, inDecl: canon, required: req)
                for ta in gfa.targetTypeArgs {
                    if case .constant(.function(let fnCanon)) = ta {
                        try checkType(.custom(fnCanon), inDecl: canon, required: req)
                    } else {
                        try checkType(ta, inDecl: canon, required: req)
                    }
                }
            }
        }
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
        if case .invocation(let aRet, let aEffects, let aPure) = actual,
           case .invocation(let eRet, let eEffects, let ePure) = expected {
            guard isTypeAssignable(aRet, to: eRet) else { return false }
            return aEffects.isSubset(of: eEffects) && (!ePure || aPure)
        }
        if case .pointer(let aKind, let aPointee) = actual,
           case .pointer(let eKind, let ePointee) = expected,
           aKind == eKind {
            return isTypeAssignable(aPointee, to: ePointee)
        }
        return false
    }

    static func checkImplicitNewtypeConversion(
        from actual: LilaType,
        to expected: LilaType,
        ctx: inout CheckContext
    ) throws {
        switch LilaStrictnessTracker.implicitNewtypeConversionSeverity(for: ctx.currentStrictness) {
        case .off:
            return
        case .warning:
            ctx.strictness.recordImplicitNewtypeConversionWarning(
                from: actual.descriptionName,
                to: expected.descriptionName,
                level: ctx.currentStrictness,
                suppress: ctx.isCheckingMonomorphizedCopy
            )
        case .error:
            throw LilaCompileError.strictnessImplicitNewtypeConversion(
                from: actual.descriptionName,
                to: expected.descriptionName
            )
        }
    }

    static func checkTypeAssignableOrImplicitNewtype(
        actual: LilaType,
        expected: LilaType,
        ctx: inout CheckContext
    ) throws {
        if isTypeAssignable(actual, to: expected) {
            return
        }
        if ctx.env.isImmediateNewtypeConversion(from: actual, to: expected) {
            try checkImplicitNewtypeConversion(from: actual, to: expected, ctx: &ctx)
            return
        }
        throw LilaCompileError.typeMismatch(
            expected: expected.descriptionName,
            actual: actual.descriptionName
        )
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
        case .invocation(let ret, _, _), .threadHandle(let ret):
            return containsComptimeOnlyType(ret)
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
        isMutating: Bool = false,
        allowLifetime: Bool = false
    ) throws {
        if !allowLifetime, annotations.lifetime != nil {
            throw LilaCompileError.invalidAnnotation(
                "'@lifetime(...)' is only valid on functions and methods, not \(context)"
            )
        }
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

    static func validateLifetimeAnnotation(
        _ annotations: LilaAnnotations,
        params: [LilaParam],
        isMethod: Bool,
        isMutating: Bool,
        selfIsLocal: Bool = false,
        returnType: LilaType,
        callableName: String,
        ctx: CheckContext
    ) throws {
        guard let lifetime = annotations.lifetime else { return }
        if !containsLocalType(returnType, env: ctx.env, activeTypeParams: ctx.activeTypeParams),
           returnType != .localComposite(.selfType) {
            throw LilaCompileError.invalidAnnotation(
                "'@lifetime(...)' on '\(callableName)' requires a 'local' return type, found '\(returnType.descriptionName)'"
            )
        }
        let returnIsMutable = containsLocalMutPtr(returnType, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
        if lifetime.contains(where: { $0.isImmortal }) {
            guard lifetime.count == 1 else {
                throw LilaCompileError.invalidAnnotation(
                    "'immortal' in '@lifetime(...)' on '\(callableName)' cannot be combined with other sources"
                )
            }
            if returnIsMutable {
                throw LilaCompileError.pointerError("'@lifetime(immortal)' on '\(callableName)' cannot return mutable local view '\(returnType.descriptionName)'"
                )
            }
            return
        }
        for src in lifetime {
            var sourceIsMutable = src.isMutable
            if src.paramName == "self" {
                guard isMethod else {
                    throw LilaCompileError.invalidAnnotation(
                        "'@lifetime(\(src.description))' is only valid on object or union methods, not '\(callableName)'"
                    )
                }
                if src.isCopy {
                    guard selfIsLocal else {
                        throw LilaCompileError.pointerError("'@lifetime(copy self)' on '\(callableName)' is only valid on a 'local' type"
                        )
                    }
                    sourceIsMutable = isMutating
                } else if src.isMutable && !isMutating {
                    throw LilaCompileError.pointerError("'@lifetime(mut self)' on '\(callableName)' requires a 'mutating fn'"
                    )
                }
            } else {
                guard let param = params.first(where: { $0.name == src.paramName }) else {
                    throw LilaCompileError.invalidAnnotation(
                        "'@lifetime(...)' on '\(callableName)' references unknown parameter '\(src.paramName)'"
                    )
                }
                if let pk = param.type.pointerKind, pk == .multiple(isMutable: true) {
                    throw LilaCompileError.pointerError("'@lifetime(...)' on '\(callableName)' cannot reference '\(pk.modifierDescription)' parameter '\(src.paramName)'"
                    )
                }
                let paramIsMutable: Bool = {
                    if param.isMutable { return true }
                    if let pk = param.type.pointerKind, pk.isMutable { return true }
                    return containsLocalMutPtr(param.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
                }()
                if src.isCopy {
                    let isLocalParam = containsLocalType(param.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
                    guard isLocalParam else {
                        throw LilaCompileError.pointerError("'@lifetime(copy \(src.paramName))' on '\(callableName)' requires '\(src.paramName)' to have a 'view' or 'mut' local borrow type"
                        )
                    }
                    sourceIsMutable = paramIsMutable
                } else if src.isMutable {
                    guard paramIsMutable else {
                        throw LilaCompileError.pointerError("'@lifetime(mut \(src.paramName))' on '\(callableName)' requires a mutable pointer or 'var' local view parameter"
                        )
                    }
                }
            }
            if returnIsMutable && !sourceIsMutable {
                let errMsg = src.isCopy
                    ? "'@lifetime(copy \(src.paramName))' on '\(callableName)' requires '\(src.paramName)' to be a mutable local type when returning a mutable local view"
                    : "'@lifetime(\(src.paramName))' on '\(callableName)' must be '@lifetime(mut \(src.paramName))' when returning a mutable local view"
                throw LilaCompileError.pointerError(errMsg)
            }
        }
    }

    static func validateAndResolveObjectMemberEffects(
        annotations: LilaAnnotations,
        objectName: String,
        memberName: String,
        objectDefault: LilaEffectSet,
        objectIsPure: Bool,
        isMutating: Bool = false,
        allowLifetime: Bool = false
    ) throws -> (effects: LilaEffectSet, isPure: Bool) {
        try validateAnnotations(
            annotations,
            context: "\(objectName).\(memberName)",
            isMutating: isMutating || (objectIsPure && isMutating),
            allowLifetime: allowLifetime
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

    static func requireEffects(
        _ required: LilaEffectSet,
        operation: String,
        enforceGlobalBorrowLocks: Bool = true,
        ctx: CheckContext
    ) throws {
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
        if enforceGlobalBorrowLocks {
            try checkMutableGlobalLocksForCall(calleeEffects: required, ctx: ctx)
        }
    }

    static func requirePureCall(calleeIsPure: Bool, operation: String, ctx: inout CheckContext) throws {
        if ctx.currentIsPure && !calleeIsPure {
            throw LilaCompileError.pureViolation(reason: "pure function cannot call non-pure \(operation)")
        }
        if !calleeIsPure {
            ctx.closureInferredImpure = true
        }
    }

    static func noteCapturedPointerMutation(name: String, ctx: inout CheckContext) throws {
        if ctx.closureCapturedVarNames.contains(name) {
            if ctx.currentIsPure {
                throw LilaCompileError.pureViolation(reason: "pure closure cannot mutate captured '\(name)'")
            }
            ctx.closureInferredImpure = true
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
                    enforceGlobalBorrowLocks: false,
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
        if isWrite && ctx.currentIsPure && ctx.closureCapturedVarNames.contains(name) {
            throw LilaCompileError.pureViolation(reason: "pure closure cannot mutate captured '\(name)'")
        }
    }

    // MARK: Multi-Pass Scope Resolution

    static func checkWhereCaptureAllowed(name: String, depth: Int, ctx: CheckContext) throws {
        if let guardInfo = ctx.whereCaptureGuard,
           depth > 0,
           depth < guardInfo.minAllowedScopeDepth,
           comptimeParamType(name, ctx: ctx) == nil {
            throw LilaCompileError.cannotCaptureLocalVariable(
                name: name,
                whereContext: guardInfo.enclosingDisplayName
            )
        }
    }

    // MARK: Definite-Return Analysis

    static func definitelyReturns(_ stmts: [LilaStmt]) -> Bool {
        stmts.contains { stmtDefinitelyReturns($0) }
    }

    static func stmtDefinitelyReturns(_ stmt: LilaStmt) -> Bool {
        switch stmt {
        case .returnStmt:
            return true
        case .ifElse(_, let thenBranch, let elseBranch):
            guard let elseBranch else { return false }
            return definitelyReturns(thenBranch) && definitelyReturns(elseBranch)
        case .matchStmt(_, let arms):
            return !arms.isEmpty && arms.allSatisfy { definitelyReturns($0.body) }
        case .whileLoop(let cond, let body):
            return cond == .boolean(true) && !containsTopLevelLoopBreak(body)
        case .comptimeBlock(let body):
            return definitelyReturns(body)
        case .stmtWithWhere(let inner, _):
            return stmtDefinitelyReturns(inner)
        case .expr(let expr):
            return exprDefinitelyDiverges(expr)
        default:
            return false
        }
    }

    static func exprDefinitelyDiverges(_ expr: LilaExpr) -> Bool {
        switch expr {
        case .compileError:
            return true
        case .intrinsicCall(let name, _, _) where name == "__trap":
            return true
        case .call(let name, _) where name == LilaStdlibNames.assertPanic:
            return true
        case .matchExpr(_, let arms):
            return !arms.isEmpty && arms.allSatisfy { arm in
                definitelyReturns(arm.statements) || (arm.valueExpr.map { exprDefinitelyDiverges($0) } ?? false)
            }
        default:
            return false
        }
    }

    private static func containsTopLevelLoopBreak(_ stmts: [LilaStmt]) -> Bool {
        for stmt in stmts {
            switch stmt {
            case .breakStmt:
                return true
            case .ifElse(_, let thenB, let elseB):
                if containsTopLevelLoopBreak(thenB) { return true }
                if let elseB, containsTopLevelLoopBreak(elseB) { return true }
            case .matchStmt(_, let arms):
                if arms.contains(where: { containsTopLevelLoopBreak($0.body) }) { return true }
            case .comptimeBlock(let body):
                if containsTopLevelLoopBreak(body) { return true }
            case .stmtWithWhere(let inner, _):
                if containsTopLevelLoopBreak([inner]) { return true }
            default:
                // Do not descend into nested loops or nested declarations.
                break
            }
        }
        return false
    }

    static func enforceDefiniteReturn(
        body: [LilaStmt],
        returnType: LilaType,
        callableName: String
    ) throws {
        guard returnType != .void else { return }
        if !definitelyReturns(body) {
            throw LilaCompileError.missingReturn(
                function: callableName,
                expectedReturnType: returnType.descriptionName
            )
        }
    }

    static func checkStatementList(
        _ statements: [LilaStmt],
        isTopLevelProgram: Bool = false,
        isInteractiveRoot: Bool = false,
        ctx: inout CheckContext
    ) throws -> [LilaStmt] {
        if !isTopLevelProgram && !isInteractiveRoot {
            let hasDecls = statements.contains { stmt in
                switch stmt {
                case .typespecDecl, .structDecl, .unionDecl, .objectDecl, .funcDecl,
                     .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl:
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
                if !ctx.emittedStatementWhereStmts.isEmpty {
                    loweredStatements.append(contentsOf: ctx.emittedStatementWhereStmts)
                    ctx.emittedStatementWhereStmts.removeAll(keepingCapacity: true)
                }
                loweredStatements.append(lowered)
            } else {
                if let pendingMonos = ctx.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx), !pendingMonos.isEmpty {
                    loweredStatements.append(contentsOf: pendingMonos)
                }
                if !ctx.emittedStatementWhereStmts.isEmpty {
                    loweredStatements.append(contentsOf: ctx.emittedStatementWhereStmts)
                    ctx.emittedStatementWhereStmts.removeAll(keepingCapacity: true)
                }
            }
        }
        let remainingMonos = ctx.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx) ?? []
        return loweredStatements + remainingMonos
    }

    static func checkStatementListWithDeclarations(
        _ statements: [LilaStmt],
        isTopLevelProgram: Bool,
        isInteractiveRoot: Bool,
        afterPass3_7: ((inout [LilaStmt], inout CheckContext) throws -> Void)? = nil,
        stopAfterSignatures: Bool = false,
        ctx: inout CheckContext
    ) throws -> [LilaStmt] {
        var mutableStatements = statements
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
            case .typespecDecl(_, let name, let isSealed, let typeParams, let permittedTypes, let body):
                try registerSymbol(name)
                raw.typespecs[name] = RawTypespecDecl(
                    name: name,
                    isSealed: isSealed,
                    typeParams: typeParams,
                    permittedTypes: permittedTypes,
                    body: body
                )
                raw.typespecOrder.append(name)

            case .structDecl(_, let isLocal, let name, let typeParams, let conformances, let fields, let deinitBody):
                try registerSymbol(name)
                raw.structs[name] = RawStructDecl(
                    isLocal: isLocal,
                    typeParams: typeParams,
                    conformances: conformances,
                    fields: fields,
                    deinitBody: deinitBody
                )
                raw.structOrder.append(name)

            case .unionDecl(_, let annotations, let name, let typeParams, let conformances, let variants, let assocTypes, let methods, let operators):
                try registerSymbol(name)
                raw.unions[name] = RawUnionDecl(
                    annotations: annotations,
                    typeParams: typeParams,
                    conformances: conformances,
                    variants: variants,
                    associatedTypes: assocTypes,
                    methods: methods,
                    operators: operators
                )
                raw.unionOrder.append(name)

            case .objectDecl(_, let annotations, let isSynchronized, let isIsolated, let isLocal, let name, let typeParams, let conformances, let assocTypes, let fields, let initializer, let deinitDecl, let methods, let operators, let whereDecls):
                try registerSymbol(name)
                raw.objects[name] = RawObjectDecl(
                    annotations: annotations,
                    isLocal: isLocal,
                    isSynchronized: isSynchronized,
                    isIsolated: isIsolated,
                    typeParams: typeParams,
                    conformances: conformances,
                    associatedTypes: assocTypes,
                    fields: fields,
                    initializer: initializer,
                    deinitDecl: deinitDecl,
                    methods: methods,
                    operators: operators,
                    whereDecls: whereDecls
                )
                raw.objectOrder.append(name)

            case .funcDecl(_, let annotations, let isComptime, let name, let typeParams, let params, let returnType, let body, let whereDecls):
                try registerSymbol(name)
                raw.funcs[name] = RawFuncDecl(
                    annotations: annotations,
                    isComptime: isComptime,
                    typeParams: typeParams,
                    params: params,
                    returnType: returnType,
                    body: body,
                    whereDecls: whereDecls
                )
                raw.funcOrder.append(name)

            case .newtypeDecl(_, let name, let underlyingType, let conformances):
                try registerSymbol(name)
                raw.newtypes[name] = RawNewtypeDecl(underlyingType: underlyingType, conformances: conformances)
                raw.newtypeOrder.append(name)

            case .aliasDecl(_, let name, let target):
                try registerSymbol(name)
                raw.aliases[name] = target
                raw.aliasOrder.append(name)

            case .aliasTypeDecl(_, let name, let targetType):
                try registerSymbol(name)
                raw.aliasTypes[name] = targetType
                raw.aliasTypeOrder.append(name)

            case .genericAliasDecl(_, let name, let typeParams, let targetType):
                try registerSymbol(name)
                raw.genericAliases[name] = (typeParams, targetType)
                raw.genericAliasOrder.append(name)

            case .letDecl(_, let name, _, _), .varDecl(let name, _, _):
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
        var pendingGenericFunctionAliases: [String: PendingGenericFunctionAlias] = [:]
        var visiting: [(name: String, kind: VisitingKind)] = []

        func resolveTypeInRaw(
            _ type: LilaType,
            typeParamNames: Set<String> = [],
            assocNames: Set<String> = [],
            allowSelf: Bool = false,
            allowUnappliedGeneric: Bool = false
        ) throws -> LilaType {
            switch type {
            case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .float32, .float64, .string, .bool, .void:
                return type

            case .selfType:
                guard allowSelf else {
                    throw LilaCompileError.selfTypeOutsideTypeContext
                }
                return .selfType

            case .buffer(let elem):
                guard ctx.isInsideStdlib else {
                    throw LilaCompileError.intrinsicRestrictedToStdlib("__Buffer")
                }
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

            case .localComposite(let inner):
                let resolvedInner = try resolveTypeInRaw(
                    inner,
                    typeParamNames: typeParamNames,
                    assocNames: assocNames,
                    allowSelf: allowSelf,
                    allowUnappliedGeneric: allowUnappliedGeneric
                )
                switch resolvedInner {
                case .selfType:
                    return .localComposite(.selfType)
                case .custom(let targetName):
                    let isLocal = raw.objects[targetName]?.isLocal == true
                        || raw.structs[targetName]?.isLocal == true
                        || ctx.env.lookupObject(targetName)?.isLocal == true
                        || ctx.env.lookupStruct(targetName)?.isLocal == true
                        || ctx.env.instantiatedObjects[targetName]?.isLocal == true
                        || ctx.env.instantiatedStructs[targetName]?.isLocal == true
                    guard isLocal else {
                        throw LilaCompileError.pointerError("'local' modifier requires a 'local object' or 'local struct' type, found '\(resolvedInner.descriptionName)'"
                        )
                    }
                    return resolvedInner
                case .generic(let baseName, _):
                    let mangled = mangleType(resolvedInner)
                    let isLocal = raw.objects[baseName]?.isLocal == true
                        || raw.structs[baseName]?.isLocal == true
                        || ctx.env.lookupObject(baseName)?.isLocal == true
                        || ctx.env.lookupStruct(baseName)?.isLocal == true
                        || ctx.env.instantiatedObjects[mangled]?.isLocal == true
                        || ctx.env.instantiatedStructs[mangled]?.isLocal == true
                    guard isLocal else {
                        throw LilaCompileError.pointerError("'local' modifier requires a 'local object' or 'local struct' type, found '\(resolvedInner.descriptionName)'"
                        )
                    }
                    return resolvedInner
                default:
                    throw LilaCompileError.pointerError("'local' modifier requires a 'local object' or 'local struct' type, found '\(resolvedInner.descriptionName)'"
                    )
                }

            case .custom(let targetName):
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
                case .localRawFunction, .existingFunction, .pendingGenericFunctionAlias, .existingGenericFunctionAlias:
                    throw LilaCompileError.undefinedType(targetName)
                }

            case .constant:
                return type

            case .generic(let baseName, let args):
                let resolvedArgs = try args.map {
                    try resolveGenericArgInRaw($0, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: allowSelf)
                }
                if baseName == "__Buffer" {
                    guard ctx.isInsideStdlib else {
                        throw LilaCompileError.intrinsicRestrictedToStdlib("__Buffer")
                    }
                    guard resolvedArgs.count == 1 else {
                        throw LilaCompileError.genericArgumentCountMismatch(name: "__Buffer", expected: 1, actual: resolvedArgs.count)
                    }
                    if resolvedArgs[0] == .void {
                        throw LilaCompileError.voidVariable("__Buffer element")
                    }
                    return .buffer(resolvedArgs[0])
                }
                if raw.genericAliases[baseName] != nil {
                    guard let ga = try resolveRawGenericAlias(baseName) else {
                        throw LilaCompileError.undefinedType(baseName)
                    }
                    return try LilaTypeEnv.expandGenericAlias(ga, args: resolvedArgs)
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
                case .localRawFunction, .existingFunction, .pendingGenericFunctionAlias, .existingGenericFunctionAlias:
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

            case .invocation(let returnType, let effects, let isPure):
                return .invocation(
                    returnType: try resolveTypeInRaw(returnType, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: allowSelf),
                    effects: effects,
                    isPure: isPure
                )

            case .threadHandle(let returnType):
                return .threadHandle(
                    returnType: try resolveTypeInRaw(returnType, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: allowSelf)
                )

            case .reflectDescriptor, .inferred:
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
                case .pendingGenericFunctionAlias(let gfaName):
                    guard pendingGenericFunctionAliases[gfaName]?.aliasTypeParams.isEmpty == true else {
                        throw LilaCompileError.invalidComptimeArgument(param: n, expected: "a non-generic function", actual: "generic function '\(n)'")
                    }
                    return .constant(.function(gfaName))
                case .existingGenericFunctionAlias(let gfa):
                    guard gfa.aliasTypeParams.isEmpty else {
                        throw LilaCompileError.invalidComptimeArgument(param: n, expected: "a non-generic function", actual: "generic function '\(n)'")
                    }
                    return .constant(.function(n))
                default:
                    break
                }
            }
            return try resolveTypeInRaw(arg, typeParamNames: typeParamNames, assocNames: assocNames, allowSelf: allowSelf)
        }

        func resolveParameterizedOrSpecializedAlias(
            name: String,
            rawTypeParams: [LilaTypeParam],
            rawTarget: LilaType
        ) throws -> PendingGenericFunctionAlias? {
            let params = try resolveTypeParamsInRaw(rawTypeParams)
            let paramNames = Set(params.map(\.name))
            if case .generic(let baseName, let rawArgs) = rawTarget,
               !paramNames.contains(baseName),
               !ctx.activeTypeParams.keys.contains(baseName),
               baseName != "__Buffer" {
                if let hit = visiting.first(where: { $0.name == baseName }), hit.kind == .typespec {
                    throw LilaCompileError.typespecUsedAsConcreteType(baseName)
                }
                let sym = try resolveSymbolName(baseName, originatingAlias: nil, allowUnappliedGeneric: true)
                switch sym {
                case .localRawFunction(let fname):
                    let resolvedArgs = try rawArgs.map {
                        try resolveGenericArgInRaw($0, typeParamNames: paramNames, assocNames: [], allowSelf: false)
                    }
                    let rawFn = raw.funcs[fname]!
                    guard resolvedArgs.count == rawFn.typeParams.count else {
                        throw LilaCompileError.genericArgumentCountMismatch(name: fname, expected: rawFn.typeParams.count, actual: resolvedArgs.count)
                    }
                    return PendingGenericFunctionAlias(name: name, aliasTypeParams: params, target: .localRaw(name: fname), targetTypeArgs: resolvedArgs)

                case .existingFunction(let sig):
                    let resolvedArgs = try rawArgs.map {
                        try resolveGenericArgInRaw($0, typeParamNames: paramNames, assocNames: [], allowSelf: false)
                    }
                    guard resolvedArgs.count == sig.typeParams.count else {
                        throw LilaCompileError.genericArgumentCountMismatch(name: sig.canonicalName, expected: sig.typeParams.count, actual: resolvedArgs.count)
                    }
                    return PendingGenericFunctionAlias(name: name, aliasTypeParams: params, target: .existing(sig), targetTypeArgs: resolvedArgs)

                case .pendingGenericFunctionAlias(let innerName):
                    let resolvedArgs = try rawArgs.map {
                        try resolveGenericArgInRaw($0, typeParamNames: paramNames, assocNames: [], allowSelf: false)
                    }
                    let inner = pendingGenericFunctionAliases[innerName]!
                    guard resolvedArgs.count == inner.aliasTypeParams.count else {
                        throw LilaCompileError.genericArgumentCountMismatch(name: innerName, expected: inner.aliasTypeParams.count, actual: resolvedArgs.count)
                    }
                    let innerMap = Dictionary(uniqueKeysWithValues: zip(inner.aliasTypeParams.map(\.name), resolvedArgs))
                    let combinedArgs = try inner.targetTypeArgs.map {
                        try substituteType($0, map: innerMap, selfType: nil, ctx: ctx)
                    }
                    return PendingGenericFunctionAlias(name: name, aliasTypeParams: params, target: inner.target, targetTypeArgs: combinedArgs)

                case .existingGenericFunctionAlias(let gfa):
                    let resolvedArgs = try rawArgs.map {
                        try resolveGenericArgInRaw($0, typeParamNames: paramNames, assocNames: [], allowSelf: false)
                    }
                    guard resolvedArgs.count == gfa.aliasTypeParams.count else {
                        throw LilaCompileError.genericArgumentCountMismatch(name: gfa.canonicalName, expected: gfa.aliasTypeParams.count, actual: resolvedArgs.count)
                    }
                    let innerMap = Dictionary(uniqueKeysWithValues: zip(gfa.aliasTypeParams.map(\.name), resolvedArgs))
                    let combinedArgs = try gfa.targetTypeArgs.map {
                        try substituteType($0, map: innerMap, selfType: nil, ctx: ctx)
                    }
                    return PendingGenericFunctionAlias(name: name, aliasTypeParams: params, target: .existing(gfa.targetFunction), targetTypeArgs: combinedArgs)

                case .type, .typespec:
                    break
                }
            }
            return nil
        }

        @discardableResult
        func resolveRawGenericAlias(_ name: String) throws -> CheckedGenericAlias? {
            if let cached = resolvedGenericAliases[name] { return cached }
            if pendingGenericFunctionAliases[name] != nil { return nil }
            if visiting.contains(where: { $0.name == name }) {
                throw LilaCompileError.circularAlias(name)
            }
            let rawAlias = raw.genericAliases[name]!
            visiting.append((name, .alias))
            defer { visiting.removeLast() }
            if let pendingFnAlias = try resolveParameterizedOrSpecializedAlias(
                name: name,
                rawTypeParams: rawAlias.typeParams,
                rawTarget: rawAlias.target
            ) {
                pendingGenericFunctionAliases[name] = pendingFnAlias
                return nil
            }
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
            case .localRawFunction, .existingFunction, .pendingGenericFunctionAlias, .existingGenericFunctionAlias:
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
                        try validateAnnotations(annotations, context: "typespec method '\(name)'", isMutating: isMutating, allowLifetime: true)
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
                            return LilaParam(name: p.name, type: pt, isTake: p.isTake, isComptime: p.isComptime, isMutable: p.isMutable)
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
                if pendingGenericFunctionAliases[name] != nil {
                    return .pendingGenericFunctionAlias(name: name)
                }
                if allowUnappliedGeneric || originatingAlias != nil {
                    if try resolveRawGenericAlias(name) == nil {
                        return .pendingGenericFunctionAlias(name: name)
                    }
                }
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: ga.typeParams.count, actual: 0)
            }

            if let aliasTarget = raw.aliases[name] {
                if let cached = resolvedAliases[name] {
                    return cached
                }
                visiting.append((name, .alias))
                defer { visiting.removeLast() }
                let resolved = try resolveSymbolName(aliasTarget, originatingAlias: name, allowUnappliedGeneric: allowUnappliedGeneric)
                resolvedAliases[name] = resolved
                return resolved
            }

            if let rawAliasType = raw.aliasTypes[name] {
                if let cached = resolvedAliasTypes[name] {
                    return .type(cached)
                }
                if pendingGenericFunctionAliases[name] != nil {
                    return .pendingGenericFunctionAlias(name: name)
                }
                visiting.append((name, .alias))
                defer { visiting.removeLast() }
                if let pendingFnAlias = try resolveParameterizedOrSpecializedAlias(
                    name: name,
                    rawTypeParams: [],
                    rawTarget: rawAliasType
                ) {
                    pendingGenericFunctionAliases[name] = pendingFnAlias
                    return .pendingGenericFunctionAlias(name: name)
                }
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
                if let gfa = scope.genericFunctionAliases[name] {
                    return .existingGenericFunctionAlias(gfa)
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
            case .pendingGenericFunctionAlias(let targetName):
                if let pending = pendingGenericFunctionAliases[targetName] {
                    pendingGenericFunctionAliases[aliasName] = PendingGenericFunctionAlias(
                        name: aliasName,
                        aliasTypeParams: pending.aliasTypeParams,
                        target: pending.target,
                        targetTypeArgs: pending.targetTypeArgs
                    )
                }
            case .existingGenericFunctionAlias(let gfa):
                let canonicalAliasName = (ctx.env.currentDepth > 0 && ctx.whereCheckContext == nil)
                    ? ctx.env.freshCanonicalName(for: aliasName)
                    : aliasName
                ctx.env.scopes[scopeIdx].genericFunctionAliases[aliasName] = CheckedGenericFunctionAlias(
                    name: aliasName,
                    canonicalName: canonicalAliasName,
                    aliasTypeParams: gfa.aliasTypeParams,
                    targetFunction: gfa.targetFunction,
                    targetTypeArgs: gfa.targetTypeArgs
                )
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
                if ctx.env.stdlibCanonicalNames.contains(structName) {
                    ctx.isInsideStdlib = true
                }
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
                isLocal: rawStruct.isLocal,
                name: structName,
                typeParams: resolvedTypeParams,
                conformances: resolvedConformances,
                fields: resolvedFields,
                deinitBody: rawStruct.deinitBody,
                definingScopeDepth: scopeIdx
            )
        }

        // Pass 3.1b: Resolve union headers (associated types -> variants -> methods -> operators -> conformances).
        for unionName in raw.unionOrder {
            let rawUnion = raw.unions[unionName]!
            try validateAnnotations(rawUnion.annotations, context: "union '\(unionName)'")
            let unionDefault = rawUnion.annotations.effectiveEffects(default: .none)
            let resolvedTypeParams = try resolveTypeParamsInRaw(rawUnion.typeParams)
            let savedState = ctx.saveState()
            defer { ctx.restoreState(savedState) }
            if ctx.env.stdlibCanonicalNames.contains(unionName) {
                ctx.isInsideStdlib = true
            }
            for tp in resolvedTypeParams { ctx.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
            let selfType: LilaType = resolvedTypeParams.isEmpty
                ? .custom(unionName)
                : .generic(name: unionName, args: resolvedTypeParams.map { .custom($0.name) })
            ctx.currentSelfType = selfType

            var assocMap: [String: LilaType] = [:]
            for binding in rawUnion.associatedTypes {
                if assocMap[binding.name] != nil {
                    throw LilaCompileError.duplicateMember(type: unionName, member: binding.name)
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

            var seenVariants = Set<String>()
            let resolvedVariants = try rawUnion.variants.map { variant in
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

            var seenMethods = Set<String>()
            var methodMap: [String: LilaObjectMethod] = [:]
            var resolvedRawMethods: [LilaObjectMethod] = []
            for method in rawUnion.methods {
                if seenVariants.contains(method.name) || seenMethods.contains(method.name) {
                    throw LilaCompileError.duplicateMember(type: unionName, member: method.name)
                }
                seenMethods.insert(method.name)
                if method.isMutating {
                    throw LilaCompileError.invalidOperatorDeclaration("mutating methods are not supported on union '\(unionName)'")
                }
                _ = try validateAndResolveObjectMemberEffects(
                    annotations: method.annotations,
                    objectName: unionName,
                    memberName: method.name,
                    objectDefault: unionDefault,
                    objectIsPure: rawUnion.annotations.isPure,
                    isMutating: false,
                    allowLifetime: true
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
                    try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "method '\(unionName).\(method.name)'")
                    return LilaParam(name: param.name, type: t, isTake: param.isTake, isMutable: param.isMutable)
                }
                let resolvedRet = try substituteType(
                    try resolveTypeWithActiveContext(method.returnType, allowSelf: true),
                    map: [:],
                    selfType: selfType,
                    ctx: ctx
                )
                try forbidComptimeOnlyTypeAtRuntime(resolvedRet, contextDesc: "method '\(unionName).\(method.name)'")
                let m = LilaObjectMethod(
                    annotations: method.annotations,
                    visibility: method.visibility,
                    isMutating: false,
                    name: method.name,
                    params: resolvedParams,
                    returnType: resolvedRet,
                    body: method.body,
                    whereDecls: method.whereDecls
                )
                methodMap[method.name] = m
                resolvedRawMethods.append(m)
            }

            var operatorMap: [OperatorKey: LilaOperatorDecl] = [:]
            var resolvedRawOperators: [LilaOperatorDecl] = []
            for opDecl in rawUnion.operators {
                let key = OperatorKey(op: opDecl.op, arity: opDecl.params.count)
                if operatorMap[key] != nil {
                    throw LilaCompileError.duplicateMember(type: unionName, member: "operator \(opDecl.op.rawValue)")
                }
                _ = try validateAndResolveObjectMemberEffects(
                    annotations: opDecl.annotations,
                    objectName: unionName,
                    memberName: "operator \(opDecl.op.rawValue)",
                    objectDefault: unionDefault,
                    objectIsPure: rawUnion.annotations.isPure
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
                    try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "operator '\(opDecl.op.rawValue)' on '\(unionName)'")
                    return LilaParam(name: param.name, type: t, isTake: param.isTake)
                }
                if !resolvedParams.contains(where: { $0.type == selfType }) {
                    throw LilaCompileError.invalidOperatorDeclaration(
                        "at least one parameter of operator '\(opDecl.op.rawValue)' on '\(unionName)' must have type 'Self'"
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
                try forbidComptimeOnlyTypeAtRuntime(resolvedRet, contextDesc: "operator '\(opDecl.op.rawValue)' on '\(unionName)'")
                let resolvedOp = LilaOperatorDecl(
                    annotations: opDecl.annotations,
                    visibility: opDecl.visibility,
                    op: opDecl.op,
                    params: resolvedParams,
                    returnType: resolvedRet,
                    body: opDecl.body,
                    whereDecls: opDecl.whereDecls
                )
                operatorMap[key] = resolvedOp
                resolvedRawOperators.append(resolvedOp)
            }

            let resolvedConformances = try resolveConformancesInRaw(rawUnion.conformances, allowSelf: true)
            let uCallGraphID = (scopeIdx > 0 && ctx.whereCheckContext == nil)
                ? ctx.env.freshCanonicalName(for: unionName)
                : unionName

            ctx.env.scopes[scopeIdx].unions[unionName] = CheckedUnionDef(
                annotations: rawUnion.annotations,
                name: unionName,
                callGraphID: uCallGraphID,
                typeParams: resolvedTypeParams,
                conformances: resolvedConformances,
                associatedTypes: assocMap,
                variants: resolvedVariants,
                methods: methodMap,
                operators: operatorMap,
                rawMethods: resolvedRawMethods,
                rawOperators: resolvedRawOperators,
                definingScopeDepth: scopeIdx
            )
        }

        // Pass 3.2: Resolve object headers (associated types -> fields -> init -> methods -> operators -> conformances).
        for objectName in raw.objectOrder {
            let rawObj = raw.objects[objectName]!
            try validateAnnotations(rawObj.annotations, context: "object '\(objectName)'")
            if rawObj.isSynchronized {
                if rawObj.annotations.isPure {
                    throw LilaCompileError.synchronizedObjectError(
                        "synchronized object '\(objectName)' must declare '@sideEffects(none)' and cannot be marked '@pure'"
                    )
                }
                guard let se = rawObj.annotations.sideEffects else {
                    throw LilaCompileError.synchronizedObjectError(
                        "synchronized object '\(objectName)' requires explicit '@sideEffects(none)' annotation"
                    )
                }
                guard se == .none else {
                    throw LilaCompileError.synchronizedObjectError(
                        "synchronized object '\(objectName)' must declare '@sideEffects(none)', found '@sideEffects(\(se.description))'"
                    )
                }
                if rawObj.deinitDecl != nil {
                    throw LilaCompileError.synchronizedObjectError(
                        "synchronized object '\(objectName)' cannot declare 'deinit'"
                    )
                }
                if !rawObj.operators.isEmpty {
                    throw LilaCompileError.synchronizedObjectError(
                        "synchronized object '\(objectName)' cannot declare custom operators"
                    )
                }
            }
            let objDefault = rawObj.annotations.effectiveEffects(default: .none)
            let resolvedTypeParams = try resolveTypeParamsInRaw(rawObj.typeParams)
            let savedState = ctx.saveState()
            defer { ctx.restoreState(savedState) }
            if ctx.env.stdlibCanonicalNames.contains(objectName) {
                ctx.isInsideStdlib = true
            }
            var pushedObjWhereScope = false
            var objWhereScopeIdx = -1
            if !rawObj.whereDecls.isEmpty {
                ctx.env.pushScope()
                pushedObjWhereScope = true
                objWhereScopeIdx = ctx.env.scopes.count - 1
                ctx.whereCheckContext = WhereCheckContext(
                    enclosingDisplayName: objectName,
                    enclosingAllowedEffects: objDefault,
                    enclosingIsPure: rawObj.annotations.isPure
                )
                ctx.whereCaptureGuard = WhereCaptureGuard(
                    minAllowedScopeDepth: objWhereScopeIdx,
                    enclosingDisplayName: objectName
                )
                ctx.activeTypeParams = [:]
                _ = try checkStatementListWithDeclarations(
                    rawObj.whereDecls,
                    isTopLevelProgram: false,
                    isInteractiveRoot: false,
                    stopAfterSignatures: true,
                    ctx: &ctx
                )
                ctx.env.objectWhereScopes[objectName] = ctx.env.scopes[objWhereScopeIdx]
                ctx.whereCheckContext = nil
                ctx.whereCaptureGuard = nil
            }
            defer {
                if pushedObjWhereScope {
                    _ = ctx.emittedMonoDeclsByDepth.removeValue(forKey: objWhereScopeIdx)
                    ctx.popScope()
                }
            }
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
                if rawObj.isSynchronized && field.isMutable && field.visibility != .isolated {
                    throw LilaCompileError.synchronizedObjectError(
                        "mutable field '\(objectName).\(field.name)' in synchronized object must be 'isolated'"
                    )
                }
                if rawObj.isIsolated && field.visibility != .isolated {
                    throw LilaCompileError.isolationError(
                        "field '\(objectName).\(field.name)' in an 'isolated object' cannot be declared '\(field.visibility == .public ? "public" : "private")'; all fields share the object's isolation domain"
                    )
                }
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
                if rawObj.isSynchronized && initDef.annotations.isPure {
                    throw LilaCompileError.synchronizedObjectError(
                        "initializer of synchronized object '\(objectName)' cannot be marked '@pure'"
                    )
                }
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
                    return LilaParam(name: param.name, type: t, isTake: param.isTake)
                }
                resolvedInit = LilaObjectInit(
                    annotations: initDef.annotations,
                    visibility: initDef.visibility,
                    params: resolvedParams,
                    body: initDef.body,
                    whereDecls: initDef.whereDecls
                )
            } else {
                resolvedInit = nil
            }
            if let deinitDef = rawObj.deinitDecl {
                _ = try validateAndResolveObjectMemberEffects(
                    annotations: deinitDef.annotations,
                    objectName: objectName,
                    memberName: "deinit",
                    objectDefault: objDefault,
                    objectIsPure: rawObj.annotations.isPure
                )
            }

            var methodMap: [String: LilaObjectMethod] = [:]
            var resolvedRawMethods: [LilaObjectMethod] = []
            for method in rawObj.methods {
                if seenMembers.contains(method.name) {
                    throw LilaCompileError.duplicateMember(type: objectName, member: method.name)
                }
                seenMembers.insert(method.name)
                if rawObj.isSynchronized && method.annotations.isPure {
                    throw LilaCompileError.synchronizedObjectError(
                        "method '\(objectName).\(method.name)' of synchronized object cannot be marked '@pure'"
                    )
                }
                _ = try validateAndResolveObjectMemberEffects(
                    annotations: method.annotations,
                    objectName: objectName,
                    memberName: method.name,
                    objectDefault: objDefault,
                    objectIsPure: rawObj.annotations.isPure,
                    isMutating: method.isMutating,
                    allowLifetime: true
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
                    return LilaParam(name: param.name, type: t, isTake: param.isTake, isMutable: param.isMutable)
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
                    body: method.body,
                    whereDecls: method.whereDecls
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
                    return LilaParam(name: param.name, type: t, isTake: param.isTake)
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
                    body: opDecl.body,
                    whereDecls: opDecl.whereDecls
                )
                operatorMap[key] = resolvedOp
                resolvedRawOperators.append(resolvedOp)
            }

            let resolvedConformances = try resolveConformancesInRaw(rawObj.conformances, allowSelf: true)
            let objCallGraphID = (scopeIdx > 0 && ctx.whereCheckContext == nil)
                ? ctx.env.freshCanonicalName(for: objectName)
                : objectName

            ctx.env.scopes[scopeIdx].objects[objectName] = CheckedObjectDef(
                annotations: rawObj.annotations,
                isLocal: rawObj.isLocal,
                isSynchronized: rawObj.isSynchronized,
                isIsolated: rawObj.isIsolated,
                name: objectName,
                callGraphID: objCallGraphID,
                typeParams: resolvedTypeParams,
                conformances: resolvedConformances,
                associatedTypes: assocMap,
                fields: resolvedFields,
                initializer: resolvedInit,
                deinitDecl: rawObj.deinitDecl,
                methods: methodMap,
                operators: operatorMap,
                rawMethods: resolvedRawMethods,
                rawOperators: resolvedRawOperators,
                whereDecls: rawObj.whereDecls,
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
                if obj.isSynchronized { return }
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
                immediateUnderlying: nt.immediateUnderlying,
                baseRuntimeType: nt.baseRuntimeType,
                conformances: resolvedConformances
            )
        }

        // Pass 3.5: Validate generic type applications across typespecs/aliases/newtypes/structs/objects,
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
                if containsLocalType(nt.immediateUnderlying, env: ctx.env) {
                    throw LilaCompileError.pointerError("newtype '\(ntName)' cannot wrap local type '\(nt.immediateUnderlying.descriptionName)'"
                    )
                }
                try ensureTypeReady(nt.immediateUnderlying, ctx: &ctx)
            }
        }
        for structName in raw.structOrder {
            if let st = ctx.env.scopes[scopeIdx].structs[structName] {
                try ctx.withSavedState { ctx in
                    for tp in st.typeParams { ctx.activeTypeParams[tp.name] = tp.activeEntry }
                    for f in st.fields {
                        let pos: PointerTypePosition = st.isLocal
                            ? .localField(owner: structName, name: f.name)
                            : .field(owner: structName, name: f.name)
                        try validatePointerType(f.type, position: pos, isTake: false, ctx: ctx)
                        if let syncHit = containsSyncPtr(f.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                            throw LilaCompileError.pointerError(
                                "user-defined struct '\(structName)' cannot store '\(syncHit)' in field '\(f.name)'"
                            )
                        }
                        if st.deinitBody != nil {
                            try forbidIsolatedPtrEverywhere(f.type, contextDesc: "struct '\(structName)' with 'deinit'", ctx: ctx)
                        }
                        try ensureTypeReady(f.type, ctx: &ctx)
                    }
                }
            }
        }
        for unionName in raw.unionOrder {
            if let u = ctx.env.scopes[scopeIdx].unions[unionName] {
                try ctx.withSavedState { ctx in
                    for tp in u.typeParams { ctx.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
                    for (_, assocT) in u.associatedTypes { try ensureTypeReady(assocT, ctx: &ctx) }
                    for v in u.variants {
                        for f in v.fields {
                            try validatePointerType(f.type, position: .field(owner: "\(unionName).\(v.name)", name: f.name), isTake: false, ctx: ctx)
                            if !u.isBuiltIn,
                               let syncHit = containsSyncPtr(f.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                                throw LilaCompileError.pointerError(
                                    "user-defined union '\(unionName)' cannot store '\(syncHit)' in variant '\(v.name).\(f.name)'"
                                )
                            }
                            try ensureTypeReady(f.type, ctx: &ctx)
                        }
                    }
                    for m in u.rawMethods {
                        for p in m.params {
                            try validatePointerType(p.type, position: .param(callable: "\(unionName).\(m.name)", name: p.name), isTake: p.isTake, isMutable: p.isMutable, ctx: ctx)
                            try ensureTypeReady(p.type, ctx: &ctx)
                        }
                        try validateLifetimeAnnotation(
                            m.annotations,
                            params: m.params,
                            isMethod: true,
                            isMutating: m.isMutating,
                            returnType: m.returnType,
                            callableName: "\(unionName).\(m.name)",
                            ctx: ctx
                        )
                        let hasLifetime = effectiveLifetimeSources(
                            explicit: m.annotations.lifetime,
                            isMethod: true,
                            isMutatingMethod: m.isMutating,
                            returnType: m.returnType,
                            env: ctx.env,
                            activeTypeParams: ctx.activeTypeParams
                        ) != nil
                        try validatePointerType(
                            m.returnType,
                            position: hasLifetime ? .returnTypeWithLifetime(callable: "\(unionName).\(m.name)") : .returnType(callable: "\(unionName).\(m.name)"),
                            isTake: false,
                            ctx: ctx
                        )
                        try ensureTypeReady(m.returnType, ctx: &ctx)
                    }
                    for op in u.rawOperators {
                        for p in op.params {
                            try validatePointerType(p.type, position: .param(callable: "operator \(op.op.rawValue)", name: p.name), isTake: p.isTake, ctx: ctx)
                            try forbidIsolatedPtrEverywhere(p.type, contextDesc: "operator '\(op.op.rawValue)' on '\(unionName)'", ctx: ctx)
                            try ensureTypeReady(p.type, ctx: &ctx)
                        }
                        try validatePointerType(op.returnType, position: .returnType(callable: "operator \(op.op.rawValue)"), isTake: false, ctx: ctx)
                        try forbidIsolatedPtrEverywhere(op.returnType, contextDesc: "operator '\(op.op.rawValue)' on '\(unionName)'", ctx: ctx)
                        try ensureTypeReady(op.returnType, ctx: &ctx)
                    }
                }
            }
        }
        for objectName in raw.objectOrder {
            if let obj = ctx.env.scopes[scopeIdx].objects[objectName] {
                try ctx.withSavedState { ctx in
                    var pushedObjWhere = false
                    if let ws = ctx.env.objectWhereScopes[objectName] {
                        ctx.env.scopes.append(ws)
                        pushedObjWhere = true
                        let privateWhereTypes = Set(ws.structs.keys)
                            .union(ws.unions.keys)
                            .union(ws.objects.keys)
                            .union(ws.newtypes.keys)
                            .union(ws.typeAliases.keys)
                            .union(ws.genericAliases.keys)
                        if !privateWhereTypes.isEmpty {
                            func checkPublicSigType(_ t: LilaType, memberDesc: String) throws {
                                var v = Set<LilaType>()
                                if let hit = typeMentionsAny(t, names: privateWhereTypes, visited: &v) {
                                    throw LilaCompileError.pointerError(
                                        "public signature '\(memberDesc)' of object '\(objectName)' cannot expose private type '\(hit)' declared in 'where'"
                                    )
                                }
                            }
                            for f in obj.fields where f.visibility == .public {
                                try checkPublicSigType(f.type, memberDesc: "field \(f.name)")
                            }
                            if let initDef = obj.initializer, initDef.visibility == .public {
                                for p in initDef.params {
                                    try checkPublicSigType(p.type, memberDesc: "init(\(p.name))")
                                }
                            }
                            for m in obj.rawMethods where m.visibility == .public {
                                for p in m.params {
                                    try checkPublicSigType(p.type, memberDesc: "fn \(m.name)(\(p.name))")
                                }
                                try checkPublicSigType(m.returnType, memberDesc: "fn \(m.name) return type")
                            }
                            for op in obj.rawOperators where op.visibility == .public {
                                for p in op.params {
                                    try checkPublicSigType(p.type, memberDesc: "operator \(op.op.rawValue)(\(p.name))")
                                }
                                try checkPublicSigType(op.returnType, memberDesc: "operator \(op.op.rawValue) return type")
                            }
                        }
                    }
                    defer {
                        if pushedObjWhere {
                            ctx.popScope()
                        }
                    }
                    for tp in obj.typeParams { ctx.activeTypeParams[tp.name] = tp.activeEntry }
                    for (_, assocT) in obj.associatedTypes { try ensureTypeReady(assocT, ctx: &ctx) }
                    for f in obj.fields {
                        let pos: PointerTypePosition = obj.isLocal
                            ? .localField(owner: objectName, name: f.name)
                            : .field(owner: objectName, name: f.name)
                        try validatePointerType(f.type, position: pos, isTake: false, ctx: ctx)
                        if ![LilaStdlibNames.array, LilaStdlibNames.fixedArray].contains(objectName),
                           let syncHit = containsSyncPtr(f.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                            throw LilaCompileError.pointerError(
                                "user-defined object '\(objectName)' cannot store '\(syncHit)' in field '\(f.name)'"
                            )
                        }
                        if !obj.isIsolated {
                            try forbidIsolatedPtrEverywhere(f.type, contextDesc: "non-isolated object field '\(objectName).\(f.name)'", ctx: ctx)
                        }
                        if f.visibility == .isolated {
                            try validateIsolatedFieldType(f.type, objectName: objectName, fieldName: f.name, ctx: ctx)
                        }
                        try ensureTypeReady(f.type, ctx: &ctx)
                    }
                    if obj.isSynchronized {
                        try validateSynchronizedObjectFields(objectName: objectName, fields: obj.fields, ctx: ctx)
                    }
                    if let initDef = obj.initializer {
                        for p in initDef.params {
                            try validatePointerType(p.type, position: .param(callable: "\(objectName).init", name: p.name), isTake: p.isTake, ctx: ctx)
                            try forbidIsolatedPtrEverywhere(p.type, contextDesc: "initializer '\(objectName).init'", ctx: ctx)
                            try ensureTypeReady(p.type, ctx: &ctx)
                        }
                    }
                    for m in obj.rawMethods {
                        for p in m.params {
                            try validatePointerType(p.type, position: .param(callable: "\(objectName).\(m.name)", name: p.name), isTake: p.isTake, isMutable: p.isMutable, ctx: ctx)
                            if !obj.isIsolated || m.visibility == .public {
                                try forbidIsolatedPtrEverywhere(p.type, contextDesc: "method '\(objectName).\(m.name)'", ctx: ctx)
                            }
                            try ensureTypeReady(p.type, ctx: &ctx)
                        }
                        try validateLifetimeAnnotation(
                            m.annotations,
                            params: m.params,
                            isMethod: true,
                            isMutating: m.isMutating,
                            selfIsLocal: obj.isLocal,
                            returnType: m.returnType,
                            callableName: "\(objectName).\(m.name)",
                            ctx: ctx
                        )
                        let hasLifetime = effectiveLifetimeSources(
                            explicit: m.annotations.lifetime,
                            isMethod: true,
                            isMutatingMethod: m.isMutating,
                            returnType: m.returnType,
                            env: ctx.env,
                            activeTypeParams: ctx.activeTypeParams
                        ) != nil
                        try validatePointerType(
                            m.returnType,
                            position: hasLifetime ? .returnTypeWithLifetime(callable: "\(objectName).\(m.name)") : .returnType(callable: "\(objectName).\(m.name)"),
                            isTake: false,
                            ctx: ctx
                        )
                        if !obj.isIsolated || m.visibility == .public {
                            try forbidIsolatedPtrEverywhere(m.returnType, contextDesc: "method '\(objectName).\(m.name)'", ctx: ctx)
                        }
                        try ensureTypeReady(m.returnType, ctx: &ctx)
                    }
                    for op in obj.rawOperators {
                        for p in op.params {
                            try validatePointerType(p.type, position: .param(callable: "operator \(op.op.rawValue)", name: p.name), isTake: p.isTake, ctx: ctx)
                            try forbidIsolatedPtrEverywhere(p.type, contextDesc: "operator '\(op.op.rawValue)' on '\(objectName)'", ctx: ctx)
                            try ensureTypeReady(p.type, ctx: &ctx)
                        }
                        try validatePointerType(op.returnType, position: .returnType(callable: "operator \(op.op.rawValue)"), isTake: false, ctx: ctx)
                        try forbidIsolatedPtrEverywhere(op.returnType, contextDesc: "operator '\(op.op.rawValue)' on '\(objectName)'", ctx: ctx)
                        try ensureTypeReady(op.returnType, ctx: &ctx)
                    }
                }
            }
        }
        // Verify all declared conformances & uniqueness rules
        try verifyAllConformances(
            newtypeNames: raw.newtypeOrder,
            structNames: raw.structOrder,
            unionNames: raw.unionOrder,
            objectNames: raw.objectOrder,
            scopeIdx: scopeIdx,
            ctx: &ctx
        )

        // Pass 3.6: Resolve function signatures.
        for funcName in raw.funcOrder {
            let rawFn = raw.funcs[funcName]!
            try validateAnnotations(rawFn.annotations, context: "fn '\(funcName)'", isComptime: rawFn.isComptime, allowLifetime: true)
            var effectiveAnnotations = rawFn.annotations
            if let wCtx = ctx.whereCheckContext {
                if rawFn.isComptime {
                    // comptime functions remain effect-free
                } else if rawFn.annotations.isPure {
                    // @pure restricts any enclosing bound
                } else if let declared = rawFn.annotations.sideEffects {
                    if !declared.isSubset(of: wCtx.enclosingAllowedEffects) || (wCtx.enclosingIsPure && !declared.isEmpty) {
                        throw LilaCompileError.whereExceedsEnclosingEffects(
                            funcName: funcName,
                            enclosing: wCtx.enclosingDisplayName,
                            declared: declared.description,
                            allowed: wCtx.enclosingIsPure ? "none (@pure)" : wCtx.enclosingAllowedEffects.description
                        )
                    }
                } else {
                    effectiveAnnotations = LilaAnnotations(
                        sideEffects: wCtx.enclosingAllowedEffects,
                        isPure: wCtx.enclosingIsPure,
                        lifetime: rawFn.annotations.lifetime,
                        rawNames: rawFn.annotations.rawNames
                    )
                }
            }
            let resolvedTypeParams = try resolveTypeParamsInRaw(rawFn.typeParams)
            let allowInferredHere = (ctx.whereCheckContext != nil && resolvedTypeParams.isEmpty)
            let allowWhereSelf = (ctx.whereCheckContext != nil && ctx.currentSelfType != nil)
            let (resolvedParams, resolvedRet) = try {
                let savedState = ctx.saveState()
                defer { ctx.restoreState(savedState) }
                if ctx.env.stdlibCanonicalNames.contains(funcName) {
                    ctx.isInsideStdlib = true
                }
                for tp in resolvedTypeParams { ctx.activeTypeParams[tp.name] = tp.activeEntry }

                var seenParams = Set(resolvedTypeParams.filter(\.isComptime).map(\.name))
                let params = try rawFn.params.map { param in
                    if seenParams.contains(param.name) {
                        throw LilaCompileError.duplicateParameter(param.name)
                    }
                    seenParams.insert(param.name)
                    if param.type == .inferred && allowInferredHere {
                        return LilaParam(name: param.name, type: .inferred, isTake: param.isTake, isComptime: param.isComptime, isMutable: param.isMutable)
                    }
                    let t = try resolveSelfTypeIfValid(
                        try resolveTypeWithActiveContext(param.type, allowSelf: allowWhereSelf),
                        ctx: ctx
                    )
                    if t == .void || ctx.env.eraseToRuntimeType(t) == .void {
                        throw LilaCompileError.voidVariable(param.name)
                    }
                    try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "function '\(funcName)'", allowComptimeOnly: rawFn.isComptime)
                    try validatePointerType(t, position: .param(callable: funcName, name: param.name), isTake: param.isTake, isComptime: param.isComptime, isMutable: param.isMutable, ctx: ctx)
                    if ctx.whereCheckContext == nil {
                        try forbidIsolatedPtrEverywhere(t, contextDesc: "function '\(funcName)'", ctx: ctx)
                    }
                    try ensureTypeReady(t, ctx: &ctx)
                    return LilaParam(name: param.name, type: t, isTake: param.isTake, isComptime: param.isComptime, isMutable: param.isMutable)
                }
                let ret: LilaType
                if rawFn.returnType == .inferred && allowInferredHere {
                    ret = .inferred
                } else {
                    let resolvedR = try resolveSelfTypeIfValid(
                        try resolveTypeWithActiveContext(rawFn.returnType, allowSelf: allowWhereSelf),
                        ctx: ctx
                    )
                    try forbidComptimeOnlyTypeAtRuntime(resolvedR, contextDesc: "function '\(funcName)'", allowComptimeOnly: rawFn.isComptime)
                    try validateLifetimeAnnotation(
                        effectiveAnnotations,
                        params: params,
                        isMethod: false,
                        isMutating: false,
                        returnType: resolvedR,
                        callableName: funcName,
                        ctx: ctx
                    )
                    let hasLifetime = effectiveLifetimeSources(
                        explicit: effectiveAnnotations.lifetime,
                        isMethod: false,
                        isMutatingMethod: false,
                        returnType: resolvedR,
                        env: ctx.env,
                        activeTypeParams: ctx.activeTypeParams
                    ) != nil
                    try validatePointerType(
                        resolvedR,
                        position: hasLifetime ? .returnTypeWithLifetime(callable: funcName) : .returnType(callable: funcName),
                        isTake: false,
                        ctx: ctx
                    )
                    if ctx.whereCheckContext == nil {
                        try forbidIsolatedPtrEverywhere(resolvedR, contextDesc: "function '\(funcName)'", ctx: ctx)
                    }
                    try ensureTypeReady(resolvedR, ctx: &ctx)
                    ret = resolvedR
                }
                return (params, ret)
            }()

            let canonicalName: String
            if ctx.env.currentDepth > 0 && ctx.env.hasFunctionInAnyOuterScope(funcName) && ctx.whereCheckContext == nil {
                canonicalName = ctx.env.freshCanonicalName(for: funcName)
            } else {
                canonicalName = funcName
            }
            let fnCallGraphID = (ctx.env.currentDepth > 0 && ctx.whereCheckContext == nil)
                ? ctx.env.freshCanonicalName(for: funcName)
                : canonicalName
            let needsSpecialization = !resolvedTypeParams.isEmpty || resolvedParams.contains(where: \.isComptime)
            ctx.env.scopes[scopeIdx].functions[funcName] = CheckedFunctionSig(
                annotations: effectiveAnnotations,
                isComptime: rawFn.isComptime,
                canonicalName: canonicalName,
                callGraphID: fnCallGraphID,
                typeParams: resolvedTypeParams,
                params: resolvedParams,
                returnType: resolvedRet,
                rawBody: needsSpecialization ? rawFn.body : nil,
                rawWhereDecls: needsSpecialization ? rawFn.whereDecls : nil,
                definingScopeDepth: scopeIdx
            )
        }

        // Pass 3.7: Resolve local function aliases and generic function aliases.
        for entry in pendingLocalFunctionAliases {
            guard let sig = ctx.env.scopes[scopeIdx].functions[entry.targetName] else {
                throw LilaCompileError.unresolvedAliasTarget(alias: entry.aliasName, target: entry.targetName)
            }
            ctx.env.scopes[scopeIdx].functionAliases[entry.aliasName] = sig
        }
        for gaName in raw.aliasTypeOrder + raw.genericAliasOrder + raw.aliasOrder {
            guard let pending = pendingGenericFunctionAliases[gaName] else { continue }
            let targetSig: CheckedFunctionSig
            switch pending.target {
            case .localRaw(let fname):
                guard let sig = ctx.env.scopes[scopeIdx].functions[fname] else {
                    throw LilaCompileError.unresolvedAliasTarget(alias: gaName, target: fname)
                }
                targetSig = sig
            case .existing(let sig):
                targetSig = sig
            }
            let canonicalAliasName = (ctx.env.currentDepth > 0 && ctx.whereCheckContext == nil)
                ? ctx.env.freshCanonicalName(for: gaName)
                : gaName
            ctx.env.scopes[scopeIdx].genericFunctionAliases[gaName] = CheckedGenericFunctionAlias(
                name: gaName,
                canonicalName: canonicalAliasName,
                aliasTypeParams: pending.aliasTypeParams,
                targetFunction: targetSig,
                targetTypeArgs: pending.targetTypeArgs
            )
        }

        // Function constants are now resolvable; complete any instantiation postponed above.
        ctx.deferFunctionConstants = savedDeferFunctionConstants

        func resolveComptimeAliasArg(
            _ type: LilaType,
            visiting: inout Set<String>,
            ctx: inout CheckContext
        ) throws -> LilaType {
            switch type {
            case .constant(.function(let fnName)):
                if let inner = ctx.env.lookupGenericFunctionAlias(fnName) {
                    guard !visiting.contains(fnName) else {
                        throw LilaCompileError.circularAlias(fnName)
                    }
                    guard inner.aliasTypeParams.isEmpty else {
                        throw LilaCompileError.invalidComptimeArgument(
                            param: fnName,
                            expected: "a non-generic function",
                            actual: "generic function '\(fnName)'"
                        )
                    }
                    visiting.insert(fnName)
                    let resolvedInnerArgs = try inner.targetTypeArgs.map {
                        try resolveComptimeAliasArg($0, visiting: &visiting, ctx: &ctx)
                    }
                    let (monoName, _) = try specializeFunctionValue(
                        sig: inner.targetFunction,
                        typeArgs: resolvedInnerArgs,
                        callName: fnName,
                        ctx: &ctx
                    )
                    visiting.remove(fnName)
                    return .constant(.function(monoName))
                }
                return type
            case .generic(let base, let args):
                return .generic(name: base, args: try args.map {
                    try resolveComptimeAliasArg($0, visiting: &visiting, ctx: &ctx)
                })
            case .function(let params, let ret, let effects, let isPure):
                return .function(
                    params: try params.map { try resolveComptimeAliasArg($0, visiting: &visiting, ctx: &ctx) },
                    returnType: try resolveComptimeAliasArg(ret, visiting: &visiting, ctx: &ctx),
                    effects: effects,
                    isPure: isPure
                )
            default:
                return type
            }
        }

        for gaName in raw.aliasTypeOrder + raw.genericAliasOrder + raw.aliasOrder {
            guard var checkedAlias = ctx.env.scopes[scopeIdx].genericFunctionAliases[gaName] else { continue }
            var visiting: Set<String> = [gaName]
            let resolvedArgs = try checkedAlias.targetTypeArgs.map {
                try resolveComptimeAliasArg($0, visiting: &visiting, ctx: &ctx)
            }
            checkedAlias = CheckedGenericFunctionAlias(
                name: checkedAlias.name,
                canonicalName: checkedAlias.canonicalName,
                aliasTypeParams: checkedAlias.aliasTypeParams,
                targetFunction: checkedAlias.targetFunction,
                targetTypeArgs: resolvedArgs
            )
            ctx.env.scopes[scopeIdx].genericFunctionAliases[gaName] = checkedAlias
            try registerComptimeFunctions(in: resolvedArgs, ctx: &ctx)
            if checkedAlias.aliasTypeParams.isEmpty {
                let allowVoidParams = Set(checkedAlias.targetFunction.typeParams.filter {
                    typeParamAllowsVoid($0.name, in: checkedAlias.targetFunction)
                }.map(\.name))
                try verifyTypeArgsAgainstParams(
                    name: checkedAlias.targetFunction.canonicalName,
                    typeParams: checkedAlias.targetFunction.typeParams,
                    args: resolvedArgs,
                    selfType: nil,
                    allowVoidForParams: allowVoidParams,
                    ctx: ctx
                )
            }
        }
        if ctx.didDeferInstantiation {
            ctx.didDeferInstantiation = false
            for funcName in raw.funcOrder {
                guard let sig = ctx.env.scopes[scopeIdx].functions[funcName] else { continue }
                try ctx.withSavedState { ctx in
                    for tp in sig.typeParams { ctx.activeTypeParams[tp.name] = tp.activeEntry }
                    for p in sig.params where p.type != .inferred { try ensureTypeReady(p.type, ctx: &ctx) }
                    if sig.returnType != .inferred {
                        try ensureTypeReady(sig.returnType, ctx: &ctx)
                    }
                }
            }
            for structName in raw.structOrder {
                if let st = ctx.env.scopes[scopeIdx].structs[structName] {
                    try ctx.withSavedState { ctx in
                        for tp in st.typeParams { ctx.activeTypeParams[tp.name] = tp.activeEntry }
                        for f in st.fields { try ensureTypeReady(f.type, ctx: &ctx) }
                    }
                }
            }
            for unionName in raw.unionOrder {
                if let u = ctx.env.scopes[scopeIdx].unions[unionName] {
                    try ctx.withSavedState { ctx in
                        for tp in u.typeParams { ctx.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
                        for (_, assocT) in u.associatedTypes { try ensureTypeReady(assocT, ctx: &ctx) }
                        for v in u.variants {
                            for f in v.fields { try ensureTypeReady(f.type, ctx: &ctx) }
                        }
                        for m in u.rawMethods {
                            for p in m.params { try ensureTypeReady(p.type, ctx: &ctx) }
                            try ensureTypeReady(m.returnType, ctx: &ctx)
                        }
                        for op in u.rawOperators {
                            for p in op.params { try ensureTypeReady(p.type, ctx: &ctx) }
                            try ensureTypeReady(op.returnType, ctx: &ctx)
                        }
                    }
                }
            }
            for objectName in raw.objectOrder {
                if let obj = ctx.env.scopes[scopeIdx].objects[objectName] {
                    try ctx.withSavedState { ctx in
                        for tp in obj.typeParams { ctx.activeTypeParams[tp.name] = tp.activeEntry }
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
            for (_, aliasType) in resolvedAliasTypes {
                try ensureTypeReady(aliasType, ctx: &ctx)
            }
        }

        if let afterPass3_7 {
            try afterPass3_7(&mutableStatements, &ctx)
        }
        if stopAfterSignatures {
            return []
        }

        // Pass 4: Type-check and lower statements.
        if isTopLevelProgram {
            var loweredModuleConsts: [LilaStmt] = []
            var loweredEntryGlobals: [LilaStmt] = []
            let savedTopStrictness = ctx.currentStrictness
            for stmt in mutableStatements {
                switch stmt {
                case .letDecl(_, let name, _, _):
                    let isModuleConst: Bool
                    if let tree = ctx.env.moduleTree, let info = tree.declVisibilityMap[name] {
                        isModuleConst = (info.ownerModule != tree.entryModuleID)
                    } else {
                        isModuleConst = false
                    }
                    ctx.currentStrictness = ctx.declStrictness[name] ?? ctx.entryStrictness
                    if let lowered = try checkStatement(stmt, ctx: &ctx) {
                        if isModuleConst {
                            loweredModuleConsts.append(lowered)
                        } else {
                            loweredEntryGlobals.append(lowered)
                        }
                    }
                case .varDecl(let name, _, _):
                    ctx.currentStrictness = ctx.declStrictness[name] ?? ctx.entryStrictness
                    if let lowered = try checkStatement(stmt, ctx: &ctx) {
                        loweredEntryGlobals.append(lowered)
                    }
                default:
                    break
                }
            }
            ctx.currentStrictness = savedTopStrictness
            var loweredDecls: [LilaStmt] = []
            var loweredComptimeBlocks: [LilaStmt] = []
            for (stmtIdx, stmt) in mutableStatements.enumerated() {
                switch stmt {
                case .letDecl, .varDecl:
                    continue
                case .comptimeBlock:
                    let prevStrictness = ctx.currentStrictness
                    ctx.currentStrictness = ctx.topLevelComptimeStrictness[stmtIdx] ?? ctx.entryStrictness
                    defer { ctx.currentStrictness = prevStrictness }
                    if let lowered = try checkStatement(stmt, ctx: &ctx) {
                        loweredComptimeBlocks.append(lowered)
                    }
                default:
                    if let lowered = try checkStatement(stmt, ctx: &ctx) {
                        loweredDecls.append(lowered)
                    }
                }
            }
            let topMonos = ctx.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx) ?? []
            var monoTypesAndFuncs: [LilaStmt] = []
            var monoLets: [LilaStmt] = []
            var monoComptimes: [LilaStmt] = []
            for m in topMonos {
                switch m {
                case .letDecl: monoLets.append(m)
                case .comptimeBlock: monoComptimes.append(m)
                default: monoTypesAndFuncs.append(m)
                }
            }
            return loweredDecls + monoTypesAndFuncs + monoLets + loweredModuleConsts + monoComptimes + loweredComptimeBlocks + loweredEntryGlobals
        }

        var loweredStatements: [LilaStmt] = []
        for (stmtIdx, stmt) in mutableStatements.enumerated() {
            let prevStrictness = ctx.currentStrictness
            if isInteractiveRoot, case .comptimeBlock = stmt {
                ctx.currentStrictness = ctx.topLevelComptimeStrictness[stmtIdx] ?? ctx.entryStrictness
            }
            defer { ctx.currentStrictness = prevStrictness }
            if let lowered = try checkStatement(stmt, ctx: &ctx) {
                if !isInteractiveRoot, let pendingMonos = ctx.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx), !pendingMonos.isEmpty {
                    loweredStatements.append(contentsOf: pendingMonos)
                }
                if !ctx.emittedStatementWhereStmts.isEmpty {
                    loweredStatements.append(contentsOf: ctx.emittedStatementWhereStmts)
                    ctx.emittedStatementWhereStmts.removeAll(keepingCapacity: true)
                }
                loweredStatements.append(lowered)
            } else {
                if !isInteractiveRoot, let pendingMonos = ctx.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx), !pendingMonos.isEmpty {
                    loweredStatements.append(contentsOf: pendingMonos)
                }
                if !ctx.emittedStatementWhereStmts.isEmpty {
                    loweredStatements.append(contentsOf: ctx.emittedStatementWhereStmts)
                    ctx.emittedStatementWhereStmts.removeAll(keepingCapacity: true)
                }
            }
        }
        let remainingMonos = ctx.emittedMonoDeclsByDepth.removeValue(forKey: scopeIdx) ?? []
        if isInteractiveRoot {
            var monoTypesAndFuncs: [LilaStmt] = []
            var monoLets: [LilaStmt] = []
            var monoComptimes: [LilaStmt] = []
            for m in remainingMonos {
                switch m {
                case .letDecl: monoLets.append(m)
                case .comptimeBlock: monoComptimes.append(m)
                default: monoTypesAndFuncs.append(m)
                }
            }
            return monoTypesAndFuncs + monoLets + monoComptimes + loweredStatements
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

    // MARK: Invocation Static-Uniqueness Flow Helpers

    private typealias InvocationVarSnapshot = [VarKey: (origin: InvocationOrigin?, containsLocal: Bool)]

    private static func snapshotInvocationVarStates(in env: LilaTypeEnv) -> InvocationVarSnapshot {
        var snap: InvocationVarSnapshot = [:]
        for (depth, scope) in env.scopes.enumerated() {
            for (name, binding) in scope.variables where binding.invocationOrigin != nil || binding.containsLocalAccess {
                snap[VarKey(scopeDepth: depth, name: name)] = (binding.invocationOrigin, binding.containsLocalAccess)
            }
        }
        return snap
    }

    private static func restoreInvocationVarStates(_ snap: InvocationVarSnapshot, into env: inout LilaTypeEnv) {
        for (key, state) in snap where key.scopeDepth < env.scopes.count {
            if let existing = env.scopes[key.scopeDepth].variables[key.name] {
                env.scopes[key.scopeDepth].variables[key.name] = CheckedVarBinding(
                    type: existing.type,
                    isMutable: existing.isMutable,
                    localOrigin: existing.localOrigin,
                    isolationOrigin: existing.isolationOrigin,
                    invocationOrigin: state.origin,
                    containsLocalAccess: state.containsLocal,
                    isAbstractComptimeInvocation: existing.isAbstractComptimeInvocation
                )
            }
        }
    }

    private static func mergeInvocationVarStates(
        _ branchSnapshots: [InvocationVarSnapshot],
        into env: inout LilaTypeEnv
    ) {
        guard let first = branchSnapshots.first else { return }
        for (depth, scope) in env.scopes.enumerated() {
            for (name, existing) in scope.variables {
                let key = VarKey(scopeDepth: depth, name: name)
                let states = branchSnapshots.compactMap { $0[key] }
                guard !states.isEmpty else { continue }
                let mergedLocal = states.contains { $0.containsLocal }
                let firstOrigin = first[key]?.origin
                let allSame = states.count == branchSnapshots.count && states.allSatisfy { $0.origin == firstOrigin }
                let mergedOrigin: InvocationOrigin? = allSame
                    ? firstOrigin
                    : .unknown(reason: "variable '\(name)' may hold different invocations across branches")
                env.scopes[depth].variables[name] = CheckedVarBinding(
                    type: existing.type,
                    isMutable: existing.isMutable,
                    localOrigin: existing.localOrigin,
                    isolationOrigin: existing.isolationOrigin,
                    invocationOrigin: mergedOrigin,
                    containsLocalAccess: mergedLocal,
                    isAbstractComptimeInvocation: existing.isAbstractComptimeInvocation
                )
            }
        }
    }

    private static func degradeLoopInvocationStates(before: InvocationVarSnapshot, into env: inout LilaTypeEnv) {
        for (key, prevState) in before where key.scopeDepth < env.scopes.count {
            if let existing = env.scopes[key.scopeDepth].variables[key.name] {
                let originChanged = existing.invocationOrigin != prevState.origin
                let mergedOrigin = originChanged
                    ? .unknown(reason: "variable '\(key.name)' was reassigned in loop")
                    : prevState.origin
                env.scopes[key.scopeDepth].variables[key.name] = CheckedVarBinding(
                    type: existing.type,
                    isMutable: existing.isMutable,
                    localOrigin: existing.localOrigin,
                    isolationOrigin: existing.isolationOrigin,
                    invocationOrigin: mergedOrigin,
                    containsLocalAccess: prevState.containsLocal || existing.containsLocalAccess,
                    isAbstractComptimeInvocation: existing.isAbstractComptimeInvocation
                )
            }
        }
    }

    // MARK: Statement Checking & Lowering

    private static func isolatedFieldAccessError(
        target: LilaExpr,
        objName: String,
        fieldName: String,
        ctx: CheckContext
    ) -> LilaCompileError {
        if ctx.currentObjectType == objName {
            if ctx.selfMode == nil {
                if case .variable(let paramName) = target {
                    return .isolationError(
                        "'isolated' field '\(fieldName)' can only be accessed on 'self', not on parameter '\(paramName)'. Access it through a method or declare '\(fieldName)' as 'private'."
                    )
                }
                return .isolationError(
                    "'isolated' field '\(fieldName)' of '\(objName)' can only be accessed on 'self'. Access it through a method or declare '\(fieldName)' as 'private'."
                )
            }
            return .isolationError(
                "'isolated' field '\(fieldName)' of '\(objName)' can only be accessed on 'self', not on another instance. Access it through a method or declare '\(fieldName)' as 'private'."
            )
        }
        return .isolationError(
            "field '\(fieldName)' of object '\(objName)' is 'isolated' and can only be accessed on 'self' inside '\(objName)'"
        )
    }

    static func checkStatement(
        _ stmt: LilaStmt,
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        switch stmt {
        case .moduleHeader, .strictnessDirective, .documented:
            throw LilaCompileError.invalidTopLevelStatement("module header")
        case .moduleDecl(_, let path, _, _):
            throw LilaCompileError.moduleInsideFunction(path.joined(separator: "."))
        case .openDecl:
            throw LilaCompileError.invalidTopLevelStatement("open")

        case .letDecl(_, let name, let rawType, let valueExpr):
            if ctx.env.stdlibCanonicalNames.contains(name) {
                return try ctx.withSavedState { ctx in
                    ctx.isInsideStdlib = true
                    return try checkVarBinding(name: name, rawType: rawType, valueExpr: valueExpr, isMutable: false, ctx: &ctx)
                }
            }
            return try checkVarBinding(name: name, rawType: rawType, valueExpr: valueExpr, isMutable: false, ctx: &ctx)

        case .varDecl(let name, let rawType, let valueExpr):
            return try checkVarBinding(name: name, rawType: rawType, valueExpr: valueExpr, isMutable: true, ctx: &ctx)

        case .assignment(let name, let valueExpr):
            guard let (binding, depth) = ctx.env.lookupVariableWithDepth(name) else {
                throw LilaCompileError.undefinedVariable(name)
            }
            try checkWhereCaptureAllowed(name: name, depth: depth, ctx: ctx)
            if ctx.isInStructDeinit, depth == ctx.structDeinitFieldScopeDepth, ctx.structDeinitFields.contains(name) {
                return try checkStatement(.memberAssignment(target: .selfRef, member: name, value: valueExpr), ctx: &ctx)
            }
            if depth == ctx.structDeinitFieldScopeDepth, ctx.structDeinitFields.contains(name), ctx.enclosingLocalSelfContext {
                throw LilaCompileError.pointerError("nested function cannot capture field '\(name)' of 'self' from 'deinit'"
                )
            }
            if let callableDepth = ctx.currentCallableScopeDepth, depth > 0 && depth < callableDepth {
                throw LilaCompileError.closureError(
                    "'\(name)' is used in the closure or nested function but not in its capture list"
                )
            }
            if ctx.closureCapturedVarNames.contains(name) {
                throw LilaCompileError.closureError(
                    "cannot mutate captured value '\(name)'; closures in v1 may only mutate through an owned 'single mut ptr'"
                )
            }
            guard binding.isMutable else {
                throw LilaCompileError.cannotAssignToImmutableVariable(name)
            }
            let targetKey = VarKey(scopeDepth: depth, name: name)
            let targetPath = binding.localOrigin ?? AccessPath(rootScopeDepth: depth, rootName: name, fields: [])
            try checkBorrowLocks(accessing: targetPath, throughKey: targetKey, isWrite: true, ctx: ctx)
            if ctx.iteratedPaths.contains(where: { $0.overlaps(targetPath) }) {
                throw LilaCompileError.pointerError("cannot assign to '\(name)' while iterating over it in 'for..in'"
                )
            }
            try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: true, ctx: ctx)
            let expectedExprType = binding.type.pointeeType ?? binding.type
            ctx.lastExprProvenance = []
            let (checkedVal, valType, valIsolation) = try checkExprFull(valueExpr, expectedType: expectedExprType, ctx: &ctx)
            let valProvenance = ctx.lastExprProvenance
            let valContainsLocal = ctx.lastExprContainsLocalAccess && isInvocationType(valType)
            if depth == 0 && valContainsLocal {
                throw LilaCompileError.pointerError("invocation containing local access cannot be stored in global variable '\(name)'"
                )
            }
            if depth == 0 && (containsLocalType(valType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) || !valProvenance.isEmpty) {
                throw LilaCompileError.pointerError("local view '\(valType.descriptionName)' cannot be stored in global variable '\(name)'"
                )
            }
            if case .selfRef = valueExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                )
            }
            let isLocalMultipleTarget = (binding.type.pointerKind == .local(isMutable: false))
            if let origin = valIsolation {
                if depth == 0 {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in global variable '\(name)'"
                    )
                }
                if let escapeCtx = ctx.escapedVariables[targetKey] {
                    throw LilaCompileError.isolationError(
                        "variable '\(name)' cannot receive isolated access from '\(origin.objectName).\(origin.fieldName)' because it escapes via \(escapeCtx)"
                    )
                }
                if !isLocalMultipleTarget {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be assigned to variable '\(name)'"
                    )
                }
            }
            if depth == 0 {
                try forbidIsolatedPtrEverywhere(valType, contextDesc: "global variable '\(name)'", ctx: ctx)
            } else {
                try ensureIsolatedPtrAllowedInContext(valType, contextDesc: "variable '\(name)'", ctx: ctx)
            }
            let (finalVal, finalType, newLocalOrigin) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: valueExpr,
                loweredValue: checkedVal,
                inferredType: valType,
                targetType: binding.type,
                isMutableBinding: true,
                contextDesc: "assignment to '\(name)'",
                ctx: &ctx
            )
            if let origin = valIsolation,
               finalType.pointerKind != .local(isMutable: false) {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be assigned to variable '\(name)'"
                )
            }
            if isLocalMultipleTarget && depth == ctx.env.scopes.count - 1 {
                ctx.env.scopes[depth].variables[name] = CheckedVarBinding(
                    type: binding.type,
                    isMutable: binding.isMutable,
                    localOrigin: newLocalOrigin,
                    localProvenance: valProvenance,
                    isolationOrigin: valIsolation
                )
                if let origin = valIsolation {
                    ctx.isolatedVariables[targetKey] = origin
                } else {
                    ctx.isolatedVariables.removeValue(forKey: targetKey)
                }
            } else if case .pointer(_, .invocation) = binding.type {
                ctx.env.scopes[depth].variables[name] = CheckedVarBinding(
                    type: binding.type,
                    isMutable: binding.isMutable,
                    localOrigin: binding.localOrigin,
                    localProvenance: valProvenance,
                    isolationOrigin: binding.isolationOrigin,
                    invocationOrigin: .unknown(reason: "variable '\(name)' was reassigned"),
                    containsLocalAccess: binding.containsLocalAccess || valContainsLocal
                )
            } else if containsLocalType(binding.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) || !valProvenance.isEmpty {
                for root in valProvenance {
                    if root.path.rootScopeDepth == tempRootDepth || root.path.rootScopeDepth > depth {
                        throw LilaCompileError.pointerError("cannot assign local view depending on '\(root.path.rootName)' to outer-scope variable '\(name)'"
                        )
                    }
                }
                let filteredProv = valProvenance.filter { !($0.path.rootScopeDepth == depth && $0.path.rootName == name && $0.path.fields.isEmpty) }
                ctx.env.scopes[depth].variables[name] = CheckedVarBinding(
                    type: binding.type,
                    isMutable: binding.isMutable,
                    localOrigin: binding.localOrigin,
                    localProvenance: filteredProv,
                    isolationOrigin: binding.isolationOrigin,
                    invocationOrigin: binding.invocationOrigin,
                    containsLocalAccess: binding.containsLocalAccess,
                    isAbstractComptimeInvocation: binding.isAbstractComptimeInvocation
                )
                ctx.activeBorrowLocks.removeAll { $0.ownerScopeDepth == depth && $0.ownerVarName == name && $0.ownerPath == nil }
                if !filteredProv.isEmpty {
                    ctx.activeBorrowLocks.append(ActiveBorrowLock(ownerScopeDepth: depth, ownerVarName: name, ownerPath: nil, roots: filteredProv))
                }
            }
            if depth == 0 {
                recordVariableEscape(valueExpr, type: valType, context: "global variable '\(name)'", ctx: &ctx)
            }
            ctx.strictness.markVariableMutated(scopeDepth: depth, name: name)
            ctx.strictness.handleVariableOverwrite(
                scopeDepth: depth,
                name: name,
                newType: finalType,
                rhsIsVariableTransfer: true,
                rhsExpr: valueExpr,
                level: ctx.currentStrictness,
                suppress: ctx.isCheckingMonomorphizedCopy,
                env: ctx.env
            )
            ctx.movedVariables.remove(targetKey)
            return .assignment(name: name, value: finalVal)

        case .memberAssignment(let target, let member, let valueExpr):
            if let pathSegs = extractCapturePathSegments(target),
               isPathInCapturedPaths(pathSegs + [member], ctx: ctx) || isPathInCapturedPaths(pathSegs, ctx: ctx) {
                throw LilaCompileError.closureError(
                    "cannot mutate captured value '\((pathSegs + [member]).joined(separator: "."))'; closures in v1 may only mutate through an owned 'single mut ptr'"
                )
            }
            if let fieldPath = resolveAccessPath(for: target, ctx: ctx)?.appending(member) {
                try checkBorrowLocks(accessing: fieldPath, through: target, isWrite: true, ctx: ctx)
                if ctx.iteratedPaths.contains(where: { $0.overlaps(fieldPath) }) {
                    throw LilaCompileError.pointerError("cannot assign to field '\(member)' while iterating over it in 'for..in'"
                    )
                }
            }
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
                let (loweredVal, valType, valIsolation) = try checkExprFull(valueExpr, expectedType: fieldCap.type, ctx: &ctx)
                if case .selfRef = valueExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if let origin = valIsolation {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in field '\(targetType.descriptionName).\(member)'"
                    )
                }
                if containsLocalType(valType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    throw LilaCompileError.pointerError("local type '\(valType.descriptionName)' cannot be stored in field '\(targetType.descriptionName).\(member)'"
                    )
                }
                try checkNoLocalInvocationEscape(valueExpr, context: "field '\(targetType.descriptionName).\(member)'", ctx: ctx)
                guard isTypeAssignable(valType, to: fieldCap.type) || ctx.env.isImmediateNewtypeConversion(from: valType, to: fieldCap.type) else {
                    throw LilaCompileError.typeMismatch(expected: fieldCap.type.descriptionName, actual: valType.descriptionName)
                }
                if !isTypeAssignable(valType, to: fieldCap.type) {
                    try checkImplicitNewtypeConversion(from: valType, to: fieldCap.type, ctx: &ctx)
                }
                recordVariableEscape(valueExpr, type: valType, context: "field '\(targetType.descriptionName).\(member)'", ctx: &ctx)
                ctx.strictness.consumeResultValueIfVariable(valueExpr, env: ctx.env)
                let (loweredTarget, _) = try checkExpr(target, expectedType: nil, ctx: &ctx)
                return .memberAssignment(target: loweredTarget, member: member, value: loweredVal)
            }
            if let structDef = try lookupCheckedStruct(for: targetType, ctx: &ctx) {
                guard let fieldDef = structDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
                }
                let expectedFieldExprType = fieldDef.type.pointeeType ?? fieldDef.type
                ctx.lastExprProvenance = []
                let (checkedVal, valType, valIsolation) = try checkExprFull(valueExpr, expectedType: expectedFieldExprType, ctx: &ctx)
                let valProvenance = ctx.lastExprProvenance
                if case .selfRef = valueExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if !structDef.isLocal, let origin = valIsolation {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in field '\(structDef.name).\(member)'"
                    )
                }
                if !structDef.isLocal && containsLocalType(valType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    throw LilaCompileError.pointerError("local type '\(valType.descriptionName)' cannot be stored in non-local struct field '\(structDef.name).\(member)'"
                    )
                }
                if structDef.isLocal, let dstPath = resolveAccessPath(for: target, ctx: ctx)?.appending(member) {
                    for root in valProvenance {
                        if root.path.rootScopeDepth == tempRootDepth || root.path.rootScopeDepth > dstPath.rootScopeDepth {
                            throw LilaCompileError.pointerError("cannot store local view depending on '\(root.path.rootName)' into field '\(dstPath.rootName).\(member)' with shorter lifetime"
                            )
                        }
                    }
                }
                try checkNoLocalInvocationEscape(valueExpr, context: "field '\(structDef.name).\(member)'", ctx: ctx)
                let (finalVal, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: valueExpr,
                    loweredValue: checkedVal,
                    inferredType: valType,
                    targetType: fieldDef.type,
                    isMutableBinding: true,
                    contextDesc: "field assignment '\(structDef.name).\(member)'",
                    allowLocalFieldStore: structDef.isLocal,
                    ctx: &ctx
                )
                if structDef.isLocal, let dstPath = resolveAccessPath(for: target, ctx: ctx)?.appending(member) {
                    let filteredProv = valProvenance.filter { $0.path != dstPath }
                    ctx.activeBorrowLocks.removeAll { $0.ownerPath == dstPath }
                    if !filteredProv.isEmpty {
                        ctx.activeBorrowLocks.append(ActiveBorrowLock(
                            ownerScopeDepth: dstPath.rootScopeDepth,
                            ownerVarName: "\(dstPath.rootName).\(member)",
                            ownerPath: dstPath,
                            roots: filteredProv
                        ))
                    }
                }
                if !structDef.isLocal {
                    recordVariableEscape(valueExpr, type: valType, context: "field '\(structDef.name).\(member)'", ctx: &ctx)
                }
                let (loweredTarget, _) = try checkExpr(target, expectedType: nil, ctx: &ctx)
                return .memberAssignment(target: loweredTarget, member: member, value: finalVal)
            } else if let objDef = try lookupCheckedObject(for: targetType, ctx: &ctx) {
                guard let fieldDef = objDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
                }
                let isLiteralSelf: Bool
                if case .selfRef = target { isLiteralSelf = true } else { isLiteralSelf = false }
                if fieldDef.visibility == .isolated {
                    if !isLiteralSelf || ctx.currentObjectType != objDef.name {
                        throw isolatedFieldAccessError(target: target, objName: objDef.name, fieldName: member, ctx: ctx)
                    }
                } else if fieldDef.visibility == .private && ctx.currentObjectType != objDef.name {
                    throw LilaCompileError.inaccessibleMember(type: targetType.descriptionName, member: member)
                }
                if !fieldDef.isMutable {
                    if !lvalue.canAssignLetField {
                        throw LilaCompileError.cannotAssignToImmutableField(type: targetType.descriptionName, field: member)
                    }
                    if isLiteralSelf, let initState = ctx.initState, initState.maybeAssignedLetFields.contains(member) {
                        throw LilaCompileError.cannotAssignToImmutableField(type: targetType.descriptionName, field: member)
                    }
                }
                let expectedFieldExprType = fieldDef.type.pointeeType ?? fieldDef.type
                let (checkedVal, valType, valIsolation) = try checkExprFull(valueExpr, expectedType: expectedFieldExprType, ctx: &ctx)
                if case .selfRef = valueExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if !objDef.isLocal, let origin = valIsolation {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in field '\(objDef.name).\(member)'"
                    )
                }
                if !objDef.isLocal && containsLocalType(valType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    throw LilaCompileError.pointerError("local type '\(valType.descriptionName)' cannot be stored in non-local object field '\(objDef.name).\(member)'"
                    )
                }
                try checkNoLocalInvocationEscape(valueExpr, context: "field '\(objDef.name).\(member)'", ctx: ctx)
                let (finalVal, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: valueExpr,
                    loweredValue: checkedVal,
                    inferredType: valType,
                    targetType: fieldDef.type,
                    isMutableBinding: true,
                    contextDesc: "field assignment '\(objDef.name).\(member)'",
                    allowLocalFieldStore: objDef.isLocal,
                    ctx: &ctx
                )
                if !objDef.isLocal {
                    recordVariableEscape(valueExpr, type: valType, context: "field '\(objDef.name).\(member)'", ctx: &ctx)
                }
                let loweredTarget: LilaExpr
                if isLiteralSelf {
                    loweredTarget = .selfRef
                } else {
                    (loweredTarget, _) = try checkExpr(target, expectedType: nil, ctx: &ctx)
                }
                if isLiteralSelf && ctx.initState != nil {
                    ctx.initState?.definitelyInitialized.insert(member)
                    if !fieldDef.isMutable {
                        ctx.initState?.maybeAssignedLetFields.insert(member)
                    }
                }
                return .memberAssignment(target: loweredTarget, member: member, value: finalVal)
            } else {
                throw LilaCompileError.typeMismatch(expected: "struct or object", actual: targetType.descriptionName)
            }

        case .subscriptAssignment(let targetExpr, let indexExpr, let valueExpr):
            if case .rangeExpr = indexExpr {
                throw LilaCompileError.pointerError("cannot assign to a read-only bracket slice; use '.mutSlice(...)' for mutable sub-views"
                )
            }
            if !isUntypedNumericExpr(indexExpr),
               let knownIdx = inferredPathType(indexExpr, ctx: ctx),
               case .generic(let idxBase, _) = knownIdx,
               (idxBase == LilaStdlibNames.range || idxBase == LilaStdlibNames.closedRange) {
                throw LilaCompileError.pointerError("cannot assign to a read-only bracket slice; use '.mutSlice(...)' for mutable sub-views"
                )
            }
            _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod("set"), ctx: &ctx)
            let (loweredCall, _) = try checkExpr(
                .methodCall(target: targetExpr, method: "set", args: [LilaCallArg(expr: indexExpr), LilaCallArg(expr: valueExpr)]),
                expectedType: nil,
                ctx: &ctx
            )
            return .expr(loweredCall)

        case .ifElse(let condExpr, let thenBranch, let elseBranch):
            let (loweredCond, condType) = try checkExpr(condExpr, expectedType: .bool, ctx: &ctx)
            try checkTypeAssignableOrImplicitNewtype(actual: condType, expected: .bool, ctx: &ctx)
            let beforeBranches = ctx.movedVariables
            let beforeBranchesUnexamined = ctx.strictness.unexaminedResults
            let beforeInitState = ctx.initState
            let beforeInvState = snapshotInvocationVarStates(in: ctx.env)
            ctx.env.pushScope()
            let loweredThen = try checkStatementList(thenBranch, ctx: &ctx)
            ctx.popScope()
            let afterThen = ctx.movedVariables.filter { $0.scopeDepth < ctx.env.scopes.count }
            let afterThenUnexamined = ctx.strictness.unexaminedResults.filter { $0.scopeDepth < ctx.env.scopes.count }
            let afterThenInit = ctx.initState
            let afterThenInv = snapshotInvocationVarStates(in: ctx.env)
            let thenExits = branchAlwaysExits(thenBranch)

            var loweredElse: [LilaStmt]? = nil
            var afterElse = beforeBranches
            var afterElseUnexamined = beforeBranchesUnexamined.filter { $0.scopeDepth < ctx.env.scopes.count }
            var afterElseInit = beforeInitState
            var afterElseInv = beforeInvState
            var elseExits = false
            if let elseBranch = elseBranch {
                ctx.movedVariables = beforeBranches
                ctx.strictness.unexaminedResults = beforeBranchesUnexamined
                ctx.initState = beforeInitState
                restoreInvocationVarStates(beforeInvState, into: &ctx.env)
                ctx.env.pushScope()
                loweredElse = try checkStatementList(elseBranch, ctx: &ctx)
                ctx.popScope()
                afterElse = ctx.movedVariables.filter { $0.scopeDepth < ctx.env.scopes.count }
                afterElseUnexamined = ctx.strictness.unexaminedResults.filter { $0.scopeDepth < ctx.env.scopes.count }
                afterElseInit = ctx.initState
                afterElseInv = snapshotInvocationVarStates(in: ctx.env)
                elseExits = branchAlwaysExits(elseBranch)
            }
            if thenExits && elseExits {
                ctx.movedVariables = afterThen.intersection(afterElse)
                ctx.strictness.unexaminedResults = afterThenUnexamined.union(afterElseUnexamined)
                ctx.initState = beforeInitState
                restoreInvocationVarStates(beforeInvState, into: &ctx.env)
            } else if thenExits {
                ctx.movedVariables = afterElse
                ctx.strictness.unexaminedResults = afterElseUnexamined
                ctx.initState = afterElseInit
                restoreInvocationVarStates(afterElseInv, into: &ctx.env)
            } else if elseExits {
                ctx.movedVariables = afterThen
                ctx.strictness.unexaminedResults = afterThenUnexamined
                ctx.initState = afterThenInit
                restoreInvocationVarStates(afterThenInv, into: &ctx.env)
            } else {
                ctx.movedVariables = afterThen.union(afterElse)
                ctx.strictness.unexaminedResults = afterThenUnexamined.union(afterElseUnexamined)
                if var joined = beforeInitState, let thenInit = afterThenInit, let elseInit = afterElseInit {
                    joined.definitelyInitialized = thenInit.definitelyInitialized.intersection(elseInit.definitelyInitialized)
                    joined.maybeAssignedLetFields = thenInit.maybeAssignedLetFields.union(elseInit.maybeAssignedLetFields)
                    ctx.initState = joined
                }
                mergeInvocationVarStates([afterThenInv, afterElseInv], into: &ctx.env)
            }
            return .ifElse(cond: loweredCond, thenBranch: loweredThen, elseBranch: loweredElse)

        case .whileLoop(let condExpr, let body):
            let (loweredCond, condType) = try checkExpr(condExpr, expectedType: .bool, ctx: &ctx)
            try checkTypeAssignableOrImplicitNewtype(actual: condType, expected: .bool, ctx: &ctx)
            let beforeLoop = ctx.movedVariables
            let savedLoopCheck = ctx.activeLoopMovedCheck
            let beforeLoopUnexamined = ctx.strictness.unexaminedResults
            let savedLoopBodyDepth = ctx.currentLoopBodyScopeDepth
            let beforeInitState = ctx.initState
            let savedLoopInitCheck = ctx.activeLoopInitCheck
            let beforeLoopInv = snapshotInvocationVarStates(in: ctx.env)
            if let initBefore = beforeInitState {
                ctx.activeLoopInitCheck = (baselineMaybeLet: initBefore.maybeAssignedLetFields, baselineDefInit: initBefore.definitelyInitialized)
            }
            ctx.env.pushScope()
            let bodyScopeDepth = ctx.env.scopes.count - 1
            ctx.loopDepth += 1
            ctx.currentLoopBodyScopeDepth = bodyScopeDepth
            ctx.activeLoopMovedCheck = (bodyScopeDepth: bodyScopeDepth, baseline: beforeLoop)
            let loweredBody = try checkStatementList(body, ctx: &ctx)
            ctx.currentLoopBodyScopeDepth = savedLoopBodyDepth
            ctx.activeLoopMovedCheck = savedLoopCheck
            ctx.activeLoopInitCheck = savedLoopInitCheck
            ctx.loopDepth -= 1
            ctx.popScope()
            ctx.strictness.unexaminedResults = beforeLoopUnexamined.union(
                ctx.strictness.unexaminedResults.filter { $0.scopeDepth < bodyScopeDepth }
            )
            degradeLoopInvocationStates(before: beforeLoopInv, into: &ctx.env)
            let afterBody = ctx.movedVariables.filter { $0.scopeDepth < bodyScopeDepth }
            let newlyMovedOuter = afterBody.subtracting(beforeLoop)
            if let movedKey = newlyMovedOuter.sorted(by: { $0.name < $1.name }).first,
               !branchAlwaysExits(body) {
                throw LilaCompileError.pointerError("variable '\(movedKey.name)' declared outside loop cannot be moved via 'take' inside the loop without reassignment before the end of the iteration"
                )
            }
            if var initBefore = beforeInitState, let initAfter = ctx.initState {
                let newlyAssignedLet = initAfter.maybeAssignedLetFields.subtracting(initBefore.maybeAssignedLetFields)
                if !branchAlwaysExits(body), let letField = newlyAssignedLet.sorted().first {
                    throw LilaCompileError.cannotAssignToImmutableField(type: initBefore.objectName, field: letField)
                }
                initBefore.maybeAssignedLetFields = initAfter.maybeAssignedLetFields
                ctx.initState = initBefore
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
            let beforeLoopUnexamined = ctx.strictness.unexaminedResults
            let savedLoopBodyDepth = ctx.currentLoopBodyScopeDepth
            let beforeInitState = ctx.initState
            let savedLoopInitCheck = ctx.activeLoopInitCheck
            let beforeLoopInv = snapshotInvocationVarStates(in: ctx.env)
            if let initBefore = beforeInitState {
                ctx.activeLoopInitCheck = (baselineMaybeLet: initBefore.maybeAssignedLetFields, baselineDefInit: initBefore.definitelyInitialized)
            }
            ctx.env.pushScope()
            let scopeIdx = ctx.env.scopes.count - 1
            ctx.env.scopes[scopeIdx].variables[varName] = CheckedVarBinding(type: startType, isMutable: false)
            ctx.strictness.registerLocal(
                scopeDepth: scopeIdx,
                name: varName,
                isMutable: false,
                isEntryGlobal: false,
                type: startType,
                level: ctx.currentStrictness,
                trackUnexaminedResult: false
            )
            ctx.loopDepth += 1
            ctx.currentLoopBodyScopeDepth = scopeIdx
            ctx.activeLoopMovedCheck = (bodyScopeDepth: scopeIdx, baseline: beforeLoop)
            let loweredBody = try checkStatementList(body, ctx: &ctx)
            ctx.currentLoopBodyScopeDepth = savedLoopBodyDepth
            ctx.activeLoopMovedCheck = savedLoopCheck
            ctx.activeLoopInitCheck = savedLoopInitCheck
            ctx.loopDepth -= 1
            ctx.popScope()
            ctx.strictness.unexaminedResults = beforeLoopUnexamined.union(
                ctx.strictness.unexaminedResults.filter { $0.scopeDepth < scopeIdx }
            )
            degradeLoopInvocationStates(before: beforeLoopInv, into: &ctx.env)
            let afterBody = ctx.movedVariables.filter { $0.scopeDepth < scopeIdx }
            let newlyMovedOuter = afterBody.subtracting(beforeLoop)
            if let movedKey = newlyMovedOuter.sorted(by: { $0.name < $1.name }).first,
               !branchAlwaysExits(body) {
                throw LilaCompileError.pointerError("variable '\(movedKey.name)' declared outside loop cannot be moved via 'take' inside the loop without reassignment before the end of the iteration"
                )
            }
            if var initBefore = beforeInitState, let initAfter = ctx.initState {
                let newlyAssignedLet = initAfter.maybeAssignedLetFields.subtracting(initBefore.maybeAssignedLetFields)
                if !branchAlwaysExits(body), let letField = newlyAssignedLet.sorted().first {
                    throw LilaCompileError.cannotAssignToImmutableField(type: initBefore.objectName, field: letField)
                }
                initBefore.maybeAssignedLetFields = initAfter.maybeAssignedLetFields
                ctx.initState = initBefore
            }
            ctx.movedVariables = beforeLoop.union(afterBody)
            return .forLoop(varName: varName, start: loweredStart, end: loweredEnd, body: loweredBody)

        case .forRangeLoop(let varName, let startExpr, let endExpr, let isInclusive, let body):
            let (checkedStart, startType) = try checkExpr(startExpr, expectedType: nil, ctx: &ctx)
            let (checkedEnd, _) = try checkExpr(endExpr, expectedType: startType, ctx: &ctx)
            ctx.env.pushScope()
            let scopeIdx = ctx.env.scopes.count - 1
            ctx.env.scopes[scopeIdx].variables[varName] = CheckedVarBinding(type: startType, isMutable: false)
            ctx.loopDepth += 1
            let loweredBody = try checkStatementList(body, ctx: &ctx)
            ctx.loopDepth -= 1
            ctx.popScope()
            return .forRangeLoop(varName: varName, start: checkedStart, end: checkedEnd, isInclusive: isInclusive, body: loweredBody)

        case .forEachLoop(let varName, let mode, let collectionExpr, let body):
            return try checkForEachLoop(varName: varName, mode: mode, collectionExpr: collectionExpr, body: body, ctx: &ctx)

        case .breakStmt:
            guard ctx.loopDepth > 0 else {
                throw LilaCompileError.invalidControlFlow("break outside of loop")
            }
            if let minDepth = ctx.currentLoopBodyScopeDepth {
                ctx.strictness.checkEarlyExitUnexaminedResults(
                    minScopeDepth: minDepth,
                    excludingReturnedExpr: nil,
                    env: ctx.env,
                    suppress: ctx.isCheckingMonomorphizedCopy
                )
            }
            return .breakStmt

        case .continueStmt:
            guard ctx.loopDepth > 0 else {
                throw LilaCompileError.invalidControlFlow("continue outside of loop")
            }
            if let minDepth = ctx.currentLoopBodyScopeDepth {
                ctx.strictness.checkEarlyExitUnexaminedResults(
                    minScopeDepth: minDepth,
                    excludingReturnedExpr: nil,
                    env: ctx.env,
                    suppress: ctx.isCheckingMonomorphizedCopy
                )
            }
            if let loopCheck = ctx.activeLoopMovedCheck {
                let newlyMovedOuter = ctx.movedVariables
                    .filter { $0.scopeDepth < loopCheck.bodyScopeDepth }
                    .subtracting(loopCheck.baseline)
                if let movedKey = newlyMovedOuter.sorted(by: { $0.name < $1.name }).first {
                    throw LilaCompileError.pointerError("variable '\(movedKey.name)' declared outside loop cannot remain moved at 'continue' without reassignment"
                    )
                }
            }
            if let loopInitCheck = ctx.activeLoopInitCheck, let initCurr = ctx.initState {
                let newlyAssignedLet = initCurr.maybeAssignedLetFields.subtracting(loopInitCheck.baselineMaybeLet)
                if let letField = newlyAssignedLet.sorted().first {
                    throw LilaCompileError.cannotAssignToImmutableField(type: initCurr.objectName, field: letField)
                }
            }
            return .continueStmt

        case .returnStmt(let expr):
            guard let expectedRet = ctx.currentReturnType else {
                throw LilaCompileError.returnOutsideFunction
            }
            if let expr = expr {
                let isInferringRet = (expectedRet == .inferred)
                let expectedExprType: LilaType? = isInferringRet ? nil : (expectedRet.pointeeType ?? expectedRet)
                ctx.lastExprProvenance = []
                let (checkedExpr, exprType, exprIsolation) = try checkExprFull(expr, expectedType: expectedExprType, ctx: &ctx)
                let retProvenance = ctx.lastExprProvenance
                if case .selfRef = expr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if let origin = exprIsolation {
                    let allowLocalLifetimeReturn = !isInferringRet
                        && ctx.currentCallableLifetime != nil
                        && (containsLocalType(exprType, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
                            || containsLocalType(expectedRet, env: ctx.env, activeTypeParams: ctx.activeTypeParams))
                        && exprType.pointerKind != .isolated
                    if !allowLocalLifetimeReturn {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be returned"
                        )
                    }
                }
                if ctx.lastExprContainsLocalAccess && isInvocationType(exprType) {
                    throw LilaCompileError.pointerError("invocation containing local access cannot escape function via 'return'"
                    )
                }
                if isInferringRet {
                    if exprType.pointerKind?.isLocal == true || containsLocalType(exprType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                        throw LilaCompileError.pointerError("local access '\(exprType.descriptionName)' cannot escape closure via 'return'"
                        )
                    }
                    let (finalExpr, finalRetType, _) = try checkAndLowerPointerValueTransfer(
                        rawValueExpr: expr,
                        loweredValue: checkedExpr,
                        inferredType: exprType,
                        targetType: exprType,
                        isMutableBinding: false,
                        contextDesc: "return statement",
                        ctx: &ctx
                    )
                    ctx.closureInferredReturnTypes?.append(finalRetType)
                    recordVariableEscape(expr, type: exprType, context: "return statement", ctx: &ctx)
                    ctx.strictness.checkEarlyExitUnexaminedResults(
                        minScopeDepth: ctx.currentCallableScopeDepth ?? 1,
                        excludingReturnedExpr: expr,
                        env: ctx.env,
                        suppress: ctx.isCheckingMonomorphizedCopy
                    )
                    return .returnStmt(finalExpr)
                }
                let hasLifetime = (ctx.currentCallableLifetime != nil)
                let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: expr,
                    loweredValue: checkedExpr,
                    inferredType: exprType,
                    targetType: expectedRet,
                    isMutableBinding: false,
                    contextDesc: "return statement",
                    allowLocalReturn: hasLifetime,
                    ctx: &ctx
                )
                if containsLocalType(expectedRet, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
                    || containsLocalType(exprType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    var effectiveRetProv = retProvenance
                    if let expectedPK = expectedRet.pointerKind, expectedPK.isLocal,
                       !(exprType.pointerKind?.isLocal == true) {
                        let mode: BorrowLockMode = expectedPK.isMutable ? .exclusive : .read
                        if let p = resolveAccessPath(for: expr, ctx: ctx) {
                            effectiveRetProv = mergeProvenanceRoots(effectiveRetProv + [ProvenanceRoot(path: p, mode: mode)])
                        } else if !isImmortalExpr(expr, ctx: ctx) {
                            effectiveRetProv = mergeProvenanceRoots(effectiveRetProv + [
                                ProvenanceRoot(path: AccessPath(rootScopeDepth: tempRootDepth, rootName: "<temp>", fields: []), mode: mode)
                            ])
                        }
                    }
                    try verifyReturnLifetime(
                        provenance: effectiveRetProv,
                        callableName: ctx.currentCallableKey ?? "<function>",
                        allowedSources: ctx.currentCallableLifetime,
                        paramScopeDepth: ctx.currentParamScopeDepth ?? (ctx.currentCallableScopeDepth ?? 1),
                        ctx: ctx
                    )
                }
                if !hasLifetime || !containsLocalType(exprType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    recordVariableEscape(expr, type: exprType, context: "return statement", ctx: &ctx)
                }
                ctx.strictness.checkEarlyExitUnexaminedResults(
                    minScopeDepth: ctx.currentCallableScopeDepth ?? 1,
                    excludingReturnedExpr: expr,
                    env: ctx.env,
                    suppress: ctx.isCheckingMonomorphizedCopy
                )
                return .returnStmt(finalExpr)
            } else {
                if expectedRet == .inferred {
                    ctx.closureInferredReturnTypes?.append(.void)
                    ctx.strictness.checkEarlyExitUnexaminedResults(
                        minScopeDepth: ctx.currentCallableScopeDepth ?? 1,
                        excludingReturnedExpr: nil,
                        env: ctx.env,
                        suppress: ctx.isCheckingMonomorphizedCopy
                    )
                    return .returnStmt(nil)
                }
                guard expectedRet == .void else {
                    throw LilaCompileError.typeMismatch(expected: expectedRet.descriptionName, actual: "Void")
                }
                if let initState = ctx.initState, let missing = initState.firstUninitializedField() {
                    throw LilaCompileError.uninitializedField(type: initState.objectName, field: missing)
                }
                ctx.strictness.checkEarlyExitUnexaminedResults(
                    minScopeDepth: ctx.currentCallableScopeDepth ?? 1,
                    excludingReturnedExpr: nil,
                    env: ctx.env,
                    suppress: ctx.isCheckingMonomorphizedCopy
                )
                return .returnStmt(nil)
            }

        case .funcDecl(let vis, _, let isComptime, let name, _, _, _, let body, let whereDecls):
            return try checkFuncDeclStmt(visibility: vis, isComptime: isComptime, name: name, body: body, whereDecls: whereDecls, ctx: &ctx)

        case .structDecl(let vis, let isLocal, let name, _, _, _, _):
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
                    ctx.resetStatementWhereState()
                    ctx.activeBorrowLocks = []
                    ctx.lastExprProvenance = []
                    ctx.currentCallableLifetime = nil
                    ctx.currentStrictness = ctx.declStrictness[name] ?? ctx.currentStrictness
                    if ctx.env.stdlibCanonicalNames.contains(name) {
                        ctx.isInsideStdlib = true
                    }
                    let deinitKey = "deinit:\(name)"
                    ctx.currentCallableKey = deinitKey
                    ctx.currentSyncObjectName = nil
                    ctx.isInsideSyncContext = false
                    ctx.env.syncCallGraph.setDisplayName("\(name).deinit", for: deinitKey)
                    ctx.currentReturnType = .void
                    ctx.currentObjectType = nil
                    ctx.currentSelfType = .custom(name)
                    ctx.selfMode = .deinitializing
                    ctx.enclosingLocalSelfContext = false
                    ctx.initState = nil
                    ctx.activeLoopInitCheck = nil
                    ctx.isInStructDeinit = true
                    ctx.loopDepth = 0
                    ctx.currentAllowedEffects = .all
                    ctx.currentIsPure = false
                    ctx.isInComptimeContext = false
                    ctx.env.pushScope()
                    defer { ctx.popScope() }
                    let fieldScopeIdx = ctx.env.scopes.count - 1
                    ctx.structDeinitFieldScopeDepth = fieldScopeIdx
                    ctx.structDeinitFields = Set(def.fields.map(\.name))
                    for field in def.fields {
                        let origin: IsolationOrigin? = isCopyableAndPointerFree(field.type, ctx: ctx)
                            ? nil
                            : IsolationOrigin(objectName: name, fieldName: field.name, pathDescription: field.name)
                        ctx.env.scopes[fieldScopeIdx].variables[field.name] = CheckedVarBinding(
                            type: field.type,
                            isMutable: true,
                            isolationOrigin: origin
                        )
                        if let origin = origin {
                            ctx.isolatedVariables[VarKey(scopeDepth: fieldScopeIdx, name: field.name)] = origin
                        }
                    }
                    ctx.env.pushScope()
                    defer { ctx.popScope() }
                    let bodyScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentCallableScopeDepth = bodyScopeIdx
                    return try checkStatementList(rawDeinit, ctx: &ctx)
                }
            }
            let erasedFields = def.fields.map { LilaStructField(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type)) }
            return .structDecl(visibility: vis, isLocal: isLocal, name: name, typeParams: [], conformances: [], fields: erasedFields, deinitBody: loweredDeinit)

        case .unionDecl(let vis, let annotations, let name, _, _, _, _, let originalMethods, let originalOperators):
            return try checkUnionDeclStmt(
                visibility: vis,
                annotations: annotations,
                name: name,
                originalMethods: originalMethods,
                originalOperators: originalOperators,
                ctx: &ctx
            )

        case .matchStmt(let subjectExpr, let arms):
            return try checkMatchStatement(subjectExpr: subjectExpr, arms: arms, ctx: &ctx)

        case .objectDecl(let vis, let annotations, let isSynchronized, let isIsolated, _, let name, _, _, _, _, _, _, let originalMethods, let originalOperators, _):
            return try checkObjectDeclStmt(
                visibility: vis,
                annotations: annotations,
                isSynchronized: isSynchronized,
                isIsolated: isIsolated,
                name: name,
                originalMethods: originalMethods,
                originalOperators: originalOperators,
                ctx: &ctx
            )

        case .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl:
            return nil

        case .block(let body):
            ctx.env.pushScope()
            defer { ctx.popScope() }
            let loweredBody = try checkStatementList(body, ctx: &ctx)
            return .block(loweredBody)

        case .comptimeBlock(let body):
            ctx.env.pushScope()
            defer { ctx.popScope() }
            let loweredBody = try ctx.withSavedState { ctx -> [LilaStmt] in
                ctx.resetStatementWhereState()
                if !ctx.isInComptimeContext {
                    ctx.currentReturnType = nil
                    ctx.loopDepth = 0
                }
                ctx.isInComptimeContext = true
                ctx.isInComptimeBlockOrExpr = true
                ctx.currentAllowedEffects = .none
                ctx.currentIsPure = false
                return try checkStatementList(body, ctx: &ctx)
            }
            return .comptimeBlock(loweredBody)

        case .expr(let expr):
            let (loweredExpr, exprType) = try checkExpr(expr, expectedType: nil, ctx: &ctx)
            if LilaStrictnessTracker.isResultType(exprType) {
                ctx.strictness.recordDiscardedResultStmt(
                    type: exprType,
                    level: ctx.currentStrictness,
                    suppress: ctx.isCheckingMonomorphizedCopy
                )
                ctx.strictness.consumeResultValueIfVariable(expr, env: ctx.env)
            }
            return .expr(loweredExpr)

        case .closureDecl(let annotations, let name, let captures, let params, let returnType, let isSingleExprBody, let body, let whereDecls):
            return try checkClosureDeclStmt(
                annotations: annotations,
                name: name,
                captures: captures,
                params: params,
                returnType: returnType,
                isSingleExprBody: isSingleExprBody,
                body: body,
                whereDecls: whereDecls,
                ctx: &ctx
            )

        case .stmtWithWhere(let innerStmt, let whereDecls):
            return try checkStmtWithWhere(innerStmt, whereDecls: whereDecls, ctx: &ctx)
        }
    }

    private static func checkFuncDeclStmt(
        visibility vis: LilaVisibility,
        isComptime: Bool,
        name: String,
        body: [LilaStmt],
        whereDecls: [LilaStmt],
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        let scopeIdx = ctx.env.scopes.count - 1
        guard let sig = ctx.env.scopes[scopeIdx].functions[name] else {
            throw LilaCompileError.undefinedFunction(name)
        }
        if scopeIdx > 0 && ctx.whereCaptureGuard == nil && !isComptime {
            ctx.strictness.recordNestedNonCapturingFunction(
                name: name,
                level: ctx.currentStrictness,
                suppress: ctx.isCheckingMonomorphizedCopy
            )
        }
        return try ctx.withSavedState { ctx -> LilaStmt? in
            ctx.resetStatementWhereState()
            ctx.currentStrictness = ctx.declStrictness[sig.canonicalName] ?? ctx.currentStrictness
            let fnKey = "func:\(sig.callGraphID)"
            ctx.currentCallableKey = fnKey
            if ctx.isInsideSyncContext {
                ctx.env.syncCallGraph.registerSyncContextNode(fnKey, displayName: sig.canonicalName)
                ctx.currentSyncObjectName = nil
            } else {
                ctx.env.syncCallGraph.setDisplayName(sig.canonicalName, for: fnKey)
            }
            let isTopLevelMain = (name == "main" && scopeIdx == 0)
            let defaultEffects: LilaEffectSet = isTopLevelMain ? .all : .none
            let hadLocalSelf = (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing || ctx.enclosingLocalSelfContext)
            ctx.currentReturnType = sig.returnType
            if ctx.whereCaptureGuard == nil {
                ctx.currentObjectType = nil
                ctx.currentSelfType = nil
                ctx.currentAssociatedTypes = [:]
                ctx.currentIsolatedObjectName = nil
                ctx.isInIsolatedMutableContext = false
            }
            ctx.selfMode = nil
            ctx.enclosingLocalSelfContext = hadLocalSelf
            ctx.initState = nil
            ctx.activeLoopInitCheck = nil
            ctx.isInStructDeinit = false
            ctx.loopDepth = 0
            ctx.movedVariables = []
            ctx.activeLoopMovedCheck = nil
            ctx.isolatedVariables = [:]
            ctx.activeBorrowLocks = []
            ctx.lastExprProvenance = []
            ctx.isInComptimeContext = isComptime
            ctx.isInComptimeBlockOrExpr = false
            ctx.currentAllowedEffects = isComptime ? .none : sig.annotations.effectiveEffects(default: defaultEffects)
            ctx.currentIsPure = sig.annotations.isPure
            if ctx.env.stdlibCanonicalNames.contains(sig.canonicalName) {
                ctx.isInsideStdlib = true
            }
            if sig.canonicalName.hasPrefix(LilaStdlibNames.threadsPrefix) {
                ctx.isInsideStdThreadsModule = true
            }

            if !sig.typeParams.isEmpty || sig.params.contains(where: \.isComptime) {
                for tp in sig.typeParams { ctx.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name) }
                ctx.currentCallableLifetime = effectiveLifetimeSources(
                    explicit: sig.annotations.lifetime,
                    isMethod: false,
                    isMutatingMethod: false,
                    returnType: sig.returnType,
                    env: ctx.env,
                    activeTypeParams: ctx.activeTypeParams
                )
                ctx.isCheckingAbstractComptimeFunction = sig.params.contains(where: \.isComptime)
                if !whereDecls.isEmpty {
                    let (loweredAbstract, _) = try checkCallableBodyWithWhere(
                        whereDecls: whereDecls,
                        body: body,
                        enclosingDisplayName: name,
                        enclosingParams: sig.params,
                        enclosingReturnType: sig.returnType,
                        enclosingAllowedEffects: ctx.currentAllowedEffects,
                        enclosingIsPure: ctx.currentIsPure,
                        bindComptimeTypeParams: sig.typeParams,
                        forbidComptimeParamIsolation: true,
                        discardEmittedDecls: true,
                        ctx: &ctx
                    )
                    try enforceDefiniteReturn(body: loweredAbstract, returnType: sig.returnType, callableName: name)
                    return nil
                }
                ctx.env.pushScope()
                defer { ctx.popScope() }
                let bodyScopeIdx = ctx.env.scopes.count - 1
                ctx.currentCallableScopeDepth = bodyScopeIdx
                bindComptimeParams(sig.typeParams, scopeIdx: bodyScopeIdx, ctx: &ctx)
                ctx.currentParamNames = Set(sig.params.map(\.name))
                ctx.currentParamScopeDepth = bodyScopeIdx
                for param in sig.params {
                    let isLocal = param.type.pointerKind?.isLocal ?? false
                    let invOrigin: InvocationOrigin? = (!param.isComptime && {
                        if case .pointer(_, .invocation) = param.type { return true }
                        return false
                    }()) ? .unknown(reason: "parameter '\(param.name)' is not marked 'comptime'") : nil
                    ctx.env.scopes[bodyScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(
                        for: param,
                        invocationOrigin: invOrigin,
                        containsLocalAccess: isLocal,
                        isAbstractComptimeInvocation: param.isComptime
                    )
                    ctx.strictness.registerParameter(
                        scopeDepth: bodyScopeIdx,
                        name: param.name,
                        callable: name,
                        type: param.type,
                        level: ctx.currentStrictness
                    )
                }
                let loweredAbstract = try checkStatementList(body, ctx: &ctx)
                try enforceDefiniteReturn(body: loweredAbstract, returnType: sig.returnType, callableName: name)
                return nil
            }

            ctx.currentCallableLifetime = effectiveLifetimeSources(
                explicit: sig.annotations.lifetime,
                isMethod: false,
                isMutatingMethod: false,
                returnType: sig.returnType,
                env: ctx.env,
                activeTypeParams: ctx.activeTypeParams
            )
            let loweredBody: [LilaStmt]
            if !whereDecls.isEmpty {
                (loweredBody, _) = try checkCallableBodyWithWhere(
                    whereDecls: whereDecls,
                    body: body,
                    enclosingDisplayName: name,
                    enclosingParams: sig.params,
                    enclosingReturnType: sig.returnType,
                    enclosingAllowedEffects: ctx.currentAllowedEffects,
                    enclosingIsPure: ctx.currentIsPure,
                    ctx: &ctx
                )
            } else {
                ctx.env.pushScope()
                defer { ctx.popScope() }
                let bodyScopeIdx = ctx.env.scopes.count - 1
                ctx.currentCallableScopeDepth = bodyScopeIdx
                ctx.currentParamNames = Set(sig.params.map(\.name))
                ctx.currentParamScopeDepth = bodyScopeIdx
                for param in sig.params {
                    let isLocal = param.type.pointerKind?.isLocal ?? false
                    let invOrigin: InvocationOrigin? = {
                        if case .pointer(_, .invocation) = param.type {
                            return .unknown(reason: "parameter '\(param.name)' is not marked 'comptime'")
                        }
                        return nil
                    }()
                    ctx.env.scopes[bodyScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(
                        for: param,
                        invocationOrigin: invOrigin,
                        containsLocalAccess: isLocal
                    )
                    ctx.strictness.registerParameter(
                        scopeDepth: bodyScopeIdx,
                        name: param.name,
                        callable: name,
                        type: param.type,
                        level: ctx.currentStrictness
                    )
                }
                loweredBody = try checkStatementList(body, ctx: &ctx)
            }
            try enforceDefiniteReturn(body: loweredBody, returnType: sig.returnType, callableName: name)
            if isComptime {
                let storedSig = CheckedFunctionSig(
                    annotations: sig.annotations,
                    isComptime: true,
                    canonicalName: sig.canonicalName,
                    typeParams: sig.typeParams,
                    params: sig.params,
                    returnType: sig.returnType,
                    rawBody: sig.rawBody,
                    rawWhereDecls: sig.rawWhereDecls,
                    comptimeBody: loweredBody,
                    definingScopeDepth: sig.definingScopeDepth
                )
                ctx.env.comptimeFunctions[sig.canonicalName] = storedSig
                return nil
            }
            let erasedParams = sig.params.map {
                LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
            }
            let erasedRet = ctx.env.eraseToRuntimeType(sig.returnType)
            return .funcDecl(
                visibility: vis,
                annotations: sig.annotations,
                isComptime: false,
                name: sig.canonicalName,
                typeParams: [],
                params: erasedParams,
                returnType: erasedRet,
                body: loweredBody
            )
        }
    }

    private static func checkUnionDeclStmt(
        visibility vis: LilaVisibility,
        annotations: LilaAnnotations,
        name: String,
        originalMethods: [LilaObjectMethod],
        originalOperators: [LilaOperatorDecl],
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        let scopeIdx = ctx.env.scopes.count - 1
        guard let def = ctx.env.scopes[scopeIdx].unions[name] else {
            throw LilaCompileError.undefinedType(name)
        }
        let unionDefault = annotations.effectiveEffects(default: LilaEffectSet.none)
        let unionIsPure = annotations.isPure
        return try ctx.withSavedState { ctx -> LilaStmt? in
            ctx.resetStatementWhereState()
            ctx.currentStrictness = ctx.declStrictness[name] ?? ctx.currentStrictness
            if ctx.env.stdlibCanonicalNames.contains(name) {
                ctx.isInsideStdlib = true
            }
            if !def.typeParams.isEmpty {
                for tp in def.typeParams { ctx.activeTypeParams[tp.name] = tp.activeEntry }
            }
            let selfType: LilaType = def.typeParams.isEmpty
                ? .custom(name)
                : .generic(name: name, args: def.typeParams.map { .custom($0.name) })
            ctx.currentAssociatedTypes = def.associatedTypes
            ctx.isInComptimeContext = false

            ctx.env.pushScope()
            defer { ctx.popScope() }
            bindComptimeParams(def.typeParams, scopeIdx: ctx.env.scopes.count - 1, ctx: &ctx)

            var loweredMethods: [LilaObjectMethod] = []
            for rawMethod in originalMethods {
                guard let methodDef = def.methods[rawMethod.name] else { continue }
                let methodKey = "method:\(def.callGraphID).\(methodDef.name)"
                ctx.currentCallableKey = methodKey
                ctx.isInsideSyncContext = false
                ctx.currentSyncObjectName = nil
                ctx.env.syncCallGraph.setDisplayName("\(name).\(methodDef.name)", for: methodKey)
                ctx.currentReturnType = methodDef.returnType
                ctx.currentObjectType = name
                ctx.currentSelfType = selfType
                ctx.selfMode = .readOnly
                ctx.initState = nil
                ctx.activeLoopInitCheck = nil
                ctx.movedVariables = []
                ctx.activeLoopMovedCheck = nil
                ctx.activeBorrowLocks = []
                ctx.lastExprProvenance = []
                ctx.currentCallableLifetime = effectiveLifetimeSources(
                    explicit: methodDef.annotations.lifetime,
                    isMethod: true,
                    isMutatingMethod: false,
                    returnType: methodDef.returnType,
                    env: ctx.env,
                    activeTypeParams: ctx.activeTypeParams
                )
                ctx.isInStructDeinit = false
                ctx.loopDepth = 0
                ctx.isInComptimeBlockOrExpr = false
                ctx.currentIsPure = methodDef.annotations.isPure || unionIsPure
                ctx.currentAllowedEffects = ctx.currentIsPure ? .none : methodDef.annotations.effectiveEffects(default: unionDefault)
                ctx.currentMethodMutatedSelf = false
                let loweredBody: [LilaStmt]
                if !methodDef.whereDecls.isEmpty {
                    (loweredBody, _) = try checkCallableBodyWithWhere(
                        whereDecls: methodDef.whereDecls,
                        body: methodDef.body,
                        enclosingDisplayName: "\(name).\(methodDef.name)",
                        enclosingParams: methodDef.params,
                        enclosingReturnType: methodDef.returnType,
                        enclosingAllowedEffects: ctx.currentAllowedEffects,
                        enclosingIsPure: ctx.currentIsPure,
                        enclosingSelfMode: ctx.selfMode,
                        discardEmittedDecls: !def.typeParams.isEmpty,
                        ctx: &ctx
                    )
                } else {
                    ctx.env.pushScope()
                    defer { ctx.popScope() }
                    let mScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentCallableScopeDepth = mScopeIdx
                    ctx.currentParamNames = Set(methodDef.params.map(\.name))
                    ctx.currentParamScopeDepth = mScopeIdx
                    for param in methodDef.params {
                        let isLocal = param.type.pointerKind?.isLocal ?? false
                        ctx.env.scopes[mScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                        ctx.strictness.registerParameter(
                            scopeDepth: mScopeIdx,
                            name: param.name,
                            callable: "\(name).\(methodDef.name)",
                            type: param.type,
                            level: ctx.currentStrictness
                        )
                    }
                    loweredBody = try checkStatementList(methodDef.body, ctx: &ctx)
                }
                try enforceDefiniteReturn(body: loweredBody, returnType: methodDef.returnType, callableName: "\(name).\(methodDef.name)")
                let erasedParams = methodDef.params.map {
                    LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
                }
                loweredMethods.append(LilaObjectMethod(
                    annotations: methodDef.annotations,
                    visibility: methodDef.visibility,
                    isMutating: false,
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
                let opKey = "op:\(def.callGraphID).\(opDef.op.mangledName)"
                ctx.currentCallableKey = opKey
                ctx.isInsideSyncContext = false
                ctx.currentSyncObjectName = nil
                ctx.env.syncCallGraph.setDisplayName("\(name).operator \(opDef.op.rawValue)", for: opKey)
                ctx.currentReturnType = opDef.returnType
                ctx.currentObjectType = name
                ctx.currentSelfType = selfType
                ctx.selfMode = nil
                ctx.currentIsolatedObjectName = nil
                ctx.isInIsolatedMutableContext = false
                ctx.initState = nil
                ctx.activeLoopInitCheck = nil
                ctx.movedVariables = []
                ctx.activeLoopMovedCheck = nil
                ctx.activeBorrowLocks = []
                ctx.lastExprProvenance = []
                ctx.currentCallableLifetime = nil
                ctx.isInStructDeinit = false
                ctx.loopDepth = 0
                ctx.isInComptimeBlockOrExpr = false
                ctx.currentIsPure = opDef.annotations.isPure || unionIsPure
                ctx.currentAllowedEffects = ctx.currentIsPure ? .none : opDef.annotations.effectiveEffects(default: unionDefault)
                let loweredBody: [LilaStmt]
                if !opDef.whereDecls.isEmpty {
                    (loweredBody, _) = try checkCallableBodyWithWhere(
                        whereDecls: opDef.whereDecls,
                        body: opDef.body,
                        enclosingDisplayName: "\(name).operator \(opDef.op.rawValue)",
                        enclosingParams: opDef.params,
                        enclosingReturnType: opDef.returnType,
                        enclosingAllowedEffects: ctx.currentAllowedEffects,
                        enclosingIsPure: ctx.currentIsPure,
                        discardEmittedDecls: !def.typeParams.isEmpty,
                        ctx: &ctx
                    )
                } else {
                    ctx.env.pushScope()
                    defer { ctx.popScope() }
                    let oScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentCallableScopeDepth = oScopeIdx
                    ctx.currentParamNames = Set(opDef.params.map(\.name))
                    ctx.currentParamScopeDepth = oScopeIdx
                    for param in opDef.params {
                        let isLocal = param.type.pointerKind?.isLocal ?? false
                        ctx.env.scopes[oScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                        ctx.strictness.registerParameter(
                            scopeDepth: oScopeIdx,
                            name: param.name,
                            callable: "\(name).operator \(opDef.op.rawValue)",
                            type: param.type,
                            level: ctx.currentStrictness
                        )
                    }
                    loweredBody = try checkStatementList(opDef.body, ctx: &ctx)
                }
                try enforceDefiniteReturn(body: loweredBody, returnType: opDef.returnType, callableName: "\(name).operator \(opDef.op.rawValue)")
                if def.typeParams.isEmpty {
                    loweredOpMethods.append(lowerObjectOperatorToMethod(opDef, selfType: selfType, env: ctx.env, checkedBody: loweredBody))
                }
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
            return .unionDecl(
                visibility: vis,
                annotations: annotations,
                name: name,
                typeParams: [],
                conformances: [],
                variants: erasedVariants,
                associatedTypes: [],
                methods: loweredMethods + loweredOpMethods,
                operators: []
            )
        }
    }

    private static func checkObjectDeclStmt(
        visibility vis: LilaVisibility,
        annotations: LilaAnnotations,
        isSynchronized: Bool,
        isIsolated: Bool,
        name: String,
        originalMethods: [LilaObjectMethod],
        originalOperators: [LilaOperatorDecl],
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        let scopeIdx = ctx.env.scopes.count - 1
        guard let def = ctx.env.scopes[scopeIdx].objects[name] else {
            throw LilaCompileError.undefinedType(name)
        }
        let objDefault = annotations.effectiveEffects(default: LilaEffectSet.none)
        let objIsPure = annotations.isPure
        return try ctx.withSavedState { ctx -> LilaStmt? in
            ctx.resetStatementWhereState()
            ctx.currentStrictness = ctx.declStrictness[name] ?? ctx.currentStrictness
            if ctx.env.stdlibCanonicalNames.contains(name) {
                ctx.isInsideStdlib = true
            }
            if name.hasPrefix(LilaStdlibNames.threadsPrefix) {
                ctx.isInsideStdThreadsModule = true
            }
            if !def.typeParams.isEmpty {
                for tp in def.typeParams { ctx.activeTypeParams[tp.name] = tp.activeEntry }
            }
            let selfType: LilaType = def.typeParams.isEmpty
                ? .custom(name)
                : .generic(name: name, args: def.typeParams.map { .custom($0.name) })
            ctx.currentAssociatedTypes = def.associatedTypes
            ctx.isInComptimeContext = false

            var pushedObjWhere = false
            var objWhereScopeIdx = -1
            if !def.whereDecls.isEmpty {
                ctx.env.pushScope()
                pushedObjWhere = true
                objWhereScopeIdx = ctx.env.scopes.count - 1
                ctx.whereCheckContext = WhereCheckContext(
                    enclosingDisplayName: name,
                    enclosingAllowedEffects: objDefault,
                    enclosingIsPure: objIsPure
                )
                ctx.whereCaptureGuard = WhereCaptureGuard(
                    minAllowedScopeDepth: objWhereScopeIdx,
                    enclosingDisplayName: name
                )
                let savedTPs = ctx.activeTypeParams
                ctx.activeTypeParams = [:]
                let loweredWhere = try checkStatementListWithDeclarations(
                    def.whereDecls,
                    isTopLevelProgram: false,
                    isInteractiveRoot: false,
                    ctx: &ctx
                )
                ctx.activeTypeParams = savedTPs
                ctx.whereCheckContext = nil
                ctx.whereCaptureGuard = nil
                let whereInternalMonos = ctx.emittedMonoDeclsByDepth.removeValue(forKey: objWhereScopeIdx) ?? []
                let wScope = ctx.env.scopes[objWhereScopeIdx]
                ctx.env.objectWhereScopes[name] = wScope
                for (sName, sDef) in wScope.structs where sDef.typeParams.isEmpty {
                    ctx.env.instantiatedStructs[sName] = sDef
                }
                for (uName, uDef) in wScope.unions where uDef.typeParams.isEmpty {
                    ctx.env.instantiatedUnions[uName] = uDef
                }
                for (oName, oDef) in wScope.objects where oDef.typeParams.isEmpty {
                    ctx.env.instantiatedObjects[oName] = oDef
                }
                for (nName, nDef) in wScope.newtypes {
                    ctx.env.persistedNewtypes[nName] = nDef
                }
                for (_, fSig) in wScope.functions where fSig.typeParams.isEmpty && !fSig.params.contains(where: \.isComptime) {
                    ctx.env.instantiatedFunctions[fSig.canonicalName] = fSig
                    if fSig.isComptime, ctx.env.comptimeFunctions[fSig.canonicalName] == nil {
                        ctx.env.comptimeFunctions[fSig.canonicalName] = fSig
                    }
                }
                ctx.emittedMonoDeclsByDepth[0, default: []].append(contentsOf: whereInternalMonos)
                ctx.emittedMonoDeclsByDepth[0, default: []].append(contentsOf: loweredWhere)
            }
            defer {
                if pushedObjWhere {
                    _ = ctx.emittedMonoDeclsByDepth.removeValue(forKey: objWhereScopeIdx)
                    ctx.popScope()
                }
            }

            ctx.env.pushScope()
            defer { ctx.popScope() }
            bindComptimeParams(def.typeParams, scopeIdx: ctx.env.scopes.count - 1, ctx: &ctx)

            var loweredFields: [LilaObjectField] = []
            for field in def.fields {
                var loweredDefault: LilaExpr? = nil
                if let defaultExpr = field.defaultValue {
                    let fieldInitKey = "fieldInit:\(def.callGraphID).\(field.name)"
                    ctx.currentCallableKey = fieldInitKey
                    ctx.isInsideSyncContext = def.isSynchronized
                    ctx.currentSyncObjectName = nil
                    if def.isSynchronized {
                        ctx.env.syncCallGraph.registerSyncContextNode(fieldInitKey, displayName: "\(name).\(field.name)")
                    } else {
                        ctx.env.syncCallGraph.setDisplayName("\(name).\(field.name)", for: fieldInitKey)
                    }
                    ctx.currentObjectType = nil
                    ctx.currentSelfType = nil
                    ctx.selfMode = nil
                    ctx.currentIsolatedObjectName = def.isIsolated ? name : nil
                    ctx.isInIsolatedMutableContext = def.isIsolated
                    ctx.initState = nil
                    ctx.activeLoopInitCheck = nil
                    ctx.isInStructDeinit = false
                    ctx.currentAllowedEffects = .none
                    ctx.currentIsPure = !def.isSynchronized
                    let expectedDefaultType = field.type.pointeeType ?? field.type
                    let (checkedDefault, defaultType, defaultIsolation) = try checkExprFull(defaultExpr, expectedType: expectedDefaultType, ctx: &ctx)
                    if let origin = defaultIsolation {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be used as default initializer for field '\(name).\(field.name)'"
                        )
                    }
                    let (finalDefault, _, _) = try checkAndLowerPointerValueTransfer(
                        rawValueExpr: defaultExpr,
                        loweredValue: checkedDefault,
                        inferredType: defaultType,
                        targetType: field.type,
                        isMutableBinding: field.isMutable,
                        contextDesc: "default initializer for field '\(name).\(field.name)'",
                        ctx: &ctx
                    )
                    loweredDefault = finalDefault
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
                let initKey = "init:\(def.callGraphID)"
                ctx.currentCallableKey = initKey
                ctx.isInsideSyncContext = def.isSynchronized
                ctx.currentSyncObjectName = def.isSynchronized ? name : nil
                if def.isSynchronized {
                    ctx.env.syncCallGraph.registerSyncContextNode(initKey, displayName: "\(name).init")
                } else {
                    ctx.env.syncCallGraph.setDisplayName("\(name).init", for: initKey)
                }
                ctx.currentReturnType = .void
                ctx.currentObjectType = name
                ctx.currentSelfType = selfType
                ctx.selfMode = .initializing
                ctx.currentIsolatedObjectName = def.isIsolated ? name : nil
                ctx.isInIsolatedMutableContext = def.isIsolated
                ctx.activeBorrowLocks = []
                ctx.lastExprProvenance = []
                ctx.currentCallableLifetime = nil
                ctx.isInStructDeinit = false
                ctx.loopDepth = 0
                ctx.isInComptimeBlockOrExpr = false
                ctx.currentIsPure = initDef.annotations.isPure || objIsPure
                ctx.currentAllowedEffects = ctx.currentIsPure ? .none : initDef.annotations.effectiveEffects(default: objDefault)
                let defaultInitFields = Set(def.fields.filter { $0.defaultValue != nil }.map(\.name))
                let initStateVal = InitDefiniteState(
                    objectName: name,
                    allFieldNames: def.fields.map(\.name),
                    letFieldNames: Set(def.fields.filter { !$0.isMutable }.map(\.name)),
                    definitelyInitialized: defaultInitFields,
                    maybeAssignedLetFields: []
                )
                let loweredInitBody: [LilaStmt]
                let finalInitState: InitDefiniteState?
                if !initDef.whereDecls.isEmpty {
                    (loweredInitBody, finalInitState) = try checkCallableBodyWithWhere(
                        whereDecls: initDef.whereDecls,
                        body: initDef.body,
                        enclosingDisplayName: "\(name).init",
                        enclosingParams: initDef.params,
                        enclosingReturnType: .void,
                        enclosingAllowedEffects: ctx.currentAllowedEffects,
                        enclosingIsPure: ctx.currentIsPure,
                        enclosingInitState: initStateVal,
                        enclosingSelfMode: .initializing,
                        discardEmittedDecls: !def.typeParams.isEmpty,
                        ctx: &ctx
                    )
                    ctx.initState = nil
                    ctx.activeLoopInitCheck = nil
                } else {
                    ctx.initState = initStateVal
                    ctx.activeLoopInitCheck = nil
                    ctx.env.pushScope()
                    defer {
                        ctx.popScope()
                        ctx.initState = nil
                        ctx.activeLoopInitCheck = nil
                    }
                    let initScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentCallableScopeDepth = initScopeIdx
                    ctx.currentParamNames = Set(initDef.params.map(\.name))
                    ctx.currentParamScopeDepth = initScopeIdx
                    for param in initDef.params {
                        let isLocal = param.type.pointerKind?.isLocal ?? false
                        ctx.env.scopes[initScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                        ctx.strictness.registerParameter(
                            scopeDepth: initScopeIdx,
                            name: param.name,
                            callable: "\(name).init",
                            type: param.type,
                            level: ctx.currentStrictness
                        )
                    }
                    loweredInitBody = try checkStatementList(initDef.body, ctx: &ctx)
                    finalInitState = ctx.initState
                }
                if !branchAlwaysExits(initDef.body), let missing = finalInitState?.firstUninitializedField() {
                    throw LilaCompileError.uninitializedField(type: name, field: missing)
                }
                let erasedInitParams = initDef.params.map {
                    LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
                }
                loweredInit = LilaObjectInit(
                    annotations: initDef.annotations,
                    visibility: initDef.visibility,
                    params: erasedInitParams,
                    body: loweredInitBody
                )
            }

            var loweredDeinit: LilaObjectDeinit? = nil
            if let deinitDef = def.deinitDecl {
                let deinitKey = "deinit:\(def.callGraphID)"
                ctx.currentCallableKey = deinitKey
                ctx.isInsideSyncContext = false
                ctx.currentSyncObjectName = nil
                ctx.env.syncCallGraph.setDisplayName("\(name).deinit", for: deinitKey)
                ctx.currentReturnType = .void
                ctx.currentObjectType = name
                ctx.currentSelfType = selfType
                ctx.selfMode = .deinitializing
                ctx.currentIsolatedObjectName = def.isIsolated ? name : nil
                ctx.isInIsolatedMutableContext = def.isIsolated
                ctx.initState = nil
                ctx.activeLoopInitCheck = nil
                ctx.movedVariables = []
                ctx.activeLoopMovedCheck = nil
                ctx.activeBorrowLocks = []
                ctx.lastExprProvenance = []
                ctx.currentCallableLifetime = nil
                ctx.isInStructDeinit = false
                ctx.enclosingLocalSelfContext = false
                ctx.loopDepth = 0
                ctx.isInComptimeBlockOrExpr = false
                ctx.currentIsPure = deinitDef.annotations.isPure || objIsPure
                ctx.currentAllowedEffects = ctx.currentIsPure ? .none : deinitDef.annotations.effectiveEffects(default: objDefault)
                let loweredDeinitBody: [LilaStmt]
                if !deinitDef.whereDecls.isEmpty {
                    (loweredDeinitBody, _) = try checkCallableBodyWithWhere(
                        whereDecls: deinitDef.whereDecls,
                        body: deinitDef.body,
                        enclosingDisplayName: "\(name).deinit",
                        enclosingParams: [],
                        enclosingReturnType: .void,
                        enclosingAllowedEffects: ctx.currentAllowedEffects,
                        enclosingIsPure: ctx.currentIsPure,
                        enclosingSelfMode: .deinitializing,
                        discardEmittedDecls: !def.typeParams.isEmpty,
                        ctx: &ctx
                    )
                } else {
                    ctx.env.pushScope()
                    defer { ctx.popScope() }
                    let dScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentCallableScopeDepth = dScopeIdx
                    ctx.currentParamNames = []
                    ctx.currentParamScopeDepth = dScopeIdx
                    loweredDeinitBody = try checkStatementList(deinitDef.body, ctx: &ctx)
                }
                loweredDeinit = LilaObjectDeinit(annotations: deinitDef.annotations, body: loweredDeinitBody)
            }

            var loweredMethods: [LilaObjectMethod] = []
            for rawMethod in originalMethods {
                guard let methodDef = def.methods[rawMethod.name] else { continue }
                let methodKey = "method:\(def.callGraphID).\(methodDef.name)"
                ctx.currentCallableKey = methodKey
                ctx.isInsideSyncContext = def.isSynchronized
                ctx.currentSyncObjectName = def.isSynchronized ? name : nil
                if def.isSynchronized {
                    ctx.env.syncCallGraph.registerSyncContextNode(methodKey, displayName: "\(name).\(methodDef.name)")
                } else {
                    ctx.env.syncCallGraph.setDisplayName("\(name).\(methodDef.name)", for: methodKey)
                }
                ctx.currentReturnType = methodDef.returnType
                ctx.currentObjectType = name
                ctx.currentSelfType = selfType
                ctx.selfMode = methodDef.isMutating ? .mutating : .readOnly
                ctx.currentIsolatedObjectName = def.isIsolated ? name : nil
                ctx.isInIsolatedMutableContext = def.isIsolated && methodDef.isMutating
                ctx.initState = nil
                ctx.activeLoopInitCheck = nil
                ctx.movedVariables = []
                ctx.activeLoopMovedCheck = nil
                ctx.activeBorrowLocks = []
                ctx.lastExprProvenance = []
                ctx.currentCallableLifetime = effectiveLifetimeSources(
                    explicit: methodDef.annotations.lifetime,
                    isMethod: true,
                    isMutatingMethod: methodDef.isMutating,
                    returnType: methodDef.returnType,
                    env: ctx.env,
                    activeTypeParams: ctx.activeTypeParams
                )
                ctx.isInStructDeinit = false
                ctx.loopDepth = 0
                ctx.isInComptimeBlockOrExpr = false
                ctx.currentIsPure = methodDef.annotations.isPure || objIsPure
                ctx.currentAllowedEffects = ctx.currentIsPure ? .none : methodDef.annotations.effectiveEffects(default: objDefault)
                ctx.currentMethodMutatedSelf = false
                let loweredBody: [LilaStmt]
                if !methodDef.whereDecls.isEmpty {
                    (loweredBody, _) = try checkCallableBodyWithWhere(
                        whereDecls: methodDef.whereDecls,
                        body: methodDef.body,
                        enclosingDisplayName: "\(name).\(methodDef.name)",
                        enclosingParams: methodDef.params,
                        enclosingReturnType: methodDef.returnType,
                        enclosingAllowedEffects: ctx.currentAllowedEffects,
                        enclosingIsPure: ctx.currentIsPure,
                        enclosingSelfMode: ctx.selfMode,
                        discardEmittedDecls: !def.typeParams.isEmpty,
                        ctx: &ctx
                    )
                } else {
                    ctx.env.pushScope()
                    defer { ctx.popScope() }
                    let mScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentCallableScopeDepth = mScopeIdx
                    ctx.currentParamNames = Set(methodDef.params.map(\.name))
                    ctx.currentParamScopeDepth = mScopeIdx
                    for param in methodDef.params {
                        let isLocal = param.type.pointerKind?.isLocal ?? false
                        ctx.env.scopes[mScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                        ctx.strictness.registerParameter(
                            scopeDepth: mScopeIdx,
                            name: param.name,
                            callable: "\(name).\(methodDef.name)",
                            type: param.type,
                            level: ctx.currentStrictness
                        )
                    }
                    loweredBody = try checkStatementList(methodDef.body, ctx: &ctx)
                }
                try enforceDefiniteReturn(body: loweredBody, returnType: methodDef.returnType, callableName: "\(name).\(methodDef.name)")
                if methodDef.isMutating {
                    let reqMut = typespecRequiresMutatingMethod(
                        conformances: def.conformances,
                        methodName: methodDef.name,
                        selfType: selfType,
                        assocMap: allAssociatedTypes(for: selfType, ctx: ctx),
                        ctx: ctx
                    )
                    ctx.strictness.checkMutatingMethodSelfUsage(
                        methodName: methodDef.name,
                        objectName: name,
                        didMutateSelf: ctx.currentMethodMutatedSelf,
                        requiresMutatingViaTypespec: reqMut,
                        level: ctx.currentStrictness,
                        suppress: ctx.isCheckingMonomorphizedCopy
                    )
                }
                let erasedParams = methodDef.params.map {
                    LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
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
                let opKey = "op:\(def.callGraphID).\(opDef.op.mangledName)"
                ctx.currentCallableKey = opKey
                ctx.isInsideSyncContext = false
                ctx.currentSyncObjectName = nil
                ctx.env.syncCallGraph.setDisplayName("\(name).operator \(opDef.op.rawValue)", for: opKey)
                ctx.currentReturnType = opDef.returnType
                ctx.currentObjectType = name
                ctx.currentSelfType = selfType
                ctx.selfMode = nil
                ctx.currentIsolatedObjectName = nil
                ctx.isInIsolatedMutableContext = false
                ctx.initState = nil
                ctx.activeLoopInitCheck = nil
                ctx.movedVariables = []
                ctx.activeLoopMovedCheck = nil
                ctx.activeBorrowLocks = []
                ctx.lastExprProvenance = []
                ctx.currentCallableLifetime = nil
                ctx.isInStructDeinit = false
                ctx.loopDepth = 0
                ctx.isInComptimeBlockOrExpr = false
                ctx.currentIsPure = opDef.annotations.isPure || objIsPure
                ctx.currentAllowedEffects = ctx.currentIsPure ? .none : opDef.annotations.effectiveEffects(default: objDefault)
                let loweredBody: [LilaStmt]
                if !opDef.whereDecls.isEmpty {
                    (loweredBody, _) = try checkCallableBodyWithWhere(
                        whereDecls: opDef.whereDecls,
                        body: opDef.body,
                        enclosingDisplayName: "\(name).operator \(opDef.op.rawValue)",
                        enclosingParams: opDef.params,
                        enclosingReturnType: opDef.returnType,
                        enclosingAllowedEffects: ctx.currentAllowedEffects,
                        enclosingIsPure: ctx.currentIsPure,
                        discardEmittedDecls: !def.typeParams.isEmpty,
                        ctx: &ctx
                    )
                } else {
                    ctx.env.pushScope()
                    defer { ctx.popScope() }
                    let oScopeIdx = ctx.env.scopes.count - 1
                    ctx.currentCallableScopeDepth = oScopeIdx
                    ctx.currentParamNames = Set(opDef.params.map(\.name))
                    ctx.currentParamScopeDepth = oScopeIdx
                    for param in opDef.params {
                        let isLocal = param.type.pointerKind?.isLocal ?? false
                        ctx.env.scopes[oScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                        ctx.strictness.registerParameter(
                            scopeDepth: oScopeIdx,
                            name: param.name,
                            callable: "\(name).operator \(opDef.op.rawValue)",
                            type: param.type,
                            level: ctx.currentStrictness
                        )
                    }
                    loweredBody = try checkStatementList(opDef.body, ctx: &ctx)
                }
                try enforceDefiniteReturn(body: loweredBody, returnType: opDef.returnType, callableName: "\(name).operator \(opDef.op.rawValue)")
                if def.typeParams.isEmpty {
                    loweredOpMethods.append(lowerObjectOperatorToMethod(opDef, selfType: selfType, env: ctx.env, checkedBody: loweredBody))
                }
            }

            if !def.typeParams.isEmpty {
                return nil
            }
            return .objectDecl(
                visibility: vis,
                annotations: annotations,
                isSynchronized: isSynchronized,
                isIsolated: isIsolated,
                isLocal: def.isLocal,
                name: name,
                typeParams: [],
                conformances: [],
                associatedTypes: [],
                fields: loweredFields,
                initializer: loweredInit,
                deinitDecl: loweredDeinit,
                methods: loweredMethods + loweredOpMethods,
                operators: [],
                whereDecls: []
            )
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

    private static func conformsToContiguous(_ type: LilaType, mutable: Bool, ctx: CheckContext) -> Bool {
        if containsSyncPtr(type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) != nil {
            return false
        }
        var base = unwrapPointerPointee(type)
        while case .localComposite(let inner) = base { base = inner }
        let targetSpec = mutable ? LilaStdlibNames.mutContiguous : LilaStdlibNames.contiguous
        if case .custom(let name) = base, let boundOpt = ctx.activeTypeParams[name], let bound = boundOpt {
            func exprImplies(_ expr: LilaTypespecExpr) -> Bool {
                switch expr {
                case .named(let sName, _):
                    if sName == targetSpec { return true }
                    if let def = ctx.env.lookupTypespec(sName), let body = def.body {
                        return exprImplies(body)
                    }
                    return false
                case .intersection(let l, let r):
                    return exprImplies(l) || exprImplies(r)
                default:
                    return false
                }
            }
            return exprImplies(bound)
        }
        return !findConformanceTypeArgs(of: base, to: targetSpec, ctx: ctx).isEmpty
    }

    private static func checkForEachLoop(
        varName: String,
        mode: LilaForEachMode,
        collectionExpr: LilaExpr,
        body: [LilaStmt],
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        ctx.lastExprProvenance = []
        let (checkedColl, collType, collIsolation) = try checkExprFull(collectionExpr, expectedType: nil, ctx: &ctx)
        let collProvenance = ctx.lastExprProvenance

        var baseCollType = unwrapPointerPointee(collType)
        while case .localComposite(let inner) = baseCollType { baseCollType = inner }
        if case .generic(let rBaseName, let rArgs) = baseCollType,
           (rBaseName == LilaStdlibNames.range || rBaseName == LilaStdlibNames.closedRange),
           let rangeElemType = rArgs.first {
            if mode != .value {
                throw LilaCompileError.pointerError("cannot use 'for \(mode == .localMutBorrow ? "local mut" : "local")' over scalar range '\(baseCollType.descriptionName)'"
                )
            }
            let rangeVar = ctx.env.freshCanonicalName(for: "$__iter_range")
            ctx.env.pushScope()
            let outerScopeIdx = ctx.env.scopes.count - 1
            ctx.env.scopes[outerScopeIdx].variables[rangeVar] = CheckedVarBinding(type: collType, isMutable: false)
            let checkedStartAccess: LilaExpr
            let checkedEndAccess: LilaExpr
            do {
                (checkedStartAccess, _) = try checkExpr(
                    .memberAccess(target: .variable(rangeVar), member: "start"),
                    expectedType: rangeElemType,
                    ctx: &ctx
                )
                (checkedEndAccess, _) = try checkExpr(
                    .memberAccess(target: .variable(rangeVar), member: "end"),
                    expectedType: rangeElemType,
                    ctx: &ctx
                )
            } catch {
                ctx.popScope()
                throw error
            }
            let beforeLoop = ctx.movedVariables
            let savedLoopCheck = ctx.activeLoopMovedCheck
            let beforeLoopUnexamined = ctx.strictness.unexaminedResults
            let savedLoopBodyDepth = ctx.currentLoopBodyScopeDepth
            let beforeInitState = ctx.initState
            let savedLoopInitCheck = ctx.activeLoopInitCheck
            let beforeLoopInv = snapshotInvocationVarStates(in: ctx.env)
            if let initBefore = beforeInitState {
                ctx.activeLoopInitCheck = (baselineMaybeLet: initBefore.maybeAssignedLetFields, baselineDefInit: initBefore.definitelyInitialized)
            }
            ctx.env.pushScope()
            let bodyScopeIdx = ctx.env.scopes.count - 1
            ctx.env.scopes[bodyScopeIdx].variables[varName] = CheckedVarBinding(type: rangeElemType, isMutable: false)
            ctx.strictness.registerLocal(
                scopeDepth: bodyScopeIdx,
                name: varName,
                isMutable: false,
                isEntryGlobal: false,
                type: rangeElemType,
                level: ctx.currentStrictness,
                trackUnexaminedResult: false
            )
            ctx.loopDepth += 1
            ctx.currentLoopBodyScopeDepth = bodyScopeIdx
            ctx.activeLoopMovedCheck = (bodyScopeDepth: bodyScopeIdx, baseline: beforeLoop)
            let loweredBody: [LilaStmt]
            do {
                loweredBody = try checkStatementList(body, ctx: &ctx)
            } catch {
                ctx.currentLoopBodyScopeDepth = savedLoopBodyDepth
                ctx.activeLoopMovedCheck = savedLoopCheck
                ctx.activeLoopInitCheck = savedLoopInitCheck
                ctx.loopDepth -= 1
                ctx.popScope()
                ctx.popScope()
                throw error
            }
            ctx.currentLoopBodyScopeDepth = savedLoopBodyDepth
            ctx.activeLoopMovedCheck = savedLoopCheck
            ctx.activeLoopInitCheck = savedLoopInitCheck
            ctx.loopDepth -= 1
            ctx.popScope()
            ctx.popScope()
            ctx.strictness.unexaminedResults = beforeLoopUnexamined.union(
                ctx.strictness.unexaminedResults.filter { $0.scopeDepth < bodyScopeIdx }
            )
            degradeLoopInvocationStates(before: beforeLoopInv, into: &ctx.env)
            let afterBody = ctx.movedVariables.filter { $0.scopeDepth < bodyScopeIdx }
            let newlyMovedOuter = afterBody.subtracting(beforeLoop)
            if let movedKey = newlyMovedOuter.sorted(by: { $0.name < $1.name }).first,
               !branchAlwaysExits(body) {
                throw LilaCompileError.pointerError("variable '\(movedKey.name)' declared outside loop cannot be moved via 'take' inside the loop without reassignment before the end of the iteration"
                )
            }
            if var initBefore = beforeInitState, let initAfter = ctx.initState {
                let newlyAssignedLet = initAfter.maybeAssignedLetFields.subtracting(initBefore.maybeAssignedLetFields)
                if !branchAlwaysExits(body), let letField = newlyAssignedLet.sorted().first {
                    throw LilaCompileError.cannotAssignToImmutableField(type: initBefore.objectName, field: letField)
                }
                initBefore.maybeAssignedLetFields = initAfter.maybeAssignedLetFields
                ctx.initState = initBefore
            }
            ctx.movedVariables = beforeLoop.union(afterBody)
            return .ifElse(
                cond: .boolean(true),
                thenBranch: [
                    .letDecl(name: rangeVar, type: ctx.env.eraseToRuntimeType(collType), value: checkedColl),
                    .forRangeLoop(
                        varName: varName,
                        start: checkedStartAccess,
                        end: checkedEndAccess,
                        isInclusive: (rBaseName == LilaStdlibNames.closedRange),
                        body: loweredBody
                    )
                ],
                elseBranch: nil
            )
        }

        if mode != .value {
            if let syncHit = containsSyncPtr(collType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                throw LilaCompileError.pointerError(
                    "cannot borrow elements of '\(collType.descriptionName)' (containing '\(syncHit)') in '\(mode == .localMutBorrow ? "for mut" : "for view")'"
                )
            }
            if pathTraversesMultipleMutOrLocalMultiple(collectionExpr, ctx: ctx) {
                throw LilaCompileError.pointerError("cannot derive a borrowed view through read-only pointer in '\(mode == .localMutBorrow ? "for mut" : "for view")'"
                )
            }
            guard conformsToContiguous(collType, mutable: mode == .localMutBorrow, ctx: ctx) else {
                let reqName = (mode == .localMutBorrow) ? "MutContiguous<T>" : "Contiguous<T>"
                var disp = unwrapPointerPointee(collType)
                while case .localComposite(let inner) = disp { disp = inner }
                throw LilaCompileError.pointerError("'\(mode == .localMutBorrow ? "for mut" : "for view")' requires explicit conformance to '\(reqName)', found '\(disp.descriptionName)'"
                )
            }
        }
        if mode == .localMutBorrow {
            guard isAddressablePath(collectionExpr, ctx: ctx) else {
                throw LilaCompileError.pointerError("cannot mutably borrow elements of a temporary expression in 'for mut'"
                )
            }
            guard isAddressablePathMutable(collectionExpr, ctx: ctx) == .ordinaryVar else {
                throw LilaCompileError.pointerError("cannot mutably borrow elements of read-only '\(collType.descriptionName)' in 'for mut'"
                )
            }
        }

        let iterPath = resolveAccessPath(for: checkedColl, ctx: ctx) ?? resolveAccessPath(for: collectionExpr, ctx: ctx)
        if let iterPath {
            try checkBorrowLocks(accessing: iterPath, through: collectionExpr, isWrite: mode == .localMutBorrow, ctx: ctx)
        }
        for root in collProvenance where root.path.rootScopeDepth != tempRootDepth {
            try checkBorrowLocks(accessing: root.path, through: collectionExpr, isWrite: mode == .localMutBorrow, ctx: ctx)
        }

        func canBorrowInPlace(_ e: LilaExpr) -> Bool {
            switch e {
            case .variable, .selfRef:
                return true
            case .memberAccess(let inner, _):
                return canBorrowInPlace(inner)
            default:
                return false
            }
        }
        let borrowInPlace = canBorrowInPlace(collectionExpr)
            && (collType.isPointer || isNonCopyable(collType, ctx: ctx) || collIsolation != nil || mode != .value)
        let finalColl: LilaExpr
        if borrowInPlace {
            finalColl = checkedColl
        } else {
            if let origin = collIsolation {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be copied into a 'for..in' loop"
                )
            }
            (finalColl, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: collectionExpr,
                loweredValue: checkedColl,
                inferredType: collType,
                targetType: nil,
                isMutableBinding: false,
                contextDesc: "for..in collection",
                ctx: &ctx
            )
        }
        let collVar = ctx.env.freshCanonicalName(for: "$__iter_coll")
        let lenVar = ctx.env.freshCanonicalName(for: "$__iter_len")
        let idxVar = ctx.env.freshCanonicalName(for: "$__iter_idx")

        ctx.env.pushScope()
        let outerScopeIdx = ctx.env.scopes.count - 1
        if !borrowInPlace {
            ctx.env.scopes[outerScopeIdx].variables[collVar] = CheckedVarBinding(
                type: collType,
                isMutable: false,
                localProvenance: collProvenance
            )
        }
        let iterTargetExpr: LilaExpr = borrowInPlace ? collectionExpr : .variable(collVar)

        let checkedCountCall: LilaExpr
        let countType: LilaType
        do {
            (checkedCountCall, countType) = try checkExpr(
                .methodCall(target: iterTargetExpr, method: "count", args: []),
                expectedType: .int64,
                ctx: &ctx
            )
        } catch {
            ctx.popScope()
            throw error
        }
        guard countType == .int64 else {
            ctx.popScope()
            throw LilaCompileError.typeMismatch(expected: "Int64", actual: countType.descriptionName)
        }

        ctx.env.scopes[outerScopeIdx].variables[lenVar] = CheckedVarBinding(type: .int64, isMutable: false)
        ctx.env.scopes[outerScopeIdx].variables[idxVar] = CheckedVarBinding(type: .int64, isMutable: false)

        let elemMethodName: String = {
            switch mode {
            case .value: return "get"
            case .localBorrow: return "at"
            case .localMutBorrow: return "atMut"
            }
        }()
        let checkedElemCall: LilaExpr
        let elemType: LilaType
        do {
            (checkedElemCall, elemType) = try checkExpr(
                .methodCall(target: iterTargetExpr, method: elemMethodName, args: [LilaCallArg(expr: .variable(idxVar))]),
                expectedType: nil,
                ctx: &ctx
            )
        } catch {
            ctx.popScope()
            throw error
        }
        if mode == .value {
            if let origin = collIsolation, !isCopyableAndPointerFree(elemType, ctx: ctx) {
                ctx.popScope()
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot expose element of type '\(elemType.descriptionName)' in 'for..in'"
                )
            }
            if isNonCopyable(elemType, ctx: ctx) {
                ctx.popScope()
                throw LilaCompileError.pointerError("cannot copy non-copyable element of type '\(elemType.descriptionName)' in 'for..in' loop"
                )
            }
        }

        let beforeLoop = ctx.movedVariables
        let savedLoopCheck = ctx.activeLoopMovedCheck
        let beforeLoopUnexamined = ctx.strictness.unexaminedResults
        let savedLoopBodyDepth = ctx.currentLoopBodyScopeDepth
        let beforeInitState = ctx.initState
        let savedLoopInitCheck = ctx.activeLoopInitCheck
        let beforeLoopInv = snapshotInvocationVarStates(in: ctx.env)
        if let initBefore = beforeInitState {
            ctx.activeLoopInitCheck = (baselineMaybeLet: initBefore.maybeAssignedLetFields, baselineDefInit: initBefore.definitelyInitialized)
        }
        ctx.env.pushScope()
        let bodyScopeIdx = ctx.env.scopes.count - 1
        let lockMode: BorrowLockMode = (mode == .localMutBorrow) ? .exclusive : .read
        var rawLockRoots: [ProvenanceRoot] = collProvenance.map {
            ProvenanceRoot(path: $0.path, mode: ($0.mode == .exclusive || lockMode == .exclusive) ? .exclusive : .read)
        }
        if let iterPath {
            rawLockRoots.append(ProvenanceRoot(path: iterPath, mode: lockMode))
        }
        let loopLockRoots = mergeProvenanceRoots(rawLockRoots)
        let elemProvenance: [ProvenanceRoot] = {
            if mode == .value { return [] }
            if borrowInPlace { return loopLockRoots }
            if !collProvenance.isEmpty { return loopLockRoots }
            return [ProvenanceRoot(path: AccessPath(rootScopeDepth: tempRootDepth, rootName: "<temp>", fields: []), mode: .read)]
        }()
        let elemIsolation: IsolationOrigin? = (mode != .value && collIsolation != nil && !isCopyableAndPointerFree(elemType, ctx: ctx))
            ? collIsolation
            : nil
        ctx.env.scopes[bodyScopeIdx].variables[varName] = CheckedVarBinding(
            type: elemType,
            isMutable: false,
            localProvenance: elemProvenance,
            isolationOrigin: elemIsolation
        )
        ctx.strictness.registerLocal(
            scopeDepth: bodyScopeIdx,
            name: varName,
            isMutable: false,
            isEntryGlobal: false,
            type: elemType,
            level: ctx.currentStrictness,
            trackUnexaminedResult: false
        )
        ctx.loopDepth += 1
        ctx.currentLoopBodyScopeDepth = bodyScopeIdx
        ctx.activeLoopMovedCheck = (bodyScopeDepth: bodyScopeIdx, baseline: beforeLoop)
        if let iterPath {
            ctx.iteratedPaths.append(iterPath)
        }
        let addedLoopLock = !loopLockRoots.isEmpty
        if addedLoopLock {
            ctx.activeBorrowLocks.append(
                ActiveBorrowLock(ownerScopeDepth: bodyScopeIdx, ownerVarName: varName, ownerPath: nil, roots: loopLockRoots)
            )
        }
        let loweredBody: [LilaStmt]
        do {
            loweredBody = try checkStatementList(body, ctx: &ctx)
        } catch {
            if addedLoopLock {
                ctx.activeBorrowLocks.removeAll { $0.ownerScopeDepth == bodyScopeIdx && $0.ownerVarName == varName }
            }
            if iterPath != nil {
                ctx.iteratedPaths.removeLast()
            }
            ctx.currentLoopBodyScopeDepth = savedLoopBodyDepth
            ctx.activeLoopMovedCheck = savedLoopCheck
            ctx.activeLoopInitCheck = savedLoopInitCheck
            ctx.loopDepth -= 1
            ctx.popScope()
            ctx.popScope()
            throw error
        }
        if addedLoopLock {
            ctx.activeBorrowLocks.removeAll { $0.ownerScopeDepth == bodyScopeIdx && $0.ownerVarName == varName }
        }
        if iterPath != nil {
            ctx.iteratedPaths.removeLast()
        }
        ctx.currentLoopBodyScopeDepth = savedLoopBodyDepth
        ctx.activeLoopMovedCheck = savedLoopCheck
        ctx.activeLoopInitCheck = savedLoopInitCheck
        ctx.loopDepth -= 1
        ctx.popScope()
        ctx.popScope()
        ctx.strictness.unexaminedResults = beforeLoopUnexamined.union(
            ctx.strictness.unexaminedResults.filter { $0.scopeDepth < bodyScopeIdx }
        )
        degradeLoopInvocationStates(before: beforeLoopInv, into: &ctx.env)

        let afterBody = ctx.movedVariables.filter { $0.scopeDepth < bodyScopeIdx }
        let newlyMovedOuter = afterBody.subtracting(beforeLoop)
        if let movedKey = newlyMovedOuter.sorted(by: { $0.name < $1.name }).first,
           !branchAlwaysExits(body) {
            throw LilaCompileError.pointerError("variable '\(movedKey.name)' declared outside loop cannot be moved via 'take' inside the loop without reassignment before the end of the iteration"
            )
        }
        if var initBefore = beforeInitState, let initAfter = ctx.initState {
            let newlyAssignedLet = initAfter.maybeAssignedLetFields.subtracting(initBefore.maybeAssignedLetFields)
            if !branchAlwaysExits(body), let letField = newlyAssignedLet.sorted().first {
                throw LilaCompileError.cannotAssignToImmutableField(type: initBefore.objectName, field: letField)
            }
            initBefore.maybeAssignedLetFields = initAfter.maybeAssignedLetFields
            ctx.initState = initBefore
        }
        ctx.movedVariables = beforeLoop.union(afterBody)

        let erasedCollType = ctx.env.eraseToRuntimeType(collType)
        let erasedElemType = ctx.env.eraseToRuntimeType(elemType)
        let loopStmt: LilaStmt = .forLoop(
            varName: idxVar,
            start: .int64(0),
            end: .binary(op: .subtract, lhs: .variable(lenVar), rhs: .int64(1)),
            body: [
                .letDecl(name: varName, type: erasedElemType, value: checkedElemCall),
            ] + loweredBody
        )
        let guardedLoop: LilaStmt = .ifElse(
            cond: .binary(op: .greaterThan, lhs: .variable(lenVar), rhs: .int64(0)),
            thenBranch: [loopStmt],
            elseBranch: nil
        )
        let thenStmts: [LilaStmt] = borrowInPlace
            ? [.letDecl(name: lenVar, type: .int64, value: checkedCountCall), guardedLoop]
            : [
                .letDecl(name: collVar, type: erasedCollType, value: finalColl),
                .letDecl(name: lenVar, type: .int64, value: checkedCountCall),
                guardedLoop,
            ]
        return .ifElse(
            cond: .boolean(true),
            thenBranch: thenStmts,
            elseBranch: nil
        )
    }

    private static func isInvocationType(_ type: LilaType) -> Bool {
        if case .pointer(_, .invocation) = type { return true }
        return false
    }

    private static func checkNoLocalInvocationEscape(_ rawExpr: LilaExpr, context: String, ctx: CheckContext) throws {
        if ctx.lastExprContainsLocalAccess {
            throw LilaCompileError.pointerError("invocation containing local access cannot escape into \(context)"
            )
        }
        let varName: String?
        switch rawExpr {
        case .variable(let n): varName = n
        case .take(.variable(let n)): varName = n
        default: varName = nil
        }
        if let n = varName,
           let binding = ctx.env.lookupVariable(n),
           isInvocationType(binding.type),
           binding.containsLocalAccess {
            throw LilaCompileError.pointerError("invocation containing local access cannot escape into \(context)"
            )
        }
    }

    private static func checkMutBorrowAlias(
        inner: LilaExpr,
        targetType: LilaType,
        varName: String,
        ctx: inout CheckContext
    ) throws -> (loweredVal: LilaExpr, targetType: LilaType, provenance: [ProvenanceRoot], isolation: IsolationOrigin?) {
        guard case .pointer(.local(isMutable: true), let targetPointee) = targetType else {
            throw LilaCompileError.pointerError(
                "'mut' borrow initializer for '\(varName)' requires explicit 'let \(varName): mut T' annotation"
            )
        }
        if case .subscriptAccess = inner {
            throw LilaCompileError.pointerError(
                "'mut' cannot borrow an array element via indexing 'a[i]'; use 'a.atMut(i)' instead"
            )
        }
        if case .selfRef = inner, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
            throw LilaCompileError.pointerError(
                "'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
            )
        }
        _ = try checkMutableLValue(inner, operation: .mutatingMethod("mut"), ctx: &ctx)
        if let path = resolveAccessPath(for: inner, ctx: ctx) {
            try checkBorrowLocks(accessing: path, through: inner, isWrite: true, ctx: ctx)
            if ctx.iteratedPaths.contains(where: { $0.overlaps(path) }) {
                throw LilaCompileError.pointerError(
                    "cannot mutably borrow '\(varName)' while iterating over its source in 'for..in'"
                )
            }
        }
        ctx.lastExprProvenance = []
        let (checkedInner, innerType, innerIso) = try checkExprFull(inner, expectedType: nil, ctx: &ctx)
        var prov = ctx.lastExprProvenance
        if let syncHit = containsSyncPtr(innerType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
            throw LilaCompileError.pointerError(
                "cannot create 'mut' borrow of type containing '\(syncHit)'"
            )
        }
        if innerType != targetPointee {
            guard case .pointer(let innerPK, let innerPointee) = innerType,
                  innerPK.isMutable,
                  innerPointee == targetPointee else {
                throw LilaCompileError.typeMismatch(
                    expected: targetType.descriptionName,
                    actual: LilaType.pointer(.local(isMutable: true), innerType).descriptionName
                )
            }
        }
        if let origin = innerIso {
            throw LilaCompileError.isolationError(
                "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be bound to 'mut' alias '\(varName)'"
            )
        }
        if let p = resolveAccessPath(for: inner, ctx: ctx) {
            prov.append(ProvenanceRoot(path: p, mode: .exclusive))
        }
        prov = mergeProvenanceRoots(prov)
        return (.mutBorrow(checkedInner), targetType, prov, nil)
    }

    static func checkOptionalTake(
        targetExpr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType) {
        if case .subscriptAccess = targetExpr {
            throw LilaCompileError.pointerError(
                "'take' cannot extract from array indexing 'a[i]'; store in a local 'var' slot or object field instead"
            )
        }
        if case .selfRef = targetExpr {
            if ctx.selfMode == .initializing || ctx.selfMode == .deinitializing {
                throw LilaCompileError.pointerError(
                    "'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")' via 'take'"
                )
            }
            throw LilaCompileError.pointerError("'take' cannot extract from 'self'")
        }
        if ctx.currentIsPure {
            throw LilaCompileError.pureViolation(reason: "pure function cannot extract via destructive 'take'")
        }

        ctx.lastExprProvenance = []
        let (checkedTarget, targetType, _) = try checkExprFull(targetExpr, expectedType: nil, ctx: &ctx)
        if case .pointer(let pk, let inner) = targetType, pk.isLocal && pk.isMutable,
           case .pointer(.single, _) = inner {
            throw LilaCompileError.pointerError(
                "'take' cannot extract from '\(targetType.descriptionName)'; wrap the slot in 'Optional<single \(inner.pointerKind?.isMutable == true ? "mut" : "const") ptr ...>' instead"
            )
        }

        let optType: LilaType
        if case .pointer(let pk, let inner) = targetType, pk.isLocal && pk.isMutable, isOptionalSinglePtr(inner) != nil {
            optType = inner
        } else if isOptionalSinglePtr(targetType) != nil {
            optType = targetType
        } else {
            throw LilaCompileError.pointerError(
                "'take' applies only to 'single (const | mut) ptr' variables and 'Optional<single (const | mut) ptr>' places, found '\(targetType.descriptionName)'"
            )
        }

        var validatedViaTakeParam = false
        if case .variable(let varName) = targetExpr,
           let (binding, depth) = ctx.env.lookupVariableWithDepth(varName),
           binding.isTakeParam {
            try checkWhereCaptureAllowed(name: varName, depth: depth, ctx: ctx)
            if ctx.closureCapturedVarNames.contains(varName) {
                throw LilaCompileError.closureError(
                    "'\(varName)' is captured by the closure and cannot be extracted via 'take' inside it"
                )
            }
            if let callableDepth = ctx.currentCallableScopeDepth, depth > 0 && depth < callableDepth {
                throw LilaCompileError.closureError(
                    "'\(varName)' is used in the closure or nested function but not in its capture list"
                )
            }
            try checkVariableAccessEffects(name: varName, depth: depth, binding: binding, isWrite: true, ctx: ctx)
            validatedViaTakeParam = true
        }
        if !validatedViaTakeParam {
            _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod("take"), ctx: &ctx)
        }

        if let recvPath = resolveAccessPath(for: targetExpr, ctx: ctx) {
            try checkBorrowLocks(accessing: recvPath, through: targetExpr, isWrite: true, ctx: ctx)
            if ctx.iteratedPaths.contains(where: { $0.overlaps(recvPath) }) {
                throw LilaCompileError.pointerError(
                    "cannot extract from 'Optional' via 'take' while iterating over it in 'for..in'"
                )
            }
        }
        try ensureIsolatedPtrAllowedInContext(optType, contextDesc: "'take'", ctx: ctx)
        ctx.lastExprProvenance = []
        return (.optionalTake(target: checkedTarget, unionType: optType), optType)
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
        if name != "_", ctx.env.scopes[scopeIdx].variables[name] != nil {
            throw LilaCompileError.duplicateVariable(name)
        }
        let resolvedAnnotation: LilaType? = try rawType.map { rawT in
            let r = try ctx.env.resolveType(rawT, activeTypeParams: ctx.activeTypeParams, allowInternalBuffer: ctx.isInsideStdlib)
            let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
            let assocResolved = try resolveAssociatedType(selfResolved, ctx: ctx)
            return try substituteType(assocResolved, map: [:], selfType: ctx.currentSelfType, ctx: ctx)
        }
        if let t = resolvedAnnotation {
            if t == .void || ctx.env.eraseToRuntimeType(t) == .void {
                throw LilaCompileError.voidVariable(name)
            }
            try forbidComptimeOnlyTypeAtRuntime(t, contextDesc: "variable '\(name)'", allowComptimeOnly: ctx.isInComptimeContext)
            try validatePointerType(t, position: .variable(name: name), isTake: false, ctx: ctx)
            try ensureTypeReady(t, ctx: &ctx)
            if let pk = t.pointerKind, pk.isLocal && isMutable {
                throw LilaCompileError.pointerError(
                    "local '\(pk.isMutable ? "mut" : "view")' borrow alias '\(name)' must be bound with 'let', not 'var'"
                )
            }
        }

        let loweredVal: LilaExpr
        let finalType: LilaType
        let localOrigin: AccessPath?
        var valProvenance: [ProvenanceRoot]
        let valIsolation: IsolationOrigin?
        let valInvOrigin: InvocationOrigin?
        let valContainsLocal: Bool
        let valIsAbstractComptime: Bool

        if case .mutBorrow(let innerExpr) = valueExpr {
            guard let mutTargetType = resolvedAnnotation, mutTargetType.pointerKind == .local(isMutable: true) else {
                throw LilaCompileError.pointerError(
                    "'mut' borrow initializer for '\(name)' requires explicit 'let \(name): mut T' annotation"
                )
            }
            if scopeIdx == 0 {
                throw LilaCompileError.pointerError("local borrow '\(name)' cannot be stored in a global variable")
            }
            let mutRes = try checkMutBorrowAlias(
                inner: innerExpr,
                targetType: mutTargetType,
                varName: name,
                ctx: &ctx
            )
            loweredVal = mutRes.loweredVal
            finalType = mutRes.targetType
            localOrigin = resolveAccessPath(for: innerExpr, ctx: ctx)
            valProvenance = mutRes.provenance
            valIsolation = mutRes.isolation
            valInvOrigin = nil
            valContainsLocal = true
            valIsAbstractComptime = false
        } else {
            let expectedExprType: LilaType? = {
                guard let ann = resolvedAnnotation else { return nil }
                if ann.pointerKind == .local(isMutable: true) {
                    return ann
                }
                return ann.pointeeType ?? ann
            }()
            ctx.lastExprProvenance = []
            let (checkedVal, inferredType, checkedIso) = try checkExprFull(valueExpr, expectedType: expectedExprType, ctx: &ctx)
            valProvenance = ctx.lastExprProvenance
            valIsolation = checkedIso
            let valIsInv = isInvocationType(inferredType)
            valInvOrigin = valIsInv ? ctx.lastExprInvocationOrigin : nil
            valContainsLocal = valIsInv ? ctx.lastExprContainsLocalAccess : false
            valIsAbstractComptime = valIsInv ? ctx.lastExprIsAbstractComptimeInvocation : false
            if resolvedAnnotation?.pointerKind == .local(isMutable: true),
               inferredType.pointerKind != .local(isMutable: true) {
                throw LilaCompileError.pointerError(
                    "initializing 'let \(name): mut ...' requires 'mut <place>' or a temporary 'mut' borrow on the right-hand side"
                )
            }
            if scopeIdx == 0 && valContainsLocal {
                throw LilaCompileError.pointerError("invocation containing local access cannot be stored in global variable '\(name)'"
                )
            }
            if scopeIdx == 0 && containsLocalType(inferredType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                throw LilaCompileError.pointerError("local view '\(inferredType.descriptionName)' cannot be stored in global variable '\(name)'"
                )
            }
            if case .selfRef = valueExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                )
            }
            if let origin = valIsolation, scopeIdx == 0 {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in global variable '\(name)'"
                )
            }
            let (transferredVal, transferredType, transferredOrigin) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: valueExpr,
                loweredValue: checkedVal,
                inferredType: inferredType,
                targetType: resolvedAnnotation,
                isMutableBinding: isMutable,
                contextDesc: "variable '\(name)'",
                ctx: &ctx
            )
            loweredVal = transferredVal
            finalType = transferredType
            localOrigin = transferredOrigin
            if let pk = finalType.pointerKind, pk.isLocal {
                if let originPath = localOrigin ?? resolveAccessPath(for: valueExpr, ctx: ctx) {
                    valProvenance.append(ProvenanceRoot(path: originPath, mode: pk.isMutable ? .exclusive : .read))
                }
                valProvenance = mergeProvenanceRoots(valProvenance)
            }
            if let origin = valIsolation {
                let isAllowedLocalViewAlias = finalType.pointerKind == .local(isMutable: false)
                if !isAllowedLocalViewAlias {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in variable '\(name)'"
                    )
                }
            }
            if resolvedAnnotation == nil {
                if finalType == .void || ctx.env.eraseToRuntimeType(finalType) == .void {
                    throw LilaCompileError.voidVariable(name)
                }
                try forbidComptimeOnlyTypeAtRuntime(finalType, contextDesc: "variable '\(name)'", allowComptimeOnly: ctx.isInComptimeContext)
            }
        }
        if scopeIdx == 0 {
            try forbidIsolatedPtrEverywhere(finalType, contextDesc: "global variable '\(name)'", ctx: ctx)
            recordVariableEscape(valueExpr, type: finalType, context: "global variable '\(name)'", ctx: &ctx)
        } else {
            try ensureIsolatedPtrAllowedInContext(finalType, contextDesc: "variable '\(name)'", ctx: ctx)
        }

        let storedInvOrigin: InvocationOrigin? = {
            if case .pointer(_, .invocation) = finalType {
                return valInvOrigin ?? .unknown(reason: "expression is not a statically known invocation")
            }
            return nil
        }()
        if name == "_" {
            if LilaStrictnessTracker.isResultType(finalType) {
                ctx.strictness.recordExplicitResultDiscard(
                    bindingName: "_",
                    level: ctx.currentStrictness,
                    suppress: ctx.isCheckingMonomorphizedCopy
                )
            }
        } else {
            ctx.env.scopes[scopeIdx].variables[name] = CheckedVarBinding(
                type: finalType,
                isMutable: isMutable,
                localOrigin: localOrigin,
                localProvenance: valProvenance,
                isolationOrigin: valIsolation,
                invocationOrigin: storedInvOrigin,
                containsLocalAccess: valContainsLocal,
                isAbstractComptimeInvocation: valIsAbstractComptime
            )
            if !valProvenance.isEmpty {
                ctx.activeBorrowLocks.append(ActiveBorrowLock(ownerScopeDepth: scopeIdx, ownerVarName: name, roots: valProvenance))
            }
            if case .intrinsicCall(let intrName, _, _) = loweredVal, intrName == "__bufTake" {
                ctx.bufTakeVariables.insert(VarKey(scopeDepth: scopeIdx, name: name))
            }
            if let origin = valIsolation {
                ctx.isolatedVariables[VarKey(scopeDepth: scopeIdx, name: name)] = origin
            }
            let isModuleConst: Bool
            if scopeIdx == 0, let tree = ctx.env.moduleTree, let info = tree.declVisibilityMap[name] {
                isModuleConst = (info.ownerModule != tree.entryModuleID)
            } else {
                isModuleConst = (scopeIdx == 0 && name.contains("$"))
            }
            if !isModuleConst {
                ctx.strictness.registerLocal(
                    scopeDepth: scopeIdx,
                    name: name,
                    isMutable: isMutable,
                    isEntryGlobal: (scopeIdx == 0),
                    type: finalType,
                    level: ctx.currentStrictness,
                    trackUnexaminedResult: (scopeIdx > 0)
                )
            }
        }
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
            if ctx.selfMode == nil {
                if ctx.closureCapturedPaths[["self"]] != nil {
                    throw LilaCompileError.closureError(
                        "cannot mutate captured value 'self'; closures in v1 may only mutate through an owned 'single mut ptr'"
                    )
                }
                if ctx.enclosingLocalSelfContext {
                    throw LilaCompileError.pointerError("nested function cannot capture 'self' from 'init' or 'deinit'"
                    )
                }
                if ctx.currentCallableScopeDepth != nil && ctx.currentSelfType != nil {
                    throw LilaCompileError.closureError(
                        "'self' is used in the closure or nested function but not in its capture list"
                    )
                }
            }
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
                if selfMode == .mutating {
                    ctx.currentMethodMutatedSelf = true
                }
                return LValueInfo(type: selfType, canAssignLetField: selfMode == .initializing)
            case .mutatingMethod(let method):
                guard selfMode != .readOnly else {
                    throw LilaCompileError.mutatingInNonMutatingMethod(member: method)
                }
                if ctx.currentIsPure {
                    throw LilaCompileError.pureViolation(reason: "pure function cannot call mutating method '\(method)' on 'self'")
                }
                if selfMode == .mutating {
                    ctx.currentMethodMutatedSelf = true
                }
                return LValueInfo(type: selfType, canAssignLetField: false)
            }

        case .variable(let name):
            guard let (binding, depth) = ctx.env.lookupVariableWithDepth(name) else {
                throw LilaCompileError.undefinedVariable(name)
            }
            try checkWhereCaptureAllowed(name: name, depth: depth, ctx: ctx)
            if ctx.isInStructDeinit, depth == ctx.structDeinitFieldScopeDepth, ctx.structDeinitFields.contains(name) {
                return try checkMutableLValue(.memberAccess(target: .selfRef, member: name), operation: operation, ctx: &ctx)
            }
            if depth == ctx.structDeinitFieldScopeDepth, ctx.structDeinitFields.contains(name), ctx.enclosingLocalSelfContext {
                throw LilaCompileError.pointerError("nested function cannot capture field '\(name)' of 'self' from 'deinit'"
                )
            }
            if let callableDepth = ctx.currentCallableScopeDepth, depth > 0 && depth < callableDepth {
                throw LilaCompileError.closureError(
                    "'\(name)' is used in the closure or nested function but not in its capture list"
                )
            }
            if ctx.movedVariables.contains(VarKey(scopeDepth: depth, name: name)) {
                throw LilaCompileError.pointerError("use of moved variable '\(name)' after 'take'")
            }
            if case .pointer(let ptrKind, let pointee) = binding.type {
                if ptrKind == .isolated {
                    guard ctx.isInIsolatedMutableContext else {
                        throw LilaCompileError.pointerError("cannot mutate through 'isolated ptr' inside a non-mutating method; declare the method 'mutating fn'"
                        )
                    }
                } else if !ptrKind.isMutable {
                    throw LilaCompileError.pointerError("cannot mutate through read-only pointer '\(name)' ('\(ptrKind.modifierDescription)')"
                    )
                }
                try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: true, ctx: ctx)
                try noteCapturedPointerMutation(name: name, ctx: &ctx)
                if case .pointer(let innerK, let innerPt) = pointee {
                    guard innerK.isMutable else {
                        throw LilaCompileError.pointerError("cannot mutate through read-only nested pointer '\(name)' ('\(innerK.modifierDescription)')"
                        )
                    }
                    return LValueInfo(type: innerPt, canAssignLetField: false)
                }
                return LValueInfo(type: pointee, canAssignLetField: false)
            }
            if ctx.closureCapturedVarNames.contains(name) {
                throw LilaCompileError.closureError(
                    "cannot mutate captured value '\(name)'; closures in v1 may only mutate through an owned 'single mut ptr'"
                )
            }
            guard binding.isMutable else {
                throw LilaCompileError.cannotAssignToImmutableVariable(name)
            }
            ctx.strictness.markVariableMutated(scopeDepth: depth, name: name)
            try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: true, ctx: ctx)
            return LValueInfo(type: binding.type, canAssignLetField: false)

        case .memberAccess(let innerTarget, let member):
            if let pathSegs = extractCapturePathSegments(target),
               isPathInCapturedPaths(pathSegs, ctx: ctx) {
                throw LilaCompileError.closureError(
                    "cannot mutate captured value '\(pathSegs.joined(separator: "."))'; closures in v1 may only mutate through an owned 'single mut ptr'"
                )
            }
            // Check if the field itself is a mutable pointer accessed through a read-only container
            let innerInfo: LValueInfo
            do {
                innerInfo = try checkMutableLValue(innerTarget, operation: operation, ctx: &ctx)
            } catch let outerErr {
                if ctx.selfMode == .readOnly && isPathRootedAtIsolatedSelfField(target, ctx: ctx) {
                    throw outerErr
                }
                if let (innerExpr, innerType) = try? checkExpr(innerTarget, expectedType: nil, ctx: &ctx) {
                    _ = innerExpr
                    let derefType = innerType.pointeeType ?? innerType
                    if let st = try? lookupCheckedStruct(for: derefType, ctx: &ctx),
                       let f = st.fields.first(where: { $0.name == member }),
                       case .pointer(let pKind, _) = f.type {
                        if case .single(isMutable: true) = pKind {
                            throw LilaCompileError.pointerError("cannot mutate through 'single mut ptr' field '\(member)' of read-only container"
                            )
                        }
                        if !pKind.isMutable {
                            throw LilaCompileError.pointerError("cannot mutate through read-only pointer field '\(member)' ('\(pKind.modifierDescription)')"
                            )
                        }
                        throw outerErr
                    }
                    if let obj = try? lookupCheckedObject(for: derefType, ctx: &ctx),
                       let f = obj.fields.first(where: { $0.name == member }),
                       case .pointer(let pKind, _) = f.type {
                        let isLiteralSelf: Bool
                        if case .selfRef = innerTarget { isLiteralSelf = true } else { isLiteralSelf = false }
                        if f.visibility == .isolated {
                            if !isLiteralSelf || ctx.currentObjectType != obj.name {
                                throw isolatedFieldAccessError(target: innerTarget, objName: obj.name, fieldName: member, ctx: ctx)
                            }
                        } else if f.visibility == .private && ctx.currentObjectType != obj.name {
                            throw LilaCompileError.inaccessibleMember(type: derefType.descriptionName, member: member)
                        }
                        if case .single(isMutable: true) = pKind {
                            throw LilaCompileError.pointerError("cannot mutate through 'single mut ptr' field '\(member)' of read-only container"
                            )
                        }
                        if !pKind.isMutable {
                            throw LilaCompileError.pointerError("cannot mutate through read-only pointer field '\(member)' ('\(pKind.modifierDescription)')"
                            )
                        }
                        throw outerErr
                    }
                }
                throw outerErr
            }
            if case .selfRef = innerTarget, let initState = ctx.initState, !initState.definitelyInitialized.contains(member) {
                throw LilaCompileError.uninitializedField(type: initState.objectName, field: member)
            }
            if isAbstractType(innerInfo.type, ctx: ctx) {
                let caps = capabilities(for: innerInfo.type, ctx: ctx)
                guard let fieldCap = caps.fields[member] else {
                    throw LilaCompileError.undefinedMember(type: innerInfo.type.descriptionName, member: member)
                }
                if case .pointer(let pKind, let pointee) = fieldCap.type {
                    guard pKind.isMutable else {
                        throw LilaCompileError.pointerError("cannot mutate through read-only pointer field '\(member)'"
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
                    if pKind == .isolated {
                        guard ctx.isInIsolatedMutableContext else {
                            throw LilaCompileError.pointerError("cannot mutate through 'isolated ptr' field '\(member)' inside a non-mutating method"
                            )
                        }
                    } else if !pKind.isMutable {
                        throw LilaCompileError.pointerError("cannot mutate through read-only pointer field '\(member)'"
                        )
                    }
                    return LValueInfo(type: pointee, canAssignLetField: false)
                }
                return LValueInfo(type: fieldDef.type, canAssignLetField: false)
            } else if let objDef = try lookupCheckedObject(for: innerInfo.type, ctx: &ctx) {
                guard let fieldDef = objDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: innerInfo.type.descriptionName, member: member)
                }
                let isLiteralSelf: Bool
                if case .selfRef = innerTarget { isLiteralSelf = true } else { isLiteralSelf = false }
                if fieldDef.visibility == .isolated {
                    if !isLiteralSelf || ctx.currentObjectType != objDef.name {
                        throw isolatedFieldAccessError(target: innerTarget, objName: objDef.name, fieldName: member, ctx: ctx)
                    }
                } else if fieldDef.visibility == .private && ctx.currentObjectType != objDef.name {
                    throw LilaCompileError.inaccessibleMember(type: innerInfo.type.descriptionName, member: member)
                }
                if case .pointer(let pKind, let pointee) = fieldDef.type {
                    if pKind == .isolated {
                        guard ctx.isInIsolatedMutableContext else {
                            throw LilaCompileError.pointerError("cannot mutate through 'isolated ptr' field '\(member)' inside a non-mutating method"
                            )
                        }
                    } else if !pKind.isMutable {
                        throw LilaCompileError.pointerError("cannot mutate through read-only pointer field '\(member)'"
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
            if let (_, exprType) = try? checkExpr(target, expectedType: nil, ctx: &ctx) {
                if case .pointer(.isolated, let pointee) = exprType {
                    guard ctx.isInIsolatedMutableContext else {
                        throw LilaCompileError.pointerError("cannot mutate through 'isolated ptr' inside a non-mutating method; declare the method 'mutating fn'"
                        )
                    }
                    return LValueInfo(type: pointee, canAssignLetField: false)
                }
                if case .pointer(.sync(isMutable: true), let pointee) = exprType {
                    return LValueInfo(type: pointee, canAssignLetField: false)
                }
                if case .pointer(let pk, let pointee) = exprType, pk.isLocal {
                    guard pk.isMutable else {
                        throw LilaCompileError.pointerError("cannot mutate through read-only '\(exprType.descriptionName)'"
                        )
                    }
                    if case .pointer(let innerK, let innerPt) = pointee {
                        guard innerK.isMutable else {
                            throw LilaCompileError.pointerError("cannot mutate through read-only nested pointer '\(innerK.modifierDescription)'"
                            )
                        }
                        return LValueInfo(type: innerPt, canAssignLetField: false)
                    }
                    return LValueInfo(type: pointee, canAssignLetField: false)
                }
            }
            switch operation {
            case .fieldAssignment:
                throw LilaCompileError.cannotMutateTemporary(method: "assignment")
            case .mutatingMethod(let method):
                throw LilaCompileError.cannotMutateTemporary(method: method)
            }
        }
    }

    // MARK: Expression Checking & Lowering

    static func isAbstractType(_ type: LilaType, ctx: CheckContext) -> Bool {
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

    private static func isFloatOrAbstractFloat(_ type: LilaType, ctx: CheckContext) -> Bool {
        if type.isFloat { return true }
        if isAbstractType(type, ctx: ctx) {
            return capabilities(for: type, ctx: ctx).isFloat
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
        case .unary(let op, let inner) where op == .negate || op == .bitNot:
            return isUntypedNumericExpr(inner)
        case .binary(let op, let lhs, let rhs):
            switch op {
            case .add, .subtract, .multiply, .divide, .intDivide, .intModulo,
                 .bitAnd, .bitOr, .bitXor, .shl, .shr:
                return isUntypedNumericExpr(lhs) && isUntypedNumericExpr(rhs)
            default:
                return false
            }
        default:
            return false
        }
    }

    private static func checkNumericPairFull(
        _ lhsExpr: LilaExpr,
        _ rhsExpr: LilaExpr,
        expectedHint: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType, IsolationOrigin?, LilaExpr, LilaType, IsolationOrigin?) {
        let lhsUntyped = isUntypedNumericExpr(lhsExpr)
        let rhsUntyped = isUntypedNumericExpr(rhsExpr)

        if !lhsUntyped && rhsUntyped {
            let (lExpr, lType, lIso) = try checkExprFull(lhsExpr, expectedType: nil, ctx: &ctx)
            let hint = isNumericOrAbstractNumeric(lType, ctx: ctx) ? lType : expectedHint
            let (rExpr, rType, rIso) = try checkExprFull(rhsExpr, expectedType: hint, ctx: &ctx)
            return (lExpr, lType, lIso, rExpr, rType, rIso)
        } else if lhsUntyped && !rhsUntyped {
            let (rExpr, rType, rIso) = try checkExprFull(rhsExpr, expectedType: nil, ctx: &ctx)
            let hint = isNumericOrAbstractNumeric(rType, ctx: ctx) ? rType : expectedHint
            let (lExpr, lType, lIso) = try checkExprFull(lhsExpr, expectedType: hint, ctx: &ctx)
            return (lExpr, lType, lIso, rExpr, rType, rIso)
        } else if lhsUntyped && rhsUntyped {
            let hint = (expectedHint.map { isNumericOrAbstractNumeric($0, ctx: ctx) } == true) ? expectedHint : nil
            let (lExpr, lType, lIso) = try checkExprFull(lhsExpr, expectedType: hint, ctx: &ctx)
            let (rExpr, rType, rIso) = try checkExprFull(rhsExpr, expectedType: hint, ctx: &ctx)
            return (lExpr, lType, lIso, rExpr, rType, rIso)
        } else {
            let (lExpr, lType, lIso) = try checkExprFull(lhsExpr, expectedType: nil, ctx: &ctx)
            let (rExpr, rType, rIso) = try checkExprFull(rhsExpr, expectedType: nil, ctx: &ctx)
            return (lExpr, lType, lIso, rExpr, rType, rIso)
        }
    }

    private static func checkNumericPair(
        _ lhsExpr: LilaExpr,
        _ rhsExpr: LilaExpr,
        expectedHint: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType, LilaExpr, LilaType) {
        let (lExpr, lType, _, rExpr, rType, _) = try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: expectedHint, ctx: &ctx)
        return (lExpr, lType, rExpr, rType)
    }

    static func checkExpr(
        _ expr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let (lowered, type, _) = try checkExprFull(expr, expectedType: expectedType, ctx: &ctx)
        return (lowered, type)
    }

    static func checkExprFull(
        _ expr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        ctx.lastExprProvenance = []
        let result = try checkExprFullInner(expr, expectedType: expectedType, ctx: &ctx)
        if !containsLocalType(result.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
            && !(ctx.lastExprContainsLocalAccess && isInvocationType(result.type)) {
            ctx.lastExprProvenance = []
        }
        return result
    }

    private static func checkExprFullInner(
        _ expr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        ctx.lastExprInvocationOrigin = nil
        ctx.lastExprContainsLocalAccess = false
        ctx.lastExprIsAbstractComptimeInvocation = false
        let tryErrHint = ctx.tryExpectedErrorType
        ctx.tryExpectedErrorType = nil
        switch expr {
        case .intLiteral(let raw):
            if let exp = expectedType, isAbstractType(exp, ctx: ctx) {
                let caps = capabilities(for: exp, ctx: ctx)
                if caps.isInteger {
                    if caps.isUnsignedInteger {
                        guard LilaNumericLiteralParser.parseUnsigned(raw, as: UInt64.self) != nil else {
                            throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: exp.descriptionName)
                        }
                    } else if LilaNumericLiteralParser.parseSigned(raw, as: Int64.self) == nil &&
                              LilaNumericLiteralParser.parseUnsigned(raw, as: UInt64.self) == nil {
                        throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: exp.descriptionName)
                    }
                    return (.intLiteral(raw), exp, nil)
                }
            }
            let targetType: LilaType
            if let exp = expectedType {
                if exp.isInteger {
                    targetType = exp
                } else if let underlying = ctx.env.immediateNewtypeUnderlying(exp), underlying.isInteger {
                    targetType = underlying
                } else {
                    targetType = .int64
                }
            } else {
                targetType = .int64
            }
            switch targetType {
            case .int8:
                guard let v = LilaNumericLiteralParser.parseSigned(raw, as: Int8.self) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.int8(v), .int8, nil)
            case .int16:
                guard let v = LilaNumericLiteralParser.parseSigned(raw, as: Int16.self) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.int16(v), .int16, nil)
            case .int32:
                guard let v = LilaNumericLiteralParser.parseSigned(raw, as: Int32.self) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.int32(v), .int32, nil)
            case .int64:
                guard let v = LilaNumericLiteralParser.parseSigned(raw, as: Int64.self) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.int64(v), .int64, nil)
            case .uint8:
                guard let v = LilaNumericLiteralParser.parseUnsigned(raw, as: UInt8.self) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.uint8(v), .uint8, nil)
            case .uint16:
                guard let v = LilaNumericLiteralParser.parseUnsigned(raw, as: UInt16.self) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.uint16(v), .uint16, nil)
            case .uint32:
                guard let v = LilaNumericLiteralParser.parseUnsigned(raw, as: UInt32.self) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.uint32(v), .uint32, nil)
            case .uint64:
                guard let v = LilaNumericLiteralParser.parseUnsigned(raw, as: UInt64.self) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: targetType.descriptionName)
                }
                return (.uint64(v), .uint64, nil)
            default:
                guard let v = LilaNumericLiteralParser.parseSigned(raw, as: Int64.self) else {
                    throw LilaCompileError.integerLiteralOutOfRange(literal: raw, type: "Int64")
                }
                return (.int64(v), .int64, nil)
            }

        case .floatLiteral(let raw):
            if let exp = expectedType, isAbstractType(exp, ctx: ctx) {
                let caps = capabilities(for: exp, ctx: ctx)
                if caps.isFloat {
                    guard let d = LilaNumericLiteralParser.parseDouble(raw), d.isFinite else {
                        throw LilaCompileError.invalidFloatLiteral(raw)
                    }
                    return (.floatLiteral(raw), exp, nil)
                }
            }
            let isFloat32Hint = (expectedType == .float32) || (expectedType.flatMap { ctx.env.immediateNewtypeUnderlying($0) } == .float32)
            if isFloat32Hint {
                guard let f = LilaNumericLiteralParser.parseFloat(raw), f.isFinite else {
                    throw LilaCompileError.invalidFloatLiteral(raw)
                }
                return (.float32(f), .float32, nil)
            } else {
                guard let d = LilaNumericLiteralParser.parseDouble(raw), d.isFinite else {
                    throw LilaCompileError.invalidFloatLiteral(raw)
                }
                return (.float64(d), .float64, nil)
            }

        case .int8(let v): return (.int8(v), .int8, nil)
        case .int16(let v): return (.int16(v), .int16, nil)
        case .int32(let v): return (.int32(v), .int32, nil)
        case .int64(let v): return (.int64(v), .int64, nil)
        case .uint8(let v): return (.uint8(v), .uint8, nil)
        case .uint16(let v): return (.uint16(v), .uint16, nil)
        case .uint32(let v): return (.uint32(v), .uint32, nil)
        case .uint64(let v): return (.uint64(v), .uint64, nil)
        case .float32(let v): return (.float32(v), .float32, nil)
        case .float64(let v): return (.float64(v), .float64, nil)

        case .numericConvert(let target, let inner):
            let (checkedInner, _) = try checkExpr(inner, expectedType: nil, ctx: &ctx)
            return (.numericConvert(target: target, expr: checkedInner), target, nil)

        case .string(let s):
            return (.string(s), .string, nil)

        case .boolean(let b):
            return (.boolean(b), .bool, nil)

        case .variable(let name):
            if ctx.pendingStatementWhereDecls[name] != nil {
                return try resolvePendingStmtWhereDecl(
                    name: name,
                    expectedType: expectedType,
                    isLocalArg: ctx.isCheckingLocalClosureArg,
                    ctx: &ctx
                )
            }
            if let (binding, depth) = ctx.env.lookupVariableWithDepth(name) {
                try checkWhereCaptureAllowed(name: name, depth: depth, ctx: ctx)
                ctx.strictness.markVariableRead(scopeDepth: depth, name: name)
                if depth == ctx.structDeinitFieldScopeDepth && ctx.structDeinitFields.contains(name) {
                    if ctx.isInStructDeinit {
                        return try checkExprFull(.memberAccess(target: .selfRef, member: name), expectedType: expectedType, ctx: &ctx)
                    }
                    if ctx.enclosingLocalSelfContext {
                        throw LilaCompileError.pointerError("nested function cannot capture field '\(name)' of 'self' from 'deinit'"
                        )
                    }
                }
                let varKey = VarKey(scopeDepth: depth, name: name)
                if ctx.movedVariables.contains(varKey) || ctx.pendingWhereMovedVars.contains(name) {
                    throw LilaCompileError.pointerError("use of moved variable '\(name)' after 'take'"
                    )
                }
                if let callableDepth = ctx.currentCallableScopeDepth, depth > 0 && depth < callableDepth,
                   comptimeParamType(name, ctx: ctx) == nil,
                   !(name.contains(".where.") && !binding.isMutable) {
                    throw LilaCompileError.closureError(
                        "'\(name)' is used in the closure or nested function but not in its capture list"
                    )
                }
                let readPath = binding.localOrigin ?? AccessPath(rootScopeDepth: depth, rootName: name, fields: [])
                if !ctx.isCheckingMemberAccessBase {
                    try checkBorrowLocks(accessing: readPath, throughKey: varKey, isWrite: false, ctx: ctx)
                }
                try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: false, ctx: ctx)
                let origin: IsolationOrigin?
                if isCopyableAndPointerFree(binding.type, ctx: ctx) {
                    origin = nil
                } else {
                    origin = ctx.isolatedVariables[varKey] ?? binding.isolationOrigin
                }
                let isInvBinding = isInvocationType(binding.type)
                ctx.lastExprInvocationOrigin = isInvBinding ? binding.invocationOrigin : nil
                ctx.lastExprContainsLocalAccess = isInvBinding && binding.containsLocalAccess
                ctx.lastExprIsAbstractComptimeInvocation = isInvBinding && binding.isAbstractComptimeInvocation
                if !binding.localProvenance.isEmpty {
                    ctx.lastExprProvenance = binding.localProvenance
                } else if containsLocalType(binding.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    let mode: BorrowLockMode = (binding.isMutable && isLocalCompositeType(binding.type, env: ctx.env))
                        || containsLocalMutPtr(binding.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
                        ? .exclusive
                        : .read
                    ctx.lastExprProvenance = [ProvenanceRoot(path: AccessPath(rootScopeDepth: depth, rootName: name, fields: []), mode: mode)]
                } else {
                    ctx.lastExprProvenance = []
                }
                return (.variable(name), binding.type, origin)
            }
            // Generic function alias used as a first-class function value.
            if let gfa = ctx.env.lookupGenericFunctionAlias(name) {
                if gfa.aliasTypeParams.isEmpty {
                    let (monoName, fnType) = try specializeFunctionValue(
                        sig: gfa.targetFunction,
                        typeArgs: gfa.targetTypeArgs,
                        callName: name,
                        ctx: &ctx
                    )
                    return (.functionRef(monoName), fnType, nil)
                }
                if let exp = expectedType?.pointeeType ?? expectedType,
                   case .function(let expParams, let expRet, _, _) = exp {
                    let syn = try makeSyntheticSig(for: gfa, ctx: ctx)
                    if let bindings = matchFunctionValueType(sig: syn, expParams: expParams, expRet: expRet) {
                        let mappedArgs = try gfa.targetTypeArgs.map {
                            try substituteType($0, map: bindings, selfType: nil, ctx: ctx)
                        }
                        let (monoName, fnType) = try specializeFunctionValue(
                            sig: gfa.targetFunction,
                            typeArgs: mappedArgs,
                            callName: name,
                            ctx: &ctx
                        )
                        return (.functionRef(monoName), fnType, nil)
                    }
                }
                throw LilaCompileError.typeMismatch(expected: "non-generic function", actual: "generic function '\(name)'")
            }
            // A bare named function used as a value (no special syntax required).
            if let fn = ctx.env.lookupFunctionOrAlias(name) {
                if !fn.typeParams.isEmpty {
                    if let exp = expectedType?.pointeeType ?? expectedType,
                       case .function(let expParams, let expRet, _, _) = exp,
                       let bindings = matchFunctionValueType(sig: fn, expParams: expParams, expRet: expRet) {
                        let typeArgs = fn.typeParams.map { bindings[$0.name]! }
                        let (monoName, fnType) = try specializeFunctionValue(
                            sig: fn,
                            typeArgs: typeArgs,
                            callName: name,
                            ctx: &ctx
                        )
                        return (.functionRef(monoName), fnType, nil)
                    }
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
                return (.functionRef(fn.canonicalName), fnType, nil)
            }
            if let (uDef, variant) = try resolveUnqualifiedVariant(name: name, expectedType: expectedType, tryErrorHint: tryErrHint, ctx: &ctx) {
                let (e, t) = try checkUnionVariantConstruction(
                    unionDef: uDef,
                    variant: variant,
                    explicitTypeArgs: nil,
                    args: [],
                    expectedType: expectedType,
                    tryErrorHint: tryErrHint,
                    ctx: &ctx
                )
                return (e, t, nil)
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
            return (expr, fnType, nil)

        case .callValue(let calleeExpr, let args):
            let (loweredCallee, calleeType) = try checkExpr(calleeExpr, expectedType: nil, ctx: &ctx)
            let fnSigType = calleeType.pointeeType ?? calleeType
            guard case .function(let paramTypes, let returnType, let effects, let isPure) = fnSigType else {
                throw LilaCompileError.typeMismatch(expected: "function", actual: calleeType.descriptionName)
            }
            try requireEffects(effects, operation: "calling function value", ctx: ctx)
            try requirePureCall(calleeIsPure: isPure, operation: "function value", ctx: &ctx)
            if !isPure {
                ctx.env.syncCallGraph.recordDirectViolation(
                    from: ctx.currentCallableKey,
                    reason: "invokes non-@pure function value of type '\(calleeType.descriptionName)'"
                )
            }
            if let label = args.first(where: { $0.label != nil })?.label {
                throw LilaCompileError.typeMismatch(expected: "unlabeled argument (function types have no parameter names)", actual: label)
            }
            let params = paramTypes.enumerated().map { LilaParam(name: "_\($0.offset)", type: $0.element) }
            let loweredArgs = try checkCallArguments(args, params: params, calleeEffects: effects, ctx: &ctx)
            // A compile-time function argument is known statically: call it directly (no indirection).
            if case .functionRef(let canonical) = loweredCallee {
                return (.call(name: canonical, args: loweredArgs), returnType, nil)
            }
            return (.callValue(callee: loweredCallee, args: loweredArgs), returnType, nil)

        case .selfRef:
            if ctx.selfMode == nil {
                if let synName = ctx.closureCapturedPaths[["self"]],
                   let (binding, depth) = ctx.env.lookupVariableWithDepth(synName) {
                    ctx.strictness.markVariableRead(scopeDepth: depth, name: synName)
                    return (.variable(synName), binding.type, nil)
                }
                if ctx.enclosingLocalSelfContext {
                    throw LilaCompileError.pointerError("nested function cannot capture 'self' from 'init' or 'deinit'"
                    )
                }
                if ctx.currentCallableScopeDepth != nil && ctx.currentSelfType != nil {
                    throw LilaCompileError.closureError(
                        "'self' is used in the closure or nested function but not in its capture list"
                    )
                }
            }
            guard let selfType = ctx.currentSelfType, ctx.selfMode != nil else {
                throw LilaCompileError.selfOutsideObject
            }
            if let initState = ctx.initState, let missing = initState.firstUninitializedField() {
                throw LilaCompileError.selfUsedBeforeInit(type: initState.objectName, uninitializedField: missing)
            }
            var origin: IsolationOrigin? = nil
            if isNonCopyable(selfType, ctx: ctx),
               let objDef = try? lookupCheckedObject(for: selfType, ctx: &ctx),
               let isoField = objDef.fields.first(where: { $0.visibility == .isolated && !isCopyableAndPointerFree($0.type, ctx: ctx) }) {
                origin = IsolationOrigin(objectName: objDef.name, fieldName: isoField.name, pathDescription: "self")
            }
            if ctx.currentSyncObjectName != nil && ctx.selfMode != .initializing {
                return (.selfRef, .pointer(.sync(isMutable: true), selfType), origin)
            }
            return (.selfRef, selfType, origin)

        case .unary(let op, let operandExpr):
            switch op {
            case .not:
                let (loweredOperand, operandType, operandIso) = try checkExprFull(operandExpr, expectedType: .bool, ctx: &ctx)
                if let custom = try resolveCustomUnaryOperator(
                    op: .not,
                    rawOperand: operandExpr,
                    operandExpr: loweredOperand,
                    operandType: operandType,
                    operandIsolation: operandIso,
                    ctx: &ctx
                ) {
                    return (custom.0, custom.1, nil)
                }
                if isIntegerOrAbstractInteger(operandType, ctx: ctx) {
                    throw LilaCompileError.invalidOperatorOperands(
                        "The 'not' operator requires a 'Bool' operand (found '\(operandType.descriptionName)'). For bitwise NOT on integers, use 'bitNot'."
                    )
                }
                guard operandType == .bool || (isAbstractType(operandType, ctx: ctx) && capabilities(for: operandType, ctx: ctx).isBool) else {
                    throw LilaCompileError.typeMismatch(expected: "Bool", actual: operandType.descriptionName)
                }
                return (.unary(op: .not, expr: loweredOperand), operandType, nil)

            case .bitNot:
                let (loweredOperand, operandType, operandIso) = try checkExprFull(operandExpr, expectedType: expectedType, ctx: &ctx)
                if let custom = try resolveCustomUnaryOperator(
                    op: .bitNot,
                    rawOperand: operandExpr,
                    operandExpr: loweredOperand,
                    operandType: operandType,
                    operandIsolation: operandIso,
                    ctx: &ctx
                ) {
                    return (custom.0, custom.1, nil)
                }
                if operandType == .bool || (isAbstractType(operandType, ctx: ctx) && capabilities(for: operandType, ctx: ctx).isBool) {
                    throw LilaCompileError.invalidOperatorOperands(
                        "The 'bitNot' operator requires an integer operand (found '\(operandType.descriptionName)'). For Boolean negation, use 'not'."
                    )
                }
                guard isIntegerOrAbstractInteger(operandType, ctx: ctx) else {
                    throw LilaCompileError.invalidOperatorOperands(
                        "The 'bitNot' operator requires an integer operand (found '\(operandType.descriptionName)')."
                    )
                }
                return (.unary(op: .bitNot, expr: loweredOperand), operandType, nil)

            case .negate:
                if case .intLiteral(let raw) = operandExpr, !raw.hasPrefix("-") {
                    let effectiveIntHint: LilaType? = {
                        guard let exp = expectedType else { return nil }
                        if exp.isSignedInteger || exp.isUnsignedInteger { return exp }
                        if let u = ctx.env.immediateNewtypeUnderlying(exp), (u.isSignedInteger || u.isUnsignedInteger) {
                            return u
                        }
                        return nil
                    }()
                    if expectedType == nil || effectiveIntHint != nil {
                        return try checkExprFull(.intLiteral("-" + raw), expectedType: effectiveIntHint, ctx: &ctx)
                    }
                    if let exp = expectedType, isAbstractType(exp, ctx: ctx), capabilities(for: exp, ctx: ctx).isInteger {
                        return try checkExprFull(.intLiteral("-" + raw), expectedType: exp, ctx: &ctx)
                    }
                }
                let (loweredOperand, operandType, operandIso) = try checkExprFull(operandExpr, expectedType: expectedType, ctx: &ctx)
                if let custom = try resolveCustomUnaryOperator(
                    op: .subtract,
                    rawOperand: operandExpr,
                    operandExpr: loweredOperand,
                    operandType: operandType,
                    operandIsolation: operandIso,
                    ctx: &ctx
                ) {
                    return (custom.0, custom.1, nil)
                }
                guard isSignedNumericOrAbstract(operandType, ctx: ctx) else {
                    throw LilaCompileError.typeMismatch(expected: "signed numeric type", actual: operandType.descriptionName)
                }
                return (.unary(op: .negate, expr: loweredOperand), operandType, nil)
            }

        case .binary(let op, let lhsExpr, let rhsExpr):
            return try checkBinaryExpr(op: op, lhsExpr: lhsExpr, rhsExpr: rhsExpr, expectedType: expectedType, ctx: &ctx)

        case .call(let name, let args):
            let (e, t) = try checkCall(name: name, explicitTypeArgs: nil, args: args, expectedType: expectedType, tryErrorHint: tryErrHint, ctx: &ctx)
            return (e, t, nil)

        case .genericCall(let name, let typeArgs, let args):
            let (e, t) = try checkCall(name: name, explicitTypeArgs: typeArgs, args: args, expectedType: expectedType, tryErrorHint: tryErrHint, ctx: &ctx)
            return (e, t, nil)

        case .memberAccess(let targetExpr, let member):
            return try checkMemberAccessExpr(
                targetExpr: targetExpr,
                member: member,
                fullExpr: expr,
                expectedType: expectedType,
                tryErrHint: tryErrHint,
                ctx: &ctx
            )

        case .methodCall(let targetExpr, let methodName, let args):
            return try checkMethodCallExpr(
                targetExpr: targetExpr,
                methodName: methodName,
                args: args,
                expectedType: expectedType,
                tryErrHint: tryErrHint,
                ctx: &ctx
            )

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
            let (e, t) = try checkUnionVariantConstruction(
                unionDef: unionDef,
                variant: variant,
                explicitTypeArgs: finalTypeArgs,
                args: rawArgs ?? [],
                expectedType: expectedType,
                tryErrorHint: tryErrHint,
                ctx: &ctx
            )
            return (e, t, nil)

        case .variantCandidates(let unionNames, let variantName, let rawArgs):
            if let exp = expectedType {
                let baseUnionName: String?
                switch exp {
                case .custom(let uName): baseUnionName = uName
                case .generic(let uName, _): baseUnionName = uName
                default: baseUnionName = nil
                }
                if let uName = baseUnionName,
                   unionNames.contains(uName),
                   let uDef = ctx.env.lookupUnion(uName),
                   let variant = uDef.variants.first(where: { $0.name == variantName }) {
                    let (e, t) = try checkUnionVariantConstruction(
                        unionDef: uDef,
                        variant: variant,
                        explicitTypeArgs: nil,
                        args: rawArgs ?? [],
                        expectedType: expectedType,
                        tryErrorHint: tryErrHint,
                        ctx: &ctx
                    )
                    return (e, t, nil)
                }
            }
            if expectedType == nil,
               tryErrHint != nil,
               unionNames.contains("Result"),
               let rDef = ctx.env.lookupUnion("Result"),
               let variant = rDef.variants.first(where: { $0.name == variantName }) {
                let (e, t) = try checkUnionVariantConstruction(
                    unionDef: rDef,
                    variant: variant,
                    explicitTypeArgs: nil,
                    args: rawArgs ?? [],
                    expectedType: nil,
                    tryErrorHint: tryErrHint,
                    ctx: &ctx
                )
                return (e, t, nil)
            }
            throw LilaCompileError.ambiguousVariant(variant: variantName, unions: unionNames.sorted())

        case .constructUnion(let typeName, _, _):
            return (expr, .custom(typeName), nil)

        case .arrayLiteral(let elements):
            let (e, t) = try checkArrayLiteral(elements, arrayInScope: true, expectedType: expectedType, ctx: &ctx)
            return (e, t, nil)

        case .unopenedArrayLiteral(let elements):
            let (e, t) = try checkArrayLiteral(elements, arrayInScope: false, expectedType: expectedType, ctx: &ctx)
            return (e, t, nil)

        case .rangeExpr(let startExpr, let endExpr, let isInclusive):
            let targetName = isInclusive ? LilaStdlibNames.closedRange : LilaStdlibNames.range
            let (e, t) = try checkCall(
                name: targetName,
                explicitTypeArgs: nil,
                args: [LilaCallArg(label: "start", expr: startExpr), LilaCallArg(label: "end", expr: endExpr)],
                expectedType: expectedType,
                tryErrorHint: tryErrHint,
                ctx: &ctx
            )
            return (e, t, nil)

        case .rangeSlice(let targetExpr, let startExpr, let endExpr, let isInclusive):
            ctx.lastExprProvenance = []
            let (checkedTarget, rawTargetType, targetIso) = try checkExprFull(targetExpr, expectedType: nil, ctx: &ctx)
            let targetProv = ctx.lastExprProvenance
            var baseTarget = unwrapPointerPointee(rawTargetType)
            while case .localComposite(let inner) = baseTarget { baseTarget = inner }
            if baseTarget == .string || baseTarget == .custom(LilaStdlibNames.stringSlice) {
                throw LilaCompileError.pointerError("bracket slicing is not supported on '\(baseTarget.descriptionName)'; use byte-named slicing methods"
                )
            }
            let isSliceable: Bool = {
                if case .generic(let baseName, _) = baseTarget {
                    return [LilaStdlibNames.array, LilaStdlibNames.fixedArray, LilaStdlibNames.slice, LilaStdlibNames.mutSlice].contains(baseName)
                }
                return false
            }()
            guard isSliceable else {
                throw LilaCompileError.pointerError("bracket slicing is only supported on 'Array', 'FixedArray', 'Slice', and 'MutSlice', found '\(baseTarget.descriptionName)'"
                )
            }
            let sliceMethod: String
            let sliceArgs: [LilaCallArg]
            if let s = startExpr, let e = endExpr {
                sliceMethod = isInclusive ? "sliceClosed" : "slice"
                sliceArgs = [LilaCallArg(expr: s), LilaCallArg(expr: e)]
            } else if let s = startExpr {
                sliceMethod = "sliceFrom"
                sliceArgs = [LilaCallArg(expr: s)]
            } else if let e = endExpr {
                sliceMethod = isInclusive ? "sliceClosed" : "slice"
                sliceArgs = [LilaCallArg(expr: .int64(0)), LilaCallArg(expr: e)]
            } else {
                sliceMethod = "asSlice"
                sliceArgs = []
            }
            return try checkMethodCallExpr(
                targetExpr: targetExpr,
                methodName: sliceMethod,
                args: sliceArgs,
                expectedType: expectedType,
                tryErrHint: tryErrHint,
                preCheckedTarget: (checkedTarget, rawTargetType, targetIso, targetProv),
                ctx: &ctx
            )

        case .subscriptAccess(let targetExpr, let indexExpr):
            ctx.lastExprProvenance = []
            let (checkedTarget, rawTargetType, targetIso) = try checkExprFull(targetExpr, expectedType: nil, ctx: &ctx)
            let targetProv = ctx.lastExprProvenance
            var baseTarget = unwrapPointerPointee(rawTargetType)
            while case .localComposite(let inner) = baseTarget { baseTarget = inner }
            let targetIsSliceable: Bool = {
                if case .generic(let baseName, _) = baseTarget {
                    return [LilaStdlibNames.array, LilaStdlibNames.fixedArray, LilaStdlibNames.slice, LilaStdlibNames.mutSlice].contains(baseName)
                }
                return false
            }()
            let targetIsStringOrSlice = (baseTarget == .string || baseTarget == .custom(LilaStdlibNames.stringSlice))
            let indexIsRangeSyntax: Bool
            if case .rangeExpr = indexExpr { indexIsRangeSyntax = true } else { indexIsRangeSyntax = false }
            if indexIsRangeSyntax || (!isUntypedNumericExpr(indexExpr) && (targetIsSliceable || targetIsStringOrSlice)) {
                ctx.lastExprProvenance = []
                let (checkedIdx, idxType, idxIso) = try checkExprFull(indexExpr, expectedType: nil, ctx: &ctx)
                let idxProv = ctx.lastExprProvenance
                if case .generic(let idxBase, let idxArgs) = idxType,
                   (idxBase == LilaStdlibNames.range || idxBase == LilaStdlibNames.closedRange) {
                    guard idxArgs.first == .int64 else {
                        throw LilaCompileError.typeMismatch(expected: "Range<Int>", actual: idxType.descriptionName)
                    }
                    if targetIsStringOrSlice {
                        throw LilaCompileError.pointerError("bracket slicing is not supported on '\(baseTarget.descriptionName)'; use byte-named slicing methods"
                        )
                    }
                    guard targetIsSliceable else {
                        throw LilaCompileError.pointerError("bracket slicing is only supported on 'Array', 'FixedArray', 'Slice', and 'MutSlice', found '\(baseTarget.descriptionName)'"
                        )
                    }
                    let methodName = (idxBase == LilaStdlibNames.closedRange) ? "sliceClosedRange" : "sliceRange"
                    return try checkMethodCallExpr(
                        targetExpr: targetExpr,
                        methodName: methodName,
                        args: [LilaCallArg(expr: checkedIdx)],
                        expectedType: expectedType,
                        tryErrHint: tryErrHint,
                        preCheckedTarget: (checkedTarget, rawTargetType, targetIso, targetProv),
                        preCheckedArgs: [(checkedIdx, idxType, idxIso)],
                        preCheckedArgProvenances: [idxProv],
                        ctx: &ctx
                    )
                }
                return try checkMethodCallExpr(
                    targetExpr: targetExpr,
                    methodName: "get",
                    args: [LilaCallArg(expr: indexExpr)],
                    expectedType: expectedType,
                    tryErrHint: tryErrHint,
                    preCheckedTarget: (checkedTarget, rawTargetType, targetIso, targetProv),
                    preCheckedArgs: [(checkedIdx, idxType, idxIso)],
                    preCheckedArgProvenances: [idxProv],
                    ctx: &ctx
                )
            }
            return try checkMethodCallExpr(
                targetExpr: targetExpr,
                methodName: "get",
                args: [LilaCallArg(expr: indexExpr)],
                expectedType: expectedType,
                tryErrHint: tryErrHint,
                preCheckedTarget: (checkedTarget, rawTargetType, targetIso, targetProv),
                ctx: &ctx
            )

        case .intrinsicCall(let name, let typeArgs, let args):
            switch name {
            case "__bufAlloc", "__bufClear":
                return (expr, .buffer(typeArgs[0]), nil)
            case "__bufSetMut", "__bufClearMut", "__bufResize":
                return (expr, .void, nil)
            case "__bufSet":
                if let firstArg = args.first {
                    let (_, t0) = try checkExpr(firstArg, expectedType: nil, ctx: &ctx)
                    if t0.isPointer {
                        return (expr, .void, nil)
                    }
                }
                return (expr, .buffer(typeArgs[0]), nil)
            case "__bufGet", "__bufTake":
                return (expr, typeArgs[0], nil)
            case "__bufAt":
                return (expr, .pointer(.local(isMutable: false), typeArgs[0]), nil)
            case "__bufAtMut":
                return (expr, .pointer(.local(isMutable: true), typeArgs[0]), nil)
            case "__bufMutDup":
                return (expr, .pointer(.local(isMutable: true), .buffer(typeArgs[0])), nil)
            case "__bufEmpty":
                return (expr, .pointer(.local(isMutable: false), .buffer(typeArgs[0])), nil)
            case "__bufSwap", "__bufShiftRight", "__bufShiftLeft":
                return (expr, .void, nil)
            case "__bufLen":
                return (expr, .int64, nil)
            case "__formatValue":
                if let valType = typeArgs.first {
                    try validatePrintableType(valType, operation: name, ctx: ctx)
                }
                return (expr, .string, nil)
            case "__builtinCompare":
                return (expr, .int64, nil)
            case "__builtinHash":
                return (expr, .uint64, nil)
            case "__executeInvocation", "__joinThread":
                return (expr, typeArgs[0], nil)
            case "__spawnUnchecked":
                return (expr, .pointer(.single(isMutable: false), .threadHandle(returnType: typeArgs[0])), nil)
            default:
                if let sig = stdlibIntrinsicTable[name] {
                    return (expr, sig.returnType, nil)
                }
                throw LilaCompileError.undefinedFunction(name)
            }

        case .constructBuffer(let elements, _):
            if let first = elements.first {
                let (_, elemType) = try checkExpr(first, expectedType: nil, ctx: &ctx)
                return (expr, .buffer(elemType), nil)
            }
            return (expr, .buffer(.void), nil)

        case .constructObjectDirect(let typeName, _):
            return (expr, .custom(typeName), nil)

        case .comptimeExpr(let inner):
            let (loweredInner, innerType) = try ctx.withSavedState { ctx -> (LilaExpr, LilaType) in
                ctx.currentReturnType = nil
                ctx.isInComptimeContext = true
                ctx.isInComptimeBlockOrExpr = true
                ctx.currentAllowedEffects = .none
                ctx.currentIsPure = false
                return try checkExpr(inner, expectedType: expectedType, ctx: &ctx)
            }
            if containsComptimeOnlyType(innerType) {
                throw LilaCompileError.comptimeOnlyTypeUsedAtRuntime(
                    "compile-time reflection descriptor '\(innerType.descriptionName)' cannot escape 'comptime' expression"
                )
            }
            return (.comptimeExpr(loweredInner), innerType, nil)

        case .compileError(let msgExpr):
            guard ctx.isInComptimeContext else {
                throw LilaCompileError.comptimeUnsupportedOperation("'compileError' can only be used in a 'comptime' context")
            }
            let (loweredMsg, msgType) = try checkExpr(msgExpr, expectedType: .string, ctx: &ctx)
            try checkTypeAssignableOrImplicitNewtype(actual: msgType, expected: .string, ctx: &ctx)
            return (.compileError(loweredMsg), .void, nil)

        case .reflectCall(let method, let targetType, let args):
            let (e, t) = try checkReflectCall(method: method, targetType: targetType, args: args, ctx: &ctx)
            return (e, t, nil)

        case .mutBorrow:
            throw LilaCompileError.pointerError(
                "'mut' borrow prefix is only allowed in 'mut' call arguments and 'let x: mut T := mut ...' bindings"
            )

        case .take(let inner):
            if case .selfRef = inner {
                if ctx.selfMode == .initializing || ctx.selfMode == .deinitializing {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")' via 'take'"
                    )
                }
                throw LilaCompileError.pointerError("'take' can only be applied to a whole variable of 'single (const | mut) ptr' type or an 'Optional<single (const | mut) ptr>' place"
                )
            }
            guard case .variable(let varName) = inner else {
                let (optExpr, optType) = try checkOptionalTake(targetExpr: inner, expectedType: expectedType, ctx: &ctx)
                return (optExpr, optType, nil)
            }
            guard let (binding, depth) = ctx.env.lookupVariableWithDepth(varName) else {
                throw LilaCompileError.undefinedVariable(varName)
            }
            if isOptionalSinglePtr(binding.type) != nil {
                let (optExpr, optType) = try checkOptionalTake(targetExpr: inner, expectedType: expectedType, ctx: &ctx)
                return (optExpr, optType, nil)
            }
            if case .pointer(let pk, let pt) = binding.type, pk.isLocal && pk.isMutable, isOptionalSinglePtr(pt) != nil {
                let (optExpr, optType) = try checkOptionalTake(targetExpr: inner, expectedType: expectedType, ctx: &ctx)
                return (optExpr, optType, nil)
            }
            if ctx.isInStructDeinit, depth == ctx.structDeinitFieldScopeDepth, ctx.structDeinitFields.contains(varName) {
                throw LilaCompileError.pointerError("'take' can only be applied to a whole variable of 'single (const | mut) ptr' type or an 'Optional<single (const | mut) ptr>' place"
                )
            }
            if depth == ctx.structDeinitFieldScopeDepth, ctx.structDeinitFields.contains(varName), ctx.enclosingLocalSelfContext {
                throw LilaCompileError.pointerError("nested function cannot capture field '\(varName)' of 'self' from 'deinit'"
                )
            }
            let varKey = VarKey(scopeDepth: depth, name: varName)
            if ctx.movedVariables.contains(varKey) || ctx.pendingWhereMovedVars.contains(varName) {
                throw LilaCompileError.pointerError("use of moved variable '\(varName)' after 'take'"
                )
            }
            if ctx.closureCapturedVarNames.contains(varName) {
                throw LilaCompileError.closureError(
                    "'\(varName)' is captured by the closure and cannot be given away inside it, because the closure may be called more than once"
                )
            }
            let takePath = binding.localOrigin ?? AccessPath(rootScopeDepth: depth, rootName: varName, fields: [])
            try checkBorrowLocks(accessing: takePath, isWrite: true, ctx: ctx)
            if ctx.iteratedPaths.contains(where: { $0.overlaps(takePath) }) {
                throw LilaCompileError.pointerError("cannot transfer '\(varName)' via 'take' while iterating over it in 'for..in'"
                )
            }
            if let callableDepth = ctx.currentCallableScopeDepth, depth > 0 && depth < callableDepth {
                throw LilaCompileError.closureError(
                    "'\(varName)' is used in the closure or nested function but not in its capture list"
                )
            }
            try checkVariableAccessEffects(name: varName, depth: depth, binding: binding, isWrite: false, ctx: ctx)
            guard case .pointer(let kind, _) = binding.type else {
                throw LilaCompileError.pointerError("'take' applies only to 'single (const | mut) ptr' variables and 'Optional<single (const | mut) ptr>' places, found '\(binding.type.descriptionName)'"
                )
            }
            if kind.isLocal {
                if kind.isMutable, case .pointer(.single, _) = binding.type.pointeeType {
                    throw LilaCompileError.pointerError(
                        "'take' cannot extract from '\(binding.type.descriptionName)'; wrap the slot in 'Optional<single ... ptr ...>' instead"
                    )
                }
                throw LilaCompileError.pointerError("local borrow '\(varName)' cannot escape via 'take'"
                )
            }
            guard case .single = kind else {
                throw LilaCompileError.pointerError("'take' requires a 'single (const | mut) ptr' variable or 'Optional<single (const | mut) ptr>' place, found '\(binding.type.descriptionName)'"
                )
            }
            ctx.movedVariables.insert(varKey)
            let origin = ctx.isolatedVariables[varKey] ?? binding.isolationOrigin
            ctx.lastExprInvocationOrigin = binding.invocationOrigin
            ctx.lastExprContainsLocalAccess = binding.containsLocalAccess
            ctx.lastExprIsAbstractComptimeInvocation = binding.isAbstractComptimeInvocation
            return (.take(.variable(varName)), binding.type, origin)

        case .allocPointer(let kind, let value):
            let (checkedVal, valType) = try checkExpr(value, expectedType: expectedType?.pointeeType, ctx: &ctx)
            let ptrT = LilaType.pointer(kind, valType)
            if kind == .isolated {
                try ensureIsolatedPtrAllowedInContext(ptrT, contextDesc: "pointer allocation", ctx: ctx)
            }
            return (.allocPointer(kind: kind, value: checkedVal), ptrT, nil)

        case .convertPointer(let kind, let inner):
            let (checkedInner, innerType, _) = try checkExprFull(inner, expectedType: nil, ctx: &ctx)
            let pointee = innerType.pointeeType ?? innerType
            return (.convertPointer(kind: kind, expr: checkedInner), .pointer(kind, pointee), nil)

        case .optionalTake(let target, let unionType):
            let (checkedTarget, _) = try checkExpr(target, expectedType: unionType, ctx: &ctx)
            return (.optionalTake(target: checkedTarget, unionType: unionType), unionType, nil)

        case .invocation(let inner):
            return try checkInvocationExpr(inner, expectedType: expectedType, ctx: &ctx)

        case .createInvocation(let fnName, let args, let movedVars):
            guard let fn = ctx.env.lookupFunctionByCanonical(fnName) else {
                throw LilaCompileError.undefinedFunction(fnName)
            }
            var checkedArgs: [LilaExpr] = []
            for (i, argExpr) in args.enumerated() where i < fn.params.count {
                let expectedArgT = fn.params[i].type.pointeeType ?? fn.params[i].type
                let (cExpr, _) = try checkExpr(argExpr, expectedType: expectedArgT, ctx: &ctx)
                checkedArgs.append(cExpr)
            }
            for mv in movedVars {
                if let (_, depth) = ctx.env.lookupVariableWithDepth(mv.varName) {
                    ctx.movedVariables.insert(VarKey(scopeDepth: depth, name: mv.varName))
                }
            }
            let fnEff = effectiveEffects(for: fn)
            let invType = LilaType.pointer(
                .single(isMutable: false),
                .invocation(returnType: fn.returnType, effects: fnEff, isPure: fn.annotations.isPure)
            )
            return (.createInvocation(functionName: fnName, args: checkedArgs, movedVars: movedVars), invType, nil)

        case .closureExpr(let annotations, let captures, let params, let returnType, let isSingleExprBody, let body):
            let (loweredClosure, closureType) = try checkClosureExpr(
                annotations: annotations,
                captures: captures,
                params: params,
                returnType: returnType,
                isSingleExprBody: isSingleExprBody,
                body: body,
                whereDecls: [],
                isLocalArg: ctx.isCheckingLocalClosureArg,
                expectedType: expectedType,
                nameHint: nil,
                ctx: &ctx
            )
            return (loweredClosure, closureType, nil)

        case .loweredClosure(_, let annotations, _, let params, let returnType, _):
            let eff = annotations.effectiveEffects(default: .none)
            let fnType = LilaType.function(
                params: params.map(\.type),
                returnType: returnType,
                effects: eff,
                isPure: annotations.isPure
            )
            return (expr, fnType, nil)

        case .tryExpr(let inner, _):
            guard !ctx.isInComptimeBlockOrExpr, let rawRetType = ctx.currentReturnType else {
                throw LilaCompileError.tryOutsideResultFunction(enclosingReturnType: nil)
            }
            guard case .generic("Result", let retArgs) = rawRetType, retArgs.count == 2 else {
                throw LilaCompileError.tryOutsideResultFunction(enclosingReturnType: rawRetType.descriptionName)
            }
            ctx.strictness.recordTryExpr(level: ctx.currentStrictness, suppress: ctx.isCheckingMonomorphizedCopy)
            ctx.strictness.consumeResultValueIfVariable(inner, env: ctx.env)
            let enclosingE = retArgs[1]
            let (loweredInner, innerType, innerIso): (LilaExpr, LilaType, IsolationOrigin?)
            if let expT = expectedType {
                (loweredInner, innerType, innerIso) = try checkExprFull(
                    inner,
                    expectedType: .generic(name: "Result", args: [expT, enclosingE]),
                    ctx: &ctx
                )
            } else {
                let savedHint = ctx.tryExpectedErrorType
                ctx.tryExpectedErrorType = enclosingE
                defer { ctx.tryExpectedErrorType = savedHint }
                (loweredInner, innerType, innerIso) = try checkExprFull(inner, expectedType: nil, ctx: &ctx)
            }
            guard case .generic("Result", let innerArgs) = innerType, innerArgs.count == 2 else {
                throw LilaCompileError.tryNonResultOperand(actual: innerType.descriptionName)
            }
            let actualT = innerArgs[0]
            let actualE = innerArgs[1]
            guard actualE == enclosingE else {
                throw LilaCompileError.tryErrorTypeMismatch(
                    expected: enclosingE.descriptionName,
                    actual: actualE.descriptionName
                )
            }
            if let origin = innerIso {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be propagated via 'try'"
                )
            }
            if isAddressablePath(inner, ctx: ctx) && isNonCopyable(innerType, ctx: ctx) {
                throw LilaCompileError.pointerError("cannot copy non-copyable value of type '\(innerType.descriptionName)' in 'try'"
                )
            }
            recordVariableEscape(inner, type: actualE, context: "'try' expression", ctx: &ctx)
            if ctx.activeTypeParams.isEmpty {
                if isConcreteType(innerType, ctx: ctx) {
                    try ensureTypeReady(innerType, ctx: &ctx)
                }
                if isConcreteType(rawRetType, ctx: ctx) {
                    try ensureTypeReady(rawRetType, ctx: &ctx)
                }
            }
            let targetTag: String? = isConcreteType(rawRetType, ctx: ctx) ? mangleType(rawRetType) : nil
            return (.tryExpr(loweredInner, targetResultType: targetTag), actualT, nil)

        case .matchExpr(let subject, let arms):
            return try checkMatchExpression(
                subjectExpr: subject,
                arms: arms,
                expectedType: expectedType,
                ctx: &ctx
            )
        }
    }

    private static func checkBinaryExpr(
        op: LilaBinaryOp,
        lhsExpr: LilaExpr,
        rhsExpr: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        switch op {
        case .add, .subtract, .multiply:
            let (lExpr, lType, lIso, rExpr, rType, rIso) = try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: expectedType, ctx: &ctx)
            if let custom = try resolveCustomBinaryOperator(
                op: LilaOperatorSymbol(binaryOp: op),
                rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
                rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
                ctx: &ctx
            ) {
                return (custom.0, custom.1, nil)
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
            return (.binary(op: op, lhs: lExpr, rhs: rExpr), lType, nil)

        case .divide:
            let (lExpr, lType, lIso, rExpr, rType, rIso) = try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: expectedType, ctx: &ctx)
            if let custom = try resolveCustomBinaryOperator(
                op: .divide,
                rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
                rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
                ctx: &ctx
            ) {
                return (custom.0, custom.1, nil)
            }
            let lIsFloat = isFloatOrAbstractFloat(lType, ctx: ctx)
            let rIsFloat = isFloatOrAbstractFloat(rType, ctx: ctx)
            if lIsFloat && rIsFloat {
                guard lType == rType else {
                    throw LilaCompileError.mixedTypeArithmetic(
                        op: "/",
                        lhs: lType.descriptionName,
                        rhs: rType.descriptionName
                    )
                }
                return (.binary(op: .divide, lhs: lExpr, rhs: rExpr), lType, nil)
            }
            let lIsInt = isIntegerOrAbstractInteger(lType, ctx: ctx)
            let rIsInt = isIntegerOrAbstractInteger(rType, ctx: ctx)
            if lIsInt && rIsInt {
                throw LilaCompileError.invalidOperatorOperands(
                    """
                    The '/' operator requires floating-point operands.

                    Both operands are integers ('\(lType.descriptionName)' and '\(rType.descriptionName)').

                    For integer division, use 'div'.
                    For integer remainder, use 'mod'.
                    """
                )
            }
            if (lIsInt && rIsFloat) || (lIsFloat && rIsInt) {
                let floatTarget = lIsFloat ? lType.descriptionName : rType.descriptionName
                throw LilaCompileError.invalidOperatorOperands(
                    """
                    The '/' operator requires floating-point operands.

                    Left operand is '\(lType.descriptionName)', right operand is '\(rType.descriptionName)'.
                    LILA does not implicitly convert integers to floating-point; use '\(floatTarget)(...)' to convert explicitly, or use 'div' for integer division.
                    """
                )
            }
            if lType == rType && isAbstractType(lType, ctx: ctx) {
                throw LilaCompileError.invalidOperatorOperands(
                    """
                    The '/' operator requires floating-point operands (type '\(lType.descriptionName)' is not constrained to 'FloatingPoint').

                    Constrain the type parameter with 'FloatingPoint' for '/', or 'Integer' for 'div' and 'mod'.
                    """
                )
            }
            throw LilaCompileError.invalidOperatorOperands(
                """
                The '/' operator requires floating-point operands.

                Left operand is '\(lType.descriptionName)', right operand is '\(rType.descriptionName)'.
                """
            )

        case .intDivide, .intModulo:
            let (lExpr, lType, lIso, rExpr, rType, rIso) = try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: expectedType, ctx: &ctx)
            if let custom = try resolveCustomBinaryOperator(
                op: LilaOperatorSymbol(binaryOp: op),
                rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
                rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
                ctx: &ctx
            ) {
                return (custom.0, custom.1, nil)
            }
            let lIsInt = isIntegerOrAbstractInteger(lType, ctx: ctx)
            let rIsInt = isIntegerOrAbstractInteger(rType, ctx: ctx)
            guard lIsInt && rIsInt else {
                let lIsFloat = isFloatOrAbstractFloat(lType, ctx: ctx)
                let rIsFloat = isFloatOrAbstractFloat(rType, ctx: ctx)
                if op == .intDivide && lIsFloat && rIsFloat {
                    throw LilaCompileError.invalidOperatorOperands(
                        "The 'div' operator requires integer operands (both operands are floating-point: '\(lType.descriptionName)' and '\(rType.descriptionName)'). For floating-point division, use '/'."
                    )
                }
                if lType == rType && isAbstractType(lType, ctx: ctx) {
                    throw LilaCompileError.invalidOperatorOperands(
                        "The '\(op.symbol)' operator requires integer operands (type '\(lType.descriptionName)' is not constrained to 'Integer')."
                    )
                }
                let hint = (op == .intDivide && (lIsFloat || rIsFloat)) ? " For floating-point division, use '/'." : ""
                throw LilaCompileError.invalidOperatorOperands(
                    "The '\(op.symbol)' operator requires integer operands (left operand is '\(lType.descriptionName)', right operand is '\(rType.descriptionName)').\(hint)"
                )
            }
            guard lType == rType else {
                throw LilaCompileError.mixedTypeArithmetic(
                    op: op.symbol,
                    lhs: lType.descriptionName,
                    rhs: rType.descriptionName
                )
            }
            return (.binary(op: op, lhs: lExpr, rhs: rExpr), lType, nil)

        case .bitAnd, .bitOr, .bitXor, .shl, .shr:
            let (lExpr, lType, lIso, rExpr, rType, rIso) = try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: expectedType, ctx: &ctx)
            if let custom = try resolveCustomBinaryOperator(
                op: LilaOperatorSymbol(binaryOp: op),
                rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
                rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
                ctx: &ctx
            ) {
                return (custom.0, custom.1, nil)
            }
            let lIsInt = isIntegerOrAbstractInteger(lType, ctx: ctx)
            let rIsInt = isIntegerOrAbstractInteger(rType, ctx: ctx)
            guard lIsInt && rIsInt else {
                if lType == .bool || rType == .bool {
                    let boolAlt: String
                    switch op {
                    case .bitAnd: boolAlt = " For Boolean logic, use 'and'."
                    case .bitOr: boolAlt = " For Boolean logic, use 'or'."
                    case .bitXor: boolAlt = " For Boolean logic, use 'xor'."
                    default: boolAlt = ""
                    }
                    throw LilaCompileError.invalidOperatorOperands(
                        "The '\(op.symbol)' operator requires integer operands (left operand is '\(lType.descriptionName)', right operand is '\(rType.descriptionName)').\(boolAlt)"
                    )
                }
                if lType == rType && isAbstractType(lType, ctx: ctx) {
                    throw LilaCompileError.invalidOperatorOperands(
                        "The '\(op.symbol)' operator requires integer operands (type '\(lType.descriptionName)' is not constrained to 'Integer')."
                    )
                }
                throw LilaCompileError.invalidOperatorOperands(
                    "The '\(op.symbol)' operator requires integer operands (left operand is '\(lType.descriptionName)', right operand is '\(rType.descriptionName)')."
                )
            }
            guard lType == rType else {
                throw LilaCompileError.mixedTypeArithmetic(
                    op: op.symbol,
                    lhs: lType.descriptionName,
                    rhs: rType.descriptionName
                )
            }
            return (.binary(op: op, lhs: lExpr, rhs: rExpr), lType, nil)

        case .concat:
            let (lExpr, lType, lIso) = try checkExprFull(lhsExpr, expectedType: nil, ctx: &ctx)
            let (rExpr, rType, rIso) = try checkExprFull(rhsExpr, expectedType: nil, ctx: &ctx)
            if let custom = try resolveCustomBinaryOperator(
                op: .concat,
                rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
                rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
                ctx: &ctx
            ) {
                return (custom.0, custom.1, nil)
            }
            guard lType == .string else {
                throw LilaCompileError.typeMismatch(expected: "String", actual: lType.descriptionName)
            }
            guard rType == .string else {
                throw LilaCompileError.typeMismatch(expected: "String", actual: rType.descriptionName)
            }
            return (.binary(op: .concat, lhs: lExpr, rhs: rExpr), .string, nil)

        case .equal, .notEqual:
            let (lExpr, lType, lIso, rExpr, rType, rIso) = try checkEqualityPairFull(lhsExpr, rhsExpr, ctx: &ctx)
            if let custom = try resolveCustomBinaryOperator(
                op: LilaOperatorSymbol(binaryOp: op),
                rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
                rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
                ctx: &ctx
            ) {
                return (custom.0, custom.1, nil)
            }
            guard lType != .void && ctx.env.eraseToRuntimeType(lType) != .void else {
                throw LilaCompileError.typeMismatch(expected: "non-Void value", actual: "Void")
            }
            let allowReflectTypeEq = ctx.isInComptimeContext && lType == .reflectDescriptor(.typeInfo)
            if !allowReflectTypeEq && (containsFunctionType(lType, env: ctx.env) || containsComptimeOnlyType(lType)) {
                throw LilaCompileError.typeMismatch(expected: "comparable value (function equality is not supported)", actual: lType.descriptionName)
            }
            if containsSynchronizedObject(lType, env: ctx.env) {
                throw LilaCompileError.synchronizedObjectError(
                    "equality operator '\(op.symbol)' is not supported for synchronized object type '\(lType.descriptionName)'"
                )
            }
            if containsIsolatedObject(lType, env: ctx.env) {
                throw LilaCompileError.isolationError(
                    "built-in equality operator '\(op.symbol)' is not supported for isolated object type '\(lType.descriptionName)'"
                )
            }
            func isAllowedIsolatedEqualityType(_ t: LilaType) -> Bool {
                if case .pointer(.isolated, _) = t { return true }
                if case .generic("Optional", let args) = t, args.count == 1,
                   case .pointer(.isolated, _) = args[0] {
                    return true
                }
                return false
            }
            if !isAllowedIsolatedEqualityType(lType), let hit = containsIsolatedPtr(lType, ctx: ctx) {
                throw LilaCompileError.isolationError(
                    "built-in equality operator '\(op.symbol)' is not supported for isolation-confined type '\(lType.descriptionName)' (contains '\(hit)')"
                )
            }
            guard lType == rType else {
                throw LilaCompileError.typeMismatch(expected: lType.descriptionName, actual: rType.descriptionName)
            }
            return (.binary(op: op, lhs: lExpr, rhs: rExpr), .bool, nil)

        case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
            let (lExpr, lType, lIso, rExpr, rType, rIso) = try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: nil, ctx: &ctx)
            if let custom = try resolveCustomBinaryOperator(
                op: LilaOperatorSymbol(binaryOp: op),
                rawLhs: lhsExpr, lhs: lExpr, lhsType: lType, lhsIsolation: lIso,
                rawRhs: rhsExpr, rhs: rExpr, rhsType: rType, rhsIsolation: rIso,
                ctx: &ctx
            ) {
                return (custom.0, custom.1, nil)
            }
            guard isNumericOrAbstractNumeric(lType, ctx: ctx) else {
                throw LilaCompileError.typeMismatch(expected: "numeric", actual: lType.descriptionName)
            }
            guard lType == rType else {
                throw LilaCompileError.typeMismatch(expected: lType.descriptionName, actual: rType.descriptionName)
            }
            return (.binary(op: op, lhs: lExpr, rhs: rExpr), .bool, nil)

        case .logicalAnd, .logicalOr, .logicalXor:
            let (lExpr, lType) = try checkExpr(lhsExpr, expectedType: .bool, ctx: &ctx)
            if !(lType == .bool || (isAbstractType(lType, ctx: ctx) && capabilities(for: lType, ctx: ctx).isBool)) {
                if isIntegerOrAbstractInteger(lType, ctx: ctx) {
                    throw LilaCompileError.invalidOperatorOperands(
                        "The '\(op.symbol)' operator requires 'Bool' operands (found '\(lType.descriptionName)'). For bitwise operations on integers, use 'bitAnd', 'bitOr', or 'bitXor'."
                    )
                }
                throw LilaCompileError.typeMismatch(expected: "Bool", actual: lType.descriptionName)
            }
            let (rExpr, rType) = try checkExpr(rhsExpr, expectedType: .bool, ctx: &ctx)
            if !(rType == .bool || (isAbstractType(rType, ctx: ctx) && capabilities(for: rType, ctx: ctx).isBool)) {
                if isIntegerOrAbstractInteger(rType, ctx: ctx) {
                    throw LilaCompileError.invalidOperatorOperands(
                        "The '\(op.symbol)' operator requires 'Bool' operands (found '\(rType.descriptionName)'). For bitwise operations on integers, use 'bitAnd', 'bitOr', or 'bitXor'."
                    )
                }
                throw LilaCompileError.typeMismatch(expected: "Bool", actual: rType.descriptionName)
            }
            return (.binary(op: op, lhs: lExpr, rhs: rExpr), .bool, nil)
        }
    }

    private static func unwrapPointerPointee(_ t: LilaType) -> LilaType {
        var cur = t
        while case .pointer(_, let inner) = cur {
            cur = inner
        }
        return cur
    }

    private static func checkMemberAccessExpr(
        targetExpr: LilaExpr,
        member: String,
        fullExpr: LilaExpr,
        expectedType: LilaType?,
        tryErrHint: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        if !ctx.closureCapturedPaths.isEmpty,
           let segs = extractCapturePathSegments(fullExpr),
           let (synName, synType, remaining) = resolveCapturedPathExpr(segs, ctx: ctx) {
            if let (binding, depth) = ctx.env.lookupVariableWithDepth(synName) {
                ctx.strictness.markVariableRead(scopeDepth: depth, name: synName)
                _ = binding
            }
            if remaining.isEmpty {
                return (.variable(synName), synType, nil)
            }
            var rebuilt: LilaExpr = .variable(synName)
            for rem in remaining {
                rebuilt = .memberAccess(target: rebuilt, member: rem)
            }
            return try checkExprFull(rebuilt, expectedType: expectedType, ctx: &ctx)
        }
        if case .variable(let typeName) = targetExpr,
           ctx.env.lookupVariable(typeName) == nil,
           ctx.env.lookupFunctionOrAlias(typeName) == nil,
           let (uDef, aliasTypeArgs) = resolveUnionReference(typeName, ctx: ctx) {
            guard let variant = uDef.variants.first(where: { $0.name == member }) else {
                throw LilaCompileError.invalidMatchVariant(union: uDef.name, variant: member)
            }
            let (e, t) = try checkUnionVariantConstruction(
                unionDef: uDef,
                variant: variant,
                explicitTypeArgs: aliasTypeArgs,
                args: [],
                expectedType: expectedType,
                tryErrorHint: tryErrHint,
                ctx: &ctx
            )
            return (e, t, nil)
        }
        if case .selfRef = targetExpr {
            if ctx.selfMode == nil && ctx.enclosingLocalSelfContext {
                throw LilaCompileError.pointerError("nested function cannot capture 'self' from 'init' or 'deinit'"
                )
            }
            if ctx.selfMode == nil && ctx.currentCallableScopeDepth != nil && ctx.currentSelfType != nil {
                throw LilaCompileError.closureError(
                    "'self' is used in the closure or nested function but not in its capture list"
                )
            }
            guard let selfType = ctx.currentSelfType, ctx.selfMode != nil else {
                throw LilaCompileError.selfOutsideObject
            }
            if let structDef = try lookupCheckedStruct(for: selfType, ctx: &ctx) {
                guard let fieldDef = structDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: selfType.descriptionName, member: member)
                }
                let origin: IsolationOrigin? = (ctx.isInStructDeinit && !isCopyableAndPointerFree(fieldDef.type, ctx: ctx))
                    ? IsolationOrigin(objectName: structDef.name, fieldName: member, pathDescription: "self.\(member)")
                    : nil
                return (.memberAccess(target: .selfRef, member: member), fieldDef.type, origin)
            } else if let objDef = try lookupCheckedObject(for: selfType, ctx: &ctx) {
                guard let fieldDef = objDef.fields.first(where: { $0.name == member }) else {
                    throw LilaCompileError.undefinedMember(type: selfType.descriptionName, member: member)
                }
                if let initState = ctx.initState, !initState.definitelyInitialized.contains(member) {
                    throw LilaCompileError.uninitializedField(type: initState.objectName, field: member)
                }
                let isCopyableConfinedInDomain = objDef.isIsolated
                    && !isNonCopyable(fieldDef.type, ctx: ctx)
                    && containsIsolatedPtr(fieldDef.type, ctx: ctx) != nil
                let origin: IsolationOrigin? = (fieldDef.visibility == .isolated && !isCopyableAndPointerFree(fieldDef.type, ctx: ctx) && !isCopyableConfinedInDomain)
                    ? IsolationOrigin(objectName: objDef.name, fieldName: member, pathDescription: "self.\(member)")
                    : nil
                return (.memberAccess(target: .selfRef, member: member), fieldDef.type, origin)
            } else {
                throw LilaCompileError.typeMismatch(expected: "struct or object", actual: selfType.descriptionName)
            }
        }
        ctx.lastExprProvenance = []
        let targetIsPathSegment: Bool = {
            switch targetExpr {
            case .variable, .memberAccess: return true
            default: return false
            }
        }()
        let savedMemberBaseFlag = ctx.isCheckingMemberAccessBase
        ctx.isCheckingMemberAccessBase = targetIsPathSegment
        let loweredTarget: LilaExpr
        let rawTargetType: LilaType
        let targetIsolation: IsolationOrigin?
        do {
            (loweredTarget, rawTargetType, targetIsolation) = try checkExprFull(targetExpr, expectedType: nil, ctx: &ctx)
            ctx.isCheckingMemberAccessBase = savedMemberBaseFlag
        } catch {
            ctx.isCheckingMemberAccessBase = savedMemberBaseFlag
            throw error
        }
        let targetProvenance = ctx.lastExprProvenance
        if !ctx.isCheckingMemberAccessBase, let accessPath = resolveAccessPath(for: fullExpr, ctx: ctx) {
            try checkBorrowLocks(accessing: accessPath, through: fullExpr, isWrite: false, ctx: ctx)
        }
        let targetType = unwrapPointerPointee(rawTargetType)
        func setMemberProvenance(for fieldType: LilaType) {
            if containsLocalType(fieldType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                if !targetProvenance.isEmpty {
                    ctx.lastExprProvenance = targetProvenance
                } else if let p = resolveAccessPath(for: targetExpr, ctx: ctx) {
                    let mode: BorrowLockMode = containsLocalMutPtr(fieldType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) ? .exclusive : .read
                    ctx.lastExprProvenance = [ProvenanceRoot(path: p, mode: mode)]
                } else {
                    ctx.lastExprProvenance = []
                }
            } else {
                ctx.lastExprProvenance = []
            }
        }
        if isAbstractType(targetType, ctx: ctx) {
            let caps = capabilities(for: targetType, ctx: ctx)
            guard let fieldCap = caps.fields[member] else {
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
            }
            let fieldIso: IsolationOrigin? = isCopyableAndPointerFree(fieldCap.type, ctx: ctx)
                ? nil
                : targetIsolation.map { IsolationOrigin(objectName: $0.objectName, fieldName: $0.fieldName, pathDescription: "\($0.pathDescription).\(member)") }
            setMemberProvenance(for: fieldCap.type)
            return (.memberAccess(target: loweredTarget, member: member), fieldCap.type, fieldIso)
        }
        if let structDef = try lookupCheckedStruct(for: targetType, ctx: &ctx) {
            guard let fieldDef = structDef.fields.first(where: { $0.name == member }) else {
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
            }
            let fieldIso: IsolationOrigin? = isCopyableAndPointerFree(fieldDef.type, ctx: ctx)
                ? nil
                : targetIsolation.map { IsolationOrigin(objectName: $0.objectName, fieldName: $0.fieldName, pathDescription: "\($0.pathDescription).\(member)") }
            setMemberProvenance(for: fieldDef.type)
            return (.memberAccess(target: loweredTarget, member: member), fieldDef.type, fieldIso)
        } else if let objDef = try lookupCheckedObject(for: targetType, ctx: &ctx) {
            guard let fieldDef = objDef.fields.first(where: { $0.name == member }) else {
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: member)
            }
            if fieldDef.visibility == .isolated {
                throw isolatedFieldAccessError(target: targetExpr, objName: objDef.name, fieldName: member, ctx: ctx)
            } else if fieldDef.visibility == .private && ctx.currentObjectType != objDef.name {
                throw LilaCompileError.inaccessibleMember(type: targetType.descriptionName, member: member)
            }
            let fieldIso: IsolationOrigin? = isCopyableAndPointerFree(fieldDef.type, ctx: ctx)
                ? nil
                : targetIsolation.map { IsolationOrigin(objectName: $0.objectName, fieldName: $0.fieldName, pathDescription: "\($0.pathDescription).\(member)") }
            setMemberProvenance(for: fieldDef.type)
            return (.memberAccess(target: loweredTarget, member: member), fieldDef.type, fieldIso)
        } else {
            throw LilaCompileError.typeMismatch(expected: "struct or object", actual: targetType.descriptionName)
        }
    }

    private static func checkMethodCallExpr(
        targetExpr: LilaExpr,
        methodName: String,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrHint: LilaType?,
        preCheckedTarget: (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?, provenance: [ProvenanceRoot])? = nil,
        preCheckedArgs: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]? = nil,
        preCheckedArgProvenances: [[ProvenanceRoot]]? = nil,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        if preCheckedTarget == nil,
           case .variable(let typeName) = targetExpr,
           ctx.env.lookupVariable(typeName) == nil,
           ctx.env.lookupFunctionOrAlias(typeName) == nil,
           let (uDef, aliasTypeArgs) = resolveUnionReference(typeName, ctx: ctx) {
            guard let variant = uDef.variants.first(where: { $0.name == methodName }) else {
                throw LilaCompileError.invalidMatchVariant(union: uDef.name, variant: methodName)
            }
            let (e, t) = try checkUnionVariantConstruction(
                unionDef: uDef,
                variant: variant,
                explicitTypeArgs: aliasTypeArgs,
                args: args,
                expectedType: expectedType,
                tryErrorHint: tryErrHint,
                ctx: &ctx
            )
            return (e, t, nil)
        }
        if case .selfRef = targetExpr,
           ctx.initState != nil,
           let selfType = ctx.currentSelfType,
           let objDef = try? lookupCheckedObject(for: selfType, ctx: &ctx),
           objDef.methods[methodName] == nil,
           let fieldType = try? functionFieldType(of: selfType, member: methodName, target: .selfRef, ctx: &ctx),
           case .function = fieldType {
            return try checkExprFull(
                .callValue(callee: .memberAccess(target: .selfRef, member: methodName), args: args),
                expectedType: expectedType,
                ctx: &ctx
            )
        }
        let loweredTarget: LilaExpr
        let rawTargetType: LilaType
        let receiverProvenance: [ProvenanceRoot]
        if let preT = preCheckedTarget {
            loweredTarget = preT.expr
            rawTargetType = preT.type
            receiverProvenance = preT.provenance
        } else {
            ctx.lastExprProvenance = []
            let (lt, rt) = try checkExpr(targetExpr, expectedType: nil, ctx: &ctx)
            loweredTarget = lt
            rawTargetType = rt
            receiverProvenance = ctx.lastExprProvenance
        }
        let targetType = unwrapPointerPointee(rawTargetType)

        // 0. Compile-time reflection descriptor methods
        if case .reflectDescriptor(let rType) = targetType {
            guard ctx.isInComptimeContext else {
                throw LilaCompileError.comptimeOnlyTypeUsedAtRuntime(
                    "reflection descriptor '\(rType.descriptionName)' cannot be used outside 'comptime'"
                )
            }
            let (e, t) = try checkReflectDescriptorMethod(
                rType,
                targetExpr: loweredTarget,
                method: methodName,
                args: args,
                ctx: &ctx
            )
            return (e, t, nil)
        }

        // 0b. Phase 1 scoped callback slicing: `withSlice(start, end, body)` and `withMutSlice(start, end, body)`
        if (methodName == "withSlice" || methodName == "withMutSlice"),
           case .generic(let baseName, let typeArgs) = targetType,
           (baseName == LilaStdlibNames.array || baseName == LilaStdlibNames.fixedArray),
           let elemType = typeArgs.first {
            if let syncHit = containsSyncPtr(elemType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                throw LilaCompileError.pointerError(
                    "cannot borrow elements of '\(targetType.descriptionName)' (containing '\(syncHit)') via '\(methodName)'"
                )
            }
            let isMut = (methodName == "withMutSlice")
            guard args.count == 3 else {
                throw LilaCompileError.argumentCountMismatch(expected: 3, actual: args.count)
            }
            let expectedLabels = ["start", "end", "body"]
            for (idx, arg) in args.enumerated() {
                if let label = arg.label, label != expectedLabels[idx] {
                    throw LilaCompileError.typeMismatch(expected: expectedLabels[idx], actual: label)
                }
                if arg.marker != .none {
                    let actDesc = (arg.marker == .mut) ? "'mut'" : "'take'"
                    throw LilaCompileError.pointerError("call-site marker mismatch for parameter '\(expectedLabels[idx])': expected no marker, found \(actDesc)"
                    )
                }
            }
            if isMut {
                _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod(methodName), ctx: &ctx)
            }
            let recvPath = resolveAccessPath(for: targetExpr, ctx: ctx)
            if pathTraversesMultipleMutOrLocalMultiple(targetExpr, ctx: ctx) {
                throw LilaCompileError.pointerError("cannot derive a borrowed view via '\(methodName)' through 'sync mut ptr'"
                )
            }
            if let rPath = recvPath {
                try checkBorrowLocks(accessing: rPath, through: targetExpr, isWrite: isMut, ctx: ctx)
                if isMut && ctx.iteratedPaths.contains(where: { $0.overlaps(rPath) }) {
                    throw LilaCompileError.pointerError("cannot call '\(methodName)' on collection while iterating over it in 'for..in'"
                    )
                }
            }
            let (loweredStart, startType, _) = try checkExprFull(args[0].expr, expectedType: .int64, ctx: &ctx)
            try checkTypeAssignableOrImplicitNewtype(actual: startType, expected: .int64, ctx: &ctx)
            let (loweredEnd, endType, _) = try checkExprFull(args[1].expr, expectedType: .int64, ctx: &ctx)
            try checkTypeAssignableOrImplicitNewtype(actual: endType, expected: .int64, ctx: &ctx)

            let viewName = isMut ? LilaStdlibNames.mutSlice : LilaStdlibNames.slice
            let viewType: LilaType = .generic(name: viewName, args: [elemType])
            try ensureTypeReady(viewType, ctx: &ctx)

            let bodyExpectedType: LilaType = .function(
                params: [viewType],
                returnType: expectedType ?? .inferred,
                effects: ctx.currentAllowedEffects,
                isPure: false
            )
            ctx.env.pushScope()
            defer { ctx.popScope() }
            if let rPath = recvPath {
                let lockDepth = ctx.env.scopes.count - 1
                ctx.activeBorrowLocks.append(ActiveBorrowLock(
                    ownerScopeDepth: lockDepth,
                    ownerVarName: methodName,
                    roots: [ProvenanceRoot(path: rPath, mode: isMut ? .exclusive : .read)]
                ))
            }
            let prevLocalClos = ctx.isCheckingLocalClosureArg
            ctx.isCheckingLocalClosureArg = true
            let (loweredBody, rawBodyType, _) = try checkExprFull(args[2].expr, expectedType: bodyExpectedType, ctx: &ctx)
            ctx.isCheckingLocalClosureArg = prevLocalClos

            let bodyFnType = rawBodyType.pointeeType ?? rawBodyType
            guard case .function(let bParams, let bRet, let bEffects, let bPure) = bodyFnType else {
                throw LilaCompileError.typeMismatch(expected: "function (\(viewType.descriptionName)) -> ...", actual: rawBodyType.descriptionName)
            }
            guard bParams.count == 1 && isTypeAssignable(viewType, to: bParams[0]) else {
                throw LilaCompileError.typeMismatch(
                    expected: "(\(viewType.descriptionName)) -> ...",
                    actual: bodyFnType.descriptionName
                )
            }
            try requireEffects(bEffects, operation: "calling '\(methodName)' callback", ctx: ctx)
            try requirePureCall(calleeIsPure: bPure, operation: "'\(methodName)' callback", ctx: &ctx)
            if containsLocalType(bRet, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                throw LilaCompileError.pointerError("'\(methodName)' callback cannot return local view '\(bRet.descriptionName)'"
                )
            }
            ctx.lastExprProvenance = []
            let sliceMethod = isMut ? "mutSlice" : "slice"
            let sliceExpr: LilaExpr = .methodCall(
                target: loweredTarget,
                method: sliceMethod,
                args: [LilaCallArg(expr: loweredStart), LilaCallArg(expr: loweredEnd)]
            )
            return (.callValue(callee: loweredBody, args: [LilaCallArg(expr: sliceExpr)]), bRet, nil)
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
            try requirePureCall(calleeIsPure: method.annotations.isPure, operation: "method '\(targetType.descriptionName).\(methodName)'", ctx: &ctx)
            if method.isMutating {
                _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod(methodName), ctx: &ctx)
            }
            let recvPath = resolveAccessPath(for: targetExpr, ctx: ctx)
            if containsLocalType(method.returnType, env: ctx.env, activeTypeParams: ctx.activeTypeParams),
               pathTraversesMultipleMutOrLocalMultiple(targetExpr, ctx: ctx) {
                throw LilaCompileError.pointerError("cannot derive a borrowed view via '\(methodName)' through 'sync mut ptr'"
                )
            }
            if let rPath = recvPath {
                try checkBorrowLocks(accessing: rPath, through: targetExpr, isWrite: method.isMutating, ctx: ctx)
            }
            if method.isMutating,
               let rPath = recvPath,
               ctx.iteratedPaths.contains(where: { $0.overlaps(rPath) }) {
                throw LilaCompileError.pointerError("cannot call mutating method '\(methodName)' on collection while iterating over it in 'for..in'"
                )
            }
            let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
                args,
                params: method.params,
                preChecked: preCheckedArgs,
                preCheckedProvenances: preCheckedArgProvenances,
                receiverPath: recvPath,
                receiverProvenance: receiverProvenance,
                receiverIsExclusive: method.isMutating,
                calleeEffects: reqEffects,
                ctx: &ctx
            )
            let lifetimeSources = effectiveLifetimeSources(
                explicit: method.annotations.lifetime,
                isMethod: true,
                isMutatingMethod: method.isMutating,
                returnType: method.returnType,
                env: ctx.env,
                activeTypeParams: ctx.activeTypeParams
            )
            try checkLifetimeArgsNotMultipleMut(
                lifetimeSources: lifetimeSources,
                params: method.params,
                targetExpr: targetExpr,
                args: args,
                ctx: ctx
            )
            let argPaths = args.map { resolveAccessPath(for: $0.expr, ctx: ctx) }
            ctx.lastExprProvenance = computeCallProvenance(
                lifetimeSources: lifetimeSources,
                params: method.params,
                receiverType: targetType,
                receiverPath: recvPath,
                receiverProvenance: receiverProvenance,
                returnIsMutable: containsLocalMutPtr(method.returnType, env: ctx.env, activeTypeParams: ctx.activeTypeParams),
                argPaths: argPaths,
                argProvenances: argProvenances,
                targetExpr: targetExpr,
                argExprs: args.map(\.expr),
                ctx: ctx
            )
            return (.methodCall(target: loweredTarget, method: methodName, args: loweredArgs), method.returnType, nil)
        }

        // 2. Concrete or generic object own method
        if let objDef = try lookupCheckedObject(for: targetType, ctx: &ctx), let method = objDef.methods[methodName] {
            if case .generic(let colBase, let colArgs) = targetType,
               [LilaStdlibNames.array, LilaStdlibNames.fixedArray, LilaStdlibNames.slice, LilaStdlibNames.mutSlice].contains(colBase),
               let elemType = colArgs.first {
                let borrowMethodsForSync: Set<String> = [
                    "at", "atMut", "slice", "sliceClosed", "sliceFrom", "sliceRange", "sliceClosedRange",
                    "mutSlice", "asSlice", "asMutSlice", "splitAt", "splitAtMut"
                ]
                if borrowMethodsForSync.contains(methodName),
                   let syncHit = containsSyncPtr(elemType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    throw LilaCompileError.pointerError(
                        "cannot borrow elements of '\(targetType.descriptionName)' (containing '\(syncHit)') via '\(methodName)'"
                    )
                }
                if ["get", "tryGet", "first", "last", "clone", "appendAll", "toArray"].contains(methodName),
                   isNonCopyable(elemType, ctx: ctx) {
                    if case .pointer(.single, _) = elemType {
                        throw LilaCompileError.pointerError("cannot copy single pointer element of type '\(elemType.descriptionName)' via '\(methodName)'"
                        )
                    }
                    throw LilaCompileError.pointerError("cannot copy non-copyable element of type '\(elemType.descriptionName)' via '\(methodName)'"
                    )
                }
            }
            if method.visibility == .private && ctx.currentObjectType != objDef.name {
                throw LilaCompileError.inaccessibleMember(type: targetType.descriptionName, member: methodName)
            }
            let (mEffects, mPure) = effectiveMemberEffects(method.annotations, on: objDef)
            try requireEffects(mEffects, operation: "method '\(targetType.descriptionName).\(methodName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: mPure, operation: "method '\(targetType.descriptionName).\(methodName)'", ctx: &ctx)
            let isLiteralSelf: Bool
            if case .selfRef = targetExpr { isLiteralSelf = true } else { isLiteralSelf = false }
            if objDef.isIsolated {
                if ctx.isInComptimeContext {
                    throw LilaCompileError.comptimeUnsupportedOperation(
                        "isolated object method '\(objDef.name).\(methodName)' cannot be called at compile time"
                    )
                }
                if method.visibility == .private && !isLiteralSelf {
                    let touchesConfined = method.params.contains { containsIsolatedPtr($0.type, ctx: ctx) != nil }
                        || containsIsolatedPtr(method.returnType, ctx: ctx) != nil
                    if touchesConfined {
                        throw LilaCompileError.isolationError(
                            "private method '\(objDef.name).\(methodName)' referencing 'isolated ptr' can only be called on 'self', not on another instance"
                        )
                    }
                }
            }
            if objDef.isSynchronized {
                if ctx.isInComptimeContext {
                    throw LilaCompileError.comptimeUnsupportedOperation(
                        "synchronized object method '\(objDef.name).\(methodName)' cannot be called at compile time"
                    )
                }
                if !(isLiteralSelf && ctx.currentSyncObjectName == objDef.name) {
                    ctx.env.syncCallGraph.recordDirectViolation(
                        from: ctx.currentCallableKey,
                        reason: "calls method '\(objDef.name).\(methodName)' on synchronized object '\(objDef.name)'"
                    )
                }
            } else if ctx.activeTypeParams.isEmpty {
                let calleeKey = "method:\(objDef.callGraphID).\(methodName)"
                ctx.env.syncCallGraph.setDisplayName("\(objDef.name).\(methodName)", for: calleeKey)
                ctx.env.syncCallGraph.recordEdge(from: ctx.currentCallableKey, to: calleeKey)
            }
            if method.isMutating && (!objDef.isSynchronized || isLiteralSelf) {
                _ = try checkMutableLValue(targetExpr, operation: .mutatingMethod(methodName), ctx: &ctx)
            }
            let recvPath = resolveAccessPath(for: targetExpr, ctx: ctx)
            if containsLocalType(method.returnType, env: ctx.env, activeTypeParams: ctx.activeTypeParams),
               pathTraversesMultipleMutOrLocalMultiple(targetExpr, ctx: ctx) {
                throw LilaCompileError.pointerError("cannot derive a borrowed view via '\(methodName)' through 'sync mut ptr'"
                )
            }
            if let rPath = recvPath {
                try checkBorrowLocks(accessing: rPath, through: targetExpr, isWrite: method.isMutating, ctx: ctx)
            }
            if method.isMutating,
               let rPath = recvPath,
               ctx.iteratedPaths.contains(where: { $0.overlaps(rPath) }) {
                throw LilaCompileError.pointerError("cannot call mutating method '\(methodName)' on collection while iterating over it in 'for..in'"
                )
            }
            let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
                args,
                params: method.params,
                preChecked: preCheckedArgs,
                preCheckedProvenances: preCheckedArgProvenances,
                receiverPath: recvPath,
                receiverProvenance: receiverProvenance,
                receiverIsExclusive: method.isMutating,
                calleeEffects: mEffects,
                ctx: &ctx,
                stripMismatchedLabels: false
            )
            let lifetimeSources = effectiveLifetimeSources(
                explicit: method.annotations.lifetime,
                isMethod: true,
                isMutatingMethod: method.isMutating,
                returnType: method.returnType,
                env: ctx.env,
                activeTypeParams: ctx.activeTypeParams
            )
            try checkLifetimeArgsNotMultipleMut(
                lifetimeSources: lifetimeSources,
                params: method.params,
                targetExpr: targetExpr,
                args: args,
                ctx: ctx
            )
            let argPaths = args.map { resolveAccessPath(for: $0.expr, ctx: ctx) }
            ctx.lastExprProvenance = computeCallProvenance(
                lifetimeSources: lifetimeSources,
                params: method.params,
                receiverType: targetType,
                receiverPath: recvPath,
                receiverProvenance: receiverProvenance,
                returnIsMutable: containsLocalMutPtr(method.returnType, env: ctx.env, activeTypeParams: ctx.activeTypeParams),
                argPaths: argPaths,
                argProvenances: argProvenances,
                targetExpr: targetExpr,
                argExprs: args.map(\.expr),
                ctx: ctx
            )
            return (.methodCall(target: loweredTarget, method: methodName, args: loweredArgs), method.returnType, nil)
        }

        // 2b. Field holding a function value: `obj.callback(args)`
        if let fieldType = try functionFieldType(of: targetType, member: methodName, target: targetExpr, ctx: &ctx), case .function = fieldType {
            return try checkExprFull(
                .callValue(callee: .memberAccess(target: targetExpr, member: methodName), args: args),
                expectedType: expectedType,
                ctx: &ctx
            )
        }

        // 2b2. `isSome()` / `isNone()` for non-copyable `Optional<T>`
        if let uInfo = try lookupCheckedUnionInfo(for: targetType, ctx: &ctx),
           uInfo.baseName == "Optional" {
            if (methodName == "isSome" || methodName == "isNone") && uInfo.def.methods[methodName] == nil {
                guard args.isEmpty else {
                    throw LilaCompileError.argumentCountMismatch(expected: 0, actual: args.count)
                }
                let someResult = (methodName == "isSome")
                let matchAst: LilaExpr = .matchExpr(
                    subject: loweredTarget,
                    arms: [
                        LilaMatchExprArm(
                            pattern: .variant(typeName: uInfo.runtimeName, name: "Some", subpatterns: [.wildcard]),
                            guardExpr: nil,
                            statements: [],
                            valueExpr: .boolean(someResult)
                        ),
                        LilaMatchExprArm(
                            pattern: .variant(typeName: uInfo.runtimeName, name: "None", subpatterns: []),
                            guardExpr: nil,
                            statements: [],
                            valueExpr: .boolean(!someResult)
                        ),
                    ]
                )
                return (matchAst, .bool, nil)
            }
        }

        // 2c. Concrete or generic union own method
        if let uInfo = try lookupCheckedUnionInfo(for: targetType, ctx: &ctx), let method = uInfo.def.methods[methodName] {
            if method.visibility == .private && ctx.currentObjectType != uInfo.def.name {
                throw LilaCompileError.inaccessibleMember(type: targetType.descriptionName, member: methodName)
            }
            let (mEffects, mPure) = effectiveMemberEffects(method.annotations, on: uInfo.def)
            try requireEffects(mEffects, operation: "method '\(targetType.descriptionName).\(methodName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: mPure, operation: "method '\(targetType.descriptionName).\(methodName)'", ctx: &ctx)
            if LilaStrictnessTracker.isResultType(targetType) {
                ctx.strictness.consumeResultValueIfVariable(targetExpr, env: ctx.env)
            }
            if ctx.activeTypeParams.isEmpty {
                let calleeKey = "method:\(uInfo.def.callGraphID).\(methodName)"
                ctx.env.syncCallGraph.setDisplayName("\(uInfo.def.name).\(methodName)", for: calleeKey)
                ctx.env.syncCallGraph.recordEdge(from: ctx.currentCallableKey, to: calleeKey)
            }
            let recvPath = resolveAccessPath(for: targetExpr, ctx: ctx)
            if containsLocalType(method.returnType, env: ctx.env, activeTypeParams: ctx.activeTypeParams),
               pathTraversesMultipleMutOrLocalMultiple(targetExpr, ctx: ctx) {
                throw LilaCompileError.pointerError("cannot derive a borrowed view via '\(methodName)' through 'sync mut ptr'"
                )
            }
            if let rPath = recvPath {
                try checkBorrowLocks(accessing: rPath, through: targetExpr, isWrite: false, ctx: ctx)
            }
            let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
                args,
                params: method.params,
                preChecked: preCheckedArgs,
                preCheckedProvenances: preCheckedArgProvenances,
                receiverPath: recvPath,
                receiverProvenance: receiverProvenance,
                receiverIsExclusive: false,
                calleeEffects: mEffects,
                ctx: &ctx,
                stripMismatchedLabels: false
            )
            let lifetimeSources = effectiveLifetimeSources(
                explicit: method.annotations.lifetime,
                isMethod: true,
                isMutatingMethod: false,
                returnType: method.returnType,
                env: ctx.env,
                activeTypeParams: ctx.activeTypeParams
            )
            try checkLifetimeArgsNotMultipleMut(
                lifetimeSources: lifetimeSources,
                params: method.params,
                targetExpr: targetExpr,
                args: args,
                ctx: ctx
            )
            let argPaths = args.map { resolveAccessPath(for: $0.expr, ctx: ctx) }
            ctx.lastExprProvenance = computeCallProvenance(
                lifetimeSources: lifetimeSources,
                params: method.params,
                receiverType: targetType,
                receiverPath: recvPath,
                receiverProvenance: receiverProvenance,
                returnIsMutable: containsLocalMutPtr(method.returnType, env: ctx.env, activeTypeParams: ctx.activeTypeParams),
                argPaths: argPaths,
                argProvenances: argProvenances,
                targetExpr: targetExpr,
                argExprs: args.map(\.expr),
                ctx: ctx
            )
            return (.methodCall(target: loweredTarget, method: methodName, args: loweredArgs), method.returnType, nil)
        }

        // 3. Built-in methods on built-in value types (`compare`, `hash`)
        if targetType.isBuiltInValueType {
            switch methodName {
            case "compare":
                try requireEffects(.none, operation: "method '\(targetType.descriptionName).compare'", ctx: ctx)
                try requirePureCall(calleeIsPure: true, operation: "method '\(targetType.descriptionName).compare'", ctx: &ctx)
                let loweredArgs = try checkCallArguments(
                    args,
                    params: [LilaParam(name: "other", type: targetType)],
                    ctx: &ctx,
                    stripMismatchedLabels: true
                )
                return (.intrinsicCall(name: "__builtinCompare", typeArgs: [targetType], args: [loweredTarget, loweredArgs[0].expr]), .int64, nil)
            case "hash":
                try requireEffects(.none, operation: "method '\(targetType.descriptionName).hash'", ctx: ctx)
                try requirePureCall(calleeIsPure: true, operation: "method '\(targetType.descriptionName).hash'", ctx: &ctx)
                _ = try checkCallArguments(args, params: [], ctx: &ctx)
                return (.intrinsicCall(name: "__builtinHash", typeArgs: [targetType], args: [loweredTarget]), .uint64, nil)
            default:
                throw LilaCompileError.undefinedMember(type: targetType.descriptionName, member: methodName)
            }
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

    static func effectiveMemberEffects(_ ann: LilaAnnotations, on unionDef: CheckedUnionDef) -> (effects: LilaEffectSet, isPure: Bool) {
        if ann.isPure || unionDef.annotations.isPure {
            return (.none, true)
        }
        let uDefault = unionDef.annotations.effectiveEffects(default: .none)
        return (ann.effectiveEffects(default: uDefault), false)
    }

    private static func checkArrayLiteral(
        _ elements: [LilaExpr],
        arrayInScope: Bool,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let arrayVisible = arrayInScope && ctx.env.lookupObject(LilaStdlibNames.array) != nil

        let effectiveExpected: LilaType? = {
            guard let exp = expectedType else { return nil }
            if case .generic = exp { return exp }
            if let underlying = ctx.env.immediateNewtypeUnderlying(exp),
               case .generic(let baseName, _) = underlying,
               (baseName == LilaStdlibNames.fixedArray || baseName == LilaStdlibNames.array) {
                return underlying
            }
            return nil
        }()

        if let exp = effectiveExpected, case .generic(let baseName, let typeArgs) = exp {
            if baseName == LilaStdlibNames.fixedArray {
                guard ctx.env.lookupObject(LilaStdlibNames.fixedArray) != nil else {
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
                let expectedElType = elemType.pointeeType ?? elemType
                for el in elements {
                    let (checkedEl, elType, elIso) = try checkExprFull(el, expectedType: expectedElType, ctx: &ctx)
                    if case .selfRef = el, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                        throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                        )
                    }
                    if let origin = elIso {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in an array literal"
                        )
                    }
                    if containsLocalType(elType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                        throw LilaCompileError.pointerError("local type '\(elType.descriptionName)' cannot be stored in a FixedArray"
                        )
                    }
                    let (finalEl, _, _) = try checkAndLowerPointerValueTransfer(
                        rawValueExpr: el,
                        loweredValue: checkedEl,
                        inferredType: elType,
                        targetType: elemType,
                        isMutableBinding: true,
                        contextDesc: "FixedArray literal element",
                        ctx: &ctx
                    )
                    recordVariableEscape(el, type: elType, context: "FixedArray literal", ctx: &ctx)
                    loweredElems.append(finalEl)
                }
                try ensureIsolatedPtrAllowedInContext(exp, contextDesc: "array literal", ctx: ctx)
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

            if baseName == LilaStdlibNames.array {
                guard ctx.env.lookupObject(LilaStdlibNames.array) != nil else {
                    throw LilaCompileError.undefinedType("Array")
                }
                guard typeArgs.count == 1 else {
                    throw LilaCompileError.genericArgumentCountMismatch(name: "Array", expected: 1, actual: typeArgs.count)
                }
                let elemType = typeArgs[0]
                var loweredElems: [LilaExpr] = []
                let expectedElType = elemType.pointeeType ?? elemType
                for el in elements {
                    let (checkedEl, elType, elIso) = try checkExprFull(el, expectedType: expectedElType, ctx: &ctx)
                    if case .selfRef = el, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                        throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                        )
                    }
                    if let origin = elIso {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in an array literal"
                        )
                    }
                    if containsLocalType(elType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                        throw LilaCompileError.pointerError("local type '\(elType.descriptionName)' cannot be stored in an Array"
                        )
                    }
                    let (finalEl, _, _) = try checkAndLowerPointerValueTransfer(
                        rawValueExpr: el,
                        loweredValue: checkedEl,
                        inferredType: elType,
                        targetType: elemType,
                        isMutableBinding: true,
                        contextDesc: "Array literal element",
                        ctx: &ctx
                    )
                    recordVariableEscape(el, type: elType, context: "Array literal", ctx: &ctx)
                    loweredElems.append(finalEl)
                }
                try ensureIsolatedPtrAllowedInContext(exp, contextDesc: "array literal", ctx: ctx)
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
        let seedChecked = try checkExprFull(elements[seedIdx], expectedType: nil, ctx: &ctx)
        let elemType = seedChecked.type
        guard elemType != .void && ctx.env.eraseToRuntimeType(elemType) != .void else {
            throw LilaCompileError.invalidArrayLiteral("array element cannot have type 'Void'")
        }
        var loweredElems: [LilaExpr] = []
        let expectedElType = elemType.pointeeType ?? elemType
        for (i, el) in elements.enumerated() {
            let (checkedEl, elType, elIso) = (i == seedIdx)
                ? seedChecked
                : try checkExprFull(el, expectedType: expectedElType, ctx: &ctx)
            if case .selfRef = el, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                )
            }
            if let origin = elIso {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in an array literal"
                )
            }
            if containsLocalType(elType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                throw LilaCompileError.pointerError("local type '\(elType.descriptionName)' cannot be stored in an Array"
                )
            }
            let (finalEl, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: el,
                loweredValue: checkedEl,
                inferredType: elType,
                targetType: elemType,
                isMutableBinding: true,
                contextDesc: "Array literal element",
                ctx: &ctx
            )
            recordVariableEscape(el, type: elType, context: "Array literal", ctx: &ctx)
            loweredElems.append(finalEl)
        }

        let arrType = LilaType.generic(name: LilaStdlibNames.array, args: [elemType])
        try ensureIsolatedPtrAllowedInContext(arrType, contextDesc: "array literal", ctx: ctx)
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

        func makeReflectArrayType(_ elemType: LilaType) throws -> LilaType {
            let arrType = LilaType.generic(name: LilaStdlibNames.array, args: [elemType])
            try ensureTypeReady(arrType, ctx: &ctx)
            return arrType
        }

        func resolveTargetType(_ t: LilaType) throws -> LilaType {
            let r = try ctx.env.resolveType(t, activeTypeParams: ctx.activeTypeParams, allowInternalBuffer: ctx.isInsideStdlib)
            let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
            return try resolveAssociatedType(selfResolved, ctx: ctx)
        }

        func resolveTargetAsTypeHandleExpr(_ t: LilaType?) throws -> LilaExpr? {
            guard case .custom(let name) = t, ctx.activeTypeParams[name] == nil else { return nil }
            if let (binding, depth) = ctx.env.lookupVariableWithDepth(name),
               binding.type == .reflectDescriptor(.typeInfo) {
                try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: false, ctx: ctx)
                return .variable(name)
            }
            return nil
        }

        func registerInvocationMetaIfUnique(
            origin: InvocationOrigin?,
            isAbstract: Bool,
            fallbackExpr: LilaExpr
        ) throws -> LilaExpr {
            if isAbstract {
                return fallbackExpr
            }
            if case .unique(let desc)? = origin {
                if ctx.isCheckingAbstractComptimeFunction {
                    return fallbackExpr
                }
                let key = ctx.env.freshCanonicalName(for: "__inv_meta")
                ctx.env.comptimeInvocationLiterals[key] = desc
                return .variable(key)
            }
            if case .unknown(let reason)? = origin {
                throw LilaCompileError.invocationNotStaticallyUnique(
                    "invocation passed to 'reflect.\(method)' is not statically unique: \(reason)"
                )
            }
            throw LilaCompileError.invocationNotStaticallyUnique(
                "invocation passed to 'reflect.\(method)' must be statically unique"
            )
        }

        func resolveTargetAsFunctionOrInvocationExpr(_ t: LilaType?) throws -> (LilaExpr, LilaType)? {
            guard case .custom(let name) = t else { return nil }
            if let paramT = comptimeParamType(name, ctx: ctx), case .function = paramT {
                return (.variable(name), paramT)
            }
            if ctx.activeTypeParams[name] == nil {
                if let (binding, depth) = ctx.env.lookupVariableWithDepth(name) {
                    if case .function = binding.type {
                        try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: false, ctx: ctx)
                        return (.variable(name), binding.type)
                    }
                    if case .pointer(_, .invocation) = binding.type {
                        try checkVariableAccessEffects(name: name, depth: depth, binding: binding, isWrite: false, ctx: ctx)
                        let metaExpr = try registerInvocationMetaIfUnique(
                            origin: binding.invocationOrigin,
                            isAbstract: binding.isAbstractComptimeInvocation,
                            fallbackExpr: .variable(name)
                        )
                        return (metaExpr, binding.type)
                    }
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
        case "name", "kind", "isStruct", "isObject", "isSynchronized", "isIsolated", "isLocal", "isUnion", "isNewtype",
             "isFunction", "isPointer", "isArray", "pointee", "pointerAccess",
             "isPointerMutable", "hasDeinit", "isFrozen", "elementType", "underlyingType", "isVoid",
             "isConcrete", "isInvocation", "isThreadHandle", "typeOf",
             "fields", "variants", "getObjSideEffects":
            let resolvedTargetType: LilaType?
            let outArgs: [LilaExpr]
            if let handleExpr = try resolveTargetAsTypeHandleExpr(rawTargetType) {
                guard rawArgs.isEmpty else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1, actual: 1 + rawArgs.count)
                }
                resolvedTargetType = nil
                outArgs = [handleExpr]
            } else if let rawT = rawTargetType {
                guard rawArgs.isEmpty else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1, actual: 1 + rawArgs.count)
                }
                resolvedTargetType = try resolveTargetType(rawT)
                outArgs = []
            } else {
                guard rawArgs.count == 1 else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1, actual: rawArgs.count)
                }
                let (argExpr, argType) = try checkExpr(rawArgs[0], expectedType: nil, ctx: &ctx)
                guard argType == .reflectDescriptor(.typeInfo) else {
                    throw LilaCompileError.typeMismatch(expected: "ReflectType", actual: argType.descriptionName)
                }
                resolvedTargetType = nil
                outArgs = [argExpr]
            }
            let retType: LilaType
            switch method {
            case "name", "kind": retType = .string
            case "pointerAccess": retType = .custom("ReflectPointerAccess")
            case "isStruct", "isObject", "isSynchronized", "isIsolated", "isLocal", "isUnion", "isNewtype",
                 "isFunction", "isPointer", "isArray", "isPointerMutable",
                 "hasDeinit", "isFrozen",
                 "isVoid", "isConcrete", "isInvocation", "isThreadHandle": retType = .bool
            case "pointee", "elementType", "underlyingType", "typeOf": retType = .reflectDescriptor(.typeInfo)
            case "fields": retType = try makeReflectArrayType(.reflectDescriptor(.fieldInfo))
            case "variants": retType = try makeReflectArrayType(.reflectDescriptor(.variantInfo))
            case "getObjSideEffects": retType = try makeReflectArrayType(.string)
            default: retType = .void
            }
            return (.reflectCall(method: method, targetType: resolvedTargetType, args: outArgs), retType)

        case "params", "args", "returnType", "getFuncSideEffects":
            let fnExpr: LilaExpr
            let fnType: LilaType
            if let resolvedPair = try resolveTargetAsFunctionOrInvocationExpr(rawTargetType) {
                guard rawArgs.isEmpty else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1, actual: 1 + rawArgs.count)
                }
                (fnExpr, fnType) = resolvedPair
            } else if rawTargetType == nil {
                guard rawArgs.count == 1 else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1, actual: rawArgs.count)
                }
                let (checkedExpr, checkedType, _) = try checkExprFull(rawArgs[0], expectedType: nil, ctx: &ctx)
                if case .pointer(_, .invocation) = checkedType {
                    fnExpr = try registerInvocationMetaIfUnique(
                        origin: ctx.lastExprInvocationOrigin,
                        isAbstract: ctx.lastExprIsAbstractComptimeInvocation,
                        fallbackExpr: checkedExpr
                    )
                } else {
                    fnExpr = checkedExpr
                }
                fnType = checkedType
            } else {
                throw LilaCompileError.typeMismatch(expected: "function or Invocation", actual: rawTargetType!.descriptionName)
            }
            switch fnType {
            case .function, .pointer(_, .invocation):
                break
            default:
                throw LilaCompileError.typeMismatch(expected: "function or Invocation", actual: fnType.descriptionName)
            }
            let retType: LilaType
            switch method {
            case "params", "args": retType = try makeReflectArrayType(.reflectDescriptor(.paramInfo))
            case "returnType": retType = .reflectDescriptor(.typeInfo)
            case "getFuncSideEffects": retType = try makeReflectArrayType(.string)
            default: retType = .void
            }
            return (.reflectCall(method: method, targetType: nil, args: [fnExpr]), retType)

        case "annotations", "sideEffects", "isPure", "hasAnnotation", "hasSideEffect":
            let expectedExtra = (method == "hasAnnotation" || method == "hasSideEffect") ? 1 : 0
            let resolvedTargetType: LilaType?
            var outArgs: [LilaExpr] = []
            if let fnPair = try resolveTargetAsFunctionOrInvocationExpr(rawTargetType) {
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
            } else if let handleExpr = try resolveTargetAsTypeHandleExpr(rawTargetType) {
                guard rawArgs.count == expectedExtra else {
                    throw LilaCompileError.argumentCountMismatch(expected: 1 + expectedExtra, actual: 1 + rawArgs.count)
                }
                resolvedTargetType = nil
                outArgs.append(handleExpr)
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
                let (firstExpr, firstType, _) = try checkExprFull(rawArgs[0], expectedType: nil, ctx: &ctx)
                switch firstType {
                case .function, .reflectDescriptor(.typeInfo):
                    outArgs.append(firstExpr)
                case .pointer(_, .invocation):
                    let metaExpr = try registerInvocationMetaIfUnique(
                        origin: ctx.lastExprInvocationOrigin,
                        isAbstract: ctx.lastExprIsAbstractComptimeInvocation,
                        fallbackExpr: firstExpr
                    )
                    outArgs.append(metaExpr)
                default:
                    throw LilaCompileError.typeMismatch(expected: "function, Invocation, or ReflectType", actual: firstType.descriptionName)
                }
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

        case "callerSideEffects":
            if rawTargetType != nil || !rawArgs.isEmpty {
                throw LilaCompileError.argumentCountMismatch(
                    expected: 0,
                    actual: (rawTargetType != nil ? 1 : 0) + rawArgs.count
                )
            }
            return (.reflectCall(method: "callerSideEffects", targetType: nil, args: []), try makeReflectArrayType(.string))

        case "callerPermitsSideEffect":
            if rawTargetType != nil || rawArgs.count != 1 {
                throw LilaCompileError.argumentCountMismatch(
                    expected: 1,
                    actual: (rawTargetType != nil ? 1 : 0) + rawArgs.count
                )
            }
            let (strExpr, strType) = try checkExpr(rawArgs[0], expectedType: .string, ctx: &ctx)
            guard strType == .string else {
                throw LilaCompileError.typeMismatch(expected: "String", actual: strType.descriptionName)
            }
            return (.reflectCall(method: "callerPermitsSideEffect", targetType: nil, args: [strExpr]), .bool)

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
        case (.typeInfo, "name"): return try noArgs(.string)
        case (.fieldInfo, "name"), (.fieldInfo, "typeName"): return try noArgs(.string)
        case (.fieldInfo, "type"): return try noArgs(.reflectDescriptor(.typeInfo))
        case (.fieldInfo, "isMutable"), (.fieldInfo, "isPublic"), (.fieldInfo, "isIsolated"): return try noArgs(.bool)
        case (.variantInfo, "name"): return try noArgs(.string)
        case (.variantInfo, "fieldCount"): return try noArgs(.int64)
        case (.variantInfo, "fieldName"), (.variantInfo, "fieldType"): return try oneArg(expected: .int64, returning: .string)
        case (.variantInfo, "fieldTypeHandle"): return try oneArg(expected: .int64, returning: .reflectDescriptor(.typeInfo))
        case (.paramInfo, "name"), (.paramInfo, "typeName"), (.paramInfo, "access"): return try noArgs(.string)
        case (.paramInfo, "type"): return try noArgs(.reflectDescriptor(.typeInfo))
        case (.paramInfo, "isMutable"), (.paramInfo, "isTransferred"): return try noArgs(.bool)
        default:
            throw LilaCompileError.undefinedMember(type: rType.descriptionName, member: method)
        }
    }

    // MARK: Custom Operator Lookup & Lowering

    private static func resolveCustomUnaryOperator(
        op: LilaOperatorSymbol,
        rawOperand: LilaExpr,
        operandExpr: LilaExpr,
        operandType: LilaType,
        operandIsolation: IsolationOrigin?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType)? {
        let key = OperatorKey(op: op, arity: 1)

        if isAbstractType(operandType, ctx: ctx) {
            let caps = capabilities(for: operandType, ctx: ctx)
            if let sigs = caps.operators[key] {
                for sig in sigs where sig.params == [operandType] {
                    let reqEffects = sig.annotations.effectiveEffects(default: .none)
                    try requireEffects(reqEffects, operation: "operator '\(op.rawValue)' on '\(operandType.descriptionName)'", ctx: ctx)
                    try requirePureCall(calleeIsPure: sig.annotations.isPure, operation: "operator '\(op.rawValue)'", ctx: &ctx)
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
            try requirePureCall(calleeIsPure: opPure, operation: "operator '\(op.rawValue)'", ctx: &ctx)
            if let origin = operandIsolation {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to custom operator '\(op.rawValue)'"
                )
            }
            let (finalOperand, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawOperand,
                loweredValue: operandExpr,
                inferredType: operandType,
                targetType: opDecl.params[0].type,
                isMutableBinding: false,
                contextDesc: "operator '\(op.rawValue)'",
                ctx: &ctx
            )
            recordVariableEscape(rawOperand, type: operandType, context: "operator '\(op.rawValue)'", ctx: &ctx)
            if ctx.activeTypeParams.isEmpty {
                let opKey = "op:\(objDef.callGraphID).\(op.mangledName)"
                ctx.env.syncCallGraph.setDisplayName("\(objDef.name).operator \(op.rawValue)", for: opKey)
                ctx.env.syncCallGraph.recordEdge(from: ctx.currentCallableKey, to: opKey)
            }
            let methodName = objectOperatorMethodName(op: op, arity: 1)
            return (.methodCall(target: finalOperand, method: methodName, args: []), opDecl.returnType)
        }

        if let uInfo = try lookupCheckedUnionInfo(for: operandType, ctx: &ctx), let opDecl = uInfo.def.operators[key] {
            if opDecl.visibility == .private && ctx.currentObjectType != uInfo.def.name {
                throw LilaCompileError.inaccessibleMember(type: operandType.descriptionName, member: "operator \(op.rawValue)")
            }
            let (opEff, opPure) = effectiveMemberEffects(opDecl.annotations, on: uInfo.def)
            try requireEffects(opEff, operation: "operator '\(op.rawValue)' on '\(operandType.descriptionName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: opPure, operation: "operator '\(op.rawValue)'", ctx: &ctx)
            if let origin = operandIsolation {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to custom operator '\(op.rawValue)'"
                )
            }
            let (finalOperand, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawOperand,
                loweredValue: operandExpr,
                inferredType: operandType,
                targetType: opDecl.params[0].type,
                isMutableBinding: false,
                contextDesc: "operator '\(op.rawValue)'",
                ctx: &ctx
            )
            recordVariableEscape(rawOperand, type: operandType, context: "operator '\(op.rawValue)'", ctx: &ctx)
            if ctx.activeTypeParams.isEmpty {
                let opKey = "op:\(uInfo.def.callGraphID).\(op.mangledName)"
                ctx.env.syncCallGraph.setDisplayName("\(uInfo.def.name).operator \(op.rawValue)", for: opKey)
                ctx.env.syncCallGraph.recordEdge(from: ctx.currentCallableKey, to: opKey)
            }
            let methodName = objectOperatorMethodName(op: op, arity: 1)
            return (.methodCall(target: finalOperand, method: methodName, args: []), opDecl.returnType)
        }

        return nil
    }

    private static func resolveCustomBinaryOperator(
        op: LilaOperatorSymbol,
        rawLhs: LilaExpr,
        lhs: LilaExpr,
        lhsType: LilaType,
        lhsIsolation: IsolationOrigin?,
        rawRhs: LilaExpr,
        rhs: LilaExpr,
        rhsType: LilaType,
        rhsIsolation: IsolationOrigin?,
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
                        try requirePureCall(calleeIsPure: sig.annotations.isPure, operation: "operator '\(op.rawValue)'", ctx: &ctx)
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
                        try requirePureCall(calleeIsPure: sig.annotations.isPure, operation: "operator '\(op.rawValue)'", ctx: &ctx)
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
            try requirePureCall(calleeIsPure: opPure, operation: "operator '\(op.rawValue)'", ctx: &ctx)
            if let origin = lhsIsolation {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to custom operator '\(op.rawValue)'"
                )
            }
            if let origin = rhsIsolation {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to custom operator '\(op.rawValue)'"
                )
            }
            let (finalLhs, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawLhs,
                loweredValue: lhs,
                inferredType: lhsType,
                targetType: opDecl.params[0].type,
                isMutableBinding: false,
                contextDesc: "operator '\(op.rawValue)'",
                ctx: &ctx
            )
            let (finalRhs, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawRhs,
                loweredValue: rhs,
                inferredType: rhsType,
                targetType: opDecl.params[1].type,
                isMutableBinding: false,
                contextDesc: "operator '\(op.rawValue)'",
                ctx: &ctx
            )
            recordVariableEscape(rawLhs, type: lhsType, context: "operator '\(op.rawValue)'", ctx: &ctx)
            recordVariableEscape(rawRhs, type: rhsType, context: "operator '\(op.rawValue)'", ctx: &ctx)
            if ctx.activeTypeParams.isEmpty {
                let opKey = "op:\(objDef.callGraphID).\(op.mangledName)"
                ctx.env.syncCallGraph.setDisplayName("\(objDef.name).operator \(op.rawValue)", for: opKey)
                ctx.env.syncCallGraph.recordEdge(from: ctx.currentCallableKey, to: opKey)
            }
            let methodName = objectOperatorMethodName(op: op, arity: 2)
            return (.methodCall(target: finalLhs, method: methodName, args: [LilaCallArg(expr: finalRhs)]), opDecl.returnType)
        }
        if let objDef = try lookupCheckedObject(for: rhsType, ctx: &ctx),
           let opDecl = objDef.operators[key],
           opDecl.params[0].type == lhsType && opDecl.params[1].type == rhsType {
            if opDecl.visibility == .private && ctx.currentObjectType != objDef.name {
                throw LilaCompileError.inaccessibleMember(type: rhsType.descriptionName, member: "operator \(op.rawValue)")
            }
            let (opEff, opPure) = effectiveMemberEffects(opDecl.annotations, on: objDef)
            try requireEffects(opEff, operation: "operator '\(op.rawValue)' on '\(rhsType.descriptionName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: opPure, operation: "operator '\(op.rawValue)'", ctx: &ctx)
            if let origin = lhsIsolation {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to custom operator '\(op.rawValue)'"
                )
            }
            if let origin = rhsIsolation {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to custom operator '\(op.rawValue)'"
                )
            }
            let (finalLhs, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawLhs,
                loweredValue: lhs,
                inferredType: lhsType,
                targetType: opDecl.params[0].type,
                isMutableBinding: false,
                contextDesc: "operator '\(op.rawValue)'",
                ctx: &ctx
            )
            let (finalRhs, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawRhs,
                loweredValue: rhs,
                inferredType: rhsType,
                targetType: opDecl.params[1].type,
                isMutableBinding: false,
                contextDesc: "operator '\(op.rawValue)'",
                ctx: &ctx
            )
            recordVariableEscape(rawLhs, type: lhsType, context: "operator '\(op.rawValue)'", ctx: &ctx)
            recordVariableEscape(rawRhs, type: rhsType, context: "operator '\(op.rawValue)'", ctx: &ctx)
            if ctx.activeTypeParams.isEmpty {
                let opKey = "op:\(objDef.callGraphID).\(op.mangledName)"
                ctx.env.syncCallGraph.setDisplayName("\(objDef.name).operator \(op.rawValue)", for: opKey)
                ctx.env.syncCallGraph.recordEdge(from: ctx.currentCallableKey, to: opKey)
            }
            let methodName = objectOperatorMethodName(op: op, arity: 2)
            return (.methodCall(target: finalRhs, method: methodName, args: [LilaCallArg(expr: finalLhs)]), opDecl.returnType)
        }

        // Check `union`-declared operator on lhs, then rhs
        func checkUnionBinaryOp(ownerType: LilaType, targetOperand: Bool) throws -> (LilaExpr, LilaType)? {
            guard let uInfo = try lookupCheckedUnionInfo(for: ownerType, ctx: &ctx),
                  let opDecl = uInfo.def.operators[key],
                  opDecl.params[0].type == lhsType && opDecl.params[1].type == rhsType else {
                return nil
            }
            if opDecl.visibility == .private && ctx.currentObjectType != uInfo.def.name {
                throw LilaCompileError.inaccessibleMember(type: ownerType.descriptionName, member: "operator \(op.rawValue)")
            }
            let (opEff, opPure) = effectiveMemberEffects(opDecl.annotations, on: uInfo.def)
            try requireEffects(opEff, operation: "operator '\(op.rawValue)' on '\(ownerType.descriptionName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: opPure, operation: "operator '\(op.rawValue)'", ctx: &ctx)
            if let origin = lhsIsolation {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to custom operator '\(op.rawValue)'"
                )
            }
            if let origin = rhsIsolation {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to custom operator '\(op.rawValue)'"
                )
            }
            let (finalLhs, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawLhs,
                loweredValue: lhs,
                inferredType: lhsType,
                targetType: opDecl.params[0].type,
                isMutableBinding: false,
                contextDesc: "operator '\(op.rawValue)'",
                ctx: &ctx
            )
            let (finalRhs, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawRhs,
                loweredValue: rhs,
                inferredType: rhsType,
                targetType: opDecl.params[1].type,
                isMutableBinding: false,
                contextDesc: "operator '\(op.rawValue)'",
                ctx: &ctx
            )
            recordVariableEscape(rawLhs, type: lhsType, context: "operator '\(op.rawValue)'", ctx: &ctx)
            recordVariableEscape(rawRhs, type: rhsType, context: "operator '\(op.rawValue)'", ctx: &ctx)
            if ctx.activeTypeParams.isEmpty {
                let opKey = "op:\(uInfo.def.callGraphID).\(op.mangledName)"
                ctx.env.syncCallGraph.setDisplayName("\(uInfo.def.name).operator \(op.rawValue)", for: opKey)
                ctx.env.syncCallGraph.recordEdge(from: ctx.currentCallableKey, to: opKey)
            }
            let methodName = objectOperatorMethodName(op: op, arity: 2)
            let target = targetOperand ? finalLhs : finalRhs
            let arg = targetOperand ? finalRhs : finalLhs
            return (.methodCall(target: target, method: methodName, args: [LilaCallArg(expr: arg)]), opDecl.returnType)
        }
        if let res = try checkUnionBinaryOp(ownerType: lhsType, targetOperand: true) {
            return res
        }
        if let res = try checkUnionBinaryOp(ownerType: rhsType, targetOperand: false) {
            return res
        }

        return nil
    }

    // MARK: Generic Monomorphization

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
        case .invocation(let returnType, _, _), .threadHandle(let returnType):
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
            if ctx.deferFunctionConstants && stDef.deinitBody != nil {
                ctx.didDeferInstantiation = true
                return
            }
            if ctx.env.instantiatedStructs[mangled] != nil { return }
            if ctx.activeMonoKeys.contains(mangled) { return }
            guard ctx.activeMonoKeys.count < 32 else {
                throw LilaCompileError.genericRecursionLimitExceeded(mangled)
            }
            ctx.activeMonoKeys.append(mangled)
            defer { ctx.activeMonoKeys.removeLast() }

            var map: [String: LilaType] = [:]
            for (i, tp) in stDef.typeParams.enumerated() { map[tp.name] = args[i] }
            let monoFields = try stDef.fields.map {
                LilaStructField(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx))
            }
            let subDeinit: [LilaStmt]? = try stDef.deinitBody.map { body in
                try body.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
            }
            let monoDef = CheckedStructDef(
                isLocal: stDef.isLocal,
                name: mangled,
                typeParams: [],
                conformances: [],
                fields: monoFields,
                deinitBody: subDeinit,
                definingScopeDepth: stDef.definingScopeDepth
            )
            ctx.env.instantiatedStructs[mangled] = monoDef
            let loweredDeinit: [LilaStmt]?
            do {
                for f in monoFields {
                    let pos: PointerTypePosition = stDef.isLocal
                        ? .localField(owner: type.descriptionName, name: f.name)
                        : .field(owner: type.descriptionName, name: f.name)
                    try validatePointerType(f.type, position: pos, isTake: false, ctx: ctx)
                    if let syncHit = containsSyncPtr(f.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                        throw LilaCompileError.pointerError(
                            "user-defined struct '\(type.descriptionName)' cannot store '\(syncHit)' in field '\(f.name)'"
                        )
                    }
                    try ensureTypeReady(f.type, ctx: &ctx)
                }
                if let rawDeinit = subDeinit {
                    let depth = min(stDef.definingScopeDepth, ctx.env.scopes.count - 1)
                    let savedScopes = Array(ctx.env.scopes.dropFirst(depth + 1))
                    ctx.env.scopes = Array(ctx.env.scopes.prefix(depth + 1))
                    defer { ctx.env.scopes.append(contentsOf: savedScopes) }
                    let isComptimeOnlyMono = containsComptimeOnlyType(type)
                    let hasConfinedArgs = args.contains { containsIsolatedPtr($0, ctx: ctx) != nil }
                    loweredDeinit = try ctx.withMonomorphizedBody { ctx -> [LilaStmt] in
                        let deinitKey = "deinit:\(mangled)"
                        ctx.isCheckingConfinedGenericContainer = hasConfinedArgs
                        ctx.currentCallableKey = deinitKey
                        ctx.currentSyncObjectName = nil
                        ctx.isInsideSyncContext = false
                        ctx.env.syncCallGraph.setDisplayName("\(type.descriptionName).deinit", for: deinitKey)
                        ctx.activeTypeParams = [:]
                        ctx.currentAssociatedTypes = [:]
                        ctx.currentReturnType = .void
                        ctx.currentObjectType = nil
                        ctx.currentSelfType = type
                        ctx.selfMode = .deinitializing
                        ctx.enclosingLocalSelfContext = false
                        ctx.initState = nil
                        ctx.activeLoopInitCheck = nil
                        ctx.isInStructDeinit = true
                        ctx.loopDepth = 0
                        ctx.currentAllowedEffects = .all
                        ctx.currentIsPure = false
                        ctx.isInComptimeContext = isComptimeOnlyMono
                        ctx.env.pushScope()
                        defer { ctx.popScope() }
                        let fieldScopeIdx = ctx.env.scopes.count - 1
                        ctx.structDeinitFieldScopeDepth = fieldScopeIdx
                        ctx.structDeinitFields = Set(monoFields.map(\.name))
                        for field in monoFields {
                            let origin: IsolationOrigin? = isCopyableAndPointerFree(field.type, ctx: ctx)
                                ? nil
                                : IsolationOrigin(objectName: type.descriptionName, fieldName: field.name, pathDescription: field.name)
                            ctx.env.scopes[fieldScopeIdx].variables[field.name] = CheckedVarBinding(
                                type: field.type,
                                isMutable: true,
                                isolationOrigin: origin
                            )
                            if let origin = origin {
                                ctx.isolatedVariables[VarKey(scopeDepth: fieldScopeIdx, name: field.name)] = origin
                            }
                        }
                        ctx.env.pushScope()
                        defer { ctx.popScope() }
                        let bodyScopeIdx = ctx.env.scopes.count - 1
                        ctx.currentCallableScopeDepth = bodyScopeIdx
                        return try checkStatementList(rawDeinit, ctx: &ctx)
                    }
                } else {
                    loweredDeinit = nil
                }
            } catch {
                ctx.env.instantiatedStructs.removeValue(forKey: mangled)
                throw error
            }
            let erasedFields = monoFields.map { LilaStructField(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type)) }
            let monoDecl: LilaStmt = .structDecl(visibility: .private, isLocal: stDef.isLocal, name: mangled, typeParams: [], conformances: [], fields: erasedFields, deinitBody: loweredDeinit)
            ctx.env.cachedMonoDecls[mangled] = monoDecl
            ctx.emittedMonoDeclsByDepth[stDef.definingScopeDepth, default: []].append(monoDecl)
            return
        }

        if let uDef = ctx.env.lookupUnion(baseName), !uDef.typeParams.isEmpty {
            try verifyTypeArgsAgainstParams(name: baseName, typeParams: uDef.typeParams, args: args, selfType: type, ctx: ctx)
            let hasMembers = !uDef.rawMethods.isEmpty || !uDef.rawOperators.isEmpty
            if ctx.deferFunctionConstants && hasMembers {
                ctx.didDeferInstantiation = true
                return
            }
            if ctx.env.instantiatedUnions[mangled] != nil { return }
            if ctx.activeMonoKeys.contains(mangled) { return }
            guard ctx.activeMonoKeys.count < 32 else {
                throw LilaCompileError.genericRecursionLimitExceeded(mangled)
            }
            ctx.activeMonoKeys.append(mangled)
            defer { ctx.activeMonoKeys.removeLast() }

            var map: [String: LilaType] = [:]
            for (i, tp) in uDef.typeParams.enumerated() { map[tp.name] = args[i] }
            map = withComptimeValueTypes(map, typeParams: uDef.typeParams)

            let monoVariants = try uDef.variants.map { variant in
                if baseName == "Result", variant.name == "Ok", args.count >= 1,
                   args[0] == .void || ctx.env.eraseToRuntimeType(args[0]) == .void {
                    return LilaUnionVariant(name: "Ok", fields: [])
                }
                return LilaUnionVariant(
                    name: variant.name,
                    fields: try variant.fields.map {
                        LilaStructField(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx))
                    }
                )
            }
            var subAssoc: [String: LilaType] = [:]
            for (k, v) in uDef.associatedTypes {
                subAssoc[k] = try substituteType(v, map: map, selfType: type, ctx: ctx)
            }

            let skipAllBuiltInMethods = uDef.isBuiltIn && args.contains(where: { isNonCopyable($0, ctx: ctx) || containsComptimeOnlyType($0) })
            let isResultVoidT = uDef.isBuiltIn && baseName == "Result" && args.count >= 1 && (args[0] == .void || ctx.env.eraseToRuntimeType(args[0]) == .void)
            let allowedResultVoidMethods: Set<String> = ["isOk", "isErr", "err"]

            var subMethodMap: [String: LilaObjectMethod] = [:]
            var subMethodList: [LilaObjectMethod] = []
            if !skipAllBuiltInMethods {
                for m in uDef.rawMethods {
                    if isResultVoidT && !allowedResultVoidMethods.contains(m.name) {
                        continue
                    }
                    let oldPrefix = "\(uDef.name).\(m.name).where"
                    let newPrefix = "\(mangled).\(m.name).where"
                    let p = try m.params.map {
                        LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx), isTake: $0.isTake)
                    }
                    let ret = try substituteType(m.returnType, map: map, selfType: type, ctx: ctx)
                    let b = try m.body.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                    let w = try m.whereDecls.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                    let sm = LilaObjectMethod(
                        annotations: m.annotations,
                        visibility: m.visibility,
                        isMutating: false,
                        name: m.name,
                        params: p,
                        returnType: ret,
                        body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix),
                        whereDecls: rewriteWherePrefix(in: w, from: oldPrefix, to: newPrefix)
                    )
                    subMethodMap[m.name] = sm
                    subMethodList.append(sm)
                }
            }
            var subOperatorMap: [OperatorKey: LilaOperatorDecl] = [:]
            var subOperatorList: [LilaOperatorDecl] = []
            for opDecl in uDef.rawOperators {
                let oldPrefix = "\(uDef.name).op_\(opDecl.op.mangledName).where"
                let newPrefix = "\(mangled).op_\(opDecl.op.mangledName).where"
                let p = try opDecl.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx), isTake: $0.isTake)
                }
                let ret = try substituteType(opDecl.returnType, map: map, selfType: type, ctx: ctx)
                let b = try opDecl.body.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                let w = try opDecl.whereDecls.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                let sop = LilaOperatorDecl(
                    annotations: opDecl.annotations,
                    visibility: opDecl.visibility,
                    op: opDecl.op,
                    params: p,
                    returnType: ret,
                    body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix),
                    whereDecls: rewriteWherePrefix(in: w, from: oldPrefix, to: newPrefix)
                )
                subOperatorMap[OperatorKey(op: opDecl.op, arity: p.count)] = sop
                subOperatorList.append(sop)
            }

            let monoDef = CheckedUnionDef(
                annotations: uDef.annotations,
                name: mangled,
                callGraphID: mangled,
                typeParams: [],
                conformances: [],
                associatedTypes: subAssoc,
                variants: monoVariants,
                methods: subMethodMap,
                operators: subOperatorMap,
                definingScopeDepth: uDef.definingScopeDepth,
                isBuiltIn: uDef.isBuiltIn
            )
            // Register BEFORE recursing into variant fields/methods so recursive generic unions terminate cleanly.
            ctx.env.instantiatedUnions[mangled] = monoDef

            let loweredMethods: [LilaObjectMethod]
            let loweredOpMethods: [LilaObjectMethod]
            do {
                for v in monoVariants {
                    for f in v.fields {
                        if !uDef.isBuiltIn,
                           let syncHit = containsSyncPtr(f.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                            throw LilaCompileError.pointerError(
                                "user-defined union '\(type.descriptionName)' cannot store '\(syncHit)' in variant '\(v.name).\(f.name)'"
                            )
                        }
                        try ensureTypeReady(f.type, ctx: &ctx)
                    }
                }
                if subMethodList.isEmpty && subOperatorList.isEmpty {
                    loweredMethods = []
                    loweredOpMethods = []
                } else {
                    let depth = min(uDef.definingScopeDepth, ctx.env.scopes.count - 1)
                    let savedScopes = Array(ctx.env.scopes.dropFirst(depth + 1))
                    ctx.env.scopes = Array(ctx.env.scopes.prefix(depth + 1))
                    defer { ctx.env.scopes.append(contentsOf: savedScopes) }

                    let uDefault = uDef.annotations.effectiveEffects(default: .none)
                    let uIsPure = uDef.annotations.isPure
                    let isComptimeOnlyMono = containsComptimeOnlyType(type)
                    let hasConfinedArgs = args.contains { containsIsolatedPtr($0, ctx: ctx) != nil }

                    (loweredMethods, loweredOpMethods) = try ctx.withMonomorphizedBody {
                        ctx -> ([LilaObjectMethod], [LilaObjectMethod]) in
                        ctx.isCheckingConfinedGenericContainer = hasConfinedArgs
                        ctx.activeTypeParams = [:]
                        ctx.currentAssociatedTypes = subAssoc
                        ctx.isInComptimeContext = isComptimeOnlyMono
                        ctx.enclosingLocalSelfContext = false
                        ctx.structDeinitFields = []
                        ctx.structDeinitFieldScopeDepth = nil
                        if uDef.isBuiltIn || ctx.env.stdlibCanonicalNames.contains(baseName) {
                            ctx.isInsideStdlib = true
                        }
                        if baseName.hasPrefix(LilaStdlibNames.threadsPrefix) {
                            ctx.isInsideStdThreadsModule = true
                        }
                        ctx.currentStrictness = ctx.declStrictness[baseName] ?? .easy

                        var methodsOut: [LilaObjectMethod] = []
                        for m in subMethodList {
                            let methodKey = "method:\(mangled).\(m.name)"
                            ctx.currentCallableKey = methodKey
                            ctx.isInsideSyncContext = false
                            ctx.currentSyncObjectName = nil
                            ctx.env.syncCallGraph.setDisplayName("\(type.descriptionName).\(m.name)", for: methodKey)
                            ctx.currentReturnType = m.returnType
                            ctx.currentObjectType = mangled
                            ctx.currentSelfType = type
                            ctx.selfMode = .readOnly
                            ctx.initState = nil
                            ctx.activeLoopInitCheck = nil
                            ctx.isInStructDeinit = false
                            ctx.loopDepth = 0
                            ctx.movedVariables = []
                            ctx.activeLoopMovedCheck = nil
                            ctx.currentIsPure = m.annotations.isPure || uIsPure
                            ctx.currentAllowedEffects = ctx.currentIsPure ? .none : m.annotations.effectiveEffects(default: uDefault)
                            try ensureTypeReady(m.returnType, ctx: &ctx)
                            let loweredBody: [LilaStmt]
                            if !m.whereDecls.isEmpty {
                                for param in m.params { try ensureTypeReady(param.type, ctx: &ctx) }
                                (loweredBody, _) = try checkCallableBodyWithWhere(
                                    whereDecls: m.whereDecls,
                                    body: m.body,
                                    enclosingDisplayName: "\(mangled).\(m.name)",
                                    enclosingParams: m.params,
                                    enclosingReturnType: m.returnType,
                                    enclosingAllowedEffects: ctx.currentAllowedEffects,
                                    enclosingIsPure: ctx.currentIsPure,
                                    enclosingSelfMode: ctx.selfMode,
                                    ctx: &ctx
                                )
                            } else {
                                ctx.env.pushScope()
                                defer { ctx.popScope() }
                                let mScopeIdx = ctx.env.scopes.count - 1
                                ctx.currentCallableScopeDepth = mScopeIdx
                                ctx.currentParamNames = Set(m.params.map(\.name))
                                ctx.currentParamScopeDepth = mScopeIdx
                                for param in m.params {
                                    try ensureTypeReady(param.type, ctx: &ctx)
                                    let isLocal = param.type.pointerKind?.isLocal ?? false
                                    ctx.env.scopes[mScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                                }
                                loweredBody = try checkStatementList(m.body, ctx: &ctx)
                            }
                            try enforceDefiniteReturn(body: loweredBody, returnType: m.returnType, callableName: "\(type.descriptionName).\(m.name)")
                            let erasedParams = m.params.map {
                                LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTake: $0.isTake)
                            }
                            methodsOut.append(LilaObjectMethod(
                                annotations: m.annotations,
                                visibility: m.visibility,
                                isMutating: false,
                                name: m.name,
                                params: erasedParams,
                                returnType: ctx.env.eraseToRuntimeType(m.returnType),
                                body: loweredBody
                            ))
                        }

                        var opMethodsOut: [LilaObjectMethod] = []
                        for opDecl in subOperatorList {
                            let opKey = "op:\(mangled).\(opDecl.op.mangledName)"
                            ctx.currentCallableKey = opKey
                            ctx.isInsideSyncContext = false
                            ctx.currentSyncObjectName = nil
                            ctx.env.syncCallGraph.setDisplayName("\(type.descriptionName).operator \(opDecl.op.rawValue)", for: opKey)
                            ctx.currentReturnType = opDecl.returnType
                            ctx.currentObjectType = mangled
                            ctx.currentSelfType = type
                            ctx.selfMode = nil
                            ctx.initState = nil
                            ctx.activeLoopInitCheck = nil
                            ctx.isInStructDeinit = false
                            ctx.loopDepth = 0
                            ctx.movedVariables = []
                            ctx.activeLoopMovedCheck = nil
                            ctx.currentIsPure = opDecl.annotations.isPure || uIsPure
                            ctx.currentAllowedEffects = ctx.currentIsPure ? .none : opDecl.annotations.effectiveEffects(default: uDefault)
                            try ensureTypeReady(opDecl.returnType, ctx: &ctx)
                            let loweredBody: [LilaStmt]
                            if !opDecl.whereDecls.isEmpty {
                                for param in opDecl.params { try ensureTypeReady(param.type, ctx: &ctx) }
                                (loweredBody, _) = try checkCallableBodyWithWhere(
                                    whereDecls: opDecl.whereDecls,
                                    body: opDecl.body,
                                    enclosingDisplayName: "\(mangled).operator \(opDecl.op.rawValue)",
                                    enclosingParams: opDecl.params,
                                    enclosingReturnType: opDecl.returnType,
                                    enclosingAllowedEffects: ctx.currentAllowedEffects,
                                    enclosingIsPure: ctx.currentIsPure,
                                    ctx: &ctx
                                )
                            } else {
                                ctx.env.pushScope()
                                defer { ctx.popScope() }
                                let oScopeIdx = ctx.env.scopes.count - 1
                                ctx.currentCallableScopeDepth = oScopeIdx
                                ctx.currentParamNames = Set(opDecl.params.map(\.name))
                                ctx.currentParamScopeDepth = oScopeIdx
                                for param in opDecl.params {
                                    try ensureTypeReady(param.type, ctx: &ctx)
                                    let isLocal = param.type.pointerKind?.isLocal ?? false
                                    ctx.env.scopes[oScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                                }
                                loweredBody = try checkStatementList(opDecl.body, ctx: &ctx)
                            }
                            try enforceDefiniteReturn(body: loweredBody, returnType: opDecl.returnType, callableName: "\(type.descriptionName).operator \(opDecl.op.rawValue)")
                            opMethodsOut.append(lowerObjectOperatorToMethod(opDecl, selfType: type, env: ctx.env, checkedBody: loweredBody))
                        }

                        return (methodsOut, opMethodsOut)
                    }
                }
            } catch {
                ctx.env.instantiatedUnions.removeValue(forKey: mangled)
                throw error
            }

            let erasedVariants = monoVariants.map { variant in
                LilaUnionVariant(
                    name: variant.name,
                    fields: variant.fields.map { LilaStructField(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type)) }
                )
            }
            let monoDecl: LilaStmt = .unionDecl(
                visibility: .private,
                annotations: uDef.annotations,
                name: mangled,
                typeParams: [],
                conformances: [],
                variants: erasedVariants,
                associatedTypes: [],
                methods: loweredMethods + loweredOpMethods,
                operators: []
            )
            ctx.env.cachedMonoDecls[mangled] = monoDecl
            ctx.emittedMonoDeclsByDepth[uDef.definingScopeDepth, default: []].append(monoDecl)
            return
        }

        if let objDef = ctx.env.lookupObject(baseName), !objDef.typeParams.isEmpty {
            try verifyTypeArgsAgainstParams(name: baseName, typeParams: objDef.typeParams, args: args, selfType: type, ctx: ctx)
            if ctx.deferFunctionConstants {
                ctx.didDeferInstantiation = true
                return
            }
            if ctx.env.instantiatedObjects[mangled] != nil { return }
            if ctx.activeMonoKeys.contains(mangled) { return }
            guard ctx.activeMonoKeys.count < 32 else {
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
                let oldPrefix = "\(objDef.name).init.where"
                let newPrefix = "\(mangled).init.where"
                let p = try initDef.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx), isTake: $0.isTake, isMutable: $0.isMutable)
                }
                let b = try initDef.body.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                let w = try initDef.whereDecls.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                return LilaObjectInit(
                    annotations: initDef.annotations,
                    visibility: initDef.visibility,
                    params: p,
                    body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix),
                    whereDecls: rewriteWherePrefix(in: w, from: oldPrefix, to: newPrefix)
                )
            }
            let subDeinit: LilaObjectDeinit? = try objDef.deinitDecl.map { deinitDef in
                let oldPrefix = "\(objDef.name).deinit.where"
                let newPrefix = "\(mangled).deinit.where"
                let b = try deinitDef.body.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                let w = try deinitDef.whereDecls.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                return LilaObjectDeinit(
                    annotations: deinitDef.annotations,
                    body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix),
                    whereDecls: rewriteWherePrefix(in: w, from: oldPrefix, to: newPrefix)
                )
            }
            var subMethodMap: [String: LilaObjectMethod] = [:]
            var subMethodList: [LilaObjectMethod] = []
            for m in objDef.rawMethods {
                let oldPrefix = "\(objDef.name).\(m.name).where"
                let newPrefix = "\(mangled).\(m.name).where"
                let p = try m.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx), isTake: $0.isTake, isMutable: $0.isMutable)
                }
                let ret = try substituteType(m.returnType, map: map, selfType: type, ctx: ctx)
                let b = try m.body.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                let w = try m.whereDecls.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                let sm = LilaObjectMethod(
                    annotations: m.annotations,
                    visibility: m.visibility,
                    isMutating: m.isMutating,
                    name: m.name,
                    params: p,
                    returnType: ret,
                    body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix),
                    whereDecls: rewriteWherePrefix(in: w, from: oldPrefix, to: newPrefix)
                )
                subMethodMap[m.name] = sm
                subMethodList.append(sm)
            }
            var subOperatorMap: [OperatorKey: LilaOperatorDecl] = [:]
            var subOperatorList: [LilaOperatorDecl] = []
            for opDecl in objDef.rawOperators {
                let oldPrefix = "\(objDef.name).op_\(opDecl.op.mangledName).where"
                let newPrefix = "\(mangled).op_\(opDecl.op.mangledName).where"
                let p = try opDecl.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx), isTake: $0.isTake)
                }
                let ret = try substituteType(opDecl.returnType, map: map, selfType: type, ctx: ctx)
                let b = try opDecl.body.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                let w = try opDecl.whereDecls.map { try substituteStmt($0, map: map, selfType: type, ctx: ctx) }
                let sop = LilaOperatorDecl(
                    annotations: opDecl.annotations,
                    visibility: opDecl.visibility,
                    op: opDecl.op,
                    params: p,
                    returnType: ret,
                    body: rewriteWherePrefix(in: b, from: oldPrefix, to: newPrefix),
                    whereDecls: rewriteWherePrefix(in: w, from: oldPrefix, to: newPrefix)
                )
                subOperatorMap[OperatorKey(op: opDecl.op, arity: p.count)] = sop
                subOperatorList.append(sop)
            }

            // Register signature BEFORE checking bodies so self-recursive references work.
            ctx.env.instantiatedObjects[mangled] = CheckedObjectDef(
                annotations: objDef.annotations,
                isLocal: objDef.isLocal,
                isSynchronized: objDef.isSynchronized,
                isIsolated: objDef.isIsolated,
                name: mangled,
                callGraphID: mangled,
                typeParams: [],
                conformances: [],
                associatedTypes: subAssoc,
                fields: subFields,
                initializer: subInit,
                deinitDecl: subDeinit,
                methods: subMethodMap,
                operators: subOperatorMap,
                definingScopeDepth: objDef.definingScopeDepth
            )

            let depth = min(objDef.definingScopeDepth, ctx.env.scopes.count - 1)
            let savedScopes = Array(ctx.env.scopes.dropFirst(depth + 1))
            ctx.env.scopes = Array(ctx.env.scopes.prefix(depth + 1))
            var pushedObjWhereMono = false
            if let ws = ctx.env.objectWhereScopes[baseName] {
                ctx.env.scopes.append(ws)
                pushedObjWhereMono = true
            }
            defer {
                if pushedObjWhereMono {
                    ctx.env.popScope()
                }
                ctx.env.scopes.append(contentsOf: savedScopes)
            }

            let objDefault = objDef.annotations.effectiveEffects(default: .none)
            let objIsPure = objDef.annotations.isPure
            let isComptimeOnlyMono = containsComptimeOnlyType(type)
            let loweredFields: [LilaObjectField]
            let loweredInit: LilaObjectInit?
            let loweredDeinit: LilaObjectDeinit?
            let loweredMethods: [LilaObjectMethod]
            let loweredOpMethods: [LilaObjectMethod]
            do {
                (loweredFields, loweredInit, loweredDeinit, loweredMethods, loweredOpMethods) = try ctx.withMonomorphizedBody {
                    ctx -> ([LilaObjectField], LilaObjectInit?, LilaObjectDeinit?, [LilaObjectMethod], [LilaObjectMethod]) in
                    ctx.activeTypeParams = [:]
                    ctx.currentAssociatedTypes = subAssoc
                    ctx.isCheckingConfinedGenericContainer = !objDef.isIsolated && args.contains { containsIsolatedPtr($0, ctx: ctx) != nil }
                    ctx.isInComptimeContext = isComptimeOnlyMono
                    ctx.enclosingLocalSelfContext = false
                    ctx.structDeinitFields = []
                    ctx.structDeinitFieldScopeDepth = nil
                    if ctx.env.stdlibCanonicalNames.contains(baseName) {
                        ctx.isInsideStdlib = true
                    }
                    if baseName.hasPrefix(LilaStdlibNames.threadsPrefix) {
                        ctx.isInsideStdThreadsModule = true
                    }

                    var fieldsOut: [LilaObjectField] = []
                    for field in subFields {
                        let pos: PointerTypePosition = objDef.isLocal
                            ? .localField(owner: type.descriptionName, name: field.name)
                            : .field(owner: type.descriptionName, name: field.name)
                        try validatePointerType(field.type, position: pos, isTake: false, ctx: ctx)
                        if objDef.isIsolated {
                            if field.visibility != .isolated {
                                throw LilaCompileError.isolationError(
                                    "isolated object '\(type.descriptionName)' cannot declare '\(field.visibility == .public ? "public" : "private")' field '\(field.name)'; all fields of an 'isolated object' are isolated to the object"
                                )
                            }
                            ctx.currentIsolatedObjectName = mangled
                            ctx.isInIsolatedMutableContext = true
                        } else if !ctx.isCheckingConfinedGenericContainer {
                            try forbidIsolatedPtrEverywhere(field.type, contextDesc: "field '\(type.descriptionName).\(field.name)'", ctx: ctx)
                        }
                        if field.visibility == .isolated && !objDef.isIsolated {
                            try validateIsolatedFieldType(field.type, objectName: type.descriptionName, fieldName: field.name, ctx: ctx)
                        }
                        if ![LilaStdlibNames.array, LilaStdlibNames.fixedArray].contains(baseName),
                           let syncHit = containsSyncPtr(field.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                            throw LilaCompileError.pointerError(
                                "user-defined object '\(type.descriptionName)' cannot store '\(syncHit)' in field '\(field.name)'"
                            )
                        }
                        try ensureTypeReady(field.type, ctx: &ctx)
                        var loweredDefault: LilaExpr? = nil
                        if let defaultExpr = field.defaultValue {
                            let fieldInitKey = "fieldInit:\(mangled).\(field.name)"
                            ctx.currentCallableKey = fieldInitKey
                            ctx.isInsideSyncContext = objDef.isSynchronized
                            ctx.currentSyncObjectName = nil
                            if objDef.isSynchronized {
                                ctx.env.syncCallGraph.registerSyncContextNode(fieldInitKey, displayName: "\(type.descriptionName).\(field.name)")
                            } else {
                                ctx.env.syncCallGraph.setDisplayName("\(type.descriptionName).\(field.name)", for: fieldInitKey)
                            }
                            ctx.currentObjectType = objDef.isIsolated ? mangled : nil
                            ctx.currentSelfType = objDef.isIsolated ? type : nil
                            ctx.selfMode = nil
                            ctx.initState = nil
                            ctx.activeLoopInitCheck = nil
                            ctx.isInStructDeinit = false
                            ctx.currentAllowedEffects = .none
                            ctx.currentIsPure = !objDef.isSynchronized
                            let expectedDefaultType = field.type.pointeeType ?? field.type
                            let (checkedDefault, defaultType, defaultIso) = try checkExprFull(defaultExpr, expectedType: expectedDefaultType, ctx: &ctx)
                            if let origin = defaultIso {
                                throw LilaCompileError.isolationError(
                                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be used as default initializer for field '\(type.descriptionName).\(field.name)'"
                                )
                            }
                            let (finalDefault, _, _) = try checkAndLowerPointerValueTransfer(
                                rawValueExpr: defaultExpr,
                                loweredValue: checkedDefault,
                                inferredType: defaultType,
                                targetType: field.type,
                                isMutableBinding: field.isMutable,
                                contextDesc: "default initializer for field '\(type.descriptionName).\(field.name)'",
                                ctx: &ctx
                            )
                            loweredDefault = finalDefault
                        }
                        ctx.currentIsolatedObjectName = nil
                        ctx.isInIsolatedMutableContext = false
                        fieldsOut.append(LilaObjectField(
                            visibility: field.visibility,
                            isMutable: field.isMutable,
                            name: field.name,
                            type: ctx.env.eraseToRuntimeType(field.type),
                            defaultValue: loweredDefault
                        ))
                    }
                    if objDef.isSynchronized {
                        try validateSynchronizedObjectFields(objectName: type.descriptionName, fields: subFields, ctx: ctx)
                    }

                    var initOut: LilaObjectInit? = nil
                    if let initDef = subInit {
                        let initKey = "init:\(mangled)"
                        ctx.currentCallableKey = initKey
                        ctx.isInsideSyncContext = objDef.isSynchronized
                        ctx.currentSyncObjectName = objDef.isSynchronized ? mangled : nil
                        ctx.currentIsolatedObjectName = objDef.isIsolated ? mangled : nil
                        ctx.isInIsolatedMutableContext = objDef.isIsolated
                        defer {
                            ctx.currentIsolatedObjectName = nil
                            ctx.isInIsolatedMutableContext = false
                        }
                        if objDef.isSynchronized {
                            ctx.env.syncCallGraph.registerSyncContextNode(initKey, displayName: "\(type.descriptionName).init")
                        } else {
                            ctx.env.syncCallGraph.setDisplayName("\(type.descriptionName).init", for: initKey)
                        }
                        if objDef.isIsolated {
                            for p in initDef.params {
                                try forbidIsolatedPtrEverywhere(p.type, contextDesc: "initializer parameter '\(type.descriptionName).init(\(p.name))'", ctx: ctx)
                            }
                        }
                        ctx.currentReturnType = .void
                        ctx.currentObjectType = mangled
                        ctx.currentSelfType = type
                        ctx.selfMode = .initializing
                        ctx.isInStructDeinit = false
                        ctx.loopDepth = 0
                        ctx.movedVariables = []
                        ctx.activeLoopMovedCheck = nil
                        ctx.activeBorrowLocks = []
                        ctx.lastExprProvenance = []
                        ctx.currentCallableLifetime = nil
                        ctx.currentIsPure = initDef.annotations.isPure || objIsPure
                        ctx.currentAllowedEffects = ctx.currentIsPure ? .none : initDef.annotations.effectiveEffects(default: objDefault)
                        let defaultInitFields = Set(subFields.filter { $0.defaultValue != nil }.map(\.name))
                        let initStateVal = InitDefiniteState(
                            objectName: type.descriptionName,
                            allFieldNames: subFields.map(\.name),
                            letFieldNames: Set(subFields.filter { !$0.isMutable }.map(\.name)),
                            definitelyInitialized: defaultInitFields,
                            maybeAssignedLetFields: []
                        )
                        let loweredBody: [LilaStmt]
                        let finalInitState: InitDefiniteState?
                        if !initDef.whereDecls.isEmpty {
                            for param in initDef.params { try ensureTypeReady(param.type, ctx: &ctx) }
                            (loweredBody, finalInitState) = try checkCallableBodyWithWhere(
                                whereDecls: initDef.whereDecls,
                                body: initDef.body,
                                enclosingDisplayName: "\(mangled).init",
                                enclosingParams: initDef.params,
                                enclosingReturnType: .void,
                                enclosingAllowedEffects: ctx.currentAllowedEffects,
                                enclosingIsPure: ctx.currentIsPure,
                                enclosingInitState: initStateVal,
                                enclosingSelfMode: .initializing,
                                ctx: &ctx
                            )
                            ctx.initState = nil
                            ctx.activeLoopInitCheck = nil
                        } else {
                            ctx.initState = initStateVal
                            ctx.activeLoopInitCheck = nil
                            ctx.env.pushScope()
                            defer {
                                ctx.popScope()
                                ctx.initState = nil
                                ctx.activeLoopInitCheck = nil
                            }
                            let initScopeIdx = ctx.env.scopes.count - 1
                            ctx.currentCallableScopeDepth = initScopeIdx
                            ctx.currentParamNames = Set(initDef.params.map(\.name))
                            ctx.currentParamScopeDepth = initScopeIdx
                            for param in initDef.params {
                                try ensureTypeReady(param.type, ctx: &ctx)
                                let isLocal = param.type.pointerKind?.isLocal ?? false
                                ctx.env.scopes[initScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                            }
                            loweredBody = try checkStatementList(initDef.body, ctx: &ctx)
                            finalInitState = ctx.initState
                        }
                        if !branchAlwaysExits(initDef.body), let missing = finalInitState?.firstUninitializedField() {
                            throw LilaCompileError.uninitializedField(type: type.descriptionName, field: missing)
                        }
                        let erasedParams = initDef.params.map {
                            LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
                        }
                        initOut = LilaObjectInit(
                            annotations: initDef.annotations,
                            visibility: initDef.visibility,
                            params: erasedParams,
                            body: loweredBody
                        )
                    }

                    var deinitOut: LilaObjectDeinit? = nil
                    if let deinitDef = subDeinit {
                        let deinitKey = "deinit:\(mangled)"
                        ctx.currentCallableKey = deinitKey
                        ctx.isInsideSyncContext = false
                        ctx.currentSyncObjectName = nil
                        ctx.currentIsolatedObjectName = objDef.isIsolated ? mangled : nil
                        ctx.isInIsolatedMutableContext = objDef.isIsolated
                        defer {
                            ctx.currentIsolatedObjectName = nil
                            ctx.isInIsolatedMutableContext = false
                        }
                        ctx.env.syncCallGraph.setDisplayName("\(type.descriptionName).deinit", for: deinitKey)
                        ctx.currentReturnType = .void
                        ctx.currentObjectType = mangled
                        ctx.currentSelfType = type
                        ctx.selfMode = .deinitializing
                        ctx.initState = nil
                        ctx.activeLoopInitCheck = nil
                        ctx.isInStructDeinit = false
                        ctx.loopDepth = 0
                        ctx.movedVariables = []
                        ctx.activeLoopMovedCheck = nil
                        ctx.activeBorrowLocks = []
                        ctx.lastExprProvenance = []
                        ctx.currentCallableLifetime = nil
                        ctx.currentIsPure = deinitDef.annotations.isPure || objIsPure
                        ctx.currentAllowedEffects = ctx.currentIsPure ? .none : deinitDef.annotations.effectiveEffects(default: objDefault)
                        let loweredDeinitBody: [LilaStmt]
                        if !deinitDef.whereDecls.isEmpty {
                            (loweredDeinitBody, _) = try checkCallableBodyWithWhere(
                                whereDecls: deinitDef.whereDecls,
                                body: deinitDef.body,
                                enclosingDisplayName: "\(mangled).deinit",
                                enclosingParams: [],
                                enclosingReturnType: .void,
                                enclosingAllowedEffects: ctx.currentAllowedEffects,
                                enclosingIsPure: ctx.currentIsPure,
                                enclosingSelfMode: .deinitializing,
                                ctx: &ctx
                            )
                        } else {
                            ctx.env.pushScope()
                            defer { ctx.popScope() }
                            let dScopeIdx = ctx.env.scopes.count - 1
                            ctx.currentCallableScopeDepth = dScopeIdx
                            ctx.currentParamNames = []
                            ctx.currentParamScopeDepth = dScopeIdx
                            loweredDeinitBody = try checkStatementList(deinitDef.body, ctx: &ctx)
                        }
                        deinitOut = LilaObjectDeinit(annotations: deinitDef.annotations, body: loweredDeinitBody)
                    }

                    let skipCopyMethodsForNonCopyable: Set<String> = {
                        guard [LilaStdlibNames.array, LilaStdlibNames.fixedArray, LilaStdlibNames.slice, LilaStdlibNames.mutSlice].contains(baseName),
                              let elemType = args.first else {
                            return []
                        }
                        var skipped: Set<String> = []
                        if isNonCopyable(elemType, ctx: ctx) {
                            skipped.formUnion(["get", "tryGet", "first", "last", "clone", "appendAll", "toArray"])
                        }
                        if containsSyncPtr(elemType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) != nil {
                            skipped.formUnion([
                                "at", "atMut", "slice", "sliceClosed", "sliceFrom", "sliceRange", "sliceClosedRange",
                                "mutSlice", "asSlice", "asMutSlice", "splitAt", "splitAtMut"
                            ])
                        }
                        return skipped
                    }()
                    var methodsOut: [LilaObjectMethod] = []
                    for m in subMethodList {
                        if skipCopyMethodsForNonCopyable.contains(m.name) {
                            let erasedParams = m.params.map {
                                LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
                            }
                            methodsOut.append(LilaObjectMethod(
                                annotations: m.annotations,
                                visibility: m.visibility,
                                isMutating: m.isMutating,
                                name: m.name,
                                params: erasedParams,
                                returnType: ctx.env.eraseToRuntimeType(m.returnType),
                                body: []
                            ))
                            continue
                        }
                        let methodKey = "method:\(mangled).\(m.name)"
                        ctx.currentCallableKey = methodKey
                        ctx.isInsideSyncContext = objDef.isSynchronized
                        ctx.currentSyncObjectName = objDef.isSynchronized ? mangled : nil
                        ctx.currentIsolatedObjectName = objDef.isIsolated ? mangled : nil
                        ctx.isInIsolatedMutableContext = objDef.isIsolated && m.isMutating
                        defer {
                            ctx.currentIsolatedObjectName = nil
                            ctx.isInIsolatedMutableContext = false
                        }
                        if objDef.isIsolated && m.visibility == .public {
                            for p in m.params {
                                try forbidIsolatedPtrEverywhere(p.type, contextDesc: "public method parameter '\(type.descriptionName).\(m.name)(\(p.name))'", ctx: ctx)
                            }
                            if m.returnType != .void {
                                try forbidIsolatedPtrEverywhere(m.returnType, contextDesc: "public method return type of '\(type.descriptionName).\(m.name)'", ctx: ctx)
                            }
                        }
                        if objDef.isSynchronized {
                            ctx.env.syncCallGraph.registerSyncContextNode(methodKey, displayName: "\(type.descriptionName).\(m.name)")
                        } else {
                            ctx.env.syncCallGraph.setDisplayName("\(type.descriptionName).\(m.name)", for: methodKey)
                        }
                        ctx.currentReturnType = m.returnType
                        ctx.currentObjectType = mangled
                        ctx.currentSelfType = type
                        ctx.selfMode = m.isMutating ? .mutating : .readOnly
                        ctx.initState = nil
                        ctx.activeLoopInitCheck = nil
                        ctx.isInStructDeinit = false
                        ctx.loopDepth = 0
                        ctx.movedVariables = []
                        ctx.activeLoopMovedCheck = nil
                        ctx.activeBorrowLocks = []
                        ctx.lastExprProvenance = []
                        ctx.currentCallableLifetime = effectiveLifetimeSources(
                            explicit: m.annotations.lifetime,
                            isMethod: true,
                            isMutatingMethod: m.isMutating,
                            returnType: m.returnType,
                            env: ctx.env,
                            activeTypeParams: ctx.activeTypeParams
                        )
                        ctx.currentIsPure = m.annotations.isPure || objIsPure
                        ctx.currentAllowedEffects = ctx.currentIsPure ? .none : m.annotations.effectiveEffects(default: objDefault)
                        try ensureTypeReady(m.returnType, ctx: &ctx)
                        let loweredBody: [LilaStmt]
                        if !m.whereDecls.isEmpty {
                            for param in m.params { try ensureTypeReady(param.type, ctx: &ctx) }
                            (loweredBody, _) = try checkCallableBodyWithWhere(
                                whereDecls: m.whereDecls,
                                body: m.body,
                                enclosingDisplayName: "\(mangled).\(m.name)",
                                enclosingParams: m.params,
                                enclosingReturnType: m.returnType,
                                enclosingAllowedEffects: ctx.currentAllowedEffects,
                                enclosingIsPure: ctx.currentIsPure,
                                enclosingSelfMode: ctx.selfMode,
                                ctx: &ctx
                            )
                        } else {
                            ctx.env.pushScope()
                            defer { ctx.popScope() }
                            let mScopeIdx = ctx.env.scopes.count - 1
                            ctx.currentCallableScopeDepth = mScopeIdx
                            ctx.currentParamNames = Set(m.params.map(\.name))
                            ctx.currentParamScopeDepth = mScopeIdx
                            for param in m.params {
                                try ensureTypeReady(param.type, ctx: &ctx)
                                let isLocal = param.type.pointerKind?.isLocal ?? false
                                ctx.env.scopes[mScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                            }
                            loweredBody = try checkStatementList(m.body, ctx: &ctx)
                        }
                        try enforceDefiniteReturn(body: loweredBody, returnType: m.returnType, callableName: "\(type.descriptionName).\(m.name)")
                        let erasedParams = m.params.map {
                            LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isMutable: $0.isMutable)
                        }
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
                        let opKey = "op:\(mangled).\(opDecl.op.mangledName)"
                        ctx.currentCallableKey = opKey
                        ctx.isInsideSyncContext = false
                        ctx.currentSyncObjectName = nil
                        ctx.currentIsolatedObjectName = nil
                        ctx.isInIsolatedMutableContext = false
                        if objDef.isIsolated {
                            for p in opDecl.params {
                                try forbidIsolatedPtrEverywhere(p.type, contextDesc: "operator '\(type.descriptionName).\(opDecl.op.rawValue)' parameter '\(p.name)'", ctx: ctx)
                            }
                            if opDecl.returnType != .void {
                                try forbidIsolatedPtrEverywhere(opDecl.returnType, contextDesc: "operator '\(type.descriptionName).\(opDecl.op.rawValue)' return type", ctx: ctx)
                            }
                        }
                        ctx.env.syncCallGraph.setDisplayName("\(type.descriptionName).operator \(opDecl.op.rawValue)", for: opKey)
                        ctx.currentReturnType = opDecl.returnType
                        ctx.currentObjectType = mangled
                        ctx.currentSelfType = type
                        ctx.selfMode = nil
                        ctx.initState = nil
                        ctx.activeLoopInitCheck = nil
                        ctx.isInStructDeinit = false
                        ctx.loopDepth = 0
                        ctx.movedVariables = []
                        ctx.activeLoopMovedCheck = nil
                        ctx.activeBorrowLocks = []
                        ctx.lastExprProvenance = []
                        ctx.currentCallableLifetime = nil
                        ctx.currentIsPure = opDecl.annotations.isPure || objIsPure
                        ctx.currentAllowedEffects = ctx.currentIsPure ? .none : opDecl.annotations.effectiveEffects(default: objDefault)
                        try ensureTypeReady(opDecl.returnType, ctx: &ctx)
                        let loweredBody: [LilaStmt]
                        if !opDecl.whereDecls.isEmpty {
                            for param in opDecl.params { try ensureTypeReady(param.type, ctx: &ctx) }
                            (loweredBody, _) = try checkCallableBodyWithWhere(
                                whereDecls: opDecl.whereDecls,
                                body: opDecl.body,
                                enclosingDisplayName: "\(mangled).operator \(opDecl.op.rawValue)",
                                enclosingParams: opDecl.params,
                                enclosingReturnType: opDecl.returnType,
                                enclosingAllowedEffects: ctx.currentAllowedEffects,
                                enclosingIsPure: ctx.currentIsPure,
                                ctx: &ctx
                            )
                        } else {
                            ctx.env.pushScope()
                            defer { ctx.popScope() }
                            let oScopeIdx = ctx.env.scopes.count - 1
                            ctx.currentCallableScopeDepth = oScopeIdx
                            ctx.currentParamNames = Set(opDecl.params.map(\.name))
                            ctx.currentParamScopeDepth = oScopeIdx
                            for param in opDecl.params {
                                try ensureTypeReady(param.type, ctx: &ctx)
                                let isLocal = param.type.pointerKind?.isLocal ?? false
                                ctx.env.scopes[oScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(for: param, containsLocalAccess: isLocal)
                            }
                            loweredBody = try checkStatementList(opDecl.body, ctx: &ctx)
                        }
                        try enforceDefiniteReturn(body: loweredBody, returnType: opDecl.returnType, callableName: "\(type.descriptionName).operator \(opDecl.op.rawValue)")
                        opMethodsOut.append(lowerObjectOperatorToMethod(opDecl, selfType: type, env: ctx.env, checkedBody: loweredBody))
                    }

                    return (fieldsOut, initOut, deinitOut, methodsOut, opMethodsOut)
                }
            } catch {
                ctx.env.instantiatedObjects.removeValue(forKey: mangled)
                throw error
            }

            let monoDecl: LilaStmt = .objectDecl(
                visibility: .private,
                annotations: objDef.annotations,
                isSynchronized: objDef.isSynchronized,
                isIsolated: objDef.isIsolated,
                isLocal: objDef.isLocal,
                name: mangled,
                typeParams: [],
                conformances: [],
                associatedTypes: [],
                fields: loweredFields,
                initializer: loweredInit,
                deinitDecl: loweredDeinit,
                methods: loweredMethods + loweredOpMethods,
                operators: [],
                whereDecls: []
            )
            ctx.env.cachedMonoDecls[mangled] = monoDecl
            ctx.emittedMonoDeclsByDepth[objDef.definingScopeDepth, default: []].append(monoDecl)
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

    private static func typeParamAllowsVoid(_ tpName: String, in sig: CheckedFunctionSig) -> Bool {
        func allowsVoidInParam(_ type: LilaType) -> Bool {
            switch type {
            case .custom(let n):
                return n != tpName
            case .generic(_, let args):
                return args.allSatisfy { !containsAnyTypeParam($0, [tpName]) }
            case .buffer(let elem):
                return !containsAnyTypeParam(elem, [tpName])
            case .pointer(_, let pointee):
                if case .invocation(let ret, _, _) = pointee {
                    return allowsVoidInReturnOrContainer(ret)
                }
                if case .threadHandle(let ret) = pointee {
                    return allowsVoidInReturnOrContainer(ret)
                }
                return !containsAnyTypeParam(pointee, [tpName])
            case .associated(let base, _):
                return !containsAnyTypeParam(base, [tpName])
            case .function(let params, let ret, _, _):
                return params.allSatisfy { !containsAnyTypeParam($0, [tpName]) } && allowsVoidInReturnOrContainer(ret)
            case .invocation(let ret, _, _), .threadHandle(let ret):
                return allowsVoidInReturnOrContainer(ret)
            default:
                return true
            }
        }
        func allowsVoidInReturnOrContainer(_ type: LilaType) -> Bool {
            switch type {
            case .custom(let n) where n == tpName:
                return true
            case .pointer(_, let pointee):
                if case .invocation(let ret, _, _) = pointee {
                    return allowsVoidInReturnOrContainer(ret)
                }
                if case .threadHandle(let ret) = pointee {
                    return allowsVoidInReturnOrContainer(ret)
                }
                return !containsAnyTypeParam(pointee, [tpName])
            case .invocation(let ret, _, _), .threadHandle(let ret):
                return allowsVoidInReturnOrContainer(ret)
            case .function(let params, let ret, _, _):
                return params.allSatisfy { !containsAnyTypeParam($0, [tpName]) } && allowsVoidInReturnOrContainer(ret)
            default:
                return !containsAnyTypeParam(type, [tpName])
            }
        }
        return sig.params.allSatisfy { allowsVoidInParam($0.type) } && allowsVoidInReturnOrContainer(sig.returnType)
    }

    private static func verifyTypeArgsAgainstParams(
        name: String,
        typeParams: [LilaTypeParam],
        args: [LilaType],
        selfType: LilaType?,
        allowVoidForParams: Set<String> = [],
        ctx: CheckContext
    ) throws {
        guard args.count == typeParams.count else {
            throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: typeParams.count, actual: args.count)
        }
        let effectiveAllowVoid = (name == "Result") ? allowVoidForParams.union(["T"]) : allowVoidForParams
        var map: [String: LilaType] = [:]
        for (i, tp) in typeParams.enumerated() {
            if tp.kind == .type,
               !effectiveAllowVoid.contains(tp.name),
               (args[i] == .void || ctx.env.eraseToRuntimeType(args[i]) == .void) {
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
        case .int8: return v >= Int64(Int8.min) && v <= Int64(Int8.max)
        case .int16: return v >= Int64(Int16.min) && v <= Int64(Int16.max)
        case .int32: return v >= Int64(Int32.min) && v <= Int64(Int32.max)
        case .int64: return true
        case .uint8: return v >= 0 && v <= Int64(UInt8.max)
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
    private static func functionFieldType(
        of type: LilaType,
        member: String,
        target: LilaExpr,
        ctx: inout CheckContext
    ) throws -> LilaType? {
        if isAbstractType(type, ctx: ctx) {
            return capabilities(for: type, ctx: ctx).fields[member]?.type
        }
        if let structDef = try lookupCheckedStruct(for: type, ctx: &ctx) {
            return structDef.fields.first(where: { $0.name == member })?.type
        }
        if let objDef = try lookupCheckedObject(for: type, ctx: &ctx),
           let field = objDef.fields.first(where: { $0.name == member }) {
            let isLiteralSelf: Bool
            if case .selfRef = target { isLiteralSelf = true } else { isLiteralSelf = false }
            if field.visibility == .isolated {
                if !isLiteralSelf || ctx.currentObjectType != objDef.name {
                    throw isolatedFieldAccessError(target: target, objName: objDef.name, fieldName: member, ctx: ctx)
                }
            } else if field.visibility == .private && ctx.currentObjectType != objDef.name {
                throw LilaCompileError.inaccessibleMember(type: type.descriptionName, member: member)
            }
            return field.type
        }
        return nil
    }

    static func lookupCheckedStruct(for type: LilaType, ctx: inout CheckContext) throws -> CheckedStructDef? {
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
                isLocal: stDef.isLocal,
                name: stDef.name,
                typeParams: stDef.typeParams,
                conformances: stDef.conformances,
                fields: subFields,
                deinitBody: stDef.deinitBody,
                definingScopeDepth: stDef.definingScopeDepth
            )
        default:
            return nil
        }
    }

    static func lookupCheckedObject(for type: LilaType, ctx: inout CheckContext) throws -> CheckedObjectDef? {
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
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
                }
                let r = try substituteType(m.returnType, map: map, selfType: type, ctx: ctx)
                subMethods[mName] = LilaObjectMethod(
                    annotations: m.annotations,
                    visibility: m.visibility,
                    isMutating: m.isMutating,
                    name: m.name,
                    params: p,
                    returnType: r,
                    body: m.body,
                    whereDecls: m.whereDecls
                )
            }
            var subOps: [OperatorKey: LilaOperatorDecl] = [:]
            for (k, opDecl) in objDef.operators {
                let p = try opDecl.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx), isTake: $0.isTake, isComptime: $0.isComptime)
                }
                let r = try substituteType(opDecl.returnType, map: map, selfType: type, ctx: ctx)
                subOps[k] = LilaOperatorDecl(annotations: opDecl.annotations, visibility: opDecl.visibility, op: opDecl.op, params: p, returnType: r, body: opDecl.body, whereDecls: opDecl.whereDecls)
            }
            return CheckedObjectDef(
                annotations: objDef.annotations,
                isLocal: objDef.isLocal,
                isSynchronized: objDef.isSynchronized,
                isIsolated: objDef.isIsolated,
                name: objDef.name,
                callGraphID: objDef.callGraphID,
                typeParams: objDef.typeParams,
                conformances: objDef.conformances,
                associatedTypes: objDef.associatedTypes,
                fields: subFields,
                initializer: objDef.initializer,
                deinitDecl: objDef.deinitDecl,
                methods: subMethods,
                operators: subOps,
                definingScopeDepth: objDef.definingScopeDepth
            )
        default:
            return nil
        }
    }

    static func lookupCheckedUnionInfo(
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
                if baseName == "Result", variant.name == "Ok", args.count >= 1,
                   args[0] == .void || ctx.env.eraseToRuntimeType(args[0]) == .void {
                    return LilaUnionVariant(name: "Ok", fields: [])
                }
                return LilaUnionVariant(
                    name: variant.name,
                    fields: try variant.fields.map {
                        LilaStructField(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx))
                    }
                )
            }
            var subAssoc: [String: LilaType] = [:]
            for (k, v) in uDef.associatedTypes {
                subAssoc[k] = try substituteType(v, map: map, selfType: type, ctx: ctx)
            }
            var subMethodMap: [String: LilaObjectMethod] = [:]
            for (mName, m) in uDef.methods {
                let p = try m.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx), isTake: $0.isTake)
                }
                let ret = try substituteType(m.returnType, map: map, selfType: type, ctx: ctx)
                subMethodMap[mName] = LilaObjectMethod(
                    annotations: m.annotations,
                    visibility: m.visibility,
                    isMutating: false,
                    name: m.name,
                    params: p,
                    returnType: ret,
                    body: m.body,
                    whereDecls: m.whereDecls
                )
            }
            var subOpMap: [OperatorKey: LilaOperatorDecl] = [:]
            for (key, opDecl) in uDef.operators {
                let p = try opDecl.params.map {
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: map, selfType: type, ctx: ctx), isTake: $0.isTake)
                }
                let ret = try substituteType(opDecl.returnType, map: map, selfType: type, ctx: ctx)
                subOpMap[key] = LilaOperatorDecl(
                    annotations: opDecl.annotations,
                    visibility: opDecl.visibility,
                    op: opDecl.op,
                    params: p,
                    returnType: ret,
                    body: opDecl.body,
                    whereDecls: opDecl.whereDecls
                )
            }
            let abstractUnion = CheckedUnionDef(
                annotations: uDef.annotations,
                name: uDef.name,
                callGraphID: uDef.callGraphID,
                typeParams: uDef.typeParams,
                conformances: uDef.conformances,
                associatedTypes: subAssoc,
                variants: subVariants,
                methods: subMethodMap,
                operators: subOpMap,
                definingScopeDepth: uDef.definingScopeDepth,
                isBuiltIn: uDef.isBuiltIn
            )
            return (abstractUnion, baseName, mangled)
        default:
            return nil
        }
    }

    private struct ArgInvocationMeta {
        var origin: InvocationOrigin?
        var isAbstract: Bool
        var containsLocal: Bool
        var provenance: [ProvenanceRoot] = []
    }

    private static func unwrapTakesForDeferredEval(_ expr: LilaExpr) -> (expr: LilaExpr, movedVarName: String?) {
        switch expr {
        case .take(.variable(let varName)):
            return (.variable(varName), varName)
        case .convertPointer(let kind, let inner):
            let (unwrapped, moved) = unwrapTakesForDeferredEval(inner)
            return (.convertPointer(kind: kind, expr: unwrapped), moved)
        default:
            return (expr, nil)
        }
    }

    private static func pointerAccessString(_ kind: LilaPointerKind?) -> String {
        guard let kind else { return "value" }
        switch kind {
        case .single: return "single"
        case .multiple: return "multiple"
        case .sync: return "sync"
        case .local: return "local"
        case .isolated: return "isolated"
        }
    }

    private static func checkInvocationExpr(
        _ inner: LilaExpr,
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        let fnName: String
        let rawExplicitTypeArgs: [LilaType]?
        let rawArgs: [LilaCallArg]
        switch inner {
        case .call(let name, let args):
            fnName = name
            rawExplicitTypeArgs = nil
            rawArgs = args
        case .genericCall(let name, let typeArgs, let args):
            fnName = name
            rawExplicitTypeArgs = typeArgs
            rawArgs = args
        case .callValue(let callee, _):
            if case .closureExpr = callee {
                throw LilaCompileError.invalidInvocation("closures cannot be used with 'invocation' or 'LiThreads.launch' in v1")
            }
            throw LilaCompileError.invalidInvocation("expected a direct call of a named function after 'invocation'")
        case .closureExpr:
            throw LilaCompileError.invalidInvocation("closures cannot be used with 'invocation' or 'LiThreads.launch' in v1")
        default:
            throw LilaCompileError.invalidInvocation("expected a direct call of a named function after 'invocation'")
        }

        if ctx.pendingStatementWhereDecls[fnName] != nil {
            throw LilaCompileError.invalidInvocation("closures cannot be used with 'invocation' or 'LiThreads.launch' in v1")
        }
        if let binding = ctx.env.lookupVariable(fnName) {
            let base = binding.type.pointeeType ?? binding.type
            if case .function = base {
                throw LilaCompileError.invalidInvocation("closures cannot be used with 'invocation' or 'LiThreads.launch' in v1")
            }
            throw LilaCompileError.invalidInvocation("'\(fnName)' is a variable, not a named function")
        }
        let gfaMatch = ctx.env.lookupGenericFunctionAlias(fnName)
        let sigMatch = ctx.env.lookupFunctionOrAlias(fnName)
        guard gfaMatch != nil || sigMatch != nil else {
            throw LilaCompileError.invalidInvocation("'\(fnName)' is not a named function")
        }
        let sig = gfaMatch?.targetFunction ?? sigMatch!
        guard !sig.isComptime else {
            throw LilaCompileError.invalidInvocation("compile-time function '\(fnName)' cannot be used in an invocation")
        }
        guard !sig.params.contains(where: \.isComptime) else {
            throw LilaCompileError.invalidInvocation("function '\(fnName)' with 'comptime' invocation parameter cannot be used in an invocation")
        }

        let resolvedExplicitTypeArgs: [LilaType]? = try rawExplicitTypeArgs?.map {
            try resolveCallGenericArg($0, ctx: &ctx)
        }

        let targetCanonical: String
        let resolvedParams: [LilaParam]
        let resolvedRet: LilaType
        let loweredArgs: [LilaCallArg]
        var argIsLocalTainted = false
        var invProvenance: [ProvenanceRoot] = []

        let expectedInvReturn: LilaType? = {
            if let exp = expectedType {
                let pointee = exp.pointeeType ?? exp
                if case .invocation(let ret, _, _) = pointee {
                    return ret
                }
            }
            return nil
        }()

        if let gfa = gfaMatch {
            let (callExpr, retType, subParams, invMeta) = try checkGenericFunctionAliasCall(
                gfa: gfa,
                callName: fnName,
                explicitTypeArgs: resolvedExplicitTypeArgs,
                args: rawArgs,
                expectedType: expectedInvReturn,
                checkEffectsAtCallSite: false,
                rejectAllIsolation: true,
                ctx: &ctx
            )
            for (i, meta) in invMeta.enumerated() {
                if meta.containsLocal { argIsLocalTainted = true }
                invProvenance.append(contentsOf: meta.provenance)
                if i < subParams.count && i < rawArgs.count,
                   let pk = subParams[i].type.pointerKind, pk.isLocal,
                   let argPath = resolveAccessPath(for: rawArgs[i].expr, ctx: ctx) {
                    invProvenance.append(ProvenanceRoot(path: argPath, mode: pk.isMutable ? .exclusive : .read))
                }
            }
            switch callExpr {
            case .call(let monoName, let args):
                targetCanonical = monoName
                loweredArgs = args
            case .genericCall(let name, _, let args):
                targetCanonical = name
                loweredArgs = args
            default:
                targetCanonical = sig.canonicalName
                loweredArgs = []
            }
            resolvedParams = subParams
            resolvedRet = retType
        } else if sig.typeParams.isEmpty {
            if let typeArgs = resolvedExplicitTypeArgs {
                throw LilaCompileError.genericArgumentCountMismatch(name: fnName, expected: 0, actual: typeArgs.count)
            }
            guard rawArgs.count == sig.params.count else {
                throw LilaCompileError.argumentCountMismatch(expected: sig.params.count, actual: rawArgs.count)
            }
            for (i, param) in sig.params.enumerated() {
                if let label = rawArgs[i].label, label != param.name {
                    throw LilaCompileError.typeMismatch(expected: param.name, actual: label)
                }
            }
            var preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?] = []
            var preCheckedProvenances: [[ProvenanceRoot]] = []
            preChecked.reserveCapacity(rawArgs.count)
            preCheckedProvenances.reserveCapacity(rawArgs.count)
            for (i, arg) in rawArgs.enumerated() {
                let expectedArgT = sig.params[i].type.pointeeType ?? sig.params[i].type
                ctx.lastExprProvenance = []
                let (cExpr, cType, cIso): (LilaExpr, LilaType, IsolationOrigin?)
                if arg.marker == .take && sig.params[i].isTake && isOptionalSinglePtr(sig.params[i].type) != nil {
                    let (optExpr, optType) = try checkOptionalTake(targetExpr: arg.expr, expectedType: sig.params[i].type, ctx: &ctx)
                    (cExpr, cType, cIso) = (optExpr, optType, nil)
                } else {
                    (cExpr, cType, cIso) = try checkExprFull(arg.expr, expectedType: expectedArgT, ctx: &ctx)
                }
                let cProv = ctx.lastExprProvenance
                if containsIsolatedObject(cType, env: ctx.env) {
                    throw LilaCompileError.isolationError(
                        "isolated object '\(cType.descriptionName)' cannot be captured in an invocation"
                    )
                }
                let paramAcceptsLocal = sig.params[i].type.pointerKind?.isLocal == true
                    || containsLocalType(sig.params[i].type, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
                if !paramAcceptsLocal && containsLocalType(cType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    throw LilaCompileError.pointerError("local type '\(cType.descriptionName)' cannot be captured in an invocation"
                    )
                }
                try forbidIsolatedPtrEverywhere(cType, contextDesc: "invocation argument", ctx: ctx)
                if let origin = cIso {
                    throw LilaCompileError.isolationError(
                        "isolated data '\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to an invocation"
                    )
                }
                if ctx.lastExprContainsLocalAccess || paramAcceptsLocal || containsLocalType(cType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    argIsLocalTainted = true
                }
                preChecked.append((cExpr, cType, cIso))
                preCheckedProvenances.append(cProv)
            }
            let (checkedArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
                rawArgs,
                params: sig.params,
                preChecked: preChecked,
                preCheckedProvenances: preCheckedProvenances,
                ctx: &ctx
            )
            loweredArgs = checkedArgs
            for (i, param) in sig.params.enumerated() {
                invProvenance.append(contentsOf: argProvenances[i])
                if let pk = param.type.pointerKind, pk.isLocal,
                   let argPath = resolveAccessPath(for: rawArgs[i].expr, ctx: ctx) {
                    invProvenance.append(ProvenanceRoot(path: argPath, mode: pk.isMutable ? .exclusive : .read))
                } else if param.isMutable && containsLocalType(param.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams),
                          let argPath = resolveAccessPath(for: rawArgs[i].expr, ctx: ctx) {
                    invProvenance.append(ProvenanceRoot(path: argPath, mode: .exclusive))
                }
            }
            targetCanonical = sig.canonicalName
            resolvedParams = sig.params
            resolvedRet = sig.returnType
        } else {
            let (callExpr, retType, subParams, invMeta) = try checkGenericFunctionCallInternal(
                sig: sig,
                explicitTypeArgs: resolvedExplicitTypeArgs,
                args: rawArgs,
                expectedType: expectedInvReturn,
                checkEffectsAtCallSite: false,
                rejectAllIsolation: true,
                ctx: &ctx
            )
            for (i, meta) in invMeta.enumerated() {
                if meta.containsLocal { argIsLocalTainted = true }
                invProvenance.append(contentsOf: meta.provenance)
                if i < subParams.count && i < rawArgs.count,
                   let pk = subParams[i].type.pointerKind, pk.isLocal,
                   let argPath = resolveAccessPath(for: rawArgs[i].expr, ctx: ctx) {
                    invProvenance.append(ProvenanceRoot(path: argPath, mode: pk.isMutable ? .exclusive : .read))
                }
            }
            switch callExpr {
            case .call(let monoName, let args):
                targetCanonical = monoName
                loweredArgs = args
            case .genericCall(let name, _, let args):
                targetCanonical = name
                loweredArgs = args
            default:
                targetCanonical = sig.canonicalName
                loweredArgs = []
            }
            resolvedParams = subParams
            resolvedRet = retType
        }

        if containsIsolatedObject(resolvedRet, env: ctx.env) {
            throw LilaCompileError.isolationError(
                "isolated object '\(resolvedRet.descriptionName)' cannot be returned from an invocation"
            )
        }
        if containsLocalType(resolvedRet, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
            throw LilaCompileError.pointerError("local type '\(resolvedRet.descriptionName)' cannot be returned from an invocation"
            )
        }
        try forbidIsolatedPtrEverywhere(resolvedRet, contextDesc: "invocation return type", ctx: ctx)

        let containsLocal = argIsLocalTainted || resolvedParams.contains {
            $0.type.pointerKind?.isLocal == true || containsLocalType($0.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams)
        }
        let argDescs = resolvedParams.map { p in
            InvocationArgDescriptor(
                name: p.name,
                type: p.type,
                access: pointerAccessString(p.type.pointerKind),
                isMutable: p.type.pointerKind?.isMutable ?? false,
                isTransferred: p.isTake
            )
        }
        let fnEff = effectiveEffects(for: sig)
        let fnPure = sig.annotations.isPure
        let desc = InvocationDescriptor(
            targetCanonicalName: targetCanonical,
            targetDisplayName: fnName,
            args: argDescs,
            returnType: resolvedRet,
            annotations: sig.annotations,
            effectiveEffects: fnEff,
            isPure: fnPure,
            containsLocalAccess: containsLocal
        )

        var evalArgs: [LilaExpr] = []
        var movedVars: [LilaMovedArgInfo] = []
        for (i, arg) in loweredArgs.enumerated() {
            let (unwrapped, movedName) = unwrapTakesForDeferredEval(arg.expr)
            evalArgs.append(unwrapped)
            if let movedName {
                movedVars.append(LilaMovedArgInfo(index: i, varName: movedName))
            }
        }

        ctx.lastExprInvocationOrigin = .unique(desc)
        ctx.lastExprContainsLocalAccess = containsLocal
        ctx.lastExprIsAbstractComptimeInvocation = false
        ctx.lastExprProvenance = mergeProvenanceRoots(invProvenance)

        let resultType = LilaType.pointer(
            .single(isMutable: false),
            .invocation(returnType: resolvedRet, effects: fnEff, isPure: fnPure)
        )
        return (.createInvocation(functionName: targetCanonical, args: evalArgs, movedVars: movedVars), resultType, nil)
    }

    // MARK: Call / Constructor / Conversion Checking

    private static func resolveCallGenericArg(
        _ type: LilaType,
        ctx: inout CheckContext
    ) throws -> LilaType {
        if case .custom(let argName) = type,
           ctx.activeTypeParams[argName] == nil,
           let gfa = ctx.env.lookupGenericFunctionAlias(argName) {
            guard gfa.aliasTypeParams.isEmpty else {
                throw LilaCompileError.invalidComptimeArgument(
                    param: argName,
                    expected: "a non-generic function",
                    actual: "generic function '\(argName)'"
                )
            }
            let (monoName, _) = try specializeFunctionValue(
                sig: gfa.targetFunction,
                typeArgs: gfa.targetTypeArgs,
                callName: argName,
                ctx: &ctx
            )
            return .constant(.function(monoName))
        }
        let r = try ctx.env.resolveGenericArg(type, activeTypeParams: ctx.activeTypeParams)
        let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
        return try resolveAssociatedType(selfResolved, ctx: ctx)
    }

    private static func makeSyntheticSig(
        for gfa: CheckedGenericFunctionAlias,
        ctx: CheckContext
    ) throws -> CheckedFunctionSig {
        var map: [String: LilaType] = [:]
        for (i, tp) in gfa.targetFunction.typeParams.enumerated() where i < gfa.targetTypeArgs.count {
            map[tp.name] = gfa.targetTypeArgs[i]
        }
        let subParams = try gfa.targetFunction.params.map {
            LilaParam(
                name: $0.name,
                type: try substituteType($0.type, map: map, selfType: nil, ctx: ctx),
                isTake: $0.isTake,
                isComptime: $0.isComptime
            )
        }
        let subRet = try substituteType(gfa.targetFunction.returnType, map: map, selfType: nil, ctx: ctx)
        return CheckedFunctionSig(
            annotations: gfa.targetFunction.annotations,
            isComptime: gfa.targetFunction.isComptime,
            canonicalName: gfa.canonicalName,
            callGraphID: gfa.targetFunction.callGraphID,
            typeParams: gfa.aliasTypeParams,
            params: subParams,
            returnType: subRet,
            rawBody: gfa.targetFunction.rawBody,
            rawWhereDecls: gfa.targetFunction.rawWhereDecls,
            comptimeBody: gfa.targetFunction.comptimeBody,
            definingScopeDepth: gfa.targetFunction.definingScopeDepth
        )
    }

    private static func matchFunctionValueType(
        sig: CheckedFunctionSig,
        expParams: [LilaType],
        expRet: LilaType
    ) -> [String: LilaType]? {
        guard sig.params.count == expParams.count else { return nil }
        let paramNames = Set(sig.typeParams.map(\.name))
        var bindings: [String: LilaType] = [:]
        for (param, expParam) in zip(sig.params, expParams) {
            _ = unifyType(
                pattern: param.type,
                concrete: expParam,
                typeParamNames: paramNames,
                bindings: &bindings,
                allowTopLevelPointerCoercion: true
            )
        }
        _ = unifyType(
            pattern: sig.returnType,
            concrete: expRet,
            typeParamNames: paramNames,
            bindings: &bindings,
            allowTopLevelPointerCoercion: true
        )
        for tp in sig.typeParams where bindings[tp.name] == nil {
            return nil
        }
        return bindings
    }

    private static func specializeFunctionValue(
        sig: CheckedFunctionSig,
        typeArgs: [LilaType],
        callName: String,
        ctx: inout CheckContext
    ) throws -> (monoName: String, fnType: LilaType) {
        if sig.isComptime && !ctx.isInComptimeContext {
            throw LilaCompileError.comptimeUnsupportedOperation(
                "compile-time function '\(callName)' cannot be used as a runtime value"
            )
        }
        guard !sig.params.contains(where: \.isComptime) else {
            throw LilaCompileError.typeMismatch(expected: "non-generic function", actual: "generic function '\(callName)'")
        }
        if sig.typeParams.isEmpty {
            let fnEff = effectiveEffects(for: sig)
            let fnType = LilaType.function(
                params: sig.params.map(\.type),
                returnType: sig.returnType,
                effects: fnEff,
                isPure: sig.annotations.isPure
            )
            return (sig.canonicalName, fnType)
        }
        guard typeArgs.count == sig.typeParams.count else {
            throw LilaCompileError.genericArgumentCountMismatch(name: callName, expected: sig.typeParams.count, actual: typeArgs.count)
        }
        try registerComptimeFunctions(in: typeArgs, ctx: &ctx)
        let allowVoidParams = Set(sig.typeParams.filter { typeParamAllowsVoid($0.name, in: sig) }.map(\.name))
        try verifyTypeArgsAgainstParams(
            name: sig.canonicalName,
            typeParams: sig.typeParams,
            args: typeArgs,
            selfType: nil,
            allowVoidForParams: allowVoidParams,
            ctx: ctx
        )
        let bindings = Dictionary(uniqueKeysWithValues: zip(sig.typeParams.map(\.name), typeArgs))
        let subParams = try sig.params.map {
            LilaParam(name: $0.name, type: try substituteType($0.type, map: bindings, selfType: nil, ctx: ctx), isTake: $0.isTake, isComptime: $0.isComptime)
        }
        let subRet = try substituteType(sig.returnType, map: bindings, selfType: nil, ctx: ctx)
        let (callExpr, _) = try specializeAndEmitFunctionCall(
            sig: sig,
            typeArgs: typeArgs,
            bindings: bindings,
            subParams: subParams,
            subRet: subRet,
            loweredArgs: [],
            invMeta: [],
            ctx: &ctx
        )
        let monoName: String
        switch callExpr {
        case .call(let n, _):
            monoName = n
        default:
            monoName = sig.canonicalName
        }
        let fnEff = effectiveEffects(for: sig)
        let fnType = LilaType.function(
            params: subParams.map(\.type),
            returnType: subRet,
            effects: fnEff,
            isPure: sig.annotations.isPure
        )
        return (monoName, fnType)
    }

    private static func checkCall(
        name: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if let rawTypeArgs = explicitTypeArgs {
            let resolvedTypeArgs = try rawTypeArgs.map {
                try resolveCallGenericArg($0, ctx: &ctx)
            }
            return try checkCallWithResolvedTypeArgs(
                name: name,
                explicitTypeArgs: resolvedTypeArgs,
                args: args,
                expectedType: expectedType,
                tryErrorHint: tryErrorHint,
                ctx: &ctx
            )
        }
        return try checkCallWithResolvedTypeArgs(
            name: name,
            explicitTypeArgs: nil,
            args: args,
            expectedType: expectedType,
            tryErrorHint: tryErrorHint,
            ctx: &ctx
        )
    }

    private static func checkCallWithResolvedTypeArgs(
        name: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if ctx.activeTypeParams.keys.contains(name), comptimeParamType(name, ctx: ctx) == nil {
            throw LilaCompileError.undefinedFunction(name)
        }

        if isStdlibIntrinsicName(name) {
            return try checkIntrinsicCall(name: name, explicitTypeArgs: explicitTypeArgs, args: args, ctx: &ctx)
        }

        if name == "execute" || name == "__spawnUnchecked" {
            if name == "__spawnUnchecked" {
                guard ctx.isInsideStdlib else {
                    throw LilaCompileError.intrinsicRestrictedToStdlib(name)
                }
                if !ctx.isInsideStdThreadsModule {
                    throw LilaCompileError.undefinedFunction(name)
                }
            }
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            if let label = args[0].label, label != "function" {
                throw LilaCompileError.typeMismatch(expected: "function", actual: label)
            }
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            let expectedInvHint: LilaType? = explicitTypeArgs.map {
                .invocation(returnType: $0[0], effects: .all, isPure: false)
            } ?? expectedType.map {
                .invocation(returnType: $0, effects: .all, isPure: false)
            }
            let (checkedArg, argType, argIso) = try checkExprFull(args[0].expr, expectedType: expectedInvHint, ctx: &ctx)
            guard case .pointer(_, .invocation(let invRet, let invEff, let invPure)) = argType else {
                throw LilaCompileError.typeMismatch(expected: "single ptr Invocation<R>", actual: argType.descriptionName)
            }
            if let ta = explicitTypeArgs, ta[0] != invRet {
                throw LilaCompileError.typeMismatch(expected: ta[0].descriptionName, actual: invRet.descriptionName)
            }
            if name == "execute" {
                try requireEffects(invEff, operation: "executing invocation", ctx: ctx)
                try requirePureCall(calleeIsPure: invPure, operation: "invocation", ctx: &ctx)
                if !invPure {
                    ctx.env.syncCallGraph.recordDirectViolation(
                        from: ctx.currentCallableKey,
                        reason: "executes non-@pure invocation of type '\(argType.descriptionName)'"
                    )
                }
            } else {
                ctx.env.syncCallGraph.recordDirectViolation(
                    from: ctx.currentCallableKey,
                    reason: "calls thread operation '\(name)'"
                )
            }
            let expectedParam = LilaParam(
                name: "function",
                type: .pointer(.single(isMutable: false), .invocation(returnType: invRet, effects: invEff, isPure: invPure)),
                isTake: true
            )
            let loweredArgs = try checkPointerAwareCallArguments(
                args,
                params: [expectedParam],
                preChecked: [(checkedArg, argType, argIso)],
                ctx: &ctx
            )
            ctx.lastExprInvocationOrigin = nil
            ctx.lastExprContainsLocalAccess = false
            ctx.lastExprIsAbstractComptimeInvocation = false
            if name == "execute" {
                return (.intrinsicCall(name: "__executeInvocation", typeArgs: [invRet], args: [loweredArgs[0].expr]), invRet)
            } else {
                return (
                    .intrinsicCall(name: "__spawnUnchecked", typeArgs: [invRet], args: [loweredArgs[0].expr]),
                    .pointer(.single(isMutable: false), .threadHandle(returnType: invRet))
                )
            }
        }

        if name == "__joinThread" {
            guard ctx.isInsideStdlib else {
                throw LilaCompileError.intrinsicRestrictedToStdlib(name)
            }
            if !ctx.isInsideStdThreadsModule {
                throw LilaCompileError.undefinedFunction(name)
            }
            try requirePureCall(calleeIsPure: false, operation: "__joinThread", ctx: &ctx)
            ctx.env.syncCallGraph.recordDirectViolation(
                from: ctx.currentCallableKey,
                reason: "calls thread operation '\(name)'"
            )
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            if let label = args[0].label, label != "handle" {
                throw LilaCompileError.typeMismatch(expected: "handle", actual: label)
            }
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            let expectedHandleHint: LilaType? = explicitTypeArgs.map { .threadHandle(returnType: $0[0]) }
                ?? expectedType.map { .threadHandle(returnType: $0) }
            let (checkedArg, argType, argIso) = try checkExprFull(args[0].expr, expectedType: expectedHandleHint, ctx: &ctx)
            guard case .pointer(_, .threadHandle(let resType)) = argType else {
                throw LilaCompileError.typeMismatch(expected: "single ptr LiThreadHandle<R>", actual: argType.descriptionName)
            }
            if let ta = explicitTypeArgs, ta[0] != resType {
                throw LilaCompileError.typeMismatch(expected: ta[0].descriptionName, actual: resType.descriptionName)
            }
            let expectedParam = LilaParam(
                name: "handle",
                type: .pointer(.single(isMutable: false), .threadHandle(returnType: resType)),
                isTake: true
            )
            let loweredArgs = try checkPointerAwareCallArguments(
                args,
                params: [expectedParam],
                preChecked: [(checkedArg, argType, argIso)],
                ctx: &ctx
            )
            return (.intrinsicCall(name: "__joinThread", typeArgs: [resType], args: [loweredArgs[0].expr]), resType)
        }

        // Calling a statement-level `where` closure directly.
        if ctx.pendingStatementWhereDecls[name] != nil {
            if let typeArgs = explicitTypeArgs {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
            }
            let (resolvedCallee, calleeType, _) = try resolvePendingStmtWhereDecl(
                name: name,
                expectedType: nil,
                isLocalArg: false,
                ctx: &ctx
            )
            let fnSigType = calleeType.pointeeType ?? calleeType
            guard case .function(let paramTypes, let returnType, let effects, let isPure) = fnSigType else {
                throw LilaCompileError.typeMismatch(expected: "function", actual: calleeType.descriptionName)
            }
            try requireEffects(effects, operation: "calling function value", ctx: ctx)
            try requirePureCall(calleeIsPure: isPure, operation: "function value", ctx: &ctx)
            if !isPure {
                ctx.env.syncCallGraph.recordDirectViolation(
                    from: ctx.currentCallableKey,
                    reason: "invokes non-@pure function value of type '\(calleeType.descriptionName)'"
                )
            }
            if let label = args.first(where: { $0.label != nil })?.label {
                throw LilaCompileError.typeMismatch(expected: "unlabeled argument (function types have no parameter names)", actual: label)
            }
            let params = paramTypes.enumerated().map { LilaParam(name: "_\($0.offset)", type: $0.element) }
            let loweredArgs = try checkCallArguments(args, params: params, calleeEffects: effects, ctx: &ctx)
            return (.callValue(callee: resolvedCallee, args: loweredArgs), returnType)
        }

        // Calling a variable (or parameter) holding a function value.
        if let binding = ctx.env.lookupVariable(name) {
            let fnSigType = binding.type.pointeeType ?? binding.type
            if case .function = fnSigType {
                if let typeArgs = explicitTypeArgs {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: typeArgs.count)
                }
                return try checkExpr(.callValue(callee: .variable(name), args: args), expectedType: expectedType, ctx: &ctx)
            }
        }

        if LilaType.builtInTypeNames.contains(name) && name != "Result" && name != "Optional" {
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
                        tryErrorHint: tryErrorHint,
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
                return try checkResolvedFunctionSignatureCall(
                    sig: fn,
                    callName: name,
                    explicitTypeArgs: explicitTypeArgs,
                    args: args,
                    expectedType: expectedType,
                    tryErrorHint: tryErrorHint,
                    ctx: &ctx
                )
            }
            if let fnAlias = scope.functionAliases[name] {
                return try checkResolvedFunctionSignatureCall(
                    sig: fnAlias,
                    callName: name,
                    explicitTypeArgs: explicitTypeArgs,
                    args: args,
                    expectedType: expectedType,
                    tryErrorHint: tryErrorHint,
                    ctx: &ctx
                )
            }
            if let gfa = scope.genericFunctionAliases[name] {
                let (expr, retType, _, _) = try checkGenericFunctionAliasCall(
                    gfa: gfa,
                    callName: name,
                    explicitTypeArgs: explicitTypeArgs,
                    args: args,
                    expectedType: expectedType,
                    tryErrorHint: tryErrorHint,
                    checkEffectsAtCallSite: true,
                    rejectAllIsolation: false,
                    ctx: &ctx
                )
                return (expr, retType)
            }
        }

        if let (uDef, variant) = try resolveUnqualifiedVariant(name: name, expectedType: expectedType, tryErrorHint: tryErrorHint, ctx: &ctx) {
            return try checkUnionVariantConstruction(
                unionDef: uDef,
                variant: variant,
                explicitTypeArgs: explicitTypeArgs,
                args: args,
                expectedType: expectedType,
                tryErrorHint: tryErrorHint,
                ctx: &ctx
            )
        }

        throw LilaCompileError.undefinedFunction(name)
    }

    private static func validatePrintableType(_ argType: LilaType, operation: String, ctx: CheckContext) throws {
        guard argType != .void && ctx.env.eraseToRuntimeType(argType) != .void else {
            throw LilaCompileError.typeMismatch(expected: "non-Void value", actual: "Void")
        }
        let erasedArg = ctx.env.eraseToRuntimeType(argType)
        let baseArg = erasedArg.pointeeType ?? erasedArg
        if case .function = baseArg {
            throw LilaCompileError.typeMismatch(expected: "printable value", actual: argType.descriptionName)
        }
        if case .invocation = baseArg {
            throw LilaCompileError.typeMismatch(expected: "printable value", actual: argType.descriptionName)
        }
        if case .threadHandle = baseArg {
            throw LilaCompileError.typeMismatch(expected: "printable value", actual: argType.descriptionName)
        }
        if isSynchronizedObjectType(baseArg, env: ctx.env) {
            throw LilaCompileError.synchronizedObjectError(
                "synchronized object '\(argType.descriptionName)' cannot be passed directly to '\(operation)'; call a read method instead"
            )
        }
        if containsIsolatedObject(erasedArg, env: ctx.env) {
            throw LilaCompileError.isolationError(
                "isolated object '\(argType.descriptionName)' cannot be passed directly to '\(operation)'; call a read method instead"
            )
        }
        try forbidIsolatedPtrEverywhere(erasedArg, contextDesc: "'\(operation)'", ctx: ctx)
    }

    private struct StdlibIntrinsicSig: Sendable {
        let params: [LilaType]
        let returnType: LilaType
        let effect: LilaEffect?

        init(_ params: [LilaType], _ returnType: LilaType, _ effect: LilaEffect? = nil) {
            self.params = params
            self.returnType = returnType
            self.effect = effect
        }
    }

    private static let stdlibIntrinsicTable: [String: StdlibIntrinsicSig] = [
        "__trap": StdlibIntrinsicSig([.string], .void),

        // String intrinsics (Unicode scalar semantics & UTF-8 byte views)
        "__strLen": StdlibIntrinsicSig([.string], .int64),
        "__strByteLen": StdlibIntrinsicSig([.string], .int64),
        "__strCharAt": StdlibIntrinsicSig([.string, .int64], .string),
        "__strSlice": StdlibIntrinsicSig([.string, .int64, .int64], .string),
        "__strValidateUtf8Range": StdlibIntrinsicSig([.string, .int64, .int64], .void),
        "__strByteSlice": StdlibIntrinsicSig([.string, .int64, .int64], .string),
        "__strCodePointAt": StdlibIntrinsicSig([.string, .int64], .int64),
        "__strFromCodePoint": StdlibIntrinsicSig([.int64], .string),
        "__strIndexOf": StdlibIntrinsicSig([.string, .string, .int64], .int64),
        "__strLastIndexOf": StdlibIntrinsicSig([.string, .string], .int64),
        "__strToLower": StdlibIntrinsicSig([.string], .string),
        "__strToUpper": StdlibIntrinsicSig([.string], .string),
        "__strTrim": StdlibIntrinsicSig([.string], .string),
        "__strTrimStart": StdlibIntrinsicSig([.string], .string),
        "__strTrimEnd": StdlibIntrinsicSig([.string], .string),

        // Numeric float conversion intrinsics
        "__floatToString": StdlibIntrinsicSig([.float64], .string),
        "__parseFloatValid": StdlibIntrinsicSig([.string], .bool),
        "__parseFloatValue": StdlibIntrinsicSig([.string], .float64),

        // Math intrinsics (Float64)
        "__mathSqrt": StdlibIntrinsicSig([.float64], .float64),
        "__mathCbrt": StdlibIntrinsicSig([.float64], .float64),
        "__mathPow": StdlibIntrinsicSig([.float64, .float64], .float64),
        "__mathSin": StdlibIntrinsicSig([.float64], .float64),
        "__mathCos": StdlibIntrinsicSig([.float64], .float64),
        "__mathTan": StdlibIntrinsicSig([.float64], .float64),
        "__mathAsin": StdlibIntrinsicSig([.float64], .float64),
        "__mathAcos": StdlibIntrinsicSig([.float64], .float64),
        "__mathAtan": StdlibIntrinsicSig([.float64], .float64),
        "__mathAtan2": StdlibIntrinsicSig([.float64, .float64], .float64),
        "__mathHypot": StdlibIntrinsicSig([.float64, .float64], .float64),
        "__mathExp": StdlibIntrinsicSig([.float64], .float64),
        "__mathLn": StdlibIntrinsicSig([.float64], .float64),
        "__mathLog10": StdlibIntrinsicSig([.float64], .float64),
        "__mathLog2": StdlibIntrinsicSig([.float64], .float64),
        "__mathFloor": StdlibIntrinsicSig([.float64], .float64),
        "__mathCeil": StdlibIntrinsicSig([.float64], .float64),
        "__mathRound": StdlibIntrinsicSig([.float64], .float64),
        "__mathTrunc": StdlibIntrinsicSig([.float64], .float64),
        "__mathFmod": StdlibIntrinsicSig([.float64, .float64], .float64),
        "__mathIsNaN": StdlibIntrinsicSig([.float64], .bool),
        "__mathIsInfinite": StdlibIntrinsicSig([.float64], .bool),
        "__mathIsFinite": StdlibIntrinsicSig([.float64], .bool),

        // Deterministic PRNG intrinsics
        "__rngNext": StdlibIntrinsicSig([.uint64], .uint64),
        "__rngMix": StdlibIntrinsicSig([.uint64], .uint64),
        "__rngToUnitFloat": StdlibIntrinsicSig([.uint64], .float64),

        // Console I/O intrinsics
        "__ioWrite": StdlibIntrinsicSig([.string], .void, .ioConsole),
        "__ioWriteLine": StdlibIntrinsicSig([.string], .void, .ioConsole),
        "__ioWriteErr": StdlibIntrinsicSig([.string], .void, .ioConsole),
        "__ioWriteErrLine": StdlibIntrinsicSig([.string], .void, .ioConsole),
        "__ioReadLine": StdlibIntrinsicSig([], .buffer(.string), .ioConsole),
        "__ioFlush": StdlibIntrinsicSig([], .void, .ioConsole),

        // File system intrinsics
        "__fsReadText": StdlibIntrinsicSig([.string], .buffer(.string), .ioFileSystem),
        "__fsWriteText": StdlibIntrinsicSig([.string, .string], .buffer(.string), .ioFileSystem),
        "__fsAppendText": StdlibIntrinsicSig([.string, .string], .buffer(.string), .ioFileSystem),
        "__fsExists": StdlibIntrinsicSig([.string], .bool, .ioFileSystem),
        "__fsIsFile": StdlibIntrinsicSig([.string], .bool, .ioFileSystem),
        "__fsIsDir": StdlibIntrinsicSig([.string], .bool, .ioFileSystem),
        "__fsRemoveFile": StdlibIntrinsicSig([.string], .buffer(.string), .ioFileSystem),
        "__fsRemoveDir": StdlibIntrinsicSig([.string], .buffer(.string), .ioFileSystem),
        "__fsCreateDirAll": StdlibIntrinsicSig([.string], .buffer(.string), .ioFileSystem),
        "__fsListDir": StdlibIntrinsicSig([.string], .buffer(.string), .ioFileSystem),

        // Environment intrinsics
        "__envGet": StdlibIntrinsicSig([.string], .buffer(.string), .environment),
        "__envSet": StdlibIntrinsicSig([.string, .string], .bool, .environment),
        "__envUnset": StdlibIntrinsicSig([.string], .bool, .environment),
        "__envArgs": StdlibIntrinsicSig([], .buffer(.string), .environment),
        "__envCwd": StdlibIntrinsicSig([], .buffer(.string), .environment),
        "__envSetCwd": StdlibIntrinsicSig([.string], .buffer(.string), .environment),

        // Time & system random intrinsics
        "__timeNowUnixNanos": StdlibIntrinsicSig([], .int64, .time),
        "__timeMonotonicNanos": StdlibIntrinsicSig([], .int64, .time),
        "__timeSleepMillis": StdlibIntrinsicSig([.int64], .void, .time),
        "__randUInt64": StdlibIntrinsicSig([], .uint64, .random),
    ]

    private static func isStdlibIntrinsicName(_ name: String) -> Bool {
        if stdlibIntrinsicTable[name] != nil { return true }
        switch name {
        case "__bufAlloc", "__bufGet", "__bufSet", "__bufSetMut", "__bufClear", "__bufClearMut", "__bufLen",
             "__bufAt", "__bufAtMut", "__bufSwap", "__bufResize", "__bufTake",
             "__bufShiftRight", "__bufShiftLeft", "__bufMutDup", "__bufEmpty",
             "__formatValue":
            return true
        default:
            return false
        }
    }

    private static func checkIntrinsicCall(
        name: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        guard ctx.isInsideStdlib else {
            throw LilaCompileError.intrinsicRestrictedToStdlib(name)
        }
        if let label = args.first(where: { $0.label != nil })?.label {
            throw LilaCompileError.typeMismatch(expected: "unlabeled argument", actual: label)
        }
        if let sig = stdlibIntrinsicTable[name] {
            if let ta = explicitTypeArgs, !ta.isEmpty {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 0, actual: ta.count)
            }
            if let eff = sig.effect {
                if ctx.isInComptimeContext {
                    throw LilaCompileError.comptimeUnsupportedOperation("effectful intrinsic '\(name)' cannot execute at compile time")
                }
                try requireEffects(LilaEffectSet(effects: [eff]), operation: "calling '\(name)'", ctx: ctx)
                try requirePureCall(calleeIsPure: false, operation: "'\(name)'", ctx: &ctx)
            }
            guard args.count == sig.params.count else {
                throw LilaCompileError.argumentCountMismatch(expected: sig.params.count, actual: args.count)
            }
            var loweredArgs: [LilaExpr] = []
            loweredArgs.reserveCapacity(sig.params.count)
            for (i, pType) in sig.params.enumerated() {
                let (argExpr, argType) = try checkExpr(args[i].expr, expectedType: pType, ctx: &ctx)
                let matchesLocalPtr: Bool = {
                    if case .pointer(let pk, let pt) = argType, pk.isLocal, pt == pType { return true }
                    return false
                }()
                guard argType == pType || matchesLocalPtr else {
                    throw LilaCompileError.typeMismatch(expected: pType.descriptionName, actual: argType.descriptionName)
                }
                loweredArgs.append(argExpr)
            }
            return (.intrinsicCall(name: name, typeArgs: [], args: loweredArgs), sig.returnType)
        }

        switch name {
        case "__bufLen":
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            if let ta = explicitTypeArgs {
                guard ta.count == 1 else {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
                }
                let expectedBuf = LilaType.buffer(ta[0])
                let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedBuf, ctx: &ctx)
                guard bufType == expectedBuf else {
                    throw LilaCompileError.typeMismatch(expected: expectedBuf.descriptionName, actual: bufType.descriptionName)
                }
                return (.intrinsicCall(name: name, typeArgs: [ta[0]], args: [bufExpr]), .int64)
            } else {
                let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: nil, ctx: &ctx)
                guard case .buffer(let elemType) = bufType else {
                    throw LilaCompileError.typeMismatch(expected: "__Buffer<T>", actual: bufType.descriptionName)
                }
                return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr]), .int64)
            }

        case "__formatValue":
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            if let ta = explicitTypeArgs {
                guard ta.count == 1 else {
                    throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
                }
                let (valExpr, valType) = try checkExpr(args[0].expr, expectedType: ta[0], ctx: &ctx)
                guard valType == ta[0] else {
                    throw LilaCompileError.typeMismatch(expected: ta[0].descriptionName, actual: valType.descriptionName)
                }
                try validatePrintableType(valType, operation: name, ctx: ctx)
                return (.intrinsicCall(name: name, typeArgs: [valType], args: [valExpr]), .string)
            } else {
                let (valExpr, valType) = try checkExpr(args[0].expr, expectedType: nil, ctx: &ctx)
                try validatePrintableType(valType, operation: name, ctx: ctx)
                return (.intrinsicCall(name: name, typeArgs: [valType], args: [valExpr]), .string)
            }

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

        case "__bufClear":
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
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, idxExpr]), expectedBuf)

        case "__bufClearMut":
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            guard args.count == 2 else {
                throw LilaCompileError.argumentCountMismatch(expected: 2, actual: args.count)
            }
            let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
            let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            let elemType: LilaType
            switch bufType {
            case .buffer(let el):
                elemType = el
            case .pointer(let pk, .buffer(let el)) where pk.isLocal:
                guard pk.isMutable else {
                    throw LilaCompileError.pointerError("cannot clear buffer through read-only '\(bufType.descriptionName)'")
                }
                elemType = el
            default:
                throw LilaCompileError.typeMismatch(expected: expectedHint?.descriptionName ?? "__Buffer<T>", actual: bufType.descriptionName)
            }
            if let ta = explicitTypeArgs, elemType != ta[0] {
                throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
            }
            let (idxExpr, idxType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard idxType == .int64 else {
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: idxType.descriptionName)
            }
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, idxExpr]), .void)

        case "__bufGet":
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            guard args.count == 2 else {
                throw LilaCompileError.argumentCountMismatch(expected: 2, actual: args.count)
            }
            let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
            let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            let elemType: LilaType
            switch bufType {
            case .buffer(let el):
                elemType = el
            case .pointer(let pk, .buffer(let el)) where pk.isLocal:
                elemType = el
            default:
                throw LilaCompileError.typeMismatch(expected: expectedHint?.descriptionName ?? "__Buffer<T>", actual: bufType.descriptionName)
            }
            if let ta = explicitTypeArgs, elemType != ta[0] {
                throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
            }
            if isNonCopyable(elemType, ctx: ctx) {
                if case .pointer(.single, _) = elemType {
                    throw LilaCompileError.pointerError("cannot copy single pointer element of type '\(elemType.descriptionName)' out of buffer"
                    )
                }
                throw LilaCompileError.pointerError("cannot copy non-copyable element of type '\(elemType.descriptionName)' out of buffer"
                )
            }
            let (idxExpr, idxType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard idxType == .int64 else {
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: idxType.descriptionName)
            }
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, idxExpr]), elemType)

        case "__bufSet", "__bufSetMut":
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            guard args.count == 3 else {
                throw LilaCompileError.argumentCountMismatch(expected: 3, actual: args.count)
            }
            let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
            let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            let elemType: LilaType
            let isPointerBuf: Bool
            switch bufType {
            case .buffer(let el):
                elemType = el
                isPointerBuf = (name == "__bufSetMut")
            case .pointer(let pk, .buffer(let el)) where pk.isLocal:
                guard pk.isMutable else {
                    throw LilaCompileError.pointerError("cannot mutate buffer through read-only '\(bufType.descriptionName)'"
                    )
                }
                elemType = el
                isPointerBuf = true
            default:
                throw LilaCompileError.typeMismatch(expected: expectedHint?.descriptionName ?? "__Buffer<T>", actual: bufType.descriptionName)
            }
            if let ta = explicitTypeArgs, elemType != ta[0] {
                throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
            }
            let expectedBuf = LilaType.buffer(elemType)
            let (idxExpr, idxType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard idxType == .int64 else {
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: idxType.descriptionName)
            }
            let rawValExpr: LilaExpr = (args[2].marker == .take) ? .take(args[2].expr) : args[2].expr
            let (valExpr, valType, valIso) = try checkExprFull(rawValExpr, expectedType: elemType.pointeeType ?? elemType, ctx: &ctx)
            if case .selfRef = rawValExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                )
            }
            if let origin = valIso {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in buffer"
                )
            }
            if containsLocalType(valType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                throw LilaCompileError.pointerError("local type '\(valType.descriptionName)' cannot be stored in buffer"
                )
            }
            try checkNoLocalInvocationEscape(rawValExpr, context: "buffer", ctx: ctx)
            let (finalVal, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawValExpr,
                loweredValue: valExpr,
                inferredType: valType,
                targetType: elemType,
                isMutableBinding: true,
                contextDesc: "__bufSet",
                ctx: &ctx
            )
            recordVariableEscape(rawValExpr, type: valType, context: "__bufSet", ctx: &ctx)
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, idxExpr, finalVal]), isPointerBuf ? .void : expectedBuf)

        case "__bufAt", "__bufAtMut":
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            guard args.count == 2 else {
                throw LilaCompileError.argumentCountMismatch(expected: 2, actual: args.count)
            }
            let isMutBorrow = (name == "__bufAtMut")
            let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
            ctx.lastExprProvenance = []
            let (bufExpr, bufType, _) = try checkExprFull(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            let bufProv = ctx.lastExprProvenance
            let elemType: LilaType
            switch bufType {
            case .buffer(let el):
                elemType = el
            case .pointer(let pk, .buffer(let el)) where pk.isLocal:
                if isMutBorrow && !pk.isMutable {
                    throw LilaCompileError.pointerError("cannot mutably borrow element through read-only '\(bufType.descriptionName)'"
                    )
                }
                elemType = el
            default:
                throw LilaCompileError.typeMismatch(expected: expectedHint?.descriptionName ?? "__Buffer<T>", actual: bufType.descriptionName)
            }
            if let ta = explicitTypeArgs, elemType != ta[0] {
                throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
            }
            let (idxExpr, idxType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard idxType == .int64 else {
                throw LilaCompileError.typeMismatch(expected: "Int64", actual: idxType.descriptionName)
            }
            let outPtrKind: LilaPointerKind = .local(isMutable: isMutBorrow)
            var outProv: [ProvenanceRoot] = []
            for r in bufProv {
                outProv.append(ProvenanceRoot(path: r.path, mode: (r.mode == .exclusive || isMutBorrow) ? .exclusive : .read))
            }
            if let bPath = resolveAccessPath(for: args[0].expr, ctx: ctx) {
                outProv.append(ProvenanceRoot(path: bPath, mode: isMutBorrow ? .exclusive : .read))
            }
            ctx.lastExprProvenance = mergeProvenanceRoots(outProv)
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, idxExpr]), .pointer(outPtrKind, elemType))

        case "__bufSwap":
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            guard args.count == 3 else {
                throw LilaCompileError.argumentCountMismatch(expected: 3, actual: args.count)
            }
            let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
            let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            let elemType: LilaType
            switch bufType {
            case .buffer(let el):
                elemType = el
            case .pointer(let pk, .buffer(let el)) where pk.isLocal && pk.isMutable:
                elemType = el
            default:
                throw LilaCompileError.typeMismatch(expected: expectedHint?.descriptionName ?? "local mut ptr __Buffer<T>", actual: bufType.descriptionName)
            }
            if let ta = explicitTypeArgs, elemType != ta[0] {
                throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
            }
            let (iExpr, iType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard iType == .int64 else { throw LilaCompileError.typeMismatch(expected: "Int64", actual: iType.descriptionName) }
            let (jExpr, jType) = try checkExpr(args[2].expr, expectedType: .int64, ctx: &ctx)
            guard jType == .int64 else { throw LilaCompileError.typeMismatch(expected: "Int64", actual: jType.descriptionName) }
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, iExpr, jExpr]), .void)

        case "__bufResize":
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            guard args.count == 3 else {
                throw LilaCompileError.argumentCountMismatch(expected: 3, actual: args.count)
            }
            let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
            let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            let elemType: LilaType
            switch bufType {
            case .buffer(let el):
                elemType = el
            case .pointer(let pk, .buffer(let el)) where pk.isLocal:
                guard pk.isMutable else {
                    throw LilaCompileError.pointerError("cannot resize buffer through read-only '\(bufType.descriptionName)'")
                }
                elemType = el
            default:
                throw LilaCompileError.typeMismatch(expected: expectedHint?.descriptionName ?? "__Buffer<T>", actual: bufType.descriptionName)
            }
            if let ta = explicitTypeArgs, elemType != ta[0] {
                throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
            }
            let (lenExpr, lenType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard lenType == .int64 else { throw LilaCompileError.typeMismatch(expected: "Int64", actual: lenType.descriptionName) }
            let (capExpr, capType) = try checkExpr(args[2].expr, expectedType: .int64, ctx: &ctx)
            guard capType == .int64 else { throw LilaCompileError.typeMismatch(expected: "Int64", actual: capType.descriptionName) }
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, lenExpr, capExpr]), .void)

        case "__bufTake":
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            guard args.count == 2 else {
                throw LilaCompileError.argumentCountMismatch(expected: 2, actual: args.count)
            }
            let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
            let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            let elemType: LilaType
            switch bufType {
            case .buffer(let el):
                elemType = el
            case .pointer(let pk, .buffer(let el)) where pk.isLocal && pk.isMutable:
                elemType = el
            default:
                throw LilaCompileError.typeMismatch(expected: expectedHint?.descriptionName ?? "local mut ptr __Buffer<T>", actual: bufType.descriptionName)
            }
            if let ta = explicitTypeArgs, elemType != ta[0] {
                throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
            }
            let (idxExpr, idxType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard idxType == .int64 else { throw LilaCompileError.typeMismatch(expected: "Int64", actual: idxType.descriptionName) }
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, idxExpr]), elemType)

        case "__bufShiftRight", "__bufShiftLeft":
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            guard args.count == 3 else {
                throw LilaCompileError.argumentCountMismatch(expected: 3, actual: args.count)
            }
            let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
            let (bufExpr, bufType) = try checkExpr(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            let elemType: LilaType
            switch bufType {
            case .buffer(let el):
                elemType = el
            case .pointer(let pk, .buffer(let el)) where pk.isLocal && pk.isMutable:
                elemType = el
            default:
                throw LilaCompileError.typeMismatch(expected: expectedHint?.descriptionName ?? "local mut ptr __Buffer<T>", actual: bufType.descriptionName)
            }
            if let ta = explicitTypeArgs, elemType != ta[0] {
                throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
            }
            let (fromExpr, fromType) = try checkExpr(args[1].expr, expectedType: .int64, ctx: &ctx)
            guard fromType == .int64 else { throw LilaCompileError.typeMismatch(expected: "Int64", actual: fromType.descriptionName) }
            let (lenExpr, lenType) = try checkExpr(args[2].expr, expectedType: .int64, ctx: &ctx)
            guard lenType == .int64 else { throw LilaCompileError.typeMismatch(expected: "Int64", actual: lenType.descriptionName) }
            return (.intrinsicCall(name: name, typeArgs: [elemType], args: [bufExpr, fromExpr, lenExpr]), .void)

        case "__bufMutDup":
            if let ta = explicitTypeArgs, ta.count != 1 {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: ta.count)
            }
            guard args.count == 1 else {
                throw LilaCompileError.argumentCountMismatch(expected: 1, actual: args.count)
            }
            let expectedHint = explicitTypeArgs.map { LilaType.buffer($0[0]) }
            ctx.lastExprProvenance = []
            let (bufExpr, bufType, _) = try checkExprFull(args[0].expr, expectedType: expectedHint, ctx: &ctx)
            let el: LilaType
            switch bufType {
            case .buffer(let elem):
                el = elem
            case .pointer(let pk, .buffer(let elem)) where pk.isLocal && pk.isMutable:
                el = elem
            default:
                throw LilaCompileError.typeMismatch(expected: expectedHint?.descriptionName ?? "local mut ptr __Buffer<T>", actual: bufType.descriptionName)
            }
            if let ta = explicitTypeArgs, el != ta[0] {
                throw LilaCompileError.typeMismatch(expected: LilaType.buffer(ta[0]).descriptionName, actual: bufType.descriptionName)
            }
            ctx.lastExprProvenance = []
            return (.intrinsicCall(name: name, typeArgs: [el], args: [bufExpr]), .pointer(.local(isMutable: true), .buffer(el)))

        case "__bufEmpty":
            guard let ta = explicitTypeArgs, ta.count == 1 else {
                throw LilaCompileError.genericArgumentCountMismatch(name: name, expected: 1, actual: explicitTypeArgs?.count ?? 0)
            }
            guard args.isEmpty else {
                throw LilaCompileError.argumentCountMismatch(expected: 0, actual: args.count)
            }
            ctx.lastExprProvenance = []
            return (.intrinsicCall(name: name, typeArgs: [ta[0]], args: []), .pointer(.local(isMutable: false), .buffer(ta[0])))

        default:
            throw LilaCompileError.undefinedFunction(name)
        }
    }

    private static func checkResolvedFunctionSignatureCall(
        sig: CheckedFunctionSig,
        callName: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        if !sig.typeParams.isEmpty {
            return try checkGenericFunctionCall(sig: sig, explicitTypeArgs: explicitTypeArgs, args: args, expectedType: expectedType, tryErrorHint: tryErrorHint, ctx: &ctx)
        }
        if let typeArgs = explicitTypeArgs {
            throw LilaCompileError.genericArgumentCountMismatch(name: callName, expected: 0, actual: typeArgs.count)
        }
        if sig.isComptime && !ctx.isInComptimeContext {
            throw LilaCompileError.comptimeUnsupportedOperation(
                "compile-time function '\(callName)' can only be called inside a 'comptime' context"
            )
        }
        let fnEff = effectiveEffects(for: sig)
        try requireEffects(fnEff, operation: "calling '\(callName)'", ctx: ctx)
        try requirePureCall(calleeIsPure: sig.annotations.isPure || sig.isComptime, operation: "'\(callName)'", ctx: &ctx)
        if sig.canonicalName == LilaStdlibNames.threadsLaunch || sig.canonicalName == LilaStdlibNames.threadsJoin {
            ctx.env.syncCallGraph.recordDirectViolation(
                from: ctx.currentCallableKey,
                reason: "calls thread operation '\(sig.canonicalName)'"
            )
        } else {
            let fnKey = "func:\(sig.callGraphID)"
            ctx.env.syncCallGraph.setDisplayName(sig.canonicalName, for: fnKey)
            ctx.env.syncCallGraph.recordEdge(from: ctx.currentCallableKey, to: fnKey)
        }
        if !sig.params.contains(where: \.isComptime) {
            let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(args, params: sig.params, calleeEffects: fnEff, ctx: &ctx)
            let argPaths = args.map { resolveAccessPath(for: $0.expr, ctx: ctx) }
            let lifetimeSources = effectiveLifetimeSources(
                explicit: sig.annotations.lifetime,
                isMethod: false,
                isMutatingMethod: false,
                returnType: sig.returnType,
                env: ctx.env,
                activeTypeParams: ctx.activeTypeParams
            )
            try checkLifetimeArgsNotMultipleMut(
                lifetimeSources: lifetimeSources,
                params: sig.params,
                targetExpr: nil,
                args: args,
                ctx: ctx
            )
            ctx.lastExprProvenance = computeCallProvenance(
                lifetimeSources: lifetimeSources,
                params: sig.params,
                receiverPath: nil,
                receiverProvenance: [],
                returnIsMutable: containsLocalMutPtr(sig.returnType, env: ctx.env, activeTypeParams: ctx.activeTypeParams),
                argPaths: argPaths,
                argProvenances: argProvenances,
                argExprs: args.map(\.expr),
                ctx: ctx
            )
            return (.call(name: sig.canonicalName, args: loweredArgs), sig.returnType)
        }
        guard args.count == sig.params.count else {
            throw LilaCompileError.argumentCountMismatch(expected: sig.params.count, actual: args.count)
        }
        var preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?] = []
        var preCheckedProvenances: [[ProvenanceRoot]] = []
        var invMeta: [ArgInvocationMeta] = []
        for (i, arg) in args.enumerated() {
            let expectedExprType = sig.params[i].type.pointeeType ?? sig.params[i].type
            ctx.lastExprProvenance = []
            let (cExpr, cType, cIso) = try checkExprFull(arg.expr, expectedType: expectedExprType, ctx: &ctx)
            preChecked.append((cExpr, cType, cIso))
            let argProv = ctx.lastExprProvenance
            preCheckedProvenances.append(argProv)
            invMeta.append(ArgInvocationMeta(
                origin: ctx.lastExprInvocationOrigin,
                isAbstract: ctx.lastExprIsAbstractComptimeInvocation,
                containsLocal: ctx.lastExprContainsLocalAccess,
                provenance: argProv
            ))
        }
        let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
            args,
            params: sig.params,
            preChecked: preChecked,
            preCheckedProvenances: preCheckedProvenances,
            calleeEffects: fnEff,
            ctx: &ctx
        )
        let (specializedExpr, specializedRet) = try specializeAndEmitFunctionCall(
            sig: sig,
            typeArgs: [],
            bindings: [:],
            subParams: sig.params,
            subRet: sig.returnType,
            loweredArgs: loweredArgs,
            invMeta: invMeta,
            ctx: &ctx
        )
        let argPaths = args.map { resolveAccessPath(for: $0.expr, ctx: ctx) }
        let lifetimeSources = effectiveLifetimeSources(
            explicit: sig.annotations.lifetime,
            isMethod: false,
            isMutatingMethod: false,
            returnType: specializedRet,
            env: ctx.env,
            activeTypeParams: ctx.activeTypeParams
        )
        ctx.lastExprProvenance = computeCallProvenance(
            lifetimeSources: lifetimeSources,
            params: sig.params,
            receiverPath: nil,
            receiverProvenance: [],
            returnIsMutable: containsLocalMutPtr(specializedRet, env: ctx.env, activeTypeParams: ctx.activeTypeParams),
            argPaths: argPaths,
            argProvenances: argProvenances,
            argExprs: args.map(\.expr),
            ctx: ctx
        )
        return (specializedExpr, specializedRet)
    }

    private static func checkGenericFunctionCall(
        sig: CheckedFunctionSig,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let (expr, retType, _, _) = try checkGenericFunctionCallInternal(
            sig: sig,
            explicitTypeArgs: explicitTypeArgs,
            args: args,
            expectedType: expectedType,
            tryErrorHint: tryErrorHint,
            checkEffectsAtCallSite: true,
            rejectAllIsolation: false,
            ctx: &ctx
        )
        return (expr, retType)
    }

    private static func checkGenericFunctionAliasCall(
        gfa: CheckedGenericFunctionAlias,
        callName: String,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
        checkEffectsAtCallSite: Bool,
        rejectAllIsolation: Bool,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, returnType: LilaType, params: [LilaParam], invMeta: [ArgInvocationMeta]) {
        let sig = gfa.targetFunction
        if gfa.aliasTypeParams.isEmpty {
            if let explicit = explicitTypeArgs {
                throw LilaCompileError.genericArgumentCountMismatch(name: callName, expected: 0, actual: explicit.count)
            }
            return try checkGenericFunctionCallInternal(
                sig: sig,
                explicitTypeArgs: gfa.targetTypeArgs,
                args: args,
                expectedType: expectedType,
                tryErrorHint: tryErrorHint,
                checkEffectsAtCallSite: checkEffectsAtCallSite,
                rejectAllIsolation: rejectAllIsolation,
                ctx: &ctx
            )
        }
        if let explicit = explicitTypeArgs {
            guard explicit.count == gfa.aliasTypeParams.count else {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: callName,
                    expected: gfa.aliasTypeParams.count,
                    actual: explicit.count
                )
            }
            let aliasBindings = Dictionary(uniqueKeysWithValues: zip(gfa.aliasTypeParams.map(\.name), explicit))
            let mappedArgs = try gfa.targetTypeArgs.map {
                try substituteType($0, map: aliasBindings, selfType: nil, ctx: ctx)
            }
            return try checkGenericFunctionCallInternal(
                sig: sig,
                explicitTypeArgs: mappedArgs,
                args: args,
                expectedType: expectedType,
                tryErrorHint: tryErrorHint,
                checkEffectsAtCallSite: checkEffectsAtCallSite,
                rejectAllIsolation: rejectAllIsolation,
                ctx: &ctx
            )
        }
        if sig.isComptime && !ctx.isInComptimeContext {
            throw LilaCompileError.comptimeUnsupportedOperation(
                "compile-time function '\(callName)' can only be called inside a 'comptime' context"
            )
        }
        if checkEffectsAtCallSite {
            let fnEff = effectiveEffects(for: sig)
            try requireEffects(fnEff, operation: "calling '\(callName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: sig.annotations.isPure || sig.isComptime, operation: "'\(callName)'", ctx: &ctx)
        }
        let synSig = try makeSyntheticSig(for: gfa, ctx: ctx)
        guard args.count == synSig.params.count else {
            throw LilaCompileError.argumentCountMismatch(expected: synSig.params.count, actual: args.count)
        }
        for (i, param) in synSig.params.enumerated() {
            if let label = args[i].label, label != param.name {
                throw LilaCompileError.typeMismatch(expected: param.name, actual: label)
            }
        }
        let paramTypes = synSig.params.map(\.type)
        var initialBindings: [String: LilaType] = [:]
        if expectedType == nil, let hintE = tryErrorHint,
           case .generic("Result", let retArgs) = synSig.returnType, retArgs.count == 2 {
            let paramNames = Set(synSig.typeParams.map(\.name))
            _ = unifyType(pattern: retArgs[1], concrete: hintE, typeParamNames: paramNames, bindings: &initialBindings, allowTopLevelPointerCoercion: false)
        }
        let (aliasBindings, preChecked, invMeta) = try inferTypeArgumentsWithMeta(
            targetName: callName,
            typeParams: synSig.typeParams,
            explicitTypeArgs: nil,
            paramTypes: paramTypes,
            argExprs: args.map(\.expr),
            returnPattern: synSig.returnType,
            expectedReturnType: expectedType,
            initialBindings: initialBindings,
            ctx: &ctx
        )
        let mappedArgs = try gfa.targetTypeArgs.map {
            try substituteType($0, map: aliasBindings, selfType: nil, ctx: ctx)
        }
        return try checkGenericFunctionCallInternal(
            sig: sig,
            explicitTypeArgs: mappedArgs,
            args: args,
            expectedType: expectedType,
            tryErrorHint: tryErrorHint,
            checkEffectsAtCallSite: checkEffectsAtCallSite,
            rejectAllIsolation: rejectAllIsolation,
            precomputedArgs: (preChecked: preChecked, invMeta: invMeta),
            ctx: &ctx
        )
    }

    private static func checkGenericFunctionCallInternal(
        sig: CheckedFunctionSig,
        explicitTypeArgs: [LilaType]?,
        args: [LilaCallArg],
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
        checkEffectsAtCallSite: Bool,
        rejectAllIsolation: Bool,
        precomputedArgs: (
            preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?],
            invMeta: [ArgInvocationMeta]
        )? = nil,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, returnType: LilaType, params: [LilaParam], invMeta: [ArgInvocationMeta]) {
        if sig.isComptime && !ctx.isInComptimeContext {
            throw LilaCompileError.comptimeUnsupportedOperation(
                "compile-time function '\(sig.canonicalName)' can only be called inside a 'comptime' context"
            )
        }
        if checkEffectsAtCallSite {
            let fnEff = effectiveEffects(for: sig)
            try requireEffects(fnEff, operation: "calling '\(sig.canonicalName)'", ctx: ctx)
            try requirePureCall(calleeIsPure: sig.annotations.isPure || sig.isComptime, operation: "'\(sig.canonicalName)'", ctx: &ctx)
        }
        if sig.canonicalName == LilaStdlibNames.threadsLaunch || sig.canonicalName == LilaStdlibNames.threadsJoin {
            ctx.env.syncCallGraph.recordDirectViolation(
                from: ctx.currentCallableKey,
                reason: "calls thread operation '\(sig.canonicalName)'"
            )
        }
        guard args.count == sig.params.count else {
            throw LilaCompileError.argumentCountMismatch(expected: sig.params.count, actual: args.count)
        }
        for (i, param) in sig.params.enumerated() {
            if let label = args[i].label, label != param.name {
                throw LilaCompileError.typeMismatch(expected: param.name, actual: label)
            }
        }

        let paramTypes = sig.params.map(\.type)
        let bindings: [String: LilaType]
        let preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]
        let invMeta: [ArgInvocationMeta]
        if let pre = precomputedArgs, let explicit = explicitTypeArgs {
            guard explicit.count == sig.typeParams.count else {
                throw LilaCompileError.genericArgumentCountMismatch(
                    name: sig.canonicalName,
                    expected: sig.typeParams.count,
                    actual: explicit.count
                )
            }
            var map: [String: LilaType] = [:]
            for (i, tp) in sig.typeParams.enumerated() { map[tp.name] = explicit[i] }
            bindings = map
            preChecked = pre.preChecked
            invMeta = pre.invMeta
        } else {
            var initialBindings: [String: LilaType] = [:]
            if expectedType == nil, let hintE = tryErrorHint,
               case .generic("Result", let retArgs) = sig.returnType, retArgs.count == 2 {
                let paramNames = Set(sig.typeParams.map(\.name))
                _ = unifyType(pattern: retArgs[1], concrete: hintE, typeParamNames: paramNames, bindings: &initialBindings, allowTopLevelPointerCoercion: false)
            }
            (bindings, preChecked, invMeta) = try inferTypeArgumentsWithMeta(
                targetName: sig.canonicalName,
                typeParams: sig.typeParams,
                explicitTypeArgs: explicitTypeArgs,
                paramTypes: paramTypes,
                argExprs: args.map(\.expr),
                returnPattern: sig.returnType,
                expectedReturnType: expectedType,
                initialBindings: initialBindings,
                ctx: &ctx
            )
        }

        if rejectAllIsolation {
            for pre in preChecked {
                if let (_, _, maybeOrigin) = pre, let origin = maybeOrigin {
                    throw LilaCompileError.isolationError(
                        "isolated data '\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be passed to an invocation"
                    )
                }
            }
        }

        let typeArgs = sig.typeParams.map { bindings[$0.name]! }
        try registerComptimeFunctions(in: typeArgs, ctx: &ctx)
        let allowVoidParams = Set(sig.typeParams.filter { typeParamAllowsVoid($0.name, in: sig) }.map(\.name))
        try verifyTypeArgsAgainstParams(
            name: sig.canonicalName,
            typeParams: sig.typeParams,
            args: typeArgs,
            selfType: nil,
            allowVoidForParams: allowVoidParams,
            ctx: ctx
        )

        let subParams = try sig.params.map {
            LilaParam(name: $0.name, type: try substituteType($0.type, map: bindings, selfType: nil, ctx: ctx), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
        }
        let subRet = try substituteType(sig.returnType, map: bindings, selfType: nil, ctx: ctx)

        let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
            args,
            params: subParams,
            preChecked: preChecked,
            preCheckedProvenances: invMeta.map(\.provenance),
            calleeEffects: effectiveEffects(for: sig),
            ctx: &ctx
        )

        let (callExpr, finalRet) = try specializeAndEmitFunctionCall(
            sig: sig,
            typeArgs: typeArgs,
            bindings: bindings,
            subParams: subParams,
            subRet: subRet,
            loweredArgs: loweredArgs,
            invMeta: invMeta,
            ctx: &ctx
        )
        let argPaths = args.map { resolveAccessPath(for: $0.expr, ctx: ctx) }
        let lifetimeSources = effectiveLifetimeSources(
            explicit: sig.annotations.lifetime,
            isMethod: false,
            isMutatingMethod: false,
            returnType: finalRet,
            env: ctx.env,
            activeTypeParams: ctx.activeTypeParams
        )
        try checkLifetimeArgsNotMultipleMut(
            lifetimeSources: lifetimeSources,
            params: subParams,
            targetExpr: nil,
            args: args,
            ctx: ctx
        )
        ctx.lastExprProvenance = computeCallProvenance(
            lifetimeSources: lifetimeSources,
            params: subParams,
            receiverPath: nil,
            receiverProvenance: [],
            returnIsMutable: containsLocalMutPtr(finalRet, env: ctx.env, activeTypeParams: ctx.activeTypeParams),
            argPaths: argPaths,
            argProvenances: argProvenances,
            argExprs: args.map(\.expr),
            ctx: ctx
        )
        return (callExpr, finalRet, subParams, invMeta)
    }

    private static func specializeAndEmitFunctionCall(
        sig: CheckedFunctionSig,
        typeArgs: [LilaType],
        bindings: [String: LilaType],
        subParams: [LilaParam],
        subRet: LilaType,
        loweredArgs: [LilaCallArg],
        invMeta: [ArgInvocationMeta],
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let hasComptimeParams = subParams.contains(where: \.isComptime)
        let isAbstractContext = !ctx.activeTypeParams.isEmpty
            || !typeArgs.allSatisfy({ isConcreteType($0, ctx: ctx) })
            || (hasComptimeParams && ctx.isCheckingAbstractComptimeFunction)

        if isAbstractContext {
            if hasComptimeParams {
                for (i, param) in subParams.enumerated() where param.isComptime {
                    let meta = (i < invMeta.count) ? invMeta[i] : ArgInvocationMeta(origin: nil, isAbstract: false, containsLocal: false)
                    if !meta.isAbstract {
                        if case .unknown(let reason)? = meta.origin {
                            throw LilaCompileError.invocationNotStaticallyUnique(
                                "argument for 'comptime' parameter '\(param.name)' of '\(sig.canonicalName)' is not statically unique: \(reason)"
                            )
                        }
                        if case .unique = meta.origin {
                            continue
                        }
                        throw LilaCompileError.invocationNotStaticallyUnique(
                            "argument for 'comptime' parameter '\(param.name)' of '\(sig.canonicalName)' must be a statically unique invocation"
                        )
                    }
                }
            }
            if typeArgs.isEmpty {
                return (.call(name: sig.canonicalName, args: loweredArgs), subRet)
            }
            return (.genericCall(name: sig.canonicalName, typeArgs: typeArgs, args: loweredArgs), subRet)
        }

        var comptimeParamDescriptors: [String: InvocationDescriptor] = [:]
        if hasComptimeParams {
            for (i, param) in subParams.enumerated() where param.isComptime {
                let meta = (i < invMeta.count) ? invMeta[i] : ArgInvocationMeta(origin: nil, isAbstract: false, containsLocal: false)
                guard case .unique(let desc)? = meta.origin else {
                    let reason: String
                    if case .unknown(let r)? = meta.origin {
                        reason = r
                    } else {
                        reason = "expression is not a statically known invocation"
                    }
                    throw LilaCompileError.invocationNotStaticallyUnique(
                        "argument for 'comptime' parameter '\(param.name)' of '\(sig.canonicalName)' is not statically unique: \(reason)"
                    )
                }
                if sig.canonicalName == LilaStdlibNames.threadsLaunch {
                    if (meta.containsLocal || desc.containsLocalAccess) && desc.args.allSatisfy({ $0.access != "local" }) {
                        throw LilaCompileError.pointerError("invocation containing local access cannot cross threads"
                        )
                    }
                }
                comptimeParamDescriptors[param.name] = desc
            }
        }

        let callerAllowedEffects = ctx.currentAllowedEffects
        var monoName = sig.canonicalName
        if !typeArgs.isEmpty {
            monoName += "__mono<\(typeArgs.map(mangleType).joined(separator: ","))>"
        }
        if !comptimeParamDescriptors.isEmpty {
            let invFp = subParams.filter(\.isComptime).map { comptimeParamDescriptors[$0.name]!.fingerprint }.joined(separator: ";")
            let effFp = callerAllowedEffects.names.joined(separator: ",")
            monoName += "__inv<\(invFp)>__eff<\(effFp)>"
        }
        let monoKey = "func:\(monoName)"
        ctx.env.syncCallGraph.setDisplayName(monoName, for: monoKey)
        if sig.canonicalName != LilaStdlibNames.threadsLaunch && sig.canonicalName != LilaStdlibNames.threadsJoin {
            ctx.env.syncCallGraph.recordEdge(from: ctx.currentCallableKey, to: monoKey)
        }

        if ctx.env.instantiatedFunctions[monoName] == nil {
            guard !ctx.activeMonoKeys.contains(monoName) else {
                // Recursive call to currently monomorphizing function
                return (.call(name: monoName, args: loweredArgs), subRet)
            }
            guard ctx.activeMonoKeys.count < 32 else {
                throw LilaCompileError.genericRecursionLimitExceeded(monoName)
            }
            ctx.activeMonoKeys.append(monoName)
            defer { ctx.activeMonoKeys.removeLast() }

            for ta in typeArgs {
                try ensureIsolatedPtrAllowedInContext(ta, contextDesc: "generic function call '\(sig.canonicalName)'", ctx: ctx)
                try ensureTypeReady(ta, ctx: &ctx)
            }
            try ensureIsolatedPtrAllowedInContext(subRet, contextDesc: "generic function call '\(sig.canonicalName)'", ctx: ctx)
            try ensureTypeReady(subRet, ctx: &ctx)
            for p in subParams {
                try ensureIsolatedPtrAllowedInContext(p.type, contextDesc: "generic function call '\(sig.canonicalName)'", ctx: ctx)
                try ensureTypeReady(p.type, ctx: &ctx)
            }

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
            if !comptimeParamDescriptors.isEmpty {
                ctx.env.specializedInvocationParams[monoName] = comptimeParamDescriptors
                ctx.env.specializedCallerEffects[monoName] = callerAllowedEffects
            }

            let depth = min(sig.definingScopeDepth, ctx.env.scopes.count - 1)
            let savedScopes = Array(ctx.env.scopes.dropFirst(depth + 1))
            ctx.env.scopes = Array(ctx.env.scopes.prefix(depth + 1))
            defer { ctx.env.scopes.append(contentsOf: savedScopes) }

            let hasConfinedArgs = typeArgs.contains { containsIsolatedPtr($0, ctx: ctx) != nil }
                || subParams.contains { containsIsolatedPtr($0.type, ctx: ctx) != nil }
                || containsIsolatedPtr(subRet, ctx: ctx) != nil

            let loweredBody = try ctx.withMonomorphizedBody { ctx -> [LilaStmt] in
                ctx.isCheckingConfinedGenericContainer = hasConfinedArgs
                ctx.currentCallableKey = monoKey
                ctx.currentSyncObjectName = nil
                ctx.isInsideSyncContext = false
                ctx.activeTypeParams = [:]
                ctx.currentReturnType = subRet
                ctx.currentObjectType = nil
                ctx.currentSelfType = nil
                ctx.selfMode = nil
                ctx.initState = nil
                ctx.activeLoopInitCheck = nil
                ctx.movedVariables = []
                ctx.activeLoopMovedCheck = nil
                ctx.activeBorrowLocks = []
                ctx.lastExprProvenance = []
                ctx.currentCallableLifetime = effectiveLifetimeSources(
                    explicit: sig.annotations.lifetime,
                    isMethod: false,
                    isMutatingMethod: false,
                    returnType: subRet,
                    env: ctx.env,
                    activeTypeParams: ctx.activeTypeParams
                )
                ctx.isInStructDeinit = false
                ctx.loopDepth = 0
                ctx.isolatedVariables = [:]
                ctx.currentAssociatedTypes = [:]
                ctx.isInComptimeContext = sig.isComptime
                ctx.currentIsPure = sig.annotations.isPure
                ctx.currentAllowedEffects = sig.isComptime ? .none : sig.annotations.effectiveEffects(default: .none)
                ctx.isCheckingAbstractComptimeFunction = false
                if ctx.env.stdlibCanonicalNames.contains(sig.canonicalName) {
                    ctx.isInsideStdlib = true
                }
                if sig.canonicalName.hasPrefix(LilaStdlibNames.threadsPrefix) {
                    ctx.isInsideStdThreadsModule = true
                }

                let rawBody = sig.rawBody ?? []
                let bodyMap = withComptimeValueTypes(bindings, typeParams: sig.typeParams)
                let subBodyRaw = try rawBody.map { try substituteStmt($0, map: bodyMap, selfType: nil, ctx: ctx) }
                let rawWhere = sig.rawWhereDecls ?? []
                let oldWherePrefix = "\(sig.canonicalName).where"
                let newWherePrefix = "\(monoName).where"
                if !rawWhere.isEmpty {
                    let subWhereRaw = try rawWhere.map { try substituteStmt($0, map: bodyMap, selfType: nil, ctx: ctx) }
                    let subWhere = rewriteWherePrefix(in: subWhereRaw, from: oldWherePrefix, to: newWherePrefix)
                    let subBody = rewriteWherePrefix(in: subBodyRaw, from: oldWherePrefix, to: newWherePrefix)
                    let (loweredMonoBody, _) = try checkCallableBodyWithWhere(
                        whereDecls: subWhere,
                        body: subBody,
                        enclosingDisplayName: monoName,
                        enclosingParams: subParams,
                        enclosingReturnType: subRet,
                        enclosingAllowedEffects: ctx.currentAllowedEffects,
                        enclosingIsPure: ctx.currentIsPure,
                        comptimeParamDescriptors: comptimeParamDescriptors,
                        ctx: &ctx
                    )
                    return loweredMonoBody
                }

                ctx.env.pushScope()
                defer { ctx.popScope() }
                let bodyScopeIdx = ctx.env.scopes.count - 1
                ctx.currentCallableScopeDepth = bodyScopeIdx
                ctx.currentParamNames = Set(subParams.map(\.name))
                ctx.currentParamScopeDepth = bodyScopeIdx
                for param in subParams {
                    let isLocal = param.type.pointerKind?.isLocal ?? false
                    let paramOrigin: InvocationOrigin?
                    let paramContainsLocal: Bool
                    if let desc = comptimeParamDescriptors[param.name] {
                        paramOrigin = .unique(desc)
                        paramContainsLocal = desc.containsLocalAccess
                    } else if case .pointer(_, .invocation) = param.type {
                        paramOrigin = .unknown(reason: "parameter '\(param.name)' is not marked 'comptime'")
                        paramContainsLocal = isLocal
                    } else {
                        paramOrigin = nil
                        paramContainsLocal = isLocal
                    }
                    ctx.env.scopes[bodyScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(
                        for: param,
                        invocationOrigin: paramOrigin,
                        containsLocalAccess: paramContainsLocal
                    )
                }
                return try checkStatementList(subBodyRaw, ctx: &ctx)
            }
            try enforceDefiniteReturn(body: loweredBody, returnType: subRet, callableName: sig.canonicalName)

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
                let erasedParams = subParams.map { LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable) }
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
            let savedMoved = ctx.movedVariables
            let rawArgExpr: LilaExpr = (args[0].marker == .take) ? .take(args[0].expr) : args[0].expr
            let (checkedArg, argType, argIso) = try checkExprFull(rawArgExpr, expectedType: nil, ctx: &ctx)
            if ctx.env.isNewtypeDescendant(argType, of: instantiated) {
                if args[0].marker == .mut {
                    throw LilaCompileError.pointerError("unexpected 'mut' marker in newtype conversion to '\(instantiated.descriptionName)'")
                }
                if case .selfRef = rawArgExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if let origin = argIso {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be converted via newtype"
                    )
                }
                try verifyTypeArgsAgainstParams(name: name, typeParams: stDef.typeParams, args: explicit, selfType: instantiated, ctx: ctx)
                if ctx.activeTypeParams.isEmpty && explicit.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
                    try ensureTypeReady(instantiated, ctx: &ctx)
                }
                let (finalArg, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: rawArgExpr,
                    loweredValue: checkedArg,
                    inferredType: ctx.env.eraseToRuntimeType(argType),
                    targetType: ctx.env.eraseToRuntimeType(instantiated),
                    isMutableBinding: false,
                    contextDesc: "newtype unwrap to '\(instantiated.descriptionName)'",
                    ctx: &ctx
                )
                return (finalArg, instantiated)
            }
            ctx.movedVariables = savedMoved
        }
        let paramTypes = try matchStructArgTypes(stDef: stDef, args: args)
        let selfPattern = LilaType.generic(name: name, args: stDef.typeParams.map { .custom($0.name) })
        let (bindings, preChecked, invMeta) = try inferTypeArgumentsWithMeta(
            targetName: name,
            typeParams: stDef.typeParams,
            explicitTypeArgs: explicitTypeArgs,
            paramTypes: paramTypes,
            argExprs: args.map { $0.marker == .take ? .take($0.expr) : $0.expr },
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
            try ensureIsolatedPtrAllowedInContext(instantiatedType, contextDesc: "struct construction '\(instantiatedType.descriptionName)'", ctx: ctx)
            let subFields = try stDef.fields.map {
                LilaStructField(name: $0.name, type: try substituteType($0.type, map: bindings, selfType: instantiatedType, ctx: ctx))
            }
            let abstractStruct = CheckedStructDef(
                isLocal: stDef.isLocal,
                name: name,
                typeParams: [],
                conformances: [],
                fields: subFields,
                deinitBody: stDef.deinitBody,
                definingScopeDepth: stDef.definingScopeDepth
            )
            let loweredArgs = try checkStructConstructor(structDef: abstractStruct, args: args, preChecked: preChecked, preCheckedProvenances: invMeta.map(\.provenance), ctx: &ctx)
            return (.genericCall(name: name, typeArgs: typeArgs, args: loweredArgs), instantiatedType)
        }

        try ensureIsolatedPtrAllowedInContext(instantiatedType, contextDesc: "struct construction '\(instantiatedType.descriptionName)'", ctx: ctx)
        try ensureTypeReady(instantiatedType, ctx: &ctx)
        let mangled = mangleType(instantiatedType)
        guard let monoDef = ctx.env.instantiatedStructs[mangled] else {
            throw LilaCompileError.undefinedType(mangled)
        }
        let loweredArgs = try checkStructConstructor(structDef: monoDef, args: args, preChecked: preChecked, preCheckedProvenances: invMeta.map(\.provenance), ctx: &ctx)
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
            let savedMoved = ctx.movedVariables
            let rawArgExpr: LilaExpr = (args[0].marker == .take) ? .take(args[0].expr) : args[0].expr
            let (checkedArg, argType, argIso) = try checkExprFull(rawArgExpr, expectedType: nil, ctx: &ctx)
            if ctx.env.isNewtypeDescendant(argType, of: instantiated) {
                if args[0].marker == .mut {
                    throw LilaCompileError.pointerError("unexpected 'mut' marker in newtype conversion to '\(instantiated.descriptionName)'")
                }
                if case .selfRef = rawArgExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if let origin = argIso {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be converted via newtype"
                    )
                }
                try verifyTypeArgsAgainstParams(name: name, typeParams: objDef.typeParams, args: explicit, selfType: instantiated, ctx: ctx)
                if ctx.activeTypeParams.isEmpty && explicit.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
                    try ensureTypeReady(instantiated, ctx: &ctx)
                }
                let (finalArg, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: rawArgExpr,
                    loweredValue: checkedArg,
                    inferredType: ctx.env.eraseToRuntimeType(argType),
                    targetType: ctx.env.eraseToRuntimeType(instantiated),
                    isMutableBinding: false,
                    contextDesc: "newtype unwrap to '\(instantiated.descriptionName)'",
                    ctx: &ctx
                )
                return (finalArg, instantiated)
            }
            ctx.movedVariables = savedMoved
        }
        let paramTypes = try matchObjectArgTypes(objDef: objDef, args: args)
        let selfPattern = LilaType.generic(name: name, args: objDef.typeParams.map { .custom($0.name) })
        let inferArgExprs: [LilaExpr] = (objDef.initializer != nil)
            ? args.map(\.expr)
            : args.map { $0.marker == .take ? .take($0.expr) : $0.expr }
        let (bindings, preChecked, invMeta) = try inferTypeArgumentsWithMeta(
            targetName: name,
            typeParams: objDef.typeParams,
            explicitTypeArgs: explicitTypeArgs,
            paramTypes: paramTypes,
            argExprs: inferArgExprs,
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
                    LilaParam(name: $0.name, type: try substituteType($0.type, map: bindings, selfType: instantiatedType, ctx: ctx), isTake: $0.isTake, isMutable: $0.isMutable)
                }
                return LilaObjectInit(annotations: initDef.annotations, visibility: initDef.visibility, params: p, body: initDef.body)
            }
            let abstractObj = CheckedObjectDef(
                annotations: objDef.annotations,
                isLocal: objDef.isLocal,
                isSynchronized: objDef.isSynchronized,
                isIsolated: objDef.isIsolated,
                name: name,
                callGraphID: objDef.callGraphID,
                typeParams: [],
                conformances: [],
                associatedTypes: objDef.associatedTypes,
                fields: subFields,
                initializer: subInit,
                deinitDecl: objDef.deinitDecl,
                methods: objDef.methods,
                operators: objDef.operators,
                definingScopeDepth: objDef.definingScopeDepth
            )
            let loweredArgs = try checkObjectConstructor(objDef: abstractObj, args: args, preChecked: preChecked, preCheckedProvenances: invMeta.map(\.provenance), ctx: &ctx)
            let ctorResultType: LilaType = abstractObj.isSynchronized ? .pointer(.sync(isMutable: true), instantiatedType) : instantiatedType
            return (.genericCall(name: name, typeArgs: typeArgs, args: loweredArgs), ctorResultType)
        }

        try ensureTypeReady(instantiatedType, ctx: &ctx)
        let mangled = mangleType(instantiatedType)
        guard let monoDef = ctx.env.instantiatedObjects[mangled] else {
            throw LilaCompileError.undefinedType(mangled)
        }
        let loweredArgs = try checkObjectConstructor(objDef: monoDef, args: args, preChecked: preChecked, preCheckedProvenances: invMeta.map(\.provenance), ctx: &ctx)
        let ctorResultType: LilaType = monoDef.isSynchronized ? .pointer(.sync(isMutable: true), instantiatedType) : instantiatedType
        return (.call(name: mangled, args: loweredArgs), ctorResultType)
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
        initialBindings: [String: LilaType] = [:],
        ctx: inout CheckContext
    ) throws -> (bindings: [String: LilaType], preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]) {
        let (bindings, preChecked, _) = try inferTypeArgumentsWithMeta(
            targetName: targetName,
            typeParams: typeParams,
            explicitTypeArgs: explicitTypeArgs,
            paramTypes: paramTypes,
            argExprs: argExprs,
            returnPattern: returnPattern,
            expectedReturnType: expectedReturnType,
            initialBindings: initialBindings,
            ctx: &ctx
        )
        return (bindings, preChecked)
    }

    private static func inferTypeArgumentsWithMeta(
        targetName: String,
        typeParams: [LilaTypeParam],
        explicitTypeArgs: [LilaType]?,
        paramTypes: [LilaType],
        argExprs: [LilaExpr],
        returnPattern: LilaType,
        expectedReturnType: LilaType?,
        initialBindings: [String: LilaType] = [:],
        ctx: inout CheckContext
    ) throws -> (bindings: [String: LilaType], preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?], invMeta: [ArgInvocationMeta]) {
        var preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?] = Array(repeating: nil, count: argExprs.count)
        var invMeta: [ArgInvocationMeta] = Array(
            repeating: ArgInvocationMeta(origin: nil, isAbstract: false, containsLocal: false),
            count: argExprs.count
        )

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
            return (bindings, preChecked, invMeta)
        }

        let paramNames = Set(typeParams.map(\.name))
        var bindings: [String: LilaType] = initialBindings

        // Phase 0: Unify expected return/constructed type first so nested/unqualified variants get context
        if let exp = expectedReturnType {
            var tempBindings = bindings
            if unifyType(pattern: returnPattern, concrete: exp, typeParamNames: paramNames, bindings: &tempBindings, allowTopLevelPointerCoercion: true) {
                bindings = tempBindings
            }
        }

        // Phase A: Non-untyped-numeric argument unification (deferring args that need inference from later args)
        var deferredIndices: [Int] = []
        for i in 0..<argExprs.count where i < paramTypes.count {
            if !isUntypedNumericExpr(argExprs[i]) {
                let subPat = substituteTypeRaw(paramTypes[i], map: bindings, selfType: nil)
                let (isClos, _) = isClosureArgExpr(argExprs[i], ctx: ctx)
                if closureShouldDeferForParams(pattern: subPat, argExpr: argExprs[i], paramNames: paramNames, ctx: ctx) {
                    deferredIndices.append(i)
                    continue
                }
                let hint: LilaType? = isClos
                    ? closureExpectedHint(from: subPat, paramNames: paramNames, ctx: ctx)
                    : ((!containsAnyTypeParam(subPat, paramNames) && (isConcreteType(subPat, ctx: ctx) || isAbstractType(subPat, ctx: ctx))) ? (subPat.pointeeType ?? subPat) : nil)
                do {
                    let prevLocalClos = ctx.isCheckingLocalClosureArg
                    if isClos { ctx.isCheckingLocalClosureArg = true }
                    defer { ctx.isCheckingLocalClosureArg = prevLocalClos }
                    ctx.lastExprProvenance = []
                    let (checkedExpr, actualType, actualIso) = try checkExprFull(argExprs[i], expectedType: hint, ctx: &ctx)
                    preChecked[i] = (checkedExpr, actualType, actualIso)
                    invMeta[i] = ArgInvocationMeta(
                        origin: ctx.lastExprInvocationOrigin,
                        isAbstract: ctx.lastExprIsAbstractComptimeInvocation,
                        containsLocal: ctx.lastExprContainsLocalAccess,
                        provenance: ctx.lastExprProvenance
                    )
                    _ = unifyType(pattern: paramTypes[i], concrete: actualType, typeParamNames: paramNames, bindings: &bindings, allowTopLevelPointerCoercion: true)
                } catch LilaCompileError.cannotInferTypeArgument, LilaCompileError.ambiguousVariant {
                    deferredIndices.append(i)
                }
            }
        }

        // Phase C: Untyped numeric literal arguments
        for i in 0..<argExprs.count where i < paramTypes.count && preChecked[i] == nil && isUntypedNumericExpr(argExprs[i]) {
            let subPat = substituteTypeRaw(paramTypes[i], map: bindings, selfType: nil)
            let isUnderlyingNumeric = ctx.env.immediateNewtypeUnderlying(subPat)?.isNumeric == true
            let hint: LilaType? = (!containsAnyTypeParam(subPat, paramNames) && (subPat.isNumeric || isAbstractType(subPat, ctx: ctx) || isUnderlyingNumeric)) ? subPat : nil
            ctx.lastExprProvenance = []
            let (checkedExpr, actualType, actualIso) = try checkExprFull(argExprs[i], expectedType: hint, ctx: &ctx)
            preChecked[i] = (checkedExpr, actualType, actualIso)
            invMeta[i] = ArgInvocationMeta(
                origin: ctx.lastExprInvocationOrigin,
                isAbstract: ctx.lastExprIsAbstractComptimeInvocation,
                containsLocal: ctx.lastExprContainsLocalAccess,
                provenance: ctx.lastExprProvenance
            )
            _ = unifyType(pattern: paramTypes[i], concrete: actualType, typeParamNames: paramNames, bindings: &bindings, allowTopLevelPointerCoercion: true)
        }

        // Phase A2: Retry deferred arguments now that bindings from other arguments and numeric literals are available
        while !deferredIndices.isEmpty {
            var remaining: [Int] = []
            var progressed = false
            for i in deferredIndices {
                let subPat = substituteTypeRaw(paramTypes[i], map: bindings, selfType: nil)
                let (isClos, _) = isClosureArgExpr(argExprs[i], ctx: ctx)
                if closureShouldDeferForParams(pattern: subPat, argExpr: argExprs[i], paramNames: paramNames, ctx: ctx) {
                    remaining.append(i)
                    continue
                }
                let hint: LilaType? = isClos
                    ? closureExpectedHint(from: subPat, paramNames: paramNames, ctx: ctx)
                    : ((!containsAnyTypeParam(subPat, paramNames) && (isConcreteType(subPat, ctx: ctx) || isAbstractType(subPat, ctx: ctx))) ? (subPat.pointeeType ?? subPat) : nil)
                do {
                    let prevLocalClos = ctx.isCheckingLocalClosureArg
                    if isClos { ctx.isCheckingLocalClosureArg = true }
                    defer { ctx.isCheckingLocalClosureArg = prevLocalClos }
                    ctx.lastExprProvenance = []
                    let (checkedExpr, actualType, actualIso) = try checkExprFull(argExprs[i], expectedType: hint, ctx: &ctx)
                    preChecked[i] = (checkedExpr, actualType, actualIso)
                    invMeta[i] = ArgInvocationMeta(
                        origin: ctx.lastExprInvocationOrigin,
                        isAbstract: ctx.lastExprIsAbstractComptimeInvocation,
                        containsLocal: ctx.lastExprContainsLocalAccess,
                        provenance: ctx.lastExprProvenance
                    )
                    _ = unifyType(pattern: paramTypes[i], concrete: actualType, typeParamNames: paramNames, bindings: &bindings, allowTopLevelPointerCoercion: true)
                    progressed = true
                } catch LilaCompileError.cannotInferTypeArgument, LilaCompileError.ambiguousVariant {
                    remaining.append(i)
                }
            }
            if !progressed {
                let firstIdx = remaining[0]
                let subPat = substituteTypeRaw(paramTypes[firstIdx], map: bindings, selfType: nil)
                let (isClos, _) = isClosureArgExpr(argExprs[firstIdx], ctx: ctx)
                let hint: LilaType? = isClos
                    ? closureExpectedHint(from: subPat, paramNames: paramNames, ctx: ctx)
                    : ((!containsAnyTypeParam(subPat, paramNames) && (isConcreteType(subPat, ctx: ctx) || isAbstractType(subPat, ctx: ctx))) ? (subPat.pointeeType ?? subPat) : nil)
                let prevLocalClos = ctx.isCheckingLocalClosureArg
                if isClos { ctx.isCheckingLocalClosureArg = true }
                defer { ctx.isCheckingLocalClosureArg = prevLocalClos }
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

        return (bindings, preChecked, invMeta)
    }

    private static func containsAnyTypeParam(_ type: LilaType, _ paramNames: Set<String>) -> Bool {
        switch type {
        case .custom(let name):
            return paramNames.contains(name)
        case .generic(_, let args):
            return args.contains { containsAnyTypeParam($0, paramNames) }
        case .buffer(let elem):
            return containsAnyTypeParam(elem, paramNames)
        case .pointer(_, let pointee):
            return containsAnyTypeParam(pointee, paramNames)
        case .associated(let base, _):
            return containsAnyTypeParam(base, paramNames)
        case .function(let params, let ret, _, _):
            return params.contains { containsAnyTypeParam($0, paramNames) } || containsAnyTypeParam(ret, paramNames)
        case .invocation(let ret, _, _), .threadHandle(let ret):
            return containsAnyTypeParam(ret, paramNames)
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
                if let v64 = LilaNumericLiteralParser.parseSigned(raw, as: Int64.self) {
                    checkedArg = .int64(v64)
                    argType = .int64
                } else if let u64 = LilaNumericLiteralParser.parseUnsigned(raw, as: UInt64.self) {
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
            if args[0].marker == .mut {
                throw LilaCompileError.pointerError("unexpected 'mut' marker in newtype conversion to '\(typeName)'")
            }
            let rawArgExpr: LilaExpr = (args[0].marker == .take) ? .take(args[0].expr) : args[0].expr
            let baseErased = ctx.env.eraseToRuntimeType(ntDef.baseRuntimeType)
            let hint: LilaType? = (isUntypedNumericExpr(rawArgExpr) && baseErased.isNumeric)
                ? baseErased
                : baseErased.pointeeType
            let (checkedArg, argType, argIso) = try checkExprFull(rawArgExpr, expectedType: hint, ctx: &ctx)
            if case .selfRef = rawArgExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                )
            }
            if let origin = argIso {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be wrapped in newtype '\(typeName)'"
                )
            }

            let valid = (argType == targetType) ||
                        ctx.env.isNewtypeDescendant(targetType, of: argType) ||
                        ctx.env.isNewtypeDescendant(argType, of: targetType) ||
                        (baseErased.isPointer && isTypeAssignable(argType, to: baseErased.pointeeType ?? baseErased))
            guard valid else {
                throw LilaCompileError.invalidConversion(from: argType.descriptionName, to: typeName)
            }
            let (finalArg, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawArgExpr,
                loweredValue: checkedArg,
                inferredType: ctx.env.eraseToRuntimeType(argType),
                targetType: baseErased,
                isMutableBinding: false,
                contextDesc: "newtype '\(typeName)'",
                ctx: &ctx
            )
            return (finalArg, targetType)
        }

        if let structDef = ctx.env.lookupStruct(typeName) {
            if args.count == 1 && args[0].label == nil && !isUntypedNumericExpr(args[0].expr) {
                let savedMoved = ctx.movedVariables
                let savedStrictness = ctx.strictness
                let rawArgExpr: LilaExpr = (args[0].marker == .take) ? .take(args[0].expr) : args[0].expr
                let (checkedArg, argType, argIso) = try checkExprFull(rawArgExpr, expectedType: nil, ctx: &ctx)
                if ctx.env.isNewtypeDescendant(argType, of: targetType) {
                    if args[0].marker == .mut {
                        throw LilaCompileError.pointerError("unexpected 'mut' marker in newtype unwrap to '\(typeName)'")
                    }
                    if case .selfRef = rawArgExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                        throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                        )
                    }
                    if let origin = argIso {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be unwrapped from newtype"
                        )
                    }
                    let (finalArg, _, _) = try checkAndLowerPointerValueTransfer(
                        rawValueExpr: rawArgExpr,
                        loweredValue: checkedArg,
                        inferredType: ctx.env.eraseToRuntimeType(argType),
                        targetType: ctx.env.eraseToRuntimeType(targetType),
                        isMutableBinding: false,
                        contextDesc: "newtype unwrap to '\(typeName)'",
                        ctx: &ctx
                    )
                    return (finalArg, targetType)
                }
                ctx.movedVariables = savedMoved
                ctx.strictness = savedStrictness
            }
            try ensureIsolatedPtrAllowedInContext(targetType, contextDesc: "struct construction '\(typeName)'", ctx: ctx)
            let loweredArgs = try checkStructConstructor(structDef: structDef, args: args, ctx: &ctx)
            return (.call(name: typeName, args: loweredArgs), targetType)
        }

        if let objDef = ctx.env.lookupObject(typeName) {
            if args.count == 1 && args[0].label == nil && !isUntypedNumericExpr(args[0].expr) {
                let savedMoved = ctx.movedVariables
                let savedStrictness = ctx.strictness
                let rawArgExpr: LilaExpr = (args[0].marker == .take) ? .take(args[0].expr) : args[0].expr
                let (checkedArg, argType, argIso) = try checkExprFull(rawArgExpr, expectedType: nil, ctx: &ctx)
                if ctx.env.isNewtypeDescendant(argType, of: targetType) {
                    if args[0].marker == .mut {
                        throw LilaCompileError.pointerError("unexpected 'mut' marker in newtype unwrap to '\(typeName)'")
                    }
                    if case .selfRef = rawArgExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                        throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                        )
                    }
                    if let origin = argIso {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be unwrapped from newtype"
                        )
                    }
                    let (finalArg, _, _) = try checkAndLowerPointerValueTransfer(
                        rawValueExpr: rawArgExpr,
                        loweredValue: checkedArg,
                        inferredType: ctx.env.eraseToRuntimeType(argType),
                        targetType: ctx.env.eraseToRuntimeType(targetType),
                        isMutableBinding: false,
                        contextDesc: "newtype unwrap to '\(typeName)'",
                        ctx: &ctx
                    )
                    return (finalArg, targetType)
                }
                ctx.movedVariables = savedMoved
                ctx.strictness = savedStrictness
            }
            let loweredArgs = try checkObjectConstructor(objDef: objDef, args: args, ctx: &ctx)
            let ctorResultType: LilaType = objDef.isSynchronized ? .pointer(.sync(isMutable: true), targetType) : targetType
            return (.call(name: typeName, args: loweredArgs), ctorResultType)
        }

        if ctx.env.lookupUnion(typeName) != nil {
            if args.count == 1 && args[0].label == nil && !isUntypedNumericExpr(args[0].expr) {
                let rawArgExpr: LilaExpr = (args[0].marker == .take) ? .take(args[0].expr) : args[0].expr
                let (checkedArg, argType, argIso) = try checkExprFull(rawArgExpr, expectedType: nil, ctx: &ctx)
                if ctx.env.isNewtypeDescendant(argType, of: targetType) {
                    if args[0].marker == .mut {
                        throw LilaCompileError.pointerError("unexpected 'mut' marker in newtype unwrap to '\(typeName)'")
                    }
                    if case .selfRef = rawArgExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                        throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                        )
                    }
                    if let origin = argIso {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be unwrapped from newtype"
                        )
                    }
                    let (finalArg, _, _) = try checkAndLowerPointerValueTransfer(
                        rawValueExpr: rawArgExpr,
                        loweredValue: checkedArg,
                        inferredType: ctx.env.eraseToRuntimeType(argType),
                        targetType: ctx.env.eraseToRuntimeType(targetType),
                        isMutableBinding: false,
                        contextDesc: "newtype unwrap to '\(typeName)'",
                        ctx: &ctx
                    )
                    return (finalArg, targetType)
                }
            }
        }

        throw LilaCompileError.undefinedType(typeName)
    }

    private static func checkCallArguments(
        _ args: [LilaCallArg],
        params: [LilaParam],
        calleeEffects: LilaEffectSet = .none,
        ctx: inout CheckContext,
        stripMismatchedLabels: Bool = false
    ) throws -> [LilaCallArg] {
        return try checkPointerAwareCallArguments(
            args,
            params: params,
            preChecked: nil,
            calleeEffects: calleeEffects,
            ctx: &ctx,
            stripMismatchedLabels: stripMismatchedLabels
        )
    }

    private static func checkStructConstructor(
        structDef: CheckedStructDef,
        args: [LilaCallArg],
        preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]? = nil,
        preCheckedProvenances: [[ProvenanceRoot]]? = nil,
        ctx: inout CheckContext
    ) throws -> [LilaCallArg] {
        let name = structDef.name
        let hasLabels = args.contains { $0.label != nil }

        if structDef.isLocal {
            var matchedParams: [LilaParam] = []
            if hasLabels {
                var seenFields = Set<String>()
                for arg in args {
                    guard let label = arg.label else {
                        throw LilaCompileError.unknownStructField(structName: name, fieldName: "(positional)")
                    }
                    guard let fieldDef = structDef.fields.first(where: { $0.name == label }) else {
                        throw LilaCompileError.unknownStructField(structName: name, fieldName: label)
                    }
                    if seenFields.contains(label) {
                        throw LilaCompileError.duplicateArgumentLabel(type: name, label: label)
                    }
                    seenFields.insert(label)
                    matchedParams.append(LilaParam(name: fieldDef.name, type: fieldDef.type))
                }
                for fieldDef in structDef.fields where !seenFields.contains(fieldDef.name) {
                    throw LilaCompileError.missingStructField(structName: name, fieldName: fieldDef.name)
                }
            } else {
                guard args.count == structDef.fields.count else {
                    throw LilaCompileError.argumentCountMismatch(expected: structDef.fields.count, actual: args.count)
                }
                matchedParams = structDef.fields.map { LilaParam(name: $0.name, type: $0.type) }
            }
            let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
                args,
                params: matchedParams,
                preChecked: preChecked,
                preCheckedProvenances: preCheckedProvenances,
                ctx: &ctx
            )
            ctx.lastExprProvenance = provenanceForLocalCompositeConstruction(
                params: matchedParams,
                argExprs: args.map(\.expr),
                argProvenances: argProvenances,
                ctx: ctx
            )
            return loweredArgs
        }

        var loweredArgs: [LilaCallArg] = []
        var argPaths: [(path: AccessPath?, isExclusive: Bool)] = []

        if hasLabels {
            var seenFields = Set<String>()
            for (i, arg) in args.enumerated() {
                guard let label = arg.label else {
                    throw LilaCompileError.unknownStructField(structName: name, fieldName: "(positional)")
                }
                if arg.marker == .mut {
                    throw LilaCompileError.pointerError("unexpected 'mut' marker in struct constructor '\(name)'")
                }
                guard let fieldDef = structDef.fields.first(where: { $0.name == label }) else {
                    throw LilaCompileError.unknownStructField(structName: name, fieldName: label)
                }
                if seenFields.contains(label) {
                    throw LilaCompileError.duplicateArgumentLabel(type: name, label: label)
                }
                let rawExpr: LilaExpr = (arg.marker == .take) ? .take(arg.expr) : arg.expr
                let expectedExprType = fieldDef.type.pointeeType ?? fieldDef.type
                let (checkedExpr, valType, valIso): (LilaExpr, LilaType, IsolationOrigin?)
                if let cached = preChecked?[i] {
                    (checkedExpr, valType, valIso) = cached
                } else {
                    (checkedExpr, valType, valIso) = try checkExprFull(rawExpr, expectedType: expectedExprType, ctx: &ctx)
                }
                if case .selfRef = rawExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if let origin = valIso {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in struct field '\(name).\(label)'"
                    )
                }
                if containsLocalType(valType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    throw LilaCompileError.pointerError("local type '\(valType.descriptionName)' cannot be stored in struct field '\(name).\(label)'"
                    )
                }
                try checkNoLocalInvocationEscape(rawExpr, context: "struct field '\(name).\(label)'", ctx: ctx)
                let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: rawExpr,
                    loweredValue: checkedExpr,
                    inferredType: valType,
                    targetType: fieldDef.type,
                    isMutableBinding: true,
                    contextDesc: "struct field '\(name).\(label)'",
                    ctx: &ctx
                )
                recordVariableEscape(arg.expr, type: valType, context: "struct field '\(name).\(label)'", ctx: &ctx)
                argPaths.append((resolveAccessPath(for: arg.expr, ctx: ctx), arg.marker == .take))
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
                if args[i].marker == .mut {
                    throw LilaCompileError.pointerError("unexpected 'mut' marker in struct constructor '\(name)'")
                }
                let rawExpr: LilaExpr = (args[i].marker == .take) ? .take(args[i].expr) : args[i].expr
                let expectedExprType = fieldDef.type.pointeeType ?? fieldDef.type
                let (checkedExpr, valType, valIso): (LilaExpr, LilaType, IsolationOrigin?)
                if let cached = preChecked?[i] {
                    (checkedExpr, valType, valIso) = cached
                } else {
                    (checkedExpr, valType, valIso) = try checkExprFull(rawExpr, expectedType: expectedExprType, ctx: &ctx)
                }
                if case .selfRef = rawExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if let origin = valIso {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in struct field '\(name).\(fieldDef.name)'"
                    )
                }
                if containsLocalType(valType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    throw LilaCompileError.pointerError("local type '\(valType.descriptionName)' cannot be stored in struct field '\(name).\(fieldDef.name)'"
                    )
                }
                try checkNoLocalInvocationEscape(rawExpr, context: "struct field '\(name).\(fieldDef.name)'", ctx: ctx)
                let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: rawExpr,
                    loweredValue: checkedExpr,
                    inferredType: valType,
                    targetType: fieldDef.type,
                    isMutableBinding: true,
                    contextDesc: "struct field '\(name).\(fieldDef.name)'",
                    ctx: &ctx
                )
                recordVariableEscape(args[i].expr, type: valType, context: "struct field '\(name).\(fieldDef.name)'", ctx: &ctx)
                argPaths.append((resolveAccessPath(for: args[i].expr, ctx: ctx), args[i].marker == .take))
                loweredArgs.append(LilaCallArg(label: nil, expr: finalExpr))
            }
        }
        for i in 0..<argPaths.count {
            guard let pathI = argPaths[i].path else { continue }
            for j in (i + 1)..<argPaths.count {
                guard let pathJ = argPaths[j].path else { continue }
                if pathI.overlaps(pathJ) && (argPaths[i].isExclusive || argPaths[j].isExclusive) {
                    throw LilaCompileError.pointerError("conflicting access to overlapping path '\(pathI.rootName)' in struct constructor '\(name)'"
                    )
                }
            }
        }
        ctx.lastExprProvenance = []
        return loweredArgs
    }

    private static func checkObjectConstructor(
        objDef: CheckedObjectDef,
        args: [LilaCallArg],
        preChecked: [(expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?)?]? = nil,
        preCheckedProvenances: [[ProvenanceRoot]]? = nil,
        ctx: inout CheckContext
    ) throws -> [LilaCallArg] {
        let name = objDef.name
        if objDef.isIsolated && ctx.isInComptimeContext {
            throw LilaCompileError.comptimeUnsupportedOperation(
                "isolated object '\(name)' cannot be constructed at compile time"
            )
        }
        if objDef.isSynchronized {
            if ctx.isInComptimeContext {
                throw LilaCompileError.comptimeUnsupportedOperation(
                    "synchronized object '\(name)' cannot be constructed at compile time"
                )
            }
            try requirePureCall(calleeIsPure: false, operation: "constructing synchronized object '\(name)'", ctx: &ctx)
        } else if ctx.activeTypeParams.isEmpty {
            if objDef.initializer != nil {
                let initKey = "init:\(objDef.callGraphID)"
                ctx.env.syncCallGraph.setDisplayName("\(name).init", for: initKey)
                ctx.env.syncCallGraph.recordEdge(from: ctx.currentCallableKey, to: initKey)
            } else {
                for field in objDef.fields where field.defaultValue != nil {
                    let fKey = "fieldInit:\(objDef.callGraphID).\(field.name)"
                    ctx.env.syncCallGraph.setDisplayName("\(name).\(field.name)", for: fKey)
                    ctx.env.syncCallGraph.recordEdge(from: ctx.currentCallableKey, to: fKey)
                }
            }
        }
        if let initDef = objDef.initializer {
            if initDef.visibility == .private && ctx.currentObjectType != name {
                throw LilaCompileError.inaccessibleMember(type: name, member: "init")
            }
            let (initEffects, initPure) = effectiveMemberEffects(initDef.annotations, on: objDef)
            try requireEffects(initEffects, operation: "initializer of '\(name)'", ctx: ctx)
            try requirePureCall(calleeIsPure: initPure, operation: "initializer of '\(name)'", ctx: &ctx)
            let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
                args,
                params: initDef.params,
                preChecked: preChecked,
                preCheckedProvenances: preCheckedProvenances,
                calleeEffects: initEffects,
                ctx: &ctx
            )
            if objDef.isLocal {
                ctx.lastExprProvenance = provenanceForLocalCompositeConstruction(
                    params: initDef.params,
                    argExprs: args.map(\.expr),
                    argProvenances: argProvenances,
                    ctx: ctx
                )
            } else {
                ctx.lastExprProvenance = []
            }
            return loweredArgs
        } else {
            var initialized = Set<String>()
            for field in objDef.fields where field.defaultValue != nil {
                initialized.insert(field.name)
            }
            let hasLabels = args.contains { $0.label != nil }
            if objDef.isLocal {
                var matchedParams: [LilaParam] = []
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
                        initialized.insert(label)
                        matchedParams.append(LilaParam(name: fieldDef.name, type: fieldDef.type))
                    }
                } else {
                    guard args.count <= objDef.fields.count else {
                        throw LilaCompileError.argumentCountMismatch(expected: objDef.fields.count, actual: args.count)
                    }
                    for (i, _) in args.enumerated() {
                        let fieldDef = objDef.fields[i]
                        initialized.insert(fieldDef.name)
                        matchedParams.append(LilaParam(name: fieldDef.name, type: fieldDef.type))
                    }
                }
                for fieldDef in objDef.fields where !initialized.contains(fieldDef.name) {
                    throw LilaCompileError.missingObjectField(objectName: name, fieldName: fieldDef.name)
                }
                let (loweredArgs, argProvenances) = try checkPointerAwareCallArgumentsWithProvenance(
                    args,
                    params: matchedParams,
                    preChecked: preChecked,
                    preCheckedProvenances: preCheckedProvenances,
                    ctx: &ctx
                )
                ctx.lastExprProvenance = provenanceForLocalCompositeConstruction(
                    params: matchedParams,
                    argExprs: args.map(\.expr),
                    argProvenances: argProvenances,
                    ctx: ctx
                )
                return loweredArgs
            }

            var loweredArgs: [LilaCallArg] = []
            var argPaths: [(path: AccessPath?, isExclusive: Bool)] = []
            if hasLabels {
                var seenLabels = Set<String>()
                for (i, arg) in args.enumerated() {
                    guard let label = arg.label else {
                        throw LilaCompileError.unknownObjectField(objectName: name, fieldName: "(positional)")
                    }
                    if arg.marker == .mut {
                        throw LilaCompileError.pointerError("unexpected 'mut' marker in object constructor '\(name)'")
                    }
                    guard let fieldDef = objDef.fields.first(where: { $0.name == label }) else {
                        throw LilaCompileError.unknownObjectField(objectName: name, fieldName: label)
                    }
                    if seenLabels.contains(label) {
                        throw LilaCompileError.duplicateArgumentLabel(type: name, label: label)
                    }
                    seenLabels.insert(label)
                    let rawExpr: LilaExpr = (arg.marker == .take) ? .take(arg.expr) : arg.expr
                    let expectedExprType = fieldDef.type.pointeeType ?? fieldDef.type
                    let (checkedExpr, valType, valIso): (LilaExpr, LilaType, IsolationOrigin?)
                    if let cached = preChecked?[i] {
                        (checkedExpr, valType, valIso) = cached
                    } else {
                        (checkedExpr, valType, valIso) = try checkExprFull(rawExpr, expectedType: expectedExprType, ctx: &ctx)
                    }
                    if case .selfRef = rawExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                        throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                        )
                    }
                    if let origin = valIso {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in object field '\(name).\(label)'"
                        )
                    }
                    if containsLocalType(valType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                        throw LilaCompileError.pointerError("local type '\(valType.descriptionName)' cannot be stored in object field '\(name).\(label)'"
                        )
                    }
                    try checkNoLocalInvocationEscape(rawExpr, context: "object field '\(name).\(label)'", ctx: ctx)
                    let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                        rawValueExpr: rawExpr,
                        loweredValue: checkedExpr,
                        inferredType: valType,
                        targetType: fieldDef.type,
                        isMutableBinding: fieldDef.isMutable,
                        contextDesc: "object field '\(name).\(label)'",
                        ctx: &ctx
                    )
                    recordVariableEscape(arg.expr, type: valType, context: "object field '\(name).\(label)'", ctx: &ctx)
                    argPaths.append((resolveAccessPath(for: arg.expr, ctx: ctx), arg.marker == .take))
                    initialized.insert(label)
                    loweredArgs.append(LilaCallArg(label: label, expr: finalExpr))
                }
            } else {
                guard args.count <= objDef.fields.count else {
                    throw LilaCompileError.argumentCountMismatch(expected: objDef.fields.count, actual: args.count)
                }
                for (i, arg) in args.enumerated() {
                    let fieldDef = objDef.fields[i]
                    if arg.marker == .mut {
                        throw LilaCompileError.pointerError("unexpected 'mut' marker in object constructor '\(name)'")
                    }
                    let rawExpr: LilaExpr = (arg.marker == .take) ? .take(arg.expr) : arg.expr
                    let expectedExprType = fieldDef.type.pointeeType ?? fieldDef.type
                    let (checkedExpr, valType, valIso): (LilaExpr, LilaType, IsolationOrigin?)
                    if let cached = preChecked?[i] {
                        (checkedExpr, valType, valIso) = cached
                    } else {
                        (checkedExpr, valType, valIso) = try checkExprFull(rawExpr, expectedType: expectedExprType, ctx: &ctx)
                    }
                    if case .selfRef = rawExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                        throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                        )
                    }
                    if let origin = valIso {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in object field '\(name).\(fieldDef.name)'"
                        )
                    }
                    if containsLocalType(valType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                        throw LilaCompileError.pointerError("local type '\(valType.descriptionName)' cannot be stored in object field '\(name).\(fieldDef.name)'"
                        )
                    }
                    try checkNoLocalInvocationEscape(rawExpr, context: "object field '\(name).\(fieldDef.name)'", ctx: ctx)
                    let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                        rawValueExpr: rawExpr,
                        loweredValue: checkedExpr,
                        inferredType: valType,
                        targetType: fieldDef.type,
                        isMutableBinding: fieldDef.isMutable,
                        contextDesc: "object field '\(name).\(fieldDef.name)'",
                        ctx: &ctx
                    )
                    recordVariableEscape(arg.expr, type: valType, context: "object field '\(name).\(fieldDef.name)'", ctx: &ctx)
                    argPaths.append((resolveAccessPath(for: arg.expr, ctx: ctx), arg.marker == .take))
                    initialized.insert(fieldDef.name)
                    loweredArgs.append(LilaCallArg(label: nil, expr: finalExpr))
                }
            }
            for i in 0..<argPaths.count {
                guard let pathI = argPaths[i].path else { continue }
                for j in (i + 1)..<argPaths.count {
                    guard let pathJ = argPaths[j].path else { continue }
                    if pathI.overlaps(pathJ) && (argPaths[i].isExclusive || argPaths[j].isExclusive) {
                        throw LilaCompileError.pointerError("conflicting access to overlapping path '\(pathI.rootName)' in object constructor '\(name)'"
                        )
                    }
                }
            }
            for fieldDef in objDef.fields {
                if !initialized.contains(fieldDef.name) {
                    throw LilaCompileError.missingObjectField(objectName: name, fieldName: fieldDef.name)
                }
            }
            ctx.lastExprProvenance = []
            return loweredArgs
        }
    }

    // MARK: Unions & Pattern Matching

    private static func checkEqualityPairFull(
        _ lhsExpr: LilaExpr,
        _ rhsExpr: LilaExpr,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType, IsolationOrigin?, LilaExpr, LilaType, IsolationOrigin?) {
        if isUntypedNumericExpr(lhsExpr) || isUntypedNumericExpr(rhsExpr) {
            return try checkNumericPairFull(lhsExpr, rhsExpr, expectedHint: nil, ctx: &ctx)
        }
        do {
            let (lExpr, lType, lIso) = try checkExprFull(lhsExpr, expectedType: nil, ctx: &ctx)
            let (rExpr, rType, rIso) = try checkExprFull(rhsExpr, expectedType: lType, ctx: &ctx)
            return (lExpr, lType, lIso, rExpr, rType, rIso)
        } catch LilaCompileError.cannotInferTypeArgument, LilaCompileError.ambiguousVariant {
            let (rExpr, rType, rIso) = try checkExprFull(rhsExpr, expectedType: nil, ctx: &ctx)
            let (lExpr, lType, lIso) = try checkExprFull(lhsExpr, expectedType: rType, ctx: &ctx)
            return (lExpr, lType, lIso, rExpr, rType, rIso)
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

    static func resolveUnqualifiedVariant(
        name: String,
        expectedType: LilaType?,
        tryErrorHint: LilaType? = nil,
        ctx: inout CheckContext
    ) throws -> (CheckedUnionDef, LilaUnionVariant)? {
        if let exp = expectedType {
            let unionNameFromType: (LilaType) -> String? = { t in
                switch t {
                case .custom(let uName): return uName
                case .generic(let uName, _): return uName
                default: return nil
                }
            }
            let directName = unionNameFromType(exp)
            let baseUnionName: String? = {
                if let dn = directName, ctx.env.lookupUnion(dn) != nil {
                    return dn
                }
                if let u = ctx.env.immediateNewtypeUnderlying(exp) {
                    return unionNameFromType(u)
                }
                return directName
            }()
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
            if expectedType == nil, tryErrorHint != nil,
               let resultCand = candidates.first(where: { $0.union.name == "Result" }) {
                return resultCand
            }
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
        tryErrorHint: LilaType? = nil,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType) {
        let effectiveExpected: LilaType? = {
            guard let exp = expectedType else { return nil }
            let matchesUnion: (LilaType) -> Bool = { t in
                switch t {
                case .custom(let name): return name == unionDef.name
                case .generic(let name, _): return name == unionDef.name
                default: return false
                }
            }
            if matchesUnion(exp) { return exp }
            if let u = ctx.env.immediateNewtypeUnderlying(exp), matchesUnion(u) {
                return u
            }
            return exp
        }()

        if unionDef.name == "Result" && variant.name == "Ok" {
            if args.isEmpty {
                let inferredE: LilaType
                if let explicit = explicitTypeArgs {
                    guard explicit.count == unionDef.typeParams.count else {
                        throw LilaCompileError.genericArgumentCountMismatch(
                            name: unionDef.name,
                            expected: unionDef.typeParams.count,
                            actual: explicit.count
                        )
                    }
                    guard explicit[0] == .void || ctx.env.eraseToRuntimeType(explicit[0]) == .void else {
                        throw LilaCompileError.argumentCountMismatch(expected: 1, actual: 0)
                    }
                    inferredE = explicit[1]
                } else if case .generic(let b, let expArgs)? = effectiveExpected, b == "Result", expArgs.count == 2 {
                    guard expArgs[0] == .void || ctx.env.eraseToRuntimeType(expArgs[0]) == .void else {
                        throw LilaCompileError.argumentCountMismatch(expected: 1, actual: 0)
                    }
                    inferredE = expArgs[1]
                } else if let hintE = tryErrorHint {
                    inferredE = hintE
                } else {
                    throw LilaCompileError.cannotInferTypeArgument(param: "E", target: "Result")
                }
                let typeArgs = [LilaType.void, inferredE]
                try registerComptimeFunctions(in: typeArgs, ctx: &ctx)
                let instantiatedType = LilaType.generic(name: "Result", args: typeArgs)
                try verifyTypeArgsAgainstParams(
                    name: "Result",
                    typeParams: unionDef.typeParams,
                    args: typeArgs,
                    selfType: instantiatedType,
                    ctx: ctx
                )
                if ctx.activeTypeParams.isEmpty && typeArgs.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
                    try ensureTypeReady(instantiatedType, ctx: &ctx)
                }
                try ensureIsolatedPtrAllowedInContext(instantiatedType, contextDesc: "union variant 'Result.Ok'", ctx: ctx)
                return (.constructUnion(typeName: mangleType(instantiatedType), variant: "Ok", args: []), instantiatedType)
            } else {
                if let explicit = explicitTypeArgs, explicit.count == 2,
                   (explicit[0] == .void || ctx.env.eraseToRuntimeType(explicit[0]) == .void) {
                    throw LilaCompileError.argumentCountMismatch(expected: 0, actual: args.count)
                }
                if explicitTypeArgs == nil,
                   case .generic("Result", let expArgs)? = effectiveExpected,
                   expArgs.count == 2,
                   (expArgs[0] == .void || ctx.env.eraseToRuntimeType(expArgs[0]) == .void) {
                    throw LilaCompileError.argumentCountMismatch(expected: 0, actual: args.count)
                }
            }
        }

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
            var argPaths: [(path: AccessPath?, isExclusive: Bool)] = []
            for i in 0..<args.count {
                if args[i].marker == .mut {
                    throw LilaCompileError.pointerError("unexpected 'mut' marker in union variant '\(unionDef.name).\(variant.name)'")
                }
                let fieldType = argFieldTypes[i]
                let rawExpr: LilaExpr = (args[i].marker == .take) ? .take(args[i].expr) : args[i].expr
                let (checkedExpr, valType, valIso) = try checkExprFull(rawExpr, expectedType: fieldType.pointeeType ?? fieldType, ctx: &ctx)
                if case .selfRef = rawExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                    throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                    )
                }
                if let origin = valIso {
                    throw LilaCompileError.isolationError(
                        "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in union variant '\(unionDef.name).\(variant.name)'"
                    )
                }
                try checkNoLocalInvocationEscape(rawExpr, context: "union variant '\(unionDef.name).\(variant.name)'", ctx: ctx)
                let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                    rawValueExpr: rawExpr,
                    loweredValue: checkedExpr,
                    inferredType: valType,
                    targetType: fieldType,
                    isMutableBinding: true,
                    contextDesc: "union variant '\(unionDef.name).\(variant.name)'",
                    ctx: &ctx
                )
                recordVariableEscape(args[i].expr, type: valType, context: "union variant '\(unionDef.name).\(variant.name)'", ctx: &ctx)
                argPaths.append((resolveAccessPath(for: args[i].expr, ctx: ctx), args[i].marker == .take))
                orderedArgs[canonicalIndices[i]] = LilaCallArg(label: nil, expr: finalExpr)
            }
            for i in 0..<argPaths.count {
                guard let pathI = argPaths[i].path else { continue }
                for j in (i + 1)..<argPaths.count {
                    guard let pathJ = argPaths[j].path else { continue }
                    if pathI.overlaps(pathJ) && (argPaths[i].isExclusive || argPaths[j].isExclusive) {
                        throw LilaCompileError.pointerError("conflicting access to overlapping path '\(pathI.rootName)' in union variant '\(unionDef.name).\(variant.name)'"
                        )
                    }
                }
            }
            try ensureIsolatedPtrAllowedInContext(.custom(unionDef.name), contextDesc: "union variant '\(unionDef.name).\(variant.name)'", ctx: ctx)
            return (.constructUnion(typeName: unionDef.name, variant: variant.name, args: orderedArgs), .custom(unionDef.name))
        }

        let selfPattern = LilaType.generic(name: unionDef.name, args: unionDef.typeParams.map { .custom($0.name) })
        var initialBindings: [String: LilaType] = [:]
        if unionDef.name == "Result", explicitTypeArgs == nil, effectiveExpected == nil, let hintE = tryErrorHint {
            initialBindings["E"] = hintE
        }
        let (bindings, preChecked) = try inferTypeArguments(
            targetName: unionDef.name,
            typeParams: unionDef.typeParams,
            explicitTypeArgs: explicitTypeArgs,
            paramTypes: argFieldTypes,
            argExprs: args.map { $0.marker == .take ? .take($0.expr) : $0.expr },
            returnPattern: selfPattern,
            expectedReturnType: effectiveExpected,
            initialBindings: initialBindings,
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
        var argPaths: [(path: AccessPath?, isExclusive: Bool)] = []
        for i in 0..<args.count {
            if args[i].marker == .mut {
                throw LilaCompileError.pointerError("unexpected 'mut' marker in union variant '\(unionDef.name).\(variant.name)'")
            }
            let subFieldType = try substituteType(argFieldTypes[i], map: bindings, selfType: instantiatedType, ctx: ctx)
            let rawExpr: LilaExpr = (args[i].marker == .take) ? .take(args[i].expr) : args[i].expr
            let (checkedExpr, valType, valIso): (LilaExpr, LilaType, IsolationOrigin?)
            if let cached = preChecked[i] {
                (checkedExpr, valType, valIso) = cached
            } else {
                (checkedExpr, valType, valIso) = try checkExprFull(rawExpr, expectedType: subFieldType.pointeeType ?? subFieldType, ctx: &ctx)
            }
            if case .selfRef = rawExpr, (ctx.selfMode == .initializing || ctx.selfMode == .deinitializing) {
                throw LilaCompileError.pointerError("'self' cannot escape '\(ctx.selfMode == .initializing ? "init" : "deinit")'"
                )
            }
            if let origin = valIso {
                throw LilaCompileError.isolationError(
                    "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot be stored in union variant '\(unionDef.name).\(variant.name)'"
                )
            }
            try checkNoLocalInvocationEscape(rawExpr, context: "union variant '\(unionDef.name).\(variant.name)'", ctx: ctx)
            let (finalExpr, _, _) = try checkAndLowerPointerValueTransfer(
                rawValueExpr: rawExpr,
                loweredValue: checkedExpr,
                inferredType: valType,
                targetType: subFieldType,
                isMutableBinding: true,
                contextDesc: "union variant '\(unionDef.name).\(variant.name)'",
                ctx: &ctx
            )
            recordVariableEscape(args[i].expr, type: valType, context: "union variant '\(unionDef.name).\(variant.name)'", ctx: &ctx)
            argPaths.append((resolveAccessPath(for: args[i].expr, ctx: ctx), args[i].marker == .take))
            orderedArgs[canonicalIndices[i]] = LilaCallArg(label: nil, expr: finalExpr)
        }
        for i in 0..<argPaths.count {
            guard let pathI = argPaths[i].path else { continue }
            for j in (i + 1)..<argPaths.count {
                guard let pathJ = argPaths[j].path else { continue }
                if pathI.overlaps(pathJ) && (argPaths[i].isExclusive || argPaths[j].isExclusive) {
                    throw LilaCompileError.pointerError("conflicting access to overlapping path '\(pathI.rootName)' in union variant '\(unionDef.name).\(variant.name)'"
                    )
                }
            }
        }

        if ctx.activeTypeParams.isEmpty && typeArgs.allSatisfy({ isConcreteType($0, ctx: ctx) }) {
            try ensureTypeReady(instantiatedType, ctx: &ctx)
        }
        try ensureIsolatedPtrAllowedInContext(instantiatedType, contextDesc: "union variant '\(unionDef.name).\(variant.name)'", ctx: ctx)
        let runtimeName = mangleType(instantiatedType)
        return (.constructUnion(typeName: runtimeName, variant: variant.name, args: orderedArgs), instantiatedType)
    }

    private static func prepareMatchArmBindings(
        bindings: [(String, LilaType)],
        subjectExpr: LilaExpr,
        subjectIso: IsolationOrigin?,
        effectiveSubjectType: LilaType,
        hasGuard: Bool,
        armScopeIdx: Int,
        ctx: inout CheckContext
    ) throws -> (borrowedBindings: [String: LilaType], isReadOnlyBorrow: Bool) {
        let isReadOnlyBorrow = isAddressablePath(subjectExpr, ctx: ctx) && isNonCopyable(effectiveSubjectType, ctx: ctx)
        if !isReadOnlyBorrow, let origin = subjectIso, bindings.contains(where: { !isCopyableAndPointerFree($0.1, ctx: ctx) }) {
            throw LilaCompileError.isolationError(
                "cannot match by value on '\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') because type '\(effectiveSubjectType.descriptionName)' is non-copyable"
            )
        }
        if !isReadOnlyBorrow && hasGuard && bindings.contains(where: { isNonCopyable($0.1, ctx: ctx) }) {
            throw LilaCompileError.pointerError(
                "cannot use an 'if' guard on a consuming 'match' arm that binds non-copyable values"
            )
        }
        var borrowedMap: [String: LilaType] = [:]
        if isReadOnlyBorrow {
            if let subjPath = resolveAccessPath(for: subjectExpr, ctx: ctx) {
                try checkBorrowLocks(accessing: subjPath, through: subjectExpr, isWrite: false, ctx: ctx)
                ctx.activeBorrowLocks.append(ActiveBorrowLock(
                    ownerScopeDepth: armScopeIdx,
                    ownerVarName: "__match_arm",
                    roots: [ProvenanceRoot(path: subjPath, mode: .read)]
                ))
            }
        }
        for (bName, bType) in bindings {
            let bindType: LilaType
            let bindIso: IsolationOrigin?
            let isBorrowed: Bool
            if isReadOnlyBorrow && isNonCopyable(bType, ctx: ctx) {
                if let syncHit = containsSyncPtr(bType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    throw LilaCompileError.pointerError(
                        "cannot borrow '\(syncHit)' as 'view' in 'match'"
                    )
                }
                bindType = .pointer(.local(isMutable: false), bType)
                bindIso = subjectIso
                isBorrowed = true
                borrowedMap[bName] = bindType
            } else {
                bindType = bType
                bindIso = nil
                isBorrowed = false
            }
            ctx.env.scopes[armScopeIdx].variables[bName] = CheckedVarBinding(
                type: bindType,
                isMutable: false,
                isolationOrigin: bindIso,
                containsLocalAccess: isBorrowed
            )
            ctx.strictness.registerLocal(
                scopeDepth: armScopeIdx,
                name: bName,
                isMutable: false,
                isEntryGlobal: false,
                type: bindType,
                level: ctx.currentStrictness,
                trackUnexaminedResult: true
            )
        }
        return (borrowedMap, isReadOnlyBorrow)
    }

    private static func checkMatchStatement(
        subjectExpr: LilaExpr,
        arms: [LilaMatchArm],
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        let (loweredSubject, subjectType, subjectIso) = try checkExprFull(subjectExpr, expectedType: nil, ctx: &ctx)
        let effectiveSubjectType = (subjectType.pointerKind == .isolated ? subjectType.pointeeType ?? subjectType : subjectType)
        let isResultMatch = LilaStrictnessTracker.isResultType(effectiveSubjectType)
        if isResultMatch {
            ctx.strictness.consumeResultValueIfVariable(subjectExpr, env: ctx.env)
        }
        guard (try lookupCheckedUnionInfo(for: effectiveSubjectType, ctx: &ctx)) != nil else {
            throw LilaCompileError.invalidMatchTarget(effectiveSubjectType.descriptionName)
        }
        try ensureIsolatedPtrAllowedInContext(effectiveSubjectType, contextDesc: "'match'", ctx: ctx)

        var matrix: [[LilaPattern]] = []
        var loweredArms: [LilaMatchArm] = []
        let beforeArms = ctx.movedVariables
        var joinedAfterArms: Set<VarKey>? = nil
        let beforeArmsUnexamined = ctx.strictness.unexaminedResults
        var joinedAfterArmsUnexamined: Set<VarKey>? = nil
        var seenCatchAllResultArm = false
        let beforeInitState = ctx.initState
        var joinedDefInit: Set<String>? = nil
        var joinedMaybeLet: Set<String> = beforeInitState?.maybeAssignedLetFields ?? []
        let beforeArmsInv = snapshotInvocationVarStates(in: ctx.env)
        var armInvSnapshots: [InvocationVarSnapshot] = []

        for arm in arms {
            var seenBindings = Set<String>()
            ctx.currentMatchVisibleModuleNames = arm.visibleModuleNames
            let (loweredPattern, bindings) = try checkPattern(
                arm.pattern,
                expectedType: effectiveSubjectType,
                isTopLevel: true,
                seenBindings: &seenBindings,
                ctx: &ctx
            )
            ctx.currentMatchVisibleModuleNames = []
            if isResultMatch && ctx.currentStrictness == .laborious {
                switch loweredPattern {
                case .variant(_, let vName, _) where vName == "Ok" || vName == "Err":
                    break
                default:
                    seenCatchAllResultArm = true
                }
            }

            if try !isPatternUseful(row: [loweredPattern], against: matrix, types: [effectiveSubjectType], ctx: &ctx) {
                throw LilaCompileError.unreachableMatchArm(pattern: patternDescription(arm.pattern))
            }
            if arm.guardExpr == nil {
                matrix.append([loweredPattern])
            }

            ctx.movedVariables = beforeArms
            ctx.strictness.unexaminedResults = beforeArmsUnexamined
            ctx.initState = beforeInitState
            restoreInvocationVarStates(beforeArmsInv, into: &ctx.env)
            ctx.env.pushScope()
            let armScopeIdx = ctx.env.scopes.count - 1
            let armPrep: (borrowedBindings: [String: LilaType], isReadOnlyBorrow: Bool)
            do {
                armPrep = try prepareMatchArmBindings(
                    bindings: bindings,
                    subjectExpr: subjectExpr,
                    subjectIso: subjectIso,
                    effectiveSubjectType: effectiveSubjectType,
                    hasGuard: arm.guardExpr != nil,
                    armScopeIdx: armScopeIdx,
                    ctx: &ctx
                )
            } catch {
                ctx.popScope()
                throw error
            }
            var loweredGuard: LilaExpr? = nil
            if let gExpr = arm.guardExpr {
                let preGuardMoved = ctx.movedVariables
                let (checkedG, gType) = try checkExpr(gExpr, expectedType: .bool, ctx: &ctx)
                guard gType == .bool else {
                    ctx.popScope()
                    throw LilaCompileError.typeMismatch(expected: "Bool", actual: gType.descriptionName)
                }
                if ctx.movedVariables != preGuardMoved {
                    ctx.popScope()
                    throw LilaCompileError.pointerError("cannot move variable via 'take' inside a 'match' guard"
                    )
                }
                loweredGuard = checkedG
            }
            let loweredBody = try checkStatementList(arm.body, ctx: &ctx)
            ctx.popScope()
            let afterArm = ctx.movedVariables.filter { $0.scopeDepth < ctx.env.scopes.count }
            let afterArmUnexamined = ctx.strictness.unexaminedResults.filter { $0.scopeDepth < ctx.env.scopes.count }
            if !branchAlwaysExits(loweredBody) {
                joinedAfterArms = joinedAfterArms?.union(afterArm) ?? afterArm
                joinedAfterArmsUnexamined = joinedAfterArmsUnexamined?.union(afterArmUnexamined) ?? afterArmUnexamined
                if let armInit = ctx.initState {
                    joinedDefInit = joinedDefInit?.intersection(armInit.definitelyInitialized) ?? armInit.definitelyInitialized
                    joinedMaybeLet.formUnion(armInit.maybeAssignedLetFields)
                }
                armInvSnapshots.append(snapshotInvocationVarStates(in: ctx.env))
            }

            loweredArms.append(LilaMatchArm(
                pattern: loweredPattern,
                guardExpr: loweredGuard,
                body: loweredBody,
                borrowedBindings: armPrep.borrowedBindings
            ))
        }
        if seenCatchAllResultArm {
            ctx.strictness.recordUnexaminedResult(
                reason: "match on 'Result' must explicitly match 'Ok' and 'Err' variants instead of a catch-all pattern",
                level: ctx.currentStrictness,
                suppress: ctx.isCheckingMonomorphizedCopy
            )
        }
        ctx.strictness.unexaminedResults = joinedAfterArmsUnexamined ?? beforeArmsUnexamined.filter { $0.scopeDepth < ctx.env.scopes.count }
        ctx.movedVariables = joinedAfterArms ?? beforeArms
        if !armInvSnapshots.isEmpty {
            mergeInvocationVarStates(armInvSnapshots, into: &ctx.env)
        } else {
            restoreInvocationVarStates(beforeArmsInv, into: &ctx.env)
        }
        if var st = beforeInitState {
            st.definitelyInitialized = joinedDefInit ?? st.definitelyInitialized
            st.maybeAssignedLetFields = joinedMaybeLet
            ctx.initState = st
        }

        if try isPatternUseful(row: [.wildcard], against: matrix, types: [effectiveSubjectType], ctx: &ctx) {
            let missing = try missingMatchPatterns(against: matrix, type: effectiveSubjectType, ctx: &ctx)
            throw LilaCompileError.nonExhaustiveMatch(union: effectiveSubjectType.descriptionName, missing: missing)
        }

        return .matchStmt(subject: loweredSubject, arms: loweredArms)
    }

    private static func checkMatchExpression(
        subjectExpr: LilaExpr,
        arms: [LilaMatchExprArm],
        expectedType: LilaType?,
        ctx: inout CheckContext
    ) throws -> (LilaExpr, LilaType, IsolationOrigin?) {
        let (loweredSubject, subjectType, subjectIso) = try checkExprFull(subjectExpr, expectedType: nil, ctx: &ctx)
        let effectiveSubjectType = (subjectType.pointerKind == .isolated ? subjectType.pointeeType ?? subjectType : subjectType)
        let isResultMatch = LilaStrictnessTracker.isResultType(effectiveSubjectType)
        if isResultMatch {
            ctx.strictness.consumeResultValueIfVariable(subjectExpr, env: ctx.env)
        }
        guard (try lookupCheckedUnionInfo(for: effectiveSubjectType, ctx: &ctx)) != nil else {
            throw LilaCompileError.invalidMatchTarget(effectiveSubjectType.descriptionName)
        }
        try ensureIsolatedPtrAllowedInContext(effectiveSubjectType, contextDesc: "'match'", ctx: ctx)

        var matrix: [[LilaPattern]] = []
        var loweredArms: [LilaMatchExprArm] = []
        var inferredResultType: LilaType? = nil
        let beforeArms = ctx.movedVariables
        var joinedAfterArms: Set<VarKey>? = nil
        let beforeArmsUnexamined = ctx.strictness.unexaminedResults
        var joinedAfterArmsUnexamined: Set<VarKey>? = nil
        var seenCatchAllResultArm = false
        let beforeInitState = ctx.initState
        var joinedDefInit: Set<String>? = nil
        var joinedMaybeLet: Set<String> = beforeInitState?.maybeAssignedLetFields ?? []
        let beforeArmsInv = snapshotInvocationVarStates(in: ctx.env)
        var armInvSnapshots: [InvocationVarSnapshot] = []

        for arm in arms {
            var seenBindings = Set<String>()
            ctx.currentMatchVisibleModuleNames = arm.visibleModuleNames
            let (loweredPattern, bindings) = try checkPattern(
                arm.pattern,
                expectedType: effectiveSubjectType,
                isTopLevel: true,
                seenBindings: &seenBindings,
                ctx: &ctx
            )
            ctx.currentMatchVisibleModuleNames = []
            if isResultMatch && ctx.currentStrictness == .laborious {
                switch loweredPattern {
                case .variant(_, let vName, _) where vName == "Ok" || vName == "Err":
                    break
                default:
                    seenCatchAllResultArm = true
                }
            }

            if try !isPatternUseful(row: [loweredPattern], against: matrix, types: [effectiveSubjectType], ctx: &ctx) {
                throw LilaCompileError.unreachableMatchArm(pattern: patternDescription(arm.pattern))
            }
            if arm.guardExpr == nil {
                matrix.append([loweredPattern])
            }

            ctx.movedVariables = beforeArms
            ctx.strictness.unexaminedResults = beforeArmsUnexamined
            ctx.initState = beforeInitState
            restoreInvocationVarStates(beforeArmsInv, into: &ctx.env)
            ctx.env.pushScope()
            let armScopeIdx = ctx.env.scopes.count - 1
            let armPrep: (borrowedBindings: [String: LilaType], isReadOnlyBorrow: Bool)
            do {
                armPrep = try prepareMatchArmBindings(
                    bindings: bindings,
                    subjectExpr: subjectExpr,
                    subjectIso: subjectIso,
                    effectiveSubjectType: effectiveSubjectType,
                    hasGuard: arm.guardExpr != nil,
                    armScopeIdx: armScopeIdx,
                    ctx: &ctx
                )
            } catch {
                ctx.popScope()
                throw error
            }
            var loweredGuard: LilaExpr? = nil
            if let gExpr = arm.guardExpr {
                let preGuardMoved = ctx.movedVariables
                let (checkedG, gType) = try checkExpr(gExpr, expectedType: .bool, ctx: &ctx)
                guard gType == .bool else {
                    throw LilaCompileError.typeMismatch(expected: "Bool", actual: gType.descriptionName)
                }
                if ctx.movedVariables != preGuardMoved {
                    throw LilaCompileError.pointerError("cannot move variable via 'take' inside a 'match' guard"
                    )
                }
                loweredGuard = checkedG
            }

            let loweredStmts = try checkStatementList(arm.statements, ctx: &ctx)
            let stmtsExit = branchAlwaysExits(loweredStmts)
            var loweredValExpr: LilaExpr? = nil
            var armDiverges = stmtsExit

            if let valExpr = arm.valueExpr {
                let armHint = expectedType ?? inferredResultType
                let (checkedVal, valType, valIso) = try checkExprFull(
                    valExpr,
                    expectedType: armHint?.pointeeType ?? armHint,
                    ctx: &ctx
                )
                let valDiverges = exprDefinitelyDiverges(checkedVal)
                if stmtsExit || valDiverges {
                    armDiverges = true
                    loweredValExpr = checkedVal
                } else {
                    if let origin = valIso {
                        throw LilaCompileError.isolationError(
                            "'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') cannot escape a 'match' expression"
                        )
                    }
                    if valType.pointerKind?.isLocal == true {
                        throw LilaCompileError.pointerError("local access '\(valType.descriptionName)' cannot escape a 'match' expression"
                        )
                    }
                    let targetT = expectedType ?? inferredResultType
                    let (finalVal, transferredType, _) = try checkAndLowerPointerValueTransfer(
                        rawValueExpr: valExpr,
                        loweredValue: checkedVal,
                        inferredType: valType,
                        targetType: targetT,
                        isMutableBinding: false,
                        contextDesc: "'match' expression",
                        ctx: &ctx
                    )
                    if let prev = inferredResultType {
                        guard isTypeAssignable(transferredType, to: prev) else {
                            throw LilaCompileError.typeMismatch(
                                expected: prev.descriptionName,
                                actual: transferredType.descriptionName
                            )
                        }
                    } else {
                        inferredResultType = transferredType
                    }
                    recordVariableEscape(valExpr, type: valType, context: "'match' expression", ctx: &ctx)
                    loweredValExpr = finalVal
                }
            } else if !stmtsExit {
                // Block arm without trailing expression and without exit evaluates to Void.
                if let exp = expectedType, exp != .void {
                    throw LilaCompileError.typeMismatch(expected: exp.descriptionName, actual: "Void")
                }
                if let prev = inferredResultType, prev != .void {
                    throw LilaCompileError.typeMismatch(expected: prev.descriptionName, actual: "Void")
                }
                if inferredResultType == nil {
                    inferredResultType = .void
                }
            }

            ctx.popScope()
            let afterArm = ctx.movedVariables.filter { $0.scopeDepth < ctx.env.scopes.count }
            let afterArmUnexamined = ctx.strictness.unexaminedResults.filter { $0.scopeDepth < ctx.env.scopes.count }
            if !armDiverges {
                joinedAfterArms = joinedAfterArms?.union(afterArm) ?? afterArm
                joinedAfterArmsUnexamined = joinedAfterArmsUnexamined?.union(afterArmUnexamined) ?? afterArmUnexamined
                if let armInit = ctx.initState {
                    joinedDefInit = joinedDefInit?.intersection(armInit.definitelyInitialized) ?? armInit.definitelyInitialized
                    joinedMaybeLet.formUnion(armInit.maybeAssignedLetFields)
                }
                armInvSnapshots.append(snapshotInvocationVarStates(in: ctx.env))
            }

            loweredArms.append(LilaMatchExprArm(
                pattern: loweredPattern,
                guardExpr: loweredGuard,
                statements: loweredStmts,
                valueExpr: loweredValExpr,
                borrowedBindings: armPrep.borrowedBindings
            ))
        }
        if seenCatchAllResultArm {
            ctx.strictness.recordUnexaminedResult(
                reason: "match on 'Result' must explicitly match 'Ok' and 'Err' variants instead of a catch-all pattern",
                level: ctx.currentStrictness,
                suppress: ctx.isCheckingMonomorphizedCopy
            )
        }
        ctx.strictness.unexaminedResults = joinedAfterArmsUnexamined ?? beforeArmsUnexamined.filter { $0.scopeDepth < ctx.env.scopes.count }
        ctx.movedVariables = joinedAfterArms ?? beforeArms
        if !armInvSnapshots.isEmpty {
            mergeInvocationVarStates(armInvSnapshots, into: &ctx.env)
        } else {
            restoreInvocationVarStates(beforeArmsInv, into: &ctx.env)
        }
        if var st = beforeInitState {
            st.definitelyInitialized = joinedDefInit ?? st.definitelyInitialized
            st.maybeAssignedLetFields = joinedMaybeLet
            ctx.initState = st
        }

        if try isPatternUseful(row: [.wildcard], against: matrix, types: [effectiveSubjectType], ctx: &ctx) {
            let missing = try missingMatchPatterns(against: matrix, type: effectiveSubjectType, ctx: &ctx)
            throw LilaCompileError.nonExhaustiveMatch(union: effectiveSubjectType.descriptionName, missing: missing)
        }

        let finalType = inferredResultType ?? expectedType ?? .void
        return (.matchExpr(subject: loweredSubject, arms: loweredArms), finalType, nil)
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

        case .intLiteral(let v):
            if isTopLevel {
                let info = try lookupCheckedUnionInfo(for: expectedType, ctx: &ctx)
                throw LilaCompileError.invalidMatchVariant(union: info?.baseName ?? expectedType.descriptionName, variant: String(v))
            }
            guard expectedType.isInteger else {
                throw LilaCompileError.typeMismatch(expected: expectedType.descriptionName, actual: "Int")
            }
            guard integerConstant(v, fitsIn: expectedType) else {
                throw LilaCompileError.integerLiteralOutOfRange(literal: String(v), type: expectedType.descriptionName)
            }
            return (.intLiteral(v), [])

        case .boolLiteral(let b):
            if isTopLevel {
                let info = try lookupCheckedUnionInfo(for: expectedType, ctx: &ctx)
                throw LilaCompileError.invalidMatchVariant(union: info?.baseName ?? expectedType.descriptionName, variant: b ? "true" : "false")
            }
            guard expectedType == .bool else {
                throw LilaCompileError.typeMismatch(expected: expectedType.descriptionName, actual: "Bool")
            }
            return (.boolLiteral(b), [])

        case .stringLiteral(let s):
            if isTopLevel {
                let info = try lookupCheckedUnionInfo(for: expectedType, ctx: &ctx)
                throw LilaCompileError.invalidMatchVariant(union: info?.baseName ?? expectedType.descriptionName, variant: "\"\(s)\"")
            }
            guard expectedType == .string else {
                throw LilaCompileError.typeMismatch(expected: expectedType.descriptionName, actual: "String")
            }
            return (.stringLiteral(s), [])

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
            if info.baseName == "Result" && vName == "Ok" && variant.fields.isEmpty && subpatterns.count == 1,
               case .wildcard = subpatterns[0] {
                return (.variant(typeName: info.runtimeName, name: "Ok", subpatterns: []), [])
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
        case .variant, .intLiteral, .boolLiteral, .stringLiteral:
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

        if t0 == .bool {
            if case .boolLiteral(let b) = p0 {
                let specMatrix = specializeMatrixForLiteral(matrix) { pat in
                    if case .boolLiteral(let mb) = pat { return mb == b }
                    return false
                }
                return try isPatternUseful(row: pRest, against: specMatrix, types: tRest, ctx: &ctx)
            }
            var hasTrue = false
            var hasFalse = false
            for mRow in matrix {
                if case .boolLiteral(let b) = mRow[0] {
                    if b { hasTrue = true } else { hasFalse = true }
                }
            }
            if hasTrue && hasFalse {
                for b in [true, false] {
                    let specMatrix = specializeMatrixForLiteral(matrix) { pat in
                        if case .boolLiteral(let mb) = pat { return mb == b }
                        return false
                    }
                    if try isPatternUseful(row: pRest, against: specMatrix, types: tRest, ctx: &ctx) {
                        return true
                    }
                }
                return false
            }
            let defaultMatrix = matrix.compactMap { mRow -> [LilaPattern]? in
                isIrrefutable(mRow[0]) ? Array(mRow.dropFirst()) : nil
            }
            return try isPatternUseful(row: pRest, against: defaultMatrix, types: tRest, ctx: &ctx)
        }

        if case .intLiteral(let n) = p0 {
            let specMatrix = specializeMatrixForLiteral(matrix) { pat in
                if case .intLiteral(let mn) = pat { return mn == n }
                return false
            }
            return try isPatternUseful(row: pRest, against: specMatrix, types: tRest, ctx: &ctx)
        }

        if case .stringLiteral(let s) = p0 {
            let specMatrix = specializeMatrixForLiteral(matrix) { pat in
                if case .stringLiteral(let ms) = pat { return ms == s }
                return false
            }
            return try isPatternUseful(row: pRest, against: specMatrix, types: tRest, ctx: &ctx)
        }

        // Non-union / infinite-domain column with wildcard/binding
        let defaultMatrix = matrix.compactMap { mRow -> [LilaPattern]? in
            isIrrefutable(mRow[0]) ? Array(mRow.dropFirst()) : nil
        }
        return try isPatternUseful(row: pRest, against: defaultMatrix, types: tRest, ctx: &ctx)
    }

    private static func specializeMatrixForLiteral(
        _ matrix: [[LilaPattern]],
        matches: (LilaPattern) -> Bool
    ) -> [[LilaPattern]] {
        matrix.compactMap { mRow -> [LilaPattern]? in
            let rest = Array(mRow.dropFirst())
            if matches(mRow[0]) || isIrrefutable(mRow[0]) {
                return rest
            }
            return nil
        }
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
            case .intLiteral, .boolLiteral, .stringLiteral:
                return nil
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
        case .invocation, .threadHandle:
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
        case .invocation(let returnType, _, _), .threadHandle(let returnType):
            return containsSelfType(returnType)
        default:
            return false
        }
    }

    static func resolveSelfTypeIfValid(_ type: LilaType, ctx: CheckContext) throws -> LilaType {
        guard containsSelfType(type) else { return type }
        guard let selfType = ctx.currentSelfType else {
            throw LilaCompileError.selfTypeOutsideTypeContext
        }
        return substituteTypeRaw(type, map: [:], selfType: selfType)
    }

    private static func patternDescription(_ pattern: LilaPattern) -> String {
        switch pattern {
        case .wildcard:
            return "_"
        case .identifier(let n), .binding(let n):
            return n
        case .intLiteral(let v):
            return String(v)
        case .boolLiteral(let b):
            return b ? "true" : "false"
        case .stringLiteral(let s):
            return "\"\(s)\""
        case .variant(let typeName, let name, let subs):
            let prefix = typeName.map { "\($0)." } ?? ""
            if subs.isEmpty {
                return "\(prefix)\(name)"
            }
            return "\(prefix)\(name)(\(subs.map(patternDescription).joined(separator: ", ")))"
        }
    }

    // MARK: Synchronized Object Validation & Deadlock Analysis

    private static func typeMentionsAny(
        _ type: LilaType,
        names: Set<String>,
        visited: inout Set<LilaType>
    ) -> String? {
        switch type {
        case .custom(let n):
            return names.contains(n) ? n : nil
        case .generic(let base, let args):
            if names.contains(base) { return base }
            guard visited.insert(type).inserted else { return nil }
            for a in args {
                if let hit = typeMentionsAny(a, names: names, visited: &visited) { return hit }
            }
            return nil
        case .pointer(_, let inner), .buffer(let inner), .localComposite(let inner):
            return typeMentionsAny(inner, names: names, visited: &visited)
        case .function(let params, let ret, _, _):
            for p in params {
                if let hit = typeMentionsAny(p, names: names, visited: &visited) { return hit }
            }
            return typeMentionsAny(ret, names: names, visited: &visited)
        case .invocation(let ret, _, _), .threadHandle(let ret):
            return typeMentionsAny(ret, names: names, visited: &visited)
        case .associated(let base, _):
            return typeMentionsAny(base, names: names, visited: &visited)
        default:
            return nil
        }
    }

    static func containsSynchronizedObject(_ type: LilaType, env: LilaTypeEnv) -> Bool {
        var visited = Set<LilaType>()
        return containsSynchronizedObject(type, env: env, visited: &visited)
    }

    private static func containsSynchronizedObject(
        _ type: LilaType,
        env: LilaTypeEnv,
        visited: inout Set<LilaType>
    ) -> Bool {
        switch type {
        case .custom(let name):
            if visited.contains(type) { return false }
            visited.insert(type)
            if let aliasT = env.lookupTypeAlias(name) {
                return containsSynchronizedObject(aliasT, env: env, visited: &visited)
            }
            if let nt = env.lookupNewtype(name) {
                return containsSynchronizedObject(nt.baseRuntimeType, env: env, visited: &visited)
            }
            if let obj = env.instantiatedObjects[name] ?? env.lookupObject(name) {
                if obj.isSynchronized { return true }
                return obj.fields.contains { containsSynchronizedObject($0.type, env: env, visited: &visited) }
            }
            if let st = env.instantiatedStructs[name] ?? env.lookupStruct(name) {
                return st.fields.contains { containsSynchronizedObject($0.type, env: env, visited: &visited) }
            }
            if let u = env.instantiatedUnions[name] ?? env.lookupUnion(name) {
                return u.variants.contains { v in
                    v.fields.contains { containsSynchronizedObject($0.type, env: env, visited: &visited) }
                }
            }
            return false
        case .generic(let baseName, let args):
            if visited.contains(type) { return false }
            visited.insert(type)
            if (baseName == LilaStdlibNames.array || baseName == LilaStdlibNames.fixedArray), let elem = args.first {
                if containsSynchronizedObject(elem, env: env, visited: &visited) {
                    return true
                }
            }
            if let obj = env.lookupObject(baseName) {
                if obj.isSynchronized { return true }
                let subMap = Dictionary(zip(obj.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                return obj.fields.contains { f in
                    containsSynchronizedObject(substituteTypeRaw(f.type, map: subMap, selfType: type), env: env, visited: &visited)
                }
            }
            if let st = env.lookupStruct(baseName) {
                let subMap = Dictionary(zip(st.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                return st.fields.contains { f in
                    containsSynchronizedObject(substituteTypeRaw(f.type, map: subMap, selfType: type), env: env, visited: &visited)
                }
            }
            if let u = env.lookupUnion(baseName) {
                let subMap = Dictionary(zip(u.typeParams.map(\.name), args), uniquingKeysWith: { first, _ in first })
                return u.variants.contains { v in
                    v.fields.contains { f in
                        containsSynchronizedObject(substituteTypeRaw(f.type, map: subMap, selfType: type), env: env, visited: &visited)
                    }
                }
            }
            return false
        case .buffer(let elem):
            return containsSynchronizedObject(elem, env: env, visited: &visited)
        case .pointer(let kind, let pointee):
            if case .sync = kind { return true }
            return containsSynchronizedObject(pointee, env: env, visited: &visited)
        case .invocation(let ret, _, _), .threadHandle(let ret):
            return containsSynchronizedObject(ret, env: env, visited: &visited)
        default:
            return false
        }
    }

    private static func ensureIsolatedPtrAllowedInContext(
        _ type: LilaType,
        contextDesc: String,
        ctx: CheckContext
    ) throws {
        guard ctx.currentIsolatedObjectName == nil && !ctx.isCheckingConfinedGenericContainer && ctx.activeTypeParams.isEmpty else {
            return
        }
        if let hit = containsIsolatedPtr(type, ctx: ctx) {
            throw LilaCompileError.isolationError(
                "'\(type.descriptionName)' (containing '\(hit)') is confined to an 'isolated object' and cannot be used in \(contextDesc)"
            )
        }
    }

    private static func forbidIsolatedPtrEverywhere(
        _ type: LilaType,
        contextDesc: String,
        ctx: CheckContext
    ) throws {
        if let hit = containsIsolatedPtr(type, ctx: ctx) {
            throw LilaCompileError.isolationError(
                "'\(type.descriptionName)' (containing '\(hit)') is confined to an 'isolated object' and cannot cross \(contextDesc)"
            )
        }
    }

    private static func validateSynchronizedObjectFields(
        objectName: String,
        fields: [LilaObjectField],
        ctx: CheckContext
    ) throws {
        for field in fields {
            if containsIsolatedObject(field.type, env: ctx.env) {
                throw LilaCompileError.synchronizedObjectError(
                    "field '\(objectName).\(field.name)' of type '\(field.type.descriptionName)' cannot contain an 'isolated object' inside a 'synchronized object' in v1"
                )
            }
            if let hit = containsIsolatedPtr(field.type, ctx: ctx) {
                throw LilaCompileError.synchronizedObjectError(
                    "field '\(objectName).\(field.name)' cannot contain '\(hit)' inside a 'synchronized object'"
                )
            }
            if let syncHit = containsSyncPtr(field.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                throw LilaCompileError.synchronizedObjectError(
                    "field '\(objectName).\(field.name)' of type '\(field.type.descriptionName)' cannot contain '\(syncHit)' inside a 'synchronized object'"
                )
            }
            if !satisfiesNoDeinit(field.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                throw LilaCompileError.synchronizedObjectError(
                    "field '\(objectName).\(field.name)' of type '\(field.type.descriptionName)' is not allowed in a synchronized object: type must satisfy 'NoDeinit'"
                )
            }
            if field.visibility == .private || field.visibility == .public {
                if !isFrozenType(field.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    let visStr = (field.visibility == .public) ? "public let" : "private let"
                    throw LilaCompileError.synchronizedObjectError(
                        "\(visStr) field '\(objectName).\(field.name)' of type '\(field.type.descriptionName)' must satisfy 'Frozen' (deeply immutable and thread-transferable)"
                    )
                }
            }
        }
    }

    private static func verifySynchronizedDeadlockFreedom(env: LilaTypeEnv) throws {
        let tracker = env.syncCallGraph
        for rootKey in tracker.syncContextNodes.sorted() {
            var visited = Set<String>([rootKey])
            var queue: [[String]] = [[rootKey]]
            var head = 0
            while head < queue.count {
                let path = queue[head]
                head += 1
                let current = path[path.count - 1]
                if let reason = tracker.directViolations[current] {
                    let rootName = tracker.displayNames[rootKey] ?? rootKey
                    if path.count == 1 {
                        throw LilaCompileError.synchronizedObjectError(
                            "synchronized context '\(rootName)' \(reason)"
                        )
                    } else {
                        let chain = path.map { tracker.displayNames[$0] ?? $0 }.joined(separator: " -> ")
                        throw LilaCompileError.synchronizedObjectError(
                            "synchronized context '\(rootName)' transitively \(reason) via \(chain)"
                        )
                    }
                }
                let neighbors = tracker.edges[current]?.sorted() ?? []
                for next in neighbors where visited.insert(next).inserted {
                    queue.append(path + [next])
                }
            }
        }
    }

    // MARK: Closures & Statement-Level `where`

    private static func isClosureArgExpr(_ expr: LilaExpr, ctx: CheckContext) -> (isClosure: Bool, hasOmittedParamType: Bool) {
        if case .closureExpr(_, _, let params, _, _, _) = expr {
            return (true, params.contains { $0.type == .inferred })
        }
        if case .variable(let vn) = expr, let pending = ctx.pendingStatementWhereDecls[vn] {
            switch pending.decl {
            case .closureDecl(_, _, _, let params, _, _, _, _):
                return (true, params.contains { $0.type == .inferred })
            case .funcDecl(_, _, _, _, _, let params, _, _, _):
                return (true, params.contains { $0.type == .inferred })
            default:
                return (true, false)
            }
        }
        return (false, false)
    }

    private static func closureShouldDeferForParams(
        pattern: LilaType,
        argExpr: LilaExpr,
        paramNames: Set<String>,
        ctx: CheckContext
    ) -> Bool {
        let (isClos, hasOmitted) = isClosureArgExpr(argExpr, ctx: ctx)
        guard isClos && hasOmitted else { return false }
        let fnSig = pattern.pointeeType ?? pattern
        guard case .function(let pTypes, _, _, _) = fnSig else { return false }
        return pTypes.contains { containsAnyTypeParam($0, paramNames) }
    }

    private static func closureExpectedHint(
        from pattern: LilaType,
        paramNames: Set<String>,
        ctx: CheckContext
    ) -> LilaType? {
        let base = pattern.pointeeType ?? pattern
        if case .function(let pTypes, let rType, let effects, let isPure) = base {
            guard !pTypes.contains(where: { containsAnyTypeParam($0, paramNames) }) else {
                return nil
            }
            let hintRet: LilaType = containsAnyTypeParam(rType, paramNames) ? .inferred : rType
            return .function(params: pTypes, returnType: hintRet, effects: effects, isPure: isPure)
        }
        guard !containsAnyTypeParam(pattern, paramNames) && (isConcreteType(pattern, ctx: ctx) || isAbstractType(pattern, ctx: ctx)) else {
            return nil
        }
        return pattern.pointeeType ?? pattern
    }

    private static func extractCapturePathSegments(_ expr: LilaExpr) -> [String]? {
        switch expr {
        case .selfRef:
            return ["self"]
        case .variable(let name):
            return [name]
        case .memberAccess(let target, let member):
            guard let prefix = extractCapturePathSegments(target) else { return nil }
            return prefix + [member]
        default:
            return nil
        }
    }

    private static func isPathInCapturedPaths(_ segs: [String], ctx: CheckContext) -> Bool {
        guard !ctx.closureCapturedPaths.isEmpty else { return false }
        for len in stride(from: segs.count, through: 1, by: -1) {
            if ctx.closureCapturedPaths[Array(segs.prefix(len))] != nil {
                return true
            }
        }
        return false
    }

    private static func resolveCapturedPathExpr(
        _ segs: [String],
        ctx: CheckContext
    ) -> (synName: String, type: LilaType, remaining: [String])? {
        for len in stride(from: segs.count, through: 1, by: -1) {
            let prefix = Array(segs.prefix(len))
            if let synName = ctx.closureCapturedPaths[prefix],
               let binding = ctx.env.lookupVariable(synName) {
                return (synName, binding.type, Array(segs.dropFirst(len)))
            }
        }
        return nil
    }

    private static func checkCapturePathExpr(
        _ segs: [String],
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        if segs.count >= 2 && segs[0] == "self",
           let selfType = ctx.currentSelfType,
           let objDef = try? lookupCheckedObject(for: selfType, ctx: &ctx),
           let fieldDef = objDef.fields.first(where: { $0.name == segs[1] }),
           fieldDef.visibility == .isolated {
            throw LilaCompileError.isolationError(
                "closures in v1 cannot capture isolated field 'self.\(fieldDef.name)' of '\(objDef.name)'"
            )
        }
        var cur: LilaExpr = segs[0] == "self" ? .selfRef : .variable(segs[0])
        for i in 1..<segs.count {
            cur = .memberAccess(target: cur, member: segs[i])
        }
        return try checkExprFull(cur, expectedType: nil, ctx: &ctx)
    }

    private static func validateCopyableOrSharedCapture(
        type capType: LilaType,
        isolation: IsolationOrigin?,
        pathDesc: String,
        isLocalArg: Bool,
        ctx: CheckContext
    ) throws -> (capturesLocalPtr: Bool, capturesSinglePtr: Bool) {
        try forbidComptimeOnlyTypeAtRuntime(capType, contextDesc: "closure capture '\(pathDesc)'", allowComptimeOnly: ctx.isInComptimeContext)
        if let syncHit = containsSyncPtr(capType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
            throw LilaCompileError.closureError(
                "closures in v1 cannot capture '\(syncHit)' ('\(pathDesc)')"
            )
        }
        if containsSynchronizedObject(capType, env: ctx.env) {
            throw LilaCompileError.closureError(
                "closures in v1 cannot capture 'synchronized object' value '\(pathDesc)'"
            )
        }
        if containsIsolatedObject(capType, env: ctx.env) {
            throw LilaCompileError.closureError(
                "closures in v1 cannot capture 'isolated object' value '\(pathDesc)'"
            )
        }
        try forbidIsolatedPtrEverywhere(capType, contextDesc: "closure capture '\(pathDesc)'", ctx: ctx)
        if !satisfiesNoDeinit(capType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) && typeHasDeinit(capType, ctx: ctx) {
            throw LilaCompileError.closureError(
                "closures in v1 cannot capture value '\(pathDesc)' of a type with 'deinit'"
            )
        }
        if let origin = isolation {
            throw LilaCompileError.isolationError(
                "closures in v1 cannot capture isolated variable '\(pathDesc)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)')"
            )
        }
        if case .pointer(let pKind, _) = capType {
            if pKind.isLocal {
                if pKind.isMutable {
                    throw LilaCompileError.closureError(
                        "closures in v1 cannot capture 'mut' borrow ('\(pathDesc)')"
                    )
                }
                if !isLocalArg {
                    throw LilaCompileError.pointerError("closure capturing '\(pathDesc)' ('\(pKind.modifierDescription)') is strictly local and cannot escape"
                    )
                }
                return (capturesLocalPtr: true, capturesSinglePtr: false)
            }
            if case .multiple(let isMut) = pKind {
                if isMut {
                    throw LilaCompileError.closureError(
                        "closures in v1 cannot capture 'multiple mut ptr' ('\(pathDesc)')"
                    )
                }
                return (capturesLocalPtr: false, capturesSinglePtr: false)
            }
            if case .single = pKind {
                throw LilaCompileError.pointerError("cannot capture 'single' pointer '\(pathDesc)' without 'take'"
                )
            }
        }
        if containsLocalType(capType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
            if containsLocalMutPtr(capType, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                throw LilaCompileError.closureError(
                    "closures in v1 cannot capture mutable local view '\(pathDesc)'"
                )
            }
            if !isLocalArg {
                throw LilaCompileError.pointerError("closure capturing local view '\(pathDesc)' ('\(capType.descriptionName)') is strictly local and cannot escape"
                )
            }
            return (capturesLocalPtr: true, capturesSinglePtr: false)
        }
        if isNonCopyable(capType, ctx: ctx) {
            throw LilaCompileError.pointerError("cannot capture non-copyable value '\(pathDesc)' of type '\(capType.descriptionName)'; wrap in 'single (const | mut) ptr' and capture via 'take'"
            )
        }
        return (capturesLocalPtr: false, capturesSinglePtr: false)
    }

    private static func checkClosureExpr(
        annotations: LilaAnnotations,
        captures: [LilaCaptureSpec],
        params: [LilaParam],
        returnType: LilaType?,
        isSingleExprBody: Bool,
        body: [LilaStmt],
        whereDecls: [LilaStmt],
        isLocalArg: Bool,
        expectedType: LilaType?,
        nameHint: String?,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType) {
        if let badAnnotation = annotations.rawNames.first(where: { $0 != "pure" && $0 != "sideEffects" }) {
            throw LilaCompileError.closureError(
                "unsupported annotation '@\(badAnnotation)' on closure; v1 supports only '@pure' and '@sideEffects(none)'"
            )
        }
        if let se = annotations.sideEffects, se != .none {
            throw LilaCompileError.closureError(
                "closures in v1 only support '@pure' or '@sideEffects(none)'"
            )
        }
        if annotations.isPure, let se = annotations.sideEffects, se != .none {
            throw LilaCompileError.closureError(
                "closures in v1 only support '@pure' or '@sideEffects(none)'"
            )
        }

        let hasExplicitPure = annotations.isPure
        let hasExplicitSideEffectsNone = (!annotations.isPure && annotations.sideEffects == LilaEffectSet.none)
        if !isLocalArg && !hasExplicitPure && !hasExplicitSideEffectsNone {
            throw LilaCompileError.closureError(
                "standalone closure must declare '@pure' or '@sideEffects(none)'"
            )
        }

        let expFn: (params: [LilaType], ret: LilaType, effects: LilaEffectSet, isPure: Bool)? = {
            guard let exp = expectedType else { return nil }
            let base = exp.pointeeType ?? exp
            if case .function(let p, let r, let e, let pure) = base {
                return (p, r, e, pure)
            }
            return nil
        }()

        // Resolve parameter types
        var resolvedParams: [LilaParam] = []
        resolvedParams.reserveCapacity(params.count)
        for (i, param) in params.enumerated() {
            let pType: LilaType
            if param.type == .inferred {
                if !isLocalArg {
                    throw LilaCompileError.closureError(
                        "standalone closure parameter '\(param.name)' must have an explicit type"
                    )
                }
                guard let exp = expFn else {
                    throw LilaCompileError.closureError(
                        "cannot infer type for closure parameter '\(param.name)'"
                    )
                }
                guard i < exp.params.count else {
                    throw LilaCompileError.argumentCountMismatch(expected: exp.params.count, actual: params.count)
                }
                let candidate = exp.params[i]
                if candidate == .inferred {
                    throw LilaCompileError.closureError(
                        "cannot infer type for closure parameter '\(param.name)'"
                    )
                }
                pType = candidate
            } else {
                let r = try ctx.env.resolveType(param.type, activeTypeParams: ctx.activeTypeParams, allowInternalBuffer: ctx.isInsideStdlib)
                let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
                let assocResolved = try resolveAssociatedType(selfResolved, ctx: ctx)
                pType = try substituteType(assocResolved, map: [:], selfType: ctx.currentSelfType, ctx: ctx)
            }
            if pType == .void || ctx.env.eraseToRuntimeType(pType) == .void {
                throw LilaCompileError.voidVariable(param.name)
            }
            try forbidComptimeOnlyTypeAtRuntime(pType, contextDesc: "closure parameter '\(param.name)'", allowComptimeOnly: ctx.isInComptimeContext)
            try validatePointerType(pType, position: .param(callable: nameHint ?? "closure", name: param.name), isTake: param.isTake, isMutable: param.isMutable, ctx: ctx)
            try forbidIsolatedPtrEverywhere(pType, contextDesc: "closure parameter '\(param.name)'", ctx: ctx)
            try ensureTypeReady(pType, ctx: &ctx)
            resolvedParams.append(LilaParam(name: param.name, type: pType, isTake: param.isTake, isComptime: param.isComptime, isMutable: param.isMutable))
        }

        // Resolve explicit or expected return type (nil = infer from body when local)
        let resolvedExplicitReturnType: LilaType?
        if let rawRet = returnType {
            let r = try ctx.env.resolveType(rawRet, activeTypeParams: ctx.activeTypeParams, allowInternalBuffer: ctx.isInsideStdlib)
            let selfResolved = try resolveSelfTypeIfValid(r, ctx: ctx)
            let assocResolved = try resolveAssociatedType(selfResolved, ctx: ctx)
            let subRet = try substituteType(assocResolved, map: [:], selfType: ctx.currentSelfType, ctx: ctx)
            try forbidComptimeOnlyTypeAtRuntime(subRet, contextDesc: "closure return type", allowComptimeOnly: ctx.isInComptimeContext)
            if subRet != .void {
                try validatePointerType(subRet, position: .returnType(callable: nameHint ?? "closure"), isTake: false, ctx: ctx)
                try forbidIsolatedPtrEverywhere(subRet, contextDesc: "closure return type", ctx: ctx)
                try ensureTypeReady(subRet, ctx: &ctx)
            }
            resolvedExplicitReturnType = subRet
        } else if !isLocalArg {
            if isSingleExprBody {
                throw LilaCompileError.closureError(
                    "standalone single-expression closure must declare an explicit return type '-> ReturnType'"
                )
            }
            resolvedExplicitReturnType = .void
        } else if let expR = expFn?.ret, expR != .inferred {
            resolvedExplicitReturnType = expR
        } else {
            resolvedExplicitReturnType = nil
        }

        // Evaluate and validate captures in caller scope BEFORE entering closure scope
        var loweredCaptures: [LilaLoweredCapture] = []
        var capturedBindings: [(name: String, type: LilaType)] = []
        var capturedPathMap: [[String]: String] = [:]
        var capturedVarNames: Set<String> = []
        var introducedNames: Set<String> = []
        var capturedPathKeys: Set<[String]> = []
        var capturesSinglePtr = false
        var capturesLocalPtr = false
        var capCounter = 0

        let paramNameSet = Set(resolvedParams.map(\.name))

        for cap in captures {
            switch cap {
            case .moveVar(let varName):
                guard introducedNames.insert(varName).inserted else {
                    throw LilaCompileError.closureError("duplicate capture '\(varName)' in closure capture list")
                }
                if paramNameSet.contains(varName) {
                    throw LilaCompileError.closureError("closure capture '\(varName)' conflicts with parameter name '\(varName)'")
                }
                guard let (binding, depth) = ctx.env.lookupVariableWithDepth(varName) else {
                    throw LilaCompileError.undefinedVariable(varName)
                }
                try checkWhereCaptureAllowed(name: varName, depth: depth, ctx: ctx)
                if ctx.closureCapturedVarNames.contains(varName) {
                    throw LilaCompileError.closureError(
                        "'\(varName)' is captured by the closure and cannot be given away inside it, because the closure may be called more than once"
                    )
                }
                if ctx.isInStructDeinit, depth == ctx.structDeinitFieldScopeDepth, ctx.structDeinitFields.contains(varName) {
                    throw LilaCompileError.pointerError("'take' can only be applied to a whole variable of 'single' pointer type"
                    )
                }
                let varKey = VarKey(scopeDepth: depth, name: varName)
                if ctx.movedVariables.contains(varKey) || ctx.pendingWhereMovedVars.contains(varName) {
                    throw LilaCompileError.pointerError("use of moved variable '\(varName)' after 'take'"
                    )
                }
                let takePath = binding.localOrigin ?? AccessPath(rootScopeDepth: depth, rootName: varName, fields: [])
                if ctx.iteratedPaths.contains(where: { $0.overlaps(takePath) }) {
                    throw LilaCompileError.pointerError("cannot transfer '\(varName)' via 'take' while iterating over it in 'for..in'"
                    )
                }
                try checkVariableAccessEffects(name: varName, depth: depth, binding: binding, isWrite: false, ctx: ctx)
                try checkBorrowLocks(
                    accessing: AccessPath(rootScopeDepth: depth, rootName: varName, fields: []),
                    isWrite: true,
                    ctx: ctx
                )
                if let isoOrigin = ctx.isolatedVariables[varKey] ?? binding.isolationOrigin {
                    throw LilaCompileError.isolationError(
                        "closures in v1 cannot capture isolated variable '\(varName)' (from 'isolated' field '\(isoOrigin.fieldName)' of '\(isoOrigin.objectName)')"
                    )
                }
                if containsSynchronizedObject(binding.type, env: ctx.env) {
                    throw LilaCompileError.closureError(
                        "closures in v1 cannot capture 'synchronized object' value '\(varName)'"
                    )
                }
                if containsIsolatedObject(binding.type, env: ctx.env) {
                    throw LilaCompileError.closureError(
                        "closures in v1 cannot capture 'isolated object' value '\(varName)'"
                    )
                }
                try forbidIsolatedPtrEverywhere(binding.type, contextDesc: "closure capture '\(varName)'", ctx: ctx)
                if let syncHit = containsSyncPtr(binding.type, env: ctx.env, activeTypeParams: ctx.activeTypeParams) {
                    throw LilaCompileError.closureError(
                        "closures in v1 cannot capture '\(syncHit)' ('\(varName)')"
                    )
                }
                if isOptionalSinglePtr(binding.type) != nil {
                    let (optTakeExpr, optType) = try checkOptionalTake(targetExpr: .variable(varName), expectedType: nil, ctx: &ctx)
                    ctx.strictness.markVariableRead(scopeDepth: depth, name: varName)
                    capturesSinglePtr = true
                    let erasedType = ctx.env.eraseToRuntimeType(optType)
                    loweredCaptures.append(LilaLoweredCapture(
                        name: varName,
                        type: erasedType,
                        initExpr: optTakeExpr,
                        isOwnedMove: true
                    ))
                    capturedBindings.append((name: varName, type: optType))
                    capturedVarNames.insert(varName)
                } else {
                    if typeHasDeinit(binding.type, ctx: ctx) {
                        throw LilaCompileError.closureError(
                            "closures in v1 cannot capture value '\(varName)' of a type with 'deinit'"
                        )
                    }
                    guard case .pointer(let ptrKind, _) = binding.type else {
                        throw LilaCompileError.pointerError("'take' can only be applied to a whole variable of 'single (const | mut) ptr' type or an 'Optional<single (const | mut) ptr>' place, found '\(binding.type.descriptionName)'"
                        )
                    }
                    if ptrKind.isLocal {
                        throw LilaCompileError.pointerError("local access '\(varName)' cannot escape via 'take'"
                        )
                    }
                    guard case .single = ptrKind else {
                        throw LilaCompileError.pointerError("'take' requires a 'single (const | mut) ptr' variable, found '\(binding.type.descriptionName)'"
                        )
                    }
                    ctx.movedVariables.insert(varKey)
                    ctx.strictness.markVariableRead(scopeDepth: depth, name: varName)
                    capturesSinglePtr = true
                    let erasedType = ctx.env.eraseToRuntimeType(binding.type)
                    loweredCaptures.append(LilaLoweredCapture(
                        name: varName,
                        type: erasedType,
                        initExpr: .take(.variable(varName)),
                        isOwnedMove: true
                    ))
                    capturedBindings.append((name: varName, type: binding.type))
                    capturedVarNames.insert(varName)
                }

            case .aliasPath(let alias, let segs):
                guard introducedNames.insert(alias).inserted else {
                    throw LilaCompileError.closureError("duplicate capture name or alias '\(alias)' in closure capture list")
                }
                if paramNameSet.contains(alias) {
                    throw LilaCompileError.closureError("closure capture alias '\(alias)' conflicts with parameter name '\(alias)'")
                }
                let pathDesc = segs.joined(separator: ".")
                let (loweredInit, capType, capIso) = try checkCapturePathExpr(segs, ctx: &ctx)
                let (isLocalCap, isSingleCap) = try validateCopyableOrSharedCapture(
                    type: capType,
                    isolation: capIso,
                    pathDesc: pathDesc,
                    isLocalArg: isLocalArg,
                    ctx: ctx
                )
                capturesLocalPtr = capturesLocalPtr || isLocalCap
                capturesSinglePtr = capturesSinglePtr || isSingleCap
                let erasedType = ctx.env.eraseToRuntimeType(capType)
                loweredCaptures.append(LilaLoweredCapture(
                    name: alias,
                    type: erasedType,
                    initExpr: loweredInit,
                    isOwnedMove: false
                ))
                capturedBindings.append((name: alias, type: capType))
                capturedVarNames.insert(alias)

            case .copyPath(let segs):
                let pathDesc = segs.joined(separator: ".")
                guard capturedPathKeys.insert(segs).inserted else {
                    throw LilaCompileError.closureError("duplicate capture '\(pathDesc)' in closure capture list")
                }
                if segs.count == 1 && segs[0] != "self" {
                    let varName = segs[0]
                    guard introducedNames.insert(varName).inserted else {
                        throw LilaCompileError.closureError("duplicate capture '\(varName)' in closure capture list")
                    }
                    if paramNameSet.contains(varName) {
                        throw LilaCompileError.closureError("closure capture '\(varName)' conflicts with parameter name '\(varName)'")
                    }
                    if let (binding, depth) = ctx.env.lookupVariableWithDepth(varName) {
                        try checkWhereCaptureAllowed(name: varName, depth: depth, ctx: ctx)
                        let varKey = VarKey(scopeDepth: depth, name: varName)
                        if ctx.movedVariables.contains(varKey) || ctx.pendingWhereMovedVars.contains(varName) {
                            throw LilaCompileError.pointerError("use of moved variable '\(varName)' after 'take'"
                            )
                        }
                        try checkVariableAccessEffects(name: varName, depth: depth, binding: binding, isWrite: false, ctx: ctx)
                        try checkBorrowLocks(
                            accessing: AccessPath(rootScopeDepth: depth, rootName: varName, fields: []),
                            isWrite: false,
                            ctx: ctx
                        )
                    }
                    let (loweredInit, capType, capIso) = try checkCapturePathExpr(segs, ctx: &ctx)
                    let (isLocalCap, isSingleCap) = try validateCopyableOrSharedCapture(
                        type: capType,
                        isolation: capIso,
                        pathDesc: pathDesc,
                        isLocalArg: isLocalArg,
                        ctx: ctx
                    )
                    capturesLocalPtr = capturesLocalPtr || isLocalCap
                    capturesSinglePtr = capturesSinglePtr || isSingleCap
                    let erasedType = ctx.env.eraseToRuntimeType(capType)
                    loweredCaptures.append(LilaLoweredCapture(
                        name: varName,
                        type: erasedType,
                        initExpr: loweredInit,
                        isOwnedMove: false
                    ))
                    capturedBindings.append((name: varName, type: capType))
                    capturedVarNames.insert(varName)
                } else {
                    let (loweredInit, capType, capIso) = try checkCapturePathExpr(segs, ctx: &ctx)
                    let (isLocalCap, isSingleCap) = try validateCopyableOrSharedCapture(
                        type: capType,
                        isolation: capIso,
                        pathDesc: pathDesc,
                        isLocalArg: isLocalArg,
                        ctx: ctx
                    )
                    capturesLocalPtr = capturesLocalPtr || isLocalCap
                    capturesSinglePtr = capturesSinglePtr || isSingleCap
                    let synName = "__cap_\(capCounter)_\(segs.joined(separator: "_"))"
                    capCounter += 1
                    let erasedType = ctx.env.eraseToRuntimeType(capType)
                    loweredCaptures.append(LilaLoweredCapture(
                        name: synName,
                        type: erasedType,
                        initExpr: loweredInit,
                        isOwnedMove: false
                    ))
                    capturedBindings.append((name: synName, type: capType))
                    capturedPathMap[segs] = synName
                    capturedVarNames.insert(synName)
                }
            }
        }

        // Synthesize lowered closure function name
        let idx = ctx.closureCounter
        ctx.closureCounter += 1
        let closureFnName = "__closure_\(idx)"

        // Type-check closure body in isolated state
        var finalIsPure = hasExplicitPure
        var finalReturnType: LilaType = resolvedExplicitReturnType ?? .void
        var loweredBody: [LilaStmt] = []

        try ctx.withSavedState { bodyCtx in
            let savedPendingWhere = bodyCtx.pendingStatementWhereDecls
            let savedWhereMoved = bodyCtx.pendingWhereMovedVars
            let savedEmittedWhere = bodyCtx.emittedStatementWhereStmts
            bodyCtx.pendingStatementWhereDecls = [:]
            bodyCtx.pendingWhereMovedVars = []
            bodyCtx.emittedStatementWhereStmts = []
            defer {
                bodyCtx.pendingStatementWhereDecls = savedPendingWhere
                bodyCtx.pendingWhereMovedVars = savedWhereMoved
                bodyCtx.emittedStatementWhereStmts = savedEmittedWhere
            }

            let hadLocalSelf = (bodyCtx.selfMode == .initializing || bodyCtx.selfMode == .deinitializing || bodyCtx.enclosingLocalSelfContext)
            bodyCtx.currentCallableKey = nil
            bodyCtx.currentSyncObjectName = nil
            bodyCtx.isInsideSyncContext = false
            bodyCtx.selfMode = nil
            bodyCtx.enclosingLocalSelfContext = hadLocalSelf
            bodyCtx.initState = nil
            bodyCtx.activeLoopInitCheck = nil
            bodyCtx.isInStructDeinit = false
            bodyCtx.loopDepth = 0
            bodyCtx.movedVariables = []
            bodyCtx.activeLoopMovedCheck = nil
            bodyCtx.isolatedVariables = [:]
            bodyCtx.iteratedPaths = []
            bodyCtx.activeBorrowLocks = []
            bodyCtx.lastExprProvenance = []
            bodyCtx.currentCallableLifetime = nil
            bodyCtx.isCheckingLocalClosureArg = false
            bodyCtx.closureCapturedVarNames = capturedVarNames
            bodyCtx.closureCapturedPaths = capturedPathMap
            bodyCtx.closureInferredImpure = false
            bodyCtx.currentAllowedEffects = .none
            bodyCtx.currentIsPure = hasExplicitPure
            bodyCtx.currentReturnType = resolvedExplicitReturnType ?? .inferred
            bodyCtx.closureInferredReturnTypes = (resolvedExplicitReturnType == nil) ? [] : nil

            var preWhereStmts: [LilaStmt] = []
            var pushedWhereScope = false
            if !whereDecls.isEmpty {
                bodyCtx.env.pushScope()
                pushedWhereScope = true
                let wScopeIdx = bodyCtx.env.scopes.count - 1
                bodyCtx.whereCaptureGuard = WhereCaptureGuard(
                    minAllowedScopeDepth: wScopeIdx,
                    enclosingDisplayName: nameHint ?? closureFnName
                )
                bodyCtx.whereCheckContext = WhereCheckContext(
                    enclosingDisplayName: nameHint ?? closureFnName,
                    enclosingAllowedEffects: .none,
                    enclosingIsPure: hasExplicitPure
                )
                preWhereStmts = try checkStatementListWithDeclarations(
                    whereDecls,
                    isTopLevelProgram: false,
                    isInteractiveRoot: false,
                    ctx: &bodyCtx
                )
            }
            defer {
                if pushedWhereScope {
                    let wScopeIdx = bodyCtx.env.scopes.count - 1
                    _ = bodyCtx.emittedMonoDeclsByDepth.removeValue(forKey: wScopeIdx)
                    bodyCtx.popScope()
                }
            }

            bodyCtx.env.pushScope()
            defer { bodyCtx.popScope() }
            let bodyScopeIdx = bodyCtx.env.scopes.count - 1
            bodyCtx.currentCallableScopeDepth = bodyScopeIdx
            bodyCtx.currentParamNames = Set(resolvedParams.map(\.name))
            bodyCtx.currentParamScopeDepth = bodyScopeIdx

            // Bind captures first (params shadow or conflict already checked)
            for capBinding in capturedBindings {
                let isLocal = capBinding.type.pointerKind?.isLocal ?? false
                bodyCtx.env.scopes[bodyScopeIdx].variables[capBinding.name] = CheckedVarBinding(
                    type: capBinding.type,
                    isMutable: false,
                    containsLocalAccess: isLocal
                )
                let suppressUnused = capBinding.name.hasPrefix("__cap_")
                bodyCtx.strictness.registerParameter(
                    scopeDepth: bodyScopeIdx,
                    name: capBinding.name,
                    callable: nameHint ?? closureFnName,
                    type: capBinding.type,
                    level: suppressUnused ? .easy : bodyCtx.currentStrictness
                )
            }

            // Bind closure parameters
            for param in resolvedParams {
                let isLocal = param.type.pointerKind?.isLocal ?? false
                bodyCtx.env.scopes[bodyScopeIdx].variables[param.name] = CheckedVarBinding.parameterBinding(
                    for: param,
                    containsLocalAccess: isLocal
                )
                bodyCtx.strictness.registerParameter(
                    scopeDepth: bodyScopeIdx,
                    name: param.name,
                    callable: nameHint ?? closureFnName,
                    type: param.type,
                    level: bodyCtx.currentStrictness
                )
            }

            let checkedBody = try checkStatementList(body, ctx: &bodyCtx)
            loweredBody = preWhereStmts + checkedBody

            if let explicitRet = resolvedExplicitReturnType {
                finalReturnType = explicitRet
            } else if let collectedRets = bodyCtx.closureInferredReturnTypes {
                if collectedRets.isEmpty {
                    finalReturnType = .void
                } else {
                    let firstRet = collectedRets[0]
                    for r in collectedRets.dropFirst() {
                        guard isTypeAssignable(r, to: firstRet) else {
                            throw LilaCompileError.typeMismatch(
                                expected: firstRet.descriptionName,
                                actual: r.descriptionName
                            )
                        }
                    }
                    finalReturnType = firstRet
                }
            }
            if finalReturnType != .void {
                if containsLocalType(finalReturnType, env: bodyCtx.env, activeTypeParams: bodyCtx.activeTypeParams) {
                    throw LilaCompileError.pointerError("closure cannot return local view '\(finalReturnType.descriptionName)'"
                    )
                }
                try forbidIsolatedPtrEverywhere(finalReturnType, contextDesc: "closure return type", ctx: bodyCtx)
            }
            try enforceDefiniteReturn(body: checkedBody, returnType: finalReturnType, callableName: nameHint ?? "<closure>")

            if hasExplicitPure {
                finalIsPure = true
            } else if hasExplicitSideEffectsNone {
                finalIsPure = false
            } else {
                finalIsPure = !bodyCtx.closureInferredImpure
            }
        }

        let closureAnnotations = LilaAnnotations(
            sideEffects: finalIsPure ? nil : LilaEffectSet.none,
            isPure: finalIsPure
        )
        let fnType = LilaType.function(
            params: resolvedParams.map(\.type),
            returnType: finalReturnType,
            effects: .none,
            isPure: finalIsPure
        )
        let erasedParams = resolvedParams.map {
            LilaParam(name: $0.name, type: ctx.env.eraseToRuntimeType($0.type), isTake: $0.isTake, isComptime: $0.isComptime, isMutable: $0.isMutable)
        }
        let erasedReturn = ctx.env.eraseToRuntimeType(finalReturnType)
        let rawClosureExpr: LilaExpr = .loweredClosure(
            name: closureFnName,
            annotations: closureAnnotations,
            captures: loweredCaptures,
            params: erasedParams,
            returnType: erasedReturn,
            body: loweredBody
        )

        // Determine closure value type according to CLOSURES.md Section 5 pointer matrix:
        // - captures local ptr -> local ptr FnType
        // - captures single [mut] ptr, OR (!finalIsPure && !captures.isEmpty) -> single ptr FnType
        // - otherwise (non-capturing OR @pure with values/multiple ptr only) -> copyable FnType
        if capturesLocalPtr {
            let localPtrType = LilaType.pointer(.local(isMutable: false), fnType)
            return (.allocPointer(kind: .local(isMutable: false), value: rawClosureExpr), localPtrType)
        } else if capturesSinglePtr || (!finalIsPure && !captures.isEmpty) {
            let singlePtrType = LilaType.pointer(.single(isMutable: false), fnType)
            return (.allocPointer(kind: .single(isMutable: false), value: rawClosureExpr), singlePtrType)
        } else {
            return (rawClosureExpr, fnType)
        }
    }

    private static func checkClosureDeclStmt(
        annotations: LilaAnnotations,
        name: String,
        captures: [LilaCaptureSpec],
        params: [LilaParam],
        returnType: LilaType?,
        isSingleExprBody: Bool,
        body: [LilaStmt],
        whereDecls: [LilaStmt],
        ctx: inout CheckContext
    ) throws -> LilaStmt {
        let scopeIdx = ctx.env.scopes.count - 1
        if LilaType.builtInTypeNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInType(name)
        }
        if LilaType.builtInTypespecNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInTypespec(name)
        }
        if ctx.env.scopes[scopeIdx].variables[name] != nil || ctx.env.scopes[scopeIdx].functions[name] != nil {
            throw LilaCompileError.duplicateVariable(name)
        }

        let (loweredClosure, closureType) = try checkClosureExpr(
            annotations: annotations,
            captures: captures,
            params: params,
            returnType: returnType,
            isSingleExprBody: isSingleExprBody,
            body: body,
            whereDecls: whereDecls,
            isLocalArg: false,
            expectedType: nil,
            nameHint: name,
            ctx: &ctx
        )
        if closureType.pointerKind?.isLocal == true {
            throw LilaCompileError.pointerError("local closure '\(name)' cannot escape into variable binding"
            )
        }
        try forbidComptimeOnlyTypeAtRuntime(closureType, contextDesc: "closure '\(name)'", allowComptimeOnly: ctx.isInComptimeContext)

        ctx.env.scopes[scopeIdx].variables[name] = CheckedVarBinding(
            type: closureType,
            isMutable: false
        )
        ctx.strictness.registerLocal(
            scopeDepth: scopeIdx,
            name: name,
            isMutable: false,
            isEntryGlobal: (scopeIdx == 0),
            type: closureType,
            level: ctx.currentStrictness,
            trackUnexaminedResult: false
        )
        let erasedType = ctx.env.eraseToRuntimeType(closureType)
        return .letDecl(name: name, type: erasedType, value: loweredClosure)
    }

    private static func resolvePendingStmtWhereDecl(
        name: String,
        expectedType: LilaType?,
        isLocalArg: Bool,
        ctx: inout CheckContext
    ) throws -> (expr: LilaExpr, type: LilaType, isolation: IsolationOrigin?) {
        guard var pending = ctx.pendingStatementWhereDecls[name] else {
            throw LilaCompileError.undefinedVariable(name)
        }
        if let resolvedType = pending.resolvedType {
            guard let (binding, depth) = ctx.env.lookupVariableWithDepth(pending.mangledName) else {
                throw LilaCompileError.undefinedVariable(pending.mangledName)
            }
            let varKey = VarKey(scopeDepth: depth, name: pending.mangledName)
            if ctx.movedVariables.contains(varKey) {
                throw LilaCompileError.pointerError("use of moved closure '\(name)' after 'take'"
                )
            }
            if resolvedType.pointerKind?.isLocal == true && !isLocalArg {
                throw LilaCompileError.pointerError("closure '\(name)' capturing local pointer cannot escape local call site"
                )
            }
            ctx.strictness.markVariableRead(scopeDepth: depth, name: pending.mangledName)
            _ = binding
            return (.variable(pending.mangledName), resolvedType, nil)
        }

        let loweredExpr: LilaExpr
        let resolvedType: LilaType

        switch pending.decl {
        case .closureDecl(let annotations, let declName, let captures, let params, let returnType, let isSingleExprBody, let body, let whereDecls):
            for cap in captures {
                if case .moveVar(let movedVar) = cap {
                    ctx.pendingWhereMovedVars.remove(movedVar)
                }
            }
            (loweredExpr, resolvedType) = try checkClosureExpr(
                annotations: annotations,
                captures: captures,
                params: params,
                returnType: returnType,
                isSingleExprBody: isSingleExprBody,
                body: body,
                whereDecls: whereDecls,
                isLocalArg: isLocalArg,
                expectedType: isLocalArg ? expectedType : nil,
                nameHint: declName,
                ctx: &ctx
            )

        case .funcDecl(_, let annotations, _, let declName, _, let params, let returnType, let body, let whereDecls):
            let isSingleExpr: Bool = (body.count == 1 && {
                if case .returnStmt = body[0] { return true }
                return false
            }())
            (loweredExpr, resolvedType) = try checkClosureExpr(
                annotations: annotations,
                captures: [],
                params: params,
                returnType: returnType,
                isSingleExprBody: isSingleExpr,
                body: body,
                whereDecls: whereDecls,
                isLocalArg: isLocalArg,
                expectedType: isLocalArg ? expectedType : nil,
                nameHint: declName,
                ctx: &ctx
            )

        default:
            throw LilaCompileError.closureError("statement-level 'where' only supports 'fn' declarations")
        }

        if resolvedType.pointerKind?.isLocal == true && !isLocalArg {
            throw LilaCompileError.pointerError("closure '\(name)' capturing local pointer cannot escape local call site"
            )
        }

        let scopeIdx = ctx.env.scopes.count - 1
        let isLocal = resolvedType.pointerKind?.isLocal ?? false
        ctx.env.scopes[scopeIdx].variables[pending.mangledName] = CheckedVarBinding(
            type: resolvedType,
            isMutable: false,
            containsLocalAccess: isLocal
        )
        ctx.strictness.registerLocal(
            scopeDepth: scopeIdx,
            name: pending.mangledName,
            isMutable: false,
            isEntryGlobal: (scopeIdx == 0),
            type: resolvedType,
            level: ctx.currentStrictness,
            trackUnexaminedResult: false
        )
        ctx.strictness.markVariableRead(scopeDepth: scopeIdx, name: pending.mangledName)

        let erasedType = ctx.env.eraseToRuntimeType(resolvedType)
        let declStmt = LilaStmt.letDecl(name: pending.mangledName, type: erasedType, value: loweredExpr)
        ctx.emittedStatementWhereStmts.append(declStmt)

        pending.resolvedStmt = declStmt
        pending.resolvedType = resolvedType
        ctx.pendingStatementWhereDecls[name] = pending

        return (.variable(pending.mangledName), resolvedType, nil)
    }

    private static func checkStmtWithWhere(
        _ innerStmt: LilaStmt,
        whereDecls: [LilaStmt],
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        let savedPending = ctx.pendingStatementWhereDecls
        let savedMoved = ctx.pendingWhereMovedVars
        defer {
            ctx.pendingStatementWhereDecls = savedPending
            ctx.pendingWhereMovedVars = savedMoved
        }

        let scopeIdx = ctx.env.scopes.count - 1
        var seenNames: Set<String> = []
        var eagerFuncs: [LilaStmt] = []
        var deferredNames: [String] = []

        for decl in whereDecls {
            switch decl {
            case .closureDecl(let annotations, let name, let captures, let params, let returnType, _, let body, let nestedWhere):
                guard seenNames.insert(name).inserted else {
                    throw LilaCompileError.duplicateDeclaration(name)
                }
                if captures.isEmpty && params.allSatisfy({ $0.type != .inferred }),
                   let explicitRet = returnType, explicitRet != .inferred {
                    eagerFuncs.append(.funcDecl(
                        visibility: .private,
                        annotations: annotations,
                        isComptime: false,
                        name: name,
                        typeParams: [],
                        params: params,
                        returnType: explicitRet,
                        body: body,
                        whereDecls: nestedWhere
                    ))
                    continue
                }
                for cap in captures {
                    if case .moveVar(let movedVar) = cap {
                        if !ctx.pendingWhereMovedVars.insert(movedVar).inserted {
                            throw LilaCompileError.pointerError("use of moved variable '\(movedVar)' after 'take'"
                            )
                        }
                    }
                }
                let idx = ctx.closureCounter
                ctx.closureCounter += 1
                let mangled = "__stmt_closure_\(idx)_\(name)"
                ctx.pendingStatementWhereDecls[name] = PendingStmtWhereDecl(
                    mangledName: mangled,
                    decl: decl
                )
                deferredNames.append(name)

            case .funcDecl(let vis, let annotations, let isComptime, let name, let typeParams, let params, let returnType, let body, let nestedWhere):
                if isComptime {
                    throw LilaCompileError.closureError("statement-level 'where' does not support 'comptime fn'")
                }
                if !typeParams.isEmpty {
                    throw LilaCompileError.closureError("statement-level 'where' functions cannot declare generic type parameters in v1")
                }
                guard seenNames.insert(name).inserted else {
                    throw LilaCompileError.duplicateDeclaration(name)
                }
                if params.allSatisfy({ $0.type != .inferred }) && returnType != .inferred {
                    eagerFuncs.append(.funcDecl(
                        visibility: vis,
                        annotations: annotations,
                        isComptime: false,
                        name: name,
                        typeParams: [],
                        params: params,
                        returnType: returnType,
                        body: body,
                        whereDecls: nestedWhere
                    ))
                } else {
                    let idx = ctx.closureCounter
                    ctx.closureCounter += 1
                    let mangled = "__stmt_closure_\(idx)_\(name)"
                    ctx.pendingStatementWhereDecls[name] = PendingStmtWhereDecl(
                        mangledName: mangled,
                        decl: decl
                    )
                    deferredNames.append(name)
                }

            default:
                throw LilaCompileError.closureError("statement-level 'where' only supports 'fn' declarations")
            }
        }

        // Handle eager non-capturing typed helper functions in temporary scope bindings
        var savedFunctions: [String: CheckedFunctionSig?] = [:]
        var eagerLoweredDecls: [LilaStmt] = []
        if !eagerFuncs.isEmpty {
            let savedGuard = ctx.whereCaptureGuard
            let savedWhereCtx = ctx.whereCheckContext
            ctx.whereCaptureGuard = WhereCaptureGuard(
                minAllowedScopeDepth: scopeIdx + 1,
                enclosingDisplayName: "<statement where>"
            )
            ctx.whereCheckContext = WhereCheckContext(
                enclosingDisplayName: "<statement where>",
                enclosingAllowedEffects: ctx.currentAllowedEffects,
                enclosingIsPure: ctx.currentIsPure
            )
            defer {
                ctx.whereCaptureGuard = savedGuard
                ctx.whereCheckContext = savedWhereCtx
            }

            var preResolvedEager: [(vis: LilaVisibility, localName: String, sig: CheckedFunctionSig, body: [LilaStmt], nestedWhere: [LilaStmt])] = []
            for fnStmt in eagerFuncs {
                guard case .funcDecl(let vis, let annotations, let isComptime, let name, let typeParams, let params, let rawRet, let body, let nestedWhere) = fnStmt else {
                    continue
                }
                let uniqueIdx = ctx.closureCounter
                ctx.closureCounter += 1
                let canonical = "__stmt_where_\(uniqueIdx)_\(name)"
                let resolvedParams: [LilaParam] = try params.map { p in
                    let r = try ctx.env.resolveType(p.type, activeTypeParams: ctx.activeTypeParams, allowInternalBuffer: ctx.isInsideStdlib)
                    let s = try resolveSelfTypeIfValid(r, ctx: ctx)
                    let a = try resolveAssociatedType(s, ctx: ctx)
                    let t = try substituteType(a, map: [:], selfType: ctx.currentSelfType, ctx: ctx)
                    try validatePointerType(t, position: .param(callable: name, name: p.name), isTake: p.isTake, ctx: ctx)
                    try ensureTypeReady(t, ctx: &ctx)
                    return LilaParam(name: p.name, type: t, isTake: p.isTake, isComptime: p.isComptime)
                }
                let rRet = try ctx.env.resolveType(rawRet, activeTypeParams: ctx.activeTypeParams, allowInternalBuffer: ctx.isInsideStdlib)
                let sRet = try resolveSelfTypeIfValid(rRet, ctx: ctx)
                let aRet = try resolveAssociatedType(sRet, ctx: ctx)
                let resolvedRet = try substituteType(aRet, map: [:], selfType: ctx.currentSelfType, ctx: ctx)
                if resolvedRet != .void {
                    try validatePointerType(resolvedRet, position: .returnType(callable: name), isTake: false, ctx: ctx)
                    try ensureTypeReady(resolvedRet, ctx: &ctx)
                }
                let sig = CheckedFunctionSig(
                    annotations: annotations,
                    isComptime: isComptime,
                    canonicalName: canonical,
                    callGraphID: canonical,
                    typeParams: typeParams,
                    params: resolvedParams,
                    returnType: resolvedRet,
                    definingScopeDepth: scopeIdx
                )
                savedFunctions[name] = ctx.env.scopes[scopeIdx].functions[name]
                ctx.env.scopes[scopeIdx].functions[name] = sig
                preResolvedEager.append((vis: vis, localName: name, sig: sig, body: body, nestedWhere: nestedWhere))
            }

            for item in preResolvedEager {
                let sig = item.sig
                if let loweredFn = try checkStatement(
                    .funcDecl(
                        visibility: item.vis,
                        annotations: sig.annotations,
                        isComptime: sig.isComptime,
                        name: item.localName,
                        typeParams: [],
                        params: sig.params,
                        returnType: sig.returnType,
                        body: item.body,
                        whereDecls: item.nestedWhere
                    ),
                    ctx: &ctx
                ) {
                    if ctx.activeTypeParams.isEmpty {
                        ctx.env.instantiatedFunctions[sig.canonicalName] = sig
                        ctx.emittedMonoDeclsByDepth[0, default: []].append(loweredFn)
                    } else {
                        eagerLoweredDecls.append(loweredFn)
                    }
                }
            }
        }
        defer {
            for (fnName, prev) in savedFunctions {
                if let prevFn = prev {
                    ctx.env.scopes[scopeIdx].functions[fnName] = prevFn
                } else {
                    ctx.env.scopes[scopeIdx].functions.removeValue(forKey: fnName)
                }
            }
        }

        let priorEmitted = ctx.emittedStatementWhereStmts
        ctx.emittedStatementWhereStmts = eagerLoweredDecls
        let loweredInner = try checkStatement(innerStmt, ctx: &ctx)

        // Ensure any unreferenced pending statement-where closures still get checked and moved
        for name in deferredNames {
            if let pending = ctx.pendingStatementWhereDecls[name], pending.resolvedType == nil {
                _ = try resolvePendingStmtWhereDecl(
                    name: name,
                    expectedType: nil,
                    isLocalArg: false,
                    ctx: &ctx
                )
            }
        }

        ctx.emittedStatementWhereStmts = priorEmitted + ctx.emittedStatementWhereStmts
        return loweredInner
    }
}
