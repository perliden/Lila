# Synchronized Objects (`synchronized object`)

A `synchronized object` provides shared, heap-allocated mutable state guarded by a per-instance reentrant FIFO monitor, safe to share across threads via `sync (const | mut) ptr T` handles. For Snapshot-First conditional rules, see [SIDE_EFFECTS.md](SIDE_EFFECTS.md#6-pure-read-conditions--short-circuit-rhs-snapshot-first).

---

## 1. Declaration & Explicit Handle Form

```lila
synchronized object Counter {
    public let name: String          // Lock-free readable (`String: Frozen`)
    var count: Int := 0              // Implicitly `isolated`

    public fn init(name: String) {
        self.name := name
        self.count := 0
    }

    public mutating fn increment() {
        self.count := self.count + 1
    }

    public fn get() -> Int = self.count
}
```

- **No bare value form:** A `synchronized object` exists only behind `sync (const | mut) ptr T` (except as `self` inside its own methods, the pointee of `sync` ptr, and `reflect.*` targets).
- **Construction:** `Counter("hits")` returns `sync mut ptr Counter` directly.
- **One-way downgrade:** `sync mut ptr T` implicitly downgrades (without `take`, via atomic refcount copy) to read-only `sync const ptr T`, permitting only non-mutating `public fn` calls and lock-free `public let` reads. Upgrading `sync const ptr T -> sync mut ptr T` is always rejected.
- **`self` type inside methods:** `sync mut ptr Self` in `mutating fn`; `sync const ptr Self` in non-mutating `fn`.
- **Rvalue calls:** Calling mutating methods on `sync mut ptr` rvalues (`counters[i].increment()`, `getCounter().increment()`) is permitted.

---

## 2. Effect Discipline & Deadlock Prevention

- **Default:** `@sideEffects(Contained)`.
- **Hard ceiling:** `@forbidSideEffects(Globals, Blocking, Threads, Sync)`.
  - Calling methods on another synchronized object (`Sync.Read` / `Sync.Write`), blocking operations (`Blocking`), launching/joining threads (`Threads`), and reading/writing mutable globals (`Globals`) are all rejected uniformly—preventing lock-ordering deadlocks.
  - Explicit opt-in to non-blocking `Outside` effects (e.g., `@sideEffects(IO.Console)`, `@sideEffects(Time)`) or non-blocking `Channels.Send` / `Channels.Recv` is permitted.
  - `@sideEffects(Pure)` is rejected on `synchronized object`.
- **Reentrant `self` calls:** Inside a `synchronized object`'s own method, `self.method()` and `self.isolatedHelper()` execute without re-locking and emit **no** `Sync` effect.
- **Monitor acquisition & release:** Receivers and arguments evaluate before locking; contending threads wait asynchronously in FIFO order; monitors release on every exit path (normal return, early `return`, `try`, `break`, `match` arm, and runtime trap/`panic`), strictly after any method-local `deinit`s finish running.
- **Caller effects:** Non-mutating calls on external `sync (const | mut) ptr T` require `Sync.Read`; mutating calls require `Sync.Write`. Lock-free `public let` (`Frozen`) reads emit no `Sync` effect.

---

## 3. Visibility, Fields & Members

| Member | Rule |
| :--- | :--- |
| Visibility | `private` is **forbidden** everywhere. Fields and methods default to `isolated` (`isolated` or `public` allowed). `fn init` defaults to `public` and is `public`-only. |
| `public` fields | Restricted to `public let` with `T: Frozen` (readable lock-free from any thread). `public var` is rejected. |
| All fields | Must satisfy `Escapable & NoDeinit`. `NoDeinit` `isolated object` fields (with sealed `link` graphs) are permitted. |
| Disallowed | `deinit`, `take fn`, custom `operator`s, reachable `sync (const \| mut) ptr` fields, reachable `link U` fields. |
| `@lifetime` / borrows | **Forbidden:** No method (`public` or `isolated`) may declare `@lifetime(...)` or return `view T`, `mut T`, or any local composite, because monitor locks release on return. |

---

## 4. Containers, Borrowing & Operations

- **User composites:** Forbidden directly or transitively inside any user `struct`, `union`, `object`, `local struct`, `local object`, `isolated object`, or `synchronized object`.
- **Built-in containers:** Allowed in `Array<T>`, `FixedArray<T, N>`, `Optional<T>`, `Result<T, E>`, and tuples (atomic refcount handle semantics; containers are invariant so `Array<sync mut ptr C>` does not convert to `Array<sync const ptr C>`). Passing such containers to value parameters copies in $O(N)$.
- **Unborrowable:** Any `view`/`mut` targeting `sync (const | mut) ptr T` (or containers holding it) and all container borrow APIs (`at`, `atMut`, `tryAt`, `tryAtMut`, `slice*`, `mutSlice`, `asSlice`, `asMutSlice`, `splitAt`, `splitAtMut`, `iter`, `iterMut`, `withSlice`, `withMutSlice`, `for view`, `for mut`) are rejected.
- **No equality / printing:** Built-in `==`/`!=` and `print`/`println` are rejected on `sync (const | mut) ptr T` and containers/tuples holding it.
- **Capabilities:** `Escapable & Copyable & NoDeinit` (`!Frozen`).
- **Pure-Read Conditions:** External monitor-locking calls, passing `sync (const | mut) ptr` (or containers holding it) as an argument/capture, calling higher-order callbacks on sync-bearing containers, and calling consuming `take fn` methods on `Optional<sync (const | mut) ptr C>` or `Result<sync (const | mut) ptr C, E>` are forbidden in Pure-Read Conditions. Lock-free `public let` reads and non-callback metadata (`count()`, `isEmpty()`, `isSome()`, etc.) remain allowed.
