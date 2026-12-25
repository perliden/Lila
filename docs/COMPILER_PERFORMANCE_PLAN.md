# Compiler Performance Plan

Status as of 2026-12-25: **Phase 0 and Phase 1 are implemented**. This document
records the completed work and preserves the remaining optimization plan
(Phases 2–4 plus continuous verification).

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

## Remaining plan

### Phase 2 — Cold-path resolution, type checking, and lowering

**Module resolution**

- Cache/reuse `OpenUsageTracker` state for frozen stdlib scopes and avoid
  registering all stdlib open scopes on every compile.
- Partition the stdlib frozen tree from user-added maps in the overlay to avoid
  copy-on-write copying large shared `fileSources`, `fileTokens`,
  `syntaxNodesByStatementSpan`, node/scope arrays; or use a shared immutable base
  struct with per-compile deltas.
- Skip `LilaStdlibResolutionSnapshot.matches(tree:)` full scans on the known-good
  overlay path.
- Cache pre-sorted stdlib constant topological order and use it when combining
  user constants with reachable stdlib constants.

**Type checker**

- Resolve and cache diagnostic syntax signatures bottom-up in the checker and
  `LoweredASTBuilder` (the current parser recorder is bottom-up, but
  `DiagnosticSyntaxContext.resolve` still recomputes subtree signatures per
  checked/lowered expression; deep expressions show ~28 ms in cold type-check
  for 240 terms). Options: per-statement ephemeral signature cache keyed by
  source span/normalized AST identity, or a checker-side signature stack.
- Cache recursive type predicates (`containsLocalType`, `isNonCopyable`,
  `isCopyableAndPointerFree`, `isFrozenType`, `containsSyncPtr`,
  `hasOwnershipOrDeinit`, pure/deinit effects) keyed by type + active type-param
  context in `ProgramCheckState`, with invalidation tied to scope generation /
  local typespec introduction.
- Memoize mangled/canonical-name construction (`mangleType`, `mangledName`) in
  the checker and lowerer; reuse `ensureTypeReady` results.
- Cache abstract generic projections (`lookupCheckedStruct/UnionInfo/Object`)
  and avoid full method/operator body substitution for member lookups;
  pre-sort methods/operators when declarations commit.
- Replace full `CheckContext`/env/capability-cache snapshots in
  `withSavedState`/`captureSpeculativeState` with targeted undo/journal state;
  avoid speculative snapshots when a check cannot fail/defer.
- Make `where` fixed-point inference worklist/convergence-driven instead of
  re-walking the enclosing callable body up to 128 passes; avoid per-branch
  dictionary copies.
- Replace whole-environment branch state snapshots and strictness filtering
  (`filter` all tracked variables on every `popScope`) with scope-indexed
  buckets and undo logs.
- Maintain incremental scope symbol maps (function canonical map, variant
  candidates map, declaration-name set) instead of sorting/scanning scope
  dictionaries per lookup.
- Cache stdlib public-signature verification results or skip re-verifying
  unchanged frozen stdlib entries in `verifyPublicSignatures`;
  `postAudit` measured ~0.6 ms/unit warm on examples and up to ~2 ms on small
  stdlib-heavy units.
- Cache `LoweredStmt` for cached stdlib declarations instead of re-lowering
  surface `LilaStmt` through `LoweredASTBuilder` every compile; cache lowered
  origin provenance and avoid per-statement linear scans over stdlib prefixes.
- Optimize `computeLoweredStatementOrigins` (precompute stdlib prefix lookup or
  reuse module metadata).

**Parser**

- Eliminate redundant speculative double-parsing in `CallArgsParser` (`take`/
  `mut` prefix checking) and other speculative postfix/type lookaheads; ensure
  failed speculation rolls back recorder frames.
- Reduce repeated `@TaskLocal` recorder reads in hot expression parser paths by
  threading the recorder/hot context explicitly.
- Scan string/numeric literals via UTF-8 byte cursors instead of
  `Character`/`prefix(while:)` and repeated `hasPrefix` checks.
- Replace remaining hot `Set<String>`/`String(w)` keyword lookups with
  slice/byte comparisons where semantics are identical.
- Cache/avoid rebuilding precedence parser chains and rescanning the same
  whitespace run per precedence level.

**IR lowering and chunk caching**

- Skip fingerprint/reference collection in `LilaIRChunkPlanner.mergePlan` for
  non-chunkable/user statements; reuse cached per-declaration fingerprints and
  precomputed transitive dependency closures instead of re-running BFS/SHA for
  every chunk each compile.
- Persist `PortableIRChunk` entries to disk (new disk tier) and reuse across
  processes; cache chunk plan data on lowered programs.
- Replace remaining `LilaStableFingerprint.encode` string construction in chunk
  encoding with direct streaming encoders; avoid repeated `mangledName`/type
  substitution.
- Memoize or share capture-analysis results with IR emission to avoid walking
  each function body twice; cache parsed numeric literal values and mangled
  names in the lowerer.

### Phase 3 — Persistent whole-program and user-level incremental compilation

- Add a disk+memory whole-program `CheckedProgram`/`LoweredProgram` cache keyed
  by per-file raw content hashes + stdlib snapshot ID + build key + strictness
  + sourceRoot/entry options. On hit, skip parsing (when keyed from raw bytes),
  resolution, type checking, lowering, and identity work. Cache warnings, main
  signature, lowered AST, expr types/spans, and origins. Gate strictly on
  `comptimeObservedHostSensitiveState == false` and no errors; differential-test
  cached vs uncached diagnostics/output.
- Add check-only cache path so `lila check` never needs lowering work.
- Add per-file parsed AST cache (memory + disk) keyed by content hash.
- Extend declaration-level caching from closed-world stdlib declarations to
  user declarations using structural dependency fingerprints and transitive
  invalidation; cache generics monomorphizations for user declarations.
- Add compact binary/versioned DTO serialization for persisted entries,
  segmented tiers, single-flight cache misses, bounded background writes, and
  disk cap/stale-version cleanup. Consider persisting stdlib parsed metadata and
  index snapshots for fresh CLI processes.
- `lila build`: cache native binary/object artifacts keyed by C source hash,
  compiler identity/flags, runtime hash, and build mode; skip `cc` when output
  is unchanged. Cache C/bytecode artifacts already exist.

### Phase 4 — Concurrency and long-lived compilation

- Parallelize independent per-file reading, hashing, parsing, and lexing, then
  merge deterministically.
- Move disk cache encoding/writes/checksum work off the compile critical path
  where semantics permit; deduplicate concurrent cache misses.
- Explore module/declaration-parallel checking using isolated `CheckContext`
  overlays and deterministic merging once Phase 2/3 dependency boundaries exist.
- Add a persistent watch/server/daemon mode (or long-lived REPL-backed compiler)
  reusing stdlib snapshots, user declaration caches, disk index, and loaded
  runtime metadata across edits.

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
