# C Code Generation — Stages 0b, 1, 2a, and 2b

## Original Request

Implement Stages 0b, 1, 2a, and 2b of `docs/C_CODEGEN_PLAN.md`:

- **Stage 0b:** C backend architecture, `Runtime/C/lila_runtime.h` & `lila_runtime.c` (C11 ABI, `LilaUnit`, `LilaString`, `LilaBuffer`, `LilaClosure`, `LilaBoxHeader`, `LilaCellHeader`, `LilaRegion`), deterministic C mangling, `LilaCBackend` driver, `lila emit-c` / `lila build` CLI subcommands, and the `__Buffer<T>` COW audit.
- **Stage 1:** Minimal core C codegen (types/layouts, ZST normalization, CFG basic blocks, checked arithmetic/shifts/conversions with full VM trap parity, closures & cells, `Ref<T>`, globals & `initGroupID`, `lila_panic`, minimal console I/O, synthesized `lila_fmt_*`/`lila_eq_*`) + differential test harness against `LilaVM`.
- **Stage 2a:** Ownership, `single (const | mut) ptr`, `dropValue`/`dropIfLive`, `T_deinit(T*)` + reverse-order field drops, synthesized union `T_drop(T*)`, `view`/`mut` borrows, `multiple const ptr` atomic RC + `single -> multiple const` conversion, atomic RC for `String`/`captureCell`/`closure`, and `isolated object` + `LilaRegion` arena teardown.
- **Stage 2b:** Shadow-root stack (emitted only in functions with locals that may reach region slots) + generated per-type `trace` helpers for per-region mark-and-sweep GC.

## Approved Design Decisions

1. **ARC reclamation:** Design refcounted C runtime layouts in Step 0b/1; wire full atomic `retain`/`release` in Step 2.
2. **`isolated object` regions:** Chunked arena reclamation on drop in Step 2a, followed by shadow-root stack + mark-and-sweep GC in Step 2b.
3. **Trap / panic behavior (v1):** Print diagnostic message to `stderr` and terminate with `exit(1)` (abort semantics).
4. **CLI & runtime packaging:** `lila emit-c` and `lila build [-o <out>] [--cc=<compiler>]` on `LilaCLI`, with runtime C files in `Runtime/C/`.
5. **COW investigation:** Document and audit whether `__Buffer<T>` COW is truly needed before locking Step 3a.
