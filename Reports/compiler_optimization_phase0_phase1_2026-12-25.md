# Compiler Performance Optimization — Phases 0 and 1 (2026-12-25)

Implements Phase 0 and Phase 1 from the compiler performance plan; remaining
work is saved in `docs/COMPILER_PERFORMANCE_PLAN.md` (Phases 2–4). Prompt
archive: `Prompts/compiler_optimization_phase0_phase1_2026-12-25.md`.

## Phase 0 — Instrumentation and benchmark harness

- Added `Sources/LilaCompiler/LilaPerformanceProfiler.swift` with opt-in phase
  timers (`LILA_PROFILE=1`, `LILA_TIMINGS=1`, CLI `--timings`, and
  `LilaBench --profile`), process-exit report dumping, JSON/entry snapshots, and
  a zero-cost flag check when disabled.
- Instrumented:
  - parse and lex (`LilaParser.parseLilaWithSpans` / `LilaLexer`),
  - stdlib snapshot/manifest, module overlay, module resolve, prune, constant
    sort, symbol index (`ModuleLoader`, `LilaModuleSystem`, `ModuleResolver`),
  - stdlib header apply/build and readiness (`LilaStdlibFrontendCache`),
  - type check, post-check audit, comptime pass, lowered AST/origins, lowered
    identity (`LilaTypeChecker`, `LilaVMComptimeEvaluator`,
    `LoweredProgramCacheIdentity`),
  - IR chunk planning/lowering, bytecode compilation, C emission
    (`LilaIRLowerer`, `LilaBytecode`, `LilaCBackend`),
  - disk cache read/write, encode/decode, checksum (`LilaDiskCache`).
- Extended `Sources/LilaBench/LilaBench.swift`:
  - Phases: `parse`, `resolve`, `check`, `ir`, `bytecode`, `c`, `emit-c`, `run`,
    `build`, `repl-init`.
  - Corpora: `examples`, `hot-generics`, `large-program` (120 functions),
    `generic-heavy`, `where-heavy` (80 where-functions), `deep-expressions`
    (240-term and 300-term arithmetic).
  - Options: `--profile`, `--unit <substring>`, `--preflight on|off`,
    `--fresh-process` (spawns fresh child per sample sharing a temp disk cache
    via `LILA_CACHE_DIR`), `--digest`, `--json`, plus peak RSS in output/JSON.
  - Async execution for `run`/`build`/`repl-init`; cache key materialization for
    bytecode/C benchmark paths; `--cache off|on` preserved.
- Updated `Scripts/bench.sh` for new corpora, fresh-process mode, and test-suite
  cache on/off modes.
- CLI `--timings` flag documented in usage and enabled in `Sources/LilaCLI/main.swift`.

## Phase 1 — Fixed overhead and quadratic cliffs

### Hashing and lazy identities
- Added streaming `LilaSHA256Hasher` in `LilaSHA256.swift` with reusable
  schedule buffer, contiguous String/Data fast paths, raw-byte hex output, and
  `String`/`Data`/`[UInt8]` overloads for `LilaStableHash.sha256Hex`.
- Replaced reflection-to-string hashing in `LilaStableFingerprint.hash` and
  `LilaComptimeHash.hash` with direct streaming token encoders into the hasher
  (deterministic typed encoders with reflection fallback for composite compiler
  structs; sorted set/dictionary parts preserved).
- Made lowered-program content identity lazy: `checkAndLowerProgram` now stores
  only the base source/config cache key; IR/bytecode/C consumers call
  `LoweredProgram.materializeCacheKeys()` (via `LilaLoweredProgramIdentity`),
  and check-only paths skip whole-program fingerprinting.
- `sourceContentHash` now streams into SHA-256 once per compile and is reused
  for both lowered-program and comptime memo identities
  (`LilaTypeChecker.checkAndLowerProgram`, `LilaCacheKeys`).

### Comptime no-op short-circuit
- `LilaVMComptimeEvaluator.evaluatePass` scans once and returns statements
  immediately when no `comptimeBlock`/`comptimeExpr` is present, skipping
  `exportReflectMetadata()`, host setup, AST rewriting, and memo keys.

### Stdlib metadata, environment, and parsing reuse
- Added `LilaModuleSystem/LilaStdlibDerivedMetadata.swift` with a per-snapshot
  lazy box caching:
  - stdlib canonical declaration map + precomputed canonical reference sets,
  - stdlib prefix of `ProgramSymbolIndex`.
- Stdlib reachability pruning uses cached reference sets instead of re-walking
  stdlib ASTs; fallback path still computes references when no snapshot exists.
- `ProgramSymbolIndex.init(tree:stdlibBase:)` overlays only user nodes onto the
  cached stdlib index.
- Added `LilaReferenceTable` (base snapshot + user delta) and updated module
  resolution context + `sortModuleConstants` to avoid copying snapshot reference
  maps each compile.
- Added prepared stdlib root-scope cache (`LilaStdlibPreparedRootScopeCache`) and
  `ProgramCheckState.replaceRootScope`, replacing per-compile header scope map
  merges with a copy-on-write scope assignment. `LilaCachedCheckDelta.apply`
  gained `applyRootScope:` so remaining delta fields still replay.
- `ensurePreloadedStdlibSignatureTypesReady` skips full `withSavedState` copies
  for non-generic stdlib signatures via `withScopedTypeParams`.
- Stdlib parsing is deferred on warm resolution-snapshot hits:
  - `LilaModuleLoader.cachedStdlibManifest` computes path/mtime/size manifest +
    content-addressed snapshot ID without parsing; records are cached process-wide.
  - `cachedStdlibParsedFiles` parses lazily only on resolution/header cache miss
    or legacy fallback; existing parsed-file cache still avoids reparse in process.
  - `LilaModuleSystem.cachedStdlibResolutionSnapshotIfAvailable` lets
    `compileFiles` use the frozen resolution snapshot without loading stdlib ASTs.
  - `locateStandardLibrary` caches resolved directory lookups.
- Removed eager `SourceLineIndex` construction from `DiagnosticSourceFile`
  (line indexes are now only built when span localization needs them).

### Spans, signatures, and parser
- `SourceLineIndex` now stores line-start UTF-8 `String.Index` values, has an
  ASCII O(1) column path, precomputed scalar-start offsets for non-ASCII column
  lookup (binary search), and line-relative `utf8Offset(of:in:)` instead of
  scanning from source start.
- `parseLilaWithSpans` creates one `SourceLineIndex` shared by the syntax
  recorder and lexer; recorder and lexer use monotonic offset anchors.
- `LilaLexer`: removed eager numeric error-span construction, bucketed
  multi-character operators by first character, replaced `Set<Character>` operator
  membership with a switch, reused identifier lexemes, and reserved token storage.
- `ParserSyntaxRecorder`: bottom-up signatures for binary, unary, member access,
  conversions, and single-operand wrappers; parser no longer rebuilds full
  subtrees for every fold/node in those shapes (deep expression parse profile:
  25.5 ms → 1.3 ms).
- `DiagnosticSyntaxContext` builds a signature→node-index lookup lazily so
  lookup no longer linearly scans all syntax nodes.
- Collapsed duplicate `syntaxContext.resolve` calls in `checkExprFull` and
  `LoweredASTBuilder.convertExpr` (consume in one call).
- `LilaSyntaxSignature.shortName` fast path for ordinary names without synthetic
  suffixes.
- `StatementParser.parse` reuses a successful statement-start whitespace probe in
  `parseCore` (fallback preserves error behavior).

### Cache hygiene and disk format
- Converted `LilaCacheLRUStore` to a doubly linked node list for O(1)
  get/update/eviction.
- Cached environment disable flag at cache init; `isEnabled` no longer reads
  environment on every call; every memory lookup/store gates on `isEnabled`
  (including `lookupIRChunk`).
- Reworked disk cache (`diskFormatVersion = 4`, `schemaVersion = 5`,
  architecture in platform key):
  - fixed binary header (`LILACACH` magic + versions + tier/key lengths + payload
    length + 32-byte checksum), one binary-plist payload encode/decode instead of
    nested envelope plist,
  - removable of mtime touch-on-hit, per-tier directory creation memoization,
    cleanup of stale `v*` version directories on first store and `clear()`,
  - disk tests updated to mutate binary header fields / rebuild payloads.
- Added profiling around disk read/encode/decode/checksum/write.

## Verification

- `swift build --build-tests`: 0 warnings.
- Full debug `swift test`: **1001 tests, 0 failures** (761.979 s; run concurrently with release builds/benchmarks, so wall time is inflated).
- Targeted suites passed: cache, incremental cache follow-up, cache DTO disk
  corruption/version tests, module overlay/health, parser/parser regression,
  diagnostics-span precision/audit, source line index/architecture, and new
  compiler performance tests.

### Release benchmarks (`LilaBench`, `LILA_DISABLE_DISK_CACHE=1`)

| Corpus / phase / mode | Before (2026-12-25 baseline) | After |
|---|---:|---:|
| Examples (23 units) `check`, cache off | 2,848.8 ms (mean 123.9) | **2,536.3 ms (mean 110.3)** |
| Examples (23 units) `check`, cache on warm | 1,210.4 ms (mean 52.6) | **300.4 ms (mean 13.1, ~4.0×)** |
| Hot-generics (5 units) `check`, cache off | — | **2,134.6 ms** |
| Hot-generics (5 units) `check`, cache on warm | — | **39.6 ms** |
| Deep expression parse profile (240-term) | 25.5 ms (pre-bottom-up) | **1.3 ms** |
| Generic-heavy fresh process `check`, cache on | — | **1,130.1 ms** |

Note: the pre-change release baseline was measured with the immediately prior
build; benchmark results are single-iteration release runs and include normal
run-to-run variance.

## Deferred findings

Logged in `docs/CODE_HEALTH.md` (2026-12-25 section) and detailed in
`docs/COMPILER_PERFORMANCE_PLAN.md`:
- checker/lowered-AST diagnostic syntax signature recomputation on deep
  expressions,
- post-check re-verification of frozen stdlib visibility entries,
- IR chunk planner all-statement fingerprinting + memory-only chunk cache,
- stdlib overlay map COW copies and open-tracker registration,
- check-state journal/bundle/speculative snapshot costs on misses.

## Remaining plan

Phases 2–4 (cold-path checker/resolution/IR optimizations, persistent
whole-program and user declaration incremental compilation, concurrency/
daemon mode, and continuous verification guardrails) are saved in
`docs/COMPILER_PERFORMANCE_PLAN.md`.
