# Cross-Feature Soundness & Edge-Case Audit Prompt

> **Status:** Active implementation prompt. Archived alongside resolved clarifications below.

Compiler soundness bugs rarely surface in single-feature happy paths; they hide where ownership, borrow locking, control-flow exits, generic monomorphization, effect checking, `comptime` reflection, and runtime teardown intersect. Systematically audit the LILA compiler pipeline (`LilaParser`, `LilaTypeChecker`, `LilaPointerChecker`, `LilaStrictnessChecker`, `LilaIRLowerer`, `IRVerifier`, `LilaVM`, and `LilaVMComptimeEvaluator`) against `LANGUAGE_REFERENCE.md` and `docs/language/`, and build a comprehensive cross-feature test matrix.

## Clarifications Resolved During Audit

1. **Test Directory Location:** `Package.swift` configures `.testTarget(name: "LilaCompilerTests")` rooted at `Tests/` (not `Tests/LilaTests/`). All six modular test suites live under `Tests/CrossFeatureSoundness/`.
2. **Previously Tracked Compiler Boundaries (Both Resolved):**
   - Whole-slot reassignment on bare `mut` bindings (`m := rhs`, including `mut (single (const | mut) ptr U)`) is implemented in the compiler and documented in `docs/LANGUAGE_REFERENCE.md` and `docs/language/BORROWING_AND_LIFETIMES.md`. The audit found and fixed missing escape-guard, lifetime, drop-site `deinit` effect, and strictness-overwrite checks on that path.
   - Drop-site `deinit` effect checking in non-`Pure` narrowed `@sideEffects(...)` functions is implemented in the compiler and documented in `docs/LANGUAGE_REFERENCE.md` and `docs/language/SIDE_EFFECTS.md`. The audit found and fixed forward-declaration ordering, `let _` discard, and `take`-parameter holes in it.
3. **Spec / Doc Discrepancies Reconciled:** All discrepancies between `docs/LANGUAGE_REFERENCE.md` and `docs/language/*.md` (`IR_ABI.md` synchronized `deinit` wording, `LANGUAGE_REFERENCE.md` fresh non-copyable rvalue transfer, `Number` implications, `object` `deinit` `Pure` ban, `@forbidSideEffects(none)`, `std.threads.launch` rejection list, `tryAt`/`tryAtMut` `@sideEffects(Contained)`, strictness table alignment, `[debugPrintInRelease]` warning severity, and `reflect.*` caveats) were reconciled alongside the fixes.

## Verification Layers & Agent Guardrails

1. **Layer 1 — Negative Compile-Time Tests (`testNEG_`):** Assert that unsound feature combinations fail at the expected stage with the specific expected error case (and `SourceSpan`, where applicable)—never merely asserting that *any* error was thrown.
2. **Layer 2 — Positive Compile-Time & IR Verification (`testPOS_`):** Assert valid edge-case combinations type-check, monomorphize, lower cleanly, and pass `IRVerifier` with balanced stacks, valid lock/unlock pairing, and intact drop guards.
3. **Layer 3 — Runtime Behavioral Probes (`testRUN_`):** Execute lowered programs on `LilaVM` using deterministic runtime probes (drop-order tracer, monitor re-acquisition probe, borrow-lock & channel-drain probe).

## Domains Covered

- **Domain 1:** Early Exits (`try`, `return`, `break`, `continue`, `panic`) × Loops, Monitors, `init`, & `deinit`
- **Domain 2:** Ownership Moves (`take`) × `where` Helpers, Closures, `match` Arms, Tuples, & Loops
- **Domain 3:** Generic Monomorphization × Capability Lattice (`Escapable`, `Copyable`, `NoDeinit`, `Frozen`), `isolated object`, & `reflect.*`
- **Domain 4:** Scoped Borrowing (`view` / `mut`, `@lifetime`, Tuples, `splitAtMut`) × Exclusivity & Escape Guards
- **Domain 5:** Concurrency (`synchronized object`, `sync (const|mut) ptr`, `std.threads`, `std.channels`) × Pure-Read Conditions & Effects
- **Domain 6:** Purity (`@sideEffects(Pure)`), `@forbidSideEffects`, `Debug.println`, `for` Dispatch, & `@strictness`

## Test Suites

- `Tests/CrossFeatureSoundness/EarlyExitAndCleanupTests.swift` (Domain 1)
- `Tests/CrossFeatureSoundness/TakeAndControlFlowTests.swift` (Domain 2)
- `Tests/CrossFeatureSoundness/GenericsAndReflectionTests.swift` (Domain 3)
- `Tests/CrossFeatureSoundness/BorrowingAndExclusivityTests.swift` (Domain 4)
- `Tests/CrossFeatureSoundness/ConcurrencyAndPureReadTests.swift` (Domain 5)
- `Tests/CrossFeatureSoundness/PurityDispatchAndStrictnessTests.swift` (Domain 6)

## Required Verification Gates

- `swift build --build-tests` succeeds with **0 warnings**.
- Full `swift test` passes in **debug (`-Onone`) mode**.
- Release-mode verification confirms `Debug.println` stripping, `[debugPrintInRelease]` warnings, and channel debug self-deadlock toggle.
- All `POS` and `RUN` tests pass `IRVerifier` cleanly.
