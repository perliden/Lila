# Compiler Performance Phase 1 Follow-Up (2026-12-26)

## User Requests

1. > Focus is performance improvements. In docs is documentation about parallellising the compiler, but i want to explore other performance factors first.
   > Can some swift datastructures be changed or optimized? Are there micro optimizations that can be done? Is there some other performance bottleneck that limits raw compilation speed?
   > Also investigate the lila code, especially the slow tests. Can some of them be optimized?
   > Investigate and come up with a comprehensive plan.
2. > First fetch latest code from github.
3. > Ok, good work. Fetch the latest commits and then proceed to implement phase 1. If applicable also fix issues CODE_HEALTH.MD if they can contribute to better speed.
4. > After that is done, investigate if compilation time can be reduced by reordering tests. I think mainly about those that flush the cache, that they should be either in the end or at the beginning. Also investigate if so many cache flushing tests are needed, or if some of them can be dropped and mostly the same test coverage is still reached.

## Clarifications / Outcomes

- Fetched `origin/main` through `2d8e740` (Swift build-time optimizations and checked/saturating conversions + `@allow(...)`).
- Implemented the Phase 1 frontend/cache optimizations:
  - Non-materializing `LilaOverlayDictionary` APIs and removal of hot `.dictionary` copies.
  - Compact type-query memo keys, primitive predicate fast paths, predicate memoization, abstract generic projection caching, and type-name hoisting.
  - Fast disk payload checksum plus optimized SHA-256 compression, reduced disk-copy work, and deferred prune scans.
  - Skip full stdlib header snapshot builds for tiny cold programs while still reusing existing snapshots.
- Investigated both compiler-speed `[Debt]` entries in `docs/CODE_HEALTH.md` (reachable-only comptime selector lowering and declaration-granular deferred comptime tracking for stdlib pruning). Both were prototyped and reverted: reachable-only lowering dropped monomorphized/function-alias declarations needed by the comptime VM, and declaration-granular pruning dropped reachable stdlib declarations whose reference closure is incomplete; both remain documented as open debts pending a safer dependency-closure/incremental-VM design.
- Added `LilaCompilationCache.resetUserCaches()` preserving immutable stdlib-derived caches; updated cache tests to use it except tests that specifically validate stdlib disk persistence/corruption.
- Full debug `swift test --skip-build`: 1023 tests, 0 failures (331.127 s).
- Investigated test ordering and cache-flushing test redundancy. XCTest discovery/execution order on Linux is alphabetical by class and method; after preserving stdlib caches, only full-reset disk persistence/corruption tests clear stdlib caches, so reordering is no longer necessary for meaningful speedup and the remaining full-reset tests cover distinct recovery paths.
