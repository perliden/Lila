# Pointers & Ownership

This document specifies LILA's explicit heap pointer grammar, ownership transfer (`take`), destructive `take` on `Optional<single (const | mut) ptr T>`, pointer conversions, type eligibility matrix, built-in equality, and printability. For scoped borrowing and `@lifetime(...)`, see [BORROWING_AND_LIFETIMES.md](BORROWING_AND_LIFETIMES.md); for `isolated object` and `link T`, see [ISOLATED_OBJECTS.md](ISOLATED_OBJECTS.md).

---

## 1. Pointer Grammar & Taxonomy

```text
(single | multiple | sync) (const | mut) ptr T
link T    // exact shorthand for `multiple mut ptr T` inside `isolated object`
```

Stack-scoped borrows use `view T` (read-only) and `mut T` (exclusive mutable). Both aliasing and mutability modifiers are mandatory on heap pointers: bare `ptr T`, `mut ptr T`, `const ptr T`, `single ptr T`, `multiple ptr T`, `link ptr T`, and `sync ptr T` are compile-time errors (`link (P) -> R` is also rejected—use `view (P) -> R`).

| Surface Syntax | Owners / Sharing | Pointee Access | Capabilities & Notes |
| :--- | :--- | :--- | :--- |
| `single const ptr T` | Unique (1) | Deeply immutable | Requires `T: Escapable`; `Escapable`, `!Copyable`, `!Frozen`, `NoDeinit` iff `T: NoDeinit`; moved via `take`; no reachable `sync` ptr |
| `single mut ptr T` | Unique (1) | Mutable | Requires `T: Escapable`; `Escapable`, `!Copyable`, `!Frozen`, `NoDeinit` iff `T: NoDeinit`; moved via `take`; freezes to `single const ptr T` or absorbs into `link T` (see restrictions for `containsSync(T)` below) |
| `multiple const ptr T` | Shared (atomic refcount) | Deeply immutable | Requires `T: Frozen`; `Escapable & Copyable & NoDeinit & Frozen`; thread-safe |
| `link T` (`multiple mut ptr T`) | Shared inside `isolated object` (cycles allowed) | Receiver-gated (`fn` = read-only, `mutating fn`/`init`/`deinit` = mutable) | Confined to `self`'s `RegionHeap`; requires `T: Escapable & NoDeinit`; `Escapable & Copyable & NoDeinit` (`!Frozen`) |
| `sync const ptr T` | Shared (atomic refcount, monitor-guarded) | Read-only (non-mutating `fn` & lock-free `public let`) | `T` must be `synchronized object`; `Escapable & Copyable & NoDeinit` (`!Frozen`); implicit one-way downgrade from `sync mut ptr T`; unborrowable; allowed in built-in containers and `struct`/`local struct`/`union` fields/payloads |
| `sync mut ptr T` | Shared (atomic refcount, monitor-guarded) | Monitor-guarded mutable | `T` must be `synchronized object`; `Escapable & Copyable & NoDeinit` (`!Frozen`); unborrowable; allowed in built-in containers and `struct`/`local struct`/`union` fields/payloads |
| `view T` | Stack-borrowed | Deeply immutable (transitive) | `!Escapable`, `Copyable`, `NoDeinit`, `!Frozen`; dropping never runs `T.deinit` |
| `mut T` | Stack-borrowed (exclusive) | Read-write | `!Escapable`, `!Copyable`, `NoDeinit`, `!Frozen`; dropping releases lock only |

- **Deep immutability:** `single const ptr T`, `multiple const ptr T`, and `view T` are transitively read-only; traversing a nested `single mut ptr` field through any read-only pointer or borrow yields read-only access.
- **No null or raw pointers:** Every pointer refers to a live allocation. Use `Optional<single (const | mut) ptr T>` for nullable unique slots.
- **Contextual keywords:** `take`, `view`, `const`, `sync`, and `link` are contextual keywords (usable as variable/method names, disallowed as user type names); `mut`, `single`, `multiple`, and `ptr` are reserved.

---

## 2. Allocation & Ownership Transfer (`take`)

There is no `new` keyword. Initializing or assigning a fresh value expression `T(...)` to a pointer-typed slot allocates on the heap (or on `self`'s `RegionHeap` for `link T`). Constructing a `synchronized object` (`Counter()`) directly produces a `sync mut ptr Counter`.

### Generalized Whole-Value `take`

Ownership transfer uses **`take`** on any whole **`!Copyable`** local variable or `take` parameter. Plain non-`take` parameters never consume their arguments (passing `take expr` to a non-`take` parameter is a compile error; fresh `!Copyable` rvalues stay caller-owned read-only temporaries; generic `x: T` monomorphized to a unique pointer remains read-only borrowed), and concrete `single (const | mut) ptr U` parameters must declare `take` (write `view U` to borrow):

- `single (const | mut) ptr T`
- `isolated object` (stack-movable directly without wrapping in `single mut ptr`)
- `deinit` objects and structs
- Composites, unions, and tuples transitively containing any `!Copyable` field (including `!Copyable` containsSync structs/unions, which require `take` because they can neither auto-borrow nor copy)
- Non-copyable `local` composites and unions (e.g., `local MutSlice<T>`, `local` `deinit` guards)

Copyable containsSync structs/unions (`AppContext` with only sync handles and copyable fields) are **not** in this move list: they pass by value copy (each sync handle refcount-incremented) and are never auto-borrowed. Explicit generic `x: T` monomorphized to a Copyable containsSync type also passes by value copy; `take x: T` normalizes to a copy. Concrete `take` parameters on Copyable types remain rejected (including `take x: AppContext`). Explicit generic `x: T` instantiated with a `!Copyable` containsSync type rejects without `take`; declare `take x: T` or pass a fresh rvalue.

Valid positions include parameter prefixes (`fn consume(take g: Graph)`), call sites (`consume(take g)`), whole-value tuple destructuring (`let (a, b) := take pair`), consuming method receivers (`(take res).expect("...")`), `try (take res)` / `try take res`, `match take x`, `invocation f(take g)`, `std.threads.launch`, `std.channels` `send`/`trySend`, `take comptime`, and `return take g`. Boxing into a unique pointer (`let p: single mut ptr Graph := take g`, requiring `Graph: Escapable`) is permitted. Pointer-only conversions (freeze, `single -> multiple const ptr`, and `single mut ptr -> link T`) remain strictly restricted to direct `single ptr` moves—and all three are rejected when `T` contains sync (e.g., `single mut ptr AppContext` cannot freeze, promote, or absorb into `link`). `take` is not required for the `sync mut ptr -> sync const ptr` downgrade.

**Exclusions:**
- **Global whole-value `take`:** Forbidden on top-level `let`/`var` globals. Wrap movable global state in `var g: Optional<T>` for destructive extraction (requiring `@effects(Globals.Write)`). Ordinary top-level `let`/`var` globals holding containsSync types follow existing global rules: reading a non-`Frozen` top-level `let` global requires `Globals.Read` (no new `Frozen` requirement on top-level `public let` globals), whole-value `take` stays forbidden, a `comptime` constant requires `Frozen` (so containsSync values are not comptime constants), and `@lifetime(immortal)` remains `Frozen`-only. Object `public let` fields still require `Frozen` (so containsSync values remain banned from object fields).
- **Bare borrows:** Forbidden on bare `mut T` or `view T` (pass `mut T` via `mut` reborrow).
- **Partial moves:** `take s.field` and `take pair.0` remain compile-time errors on non-`Optional` fields (a mutable `Optional<T>` field inside a containsSync struct can still be destructively taken via `take m.slot`, which forms no `view`/`mut`).
- **Closure captures:** `[take x]` applies to `!Copyable & Escapable` whole variables/parameters and destructive `Optional<T>` places; see [CLOSURES.md](CLOSURES.md).

```lila
isolated object Graph {
    var count: Int := 0
    public mutating fn addNode() { self.count := self.count + 1 }
    public fn size() -> Int = self.count
}

fn buildGraph() -> Graph {
    var g: Graph := Graph()
    g.addNode()
    return take g
}

fn boxGraph() -> single mut ptr Graph {
    var g := buildGraph()
    return take g    // Boxes `g` onto the heap without copying (`Graph: Escapable`)
}
```

### Generic `take` Parameters & Copyable Ergonomics

When a function declares `fn f<T>(take x: T)`:
- **Concrete `Copyable` call site (`T = Int`):** Callers may pass `f(n)` (copying `n`, leaving `n` `Live`) or `f(take n)` (still copies).
- **Concrete `!Copyable` call site (`T = Graph`):** Callers must write `f(take g)` on named variables (marking `g` `Moved`), or pass a fresh rvalue directly.
- **Inside generic body on unconstrained `<T>`:** `take v` is always valid and parametrically marks `v` statically `Moved`. At monomorphization it lowers to a move if `T` is `!Copyable` and a copy if `T` is `Copyable`.
- **Concrete non-generic `Copyable` parameter:** `fn bad(take x: Int)` remains a compile-time error.

### Static Move Tracking (`Live`, `Moved`, `MaybeMoved`) & Drop Flags

Every movable binding is statically `Live`, `Moved`, or `MaybeMoved`:
- Any read, borrow (`view`/`mut`), method call, field/subscript write, or second `take` on a `Moved` or `MaybeMoved` binding is a compile-time error.
- Whole-variable reassignment (`var x := ...; x := makeNew()`) transitions `x` back to `Live` (dropping the old value unconditionally if `Live`, or guarded by its drop flag if `MaybeMoved`). `let` bindings and `take` parameters cannot be reassigned after a move.
- Conditional moves across `if`/`match` arms yield `MaybeMoved` at the join point and emit a hidden stack boolean drop flag covering normal scope exit, early `return`, `break`/`continue`, and runtime traps. Bindings statically `Live` or `Moved` on all paths emit zero drop-flag overhead.
- Moving a binding declared outside a `while`/`for` loop inside the loop body is a compile-time error unless every path back to the header unconditionally reassigns or exits.
- Unconditional moves transfer responsibility for `effectiveDeinitEffects(T)` to the destination; `MaybeMoved` bindings retain their drop-effect requirement in the source scope.
- Taking a binding while an active lexical `view` or `mut` borrow lock is in scope, or overlapping within a single call/invocation/tuple literal (`f(take g, g)`, `(take g, g)`), is rejected. Moving a `local` composite keeps its backing container borrow lock active until the enclosing block exits.

### Destructive `take` on `Optional<T>` & Precedence Rule

Destructive `take optPlace` generalizes to `Optional<T>` for any `!Copyable & Escapable` `T` (including containsSync payloads), atomically extracting the value and writing `None` back so `optPlace` stays `Live`:

- **Mutable `Optional<T>` places → destructive extraction:** `var opt: Optional<T>`, `mut Optional<T>` borrows, and mutable dot-separated field/tuple paths ending in a `var` field of type `Optional<T>` (including through `let single mut ptr` or `self` in `mutating fn`/`take fn`/`init`/`deinit`) extract destructively, write `None` back, and keep the place `Live`. Permitted inside `deinit` (`take self.slot`) for clean resource handoff. A mutable `Optional<T>` field inside a containsSync struct works the same way (`take m.slot`), regardless of whether the slot type contains sync, because no `view`/`mut` is formed.
- **Immutable `let` and `take` parameters of type `Optional<T>` → whole-value move:** `take opt` moves the entire `Optional<T>` value and marks `opt` statically `Moved` without mutating an immutable binding. (Bind `var opt := ...` explicitly if you need to inspect `opt.isNone()` after `take opt`.)
- **Rejected:** Inside `@effects(Pure)` on external roots, inside Pure-Read Conditions, on subscript `a[i]` (use `let slot := a.atMut(i)` then `take slot`), along any path traversing `link T`, and under active borrow/`for` locks. Requires `@effects(Globals.Write)` on mutable globals. (`Optional.take()` does not exist.)
- **No implicit covariance:** Destructive `take` extracts the exact stored type. Expected-type `Some(take p)` or binding conversion freezes `single mut ptr -> single const ptr`.
- **`let` handles & mutated monitors:** `let` still forbids field assignment, whole-value mutation, mutating methods on the containing value, `take`, and binding reassignment. Reading a Copyable sync handle field (or array element, tuple element, or immutable closure capture field) yields an independent handle copy, so mutating methods on the monitor target are allowed even through `let` or rvalues (`ctx.metrics.increment()` on `let ctx`). Reassigning a handle field requires `var ctx`, a `single mut ptr AppContext` place, or `deinit`'s implicit mutable `self`. `single mut ptr` fields are unchanged (mutation through them is already permitted).

---

## 3. Pointer Conversions

| From | To | Allowed? |
| :--- | :--- | :--- |
| `single mut ptr T` | `single const ptr T` | Yes, with `take` (permanently freezes write access); rejected when `T` contains sync (e.g., `single mut ptr AppContext`) |
| `single const ptr T` | `single mut ptr T` | No |
| `single (const \| mut) ptr T` | `multiple const ptr T` | Yes, with `take` when `T: Frozen`; rejected when `T` contains sync |
| `Optional<single mut ptr T>` | `Optional<single const ptr T>` | No implicit covariance on `take opt`; freeze via `match take opt` + `Some(take p)` or expected-type `Some(take p)` |
| `multiple const ptr T` | `single (const \| mut) ptr T` | No |
| `single mut ptr T` | `link T` | Yes, with `take` when `T: Escapable & NoDeinit` inside `isolated object` `mutating fn`/`init`/`deinit` (one-way absorption into `RegionHeap`); rejected when `T` contains sync |
| `single const ptr T` | `link T` | No |
| `sync mut ptr T` | `sync const ptr T` | Yes, implicit one-way downgrade (no `take`); applies to fresh expressions in expected-type positions (annotated `let`/`var`, call arguments/returns, labeled/positional struct and union variant construction including nested, `Some`/`Ok`/tuple/array element expected types, field reassignment `ctx.cache := mutCache`, and subscript assignment). Existing named values/containers/arrays never covary (`Box<sync mut ptr C>` does not convert to `Box<sync const ptr C>`); unannotated generic construction `Box(val: mutCache)` keeps `Box<sync mut ptr C>` without premature downgrade |
| `sync const ptr T` | `sync mut ptr T` | No |
| `T` / `single` / `multiple const` / `mut T` | `view T` | Yes (temporary read-only borrow, no `take`) when `!containsSync(T)`; rejected when `T` contains sync (including 2-level `view (single mut ptr AppContext)` and generic `view T` instantiated with a sync-bearing type) |
| `var T` / `single mut ptr T` | `mut T` | Yes, with `mut <place>`, when `!containsSync(T)`; rejected when `T` contains sync |
| `link T` | `view T` / `mut T` | Yes inside `isolated object` (`mut T` in mutable context; passed by reference) |
| `sync (const \| mut) ptr T` | `view T` / `mut T` | No (unborrowable) |

---

## 4. Type Eligibility Matrix

| Pointee Type | `single mut ptr` | `single const ptr` | `multiple const ptr` | `link T` (in `isolated object`) | `sync (const \| mut) ptr` |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `Frozen` value types (primitives, `String`, `Array<T: Frozen>`, deeply immutable `NoDeinit` composites) | Yes | Yes | Yes | Yes | No |
| `single (const \| mut) ptr U` | Yes | Yes (if no reachable `sync`) | No (`!Frozen`) | Yes iff `U: Escapable & NoDeinit` & no reachable `sync` | No |
| `deinit` types (or `single ptr` to `deinit` type) | Yes | Yes | No (`!Frozen`) | No (`!NoDeinit`) | No |
| `isolated object` | Yes | Yes | No (`!Frozen`) | No (nested `isolated object` behind `link` banned) | No |
| Built-in containers AND `struct`/`local struct`/`union` holding `sync (const \| mut) ptr C` | Yes (unborrowable/non-freezable; direct field access/mutation and `take` on mutable `Optional` fields work, but freeze/promote/`link` absorption rejected) | No (no reachable `sync` behind `single const ptr`; checked at monomorphization for generic `T`) | No (`!Frozen`) | No (`sync` forbidden behind `link`) | No |
| `object`/`local object`/`isolated object`/`synchronized object` fields or `newtype` holding `sync (const \| mut) ptr C` | No (fields and newtype wrappers reject containsSync) | No | No | No (and `where` structs/unions mixing `link T` with sync rejected) | No |
| `Invocation<R>`, `LiThreadHandle<R>` | Type-valid (language constructs only produce `single const ptr`) | Yes (canonical handle form) | No | No (`!NoDeinit`) | No |
| Plain 1-word function pointer `(P...) -> R` (and `view ((P...) -> R)`, `single const ptr ((P...) -> R)`, `multiple const ptr ((P...) -> R)`) | Yes | Yes (`Copyable` for bare / `view` / `multiple const`) | Yes iff no ambient effects | Yes (bare / `multiple const`) | No |
| Erased closure (`single const ptr (P...) -> R` / `view (P...) -> R`) | `view`: No; `single const`: Yes | Yes (`single const`: `!Copyable`; `view`: `Copyable`) | No (`!Frozen`) | No (`single const`: `!NoDeinit`) | `view`: Yes |
| Channel endpoints (`OneShot*`, `Sender`, `Receiver`, `Mpsc*`, `Mpmc*`) | Yes (canonical handle form) | Yes (via one-way `take` freeze; permits `isClosed()`, `MpscSender.clone()`, `MpmcSender.clone()`, `MpmcReceiver.clone()`, and `deinit`; `clone()` is also callable on `view` borrows and returns an independent `single mut ptr` with no `@lifetime(self)` lock) | No | No (`!NoDeinit`) | No |
| `synchronized object` | No | No | No | No | Yes (exclusive handle form) |
| `!Escapable` (`view`, `mut`, `local`) or `Void` | No | No | No | No | No |

> [!NOTE]
> **Generic `single const ptr T` & Reachable `sync`:** When `single const ptr T` appears inside a generic declaration, banning reachable `sync (const | mut) ptr` behind `single const ptr` is enforced at **monomorphization time** for each concrete `T`.

---

## 5. Built-In Equality & Printability

### Equality (`==` / `!=`)

- **`single (const | mut) ptr T`, `multiple const ptr T`:** Pointer/allocation identity equality (`true` iff both handles refer to the same heap allocation; rejected if `T` rejects equality, e.g., functions, channel endpoints, `sync`-bearing types, `isolated object`, or non-comparable `link`-bearing types).
- **`view T`:** Pointed-to value equality (iff `T` supports equality; `view (link T)` compares by slot identity).
- **`mut T`:** Rejected (non-copyable local type).
- **`sync (const | mut) ptr T`:** Rejected.
- **ContainsSync composites:** Built-in `==`/`!=` are rejected on any `struct`, `local struct`, or `union` that transitively contains sync handles (structural validation rejects uncomparable sync fields). A Copyable containsSync `union` may define custom `operator ==`/`!=` (overriding `==` does not auto-generate `!=`); structs cannot declare operators.
- **`link T`, `Optional<link T>`, `view (link T)`:** $O(1)$ slot-identity equality inside `isolated object` (`link`-bearing structs/unions reject built-in `==`/`!=`).

### Printability (`print` / `println` / `Debug.println`)

- **`multiple const ptr T`:** Prints pointed-to value (iff `T` is printable).
- **`single (const | mut) ptr T`:** Prints pointed-to value (iff `T` is printable). `print`/`println` non-`take` parameters auto-borrow the pointer read-only and leave the caller's binding `Live`; passing `take p` is rejected because the parameter does not declare `take`.
- **`view T`, `mut T`:** Prints pointed-to value (iff `T` is printable).
- **`sync (const | mut) ptr T`, `link T`, functions/closures, `Invocation<R>`, `LiThreadHandle<R>`, channel endpoints, `Void`:** Rejected at compile time.
- **ContainsSync composites:** `print`/`println`/`Debug.println` are rejected on any `struct`, `local struct`, or `union` transitively containing sync handles (and on containers/tuples of them), because the stored sync handles are unprintable. Copy/drop of sync handles is effect-free; printing is still unprintable.
