# Incremental Compilation Cache (2026-12-25)

Implements the in-process compilation cache described in `Prompts/incremental_compilation_cache_2026-12-25.md`.

## Summary of Changes

### Cache substrate (`LilaCompilationCache.swift`)
- Added content-addressed stdlib snapshot identity (FNV-1a 64-bit over sorted file paths and contents) in `LilaModuleLoader.cachedStdlibSnapshot`; `ResolvedProgram` carries `stdlibSnapshotID`.
- Added process-wide `LilaCompilationCache` with injectable enable/disable (`LILA_DISABLE_CACHE=1` or `setEnabled`), reset, and hit/miss statistics. Cache entries are immutable value snapshots guarded by a lock; compilation work runs outside the lock.
- Added `LilaCheckStateSnapshot` / `LilaCachedCheckDelta`: replayable additive snapshots of the checker state mutated by a cacheable unit, including root-scope changes, monomorphization maps, emitted mono declarations, template-strictness deltas, diagnostics, and dependency bundling for pre-existing monomorphized prerequisites.
- `LilaCachedCheckDelta` records `requiredInstantiationNames` for instantiations still in progress when a unit was built, rejecting unsafe hits instead of restoring incomplete state.

### Deterministic synthetic names
- Replaced order-dependent `freshCanonicalName` / `closureCounter` naming in `LilaTypeChecker` with `CheckContext.freshSyntheticName(for:)`, scoped by callable/declaration key with a local counter and stable hash. Cached lowered bodies are now hygienic across compilations.

### Tier 1 — stdlib front-end snapshot (`LilaStdlibFrontendCache.swift`)
- Builds a header-only snapshot of all stdlib declarations once per content-addressed snapshot by running the module resolver and header-resolution phase (`stopAfterSignatures`), then replays only declaration headers/where-scope metadata (concrete header-time monomorphizations are deliberately not replayed; reachable declarations re-ensure their signature types).
- Per-compile raw declaration collection skips preloaded stdlib headers (`ProgramCheckState.preloadedStdlibHeaders`), while user headers still resolve against the seeded root scope.

### Tier 2 — concrete stdlib declaration cache
- `lowerTopLevelStatements` checks top-level stdlib declarations via `checkTopLevelStdlibDeclCached`: cache key includes stdlib snapshot, build config (build mode + host platform + schema version), entry/callable strictness, and canonical declaration name.
- Stores the lowered declaration plus its checker-state delta (emitted monomorphizations, env updates, template-strictness deltas, diagnostics) and replays it on hit.
- Before cached lookup, reachable stdlib signature types are ensured ready so concrete generic types used by non-generic stdlib declarations still get their layouts emitted.

### Tier 3 — closed-world stdlib specialization cache
- Added lazy caching in `monomorphizeStruct`, `monomorphizeUnion`, `monomorphizeObject`, and `instantiateMonomorphizedFunctionIfNeeded`.
- Restricted to closed-world stdlib specializations: base declaration and all nominal types/function constants in type/comptime arguments must belong to the stdlib snapshot; user-defined generic declarations are not cached.
- Function keys include mono name, full invocation descriptor encoding (annotations/effects/local access), caller effect context via mono name, build config, and strictness.
- Cached deltas include monomorphized definitions, specialized invocation metadata, comptime function bodies, emitted declarations, template-strictness aggregate deltas, and diagnostics. Call-site span maps are never cached.
- Dependency bundling makes entries self-contained when prerequisites were materialized earlier by unrelated code; dependencies still in progress are recorded as requirements and force a miss/rebuild.

### Diagnostics, strictness, and build config
- Added `LilaStrictnessTracker.appendCachedDiagnostics` and additive cached template-strictness aggregate deltas.
- Added `LilaCompilationCache.Stats` and `LilaBuildConfig`-style keying (`LilaCacheConfig.buildKey`).
- Updated `LilaDiagnosticFormatting` (`stripFreshSuffix` and `canonicalMessage`) to strip/rewrite the new scoped synthetic-name suffix (`name#<hex>_<index>`) so diagnostics never leak hash suffixes and still render friendly names like `iterator`.

### Benchmark harness
- Added executable target `LilaBench` (`Sources/LilaBench/LilaBench.swift`) and `Scripts/bench.sh`.
- `LilaBench` supports `examples` (all valid `Examples/*.lila` plus the multi-file example group) and `hot-generics` (`Array<Int>`, `sort`, `String`, `Channel<Int>`, `Pipe<Int>`) corpora, phases `parse|resolve|check|ir|bytecode|c`, `--cache off|on`, warmup/iterations, `--digest` cold/warm correctness checks, and `--json`.

### Tests
- Added `Tests/LilaCompilationCacheTests.swift`: repeated generic program hits cache and matches uncached output; warm IR/bytecode/C output is byte-identical to cold/uncached; user-defined generic specializations are not cached; build mode is part of the cache key; disable switch bypasses the cache.

## Verification

- `swift build --build-tests`: 0 warnings.
- Full `swift test` in debug mode (with new cache tests): **947 tests, 0 failures** in 532.36s (8m52.8s real). Pre-cache baseline on the same environment was 15m11.1s for 941 tests (~41% less wall time, ~1.7x throughput).
- Example corpus benchmark (`--phase check --cache off` vs `--cache on`, 18 runnable units, 1 warmup + 1 iteration, debug build):
  - cache off: 6772.91 ms total, mean 376.27 ms, p50 211.70 ms, p95 970.46 ms
  - cache on: 4411.14 ms total, mean 245.06 ms, p50 213.35 ms, p95 498.69 ms (~35% faster; 57 header hits / 1 miss, 308 decl hits / 71 misses, 45 type hits / 53 misses, 187 function hits / 32 misses)
  - Off and on produced identical unit digests and the same 6 warnings. Five outdated/failing example files were skipped by the benchmark preflight in both modes (pre-existing failures): `Examples/comptime_and_reflection.lila`, `Examples/isolation.lila`, `Examples/step7_unions.lila`, `Examples/synchronized_objects.lila`, and the `Examples/multi_file_modules` group.
- Hot-generics corpus (`Array<Int>`, `Array<Int> sort`, `String`, `Channel<Int>`, `Pipe<Int>`; `--phase check`, 2 iterations):
  - cache off: 15446.69 ms total, mean 1544.67 ms, p50 342.70 ms, p95 6364.28 ms
  - cache on: 3658.53 ms total, mean 365.85 ms, p50 112.13 ms, p95 1224.59 ms (~4.2x faster; 19 header hits / 1 miss, 950 decl hits / 266 misses, 63 type hits / 67 misses, 32 function hits / 27 misses)
  - Identical digests and warning counts between modes.
- Full test-suite timing: baseline (pre-cache) 15m11s (941 tests) vs cached 8m52.8s (947 tests, 0 failures).
- Hot-generics corpus (`--phase check`, 2 iterations): 15.45s (off) → 3.66s (on), ~4.2x faster with identical digests.

See `docs/CODE_HEALTH.md` (§2026-12-25) for the deferred IR-chunk and stdlib-module-resolution cache debts logged during implementation.

## Further Improvement Suggestions

- Cache IR lowering / bytecode via a relocatable `PortableIRChunk` and linker (current Tier 2/3 entries cache checked, comptime-pruned surface AST declarations and checker state; IR lowering/bytecode and module ABI finalization still run per compile). This was the planned Portable IR chunk work and remains the largest compile-time step still uncached.
- Add a frozen stdlib module-resolution snapshot (Pass 1 + Pass 2 module/open tower and pruned declaration list) keyed by the same content snapshot; currently module tree construction and resolution still re-run each compile even when headers/bodies hit.
- Persist the cache to a content-addressed disk store (atomic writes, LRU, schema-versioned entries) for cross-process CLI/test reuse; entry shapes are value types and ready to serialize.
- Extend Tier 3 to user-defined declarations with structural definition fingerprints (fields/deinit/effects) rather than the current closed-world stdlib gate.
- Add cache observability (stats dump env var/CLI flag) and an LRU/cap for long-lived processes.
