# Incremental Compilation Cache — Third Follow-up (2026-12-25)

Follow-up to commit `2ff04cc`, per `Prompts/incremental_compilation_cache_followup3_2026-12-25.md`. Parallel agents were used for resolution-snapshot Codable support and repairing the outdated Examples files.

## Implemented

### Resolution snapshot disk persistence
- Added synthesized `Codable` to the module-tree/scope/context/token/syntax-span model types and to the stdlib resolution snapshot records.
- Added `LilaDiskCacheStore` tier `stdlibResolution`; `LilaCompilationCache.lookupStdlibResolution`/`storeStdlibResolution` now fall back to/store on disk keyed by platform + content-addressed snapshot ID, with corruption/version checks and memory repopulation.
- Verified cross-process: second `lila run Examples/hello.lila` with a shared `LILA_CACHE_DIR` reported `stdlib_resolution_hits=1` and `disk_hits=5` (resolution, header, decl, func, IR).

### IR and C artifact disk reuse
- Added `Codable` to the IR model types (`LilaIR.swift`, `IRValueTypes.swift`, including nested unwind policy).
- Whole-module IR cache entries now persist through the disk store (`irModule` tier), validated via envelope key/checksum/version. Cross-process `lila run` confirmed `ir_hits=1` from disk.
- Added C source artifact cache (`cArtifact` tier) keyed by lowered-program compilation identity, wired through `LilaCBackend.emitC(files:)` and `LilaBench`; whole-module C emission is skipped on warm cache hits.
- Added tests asserting IR/C/resolution cache hits on warm runs and disk-reset runs.

### Cache-aware REPL initialization
- `LilaModuleSystem.compileInteractiveTurn` now reuses the frozen stdlib resolution snapshot and module-tree overlay when creating the initial REPL tree, and sets `ResolvedProgram.stdlibSnapshotID`.
- Added `LilaTypeEnv.stdlibSnapshotID` persistence across turns so Tier 2/3 cache keys work in later turns.
- Interactive prelude header-preload was intentionally not enabled: interactive root checking uses the nested-statement pass, which does not share the top-level cached declaration wrapper and would miss required signature-type readiness. Resolution/tree caching remains active; interactive regression tests (REPL tests) pass.

### Examples repaired (parallel agent)
- Fixed all five failing example targets: `comptime_and_reflection.lila`, `isolation.lila`, `step7_unions.lila`, `synchronized_objects.lila`, and `multi_file_modules/` (`geometry.lila`). All now pass `lila check`; four single-file examples and the multi-file group pass `lila run`.
- Examples corpus in `LilaBench` is now 23/23 runnable (previously 18 runnable / 5 skipped).

## Verification
- `swift build --build-tests`: **0 warnings**.
- Full debug `swift test` (`LILA_DISABLE_DISK_CACHE=1`): **952 tests, 0 failures** in **5m17.3s** (previous: 5m18.8s; pre-cache baseline: 15m11.1s).
- Targeted cache + CBackend + REPL tests: 40 tests, 0 failures.
- Cache tests: 11 tests, 0 failures (updated to check resolution/IR/C disk/warm hits).

## Benchmarks after follow-up (debug, `LILA_DISABLE_DISK_CACHE=1`, identical digests, 23 runnable examples)

| Corpus / phase / mode | Cache off | Cache on | Speedup |
|---|---:|---:|---:|
| Examples `resolve` | 3534.5 ms | 322.6 ms | 10.95x |
| Examples `check` | 9859.0 ms | 2514.8 ms | 3.92x |
| Examples `ir` | 10128.8 ms | 2620.1 ms | 3.87x |
| Examples `c` | 10114.5 ms | 2527.3 ms | 4.00x |
| Hot-generics `check` | 15458.3 ms | 2441.2 ms | 6.33x |

Note: the Examples corpus grew from 18 to 23 runnable units after repairing the five outdated files, so total cache-off time increased while per-unit cache-on mean improved from ~146 ms to ~109 ms. Cache-on `c` is now essentially `check` + negligible emission time due to the C artifact cache.

## Remaining follow-up items (tracked in docs/CODE_HEALTH.md)
- Declaration-level relocatable `PortableIRChunk` linker (whole-module IR cache only reuses identical compilations; per-function/per-declaration chunks remain).
- Dedicated cache DTOs replacing synthesized Codable across compiler model types.
- Pure comptime evaluation result cache (`evaluatePass` / `evaluateSelectorExpr`), bytecode artifact reuse.
- Journaled delta capture instead of whole-state snapshot copies; persistent structural fingerprint memoization.
- Incremental open/reexport propagation for stdlib overlay (currently re-runs `resolveAllModuleOpens` over the copied tree).
