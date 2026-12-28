# Performance Debts + Comptime Selector Report (2026-12-28)

Prompt archive: `Prompts/performance_debts_and_comptime_selectors_2026-12-28.md`.

Follow-up to `Reports/performance_plan_followup_2026-12-28.md`.

## 1. Debt fixes

### Runtime object temp-cache lifecycle (`Sources/LilaCompiler/LilaCBackend.swift`)

- Added `LilaRuntimeObjectCacheMaintenance` (lock-protected coordinator) and a
  versioned temp directory `lila-runtime-objects/v1`.
- On first use per process, removes stale numeric version directories and keeps
  at most the 64 newest regular files in the active version directory. Cleanup
  is best-effort and never fails a compilation.

### Eviction test isolation (`Sources/LilaCompiler/LilaCompilationCache.swift`, `Tests/LilaCompilationCacheTests.swift`)

- Added a lock-protected `LilaSharedCacheBox` behind `LilaCompilationCache.shared`
  plus internal `withSharedCacheForTesting(_:_:)` to install a test-local cache
  instance for the duration of a test.
- Moved `testLRUEvictionKeepsCacheBoundedAndCompilationCorrect` back into
  `LilaCompilationCacheTests`; it now uses a fresh `LilaCompilationCache()`
  wrapped in `withSharedCacheForTesting`, so shrinking capacity no longer evicts
  the shared process-wide stdlib specialization entries and correctness does not
  depend on XCTest discovery order.

### Benchmark after debt fixes

- Full debug `swift test`: **338.98 s**, 1,086 tests, 0 failures (previous
  339.22 s; performance-neutral, as expected for cleanup/ordering changes).

## 2. `ComptimeElaborator.evaluateSelectorExpr` investigation

### Initial profiling

`LILA_PROFILE=1` on
`LilaParallelPipeTests.testAutoMicroBatchingExplicitBatchingZstAndRebatchFlush`
(25.19 s) showed:

- `typeCheck`: 18.26 s
- `bytecodeCompile`: 29 calls / 5.55 s
- `comptimePass`: 1.82 s
- `chunkPlan`: 2.08 s, `irLower`: 0.26 s

The 29 bytecode compiles came from selector evaluations falling back to the
isolated VM path. Stdlib `comptime if` selectors are overwhelmingly pure
`reflect.*` queries such as `reflect.isCopyable(T)`, `reflect.kind(T) ==
"primitive"`, `reflect.name(T) != "String"`, and
`reflect.pointerAccess(In) == ReflectPointerAccess.Single`. The existing fast
path only handled `reflect.name`, `reflect.typeOf`, booleans/strings, `not`, and
equality.

### Prototype implemented (`Sources/LilaCompiler/LilaTypeChecker/ComptimeElaborator.swift`)

Extended `tryFastEvalPureSelector` with env-aware pure reflect type queries:

- `kind` (newtype/struct/closure/functionItem/object/union/function/pointer/
  invocation/threadHandle/pendingHandle/void/tuple/primitive)
- `isTuple`, `tupleArity`, `isStruct`, `isUnboxedCallable`, `isObject`,
  `isSynchronized`, `isIsolated`, `isEscapable`, `isLocal`, `isCopyable`,
  `hasDeinit`, `isNoDeinit`, `isFrozen`, `isUnion`, `isNewtype`, `isFunction`,
  `isPointer`, `isInvocation`, `isThreadHandle`, `isVoid`, `pointee`,
  `isPointerMutable`
- Fast equality for `reflect.pointerAccess(T) == ReflectPointerAccess.<Variant>`
  computed from pointer kind without constructing a layout/union value.
- All non-pure/unknown queries and non-empty arguments still fall back to the
  existing isolated VM evaluator, preserving diagnostics and semantics.

### Measured impact

| Measurement | Before | After |
|---|---:|---:|
| Full debug suite | 338.98 s | **292.84 s** |
| Single auto-micro-batching test | 25.19 s | 11.27 s |
| Its `typeCheck` phase | 18.26 s | 4.46 s |
| Its `bytecodeCompile` calls | 29 / 5.55 s | 2 / 0.49 s |

Full suite delta: **−46.14 s (−13.6%)**, 1,086 tests, 0 failures.

Suite hotspots reduced: `LilaParallelPipeTests` 71.45 s → 47.44 s,
`LilaComptimeControlFlowTests` 14.80 s → 10.96 s.

### Follow-up note

The semantic duplication between the new fast reflect query helpers and
`ComptimeVMHost.evaluateReflect` is logged in `docs/CODE_HEALTH.md` so future
reflect methods stay in sync.

## Verification

- `swift build --build-tests`: succeeds with 0 warnings.
- Full debug `swift test`: 1,086 tests, 0 failures.
