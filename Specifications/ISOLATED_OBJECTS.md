# LILA — Isolated Objects (`isolated object` and `isolated ptr`)

**Status:** Normative Specification (v1 Implemented)  
**Updated:** December 3, 2026

---

## 1. Purpose

Isolated objects provide a way to implement complex data structures with flexible internal pointer relationships while maintaining a strong compile-time guarantee against external pointer aliasing.

The central principle is:

> **An isolated object has exclusive control over all data reachable through its fields. No other part of the program can hold a pointer to that same data while it is stored inside the isolated object.**

This makes it possible to implement doubly linked lists, graphs, trees with parent pointers, LRU caches, and other interconnected data structures without imposing a complex lifetime and borrow-checking system across ordinary LILA code.

The feature complements LILA's existing pointer types (`single ptr`, `multiple ptr`, and `local ptr`) and builds on LILA's field-level `isolated` model (`Specifications/ISOLATION_MODEL_AND_RULES.md`) rather than replacing them.

---

## 2. Comparison with Regions

In programming language design, "regions" cover two related concepts: classic allocation regions (as in Cyclone or Tofte–Talpin) and isolation regions (also called external uniqueness or owners-as-dominators, as in Pony and Project Verona). LILA's `isolated object` is an isolation region expressed directly through LILA's object encapsulation boundary.

| Dimension | Classic Allocation Regions (e.g., Cyclone) | Isolation Regions (e.g., Pony / Verona) | LILA `isolated object` |
|---|---|---|---|
| Core goal | Memory lifetime & bulk deallocation | Aliasing control & data-race freedom | Aliasing control for cyclic/complex data structures |
| External pointers into interior | Allowed, if the region outlives the pointer | Strictly forbidden (zero external aliases) | Strictly forbidden (exclusive external reachability) |
| Internal cycles & aliasing | Allowed freely within the region | Allowed freely within the region | Allowed freely inside the object's isolation domain |
| Memory reclamation model | Tied to a runtime arena; bulk-freed on exit | Usually paired with an arena or per-region GC | Decoupled from the type rule (per-region GC default; arena opt-in future) |
| Moving single items out | Not supported without copying | Supported only for unique/unaliased sub-parts | Supported for unaliased `single [mut] ptr` slots (via `Optional.take()`) |
| Syntactic boundary | Lexical block (`region r { ... }`) | Whole object / actor boundary | Type-level `isolated object` declaration |

The core similarity to isolation regions is the dominator boundary: the enclosing `isolated object` acts as the sole gatekeeper to its internal pointer graph, shifting the invariant from "no aliasing anywhere" to "no external aliasing" so arbitrary internal topologies require zero lifetime annotations. The core difference from classic allocation regions is that isolation is a pointer-reachability guarantee, not a hardwired stack-arena lifetime—allowing LILA to support both per-region cycle reclamation and zero-copy moves across the boundary.

---

## 3. Declaration Syntax and Relationship to Normal `object`

An isolated object is declared at the type level with `[public | private] isolated object`, mirroring LILA's `synchronized object` syntax (`Specifications/SYNCHRONIZED_OBJECTS.md`):

```lila
union TreeNode =
    | Empty
    | Node(
        value: Int,
        left: isolated ptr TreeNode,
        right: isolated ptr TreeNode,
        parent: Optional<isolated ptr TreeNode>
    )

isolated object Tree {
    var root: ptr TreeNode := Empty

    public fn init() {
        self.root := Empty
    }
}
```

### Formal EBNF

```ebnf
isolated_object_decl ::= annotations visibility_opt "isolated" "object" ident
                         generic_params_opt conformances_opt "{" iso_member_list_opt "}"

visibility_opt       ::= ( "public" | "private" )?
iso_member_list_opt  ::= sep_opt ( iso_member ( sep iso_member )* sep_opt )?

iso_member           ::= "type" ident "=" type_expr
                       | "isolated"? ( "let" | "var" ) ident ":" type_expr ( ":=" expr )?
                       | annotations_opt ( "public" | "private" )? "fn" "init" "(" param_list_opt ")" block [ newlines_opt where_clause ]
                       | annotations_opt "deinit" block [ newlines_opt where_clause ]
                       | annotations_opt ( "public" | "private" )? "mutating"? "fn" ident "(" param_list_opt ")" return_type_opt callable_body [ newlines_opt where_clause ]
                       | annotations_opt ( "public" | "private" )? "operator" op_symbol "(" param_list_opt ")" return_type_opt callable_body [ newlines_opt where_clause ]
```

Placement rules mirror `synchronized object`:
- Annotations (such as `@sideEffects(...)`) appear before optional module visibility (`public` or `private`, defaulting to `private`), which appears before `isolated object`.
- Outside an `object` body, `isolated` can only modify `object` (never `synchronized`, `struct`, `union`, `fn`, `let`, `var`, `typespec`, `newtype`, or `alias`).
- Valid scopes match ordinary `object`: top-level file, inside `module`, inside a function/block, inside a `where` module (without `public`/`private`), and in the REPL.

### Rules Distinguishing `isolated object` from Normal `object` and `synchronized object`

1. **Normal `object` stays unchanged:** An object declared without `isolated` remains a standard value-semantic object with `isolated` (default), `private`, and `public` fields.
2. **All fields are `isolated`:** Inside an `isolated object`, `public` and `private` field modifiers are forbidden at compile time. Every `let` and `var` field belongs to the instance's single shared isolation domain. Because LILA object fields already default to `isolated` when visibility is omitted, developers may write either `isolated var root: ...` or simply `var root: ...`.
3. **Methods, `init`, `deinit`, and `operator` keep visibility/annotations:** `public` and `private` remain valid on methods (`fn`, `mutating fn`), `fn init`, and `operator`; `deinit`, `@sideEffects(...)`, and `@pure` (on non-mutating methods) are supported.
4. **Shared per-instance domain (`self` only):** All fields of a single `isolated object` instance share one isolation domain (for example, `head` and `tail` in a doubly linked list may freely point to the same nodes). Isolation remains strictly per-instance:
   - A method can access `self`'s fields, never `other`'s fields on another instance of the same type (`LP`/isolation literal-`self` rule).
   - **Same-type `private` method confinement:** Any `private` method on an `isolated object` whose parameter or return types mention `isolated ptr` or an isolation-confined type may **only** be called on literal `self` (e.g. `self.helper(...)`), never on another instance (`other.helper(...)` or `self.child.helper(...)`). This prevents a method taking two `Graph` instances from wiring a node from `self`'s domain into `other`'s domain.
5. **Non-copyable value semantics:** Because an `isolated object` owns a per-instance isolation domain (`RegionHeap`), it is **non-copyable** (`LP011`) and cannot be placed behind `multiple [mut] ptr` (`LP013`). It can live in local `var`/`let` bindings, be passed via Option B read-only borrows or `local [mut] ptr`, or be wrapped in `single [mut] ptr` and transferred explicitly via `takes`.
6. **Built-in `==`/`!=` and `print`/`println`:** Built-in structural equality (`==`, `!=`) and direct `print`/`println` are rejected on `isolated object` (preventing infinite traversal on cyclic internal graphs). Custom `operator ==`/`!=` remain supported (with non-confined signatures).
7. **Compile-time execution and reflection:** Constructing or calling methods on an `isolated object` inside `comptime` is rejected in v1 (region heaps exist only at runtime). Compile-time reflection supports:
   - `reflect.isIsolated(T) -> Bool` (`true` for `isolated object`, `false` for ordinary `object`, `synchronized object`, `struct`, `union`, etc.).
   - `reflect.isObject(T) -> Bool` (`true` for `isolated object`) and `reflect.kind(T) == "object"`.
   - `reflect.pointerAccess(isolated ptr T)` returns `"isolated"`.

### Comparison: `object` vs. `isolated object` vs. `synchronized object`

| Aspect | Ordinary `object` | `isolated object` | `synchronized object` |
|---|---|---|---|
| Semantics | Value type (copyable unless `single ptr`/`deinit`) | Value type, always **non-copyable** (`LP011`) | Implicit shared heap handle |
| Field visibilities | `isolated` (default), `private`, `public` | **`isolated` only** (`private`/`public` forbidden) | `var`: `isolated` only; `let`: `isolated`/`private`/`public` |
| Internal cyclic pointers (`isolated ptr`) | Forbidden | **Allowed** (shared per-instance domain) | Forbidden (v1) |
| Bare `ptr T` meaning in fields/private/bodies | `single ptr T` | **`isolated ptr T`** | `single ptr T` |
| Extractable `single [mut] ptr` slots | Yes | Yes (via `Optional.take()` / `takes`) | Yes |
| `deinit` & `operator` | Allowed | Allowed | Forbidden |
| `@sideEffects(...)` / `@pure` | Allowed | Allowed | `@sideEffects(none)` mandatory; `@pure` forbidden |
| Built-in `==`/`!=` & `print`/`println` | Allowed (when fields allow) | Forbidden (custom `operator ==` allowed) | Forbidden |
| Explicit `single ptr` / `local ptr` wrapper | Allowed | Allowed (`multiple ptr` forbidden `LP013`) | Forbidden (`LP009`) |
| Cross-`LiThread` transfer | By value if transferable | Forbidden (v1) | Always transferable |
| `comptime` instantiation | Allowed (without custom `init`) | Forbidden (v1; `reflect.*` allowed) | Forbidden (`reflect.*` allowed) |

---

## 4. Internal Pointer Syntax (`ptr` vs. `isolated ptr`)

Inside an `isolated object`, internal links are externally isolated to the enclosing `isolated object`, while internally aliasable—multiple nodes inside the same instance may freely point to the same target and form cycles.

### Exact Scoping of Bare `ptr T` vs. `isolated ptr T`

To keep `isolated object` bodies readable while keeping external interfaces unambiguous:

| Syntactic Position | Bare `ptr T` | Bare `mut ptr T` | Explicit `single [mut] ptr T` | Explicit `isolated ptr T` |
|---|---|---|---|---|
| Inside `isolated object`: **fields** & default initializers | **`isolated ptr T`** | **Error** (write `single mut ptr T` or `ptr T`) | `single [mut] ptr T` | `isolated ptr T` |
| Inside `isolated object`: **`private` method signatures** | **`isolated ptr T`** | **Error** | `single [mut] ptr T` | `isolated ptr T` |
| Inside `isolated object`: **method / `init` / `deinit` bodies & `where` helpers** | **`isolated ptr T`** | **Error** | `single [mut] ptr T` | `isolated ptr T` |
| Inside `isolated object`: **`public` method signatures, `fn init` params, `operator` signatures** | `single ptr T` | `single mut ptr T` | `single [mut] ptr T` | **Error** (cannot cross boundary) |
| Outside `isolated object` (standalone `struct`, `union`, normal `object`, free `fn`, `main`) | `single ptr T` | `single mut ptr T` | `single [mut] ptr T` | Allowed only in standalone `struct`/`union` helper types |

```lila
struct Node<T> {
    value: T
    connections: Array<isolated ptr Node<T>>
}

isolated object Graph<T> {
    var nodes: Array<ptr Node<T>>   // bare `ptr Node<T>` -> `isolated ptr Node<T>`

    private fn firstNode() -> Optional<ptr Node<T>> {   // bare `ptr` -> `isolated ptr`
        return self.nodes.first()
    }

    public mutating fn addValue(v: T) {
        let n: ptr Node<T> := Node(value: v, connections: [])  // bare `ptr` -> `isolated ptr`
        self.nodes.add(n)
    }
}
```

> **Note on Future Syntax:** A separate upcoming LILA design project will focus on compacting LILA's pointer syntax across the language. The `isolated ptr` and `ptr` forms shown here are provisional for this specification and will evolve cleanly once the compact pointer syntax is finalized.

### Why Reuse `isolated`?

Using `isolated` across `isolated object`, fields, and `isolated ptr` keeps LILA's keyword budget tight and ties the entire feature to one consistent rule: **nothing marked `isolated` can ever escape `self`**.

- **Zero parsing ambiguity:** `isolated` appears in disjoint grammatical positions—type headers (`isolated object`), member field modifiers (`isolated var`), and type expressions (`isolated ptr T`).
- **No visibility-keyword collision:** Unlike `internal` (which denotes module/package visibility in Swift, C#, and Kotlin), `isolated` unambiguously signals a memory/aliasing boundary.
- **No `isolated mut ptr`:** Writing `isolated mut ptr T` or `mut isolated ptr T` is a syntax error. Mutability of `isolated ptr` is determined contextually by the enclosing method's receiver mutability (`mutating fn`, `fn init`, and `deinit` permit mutation through `isolated ptr`; non-mutating `fn` treats all `isolated ptr` links as read-only).

### Operations on `isolated ptr T`

1. **Aliasing & copying within the domain:** Inside an `isolated object` (and its `where` helpers), `isolated ptr T` is freely copyable without `takes` (`let a := self.root; let b := a`), may be stored in `Array<isolated ptr T>`, `Optional<isolated ptr T>`, or confined helper `struct`/`union`s, and may form cycles.
2. **Contextual mutability:**
   - Inside `mutating fn`, `fn init`, or `deinit`, mutating fields or calling `mutating fn` through an `isolated ptr` (e.g. `let n := self.nodes[0]; n.value := 42` or `n.connections.add(other)`) is **allowed**, even when the handle variable is bound with `let`.
   - Inside a non-mutating `fn`, mutating through an `isolated ptr` is a compile-time error.
3. **Pointer identity (`==` and `!=`):** Comparing two `isolated ptr T` values (or two `Optional<isolated ptr T>` values) with `==` or `!=` compares **pointer/slot identity** in $O(1)$ without traversing pointee structures—safe on cyclic graphs.
4. **Auto-dereference in `match`:** Matching on an `isolated ptr UnionType` expression (e.g. `match self.root { Empty => ..., Node(v, l, r, p) => ... }`) automatically dereferences the pointer and matches the pointee union.
5. **Resource boundary on `isolated ptr T` pointees:** Because `isolated ptr` nodes are managed by the instance's per-region collector (`RegionHeap`) and torn down in bulk when the `isolated object` is destroyed, the pointee type `T` of an `isolated ptr T` **cannot** contain:
   - `deinit` (on a `struct` or `object`),
   - `single [mut] ptr` (which requires deterministic single-owner cleanup),
   - `multiple [mut] ptr` (which breaks isolation),
   - `isolated object`, `synchronized object` (directly behind pointer), `Invocation<R>`, or `LiThreadHandle<R>`.
   *(Direct fields of an `isolated object` itself **may** hold `single [mut] ptr`, `deinit` types, and nested `isolated object`s—this restriction applies specifically to types placed behind `isolated ptr`.)*

### Confinement of Helper Types

Any type that mentions `isolated ptr` directly or transitively (e.g., `TreeNode`, `Node<T>`, `Array<isolated ptr Node<T>>`, `Optional<isolated ptr TreeNode>`) is an **isolation-confined type**:

- Its `isolated ptr` fields always mean "isolated to whichever `isolated object` owns this node."
- Isolation-confined types **cannot** be instantiated, stored, matched, or returned outside an `isolated object` (such as in `main()`, globals, normal `object` fields, `synchronized object` fields, `public` method signatures of `isolated object`, `fn init` parameters, `operator` signatures, closures, `invocation`, or `LiThreads`).
- Generic normal types (`Optional<T>`, `Result<T, E>`, `Array<T>`, `FixedArray<T, N>`, and user generic `struct`/`union`s) instantiated with an isolation-confined `T` become isolation-confined types themselves and are checked during monomorphization so they can never leak `T` into globals, `multiple ptr`, `print`, closures, or threads.
- Built-in structural `==`/`!=` is rejected on isolation-confined `struct`s and `union`s (other than `Optional<isolated ptr T>`, which compares identity/tag) to prevent cyclic infinite loops.

---

## 5. Boundary Rules and Recursive Isolation

The compiler enforces isolation recursively across every value reachable from an `isolated object`'s fields:

- **No pointer escape:** No `isolated ptr` (or isolation-confined `struct`/`union`/`Array`/`Optional`) may be returned from a `public` method, passed into or returned from an `operator`, stored in a global variable, written into an external object, captured by an escaping closure, or passed into an `invocation` or `LiThreads.launch`.
- **Value copies cross freely:** Plain pointer-free values (primitives such as `Int` and `Float`, and `struct`s/`union`s containing only pointer-free fields) carry no isolation provenance and may be copied into and out of the object freely.
- **No external `multiple ptr` mixing:** Ordinary external `multiple ptr` values cannot enter or leave an `isolated object`'s fields (`containsMultiplePtr`), preserving the seal against external aliasing.
- **Nested `isolated object`s:** Because an `isolated object` is self-contained at its boundary, one `isolated object` may own another `isolated object` as a direct field, forming a strict tree of non-overlapping isolation domains (each with its own independent `RegionHeap`).
- **Re-entrancy in v1:** Calling a `mutating fn` locks `self` exclusively for the duration of the call under LILA's existing receiver-exclusivity rules (`LP007`), preventing re-entrant callbacks from mutating the same isolated domain mid-operation.

---

## 6. Moving Pointers Into and Out of Isolated Storage (`Optional.take()` & Absorption)

Isolation does not have to be permanent; uniquely owned data can move into and out of an `isolated object` without copying.

### 6.1 Destructive Extraction via `Optional.take()` (Language-Wide)

LILA provides a built-in mutating method on `Optional<T>` everywhere in the language (ordinary local `var`s, `struct` fields, normal `object` fields, `isolated` fields, and `local mut ptr Optional<T>` parameters):

```lila
mutating fn take() -> Optional<T>
```

`opt.take()` atomically swaps `opt` with `None` and returns the previous `Optional<T>` value without dropping any moved-out payload. In addition, `Optional<T>.isSome()` and `Optional<T>.isNone()`—as well as tag-only `match` arms using wildcard `_` patterns—work on `Optional<T>` even when `T` is non-copyable.

Combined with consuming `match` on fresh rvalues (such as the return value of `.take()`), callers and methods can extract `single [mut] ptr` payloads cleanly with zero copying and deterministic single ownership:

```lila
isolated object Buffer {
    var data: Optional<single mut ptr Float>

    public fn init() {
        self.data := None
    }

    public mutating fn store(takes p: single mut ptr Float) {
        self.data := Some(takes p)
    }

    public mutating fn release() -> single mut ptr Float {
        // Swaps `self.data` with `None` and transfers sole ownership out
        match self.data.take() {
            Some(p) => { return p }
            None => { __trap("Buffer is empty") }
        }
    }

    public mutating fn tryRelease() -> Optional<single mut ptr Float> {
        return self.data.take()
    }
}
```

### 6.2 Static-Checking Rule: Two-Tier Ownership

In a general cyclic graph (`Graph`, `Tree`), statically proving that zero internal aliases remain to an arbitrary node is undecidable. To keep move-out 100% statically checkable without runtime reference checks, `isolated object` uses a two-tier rule:

1. **Extractable unique slots (`single [mut] ptr`):** Data moved in via `takes` and kept in a `single [mut] ptr` or `Optional<single [mut] ptr>` field (never aliased internally) retains unique ownership. It can be moved back out later via `Optional.take()`, yielding unisolated ownership provided its payload contains no `isolated ptr` links.
2. **One-way absorption (`single mut ptr T` → `isolated ptr T`):** An `isolated object` may absorb a mutable unique pointer `single mut ptr T` into its internal graph as an `isolated ptr T` using the standard `takes` conversion syntax (e.g., `let node: ptr Node := takes p`, `self.root := takes p`, or `self.nodes.add(takes p)`).
   - **Requires `single mut ptr T`:** Read-only `single ptr T` cannot be absorbed (`LP004`), because `isolated ptr` becomes mutable inside `mutating fn` and conversions in LILA never add mutability.
   - **Resource check:** Pointee `T` must satisfy the `isolated ptr` resource rules (no `deinit`, `single ptr`, `multiple ptr`, or `isolated object`).
   - **One-way door:** Once absorbed into `isolated ptr`, the node can participate in arbitrary internal aliasing and cycles, and can never be converted back out into a `single ptr` or `multiple ptr` (`LP009`).

---

## 7. Benefits and Relationship with Other LILA Features

### Data Structures Enabled

| Data structure | Benefit |
|---|---|
| Doubly linked lists | Direct `prev` / `next` pointers without unsafe code |
| Graphs | Arbitrary multi-node connections and cycles |
| Trees | Bidirectional parent and child pointers |
| Hash maps & caches | Internal cross-references to entries (e.g., LRU list + buckets) |
| Complex collections | Freedom to restructure internal topology safely |

### Integration with LILA's Type System

| Feature | Responsibility |
|---|---|
| `single [mut] ptr` | Exclusive access through a single pointer; movable across boundaries via `takes` |
| `multiple [mut] ptr` | Shared access outside isolated boundaries |
| `local [mut \| multiple] ptr` | Non-escaping, frame-scoped borrowed access |
| `isolated object` & `isolated ptr` | Exclusive external control over a reachable, internally aliasable data graph |
| `Optional.take()` | Language-wide destructive swap extraction from `Optional<T>` (including non-copyable payloads) |
| `@sideEffects` / `@pure` | Static control over external effects and mutation permissions |

---

## 8. Runtime Architecture (`LilaVM` Per-Instance `RegionHeap`)

Because Swift uses ARC (which leaks reference cycles), `LilaVM` does not represent `isolated ptr` links as direct strong Swift class references:

- **Per-instance `VMRegionHeap`:** Each `isolated object` instance owns a `VMRegionHeap` containing a slot table (`[VMValue?]`) and a free-list of recycled slot indices (`[Int]`).
- **Weak-backed handles (`VMRegionSlotRef`):** Every runtime `isolated ptr` is a `.pointer(kind: .isolated, target: .regionSlot(VMRegionSlotRef(region: region, slotID: id)))` where `region` is a `weak` reference—eliminating all Swift ARC cycles.
- **Region activation:** Entering an `isolated object`'s constructor, default field initializers, `mutating`/`fn` methods, or `deinit` pushes the instance's `VMRegionHeap` onto the VM's `regionStack` (restored automatically on return or error unwind). All `isolated ptr` allocations and absorptions allocate into `regionStack.last`.
- **Per-region mark-and-sweep GC (default):** When an allocation finds the free-list empty and `allocationCountSinceGC >= gcThreshold`, `LilaVM` runs a small region-local mark-and-sweep tracing strictly from live call-stack roots (fields of the owning `isolated object`, local `isolated ptr` handles, and active capture/ref cells) into `region.slots`, clearing unreachable slots and pushing their indices back onto `freeList`.
- **Deterministic bulk teardown:** When an `isolated object` goes out of scope (or is otherwise dropped), its `deinit` (if any) runs first while the region is still intact, its droppable fields (such as `single [mut] ptr` slots or nested `isolated object`s) are dropped deterministically, and finally `region.dispose()` clears the entire slot table in one shot with zero ARC leaks.

---

## 9. Probable Future Features (Post-v1)

These capabilities build naturally on `isolated object` and are planned as subsequent phases rather than v1 prerequisites:

1. **Scoped Read-Only Views (`view` / `local multiple ptr`):** Zero-copy read-only views tied to a caller-side origin lock on the owning `isolated object`, with viewpoint adaptation across `isolated ptr` traversal.
2. **Pluggable Allocators (`@allocator(gc)` / `@allocator(arena)`):** Opt-in bump arena allocation for short-lived graphs (keeping extractable `single ptr` slots on the standard heap) and C-backend `LilaRegion*` slab allocators.
3. **Compact Pointer Syntax Integration:** Aligning `isolated ptr` / `ptr` with LILA's upcoming pointer-syntax compaction project (including pointer-mode polymorphism).
4. **Mutation Categories:** `mutates @value` vs. `mutates @structural` annotations and safe structural iteration checks.
5. **$O(1)$ Region Absorption:** Merging a pre-built `isolated object` subgraph into another in constant time.
6. **Concurrency Integration:** Transferring entire `isolated object` instances across `LiThreads` (`Send`) with zero copying, or combining `isolated object` domains with `synchronized object`.

---

## 10. Diagnostics Summary

| Condition | Kind |
|---|---|
| `isolated` used outside `object` on anything other than `object` or `ptr` | Parse Error |
| Annotations or visibility placed after `isolated` on `isolated object` | Parse Error |
| `isolated mut ptr T` or `mut isolated ptr T` | Parse Error |
| Bare `mut ptr T` inside `isolated object` fields, `private` methods, or bodies | Parse Error |
| `public` or `private` field modifier inside `isolated object` | Compile Error (Isolation) |
| `isolated ptr` / confined type in `public` method, `init` params, `operator`, globals, normal `object` fields, `synchronized object` fields, closures, `invocation`, or `LiThreads` | Compile Error (Isolation) |
| Calling a `private` method with confined signature on non-`self` instance (`other.m()`) | Compile Error (Isolation) |
| Mutating through `isolated ptr` in non-mutating `fn` | Compile Error (Pointer / Isolation) |
| Copying an `isolated object` (`LP011`) or placing one / confined type behind `multiple ptr` (`LP013`) | Compile Error (`LP011` / `LP013`) |
| Absorbing read-only `single ptr` into `isolated ptr` | Compile Error (`LP004`) |
| Converting `isolated ptr` to `single ptr` or `multiple ptr` | Compile Error (`LP009`) |
| `deinit`, `single ptr`, `multiple ptr`, or `isolated object` inside `isolated ptr` pointee | Compile Error (`LP013` / Isolation) |
| Built-in `==`/`!=` or `print`/`println` on `isolated object` (or confined `struct`/`union`) | Compile Error (Isolation) |
| Constructing or calling methods on `isolated object` inside `comptime` | Compile Error (Comptime) |
