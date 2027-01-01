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

- **Default:** `@effects(Contained)`.
- **Hard ceiling:** `@banEffects(Globals, Blocking, Threads, Sync)`.
  - Calling methods on another synchronized object (`Sync.Read` / `Sync.Write`), blocking operations (`Blocking`), launching/joining threads (`Threads`), and reading/writing mutable globals (`Globals`) are all rejected uniformly—preventing lock-ordering deadlocks.
  - Explicit opt-in to non-blocking `Outside` effects (e.g., `@effects(IO.Console)`, `@effects(Time)`) or non-blocking `Channels.Send` / `Channels.Recv` is permitted.
  - `@effects(Pure)` is rejected on `synchronized object`.
- **Reentrant `self` calls:** Inside a `synchronized object`'s own method, `self.method()` and `self.isolatedHelper()` execute without re-locking and emit **no** `Sync` effect.
- **Monitor acquisition & release:** Receivers and arguments evaluate before locking; contending threads wait asynchronously in FIFO order; monitors release on every exit path (normal return, early `return`, `try`, `break`, `match` arm, and runtime trap/`panic`), strictly after any method-local `deinit`s finish running.
- **Caller effects:** Non-mutating calls on external `sync (const | mut) ptr T` require `Sync.Read`; mutating calls require `Sync.Write`. Lock-free `public let` (`Frozen`) reads emit no `Sync` effect.

---

## 3. Visibility, Fields & Members

Generic instance methods on synchronized objects follow the same visibility, monitor effect ceiling, no-borrow/`@lifetime` return, and non-consuming rules; `Adapts` remains forbidden on synchronized members, and unspecialized generic templates are not injected as runtime methods (see [GENERIC_METHODS.md](GENERIC_METHODS.md)).

| Member | Rule |
| :--- | :--- |
| Visibility | `private` is **forbidden** everywhere. Fields and methods default to `isolated` (`isolated` or `public` allowed). `fn init` defaults to `public` and is `public`-only. |
| `public` fields | Restricted to `public let` with `T: Frozen` (readable lock-free from any thread). `public var` is rejected. |
| All fields | Must satisfy `Escapable & NoDeinit`. `NoDeinit` `isolated object` fields (with sealed `link` graphs) are permitted. |
| Disallowed | `deinit`, `take fn`, custom `operator`s, reachable `sync (const \| mut) ptr` fields, reachable `link U` fields. |
| `@lifetime` / borrows | **Forbidden:** No method (`public` or `isolated`) may declare `@lifetime(...)` or return `view T`, `mut T`, or any local composite, because monitor locks release on return. |

---

## 4. Containers, Borrowing & Operations

```lila
struct AppContext {
    metrics: sync mut ptr Metrics
    cache: sync const ptr Cache
    env: String
}

@effects(Sync.Write)
fn recordHit(ctx: AppContext) {              // Copyable: passes by value copy
    ctx.metrics.increment()                  // Monitor call requires Sync.Write
}

@effects(Pure)
fn isProd(ctx: AppContext, arr: Array<AppContext>) -> Bool {
    if ctx.env == "prod" and ctx.metrics.limit > 0 {   // Field-projection carve-out
        return arr[0].env == "prod"                    // Non-sync field read permitted
    }
    return false
}
```

- **User composites:** Forbidden directly or transitively inside any `object`, `local object`, `isolated object`, or `synchronized object` field (including `isolated` fields), and rejected as a `newtype` underlying type (directly, via alias, or generic instantiation). **Allowed** as fields/payloads of `struct`, `local struct`, and `union` declarations (concrete, generic `<T>`, conditionally local `<local? T>`, recursive/mutually recursive unions), including `where`-declared structs/unions (which still cannot be stored in object fields or mix `link T` with sync).
- **Built-in containers:** Allowed in `Array<T>`, `FixedArray<T, N>`, `Optional<T>`, `Result<T, E>`, and tuples (atomic refcount handle semantics; containers are invariant so `Array<sync mut ptr C>` does not convert to `Array<sync const ptr C>`). Passing such containers or Copyable sync-bearing structs/unions to value parameters copies in $O(N)$/field-wise. `Deque`, `Map`, and `Set` remain objects and reject sync-bearing type arguments at monomorphization. `MoveSlice<T>` (`std.collections`) can hold sync-bearing `T` and supports value-moving `next`/`splitAt`/`splitBalanced` and `takeMove(mut Array<T>)`, but `consumeEachView` is borrow-gated; `MoveSlice<T>` itself is `!NoDeinit` and cannot be a synchronized-object field.
- **Unborrowable:** Any `view`/`mut` whose target `containsSync`—including `view (single mut ptr AppContext)`, generic `view T`/`mut T` instantiated with a sync-bearing type, and all built-in container/composite borrow APIs (`at`, `atMut`, `tryAt`, `tryAtMut`, `slice*`, `mutSlice`, `asSlice`, `asMutSlice`, `splitAt`, `splitAtMut`, `iter`, `iterMut`, `withSlice`, `withMutSlice`, `for view`, `for mut`, `Contiguous`/`MutContiguous` conformance and helpers, bracket slicing, `MoveSlice.consumeEachView`) are rejected. `Callable*(view P)` requires `P` not sync-bearing.
- **Value operations:** `count`, `isEmpty`, `get`/`a[i]`, `set`/`a[i] := v`, `add`, `insert`, `remove`, `clear`, and structural `for ctx in arr` for Copyable containsSync elements remain available (element copies). `!Copyable` containsSync elements follow existing non-copyable element rules (specify/reject rather than implicitly borrow).
- **No equality / printing:** Built-in `==`/`!=` and `print`/`println`/`Debug.println` are rejected on `sync (const | mut) ptr T` and any composite, container, or tuple transitively holding it; a Copyable sync-bearing union may define custom `operator ==`/`!=`.
- **Capabilities:** Sync handles and composites/containers containing them are structurally `Frozen` = false (never `Frozen`), even when `Escapable & Copyable & NoDeinit`. Copying/dropping a sync handle (or Copyable composite holding it) is internal atomic refcount/ARC work classified as effect-free (`Pure`); lock-free `public let` reads emit no `Sync` effect. Only monitor method calls and `Sync`-deinit drops contribute `Sync` effects.
- **Pure-Read Conditions (Snapshot-First):** External monitor-locking calls, passing a containsSync struct/union or sync handle (or container holding it) as a call argument or closure capture initializer, using one as a method receiver (user `fn`/`take fn`/custom operator), calling higher-order callbacks on sync-bearing containers (`optCounter.filter(...)`), `take`, and dropping a temporary with `Sync` deinit effects are forbidden. **Permitted:** reading a non-sync field (`if ctx.env == "prod"`, `if arr[0].env == "prod"`), lock-free `public let` (`Frozen`) field reads through a sync field (`if ctx.metrics.limit > 0`, `if arr[0].metrics.limit > 0`), non-callback metadata and tag predicates (`count()`, `isEmpty()`, `isSome()`, `isNone()`, `isOk()`, `isErr()`, channel result `isSent()`/`isDisconnected()`/`isFull()`/`isValue()`/`isClosed()`/`isEmpty()`), and unboxed closure captures of permitted non-sync projections (`[ctx.env]`, `[ctx.metrics.limit]`). `ctx.metrics` itself is not a valid capture/pass. `Optional.filter`, any Optional/Result helper/callback slot forming `view T`/`mut T` of a containsSync payload, and free `std.optional.isSome`/`isNone` (which take `view Optional<T>`) are rejected for containsSync payloads—use the built-in `isSome()`/`isNone()` methods.
