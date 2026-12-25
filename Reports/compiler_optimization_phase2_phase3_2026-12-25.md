# Compiler Performance Optimization — Phases 2 and 3 (2026-12-25)

Follow-up to commit `bd4bf20` (Phase 0/1), per
`Prompts/compiler_optimization_phase2_phase3_2026-12-25.md`. Remaining backlog
is documented in `docs/COMPILER_PERFORMANCE_PLAN.md`.

## Phase 2 implemented

### Resolution, audits, origins, chunk planning
- `ModuleResolutionContext` no longer registers frozen stdlib open scopes into
  the fresh per-compile `OpenUsageTracker`.
- `ProgramSymbolIndex` marks frozen stdlib canonical names
  (`frozenStdlibCanonicalNames`, `markAsFrozenStdlib: true` in derived
  metadata); `PublicSignatureVisibilityChecker.verifyAllDeclarations` filters
  them out before sorting/verifying, so frozen stdlib public signatures are not
  re-validated on every compile.
- `computeLoweredStatementOrigins` uses a stdlib prefix set + component walk
  instead of linearly scanning every stdlib node prefix per statement.
- `LilaIRChunkPlanner.mergePlan` skips fingerprint and reference collection for
  non-stdlib statements (stdlib declarations cannot depend on user
  declarations), reducing IR phase work on user code.
- `CallArgsParser` (`take`/`mut` prefix lookahead) only runs its speculative
  `RangeParser` parse when the remaining cursor contains `|>`.

### Phase 2 tests
- Existing module overlay, portable IR chunk, diagnostics/span, cache, and IR
  regression suites pass.

## Phase 3 implemented

### Whole-program checked/lowered snapshot cache
- Added `LilaCacheCheckedProgramDTO` and dedicated lowered-AST DTOs in
  `Sources/LilaCompiler/LilaLoweredProgramCacheDTO.swift` for
  `LoweredProgram`, `LoweredStmt`, `LoweredExprKind`, call args, field inits,
  closure captures, match arms, lowered object members, expression type/span
  tables, origins, and checked program snapshots. Shared AST/type/span DTO
  conversions are reused; compiler AST models remain non-`Codable`.
- Added `LilaCompilationCache.checkedProgramEntries` (LRU cap 32),
  memory/disk `lookupCheckedProgram`/`storeCheckedProgram`, new disk tier
  `checkedProgram`, and stats fields `checkedProgramHits/Misses/Entries`.
- `LilaTypeChecker.checkAndLowerProgram` now computes the source content hash
  and stdlib manifest preparation once up front, builds a checked-program key
  (source hash + stdlib snapshot ID + build key + strictness + entry-file mode
  + source root + stdlib path), and returns a cached `CheckedProgram` before
  module resolution/type checking on a hit.
- Cache storage only happens on successful compilation and is skipped when
  `comptimeObservedHostSensitiveState` is set; plain cache-disable and host
  tests preserve behavior.
- `LilaModuleSystem.prepareStandardLibraryForCompilation` /
  `compileFilesPrepared` expose the prepared stdlib manifest so cache-key
  computation and module resolution do not enumerate/stat the stdlib twice.
- `LilaCompilationCache.setCheckedProgramCacheEnabled(_:)` allows lower-tier
  cache tests to bypass the whole-program snapshot and continue exercising
  declaration/specialization/header/disk recovery; dedicated tests cover the
  whole-program cache.
- Session-scoped `LilaCompilationCache` stats output (`lila cache stats`,
  `LilaBench` human/JSON) includes the new fields.

### Parsed-file cache
- Added `Sources/LilaCompiler/LilaParsedFileCache.swift` with
  `LilaCachedParseResult`, `LilaCacheParsedFileDTO` (statements, span table
  fields, syntax nodes, tokens), and in-memory + disk (`parsedFile` tier)
  cache wrapper.
- `parseLilaWithSpans` checks the cache before parsing and stores successful
  results. Memory keys use FNV-1a + source equality verification; disk keys use
  SHA-256 of source + file name. Files below 1 KiB skip disk round-trips. Parse
  errors are never cached.
- Added cache stats `parsedFileHits/Misses/Entries`.

### Tests added (`Tests/LilaCompilerPerformanceTests.swift`)
- Checked-program memory cache hit/miss correctness and lowered/statement/warn
  equality with uncached result.
- Checked-program disk persistence across memory reset.
- Parsed-file disk persistence across memory reset.
- Host-sensitive comptime programs are not stored in checked-program cache.
- Existing tests updated to disable whole-program cache where they specifically
  test lower-tier cache behavior/disk corruption recovery.

## Verification

- `swift build --build-tests`: 0 warnings.
- Targeted cache/DTO/overlay/IR-chunk/diagnostics/parser/performance suites:
  all passed (127-test combined run + cache suite 78 tests, 0 failures).
- Full debug `swift test`: **1005 tests, 0 failures** in 706.112 s.

## Release benchmarks (`LilaBench`, `LILA_DISABLE_DISK_CACHE=1`)

| Corpus / phase / mode | Phase 0/1 after | Phase 2/3 after |
|---|---:|---:|
| Examples `check` cache off | 2,536.3 ms | 2,549.9 ms |
| Examples `check` cache on warm | 300.4 ms | **33.7 ms** |
| Examples `ir` cache on warm | 1,298.5 ms | **652.7 ms** |
| Hot-generics `check` cache on warm | 39.6 ms | **7.4 ms** |
| Fresh-process `generic-heavy` `check` (warm disk) | 1,130.1 ms | **22.7 ms** |

Cross-process sanity check (`lila check Examples/hello.lila` twice with shared
`LILA_CACHE_DIR`): second process reported `checked_program_hits=1`,
`disk_hits=1` and completed without module resolution/type checking.

## Remaining backlog

See `docs/COMPILER_PERFORMANCE_PLAN.md`:

- Phase 2 residual: checker/lowered diagnostic signature caching, type-predicate
  and name-construction memoization, abstract generic projection caching,
  `where` inference worklist, branch/scope state deltas, remaining parser
  micro-optimizations, IR chunk disk tier/direct streaming encoding, overlay map
  COW partitioning.
- Phase 3 residual: user declaration-level incremental checking across edits,
  native binary cache for `lila build`, single-flight/background cache writes.
- Phase 4: parallel per-file front-end work, async cache IO, parallel checking
  exploration, daemon/watch mode.
