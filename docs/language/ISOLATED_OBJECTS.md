# Isolated Fields, `isolated object` & `link T`

This document specifies LILA's static, zero-overhead isolation model: `isolated` fields across all object kinds, whole-object `isolated object` semantics, per-instance `RegionHeap` storage, `link T` (`multiple mut ptr T`) confinement, `where` rules for isolated types, and single-lock-root exclusivity. For synchronized monitors, see [SYNCHRONIZED_OBJECTS.md](SYNCHRONIZED_OBJECTS.md); for pointer conversions, see [POINTERS_AND_OWNERSHIP.md](POINTERS_AND_OWNERSHIP.md).

---

## 1. Per-Instance `isolated` Fields

`isolated` establishes a per-instance exclusive-ownership boundary enforced statically with zero runtime overhead.

### Visibility Rules

- `isolated`, `private`, and `public` are mutually exclusive.
- On `object` / `local object`: fields default to `isolated` (`isolated`, `private`, `public` all allowed); methods default to `private` (`isolated`, `private`, `public` all allowed).
- On `isolated object`: **`private` is forbidden** everywhere. Fields and methods default to `isolated`. `public` fields are restricted to **`public let` with `T: Frozen`**. Custom `operator`s must be `public`. `fn init` defaults to `public` and is `public`-only.
- An `isolated` field or method is accessible **only** when the immediate syntactic target is the literal `self` inside a method, `init`, or `deinit` of that object (never `other.field` or `self.child.helper()`). Calling `self.isolatedHelper()` inside `fn init` requires all fields to be definitely initialized first. `isolated` methods cannot satisfy `typespec` requirements.

### Allowed Types, Acquisition & Non-Escape

- Everything reachable from an `isolated` field must be exclusively owned, internally region-confined (`link T` inside `isolated object` only), or deeply immutable (`multiple const ptr T` where `T: Frozen` is permitted across all object kinds and carries no isolation provenance).
- `sync (const | mut) ptr` is forbidden anywhere reachable inside `isolated` fields and any object (`object`/`local object`/`isolated object`/`synchronized object`) fields, as well as inside `newtype` underlying types. It is **allowed** as stored fields/payloads of `struct`, `local struct`, and `union` (including in this object's `where` clause, except mixing `link T` with sync in the same `where`-declared type is rejected); such values may be held as method locals or passed as copyable/`take` parameters subject to normal containment/unborrowability rules, but cannot be stored in `isolated`/object fields.
- Pointer-bearing data enters an `isolated` field only via fresh construction or `take`. Pointer-free copyable values carry no isolation provenance and copy freely.
- **Scoped use & non-escape whitelist:** Isolated pointer-bearing access may only be used in place along `self.<field>`, passed to `view`/`mut` parameters, bound to `let alias: view T := self.<field>`, inspected via read-only borrow `match`, passed to `print`/`println` (when printable), or borrowed by `for..in`/`for view`/`for mut`. It cannot escape via return, globals, field assignment, closures (except read-only `link T` in non-escaping `view (...) -> R` callbacks inside `isolated object`), `invocation`, `newtype`, or custom operators.
- Destructive `take self.slot` is allowed on `isolated var slot: Optional<T>` for any `!Copyable & Escapable` `T` (including inside `deinit`), leaving `None` behind.
- **Transitive path isolation:** Any access `e.f` rooted at an `isolated` field remains isolated regardless of `f`'s declared visibility.

---

## 2. Whole-Object `isolated object`

Generic instance methods on isolated objects follow the same `isolated`/`public` visibility, `link T` confinement, `@lifetime`, and receiver rules as non-generic methods; specialized generic methods are validated after type substitution (see [GENERIC_METHODS.md](GENERIC_METHODS.md)).

- **Non-copyable & stack-movable by default:** Every `isolated object` is `!Copyable` and `!Frozen` (satisfies `NoDeinit` iff it declares no `deinit` and all fields satisfy `NoDeinit`). Whole `isolated object` values move directly via `take` (return via `return take g`, box via `let p: single mut ptr Graph := take g`, pass into `invocation`, channels, or `std.threads.launch` without requiring a `single mut ptr` wrapper when all fields are transferable).
- **Single per-instance isolation domain:** All `isolated` fields of one instance share one `RegionHeap` and one isolation domain. Other instances (`other`) are accessible only via `public` methods and lock-free deeply immutable `public let` (`Frozen`) fields.
- **Explicit `fn init`:** Any object whose field references a `where`-declared type or `link T` must declare an explicit `fn init` (preventing an auto-generated public constructor from exposing internal types).
- **Teardown order:** `deinit` runs first (while `RegionHeap` is still live), then direct fields drop in reverse declaration order, and finally `RegionHeap` reclaims all internal `link T` nodes (freeing any owned `single` allocations and decrementing any `multiple const ptr` refcounts held by those nodes).
- **Restrictions:** Built-in `==`/`!=`, direct `print`/`println`, and `comptime` construction/method execution are rejected on `isolated object`.

---

## 3. `link T` (`multiple mut ptr T`) Confinement

`link T` is the exact shorthand for `multiple mut ptr T` inside an `isolated object`, providing cyclic/graph internal mutable pointers backed by `self`'s `RegionHeap`.

### Where `link T` Is Permitted & Forbidden

- **Permitted:** `isolated object` bodies, `isolated` methods, `init`, `deinit`, and `struct` / `union` / `alias` declarations inside an `isolated object`'s `where` clause (no nested `isolated object` or `synchronized object`; requires `T: Escapable & NoDeinit`). `where`-declared structs/unions follow normal structural rules and may hold `sync (const | mut) ptr` fields, but a `where` type that mixes `link T` with sync anywhere reachable is rejected, and a containsSync `where` type still cannot be stored in any object field.
- **Forbidden:** Outside `isolated object`, in `public` fields/methods, `init`, `operator`, and `type Assoc = ...` signatures, and in `where` free-function signatures.
- **`where` free functions inside `isolated object`:** Cannot accept or return `link T`, **but can accept `view Node` and `mut Node`** (called from `mutating fn` with `helper(mut linkVar)`).

### Allocation, Mutation & Absorption

- Fresh construction `let n: link Node := Node(...)` allocates in `self`'s `RegionHeap`.
- One-way absorption `let n: link Node := take singleMutPtr` moves an existing `single mut ptr Node` (`Node: Escapable & NoDeinit`) into `RegionHeap` inside `mutating fn`/`init`/`deinit`. (`single const ptr` cannot absorb into `link T`.)
- Receiver-gated mutability: inside non-mutating `fn`, `link T` is read-only; mutating or allocating through `link T` requires `mutating fn`, `init`, `deinit`, or a default field initializer.

---

## 4. Borrowing, `match`, Closures & Equality on `link T`

- **Single lock root:** Because internal `link T` nodes may alias or form cycles, `self`'s isolation domain acts as one lock root: multiple `view` borrows in one call are allowed; one `mut` borrow in a `mutating fn` is allowed; `mut` + `mut` or `mut` + `view` from `self` in one call are rejected. Passing `link T` directly into an `isolated` method on `self` (`self.linkNodes(self.head, self.tail)`) is permitted.
- **Pass by reference:** Values accessed through or containing `link T` always pass by reference for `mut T` (never copy-in/copy-out). Reading a `link T` field through `view T` or `mut T` downgrades to `view` (and read-locks a `mut T` root for the derived `view`'s scope).
- **`match` on `Optional<link T>`:** Direct `self.<field>` or `node.<field>` in `mutating fn`/`init`/`deinit` binds `link T` by value (no Read lock). Through read-only `self`, `view`, `mut`, or read-only `link`, `match` binds `view` under a Read lock.
- **`@lifetime` on `isolated object`:** Both `public` and `isolated` methods integrate with `@lifetime(...)` (and `single const ptr` allows non-mutating `@lifetime(self)` calls). Returning a borrow derived through internal `link T` from a `public` method is rejected (allowed inside `isolated` methods and `where` helpers).
- **Local closures:** Inside an `isolated object`, a non-escaping local callback (`view (...) -> R`) passed directly at a call site may capture `link T` read-only (placing a Read lock on `self`).
- **Identity equality:** `link T`, `Optional<link T>`, and `view (link T)` support $O(1)$ slot-identity `==`/`!=` inside `isolated object` (`link`-bearing `struct`s/`union`s reject built-in `==`/`!=`).
- **Cross-thread transfer:** Standalone `link T` cannot cross threads (`ReflectPointerAccess.Isolated`), whereas `single (const | mut) ptr` to a sealed `isolated object` whose internal `link` graph is confined and whose external fields are transferable transfers cleanly via `std.threads.launch` or channels.
