# Compiler Performance Plan

Status as of 2026-12-25: **Phases 0–3 are implemented** (Phase 3 core:
whole-program checked and parsed-file persistent/in-memory caching). This
document records completed work and the remaining optimization backlog and
Phase 4 plan.

## Completed — Phase 0: Measurement and regression harness

- Added opt-in phase timing (`LilaPerformanceProfiler`, `LILA_PROFILE=1` /
  `LILA_TIMINGS=1`, CLI `--timings`, and `LilaBench --profile`). Disabled by
  default; `measure` performs only a flag check when off.
- Instrumented parse/lex, stdlib snapshot/manifest, module overlay/resolution,
  pruning, constant sorting, symbol-index construction, stdlib header apply/build,
  type checking, post-check audits, comptime evaluation, lowered AST/origins,
  lowered identity, IR chunk planning/lowering, bytecode compilation, C
  emission, and disk cache read/write/encode/decode/checksum paths.
- Extended `LilaBench`:
  - Phases: `parse`, `resolve`, `check`, `ir`, `bytecode`, `c`, `emit-c`, `run`,
    `build`, `repl-init`.
  - Corpora: `examples`, `hot-generics`, `large-program`, `generic-heavy`,
    `where-heavy`, `deep-expressions`.
  - Options: `--profile`, `--unit <substring>`, `--preflight on|off`,
    `--fresh-process` (spawns one fresh process per sample against a temporary
    shared disk cache), `--digest`, `--json`, plus peak RSS reporting.
- Updated `Scripts/bench.sh` for the new corpora, fresh-process mode, and test
  suite modes.

## Completed — Phase 1: Fixed overhead and quadratic cliffs

### Streaming hashing and lazy identities

- Replaced the eager whole-program `LilaLoweredProgramIdentity` computation in
  `checkAndLowerProgram` with lazy materialization
  (`LoweredProgram.materializeCacheKeys()` / `LilaLoweredProgramIdentity`)
  invoked only by IR/bytecode/C cache consumers. Check-only compilations no
  longer fingerprint the lowered AST.
- Added `LilaSHA256Hasher` streaming SHA-256 (input buffered, reusable schedule,
  fast hex output, overloads for `String`, `Data`, `[UInt8]`). Removed
  `String(format:)` from the SHA hex path.
- Replaced reflection-to-string hashing in `LilaStableFingerprint.hash` and
  `LilaComptimeHash.hash` with direct streaming encoders. Primitive, string,
  optional, collection, struct, enum, set, dictionary, and class encodings are
  written directly into the hasher; sorted set/dictionary parts retain
  deterministic encoding.
- Computed `sourceContentHash` once per `checkAndLowerProgram` and reused it for
  both the lowered-program key and the comptime memo identity (previously both
  keys rehashed every source file).

### Comptime no-op short-circuit

- `LilaVMComptimeEvaluator.evaluatePass` now scans once for comptime constructs
  and returns the original statement list immediately when none exist. This
  skips reflect-metadata export, deep AST rewriting, host setup, and memo-key
  work for ordinary programs.

### Stdlib-derived metadata and environment reuse

- Added `LilaStdlibDerivedMetadata` lazily attached to each cached
  `LilaStdlibResolutionSnapshot`: precomputed stdlib declaration map, canonical
  reference sets, and the stdlib prefix of `ProgramSymbolIndex`.
- Stdlib reachability pruning now walks user statements and follows cached
  stdlib reference sets instead of re-walking every reachable stdlib AST each
  compile.
- `ProgramSymbolIndex(tree:stdlibBase:)` merges only user nodes onto the cached
  stdlib index.
- Added `LilaReferenceTable`, a base+delta reference map that overlays user
  resolution references on the frozen stdlib maps without copying all snapshot
  entries each compile.
- Added prepared stdlib root-scope caching: the header delta's root scope is
  materialized once per snapshot and assigned copy-on-write via
  `ProgramCheckState.replaceRootScope` instead of merging every header map each
  compile.
- Reduced `ensurePreloadedStdlibSignatureTypesReady` context copies by skipping
  full `withSavedState` snapshots for non-generic signatures.
- Deferred stdlib parsing on warm resolution-snapshot hits: `compileFiles` now
  computes a stdlib manifest/snapshot identity without parsing, loads the
  frozen resolution snapshot, and parses stdlib files only on a resolution cache
  miss or legacy fallback. Stdlib location lookups are cached process-wide.
- Removed per-compile stdlib `SourceLineIndex` construction from
  `DiagnosticSourceIndex`; line indexes are no longer built for files unless
  span localization actually needs them.

### Source spans, signatures, and parser hot paths

- `SourceLineIndex` now uses line-start UTF-8 indices for line-relative
  `String.Index` resolution, an O(1) ASCII column path, and precomputed scalar
  start offsets plus binary search for non-ASCII columns. Line/column lookup no
  longer rescans the whole source per span.
- Shared one `SourceLineIndex` between `ParserSyntaxRecorder` and `LilaLexer`
  in `parseLilaWithSpans`; added monotonic offset anchors in both.
- `LilaLexer`: removed eager error-span construction from numeric scanning,
  fast-bucketed multi-character operators by first character, replaced
  `Set<Character>` single-character operator checks, avoided duplicate
  identifier lexeme allocations, and reserved token capacity.
- `ParserSyntaxRecorder` builds signatures bottom-up from already-recorded child
  nodes for binary chains, unary wrappers, member access, conversions, and
  single-operand wrappers instead of re-serializing whole subtrees. This
  removes the left-associative arithmetic O(n²) parser cliff.
- Added a signature lookup index to `DiagnosticSyntaxContext` so resolution is
  not a linear scan over all syntax nodes.
- Collapsed duplicate `resolve` calls per checked expression (checker and
  lowered AST builder), halving signature work on successful paths.
- `LilaSyntaxSignature.shortName` has a fast path for ordinary names without
  synthetic suffixes.
- `StatementParser.parse` reuses its already-skipped statement-start probe in
  `parseCore` when whitespace skipping succeeds.

### Cache hygiene and disk fast path

- Added O(1) LRU get/update/eviction via a doubly linked node list
  (`LilaCacheLRUStore`), replacing linear minimum scans under the cache lock.
- Cached environment disable state at cache initialization; `isEnabled` no
  longer reads `ProcessInfo.environment` on every call. All memory lookup/store
  entry points now gate on enable state, so disabling after entries exist cannot
  return or write memory hits.
- Reworked disk cache storage (`diskFormatVersion = 4`): compact binary header
  (magic, versions, tier/key lengths, payload length, 32-byte SHA-256 checksum)
  followed by a single binary-plist payload. Reads validate the header and
  checksum and decode the payload once; no second envelope plist encode/decode.
- Removed mtime write-on-hit from disk loads; directory creation is done once
  per tier per store; stale `v*` version directories are cleaned on first store
  and by `clear()`.
- Bumped `schemaVersion` to 5 and included target architecture in platform keys.
- Updated cache DTO disk corruption tests for the new header format.

### Phase 0/1 verification snapshot

- Release `LilaBench` on 23 `examples` units, `--phase check`, in-memory only
  (`LILA_DISABLE_DISK_CACHE=1`):
  - cache off: 2,848.8 ms (mean 123.9 ms) → **2,534.6 ms (mean 110.2 ms)**
  - cache on: 1,210.4 ms (mean 52.6 ms) → **300.9 ms (mean 13.1 ms, ~4.0× faster)**
- Deep left-associative expression parse profile: **25.5 ms → 1.3 ms** after
  bottom-up parser signatures.
- New corpora verified: `large-program`, `generic-heavy`, `where-heavy`,
  `deep-expressions`; fresh-process and `--profile` paths exercised.

## Completed — Phase 2 (2026-12-25)

**Module resolution and post-check audits**

- Open-usage tracking now skips frozen stdlib scopes when compiling against a
  stdlib resolution snapshot; only per-compile user scopes are registered.
- `ProgramSymbolIndex` marks frozen stdlib declarations as trusted for public
  signature visibility verification; `PostCheckAudits` now skips re-validating
  frozen stdlib entries and filters them before sorting the remaining entries.
- `computeLoweredStatementOrigins` checks stdlib prefixes through a prefix set
  and component walk instead of scanning every stdlib prefix per statement.

**IR chunk planning**

- `LilaIRChunkPlanner.mergePlan` now skips fingerprint and reference collection
  for all non-stdlib statements (stdlib declarations cannot depend on user
  declarations), avoiding per-compile fingerprinting for user programs.

**Parser**

- `CallArgsParser` only runs the speculative `take`/`mut` prefix range parse
  when the remaining cursor can actually contain the `|>` pipe operator.

## Completed — Phase 3 (2026-12-25)

**Whole-program checked/lowered cache**

- Added a memory + disk cache tier (`checkedProgram`) for
  `LilaTypeChecker.CheckedProgram` snapshots, keyed by source content hash,
  stdlib snapshot ID, build key, strictness, entry-file requirement, source
  root, and explicit stdlib path. The early lookup happens before module
  resolution and type checking; a hit skips manifest resolution, module tree
  construction, type checking, comptime pass, and lowering.
- Cache entry is persisted through a dedicated versioned DTO graph
  (`LilaCacheCheckedProgramDTO`, `LilaCacheLoweredProgramDTO`,
  `LilaCacheLoweredStmtDTO`, `LilaCacheLoweredExprKindDTO`, plus supporting
  lowered object/match/call records) using the existing shared AST/type/span
  DTO conversions. No compiler AST model gained a `Codable` conformance.
- Host-sensitive comptime programs are never stored (the existing
  `comptimeObservedHostSensitiveState` gate is reused), and errors are never
  cached because storage only happens on successful completion.
- `lila` `run`/`check`/`dump-ir`/`emit-c`/`build` and `LilaBench` all benefit
  through `checkAndLowerProgram`; check-only compilations skip lowering when the
  cached snapshot is available. New stats:
  `checkedProgramHits/Misses/Entries`.
- Existing lower-tier cache tests explicitly disable the whole-program cache
  where they need to exercise declaration/specialization/header disk recovery;
  dedicated tests cover the whole-program memory/disk cache and host-sensitive
  skip behavior.

**Parsed-file cache**

- Added `LilaParsedFileCache` (`LilaParsedFileCache.swift`) and a `parsedFile`
  disk tier with `LilaCacheParsedFileDTO` (statements, `SourceSpanTable`
  components, syntax nodes, tokens) using existing AST/span/token DTO codecs.
- `parseLilaWithSpans` checks the in-memory cache first (FNV-keyed with source
  equality verification), then, for files ≥1 KiB, the disk cache keyed by
  SHA-256 of source + file name; parse failures are never cached.
- File size threshold avoids disk encode/decode overhead for tiny sources.
  New stats: `parsedFileHits/Misses/Entries`.

**Measured impact (release, in-memory cache, `LILA_DISABLE_DISK_CACHE=1`)**

- Examples (23 units) `check`:
  - cache off: 2,536 ms → 2,550 ms (noise; cold path dominated by unaffected
    stdlib/type-check work for the fixture set)
  - cache on warm: 300.4 ms → **33.7 ms** (~8.9× further; ~36× vs pre-phase-0
    1,210 ms)
- Examples `ir`: cache on warm 1,298 ms (phase-1) → **652.7 ms** with parsed/
  checked caches; cache off 2,626 ms.
- Hot-generics `check`: cache on warm 39.6 ms → **7.4 ms**.
- Fresh-process `generic-heavy` `check` with cache on (warm disk cache):
  1,130 ms → **22.7 ms**.

## Completed — Phase 1 follow-up (2026-12-26)

- `LilaOverlayDictionary` now supports O(1) lookup and non-materializing iteration/count/keys/values; hot `.dictionary` materializations were removed from declaration-span lookup, syntax context construction, `ProgramSymbolIndex`, `DiagnosticSourceIndex` (lazy module-tree lookup), and `LoweredASTBuilder`.
- Type-query memo keys use a compact content-derived type-parameter context fingerprint instead of copying active/local type-parameter dictionaries; primitive fast paths and memoization cover `containsLocalType`, `containsMutableLocal`, `hasOwnershipOrDeinit`, `containsSyncPtr`, `typeHasDeinit`, `isNonCopyable`, `isPointerFree`, `isCopyableAndPointerFree`, `isFrozenType`, `isConcreteType`, `containsComptimeOnlyType`, and `eraseToRuntimeType`.
- Abstract generic projections (`lookupCheckedStruct`/`lookupCheckedObject`/`lookupCheckedUnionInfo`) are cached per program/type context; type display names are hoisted out of monomorphization loops.
- Disk cache payload integrity uses a fast non-cryptographic 256-bit checksum (`LilaDiskCacheChecksum`) instead of SHA-256; the disk format version was bumped. SHA-256 compression was optimized with unsafe pointers/local state. Disk reads avoid eager payload copies and prune scans are deferred.
- Cold cache-on compiles no longer build the full stdlib header snapshot for tiny programs (fewer than two reachable stdlib declarations); existing snapshots are still reused.
- Tests preserve stdlib caches across `resetUserCaches()` resets unless a test specifically validates stdlib disk persistence/corruption; only the persistence/corruption tests clear the specific stdlib tier they exercise.
- Both compiler-speed `CODE_HEALTH.md` debts were prototyped and reverted (missing-declaration regressions); they remain open in `docs/CODE_HEALTH.md`.

See `docs/COMPILER_PERFORMANCE_INVESTIGATION.md` for the full 2026-12-26
investigation findings, measurements, slow-test analysis, and remaining
suggested Phases 2–4.

## Remaining optimization backlog

### Phase 2 residual backlog

- Resolve/cached diagnostic syntax signatures bottom-up in the checker and
  `LoweredASTBuilder` (parser recorder is bottom-up; checker still recomputes
  subtree signatures per checked/lowered expression; deep expressions show
  ~28 ms cold type-check for 240 terms).
- Cache recursive type predicates (`containsLocalType`, `isNonCopyable`,
  `isCopyableAndPointerFree`, `isFrozenType`, `containsSyncPtr`,
  `hasOwnershipOrDeinit`, pure/deinit effects) keyed by type + active type-param
  context in `ProgramCheckState`, with invalidation tied to scope generation /
  local typespec introduction.
- Memoize mangled/canonical-name construction (`mangleType`, `mangledName`) and
  reuse `ensureTypeReady` results; cache abstract generic projections
  (`lookupCheckedStruct/UnionInfo/Object`), pre-sort methods/operators, and avoid
  full method/operator body substitution for member lookups.
- Replace full `CheckContext`/env/capability-cache snapshots in
  `withSavedState`/`captureSpeculativeState` with targeted undo/journal state;
  avoid speculative snapshots when a check cannot fail/defer.
- Make `where` fixed-point inference worklist/convergence-driven; replace
  whole-environment branch state snapshots and strictness filtering with
  scope-indexed buckets/undo logs; maintain incremental scope symbol maps.
- Parser: reduce repeated `@TaskLocal` recorder reads, scan string/numeric
  literals via UTF-8 byte cursors, remove remaining hot `Set<String>`/`String(w)`
  lookups, cache precedence chains/whitespace lookahead.
- IR lowering: persist `PortableIRChunk` entries to a disk tier (requires a
  chunk DTO), replace remaining `LilaStableFingerprint.encode` string building
  in chunk encoding with streaming encoders, share capture-analysis walks with
  IR emission.
- Partition frozen stdlib and user module-tree maps to avoid overlay map COW
  copies; cache skipped `matches(tree:)` validation on known-good overlay path.

### Phase 3 residual backlog

- User declaration-level incremental checking: extend Tier 2 declaration cache
  from closed-world stdlib declarations to user declarations using declaration
  content fingerprints + canonical dependency graph and transitive invalidation;
  cache user generic monomorphizations. This is needed for fast single-file
  edits in large multi-file projects (current whole-program cache handles
  repeated unchanged compilations, parsed-file cache handles unchanged file
  parsing, and IR/bytecode/C caches reuse backend artifacts).
- Native binary cache for `lila build` keyed by C source hash, compiler
  identity/flags, runtime hash, and build mode; skip spawning `cc` when the
  artifact is unchanged.
- Single-flight dedup for concurrent misses, bounded background cache writes,
  and optional compact non-plist codec for very large persisted DTOs.
- Persist parsed-file/checked-program sizes/telemetry and consider more
  aggressive stdlib manifest validation caching (while preserving mtime/size
  change detection).

### Phase 4 — Concurrency and long-lived compilation

- Parallelize independent per-file reading, hashing, parsing, lexing, and
  parsed-file/checked-program cache lookups, merging deterministically.
- Move disk cache encoding/writes/checksum work off the compile critical path
  where semantics permit; deduplicate concurrent misses.
- Explore module/declaration-parallel checking using isolated `CheckContext`
  overlays and deterministic merging once user declaration dependency summaries
  exist.
- Add a persistent watch/server/daemon mode (or long-lived REPL-backed
  compiler) reusing stdlib snapshots, user declaration caches, disk index, and
  loaded runtime metadata across edits.

### Continuous verification guardrails

- `swift build --build-tests`: 0 warnings across all targets.
- Full debug `swift test` suite before finishing each workstream.
- Differential cache tests: cache off vs memory on vs disk on vs fresh process
  must produce identical diagnostics/spans, warnings, IR/bytecode/C digests,
  and program output.
- Negative tests must assert the exact expected error kind and `SourceSpan`.
- Preserve deterministic ordering (no dictionary/set iteration in emitted
  IR/bytecode/diagnostics/cache deltas).
- Benchmark before/after with `Scripts/bench.sh` on corpus and synthetic
  scaling corpora; record results in `Reports/`.
- Remain within the repository workflow: save prompts and implementation reports
  under `Prompts/` and `Reports/`; log medium/large deferred findings in
  `docs/CODE_HEALTH.md`.
