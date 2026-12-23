# Cross-Feature Soundness & Edge-Case Audit Report — 2026-12-22

- **Original Prompt:** [Prompts/CROSS_FEATURE_SOUNDNESS_AUDIT.md](../Prompts/CROSS_FEATURE_SOUNDNESS_AUDIT.md)
- **Status:** Complete — documentation reconciled, 20 compiler/VM/stdlib soundness issues fixed, and 6 modular cross-feature test suites (43 tests) added under `Tests/CrossFeatureSoundness/`.

---

## 1. Status of Previously Tracked Compiler Boundaries

Both items flagged in the prompt's "check if" section were already resolved prior to this audit (`docs/CODE_HEALTH.md` has zero open entries):
- **Whole-slot reassignment on bare `mut` bindings** (`m := rhs`, including `mut (single (const | mut) ptr U)`) is implemented; this audit fixed missing escape-guard, outer-scope lifetime, drop-site `deinit` effect, and strictness-overwrite handling on that path.
- **Drop-site `deinit` effect checking in narrowed non-`Pure` callables** is implemented; this audit fixed forward-declared `struct` ordering, `let _` discards, and unmoved `take`-parameter drop checks.

---

## 2. Documentation Reconciliations & Additions

- **`docs/LANGUAGE_REFERENCE.md`:**
  - Added `Deque`/`Map`/`Set`, borrow-only values, and fresh non-copyable rvalue ownership transfer to parameter-passing rules.
  - Updated capability lattice implications to `Number => Frozen & Equatable & Comparable & Hashable`.
  - Aligned `@strictness` summary table (`_`/`_prefix` exemptions, typespec exemption, `_`-discard ban, consistent "field-only/variant-only" wording) and noted `[debugPrintInRelease]` is always a warning (never escalated by `laborious`).
  - Expanded `std.threads.launch` rejection list (functions permitting `Globals`, capturing closure pointers, `Globals`-using `deinit`).
  - Annotated `tryAt` and `tryAtMut` as `@sideEffects(Contained)`.
  - Clarified `reflect.*` caveats (`isPointerMutable` errors on non-pointers, `deinitSideEffects` is shallow with declared/inherited object bounds vs deduced struct `usedEffects`, all type-taking queries accept `ReflectType` handles, `getObjSideEffects` returns `[Contained]` for non-objects).
- **`docs/language/IR_ABI.md`:** Clarified user-defined `deinit` is disallowed on `synchronized object` in surface LILA; any synthesized member teardown follows `T_deinit(T*)`.
- **`docs/language/SIDE_EFFECTS.md`:** Documented that `object` `deinit` cannot be `@sideEffects(Pure)`, unannotated `object` `deinit` inherits its object's bound, `m := rhs` and unmoved `take` parameters are drop sites, and `@forbidSideEffects(none)` is a parse error.
- **`docs/language/STRICTNESS_LEVELS.md`:** Aligned "field-only/variant-only" wording and clarified `[debugPrintInRelease]` is warning-only.
- **`docs/language/BORROWING_AND_LIFETIMES.md`:** Documented whole-target `mut` assignment escape-guard/drop-site checking and the general `deinit`-before-unlock invariant across all exits.
- **`docs/language/CHANNELS.md`:** Documented `mpsc` debug self-deadlock semantics (traps only when at least one sender is live and all live senders belong to the blocking receiver's thread).
- **`docs/language/SYNCHRONIZED_OBJECTS.md`:** Documented monitor release on all exit paths including `try`, `break`, `match`, and trap/`panic`, strictly after method-local `deinit`s.
- **`docs/language/POINTERS_AND_OWNERSHIP.md`:** Documented branch-merge, loop-carried `take` (including `break` edges), no partial moves of bare `single ptr` fields, and clarified no implicit covariance on `take opt` for `Optional<single mut ptr T> -> Optional<single const ptr T>`.
- **`docs/language/TYPESPECS_AND_GENERICS.md`:** Documented greatest-fixed-point classification across recursive union cycles and clarified bare `<local? T>` vs `view Optional<T>`.

---

## 3. Compiler, VM & Stdlib Fixes (20 Total)

### Domains 1 & 2 (Early Exits, Cleanup, `deinit`, `take`, `match`)
1. **Loop `break`-edge flow state (`LilaTypeChecker.swift`, `StatementChecking.swift`):** Accumulated `breakMovedVariables` and `breakMaybeAssignedLetFields` across `break` paths, preserved across `restoreLoopNesting` via `pendingExitBreakMoved`/`pendingExitBreakMaybeLet`, and merged into post-loop state in `exitLoop` (catching post-loop use-after-move and double `let`-field assignment in `fn init`).
2. **Bare `try`, `take`, and owned closure statement drops (`ExpressionLowering.swift`):** Threaded `recordIfTemp` into `lowerTryExpr`, `lowerTake`, and `lowerLoweredClosure` so discarded owned values drop deterministically instead of leaking.
3. **Non-pointer consuming rvalue `match` subject cleanup (`FunctionLowerer.swift`, `StatementLowering.swift`):** Registered a move-flagged hidden drop slot for non-pointer consuming rvalue `match` subjects, cleared via `markMoved` once an arm's pattern and `if` guard both succeed so `try` inside a guard drops without leaking or double-dropping.
4. **Drop-site `deinit` effect checking holes (`ScopeResolution.swift`, `StatementChecking.swift`, `WhereTypeInference.swift`):** Lowered top-level `.structDecl` declarations before functions/objects/unions so `struct.deinitEffects` is computed prior to callers' drop checks; stopped skipping `let _` in narrowed non-`Pure` callables; validated unmoved `take` parameters at callable exit.
5. **`var` pattern bindings on bare `view`/`mut` in `match` (`PatternMatchingAndUnions.swift`):** Rejected `Some(var v)` / `Some(var m)` when `bType.pointerKind?.isLocal == true`.

### Domain 4 (Borrowing, Escape Guards, Deep Immutability, `link`, Sibling Splits)
6. **Bare `mut T` whole-slot reassignment (`StatementChecking.swift`):** Enforced `checkUniversalEscapeGuard`, outer-scope lifetime check against `targetDepth`, `for mut` check, drop-site `deinit` effect checking, and `consumeResultValueIfVariable` (consuming `Result` RHS without spuriously marking `mut Result` out-parameters unexamined).
7. **Branch/loop borrow-lock & `localProvenance` joins (`TypeEnv.swift`, `StatementChecking.swift`):** Extended `FlowState.BranchSnapshot` and `LoopSnapshot` to snapshot, restore, and union `activeBorrowLocks` and `localProvenances` across `if`/`else`, `match`, and loops.
8. **Transitive deep immutability on read-only tuple elements (`StatementChecking.swift`):** Rejected mutation through `single mut ptr`, `mut`, and `link` inside read-only pointer/borrow tuples (`view`, `single const ptr`, `multiple const ptr`) while preserving shallow `let` tuple `single mut ptr` mutability and `sync mut ptr` method calls.
9. **`mut (link U)` read-only traversal (`StatementChecking.swift`):** Rejected `link` mutation on temporaries in `checkMutableTemporaryLValue` and multi-level paths via `containsLocalBorrowPrefix` in `checkMutableMemberPointerField`.
10. **`derivedThroughLink` propagation (`TupleChecking.swift`):** Captured and propagated `lastExprDerivedThroughLink` through both `checkTupleLiteralExpr` (union across all elements rather than letting later elements overwrite it) and `checkLetDestructureStatement` -> `registerDestructureBinding`.
11. **`DestructureProvenanceSplit` (`TupleChecking.swift`):** Preserved `inherited` vs `cursorLocks` separation and stopped skipping field-rooted paths in `hasDerivedChainRoot`.

### Domains 3, 5 & 6 (Lattice, Monomorphization, `reflect.*`, Pure-Read, Concurrency, Purity, `Debug.println`)
12. **`Frozen => Escapable` for function types (`PointerTypeValidation.swift`):** Switched `containsLocalType` and `containsMutableLocal` to `CompositeChildPolicy.payload` so plain function types with borrow parameters remain `Escapable` while local closures remain local.
13. **Built-in `==`/`!=` conformance parity (`TypespecCapabilities.swift`):** Aligned `builtInOperatorSignature` with `checkEqualityBinaryExpr` to reject `containsIsolatedObject`, `containsLocalType && isNonCopyable`, and non-copyable tuples.
14. **Monomorphization pointer re-validation (`GenericMonomorphization.swift`):** Re-validated `.single(isMutable: false)` (`containsSyncPtr`), `.local` (`containsSyncPtr`), and `.multiple(isMutable: true)` (`validateLinkPtrPointee`) in `ensureTypeReadyImpl`.
15. **`reflect.*` metadata parity (`MemberAndOperatorChecking.swift`, `ReflectMetadata.swift`, `LilaVMComptimeEvaluator.swift`, `GenericMonomorphization.swift`):** Called `ensureTypeReady` in `checkReflectTypePropertyCall` for uninstantiated generic structs; added `annotations` to `ReflectUnionMeta`; unwrapped pointer wrappers in `effectsInfo(for:)`; preserved `param.isMutable` / `borrowMutable` in `makeParamInfo` and `InvocationArgDescriptor`.
16. **Pure-Read Condition temporary mutable-local composite bypass (`PointerConversionAndCalls.swift`, `PointerTransfersAndLifetimes.swift`):** Rejected transferring/passing borrow-only mutable locals (even inside fresh temporaries like `(m, 1)` or `Some(m)`) in Pure-Read Conditions.
17. **MPSC debug self-deadlock (`VMChannels.swift`):** For `family == .mpsc`, trapped only when `!liveSenders.isEmpty && liveSenders.allSatisfy { $0.ownerThread == thread }`, eliminating false traps when holding a spare `MpscSender` on `main`.
18. **`@sideEffects(Pure)` composite mutable-local parameter check (`EffectsAndAssignability.swift` + 7 callers + `LilaStandardLibrary/std/collections/iterator.lila`):** Rejected `param.isMutable` and `containsMutableLocal(param.type)` in `validatePureSignature`/`paramsHavePurityViolation`; updated `std.collections.MutSliceIter.init` from `@sideEffects(Pure)` to `@sideEffects(Contained)` (matching `MutSlice.init` and all `iterMut()` methods).
19. **`Debug.println` read-only borrow semantics (`MemberAndOperatorChecking.swift`):** Rejected explicit `take`/`mut` markers on `Debug.println`, borrowed `mut T` and `single ptr T` read-only as `view`, and passed `paramType` to `__formatValue`.
20. **Existing tests updated for newly enforced soundness rules:**
    - `Tests/LilaPointerTests.swift` (`testControlFlowMoves`): annotated `eat` as `@sideEffects(IO.Console, Blocking)` because it drops `Resource` (`println` in `deinit`).
    - `Tests/LilaChannelsTests.swift` (`testSharedTransferabilityInThreadsLaunch`): had `worker` return `take b` so Pass 5 `std.threads.launch` transferability rejects `Bad`'s `Globals`-using `deinit`.
    - `Tests/LilaConcurrencyTests.swift` (`testSpecSection7WorkedExample`): annotated `handleClient`/`acceptLoop` with `IO.Console, Blocking` because `handleClient` drops `Connection` (`println` in `deinit`).

---

## 4. Test Suites Added (`Tests/CrossFeatureSoundness/`)

- `SoundnessTestSupport.swift`: Shared helpers asserting exact `LilaCompileError.Kind`/`LilaParseError`/`LilaRuntimeError.Kind`, parser `SourceSpan`s via `LilaRunner.checkOnly`, `IRVerifier.verify`, and `LilaRunner.runAndCaptureIOWithWarnings` across `.debug` and `.release` modes.
- `EarlyExitAndCleanupTests.swift` (Domain 1 — 10 tests)
- `TakeAndControlFlowTests.swift` (Domain 2 — 7 tests)
- `GenericsAndReflectionTests.swift` (Domain 3 — 7 tests)
- `BorrowingAndExclusivityTests.swift` (Domain 4 — 6 tests)
- `ConcurrencyAndPureReadTests.swift` (Domain 5 — 6 tests)
- `PurityDispatchAndStrictnessTests.swift` (Domain 6 — 7 tests)

*(43 total new tests — every `testPOS_` and `testRUN_` verifies lowered IR through `IRVerifier.verify`.)*

---

## 5. Verification Results

- **`swift build --build-tests`:** Succeeded with **0 warnings**.
- **Full debug (`-Onone`) `swift test` (task-467):** **835 / 836 passed**; the sole failure was the expected stdout line ordering in `TakeAndControlFlowTests.testRUN_takeWithWhereHelpersFreezeShareAndOptionalFreeze` (`drop:10\n11\n...` vs `11\ndrop:10\n...`, because `freezeAndRead(take p)` drops `q` before returning `11` to `println`).
- **Targeted re-run after fixing that expectation (`swift build --build-tests && swift test --filter TakeAndControlFlowTests`):** **7 / 7 passed** with **0 warnings** (bringing total to **836 / 836** verified with no compiler changes since the full run).
- **Release-mode checks:** Verified `Debug.println` stripping, `[debugPrintInRelease]` warning emission, side-effecting argument stripping, and channel debug self-deadlock toggle (1:1 trap in `.debug`, no false trap on valid MPSC with spare sender on `main`).
- **`docs/CODE_HEALTH.md`:** Left untouched (zero open deferred debt items).
