# LILA MPMC Channels Specification (`std.channels.mpmc`)

**Status:** Implementation-ready specification (addendum to `std.channels` v1 — reviewed with Antigravity feedback)
**Module:** `std.channels.mpmc` (re-exported under `std.channels`; not auto-exported by `std.prelude`)
**Prerequisites:** Implemented `std.channels` v1 (`oneshot`, `channel`, `mpsc`), 4-domain Side-Effect System (`Channels`, `Channels.Send`, `Channels.Recv`, `Blocking`, `@forbidSideEffects`), drop-site `deinit` effect checking, tuples (`let (tx, rx) := ...`), fresh non-copyable rvalue ownership transfer, `std.threads`, and `LANGUAGE_REFERENCE.md` ownership/borrowing rules.
**Motivation:** Adds multi-producer, multi-consumer (N:M) bounded and rendezvous channels directly on top of `std.channels` v1—enabling dynamic load-balanced worker pools, straggler-free N:M fan-out/fan-in stages for streaming parallel pipelines (`std.parallel.pipe`), and direct stage-to-stage connections without intermediate dispatcher threads.
**Out of Scope:** `select` channel multiplexing, unbounded channels, timed operations (`sendTimeout` / `recvTimeout`), separate `SpmcChannel<T>` (covered cleanly by 1-sender, N-receiver `mpmc`), stage-wide force-close / early cancellation (handled at the `std.parallel.pipe` layer via a shared cancellation signal rather than breaking refcounted sibling receivers on a general-purpose MPMC queue), and debug self-deadlock tracking on `mpmc`.

## 1. Design Principles & Topology Fit

* **Four-topology family:** `std.channels` exposes four explicit topologies—`oneshot` (1:1 single-use), `channel` (1:1 SPSC), `mpsc` (N:1 MPSC), and `mpmc` (N:M MPMC).
* **No separate SPMC type:** A 1:N fan-out uses `mpmc` with 1 `MpmcSender<T>` and N `MpmcReceiver<T>` handles (via `mpmc.splitReceiver`).
* **Uniform `single mut ptr` handles:** Canonical handles are `single mut ptr MpmcSender<T>` and `single mut ptr MpmcReceiver<T>`.
* **Shared result unions:** Reuses `SendResult<T>`, `TrySendResult<T>`, `RecvResult<T>`, `TryRecvResult<T>` and their `@sideEffects(Pure)` predicates.
* **Symmetrical split safeguards:** `mpmc.splitSender` and `mpmc.splitReceiver` both consume the original handle via `take`.
* **Sound drop-effect propagation on receiver teardown:** `MpmcReceiver<T>.deinit`, `closeReceiver<T>`, and `splitReceiver<T>` propagate transitive `effectiveDeinitEffects(T)` alongside `Channels.Recv`, while `MpmcSender<T>.deinit` stays strictly `Channels.Send`.

## 2. API Surface & Effect Signatures

```lila
@sideEffects(Channels)
public fn bounded<T>(capacity: Int) -> (single mut ptr MpmcSender<T>, single mut ptr MpmcReceiver<T>)

@sideEffects(Channels)
public fn rendezvous<T>() -> (single mut ptr MpmcSender<T>, single mut ptr MpmcReceiver<T>)

@sideEffects(Channels.Send)
public fn splitSender<T>(take tx: single mut ptr MpmcSender<T>, count: Int) -> Array<single mut ptr MpmcSender<T>>

// Effective effects: Channels.Recv ∪ effectiveDeinitEffects(T)
@sideEffects(Channels.Recv)
public fn splitReceiver<T>(take rx: single mut ptr MpmcReceiver<T>, count: Int) -> Array<single mut ptr MpmcReceiver<T>>

@sideEffects(Channels.Send)
public fn closeSender<T>(take tx: single mut ptr MpmcSender<T>)

// Effective effects: Channels.Recv ∪ effectiveDeinitEffects(T)
@sideEffects(Channels.Recv)
public fn closeReceiver<T>(take rx: single mut ptr MpmcReceiver<T>)
```

Endpoint methods:

* `MpmcSender<T>`: `send` (`Channels.Send, Blocking`), `trySend` (`Channels.Send`), `clone` (`Channels.Send`), `isClosed` (`Channels.Send`), `deinit` (`Channels.Send`).
* `MpmcReceiver<T>`: `recv` (`Channels.Recv, Blocking`), `tryRecv` (`Channels.Recv`), `clone` (`Channels.Recv`), `isClosed` (`Channels.Recv`), `deinit` (`Channels.Recv ∪ effectiveDeinitEffects(T)`).

## 3. Lifecycle, Drain, `isClosed()` & M:N Rendezvous Semantics

* Dual endpoint reference counts (`senderCount`, `receiverCount`, initialized to 1).
* `MpmcSender.isClosed()` is `true` iff `receiverCount == 0`.
* `MpmcReceiver.isClosed()` is `true` iff `senderCount == 0 && bufferedCount == 0`.
* Last-receiver drop detaches unread items under the lock (zero-allocation ring swap in C runtime), signals parked waiters while holding the lock, releases the lock, never dereferences the core again after unlocking, destroys detached items in FIFO order outside the lock, and frees the core only if refcount reached 0.
* Rendezvous (`capacity == 0`) uses FIFO waiter queues with per-waiter condition variables signaled under lock and symmetric `completed` / `resolved` precedence over close state.

## 4. Integration Rules & Verification Matrix

* `comptime` transferability check via `std.internal.checkTypeTransferable`.
* `single const ptr` freeze and `view` borrow `clone()` permitted outside Pure-Read Conditions, returning an independent `single mut ptr` with no `@lifetime(self)` lock.
* `MpmcSender.clone()`, `MpmcReceiver.clone()`, and `MpscSender.clone()` explicitly rejected in Pure-Read Conditions.
* Shallow `reflect.deinitSideEffects(MpmcReceiver<T>)` remains `[ChannelsRecv]`, while static drop checks use transitive `Channels.Recv ∪ effectiveDeinitEffects(T)` with cycle-breaking.
* `elem_size == 0` safe ring buffer and rendezvous handoffs (including ZSTs declaring `deinit`).
* Debug self-deadlock detection is disabled on `mpmc`.
* Full 12-row acceptance test matrix implemented in `Tests/LilaChannelsTests.swift` and C11 parity tests in `Tests/LilaCBackendTests.swift`.

## 5. Clarifications Resolved During Review

1. `MpmcReceiver<T>` teardown (`deinit`, `closeReceiver`, `splitReceiver`) propagates transitive `effectiveDeinitEffects(T)` while `reflect.deinitSideEffects` stays shallow (`[ChannelsRecv]`). Reconciling v1 `Receiver`, `MpscReceiver`, and `OneShotReceiver` is logged as a follow-up sweep.
2. `clone()` on `MpmcSender`, `MpmcReceiver`, and `MpscSender` is explicitly rejected in Pure-Read Conditions; outside conditions it is callable via `single mut ptr`, `single const ptr`, and `view` borrows without attaching a `@lifetime(self)` borrow lock.
3. Rendezvous waiters use per-waiter condition variables signaled under `coreMutex` with symmetric `completed`/`resolved` precedence over close state.
4. Last-receiver drop uses zero-allocation ring detach under lock and never touches the channel core after unlocking (safe for self-referential senders whose `deinit` drops the core itself).
5. Stage-wide early cancellation stays out of `mpmc` (handled by `std.parallel.pipe`).
6. `elem_size == 0` avoids `malloc(capacity * 0)` and `memcpy`, using a non-null stack dummy address when running ZST `T.deinit`.
