# Channels (`std.channels`)

`std.channels` provides split-endpoint, ownership-safe message passing using unique `single mut ptr` endpoint handles. It is not auto-exported by `std.prelude`; access it via qualified paths or `open std.channels` (there is no `import` keyword in LILA).

---

## 1. Module Layout & Topologies

| Module | Endpoint Types | Purpose |
| :--- | :--- | :--- |
| `std.channels` | Re-exports all 8 endpoint types + defines the 4 result unions | Umbrella module |
| `std.channels.oneshot` | `OneShotSender<T>`, `OneShotReceiver<T>` | Single-value 1:1 handoff |
| `std.channels.channel` | `Sender<T>`, `Receiver<T>` | Bounded or rendezvous 1:1 SPSC queue |
| `std.channels.mpsc` | `MpscSender<T>`, `MpscReceiver<T>` | Bounded or rendezvous N:1 MPSC queue |
| `std.channels.mpmc` | `MpmcSender<T>`, `MpmcReceiver<T>` | Bounded or rendezvous N:M MPMC queue |

---

## 2. Exact API & Side-Effect Signatures

### One-Shot (`std.channels.oneshot`)

| Signature | Effects |
| :--- | :--- |
| `oneshot.create<T>() -> (single mut ptr OneShotSender<T>, single mut ptr OneShotReceiver<T>)` | `Channels` |
| `oneshot.send<T>(take tx: single mut ptr OneShotSender<T>, take value: T) -> SendResult<T>` | `Channels.Send` |
| `oneshot.recv<T>(take rx: single mut ptr OneShotReceiver<T>) -> RecvResult<T>` | `Channels.Recv, Blocking` |
| `OneShotReceiver<T>.mutating fn tryRecv() -> TryRecvResult<T>` | `Channels.Recv` |
| `OneShotSender<T>` / `OneShotReceiver<T>` `deinit` | `Channels.Send` / `Channels.Recv ∪ effectiveDeinitEffects(T)` |

*(Note: `OneShotSender` and `OneShotReceiver` do **not** expose `isClosed()`.)*

### 1:1 SPSC (`std.channels.channel`)

| Signature | Effects |
| :--- | :--- |
| `channel.bounded<T>(capacity: Int) -> (single mut ptr Sender<T>, single mut ptr Receiver<T>)` | `Channels` |
| `channel.rendezvous<T>() -> (single mut ptr Sender<T>, single mut ptr Receiver<T>)` | `Channels` |
| `Sender<T>.mutating fn send(take value: T) -> SendResult<T>` | `Channels.Send, Blocking` |
| `Sender<T>.mutating fn trySend(take value: T) -> TrySendResult<T>` | `Channels.Send` |
| `Sender<T>.fn isClosed() -> Bool` | `Channels.Send` |
| `Receiver<T>.mutating fn recv() -> RecvResult<T>` | `Channels.Recv, Blocking` |
| `Receiver<T>.mutating fn tryRecv() -> TryRecvResult<T>` | `Channels.Recv` |
| `Receiver<T>.fn isClosed() -> Bool` | `Channels.Recv` |
| `channel.closeSender<T>(take tx: single mut ptr Sender<T>)` | `Channels.Send` |
| `channel.closeReceiver<T>(take rx: single mut ptr Receiver<T>)` | `Channels.Recv ∪ effectiveDeinitEffects(T)` |
| `Sender<T>` / `Receiver<T>` `deinit` | `Channels.Send` / `Channels.Recv ∪ effectiveDeinitEffects(T)` |

### N:1 MPSC (`std.channels.mpsc`)

Same methods and effects as `Sender<T>` / `Receiver<T>`, plus:

| Signature | Effects |
| :--- | :--- |
| `mpsc.bounded<T>(capacity: Int) -> (single mut ptr MpscSender<T>, single mut ptr MpscReceiver<T>)` | `Channels` |
| `mpsc.rendezvous<T>() -> (single mut ptr MpscSender<T>, single mut ptr MpscReceiver<T>)` | `Channels` |
| `MpscSender<T>.fn clone() -> single mut ptr MpscSender<T>` | `Channels.Send` |
| `mpsc.split<T>(take tx: single mut ptr MpscSender<T>, count: Int) -> Array<single mut ptr MpscSender<T>>` | `Channels.Send` |
| `mpsc.closeSender<T>(take tx: single mut ptr MpscSender<T>)` | `Channels.Send` |
| `mpsc.closeReceiver<T>(take rx: single mut ptr MpscReceiver<T>)` | `Channels.Recv ∪ effectiveDeinitEffects(T)` |

*(For `bounded`, `capacity == 0` creates a rendezvous channel and `< 0` traps. For `mpsc.split`, `count == 0` drops `tx` and returns an empty array, closing the sender side; `< 0` traps.)*

### N:M MPMC (`std.channels.mpmc`)

Same `send`/`trySend`/`recv`/`tryRecv`/`isClosed` methods as `Sender<T>` / `Receiver<T>`, with cloneable endpoints on **both** sides and dual endpoint reference counts (`senderCount`, `receiverCount`):

| Signature | Effective Effects |
| :--- | :--- |
| `mpmc.bounded<T>(capacity: Int) -> (single mut ptr MpmcSender<T>, single mut ptr MpmcReceiver<T>)` | `Channels` |
| `mpmc.rendezvous<T>() -> (single mut ptr MpmcSender<T>, single mut ptr MpmcReceiver<T>)` | `Channels` |
| `MpmcSender<T>.fn clone() -> single mut ptr MpmcSender<T>` | `Channels.Send` |
| `MpmcReceiver<T>.fn clone() -> single mut ptr MpmcReceiver<T>` | `Channels.Recv` |
| `mpmc.splitSender<T>(take tx: single mut ptr MpmcSender<T>, count: Int) -> Array<single mut ptr MpmcSender<T>>` | `Channels.Send` |
| `mpmc.splitReceiver<T>(take rx: single mut ptr MpmcReceiver<T>, count: Int) -> Array<single mut ptr MpmcReceiver<T>>` | `Channels.Recv ∪ effectiveDeinitEffects(T)` |
| `mpmc.closeSender<T>(take tx: single mut ptr MpmcSender<T>)` | `Channels.Send` |
| `mpmc.closeReceiver<T>(take rx: single mut ptr MpmcReceiver<T>)` | `Channels.Recv ∪ effectiveDeinitEffects(T)` |
| `MpmcSender<T>` `deinit` | `Channels.Send` |
| `MpmcReceiver<T>` `deinit` | `Channels.Recv ∪ effectiveDeinitEffects(T)` |

*(For `mpmc.bounded`, `capacity == 0` is equivalent to `mpmc.rendezvous<T>()` and `< 0` traps. For `splitSender` / `splitReceiver`, `count >= 1` clones `count - 1` handles before returning so the endpoint count never transiently reaches `0`; `count == 0` drops the consumed handle and returns `[]`; `count < 0` traps.)*

---

## 3. Result Unions (`@effects(Pure)`)

All four unions live in `std.channels` with pure predicate methods:

- `SendResult<T> = Sent | Disconnected(value: T)` — `isSent()`, `isDisconnected()`
- `TrySendResult<T> = Sent | Full(value: T) | Disconnected(value: T)` — `isSent()`, `isFull()`, `isDisconnected()`
- `RecvResult<T> = Value(value: T) | Closed` — `isValue()`, `isClosed()`
- `TryRecvResult<T> = Value(value: T) | Empty | Closed` — `isValue()`, `isEmpty()`, `isClosed()`

These built-in tag predicates are permitted on `!Copyable` containsSync payloads (and in Pure-Read Conditions) for both Copyable and `!Copyable` payload types. `RecvResult<AppContext>` / `RecvResult<MixedCtx>` still allow `isValue()`/`isClosed()`, while `match` payload extraction follows `Optional`/`Result` rules (value-copy for Copyable payloads, consuming-only for `!Copyable` payloads). Payload construction and `deinit` recursively use `T`'s `effectiveDeinitEffects`, so a containsSync payload whose own `deinit` emits `Sync` propagates `Sync` to receiver teardown and drop sites.

---

## 4. Delivery, Cleanup & Ownership Semantics

- **FIFO delivery:** Bounded channels buffer items FIFO up to `capacity`; rendezvous channels wait for direct sender-receiver handoff.
- **No silent drops on failure:** Failed `send`/`trySend`/`oneshot.send` return the unsent payload inside `Disconnected(value)` or `Full(value)` so callers can recover or drop it cleanly.
- **Fresh payload ownership transfer:** `send`/`trySend`/`oneshot.send` declare `take value: T`; passing a fresh non-copyable rvalue as the payload (directly, through a generic alias/function value, or via a wrapper helper) transfers ownership into the channel/result exactly once, and callers must not separately drop the temporary. Non-`take` parameters never consume: fresh non-copyable rvalues passed to read-only helpers stay caller-owned and drop at the end of the enclosing full expression. Copyable containsSync structs/unions are sent by value copy (each sync handle refcount-incremented); `!Copyable` containsSync structs/unions require `take` or a fresh rvalue. Sending structs/unions holding sync handles is permitted for `Escapable` types subject to the transferability and Globals-deinit checks below; `Deque`/`Map`/`Set` and other object containers still reject containsSync element types.
- **Closing behavior:**
  - Closing all senders lets receivers drain remaining buffered items before observing `Closed`. On `MpmcReceiver<T>`, `isClosed()` returns `true` iff `senderCount == 0` and no unread buffered items remain (while unread items remain after the last sender drops, `rx.isClosed()` stays `false`).
  - Closing or dropping a receiver on 1:1/`mpsc` (or the **last** receiver on `mpmc`) detaches unread items under the channel lock, wakes parked senders with `Disconnected(value)`, unlocks, and runs payload `deinit` in FIFO order **outside** the lock (safe even if a buffered item holds the last `MpmcSender` referencing the same channel). Dropping a non-last `MpmcReceiver` leaves the channel open and buffered items intact.
  - **Zero-sized types (`elem_size == 0`):** Ring buffers and rendezvous handoffs track occupancy purely via `head`/`len`/`capacity` without allocating zero-byte buffers or calling `memcpy`; ZSTs declaring `deinit` still execute `deinit` once per unread detached item on last-receiver close.
- **Rendezvous invariants (`capacity == 0`):** Unbuffered handoffs use explicit FIFO waiter queues with per-waiter condition variables signaled while holding the channel lock. Woken waiters loop against spurious wakeups and check `completed`/`resolved` precedence before close state so a matched peer always observes `Sent` / `Value(v)` even if the opposite endpoint immediately drops.
- **Receiver `T.deinit` effect propagation:** Because receiver teardown runs `T.deinit` on unread buffered items, static drop checks on all four receiver types (`OneShotReceiver<T>`, `Receiver<T>`, `MpscReceiver<T>`, `MpmcReceiver<T>`) and on `channel.closeReceiver<T>`, `mpsc.closeReceiver<T>`, `mpmc.closeReceiver<T>`, and `mpmc.splitReceiver<T>` require transitive `Channels.Recv ∪ effectiveDeinitEffects(T)` (with cycle-breaking for recursive types), while shallow `reflect.deinitSideEffects` remains `[ChannelsRecv]`. Because `effectiveDeinitEffects(T)` is transitive, a containsSync struct/union payload whose own `deinit` emits `Sync` propagates `Sync` into receiver teardown/drop effects (checked against the caller's bound / synchronized ceiling / Pure-Read mask). `oneshot.recv(take rx)` moves the single payload out into `RecvResult<T>` before `rx` exits scope, so callers that forward the result require only `Channels.Recv, Blocking`.
- **Freezing to `single const ptr` & `view` `clone()`:** A `single mut ptr` endpoint may be frozen one-way to `single const ptr` via `take`; non-mutating methods (`isClosed()`, `MpscSender.clone()`, `MpmcSender.clone()`, `MpmcReceiver.clone()`) and `deinit` remain usable. Outside Pure-Read Conditions, `clone()` is also callable through `view` borrows (and 2-level `view (single (const | mut) ptr ...)`) and returns an independent `single mut ptr` with no `@lifetime(self)` borrow lock.
- **Transferability check:** Every constructor runs the shared compile-time check (`std.internal.checkTypeTransferable`) used by `std.threads.launch`—allowing bare transferable `isolated object`s, `sync (const | mut) ptr` handles, and `Escapable` containsSync structs/unions (recursively inspecting `reflect.fields`/`reflect.variants`) while rejecting `!Escapable` views/locals, `Invocation<R>`, `LiThreadHandle<R>`, standalone `link T`, capturing closures, functions permitting `Globals`, and types whose `deinit` (via `reflect.deinitSideEffects`) or `effectiveDeinitEffects` uses `Globals`. `MoveSlice<T>` is validated transitively through its element `T` (its shared root is refcounted thread-safely), so transferable elements can be sent as `MoveSlice<T>` while non-transferable elements are rejected; `consumeEachView` remains unavailable for sync-bearing elements. The transfer check recursively validates struct/union field and variant payload types, so sync handles stored inside user composites are accepted at channel/thread boundaries; `Invocation<R>` / `LiThreadHandle<R>` result payloads and channel-handle type arguments are not treated as stored sync state.
- **Restrictions:** Endpoints are `!Copyable`, `!NoDeinit`, and `!Frozen`. They reject `==`/`!=`, `print`/`println`, `multiple const ptr`, `link T`, `synchronized object` fields, and v1 closure captures. ContainsSync struct/union payloads are not rejected merely for containing sync handles; the endpoint handle types themselves remain unchanged.
- **Pure-Read Conditions:** Endpoint `mutating` methods, `take`-consuming free functions, and `MpmcSender.clone()` / `MpmcReceiver.clone()` / `MpscSender.clone()` are rejected; `isClosed()` and pure result-union predicates (`isSent`, `isDisconnected`, `isFull`, `isValue`, `isEmpty`, `isClosed`, even for `!Copyable` containsSync payloads) are permitted. See [CLOSURES.md](CLOSURES.md) for sync-capturing closures and [PARALLEL.md](PARALLEL.md) for parallel eligibility.
- **Debug self-deadlock detection:** In debug builds (`--debug`, default), blocking on a 1:1 or one-shot endpoint checks whether the paired opposite endpoint is live on the same `LiThread` and raises an immediate self-deadlock error. For `mpsc`, a receive traps only when at least one sender is live and **all** live senders belong to the blocking receiver's thread (so holding a spare `MpscSender` on `main` while receiving from worker clones is valid). Transferring an endpoint through `std.threads.launch` or channel send clears its owner thread ID. Disabled on `mpmc` and in release builds (`-O` / `--release`).
