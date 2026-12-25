# Implementation Report: `std.parallel` Core + Layers 1 & 2 (Fork-Join & Scoped Slice Partitioning)

- **Date:** 2026-12-25
- **Specification:** [Prompts/PARALLEL_FORK_JOIN_AND_SLICE_PARTITIONING.md](../Prompts/PARALLEL_FORK_JOIN_AND_SLICE_PARTITIONING.md)
- **Status:** Implemented across compiler, IR, `LilaVM`, C11 backend/runtime, standard library, tests, and living documentation.

## 1. Summary

Implemented strictly non-ambient (`@sideEffects(Contained)`) structured parallelism in `std.parallel` end-to-end across both execution backends (`LilaVM` and C11 via `LilaCBackend` + `Runtime/C/lila_runtime.{h,c}`):

- **Core:** `Pending<R>`, `offload(take comptime task)`, `collect(take pending)`, fixed core-sized worker pool with bounded-queue inline fallback, claim-own-task waiting, deterministic trap capture, uncollected `Pending<R>.deinit` cancellation/cleanup, and synchronous `comptime` fallback.
- **Layer 1 (Multi-Task Fork-Join):** `join2`–`join4` (heterogeneous tuples, submitting `k - 1` tasks and running the last inline under trap capture, left-to-right trap priority and reverse-order cleanup) and `collectAll(take pending)` (FIFO $O(1)$-per-element non-copyable move-drain over `Array<single const ptr Pending<R>>`).
- **Layer 2 (Scoped Slice Partitioning):** Balanced partitioning into disjoint, non-empty chunks with zero input copying:
  - Explicit `parts >= 1`: `mapChunks`, `mapChunksWith`, `forEachChunkMut`, `forEachChunkMutWith`, `foldChunks`, `foldChunksWith`.
  - Auto-sized `parts := 0`: `map`, `mapWith`, `forEachMut`, `forEachMutWith`.
  - Shared read-only context via `Ctx: Frozen`, non-capturing callback enforcement, unconditional join-on-trap invariant, and deterministic lowest-index trap propagation.

## 2. Key Compiler, Runtime & Stdlib Changes

- **AST, IR, Reflection & Cache DTOs:**
  - Added `LilaType.pendingHandle`, `IRType.pendingHandle`, `IRDestructorABI.pendingHandle`, `IRBuiltinLayoutKind.pendingHandle`, `reflect.isPending(T) -> Bool`, and 17 `IRParallelIntrinsic` cases.
  - Added `LilaStdlibNames.{parallelModule, parallelPrefix, pendingType, parallelOffload, parallelJoin2, parallelJoin3, parallelJoin4, parallelInvocationTakeComptimeFunctions, parallelLayer2CallbackFunctions, isDirectStdParallelSymbol, isDirectStdParallelLayer2Callback}`.
  - Bumped `LilaCacheDTOFormat.version` from 2 to 3.
- **Type Checker & Safety Validation:**
  - Added `Sources/LilaCompiler/LilaTypeChecker/ParallelChecking.swift` for all `__parallel*` intrinsics.
  - Relaxed `satisfiesPureDeinitInner` for `.pendingHandle` and non-ambient `.invocation`; checked pure-`deinit` captures in `checkInvocationExpr`.
  - Generalized the hidden-local-access check for `take comptime` invocations to `std.parallel.{offload,join2,join3,join4}`.
  - Added `PointerTypePosition.functionTypeParam` so local composite/borrow types (`local Slice<In>`, `view In`, `mut T`, `mut MutSlice<T>`) are valid inside first-class function-type parameters.
  - Enforced `PureReadConditionValidator.forbidTake` on implicit/rvalue arguments passed to `take` parameters (`PointerConversionAndCalls.swift`, `GenericMonomorphization.swift`).
  - Added `CheckedVarBinding.isCapturingClosure` and rejected both inline and bound capturing closures passed to `std.parallel` Layer 2 callbacks (`CallChecking.swift`, `LoweringBuilders.swift`, `StatementChecking.swift`).
  - Added local primitive borrow auto-deref (`view`/`mut` of numeric types, `Bool`, `String`) in built-in operators and explicit numeric conversions (`ExpressionChecking.swift`, `ConstructorAndInferenceChecking.swift`, `ExpressionLowering.swift`).
- **`LilaVM` Runtime & Comptime:**
  - Added `Sources/LilaCompiler/LilaVM/VMParallel.swift` (`VMParallelTaskBox`, `VMParallelPool`, scoped slice runner, and comptime sync execution).
  - Isolated drop execution via fresh `LilaVM` instances (`dropValuesIsolatedAsync` / `dropValuesIsolatedComptime`) so dropping produced values inside `executeParallelPendingDropSuspension` / `executeParallelScopedSuspension` never re-enters active caller frames or swallows `__parallelRethrow` traps.
  - Enabled `comptime` execution for local/single/multiple pointers and invocations in `VMExecutionLoop.swift` (still rejecting `sync`/`link` pointers at compile time).
  - Fixed `LilaVMComptimeEvaluator.swift:911` to pass `specializedInvocationParams: [:]` when lowering the comptime environment so monomorphized regular functions (`join2__mono`, `offload__mono`) retain their runtime invocation pointer parameters during `comptime` calls.
- **C11 Backend & Runtime:**
  - Implemented `LilaParallelPool`, `LilaParallelTask`, `lila_parallel_*`, and `lila_parallel_scoped_run` in `Runtime/C/lila_runtime.{h,c}`.
  - Wired `IRType.pendingHandle` and all 17 `IRParallelIntrinsic` emitters in `Sources/LilaCompiler/LilaCBackend/` (`CManglingAndTypes.swift`, `CTypeAndHelperEmitter.swift`, `CFunctionEmitter.swift`, `CIntrinsicEmitter.swift`).
- **Standard Library:**
  - Added `LilaStandardLibrary/std/parallel/parallel.lila` with recursive `comptime` non-ambient sendability validation (`allowBareIsolated` for Layer 2 slice inputs only, `sealedIsolated` for `single`-wrapped `isolated object`s), `Pending<R>`, Core, Layer 1, and Layer 2 APIs.
  - Renamed `foldChunks`/`foldChunksWith`'s initial accumulator parameter from `init` (reserved keyword) to `initial` (matching `std.collections.fold`).

## 3. Verification

- `swift build --build-tests`: succeeded with **0 errors, 0 warnings**.
- `Tests/LilaParallelTests.swift`: **17/17 passed** (Core, Layer 1, Layer 2, balanced partitioning, non-associative `Float64` bit-identical runtime/comptime `foldChunks`, `single mut ptr` `Acc`, `Array<IsolatedObj>`, nested parallelism, `synchronized object`, deterministic trap priority, `parts` validation traps, and compile-time rejections).
- `Tests/LilaCBackendTests.swift` (`LilaCBackendTests.*testParallel`): **9/9 passed** (5 new Core/Layer 1/Layer 2 differential tests + 4 existing `std.parallel.pipe` differential tests).
- Targeted regression suites:
  - `LilaLocalityPolymorphismTests`: 9/9 passed.
  - `LilaPointerTests`: 58/58 passed.
  - `LilaPureReadConditionsAndStateEffectsTests`: 15/15 passed.
  - `LilaComptimeTests`: 9/9 passed.
  - `LilaComptimeControlFlowTests`: 18/18 passed.
  - `LilaParallelPipeTests`: passed 100%.
- Full `swift test --skip-build` (`-Onone` debug mode): **996/996 passed, 0 failures (0 unexpected) in 650.766s**.

## 4. Living Documentation Updated

- Created `docs/language/PARALLEL.md`.
- Updated `docs/LANGUAGE_REFERENCE.md` (§1, §9, §12, §14).
- Updated `docs/language/STANDARD_LIBRARY.md`.
- Updated `docs/language/PARALLEL_PIPE.md`.
