# Performance Debts + Comptime Selector Investigation (2026-12-28)

## Request

> Ok, fix those two debts added. Measure test suite time after that. Then
> investigate if the ComptimeElaborator.evaluateSelectorExpr thing would reduce
> test time.

## Debt fixes

1. Runtime object temp cache now uses versioned directories (`lila-runtime-objects/v1`),
   removes stale numeric version directories, and prunes retained objects to the
   64 newest per version.
2. `LilaCompilationCache.shared` can be swapped for a test-local cache instance
   via `withSharedCacheForTesting`; the LRU eviction test is back in
   `LilaCompilationCacheTests` and no longer depends on XCTest class ordering.

## Selector investigation

Profiling `testAutoMicroBatchingExplicitBatchingZstAndRebatchFlush` before the
change showed `typeCheck` 18.26 s and 29 `bytecodeCompile` calls costing 5.55 s,
even though its `comptime if` selectors are pure `reflect.*` predicates. The
fast selector evaluator was extended to cover pure type-shape/capability reflect
queries (`kind`, `isCopyable`, `isFrozen`, `isEscapable`, `isLocal`, `kind`-based
predicates, pointer/tuple/union/object/newtype queries, `pointee`,
`isPointerMutable`) and `pointerAccess` equality against union variants.

## Results

| Measurement | Before | After |
|---|---:|---:|
| Full suite after debt fixes | 338.98 s | — |
| Full suite after selector fast paths | — | **292.84 s** |
| Auto-micro-batching single test | 25.19 s | 11.27 s |
| Auto-micro-batching `typeCheck` | 18.26 s | 4.46 s |
| Auto-micro-batching `bytecodeCompile` calls | 29 (5.55 s) | 2 (0.49 s) |

Net selector change: **−46.14 s (−13.6%)** on the full debug suite (1,086 tests,
0 failures). The debt fixes were performance-neutral (339.22 s → 338.98 s).
