# Implementation Report: Unboxed Struct Closures & `Callable` Typespecs (v1)

**Date:** 2026-12-27
**Prompt:** [`Prompts/unboxed_struct_closures_and_callable_typespecs.md`](../Prompts/unboxed_struct_closures_and_callable_typespecs.md)

---

## Summary

Implemented the v1 Unboxed Struct Closures & Built-In `Callable` Typespecs specification across the parser, AST, type checker, typespec checker, reflection metadata, IR lowerer, cache schemas, `LilaVM`, C backend, standard library, test suite, and living language documentation.

- Zero-allocation anonymous closure structs (`__LilaClosure_N`) and zero-sized named function items (`__LilaFnItem_<name>`) desugar prior to monomorphization and `LilaIR`, reusing existing drop flags, `Frozen`, `local`, `NoDeinit`, `comptime`, `LilaVM`, and C codegen machinery.
- Closed the erased-closure concurrency loophole by removing plain erased function types `(P...) -> R` from `Frozen` and updating `std/internal/transfer.lila` and `std/parallel/parallel.lila` to unconditionally reject `reflect.isFunction(t)` while structurally validating `reflect.isUnboxedCallable(t)`.
- Migrated `std.parallel` Layer 2 and `std.parallel.pipe` to `Callable` bounds, removing the `*With` combinators and their four `*With` intrinsics in favor of inline captures. (`std.parallel.batch` was deferred as the module does not yet exist.)

---

## Changes Made

### Parser & AST
- `Sources/LilaCompiler/LilaParser/LexiconAndPrimitives.swift`, `TypespecAndGenericParsers.swift`, `ExpressionParsers.swift`: Parsed `[@sideEffects(...) | @forbidSideEffects(...)] Callable(P1, ...) -> R` in generic bounds (including after `&` in intersections), typespec alias bodies, and associated type constraints; rejected `Callable` in `implements` and `|` unions; supported `take`/`view`/`mut` parameter prefixes and rejected labels/defaults inside `Callable(...)`.
- `Sources/LilaCompiler/LilaAST/ASTDeclarations.swift`, `ASTTypesAndEffects.swift`, `ASTVisitorAndRewriter.swift`, `LoweredAST.swift`, `LoweredASTBuilder.swift`: Added `Callable` AST/type representation and `callableStructTargets` extraction; widened `formatEffectPrefix` to internal.

### Typespec Checker & Type Checker / Frontend Desugaring
- `Sources/LilaCompiler/LilaTypespecChecker/TypespecCapabilities.swift`, `ConformanceVerification.swift`, `TypeSubstitution.swift`: Added `struct CallableCapability` and `TypeCapabilities.callable`, implemented `Callable` conformance (contravariant params, covariant return, `Callable(take P)` `Copyable` normalization, backward-compatible bare `single ptr`, intersection effect combination `reqA ∩ reqB`, and conflicting-intersection rejection).
- `Sources/LilaCompiler/LilaTypeChecker/ClosuresAndWhere.swift`, `TypeResolution.swift`, `CallChecking.swift`, `ConstructorAndInferenceChecking.swift`, `ExpressionChecking.swift`, `MemberAndOperatorChecking.swift`, `EffectsAndAssignability.swift`, `ScopeResolution.swift`, `TypeEnv.swift`, `TypeDeclChecking.swift`, `PolicyValidators.swift`, `PatternMatchingAndUnions.swift`, `ComptimeElaborator.swift`, `LoweringBuilders.swift`:
  - Synthesized anonymous `__LilaClosure_N` structs and zero-sized `__LilaFnItem_*` items prior to monomorphization and `LilaIR`.
  - Implemented generalized `[take x]` capture validation, banned `mut` / `!Escapable` `[take]` / `sync` / non-`link` `isolated` captures, enforced read-only captured fields (including rejecting mutation through captured `single mut ptr` inside unboxed closure bodies), and derived `Escapable`, `Copyable`, `NoDeinit`, `Frozen`, `local`, and `effectiveDeinitEffects` structurally.
  - Implemented minimal `SideEffectSet` inference for unannotated unboxed closures under a default `@forbidSideEffects(Globals)` ceiling (with self-recursive named local closure fixed-point handling), explicit `@sideEffects(Globals*)` opt-in on annotated unboxed closures, and `@strictness` exemptions (`[missingSideEffects]` / `[broadSideEffects]`).
  - Kept erased-context lowering (`let f: (Int) -> Int := ...`, `Array<(Int) -> Int>`, `withSlice`, statement-level `where` attached to erased calls), zero-cost coercion of function items / 0-capture unboxed variables to erased `(P...) -> R`, rejection of silent boxing of bound capturing unboxed variables, and `[f1, f2]` array-literal unification.
  - Removed plain `.function` from `Frozen`, enforced `R: Escapable` on `Callable`, rejected concrete `Callable(take Copyable)` at declaration time, marked unboxed callables non-`Equatable` and unprintable, and kept `__call` strictly compiler-internal.
  - Restored `isUnboxed: false` for statement-level `where` `.closureDecl` so `Globals*` remains rejected on statement-level `where` closures.
  - Resolved synthesized unboxed callable structs in `CommittedScopeLookup.resolveNamedType` and `RawDeclLookup.resolveCommittedScopeSymbol`.
  - Updated `ParallelChecking.swift` and `PipeChecking.swift` to validate `Callable` bounds on abstract generic `F`.
- `Sources/LilaCompiler/LilaPointerChecker/PointerConversionAndCalls.swift`, `PointerTransfersAndLifetimes.swift`, `PointerTypeValidation.swift`: Applied `tryCoerceUnboxedCallableToErased` during call-argument evaluation and updated pointer validation rules.
- `Sources/LilaCompiler/LilaModuleSystem/ModuleReachabilityAndSort.swift`, `ModuleTypeResolution.swift`: Propagated synthesized callable struct resolution across module boundaries.

### Reflection, IR, Cache Schemas, VM & C Backend
- `Sources/LilaCompiler/LilaReflectMetadata.swift`, `ReflectMetadata.swift`: Added `reflect.isUnboxedCallable(T)`, `"closure"` and `"functionItem"` kinds, `reflect.isStruct(T) == false` for unboxed callables, captured-field `reflect.fields(T)`, and `reflect.sideEffects` / `hasSideEffect` / `isPure` support on unboxed callable `ReflectType` handles.
- `Sources/LilaCompiler/LilaIR.swift`, `LilaIRLowerer.swift`, `LilaIRLowerer/ExpressionLowering.swift`, `LilaStdlibIntrinsics.swift`, `LilaIntrinsicMetadata.swift`, `LilaStructuralFingerprint.swift`, `PortableIRChunk.swift`: Lowered desugared callables as ordinary structs and direct static calls; removed the four stale `.parallelScoped*With` intrinsics.
- Cache schemas bumped to keep persisted formats strictly consistent:
  - `Sources/LilaCompiler/LilaCompilationCache.swift`: `schemaVersion = 8`
  - `Sources/LilaCompiler/LilaCacheDTOs/CoreAndIRPrimitivesDTOs.swift`: `LilaCacheDTOFormat.version = 5`
  - `Sources/LilaCompiler/LoweredProgramCacheIdentity.swift`: `lowered-v4`
  - Updated DTOs across `Sources/LilaCompiler/LilaCacheDTOs/`, `LilaCachePortableIRChunkDTO.swift`, and `LilaLoweredProgramCacheDTO.swift`.
- `Sources/LilaCompiler/LilaVM/VMIntrinsicsAndArithmetic.swift`, `VMParallel.swift`, `VMPipe.swift`, `LilaVMComptimeEvaluator.swift`: Removed `.parallelScoped*With` handling and added comptime `resolveCallableStructTargets`.
- `Sources/LilaCompiler/LilaCBackend/CIntrinsicEmitter.swift`, `CManglingAndTypes.swift`: Removed `*With` emitters, emitted direct static `__call`/function-item calls, and enqueued `st.callableTarget?.funcID` during reachability collection.

### Standard Library
- `LilaStandardLibrary/std/internal/transfer.lila`: Unconditionally rejected `reflect.isFunction(t)` and structurally validated `reflect.isUnboxedCallable(t)` (rejecting `GlobalsRead`/`GlobalsWrite` and recursively validating `reflect.fields(t)`).
- `LilaStandardLibrary/std/parallel/parallel.lila`: Updated both `validateParallelValueType` and `validateScopedParallelType` to unconditionally reject `reflect.isFunction(t)` and structurally validate `reflect.isUnboxedCallable(t)` (rejecting ambient effects and recursively checking captured fields); migrated `mapChunks`, `forEachChunkMut`, `foldChunks` (`FMap: Callable(local Slice<T>) -> Acc & Frozen`, `FCombine: Callable(take Acc, take Acc) -> Acc & Frozen`), `map`, and `forEachMut` to `Callable(...) -> ... & Frozen`; removed all five `*With` APIs.
- `LilaStandardLibrary/std/parallel/pipe/pipe.lila`: Migrated `stage`, `filterMap`, `flatMap` (`@sideEffects(Contained) Callable(take In) -> ... & Frozen`), `stageIO` (`@forbidSideEffects(Globals) Callable(take In) -> Out & Copyable`), and `forEach` (`<local? F: @forbidSideEffects(Globals) Callable(take T) -> Void>`); removed `stageWith` / `stageWithWorker`.

### Tests & Documentation
- Added `Tests/LilaUnboxedClosuresAndCallableTests.swift` (10 positive VM+C differential and negative exact-error conformance tests covering Spec §8).
- Migrated existing tests (`LilaClosureTests`, `LilaParallelPipeTests`, `LilaParallelTests`, `LilaCBackendTests`, `LilaCapabilityLatticeTests`, `LilaIsolationTests`, `LilaStep6Tests`, `LilaRuntimeTests`, `LilaUpwardsBorrowTests`, `TakeAndControlFlowTests`, `LilaPointerModelV2Tests`, `GenericsAndReflectionTests`, `LilaChannelsTests`).
- Archived prompt in `Prompts/unboxed_struct_closures_and_callable_typespecs.md`.
- Updated `docs/LANGUAGE_REFERENCE.md` (§3, §4, §5, §10, §11, §12, §14) and `docs/language/{CLOSURES,TYPESPECS_AND_GENERICS,PARALLEL,PARALLEL_PIPE,SIDE_EFFECTS,STANDARD_LIBRARY}.md`.

---

## Additional Bugs Discovered & Fixed

1. **Empty-source `LilaComptimeCache` hash collision (`Sources/LilaCompiler/LilaTypeChecker.swift:1129-1137`):** `cachedSourceHash` and `checkedProgramKey` were computed even when `LilaParsedFile.source == nil`, causing cross-test cache collisions (manifesting in `GenericsAndReflectionTests.testRUN_conditionallyLocalGenericsAndEquality`). Guarded with `cacheEnabled && allSourcesAvailable`.
2. **Interleaved generic monomorphization resetting synthetic closure counters (`Sources/LilaCompiler/LilaTypeChecker.swift:145, 211-212, 528, 551, 635`):** Replaced single `syntheticNameScopeKey`/`syntheticNameCounter` with `syntheticNameCounters: [String: Int]` so generic monomorphization inside `main()` cannot reset `main()`'s counter and collide `__LilaClosure` names.
3. **Missing `validateTypeParamBounds` on `struct`/`fn` and `Callable(take Copyable)` check (`Sources/LilaCompiler/LilaTypeChecker/ScopeResolution.swift:1781, 2097, 2745`):** Added missing `validateTypeParamBounds` calls on `struct` and `fn` declarations and rejected `take` on concretely `Copyable` parameter types inside `Callable(...)` at declaration time.
4. **Mutation through captured `single mut ptr` inside unboxed closures (`Sources/LilaCompiler/LilaTypeChecker/EffectsAndAssignability.swift:1081`):** Enforced read-only capture semantics via `ctx.isCheckingUnboxedClosureBody` so mutating through captured `single mut ptr` is rejected in v1.
5. **User-facing function signature formatting in diagnostics (`CallChecking.swift`, `ClosuresAndWhere.swift`, `ExpressionChecking.swift`, `MemberAndOperatorChecking.swift`):** Prevented internal `__LilaFnItem_*` / `__LilaClosure#...` names from leaking into print, equality, labeled-argument, and `f.__call` diagnostics.
6. **Comptime callable struct target resolution (`Sources/LilaCompiler/LilaVMComptimeEvaluator.swift:964`):** Added `lowerer.resolveCallableStructTargets(LoweredASTBuilder.extractCallableStructTargets(from: typeEnv))` so unboxed callables evaluate cleanly in `comptime`.
7. **C backend callable target reachability (`Sources/LilaCompiler/LilaCBackend/CManglingAndTypes.swift:748`):** Enqueued `st.callableTarget?.funcID` in `collectReachableFunctions` so the C backend emits direct static `__call`/function-item definitions.
8. **Stale unannotated stateful closure binding in `LilaClosureTests` (`Tests/LilaClosureTests.swift:629`):** Annotated `let f: single const ptr @sideEffects(Contained) () -> Int := ...` in `testEffectViolationsStandaloneRulesAndInvocationRejection` so the sub-test continues to verify `cannotAssignToImmutableVariable("f")` on an erased stateful owned closure instead of tripping the new unboxed read-only capture error.

---

## Verification Results

- **`swift build --build-tests` (debug, `-Onone`):** Exited `0` with **0 warnings** across all library, executable, and test targets.
- **Full `swift test` suite (debug, `-Onone`, 1,067 total tests, 0 failures):**
  - Batch 0 (`BorrowingAndExclusivityTests`..`LilaOptionalTests`, 498 tests): 497/498 passed on initial run, 1 migrated test (`LilaClosureTests.testEffectViolationsStandaloneRulesAndInvocationRejection`) fixed and `LilaClosureTests` re-verified **13/13 passed** (`0` failures).
  - `LilaParallelPipeTests`: **28/28 passed** (`0` failures, 257.623s).
  - Batch A (`LilaParallelTests`..`LilaRuntimeTests`): **284/284 passed** (`0` failures).
  - Batch B (`LilaSemanticsFixesTests`..`TakeAndControlFlowTests`): **257/257 passed** (`0` failures).
  - Total: `498 + 28 + 284 + 257 = 1,067` tests, **0 failures**.
  - *(Note: The original single `swift test --skip-build --parallel` invocation hit the 600s command timeout at `[519/1067]` due to `LilaParallelPipeTests` taking ~258s in debug mode, so verification was split into the 4 clean batches above.)*
