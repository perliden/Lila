import Foundation

// MARK: - Compile-Time Warnings & Errors

public struct LilaCompileWarning: Equatable, Hashable, Sendable, CustomStringConvertible {
    public let message: String
    public let span: SourceSpan?

    public init(message: String, span: SourceSpan? = nil) {
        self.message = message
        self.span = span
    }

    public var description: String {
        if let span {
            return "\(span): Warning: \(message)"
        }
        return "Warning: \(message)"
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
    case methodExceedsObjectEffects(
        object: String, member: String, memberEffects: String, objectEffects: String)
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
    case whereExceedsEnclosingEffects(
        funcName: String, enclosing: String, declared: String, allowed: String)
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
    case strictnessMissingSideEffects(target: String, detail: String)

    // Closures
    case closureError(String)

    // Pure-Read Condition Restrictions
    case pureReadConditionViolation(String)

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
            return
                "compile error: mixed-type arithmetic with '\(op)' is not allowed between '\(lhs)' and '\(rhs)'; use an explicit conversion"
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
            return
                "compile error: executable statement '\(msg)' is not allowed at the top level; code must be placed inside a function such as 'main'"
        case .selfOutsideObject:
            return "compile error: 'self' can only be used inside an object method or initializer"
        case .inaccessibleMember(let type, let member):
            return "compile error: member '\(member)' of object '\(type)' is private"
        case .cannotAssignToImmutableField(let type, let field):
            return
                "compile error: cannot assign to immutable 'let' field '\(field)' of object '\(type)'"
        case .mutatingInNonMutatingMethod(let member):
            return
                "compile error: cannot mutate 'self' via '\(member)' inside a non-mutating method"
        case .cannotMutateTemporary(let method):
            return "compile error: cannot call mutating method '\(method)' on a temporary value"
        case .voidVariable(let name):
            return "compile error: variable '\(name)' cannot have type 'Void'"
        case .recursiveValueType(let name):
            return
                "compile error: recursive value type '\(name)' has infinite size (use a union to introduce indirection)"
        case .cannotRedefineBuiltInTypespec(let name):
            return "compile error: cannot redefine built-in typespec '\(name)'"
        case .circularTypespec(let name):
            return "compile error: circular typespec definition involving '\(name)'"
        case .undefinedTypespec(let name):
            return "compile error: undefined typespec '\(name)'"
        case .expectedTypespec(let name):
            return "compile error: '\(name)' is a concrete type, not a typespec"
        case .typespecUsedAsConcreteType(let name):
            return
                "compile error: typespec '\(name)' cannot be used as a concrete value type; use it as a generic constraint"
        case .cannotImplementSealedTypespec(let typespec, let type):
            return
                "compile error: type '\(type)' is not permitted to implement sealed typespec '\(typespec)'"
        case .cannotImplementUnionTypespec(let typespec):
            return
                "compile error: type cannot directly implement union typespec '\(typespec)'; implement one of its member typespecs instead"
        case .duplicateConformance(let type, let typespec):
            return "compile error: type '\(type)' has duplicate conformance to '\(typespec)'"
        case .conflictingConformance(let type, let typespec, let reason):
            return "compile error: conflicting conformance of '\(type)' to '\(typespec)': \(reason)"
        case .conformanceViolation(let type, let typespec, let reason):
            return
                "compile error: type '\(type)' does not satisfy typespec '\(typespec)': \(reason)"
        case .constraintNotSatisfied(let type, let constraint, let param):
            return
                "compile error: type '\(type)' does not satisfy constraint '\(constraint)' for type parameter '\(param)'"
        case .duplicateTypeParameter(let name):
            return "compile error: duplicate type parameter '\(name)'"
        case .genericArgumentCountMismatch(let name, let expected, let actual):
            return
                "compile error: generic argument count mismatch for '\(name)': expected \(expected), found \(actual)"
        case .cannotInferTypeArgument(let param, let target):
            return
                "compile error: cannot infer type argument for parameter '\(param)' of '\(target)'"
        case .selfTypeOutsideTypeContext:
            return
                "compile error: 'Self' can only be used inside a typespec, object, union, or implements declaration"
        case .undefinedAssociatedType(let type, let member):
            return "compile error: type '\(type)' has no associated type '\(member)'"
        case .cannotRedefineBuiltInOperator(let type, let op):
            return
                "compile error: cannot redefine built-in operator '\(op)' on built-in type '\(type)'"
        case .invalidOperatorDeclaration(let msg):
            return "compile error: invalid operator declaration: \(msg)"
        case .anonymousBehavioralConstraintNotAllowed:
            return
                "compile error: anonymous 'object { ... }' behavioral constraint is not allowed inline; declare a named 'typespec' instead"
        case .genericRecursionLimitExceeded(let name):
            return "compile error: generic instantiation recursion limit exceeded for '\(name)'"
        case .comptimeArgumentRequired(let param, let target):
            return
                "compile error: compile-time parameter '\(param)' of '\(target)' cannot be inferred and must be supplied explicitly (e.g. '\(target)<...>(...)')"
        case .invalidComptimeArgument(let param, let expected, let actual):
            return
                "compile error: invalid argument for generic parameter '\(param)': expected \(expected), found '\(actual)'"
        case .invalidComptimeParameter(let name, let reason):
            return "compile error: invalid compile-time parameter '\(name)': \(reason)"
        case .invalidMatchTarget(let type):
            return "compile error: cannot match on value of non-union type '\(type)'"
        case .invalidMatchVariant(let union, let variant):
            return "compile error: union '\(union)' has no variant '\(variant)'"
        case .matchVariantArityMismatch(let variant, let expected, let actual):
            return
                "compile error: pattern for variant '\(variant)' expects \(expected) field(s), found \(actual)"
        case .nonExhaustiveMatch(let union, let missing):
            return
                "compile error: match on '\(union)' is not exhaustive; missing variant(s): \(missing.joined(separator: ", "))"
        case .unreachableMatchArm(let pattern):
            return "compile error: unreachable match branch '\(pattern)'"
        case .ambiguousVariant(let variant, let unions):
            return
                "compile error: variant '\(variant)' is ambiguous across unions: \(unions.joined(separator: ", "))"
        case .duplicateVariant(let union, let variant):
            return "compile error: duplicate variant '\(variant)' in union '\(union)'"
        case .missingVariantField(let union, let variant, let field):
            return "compile error: missing field '\(field)' for variant '\(union).\(variant)'"
        case .unknownVariantField(let union, let variant, let field):
            return "compile error: unknown field '\(field)' for variant '\(union).\(variant)'"
        case .sideEffectNotPermitted(let operation, let required, let allowed):
            return
                "compile error: side effect '\(required)' in \(operation) is not permitted by '@sideEffects(\(allowed))'"
        case .pureViolation(let reason):
            return "compile error: @pure violation: \(reason)"
        case .methodExceedsObjectEffects(
            let object, let member, let memberEffects, let objectEffects):
            return
                "compile error: '\(object).\(member)' declares '@sideEffects(\(memberEffects))', exceeding object's '@sideEffects(\(objectEffects))'"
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
            return
                "compile error: only the entry file may omit the module header; found multiple files without a header: \(files.joined(separator: ", "))"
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
            return
                "compile error: declaration or binding '\(name)' cannot share the name of visible module '\(module)'"
        case .invalidOpenPath(let path):
            return
                "compile error: cannot resolve 'open \(path)' through the lexical module hierarchy"
        case .invalidOpenItem(let module, let item):
            return "compile error: module '\(module)' has no exported member '\(item)'"
        case .publicOpenNotAllowedInScope:
            return "compile error: 'public open' is only allowed at module scope"
        case .circularReexport(let cycle):
            return
                "compile error: circular 'public open' re-export: \(cycle.joined(separator: " -> "))"
        case .inaccessibleModule(let name):
            return "compile error: module '\(name)' is private and not accessible from this scope"
        case .inaccessibleDeclaration(let name):
            return
                "compile error: declaration '\(name)' is private and not accessible from this scope"
        case .publicSignatureExposesLessVisibleType(let decl, let type):
            return
                "compile error: public declaration '\(decl)' exposes type '\(type)' with narrower effective visibility"
        case .intrinsicRestrictedToStdlib(let name):
            return
                "compile error: compiler intrinsic '\(name)' can only be used inside standard library modules"
        case .ambiguousName(let name, let candidates):
            return
                "compile error: ambiguous reference to '\(name)'; candidates: \(candidates.joined(separator: ", "))"
        case .circularConstant(let cycle):
            return
                "compile error: circular dependency between module-level constants: \(cycle.joined(separator: " -> "))"
        case .moduleLevelVarNotSupported(let name):
            return
                "compile error: mutable 'var' declaration '\(name)' is not allowed at module level"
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
            return
                "compile error: field '\(field)' of object '\(type)' used before being initialized"
        case .selfUsedBeforeInit(let type, let uninitializedField):
            return
                "compile error: 'self' cannot be used in '\(type).init' before field '\(uninitializedField)' is initialized"
        case .invalidInvocation(let msg):
            return "compile error: invalid invocation: \(msg)"
        case .invocationNotStaticallyUnique(let msg):
            return "compile error: \(msg)"
        case .tryOutsideResultFunction(let ret):
            if let ret {
                return
                    "compile error: 'try' can only be used inside a function returning 'Result', found '\(ret)'"
            }
            return "compile error: 'try' can only be used inside a function returning 'Result'"
        case .tryNonResultOperand(let actual):
            return "compile error: 'try' requires a 'Result<T, E>' expression, found '\(actual)'"
        case .tryErrorTypeMismatch(let expected, let actual):
            return
                "compile error: incompatible error type in 'try': expected '\(expected)', found '\(actual)'"
        case .whereDeclNotAllowed(let kind):
            return "compile error: \(kind) is not allowed inside a 'where' module"
        case .whereDeclConflictsWithEnclosing(let name, let enclosing):
            return
                "compile error: 'where' declaration '\(name)' cannot have the same name as enclosing callable '\(enclosing)'"
        case .whereDeclConflictsWithParameter(let name, let param, let enclosing):
            return
                "compile error: 'where' declaration '\(name)' conflicts with parameter '\(param)' of enclosing callable '\(enclosing)'"
        case .cannotInferWhereParamType(let funcName, let paramName):
            return
                "compile error: cannot infer type for parameter '\(paramName)' of 'where' function '\(funcName)'; add an explicit type annotation or call it with a concrete argument"
        case .cannotInferWhereReturnType(let funcName):
            return
                "compile error: cannot infer return type for 'where' function '\(funcName)'; add an explicit return type"
        case .conflictingInferredType(let funcName, let subject, let first, let second):
            return
                "compile error: conflicting inferred types for \(subject) in 'where' function '\(funcName)': '\(first)' vs '\(second)'"
        case .whereExceedsEnclosingEffects(let funcName, let enclosing, let declared, let allowed):
            return
                "compile error: 'where' function '\(funcName)' requires '@sideEffects(\(declared))', exceeding enclosing '\(enclosing)' bound '@sideEffects(\(allowed))'"
        case .cannotCaptureLocalVariable(let name, let whereContext):
            return
                "compile error: 'where' module '\(whereContext)' cannot capture or reference enclosing parameter or local variable '\(name)'"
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
            return
                "compile error: [missingDocumentation] public \(kind) '\(name)' is missing documentation"
        case .strictnessTryForbidden:
            return
                "compile error: [tryForbidden] 'try' syntax is not permitted in 'laborious' strictness mode; use explicit 'match' on 'Result'"
        case .strictnessDiscardedResult(let type):
            return "compile error: [discardedResult] unused value of type '\(type)'"
        case .strictnessUnexaminedResult(let reason):
            return "compile error: [unexaminedResult] \(reason)"
        case .strictnessImplicitNewtypeConversion(let from, let to):
            return
                "compile error: [implicitNewtypeConversion] implicit conversion from '\(from)' to '\(to)' is not permitted in 'laborious' strictness mode; use explicit '\(to)(...)' conversion"
        case .strictnessMissingSideEffects(let target, let detail):
            return "compile error: [missingSideEffects] '\(target)' \(detail)"
        case .closureError(let message):
            return "compile error: \(message)"
        case .pureReadConditionViolation(let message):
            return "compile error: \(message)"
        case .missingReturn(let function, let expectedReturnType):
            return
                "compile error: missing return in '\(function)' expected to return '\(expectedReturnType)'"
        }
    }
}

// MARK: - Diagnostic Builder

public enum DiagnosticBuilder {
    public static func localModifierRequiresLocalType(found: LilaType) -> LilaCompileError {
        .pointerError("'local' modifier requires a 'local object' or 'local struct' type, found '\(found.descriptionName)'")
    }

    public static func isolatedEscape(origin: IsolationOrigin, action: String) -> LilaCompileError {
        .isolationError("'\(origin.pathDescription)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)') \(action)")
    }

    public static func selfCannotEscape(selfMode: LilaSelfMode?) -> LilaCompileError {
        .pointerError("'self' cannot escape '\(selfMode == .initializing ? "init" : "deinit")'")
    }

    public static func borrowLockConflict(
        pathRootName: String,
        ownerVarName: String,
        isWrite: Bool,
        isExclusive: Bool
    ) -> LilaCompileError {
        .pointerError(
            "cannot \(isWrite ? "mutate" : "read") '\(pathRootName)' while \(isExclusive ? "exclusive mutable" : "read-only") borrow '\(ownerVarName)' is in scope"
        )
    }

    public static func cannotDeriveViewThroughSyncPtr(method: String) -> LilaCompileError {
        .pointerError("cannot derive a borrowed view via '\(method)' through a 'sync' pointer")
    }

    public static func cannotCallMutatingMethodOnSyncConstPtr(method: String, receiverType: LilaType) -> LilaCompileError {
        .pointerError("Cannot call mutating method '\(method)' on read-only '\(receiverType.descriptionName)'.")
    }

    public static func cannotUpgradeSyncConstPtr(from: LilaType, to: LilaType) -> LilaCompileError {
        .pointerError("Cannot convert read-only '\(from.descriptionName)' to '\(to.descriptionName)'.")
    }

    public static func cannotMutateWhileIterating(method: String, isMutating: Bool) -> LilaCompileError {
        .pointerError("cannot call \(isMutating ? "mutating method " : "")'\(method)' on collection while iterating over it in 'for..in'")
    }

    public static func cannotStoreSyncPtr(
        kind: String,
        typeName: String,
        memberKind: String,
        memberName: String,
        syncHit: String
    ) -> LilaCompileError {
        .pointerError("user-defined \(kind) '\(typeName)' cannot store '\(syncHit)' in \(memberKind) '\(memberName)'")
    }

    public static func pureReadConditionTake(context: String, fixHint: String) -> LilaCompileError {
        .pureReadConditionViolation("cannot use 'take' inside \(context); \(fixHint)")
    }

    public static func pureReadConditionMutArg(paramName: String, context: String, fixHint: String) -> LilaCompileError {
        .pureReadConditionViolation("cannot pass 'mut' argument for parameter '\(paramName)' inside \(context); \(fixHint)")
    }

    public static func pureReadConditionMutatingMethod(methodName: String, context: String, fixHint: String) -> LilaCompileError {
        .pureReadConditionViolation("cannot call mutating method '\(methodName)' inside \(context); \(fixHint)")
    }

    public static func pureReadConditionGlobalsWrite(operation: String, required: String, context: String, fixHint: String) -> LilaCompileError {
        .pureReadConditionViolation("cannot perform \(operation) (requires '@sideEffects(\(required))') inside \(context); \(fixHint)")
    }

    public static func pureReadConditionSyncMethodCall(methodName: String, receiverType: LilaType, context: String) -> LilaCompileError {
        .pureReadConditionViolation("Cannot call method '\(methodName)' on '\(receiverType.descriptionName)' inside \(context); snapshot the value in a 'let' binding before the condition.")
    }

    public static func pureReadConditionSyncPtrArg(typeName: String, syncHit: String, context: String) -> LilaCompileError {
        if typeName == syncHit {
            return .pureReadConditionViolation("Cannot pass '\(syncHit)' as an argument inside \(context); evaluate the helper and snapshot its result in a 'let' binding before the condition.")
        }
        return .pureReadConditionViolation("Cannot pass '\(typeName)' (containing '\(syncHit)') as an argument inside \(context); evaluate the helper and snapshot its result in a 'let' binding before the condition.")
    }

    public static func pureReadConditionContainerCallback(containerType: String, syncHit: String, methodName: String, context: String, fixHint: String) -> LilaCompileError {
        .pureReadConditionViolation("cannot call higher-order method '\(methodName)' on '\(containerType)' containing '\(syncHit)' inside \(context); \(fixHint)")
    }

    public static func unexpectedMutInVariant(union: String, variant: String) -> LilaCompileError {
        .pointerError("unexpected 'mut' marker in union variant '\(union).\(variant)'")
    }

    public static func overlappingPathInVariant(
        rootName: String,
        union: String,
        variant: String
    ) -> LilaCompileError {
        .pointerError("conflicting access to overlapping path '\(rootName)' in union variant '\(union).\(variant)'")
    }

    public static func localTypeCannotBeStored(type: LilaType, container: String) -> LilaCompileError {
        .pointerError("local type '\(type.descriptionName)' cannot be stored in \(container)")
    }

    public static func closureCaptureConflictsWithParam(name: String, isAlias: Bool) -> LilaCompileError {
        .closureError("closure capture \(isAlias ? "alias " : "")'\(name)' conflicts with parameter name '\(name)'")
    }

    public static func duplicateClosureCapture(name: String, isAlias: Bool) -> LilaCompileError {
        .closureError("duplicate capture \(isAlias ? "name or alias " : "")'\(name)' in closure capture list")
    }

    public static func closureCannotCaptureIsolated(varName: String, origin: IsolationOrigin) -> LilaCompileError {
        .isolationError(
            "closures in v1 cannot capture isolated variable '\(varName)' (from 'isolated' field '\(origin.fieldName)' of '\(origin.objectName)')"
        )
    }

    public static func newtypeCannotWrapLocal(newtypeName: String, underlying: LilaType) -> LilaCompileError {
        .pointerError("newtype '\(newtypeName)' cannot wrap local type '\(underlying.descriptionName)'")
    }

    public static func cannotBorrowElementsContainingSyncPtr(
        type: LilaType,
        syncHit: String,
        context: String
    ) -> LilaCompileError {
        .pointerError("cannot borrow elements of '\(type.descriptionName)' (containing '\(syncHit)') \(context)")
    }
}

