// LilaStrictnessChecker.swift
//
// Compile-time strictness analysis for LILA (`easy`, `moderate`, `laborious`).
// Enforces local usage, parameter usage, unnecessary mutability, discarded Result
// warnings/errors, `try` prohibition in `laborious`, and explicit `Result` examination
// without altering language semantics.

import Foundation

public struct LilaStrictnessTracker: Sendable {
    public enum VariableKind: Equatable, Sendable {
        case local(isMutable: Bool, isEntryGlobal: Bool)
        case parameter(callable: String)
    }

    public struct TrackedVariable: Equatable, Sendable {
        public let kind: VariableKind
        public let level: LilaStrictnessLevel
        public let allowedWarnings: LilaAllowedWarnings
        public var wasRead: Bool = false
        public var wasMutated: Bool = false

        public init(
            kind: VariableKind,
            level: LilaStrictnessLevel,
            allowedWarnings: LilaAllowedWarnings = .empty,
            wasRead: Bool = false,
            wasMutated: Bool = false
        ) {
            self.kind = kind
            self.level = level
            self.allowedWarnings = allowedWarnings
            self.wasRead = wasRead
            self.wasMutated = wasMutated
        }
    }

    public private(set) var warnings: [LilaCompileWarning] = []
    public private(set) var errors: [LilaCompileError] = []

    /// Identity of one assigned `Result` value. A variable can be reassigned or rebound
    /// to a new value at the same `(scopeDepth, name)` key, so report markers key on this
    /// generation rather than the binding key.
    struct ResultValueID: Hashable, Sendable {
        let key: LilaTypeChecker.VarKey
        let generation: UInt64
    }

    private var trackedVariables: [LilaTypeChecker.VarKey: TrackedVariable] = [:]
    private var unexaminedResultValues: Set<ResultValueID> = []
    private var reportedResultValues: Set<ResultValueID> = []
    private var nextResultGeneration: UInt64 = 0

    public init() {}

    public enum Severity: Equatable, Sendable {
        case off
        case warning
        case error
    }

    // MARK: - Rule Severity Matrix

    static func unusedLocalSeverity(for level: LilaStrictnessLevel) -> Severity {
        switch level {
        case .easy: return .warning
        case .moderate: return .warning
        case .laborious: return .error
        }
    }

    static func unusedParameterSeverity(for level: LilaStrictnessLevel) -> Severity {
        switch level {
        case .easy: return .off
        case .moderate: return .warning
        case .laborious: return .error
        }
    }

    static func unnecessaryMutabilitySeverity(for level: LilaStrictnessLevel) -> Severity {
        switch level {
        case .easy: return .off
        case .moderate: return .warning
        case .laborious: return .error
        }
    }

    static func discardedResultSeverity(for level: LilaStrictnessLevel) -> Severity {
        switch level {
        case .easy: return .warning
        case .moderate: return .warning
        case .laborious: return .error
        }
    }

    static func tryForbiddenSeverity(for level: LilaStrictnessLevel) -> Severity {
        switch level {
        case .easy, .moderate: return .off
        case .laborious: return .error
        }
    }

    static func unexaminedResultSeverity(for level: LilaStrictnessLevel) -> Severity {
        switch level {
        case .easy, .moderate: return .off
        case .laborious: return .error
        }
    }

    static func nestedNonCapturingFunctionSeverity(for level: LilaStrictnessLevel) -> Severity {
        switch level {
        case .easy: return .off
        case .moderate, .laborious: return .warning
        }
    }

    static func implicitNewtypeConversionSeverity(for level: LilaStrictnessLevel) -> Severity {
        switch level {
        case .easy: return .off
        case .moderate: return .warning
        case .laborious: return .error
        }
    }

    static func missingSideEffectsSeverity(for level: LilaStrictnessLevel) -> Severity {
        switch level {
        case .easy: return .off
        case .moderate: return .warning
        case .laborious: return .error
        }
    }

    static func trappingNumericConversionSeverity(for level: LilaStrictnessLevel) -> Severity {
        switch level {
        case .easy: return .off
        case .moderate, .laborious: return .warning
        }
    }

    public mutating func checkAdaptsOperationWarning(
        annotations: LilaAnnotations,
        sawAdaptingOperation: Bool,
        level: LilaStrictnessLevel,
        suppress: Bool,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) {
        guard annotations.adaptsEffects,
              !sawAdaptingOperation,
              !suppress,
              level != .easy,
              !allowedWarnings.contains(.redundantEffects) else { return }
        warnings.append(LilaCompileWarning(
            message: "[redundantEffects] '@effects(..., Adapts)' has no adapting operations in its template"
        ))
    }

    public mutating func checkRedundantSideEffects(
        annotations: LilaAnnotations,
        level: LilaStrictnessLevel,
        suppress: Bool,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) {
        guard !suppress, level != .easy, !allowedWarnings.contains(.redundantEffects) else { return }
        for tier in annotations.duplicateTierTokens {
            warnings.append(LilaCompileWarning(
                message: "[redundantEffects] duplicate side effect '\(tier)' in '@effects(...)'"
            ))
        }
        if annotations.adaptsCount > 1 {
            for _ in 1..<annotations.adaptsCount {
                warnings.append(LilaCompileWarning(
                    message: "[redundantEffects] duplicate side effect 'Adapts' in '@effects(...)'"
                ))
            }
        }
        if let tokens = annotations.rawSideEffectTokens {
            recordDuplicateAndSubsumedSideEffects(tokens: tokens, annotationName: "effects")
        }
        if let forbiddenTokens = annotations.forbiddenSideEffectTokens {
            recordDuplicateAndSubsumedSideEffects(tokens: forbiddenTokens, annotationName: "banEffects")
            if annotations.sideEffects == .contained {
                let rawList = forbiddenTokens.map(\.displayName).joined(separator: ", ")
                warnings.append(LilaCompileWarning(
                    message: "[redundantEffects] '@banEffects(\(rawList))' forbids all ambient side effects; write '@effects(Contained)' directly"
                ))
            }
        }
    }

    private mutating func recordDuplicateAndSubsumedSideEffects(
        tokens: [LilaEffect],
        annotationName: String
    ) {
        var seen = Set<LilaEffect>()
        var uniqueTokens: [LilaEffect] = []
        for token in tokens {
            if seen.contains(token) {
                warnings.append(LilaCompileWarning(
                    message: "[redundantEffects] duplicate side effect '\(token.displayName)' in '@\(annotationName)(...)'"
                ))
            } else {
                seen.insert(token)
                uniqueTokens.append(token)
            }
        }
        for token in uniqueTokens {
            if let parent = Self.coveringSideEffectParent(of: token, present: seen) {
                warnings.append(LilaCompileWarning(
                    message: "[redundantEffects] redundant side effect '\(token.displayName)' is already covered by '\(parent.displayName)' in '@\(annotationName)(...)'"
                ))
            }
        }
    }

    private static func coveringSideEffectParent(
        of token: LilaEffect,
        present: Set<LilaEffect>
    ) -> LilaEffect? {
        switch token {
        case .io, .environment, .time, .random:
            return present.contains(.outside) ? .outside : nil
        case .ioConsole, .ioFileSystem, .ioNetwork:
            if present.contains(.outside) { return .outside }
            if present.contains(.io) { return .io }
            return nil
        case .channels, .threads, .sync:
            return present.contains(.concurrency) ? .concurrency : nil
        case .channelsSend, .channelsRecv:
            if present.contains(.concurrency) { return .concurrency }
            if present.contains(.channels) { return .channels }
            return nil
        case .syncRead, .syncWrite:
            if present.contains(.concurrency) { return .concurrency }
            if present.contains(.sync) { return .sync }
            return nil
        case .globalsRead, .globalsWrite:
            return present.contains(.globals) ? .globals : nil
        case .outside, .concurrency, .blocking, .globals:
            return nil
        }
    }

    public mutating func checkBroadUmbrellaWarning(
        name: String,
        annotations: LilaAnnotations,
        usedEffects: LilaEffectSet,
        violatesPurity: Bool,
        level: LilaStrictnessLevel,
        suppress: Bool,
        suppressBroadWarning: Bool = false,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) {
        let effectiveSuppressBroad = suppressBroadWarning && !annotations.adaptsEffects
        guard !suppress,
              !effectiveSuppressBroad,
              !allowedWarnings.contains(.broadEffects),
              !annotations.isForbidSideEffects,
              level == .laborious,
              let declared = annotations.sideEffects else {
            return
        }
        let broadUmbrellas: [(flag: Bool, name: String)] = [
            (annotations.declaredOutsideUmbrella, "Outside"),
            (annotations.declaredConcurrencyUmbrella, "Concurrency"),
        ]
        guard let umbrella = broadUmbrellas.first(where: { $0.flag }),
              usedEffects.ambientOnly.isStrictSubset(of: declared.ambientOnly) else {
            return
        }
        let message: String
        if !usedEffects.hasAmbientEffects {
            if !violatesPurity {
                message = "[broadEffects] '\(name)' uses broad '@effects(\(umbrella.name))' (satisfies purity requirements); replace with '@effects(Pure)' to make it callable from pure functions, or '@effects(Contained)' for an effect-free signature only"
            } else {
                message = "[broadEffects] '\(name)' uses broad '@effects(\(umbrella.name))' (body uses no ambient effects); narrow to '@effects(Contained)'"
            }
        } else {
            message = "[broadEffects] '\(name)' uses broad '@effects(\(umbrella.name))' (body uses \(usedEffects.canonicalString)); narrow to '@effects(\(usedEffects.canonicalString))'"
        }
        warnings.append(LilaCompileWarning(message: message))
    }

    public mutating func checkCallableSideEffectStrictness(
        name: String,
        annotations: LilaAnnotations,
        usedEffects: LilaEffectSet,
        violatesPurity: Bool,
        isSingleExprBody: Bool,
        isExempt: Bool,
        level: LilaStrictnessLevel,
        suppress: Bool,
        suppressBroadWarning: Bool = false,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) {
        checkRedundantSideEffects(annotations: annotations, level: level, suppress: suppress, allowedWarnings: allowedWarnings)
        guard !suppress, level != .easy else { return }

        if !annotations.hasExplicitEffectAnnotation {
            if isExempt || (isSingleExprBody && level == .moderate) {
                return
            }
            let detail = Self.missingSideEffectsDetail(
                usedEffects: usedEffects,
                violatesPurity: violatesPurity
            )
            emit(
                severity: Self.missingSideEffectsSeverity(for: level),
                suppress: suppress,
                warningID: .missingEffects,
                allowedWarnings: allowedWarnings,
                warningMessage: { "[missingEffects] '\(name)' \(detail)" },
                error: { .strictnessMissingSideEffects(target: name, detail: detail) }
            )
        } else {
            checkBroadUmbrellaWarning(
                name: name,
                annotations: annotations,
                usedEffects: usedEffects,
                violatesPurity: violatesPurity,
                level: level,
                suppress: suppress,
                suppressBroadWarning: suppressBroadWarning,
                allowedWarnings: allowedWarnings
            )
        }
    }

    private static func missingSideEffectsDetail(
        usedEffects: LilaEffectSet,
        violatesPurity: Bool
    ) -> String {
        if !usedEffects.hasAmbientEffects {
            if !violatesPurity {
                return "does not declare side effects (satisfies purity requirements); add '@effects(Pure)' to make it callable from pure functions, or '@effects(Contained)' for an effect-free signature only"
            }
            return "does not declare side effects (body uses no ambient effects); add '@effects(Contained)'"
        }
        let ambient = usedEffects.ambientOnly
        if ambient == .outside {
            return "does not declare side effects (body uses Outside); add '@effects(Outside)'"
        }
        if ambient == .concurrency {
            return "does not declare side effects (body uses Concurrency); add '@effects(Concurrency)'"
        }
        let effects = usedEffects.canonicalString
        if ambient.isSubset(of: .outside) {
            return "does not declare side effects (body uses \(effects)); add '@effects(\(effects))' or '@effects(Outside)'"
        }
        if ambient.isSubset(of: .concurrency) {
            return "does not declare side effects (body uses \(effects)); add '@effects(\(effects))' or '@effects(Concurrency)'"
        }
        return "does not declare side effects (body uses \(effects)); add '@effects(\(effects))'"
    }

    public mutating func recordImplicitNewtypeConversionWarning(
        from sourceType: String,
        to targetType: String,
        level: LilaStrictnessLevel,
        suppress: Bool,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) {
        guard !suppress,
              Self.implicitNewtypeConversionSeverity(for: level) == .warning,
              !allowedWarnings.contains(.implicitNewtypeConversion) else { return }
        warnings.append(
            LilaCompileWarning(
                message: "[implicitNewtypeConversion] Implicit conversion from '\(sourceType)' to '\(targetType)'; use explicit '\(targetType)(...)' conversion"
            )
        )
    }

    public mutating func recordDebugPrintInReleaseWarning(
        suppress: Bool,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) {
        guard !suppress, !allowedWarnings.contains(.debugPrintInRelease) else { return }
        warnings.append(
            LilaCompileWarning(
                message: "[debugPrintInRelease] Debug.println(...) is stripped as a no-op in release builds; remove it or use println(...)"
            )
        )
    }

    public mutating func recordTrappingNumericConversionWarning(
        message: String,
        level: LilaStrictnessLevel,
        suppress: Bool,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) {
        guard !suppress,
              Self.trappingNumericConversionSeverity(for: level) == .warning,
              !allowedWarnings.contains(.trappingNumericConversion) else {
            return
        }
        warnings.append(LilaCompileWarning(message: message))
    }

    public mutating func recordNestedNonCapturingFunction(
        name: String,
        level: LilaStrictnessLevel,
        suppress: Bool,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) {
        let severity = Self.nestedNonCapturingFunctionSeverity(for: level)
        // This rule never escalates to `.error`, so the error closure is unreachable; it exists
        // only to satisfy the shared `emit` signature.
        emit(
            severity: severity,
            suppress: suppress,
            warningID: .nestedNonCapturingFunction,
            allowedWarnings: allowedWarnings,
            warningMessage: {
                "[nestedNonCapturingFunction] Non-capturing nested function '\(name)' should be placed in a function-level 'where' clause"
            },
            error: { .closureError("unexpected error for nestedNonCapturingFunction") }
        )
    }

    static func isResultType(_ type: LilaType) -> Bool {
        if case .generic("Result", let args) = type, args.count == 2 {
            return true
        }
        return false
    }

    private static func varKey(scopeDepth: Int, name: String) -> LilaTypeChecker.VarKey {
        LilaTypeChecker.VarKey(scopeDepth: scopeDepth, name: name)
    }

    /// Stable diagnostic order: outermost scope first, then lexical name.
    /// Every emission loop uses this so warnings/errors are deterministic across runs.
    private static func orderedKeys(
        _ keys: some Sequence<LilaTypeChecker.VarKey>
    ) -> [LilaTypeChecker.VarKey] {
        keys.sorted { ($0.scopeDepth, $0.name) < ($1.scopeDepth, $1.name) }
    }

    private static func orderedResultValueIDs(
        _ ids: some Sequence<ResultValueID>
    ) -> [ResultValueID] {
        ids.sorted {
            ($0.key.scopeDepth, $0.key.name, $0.generation) < ($1.key.scopeDepth, $1.key.name, $1.generation)
        }
    }

    private mutating func setUnexaminedResultValues(_ values: Set<ResultValueID>) {
        unexaminedResultValues = values
    }

    private mutating func insertUnexaminedResult(key: LilaTypeChecker.VarKey) {
        nextResultGeneration += 1
        let id = ResultValueID(key: key, generation: nextResultGeneration)
        unexaminedResultValues.insert(id)
    }

    @discardableResult
    private mutating func removeUnexaminedResultValues(for key: LilaTypeChecker.VarKey) -> [ResultValueID] {
        let removed = Set(unexaminedResultValues.filter { $0.key == key })
        guard !removed.isEmpty else { return [] }
        let remaining = unexaminedResultValues.subtracting(removed)
        setUnexaminedResultValues(remaining)
        return Self.orderedResultValueIDs(removed)
    }

    private mutating func markResultValueReported(_ id: ResultValueID) {
        reportedResultValues.insert(id)
    }

    private mutating func pruneReportedResultValues(atOrAbove minDepth: Int) {
        reportedResultValues = reportedResultValues.filter { $0.key.scopeDepth < minDepth }
    }

    /// Snapshot of the Result values that have not yet been examined on the current path.
    func snapshotUnexaminedResults() -> Set<ResultValueID> {
        unexaminedResultValues
    }

    /// Restores a flow snapshot without losing each live value's generation identity.
    mutating func restoreUnexaminedResults(_ snapshot: Set<ResultValueID>) {
        setUnexaminedResultValues(snapshot)
    }

    // MARK: - Diagnostic Emission

    /// Single emission point that applies the severity matrix and the monomorphized-copy
    /// suppression flag. `@allow(...)` suppresses only `.warning`, never `.error`.
    private mutating func emit(
        severity: Severity,
        suppress: Bool,
        warningID: LilaWarningID? = nil,
        allowedWarnings: LilaAllowedWarnings = .empty,
        warningMessage: () -> String,
        error: () -> LilaCompileError
    ) {
        guard !suppress else { return }
        switch severity {
        case .off:
            return
        case .warning:
            if let warningID, allowedWarnings.contains(warningID) {
                return
            }
            warnings.append(LilaCompileWarning(message: warningMessage()))
        case .error:
            errors.append(error())
        }
    }

    // MARK: - Variable & Parameter Registration / Tracking

    public mutating func registerLocal(
        scopeDepth: Int,
        name: String,
        isMutable: Bool,
        isEntryGlobal: Bool = false,
        type: LilaType,
        level: LilaStrictnessLevel,
        trackUnexaminedResult: Bool,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) {
        let key = Self.varKey(scopeDepth: scopeDepth, name: name)
        let isResult = Self.isResultType(type)
        trackedVariables[key] = TrackedVariable(
            kind: .local(isMutable: isMutable, isEntryGlobal: isEntryGlobal),
            level: level,
            allowedWarnings: allowedWarnings
        )
        // Only `.laborious` requires explicit examination of Result values.
        if trackUnexaminedResult && isResult && level == .laborious {
            setUnexaminedResultValues(unexaminedResultValues.filter { $0.key != key })
            insertUnexaminedResult(key: key)
        }
    }

    public mutating func registerParameter(
        scopeDepth: Int,
        name: String,
        callable: String,
        type: LilaType,
        level: LilaStrictnessLevel,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) {
        let key = Self.varKey(scopeDepth: scopeDepth, name: name)
        trackedVariables[key] = TrackedVariable(
            kind: .parameter(callable: callable),
            level: level,
            allowedWarnings: allowedWarnings
        )
    }

    public mutating func markVariableRead(scopeDepth: Int, name: String) {
        // Optional-chain assignment is a no-op when the key is not tracked.
        trackedVariables[Self.varKey(scopeDepth: scopeDepth, name: name)]?.wasRead = true
    }

    public mutating func markVariableMutated(scopeDepth: Int, name: String) {
        trackedVariables[Self.varKey(scopeDepth: scopeDepth, name: name)]?.wasMutated = true
    }

    // MARK: - Result Consumption & Overwriting

    public mutating func markResultConsumed(scopeDepth: Int, name: String) {
        let key = Self.varKey(scopeDepth: scopeDepth, name: name)
        setUnexaminedResultValues(unexaminedResultValues.filter { $0.key != key })
    }

    /// Consumes a Result value when it is stored/forwarded/passed/matched/returned.
    public mutating func consumeResultValueIfVariable(
        _ expr: LilaExpr,
        env: LilaTypeEnv
    ) {
        guard case .variable(let name) = expr,
              let (binding, depth) = env.lookupVariableWithDepth(name),
              Self.isResultType(binding.type) else {
            return
        }
        markResultConsumed(scopeDepth: depth, name: name)
    }

    /// Checks whether overwriting `name` at `scopeDepth` drops a prior unexamined `Result`,
    /// and updates `unexaminedResults` based on the newly assigned RHS expression.
    public mutating func handleVariableOverwrite(
        scopeDepth: Int,
        name: String,
        newType: LilaType,
        rhsIsVariableTransfer: Bool,
        rhsExpr: LilaExpr,
        level: LilaStrictnessLevel,
        suppress: Bool,
        env: LilaTypeEnv
    ) {
        let key = Self.varKey(scopeDepth: scopeDepth, name: name)
        reportOverwrittenUnexaminedResultIfNeeded(key: key, name: name, level: level, suppress: suppress)
        // The RHS is evaluated before the store; when it transfers another Result variable
        // (`r = other`), consume that source value even though `r` itself is being overwritten.
        if rhsIsVariableTransfer {
            consumeResultValueIfVariable(rhsExpr, env: env)
        }
        beginTrackingAssignedResult(key: key, name: name, newType: newType, level: level, suppress: suppress)
    }

    /// Reports (once per value generation) a Result that is overwritten before any examination
    /// and removes its values from `unexaminedResultValues`. The caller then optionally starts
    /// tracking the new RHS value.
    private mutating func reportOverwrittenUnexaminedResultIfNeeded(
        key: LilaTypeChecker.VarKey,
        name: String,
        level: LilaStrictnessLevel,
        suppress: Bool
    ) {
        let ids = Self.orderedResultValueIDs(unexaminedResultValues.filter { $0.key == key })
        guard !ids.isEmpty else { return }
        // Reassigning a mutable Result binding from a self-transform? Even `r = f(r)` passes `r`
        // as an arg, which already consumed the old `r` before checking RHS / overwrite.
        // If `r` is still unexamined here, it was overwritten without ever examining the prior Result.
        for id in ids {
            emitUnexaminedResultIfNeeded(
                resultID: id,
                level: level,
                reason: "Result variable '\(name)' overwritten before being examined",
                suppress: suppress
            )
        }
        removeUnexaminedResultValues(for: key)
    }

    /// Starts tracking a newly assigned Result value in `.laborious`; lower levels and
    /// non-Result types need no follow-up. A `_` target is an explicit discard, not a variable.
    private mutating func beginTrackingAssignedResult(
        key: LilaTypeChecker.VarKey,
        name: String,
        newType: LilaType,
        level: LilaStrictnessLevel,
        suppress: Bool
    ) {
        guard level == .laborious && Self.isResultType(newType) else { return }
        if name == "_" {
            recordUnexaminedResult(
                reason: "cannot discard 'Result' with '_'",
                level: level,
                suppress: suppress
            )
        } else {
            insertUnexaminedResult(key: key)
        }
    }

    public mutating func recordExplicitResultDiscard(
        bindingName: String,
        level: LilaStrictnessLevel,
        suppress: Bool
    ) {
        // Below `.laborious` this rule is `.off`; `discardedResult` owns the warning path.
        guard Self.unexaminedResultSeverity(for: level) == .error else { return }
        recordUnexaminedResult(
            reason: "cannot discard 'Result' into '\(bindingName)'",
            level: level,
            suppress: suppress
        )
    }

    public mutating func recordDiscardedResultStmt(
        type: LilaType,
        level: LilaStrictnessLevel,
        suppress: Bool,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) {
        let severity = Self.discardedResultSeverity(for: level)
        emit(
            severity: severity,
            suppress: suppress,
            warningID: .discardedResult,
            allowedWarnings: allowedWarnings,
            warningMessage: { "[discardedResult] Unused Result of type '\(type.descriptionName)'" },
            error: { .strictnessDiscardedResult(type: type.descriptionName) }
        )
    }

    public mutating func recordTryExpr(
        level: LilaStrictnessLevel,
        suppress: Bool
    ) {
        let severity = Self.tryForbiddenSeverity(for: level)
        emit(
            severity: severity,
            suppress: suppress,
            warningMessage: { "[tryForbidden] 'try' is forbidden in 'laborious' strictness" },
            error: { .strictnessTryForbidden }
        )
    }

    public mutating func recordUnexaminedResult(
        reason: String,
        level: LilaStrictnessLevel,
        suppress: Bool
    ) {
        let severity = Self.unexaminedResultSeverity(for: level)
        emit(
            severity: severity,
            suppress: suppress,
            warningMessage: { "[unexaminedResult] \(reason)" },
            error: { .strictnessUnexaminedResult(reason: reason) }
        )
    }

    private mutating func emitUnexaminedResultIfNeeded(
        resultID: ResultValueID,
        level: LilaStrictnessLevel,
        reason: String,
        suppress: Bool
    ) {
        guard !suppress, level == .laborious else { return }
        // One report per Result value generation: early-exit and finalize paths observe the same
        // generation through flow snapshots, while a rebound value has a fresh generation.
        guard !reportedResultValues.contains(resultID) else { return }
        markResultValueReported(resultID)
        errors.append(.strictnessUnexaminedResult(reason: reason))
    }

    public mutating func checkEarlyExitUnexaminedResults(
        minScopeDepth: Int,
        excludingReturnedExpr: LilaExpr?,
        env: LilaTypeEnv,
        suppress: Bool
    ) {
        if let ret = excludingReturnedExpr {
            consumeResultValueIfVariable(ret, env: env)
        }
        let candidates = Self.orderedResultValueIDs(
            unexaminedResultValues.filter { $0.key.scopeDepth >= minScopeDepth }
        )
        for id in candidates {
            // Unexamined values only originate from `.laborious` bindings. Orphaned values (entry
            // already finalized) fall back to `.laborious` to preserve that invariant.
            let level = trackedVariables[id.key]?.level ?? .laborious
            emitUnexaminedResultIfNeeded(
                resultID: id,
                level: level,
                reason: "Result variable '\(id.key.name)' must be examined on all paths before exiting scope",
                suppress: suppress
            )
        }
    }

    // MARK: - Mutating Method Check

    public mutating func checkMutatingMethodSelfUsage(
        methodName: String,
        objectName: String,
        didMutateSelf: Bool,
        requiresMutatingViaTypespec: Bool,
        level: LilaStrictnessLevel,
        suppress: Bool,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) {
        // A typespec may require `mutating` even when this particular body does not mutate
        // `self`, so only report when neither condition holds.
        guard !didMutateSelf && !requiresMutatingViaTypespec else { return }
        let target = "\(objectName).\(methodName)"
        let reason = "method is marked 'mutating' but does not mutate 'self'"
        emit(
            severity: Self.unnecessaryMutabilitySeverity(for: level),
            suppress: suppress,
            warningID: .unnecessaryMutability,
            allowedWarnings: allowedWarnings,
            warningMessage: { "[unnecessaryMutability] '\(target)': \(reason)" },
            error: { .strictnessUnnecessaryMutability(target: target, reason: reason) }
        )
    }

    // MARK: - Scope Finalization (`popScope`)

    mutating func emitAggregatedUnusedParameter(
        name: String,
        callable: String,
        level: LilaStrictnessLevel,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) {
        emit(
            severity: Self.unusedParameterSeverity(for: level),
            suppress: false,
            warningID: .unusedParameter,
            allowedWarnings: allowedWarnings,
            warningMessage: { "[unusedParameter] Unused parameter '\(name)' in '\(callable)'" },
            error: { .strictnessUnusedParameter(name: name, callable: callable) }
        )
    }

    func wasVariableRead(key: LilaTypeChecker.VarKey) -> Bool {
        trackedVariables[key]?.wasRead ?? false
    }

    func wasVariableMutated(key: LilaTypeChecker.VarKey) -> Bool {
        trackedVariables[key]?.wasMutated ?? false
    }

    mutating func recordWarning(_ warning: LilaCompileWarning) {
        warnings.append(warning)
    }

    mutating func mergeDiagnostics(from other: LilaStrictnessTracker) {
        warnings.append(contentsOf: other.warnings)
        errors.append(contentsOf: other.errors)
    }

    /// Replays diagnostics captured from a cached compile unit without disturbing
    /// the live strictness tracking state.
    mutating func appendCachedDiagnostics(
        warnings: [LilaCompileWarning],
        errors: [LilaCompileError]
    ) {
        self.warnings.append(contentsOf: warnings)
        self.errors.append(contentsOf: errors)
    }

    public mutating func finalizeScopes(
        atOrAbove minDepth: Int,
        suppress: Bool,
        suppressUnusedParameters: Bool = false
    ) {
        let keysToFinalize = Self.orderedKeys(
            trackedVariables.keys.filter { $0.scopeDepth >= minDepth }
        )

        for key in keysToFinalize {
            guard let entry = trackedVariables.removeValue(forKey: key) else { continue }
            let ids = removeUnexaminedResultValues(for: key)
            let unexamined = !ids.isEmpty

            for id in ids {
                emitUnexaminedResultIfNeeded(
                    resultID: id,
                    level: entry.level,
                    reason: "Result variable '\(key.name)' goes out of scope without being examined",
                    suppress: suppress
                )
            }

            emitScopeExitUsageDiagnostics(
                key: key,
                entry: entry,
                unexamined: unexamined,
                suppress: suppress,
                suppressUnusedParameters: suppressUnusedParameters
            )
        }

        finalizeOrphanedUnexaminedResults(atOrAbove: minDepth, suppress: suppress)
        pruneReportedResultValues(atOrAbove: minDepth)
    }

    /// Emits unused-parameter / unused-local / unnecessary-mutability diagnostics for a
    /// binding whose tracked entry has already been removed from `trackedVariables`.
    private mutating func emitScopeExitUsageDiagnostics(
        key: LilaTypeChecker.VarKey,
        entry: TrackedVariable,
        unexamined: Bool,
        suppress: Bool,
        suppressUnusedParameters: Bool = false
    ) {
        // `_` and `_prefix` are the language's explicit "intentionally ignored" convention.
        guard !key.name.hasPrefix("_") else { return }

        switch entry.kind {
        case .parameter(let callable):
            guard !suppressUnusedParameters else { return }
            emitUnusedParameterDiagnosticIfNeeded(
                key: key,
                entry: entry,
                callable: callable,
                suppress: suppress
            )

        case .local(let isMutable, let isEntryGlobal):
            emitLocalUsageDiagnostic(
                key: key,
                entry: entry,
                isMutable: isMutable,
                isEntryGlobal: isEntryGlobal,
                unexamined: unexamined,
                suppress: suppress
            )
        }
    }

    private mutating func emitUnusedParameterDiagnosticIfNeeded(
        key: LilaTypeChecker.VarKey,
        entry: TrackedVariable,
        callable: String,
        suppress: Bool
    ) {
        guard !entry.wasRead && !entry.wasMutated else { return }
        emit(
            severity: Self.unusedParameterSeverity(for: entry.level),
            suppress: suppress,
            warningID: .unusedParameter,
            allowedWarnings: entry.allowedWarnings,
            warningMessage: { "[unusedParameter] Unused parameter '\(key.name)' in '\(callable)'" },
            error: { .strictnessUnusedParameter(name: key.name, callable: callable) }
        )
    }

    private mutating func emitLocalUsageDiagnostic(
        key: LilaTypeChecker.VarKey,
        entry: TrackedVariable,
        isMutable: Bool,
        isEntryGlobal: Bool,
        unexamined: Bool,
        suppress: Bool
    ) {
        if isEntryGlobal {
            if isMutable && !entry.wasMutated {
                emitUnnecessaryMutability(target: key.name, level: entry.level, suppress: suppress, allowedWarnings: entry.allowedWarnings)
            }
            // Entry globals are never reported as unused locals.
            return
        }

        if !entry.wasRead {
            // If an unexamined Result error was already emitted for this variable in `laborious`,
            // skip `unusedLocal` on the same binding so diagnostics remain focused.
            if !unexamined {
                emit(
                    severity: Self.unusedLocalSeverity(for: entry.level),
                    suppress: suppress,
                    warningID: .unusedLocal,
                    allowedWarnings: entry.allowedWarnings,
                    warningMessage: { "[unusedLocal] Unused variable '\(key.name)'" },
                    error: { .strictnessUnusedLocal(name: key.name) }
                )
            }
            // Unused variables do not additionally trigger unnecessaryMutability.
            return
        }

        if isMutable && !entry.wasMutated {
            emitUnnecessaryMutability(target: key.name, level: entry.level, suppress: suppress, allowedWarnings: entry.allowedWarnings)
        }
    }

    private mutating func emitUnnecessaryMutability(
        target: String,
        level: LilaStrictnessLevel,
        suppress: Bool,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) {
        let reason = "variable is never mutated; consider 'let'"
        emit(
            severity: Self.unnecessaryMutabilitySeverity(for: level),
            suppress: suppress,
            warningID: .unnecessaryMutability,
            allowedWarnings: allowedWarnings,
            warningMessage: { "[unnecessaryMutability] '\(target)': \(reason)" },
            error: { .strictnessUnnecessaryMutability(target: target, reason: reason) }
        )
    }

    /// Defensive cleanup for unexamined keys with no tracked entry (for example a key whose
    /// entry was finalized in an earlier pass). Such keys can only originate in `.laborious`,
    /// so `.laborious` is the correct fallback severity.
    private mutating func finalizeOrphanedUnexaminedResults(atOrAbove minDepth: Int, suppress: Bool) {
        let orphanIDs = Self.orderedResultValueIDs(
            unexaminedResultValues.filter { $0.key.scopeDepth >= minDepth }
        )
        for id in orphanIDs {
            setUnexaminedResultValues(unexaminedResultValues.filter { $0 != id })
            emitUnexaminedResultIfNeeded(
                resultID: id,
                level: .laborious,
                reason: "Result variable '\(id.key.name)' goes out of scope without being examined",
                suppress: suppress
            )
        }
    }
}
