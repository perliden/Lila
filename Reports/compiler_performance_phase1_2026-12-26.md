# Compiler Performance Phase 1 Follow-Up (2026-12-26)

Prompt archive: `Prompts/compiler_performance_phase1_2026-12-26.md`.

Full investigation findings and remaining suggested phases: `docs/COMPILER_PERFORMANCE_INVESTIGATION.md`.

Follow-up to `docs/COMPILER_PERFORMANCE_PLAN.md` Phases 0–3. Fetched
`origin/main` through `2d8e740` before starting. Focused on Swift data
structures, hot-path micro-optimizations, raw cold-compile bottlenecks, two
compiler-speed code-health debts, and cache-flushing tests.

## Measurements

### Debug CLI cold compile (temporary empty cache dir)

| Workload | Before | After |
|---|---:|---:|
| `lila check --timings Examples/hello.lila` | 8.26 s | 2.24 s |
| `lila check --timings` Pipe<Int> program | 18.05 s | 8.03 s |

Breakdown highlights:

- `cacheDiskChecksum`: 5.28 s → 0.09 s for hello, 9.10 s → 0.17 s for Pipe.
- `moduleResolve` (stdlib resolution snapshot/overlay): 6.78 s → 2.21 s.
- Pipe `typeCheck`: 8.61 s → 3.82 s.
- Cold `hello` skips the full stdlib header build entirely (`stdlibHeaderApply`
  ~0.09 ms) because it only reaches one stdlib declaration.

### Targeted cache/overlay test timings (debug, in-memory cache)

| Test / suite | Before | After |
|---|---:|---:|
| `LilaCompilationCacheTests.testDiskCachePersistsAcrossMemoryResetAndRecoversFromCorruption` | 13.69 s | 1.63 s |
| `LilaCompilationCacheTests` (15 tests) | ~30 s (individual baseline sum) | 12.54 s |
| `LilaCacheDTOTests.testCompilationCacheRecoversAfterWrongDTOVersionEntry` | 10.49 s | 4.29 s |
| `LilaCompilerPerformanceTests` (9 tests) | ~7 s (individual baseline sum) | 0.32 s |
| `LilaIncrementalCacheFollowupTests` (5 tests) | ~14.8 s (baseline sum) | 3.62 s |
| `LilaModuleOverlayTests` (3 tests) | ~5.5 s | 1.14 s |
| `LilaPortableIRChunkTests` (7 tests) | ~7 s | 3.20 s |

Full debug `swift test --skip-build`: **1023 tests, 0 failures in 331.127 s**
(5m31s). For reference, the previous 1005-test baseline recorded 338.652 s;
the current tree also includes 18 new checked-conversion/`@allow` tests.

## Changes

### Overlay dictionaries and diagnostic/syntax lookups

- `Sources/LilaCompiler/LilaOverlayDictionary.swift`: added O(1) `contains`,
  non-materializing `count`/`isEmpty`/`keys`/`values`, and a base+delta
  `Iterator`; `dictionary` remains only for explicit materialization.
- `Sources/LilaCompiler/DiagnosticSyntaxSpans.swift`: added
  `resolveSyntaxDeclarationSpan` overloads for `LilaOverlayDictionary` and a
  lookup closure; optimized statement-signature and all-nodes lookup to iterate
  the overlay directly and sort only relevant entries.
- `Sources/LilaCompiler/LilaTypeChecker.swift`,
  `LilaAST/LoweredASTBuilder.swift`,
  `LilaModuleSystem/ProgramSymbolIndex.swift`,
  `LilaStdlibFrontendCache.swift`: store/lookup overlay dictionaries directly
  instead of calling `.dictionary` per compile or per declaration.
- `Sources/LilaCompiler/DiagnosticSourceSpan.swift`: `DiagnosticSourceIndex`
  now backs onto overlay dictionaries and resolves files/fallback sources
  lazily; no eager full stdlib source/token dictionary is built.

### Type-query memoization, predicates, and monomorphization

- `LilaTypeChecker.swift` (`CallableFrame`): `activeTypeParams`,
  `localTypeParams`, and `associatedTypes` mutations bump
  `typeParamContextGeneration`.
- `LilaTypeQueryMemo.swift`: memo keys use the compact generation plus scope and
  environment counts instead of copying/hashing parameter dictionaries; added
  abstract struct/object/union projection caches and clear them together.
- `LilaPointerChecker/PointerTypeValidation.swift`,
  `LilaTypespecChecker/TypespecCapabilities.swift`,
  `LilaTypeChecker/EffectsAndAssignability.swift`: primitive fast paths for
  `containsLocalType`, `containsMutableLocal`, `hasOwnershipOrDeinit`,
  `containsSyncPtr`, `typeHasDeinit`, `isNonCopyable`, `isPointerFree`,
  `isCopyableAndPointerFree`, `isFrozenType`, `isConcreteType`,
  `containsComptimeOnlyType`, and `eraseToRuntimeType`; `isConcreteType` is now
  memoized.
- `LilaTypeChecker/GenericMonomorphization.swift`: cache abstract generic
  projections (`lookupCheckedStruct`/`lookupCheckedObject`/
  `lookupCheckedUnionInfo`) and hoist `type.descriptionName` out of
  monomorphization field/method/operator loops.

### Disk cache integrity and serialization

- `LilaDiskCache.swift`: added `LilaDiskCacheChecksum`, a fast non-cryptographic
  256-bit payload checksum used instead of SHA-256 for corruption detection;
  content-addressed keys still use SHA-256. Reads checksum from a `Data` slice
  without extra payload copies and pass the slice directly to the decoder.
  Prune scans start at 512 writes and grow to 2048 instead of scanning every 32
  writes during a cold compile.
- `LilaCacheConfig.diskFormatVersion` 5 → 6 (fast checksum payload format).
- `LilaSHA256.swift`: compression uses unsafe pointers/local state and
  `@inline(__always)` rotation for lower debug-build overhead.
- `Tests/LilaCacheDTOTests.swift`: payload-rewrite helper uses the new checksum.

### Cold compile and CODE_HEALTH speed debts

- `Sources/LilaCompiler/LilaStdlibFrontendCache.swift` /
  `LilaTypeChecker.swift`: full stdlib header snapshot builds are skipped when
  fewer than two stdlib declarations are reachable; existing header snapshots
  are still reused. Cold one-shot programs no longer pay a separate full
  stdlib header build.
- Attempted both CODE_HEALTH speed-debt fixes (reachable-only comptime selector
  lowering, declaration-granular deferred comptime pruning); both caused
  correctness regressions in cross-test cache reuse and were reverted. The
  entries remain in `docs/CODE_HEALTH.md` marked **DO NOT IMPLEMENT** so future
  passes know the approaches were attempted and why they failed.

### Test cache flushes and ordering

- Added `LilaCompilationCache.resetUserCaches(clearStdlibResolution:clearStdlibHeader:)`
  clearing user/artifact tiers and stats while preserving immutable
  stdlib-derived resolution/header/declaration/specialization/comptime-rewrite
  caches.
- Updated test cache helpers (`withCache`/`withCleanCache`) and disk-persistence
  tests to use `resetUserCaches`; tests that specifically verify stdlib header
  disk corruption/hits pass `clearStdlibHeader: true`.
- Replaced all remaining full `cache.reset()` calls in tests; the only caches
  cleared now are the tiers each test actually validates. `testDiskCachePersists...`
  and `testCompilationCacheRecoversAfterWrongDTOVersionEntry` preserve the
  stdlib resolution snapshot while clearing stdlib header memory, cutting those
  tests from 13.7 s / 10.5 s to ~1.6 s / ~4.0 s.
- XCTest on Linux discovers/executes classes and methods alphabetically. After
  preserving stdlib caches, only a few disk-persistence tests clear stdlib
  header memory and none require reordering; reordering would save little, so
  tests were not renamed/reordered.
- Investigated dropping redundant cache-flush tests: the remaining tests cover
  distinct tiers/paths (stdlib header DTO corruption + rebuild, lower-tier disk
  persistence/corruption, checked-program disk persistence, parsed-file disk
  persistence, bytecode disk persistence, IR chunk compact-disk tier, overlay
  cold-snapshot parity). They were kept for coverage; the large speedup came
  from preserving stdlib caches instead of dropping coverage.

## Verification

- `swift build --build-tests`: 0 warnings.
- Targeted suites passed: `LilaComptimeControlFlowTests`, `LilaComptimeTests`,
  `LilaCompilerPerformanceTests`, `LilaModuleOverlayTests`, `LilaCacheDTOTests`,
  `LilaPhase5ArchitectureTests`, `LilaCompilationCacheTests`,
  `LilaPortableIRChunkTests`, `LilaIncrementalCacheFollowupTests`,
  `LilaCodeHealthFixes20261226Tests` (all 0 failures).
- Full debug `swift test --skip-build`: **1023 tests, 0 failures in 331.127 s**
(5m31s). For reference, the previous 1005-test baseline recorded 338.652 s;
the current tree also includes 18 new checked-conversion/`@allow` tests.
