# Channels (`std.channels`)

`std.channels` provides split-endpoint, ownership-safe message passing using unique `single mut ptr` endpoint handles. It is not auto-exported by `std.prelude`; access it via qualified paths or `open std.channels` (there is no `import` keyword in LILA).

---

## 1. Module Layout & Topologies

| Module | Endpoint Types | Purpose |
| :--- | :--- | :--- |
| `std.channels` | Re-exports all 6 endpoint types + defines the 4 result unions | Umbrella module |
| `std.channels.oneshot` | `OneShotSender<T>`, `OneShotReceiver<T>` | Single-value 1:1 handoff |
| `std.channels.channel` | `Sender<T>`, `Receiver<T>` | Bounded or rendezvous 1:1 SPSC queue |
| `std.channels.mpsc` | `MpscSender<T>`, `MpscReceiver<T>` | Bounded or rendezvous N:1 MPSC queue |

---

## 2. Exact API & Side-Effect Signatures

### One-Shot (`std.channels.oneshot`)

| Signature | Effects |
| :--- | :--- |
| `oneshot.create<T>() -> (single mut ptr OneShotSender<T>, single mut ptr OneShotReceiver<T>)` | `Channels` |
| `oneshot.send<T>(take tx: single mut ptr OneShotSender<T>, value: T) -> SendResult<T>` | `Channels.Send` |
| `oneshot.recv<T>(take rx: single mut ptr OneShotReceiver<T>) -> RecvResult<T>` | `Channels.Recv, Blocking` |
| `OneShotReceiver<T>.mutating fn tryRecv() -> TryRecvResult<T>` | `Channels.Recv` |
| `OneShotSender<T>` / `OneShotReceiver<T>` `deinit` | `Channels.Send` / `Channels.Recv` |

*(Note: `OneShotSender` and `OneShotReceiver` do **not** expose `isClosed()`.)*

### 1:1 SPSC (`std.channels.channel`)

| Signature | Effects |
| :--- | :--- |
| `channel.bounded<T>(capacity: Int) -> (single mut ptr Sender<T>, single mut ptr Receiver<T>)` | `Channels` |
| `channel.rendezvous<T>() -> (single mut ptr Sender<T>, single mut ptr Receiver<T>)` | `Channels` |
| `Sender<T>.mutating fn send(value: T) -> SendResult<T>` | `Channels.Send, Blocking` |
| `Sender<T>.mutating fn trySend(value: T) -> TrySendResult<T>` | `Channels.Send` |
| `Sender<T>.fn isClosed() -> Bool` | `Channels.Send` |
| `Receiver<T>.mutating fn recv() -> RecvResult<T>` | `Channels.Recv, Blocking` |
| `Receiver<T>.mutating fn tryRecv() -> TryRecvResult<T>` | `Channels.Recv` |
| `Receiver<T>.fn isClosed() -> Bool` | `Channels.Recv` |
| `channel.closeSender<T>(take tx: single mut ptr Sender<T>)` | `Channels.Send` |
| `channel.closeReceiver<T>(take rx: single mut ptr Receiver<T>)` | `Channels.Recv` |
| `Sender<T>` / `Receiver<T>` `deinit` | `Channels.Send` / `Channels.Recv` |

### N:1 MPSC (`std.channels.mpsc`)

Same methods and effects as `Sender<T>` / `Receiver<T>`, plus:

| Signature | Effects |
| :--- | :--- |
| `mpsc.bounded<T>(capacity: Int) -> (single mut ptr MpscSender<T>, single mut ptr MpscReceiver<T>)` | `Channels` |
| `mpsc.rendezvous<T>() -> (single mut ptr MpscSender<T>, single mut ptr MpscReceiver<T>)` | `Channels` |
| `MpscSender<T>.fn clone() -> single mut ptr MpscSender<T>` | `Channels.Send` |
| `mpsc.split<T>(take tx: single mut ptr MpscSender<T>, count: Int) -> Array<single mut ptr MpscSender<T>>` | `Channels.Send` |
| `mpsc.closeSender<T>(take tx: single mut ptr MpscSender<T>)` | `Channels.Send` |
| `mpsc.closeReceiver<T>(take rx: single mut ptr MpscReceiver<T>)` | `Channels.Recv` |

*(For `bounded`, `capacity == 0` creates a rendezvous channel and `< 0` traps. For `mpsc.split`, `count == 0` drops `tx` and returns an empty array, closing the sender side; `< 0` traps.)*

---

## 3. Result Unions (`@sideEffects(Pure)`)

All four unions live in `std.channels` with pure predicate methods:

- `SendResult<T> = Sent | Disconnected(value: T)` — `isSent()`, `isDisconnected()`
- `TrySendResult<T> = Sent | Full(value: T) | Disconnected(value: T)` — `isSent()`, `isFull()`, `isDisconnected()`
- `RecvResult<T> = Value(value: T) | Closed` — `isValue()`, `isClosed()`
- `TryRecvResult<T> = Value(value: T) | Empty | Closed` — `isValue()`, `isEmpty()`, `isClosed()`

---

## 4. Delivery, Cleanup & Ownership Semantics

- **FIFO delivery:** Bounded channels buffer items FIFO up to `capacity`; rendezvous channels wait for direct sender-receiver handoff.
- **No silent drops on failure:** Failed `send`/`trySend`/`oneshot.send` return the unsent payload inside `Disconnected(value)` or `Full(value)` so callers can recover or drop it cleanly.
- **Fresh payload ownership transfer:** Passing a fresh non-copyable rvalue as the payload of `send`/`trySend`/`oneshot.send` (directly, through a generic alias/function value, or via a wrapper helper) transfers ownership into the channel/result exactly once; callers must not separately drop the temporary.
- **Closing behavior:**
  - Closing all senders lets receivers drain remaining buffered items before observing `Closed`.
  - Closing or dropping a receiver drains unread items deterministically in FIFO order (running payload `deinit`) and wakes blocked senders with `Disconnected(value)`.
- **Freezing to `single const ptr`:** A `single mut ptr Sender<T>` / `MpscSender<T>` / `Receiver<T>` may be frozen one-way to `single const ptr` via `take`; non-mutating methods (`isClosed()`, `MpscSender.clone()`) and `deinit` remain usable.
- **Transferability check:** Every constructor runs the shared compile-time check (`std.internal.checkTypeTransferable`) used by `std.threads.launch`—rejecting `!Escapable` views/locals, `Invocation<R>`, `LiThreadHandle<R>`, bare `isolated object`, standalone `link T`, capturing closures, functions permitting `Globals`, and types whose `deinit` (via `reflect.deinitSideEffects`) uses `Globals`.
- **Restrictions:** Endpoints are `!Copyable`, `!NoDeinit`, and `!Frozen`. They reject `==`/`!=`, `print`/`println`, `multiple const ptr`, `link T`, `synchronized object` fields, and v1 closure captures.
- **Pure-Read Conditions:** Endpoint `mutating` methods and `take`-consuming free functions are rejected; `isClosed()` and pure result-union predicates are permitted.
- **Debug self-deadlock detection:** In debug builds (`--debug`, default), blocking on a 1:1 or one-shot endpoint checks whether the paired opposite endpoint is live on the same `LiThread` and raises an immediate self-deadlock error. For `mpsc`, a receive traps only when at least one sender is live and **all** live senders belong to the blocking receiver's thread (so holding a spare `MpscSender` on `main` while receiving from worker clones is valid). Transferring an endpoint through `std.threads.launch` or channel send clears its owner thread ID. Disabled in release builds (`-O` / `--release`).
