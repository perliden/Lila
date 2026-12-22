# Prompt Archive: C Codegen Stages 3a, 3b, and 4

**Date:** 2026-12-22

## User Request

> Ok, go ahead and and fix that and implement all the rest of the stages!

## Context & Scope

Following completion of Stages 0b, 1, 2a, and 2b (`Reports/c_codegen_stages_0b_to_2b_2026-12-22.md`), this request authorized:

1. Fixing the `std.collections` `__bufSet`/`__bufClear` self-copies discovered during the Stage 0b COW audit (`set.lila`, `map.lila`, `deque.lila`) to use in-place `__bufSetMut`/`__bufClearMut`.
2. Implementing **Stage 3a** (full atomic-RC + COW `__Buffer<T>`, Unicode-scalar `String` ops, float parsing, all 24 `std.math` ops, SplitMix64 PRNG, `readLine`, and extended `lila_fmt_*`/`lila_eq_*` for buffer-backed collections and `StringSlice`).
3. Implementing **Stage 3b** (POSIX `std.fs`, `std.env`, `std.time`, and `std.random` behind `Runtime/C/lila_runtime.h`).
4. Implementing **Stage 4** (1:1 pthreads concurrency: global lock, `synchronized object` recursive monitors + `fields_lock`, `Invocation<R>` + unconsumed payload drop, `LiThreadHandle<R>` + detached orphan-result cleanup, and `std.channels` OneShot/SPSC/MPSC with FIFO drain outside the channel lock).
5. Adding differential VM-vs-C and native concurrency tests in `Tests/LilaCBackendTests.swift` and verifying all gates pass with zero warnings.
