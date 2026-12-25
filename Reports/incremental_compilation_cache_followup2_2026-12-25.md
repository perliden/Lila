# Incremental Compilation Cache — Second Follow-up (2026-12-25)

Follow-up to commit `e517aa4` (`Implement in-process incremental compilation cache and benchmarks`), per `Prompts/incremental_compilation_cache_followup2_2026-12-25.md`.

## Implemented after the commit

### Frozen Pass 1 stdlib module-tree overlay
- Stored the stdlib-only `LilaModuleTree` in `LilaStdlibResolutionSnapshot`.
- Added `ModuleTreeBuilder.buildModuleTreeOverlay`: starts from a value copy of the frozen stdlib tree, validates user-file eligibility, adds user file sources/tokens/syntax spans, registers user module headers/entry, collects user/nested statements, appends alignment warnings, and reruns combined open/reexport validation.
- `LilaModuleSystem.compileFiles` now loads the stdlib resolution snapshot before tree construction and uses the overlay when eligible, falling back to legacy `buildModuleTree` on collisions, user files under stdlib root, or any overlay error (preserving exact diagnostics).
- Eliminates re-registering/re-collecting stdlib modules/statements on each compile.

### Stronger hashing and versioning
- Added dependency-free SHA-256 (`LilaSHA256.swift`).
- Switched content-addressed stdlib snapshot IDs, disk-cache filenames/checksums, lowered-program source identity, and structural fingerprints from FNV-1a to SHA-256.
- Bumped `LilaCacheConfig.schemaVersion` to 3 and `diskFormatVersion` to 2 so stale disk entries/keys are unreachable.
- Added SHA-256 known-vector test.

### CLI cache tooling
- Added `lila cache stats` (in-process stats + disk cache directory/file/byte summary) and `lila cache clear` (clears memory and disk caches); updated CLI usage text.
- Added `LilaCompilationCache.diskCacheSummary()`.

## Benchmark comparisons (debug build, `LILA_DISABLE_DISK_CACHE=1`, identical digests)

| Corpus / phase / mode | Before follow-up | After follow-up | Improvement |
|---|---:|---:|---:|
| Examples `parse` cache off | 185.0 ms | 184.1 ms | — |
| Examples `parse` cache on | 183.6 ms | 185.0 ms | — |
| Examples `resolve` cache off | 3444.6 ms | 3458.6 ms | — |
| Examples `resolve` cache on | 1555.2 ms | 313.8 ms | **4.96x** |
| Examples `check` cache off | 6758.0 ms | 6755.9 ms | — |
| Examples `check` cache on | 2631.9 ms | 1656.4 ms | **1.59x** |
| Examples `ir` cache off | 6949.1 ms | 6940.4 ms | — |
| Examples `ir` cache on | 2696.4 ms | 1726.1 ms | **1.56x** |
| Examples `bytecode` cache off | 7026.7 ms | 7037.2 ms | — |
| Examples `bytecode` cache on | 2837.9 ms | 1842.0 ms | **1.54x** |
| Hot-generics `check` cache off | 15425.3 ms | 15367.5 ms | — |
| Hot-generics `check` cache on | 2601.7 ms | 2440.5 ms | 1.07x |

- Cache-off timings are unchanged (no regression from SHA-256/overlay work).
- Full debug `swift test` with `LILA_DISABLE_DISK_CACHE=1`: before 951 tests / **6m6.3s**; after 952 tests / **5m18.8s** (**~13% faster**). Versus the original pre-cache baseline of 15m11.1s, the suite is now ~2.86x faster.
- `swift build --build-tests`: 0 warnings.

## Still open / remaining follow-up items

- Declaration-level relocatable `PortableIRChunk` linker (whole-module IR caching currently only benefits repeated identical compilations).
- Disk persistence for `LilaStdlibResolutionSnapshot` (requires Codable/DTO support for tree/deferred-context/local-scope records).
- Dedicated cache DTOs instead of Codable conformances spread across AST model types.
- Pure comptime evaluation result cache; per-function IR/bytecode/C backend artifact reuse.
- Journaled delta capture to reduce cold-miss state snapshot overhead; persistent structural fingerprint memoization by content hash.
- Cache-aware REPL incremental turns; repair the five outdated `Examples/` files so the full example corpus can be benchmarked.

These remaining items are reflected in `docs/CODE_HEALTH.md`.
