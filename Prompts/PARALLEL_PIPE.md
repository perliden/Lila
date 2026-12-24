# Specification: Streaming Parallel Pipelines (`std.parallel.pipe`)

**Status:** Implementation-ready specification (reconciled against `LANGUAGE_REFERENCE.md` §1–§14, `std.channels.mpmc`, Body-Level `comptime if` and `comptime match`, Labeled Function Arguments & Default Parameters)
**Module:** `std.parallel.pipe` (submodule of `std.parallel`, avoiding collision with future `std.parallel.collect(take pending)` and complementing future non-ambient `std.parallel.batch`)
**Effect Class:** Ambient streaming concurrency (`@sideEffects(Channels, Threads, Blocking)` for default compute stages/sources/terminals; `@sideEffects(Outside, Concurrency, Blocking)` for opt-in I/O stages and edge sinks).

## Clarifications Resolved Before Implementation

1. **Standalone module:** Implement `std.parallel.pipe` standalone under `LilaStandardLibrary/std/parallel/pipe/pipe.lila`. Sibling modules (`std.parallel.batch`, `std.parallel.offload`, `std.parallel.collect`) are future planned features and should be framed as such in docs.
2. **Both backends:** Implement `PipeControl`, trap-capturing worker spawn, abortable `recv`, `onLastReceiverDrop`, and the ZST-safe O(1) FIFO array move-drain helper for **both** `LilaVM` and the C11 backend (`LilaCBackend` + `Runtime/C/lila_runtime.{h,c}`).
3. **`PipeControl` representation & internal channel hooks:**
   - Model `control` using a compiler-internal opaque handle `__PipeControlHandle` wrapped in `fileprivate object PipeControl`, stored inside `Pipe<T>` as `Optional<single mut ptr PipeControl>` (matching `__ChannelHandle<T>` and preserving destructive `take up.control`).
   - Keep abortable `recv` and `onLastReceiverDrop` strictly internal to `std.parallel.pipe` (not exposed on `std.channels.mpmc`).
4. **`Sync` exclusion:** Refactor `std.internal.checkTypeTransferable` to accept an internal `allowSync` flag and expose `std.internal.checkTypeTransferableNoSync` so `std.threads` and `std.channels` keep accepting `sync (const | mut) ptr` while `std.parallel.pipe` rejects `Void` and `sync (const | mut) ptr` in v1.
5. **Minor edge-case semantics:**
   - `takeN(count: 0)` cancels immediately, joins workers, discards any trap, and returns `[]`.
   - `rebatch` silently skips `PipeEnvelope.Empty` tombstones.
   - `toReceiver` discards upstream traps silently after cancelling and closing the returned receiver (matching `Pipe<T>.deinit`).
6. **Indirect `take` calls:** `f(take item)` works through existing `paramAccessMode` rules for first-class function parameters whose parameter type is `single (const | mut) ptr U`.

## Summary of Design

- Vertical streaming pipeline: long-lived worker threads connected by bounded `std.channels.mpmc` channels carrying `PipeEnvelope<T>` (`Single(seq, value) | Batch(seq, items) | Empty(seq)`).
- Public API:
  - Sources: `from<T>(take items, buffer := 64, batchSize := 0)`, `fromReceiver<T>(take rx, buffer := 64)`
  - Default middle stages (`@sideEffects(Channels, Threads, Blocking)`, `@sideEffects(Contained)` callbacks): `stage`, `stageWith`, `filterMap`, `flatMap`, `rebatch`
  - Opt-in I/O middle stage (`@sideEffects(Outside, Concurrency, Blocking)`, `@forbidSideEffects(Globals)` callback): `stageIO`
  - Terminals: `collect`, `takeN`, `forEach`, `toReceiver`
- Cancellation & trap propagation: `PipeControl` maintains a cancellation flag, registered internal channel cores, abort waiter list, first worker trap slot, and sink trap slot. Terminals drain/join all workers and deterministically re-raise captured traps on the calling thread; abandoned `Pipe<T>.deinit` cancels, joins, drains aborted channels, and discards worker traps.
- Auto micro-batching: `batchSize == 0` selects `512` for non-`String` `Copyable` primitives via body-level `comptime if`, and `1` otherwise.
- Non-copyable values & ZSTs: `single (const | mut) ptr` transfers via `take`; non-copyable non-pointer values (e.g., ZSTs with `deinit`, tuples holding `single ptr`) transport exclusively in `Batch` packets via O(1) `__pipeArrayTakeAt` / `__pipeOptionalPush` / `__pipeRecvAbortablePush`.
- Bounded-window ordering (`ordered: true`, `workers > 1`): sequencer + credit channel (`window = max(buffer, workers * 2)`) + worker pool + reorderer using `Empty` tombstones for zero-output `filterMap`/`flatMap` envelopes.
