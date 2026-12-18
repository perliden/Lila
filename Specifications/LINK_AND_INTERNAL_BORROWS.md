# LILA — Part 2B: Internal `link T` (`multiple mut ptr T`) & Borrowing Rules

**Status:** Normative Specification (Milestone 2B — builds on Part 2A)  
**Updated:** December 16, 2026  
**Prerequisites:** Part 2A (`isolated object` with `isolated` methods and object-level `where` clauses)  
**Scope:** Re-introducing `multiple mut ptr T` with idiomatic shorthand `link T` strictly inside `isolated object`, confinement rules, `view`/`mut` borrowing and single-lock-root exclusivity, cyclic-node soundness, `RegionHeap` allocation, one-way absorption, destructive `take` restrictions, equality/printing, local closures, diagnostics, reflection, and `LiThreads` integration.  
**Out of Scope (Future):** Local-polymorphic generics (`Optional<local? T>` / `Optional<view T>`), `@allocator(arena)`, nested `isolated object` behind `link T`, `sync const ptr T` inside `link T`, and returning `@lifetime`-governed slices/iterators/borrows derived through `link T` to external callers.

---

## 1. `link T` (`multiple mut ptr T`) Syntax & Confinement

`link T` is the idiomatic shorthand for `multiple mut ptr T`, with the full explicit form `multiple mut ptr T` remaining valid as an exact synonym.

- **Contextual keyword:** `link` is a contextual keyword (matching `take`, `view`, `const`, and `sync`)—usable as a value, field, parameter, or method identifier (e.g., `let link := 1`, `obj.link()`), but disallowed as a user-defined type name (`struct link`, `alias link`, etc.). Writing `link ptr T` is a syntax error (`write 'link T' or 'multiple mut ptr T'`). Parenthesized `link (T)` parses identically to `link T` (disambiguated from function types if needed).
- **Where valid:** Valid only inside an `isolated object` body (fields, default field initializers, `init`, `deinit`, and method bodies), `isolated` method signatures (`[isolated] [mutating] fn ...`), and `struct`, `union`, and `alias` declarations inside an `isolated object`'s object-level or method-level `where` clauses. Outside an `isolated object` (and in `newtype`, `object`, `local struct`, `local object`, or `where fn` signatures inside `where`), `link T` / `multiple mut ptr T` is a compile-time error.
- **Signature rules:**
  - Allowed in `isolated` method signatures (`[isolated] [mutating] fn ...`), since those methods are strictly `self`-only.
  - Strictly forbidden in all `public` method, `fn init`, and `operator` signatures (for any `T`, not just `where` types), in `type Assoc = ...` bindings, and in `where` function signatures.
  - Any `isolated object` declaring a field whose type mentions `link T` (directly or transitively) must declare an explicit `fn init` so the auto-generated `public` constructor cannot expose `link T`.
- **Semantics:** Internally aliasable (cycles allowed), receiver-gated mutability (`fn` = read-only, `mutating fn` / `init` / `deinit` = mutable), allocated in the object's per-instance `RegionHeap`, requires `T: NoDeinit`, and cannot escape `self`.

| Form | Aliasing | Mutability | Ownership & Cleanup |
|---|---|---|---|
| `link T` (shorthand for `multiple mut ptr T`) | Multiple (internally aliasable; cycles allowed) | Receiver-gated (`fn` = read-only, `mutating fn` / `init` / `deinit` = mutable) | Per-instance `RegionHeap`; requires `T: NoDeinit`; strictly confined to `self` |

### Pointee Restrictions & Equality / Printing

1. **Pointee restrictions on `link T`:**
   - Requires `T: NoDeinit` (no `deinit` blocks, `single (const | mut) ptr`? — note `single` satisfies `NoDeinit`! External `single (const | mut) ptr` and `multiple const ptr` are allowed inside `link T` nodes; `deinit` structs/objects and `view`/`mut`/`local` types do not satisfy `NoDeinit` and are rejected).
   - **No pointer-to-pointer:** `link (ptr ...)` / `link (link T)` is forbidden.
   - **No nested `isolated object`:** Placing an `isolated object` directly or transitively behind `link T` is forbidden for now *(future note: may be revisited; nested `isolated object`s currently live as direct fields with independent `RegionHeap`s)*.
   - **No `sync` pointers:** Both `sync mut ptr` and future `sync const ptr` are forbidden anywhere reachable inside `link T` *(future note: revisit whether read-only `sync const ptr` could be allowed later)*.
2. **Equality (`==` / `!=`) and `print` / `println`:**
   - `link T`, `Optional<link T>`, and `view (link T)` support $O(1)$ **pointer/slot identity** `==` / `!=` (safe on cyclic graphs).
   - Built-in structural `==` / `!=` is rejected on `link`-bearing `struct`s and `union`s (other than `Optional<link T>`) and on `view`s thereof to prevent infinite traversal on cyclic structures.
   - Direct `print` / `println` is rejected on `link T` and any `link`-bearing composite.

### Helper Methods vs. `where` Functions

- **Mutating & `link`-bearing helpers are `isolated` methods:** Any helper accepting or returning `link T` is written as an `isolated` method on the `isolated object` (omitting visibility defaults to `isolated`). Mutability is governed uniformly by `fn` vs. `mutating fn`—preserving Part 1's call-site visibility rule (bare call arguments never mutate) with zero exceptions.
- **Read-only `where` functions:** Free functions in `where` cannot accept or return `link T`, but may take `view Node` for pure/read-only traversal.

```lila
isolated object DoublyLinkedList<T: NoDeinit> {
    var head: Optional<link DllNode<T>>
    var tail: Optional<link DllNode<T>>

    public fn init() {
        self.head := None
        self.tail := None
    }

    public fn count() -> Int {
        return match self.head {
            Some(node) => countChain(node)   // OK: read-only `match` binds `node: view DllNode<T>`
            None => 0
        }
    }

    public mutating fn connectEnds() {
        self.linkNodes(self.head, self.tail) // OK: `isolated mutating fn` on `self`
    }

    // Default visibility in `isolated object` is `isolated` (`self`-only).
    // Inherits `<T: NoDeinit>` directly; `link` allowed in signature.
    mutating fn linkNodes(
        a: Optional<link DllNode<T>>,
        b: Optional<link DllNode<T>>
    ) { ... }
} where {
    struct DllNode<T: NoDeinit> {
        value: T
        prev: Optional<link DllNode<T>>
        next: Optional<link DllNode<T>>
    }

    // Read-only `where` helper — takes `view`, never `link`
    fn countChain<T: NoDeinit>(node: view DllNode<T>) -> Int {
        return match node.next {
            Some(nextNode) => 1 + countChain(nextNode)
            None => 1
        }
    }
}
```

*(Future note: Unwrapping `self.head` with `match` keeps this specification independent of local-polymorphic generics. If LILA adds `Optional<local? T>` later, `Optional<link DllNode<T>>` could coerce directly to `Optional<view DllNode<T>>` without unwrapping first.)*

---

## 2. Borrowing, Exclusivity & Soundness Rules for `link T`

### 2.1 Pointer-to-Borrow Coercion & Handle Mutability

Extends Part 1's coercion table with one row:

| Caller Holds | Pass to `view T` | Pass to `mut T` |
|---|---|---|
| `n: link T` (inside `isolated object`) | `f(n)` | `f(mut n)` (only inside `mutating fn` / `init` / `deinit`) |

- **Receiver-gated `let` / `var` semantics:** Inside `mutating fn`, `fn init`, and `deinit`, `let n: link T` permits mutating pointee fields (`n.value := ...`), calling `mutating fn` on fields, and passing `mut n`; `let` prevents only rebinding `n := ...`. Inside a non-mutating `fn`, mutating through `link T` or passing `mut n` is a compile-time error, while rebinding a local `var cur: Optional<link T>` handle variable (`cur := next`) remains permitted.
- **Containers of `link T`:** `Array<link T>` and `FixedArray<link T, N>` allow by-value access (`arr[i]`, `arr.get(i)`, `for n in arr`), as well as 2-level borrows `view (link T)` and `mut (link T)` (via `at`, `atMut`, `for view`, `for mut`): `view (link T)` auto-dereferences read-only, while `mut (link T)` permits rebinding the slot's handle inside `mutating fn` (mutating fields through `mut (link T)` is rejected per §2.4's downgrade rule).

### 2.2 Exclusivity Rule: Single Lock Root

Because `link T` is confined to `isolated object`, `self` is the sole gatekeeper. Borrowing internal `link T` is sound under one exclusivity rule: treat `self`'s internal isolation domain as a **single lock root**:

- **Multiple `view` borrows from `self` in one call:** Allowed (`compare(n1, n2)`), because nothing can mutate `self` during the call.
- **One `mut` borrow from `self` in a `mutating fn`:** Allowed (`edit(mut n1)`), because `self` is exclusively locked while `edit` runs.
- **Two `mut` borrows—or `mut` + `view`—from `self` in the same call:** Rejected by the exclusivity check (`bad(mut n1, mut n2)` or `bad(mut n1, n2)`), because `n1` and `n2` could alias the same internal node.
- **Lexical locks on `self`:** Holding a `let v: view ... := n1` or `let m: mut ... := mut n1` borrow lock on `self` blocks mutating `self` or mutating through any `n2: link T` (and an exclusive `mut` lock blocks reading through `n2: link T`) for the lexical scope of the lock.
- **Calling `isolated` methods with `link` arguments:** Passing `link T` arguments (or `Optional<link T>`, or `link`-bearing composites) to an `isolated` method on `self` (e.g., `self.linkNodes(self.head, self.tail)`) is permitted because `link` is an internally aliased domain handle rather than an exclusive `mut` borrow; overlapping `mut` or `view` borrows alongside `self` in the same call remain rejected.

### 2.3 Reference Requirement for Cyclic Nodes

Extending Part 1, any value accessed through or transitively containing `link T` (which may form internal cycles) must be passed **by reference** for `mut T`—never copy-in/copy-out—so writes through cyclic internal links cannot be overwritten on return.

### 2.4 Traversal, `match`, Local Closures & Non-Escape Rules

- **Following internal `link T` fields through a borrow:**
  - Reading an internal `link T` field through a `view T` yields a `view` (read-only).
  - Reading an internal `link T` field through a `mut T` (or `mut (link T)`) also downgrades to `view` (read-only)—and read-locks the `mut T` root for the resulting `view`'s lexical scope, preventing mutation through `mut T` while a potentially self-cyclic `view` alias is live. Helpers that need to mutate or rewire internal links are written as `isolated mutating fn` taking `link Node` directly.
- **`match` rules on `link T` and unions containing `link T`:**
  - **Auto-dereference:** Matching directly on a `link UnionType` scrutinee automatically dereferences the pointer and matches the pointee union.
  - **Read-only `match` binding extension:** Pattern matching on a union containing `link T` (such as `Optional<link DllNode<T>>`) reached through a read-only `self` (in a non-mutating `fn`), a `view T`, a downgraded `link` field of `mut T`, or a read-only `link` node binds `view DllNode<T>` directly and read-locks the scrutinee root for the arm's scope.
  - **Mutable-context `match`:** Inside `mutating fn`, `fn init`, or `deinit`, matching directly on `self.<field>` or `node.<field>` (where `node: link DllNode<T>`) binds `Some(n)` as `n: link DllNode<T>` by value with **no** read-lock on `self`, allowing immediate mutation of `self` and `n`.
- **Non-escaping local closures (`view (...) -> R`):**
  - Inside `isolated object` methods, a non-escaping local closure (`view (...) -> R`) passed as a local closure argument may capture a `link T` variable read-only (placing a Read lock on `self` and treating the captured `link T` as read-only inside the closure body).
  - Escaping closures and `invocation` expressions cannot capture `link T` or `link`-bearing values.
- **No escaping `link T` or `link`-derived borrows from `public` methods:**
  - Returning raw `link T` from `public` methods remains strictly forbidden even with `@lifetime(...)`.
  - Returning `@lifetime(...)`-governed borrows, slices, or iterators derived through `link T` from `public` methods to external callers is rejected for now *(future note: revisit allowing internal `view`/`mut` borrows, slices, and iterators derived through `link T` to be returned across `public` `isolated object` boundaries)*. Part 2A's existing `@lifetime(self)` / `@lifetime(mut self)` returns from non-`link` fields on `isolated object` remain valid.

---

## 3. Allocation, Absorption, Teardown & `take` Restrictions

- **Allocating internal `link T`:** LILA's no-`new` rule applies directly—initializing or assigning a fresh `T(...)` expression to a `link T` variable, field, or `isolated` parameter allocates it on `self`'s per-instance `RegionHeap` (allowed in default field initializers, `fn init`, `mutating fn`, and `deinit`, and rejected in non-mutating `fn`):
  ```lila
  let node: link DllNode<T> := DllNode(value: val, prev: self.tail, next: None)
  ```
- **One-way absorption (`single mut ptr T -> link T`):** Inside an `isolated object`'s `mutating fn`, `fn init`, `deinit`, or default field initializer, `let internal: link Payload := take p` moves a `single mut ptr Payload` into `self`'s internal isolation domain permanently (requires `Payload: NoDeinit` and satisfies all `link` pointee rules). Works in all Part 1 transfer positions (declarations, assignments, `Some(take p)` via expected-type propagation, `Array.add(take p)`, `isolated` method arguments, and `deinit`). `single const ptr T -> link T` and `link T -> single/multiple const ptr T` are rejected.
- **No destructive `take` through aliased `link T` nodes:** Part 1's destructive field extraction (`take` on `Optional<single (const | mut) ptr T>` `var` fields) is forbidden on any field path that traverses an internally aliased `link T` node. Extractable unique slots must live directly on the `isolated object` or along unique `single` chains.
- **External heap pointers inside internal nodes & teardown ordering:** `multiple const ptr T` and `single (const | mut) ptr T` targets live on the standard heap outside the object's `RegionHeap`. When an internal `link T` node owns `single (const | mut) ptr` or `multiple const ptr` fields, reclaiming that node during per-region GC or destroying the enclosing `isolated object` frees those `single` allocations and decrements those `multiple` refcounts. On `isolated object` destruction, `deinit` (if any) runs first while `RegionHeap` is still live (and may mutate/allocate `link T`), followed by dropping direct fields in reverse declaration order, and finally disposing `RegionHeap`.

*(Non-normative runtime note: `LilaVM` backs internal cyclic `link T` nodes with a per-instance slot table (`VMRegionHeap`) and weak-backed slot references (`VMRegionSlotRef`) to avoid Swift ARC retain cycles—keeping any slot alive while a live call-stack/drop-stack root references it and reclaiming unreachable slots via iterative mark-and-sweep GC—while a future native/C backend may use per-object GC or opt-in arenas.)*

---

## 4. `NoDeinit`, `Frozen`, Diagnostics, Reflection & `LiThreads`

- **`NoDeinit` & `Frozen` status:** `link T` requires `T: NoDeinit`, satisfies `NoDeinit` (iff `T: NoDeinit`), and does **not** satisfy `Frozen`.
- **Diagnostics:** Primary error messages display `link T` (matching `view T` and `mut T`), with secondary explanatory notes mentioning `(multiple mut ptr T)` where helpful.
- **Reflection:**
  - `reflect.pointerAccess(T)` returns `ReflectPointerAccess.Isolated` for `link T` / `multiple mut ptr T`:
    ```lila
    union ReflectPointerAccess =
        | Single        // `single const ptr` / `single mut ptr`
        | Multiple      // shared deeply immutable `multiple const ptr`
        | Sync          // synchronized monitor handle `sync mut ptr`
        | Isolated      // confined `link T` / `multiple mut ptr T` inside `isolated object`
        | Local         // `view T` / `mut T`
        | NotAPointer
    ```
  - `reflect.name(link T)` and `reflect.name(multiple mut ptr T)` both return `"link T"`.
  - `reflect.isPointerMutable(link T)` returns `true`.
  - `ReflectParamInfo.access()` returns `"isolated"` for `link T` parameters on `isolated` methods.
- **`LiThreads` transferability:** `single (const | mut) ptr` to an `isolated object` containing `link T` graphs remains transferable via `take` (the internal graph is completely sealed with zero external aliases, and `std.threads` recursively verifies node pointee types for transferability); standalone `ReflectPointerAccess.Isolated` (`link T`) is never transferable.
