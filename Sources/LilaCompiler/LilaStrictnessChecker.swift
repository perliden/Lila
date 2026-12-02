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
        public let key: LilaTypeChecker.VarKey
        public let kind: VariableKind
        public let level: LilaStrictnessLevel
        public let isResultType: Bool
        public var wasRead: Bool = false
        public var wasMutated: Bool = false
    }

    public private(set) var warnings: [LilaCompileWarning] = []
    public private(set) var errors: [LilaCompileError] = []

    public var trackedVariables: [LilaTypeChecker.VarKey: TrackedVariable] = [:]
    public var unexaminedResults: Set<LilaTypeChecker.VarKey> = []
    public var reportedUnexaminedResults: Set<LilaTypeChecker.VarKey> = []

    public init() {}

    public enum Severity: Equatable, Sendable {
        case off
        case warning
        case error
    }

    // MARK: - Rule Severity Matrix

    public static func unusedLocalSeverity(for level: LilaStrictnessLevel) -> Severity {
        switch level {
        case .easy: return .warning
        case .moderate: return .warning
        case .laborious: return .error
        }
    }

    public static func unusedParameterSeverity(for level: LilaStrictnessLevel) -> Severity {
        switch level {
        case .easy: return .off
        case .moderate: return .warning
        case .laborious: return .error
        }
    }

    public static func unnecessaryMutabilitySeverity(for level: LilaStrictnessLevel) -> Severity {
        switch level {
        case .easy: return .off
        case .moderate: return .warning
        case .laborious: return .error
        }
    }

    public static func discardedResultSeverity(for level: LilaStrictnessLevel) -> Severity {
        switch level {
        case .easy: return .warning
        case .moderate: return .warning
        case .laborious: return .error
        }
    }

    public static func tryForbiddenSeverity(for level: LilaStrictnessLevel) -> Severity {
        switch level {
        case .easy, .moderate: return .off
        case .laborious: return .error
        }
    }

    public static func unexaminedResultSeverity(for level: LilaStrictnessLevel) -> Severity {
        switch level {
        case .easy, .moderate: return .off
        case .laborious: return .error
        }
    }

    public static func nestedNonCapturingFunctionSeverity(for level: LilaStrictnessLevel) -> Severity {
        switch level {
        case .easy: return .off
        case .moderate, .laborious: return .warning
        }
    }

    public static func implicitNewtypeConversionSeverity(for level: LilaStrictnessLevel) -> Severity {
        switch level {
        case .easy: return .off
        case .moderate: return .warning
        case .laborious: return .error
        }
    }

    public mutating func recordImplicitNewtypeConversionWarning(
        from sourceType: String,
        to targetType: String,
        level: LilaStrictnessLevel,
        suppress: Bool
    ) {
        guard !suppress, Self.implicitNewtypeConversionSeverity(for: level) == .warning else { return }
        warnings.append(
            LilaCompileWarning(
                message: "[implicitNewtypeConversion] Implicit conversion from '\(sourceType)' to '\(targetType)'; use explicit '\(targetType)(...)' conversion"
            )
        )
    }

    public mutating func recordNestedNonCapturingFunction(
        name: String,
        level: LilaStrictnessLevel,
        suppress: Bool
    ) {
        let severity = Self.nestedNonCapturingFunctionSeverity(for: level)
        emit(
            severity: severity,
            suppress: suppress,
            warningMessage: {
                "[nestedNonCapturingFunction] Non-capturing nested function '\(name)' should be placed in a function-level 'where' clause"
            },
            error: { .closureError("unexpected error for nestedNonCapturingFunction") }
        )
    }

    public static func isResultType(_ type: LilaType) -> Bool {
        if case .generic("Result", let args) = type, args.count == 2 {
            return true
        }
        return false
    }

    // MARK: - Diagnostic Emission

    private mutating func emit(
        severity: Severity,
        suppress: Bool,
        warningMessage: () -> String,
        error: () -> LilaCompileError
    ) {
        guard !suppress else { return }
        switch severity {
        case .off:
            return
        case .warning:
            warnings.append(LilaCompileWarning(message: warningMessage()))
        case .error:
            errors.append(error())
        }
    }

    public mutating func appendExternalWarnings(_ more: [LilaCompileWarning]) {
        warnings.append(contentsOf: more)
    }

    // MARK: - Variable & Parameter Registration / Tracking

    public mutating func registerLocal(
        scopeDepth: Int,
        name: String,
        isMutable: Bool,
        isEntryGlobal: Bool = false,
        type: LilaType,
        level: LilaStrictnessLevel,
        trackUnexaminedResult: Bool
    ) {
        let key = LilaTypeChecker.VarKey(scopeDepth: scopeDepth, name: name)
        let isResult = Self.isResultType(type)
        trackedVariables[key] = TrackedVariable(
            key: key,
            kind: .local(isMutable: isMutable, isEntryGlobal: isEntryGlobal),
            level: level,
            isResultType: isResult
        )
        if trackUnexaminedResult && isResult && level == .laborious {
            unexaminedResults.insert(key)
        }
    }

    public mutating func registerParameter(
        scopeDepth: Int,
        name: String,
        callable: String,
        type: LilaType,
        level: LilaStrictnessLevel
    ) {
        let key = LilaTypeChecker.VarKey(scopeDepth: scopeDepth, name: name)
        trackedVariables[key] = TrackedVariable(
            key: key,
            kind: .parameter(callable: callable),
            level: level,
            isResultType: Self.isResultType(type)
        )
    }

    public mutating func markVariableRead(scopeDepth: Int, name: String) {
        let key = LilaTypeChecker.VarKey(scopeDepth: scopeDepth, name: name)
        if trackedVariables[key] != nil {
            trackedVariables[key]?.wasRead = true
        }
    }

    public mutating func markVariableMutated(scopeDepth: Int, name: String) {
        let key = LilaTypeChecker.VarKey(scopeDepth: scopeDepth, name: name)
        if trackedVariables[key] != nil {
            trackedVariables[key]?.wasMutated = true
        }
    }

    // MARK: - Result Consumption & Overwriting

    public mutating func markResultConsumed(scopeDepth: Int, name: String) {
        let key = LilaTypeChecker.VarKey(scopeDepth: scopeDepth, name: name)
        unexaminedResults.remove(key)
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
        let key = LilaTypeChecker.VarKey(scopeDepth: scopeDepth, name: name)
        if unexaminedResults.contains(key) {
            // Reassigning a mutable Result binding from a self-transform? Even `r = f(r)` passes `r`
            // as an arg, which already consumed the old `r` before checking RHS / overwrite.
            // If `r` is still unexamined here, it was overwritten without ever examining the prior Result.
            emitUnexaminedResultIfNeeded(key: key, level: level, reason: "Result variable '\(name)' overwritten before being examined", suppress: suppress)
            unexaminedResults.remove(key)
        }
        if rhsIsVariableTransfer {
            consumeResultValueIfVariable(rhsExpr, env: env)
        }
        if level == .laborious && Self.isResultType(newType) {
            if name == "_" {
                recordUnexaminedResult(
                    reason: "cannot discard 'Result' with '_'",
                    level: level,
                    suppress: suppress
                )
            } else {
                unexaminedResults.insert(key)
            }
        }
    }

    public mutating func recordExplicitResultDiscard(
        bindingName: String,
        level: LilaStrictnessLevel,
        suppress: Bool
    ) {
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
        suppress: Bool
    ) {
        let severity = Self.discardedResultSeverity(for: level)
        emit(
            severity: severity,
            suppress: suppress,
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
        key: LilaTypeChecker.VarKey,
        level: LilaStrictnessLevel,
        reason: String,
        suppress: Bool
    ) {
        guard !suppress, level == .laborious else { return }
        guard !reportedUnexaminedResults.contains(key) else { return }
        reportedUnexaminedResults.insert(key)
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
        let candidates = unexaminedResults
            .filter { $0.scopeDepth >= minScopeDepth }
            .sorted { ($0.scopeDepth, $0.name) < ($1.scopeDepth, $1.name) }
        for key in candidates {
            let level = trackedVariables[key]?.level ?? .laborious
            emitUnexaminedResultIfNeeded(
                key: key,
                level: level,
                reason: "Result variable '\(key.name)' must be examined on all paths before exiting scope",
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
        suppress: Bool
    ) {
        guard !didMutateSelf && !requiresMutatingViaTypespec else { return }
        let severity = Self.unnecessaryMutabilitySeverity(for: level)
        let target = "\(objectName).\(methodName)"
        let reason = "method is marked 'mutating' but does not mutate 'self'"
        emit(
            severity: severity,
            suppress: suppress,
            warningMessage: { "[unnecessaryMutability] '\(target)': \(reason)" },
            error: { .strictnessUnnecessaryMutability(target: target, reason: reason) }
        )
    }

    // MARK: - Scope Finalization (`popScope`)

    public mutating func finalizeScopes(atOrAbove minDepth: Int, suppress: Bool) {
        let keysToFinalize = trackedVariables.keys
            .filter { $0.scopeDepth >= minDepth }
            .sorted { ($0.scopeDepth, $0.name) < ($1.scopeDepth, $1.name) }

        for key in keysToFinalize {
            guard let entry = trackedVariables.removeValue(forKey: key) else { continue }
            let unexamined = unexaminedResults.remove(key) != nil
            reportedUnexaminedResults.remove(key)

            if unexamined {
                emitUnexaminedResultIfNeeded(
                    key: key,
                    level: entry.level,
                    reason: "Result variable '\(key.name)' goes out of scope without being examined",
                    suppress: suppress
                )
            }

            if key.name.hasPrefix("_") {
                continue
            }

            switch entry.kind {
            case .parameter(let callable):
                if !entry.wasRead && !entry.wasMutated {
                    let severity = Self.unusedParameterSeverity(for: entry.level)
                    emit(
                        severity: severity,
                        suppress: suppress,
                        warningMessage: { "[unusedParameter] Unused parameter '\(key.name)' in '\(callable)'" },
                        error: { .strictnessUnusedParameter(name: key.name, callable: callable) }
                    )
                }

            case .local(let isMutable, let isEntryGlobal):
                if isEntryGlobal {
                    if isMutable && !entry.wasMutated {
                        let severity = Self.unnecessaryMutabilitySeverity(for: entry.level)
                        let reason = "variable is never mutated; consider 'let'"
                        emit(
                            severity: severity,
                            suppress: suppress,
                            warningMessage: { "[unnecessaryMutability] '\(key.name)': \(reason)" },
                            error: { .strictnessUnnecessaryMutability(target: key.name, reason: reason) }
                        )
                    }
                    continue
                }
                // If an unexamined Result error was already emitted for this variable in `laborious`,
                // skip emitting `unusedLocal` on the same binding so diagnostics remain focused.
                if !entry.wasRead {
                    if !unexamined {
                        let severity = Self.unusedLocalSeverity(for: entry.level)
                        emit(
                            severity: severity,
                            suppress: suppress,
                            warningMessage: { "[unusedLocal] Unused variable '\(key.name)'" },
                            error: { .strictnessUnusedLocal(name: key.name) }
                        )
                    }
                    // Unused variables do not additionally trigger unnecessaryMutability.
                    continue
                }

                if isMutable && !entry.wasMutated {
                    let severity = Self.unnecessaryMutabilitySeverity(for: entry.level)
                    let reason = "variable is never mutated; consider 'let'"
                    emit(
                        severity: severity,
                        suppress: suppress,
                        warningMessage: { "[unnecessaryMutability] '\(key.name)': \(reason)" },
                        error: { .strictnessUnnecessaryMutability(target: key.name, reason: reason) }
                    )
                }
            }
        }

        // Clean up any leftover unexamined keys at or above minDepth that weren't in trackedVariables.
        let orphanKeys = unexaminedResults
            .filter { $0.scopeDepth >= minDepth }
            .sorted { ($0.scopeDepth, $0.name) < ($1.scopeDepth, $1.name) }
        for key in orphanKeys {
            unexaminedResults.remove(key)
            reportedUnexaminedResults.remove(key)
            emitUnexaminedResultIfNeeded(
                key: key,
                level: .laborious,
                reason: "Result variable '\(key.name)' goes out of scope without being examined",
                suppress: suppress
            )
        }
    }
}
