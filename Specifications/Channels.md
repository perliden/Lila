# LILA Channels Specification (`std.channels`, v1)

**Status:** Implementation-ready specification (v1)  
**Module:** `std.channels` (with lowercase submodules `std.channels.oneshot`, `std.channels.channel`, and `std.channels.mpsc`; result unions and endpoint types are re-exported from `std.channels`, and **not** auto-exported in `std.prelude`)  
**Dependencies:** 4-domain side-effect lattice (`Channels`, `Channels.Send`, `Channels.Recv`, `Blocking`, `Contained`, `Pure`), tuples & fresh rvalue tuple destructuring (`let (tx, rx) := ...`), Milestone 1 pointer/borrow rules, `std.threads`, `sync (const | mut) ptr T`, statement-only `match`, and Level 1 pure-read conditions.  
**Scope (v1):** Split-endpoint, ownership-safe channels across three distinct topologies—`OneShot` (`OneShotSender<T>`/`OneShotReceiver<T>`), 1:1 SPSC (`Sender<T>`/`Receiver<T>`), and N:1 MPSC (`MpscSender<T>`/`MpscReceiver<T>`)—with bounded/rendezvous buffering, payload-returning send failures, deterministic `deinit` closing, FIFO wakeup and cooperative cancellation, compile-time transferability checks, and effect-enforced monitor deadlock separation.  
**Out of Scope (Future):** `select` multiplexing, `MpmcChannel<T>`, unbounded channels, timed operations (`sendTimeout`/`recvTimeout`), `Iterator<T>` conformance on `Receiver<T>`/`MpscReceiver<T>`, `isClosed()`/`close*` helpers on `OneShot` endpoints, static type members, and M:N `LilaTask*` C scheduler parking (prepared for behind `lila_runtime.h`).

---

## 1. Design Principles & Role Separation
* **Non-overlapping concurrency primitives:** `synchronized object` (`sync (const | mut) ptr T`) handles small, synchronous, non-blocking in-memory shared state (counters, flags, small caches). `std.channels` handles message passing, fan-in logging, worker pipelines, request/reply, and cross-thread ownership handoff of `single (const | mut) ptr` and `isolated object` graphs.
* **Explicit topology in types:** Matching LILA's `single` vs. `multiple` split, 1:1 (`std.channels.channel` — `Sender<T>`/`Receiver<T>`) and N:1 (`std.channels.mpsc` — `MpscSender<T>`/`MpscReceiver<T>`) are distinct types. Non-cloneable 1:1 senders make the "forgot to drop the original sender" hang structurally impossible on 1:1 pipelines.
* **Uniform `single mut ptr` endpoint handles:** Under LILA's pointer-only `take` rule, ordinary `deinit` values stay pinned to their declaring scope. All channel endpoints are therefore returned and transferred as `single mut ptr` handles (`single mut ptr Sender<T>`, `single mut ptr Receiver<T>`, etc.), making `take`, `std.threads.launch`, `Optional<single mut ptr ...>`, and embedding endpoints inside request unions work with zero special-case value-move rules.
* **No lost payloads:** Failed sends (`Disconnected` or `Full`) always return the unsent `T` back to the caller so non-copyable resources (`single mut ptr`) can be retried, logged, or cleaned up explicitly instead of being silently dropped.

---

## 2. Result Unions

Dedicated generic result unions live in `std.channels` (not auto-exported in `std.prelude`) so channel outcomes remain unambiguous even when `T` itself is `Optional<U>` or `Result<U, E>`:

```lila
@sideEffects(Pure)
public union SendResult<T> =
    | Sent
    | Disconnected(value: T) {
    public fn isSent() -> Bool { ... }
    public fn isDisconnected() -> Bool { ... }
}

@sideEffects(Pure)
public union TrySendResult<T> =
    | Sent
    | Full(value: T)
    | Disconnected(value: T) {
    public fn isSent() -> Bool { ... }
    public fn isFull() -> Bool { ... }
    public fn isDisconnected() -> Bool { ... }
}

@sideEffects(Pure)
public union RecvResult<T> =
    | Value(value: T)
    | Closed {
    public fn isValue() -> Bool { ... }
    public fn isClosed() -> Bool { ... }
}

@sideEffects(Pure)
public union TryRecvResult<T> =
    | Value(value: T)
    | Empty
    | Closed {
    public fn isValue() -> Bool { ... }
    public fn isEmpty() -> Bool { ... }
    public fn isClosed() -> Bool { ... }
}
```

**Helper predicates** (read-only `@sideEffects(Pure)` `public fn` methods on the unions, usable on non-copyable payloads and in Level 1 pure-read `if` / `match` guard conditions):
* `SendResult<T>`: `isSent() -> Bool`, `isDisconnected() -> Bool`
* `TrySendResult<T>`: `isSent() -> Bool`, `isFull() -> Bool`, `isDisconnected() -> Bool`
* `RecvResult<T>`: `isValue() -> Bool`, `isClosed() -> Bool`
* `TryRecvResult<T>`: `isValue() -> Bool`, `isEmpty() -> Bool`, `isClosed() -> Bool`

*(Variant scoping note: Qualified forms like `SendResult.Disconnected(v)` and `RecvResult.Value(v)` are always valid; unqualified arm patterns resolve against the matched scrutinee's union type under LILA's statement-only `match` rules.)*

---

## 3. Channel Families, Module Layout & API Surface

Following `Specifications/MODULES.md`'s `lowercase_snake_case` naming rules (and because LILA does not yet support static type members), factory and consuming free functions live in lowercase submodules under `std.channels`, while `std.channels` defines the 4 result unions and `public open` re-exports all 6 endpoint types:

```text
LilaStandardLibrary/std/channels/
    results.lila          // module std.channels (result unions + public open endpoint re-exports)
    oneshot/
        oneshot.lila      // module std.channels.oneshot
    channel/
        channel.lila      // module std.channels.channel
    mpsc/
        mpsc.lila         // module std.channels.mpsc
```

Idiomatic caller import:

```lila
open std.channels {
    oneshot, channel, mpsc,
    SendResult, TrySendResult, RecvResult, TryRecvResult,
    OneShotSender, OneShotReceiver,
    Sender, Receiver,
    MpscSender, MpscReceiver
}

let (tx, rx) := channel.bounded<Int>(4)
```

All channel constructors declare `@sideEffects(Channels)`. Blocking send/receive operations compose `@sideEffects(Channels.Send, Blocking)` / `@sideEffects(Channels.Recv, Blocking)`. All non-blocking send-side and receive-side operations, queries, explicit close functions, and endpoint `deinit` blocks declare `@sideEffects(Channels.Send)` or `@sideEffects(Channels.Recv)` respectively (see §6).

### 3.1 `std.channels.oneshot` (`OneShotSender<T>`, `OneShotReceiver<T>`)
Used for request/reply envelopes (embedded inside command unions), initialization readiness signals, and fan-out/gather without joining threads. Backed by a single value slot and state flag with no ring buffer.

```lila
module std.channels.oneshot

// Construction
@sideEffects(Channels)
public fn create<T>() -> (single mut ptr OneShotSender<T>, single mut ptr OneShotReceiver<T>)

// Consuming operations (consume the endpoint via `take`; cannot be called twice)
@sideEffects(Channels.Send)
public fn send<T>(take tx: single mut ptr OneShotSender<T>, value: T) -> SendResult<T>

@sideEffects(Channels.Recv, Blocking)
public fn recv<T>(take rx: single mut ptr OneShotReceiver<T>) -> RecvResult<T>

@sideEffects(Channels.Send)
public object OneShotSender<T> {
    // private opaque handle
    @sideEffects(Channels.Send) deinit { ... }
}

@sideEffects(Channels.Recv)
public object OneShotReceiver<T> {
    // Non-blocking poll on receiver (does not consume `rx` on Empty).
    // On Value(v), transitions the slot to Spent; any later tryRecv/recv returns Closed.
    @sideEffects(Channels.Recv)
    public mutating fn tryRecv() -> TryRecvResult<T>

    @sideEffects(Channels.Recv) deinit { ... }
}
```

* **`oneshot.send` never blocks:** Writes `value` into the slot and wakes any waiting receiver (returning `Sent`), or if the receiver has already dropped, returns `Disconnected(value)` immediately.
* **Automatic unblock on drop:** If `OneShotSender<T>` drops without `oneshot.send` being called (e.g., on an early error return), its `deinit` marks the slot closed and wakes any thread blocked in `oneshot.recv` with `Closed`.
* **Unread value cleanup:** If `OneShotReceiver<T>` drops after a value was sent but before reading it, `deinit` deterministically destroys the unread `T` (running `T`'s `deinit` if present).
* **Minimal v1 surface:** `OneShotSender<T>` and `OneShotReceiver<T>` intentionally omit `isClosed()`, `closeSender`, and `closeReceiver` in v1 (drop the handle or let scope exit close it).

### 3.2 `std.channels.channel` (`Sender<T>`, `Receiver<T>` — 1:1 SPSC)
Used for producer → consumer pipelines and streaming stages. Neither `Sender<T>` nor `Receiver<T>` is cloneable.

```lila
module std.channels.channel

// Construction
// capacity > 0: bounded ring buffer; capacity == 0: unbuffered rendezvous; capacity < 0: runtime trap
@sideEffects(Channels)
public fn bounded<T>(capacity: Int) -> (single mut ptr Sender<T>, single mut ptr Receiver<T>)

@sideEffects(Channels)
public fn rendezvous<T>() -> (single mut ptr Sender<T>, single mut ptr Receiver<T>)

// Explicit early close (consumes handle via `take`, invoking `deinit` immediately)
@sideEffects(Channels.Send)
public fn closeSender<T>(take tx: single mut ptr Sender<T>)

@sideEffects(Channels.Recv)
public fn closeReceiver<T>(take rx: single mut ptr Receiver<T>)

@sideEffects(Channels.Send, Blocking)
public object Sender<T> {
    @sideEffects(Channels.Send, Blocking) public mutating fn send(value: T) -> SendResult<T>
    @sideEffects(Channels.Send)           public mutating fn trySend(value: T) -> TrySendResult<T>
    @sideEffects(Channels.Send)           public fn isClosed() -> Bool
    @sideEffects(Channels.Send)           deinit { ... }
}

@sideEffects(Channels.Recv, Blocking)
public object Receiver<T> {
    @sideEffects(Channels.Recv, Blocking) public mutating fn recv() -> RecvResult<T>
    @sideEffects(Channels.Recv)           public mutating fn tryRecv() -> TryRecvResult<T>
    @sideEffects(Channels.Recv)           public fn isClosed() -> Bool
    @sideEffects(Channels.Recv)           deinit { ... }
}
```

### 3.3 `std.channels.mpsc` (`MpscSender<T>`, `MpscReceiver<T>` — N:1 MPSC)
Used for multi-producer logging, worker pools reporting results to a collector, and command queues for stateful workers.

```lila
module std.channels.mpsc

// Construction
// capacity > 0: bounded ring buffer; capacity == 0: unbuffered rendezvous; capacity < 0: runtime trap
@sideEffects(Channels)
public fn bounded<T>(capacity: Int) -> (single mut ptr MpscSender<T>, single mut ptr MpscReceiver<T>)

@sideEffects(Channels)
public fn rendezvous<T>() -> (single mut ptr MpscSender<T>, single mut ptr MpscReceiver<T>)

// Batch-split safeguard: consumes original sender via `take`, leaving no stray handle in parent scope
@sideEffects(Channels.Send)
public fn split<T>(take tx: single mut ptr MpscSender<T>, count: Int) -> Array<single mut ptr MpscSender<T>>

// Explicit early close (consumes handle via `take`, invoking `deinit` immediately)
@sideEffects(Channels.Send)
public fn closeSender<T>(take tx: single mut ptr MpscSender<T>)

@sideEffects(Channels.Recv)
public fn closeReceiver<T>(take rx: single mut ptr MpscReceiver<T>)

@sideEffects(Channels.Send, Blocking)
public object MpscSender<T> {
    @sideEffects(Channels.Send, Blocking) public mutating fn send(value: T) -> SendResult<T>
    @sideEffects(Channels.Send)           public mutating fn trySend(value: T) -> TrySendResult<T>
    @sideEffects(Channels.Send)           public fn clone() -> single mut ptr MpscSender<T>   // Increments atomic sender refcount
    @sideEffects(Channels.Send)           public fn isClosed() -> Bool
    @sideEffects(Channels.Send)           deinit { ... }
}

@sideEffects(Channels.Recv, Blocking)
public object MpscReceiver<T> {
    @sideEffects(Channels.Recv, Blocking) public mutating fn recv() -> RecvResult<T>
    @sideEffects(Channels.Recv)           public mutating fn tryRecv() -> TryRecvResult<T>
    @sideEffects(Channels.Recv)           public fn isClosed() -> Bool
    @sideEffects(Channels.Recv)           deinit { ... }
}
```

* **`mpsc.split` contract:** Requires `count >= 0` (triggers a runtime trap if `count < 0`).
  * `count == 0`: consumes and drops `tx` (closing the channel if it was the last sender) and returns an empty `Array`.
  * `count == 1`: returns a 1-element `Array` containing `tx` without allocating an extra sender clone.
  * `count > 1`: returns an `Array` of `count` live `MpscSender<T>` handles (reusing `tx` plus `count - 1` clones, so `senderCount` increases by `count - 1` net).
* **No `Iterator<T>` in v1:** Neither `Receiver<T>` nor `MpscReceiver<T>` implements `Iterator<T>` in v1; consume items with an explicit `while` + `match rx.recv()` loop.

---

## 4. Closing, Drain, Buffering, Fairness & Cancellation Semantics

| Event | Channel State | Behavior |
| --- | --- | --- |
| **Last `Sender` / `MpscSender` drops** | Half-closed (send-closed) | Buffered items already in the queue **remain readable** in FIFO order via `recv()` / `tryRecv()`. Once the buffer is empty, `recv()` / `tryRecv()` wake and return `Closed`. |
| **`Receiver` / `MpscReceiver` drops** | Receive-closed | All remaining buffered items are **deterministically destroyed in FIFO order** (running `deinit` on each). All blocked or future `send()` / `trySend()` wake immediately and return `Disconnected(value)`. |
| **Rendezvous (`capacity == 0`)** | No buffer slots | `send` blocks until a matching `recv` arrives (or receiver closes). `trySend` succeeds only if a receiver is already parked waiting; otherwise returns `Full(value)`. `tryRecv` succeeds only if a sender is already parked waiting; otherwise returns `Empty`. |
| **FIFO waiter wakeup** | Contended (`MpscChannel` / rendezvous) | Blocked `MpscSender.send` waiters (and rendezvous waiters) wake strictly in FIFO arrival order when capacity opens or a receiver arrives. If the receiver drops while multiple senders are parked, all parked senders wake immediately with `Disconnected(value)`. |
| **Cooperative cancellation** | Fatal sibling `LiThread` error | If any `LiThread` encounters a fatal runtime error and `LilaThreadCoordinator` cancels sibling worker tasks, parked channel waiters (`send`, `recv`, `oneshot.recv`) wake immediately, remove themselves from waiter queues under lock, and abort cleanly without hanging or leaking waiters. |

---

## 5. Type System, Transferability & Ownership Rules

### 5.1 Element Transferability (`comptime` `reflect.*`)
Channel creation (`oneshot.create<T>`, `channel.bounded<T>`, `channel.rendezvous<T>`, `mpsc.bounded<T>`, `mpsc.rendezvous<T>`) validates `T` during compile-time evaluation (`comptime`) after generic monomorphization using the **shared recursive `checkTypeTransferable` predicate** reused with `std.threads.launch`:

```lila
comptime {
    checkTypeTransferable(reflect.typeOf(T), false, Array<String>())
}
```

* **Permitted `T`:** Copyable value types (primitives, `String`, structs, unions, objects, arrays/tuples of transferable types), `single (const | mut) ptr U` (including `single (const | mut) ptr` to an `isolated object` whose external fields are transferable, and channel endpoint handles themselves), `multiple const ptr U` (`U: Frozen`), `sync (const | mut) ptr U`, non-capturing function values whose effect set excludes `Globals`, and `Optional`/`Result`/`Array`/`FixedArray` of transferable types.
* **Rejected `T`:**
  * `view U`, `mut U`, any `local` composite (`Slice<U>`, `MutSlice<U>`, etc.)
  * Bare `isolated object` values, standalone `link U` (`ReflectPointerAccess.Isolated`)
  * `single const ptr Invocation<R>`, `single const ptr LiThreadHandle<R>`
  * **Types whose `deinit` (or transitively any contained field/variant's `deinit`) requires `Globals` (`Globals`, `Globals.Read`, or `Globals.Write`)** — prevents `Globals` effects from being smuggled onto worker threads or into `Receiver.deinit` cleanup.
  * **Capturing closures** (`single const ptr (...) -> R` and `view (...) -> R`), and any function type permitting `Globals`.
  * Future `@threadlocal` pointers, and any composite transitively containing any rejected type.
* *(Consistency note: The `Globals`-in-`deinit` and capturing-closure rejections apply consistently to both `std.threads.launch` and `std.channels` via the shared `checkTypeTransferable` helper.)*

### 5.2 Endpoint Ownership, Operations & Composite Rules
* **Resource (`deinit`) status:** All 6 endpoint types (`Sender`, `Receiver`, `MpscSender`, `MpscReceiver`, `OneShotSender`, `OneShotReceiver`) declare `deinit`—so they do **not** satisfy `NoDeinit` or `Frozen`. Consequently, they are automatically rejected inside `multiple const ptr`, `synchronized object` fields, `link T` `RegionHeap` nodes, and v1 closures.
* **No built-in equality or printing:** All 6 endpoint types reject built-in structural equality (`==` / `!=`) and `print` / `println` (matching `LiThreadHandle` and `Invocation`). Composites containing endpoint handles without custom overrides likewise reject built-in `==`/`!=` and printing.
* **Allowed in normal composites:** Unlike `sync (const | mut) ptr T`, `single mut ptr` channel endpoints are ordinary owned pointers and may freely live inside normal `struct`, `union`, `object`, `isolated object` (as unique `single mut ptr` fields), `Optional`, `Result`, and `Array`.
* **Transferring `T` at `send` call sites:** Follows LILA's standard generic parameter rule (matching `Array<T>.add(value: T)`): plain copyable values pass directly (`tx.send(42)`), fresh rvalues pass directly (`tx.send(Job(...))`), and `single (const | mut) ptr` variables require `take` (`tx.send(take job)`).
* **Level 1 pure-read conditions:** Because `send`, `trySend`, `recv`, and `tryRecv` are `mutating fn` (and `oneshot.send`, `oneshot.recv`, `mpsc.split`, `closeSender`, `closeReceiver` use `take`), they are automatically rejected inside `if` / `else if` / `match` guard / short-circuiting `and`/`or` RHS conditions—keeping channel actions on explicit statements (`let status := tx.send(take job); if status.isDisconnected() { ... }`). Non-mutating `isClosed()` and the `@sideEffects(Pure)` result predicates remain permitted in conditions.

---

## 6. Effects & Deadlock Prevention

Channels integrate directly into LILA's 4-domain effect lattice (`docs/LANGUAGE_REFERENCE.md` §9) with no special-case purity or monitor rules:

1. **Granular `Channels.*` + `Blocking` effect mapping:**

   | Operation | Declared Effects |
   | --- | --- |
   | `oneshot.create`, `channel.bounded`, `channel.rendezvous`, `mpsc.bounded`, `mpsc.rendezvous` | `@sideEffects(Channels)` |
   | `Sender.send`, `MpscSender.send` | `@sideEffects(Channels.Send, Blocking)` |
   | `Sender.trySend`, `MpscSender.trySend`, `oneshot.send`, `Sender.isClosed`, `MpscSender.isClosed`, `MpscSender.clone`, `mpsc.split`, `channel.closeSender`, `mpsc.closeSender`, `OneShotSender.deinit`, `Sender.deinit`, `MpscSender.deinit` | `@sideEffects(Channels.Send)` |
   | `Receiver.recv`, `MpscReceiver.recv`, `oneshot.recv` | `@sideEffects(Channels.Recv, Blocking)` |
   | `Receiver.tryRecv`, `MpscReceiver.tryRecv`, `OneShotReceiver.tryRecv`, `Receiver.isClosed`, `MpscReceiver.isClosed`, `channel.closeReceiver`, `mpsc.closeReceiver`, `OneShotReceiver.deinit`, `Receiver.deinit`, `MpscReceiver.deinit` | `@sideEffects(Channels.Recv)` |

   * Unannotated functions default to `@forbidSideEffects(Globals)` (`Outside, Concurrency, Blocking`), which includes `Channels` and `Blocking`, so ordinary worker code needs no annotation.
   * Functions marked `@sideEffects(Contained)` or `@sideEffects(Outside)` are statically guaranteed never to touch or block on a channel.
   * Functions marked `@sideEffects(Channels.Send)` or `@sideEffects(Channels.Recv)` can perform non-blocking send/receive ops without acquiring `Blocking`.

2. **`synchronized object` deadlock prevention (automatic):**
   * `synchronized object` defaults to `@sideEffects(Contained)` with hard ceiling `@forbidSideEffects(Globals, Blocking, Threads, Sync)`.
   * Any direct or transitive call to blocking channel operations (`Sender.send`, `Receiver.recv`, `MpscSender.send`, `MpscReceiver.recv`, `oneshot.recv`) inside a `synchronized object` method requires `Blocking` and is rejected automatically by standard effect checking.
   * Non-blocking operations remain permitted when the `synchronized object` explicitly opts into the corresponding non-blocking effect: `@sideEffects(Channels.Send)` allows `trySend`, `oneshot.send`, `Sender.isClosed`, `MpscSender.isClosed`, `clone`, and `closeSender`; `@sideEffects(Channels.Recv)` allows `tryRecv`, `Receiver.isClosed`, `MpscReceiver.isClosed`, and `closeReceiver`; `@sideEffects(Channels)` allows both (and constructors).

3. **`@sideEffects(Pure)` & `comptime` boundary (automatic):**
   * Because all channel constructors, operations, queries, and endpoint `deinit` blocks declare ambient `Channels` / `Channels.Send` / `Channels.Recv` effects, `@sideEffects(Pure)` functions and `comptime` contexts automatically reject calling any channel API and owning/dropping any channel endpoint via standard effect checking and `satisfiesPureDeinit`—with zero channel-specific special cases.

4. **Debug-mode self-deadlock detection:**
   * Active in debug builds (`--debug`, default); disabled in release builds (`-O` / `--release`).
   * Applies to 1:1 `Channel` (`Sender<T>` / `Receiver<T>`) and `OneShot` (`OneShotSender<T>` / `OneShotReceiver<T>`).
   * Each endpoint records an optional owner `LiThread` ID (`LilaTaskContext.threadName`), initialized to the creator `LiThread`.
   * **Transfer clearing:** Whenever an endpoint (directly or transitively inside a composite value) is transferred into `std.threads.launch` or sent into any channel (`send` / `trySend` / `oneshot.send`), its recorded owner ID is cleared to `nil` (unowned/in-transit) and re-bound to the first `LiThread` that subsequently accesses it.
   * **Check on park only:** Only when a blocking `send()`, `recv()`, or `oneshot.recv()` would actually park does it check whether the paired opposite endpoint is still alive and owned by the **same** `LiThread`. If so, it immediately raises a debug self-deadlock runtime error instead of hanging. Pre-loading a bounded channel before handing off the opposite endpoint does **not** false-panic.

---

## 7. Compiler, LilaIR & Runtime Architecture

* **Stdlib `.lila` layer (`LilaStandardLibrary/std/channels/`):**
  * `results.lila` (`module std.channels`): defines the 4 `@sideEffects(Pure)` result unions and `public open` re-exports of the 6 endpoint types from the submodules.
  * `oneshot/oneshot.lila` (`module std.channels.oneshot`), `channel/channel.lila` (`module std.channels.channel`), and `mpsc/mpsc.lila` (`module std.channels.mpsc`).
  * Endpoint `object`s hold a private opaque handle and declare `deinit` invoking internal close/drop intrinsics, reusing existing generic monomorphization, pointer checking, `NoDeinit`/`Frozen`, and fresh rvalue tuple destructuring.

* **Compiler & LilaIR layer:**
  * Share `comptime` `checkTypeTransferable` across `std.threads` and `std.channels`, extending it to reject `Globals`-using `deinit` types (adding `reflect` inspection of `deinit` effects if not yet exposed) and capturing closures.
  * Reject built-in `==`/`!=` and `print`/`println` on all 6 endpoint types (and composites containing them without custom overrides).
  * Lower internal `__chan*` / `__oneshot*` stdlib intrinsics to explicit LilaIR instructions/intrinsics carrying the concrete monomorphized type metadata of `T` (used both for FIFO `deinit` draining and for debug-mode owner-ID clearing on transfer).
  * Standard effect checking handles `@sideEffects(Channels*)`, `@sideEffects(Blocking)`, `@sideEffects(Pure)`, `comptime`, and `synchronized object` enforcement with no channel-specific validator hooks.

* **LilaVM (v1 Swift Concurrency implementation):**
  * Back channel state with `@unchecked Sendable` classes guarded by `NSLock`—resuming continuations strictly **after** releasing the lock, matching `LilaReentrantMonitor` in `LilaRuntime.swift`.
  * Use Swift Concurrency `withTaskCancellationHandler` and FIFO `CheckedContinuation` waiter queues so cooperative worker threads are never OS-blocked by `send`/`recv`/`oneshot.recv`.
  * **`OneShot<T>` state:** `Empty`, `Full(VMValue)`, `Spent`, `Closed`, plus an optional waiting receiver continuation.
  * **`Channel<T>` / `MpscChannel<T>` state:** circular ring buffer (or rendezvous handoff slots when `capacity == 0`), FIFO blocked-sender and blocked-receiver continuation queues, `senderClosed` / `receiverClosed` flags, and `senderCount` on `MpscChannel<T>`.
  * **Cooperative cancellation:** On task cancellation (triggered by `LilaThreadCoordinator` after a fatal error in a sibling `LiThread`), the cancellation handler acquires the state lock, removes the waiter entry from its queue if still parked, and resumes its continuation with a cancellation outcome so no waiter hangs or leaks.
  * **Deterministic FIFO `deinit` draining:** When `Receiver.deinit` / `MpscReceiver.deinit` (or `OneShotReceiver.deinit`) closes a channel holding unread `VMValue`s, the runtime drains them in FIFO order and enqueues them onto the VM's drop stack so Lila `deinit` frames execute deterministically in FIFO order (outside the channel `NSLock`).
  * **Debug owner tracking:** Guarded by the channel's `NSLock`; tracks optional `LiThread` owner names for each endpoint in 1:1 `Channel` and `OneShot`, clearing recursively on `std.threads.launch` and channel send transfers in debug builds.

* **Future C / M:N Runtime Boundary (`lila_runtime.h`):**
  * Route all channel operations through `lila_chan_*` / `lila_oneshot_*` runtime entry points.
  * In C v1 (1:1 pthreads), `Channel<T>` can use a lock-free SPSC ring buffer with futex/condvar parking, while `MpscChannel<T>` uses a synchronized producer queue.
  * In C v2+ (M:N fibers/stackless tasks), `send`/`recv` park and wake `LilaTask*` entries on the scheduler's ready queue without changing any LilaIR or user-facing API.

---

## 8. Verification Matrix (v1 Acceptance Tests)

| Category | Test Case | Expected Result |
| --- | --- | --- |
| **Transferability** | `channel.bounded<Int>(4)`, `channel.bounded<single mut ptr Job>(4)`, `channel.bounded<multiple const ptr Config>(4)`, `channel.bounded<sync const ptr Counter>(4)`, `channel.bounded<sync mut ptr Counter>(4)`, `channel.bounded<single mut ptr IsolatedGraph>(4)` | Compiles & runs cleanly |
| **Transferability (reject)** | `channel.bounded<view Int>(4)`, `channel.bounded<local Slice<Int>>(4)`, `channel.bounded<single const ptr Invocation<Int>>(4)`, `channel.bounded<single const ptr LiThreadHandle<Int>>(4)` | Compile-time transferability error |
| **Transferability (reject `deinit`/closure)** | Channel of a type whose `deinit` (directly or via field/variant) uses `Globals`/`Globals.Read`/`Globals.Write`, or a capturing closure (`single const ptr (...) -> R` / `view (...) -> R`), or a function type permitting `Globals` | Compile-time transferability error (matching `std.threads.launch`) |
| **Endpoint `==`/`!=` & printing** | `tx1 == tx2`, `tx1 != tx2`, `print(tx)`, `println(rx)` on any of the 6 endpoint types (and composites without overrides) | Compile-time error |
| **Bounds & `mpsc.split` edge cases** | `channel.bounded<Int>(-1)`, `mpsc.bounded<Int>(-1)`, `mpsc.split(take tx, -1)`, `mpsc.split(take tx, 0)`, `mpsc.split(take tx, 1)` | Negative values trap at runtime; `count == 0` closes channel & returns empty `Array`; `count == 1` returns 1-element `Array` with `tx` |
| **Payload recovery** | Drop `rx`, then `match tx.send(take job) { SendResult.Disconnected(j) => ... }` and `trySend` on full buffer returning `TrySendResult.Full(j)` | Caller recovers exact `single mut ptr Job`; `deinit` runs once when caller drops `j` |
| **Drain on close** | Push 3 items into `channel.bounded<Int>(4)`, drop `tx`, then `recv()` 4 times | Yields `Value(1)`, `Value(2)`, `Value(3)`, `Closed` |
| **Cleanup on `rx` drop** | Push 3 `single mut ptr WorkItem` (with `deinit`), drop `rx` without reading | All 3 `WorkItem` destructors run in FIFO order; subsequent `tx.send` returns `Disconnected` |
| **`OneShot` request/reply** | Multiple threads send `CacheCmd.Get(key, take replyTx)` via `mpsc` to stateful worker; worker drops `replyTx` on invalid key | Valid keys receive `Value(opt)`; invalid key immediately unblocks caller with `Closed` |
| **`mpsc.split`** | `mpsc.split(take tx, 4)` distributed to 4 workers; collector loops until `Closed` | Clean exit once all 4 workers finish (no stray parent `tx`) |
| **FIFO wakeup** | Bounded `MpscChannel` full with 3 blocked senders; receiver drains items one by one | Senders unblock strictly in FIFO arrival order; dropping `rx` wakes all remaining senders with `Disconnected(value)` |
| **Cooperative cancellation** | One `LiThread` panics/traps while a sibling `LiThread` is parked in `rx.recv()`, `tx.send()`, or `oneshot.recv()` | Parked waiter cancels cleanly via task cancellation handler and program terminates with the fatal error (no hang) |
| **`Blocking` & `Channels.*` effects** | `@sideEffects(Contained)` or `@sideEffects(Channels.Send)` calling `tx.send(...)` fails (missing `Blocking`); `@sideEffects(Channels.Send)` calling `tx.trySend(...)` succeeds; `@sideEffects(Outside)` calling any channel op fails | Enforced by standard effect checker |
| **Monitor deadlock ban** | Direct or transitive call to `tx.send(...)` / `rx.recv()` / `oneshot.recv(...)` inside `synchronized object` fails; `synchronized object` annotated `@sideEffects(Channels.Send)` accepts `trySend` / `oneshot.send` / `isClosed` | Enforced by standard effect checker (`Blocking` forbidden in `synchronized object`) |
| **`@sideEffects(Pure)`, `comptime` & Level 1 `if`** | Any channel op or owned endpoint inside `@sideEffects(Pure)` or `comptime`; `if tx.send(take x).isSent() { ... }` | Compile-time error; `if tx.isClosed() { ... }` and `if status.isSent() { ... }` accepted |
| **Debug self-deadlock (panic)** | Single thread creates `channel.rendezvous<Int>()` (or `oneshot.create<Int>()`) and calls `tx.send(1)` (or `oneshot.recv(take rx)`) while still holding the opposite endpoint | Immediate debug-mode self-deadlock runtime error |
| **Debug self-deadlock (no false positive)** | Thread A creates `channel.bounded<Int>(1)`, pushes 1 item, launches Thread B with `take rx`, then Thread A immediately calls blocking `tx.send(2)` | Succeeds cleanly with no false self-deadlock panic (owner cleared on transfer) |
