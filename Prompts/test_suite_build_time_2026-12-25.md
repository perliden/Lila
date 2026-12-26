# Prompt — Test-suite / compiler build-time investigation (2026-12-25)

User request:

> Please investigate if anything can be done to reduce the build time of the
> compiler? Main reason is to try to reduce the time the test suite takes.

## Investigation and decisions

- Measured Swift compiler-source build time separately from test execution:
  a full rebuild of the compiler/CLI/Bench sources took ~21 s wall on 12 cores
  (105.8 s CPU), rebuilding only tests after test-file edits took ~2.5 s (8.8 s
  when 67 test files changed), and no-op builds took ~0.5–1.5 s. The full debug
  test suite took 641.8 s internal / 10m44s wall on the baseline run, so Swift
  source-build time was not the dominant cost.
- Profiled test-suite execution and found three large per-compile costs:
  - duplicate whole-program lowered-content identity computation
    (`LilaLoweredProgramIdentity` was computed once by `lowerProgram` and again
    by the runtime/bytecode path); reflection-based hashing was also slow in
    debug,
  - `comptime` evaluation pass rewriting/re-scanning every cached stdlib
    object/union declaration on every compile,
  - IR chunk planning fingerprinting every stdlib declaration and dependency
    graph on every compile, plus O(n²) module function-name scans in chunk
    validation/linking.
- Measured that the persistent disk cache (multi-MB binary-plist DTOs for
  checked programs/IR/bytecode/parsed files) was inflating test-suite time and
  leaking stale test behavior across runs (including a baseline LRU-test
  failure); kept the test suite memory-only by default while preserving
  explicit disk-cache tests via their temporary cache directories. Added
  `LILA_TEST_USE_DISK_CACHE=1` as an opt-in for comparison/benchmark runs.
- Implemented targeted compiler cold-path optimizations:
  - single lazily-materialized lowered-program identity using a direct
    streaming SHA-256 encoder (no `Mirror` reflection for statements) and
    reuse of cached stdlib declaration digests, with a precomputed identity
    threaded into `LilaIRLowerer.lowerProgram` from runtime/C-backend/benchmark
    callers,
  - cached per-declaration IR chunk plan digests/references keyed by stdlib
    snapshot/build key/kind/name; dependency fingerprints now use compact
    SHA-256 digests instead of full encoded AST strings,
  - shared module function-name candidate maps across chunk validation/linking
    and incremental maintenance while lowering, removing repeated full-module
    scans and linear chunk-unit lookups,
  - per-statement comptime rewrite skip for statements with no comptime
    constructs, memoized transitive comptime-only type predicate, and
    skipped rewriting of unchanged object/union declarations.
- Updated `Scripts/bench.sh test-suite` with `memory` (default), `disk`, and
  `cache-off` modes; `cache-on` remains accepted as an alias for in-memory mode.
- No language syntax, semantics, or user-facing diagnostics changed, so the
  living language docs were not modified. Remaining findings were recorded in
  `docs/CODE_HEALTH.md`.
