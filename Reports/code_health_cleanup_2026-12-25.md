# Code Health Cleanup — Incremental Compilation Cache (2026-12-25)

Follow-up to `Reports/incremental_compilation_cache_followup3_2026-12-25.md`, prompted by `Prompts/code_health_cleanup_2026-12-25.md`. All five open debts in `docs/CODE_HEALTH.md` were resolved using parallel subagents for independent workstreams.

## Resolved items

### 1. Declaration-level relocatable IR chunks (`PortableIRChunk`)
- Added symbolic `PortableIRChunk` / layout / function / body / drop-record representations with name-based references and no finalized ABI offsets/sizes/destructors/buffer layouts (`Sources/LilaCompiler/PortableIRChunk.swift`).
- Added an order-preserving linker that registers chunk skeletons/symbols before filling bodies, resolves forward/mutual references, reuses existing symbols, remaps IDs, and recomputes drop/ABI finalization (`PortableIRChunkBridge.swift`, `PortableIRChunk.swift`).
- Added deterministic declaration fingerprinting/provenance planning and lowering lifecycle hooks (`PortableIRChunkPlanner.swift`, `PortableIRChunkLifecycle.swift`, `LilaIRLowerer.swift`, `LoweredAST.swift`, `LilaTypeChecker.swift`). Chunk reuse is conservatively scoped to stdlib/stdlib-specialization top-level declaration units; user declarations and top-level destructures fall back to normal lowering.
- Added bounded LRU chunk cache, validation/fallback/tombstone handling, and stats (`irChunkHits/Misses/Entries/Fallbacks/Skipped`) in `LilaCompilationCache.swift`.
- Added `Tests/LilaPortableIRChunkTests.swift` covering symbolic round-trip/link equivalence, nested helpers/global init/ABI stripping, deterministic linking, reversed-order forward references, existing-symbol reuse, cross-program stdlib chunk reuse, byte-identical IR/bytecode/C output, invalid-chunk fallback, and disabled cache bypass.

### 2. Dedicated versioned cache DTO layer
- Added explicit cache wire DTOs and exhaustive mapping codecs in `Sources/LilaCompiler/LilaCacheDTOs.swift` and `Sources/LilaCompiler/LilaBytecodeCacheDTOs.swift` for resolution snapshots, module trees (including frozen open directive edges), AST/type checker deltas, declarations, specializations, IR modules, C artifacts, and bytecode modules.
- Removed cache-only synthesized `Codable` conformances from AST, type-checker, module-tree, and IR model types.
- Added `dtoVersion` to `LilaDiskCacheEnvelope`; bumped DTO format to `2`, schema version to `4`, and disk format version to `3`. Memory caches keep model values and map at the disk boundary. Compile-error-bearing deltas remain explicitly non-persistable.
- Added `Tests/LilaCacheDTOTests.swift` for DTO round-trips, version rejection, corruption recovery, and cache recovery.

### 3. Host-sensitive whole-module IR cache soundness
- Added exhaustive `IRIntrinsic.isHostSensitiveOrNondeterministic` classification (`LilaIntrinsicMetadata.swift`).
- `ComptimeVMHost` now tracks observed host-sensitive/nondeterministic intrinsics with lock-protected state; `evaluatePass` returns `EvaluationResult` and selector evaluation propagates the observation into `ProgramCheckState`.
- Added deterministic lowered-program content identity (`LoweredProgramCacheIdentity.swift`) embedded in whole-module IR/C cache keys; `lowerProgram` also recomputes/folds identity for externally supplied stale keys.
- Host-sensitive compile-time compilations leave `LoweredProgram.cacheKey == nil`, disabling IR/C/bytecode whole-module caching for that compilation.
- Added cache tests for host-sensitive pass/selector paths, pure comptime IR hits, stale shared-key IR isolation, and intrinsic classification.

### 4. Incremental stdlib module-tree open overlay
- Frozen resolved open directive edges on `LilaModuleTree` (`resolvedOpenDirectives`) and in the stdlib resolution snapshot/DTO (`LilaModuleTree`, `ModuleTreeBuilder.swift`, `LilaCacheDTOs.swift`).
- `buildModuleTreeOverlay` now validates frozen metadata and user-added node/scope ranges, resolves only new user scopes, preserves stdlib open-scope bindings/reexport tables verbatim, validates combined public-open cycles, and incrementally propagates only new public-open edges. Unsafe/incomplete metadata returns nil for legacy fallback; old snapshots rebuild.
- Added `Tests/LilaModuleOverlayTests.swift` for public-open stdlib declarations/reexports, diagnostics/cycles parity, and sentinel proof of frozen stdlib binding reuse.

### 5. Comptime memoization, bytecode caching, and journaled delta capture
- Added pure comptime evaluation memoization (`LilaComptimeCache.swift`): `evaluatePass` results and `evaluateSelectorExpr` results keyed by deterministic source/stdlib/config compilation identity plus expression/preseeded-value/caller-context fingerprints; host-sensitive/without-identity paths bypass memoization; VM values are cached only when value-safe; LRU bounded with stats (`comptimeSelector*`, `comptimePass*`).
- Added bytecode artifact caching in `LilaBytecodeCompiler.compile(..., cacheKey:)` backed by memory LRU + disk DTO tier (`.bytecodeModule`); wired through `LilaRuntime` execution, `dumpIR`, and `LilaBench`.
- Replaced whole-state snapshot/diff delta capture with journaled mutation tracking: `LilaJournaledDictionary` wraps state maps, records previous values only for touched keys into active journal frames (`LilaCheckStateJournalCoordinator`), and `LilaCheckStateJournal.finish` builds `LilaCachedCheckDelta` from touched entries plus lightweight array baselines (cached comptime decls, template strictness order, diagnostics). Nested cache units/journal frames and speculative rollbacks are handled by final-value comparison; removals fail closed to a cache miss.
- Added `Tests/LilaIncrementalCacheFollowupTests.swift` for comptime pass/selector memo hits, bytecode cache hits/byte-identical disassembly, bytecode disk persistence across memory reset, and warm journaled-delta replay correctness.

## Verification

- `swift build --build-tests -j 4`: **0 warnings**, success.
- Full debug `swift test -j 4` with `LILA_DISABLE_DISK_CACHE=1`: **974 tests, 0 failures** in **524.504 s** test-runner time; **526.90 s** wall time (`/usr/bin/time`). This includes 22 new tests (cache, DTO, overlay, IR chunk, incremental follow-up classes).
- Targeted cache/chunk/overlay suite: **33 tests, 0 failures**.
- Additional targeted regression run (`LilaComptimeControlFlowTests|LilaStrictnessTests|LilaStdlibTests|LilaModuleTests|LilaWhereModuleTests|LilaCodeHealthRegressionTests`): **101 tests, 0 failures**.

## Benchmarks (release, Swift 6.1.3 Linux x86_64, `LILA_DISABLE_DISK_CACHE=1`, `--digest`, 3 iterations, 1 warmup)

| Corpus / phase | Cache off total ms (mean / p50 / p95) | Cache on total ms (mean / p50 / p95) | Speedup |
|---|---:|---:|---:|
| Examples `check` (23 units, 69 samples) | 8032.63 (116.41 / 43.85 / 386.52) | 3153.28 (45.70 / 24.36 / 110.02) | 2.55x |
| Examples `ir` | 8247.15 (119.52 / 44.88 / 396.21) | 3231.46 (46.83 / 24.48 / 113.46) | 2.55x |
| Examples `bytecode` | 8327.54 (120.69 / 44.68 / 400.37) | 3300.36 (47.83 / 24.76 / 117.13) | 2.52x |
| Examples `c` | 8242.51 (119.46 / 45.16 / 392.76) | 3145.96 (45.59 / 24.22 / 109.95) | 2.62x |
| Hot-generics `check` (5 units, 15 samples) | 6444.01 (429.60 / 131.72 / 1637.92) | 1416.22 (94.41 / 51.20 / 301.41) | 4.55x |

Cache-on counters (examples corpus, 3 iterations): `stdlib_resolution_hits=115`, `stdlib_header_hits=114`, `stdlib_decl_hits=709`, `type_hits=243`, `func_hits=539`, `ir_hits=92` (23 cold + 69 warm per iteration), `ir_chunk_hits=124`, `ir_chunk_fallbacks=0`, `comptime_pass_hits=44`, `bytecode_hits=92` (bytecode phase), `c_hits=92` (C phase). Digests matched across repeated cache-on iterations.

## Notes / remaining limitations

- IR chunk cache is in-memory only and intentionally conservative (stdlib/stdlib-specialization declaration units); whole-module IR/C/bytecode caches retain disk persistence.
- Comptime memoization is enabled for normal source compilation identities; interactive/direct API calls without a source identity bypass memoization.
- `docs/CODE_HEALTH.md` has no open `[Bug]` or `[Debt]` entries after this pass.
