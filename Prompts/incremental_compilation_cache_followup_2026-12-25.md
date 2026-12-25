# Incremental Compilation Cache — Follow-up

Follow-up to `Prompts/incremental_compilation_cache_2026-12-25.md`.

## Request

Fix the debt issues noted after the first cache implementation and implement the five suggested steps:

1. Relocatable IR chunks + linker (cache IR lowering/ABI finalization; whole-module MVP first).
2. Frozen stdlib module-resolution snapshot.
3. Disk persistence for cache entries.
4. Extend Tier 3 to user-defined declarations via structural definition fingerprints.
5. Cache observability and LRU/eviction.

Also report any further refactors/improvements that could help, and use parallel agents where possible.

## Clarifications / implementation decisions made during follow-up

- IR artifact caching implemented initially as a whole-module cache in `LilaIRLowerer.lowerProgram` keyed by the compilation identity attached to `LoweredProgram` (source content, stdlib snapshot, build/strictness config, main signature); declaration-level relocatable `PortableIRChunk` linking remains a future extension recorded in `docs/CODE_HEALTH.md`.
- Stdlib Pass 2 resolution snapshot cached per content-addressed stdlib snapshot; Pass 1 module-tree construction still runs per compile and remains logged as debt.
- Disk persistence uses synthesized `Codable` on the cache-reachable AST/type/checker model types plus explicit compact `Codable` for `LilaCachedCheckDelta` (entries with `errorsAppended` are not persisted), versioned envelopes with payload checksums, atomic replacement, corruption-as-miss, and LRU pruning under configurable limits. The stdlib resolution snapshot remains memory-only.
- Cross-process disk cache is configured through `LILA_CACHE_DIR`, `XDG_CACHE_HOME`/platform defaults, `LILA_DISABLE_DISK_CACHE`, `LILA_DISK_CACHE_MAX_ENTRIES`, and `LILA_DISK_CACHE_MAX_BYTES`.
- User-defined generic declarations and stdlib containers instantiated with user-defined nominal types are cached using deterministic reflection-based structural fingerprints covering checked declarations/bodies, transitive nominal/typespec/function dependencies, float bit patterns, and sorted collection encodings.
- Observability: cache stats include module-resolution/IR hits/misses, disk hits/misses/corruption/write failures, evictions, and per-bucket entry counts; `LILA_CACHE_STATS=1` dumps stats at process exit, `LILA_CACHE_MAX_ENTRIES` and `setMaxEntries` control per-bucket capacity with LRU eviction, and `LilaDiskCacheStore.prune()` bounds disk usage.
