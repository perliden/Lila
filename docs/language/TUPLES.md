# Native Tuples `(T1, T2, ...)`

Tuples are fixed-arity, positional, anonymous product types designed for multi-value returns (such as channel creation and disjoint slice splits) without wrapper structs.

---

## 1. Syntax, Arity & Disambiguation

- **Arity ≥ 2 only:** `()` (0-tuple) and `(T,)` / `(e,)` (1-tuple) are parse errors. `(T)` and `(e)` remain grouping. Trailing commas are allowed for arity ≥ 2: `(1, "hi",)`.
- **Positional access:** Compile-time integer literal indices `.0`, `.1`, etc., including chained `nested.0.1`. Dynamic indices (`pair.i`), exponents, and hex floats are rejected.
- **`->` lookahead disambiguation:**
  - `(Int, String)` is a tuple type; `(Int, String) -> Bool` is a 2-parameter function type.
  - `((Int, String)) -> Bool` is a 1-parameter function taking a tuple.
  - `view (Int, String)` is a read-only borrow of a tuple; `view (Int, String) -> Bool` is a local closure type.
- **No `local (T1, T2)`:** Tuple locality is inferred structurally from element types.

---

## 2. Evaluation, Expected Types & Capability Lattice

- **Strict left-to-right evaluation** with within-literal exclusivity: `(arr.atMut(0), arr.atMut(1))` and `(arr.at(0), arr.atMut(0))` are rejected; `(arr.at(0), arr.at(1))` and `(take self.a, take self.b)` are allowed.
- **Element-wise expected-type propagation:** Numeric sizing, unqualified union variants, `take` freezing/conversions, and fresh-literal `sync mut ptr -> sync const ptr` downgrade all propagate element-by-element. Unannotated `(1, 2.5)` defaults to `(Int, Float)`; `(None, None)` is a type-inference error.
- **Structural capability lattice:** A tuple satisfies `Escapable`, `Copyable`, `NoDeinit`, or `Frozen` **iff every element does**.
- **No implicit behavioral conformances:** Tuples never implicitly conform to `Equatable`, `Comparable`, or `Hashable`.
- **Equality (`==` / `!=`):** Structural element-by-element equality on copyable tuples (including `(view Int, String)`, comparing `view T` by pointed-to value) iff every element supports equality. Rejected on non-copyable tuples, sync-bearing tuples, and `link`-bearing tuples.
- **Printability:** Prints positionally as `(elem0, elem1, ...)`. Both copyable and borrow-only local tuples are printable iff every element is printable; rejected if any element is unprintable (e.g., `sync ptr`, `link T`, functions, channel endpoints, or any containsSync composite).
- **Sync-bearing tuples:** Allowed in `Array`/`FixedArray`/`Optional`/`Result`, and **now allowed in `struct`, `local struct`, and `union` fields/payloads** (including generic and recursive types, subject to `containsSync` storage rules). Still rejected in `object`/`local object`/`isolated object`/`synchronized object` fields, `newtype`, `single const ptr`, `multiple const ptr`, and `link T` wrappers (composites mixing `link T` with sync are rejected). Existing named sync-bearing tuples do not implicitly covary to `sync const ptr`, and containers are invariant; mixed tuples holding both `sync` and `single` handles cannot be passed whole as value parameters. Generic type parameters count toward `containsSync` only when they occur in stored fields: a phantom `T` (e.g., `struct Tag<T> { id: Int }` instantiated as `Tag<AppContext>`) is not sync-bearing.

---

## 3. Destructuring `let`

```lila
let (a, b) := (1, "hi")
let (var left, var right) := arr.splitAtMut(2)    // Disjoint sibling lock group
let (first, _) := makePair()                      // Immediate reverse-order `_` drop
let ((x, y), z) := nestedPair
let (code, weight): (Int32, Float32) := (1, 2.5)
let (p, q) := try openPair()                      // Consumes fresh rvalue from `try`
```

- **Moves & immediate cleanup:** Fresh rvalue destructuring moves non-copyable elements (`single ptr`, `deinit`, `isolated object`) directly with zero copies. Whole-value destructuring `let (a, b) := take pair` moves all elements out of a named `!Copyable` tuple variable and marks `pair` statically `Moved`. `_` wildcards run `deinit` immediately at the end of the `let` statement in reverse positional order (checking enclosing effects). Bare `let (a, b) := pair` without `take` and partial tuple moves (`take pair.0` on non-`Optional` elements) remain rejected. Destructive `take optTuple.0` works on mutable `Optional<T>` elements (`!Copyable & Escapable`).
- **Per-element `var`:** Written inside the pattern (`let (var left, var right) := ...`). Rejected on bare `view`/`mut` elements.
- **File-scope destructuring `let`:** Supported for non-local tuples. Each binding is initialized once by a grouped initializer (no hidden tuple temporary global): non-copyable elements move exactly once, `_` discards drop immediately in reverse positional order, and `public` / `fileprivate` apply to every binding (`public` rejects any `var` element and requires every element to satisfy `Frozen`; per-element `var` bindings remain mutable globals). Module-constant destructuring (e.g. `public let (A, B) := (1, 2)` in a non-entry module) is folded with other module constants for `comptime` evaluation.

---

## 4. Tuple `match` Patterns & Tuple `for` Loops

### Tuple `match` Patterns

- Supports `match pair { (a, b) => ... }` and nested tuple patterns inside union arms (`Ok((a, b))`).
- Product exhaustiveness checks every element domain (e.g., `(Some(_), Some(_))`, `(Some(_), None)`, `(None, _)` exhaust `(Optional<A>, Optional<B>)`). Guarded arms do not contribute to coverage.
- Same three payload modes as unions (consuming rvalue, read-only borrow, and exclusive reborrow). Consuming rvalue matches test all tags/literals before moving any element, forbid `if` guards on move-bound non-copyable arms, and immediately drop `_`-discarded non-copyable elements in reverse positional order.

### Tuple `for` Loops (Implemented)

- `for (a, b) in expr`, `for (var a, b) in expr`, `for (k, _) in entries`, and nested `for ((a, b), c) in expr` destructure each yielded tuple.
- `for view (a, b) in c` and `for mut (a, b) in c` iterate `Contiguous<(A, B)>` / `MutContiguous<(A, B)>`. `for mut` creates a disjoint sibling lock group per element while keeping the container locked; nested `for mut ((a, b), c)` recursively splits sibling locks.
- Rejected: per-element `var` inside `for view`/`for mut`, `for var (a, b)`, and tuple destructuring over scalar ranges (`for (a, b) in 1..5`).

---

## 5. Reflection & v1 Exclusions

- **Reflection:** `reflect.isTuple(T) -> Bool`, `reflect.tupleArity(T) -> Int`, `reflect.tupleElement(T, index: Int) -> ReflectType`. `reflect.kind(T)` returns `"tuple"`, and `reflect.name((A, B))` uses canonical scalar spellings (e.g., `(Int64, String)`). `std.internal.checkTypeTransferable` recursively checks every tuple element for `std.threads.launch` and `std.channels`.
- **v1 exclusions:** No `var (a, b) := ...`, no destructuring reassignment `(a, b) := (b, a)`, no parameter-list destructuring, and no implicit splatting/auto-tupling.
