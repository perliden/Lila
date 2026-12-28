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
        let rendered = LilaDiagnosticFormatting.canonicalMessage(message)
        if let span {
            return "\(span): Warning: \(rendered)"
        }
        return "Warning: \(rendered)"
    }
}

public struct LilaCompileError: Error, Equatable, Sendable, CustomStringConvertible {
    public enum Kind: Equatable, Sendable {
        case undefinedVariable(String)
        case duplicateVariable(String)
        case duplicateDeclaration(String)
        case duplicateMember(type: String, member: String)
        case duplicateParameter(String)
        case duplicateArgumentLabel(type: String, label: String)
        case positionalArgumentAfterLabeled(previousLabel: String, expectedParam: String?)
        case outOfOrderArgumentLabel(label: String, expectedBefore: String)
        case unknownArgumentLabel(callable: String, label: String)
        case duplicateCallArgumentLabel(callable: String, label: String)
        case defaultedParameterPassedPositionally(param: String)
        case missingRequiredArgument(param: String, callable: String)
        case labeledArgumentOnFunctionValue(functionType: String, label: String)
        case disallowedDefaultParameter(context: String, param: String)
        case defaultValueReferencesParamOrSelf(param: String, referenced: String)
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
        case comptimeCircularDependency([String])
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
        case unknownAllowWarning(id: String, validIDs: [String])
        case allowRenamedWarning(id: String, to: String)
        case allowErrorOnlyDiagnostic(id: String)
        case allowNotAllowed(String)

        // Closures
        case closureError(String)

        // Pure-Read Condition Restrictions
        case pureReadConditionViolation(String)

        // Definite Return Analysis
        case missingReturn(function: String, expectedReturnType: String)
    }

    public let kind: Kind
    public let span: SourceSpan?

    public init(kind: Kind, span: SourceSpan? = nil) {
        self.kind = kind
        self.span = span
    }

    /// Returns a copy of this diagnostic with `span` attached.
    public func withSpan(_ span: SourceSpan) -> LilaCompileError {
        LilaCompileError(kind: kind, span: span)
    }

    public static func == (lhs: LilaCompileError, rhs: LilaCompileError) -> Bool {
        lhs.kind == rhs.kind
    }

    // MARK: Case Factories
    // Enum-style construction is preserved via static factories named after each kind case.

    public static func undefinedVariable(_ value: String) -> LilaCompileError { LilaCompileError(kind: .undefinedVariable(value)) }
    public static func duplicateVariable(_ value: String) -> LilaCompileError { LilaCompileError(kind: .duplicateVariable(value)) }
    public static func duplicateDeclaration(_ value: String) -> LilaCompileError { LilaCompileError(kind: .duplicateDeclaration(value)) }
    public static func duplicateMember(type: String, member: String) -> LilaCompileError { LilaCompileError(kind: .duplicateMember(type: type, member: member)) }
    public static func duplicateParameter(_ value: String) -> LilaCompileError { LilaCompileError(kind: .duplicateParameter(value)) }
    public static func duplicateArgumentLabel(type: String, label: String) -> LilaCompileError { LilaCompileError(kind: .duplicateArgumentLabel(type: type, label: label)) }
    public static func positionalArgumentAfterLabeled(previousLabel: String, expectedParam: String?) -> LilaCompileError { LilaCompileError(kind: .positionalArgumentAfterLabeled(previousLabel: previousLabel, expectedParam: expectedParam)) }
    public static func outOfOrderArgumentLabel(label: String, expectedBefore: String) -> LilaCompileError { LilaCompileError(kind: .outOfOrderArgumentLabel(label: label, expectedBefore: expectedBefore)) }
    public static func unknownArgumentLabel(callable: String, label: String) -> LilaCompileError { LilaCompileError(kind: .unknownArgumentLabel(callable: callable, label: label)) }
    public static func duplicateCallArgumentLabel(callable: String, label: String) -> LilaCompileError { LilaCompileError(kind: .duplicateCallArgumentLabel(callable: callable, label: label)) }
    public static func defaultedParameterPassedPositionally(param: String) -> LilaCompileError { LilaCompileError(kind: .defaultedParameterPassedPositionally(param: param)) }
    public static func missingRequiredArgument(param: String, callable: String) -> LilaCompileError { LilaCompileError(kind: .missingRequiredArgument(param: param, callable: callable)) }
    public static func labeledArgumentOnFunctionValue(functionType: String, label: String) -> LilaCompileError { LilaCompileError(kind: .labeledArgumentOnFunctionValue(functionType: functionType, label: label)) }
    public static func disallowedDefaultParameter(context: String, param: String) -> LilaCompileError { LilaCompileError(kind: .disallowedDefaultParameter(context: context, param: param)) }
    public static func defaultValueReferencesParamOrSelf(param: String, referenced: String) -> LilaCompileError { LilaCompileError(kind: .defaultValueReferencesParamOrSelf(param: param, referenced: referenced)) }
    public static func cannotAssignToImmutableVariable(_ value: String) -> LilaCompileError { LilaCompileError(kind: .cannotAssignToImmutableVariable(value)) }
    public static func undefinedFunction(_ value: String) -> LilaCompileError { LilaCompileError(kind: .undefinedFunction(value)) }
    public static func undefinedType(_ value: String) -> LilaCompileError { LilaCompileError(kind: .undefinedType(value)) }
    public static func undefinedMember(type: String, member: String) -> LilaCompileError { LilaCompileError(kind: .undefinedMember(type: type, member: member)) }
    public static func argumentCountMismatch(expected: Int, actual: Int) -> LilaCompileError { LilaCompileError(kind: .argumentCountMismatch(expected: expected, actual: actual)) }
    public static func missingStructField(structName: String, fieldName: String) -> LilaCompileError { LilaCompileError(kind: .missingStructField(structName: structName, fieldName: fieldName)) }
    public static func unknownStructField(structName: String, fieldName: String) -> LilaCompileError { LilaCompileError(kind: .unknownStructField(structName: structName, fieldName: fieldName)) }
    public static func missingObjectField(objectName: String, fieldName: String) -> LilaCompileError { LilaCompileError(kind: .missingObjectField(objectName: objectName, fieldName: fieldName)) }
    public static func unknownObjectField(objectName: String, fieldName: String) -> LilaCompileError { LilaCompileError(kind: .unknownObjectField(objectName: objectName, fieldName: fieldName)) }
    public static func typeMismatch(expected: String, actual: String) -> LilaCompileError { LilaCompileError(kind: .typeMismatch(expected: expected, actual: actual)) }
    public static func mixedTypeArithmetic(op: String, lhs: String, rhs: String) -> LilaCompileError { LilaCompileError(kind: .mixedTypeArithmetic(op: op, lhs: lhs, rhs: rhs)) }
    public static func invalidOperatorOperands(_ value: String) -> LilaCompileError { LilaCompileError(kind: .invalidOperatorOperands(value)) }
    public static func integerLiteralOutOfRange(literal: String, type: String) -> LilaCompileError { LilaCompileError(kind: .integerLiteralOutOfRange(literal: literal, type: type)) }
    public static func invalidFloatLiteral(_ value: String) -> LilaCompileError { LilaCompileError(kind: .invalidFloatLiteral(value)) }
    public static func invalidConversion(from: String, to: String) -> LilaCompileError { LilaCompileError(kind: .invalidConversion(from: from, to: to)) }
    public static func circularNewtype(_ value: String) -> LilaCompileError { LilaCompileError(kind: .circularNewtype(value)) }
    public static func circularAlias(_ value: String) -> LilaCompileError { LilaCompileError(kind: .circularAlias(value)) }
    public static func unresolvedAliasTarget(alias: String, target: String) -> LilaCompileError { LilaCompileError(kind: .unresolvedAliasTarget(alias: alias, target: target)) }
    public static func invalidAliasTarget(alias: String, target: String, reason: String) -> LilaCompileError { LilaCompileError(kind: .invalidAliasTarget(alias: alias, target: target, reason: reason)) }
    public static func cannotRedefineBuiltInType(_ value: String) -> LilaCompileError { LilaCompileError(kind: .cannotRedefineBuiltInType(value)) }
    public static func invalidControlFlow(_ value: String) -> LilaCompileError { LilaCompileError(kind: .invalidControlFlow(value)) }
    public static var returnOutsideFunction: LilaCompileError { LilaCompileError(kind: .returnOutsideFunction) }
    public static func missingEntryPoint(_ value: String) -> LilaCompileError { LilaCompileError(kind: .missingEntryPoint(value)) }
    public static func invalidEntryPoint(_ value: String) -> LilaCompileError { LilaCompileError(kind: .invalidEntryPoint(value)) }
    public static func invalidTopLevelStatement(_ value: String) -> LilaCompileError { LilaCompileError(kind: .invalidTopLevelStatement(value)) }
    public static var selfOutsideObject: LilaCompileError { LilaCompileError(kind: .selfOutsideObject) }
    public static func inaccessibleMember(type: String, member: String) -> LilaCompileError { LilaCompileError(kind: .inaccessibleMember(type: type, member: member)) }
    public static func cannotAssignToImmutableField(type: String, field: String) -> LilaCompileError { LilaCompileError(kind: .cannotAssignToImmutableField(type: type, field: field)) }
    public static func mutatingInNonMutatingMethod(member: String) -> LilaCompileError { LilaCompileError(kind: .mutatingInNonMutatingMethod(member: member)) }
    public static func cannotMutateTemporary(method: String) -> LilaCompileError { LilaCompileError(kind: .cannotMutateTemporary(method: method)) }
    public static func voidVariable(_ value: String) -> LilaCompileError { LilaCompileError(kind: .voidVariable(value)) }
    public static func recursiveValueType(_ value: String) -> LilaCompileError { LilaCompileError(kind: .recursiveValueType(value)) }
    public static func cannotRedefineBuiltInTypespec(_ value: String) -> LilaCompileError { LilaCompileError(kind: .cannotRedefineBuiltInTypespec(value)) }
    public static func circularTypespec(_ value: String) -> LilaCompileError { LilaCompileError(kind: .circularTypespec(value)) }
    public static func undefinedTypespec(_ value: String) -> LilaCompileError { LilaCompileError(kind: .undefinedTypespec(value)) }
    public static func expectedTypespec(_ value: String) -> LilaCompileError { LilaCompileError(kind: .expectedTypespec(value)) }
    public static func typespecUsedAsConcreteType(_ value: String) -> LilaCompileError { LilaCompileError(kind: .typespecUsedAsConcreteType(value)) }
    public static func cannotImplementSealedTypespec(typespec: String, type: String) -> LilaCompileError { LilaCompileError(kind: .cannotImplementSealedTypespec(typespec: typespec, type: type)) }
    public static func cannotImplementUnionTypespec(typespec: String) -> LilaCompileError { LilaCompileError(kind: .cannotImplementUnionTypespec(typespec: typespec)) }
    public static func duplicateConformance(type: String, typespec: String) -> LilaCompileError { LilaCompileError(kind: .duplicateConformance(type: type, typespec: typespec)) }
    public static func conflictingConformance(type: String, typespec: String, reason: String) -> LilaCompileError { LilaCompileError(kind: .conflictingConformance(type: type, typespec: typespec, reason: reason)) }
    public static func conformanceViolation(type: String, typespec: String, reason: String) -> LilaCompileError { LilaCompileError(kind: .conformanceViolation(type: type, typespec: typespec, reason: reason)) }
    public static func constraintNotSatisfied(type: String, constraint: String, param: String) -> LilaCompileError { LilaCompileError(kind: .constraintNotSatisfied(type: type, constraint: constraint, param: param)) }
    public static func duplicateTypeParameter(_ value: String) -> LilaCompileError { LilaCompileError(kind: .duplicateTypeParameter(value)) }
    public static func genericArgumentCountMismatch(name: String, expected: Int, actual: Int) -> LilaCompileError { LilaCompileError(kind: .genericArgumentCountMismatch(name: name, expected: expected, actual: actual)) }
    public static func cannotInferTypeArgument(param: String, target: String) -> LilaCompileError { LilaCompileError(kind: .cannotInferTypeArgument(param: param, target: target)) }
    public static var selfTypeOutsideTypeContext: LilaCompileError { LilaCompileError(kind: .selfTypeOutsideTypeContext) }
    public static func undefinedAssociatedType(type: String, member: String) -> LilaCompileError { LilaCompileError(kind: .undefinedAssociatedType(type: type, member: member)) }
    public static func cannotRedefineBuiltInOperator(type: String, op: String) -> LilaCompileError { LilaCompileError(kind: .cannotRedefineBuiltInOperator(type: type, op: op)) }
    public static func invalidOperatorDeclaration(_ value: String) -> LilaCompileError { LilaCompileError(kind: .invalidOperatorDeclaration(value)) }
    public static var anonymousBehavioralConstraintNotAllowed: LilaCompileError { LilaCompileError(kind: .anonymousBehavioralConstraintNotAllowed) }
    public static func genericRecursionLimitExceeded(_ value: String) -> LilaCompileError { LilaCompileError(kind: .genericRecursionLimitExceeded(value)) }
    public static func comptimeArgumentRequired(param: String, target: String) -> LilaCompileError { LilaCompileError(kind: .comptimeArgumentRequired(param: param, target: target)) }
    public static func invalidComptimeArgument(param: String, expected: String, actual: String) -> LilaCompileError { LilaCompileError(kind: .invalidComptimeArgument(param: param, expected: expected, actual: actual)) }
    public static func invalidComptimeParameter(name: String, reason: String) -> LilaCompileError { LilaCompileError(kind: .invalidComptimeParameter(name: name, reason: reason)) }
    public static func invalidMatchTarget(_ value: String) -> LilaCompileError { LilaCompileError(kind: .invalidMatchTarget(value)) }
    public static func invalidMatchVariant(union: String, variant: String) -> LilaCompileError { LilaCompileError(kind: .invalidMatchVariant(union: union, variant: variant)) }
    public static func matchVariantArityMismatch(variant: String, expected: Int, actual: Int) -> LilaCompileError { LilaCompileError(kind: .matchVariantArityMismatch(variant: variant, expected: expected, actual: actual)) }
    public static func nonExhaustiveMatch(union: String, missing: [String]) -> LilaCompileError { LilaCompileError(kind: .nonExhaustiveMatch(union: union, missing: missing)) }
    public static func unreachableMatchArm(pattern: String) -> LilaCompileError { LilaCompileError(kind: .unreachableMatchArm(pattern: pattern)) }
    public static func ambiguousVariant(variant: String, unions: [String]) -> LilaCompileError { LilaCompileError(kind: .ambiguousVariant(variant: variant, unions: unions)) }
    public static func duplicateVariant(union: String, variant: String) -> LilaCompileError { LilaCompileError(kind: .duplicateVariant(union: union, variant: variant)) }
    public static func missingVariantField(union: String, variant: String, field: String) -> LilaCompileError { LilaCompileError(kind: .missingVariantField(union: union, variant: variant, field: field)) }
    public static func unknownVariantField(union: String, variant: String, field: String) -> LilaCompileError { LilaCompileError(kind: .unknownVariantField(union: union, variant: variant, field: field)) }
    public static func sideEffectNotPermitted(operation: String, required: String, allowed: String) -> LilaCompileError { LilaCompileError(kind: .sideEffectNotPermitted(operation: operation, required: required, allowed: allowed)) }
    public static func pureViolation(reason: String) -> LilaCompileError { LilaCompileError(kind: .pureViolation(reason: reason)) }
    public static func methodExceedsObjectEffects(object: String, member: String, memberEffects: String, objectEffects: String) -> LilaCompileError { LilaCompileError(kind: .methodExceedsObjectEffects(object: object, member: member, memberEffects: memberEffects, objectEffects: objectEffects)) }
    public static func comptimeError(_ value: String) -> LilaCompileError { LilaCompileError(kind: .comptimeError(value)) }
    public static func comptimeCircularDependency(_ cycle: [String]) -> LilaCompileError { LilaCompileError(kind: .comptimeCircularDependency(cycle)) }
    public static func comptimeLimitExceeded(_ value: String) -> LilaCompileError { LilaCompileError(kind: .comptimeLimitExceeded(value)) }
    public static func comptimeUnsupportedOperation(_ value: String) -> LilaCompileError { LilaCompileError(kind: .comptimeUnsupportedOperation(value)) }
    public static func comptimeOnlyTypeUsedAtRuntime(_ value: String) -> LilaCompileError { LilaCompileError(kind: .comptimeOnlyTypeUsedAtRuntime(value)) }
    public static func invalidAnnotation(_ value: String) -> LilaCompileError { LilaCompileError(kind: .invalidAnnotation(value)) }
    public static func moduleNotFound(_ value: String) -> LilaCompileError { LilaCompileError(kind: .moduleNotFound(value)) }
    public static func multipleEntryFiles(_ value: [String]) -> LilaCompileError { LilaCompileError(kind: .multipleEntryFiles(value)) }
    public static var noEntryFile: LilaCompileError { LilaCompileError(kind: .noEntryFile) }
    public static func reservedModuleName(_ value: String) -> LilaCompileError { LilaCompileError(kind: .reservedModuleName(value)) }
    public static func privateFileLevelModule(_ value: String) -> LilaCompileError { LilaCompileError(kind: .privateFileLevelModule(value)) }
    public static func fileprivateNotAllowed(_ value: String) -> LilaCompileError { LilaCompileError(kind: .fileprivateNotAllowed(value)) }
    public static func moduleVisibilityConflict(module: String) -> LilaCompileError { LilaCompileError(kind: .moduleVisibilityConflict(module: module)) }
    public static func nameShadowsModule(name: String, module: String) -> LilaCompileError { LilaCompileError(kind: .nameShadowsModule(name: name, module: module)) }
    public static func invalidOpenPath(_ value: String) -> LilaCompileError { LilaCompileError(kind: .invalidOpenPath(value)) }
    public static func invalidOpenItem(module: String, item: String) -> LilaCompileError { LilaCompileError(kind: .invalidOpenItem(module: module, item: item)) }
    public static var publicOpenNotAllowedInScope: LilaCompileError { LilaCompileError(kind: .publicOpenNotAllowedInScope) }
    public static func circularReexport(_ value: [String]) -> LilaCompileError { LilaCompileError(kind: .circularReexport(value)) }
    public static func inaccessibleModule(_ value: String) -> LilaCompileError { LilaCompileError(kind: .inaccessibleModule(value)) }
    public static func inaccessibleDeclaration(_ value: String) -> LilaCompileError { LilaCompileError(kind: .inaccessibleDeclaration(value)) }
    public static func publicSignatureExposesLessVisibleType(declaration: String, type: String) -> LilaCompileError { LilaCompileError(kind: .publicSignatureExposesLessVisibleType(declaration: declaration, type: type)) }
    public static func intrinsicRestrictedToStdlib(_ value: String) -> LilaCompileError { LilaCompileError(kind: .intrinsicRestrictedToStdlib(value)) }
    public static func ambiguousName(name: String, candidates: [String]) -> LilaCompileError { LilaCompileError(kind: .ambiguousName(name: name, candidates: candidates)) }
    public static func circularConstant(_ value: [String]) -> LilaCompileError { LilaCompileError(kind: .circularConstant(value)) }
    public static func moduleLevelVarNotSupported(_ value: String) -> LilaCompileError { LilaCompileError(kind: .moduleLevelVarNotSupported(value)) }
    public static func moduleInsideFunction(_ value: String) -> LilaCompileError { LilaCompileError(kind: .moduleInsideFunction(value)) }
    public static func moduleUsedAsValue(_ value: String) -> LilaCompileError { LilaCompileError(kind: .moduleUsedAsValue(value)) }
    public static func moduleUsedAsType(_ value: String) -> LilaCompileError { LilaCompileError(kind: .moduleUsedAsType(value)) }
    public static func invalidArrayLiteral(_ value: String) -> LilaCompileError { LilaCompileError(kind: .invalidArrayLiteral(value)) }
    public static func invalidSubscript(_ value: String) -> LilaCompileError { LilaCompileError(kind: .invalidSubscript(value)) }
    public static func pointerError(_ value: String) -> LilaCompileError { LilaCompileError(kind: .pointerError(value)) }
    public static func isolationError(_ value: String) -> LilaCompileError { LilaCompileError(kind: .isolationError(value)) }
    public static func uninitializedField(type: String, field: String) -> LilaCompileError { LilaCompileError(kind: .uninitializedField(type: type, field: field)) }
    public static func selfUsedBeforeInit(type: String, uninitializedField: String) -> LilaCompileError { LilaCompileError(kind: .selfUsedBeforeInit(type: type, uninitializedField: uninitializedField)) }
    public static func invalidInvocation(_ value: String) -> LilaCompileError { LilaCompileError(kind: .invalidInvocation(value)) }
    public static func invocationNotStaticallyUnique(_ value: String) -> LilaCompileError { LilaCompileError(kind: .invocationNotStaticallyUnique(value)) }
    public static func tryOutsideResultFunction(enclosingReturnType: String?) -> LilaCompileError { LilaCompileError(kind: .tryOutsideResultFunction(enclosingReturnType: enclosingReturnType)) }
    public static func tryNonResultOperand(actual: String) -> LilaCompileError { LilaCompileError(kind: .tryNonResultOperand(actual: actual)) }
    public static func tryErrorTypeMismatch(expected: String, actual: String) -> LilaCompileError { LilaCompileError(kind: .tryErrorTypeMismatch(expected: expected, actual: actual)) }
    public static func whereDeclNotAllowed(kind: String) -> LilaCompileError { LilaCompileError(kind: .whereDeclNotAllowed(kind: kind)) }
    public static func whereDeclConflictsWithEnclosing(name: String, enclosing: String) -> LilaCompileError { LilaCompileError(kind: .whereDeclConflictsWithEnclosing(name: name, enclosing: enclosing)) }
    public static func whereDeclConflictsWithParameter(name: String, param: String, enclosing: String) -> LilaCompileError { LilaCompileError(kind: .whereDeclConflictsWithParameter(name: name, param: param, enclosing: enclosing)) }
    public static func cannotInferWhereParamType(funcName: String, paramName: String) -> LilaCompileError { LilaCompileError(kind: .cannotInferWhereParamType(funcName: funcName, paramName: paramName)) }
    public static func cannotInferWhereReturnType(funcName: String) -> LilaCompileError { LilaCompileError(kind: .cannotInferWhereReturnType(funcName: funcName)) }
    public static func conflictingInferredType(funcName: String, subject: String, first: String, second: String) -> LilaCompileError { LilaCompileError(kind: .conflictingInferredType(funcName: funcName, subject: subject, first: first, second: second)) }
    public static func whereExceedsEnclosingEffects(funcName: String, enclosing: String, declared: String, allowed: String) -> LilaCompileError { LilaCompileError(kind: .whereExceedsEnclosingEffects(funcName: funcName, enclosing: enclosing, declared: declared, allowed: allowed)) }
    public static func cannotCaptureLocalVariable(name: String, whereContext: String) -> LilaCompileError { LilaCompileError(kind: .cannotCaptureLocalVariable(name: name, whereContext: whereContext)) }
    public static func synchronizedObjectError(_ value: String) -> LilaCompileError { LilaCompileError(kind: .synchronizedObjectError(value)) }
    public static func strictnessNotAllowed(_ value: String) -> LilaCompileError { LilaCompileError(kind: .strictnessNotAllowed(value)) }
    public static func strictnessUnusedLocal(name: String) -> LilaCompileError { LilaCompileError(kind: .strictnessUnusedLocal(name: name)) }
    public static func strictnessUnusedParameter(name: String, callable: String) -> LilaCompileError { LilaCompileError(kind: .strictnessUnusedParameter(name: name, callable: callable)) }
    public static func strictnessUnusedOpen(description: String) -> LilaCompileError { LilaCompileError(kind: .strictnessUnusedOpen(description: description)) }
    public static func strictnessUnnecessaryMutability(target: String, reason: String) -> LilaCompileError { LilaCompileError(kind: .strictnessUnnecessaryMutability(target: target, reason: reason)) }
    public static func strictnessMissingDocumentation(kind: String, name: String) -> LilaCompileError { LilaCompileError(kind: .strictnessMissingDocumentation(kind: kind, name: name)) }
    public static var strictnessTryForbidden: LilaCompileError { LilaCompileError(kind: .strictnessTryForbidden) }
    public static func strictnessDiscardedResult(type: String) -> LilaCompileError { LilaCompileError(kind: .strictnessDiscardedResult(type: type)) }
    public static func strictnessUnexaminedResult(reason: String) -> LilaCompileError { LilaCompileError(kind: .strictnessUnexaminedResult(reason: reason)) }
    public static func strictnessImplicitNewtypeConversion(from: String, to: String) -> LilaCompileError { LilaCompileError(kind: .strictnessImplicitNewtypeConversion(from: from, to: to)) }
    public static func strictnessMissingSideEffects(target: String, detail: String) -> LilaCompileError { LilaCompileError(kind: .strictnessMissingSideEffects(target: target, detail: detail)) }
    public static func unknownAllowWarning(id: String, validIDs: [String]) -> LilaCompileError { LilaCompileError(kind: .unknownAllowWarning(id: id, validIDs: validIDs)) }
    public static func allowRenamedWarning(id: String, to: String) -> LilaCompileError { LilaCompileError(kind: .allowRenamedWarning(id: id, to: to)) }
    public static func allowErrorOnlyDiagnostic(id: String) -> LilaCompileError { LilaCompileError(kind: .allowErrorOnlyDiagnostic(id: id)) }
    public static func allowNotAllowed(_ value: String) -> LilaCompileError { LilaCompileError(kind: .allowNotAllowed(value)) }
    public static func closureError(_ value: String) -> LilaCompileError { LilaCompileError(kind: .closureError(value)) }
    public static func pureReadConditionViolation(_ value: String) -> LilaCompileError { LilaCompileError(kind: .pureReadConditionViolation(value)) }
    public static func missingReturn(function: String, expectedReturnType: String) -> LilaCompileError { LilaCompileError(kind: .missingReturn(function: function, expectedReturnType: expectedReturnType)) }

    public var description: String {
        LilaDiagnosticFormatting.canonicalMessage(rawDescription)
    }

    private var rawDescription: String {
        switch kind {
        case .undefinedVariable(let name):
            return "compile error: undefined variable '\(LilaDiagnosticFormatting.displayName(name))'"
        case .duplicateVariable(let name):
            return "compile error: variable '\(LilaDiagnosticFormatting.displayName(name))' has already been declared in this scope"
        case .duplicateDeclaration(let name):
            return "compile error: '\(name)' has already been declared in this scope"
        case .duplicateMember(let type, let member):
            return "compile error: duplicate member '\(member)' in '\(type)'"
        case .duplicateParameter(let name):
            return "compile error: duplicate parameter name '\(name)'"
        case .duplicateArgumentLabel(let type, let label):
            return "compile error: duplicate argument label '\(label)' in constructor for '\(type)'"
        case .positionalArgumentAfterLabeled(let previousLabel, let expectedParam):
            if let expectedParam {
                return "compile error: Positional argument cannot follow labeled argument '\(previousLabel)'; label this argument as '\(expectedParam): ...'."
            }
            return "compile error: Positional argument cannot follow labeled argument '\(previousLabel)'."
        case .outOfOrderArgumentLabel(let label, let expectedBefore):
            return "compile error: Labeled argument '\(label)' is out of order; expected declaration order ('\(label)' before '\(expectedBefore)')."
        case .unknownArgumentLabel(let callable, let label):
            return "compile error: Function '\(LilaDiagnosticFormatting.callableDisplayName(callable))' has no parameter named '\(label)'."
        case .duplicateCallArgumentLabel(_, let label):
            return "compile error: Duplicate labeled argument '\(label)'."
        case .defaultedParameterPassedPositionally(let param):
            return "compile error: Parameter '\(param)' has a default value and must be passed with its label ('\(param): <expr>') or omitted."
        case .missingRequiredArgument(let param, let callable):
            return "compile error: Missing required argument for parameter '\(param)' of '\(LilaDiagnosticFormatting.callableDisplayName(callable))'."
        case .labeledArgumentOnFunctionValue(let functionType, _):
            return "compile error: Labeled arguments are not supported when calling a function value of type '\(functionType)'."
        case .disallowedDefaultParameter(let context, _):
            return "compile error: Default parameter values are not allowed on \(context)."
        case .defaultValueReferencesParamOrSelf(let param, let referenced):
            if referenced == "self" {
                return "compile error: Default value for parameter '\(param)' cannot reference 'self'."
            }
            return "compile error: Default value for parameter '\(param)' cannot reference parameter '\(referenced)' or 'self'."
        case .cannotAssignToImmutableVariable(let name):
            return "compile error: cannot assign to immutable variable '\(LilaDiagnosticFormatting.displayName(name))'"
        case .undefinedFunction(let name):
            let display = LilaDiagnosticFormatting.callableDisplayName(name)
            return display == "unknown function"
                ? "compile error: undefined function"
                : "compile error: undefined function '\(display)'"
        case .undefinedType(let name):
            return "compile error: undefined type '\(LilaDiagnosticFormatting.displayName(name))'"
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
                "compile error: cannot infer type argument for parameter '\(param)' of '\(LilaDiagnosticFormatting.callableDisplayName(target))'"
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
            return "compile error: generic instantiation recursion limit exceeded for '\(LilaDiagnosticFormatting.displayName(name))'"
        case .comptimeArgumentRequired(let param, let target):
            let displayTarget = LilaDiagnosticFormatting.callableDisplayName(target)
            return
                "compile error: compile-time parameter '\(param)' of '\(displayTarget)' cannot be inferred and must be supplied explicitly (e.g. '\(displayTarget)<...>(...)')"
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
                "compile error: side effect '\(required)' in \(operation) is not permitted by '@effects(\(allowed))'"
        case .pureViolation(let reason):
            return "compile error: @pure violation: \(reason)"
        case .methodExceedsObjectEffects(
            let object, let member, let memberEffects, let objectEffects):
            return
                "compile error: '\(object).\(member)' declares '@effects(\(memberEffects))', exceeding object's '@effects(\(objectEffects))'"
        case .comptimeError(let msg):
            return "compile error: \(msg)"
        case .comptimeCircularDependency(let cycle):
            return "compile error: Circular dependency while evaluating comptime condition: \(cycle.joined(separator: " -> "))"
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
                "compile error: 'where' declaration '\(name)' cannot have the same name as enclosing callable '\(LilaDiagnosticFormatting.callableDisplayName(enclosing))'"
        case .whereDeclConflictsWithParameter(let name, let param, let enclosing):
            return
                "compile error: 'where' declaration '\(name)' conflicts with parameter '\(param)' of enclosing callable '\(LilaDiagnosticFormatting.callableDisplayName(enclosing))'"
        case .cannotInferWhereParamType(let funcName, let paramName):
            return
                "compile error: cannot infer type for parameter '\(paramName)' of 'where' function '\(LilaDiagnosticFormatting.callableDisplayName(funcName))'; add an explicit type annotation or call it with a concrete argument"
        case .cannotInferWhereReturnType(let funcName):
            return
                "compile error: cannot infer return type for 'where' function '\(LilaDiagnosticFormatting.callableDisplayName(funcName))'; add an explicit return type"
        case .conflictingInferredType(let funcName, let subject, let first, let second):
            return
                "compile error: conflicting inferred types for \(subject) in 'where' function '\(LilaDiagnosticFormatting.callableDisplayName(funcName))': '\(first)' vs '\(second)'"
        case .whereExceedsEnclosingEffects(let funcName, let enclosing, let declared, let allowed):
            return
                "compile error: 'where' function '\(LilaDiagnosticFormatting.callableDisplayName(funcName))' requires '@effects(\(declared))', exceeding enclosing '\(LilaDiagnosticFormatting.callableDisplayName(enclosing))' bound '@effects(\(allowed))'"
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
            return "compile error: [unusedParameter] unused parameter '\(LilaDiagnosticFormatting.displayName(name))' in '\(LilaDiagnosticFormatting.callableDisplayName(callable))'"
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
            return "compile error: [missingEffects] '\(target)' \(detail)"
        case .unknownAllowWarning(let id, let validIDs):
            return "compile error: unknown diagnostic ID '\(id)' in '@allow(...)'; valid warning IDs: \(validIDs.joined(separator: ", "))"
        case .allowRenamedWarning(let id, let to):
            return "compile error: '\(id)' was renamed to '\(to)'; use '@allow(\(to))'"
        case .allowErrorOnlyDiagnostic(let id):
            return "compile error: '\(id)' is an error-only diagnostic and cannot be suppressed with '@allow(...)'"
        case .allowNotAllowed(let message):
            return "compile error: \(message)"
        case .closureError(let message):
            return "compile error: \(message)"
        case .pureReadConditionViolation(let message):
            return "compile error: \(message)"
        case .missingReturn(let function, let expectedReturnType):
            return
                "compile error: missing return in '\(LilaDiagnosticFormatting.callableDisplayName(function))' expected to return '\(expectedReturnType)'"
        }
    }
}

// MARK: - Diagnostic Formatting Helpers

/// Canonical user-facing name rendering for compiler diagnostics.
/// Strips synthetic variable/function suffixes and decodes internal mangled type
/// spellings so messages never leak implementation-only identifiers.
enum LilaDiagnosticFormatting {
    static func displayName(_ raw: String) -> String {
        if raw.isEmpty { return raw }
        if raw.hasPrefix("fn#") { return "unknown function" }
        let withoutFileprivate = raw.replacingOccurrences(of: "\\b__fp\\d+\\.", with: "", options: .regularExpression)
        let withoutFresh = stripFreshSuffix(withoutFileprivate)
        if withoutFresh.hasPrefix("$__iter_coll") { return "loop collection" }
        if withoutFresh.hasPrefix("$__iter_range") { return "range" }
        if withoutFresh.hasPrefix("$__iter_len") { return "collection length" }
        if withoutFresh.hasPrefix("$__iter_idx") { return "loop index" }
        if withoutFresh.hasPrefix("$__for_iter_lock") { return "iterated collection" }
        if withoutFresh.hasPrefix("$__iter") { return "iterator" }
        if withoutFresh.hasPrefix("$__keep") { return "temporary value" }
        if withoutFresh.hasPrefix("$__tuple_destructure") { return "tuple value" }
        if withoutFresh.hasPrefix("$__tuple_item") { return "tuple element" }
        if withoutFresh.hasPrefix("__inv_meta") { return "invocation" }
        if withoutFresh.hasPrefix("__stmt_closure_") {
            let tail = withoutFresh.dropFirst("__stmt_closure_".count)
            if let last = tail.split(separator: "_").last, !last.isEmpty {
                return String(last)
            }
            return "closure"
        }
        if withoutFresh.hasPrefix("__op_"), let op = operatorDisplay(fromMangledMethod: withoutFresh) {
            return op
        }
        return LilaType.displayName(forStoredTypeName: withoutFresh)
    }

    static func callableDisplayName(_ raw: String) -> String {
        if raw.hasPrefix("fn#") { return "unknown function" }
        let withoutFresh = stripFreshSuffix(raw)
        let sanitized = displayName(withoutFresh)
        let components = sanitized.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if components.count >= 3 {
            // Synthetic where-module functions are stored as `enclosing.where.helper`.
            if let idx = components.firstIndex(of: "where"), idx + 2 == components.count {
                return "\(components[idx - 1]).\(components[idx + 1])"
            }
        }
        return sanitized
    }

    static func stripFreshSuffix(_ raw: String) -> String {
        guard let hash = raw.lastIndex(of: "#") else { return raw }
        let suffix = raw[raw.index(after: hash)...]
        guard !suffix.isEmpty, suffix.allSatisfy(\.isASCII) else { return raw }
        let isLegacyNumeric = suffix.allSatisfy(\.isNumber)
        let isScopedHash = suffix.split(separator: "_", omittingEmptySubsequences: false).count == 2
            && suffix.split(separator: "_")[0].allSatisfy { $0.isHexDigit }
            && suffix.split(separator: "_")[1].allSatisfy(\.isNumber)
        guard isLegacyNumeric || isScopedHash else { return raw }
        return String(raw[..<hash])
    }

    private static func operatorDisplay(fromMangledMethod raw: String) -> String? {
        let body = raw.dropFirst("__op_".count)
        for op in LilaOperatorSymbol.allCases {
            let prefix = "\(op.mangledName)_"
            if body.hasPrefix(prefix) {
                let arity = body.dropFirst(prefix.count)
                if arity == "1" || arity == "2" {
                    return "operator \(op.rawValue)"
                }
            }
        }
        return nil
    }

    static func canonicalMessage(_ message: String) -> String {
        // Defensive net for any diagnostic payload assembled from internal names.
        // LILA identifiers cannot contain `$`, `#`, or `__op_`/`__mono` markers, so
        // rewriting these patterns never changes a user-chosen name.
        var result = message
        let freshSuffix = "(?:#(?:[0-9a-fA-F]+_)?\\d+)?"
        let replacements: [(String, String)] = [
            ("\\b__stmt_closure_\\d+_([A-Za-z_][A-Za-z0-9_]*)", "$1"),
            ("\\b__stmt_closure_([A-Za-z_][A-Za-z0-9_]*)#(?:[0-9a-fA-F]+_)?\\d+\\b", "$1"),
            ("\\$__for_iter_lock\(freshSuffix)", "iterated collection"),
            ("\\$__iter_coll\(freshSuffix)", "loop collection"),
            ("\\$__iter_range\(freshSuffix)", "range"),
            ("\\$__iter_len\(freshSuffix)", "collection length"),
            ("\\$__iter_idx\(freshSuffix)", "loop index"),
            ("\\$__iter\(freshSuffix)", "iterator"),
            ("\\$__tuple_destructure\(freshSuffix)", "tuple value"),
            ("\\$__tuple_item\(freshSuffix)", "tuple element"),
            ("\\$__keep\(freshSuffix)", "temporary value"),
            ("\\b__inv_meta\(freshSuffix)", "invocation"),
            ("\\b__op_add_[12]\\b", "operator +"),
            ("\\b__op_sub_[12]\\b", "operator -"),
            ("\\b__op_mul_[12]\\b", "operator *"),
            ("\\b__op_div_[12]\\b", "operator /"),
            ("\\b__op_idiv_[12]\\b", "operator div"),
            ("\\b__op_mod_[12]\\b", "operator mod"),
            ("\\b__op_concat_[12]\\b", "operator ++"),
            ("\\b__op_eq_[12]\\b", "operator =="),
            ("\\b__op_neq_[12]\\b", "operator !="),
            ("\\b__op_lt_[12]\\b", "operator <"),
            ("\\b__op_lte_[12]\\b", "operator <="),
            ("\\b__op_gt_[12]\\b", "operator >"),
            ("\\b__op_gte_[12]\\b", "operator >="),
            ("\\b__op_shl_[12]\\b", "operator shl"),
            ("\\b__op_shr_[12]\\b", "operator shr"),
            ("\\b__op_bitand_[12]\\b", "operator bitAnd"),
            ("\\b__op_bitor_[12]\\b", "operator bitOr"),
            ("\\b__op_bitxor_[12]\\b", "operator bitXor"),
            ("\\b__op_bitnot_[12]\\b", "operator bitNot"),
            ("\\b__op_not_[12]\\b", "operator not"),
            ("\\bfn#\\d+\\b", "unknown function"),
            ("\\b__fp\\d+\\.", ""),
            ("\\b([A-Za-z_][A-Za-z0-9_]*)#(?:[0-9a-fA-F]+_)?\\d+\\b", "$1"),
        ]
        for (pattern, replacement) in replacements {
            result = result.replacingOccurrences(
                of: pattern,
                with: replacement,
                options: .regularExpression
            )
        }
        return decodeEmbeddedMangledTypes(in: result)
    }

    private static func decodeEmbeddedMangledTypes(in input: String) -> String {
        var result = input
        var searchStart = result.startIndex
        while true {
            let nextMarker = ["__mono<", "__Tuple<"].compactMap {
                result.range(of: $0, range: searchStart..<result.endIndex)
            }.min { $0.lowerBound < $1.lowerBound }
            guard let markerRange = nextMarker else { break }
            var start = markerRange.lowerBound
            if !result[markerRange.lowerBound...].hasPrefix("__Tuple<") {
                while start > result.startIndex {
                    let prev = result.index(before: start)
                    let ch = result[prev]
                    if ch.isLetter || ch.isNumber || ch == "_" || ch == "." {
                        start = prev
                    } else {
                        break
                    }
                }
            }
            var depth = 0
            var end = markerRange.upperBound
            var foundEnd = false
            while end < result.endIndex {
                let ch = result[end]
                if ch == "<" {
                    depth += 1
                } else if ch == ">" {
                    depth -= 1
                    if depth == 0 {
                        end = result.index(after: end)
                        foundEnd = true
                        break
                    }
                }
                end = result.index(after: end)
            }
            guard foundEnd else { break }
            let raw = String(result[start..<end])
            let decoded = LilaType.displayName(forStoredTypeName: raw)
            result.replaceSubrange(start..<end, with: decoded)
            searchStart = result.index(start, offsetBy: decoded.count)
        }
        return result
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
            "cannot \(isWrite ? "mutate" : "read") '\(LilaDiagnosticFormatting.displayName(pathRootName))' while \(isExclusive ? "exclusive mutable" : "read-only") borrow '\(LilaDiagnosticFormatting.displayName(ownerVarName))' is in scope"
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

    public static func pureReadConditionChannelClone(receiverType: String, context: String, fixHint: String) -> LilaCompileError {
        .pureReadConditionViolation("cannot call 'clone' on channel endpoint '\(receiverType)' inside \(context); \(fixHint)")
    }

    public static func pureReadConditionGlobalsWrite(operation: String, required: String, context: String, fixHint: String) -> LilaCompileError {
        .pureReadConditionViolation("cannot perform \(operation) (requires '@effects(\(required))') inside \(context); \(fixHint)")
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

