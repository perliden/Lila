# Parallel Batch Pipelines (`std.parallel.batch`) Implementation Report

**Date:** 2027-01-02  
**Prompt archive:** `Prompts/parallel_batch_pipeline_2027-01-02.md`  
**Module:** `LilaStandardLibrary/std/parallel/batch/batch.lila`

## Summary

Implemented the horizontal, strictly non-ambient (`@effects(Contained)`) lazy batch pipeline library `std.parallel.batch` with full `LilaVM`, C11 backend, and `comptime` parity.

### Library (`LilaStandardLibrary/std/parallel/batch/batch.lila`)

- Sources: `fromSlice`, `fromSliceMap`, `fromDrain`, `fromDrainMap` over `SliceSource<In>` / `DrainSource<In>` with read-only `ViewMapStep<In, Out, F>`, compile-time recursive `reflect.*` validation, and runtime `parts`/`batchSize` validation before borrowing/draining.
- Lazy O(1) stages: `map`, `filterMap`, `flatMap` building type-level `Step`/`Sink` chains with `@effects(Contained) ... & Frozen` callbacks.
- Deterministic terminals: `collect`, `collectChunks`, `fold` (required `parts >= 1`, first item initializes chunk accumulator, left-to-right combine including single-chunk survivors), `takeN` (zero count drains/drops without running stages), `any`, `all`, `count`.
- `ChunkedArray<T>`: `@effects(Pure)` `count`, `isEmpty`, `chunkCount`, `chunk` (bounds trap `"ChunkedArray chunk index out of bounds"`), consuming `take fn toArray()` for Copyable and non-Copyable `T`, omitting empty segments.
- Named `fromDrain*` plans retain their exclusive lexical borrow on the source array until the plan's enclosing block exits, even after terminal consumption; temporary `|>` pipelines release at the end of the full expression.
- Copyable view-mapping callbacks accept both by-value and `view In` functions; non-Copyable/bare-isolated inputs continue to be inspected only through `view In`.
- `fold` callback invocation is routed through a private helper to avoid public parameter-name collisions (e.g. a user function named `step` passed as both `step:` and `combine:`).

### Compiler, VM, C Runtime & Cache

- Added four runtime intrinsics across metadata, type checking, IR, cache DTOs, IR lowering, VM dispatch, and C emission:
  - `__parallelBatchSlice`
  - `__parallelBatchMove`
  - `__parallelBatchShouldStop`
  - `__parallelBatchMarkDecisive`
- Added `VMParallelBatchControl`/batch request, worker execution, deterministic chunk result collection, lowest-index trap propagation, and atomic `minDecisive` short-circuit stop in `VMParallel.swift` / `LilaVM.swift`.
- Added C runtime TLS batch chunk context (`lila_runtime_control`), min-decisive atomics, and range cleanup in `Runtime/C/lila_runtime.{h,c}` with C intrinsic emission in `CIntrinsicEmitter.swift`.
- Preserved `comptime` parity via inline synchronous execution.
- Fixed compiler issues surfaced during implementation:
  - **Pure local-safe provenance:** `EffectsAndAssignability.swift` ignores external read-only roots for generic/take local composites, allowing Pure pipelines over read-only parameters.
  - **Owned-transfer trap cleanup:** `ExpressionLowering.swift`/`FunctionLowerer.swift` disarm partial caller owned-transfer drop guards before calls, fixing VM double-drop when a callee traps.
  - **Preloaded stdlib method generic scoping:** `LilaStdlibFrontendCache.swift` scopes method generic type params during header readiness checks, fixing stale-cache `undefined type 'R'` errors in specialized stdlib bodies.
  - **Generic method specialization cache isolation:** removed stamping specialized generic methods into shared owner declarations and added a journaled additive `genericMethodLoweredByOwner` delta field (`LilaCheckStateJournal.swift`, `LilaCompilationCache.swift`, cache DTOs, schema version 24). This prevents unrelated user-callback methods from leaking through bundled owner declarations into later compilations (`undefined function 'evenTen'`/`'add'` cache pollution). `LilaVMComptimeEvaluator.ensureVM` also avoids lowering stale duplicate cached monomorphized owner declarations over injected statements.
  - **Borrow-lock lifetime for moved local composites:** `ActiveBorrowLock.keepOnMove` preserves lexical locks of moved `!Copyable` local composites until block exit while keeping release-on-move for consumed invocation handles.
  - **View-map callback name collision:** `fold` was refactored to forward `step`/`combine` to `executeFoldPlan`, avoiding lowered call-target collisions when the user's callback function is named `step`.

### Tests

Added `Tests/LilaParallelBatchTests.swift` (7 tests) covering:

- Core pipelines, sources, stage transforms, terminals, `fold` semantics, reused Copyable plans, `ChunkedArray`, and VM/C stdout parity.
- Pure contexts, `comptime` execution, nested pipelines, synchronized object usage, and Fresh slice Pure-Read conditions.
- Lazy `fromDrain` plan drop, temporary pipeline cleanup, `takeN(0)`, exact-once deinit, and no double-drop.
- Lowest-index trap priority, min-decisive short-circuit, map early-stop, and trap cleanup.
- Compile-time validation rejections (ambient-deinit, isolated objects, non-Frozen/mut captures, Pure violations, escaping plans, sync pointers, default parameter labels) and runtime validation traps.
- Additional source maps (`fromSliceMap`/`fromDrainMap` by-value and `view` callbacks, bare isolated inputs), named drain-plan borrow-lock rejection, non-Copyable `ChunkedArray` cleanup/flattening with VM/C drop-count parity, and C runtime trap parity.

### Documentation

Updated:

- `docs/LANGUAGE_REFERENCE.md`: module list, TOC, Layer 3 section, resolved rejected-boundary lists, MoveSlice notes, and removed `std.parallel.batch` from “not yet implemented”.
- `docs/language/PARALLEL.md`: Layer 3 overview/API/semantics section with examples and cross-links; updated sibling note.
- `docs/language/PARALLEL_PIPE.md`: replaced planned-future sibling note with cross-reference.
- `docs/language/MOVE_SLICES.md`: replaced “does not exist” note with batch usage of `MoveSlice<T>`.
- `docs/language/STANDARD_LIBRARY.md`: added `std.parallel.batch` API summary.
- `Prompts/parallel_batch_pipeline_2027-01-02.md`: appended resolved implementation clarifications.

### Verification

- `swift build --build-tests`: **PASS** (0 warnings).
- Full `swift test` debug (`-Onone`): **PASS** (1222 tests, 0 failures).

### Findings & Notes

- Cache schema bumped from `v23` to `v24` for the additive generic-method delta.
- `collectChunks` segment boundaries remain host-dependent under auto `parts`/`batchSize` as documented; element order and flattened contents are deterministic.
- Resolved compiler bugs discovered during this feature are documented in this report and summarized in `docs/CODE_HEALTH.md`; the two follow-up debts (centralized invocation-type detection and authoritative generic-method synchronization) were also resolved in the follow-up cleanup, leaving no open batch-related entries in `docs/CODE_HEALTH.md`.
