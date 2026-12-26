# Compiler Performance Investigation & Remaining Phases (2026-12-26)

This document captures the 2026-12-26 investigation into raw compilation speed,
Swift data-structure/micro-optimization opportunities, frontend bottlenecks,
and slow tests, plus the remaining suggested phases. See
`docs/COMPILER_PERFORMANCE_PLAN.md` for Phases 0–3 and the Phase 1 follow-up,
and `Reports/compiler_performance_phase1_2026-12-26.md` for implemented Phase 1
changes and measurements.

## Measurements (before Phase 1 follow-up)

### Release `LilaBench --profile`, cache off

| Corpus / phase | Total | Dominant phases |
|---|---:|---|
| `examples` check | 2,567 ms | typeCheck 1,378 ms (54%), moduleResolve 699 ms (27%), comptimePass 366 ms (14%), moduleOverlay 250 ms (10%) |
| `Pipe<Int>` check | 1,721 ms | typeCheck 1,349 ms (78%), comptimePass 332 ms (19%) |
| `hot-generics` (5 units) | 2,145 ms | typeCheck 1,609 ms, comptimePass 380 ms |
| `large-program` check | 73 ms | moduleResolve 47 ms, moduleOverlay 20 ms, typeCheck 12 ms, parse 7 ms |
| `where-heavy` check | 78 ms | moduleResolve 40 ms, typeCheck 21 ms, moduleOverlay 16 ms, parse 8 ms |
| `deep-expressions` check | 69 ms | typeCheck 30 ms, moduleResolve 27 ms, loweredAST 8 ms |

IR lowering, bytecode compilation, C emission, and VM execution are small
compared with the frontend (e.g. `Pipe<Int>`: irLower 22 ms, bytecode 35 ms,
cEmit 14 ms).

### Fresh-process cold compile (release)

- `hello` cache off: **190 ms** (stdlib parse 115 ms + module tree/resolve ~60 ms
  + user check ~1 ms).
- `hello` cache on cold: **360 ms** — worse than cache-off because it built the
  stdlib header snapshot separately (177 ms).
- `Pipe<Int>` cache off: **1,940 ms**.

### Debug CLI cold compile (`lila check --timings`, empty temp cache dir)

| Workload | Before | After Phase 1 |
|---|---:|---:|
| `Examples/hello.lila` | 8.26 s | 2.24 s |
| Pipe<Int> program | 18.05 s | 8.03 s |

Before breakdown highlights:

- Debug CLI cold `hello`: `moduleResolve` 6.78 s (stdlib resolution snapshot;
  parse 0.42 s), `stdlibHeaderBuild` 1.28 s, `cacheDiskChecksum` 5.28 s for 89
  entries, `cacheDiskEncode` 1.55 s.
- Debug CLI cold Pipe: `typeCheck` 8.61 s, `moduleResolve` 6.75 s,
  `cacheDiskChecksum` 9.10 s for 465 entries, `cacheDiskEncode` 3.63 s,
  `comptimePass` 0.70 s, `bytecodeCompile` 0.59 s.

Detailed per-test baseline timings (`swift test --skip-build`, old HEAD, 1005
tests, 338.65 s):

| Test | Time | Main cause |
|---|---:|---|
| `LilaParallelPipeTests.testAutoMicroBatchingExplicitBatchingZstAndRebatchFlush` | 17.9 s | 5 pipe monomorphizations in one program |
| `LilaStrictnessTests.testCLIBinaryFlagsAndREPLCommands` | 15.5 s | debug CLI cold cache write/checksum + stdlib snapshot build |
| `LilaCompilationCacheTests.testDiskCachePersistsAcrossMemoryResetAndRecoversFromCorruption` | 13.7 s | 4 full cache resets, disk checksum/encode, stdlib rebuild |
| `LilaParallelPipeTests.testRuntimeParameterValidationTrapsAllCombinators` | 11.8 s | 13 separate full pipe compiles |
| `LilaParallelPipeTests.testZeroCopyNonCopyableSingleMutPtrAndIsolatedObject` | 11.2 s | large pipe program compile |
| `LilaCBackendTests.testParallelPipeOrderedDropsNonCopyableAndZST` | 10.6 s | pipe compile + VM + C compile |
| `LilaCacheDTOTests.testCompilationCacheRecoversAfterWrongDTOVersionEntry` | 10.5 s | 3 full cache resets + disk DTO encode/checksum |
| `LilaParallelPipeTests.testRejectsMoreExcludedAndNonTransferableTypes` | 7.3 s | 8+ compile-error pipe compiles |
| `LilaCBackendTests.testParallelPipeTrapPropagationAndSinkTrap` | 6.6 s | 4 pipe programs × VM + C |
| `LilaIncrementalCacheFollowupTests.testComptimeSelectorMemoizationHitsAndMatchesUncachedOutput` | 5.9 s | cache reset + comptime compile |

Post-Phase-1 test run: **1023 tests, 0 failures in 331.127 s** (includes 18 new
checked-conversion/`@allow` tests). Targeted improvements:
`testDiskCachePersists...` ~1.6–5.1 s; `LilaCacheDTOTests` corruption test ~4.0 s;
`LilaCompilerPerformanceTests` ~0.05–0.3 s; `LilaIncrementalCacheFollowupTests`
~3.2 s.

## Implemented in Phase 1 follow-up

- Non-materializing `LilaOverlayDictionary` APIs; removed hot `.dictionary`
  copies in declaration-span lookup, syntax contexts, `ProgramSymbolIndex`,
  lazy `DiagnosticSourceIndex`, and `LoweredASTBuilder`.
- Compact type-parameter context fingerprint in `LilaTypeQueryMemo`; primitive
  fast paths and memoization for recursive type predicates; abstract generic
  projection caching; hoisted type display names.
- Fast non-cryptographic 256-bit disk payload checksum
  (`LilaDiskCacheChecksum`), disk format version bump 5 → 6, optimized SHA-256
  compression, reduced disk-read payload copies, deferred prune scans.
- Skip full stdlib header snapshot builds for tiny cold programs (<2 reachable
  stdlib declarations); reuse cached snapshots when present.
- `LilaCompilationCache.resetUserCaches()` preserving immutable stdlib-derived
  caches; test helpers updated; only tests validating stdlib header
  persistence/corruption clear stdlib header memory.

## Findings / remaining bottlenecks

### 1. Comptime pass cost (major on `Pipe<Int>`, `hot-generics`, parallel stdlib)

- `LilaComptimeHash.hash` and `LilaStableFingerprint.hash` use
  `Mirror(reflecting:)` + SHA-256 over AST structs/enums.
- `LilaComptimeMemoKeys.declarationKey` hashes the entire statement AST for
  every comptime-containing declaration on every compile, including unchanged
  stdlib declarations.
- `LilaVMComptimeEvaluator.evaluatePass` calls `typeEnv.exportReflectMetadata()`
  every pass (walks all scopes/instantiated types/functions), builds
  `LilaComptimeStdlibDeclarationIsolation` from `tree.declVisibilityMap`, and
  `ComptimeRewriter.ensureVM()` lowers `monoDecls + cachedComptimeDecls +
  statements` (nearly the whole program) before running a small comptime
  block.
- Attempted fixes (lowering only reachable declarations; declaration-granular
  deferred comptime pruning) were reverted due correctness regressions; see
  `docs/CODE_HEALTH.md` entries marked **DO NOT IMPLEMENT**.

### 2. Type checker / monomorphization

- `LilaMangledNameCache` is a process-wide `NSLock`-protected dictionary keyed
  by full `LilaType`; every composite `mangledName` lookup locks and hashes
  recursively. Consider per-compile/thread-local or sharded cache.
- `withSavedState` copies the entire `CheckContext` (`CallableFrame` +
  `FlowState`) at 28 call sites; many could use `withSavedCallableState` or
  narrower helpers.
- `LilaJournaledDictionary` records old values with `AnyHashable`/`Any` boxing
  and double dictionary lookups; nested journal frames record duplicate keys.
- `LilaTypeScope.hasDeclarationNamed` does 11 dictionary lookups;
  `lookupFunctionByCanonical` sorts all function keys on a miss;
  `lookupVariants` sorts all union keys on every call.
- `LilaType.descriptionName` and `PointerTypePosition` owner/callable strings
  are still computed eagerly in several validation paths.
- Abstract projections are cached now, but first-call substitution still
  substitutes method/operator bodies for all members; member lookups could use
  lighter signature-only projections.
- `LilaTypeQueryMemo` now uses a `Hasher`-based content fingerprint; a typed
  structural hash may be cheaper if profiling shows fingerprint refresh cost.

### 3. Stdlib frontend / module resolution

- Cold parse of all 36 stdlib files costs ~115 ms release / ~0.42 s debug;
  lazy parsing (module headers/index first, full bodies only for reachable
  modules) is a large cold-compile win.
- `buildStdlibResolutionSnapshot` resolves all stdlib bodies; debug cost
  ~2.2 s after overlay fixes (was 6.8 s).
- `appendStdlibSnapshotEntries`/`pruneUnreachableStdlibDeclarations` copy all
  stdlib entries into mutable arrays then filter; build final arrays directly.
- `resolveExpr`/`resolveBlockStatements` pass `[LocalScope]` arrays and create
  sets/dicts per block; `collectExprReferences` walks bodies again after
  resolution.
- `resolveOverlayModuleOpens` revalidates all public open edges/cycles and
  copies `resolvedOpenDirectives` each compile; cache frozen validation in the
  snapshot.
- `LilaStdlibResolutionSnapshot.matches` was optimized in a prototype but
  reverted with the module-change group to avoid cache regressions; can be
  reintroduced independently with tests.

### 4. Parser / lexer

- Parsing is 1–10% of compile time (larger on `large-program`/`where-heavy`).
- `LilaTokenStream.peek/current/advance` returns `LilaToken` by value, copying
  Strings on every step; add kind-only accessors.
- Lexer scans `Character`/`Substring` and calls `SourceLineIndex.position` per
  token; a UTF-8 byte cursor with incremental line/column tracking would cut
  lexer/parser cost.
- Remaining hot `Set<String>` lookups, whitespace lookahead, and `@TaskLocal`
  recorder reads in parser paths.

### 5. Hash/cache serialization and disk

- `LilaCompactBinaryCoder.decode` copies `Data` to `[UInt8]`, builds an
  intermediate `LilaCompactValue` tree, and builds a dictionary per object.
  Direct cursor-based decoding or lighter value representation would cut
  cold/warm disk decode time.
- Cold debug `cacheDiskEncode` was ~4.0 s for 503 entries on Pipe after
  checksum fix; much of that is DTO conversion (`toCacheDTO`) and encoder
  allocations. Batch/defer disk writes, skip low-value tiny entries, or
  optimize DTO conversion paths.
- `LilaDiskCacheStore.fileURL` still calls SHA-256 of tier+key per lookup/store;
  short-key hashing could use a faster keyed hash if needed.
- SHA-256 remains on content-addressed keys/structural fingerprints; direct
  streaming encoders for AST/type/annotations would avoid Mirror reflection.

### 6. Backend / runtime

- `LilaCBackend.compileToBinary` recompiles the 3,951-line `lila_runtime.c`
  every invocation (~0.17 s each; ~10 s across C backend tests). Precompile a
  runtime object once per process/cache keyed by runtime hash + compiler +
  flags; reuse for `lila build` and tests.
- `emitC` builds `[String]` lines and joins; reserve/write into a single
  buffer. Cache sorted dictionary-key arrays in C emitters.
- Debug `bytecodeCompile` was 0.59 s for Pipe (0.13 s after Phase 1); check
  `IRVerifier`/incremental sync and `finalizeABI` call sites.
- VM runtime matters for execution-heavy tests (parallel/channels); profile
  after frontend work (value boxing/frame allocation).

### 7. CLI / tests / ordering

- `LilaStrictnessTests.testCLIBinaryFlagsAndREPLCommands` spawns the debug CLI
  several times and uses the developer cache by default; set `LILA_CACHE_DIR`
  to a shared temp dir for isolation and warm reuse.
- `LilaCBackendTests.testCLIEmitCAndBuildSmoke` likewise spawns debug CLI twice;
  runtime object cache and temp cache dir help.
- XCTest on Linux discovers/executes classes and methods alphabetically.
  Reordering tests was considered, but after `resetUserCaches()` preserving
  stdlib caches, only a few integrity/corruption tests clear specific stdlib
  tiers; reordering would save little and test renames were not applied.
- Cache-flush test coverage was reviewed: remaining tests cover distinct paths
  (stdlib header DTO corruption + rebuild, lower-tier disk persistence/
  corruption, checked-program disk, parsed-file disk, bytecode disk, IR chunk
  compact-disk tier, overlay cold-snapshot parity); none were dropped.
- Parameterized runtime-trap tests (`testRuntimeParameterValidationTrapsAllCombinators`,
  13 cases) compile one full pipe program per case; combining into one program
  with a runtime selector would cut compile time substantially while keeping
  trap-message coverage.
- C backend pipe tests (`assertMatchesVM` / `assertTrapsLikeVM`) run VM + C
  for each source; precompiled runtime object and cache reuse reduce this.
- `testAutoMicroBatching...` (17.9 s baseline) compiles 5 pipe type
  monomorphizations; compiler optimizations and/or reduced workload help.

## Suggested remaining phases

### Phase 2 — Frontend deep optimizations (no cache behavior changes)

1. **Comptime pass without reachability pruning**
   - Replace Mirror-based `LilaComptimeHash`/`LilaStableFingerprint` with direct
     streaming encoders for `LilaStmt`/`LilaExpr`/`LilaType`/annotations.
   - Cache `exportReflectMetadata()` on `ProgramCheckState` (invalidate on env
     generation) or build lazily only when reflect methods are used.
   - Key stdlib comptime declarations by name + stdlib snapshot + specialization
     context instead of hashing full ASTs; cache isolation/ref sets in
     `LilaStdlibDerivedMetadata`.
   - Reuse a per-compilation incremental comptime `LilaIRLowerer`/bytecode
     environment across selector evaluations instead of rebuilding all
     declarations (addresses the open CODE_HEALTH debt safely).
   - Consider resolving `comptime if` on concrete generic parameters during
     monomorphization.

2. **Checker state / lookups**
   - Narrow `withSavedState` call sites to callable-only/flow-only snapshots.
   - Reduce `LilaJournaledDictionary` boxing/double lookup; consider typed
     per-field journal storage or single-frame recording + merge.
   - Maintain scope declaration-name/canonical-function/variant indexes instead
     of repeated 11-lookup/sorted-key scans.
   - Hoist/lazily build remaining eager type descriptions; cache or shard
     `LilaMangledNameCache`.
   - Add lighter abstract generic member projections (signature-only when bodies
     are not needed).

3. **Module resolution / stdlib frontend**
   - Cache frozen open directive validation/public-edge cycle results in
     `LilaStdlibResolutionSnapshot`; avoid copying resolved directive arrays.
   - Build pruned stdlib arrays directly without copying all snapshot entries
     first; reuse a single reference-set visitor.
   - Optimize `resolveExpr`/`resolveBlockStatements` scope handling (inout scope
     stack, fewer array copies/sets).
   - Investigate lazy stdlib parsing: parse lightweight module headers/index,
     then full file bodies only for reachable modules.
   - Reintroduce a safe snapshot `matches(tree:)` fast path with regression
     tests for overlay/cold-snapshot cache reuse.

4. **Parser / lexer**
   - Kind-only token accessors to avoid `LilaToken` String copies.
   - UTF-8 byte-cursor lexer with incremental line/column tracking.
   - Reduce whitespace lookahead/slicing and hot Set/String allocations.

### Phase 3 — Cache serialization, backend, and test-suite efficiency

1. **Cache serialization**
   - Optimize `LilaCompactBinaryCoder` decode (no `[UInt8]` copy/intermediate
     tree/per-object dictionary); pre-reserve encode buffers.
   - Investigate batching/deferring disk writes and avoiding expensive DTO
     conversion for low-value tiny entries; keep differential cache tests.
   - Consider direct streaming AST/type encoders to replace reflection hashing.

2. **Backend / runtime**
   - Precompiled `lila_runtime.o` cache for `lila build` and C tests.
   - Reserve string buffers and cache sorted key arrays in C emitters.
   - Profile debug bytecode sync/IR verification and `finalizeABI`; reduce
     redundant allocations in `compileFunction`.
   - Profile VM execution for test hotspots (channels/parallel/loops).

3. **Tests / CLI**
   - Set isolated shared `LILA_CACHE_DIR` temp dirs for spawned CLI tests.
   - Combine parameterized runtime-trap cases into one compiled program with a
     runtime selector where semantics permit.
   - Reduce duplicate VM+C frontend compilation in C backend tests where
     possible; leverage precompiled runtime object.
   - Evaluate `swift test --parallel`/`--num-workers`; isolate timing-sensitive
     concurrency tests if parallel execution is adopted.
   - Revisit `testAutoMicroBatching...` and large pipe compile tests for
     workload trimming only after compiler optimizations are measured.

### Phase 4 — Concurrency and long-lived processes

From `docs/COMPILER_PERFORMANCE_PLAN.md`:

- Parallel independent per-file reading, hashing, parsing, lexing, and cache
  lookups, merging deterministically.
- Move disk cache encoding/writes/checksum work off the compile critical path
  where semantics permit; single-flight deduplicate concurrent misses.
- Explore module/declaration-parallel checking with isolated `CheckContext`
  overlays and deterministic merging.
- Persistent watch/server/daemon mode (or long-lived REPL-backed compiler)
  reusing stdlib snapshots, user declaration caches, disk index, and loaded
  runtime metadata across edits.

## CODE_HEALTH.md policy note

The two compiler-speed `[Debt]` entries under
`2026-12-26 — Checked & Saturating Conversions and @allow(...)` are now marked
**DO NOT IMPLEMENT** in `docs/CODE_HEALTH.md`. They remain in the file for
historical context and to prevent future passes from repeating the reverted
approaches.

## Verification guardrails

- `swift build --build-tests`: 0 warnings.
- Full debug `swift test --skip-build` before finishing each workstream.
- Differential cache tests: cache off vs memory on vs disk on vs fresh process
  must produce identical diagnostics/spans/warnings/IR/bytecode/C digests and
  program output.
- Negative tests assert exact error kind and `SourceSpan`.
- Preserve deterministic ordering (no dictionary/set iteration in emitted IR/
  bytecode/diagnostics/cache deltas).
- Benchmark before/after with `Scripts/bench.sh` / `LilaBench --profile` and
  record results in `Reports/`; save prompts in `Prompts/`.
