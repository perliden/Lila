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
| `single mut ptr T` | Unique (1) | Mutable | Requires `T: Escapable`; `Escapable`, `!Copyable`, `!Frozen`, `NoDeinit` iff `T: NoDeinit`; moved via `take`; freezes to `single const ptr T` or absorbs into `link T` |
| `multiple const ptr T` | Shared (atomic refcount) | Deeply immutable | Requires `T: Frozen`; `Escapable & Copyable & NoDeinit & Frozen`; thread-safe |
| `link T` (`multiple mut ptr T`) | Shared inside `isolated object` (cycles allowed) | Receiver-gated (`fn` = read-only, `mutating fn`/`init`/`deinit` = mutable) | Confined to `self`'s `RegionHeap`; requires `T: Escapable & NoDeinit`; `Escapable & Copyable & NoDeinit` (`!Frozen`) |
| `sync const ptr T` | Shared (atomic refcount, monitor-guarded) | Read-only (non-mutating `fn` & lock-free `public let`) | `T` must be `synchronized object`; `Escapable & Copyable & NoDeinit` (`!Frozen`); implicit one-way downgrade from `sync mut ptr T`; unborrowable; built-in containers only |
| `sync mut ptr T` | Shared (atomic refcount, monitor-guarded) | Monitor-guarded mutable | `T` must be `synchronized object`; `Escapable & Copyable & NoDeinit` (`!Frozen`); unborrowable; built-in containers only |
| `view T` | Stack-borrowed | Deeply immutable (transitive) | `!Escapable`, `Copyable`, `NoDeinit`, `!Frozen`; dropping never runs `T.deinit` |
| `mut T` | Stack-borrowed (exclusive) | Read-write | `!Escapable`, `!Copyable`, `NoDeinit`, `!Frozen`; dropping releases lock only |

- **Deep immutability:** `single const ptr T`, `multiple const ptr T`, and `view T` are transitively read-only; traversing a nested `single mut ptr` field through any read-only pointer or borrow yields read-only access.
- **No null or raw pointers:** Every pointer refers to a live allocation. Use `Optional<single (const | mut) ptr T>` for nullable unique slots.
- **Contextual keywords:** `take`, `view`, `const`, `sync`, and `link` are contextual keywords (usable as variable/method names, disallowed as user type names); `mut`, `single`, `multiple`, and `ptr` are reserved.

---

## 2. Allocation & Ownership Transfer (`take`)

There is no `new` keyword. Initializing or assigning a fresh value expression `T(...)` to a pointer-typed slot allocates on the heap (or on `self`'s `RegionHeap` for `link T`). Constructing a `synchronized object` (`Counter()`) directly produces a `sync mut ptr Counter`.

### Static Moved-From Tracking

Ownership transfer uses **`take`** on `single (const | mut) ptr T` variables and mutable `Optional<single (const | mut) ptr T>` places:

- Parameter prefixes: `fn consume(take p: single const ptr Person)`
- Call sites: `consume(take p)`
- Closure captures: `fn [take p] (...)`
- Invocations & threads: `invocation f(take p)`, `std.threads.launch`, `take comptime`
- Returns: `return take p`

After `take p`, `p` is statically moved-from until reassigned (if `var`). Moving `p` inside only some `if`/`match` arms leaves it moved after the join unless every non-moving arm diverges (`return`/`break` handled distinctly: `break` edges contribute their moved state to post-loop state). Moving a loop-outer `single ptr` inside a `while`/`for` loop body requires unconditional reinitialization before the next iteration/`continue` or exiting the loop. Partial moves of bare `single ptr` fields inside structs, objects, or tuples are forbidden (use `Optional<single ptr>` with destructive `take` instead). Fresh rvalues construct directly into pointer parameters/slots without `take`. Local non-copyable ordinary values (e.g., `deinit` structs, `isolated object`s) never use `take`—wrap them behind `single (const | mut) ptr T` to move across functions or threads.

### Destructive `take` on `Optional<single (const | mut) ptr T>`

**In a single step**, `take optPlace` extracts the `Optional<single (const | mut) ptr T>` value from a mutable place and writes `None` back—leaving the place initialized rather than moved-from:

- **Valid places:** mutable `var` binding, `take opt` parameter (cannot be reassigned via `:=`, only extracted via `take`), `mut` borrow, mutable field path (including through `let` `single mut ptr` or `self.<isolated var>`), and mutable tuple field (`take pair.0`).
- **Multi-segment paths:** Every intermediate segment must be a mutable `var` inline value field or a `let`/`var` `single mut ptr` field (never `view`, `single const ptr`, or `multiple const ptr`).
- **Rejected:** Inside `@sideEffects(Pure)`, on subscript `a[i]` (use `let slot := a.atMut(i)` then `take slot`), along any path traversing `link T`, under active borrow/`for` locks. Requires `Globals` on mutable globals. (`Optional.take()` does not exist.)
- **No implicit covariance:** Destructive `take` extracts the exact stored type. Expected-type `Some(take p)` or binding conversion freezes `single mut ptr -> single const ptr`.

---

## 3. Pointer Conversions

| From | To | Allowed? |
| :--- | :--- | :--- |
| `single mut ptr T` | `single const ptr T` | Yes, with `take` (permanently freezes write access) |
| `single const ptr T` | `single mut ptr T` | No |
| `single (const \| mut) ptr T` | `multiple const ptr T` | Yes, with `take` when `T: Frozen` |
| `Optional<single mut ptr T>` | `Optional<single const ptr T>` | No implicit covariance on `take opt`; freeze via `match take opt` + `Some(take p)` or expected-type `Some(take p)` |
| `multiple const ptr T` | `single (const \| mut) ptr T` | No |
| `single mut ptr T` | `link T` | Yes, with `take` when `T: Escapable & NoDeinit` inside `isolated object` `mutating fn`/`init`/`deinit` (one-way absorption into `RegionHeap`) |
| `single const ptr T` | `link T` | No |
| `sync mut ptr T` | `sync const ptr T` | Yes, implicit one-way downgrade (no `take`) |
| `sync const ptr T` | `sync mut ptr T` | No |
| `T` / `single` / `multiple const` / `mut T` | `view T` | Yes (temporary read-only borrow, no `take`) |
| `var T` / `single mut ptr T` | `mut T` | Yes, with `mut <place>` |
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
| Built-in containers holding `sync (const \| mut) ptr C` | Yes | No (no reachable `sync` behind `single const ptr`) | No (`!Frozen`) | No (`sync` forbidden behind `link`) | No |
| `Invocation<R>`, `LiThreadHandle<R>` | Type-valid (language constructs only produce `single const ptr`) | Yes (canonical handle form) | No | No (`!NoDeinit`) | No |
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
- **`link T`, `Optional<link T>`, `view (link T)`:** $O(1)$ slot-identity equality inside `isolated object` (`link`-bearing structs/unions reject built-in `==`/`!=`).

### Printability (`print` / `println` / `Debug.println`)

- **`multiple const ptr T`:** Prints pointed-to value (iff `T` is printable).
- **`single (const | mut) ptr T`:** Prints pointed-to value (iff `T` is printable). Because `print`/`println` are generic `<local? T>(value: T)`, passing a `single` pointer directly consumes it via `take p`—bind a `view` borrow (`let v: view T := p; println(v)`) to print without moving.
- **`view T`, `mut T`:** Prints pointed-to value (iff `T` is printable).
- **`sync (const | mut) ptr T`, `link T`, functions/closures, `Invocation<R>`, `LiThreadHandle<R>`, channel endpoints, `Void`:** Rejected at compile time.
