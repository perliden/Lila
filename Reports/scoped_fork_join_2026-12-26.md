# Scoped Fork-Join (`std.parallel.scopedJoin2–4` / `scopedRun2–4`)

Prompt: `Prompts/scoped_fork_join_2026-12-26.md`

## Implementation

- Added `scopedJoin2`–`scopedJoin4` and `scopedRun2`–`scopedRun4` to `LilaStandardLibrary/std/parallel/parallel.lila`.
  - Scoped capture validation permits recursive local borrow provenance while still rejecting nested handles, `sync` pointers, capturing closures, exposed links, and ambient transitive `deinit` effects.
  - Return validation requires non-`Void` `Escapable` values for `scopedJoin*`.
  - Sealed isolated roots are accepted as one lock root; explicit/internal link captures remain rejected.
  - Runtime implementation reuses the existing non-ambient `offload`/inline/wait/pending-drop primitives and preserves unconditional join, first-trap priority, reverse result cleanup, and bounded-pool fallback.
- Preserved capture lock modes when taking an `Invocation` handle (`PointerConversionAndCalls.swift` / `PointerTypeValidation.swift`), allowing shared-read sibling invocations without weakening overlapping-write rejection.
- Fixed split provenance for local slice parameters: destructuring now decides field splitting from merged unique roots, so `let (var left, var right) := slice.splitAtMut(...)` retains field-disjoint sibling origins on parameters as well as locals.
- Fixed deferred mutable captures of addressable locals: invocation arguments now retain a mutable borrow instead of boxing a snapshot, so `invocation bump(mut x)` and scoped mutable calls update the caller's variable. The lowerer also aliases addressable local `mut` arguments directly.
- Hardened VM concurrent execution for disjoint local captures:
  - `VMRegisterFile` uses immutable per-register slots; normal VM register accesses stay lock-free, while only cross-task local-borrow pointer accesses synchronize on the borrowed slot.
  - VM buffers carry a shared `VMBufferIdentity` used to serialize read-modify-write operations per buffer instead of through a process-wide lock; disjoint buffers proceed independently and buffer value semantics are preserved.
- Added scoped fork-join tests covering recursive split mutation, shared reads in Pure functions, distinct locals, pre-bound invocations, two/three/four arities, trap priority, synchronized objects, `comptime`, overlapping borrow rejection, Pure parameter mutation, forbidden returns, nested handles, sync pointers, and ambient `deinit`.

## Documentation

- Updated `docs/LANGUAGE_REFERENCE.md`, `docs/language/PARALLEL.md`, `docs/language/STANDARD_LIBRARY.md`, and `docs/language/INVOCATIONS_AND_THREADS.md`.

## Verification

- `swift build --build-tests`: succeeded with 0 warnings.
- Focused scoped fork-join tests, existing `LilaParallelTests`, and `LilaConcurrencyTests`: passed.
- Full debug (`-Onone`) `swift test` suite: 1031 tests passed, 0 failures.
