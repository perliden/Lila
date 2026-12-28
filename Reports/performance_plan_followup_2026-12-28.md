# Performance Plan Follow-Up Report (2026-12-28)

Prompt archive: `Prompts/performance_plan_followup_2026-12-28.md`.

## 1. Specialization precompilation feasibility investigation

Added opt-in per-key cache diagnostics (`LILA_CACHE_KEY_STATS=1`,
`LILA_CACHE_KEY_STATS_PATH`) and ran the full debug suite with stats enabled
(1,086 tests, 0 failures, 410.00 s baseline).

### Key usage summary

| Tier | Unique keys | Used once | Reused | Lookups | Hits | Misses | Extra misses beyond first |
|---|---:|---:|---:|---:|---:|---:|---:|
| Stdlib decl | 971 | 331 | 640 | 79,561 | 78,252 | 1,309 | 338 |
| Type specialization | 1,692 | 1,216 | 476 | 10,889 | 8,776 | 2,113 | 421 |
| Function specialization | 1,308 | 1,070 | 238 | 3,359 | 1,889 | 1,470 | 162 |
| Total | 3,971 | 2,617 | 1,354 | 93,809 | 88,917 | 4,892 | 921 |

Conclusion: a precompiled "used at least twice" prelude would not help the
serial test process because those entries already hit the shared in-memory
cache after their first use; moving their first computation before the tests
leaves total work unchanged and precompiling single-use entries adds work.
It could only help parallel worker processes with separate caches. The 921
extra misses came from a destructive shared-cache capacity test and were
eliminated by isolating it.

## 2. Compiler changes

### Stdlib comptime memo keying (`LilaComptimeCache.swift`)

- `declarationKey` for stdlib-isolated declarations now keys on canonical
  declaration name + configuration identity (stdlib snapshot, build key,
  strictness) + invocation params/caller effects, instead of hashing the full
  AST with `Mirror`/SHA-256 on every compile. Key version bumped to `v2`.
- `selectorKey` uses `LilaType.mangledName` for expression/preseeded types
  instead of reflection hashing; selector key version bumped to `v2`.

### Cached C runtime object (`LilaCBackend.swift`)

- `compileToBinary` compiles `lila_runtime.c` once to an object file keyed by
  runtime source + header content, compiler command, platform, and C flags,
  published atomically under the system temporary directory, then links each
  generated program against that object. Removes the per-build recompilation
  of the ~4k-line runtime from C backend tests and `lila build`.

### Shared-cache eviction test isolation (`Tests/LilaCompilationCacheTests.swift`)

- Moved `testLRUEvictionKeepsCacheBoundedAndCompilationCorrect` into
  `ZLilaCacheEvictionIsolationTests`, which XCTest runs after other classes on
  Linux. Previously `setMaxEntries(1)` evicted all shared stdlib declaration,
  type, and function entries mid-suite, forcing 921 recompilations in later
  tests.

### Reverted experiment

- Lazy `ComptimeVMHost.reflectMetadata` construction (`exportReflectMetadata`
  only on first reflect intrinsic) produced no measurable suite improvement
  and was reverted to avoid hot-path locking complexity.

## 3. Benchmark results

All runs: full debug (`-Onone`) `swift test --skip-build`, 1,086 tests,
0 failures each.

| Change | Wall | Delta vs previous | Delta vs baseline |
|---|---:|---:|---:|
| Baseline | 410.00 s | — | — |
| 1. Comptime cache keying | 374.05 s | −35.95 s | −35.95 s (−8.8%) |
| 2. Cached runtime object | 363.79 s | −10.26 s | −46.21 s (−11.3%) |
| 3. Lazy reflect metadata (reverted) | 364.75 s | +0.96 s | −65.25 s* |
| 4. Eviction test isolation | 339.22 s | −24.57 s | −70.78 s (−17.3%) |

\* Run with `LILA_PROFILE=1`; revert returned to change 2 source state. Change 1
was also run with profiling enabled; its phase profile showed `typeCheck`
91.9 s, `comptimePass` 43.0 s, `bytecodeCompile` 38.2 s, `irLower` 25.7 s,
`loweredIdentity` 17.0 s, and `chunkPlan` 9.4 s across the suite. Remaining
large target: `ComptimeElaborator.evaluateSelectorExpr` still lowers and
bytecode-compiles all declarations per selector evaluation (29 bytecode
compiles in `testAutoMicroBatchingExplicitBatchingZstAndRebatchFlush` alone);
the known DO NOT IMPLEMENT note for naive reachability pruning still stands,
so a safe per-compilation reusable lowerer/bytecode environment is the next
high-value item.

## Verification

- `swift build --build-tests`: succeeds with 0 warnings.
- Full debug test suite: 1,086 tests, 0 failures.
