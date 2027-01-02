// TypeCheckerAndCheckDeltaDTOs.swift
//
// Type-checker metadata, checked declaration definitions, scope, snapshot, and check-delta DTOs.

import Foundation

// MARK: - DTO Records

struct LilaCacheLilaTypeCheckerAccessPathDTO: Codable, Equatable, Hashable, Sendable {
    let rootScopeDepth: Int
    let rootName: String
    let fields: [String]
}

indirect enum LilaCacheLilaTypeCheckerBorrowLockModeDTO: Codable, Equatable, Hashable, Sendable {
    case read
    case exclusive
}

struct LilaCacheLilaTypeCheckerProvenanceRootDTO: Codable, Equatable, Hashable, Sendable {
    let path: LilaCacheLilaTypeCheckerAccessPathDTO
    let mode: LilaCacheLilaTypeCheckerBorrowLockModeDTO
    let originatesFromOwnedOrDirectSource: Bool
}

struct LilaCacheLilaTypeCheckerTwoComponentProvenanceDTO: Codable, Equatable, Hashable, Sendable {
    let inherited: [LilaCacheLilaTypeCheckerProvenanceRootDTO]
    let cursorLocks: [LilaCacheLilaTypeCheckerProvenanceRootDTO]
}

struct LilaCacheLilaTypeCheckerUnannotatedWhereHelperUsageDTO: Codable, Equatable, Hashable, Sendable {
    let usedEffects: LilaCacheLilaEffectSetDTO
    let violatesPurity: Bool
    let invokedEffectAgnosticRequirement: Bool
}

struct LilaCacheLilaTypeCheckerTopLevelLetComptimeInfoDTO: Codable, Equatable, Hashable, Sendable {
    let isComptimeEvaluable: Bool
    let disallowedEffects: LilaCacheLilaEffectSetDTO
    let loweredDecl: LilaCacheLilaStmtDTO?
}

struct LilaCacheLilaTypeCheckerTemplateStrictnessAggregateDTO: Codable, Equatable, Hashable, Sendable {
    let displayName: String
    let annotations: LilaCacheLilaAnnotationsDTO
    let level: LilaCacheLilaStrictnessLevelDTO
    let isSingleExprBody: Bool
    let isExempt: Bool
    let paramNames: [String]
    let readParams: Set<String>
    let mutatedParams: Set<String>
    let isMutatingMethod: Bool
    let objectName: String?
    let requiresMutatingViaTypespec: Bool
    let didMutateSelf: Bool
    let usedEffects: LilaCacheLilaEffectSetDTO
    let violatesPurity: Bool
    let invokedEffectAgnosticRequirement: Bool
    let specializationCount: Int
    let allowedWarnings: UInt32
}

struct LilaCacheLilaCompileWarningDTO: Codable, Equatable, Hashable, Sendable {
    let message: String
    let span: LilaCacheSourceSpanDTO?
}

struct LilaCacheOperatorKeyDTO: Codable, Equatable, Hashable, Sendable {
    let op: LilaCacheLilaOperatorSymbolDTO
    let arity: Int
}

struct LilaCacheIsolationOriginDTO: Codable, Equatable, Hashable, Sendable {
    let objectName: String
    let fieldName: String
    let pathDescription: String
}

struct LilaCacheInvocationArgDescriptorDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheLilaTypeDTO
    let access: String
    let isMutable: Bool
    let isTransferred: Bool
}

struct LilaCacheInvocationDescriptorDTO: Codable, Equatable, Hashable, Sendable {
    let targetCanonicalName: String
    let targetDisplayName: String
    let args: [LilaCacheInvocationArgDescriptorDTO]
    let returnType: LilaCacheLilaTypeDTO
    let annotations: LilaCacheLilaAnnotationsDTO
    let effectiveEffects: LilaCacheLilaEffectSetDTO
    let containsLocalAccess: Bool
}

indirect enum LilaCacheInvocationOriginDTO: Codable, Equatable, Hashable, Sendable {
    case unique(LilaCacheInvocationDescriptorDTO)
    case unknown(reason: String)
}

struct LilaCacheCheckedVarBindingDTO: Codable, Equatable, Hashable, Sendable {
    let type: LilaCacheLilaTypeDTO
    let isMutable: Bool
    let localOrigin: LilaCacheLilaTypeCheckerAccessPathDTO?
    let localProvenance: LilaCacheLilaTypeCheckerTwoComponentProvenanceDTO
    let isolationOrigin: LilaCacheIsolationOriginDTO?
    let invocationOrigin: LilaCacheInvocationOriginDTO?
    let containsLocalAccess: Bool
    let derivedThroughLink: Bool
    let isAbstractComptimeInvocation: Bool
    let isTakeParam: Bool
    let isAutoBorrowedReadOnlyParam: Bool
    let isWhereComptimeConst: Bool
    let comptimeMatchConstExpr: LilaCacheLilaExprDTO?
    let comptimeMatchReflectType: LilaCacheLilaTypeDTO?
    let comptimeMatchVMValueID: Int?
}

struct LilaCacheCheckedFunctionSigDTO: Codable, Equatable, Hashable, Sendable {
    let annotations: LilaCacheLilaAnnotationsDTO
    let isComptime: Bool
    let canonicalName: String
    let callGraphID: String
    let typeParams: [LilaCacheLilaTypeParamDTO]
    let params: [LilaCacheLilaParamDTO]
    let returnType: LilaCacheLilaTypeDTO
    let isSingleExprBody: Bool
    let isUnannotatedWhereHelper: Bool
    let rawBody: [LilaCacheLilaStmtDTO]?
    let rawWhereDecls: [LilaCacheLilaStmtDTO]?
    let comptimeBody: [LilaCacheLilaStmtDTO]?
    let definingScopeDepth: Int
    let staticOwnerName: String?
    let staticOwnerType: LilaCacheLilaTypeDTO?
}

enum LilaCacheUnboxedCallableKindDTO: String, Codable, Equatable, Hashable, Sendable {
    case closure
    case functionItem
}

struct LilaCacheCheckedUnboxedCallableInfoDTO: Codable, Equatable, Hashable, Sendable {
    let kind: LilaCacheUnboxedCallableKindDTO
    let tier: CallableTier
    let callTargetCanonicalName: String
    let takesSelf: Bool
    let params: [LilaCacheLilaFunctionParamDTO]
    let returnType: LilaCacheLilaTypeDTO
    let effects: LilaCacheLilaEffectSetDTO
    let annotations: LilaCacheLilaAnnotationsDTO
    let captureFieldMutabilities: [Bool]
}

struct LilaCacheCheckedStructDefDTO: Codable, Equatable, Hashable, Sendable {
    let isLocal: Bool
    let name: String
    let typeParams: [LilaCacheLilaTypeParamDTO]
    let conformances: [LilaCacheLilaTypespecRefDTO]
    let fields: [LilaCacheLilaStructFieldDTO]
    let deinitBody: [LilaCacheLilaStmtDTO]?
    let deinitEffects: LilaCacheLilaEffectSetDTO
    let definingScopeDepth: Int
    let isIsolatedWhereType: Bool
    let callableInfo: LilaCacheCheckedUnboxedCallableInfoDTO?
}

struct LilaCacheCheckedUnionDefDTO: Codable, Equatable, Hashable, Sendable {
    let annotations: LilaCacheLilaAnnotationsDTO
    let name: String
    let callGraphID: String
    let typeParams: [LilaCacheLilaTypeParamDTO]
    let conformances: [LilaCacheLilaTypespecRefDTO]
    let associatedTypes: [String: LilaCacheLilaTypeDTO]
    let variants: [LilaCacheLilaUnionVariantDTO]
    let methods: [String: LilaCacheLilaObjectMethodDTO]
    let staticMethods: [String: LilaCacheLilaObjectMethodDTO]
    let operators: [LilaCacheOperatorKeyDTO: LilaCacheLilaOperatorDeclDTO]
    let rawMethods: [LilaCacheLilaObjectMethodDTO]
    let rawOperators: [LilaCacheLilaOperatorDeclDTO]
    let definingScopeDepth: Int
    let isBuiltIn: Bool
    let isIsolatedWhereType: Bool
}

struct LilaCacheCheckedObjectDefDTO: Codable, Equatable, Hashable, Sendable {
    let annotations: LilaCacheLilaAnnotationsDTO
    let isLocal: Bool
    let isSynchronized: Bool
    let isIsolated: Bool
    let name: String
    let callGraphID: String
    let typeParams: [LilaCacheLilaTypeParamDTO]
    let conformances: [LilaCacheLilaTypespecRefDTO]
    let associatedTypes: [String: LilaCacheLilaTypeDTO]
    let fields: [LilaCacheLilaObjectFieldDTO]
    let initializer: LilaCacheLilaObjectInitDTO?
    let deinitDecl: LilaCacheLilaObjectDeinitDTO?
    let methods: [String: LilaCacheLilaObjectMethodDTO]
    let staticMethods: [String: LilaCacheLilaObjectMethodDTO]
    let operators: [LilaCacheOperatorKeyDTO: LilaCacheLilaOperatorDeclDTO]
    let rawMethods: [LilaCacheLilaObjectMethodDTO]
    let rawOperators: [LilaCacheLilaOperatorDeclDTO]
    let whereDecls: [LilaCacheLilaStmtDTO]
    let definingScopeDepth: Int
}

struct LilaCacheCheckedNewtypeDefDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let immediateUnderlying: LilaCacheLilaTypeDTO
    let baseRuntimeType: LilaCacheLilaTypeDTO
    let conformances: [LilaCacheLilaTypespecRefDTO]
}

struct LilaCacheCheckedTypespecDefDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let isBuiltIn: Bool
    let isSealed: Bool
    let typeParams: [LilaCacheLilaTypeParamDTO]
    let permittedTypes: Set<String>?
    let body: LilaCacheLilaTypespecExprDTO?
}

struct LilaCacheCheckedGenericAliasDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let typeParams: [LilaCacheLilaTypeParamDTO]
    let target: LilaCacheLilaTypeDTO
}

struct LilaCacheCheckedGenericFunctionAliasDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let canonicalName: String
    let aliasTypeParams: [LilaCacheLilaTypeParamDTO]
    let targetFunction: LilaCacheCheckedFunctionSigDTO
    let targetTypeArgs: [LilaCacheLilaTypeDTO]
}

struct LilaCacheLilaTypeScopeDTO: Codable, Equatable, Hashable, Sendable {
    let variables: [String: LilaCacheCheckedVarBindingDTO]
    let functions: [String: LilaCacheCheckedFunctionSigDTO]
    let functionAliases: [String: LilaCacheCheckedFunctionSigDTO]
    let structs: [String: LilaCacheCheckedStructDefDTO]
    let unions: [String: LilaCacheCheckedUnionDefDTO]
    let objects: [String: LilaCacheCheckedObjectDefDTO]
    let newtypes: [String: LilaCacheCheckedNewtypeDefDTO]
    let typeAliases: [String: LilaCacheLilaTypeDTO]
    let typespecs: [String: LilaCacheCheckedTypespecDefDTO]
    let typespecAliases: [String: String]
    let genericAliases: [String: LilaCacheCheckedGenericAliasDTO]
    let genericFunctionAliases: [String: LilaCacheCheckedGenericFunctionAliasDTO]
}

struct LilaCacheLilaCachedReferenceSetsDTO: Codable, Equatable, Hashable, Sendable {
    let vars: Set<String>
    let calls: Set<String>
}

struct LilaCacheLilaStdlibResolvedConstEntryDTO: Codable, Equatable, Hashable, Sendable {
    let canonicalName: String
    let stmt: LilaCacheLilaStmtDTO
}

struct LilaCacheLilaStdlibResolvedOtherEntryDTO: Codable, Equatable, Hashable, Sendable {
    let canonicalName: String?
    let moduleID: Int
    let strictness: LilaCacheLilaStrictnessLevelDTO
    let stmt: LilaCacheLilaStmtDTO
}

struct LilaCacheLilaStdlibResolutionSnapshotDTO: Codable, Equatable, Hashable, Sendable {
    let stdlibTree: LilaCacheLilaModuleTreeDTO
    let stdlibNodePrefixes: [Int: String]
    let stdlibTopModuleIDs: [Int]
    let moduleConstStmts: [LilaCacheLilaStdlibResolvedConstEntryDTO]
    let otherDeclStmts: [LilaCacheLilaStdlibResolvedOtherEntryDTO]
    let canonicalAliasTargets: [String: String]
    let stdlibCanonicalNames: Set<String>
    let funcReferencesByCanonical: [String: LilaCacheLilaCachedReferenceSetsDTO]
    let nominalReferencesByCanonical: [String: LilaCacheLilaCachedReferenceSetsDTO]
    let resolutionWarnings: [LilaCacheLilaCompileWarningDTO]
    let usedWherePrefixes: Set<String>
    let declStrictness: [String: LilaCacheLilaStrictnessLevelDTO]
    let declAllowedWarnings: [String: UInt32]
    let deferredResolutionContexts: [Int: LilaCacheDeferredResolutionContextDTO]
    let nextDeferredContextID: Int
    let deferredComptimeModules: Set<Int>
}

struct LilaCacheLilaCachedDeclEntryDTO: Codable, Equatable, Hashable, Sendable {
    let loweredStmt: LilaCacheLilaStmtDTO?
    let delta: LilaCacheLilaCachedCheckDeltaDTO
}

struct LilaCacheLilaAdaptsSummaryDTO: Codable, Equatable, Hashable, Sendable {
    let effectiveEffects: LilaCacheLilaEffectSetDTO
    let mutatedParamIndices: [Int]
    let mutatesSelf: Bool
    let bodyMutatedParamIndices: [Int]
    let bodyMutatesSelf: Bool
    let originDescriptions: [String]
}

extension LilaAdaptsSummary {
    func toCacheDTO() -> LilaCacheLilaAdaptsSummaryDTO {
        LilaCacheLilaAdaptsSummaryDTO(
            effectiveEffects: effectiveEffects.toCacheDTO(),
            mutatedParamIndices: mutatedParamIndices.sorted(),
            mutatesSelf: mutatesSelf,
            bodyMutatedParamIndices: bodyMutatedParamIndices.sorted(),
            bodyMutatesSelf: bodyMutatesSelf,
            originDescriptions: originDescriptions.sorted()
        )
    }
}

extension LilaCacheLilaAdaptsSummaryDTO {
    func toModel() -> LilaAdaptsSummary {
        LilaAdaptsSummary(
            effectiveEffects: effectiveEffects.toModel(),
            mutatedParamIndices: Set(mutatedParamIndices),
            mutatesSelf: mutatesSelf,
            bodyMutatedParamIndices: Set(bodyMutatedParamIndices),
            bodyMutatesSelf: bodyMutatesSelf,
            originDescriptions: originDescriptions
        )
    }
}

struct LilaCacheLilaCachedTemplateStrictnessDeltaDTO: Codable, Equatable, Hashable, Sendable {
    let displayName: String
    let annotations: LilaCacheLilaAnnotationsDTO
    let level: LilaCacheLilaStrictnessLevelDTO
    let isSingleExprBody: Bool
    let isExempt: Bool
    let paramNames: [String]
    let isMutatingMethod: Bool
    let objectName: String?
    let requiresMutatingViaTypespec: Bool
    let specializationCountDelta: Int
    let readParamsAdded: Set<String>
    let mutatedParamsAdded: Set<String>
    let didMutateSelfAdded: Bool
    let usedEffectsAdded: LilaCacheLilaEffectSetDTO
    let violatesPurityAdded: Bool
    let invokedEffectAgnosticRequirementAdded: Bool
    let sawAdaptingOperationAdded: Bool
}

enum LilaCacheCheckedDefaultMethodKindDTO: Codable, Equatable, Hashable, Sendable {
    case instance(isMutating: Bool, isConsuming: Bool)
    case staticMethod
    case operatorRequirement(LilaOperatorSymbol, Int)
}

struct LilaCacheCheckedDefaultMethodDTO: Codable, Equatable, Hashable, Sendable {
    let specCanonicalName: String
    let memberName: String
    let kind: LilaCacheCheckedDefaultMethodKindDTO
    let isUnannotated: Bool
}

/// Persisted check-delta DTO. Compile errors are intentionally omitted from the
/// wire format; callers must check `LilaCachedCheckDelta.errorsAppended.isEmpty`
/// (via `makePersistableCacheDTO()`) before storing a delta.
struct LilaCacheLilaCachedCheckDeltaDTO: Codable, Equatable, Hashable, Sendable {
    let rootScopeChanges: LilaCacheLilaTypeScopeDTO?
    let nextUniqueIDMinimum: Int
    let instantiatedStructsChanges: [String: LilaCacheCheckedStructDefDTO]
    let instantiatedUnionsChanges: [String: LilaCacheCheckedUnionDefDTO]
    let instantiatedObjectsChanges: [String: LilaCacheCheckedObjectDefDTO]
    let localNominalUnionsChanges: [String: LilaCacheCheckedUnionDefDTO]
    let localNominalObjectsChanges: [String: LilaCacheCheckedObjectDefDTO]
    let methodReferenceSignaturesChanges: [String: LilaCacheCheckedFunctionSigDTO]
    let typespecDefaultHelpersChanges: [String: LilaCacheCheckedDefaultMethodDTO]
    let cachedMonoDeclsChanges: [String: LilaCacheLilaStmtDTO]
    let persistedNewtypesChanges: [String: LilaCacheCheckedNewtypeDefDTO]
    let instantiatedFunctionsChanges: [String: LilaCacheCheckedFunctionSigDTO]
    let comptimeFunctionsChanges: [String: LilaCacheCheckedFunctionSigDTO]
    let specializedInvocationParamsChanges: [String: [String: LilaCacheInvocationDescriptorDTO]]
    let specializedCallerEffectsChanges: [String: LilaCacheLilaEffectSetDTO]
    let comptimeInvocationLiteralsChanges: [String: LilaCacheInvocationDescriptorDTO]
    let cachedComptimeDeclsAppended: [LilaCacheLilaStmtDTO]
    let monomorphizedCallSpansChanges: [String: LilaCacheSourceSpanDTO]
    let monomorphizedTypeSpansChanges: [String: LilaCacheSourceSpanDTO]
    let objectWhereScopesChanges: [String: LilaCacheLilaTypeScopeDTO]
    let closureCounterMinimum: Int
    let capturedNestedFunctionCanonicalsAppended: [String]
    let unannotatedWhereHelperUsageChanges: [String: LilaCacheLilaTypeCheckerUnannotatedWhereHelperUsageDTO]
    let adaptsSummariesChanges: [String: LilaCacheLilaAdaptsSummaryDTO]
    let loweredFuncDeclsByCanonicalChanges: [String: LilaCacheLilaStmtDTO]
    let loweredTypeDeclsByCanonicalChanges: [String: LilaCacheLilaStmtDTO]
    let topLevelLetComptimeInfoChanges: [String: LilaCacheLilaTypeCheckerTopLevelLetComptimeInfoDTO]
    let whereLetComptimeDeclsChanges: [String: LilaCacheLilaStmtDTO]
    let templateStrictnessAggregatesChanges: [String: LilaCacheLilaCachedTemplateStrictnessDeltaDTO]
    let templateStrictnessOrderAppended: [String]
    let emittedMonoDeclsByDepthAppended: [Int: [LilaCacheLilaStmtDTO]]
    let genericMethodLoweredByOwnerChanges: [String: [String: LilaCacheLilaObjectMethodDTO]]
    let requiredInstantiationNames: [String]
    let warningsAppended: [LilaCacheLilaCompileWarningDTO]
}

// MARK: - Mapping Codecs

extension LilaTypeChecker.AccessPath {
    func toCacheDTO() -> LilaCacheLilaTypeCheckerAccessPathDTO {
        LilaCacheLilaTypeCheckerAccessPathDTO(
            rootScopeDepth: self.rootScopeDepth,
            rootName: self.rootName,
            fields: self.fields
        )
    }
}

extension LilaCacheLilaTypeCheckerAccessPathDTO {
    func toModel() -> LilaTypeChecker.AccessPath {
        LilaTypeChecker.AccessPath(
            rootScopeDepth: self.rootScopeDepth,
            rootName: self.rootName,
            fields: self.fields
        )
    }
}

extension LilaTypeChecker.BorrowLockMode {
    func toCacheDTO() -> LilaCacheLilaTypeCheckerBorrowLockModeDTO {
        switch self {
        case .read:
            return .read
        case .exclusive:
            return .exclusive
        }
    }
}

extension LilaCacheLilaTypeCheckerBorrowLockModeDTO {
    func toModel() -> LilaTypeChecker.BorrowLockMode {
        switch self {
        case .read:
            return .read
        case .exclusive:
            return .exclusive
        }
    }
}

extension LilaTypeChecker.ProvenanceRoot {
    func toCacheDTO() -> LilaCacheLilaTypeCheckerProvenanceRootDTO {
        LilaCacheLilaTypeCheckerProvenanceRootDTO(
            path: (self.path).toCacheDTO(),
            mode: (self.mode).toCacheDTO(),
            originatesFromOwnedOrDirectSource: self.originatesFromOwnedOrDirectSource
        )
    }
}

extension LilaCacheLilaTypeCheckerProvenanceRootDTO {
    func toModel() -> LilaTypeChecker.ProvenanceRoot {
        LilaTypeChecker.ProvenanceRoot(
            path: (self.path).toModel(),
            mode: (self.mode).toModel(),
            originatesFromOwnedOrDirectSource: self.originatesFromOwnedOrDirectSource
        )
    }
}

extension LilaTypeChecker.TwoComponentProvenance {
    func toCacheDTO() -> LilaCacheLilaTypeCheckerTwoComponentProvenanceDTO {
        LilaCacheLilaTypeCheckerTwoComponentProvenanceDTO(
            inherited: (self.inherited).map { __v449 in (__v449).toCacheDTO() },
            cursorLocks: (self.cursorLocks).map { __v450 in (__v450).toCacheDTO() }
        )
    }
}

extension LilaCacheLilaTypeCheckerTwoComponentProvenanceDTO {
    func toModel() -> LilaTypeChecker.TwoComponentProvenance {
        LilaTypeChecker.TwoComponentProvenance(
            inherited: (self.inherited).map { __v451 in (__v451).toModel() },
            cursorLocks: (self.cursorLocks).map { __v452 in (__v452).toModel() }
        )
    }
}

extension LilaTypeChecker.UnannotatedWhereHelperUsage {
    func toCacheDTO() -> LilaCacheLilaTypeCheckerUnannotatedWhereHelperUsageDTO {
        LilaCacheLilaTypeCheckerUnannotatedWhereHelperUsageDTO(
            usedEffects: (self.usedEffects).toCacheDTO(),
            violatesPurity: self.violatesPurity,
            invokedEffectAgnosticRequirement: self.invokedEffectAgnosticRequirement
        )
    }
}

extension LilaCacheLilaTypeCheckerUnannotatedWhereHelperUsageDTO {
    func toModel() -> LilaTypeChecker.UnannotatedWhereHelperUsage {
        LilaTypeChecker.UnannotatedWhereHelperUsage(
            usedEffects: (self.usedEffects).toModel(),
            violatesPurity: self.violatesPurity,
            invokedEffectAgnosticRequirement: self.invokedEffectAgnosticRequirement
        )
    }
}

extension LilaTypeChecker.TopLevelLetComptimeInfo {
    func toCacheDTO() -> LilaCacheLilaTypeCheckerTopLevelLetComptimeInfoDTO {
        LilaCacheLilaTypeCheckerTopLevelLetComptimeInfoDTO(
            isComptimeEvaluable: self.isComptimeEvaluable,
            disallowedEffects: (self.disallowedEffects).toCacheDTO(),
            loweredDecl: (self.loweredDecl).map { __v453 in (__v453).toCacheDTO() }
        )
    }
}

extension LilaCacheLilaTypeCheckerTopLevelLetComptimeInfoDTO {
    func toModel() -> LilaTypeChecker.TopLevelLetComptimeInfo {
        LilaTypeChecker.TopLevelLetComptimeInfo(
            isComptimeEvaluable: self.isComptimeEvaluable,
            disallowedEffects: (self.disallowedEffects).toModel(),
            loweredDecl: (self.loweredDecl).map { __v454 in (__v454).toModel() }
        )
    }
}

extension LilaTypeChecker.TemplateStrictnessAggregate {
    func toCacheDTO() -> LilaCacheLilaTypeCheckerTemplateStrictnessAggregateDTO {
        LilaCacheLilaTypeCheckerTemplateStrictnessAggregateDTO(
            displayName: self.displayName,
            annotations: (self.annotations).toCacheDTO(),
            level: (self.level).toCacheDTO(),
            isSingleExprBody: self.isSingleExprBody,
            isExempt: self.isExempt,
            paramNames: self.paramNames,
            readParams: self.readParams,
            mutatedParams: self.mutatedParams,
            isMutatingMethod: self.isMutatingMethod,
            objectName: self.objectName,
            requiresMutatingViaTypespec: self.requiresMutatingViaTypespec,
            didMutateSelf: self.didMutateSelf,
            usedEffects: (self.usedEffects).toCacheDTO(),
            violatesPurity: self.violatesPurity,
            invokedEffectAgnosticRequirement: self.invokedEffectAgnosticRequirement,
            specializationCount: self.specializationCount,
            allowedWarnings: self.allowedWarnings.rawValue
        )
    }
}

extension LilaCacheLilaTypeCheckerTemplateStrictnessAggregateDTO {
    func toModel() -> LilaTypeChecker.TemplateStrictnessAggregate {
        LilaTypeChecker.TemplateStrictnessAggregate(
            displayName: self.displayName,
            annotations: (self.annotations).toModel(),
            level: (self.level).toModel(),
            isSingleExprBody: self.isSingleExprBody,
            isExempt: self.isExempt,
            paramNames: self.paramNames,
            readParams: self.readParams,
            mutatedParams: self.mutatedParams,
            isMutatingMethod: self.isMutatingMethod,
            objectName: self.objectName,
            requiresMutatingViaTypespec: self.requiresMutatingViaTypespec,
            didMutateSelf: self.didMutateSelf,
            usedEffects: (self.usedEffects).toModel(),
            violatesPurity: self.violatesPurity,
            invokedEffectAgnosticRequirement: self.invokedEffectAgnosticRequirement,
            specializationCount: self.specializationCount,
            allowedWarnings: LilaAllowedWarnings(rawValue: self.allowedWarnings)
        )
    }
}

extension LilaCompileWarning {
    func toCacheDTO() -> LilaCacheLilaCompileWarningDTO {
        LilaCacheLilaCompileWarningDTO(
            message: self.message,
            span: (self.span).map { __v455 in (__v455).toCacheDTO() }
        )
    }
}

extension LilaCacheLilaCompileWarningDTO {
    func toModel() -> LilaCompileWarning {
        LilaCompileWarning(
            message: self.message,
            span: (self.span).map { __v456 in (__v456).toModel() }
        )
    }
}

extension OperatorKey {
    func toCacheDTO() -> LilaCacheOperatorKeyDTO {
        LilaCacheOperatorKeyDTO(
            op: (self.op).toCacheDTO(),
            arity: self.arity
        )
    }
}

extension LilaCacheOperatorKeyDTO {
    func toModel() -> OperatorKey {
        OperatorKey(
            op: (self.op).toModel(),
            arity: self.arity
        )
    }
}

extension IsolationOrigin {
    func toCacheDTO() -> LilaCacheIsolationOriginDTO {
        LilaCacheIsolationOriginDTO(
            objectName: self.objectName,
            fieldName: self.fieldName,
            pathDescription: self.pathDescription
        )
    }
}

extension LilaCacheIsolationOriginDTO {
    func toModel() -> IsolationOrigin {
        IsolationOrigin(
            objectName: self.objectName,
            fieldName: self.fieldName,
            pathDescription: self.pathDescription
        )
    }
}

extension InvocationArgDescriptor {
    func toCacheDTO() -> LilaCacheInvocationArgDescriptorDTO {
        LilaCacheInvocationArgDescriptorDTO(
            name: self.name,
            type: (self.type).toCacheDTO(),
            access: self.access,
            isMutable: self.isMutable,
            isTransferred: self.isTransferred
        )
    }
}

extension LilaCacheInvocationArgDescriptorDTO {
    func toModel() -> InvocationArgDescriptor {
        InvocationArgDescriptor(
            name: self.name,
            type: (self.type).toModel(),
            access: self.access,
            isMutable: self.isMutable,
            isTransferred: self.isTransferred
        )
    }
}

extension InvocationDescriptor {
    func toCacheDTO() -> LilaCacheInvocationDescriptorDTO {
        LilaCacheInvocationDescriptorDTO(
            targetCanonicalName: self.targetCanonicalName,
            targetDisplayName: self.targetDisplayName,
            args: (self.args).map { __v457 in (__v457).toCacheDTO() },
            returnType: (self.returnType).toCacheDTO(),
            annotations: (self.annotations).toCacheDTO(),
            effectiveEffects: (self.effectiveEffects).toCacheDTO(),
            containsLocalAccess: self.containsLocalAccess
        )
    }
}

extension LilaCacheInvocationDescriptorDTO {
    func toModel() -> InvocationDescriptor {
        InvocationDescriptor(
            targetCanonicalName: self.targetCanonicalName,
            targetDisplayName: self.targetDisplayName,
            args: (self.args).map { __v458 in (__v458).toModel() },
            returnType: (self.returnType).toModel(),
            annotations: (self.annotations).toModel(),
            effectiveEffects: (self.effectiveEffects).toModel(),
            containsLocalAccess: self.containsLocalAccess
        )
    }
}

extension InvocationOrigin {
    func toCacheDTO() -> LilaCacheInvocationOriginDTO {
        switch self {
        case .unique(let __p0):
            return .unique((__p0).toCacheDTO())
        case .unknown(reason: let __p0):
            return .unknown(reason: __p0)
        }
    }
}

extension LilaCacheInvocationOriginDTO {
    func toModel() -> InvocationOrigin {
        switch self {
        case .unique(let __p0):
            return .unique((__p0).toModel())
        case .unknown(reason: let __p0):
            return .unknown(reason: __p0)
        }
    }
}

extension CheckedVarBinding {
    func toCacheDTO() -> LilaCacheCheckedVarBindingDTO {
        LilaCacheCheckedVarBindingDTO(
            type: (self.type).toCacheDTO(),
            isMutable: self.isMutable,
            localOrigin: (self.localOrigin).map { __v459 in (__v459).toCacheDTO() },
            localProvenance: (self.localProvenance).toCacheDTO(),
            isolationOrigin: (self.isolationOrigin).map { __v460 in (__v460).toCacheDTO() },
            invocationOrigin: (self.invocationOrigin).map { __v461 in (__v461).toCacheDTO() },
            containsLocalAccess: self.containsLocalAccess,
            derivedThroughLink: self.derivedThroughLink,
            isAbstractComptimeInvocation: self.isAbstractComptimeInvocation,
            isTakeParam: self.isTakeParam,
            isAutoBorrowedReadOnlyParam: self.isAutoBorrowedReadOnlyParam,
            isWhereComptimeConst: self.isWhereComptimeConst,
            comptimeMatchConstExpr: (self.comptimeMatchConstExpr).map { __v462 in (__v462).toCacheDTO() },
            comptimeMatchReflectType: (self.comptimeMatchReflectType).map { __v463 in (__v463).toCacheDTO() },
            comptimeMatchVMValueID: self.comptimeMatchVMValueID
        )
    }
}

extension LilaCacheCheckedVarBindingDTO {
    func toModel() -> CheckedVarBinding {
        CheckedVarBinding(
            type: (self.type).toModel(),
            isMutable: self.isMutable,
            localOrigin: (self.localOrigin).map { __v464 in (__v464).toModel() },
            localProvenance: (self.localProvenance).toModel(),
            isolationOrigin: (self.isolationOrigin).map { __v465 in (__v465).toModel() },
            invocationOrigin: (self.invocationOrigin).map { __v466 in (__v466).toModel() },
            containsLocalAccess: self.containsLocalAccess,
            derivedThroughLink: self.derivedThroughLink,
            isAbstractComptimeInvocation: self.isAbstractComptimeInvocation,
            isTakeParam: self.isTakeParam,
            isAutoBorrowedReadOnlyParam: self.isAutoBorrowedReadOnlyParam,
            isWhereComptimeConst: self.isWhereComptimeConst,
            comptimeMatchConstExpr: (self.comptimeMatchConstExpr).map { __v467 in (__v467).toModel() },
            comptimeMatchReflectType: (self.comptimeMatchReflectType).map { __v468 in (__v468).toModel() },
            comptimeMatchVMValueID: self.comptimeMatchVMValueID
        )
    }
}

extension CheckedFunctionSig {
    func toCacheDTO() -> LilaCacheCheckedFunctionSigDTO {
        LilaCacheCheckedFunctionSigDTO(
            annotations: (self.annotations).toCacheDTO(),
            isComptime: self.isComptime,
            canonicalName: self.canonicalName,
            callGraphID: self.callGraphID,
            typeParams: (self.typeParams).map { __v469 in (__v469).toCacheDTO() },
            params: (self.params).map { __v470 in (__v470).toCacheDTO() },
            returnType: (self.returnType).toCacheDTO(),
            isSingleExprBody: self.isSingleExprBody,
            isUnannotatedWhereHelper: self.isUnannotatedWhereHelper,
            rawBody: (self.rawBody).map { __v471 in (__v471).map { __v472 in (__v472).toCacheDTO() } },
            rawWhereDecls: (self.rawWhereDecls).map { __v473 in (__v473).map { __v474 in (__v474).toCacheDTO() } },
            comptimeBody: (self.comptimeBody).map { __v475 in (__v475).map { __v476 in (__v476).toCacheDTO() } },
            definingScopeDepth: self.definingScopeDepth,
            staticOwnerName: self.staticOwnerName,
            staticOwnerType: (self.staticOwnerType).map { __v476 in (__v476).toCacheDTO() }
        )
    }
}

extension LilaCacheCheckedFunctionSigDTO {
    func toModel() -> CheckedFunctionSig {
        CheckedFunctionSig(
            annotations: (self.annotations).toModel(),
            isComptime: self.isComptime,
            canonicalName: self.canonicalName,
            callGraphID: self.callGraphID,
            typeParams: (self.typeParams).map { __v477 in (__v477).toModel() },
            params: (self.params).map { __v478 in (__v478).toModel() },
            returnType: (self.returnType).toModel(),
            isSingleExprBody: self.isSingleExprBody,
            isUnannotatedWhereHelper: self.isUnannotatedWhereHelper,
            rawBody: (self.rawBody).map { __v479 in (__v479).map { __v480 in (__v480).toModel() } },
            rawWhereDecls: (self.rawWhereDecls).map { __v481 in (__v481).map { __v482 in (__v482).toModel() } },
            comptimeBody: (self.comptimeBody).map { __v483 in (__v483).map { __v484 in (__v484).toModel() } },
            definingScopeDepth: self.definingScopeDepth,
            staticOwnerName: self.staticOwnerName,
            staticOwnerType: (self.staticOwnerType).map { __v484 in (__v484).toModel() }
        )
    }
}

extension UnboxedCallableKind {
    func toCacheDTO() -> LilaCacheUnboxedCallableKindDTO {
        switch self {
        case .closure: return .closure
        case .functionItem: return .functionItem
        }
    }
}

extension LilaCacheUnboxedCallableKindDTO {
    func toModel() -> UnboxedCallableKind {
        switch self {
        case .closure: return .closure
        case .functionItem: return .functionItem
        }
    }
}

extension CheckedUnboxedCallableInfo {
    func toCacheDTO() -> LilaCacheCheckedUnboxedCallableInfoDTO {
        LilaCacheCheckedUnboxedCallableInfoDTO(
            kind: kind.toCacheDTO(),
            tier: tier,
            callTargetCanonicalName: callTargetCanonicalName,
            takesSelf: takesSelf,
            params: params.map { LilaCacheLilaFunctionParamDTO(type: $0.type.toCacheDTO(), isTake: $0.isTake) },
            returnType: returnType.toCacheDTO(),
            effects: effects.toCacheDTO(),
            annotations: annotations.toCacheDTO(),
            captureFieldMutabilities: captureFieldMutabilities
        )
    }
}

extension LilaCacheCheckedUnboxedCallableInfoDTO {
    func toModel() -> CheckedUnboxedCallableInfo {
        CheckedUnboxedCallableInfo(
            kind: kind.toModel(),
            tier: tier,
            callTargetCanonicalName: callTargetCanonicalName,
            takesSelf: takesSelf,
            params: params.map { LilaFunctionParam(type: $0.type.toModel(), isTake: $0.isTake) },
            returnType: returnType.toModel(),
            effects: effects.toModel(),
            annotations: annotations.toModel(),
            captureFieldMutabilities: captureFieldMutabilities
        )
    }
}

extension CheckedStructDef {
    func toCacheDTO() -> LilaCacheCheckedStructDefDTO {
        LilaCacheCheckedStructDefDTO(
            isLocal: self.isLocal,
            name: self.name,
            typeParams: (self.typeParams).map { __v485 in (__v485).toCacheDTO() },
            conformances: (self.conformances).map { __v486 in (__v486).toCacheDTO() },
            fields: (self.fields).map { __v487 in (__v487).toCacheDTO() },
            deinitBody: (self.deinitBody).map { __v488 in (__v488).map { __v489 in (__v489).toCacheDTO() } },
            deinitEffects: (self.deinitEffects).toCacheDTO(),
            definingScopeDepth: self.definingScopeDepth,
            isIsolatedWhereType: self.isIsolatedWhereType,
            callableInfo: self.callableInfo?.toCacheDTO()
        )
    }
}

extension LilaCacheCheckedStructDefDTO {
    func toModel() -> CheckedStructDef {
        CheckedStructDef(
            isLocal: self.isLocal,
            name: self.name,
            typeParams: (self.typeParams).map { __v490 in (__v490).toModel() },
            conformances: (self.conformances).map { __v491 in (__v491).toModel() },
            fields: (self.fields).map { __v492 in (__v492).toModel() },
            deinitBody: (self.deinitBody).map { __v493 in (__v493).map { __v494 in (__v494).toModel() } },
            deinitEffects: (self.deinitEffects).toModel(),
            definingScopeDepth: self.definingScopeDepth,
            isIsolatedWhereType: self.isIsolatedWhereType,
            callableInfo: self.callableInfo?.toModel()
        )
    }
}

extension CheckedUnionDef {
    func toCacheDTO() -> LilaCacheCheckedUnionDefDTO {
        LilaCacheCheckedUnionDefDTO(
            annotations: (self.annotations).toCacheDTO(),
            name: self.name,
            callGraphID: self.callGraphID,
            typeParams: (self.typeParams).map { __v495 in (__v495).toCacheDTO() },
            conformances: (self.conformances).map { __v496 in (__v496).toCacheDTO() },
            associatedTypes: Dictionary(uniqueKeysWithValues: (self.associatedTypes).map { (__v497, __v498) in (__v497, (__v498).toCacheDTO()) }),
            variants: (self.variants).map { __v499 in (__v499).toCacheDTO() },
            methods: Dictionary(uniqueKeysWithValues: (self.methods).map { (__v500, __v501) in (__v500, (__v501).toCacheDTO()) }),
            staticMethods: Dictionary(uniqueKeysWithValues: (self.staticMethods).map { (__v500, __v501) in (__v500, (__v501).toCacheDTO()) }),
            operators: Dictionary(uniqueKeysWithValues: (self.operators).map { (__v502, __v503) in ((__v502).toCacheDTO(), (__v503).toCacheDTO()) }),
            rawMethods: (self.rawMethods).map { __v504 in (__v504).toCacheDTO() },
            rawOperators: (self.rawOperators).map { __v505 in (__v505).toCacheDTO() },
            definingScopeDepth: self.definingScopeDepth,
            isBuiltIn: self.isBuiltIn,
            isIsolatedWhereType: self.isIsolatedWhereType
        )
    }
}

extension LilaCacheCheckedUnionDefDTO {
    func toModel() -> CheckedUnionDef {
        CheckedUnionDef(
            annotations: (self.annotations).toModel(),
            name: self.name,
            callGraphID: self.callGraphID,
            typeParams: (self.typeParams).map { __v506 in (__v506).toModel() },
            conformances: (self.conformances).map { __v507 in (__v507).toModel() },
            associatedTypes: Dictionary(uniqueKeysWithValues: (self.associatedTypes).map { (__v508, __v509) in (__v508, (__v509).toModel()) }),
            variants: (self.variants).map { __v510 in (__v510).toModel() },
            methods: Dictionary(uniqueKeysWithValues: (self.methods).map { (__v511, __v512) in (__v511, (__v512).toModel()) }),
            staticMethods: Dictionary(uniqueKeysWithValues: (self.staticMethods).map { (__v511, __v512) in (__v511, (__v512).toModel()) }),
            operators: Dictionary(uniqueKeysWithValues: (self.operators).map { (__v513, __v514) in ((__v513).toModel(), (__v514).toModel()) }),
            rawMethods: (self.rawMethods).map { __v515 in (__v515).toModel() },
            rawOperators: (self.rawOperators).map { __v516 in (__v516).toModel() },
            definingScopeDepth: self.definingScopeDepth,
            isBuiltIn: self.isBuiltIn,
            isIsolatedWhereType: self.isIsolatedWhereType
        )
    }
}

extension CheckedObjectDef {
    func toCacheDTO() -> LilaCacheCheckedObjectDefDTO {
        LilaCacheCheckedObjectDefDTO(
            annotations: (self.annotations).toCacheDTO(),
            isLocal: self.isLocal,
            isSynchronized: self.isSynchronized,
            isIsolated: self.isIsolated,
            name: self.name,
            callGraphID: self.callGraphID,
            typeParams: (self.typeParams).map { __v517 in (__v517).toCacheDTO() },
            conformances: (self.conformances).map { __v518 in (__v518).toCacheDTO() },
            associatedTypes: Dictionary(uniqueKeysWithValues: (self.associatedTypes).map { (__v519, __v520) in (__v519, (__v520).toCacheDTO()) }),
            fields: (self.fields).map { __v521 in (__v521).toCacheDTO() },
            initializer: (self.initializer).map { __v522 in (__v522).toCacheDTO() },
            deinitDecl: (self.deinitDecl).map { __v523 in (__v523).toCacheDTO() },
            methods: Dictionary(uniqueKeysWithValues: (self.methods).map { (__v524, __v525) in (__v524, (__v525).toCacheDTO()) }),
            staticMethods: Dictionary(uniqueKeysWithValues: (self.staticMethods).map { (__v524, __v525) in (__v524, (__v525).toCacheDTO()) }),
            operators: Dictionary(uniqueKeysWithValues: (self.operators).map { (__v526, __v527) in ((__v526).toCacheDTO(), (__v527).toCacheDTO()) }),
            rawMethods: (self.rawMethods).map { __v528 in (__v528).toCacheDTO() },
            rawOperators: (self.rawOperators).map { __v529 in (__v529).toCacheDTO() },
            whereDecls: (self.whereDecls).map { __v530 in (__v530).toCacheDTO() },
            definingScopeDepth: self.definingScopeDepth
        )
    }
}

extension LilaCacheCheckedObjectDefDTO {
    func toModel() -> CheckedObjectDef {
        CheckedObjectDef(
            annotations: (self.annotations).toModel(),
            isLocal: self.isLocal,
            isSynchronized: self.isSynchronized,
            isIsolated: self.isIsolated,
            name: self.name,
            callGraphID: self.callGraphID,
            typeParams: (self.typeParams).map { __v531 in (__v531).toModel() },
            conformances: (self.conformances).map { __v532 in (__v532).toModel() },
            associatedTypes: Dictionary(uniqueKeysWithValues: (self.associatedTypes).map { (__v533, __v534) in (__v533, (__v534).toModel()) }),
            fields: (self.fields).map { __v535 in (__v535).toModel() },
            initializer: (self.initializer).map { __v536 in (__v536).toModel() },
            deinitDecl: (self.deinitDecl).map { __v537 in (__v537).toModel() },
            methods: Dictionary(uniqueKeysWithValues: (self.methods).map { (__v538, __v539) in (__v538, (__v539).toModel()) }),
            staticMethods: Dictionary(uniqueKeysWithValues: (self.staticMethods).map { (__v538, __v539) in (__v538, (__v539).toModel()) }),
            operators: Dictionary(uniqueKeysWithValues: (self.operators).map { (__v540, __v541) in ((__v540).toModel(), (__v541).toModel()) }),
            rawMethods: (self.rawMethods).map { __v542 in (__v542).toModel() },
            rawOperators: (self.rawOperators).map { __v543 in (__v543).toModel() },
            whereDecls: (self.whereDecls).map { __v544 in (__v544).toModel() },
            definingScopeDepth: self.definingScopeDepth
        )
    }
}

extension CheckedNewtypeDef {
    func toCacheDTO() -> LilaCacheCheckedNewtypeDefDTO {
        LilaCacheCheckedNewtypeDefDTO(
            name: self.name,
            immediateUnderlying: (self.immediateUnderlying).toCacheDTO(),
            baseRuntimeType: (self.baseRuntimeType).toCacheDTO(),
            conformances: (self.conformances).map { __v545 in (__v545).toCacheDTO() }
        )
    }
}

extension LilaCacheCheckedNewtypeDefDTO {
    func toModel() -> CheckedNewtypeDef {
        CheckedNewtypeDef(
            name: self.name,
            immediateUnderlying: (self.immediateUnderlying).toModel(),
            baseRuntimeType: (self.baseRuntimeType).toModel(),
            conformances: (self.conformances).map { __v546 in (__v546).toModel() }
        )
    }
}

extension CheckedTypespecDef {
    func toCacheDTO() -> LilaCacheCheckedTypespecDefDTO {
        LilaCacheCheckedTypespecDefDTO(
            name: self.name,
            isBuiltIn: self.isBuiltIn,
            isSealed: self.isSealed,
            typeParams: (self.typeParams).map { __v547 in (__v547).toCacheDTO() },
            permittedTypes: (self.permittedTypes).map { __v548 in __v548 },
            body: (self.body).map { __v549 in (__v549).toCacheDTO() }
        )
    }
}

extension LilaCacheCheckedTypespecDefDTO {
    func toModel() -> CheckedTypespecDef {
        CheckedTypespecDef(
            name: self.name,
            isBuiltIn: self.isBuiltIn,
            isSealed: self.isSealed,
            typeParams: (self.typeParams).map { __v550 in (__v550).toModel() },
            permittedTypes: (self.permittedTypes).map { __v551 in __v551 },
            body: (self.body).map { __v552 in (__v552).toModel() }
        )
    }
}

extension CheckedGenericAlias {
    func toCacheDTO() -> LilaCacheCheckedGenericAliasDTO {
        LilaCacheCheckedGenericAliasDTO(
            name: self.name,
            typeParams: (self.typeParams).map { __v553 in (__v553).toCacheDTO() },
            target: (self.target).toCacheDTO()
        )
    }
}

extension LilaCacheCheckedGenericAliasDTO {
    func toModel() -> CheckedGenericAlias {
        CheckedGenericAlias(
            name: self.name,
            typeParams: (self.typeParams).map { __v554 in (__v554).toModel() },
            target: (self.target).toModel()
        )
    }
}

extension CheckedGenericFunctionAlias {
    func toCacheDTO() -> LilaCacheCheckedGenericFunctionAliasDTO {
        LilaCacheCheckedGenericFunctionAliasDTO(
            name: self.name,
            canonicalName: self.canonicalName,
            aliasTypeParams: (self.aliasTypeParams).map { __v555 in (__v555).toCacheDTO() },
            targetFunction: (self.targetFunction).toCacheDTO(),
            targetTypeArgs: (self.targetTypeArgs).map { __v556 in (__v556).toCacheDTO() }
        )
    }
}

extension LilaCacheCheckedGenericFunctionAliasDTO {
    func toModel() -> CheckedGenericFunctionAlias {
        CheckedGenericFunctionAlias(
            name: self.name,
            canonicalName: self.canonicalName,
            aliasTypeParams: (self.aliasTypeParams).map { __v557 in (__v557).toModel() },
            targetFunction: (self.targetFunction).toModel(),
            targetTypeArgs: (self.targetTypeArgs).map { __v558 in (__v558).toModel() }
        )
    }
}

extension LilaTypeScope {
    func toCacheDTO() -> LilaCacheLilaTypeScopeDTO {
        LilaCacheLilaTypeScopeDTO(
            variables: Dictionary(uniqueKeysWithValues: self.variables.dictionary.map { (__v559, __v560) in (__v559, (__v560).toCacheDTO()) }),
            functions: Dictionary(uniqueKeysWithValues: self.functions.dictionary.map { (__v561, __v562) in (__v561, (__v562).toCacheDTO()) }),
            functionAliases: Dictionary(uniqueKeysWithValues: self.functionAliases.dictionary.map { (__v563, __v564) in (__v563, (__v564).toCacheDTO()) }),
            structs: Dictionary(uniqueKeysWithValues: self.structs.dictionary.map { (__v565, __v566) in (__v565, (__v566).toCacheDTO()) }),
            unions: Dictionary(uniqueKeysWithValues: self.unions.dictionary.map { (__v567, __v568) in (__v567, (__v568).toCacheDTO()) }),
            objects: Dictionary(uniqueKeysWithValues: self.objects.dictionary.map { (__v569, __v570) in (__v569, (__v570).toCacheDTO()) }),
            newtypes: Dictionary(uniqueKeysWithValues: self.newtypes.dictionary.map { (__v571, __v572) in (__v571, (__v572).toCacheDTO()) }),
            typeAliases: Dictionary(uniqueKeysWithValues: self.typeAliases.dictionary.map { (__v573, __v574) in (__v573, (__v574).toCacheDTO()) }),
            typespecs: Dictionary(uniqueKeysWithValues: self.typespecs.dictionary.map { (__v575, __v576) in (__v575, (__v576).toCacheDTO()) }),
            typespecAliases: self.typespecAliases.dictionary,
            genericAliases: Dictionary(uniqueKeysWithValues: self.genericAliases.dictionary.map { (__v577, __v578) in (__v577, (__v578).toCacheDTO()) }),
            genericFunctionAliases: Dictionary(uniqueKeysWithValues: self.genericFunctionAliases.dictionary.map { (__v579, __v580) in (__v579, (__v580).toCacheDTO()) })
        )
    }
}

extension LilaCacheLilaTypeScopeDTO {
    func toModel() -> LilaTypeScope {
        var result = LilaTypeScope()
        result.variables = LilaJournaledDictionary(.scopeVariables, Dictionary(uniqueKeysWithValues: (self.variables).map { (__v581, __v582) in (__v581, (__v582).toModel()) }))
        result.functions = LilaJournaledDictionary(.scopeFunctions, Dictionary(uniqueKeysWithValues: (self.functions).map { (__v583, __v584) in (__v583, (__v584).toModel()) }))
        result.functionAliases = LilaJournaledDictionary(.scopeFunctionAliases, Dictionary(uniqueKeysWithValues: (self.functionAliases).map { (__v585, __v586) in (__v585, (__v586).toModel()) }))
        result.structs = LilaJournaledDictionary(.scopeStructs, Dictionary(uniqueKeysWithValues: (self.structs).map { (__v587, __v588) in (__v587, (__v588).toModel()) }))
        result.unions = LilaJournaledDictionary(.scopeUnions, Dictionary(uniqueKeysWithValues: (self.unions).map { (__v589, __v590) in (__v589, (__v590).toModel()) }))
        result.objects = LilaJournaledDictionary(.scopeObjects, Dictionary(uniqueKeysWithValues: (self.objects).map { (__v591, __v592) in (__v591, (__v592).toModel()) }))
        result.newtypes = LilaJournaledDictionary(.scopeNewtypes, Dictionary(uniqueKeysWithValues: (self.newtypes).map { (__v593, __v594) in (__v593, (__v594).toModel()) }))
        result.typeAliases = LilaJournaledDictionary(.scopeTypeAliases, Dictionary(uniqueKeysWithValues: (self.typeAliases).map { (__v595, __v596) in (__v595, (__v596).toModel()) }))
        result.typespecs = LilaJournaledDictionary(.scopeTypespecs, Dictionary(uniqueKeysWithValues: (self.typespecs).map { (__v597, __v598) in (__v597, (__v598).toModel()) }))
        result.typespecAliases = LilaJournaledDictionary(.scopeTypespecAliases, self.typespecAliases)
        result.genericAliases = LilaJournaledDictionary(.scopeGenericAliases, Dictionary(uniqueKeysWithValues: (self.genericAliases).map { (__v599, __v600) in (__v599, (__v600).toModel()) }))
        result.genericFunctionAliases = LilaJournaledDictionary(.scopeGenericFunctionAliases, Dictionary(uniqueKeysWithValues: (self.genericFunctionAliases).map { (__v601, __v602) in (__v601, (__v602).toModel()) }))
        return result
    }
}

extension LilaCachedReferenceSets {
    func toCacheDTO() -> LilaCacheLilaCachedReferenceSetsDTO {
        LilaCacheLilaCachedReferenceSetsDTO(
            vars: self.vars,
            calls: self.calls
        )
    }
}

extension LilaCacheLilaCachedReferenceSetsDTO {
    func toModel() -> LilaCachedReferenceSets {
        LilaCachedReferenceSets(
            vars: self.vars,
            calls: self.calls
        )
    }
}

extension LilaStdlibResolvedConstEntry {
    func toCacheDTO() -> LilaCacheLilaStdlibResolvedConstEntryDTO {
        LilaCacheLilaStdlibResolvedConstEntryDTO(
            canonicalName: self.canonicalName,
            stmt: (self.stmt).toCacheDTO()
        )
    }
}

extension LilaCacheLilaStdlibResolvedConstEntryDTO {
    func toModel() -> LilaStdlibResolvedConstEntry {
        LilaStdlibResolvedConstEntry(
            canonicalName: self.canonicalName,
            stmt: (self.stmt).toModel()
        )
    }
}

extension LilaStdlibResolvedOtherEntry {
    func toCacheDTO() -> LilaCacheLilaStdlibResolvedOtherEntryDTO {
        LilaCacheLilaStdlibResolvedOtherEntryDTO(
            canonicalName: self.canonicalName,
            moduleID: self.moduleID,
            strictness: (self.strictness).toCacheDTO(),
            stmt: (self.stmt).toCacheDTO()
        )
    }
}

extension LilaCacheLilaStdlibResolvedOtherEntryDTO {
    func toModel() -> LilaStdlibResolvedOtherEntry {
        LilaStdlibResolvedOtherEntry(
            canonicalName: self.canonicalName,
            moduleID: self.moduleID,
            strictness: (self.strictness).toModel(),
            stmt: (self.stmt).toModel()
        )
    }
}

extension LilaStdlibResolutionSnapshot {
    func toCacheDTO() -> LilaCacheLilaStdlibResolutionSnapshotDTO {
        LilaCacheLilaStdlibResolutionSnapshotDTO(
            stdlibTree: (self.stdlibTree).toCacheDTO(),
            stdlibNodePrefixes: self.stdlibNodePrefixes,
            stdlibTopModuleIDs: self.stdlibTopModuleIDs,
            moduleConstStmts: (self.moduleConstStmts).map { __v603 in (__v603).toCacheDTO() },
            otherDeclStmts: (self.otherDeclStmts).map { __v604 in (__v604).toCacheDTO() },
            canonicalAliasTargets: self.canonicalAliasTargets,
            stdlibCanonicalNames: self.stdlibCanonicalNames,
            funcReferencesByCanonical: Dictionary(uniqueKeysWithValues: (self.funcReferencesByCanonical).map { (__v605, __v606) in (__v605, (__v606).toCacheDTO()) }),
            nominalReferencesByCanonical: Dictionary(uniqueKeysWithValues: (self.nominalReferencesByCanonical).map { (__v607, __v608) in (__v607, (__v608).toCacheDTO()) }),
            resolutionWarnings: (self.resolutionWarnings).map { __v609 in (__v609).toCacheDTO() },
            usedWherePrefixes: self.usedWherePrefixes,
            declStrictness: Dictionary(uniqueKeysWithValues: (self.declStrictness).map { (__v610, __v611) in (__v610, (__v611).toCacheDTO()) }),
            declAllowedWarnings: Dictionary(uniqueKeysWithValues: self.declAllowedWarnings.map { ($0.key, $0.value.rawValue) }),
            deferredResolutionContexts: Dictionary(uniqueKeysWithValues: (self.deferredResolutionContexts).map { (__v612, __v613) in (__v612, (__v613).toCacheDTO()) }),
            nextDeferredContextID: self.nextDeferredContextID,
            deferredComptimeModules: self.deferredComptimeModules
        )
    }
}

extension LilaCacheLilaStdlibResolutionSnapshotDTO {
    func toModel() -> LilaStdlibResolutionSnapshot {
        LilaStdlibResolutionSnapshot(
            stdlibTree: (self.stdlibTree).toModel(),
            stdlibNodePrefixes: self.stdlibNodePrefixes,
            stdlibTopModuleIDs: self.stdlibTopModuleIDs,
            moduleConstStmts: (self.moduleConstStmts).map { __v614 in (__v614).toModel() },
            otherDeclStmts: (self.otherDeclStmts).map { __v615 in (__v615).toModel() },
            canonicalAliasTargets: self.canonicalAliasTargets,
            stdlibCanonicalNames: self.stdlibCanonicalNames,
            funcReferencesByCanonical: Dictionary(uniqueKeysWithValues: (self.funcReferencesByCanonical).map { (__v616, __v617) in (__v616, (__v617).toModel()) }),
            nominalReferencesByCanonical: Dictionary(uniqueKeysWithValues: (self.nominalReferencesByCanonical).map { (__v618, __v619) in (__v618, (__v619).toModel()) }),
            resolutionWarnings: (self.resolutionWarnings).map { __v620 in (__v620).toModel() },
            usedWherePrefixes: self.usedWherePrefixes,
            declStrictness: Dictionary(uniqueKeysWithValues: (self.declStrictness).map { (__v621, __v622) in (__v621, (__v622).toModel()) }),
            declAllowedWarnings: Dictionary(uniqueKeysWithValues: self.declAllowedWarnings.map { ($0.key, LilaAllowedWarnings(rawValue: $0.value)) }),
            deferredResolutionContexts: Dictionary(uniqueKeysWithValues: (self.deferredResolutionContexts).map { (__v623, __v624) in (__v623, (__v624).toModel()) }),
            nextDeferredContextID: self.nextDeferredContextID,
            deferredComptimeModules: self.deferredComptimeModules
        )
    }
}

extension LilaCachedDeclEntry {
    func toCacheDTO() -> LilaCacheLilaCachedDeclEntryDTO {
        LilaCacheLilaCachedDeclEntryDTO(
            loweredStmt: (self.loweredStmt).map { __v625 in (__v625).toCacheDTO() },
            delta: (self.delta).toCacheDTO()
        )
    }
}

extension LilaCacheLilaCachedDeclEntryDTO {
    func toModel() -> LilaCachedDeclEntry {
        LilaCachedDeclEntry(
            loweredStmt: (self.loweredStmt).map { __v626 in (__v626).toModel() },
            delta: (self.delta).toModel()
        )
    }
}

extension LilaCachedTemplateStrictnessDelta {
    func toCacheDTO() -> LilaCacheLilaCachedTemplateStrictnessDeltaDTO {
        LilaCacheLilaCachedTemplateStrictnessDeltaDTO(
            displayName: self.displayName,
            annotations: (self.annotations).toCacheDTO(),
            level: (self.level).toCacheDTO(),
            isSingleExprBody: self.isSingleExprBody,
            isExempt: self.isExempt,
            paramNames: self.paramNames,
            isMutatingMethod: self.isMutatingMethod,
            objectName: self.objectName,
            requiresMutatingViaTypespec: self.requiresMutatingViaTypespec,
            specializationCountDelta: self.specializationCountDelta,
            readParamsAdded: self.readParamsAdded,
            mutatedParamsAdded: self.mutatedParamsAdded,
            didMutateSelfAdded: self.didMutateSelfAdded,
            usedEffectsAdded: (self.usedEffectsAdded).toCacheDTO(),
            violatesPurityAdded: self.violatesPurityAdded,
            invokedEffectAgnosticRequirementAdded: self.invokedEffectAgnosticRequirementAdded,
            sawAdaptingOperationAdded: self.sawAdaptingOperationAdded
        )
    }
}

extension LilaCacheLilaCachedTemplateStrictnessDeltaDTO {
    func toModel() -> LilaCachedTemplateStrictnessDelta {
        LilaCachedTemplateStrictnessDelta(
            displayName: self.displayName,
            annotations: (self.annotations).toModel(),
            level: (self.level).toModel(),
            isSingleExprBody: self.isSingleExprBody,
            isExempt: self.isExempt,
            paramNames: self.paramNames,
            isMutatingMethod: self.isMutatingMethod,
            objectName: self.objectName,
            requiresMutatingViaTypespec: self.requiresMutatingViaTypespec,
            specializationCountDelta: self.specializationCountDelta,
            readParamsAdded: self.readParamsAdded,
            mutatedParamsAdded: self.mutatedParamsAdded,
            didMutateSelfAdded: self.didMutateSelfAdded,
            usedEffectsAdded: (self.usedEffectsAdded).toModel(),
            violatesPurityAdded: self.violatesPurityAdded,
            invokedEffectAgnosticRequirementAdded: self.invokedEffectAgnosticRequirementAdded,
            sawAdaptingOperationAdded: self.sawAdaptingOperationAdded
        )
    }
}

extension CheckedDefaultMethod {
    func toCacheDTO() -> LilaCacheCheckedDefaultMethodDTO {
        let kindDTO: LilaCacheCheckedDefaultMethodKindDTO
        switch kind {
        case .instance(let isMutating, let isConsuming):
            kindDTO = .instance(isMutating: isMutating, isConsuming: isConsuming)
        case .staticMethod:
            kindDTO = .staticMethod
        case .operatorRequirement(let op, let arity):
            kindDTO = .operatorRequirement(op, arity)
        }
        return LilaCacheCheckedDefaultMethodDTO(
            specCanonicalName: specCanonicalName,
            memberName: memberName,
            kind: kindDTO,
            isUnannotated: isUnannotated
        )
    }
}

extension LilaCacheCheckedDefaultMethodDTO {
    func toModel() -> CheckedDefaultMethod {
        let kindModel: CheckedDefaultMethod.Kind
        switch kind {
        case .instance(let isMutating, let isConsuming):
            kindModel = .instance(isMutating: isMutating, isConsuming: isConsuming)
        case .staticMethod:
            kindModel = .staticMethod
        case .operatorRequirement(let op, let arity):
            kindModel = .operatorRequirement(op, arity)
        }
        return CheckedDefaultMethod(
            specCanonicalName: specCanonicalName,
            memberName: memberName,
            kind: kindModel,
            isUnannotated: isUnannotated
        )
    }
}

extension LilaCachedCheckDelta {
    func toCacheDTO() -> LilaCacheLilaCachedCheckDeltaDTO {
        LilaCacheLilaCachedCheckDeltaDTO(
            rootScopeChanges: (self.rootScopeChanges).map { __v627 in (__v627).toCacheDTO() },
            nextUniqueIDMinimum: self.nextUniqueIDMinimum,
            instantiatedStructsChanges: Dictionary(uniqueKeysWithValues: (self.instantiatedStructsChanges).map { (__v628, __v629) in (__v628, (__v629).toCacheDTO()) }),
            instantiatedUnionsChanges: Dictionary(uniqueKeysWithValues: (self.instantiatedUnionsChanges).map { (__v630, __v631) in (__v630, (__v631).toCacheDTO()) }),
            instantiatedObjectsChanges: Dictionary(uniqueKeysWithValues: (self.instantiatedObjectsChanges).map { (__v632, __v633) in (__v632, (__v633).toCacheDTO()) }),
            localNominalUnionsChanges: Dictionary(uniqueKeysWithValues: self.localNominalUnionsChanges.map { ($0.key, $0.value.toCacheDTO()) }),
            localNominalObjectsChanges: Dictionary(uniqueKeysWithValues: self.localNominalObjectsChanges.map { ($0.key, $0.value.toCacheDTO()) }),
            methodReferenceSignaturesChanges: Dictionary(uniqueKeysWithValues: self.methodReferenceSignaturesChanges.map { ($0.key, $0.value.toCacheDTO()) }),
            typespecDefaultHelpersChanges: Dictionary(uniqueKeysWithValues: self.typespecDefaultHelpersChanges.map { ($0.key, $0.value.toCacheDTO()) }),
            cachedMonoDeclsChanges: Dictionary(uniqueKeysWithValues: (self.cachedMonoDeclsChanges).map { (__v634, __v635) in (__v634, (__v635).toCacheDTO()) }),
            persistedNewtypesChanges: Dictionary(uniqueKeysWithValues: (self.persistedNewtypesChanges).map { (__v636, __v637) in (__v636, (__v637).toCacheDTO()) }),
            instantiatedFunctionsChanges: Dictionary(uniqueKeysWithValues: (self.instantiatedFunctionsChanges).map { (__v638, __v639) in (__v638, (__v639).toCacheDTO()) }),
            comptimeFunctionsChanges: Dictionary(uniqueKeysWithValues: (self.comptimeFunctionsChanges).map { (__v640, __v641) in (__v640, (__v641).toCacheDTO()) }),
            specializedInvocationParamsChanges: Dictionary(uniqueKeysWithValues: (self.specializedInvocationParamsChanges).map { (__v642, __v643) in (__v642, Dictionary(uniqueKeysWithValues: (__v643).map { (__v644, __v645) in (__v644, (__v645).toCacheDTO()) })) }),
            specializedCallerEffectsChanges: Dictionary(uniqueKeysWithValues: (self.specializedCallerEffectsChanges).map { (__v646, __v647) in (__v646, (__v647).toCacheDTO()) }),
            comptimeInvocationLiteralsChanges: Dictionary(uniqueKeysWithValues: (self.comptimeInvocationLiteralsChanges).map { (__v648, __v649) in (__v648, (__v649).toCacheDTO()) }),
            cachedComptimeDeclsAppended: (self.cachedComptimeDeclsAppended).map { __v650 in (__v650).toCacheDTO() },
            monomorphizedCallSpansChanges: Dictionary(uniqueKeysWithValues: (self.monomorphizedCallSpansChanges).map { (__v651, __v652) in (__v651, (__v652).toCacheDTO()) }),
            monomorphizedTypeSpansChanges: Dictionary(uniqueKeysWithValues: (self.monomorphizedTypeSpansChanges).map { (__v653, __v654) in (__v653, (__v654).toCacheDTO()) }),
            objectWhereScopesChanges: Dictionary(uniqueKeysWithValues: (self.objectWhereScopesChanges).map { (__v655, __v656) in (__v655, (__v656).toCacheDTO()) }),
            closureCounterMinimum: self.closureCounterMinimum,
            capturedNestedFunctionCanonicalsAppended: self.capturedNestedFunctionCanonicalsAppended,
            unannotatedWhereHelperUsageChanges: Dictionary(uniqueKeysWithValues: (self.unannotatedWhereHelperUsageChanges).map { (__v657, __v658) in (__v657, (__v658).toCacheDTO()) }),
            adaptsSummariesChanges: Dictionary(uniqueKeysWithValues: (self.adaptsSummariesChanges).map { (__v6571, __v6572) in (__v6571, (__v6572).toCacheDTO()) }),
            loweredFuncDeclsByCanonicalChanges: Dictionary(uniqueKeysWithValues: (self.loweredFuncDeclsByCanonicalChanges).map { (__v659, __v660) in (__v659, (__v660).toCacheDTO()) }),
            loweredTypeDeclsByCanonicalChanges: Dictionary(uniqueKeysWithValues: (self.loweredTypeDeclsByCanonicalChanges).map { (__v661, __v662) in (__v661, (__v662).toCacheDTO()) }),
            topLevelLetComptimeInfoChanges: Dictionary(uniqueKeysWithValues: (self.topLevelLetComptimeInfoChanges).map { (__v663, __v664) in (__v663, (__v664).toCacheDTO()) }),
            whereLetComptimeDeclsChanges: Dictionary(uniqueKeysWithValues: (self.whereLetComptimeDeclsChanges).map { (__v665, __v666) in (__v665, (__v666).toCacheDTO()) }),
            templateStrictnessAggregatesChanges: Dictionary(uniqueKeysWithValues: (self.templateStrictnessAggregatesChanges).map { (__v667, __v668) in (__v667, (__v668).toCacheDTO()) }),
            templateStrictnessOrderAppended: self.templateStrictnessOrderAppended,
            emittedMonoDeclsByDepthAppended: Dictionary(uniqueKeysWithValues: (self.emittedMonoDeclsByDepthAppended).map { (__v669, __v670) in (__v669, (__v670).map { __v671 in (__v671).toCacheDTO() }) }),
            genericMethodLoweredByOwnerChanges: Dictionary(uniqueKeysWithValues: self.genericMethodLoweredByOwnerChanges.map { (owner, methods) in (owner, Dictionary(uniqueKeysWithValues: methods.map { (name, method) in (name, method.toCacheDTO()) })) }),
            requiredInstantiationNames: self.requiredInstantiationNames,
            warningsAppended: (self.warningsAppended).map { __v672 in (__v672).toCacheDTO() }
        )
    }
}

extension LilaCacheLilaCachedCheckDeltaDTO {
    func toModel() -> LilaCachedCheckDelta {
        LilaCachedCheckDelta(
            rootScopeChanges: (self.rootScopeChanges).map { __v673 in (__v673).toModel() },
            nextUniqueIDMinimum: self.nextUniqueIDMinimum,
            instantiatedStructsChanges: Dictionary(uniqueKeysWithValues: (self.instantiatedStructsChanges).map { (__v674, __v675) in (__v674, (__v675).toModel()) }),
            instantiatedUnionsChanges: Dictionary(uniqueKeysWithValues: (self.instantiatedUnionsChanges).map { (__v676, __v677) in (__v676, (__v677).toModel()) }),
            instantiatedObjectsChanges: Dictionary(uniqueKeysWithValues: (self.instantiatedObjectsChanges).map { (__v678, __v679) in (__v678, (__v679).toModel()) }),
            localNominalUnionsChanges: Dictionary(uniqueKeysWithValues: self.localNominalUnionsChanges.map { ($0.key, $0.value.toModel()) }),
            localNominalObjectsChanges: Dictionary(uniqueKeysWithValues: self.localNominalObjectsChanges.map { ($0.key, $0.value.toModel()) }),
            methodReferenceSignaturesChanges: Dictionary(uniqueKeysWithValues: self.methodReferenceSignaturesChanges.map { ($0.key, $0.value.toModel()) }),
            typespecDefaultHelpersChanges: Dictionary(uniqueKeysWithValues: self.typespecDefaultHelpersChanges.map { ($0.key, $0.value.toModel()) }),
            cachedMonoDeclsChanges: Dictionary(uniqueKeysWithValues: (self.cachedMonoDeclsChanges).map { (__v680, __v681) in (__v680, (__v681).toModel()) }),
            persistedNewtypesChanges: Dictionary(uniqueKeysWithValues: (self.persistedNewtypesChanges).map { (__v682, __v683) in (__v682, (__v683).toModel()) }),
            instantiatedFunctionsChanges: Dictionary(uniqueKeysWithValues: (self.instantiatedFunctionsChanges).map { (__v684, __v685) in (__v684, (__v685).toModel()) }),
            comptimeFunctionsChanges: Dictionary(uniqueKeysWithValues: (self.comptimeFunctionsChanges).map { (__v686, __v687) in (__v686, (__v687).toModel()) }),
            specializedInvocationParamsChanges: Dictionary(uniqueKeysWithValues: (self.specializedInvocationParamsChanges).map { (__v688, __v689) in (__v688, Dictionary(uniqueKeysWithValues: (__v689).map { (__v690, __v691) in (__v690, (__v691).toModel()) })) }),
            specializedCallerEffectsChanges: Dictionary(uniqueKeysWithValues: (self.specializedCallerEffectsChanges).map { (__v692, __v693) in (__v692, (__v693).toModel()) }),
            comptimeInvocationLiteralsChanges: Dictionary(uniqueKeysWithValues: (self.comptimeInvocationLiteralsChanges).map { (__v694, __v695) in (__v694, (__v695).toModel()) }),
            cachedComptimeDeclsAppended: (self.cachedComptimeDeclsAppended).map { __v696 in (__v696).toModel() },
            monomorphizedCallSpansChanges: Dictionary(uniqueKeysWithValues: (self.monomorphizedCallSpansChanges).map { (__v697, __v698) in (__v697, (__v698).toModel()) }),
            monomorphizedTypeSpansChanges: Dictionary(uniqueKeysWithValues: (self.monomorphizedTypeSpansChanges).map { (__v699, __v700) in (__v699, (__v700).toModel()) }),
            objectWhereScopesChanges: Dictionary(uniqueKeysWithValues: (self.objectWhereScopesChanges).map { (__v701, __v702) in (__v701, (__v702).toModel()) }),
            closureCounterMinimum: self.closureCounterMinimum,
            capturedNestedFunctionCanonicalsAppended: self.capturedNestedFunctionCanonicalsAppended,
            unannotatedWhereHelperUsageChanges: Dictionary(uniqueKeysWithValues: (self.unannotatedWhereHelperUsageChanges).map { (__v703, __v704) in (__v703, (__v704).toModel()) }),
            adaptsSummariesChanges: Dictionary(uniqueKeysWithValues: (self.adaptsSummariesChanges).map { (__v7031, __v7032) in (__v7031, (__v7032).toModel()) }),
            loweredFuncDeclsByCanonicalChanges: Dictionary(uniqueKeysWithValues: (self.loweredFuncDeclsByCanonicalChanges).map { (__v705, __v706) in (__v705, (__v706).toModel()) }),
            loweredTypeDeclsByCanonicalChanges: Dictionary(uniqueKeysWithValues: (self.loweredTypeDeclsByCanonicalChanges).map { (__v707, __v708) in (__v707, (__v708).toModel()) }),
            topLevelLetComptimeInfoChanges: Dictionary(uniqueKeysWithValues: (self.topLevelLetComptimeInfoChanges).map { (__v709, __v710) in (__v709, (__v710).toModel()) }),
            whereLetComptimeDeclsChanges: Dictionary(uniqueKeysWithValues: (self.whereLetComptimeDeclsChanges).map { (__v711, __v712) in (__v711, (__v712).toModel()) }),
            templateStrictnessAggregatesChanges: Dictionary(uniqueKeysWithValues: (self.templateStrictnessAggregatesChanges).map { (__v713, __v714) in (__v713, (__v714).toModel()) }),
            templateStrictnessOrderAppended: self.templateStrictnessOrderAppended,
            emittedMonoDeclsByDepthAppended: Dictionary(uniqueKeysWithValues: (self.emittedMonoDeclsByDepthAppended).map { (__v715, __v716) in (__v715, (__v716).map { __v717 in (__v717).toModel() }) }),
            genericMethodLoweredByOwnerChanges: Dictionary(uniqueKeysWithValues: self.genericMethodLoweredByOwnerChanges.map { (owner, methods) in (owner, Dictionary(uniqueKeysWithValues: methods.map { (name, method) in (name, method.toModel()) })) }),
            requiredInstantiationNames: self.requiredInstantiationNames,
            warningsAppended: (self.warningsAppended).map { __v718 in (__v718).toModel() },
            // Compile errors are intentionally not persisted in cache DTOs.
            errorsAppended: []
        )
    }
}
