# Incremental Compilation Cache — Follow-up (2026-12-25)

Follow-up to `Reports/incremental_compilation_cache_2026-12-25.md` and `Prompts/incremental_compilation_cache_followup_2026-12-25.md`.

## Implemented

### 1. IR caching (`LilaIRLowerer.lowerProgram`, `LoweredProgram.cacheKey`)
- Added a deterministic whole-module IR artifact cache keyed by user source contents, content-addressed stdlib snapshot, build config/platform/schema, strictness, and main signature.
- `checkAndLowerProgram` attaches the key to `LoweredProgram`; `LilaIRLowerer.lowerProgram` returns the cached `IRModule` (immutable value snapshot) on hit, skipping IR lowering, layout population, drop/deinit synthesis, and `finalizeABI()`.
- Cache disabled, non-empty specialized invocation params/literals, or missing cache key bypasses the IR cache.
- Whole-module MVP; declaration-level relocatable `PortableIRChunk` linking remains tracked in `docs/CODE_HEALTH.md`.

### 2. Frozen stdlib module-resolution snapshot (`LilaStdlibResolutionCache.swift`)
- Added `LilaStdlibResolutionSnapshot` caching Pass 2 stdlib resolution results per content-addressed stdlib snapshot: resolved const/decl entries, metadata maps, canonical ref sets, used where prefixes, deferred comptime contexts, deferred module set, and resolution warnings.
- `ModuleResolutionContext` seeds metadata from the snapshot and, during `finalize`, inserts frozen stdlib entries at the sorted position of the stdlib top-level module instead of re-resolving it.
- `LilaModuleSystem.compileFiles` loads/builds the snapshot once per stdlib content snapshot and validates it against the current tree (falling back to full resolution on mismatch, user files under stdlib root, multiple stdlib top-level modules, or snapshot build errors).
- Fixed stdlib snapshot identity to hash only visible stdlib files (respecting `skippingPaths`), so skipped/overridden stdlib files produce distinct snapshot IDs.
- Added LRU bucket + hit/miss/entry stats (`stdlibResolutionHits/Misses/Entries`).
- Pass 1 module-tree construction still runs per compile; narrowed the debt entry in `docs/CODE_HEALTH.md`.

### 3. Disk persistence (`LilaDiskCache.swift`, `LilaCachePersistence.swift`)
- Added synthesized `Codable` conformance across the cache-reachable AST/type/checker model types (custom single-value Codable for `LilaEffectSet`; `LilaCompileError` remains non-Codable) and explicit compact Codable for `LilaCachedCheckDelta` (entries with strictness errors are not persisted).
- Added `LilaDiskCacheStore`: versioned directories `v<diskFormatVersion>/<tier>/<hash>.cache`; envelopes include disk/schema version, tier, full key, payload checksum; invalid/corrupt/wrong-version entries are removed and treated as misses; atomic writes; best-effort LRU pruning by modification time with entry/byte budgets.
- Wired disk fallback/store for stdlib header, stdlib declaration, type specialization, and function specialization entries. Memory hits avoid disk I/O; disk I/O happens outside cache lock; decoded entries repopulate the memory LRU.
- Config: `LILA_CACHE_DIR`, platform cache default, `LILA_DISABLE_DISK_CACHE`, `LILA_DISK_CACHE_MAX_ENTRIES`, `LILA_DISK_CACHE_MAX_BYTES`; test/debug API `setDiskCacheDirectory`, `currentDiskCacheDirectory`, `clearDiskCache`.
- Stdlib module-resolution snapshot remains memory-only (noted in `docs/CODE_HEALTH.md`).

### 4. User-defined specialization caching (`LilaStructuralFingerprint.swift`)
- Added deterministic reflection-based structural fingerprints (`LilaStableFingerprint.encode/hash`): stable field/enum encoding, sorted sets/dictionaries, float bit patterns.
- Added memoized structural dependency keys for user nominal declarations, typespecs, and generic function declarations, covering transitive nominal/typespec/function dependencies, typespec constraints, method/body content, and cycle rejection (returns cache miss/skip).
- Replaced closed-world stdlib-only gate in `typeSpecializationKey` and `functionSpecializationKey` with structural keys over base declarations, type arguments, parameter/return types, call-site invocation descriptors (including target function definitions), and annotations (full annotation fingerprint).
- Added `ProgramCheckState` fingerprint memo/visiting state; recorded skipped-specialization stats.
- Tests verify user-defined `Box<T>`/`identity<T>` cache hits and structural invalidation when definitions change under the same canonical names.

### 5. Observability and LRU/eviction
- Replaced cache dictionaries with a token `LilaCacheLRUStore` per bucket with access-stamp LRU eviction and capacity configuration (`LILA_CACHE_MAX_ENTRIES`, default 2048; `setMaxEntries`).
- Extended `LilaCompilationCache.Stats`/`formatStats` with stdlib-resolution hits/misses/entries, IR hits/misses/entries, disk hits/misses/corruption/write-failures/evictions, and per-bucket counts.
- Added `LILA_CACHE_STATS=1` atexit stats dump; updated `LilaBench` output/JSON with new stats.
- Tests cover LRU eviction boundedness/correctness, disk persistence across memory reset, corruption recovery, disabled bypass, module-resolution snapshot reuse, IR cache hits, and warm/cold byte-identical IR/bytecode/C.

## Remaining debts / further improvement ideas

- Declaration-level relocatable `PortableIRChunk` linker (the current IR cache is whole-module and only benefits repeated identical compilations).
- Freeze Pass 1 stdlib module-tree prefix/open-scope/reexport state to remove the remaining per-compile stdlib tree construction cost; make the resolution snapshot `Codable` and persist it to disk.
- Replace spread-out synthesized `Codable` conformances with dedicated cache DTOs (or a codegen/versioning layer) so adding an AST case cannot silently break old cache entries; use a stronger hash (SHA-256/xxHash) for disk filenames/checksums instead of FNV-64.
- Cache pure comptime evaluation results separately, and cache per-function IR/bytecode plus C backend artifacts for `lila build`.
- Reduce cold-miss snapshot overhead by replacing whole-state snapshot capture in `LilaCheckStateSnapshot` with journaled/targeted delta recording; persist structural fingerprints by content hash.
- CLI `lila cache stats|clear`, cache-aware REPL incremental turns, and repairing the five outdated `Examples/` files so the full example corpus can be benchmarked.

## Verification

- `swift build --build-tests`: **0 warnings**.
- Full debug `swift test` with `LILA_DISABLE_DISK_CACHE=1` (clean in-memory measurement): **951 tests, 0 failures** in **363.99s / 6m6.3s** real. Previous cache version was 8m52.8s; pre-cache baseline was 15m11.1s.
- Extended cache tests: 10 tests passed (user structural fingerprints + invalidation, disk persistence across memory reset, corruption recovery, disabled-cache no-disk-write, LRU eviction, module-resolution snapshot reuse, IR cache hits, warm IR/bytecode/C byte-identity, build-mode keying, stdlib content invalidation).
- Targeted regression classes (cache + modules + strictness + stdlib + standard library + comptime control flow): 94 tests, 0 failures.
- Benchmarks (`LILA_DISABLE_DISK_CACHE=1`, debug build, identical digests):
  - Examples `check`: cache off 6774.48 ms vs cache on 2631.30 ms (~2.6x faster).
  - Examples `resolve` (Pass 1 + frozen Pass 2 snapshot): 3463.00 ms → 1552.07 ms (~2.2x faster).
  - Examples `ir`: 6967.99 ms → 2708.30 ms (~2.6x faster; 18/18 IR module hits after preflight).
  - Hot-generics `check`: 15429.40 ms → 2603.97 ms (~5.9x faster).
  - Cross-process disk smoke (`LILA_CACHE_DIR` temp dir, two CLI processes): second process recorded `disk_hits=3` (stdlib header/decl/function entries loaded from disk with 0 corruptions).
