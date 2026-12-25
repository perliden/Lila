# Incremental Compilation / Intermediate-Step Caching

## Original Request

Implement incremental compilation / caching of intermediate compiler steps using a three-tier model:

- **Tier 1 — Front-end stdlib cache (100% cacheable upfront):** Parsed ASTs with SourceSpans, declaration headers (struct, object, union, typespec, alias, fn signatures), and the read-only module/open lookup index.
- **Tier 2 — Concrete stdlib cache (cacheable per build config):** Fully checked and lowered chunks for non-generic stdlib functions that have no comptime parameters, keyed by build flags such as debug/release and target OS.
- **Tier 3 — Specialization cache (populated lazily across runs):** Memoized monomorphized + ComptimeElaborator-pruned chunks for `(decl, concreteTypeArgs, comptimeArgValues, buildConfig)`, with high reuse for `Array<Int>`, `String`, `Channel<Int>`, and `Pipe<Int>` across the test suite.

Two traps called out explicitly:

1. Mutable compiler state leaking across cached runs (`ComptimeVMHost`, `LilaTypeEnv`, `IRLayoutTable` must not be shared mutably or cross-contaminate diagnostics/layouts).
2. Cached entries in Tiers 1–3 must be immutable and self-contained (no shared mutable type tables or in-place AST rewriting).

The user also asked for a benchmark plan, suggesting measuring compile time for the test suite and the `Examples/` files.

## Clarifications Resolved

- Primary target is **in-process reuse**, mainly to speed up the test suite. Disk cache is deferred to later work.
- Tier 3 is initially restricted to **closed-world stdlib specializations**; user-defined generic declarations are not cached yet.
- **Do prerequisite refactors first** (including any other cache-enabling refactors discovered), rather than working around messy coupling.
- Fold the benchmark plan into the written plan.
