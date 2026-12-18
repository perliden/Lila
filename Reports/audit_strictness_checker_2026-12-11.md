# Step 1 Code-Quality Audit: Strictness Checker

- **Date & Time:** 2026-12-11 21:12 EET
- **Subsystem:** Strictness Checker
- **Audited Files:**
  - `Sources/LilaCompiler/LilaStrictnessChecker.swift`
- **Verification:** `swift build` (0 warnings), `swift test` (550/550 passed)

## Mechanical Cleanups Applied

Note: this file contains **0 `@unchecked Sendable` types**, **0 `fatalError` calls**, and **0 silent `default:` branches**; all switches over strictness severities and variable kinds are exhaustive.

- **Function Decomposition & `-Onone` Stack Hygiene:**
  - Decomposed `finalizeScopes(atOrAbove:suppress:)` into `emitScopeExitUsageDiagnostics`, `emitUnusedParameterDiagnosticIfNeeded`, `emitLocalUsageDiagnostic`, `emitUnnecessaryMutability`, and `finalizeOrphanedUnexaminedResults`. The per-binding finalization loop is now short and each branch is a small helper; no recursive or large composite return values were introduced.
  - Decomposed `handleVariableOverwrite(...)` into `reportOverwrittenUnexaminedResultIfNeeded(...)` and `beginTrackingAssignedResult(...)`, keeping the hot path (`rhsIsVariableTransfer` check plus `consumeResultValueIfVariable`) inline.
- **Deduplication & Boilerplate Reduction:**
  - Added `varKey(scopeDepth:name:)` to replace repeated `LilaTypeChecker.VarKey(...)` constructions.
  - Added `orderedKeys(_:)` as the single deterministic `(scopeDepth, name)` ordering used by early-exit checks, scope finalization, and orphan cleanup (previously three identical filter/sort chains).
  - Simplified `markVariableRead` / `markVariableMutated` to optional-chain assignments, removing the redundant `!= nil` check and second dictionary lookup.
  - Unified the two "variable is never mutated; consider 'let'" emissions through `emitUnnecessaryMutability(target:level:suppress:)`.
- **Invariant & Intent Comments Added:**
  - Documented the binding-lifecycle intent of `reportedUnexaminedResults` and its role in de-duplicating reports across branches.
  - Documented the orphan fallback severity (`.laborious`) in `checkEarlyExitUnexaminedResults` and `finalizeOrphanedUnexaminedResults`: unexamined keys can only originate from `.laborious` bindings.
  - Documented that `_` / `_prefix` names are intentionally exempt from unused-variable and unused-parameter diagnostics, and that entry globals never report `unusedLocal`.
  - Documented that `recordNestedNonCapturingFunction`'s error closure is unreachable because that rule never escalates above `.warning`.
  - Documented that `recordExplicitResultDiscard` is a no-op below `.laborious` because `discardedResult` owns the warning path.
  - Documented RHS-before-store consumption in `handleVariableOverwrite` and why `requiresMutatingViaTypespec` suppresses the mutating-method warning.

## Obvious Bugs Fixed or Flagged

### Fixed
- No clear-cut, zero-ambiguity behavioral bugs were fixed in this pass. The refactor preserves the existing diagnostics, ordering, severity matrix, and public API.

### Flagged (Left for Review)
1. **Stale `reportedUnexaminedResults` marker suppresses later overwrite diagnostics** (`Sources/LilaCompiler/LilaStrictnessChecker.swift:231-233`, `293-309`, `367-379`) — The marker is keyed only by `(scopeDepth, name)`, not by Result-value generation. Once a key is reported, a later Result assignment at the same key inherits the marker; overwriting that new value without examining it is silently skipped until scope finalization. Confirmed with a temporary direct-unit probe (removed before the final test run): two overwrites after a prior report produced only one `[unexaminedResult]` error where two distinct values were dropped. A correct fix needs per-value generation (tied through `FlowState` snapshots), so this was left for Step 2.
2. **Duplicate unexamined-result diagnostics at scope finalization after an early-exit report** (`LilaStrictnessChecker.swift:431-450`, `560-577`) — `finalizeScopes` removes the key from `reportedUnexaminedResults` *before* calling `emitUnexaminedResultIfNeeded`, so an unexamined Result already reported by `checkEarlyExitUnexaminedResults` is reported a second time when its scope finalizes. A temporary probe produced two errors for one binding (`must be examined on all paths...` plus `goes out of scope...`). This is user-visible only through the accumulated `errors` array (audits currently throw `errors.first`), and is the same lifecycle issue as item 1; fixing one without generation tracking risks hiding a re-bound value's diagnostic.

## Deferred for Step 2

- **Result report-marker lifecycle:** Items 1–2 above. Replace the per-key `Set<VarKey>` marker with a value-generation-aware mechanism that survives `FlowState` branch/loop snapshots, so each Result value is reported at most once and every dropped value is reported.
- **Access-control tightening:** `TrackedVariable.key` (`:17`) and `TrackedVariable.isResultType` (`:20`) are public but unread anywhere in `Sources/` or `Tests/`; `appendExternalWarnings(_:)` (`:175`) has no repository callers; and seven of the eight public static severity functions are only used inside this file (`unusedLocalSeverity`, `unusedParameterSeverity`, `unnecessaryMutabilitySeverity`, `discardedResultSeverity`, `tryForbiddenSeverity`, `unexaminedResultSeverity`, `nestedNonCapturingFunctionSeverity`). The mutable tracking collections (`trackedVariables`, `unexaminedResults`, `reportedUnexaminedResults`) are also public because `FlowState` snapshots manipulate them directly. Narrowing these requires verifying external library consumers, which is out of scope for Step 1.
- **Redundant overwrite-transfer flag:** `handleVariableOverwrite` exposes `rhsIsVariableTransfer`, but its only in-repo caller always passes `true`. Simplifying the signature would remove a branch, but it is a public API change and was left alone.
