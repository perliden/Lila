# Compiler Performance Optimization — Phases 2 and 3

## Request

After Phase 0/1 were committed (commit `bd4bf20`), implement Phases 2 and 3
from the compiler performance plan.

## Scope / decisions

- Phase 2 implemented items: frozen-stdlib open-tracker skip, trusted frozen
  stdlib public-signature verification skip, prefix-set lowered-origin lookup,
  IR chunk planner skip of non-stdlib statement fingerprinting, and
  speculative `take`/`mut` prefix-parse gating.
- Phase 3 implemented core: whole-program `CheckedProgram` cache (memory + disk
  via dedicated lowered-program/checked-program DTOs, host-sensitive gate,
  stats), parsed-file cache (memory + disk DTO with size threshold), and
  cross-process/disk correctness tests.
- Remaining optimization items are recorded in `docs/COMPILER_PERFORMANCE_PLAN.md`
  under Phase 2/3 residual backlog and Phase 4.
