# Incremental Compilation Cache — Second Follow-up

Follow-up after the first follow-up commit (`e517aa4`).

## Request

- Commit current work to git first.
- Benchmark the current state.
- Continue with the follow-up improvement items.
- Benchmark after that and report comparisons.

## Clarifications / implementation decisions

- Baseline benchmarks were saved under `.opencode/tmp/bench-before/`.
- Implemented frozen Pass 1 stdlib module-tree overlay (stored stdlib tree in the resolution snapshot; `buildModuleTreeOverlay` appends user files/nodes/scopes and recomputes combined open/reexport validation without rebuilding stdlib nodes/statements).
- Upgraded content-addressed hashing for stdlib snapshot IDs, disk-cache filenames/checksums, lowered-program source identity, and structural fingerprints from FNV-1a to a dependency-free SHA-256 implementation; bumped cache schema to 3 / disk format to 2.
- Added `lila cache stats` / `lila cache clear` CLI commands with disk-cache entry/byte summary.
- Remaining items from the prior follow-up list (declaration-level relocatable IR chunk linker, resolution snapshot disk persistence, dedicated cache DTOs, pure comptime result cache, journaled delta capture / persistent fingerprint memoization) remain documented in `docs/CODE_HEALTH.md` and the follow-up report as future work.
