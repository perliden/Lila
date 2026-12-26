# Test-Suite / Compiler Build-Time Investigation (2026-12-25)

Prompt archive: `Prompts/test_suite_build_time_2026-12-25.md`.

## Measurements

### Compiler-source build time (not the bottleneck)

Measured on this 12-core Linux machine with `swift build --build-tests`:

| Build scenario | Wall | CPU |
|---|---:|---:|
| No-op incremental build | 1.48 s | 1.91 s |
| Rebuild all `Sources` (compiler, CLI, Bench + tests module emissions) | 20.78 s | 105.84 s |
| Rebuild test target after touching all test files | 2.49 s | 19.39 s |
| Final incremental build after this work | 0.48 s | — |

Compiler-source build time is only a few percent of a full test run, so
reducing Swift build time cannot materially shorten the test suite. The test
suite's time is dominated by executing the compiler on test programs.

### Full test suite (1005 tests, debug `-Onone`, serial)

| Configuration | Internal XCTest time | Wall | Result |
|---|---:|---:|---|
| Baseline, default persistent disk cache (warm) | 641.848 s | 10m43.8s | 1 failure (`testLRUEvictionKeepsCacheBoundedAndCompilationCorrect` hit a warm disk entry) |
| Baseline, in-memory cache only (test isolation) | 654.354 s | 10m55.0s | 1005 passed |
| Final, in-memory cache + compiler optimizations | **338.652 s** | **5m39.3s** | **1005 passed, 0 failures** |

Net: **−315.7 s (−48.2%)** versus the isolated baseline, or **−303.2 s
(−47.2%)** versus the original disk-cache baseline, with all tests passing.

Baseline failures also exposed a test-hygiene issue: tests read the developer's
persistent cache under `~/.cache/lila`, so cached entries could bypass test
expectations or mask compiler regressions. All tests now default to the
in-memory cache via `LilaTestCase`; tests that specifically exercise disk cache
persistence still point `LilaCompilationCache.shared` at temporary directories.

### Per-suite improvements (top suites; baseline in-memory → final)

| Suite | Baseline | Final | Change |
|---|---:|---:|---:|
| `LilaParallelPipeTests` | 193.32 s | 79.54 s | −113.8 s |
| `LilaCBackendTests` | 126.33 s | 56.28 s | −70.1 s |
| `LilaParallelTests` | 45.93 s | 17.85 s | −28.1 s |
| `LilaChannelsTests` | 34.78 s | 13.48 s | −21.3 s |
| `LilaComptimeControlFlowTests` | 34.04 s | 19.90 s | −14.1 s |
| `LilaStrictnessTests` | 15.39 s | 14.21 s | −1.2 s |
| `LilaCompilationCacheTests` | 30.59 s | 26.24 s | −4.4 s |
| `LilaIncrementalCacheFollowupTests` | 17.79 s | 13.52 s | −4.3 s |

### Targeted profile (`LilaParallelPipeTests.testRuntimeParameterValidationTraps`, 4 compiles, `LILA_PROFILE=1`)

| Phase | Before | After | Notes |
|---|---:|---:|---|
| Test case wall time | 17.076 s | 8.868 s | −48% |
| `loweredIdentity` | 4.325 s | 0.437 s | duplicate removal + direct streaming hash + cached stdlib digests |
| `chunkPlan` (configure + store) | 2.954 s | 0.518 s | cached stdlib declaration plan digests/references |
| `irLower` | 1.799 s | 0.618 s | shared/incremental linker candidate maps |
| `comptimePass` | 2.674 s | 1.834 s | statement skip + cached type predicate + object/union skip |
| `typeCheck` | 3.668 s | 3.755 s | unchanged (cold stdlib build dominates first compile) |
| `bytecodeCompile` | 1.272 s | 1.294 s | unchanged |

## Changes

### Compiler cold-path optimizations

- `Sources/LilaCompiler/LoweredProgramCacheIdentity.swift`: replaced the
  reflection-based `LilaStableFingerprint.hash` over a payload struct with a
  direct streaming SHA-256 encoder over lowered declarations (declaration AST
  encoding already used by the IR chunk planner), expression-type entries, and
  expression spans. Stdlib declaration digests are reused from the chunk-plan
  cache keyed by stdlib snapshot/build key/kind/name.
- `Sources/LilaCompiler/LilaIRLowerer.swift`, `LilaRuntime.swift`,
  `LilaCBackend.swift`, `Sources/LilaBench/LilaBench.swift`: `lowerProgram` now
  accepts a precomputed content identity so runtime/bytecode/C/bench paths do
  not compute the lowered identity twice.
- `Sources/LilaCompiler/PortableIRChunkPlanner.swift` +
  `LilaCompilationCache.swift`: added `LilaCachedIRChunkPlanEntry` and an
  in-memory `irChunkPlanEntries` LRU store (cleared by `reset()` and resized by
  `setMaxEntries`). Stdlib declaration fingerprints/references are cached per
  plan key; dependency fingerprints use compact SHA-256 digests instead of
  embedding full encoded AST strings in every dependency edge.
- `Sources/LilaCompiler/PortableIRChunkBridge.swift` +
  `PortableIRChunkLifecycle.swift` + `LilaIRLowerer.swift`: chunk validation
  and body/global-init linking accept a shared `[String: [IRFuncID]]`
  candidate map; the lowerer maintains it incrementally as chunks/helpers are
  linked, and chunk-unit lookup uses an index dictionary instead of linear
  scans. This removed repeated full-module scans (O(chunks × module functions)).
- `Sources/LilaCompiler/LilaVMComptimeEvaluator.swift`: added a per-statement
  `ComptimeRewriteRequiredScanner` fast path so declarations without comptime
  constructs skip rewriter traversal; memoized the transitive
  `containsComptimeOnlyTypeTransitive` predicate per rewriter; added
  `canSkipObjectOrUnionRewrite` to skip rebuilding unchanged object/union
  declarations when they contain no nested comptime constructs and no
  comptime-only member types.

### Test isolation and benchmark tooling

- `Tests/TestHelpers.swift`: added `LilaTestCase` base class; its `setUp()`
  points `LilaCompilationCache.shared` at no disk cache unless
  `LILA_TEST_USE_DISK_CACHE=1` is set. All test classes now subclass it.
- `Tests/LilaCompilationCacheTests.swift`: the LRU eviction test explicitly
  clears/restores the disk cache directory so it remains isolated even under
  disk-cache opt-in runs.
- `Scripts/bench.sh`: `test-suite` now supports `memory` (default), `disk`, and
  `cache-off` modes; `cache-on` is accepted as a `memory` alias.

## Verification

- `swift build --build-tests`: **0 warnings** (final no-op build 0.48 s).
- Full debug `swift test --skip-build`: **1005 tests, 0 failures** in
  **338.652 s** (5m39.3s wall).
- Targeted suites passed: 98 tests across `LilaCompilationCacheTests`,
  `LilaPortableIRChunkTests`, `LilaIncrementalCacheFollowupTests`,
  `LilaIRLoweringRegressionTests`, `LilaComptimeTests`,
  `LilaComptimeControlFlowTests`, `LilaIRResidualDebtTests`, and
  `LilaIRBoundaryAuditTests` (0 failures in 68.0 s).
- `Tests/LilaCompilationCacheTests.testLoweredContentIdentityPreventsStaleIRForSharedCacheKey`
  passed after the direct identity rewrite.

## Remaining findings

Logged in `docs/CODE_HEALTH.md` under `2026-12-25 — Test-suite build-time
investigation`:

- `LilaVMComptimeEvaluator.evaluatePass` still re-evaluates identical cached
  stdlib declaration comptime blocks on every compile (~0.45 s per pipe-heavy
  compile in the profile).
- Debug `LilaBytecodeCompiler.sync` runs `IRVerifier.verify` (including full
  module metadata validation) on each comptime sync; repeated across blocks.
- Production persistent disk cache still encodes/decodes large synchronous
  binary-plist DTOs; tests now avoid it by default, but CLI/daemon paths can
  still pay this cost on one-off compiles.

No further Swift source-build optimization is recommended based on these
measurements; remaining test-suite time is dominated by real compiler/VM/C
backend execution, with `--parallel` execution a possible follow-up but
historically prone to timing-sensitive concurrency test flakiness.
