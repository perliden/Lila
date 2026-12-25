# Compiler Performance Optimization — Phases 0 and 1

## Request

Implement all of Phase 0 and Phase 1 from the compiler performance plan, and save
the remaining plan in a file under `docs/`.

## Scope / clarifications resolved during implementation

- Phase 0: opt-in phase profiling, extended benchmark harness/corpora/options,
  CLI timing flag, benchmark scripts, and memory reporting.
- Phase 1: streaming hashing and lazy lowered-program identities, comptime no-op
  short-circuit, cached stdlib metadata/environment reuse/lazy stdlib parsing,
  source-span/signature/parser hot-path fixes, and in-memory/disk cache hygiene.
- Preserve all existing diagnostics, spans, deterministic output, and cache
  correctness guarantees; bump cache schema/disk format versions for the new
  disk header layout.
- Remaining work (Phases 2–4) is recorded in `docs/COMPILER_PERFORMANCE_PLAN.md`;
  defer findings discovered during implementation were logged in
  `docs/CODE_HEALTH.md`.
