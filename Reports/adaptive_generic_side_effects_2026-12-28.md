# Implementation Report: Adaptive Generic Side Effects (`@sideEffects(<Base>, Adapts)`)

**Date:** 2026-12-28
**Prompt:** [`Prompts/adaptive_generic_side_effects.md`](../Prompts/adaptive_generic_side_effects.md)

---

## Summary

Implemented generic adaptive side effects across the parser, AST/IR annotation plumbing, cache/DTO/journal layers, type checker, monomorphization, strictness checker, standard library, tests, and living documentation.

- Added contextual `Adapts` parsing and validation inside `@sideEffects(...)` / `@forbidSideEffects(...)`, with explicit base effects, invalid-placement diagnostics, canonical formatting, and cache persistence.
- Implemented declaration-time deferral for the four adapting operation categories (generic `Callable` invocations/callback intrinsics, behavioral typespec requirement dispatches, nested Adapts calls with open type arguments, and T-dependent generic drop deinit), while keeping ownership/borrow/Pure structural and non-deferred effect checks at declaration time.
- Added monomorphization specialization summaries (`effectiveEffects`, `isPure`, signature-conservative plus actual mutation sets, actual body mutation sets for Pure-Read Conditions, origin descriptions) with provenance rebasing, T-dependent drop effects, generic wrapper `deinit` split, direct self-recursion identity, and least-fixed-point propagation for mutually recursive Adapts specializations.
- Enforced summaries at caller sites (Pure local-target matrix matching existing `isContainedDirectCallLocalSafe` behavior, Pure-Read Conditions actual-mutation ban, `comptime`, ambient callers, synchronized/global locks), with no new restriction on `Pure` and unchanged `pure-deinit` rules.
- Added lazy generic object/union header checks (`[methodExceedsObjectEffects]`), explicit-contract conformance verification (lazy use plus immediate generic-instantiation rejection), specialized function-item effects and `Frozen`, `Invocation<R>` effect stamping, thread-launch checking, and reflection reporting.
- Implemented closure/default-expression inheritance/exclusion and strictness behavior (`missingSideEffects` satisfaction, `broadSideEffects` on non-deferred `<Base>` usage, `redundantSideEffects` duplicate/zero-adapting checks with `comptime` branch suppression).
- Migrated standard library annotations and callback intrinsic propagation: `std.parallel.pipe.forEach`, `std.cmp.{compare,min,max,clamp}`, `std.collections.{contains,indexOf,binarySearch,sort}`, and `std.assert.assertEq`.

---

## Changes Made

### Parser, AST, IR & Cache
- `LilaParser/LexiconAndPrimitives.swift`, `ExpressionParsers.swift`, `StatementAndDeclParsers.swift`, `TypespecAndGenericParsers.swift`: contextual `Adapts` parsing, placement/redundancy validation, and annotation storage.
- `LilaAST/ASTTypesAndEffects.swift`, `IRValueTypes.swift`, `IRASTBridge.swift`: added `adaptsEffects` / `adaptsCount` to source/IR annotations and parsing helpers.
- `LilaCacheDTOs/{ASTExprStmtAndTypeDTOs,CoreAndIRPrimitivesDTOs,TypeCheckerAndCheckDeltaDTOs}.swift`, `LilaCheckStateJournal.swift`, `LilaCompilationCache.swift`: added annotation fields, specialization summary (`adaptsSummaries`) delta/journal persistence, and `sawAdaptingOperation` template strictness aggregation; bumped `schemaVersion` to `9` and `LilaCacheDTOFormat.version` to `6`.

### Type Checker & Monomorphization
- `LilaTypeChecker/AdaptsEffects.swift`: added `LilaAdaptsSummary`, collector, mutation-target/provenance rebasing, pending dependency edges, least-fixed-point finalization, caller enforcement, Pure-Read mutation gating, explicit-contract conformance verification, header-bound helpers, function-value effective effects, syntax detection, and template strictness helpers.
- `LilaTypeChecker.swift`: added `adaptsSummaries` journaled storage, Adapts state/recipe/pending-edge program state, callable Adapts fields, and `withAdaptingOperation`.
- `GenericMonomorphization.swift`, `CallChecking.swift`, `MemberAndOperatorChecking.swift`, `ConstructorAndInferenceChecking.swift`, `LoweringBuilders.swift`, `ClosuresAndWhere.swift`: wired Adapts context setup, summary collection/finalization, recursion edges, closure inheritance, default-expression exclusion, function-item/Invocation stamping, and caller checks across functions, methods, operators, initializers, unions, and generic wrappers.
- `PolicyValidators.swift`, `EffectsAndAssignability.swift`, `StatementChecking.swift`, `WhereTypeInference.swift`, `TypeDeclChecking.swift`, `ComptimeElaborator.swift`, `ExpressionChecking.swift`, `PatternMatchingAndUnions.swift`, `TupleChecking.swift`, `ScopeResolution.swift`, `PipeChecking.swift`: validator deferral, pure-deinit recording, nested/where helper inheritance, strictness collection, and `__pipeCallSinkGuarded` propagation.
- `LilaStrictnessChecker.swift`: Adapts strictness handling and zero-adapting-operation warnings.

### Standard Library
- `std/parallel/pipe/pipe.lila`: `forEach` now `@sideEffects(Channels, Threads, Blocking, Adapts)`.
- `std/cmp/cmp.lila`: `compare`, `min`, `max`, `clamp` now `@sideEffects(Pure, Adapts)`.
- `std/collections/algorithms.lila`: `contains`, `indexOf`, `binarySearch`, `sort` now `@sideEffects(Pure, Adapts)`.
- `std/assert/assert.lila`: `assertEq` now `@sideEffects(Pure, Adapts)`.

### Tests & Documentation
- Added `Tests/LilaAdaptsTests.swift` (18 tests) covering basic specialization, IO propagation/rejection, generic object/union members and lazy headers, wrapper deinit split, stdlib helpers, closures/invocation/reflection/function items, explicit contracts, Pure-Read mutation rules, strictness warnings, invalid placements, mutual-recursion fixed point, and default/branch behavior.
- Updated `Tests/LilaParallelPipeTests.swift`: narrowed caller now permits adapted `forEach` while still rejecting `stageIO`; split into positive `testNarrowedCallerAllowsAdaptingForEachButRejectsStageIO`.
- Updated `Tests/LilaCacheDTOTests.swift` for the new template strictness delta field.
- Updated `docs/LANGUAGE_REFERENCE.md` (§10, §11, §12, §14) and `docs/language/{SIDE_EFFECTS,STRICTNESS_LEVELS,CLOSURES,TYPESPECS_AND_GENERICS,INVOCATIONS_AND_THREADS,PARALLEL_PIPE,STANDARD_LIBRARY}.md`.
- Archived finalized specification with clarifications in `Prompts/adaptive_generic_side_effects.md`.

---

## Findings & Notes

1. **Existing `forEach` caller test intentionally changed:** `LilaParallelPipeTests.testRejectsNarrowedCallerForStageIOAndForEach` previously expected narrowed `forEach` to fail. Since `forEach` is now `Adapts` with base `Channels, Threads, Blocking`, narrowed callers may invoke it with an `IO.Console` sink, while `stageIO` still requires `Outside, Concurrency, Blocking`. The test was updated to verify both halves.
2. **Cache schema bump required:** Persisted annotation/IR/summary DTOs changed, so `LilaCacheConfig.schemaVersion` and `LilaCacheDTOFormat.version` were bumped to avoid stale cache reuse.
3. **Mutual recursion least fixed point:** Implemented dependency-edge propagation with collector/recipe registration and finalization across specialization completion; added a regression test whose rejection depends on the fixed-point update.
4. **Known unrelated behavior:** Generic wrapper object with explicit `deinit` can emit duplicate `LoggingId` teardown output in runtime output (reproduced without Adapts on baseline `Box<T>`). The wrapper-deinit split test asserts the relevant effect/output substrings rather than exact count.

---

## Verification

- **`swift build --build-tests` (debug):** succeeded with **0 warnings**.
- **Targeted tests:** `LilaAdaptsTests` (18/18), `LilaParallelPipeTests` (28/28), plus cache/strictness/side-effects/unboxed-closure suites passed.
- **Full `swift test` (debug, `-Onone`):** **1,085 tests, 0 failures** (`Executed 1085 tests, with 0 failures (0 unexpected) in 405.781 seconds`).
