// LilaCachePersistence.swift
//
// Explicit Codable conformance for cache deltas. Entries carrying strictness
// errors are not persisted (LilaCompileError is intentionally not Codable);
// successful compilations have no errors to replay.

import Foundation

extension LilaCachedCheckDelta: Codable {
    private enum CodingKeys: String, CodingKey {
        case rootScopeChanges
        case nextUniqueIDMinimum
        case instantiatedStructsChanges
        case instantiatedUnionsChanges
        case instantiatedObjectsChanges
        case cachedMonoDeclsChanges
        case persistedNewtypesChanges
        case instantiatedFunctionsChanges
        case comptimeFunctionsChanges
        case specializedInvocationParamsChanges
        case specializedCallerEffectsChanges
        case comptimeInvocationLiteralsChanges
        case cachedComptimeDeclsAppended
        case monomorphizedCallSpansChanges
        case monomorphizedTypeSpansChanges
        case objectWhereScopesChanges
        case closureCounterMinimum
        case capturedNestedFunctionCanonicalsAppended
        case unannotatedWhereHelperUsageChanges
        case loweredFuncDeclsByCanonicalChanges
        case loweredTypeDeclsByCanonicalChanges
        case topLevelLetComptimeInfoChanges
        case whereLetComptimeDeclsChanges
        case templateStrictnessAggregatesChanges
        case templateStrictnessOrderAppended
        case emittedMonoDeclsByDepthAppended
        case requiredInstantiationNames
        case warningsAppended
    }

    public func encode(to encoder: Encoder) throws {
        guard errorsAppended.isEmpty else {
            throw EncodingError.invalidValue(
                errorsAppended,
                EncodingError.Context(
                    codingPath: encoder.codingPath,
                    debugDescription: "cache entries carrying compile errors are not persisted"
                )
            )
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(rootScopeChanges, forKey: .rootScopeChanges)
        try container.encode(nextUniqueIDMinimum, forKey: .nextUniqueIDMinimum)
        try container.encodeIfPresent(instantiatedStructsChanges, forKey: .instantiatedStructsChanges)
        try container.encodeIfPresent(instantiatedUnionsChanges, forKey: .instantiatedUnionsChanges)
        try container.encodeIfPresent(instantiatedObjectsChanges, forKey: .instantiatedObjectsChanges)
        try container.encodeIfPresent(cachedMonoDeclsChanges, forKey: .cachedMonoDeclsChanges)
        try container.encodeIfPresent(persistedNewtypesChanges, forKey: .persistedNewtypesChanges)
        try container.encodeIfPresent(instantiatedFunctionsChanges, forKey: .instantiatedFunctionsChanges)
        try container.encodeIfPresent(comptimeFunctionsChanges, forKey: .comptimeFunctionsChanges)
        try container.encodeIfPresent(specializedInvocationParamsChanges, forKey: .specializedInvocationParamsChanges)
        try container.encodeIfPresent(specializedCallerEffectsChanges, forKey: .specializedCallerEffectsChanges)
        try container.encodeIfPresent(comptimeInvocationLiteralsChanges, forKey: .comptimeInvocationLiteralsChanges)
        try container.encodeIfPresent(cachedComptimeDeclsAppended, forKey: .cachedComptimeDeclsAppended)
        try container.encodeIfPresent(monomorphizedCallSpansChanges, forKey: .monomorphizedCallSpansChanges)
        try container.encodeIfPresent(monomorphizedTypeSpansChanges, forKey: .monomorphizedTypeSpansChanges)
        try container.encodeIfPresent(objectWhereScopesChanges, forKey: .objectWhereScopesChanges)
        try container.encode(closureCounterMinimum, forKey: .closureCounterMinimum)
        try container.encodeIfPresent(capturedNestedFunctionCanonicalsAppended, forKey: .capturedNestedFunctionCanonicalsAppended)
        try container.encodeIfPresent(unannotatedWhereHelperUsageChanges, forKey: .unannotatedWhereHelperUsageChanges)
        try container.encodeIfPresent(loweredFuncDeclsByCanonicalChanges, forKey: .loweredFuncDeclsByCanonicalChanges)
        try container.encodeIfPresent(loweredTypeDeclsByCanonicalChanges, forKey: .loweredTypeDeclsByCanonicalChanges)
        try container.encodeIfPresent(topLevelLetComptimeInfoChanges, forKey: .topLevelLetComptimeInfoChanges)
        try container.encodeIfPresent(whereLetComptimeDeclsChanges, forKey: .whereLetComptimeDeclsChanges)
        try container.encodeIfPresent(templateStrictnessAggregatesChanges, forKey: .templateStrictnessAggregatesChanges)
        try container.encodeIfPresent(templateStrictnessOrderAppended, forKey: .templateStrictnessOrderAppended)
        try container.encodeIfPresent(emittedMonoDeclsByDepthAppended, forKey: .emittedMonoDeclsByDepthAppended)
        try container.encodeIfPresent(requiredInstantiationNames, forKey: .requiredInstantiationNames)
        try container.encodeIfPresent(warningsAppended, forKey: .warningsAppended)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.rootScopeChanges = try container.decodeIfPresent(LilaTypeScope.self, forKey: .rootScopeChanges)
        self.nextUniqueIDMinimum = try container.decodeIfPresent(Int.self, forKey: .nextUniqueIDMinimum) ?? 0
        self.instantiatedStructsChanges = try container.decodeIfPresent([String: CheckedStructDef].self, forKey: .instantiatedStructsChanges) ?? [:]
        self.instantiatedUnionsChanges = try container.decodeIfPresent([String: CheckedUnionDef].self, forKey: .instantiatedUnionsChanges) ?? [:]
        self.instantiatedObjectsChanges = try container.decodeIfPresent([String: CheckedObjectDef].self, forKey: .instantiatedObjectsChanges) ?? [:]
        self.cachedMonoDeclsChanges = try container.decodeIfPresent([String: LilaStmt].self, forKey: .cachedMonoDeclsChanges) ?? [:]
        self.persistedNewtypesChanges = try container.decodeIfPresent([String: CheckedNewtypeDef].self, forKey: .persistedNewtypesChanges) ?? [:]
        self.instantiatedFunctionsChanges = try container.decodeIfPresent([String: CheckedFunctionSig].self, forKey: .instantiatedFunctionsChanges) ?? [:]
        self.comptimeFunctionsChanges = try container.decodeIfPresent([String: CheckedFunctionSig].self, forKey: .comptimeFunctionsChanges) ?? [:]
        self.specializedInvocationParamsChanges = try container.decodeIfPresent([String: [String: InvocationDescriptor]].self, forKey: .specializedInvocationParamsChanges) ?? [:]
        self.specializedCallerEffectsChanges = try container.decodeIfPresent([String: LilaEffectSet].self, forKey: .specializedCallerEffectsChanges) ?? [:]
        self.comptimeInvocationLiteralsChanges = try container.decodeIfPresent([String: InvocationDescriptor].self, forKey: .comptimeInvocationLiteralsChanges) ?? [:]
        self.cachedComptimeDeclsAppended = try container.decodeIfPresent([LilaStmt].self, forKey: .cachedComptimeDeclsAppended) ?? []
        self.monomorphizedCallSpansChanges = try container.decodeIfPresent([String: SourceSpan].self, forKey: .monomorphizedCallSpansChanges) ?? [:]
        self.monomorphizedTypeSpansChanges = try container.decodeIfPresent([String: SourceSpan].self, forKey: .monomorphizedTypeSpansChanges) ?? [:]
        self.objectWhereScopesChanges = try container.decodeIfPresent([String: LilaTypeScope].self, forKey: .objectWhereScopesChanges) ?? [:]
        self.closureCounterMinimum = try container.decodeIfPresent(Int.self, forKey: .closureCounterMinimum) ?? 0
        self.capturedNestedFunctionCanonicalsAppended = try container.decodeIfPresent([String].self, forKey: .capturedNestedFunctionCanonicalsAppended) ?? []
        self.unannotatedWhereHelperUsageChanges = try container.decodeIfPresent([String: LilaTypeChecker.UnannotatedWhereHelperUsage].self, forKey: .unannotatedWhereHelperUsageChanges) ?? [:]
        self.loweredFuncDeclsByCanonicalChanges = try container.decodeIfPresent([String: LilaStmt].self, forKey: .loweredFuncDeclsByCanonicalChanges) ?? [:]
        self.loweredTypeDeclsByCanonicalChanges = try container.decodeIfPresent([String: LilaStmt].self, forKey: .loweredTypeDeclsByCanonicalChanges) ?? [:]
        self.topLevelLetComptimeInfoChanges = try container.decodeIfPresent([String: LilaTypeChecker.TopLevelLetComptimeInfo].self, forKey: .topLevelLetComptimeInfoChanges) ?? [:]
        self.whereLetComptimeDeclsChanges = try container.decodeIfPresent([String: LilaStmt].self, forKey: .whereLetComptimeDeclsChanges) ?? [:]
        self.templateStrictnessAggregatesChanges = try container.decodeIfPresent([String: LilaCachedTemplateStrictnessDelta].self, forKey: .templateStrictnessAggregatesChanges) ?? [:]
        self.templateStrictnessOrderAppended = try container.decodeIfPresent([String].self, forKey: .templateStrictnessOrderAppended) ?? []
        self.emittedMonoDeclsByDepthAppended = try container.decodeIfPresent([Int: [LilaStmt]].self, forKey: .emittedMonoDeclsByDepthAppended) ?? [:]
        self.requiredInstantiationNames = try container.decodeIfPresent([String].self, forKey: .requiredInstantiationNames) ?? []
        self.warningsAppended = try container.decodeIfPresent([LilaCompileWarning].self, forKey: .warningsAppended) ?? []
        self.errorsAppended = []
    }
}
