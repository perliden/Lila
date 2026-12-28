# Performance Plan Follow-Up (2026-12-28)

## Original user request

> I have an idea to improve test suite time. What if the compiler saves in a big
> list used generics such as Array<int> and perhaps everything used by the test
> suite and also specialized comp time branches. And for subsequent runs the
> whole std lib will be compiled in one go with all those specializations before
> the tests run. So then a lot of caching and checking and so on overhead would
> be reduced. So longer time before the first test begins running, but after
> that all of them faster.
> If a few tests need to redone after code updates applied then those could be
> using the cache mechanism and adding entries as used.
> Would this be feasible?

Follow-up:

> First investigate if collecting a list of specializations used at least twice
> and then pre compiling the std lib with that would make any difference
> roughly according to the plan above.
> Then go ahead and churn through the items performance plan. After each change
> benchmark total test time if it has increased or decreased.

## Investigation conclusion

Per-key cache diagnostics across a full test run showed 3,971 distinct
stdlib declaration/type/function specialization keys: 2,617 were looked up
exactly once and 1,354 were reused. Repeated entries were already hitting the
in-process cache (declarations: 79,561 lookups / 78,252 hits; types: 10,889 /
8,776; functions: 3,359 / 1,889). Precompiling reused specializations in a
serial process would only move the same first computation earlier, not remove
it, and precompiling one-use entries would add work. The real anomalies were
921 extra misses (338 declaration, 421 type, 162 function) caused by a
destructive cache-eviction test wiping the shared process cache mid-suite. The
fix was to isolate that test's cache pressure, not to add a prelude list.

## Implemented changes

1. Stdlib comptime declaration cache keys now use canonical declaration name +
   snapshot/build/strictness configuration + specialization context instead of
   hashing the full AST on every compile. Selector keys use canonical
   `LilaType.mangledName` instead of reflection hashing of the type.
2. `LilaCBackend.compileToBinary` caches the compiled `lila_runtime.c` object
   keyed by runtime source/header contents, compiler, target platform, and C
   flags, reusing it across builds.
3. Moved the shared-cache LRU eviction test into a class that runs after the
   rest of the suite on Linux, preventing it from evicting all shared stdlib
   declarations/specializations mid-run.

Lazy `exportReflectMetadata()` was prototyped as a fourth change but produced
no measurable test-suite improvement (364.75 s vs 363.79 s) and was reverted.

## Benchmark results (full debug `swift test`, 1086 tests, 0 failures each)

| Change | Wall |
|---|---:|
| Baseline | 410.00 s |
| 1. Comptime cache keying | 374.05 s (with `LILA_PROFILE=1`) |
| 2. Cached runtime object | 363.79 s |
| 3. Lazy reflect metadata (reverted) | 364.75 s |
| 4. Eviction test isolation | **339.22 s** |

Net: 410.00 s → 339.22 s (−70.78 s, −17.3%).
