# LILA — Pointer Syntax, Borrowing, Ownership, `NoDeinit`, `Frozen` & Object-Level `where` Specification (Milestone 1)

**Status:** Final implementation-ready specification (reconciled with `LANGUAGE_REFERENCE.md`)  
**Updated:** December 7, 2026  
**Scope:** Unified explicit heap pointer grammar with required `const`/`mut` and `sync mut ptr T` for `synchronized object`, removal of `multiple mut ptr`, migrating existing `local [mut|multiple] ptr` / `for local [mut]` / `takes` syntax to `view` / `mut` / `take`, keyword & parsing rules, deep immutability, `NoDeinit` and `Frozen` built-in typespecs, `single const ptr` inside `multiple const ptr`, destructive `take` on `Optional<single (const | mut) ptr T>`, updated `isolated` field whitelist, object-level `where` clauses, `ReflectPointerAccess` reflection, and Milestone 1 conformance tests.  
**Deferred to Part 2:** `isolated object` revamp and re-introducing `multiple mut ptr T` strictly inside `isolated object` (and its `where` clauses). *(Note: the existing v1 `isolated object` / `isolated ptr` region implementation and `ReflectPointerAccess.Isolated` variant remain temporarily active until Part 2, except that bare `ptr T` is forbidden everywhere and `isolated ptr T` must be written explicitly.)*  
**Out of Scope (Future):** `sync const ptr T` (read-only / single-writer handles to `synchronized object`), storing `sync` pointers inside user-defined composites, destructive `take` on `Result` and user-defined unions, `take self` method receivers, local-polymorphic generics (`Optional<local? T>` / `Optional<view T>`), `@allocator(arena)`, and `@threadlocal` non-atomic reference counting.

---

## 1. Unified Pointer Grammar, Keywords & Taxonomy

### 1.1 Pointer Grammar & Move Models

All explicit heap pointer types follow a single, context-independent grammar with required aliasing and mutability modifiers:

```ebnf
heap_ptr_type ::= ("single" | "multiple" | "sync") ("const" | "mut") "ptr" type_expr
```

- **Both modifiers are required (`const` is not default):** Every explicit heap pointer must state both its aliasing/synchronization category (`single`, `multiple`, or `sync`) and its mutability (`const` or `mut`):
  - Valid in Milestone 1: `single const ptr T`, `single mut ptr T`, `multiple const ptr T`, and `sync mut ptr T` *(plus v1 `isolated ptr T` temporarily until Part 2)*.
  - `multiple mut ptr T` is removed: Compile-time error everywhere in Milestone 1 (reintroduced strictly inside `isolated object` in Part 2).
  - `sync const ptr T` is reserved: Compile-time error in Milestone 1 (reserved for future read-only handles to `synchronized object`).
  - Omitting either modifier—`ptr T`, `mut ptr T`, `const ptr T`, `single ptr T`, `multiple ptr T`, `sync ptr T`—is a compile-time error everywhere.

- **`synchronized object` and `sync mut ptr T` rules (Milestone 1):**
  - **No bare value form:** A `synchronized object` cannot be held as a bare value type (`Counter`) or behind `single` or `multiple` pointers. Instantiating or holding a `synchronized object` always uses `sync mut ptr T` (e.g., `let c: sync mut ptr Counter := Counter()`). Conversely, `sync mut ptr T` is valid only when `T` is a `synchronized object`.
  - **No user-defined composites:** `sync mut ptr T` is forbidden (directly or transitively) as a field or variant payload of any user-defined `struct`, `union`, `object`, `local struct`, `local object`, or `synchronized object`. Instantiating a generic user composite (such as `Box<T>`) with `sync mut ptr C` or a container holding one fails at monomorphization with a diagnostic naming the concrete instantiation (e.g., `Box<sync mut ptr Counter>`).
  - **Allowed in built-in value containers (no `==`/`!=`):** `sync mut ptr T` is permitted as a type argument to `Array<T>`, `FixedArray<T, N>`, `Optional<T>`, and `Result<T, E>`. Because `sync mut ptr T` is copyable (atomically refcounted), built-in value operations that do not expose a user-visible `view`/`mut` borrow—`count()`, `get(i)`, `set(i, c)`, `add(c)`, `remove`, `swap`, `arr[i]`, `arr[i] := c`, `for c in arr`, `isSome()`, `isNone()`, and `match opt`—work normally, both directly and through `single mut ptr` auto-dereference (e.g., `p.count()` on `p: single mut ptr Array<sync mut ptr Counter>`). Built-in `==` and `!=` are rejected on `sync mut ptr T` and on any built-in container holding `sync mut ptr T` (never silently comparing handle identity).
  - **No user-visible borrowing:** Any user-spelled `view` or `mut` type targeting `synchronized object`, `sync mut ptr T`, or a built-in container holding `sync mut ptr T`—including 2-level forms such as `view (single mut ptr Array<sync mut ptr Counter>)`—is a compile-time error. Borrow-returning container APIs (`at`, `atMut`, `slice`, `mutSlice`, `asSlice`, `asMutSlice`, `splitAt`, `splitAtMut`, `for view`, `for mut`) are rejected on containers of `sync mut ptr T` (monomorphizing `Array<sync mut ptr T>` / `FixedArray<sync mut ptr T, N>` gates those borrow APIs rather than rejecting the container type itself). Internal implicit `self` dispatch on non-borrow-returning methods (`count()`, `add()`, `p.count()`) is unaffected.
  - **By-value container passing (O(N) copy cost):** Passing a container holding `sync mut ptr T` to a plain value parameter (e.g., `fn inspect(a: Array<sync mut ptr Counter>)`) passes by value copy—copying the array buffer and incrementing each element's atomic refcount ($O(N)$, rather than $O(1)$ auto-borrowing). Because `mut Array<sync mut ptr Counter>` is disallowed, helpers that modify an array of sync handles return the modified array.
  - **Generic monomorphization & closures:** Instantiating a generic `view T` or `mut T` parameter/type (e.g., `fn f<T>(x: view T)`) with `sync mut ptr C` or `Array<sync mut ptr C>` fails at monomorphization. Capturing `sync mut ptr T` (or a container holding one) remains forbidden in v1 closures.
  - **Mutating calls on `sync mut ptr` rvalues:** Calling a `mutating fn` directly on a temporary/rvalue of type `sync mut ptr T` (such as `counters[i].increment()` or `getCounter().increment()`) is explicitly permitted, since the handle refers to a live shared monitor rather than a discarded value temporary.

- **Borrows use `view T` and `mut T` exclusively:**
  - `view T` and `mut T` are the sole surface spellings for borrowed references.
  - All `local ... ptr T` forms (`local ptr T`, `local mut ptr T`, `local multiple ptr T`, `local multiple const ptr T`, `local single mut ptr T`, and `local ptr (...) -> R`) are compile-time errors everywhere.

- **`take` replaces `takes` everywhere and applies strictly to `single (const | mut) ptr T` and `Optional<single (const | mut) ptr T>`:**
  - **Receiving & transfer forms:** Parameter prefixes (`take x: single const ptr T`, `take opt: Optional<single const ptr T>`), call sites (`consume(take x)`, `consume(take self.slot)`), closure captures (`[take x]`, `[take opt]`), `invocation` (`invocation f(take x)`, `invocation f(take opt)`), `LiThreads.launch`, `take comptime`, and explicit returns (`return take x`, `return take opt`).
  - **Two distinct move models:**
    - **Static moved-from tracking (`single (const | mut) ptr T` bindings):** Local variables and parameters of type `single (const | mut) ptr T` are tracked statically for use-after-take.
    - **Dynamic `None` replacement (`Optional<single (const | mut) ptr T>` extraction):** Mutable `Optional` places (`var` bindings, `mut` borrows, mutable field paths) and `take Optional` parameters never enter a moved-from state; `take place` extracts the `Optional` and writes `None` back in a single step (§5.1).
  - **No value moves:** Ordinary non-copyable value variables (`deinit` types, structs/arrays containing `single (const | mut) ptr`) never use `take` and never enter a moved-from state—eliminating value move-tracking and partial struct moves. A non-copyable value bound to a local variable stays pinned to its declaring scope (accessible via `view` / `mut` borrows); to transfer ownership across functions, return a local variable, store in a slot, or send across `LiThreads`, allocate it as `single (const | mut) ptr T` and move the pointer with `take`.
  - **Direct rvalue construction:** Fresh rvalue/temporary expressions (such as `WorkItem(...)`) construct directly into their destination without writing `take`.

### 1.2 Keyword Status & Parsing Disambiguation

- **Reserved pointer keywords:**
  - `mut`, `single`, `multiple`, and `ptr` are reserved keywords in the lexer and are disallowed as both value identifiers and user-defined type names.
- **Contextual keywords (`take`, `view`, `const`, `sync`):**
  - Valid as value, parameter, field, and method identifiers (e.g., `list.take(5)`, `let view := 1`, `let sync := true`, `let const := 2`).
  - Disallowed as user-defined type names (`struct view`, `alias const`, `object sync`, `struct take`, etc.) to prevent ambiguities in type position.
- **Disambiguation rules:**
  - **`take` expression vs. call:** `take` followed by whitespace and an identifier or `self` (`take x`, `take self.slot`) parses as an ownership transfer. `take` followed by `(` (`take(x)`, `list.take(5)`) or `:` (`foo(take: 5)`) parses as a function/method call or labeled argument.
  - **`for view` loop:** `for view in views` (a loop variable named `view`) is disambiguated from `for view item in items` by checking whether the token immediately following `view` is `in`.
  - **`view (...)` nested borrow vs. local closure type:** `view (single const ptr U)` (a 2-level nested borrow) is disambiguated from `view (single const ptr U) -> R` (a local closure type) by `->` lookahead immediately following the matching closing `)`.

### 1.3 Complete Pointer Taxonomy (Milestone 1)

| Surface Syntax | Conceptual Model | Aliasing | Mutability | Ownership & Cleanup |
|---|---|---|---|---|
| `single const ptr T` | `single const ptr T` | Single (unique) | Deeply immutable | Owned; deterministic `deinit`; moved via `take`; no reachable `sync mut ptr` |
| `single mut ptr T` | `single mut ptr T` | Single (unique) | Mutable | Owned; deterministic `deinit`; moved via `take`; one-way freeze to `single const ptr T` |
| `multiple const ptr T` | `multiple const ptr T` | Multiple (shared) | Deeply immutable | Shared heap (atomic refcount); copyable; requires `T: Frozen`; allowed everywhere |
| `multiple mut ptr T` | — | — | — | Removed (reintroduced strictly inside `isolated object` in Part 2) |
| `sync mut ptr T` | `sync mut ptr T` | Multiple (synchronized) | Monitor-guarded mutable | Shared heap (atomic refcount); copyable; thread-safe; `T` must be `synchronized object`; unborrowable; forbidden in user composites |
| *(Future)* `sync const ptr T` | `sync const ptr T` | Multiple (synchronized) | Monitor-guarded read-only | Reserved for future read-only handles to `synchronized object` |
| `view T` | `local multiple const ptr T` | Multiple (copyable in scope) | Read-only (transitive, stable) | Non-owning, second-class; read-locks backing root |
| `mut T` | `local single mut ptr T` | Single (exclusive, non-copyable) | Mutable | Non-owning, second-class; exclusively locks backing root |

**Eliminated Forms:**
- `multiple mut ptr T` everywhere.
- `single ptr T`, `multiple ptr T`, `sync ptr T`, bare `ptr T`, `mut ptr T`, and `const ptr T` everywhere.
- Bare `synchronized object` value types (must be `sync mut ptr T`).
- All `local ... ptr T` borrow spellings (including `local ptr (...) -> R` for local closures, replaced by `view (...) -> R`).

---

## 2. Borrowing Syntax, Scoped Views, Loops & Call-Site Markers

### 2.1 Type-Position `view T` and `mut T`

Borrowing has exactly two modes—both strictly pure compile-time lexical locks with zero concurrency exceptions (because `sync mut ptr` cannot be borrowed or placed in user composites):
- `view T`: Always multiple, transitively read-only, and snapshot-stable; freely copyable within its lexical scope.
- `mut T`: Always single, exclusive, and mutable; non-copyable and exclusively locked.

`view T` and `mut T` replace `local [multiple] ptr T` and `local mut ptr T` everywhere borrows appear in LILA:
1. **Parameters:** `fn merge(dst: mut Graph, src: view Graph, take extra: single const ptr Node)`
2. **Local bindings:** `let alias: view Graph := g`, `let mutAlias: mut Graph := mut g`, `let elem := arr.at(0)` (`view T`), `let slot := arr.atMut(0)` (`mut T`). Direct local `mut` aliases use `let` (not `var`) and require the `mut` marker on the right-hand side.
3. **`@lifetime(...)`-governed return types:** `@lifetime(self) fn at(index: Int) -> view T`, `@lifetime(mut self) mutating fn atMut(index: Int) -> mut T`, `@lifetime(a, b) fn pick(...) -> view T`. All existing `@lifetime(...)` rules—defaults on `self` / `mut self`, `@lifetime(immortal)`, `@lifetime(copy source)`, and multi-parameter provenance union—remain unchanged.
4. **Fields of `local object` / `local struct`:** e.g., `Slice<T>` stores `view __Buffer<T>` and `MutSlice<T>` stores `mut __Buffer<T>` (ordinary non-local composites still cannot store `local` / `view` / `mut` fields).
5. **Local closure types:** `view (Int) -> Int` (replacing `local ptr (Int) -> Int`). v1 local closures may capture `view T` (producing a `view (...) -> R` local closure); capturing `mut T` remains disallowed in v1.
6. **2-level nested borrows:** `view (single (const | mut) ptr U)`, `mut (single (const | mut) ptr U)`, `view (multiple const ptr U)`, and `mut (multiple const ptr U)` are valid for container element borrowing (`at` / `atMut` / `for view` / `for mut`), preserving auto-dereference on field access, method calls, and call arguments. (2-level borrows targeting `sync mut ptr U` or containers holding `sync mut ptr U` are disallowed per §1.1.)
7. **Implicit bindings in read-only `match` arms (§2.5).**

`take` remains a parameter prefix. Existing non-escape and lexical borrow-lock rules remain in force (globals, non-local fields, escaping closures, `LiThreads`, Read locks, Exclusive locks, field-path-disjoint exclusivity, and mutable globals with `@sideEffects(State)`)—now also explicitly covering direct local `let` `view`/`mut` aliases and read-only `match` bindings.

### 2.2 Borrowed `for..in` Loops (`for view` / `for mut`)

Existing borrowed collection loops migrate from `for local` / `for local mut` to `for view` / `for mut`:

```lila
for view item in items {       // binds `item: view T` (requires `Contiguous<T>`, Read-locks `items`)
    println(item.val)
}

for mut item in items {        // binds `item: mut T` (requires `MutContiguous<T>`, Exclusively locks `items`)
    item.val := item.val + 1
}
```

All existing semantics (explicit `Contiguous<T>` / `MutContiguous<T>` conformance, Read/Exclusive locking, `@lifetime(...)` early returns, `isolated` fields, and rejection on scalar ranges) remain unchanged. On `Array<sync mut ptr T>` / `FixedArray<sync mut ptr T, N>`, `for view` and `for mut` are compile-time errors; iterate by value with `for c in counters` instead.

### 2.3 Call-Site Markers & Representation Freedom

- `view` (read-only borrow): No call-site marker (`printTotal(list)`).
- `mut` (exclusive mutable borrow): Marker required at call site (`appendBatch(mut list, 1, 5)`).
- `take` (ownership transfer): Marker required at call site (`consume(take item)`).
- Bare call arguments are guaranteed neither to mutate nor to consume the caller's binding; every mutating or destructive handoff is visible at the call site.
- `view T` and `mut T` express an access contract rather than a memory-layout guarantee and do not expose raw memory-address identity. The compiler and backend are free to pass small borrowed values in registers (by value for `view T`, copy-in/copy-out for `mut T`) and pass large or non-copyable values by reference.

### 2.4 Pointer-to-Borrow Auto-Coercion

Values, existing borrows, and pointers automatically coerce to `view T` or `mut T` at call sites where permissions allow (including 2-level nested borrows via auto-dereference per §2.1(6)):

| Caller Holds | Pass to `view T` | Pass to `mut T` |
|---|---|---|
| `x: T` (value; no reachable `sync mut ptr`) | `f(x)` | `f(mut x)` (if `var`) |
| `v: view T` (read-only borrow) | `f(v)` | Compile error (immutable) |
| `m: mut T` (mutable borrow) | `f(m)` (reborrow read-only) | `f(mut m)` (reborrow exclusive; `let` or `var`) |
| `p: single const ptr T` | `f(p)` | Compile error (immutable) |
| `p: single mut ptr T` | `f(p)` | `f(mut p)` (`let` or `var`) |
| `p: multiple const ptr T` | `f(p)` | Compile error (deeply immutable) |
| `s: sync mut ptr T` (or container holding one) | Compile error (`sync` pointers cannot be borrowed) | Compile error (`sync` pointers cannot be borrowed) |

*(Note: Plain value parameters such as `fn inspect(a: Array<sync mut ptr Counter>)` do not use `view` auto-borrowing; they receive a by-value copy of the container per §1.1.)*

### 2.5 Read-Only `match` Binding Rule

Pattern matching on a union reached through a read-only `self` (in a non-mutating `fn`), a `view T`, a `single const ptr T`, a `multiple const ptr T`, or a non-copyable local `let`/`var` union variable produces `view` bindings for any non-copyable or pointer-bearing variant payloads (read-locking the scrutinee root for the arm's scope):
- A pointer payload (`single (const | mut) ptr U` or `multiple const ptr U`) auto-borrows directly as `view U`.
- A non-copyable composite payload (e.g., a `deinit` type or struct containing `single (const | mut) ptr`) binds as `view Composite`.
- Copyable payloads (primitives, copyable structs, and `sync mut ptr U` inside built-in `Optional`/`Result`) continue to bind by value.

*(Contrast with matching directly on a fresh rvalue or `take place`, which moves owned payloads out by value; see §5.1.)*

---

## 3. Built-In Compiler-Derived Typespecs: `NoDeinit` & `Frozen`

Both `NoDeinit` and `Frozen` are built-in, sealed, compiler-derived typespecs—joining built-in numeric typespecs (`SignedInt`, `FloatingPoint`, etc.) as compiler-registered conformances that do not require an explicit `implements` clause. Neither can be redefined or manually listed in an `implements` clause, and both are verified statically at declaration time and erased during generic monomorphization with zero runtime overhead.

### 3.1 `NoDeinit`

Distinguishes pure memory data from resources with custom destructor logic.
- **Recursive definition:** A type `T` satisfies `NoDeinit` if and only if `T` does not declare a `deinit { ... }` block and every field/variant type inside `T` recursively satisfies `NoDeinit`.
- **Built-in type status:**
  - Primitives (`Int*`, `UInt*`, `Float*`, `Bool`, `String`) satisfy `NoDeinit`.
  - Plain function types, owned closure pointers (`single (const | mut) ptr (...) -> R`), and local closure types (`view (...) -> R`) satisfy `NoDeinit` (v1 closures cannot capture `deinit` types).
  - `sync mut ptr T` always satisfies `NoDeinit` (`synchronized object` forbids `deinit` and requires `NoDeinit` fields, so refcount-zero cleanup is pure memory reclamation).
  - `single (const | mut) ptr T`, `multiple const ptr T`, `Array<T>`, `FixedArray<T, N>`, `__Buffer<T>`, `Optional<T>`, `Result<T, E>`, `Range<T>`, and `ClosedRange<T>` satisfy `NoDeinit` if and only if their inner type argument(s) satisfy `NoDeinit`.
  - `Invocation<R>` and `LiThreadHandle<R>` do **not** satisfy `NoDeinit` (dropping them runs resource cleanup or thread detachment).
- **Reflection companion:** `reflect.hasDeinit(T) -> Bool`.

**Spec Rules Unified by `NoDeinit`:**
- `synchronized object`: Requires all fields to satisfy `NoDeinit` (alongside forbidding `deinit` on the `synchronized object` itself). In particular, an `isolated var slot: Optional<single mut ptr T>` inside a `synchronized object` still requires `T: NoDeinit`, intentionally preventing custom-`deinit` resources from running destructors on an arbitrary thread if the monitor drops while holding the slot.
- Closures (v1): Captured values must satisfy `NoDeinit`.
- `Frozen` (below): `Frozen` transitively implies `NoDeinit`.

### 3.2 `Frozen`

Refines `NoDeinit` (`Frozen => NoDeinit`) and defines the exact parametric constraint for types valid behind `multiple const ptr T`:
- **Recursive definition:** A type `T` satisfies `Frozen` if and only if:
  1. `T: NoDeinit` — no `deinit` block on `T` or any nested field.
  2. Deeply immutable & shareable — contains no `single mut ptr`, `sync mut ptr`, `Invocation<R>`, `LiThreadHandle<R>`, owned closure pointers, or local types (`view` / `mut` / `local object` / `local struct`).
- **Built-in type status:**
  - Primitives (`Int*`, `UInt*`, `Float*`, `Bool`, `String`) satisfy `Frozen`.
  - `Array<T>`, `FixedArray<T, N>`, `__Buffer<T>`, `Optional<T>`, `Result<T, E>`, `Range<T>`, and `ClosedRange<T>` satisfy `Frozen` if and only if their inner type argument(s) satisfy `Frozen` (regardless of `__Buffer<T>`'s internal buffer representation).
  - `multiple const ptr U` and `single const ptr U` satisfy `Frozen` if and only if `U: Frozen` (except owned closure pointers; see below).
  - Plain copyable pure function types (`[@pure | @sideEffects(none)] (P...) -> R` — named functions, non-capturing closures, and `@pure` closures capturing only `Frozen` values) satisfy `Frozen`. Effectful stateless function pointers (e.g., `@sideEffects(IO) (Int) -> Int`) are intentionally excluded from `Frozen`.
  - Owned closure pointers (`single (const | mut) ptr (...) -> R`) and local closure types (`view (...) -> R`) never satisfy `Frozen`, because closure capture environments are type-erased and may hold mutable state.
  - `Invocation<R>`, `LiThreadHandle<R>`, and `sync mut ptr T` do not satisfy `Frozen`.
- **Parametric generics:** Generic code can constrain directly on `Frozen` and check `multiple const ptr T` at declaration time:

```lila
fn share<T: Frozen>(take p: single const ptr T) -> multiple const ptr T {
    return take p
}
```

- **Reflection companion:** `reflect.isFrozen(T) -> Bool`.

---

## 4. Deep Immutability, `single const ptr` Inside `multiple const ptr`, & `isolated` Fields

### 4.1 Deep Immutability on `single const ptr`, `multiple const ptr`, and `view`

- **`single const ptr T` and `multiple const ptr T` (Deeply Immutable):**
  - Reading through a `single const ptr T` or `multiple const ptr T` yields read-only access to all reachable fields and nested pointers; mutating any reachable field, taking a `mut` borrow, or calling any `mutating fn` is a compile-time error. (If a `single const ptr Outer` wraps a struct containing a `single mut ptr Inner` field, projecting `c.inner` downgrades its access to read-only—disallowing mutation, `mut` borrows, and `take`.)
  - `sync mut ptr` is forbidden anywhere reachable inside both `single const ptr T` and `multiple const ptr T`. For `multiple const ptr T`, this is enforced parametrically via `T: Frozen`. For `single const ptr T` (which permits `deinit` types and `single mut ptr` fields), the no-`sync mut ptr` check is verified at generic monomorphization (reporting errors at the instantiation site); because `sync mut ptr` cannot appear inside user-defined composites in Milestone 1, this check only needs to inspect `T` directly and through built-in containers (`Array`, `FixedArray`, `Optional`, `Result`).
- **`view T` (Transitively Read-Only & Snapshot-Stable):**
  - Reading through a `view T` (including 2-level nested borrows such as `view (single mut ptr U)`) is strictly and transitively read-only: mutating any reachable field, taking a `mut` borrow, calling any `mutating fn`, or moving out via `take` is a compile-time error. Because `sync mut ptr` cannot be borrowed or placed in user composites, `view T` guarantees a stable, unchanging snapshot for its entire lexical scope with zero exceptions.
- **`let` bindings vs. pointer mutability:**
  - `let` controls binding immutability (cannot reassign the variable or mutate inline value fields), whereas `const` / `mut` controls the heap target. Calling a `mutating fn` or mutating fields through a direct `let single mut ptr T` or `let sync mut ptr T` (including `let` parameters and `sync mut ptr T` rvalues per §1.1) works uniformly across both mutable pointer kinds.

### 4.2 `single const ptr` Inside `multiple const ptr`

Because `Frozen` permits read-only `single const ptr U` (`U: Frozen`), uniquely owned immutable subtrees can be bundled into a shared immutable structure with zero copying:

```lila
struct Family {
    dad: single const ptr Dad
    mum: single const ptr Mum
}

// `bert` and `anna` are `single const ptr` (or frozen from `single mut ptr` via `take`)
let family: multiple const ptr Family := Family(take bert, take anna)
```

**Preserved Guarantees, Runtime Model & Construction Note:**
- **Strictly cycle-free (DAG invariant):** Because construction is eager and no post-creation mutation or interior mutability exists inside a `Frozen` type, pointers can only reference older allocations. Cycles are impossible, so reference counting is 100% complete without a cycle collector.
- **Bottom-up construction:** Because `Frozen` requires all child pointers to be declared `const`, recursive `Frozen` structures (such as trees or DAGs) are constructed bottom-up (children frozen before parents) rather than mutated top-down and published afterward.
- **Thread-safe atomic reference counting:** `multiple const ptr T` uses atomic reference counting so it can be shared freely across `LiThreads` (`@threadlocal` non-atomic refcounting is deferred to future work).
- **Ownership & access safety:** Inside `multiple const ptr Family`, the `single const ptr` fields (`family.dad`, `family.mum`) cannot be copied or moved out via `take`. Callers inspect them through `view` borrows.
- **Lower runtime overhead:** Only the outer `multiple const ptr Family` carries a reference count; `dad` and `mum` remain uncounted `single const ptr` allocations freed as plain memory when `family`'s refcount reaches zero.

### 4.3 `isolated` Fields & Non-Escape Whitelist Updates

Across standard `object` and `synchronized object`, the `isolated` field non-escape whitelist is updated as follows:
- **`multiple const ptr T` allowed & returnable:** Read-only `multiple const ptr T` is permitted inside any `isolated` field (enabling shared configs and swappable `isolated var activeConfig: multiple const ptr Config` inside `synchronized object`). Reading or returning a `multiple const ptr T` out of an `isolated` field is permitted and carries no isolation provenance, because `Frozen` data cannot introduce mutable aliases.
- **Destructive `take` on `isolated var Optional` fields:** Moving out of an `isolated` field via `take` is permitted only on `isolated var` fields of type `Optional<single (const | mut) ptr T>` along `self.<field>` (and mutable inline subfields thereof). Because `None` stays behind, the target was exclusively owned, and active borrow locks reject live `view`/`mut` aliases, this is completely sound. The extracted `Optional<single (const | mut) ptr T>` carries no isolation provenance. (Inside a `synchronized object`, `T` must still satisfy `NoDeinit` per §3.1.)
- **`take self.slot` permitted in `deinit`:** Extracting an owned pointer from `Optional<single (const | mut) ptr T>` via `take self.slot` is allowed inside `deinit` (e.g., to pass a resource handle to a `take` cleanup function), since `self.slot` becomes `None` and prevents double-free. Leaking `view`/`mut` references to `self` or other pointer fields from `deinit` remains forbidden.
- **`sync mut ptr T` forbidden:** `sync mut ptr T` is forbidden inside all user-defined composites, including `isolated` fields (§1.1).

---

## 5. Destructive `Optional` Extraction, Freezing & Sharing Conversions

### 5.1 Destructive `Optional` Extraction (`take place`)

- **Permitted targets:** Moving a pointer out of an `Optional` via `take` is permitted on:
  - Mutable places of type `Optional<single (const | mut) ptr T>`:
    - A local `var` variable (`take opt`),
    - A `mut Optional<single (const | mut) ptr T>` borrow (`take opt`), or
    - A dot-separated field path ending in a `var` field rooted at a valid mutable root: a `var` binding, a `mut` borrow, `self` inside a `mutating fn` or `deinit`, or a `let`/`take` binding of type `single mut ptr T` (including pattern-bound `let single mut ptr` variables such as `n` in `Some(n)` and `take single mut ptr` parameters)—never directly through subscripting (`a[i]`).
  - `take Optional` parameters (`fn f(take opt: Optional<single const ptr T>)`): Because `f` owns `opt`, destructive `take opt` is permitted (leaving `None` behind so `match take opt` and `return take opt` work uniformly), while keeping parameter bindings immutable—reassignment (`opt := None` or `opt := Some(...)`) remains a compile-time error.
- **Subscript idiom & non-`Optional` hint:**
  - Extracting from a container element uses `atMut`: `let slot := arr.atMut(i)` followed by `take slot`.
  - `take` on any non-`Optional` value variable or field, `let` binding or `let` field, read-only receiver, or subscript is a compile-time error. Attempting `take` on a non-`Optional` `mut (single (const | mut) ptr U)` emits a diagnostic hinting to wrap the element in `Optional<...>`.
- **Multi-segment field paths:** For paths such as `self.inner.slot`, every intermediate segment must be either a mutable (`var`) inline value field or a `let`/`var` `single mut ptr` field; no segment may traverse a `view`, `single const ptr`, or `multiple const ptr`.
- **Semantics, evaluation order, `invocation` timing & halting:**
  - `take place` evaluates to the exact `Optional<single (const | mut) ptr T>` previously held in `place` (no implicit covariant freezing inside `Optional`; see §5.2) and writes `None` back into `place` in a single step, ensuring the variable or field is never left uninitialized.
  - In `invocation f(args...)`, an `Optional` `take place` argument evaluates left-to-right and writes `None` immediately when that argument is evaluated (observationally equivalent to deferred commit because exclusivity rejects overlapping accesses in the same argument list and runtime errors halt without unwinding).
  - In overwrite assignments such as `self.slot := Some(take p)`, the right-hand side is evaluated completely before dropping the old value in `self.slot`.
  - Runtime errors halt execution without unwinding, so a half-completed `take` is never observable.
- **Mutation & effect rules:** Destructive `take place` counts as a mutation of `place`:
  - In `@pure`: permitted on function-local `var` variables and `take` parameters (callee-owned; no caller-visible mutation), and illegal on `mut` parameters, `self`, or mutable globals.
  - Illegal on captured variables inside v1 closure bodies.
  - Requires `@sideEffects(State)` when applied to a mutable global.
- **Exclusivity (field-path-disjoint):** `take place` counts as a mutable access to `place`. Field-path-disjoint exclusivity (already enforced on `local struct`) extends to `self` and `mut` borrows: disjoint sibling field extractions such as `f(take self.a, take self.b)` are permitted, while overlapping accesses such as `f(take opt, opt)`, `f(take self.slot, self)`, or `f(self.slot, take self.slot)` are rejected.
- **Receiving forms & `Optional` methods:**
  - `Optional<single (const | mut) ptr T>` is accepted in `take` parameters (`fn consume(take opt: Optional<single const ptr T>)`), `[take opt]` closure captures, `invocation f(take opt)`, `LiThreads.launch` (when `T` is transferable), and `return take opt`.
  - Read-only predicates (`isSome()`, `isNone()`) remain available on `Optional<single (const | mut) ptr T>` via read-only `self`. Consuming/copying helper methods (`expect`, `unwrapOr`, `unwrapOrElse`, `orElse`, `filter`) remain restricted to copyable `T`; `Optional<single (const | mut) ptr T>` is unwrapped via `match` (no `take self` method receivers in Milestone 1).
- **Unwrapping via `match` (guards, wildcards & linked-list pop):**
  - Matching directly on a `take` expression or fresh rvalue (`match take self.slot { Some(p) => ..., None => ... }`) binds `p` as an owned `let single (const | mut) ptr T` that can be moved with `take p` or returned. (A `let` binding such as `let opt := take self.slot` remains immutable and pinned to its scope per §1.1.)
  - `if` guards are forbidden on `match` arms that bind an owned payload moved out of a `take` or rvalue scrutinee.
  - Matching `Some(_)` immediately drops the extracted pointer and runs `deinit` if present.
  - **Conformance idiom (linked-list pop):** Because `match` binds `n` as `let single mut ptr Node` (a valid root for field extraction), popping from a singly linked list requires no extra local `var`:

```lila
match take self.head {
    Some(n) => {
        self.head := take n.next
        return Some(take n)
    }
    None => { return None }
}
```

### 5.2 Freezing, Sharing & Direct Construction

- **One-way freezing (`single mut ptr T` → `single const ptr T`):** Allowed via `take` in declarations, assignments, returns, and function/constructor call arguments (e.g., `Family(take bert, take anna)` or `send(take p)`), provided `T` contains no reachable `sync mut ptr` (§4.1). Write access is permanently relinquished.
- **No implicit `Optional` covariance & expected-type propagation:** `Optional<single mut ptr T>` does not implicitly coerce to `Optional<single const ptr T>`. Expected types propagate into `match` expression branch results and into union variant constructor arguments (such as `Some(...)`), allowing explicit freezing via `match` with expected-type inference on `Some(take p)`:

```lila
let frozen: Optional<single const ptr Node> := match take slot {
    Some(p) => Some(take p)
    None => None
}
```

- **Promoting to shared immutable (`single (const | mut) ptr T` → `multiple const ptr T`):** Symmetrically allowed via `take` in declarations, assignments, returns, and function/constructor call arguments whenever `T: Frozen` (e.g., `let shared: multiple const ptr Person := take p` or `publish(take p)`).
- **Direct rvalue construction:** Fresh value expressions (such as `Family(take bert, take anna)` or `Counter()`) construct directly into `single const ptr T`, `single mut ptr T`, `multiple const ptr T`, or `sync mut ptr T` destinations without writing `take`.

---

## 6. Object-Level `where` Clauses

Extend `where { ... }` (and braceless single-declaration `where <decl>`) from callables to `object` declarations (including `local object` and `synchronized object`), laying the groundwork for Part 2's `isolated object` helpers:
- **Syntax & permitted declarations:** Attach `where { ... }` (with `{` on the same line as `where`) or braceless `where <decl>` directly after the closing `}` of an `object` body. Permitted declarations match callable `where` modules (`fn`, `comptime fn`, compile-time `let` constants, `struct`, `union`, `object`, `newtype`, `alias`, `typespec`/`sealed typespec`, `comptime { ... }`, and module-scoped `open` directives; mutable `var` declarations, visibility modifiers, nested `module` declarations, and executable statements directly inside `where` are disallowed).
- **Non-capturing with explicit generics:** Declarations inside an object's `where` clause do not capture `self` or the outer object's type or `comptime` parameters (helper generics declare their own `<T, ...>` explicitly), matching callable `where` semantics and avoiding monomorphization bloat when the outer object has extra type or `comptime` parameters.
- **Privacy:** `where` declarations are usable in the enclosing object's fields, `init`, `deinit`, and method/operator bodies, and are strictly forbidden outside the object and in all method, `init`, and operator signatures (both `public` and `private`).
- **Collisions & shadowing:** A declaration inside an object's `where` clause cannot collide with the enclosing object's name, its type/`comptime` parameter names, its field or method names, or a visible module name (compile-time error). A method-level `where` declaration that shadows an object-level `where` declaration emits a shadowing warning.
- **Effects:** Helper functions in an object's `where` clause inherit the enclosing object's effective `@sideEffects`/`@pure` bound unless narrowed explicitly.

```lila
object Cache<K: Hashable & Equatable, V, comptime MaxEntries: Int> {
    var stats: Metadata := Metadata(hits: 0, misses: 0)

    public mutating fn recordHit() {
        self.stats := bumpHit(self.stats)
    }
} where {
    struct Metadata {
        hits: Int
        misses: Int
    }

    fn bumpHit(m: Metadata) -> Metadata {
        return Metadata(hits: m.hits + 1, misses: m.misses)
    }
}
```

---

## 7. Diagnostics & Reflection Updates

- **Canonical diagnostic display names:**
  - Unique pointers: `single const ptr T` / `single mut ptr T`
  - Shared immutable pointers: `multiple const ptr T`
  - Synchronized pointers: `sync mut ptr T`
  - Borrows: `view T` / `mut T`
- **Key diagnostic requirements:**
  - Rejecting a generic user composite instantiated with `sync mut ptr` (e.g., `Box<T>`) names the concrete instantiation (`Box<sync mut ptr Counter>`).
  - Rejecting `take` on a non-`Optional` `mut (single (const | mut) ptr U)` emits a hint to wrap the element in `Optional<...>`.
- **New reflection predicates:**
  - `reflect.hasDeinit(T) -> Bool`
  - `reflect.isFrozen(T) -> Bool`
  - *(Note: `reflect.isLocal(T) -> Bool` and `reflect.isPointerMutable(T) -> Bool` distinguish `single mut ptr T` / `sync mut ptr T` / `mut T` from `single const ptr T` / `multiple const ptr T` / `view T`.)*
- **Typed `reflect.pointerAccess(T)`:** Replaces the previous `String` return with the built-in `ReflectPointerAccess` union:

```lila
union ReflectPointerAccess =
    | Single        // `single const ptr` / `single mut ptr`
    | Multiple      // shared deeply immutable `multiple const ptr`
    | Sync          // synchronized monitor handle `sync mut ptr`
    | Local         // `view T` / `mut T`
    | NotAPointer
    | Isolated      // temporary until Part 2 replaces v1 `isolated ptr`
```
