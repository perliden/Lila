# LILA Scoped Borrowing & Slices — Phase 3 Specification (Final)

This specification defines **Phase 3** of LILA's scoped borrowing and slice system, building on LILA's implemented language specification and the completed Phase 1–2 foundation (`local object`, `local struct`, `@lifetime(...)`, lexical Read/Exclusive borrow locks, `Slice<T>`, `MutSlice<T>`, `StringSlice`, `Contiguous<T>`, and `MutContiguous<T>`; see [UPWARDS_BORROW.md](UPWARDS_BORROW.md)).

### Scope & Compatibility Guardrails

Phase 3 strictly targets LILA's **currently implemented** type, pointer, and reflection systems (`single [mut] ptr`, `multiple [mut] ptr`, `local [mut|multiple] ptr`, `takes`, per-field `isolated`, and string-based `reflect.pointerAccess`). Follow-up proposals discussed elsewhere in the project (`view`/`mut`/`const`/`take` syntax, `NoDeinit`/`Frozen`, type-level `isolated object`, destructive `Optional` field `take`, and union-based `ReflectPointerAccess`) are explicitly **out of scope** for Phase 3.

### Resolved Design Decisions

1. **Stage 3B Deferred:** Stage 3B (`<local? T>` locality-polymorphic generics on `Optional`/`Result`, `tryAt(i) -> local Optional<local ptr T>`, `match` scrutinee locking, and branch provenance unions) is deferred to a follow-up phase. Phase 3 implements Sections 1–3, Stage 3A, and Sections 5–7.
2. **Uniform `.slice` / `.mutSlice` API & `@lifetime(copy self)`:** On `Slice<T>` and `MutSlice<T>`, `.slice(start, end)` and `.mutSlice(start, end)` replace Phase 2's `.subslice` / `.mutSubslice`, providing one uniform method name across `Array`, `FixedArray`, `Slice`, and `MutSlice`. Both use `@lifetime(copy self)` so self-narrowing loops (`s := s.slice(1, s.count())`, `ms := ms.mutSlice(1, ms.count())`) work directly. `StringSlice.subslice` likewise uses `@lifetime(copy self)`. (Existing Phase 2 tests using `subslice`/`mutSubslice` will be updated to `slice`/`mutSlice` when Phase 3 is implemented.)
3. **Direct-Local Shallow Mutability & `multiple mut ptr` Coercion Diagnostic:** Shallow mutability is retained **only** on direct local `let p: single mut ptr T` bindings. Accessing a nested `single mut ptr` field through any read-only path (including a direct local `let h: Holder`, automatic read-only value parameters, `local ptr Holder`, read-only `self` in non-mutating methods, `at(i)`, `for local`, or a top-level `let` global) treats that nested pointer as read-only. Disallowed coercions from `multiple mut ptr T` to `local ptr T` or `local mut ptr T` report `LP009` ("conversion not permitted").
4. **Standard Library Placement & Empty-Slice Helpers:** `MutSlicePair<T>` and `SlicePair<T>` live in `std.collections` (re-exported by `std.prelude`). `Range<T: Integer>` and `ClosedRange<T: Integer>` live in `std.ranges` (re-exported by `std.prelude`). Phase 3 also provides `@lifetime(immortal)` empty-slice helpers: `emptySlice<T>() -> local Slice<T>` in `std.collections` (re-exported in `std.prelude`) and `emptyStringSlice() -> local StringSlice` in `std.string` (also re-exported by `std.prelude`). Multiple `@lifetime(...)` sources may freely mix `copy` and non-`copy` forms (e.g., `@lifetime(copy self)`, `@lifetime(copy a, b)`, `@lifetime(copy a, copy b)`).
5. **Language Reference Updates:** [LANGUAGE_REFERENCE.md](../docs/LANGUAGE_REFERENCE.md) is updated with the implemented Phase 1–2 features alongside this specification, and will be updated with Phase 3 once Phase 3 is implemented and verified.

---

## 1. Cross-Cutting Soundness Rules

Before adding Phase 3 features, the type checker and borrow/exclusivity pass must enforce eight foundational invariants across all Phase 2 and Phase 3 views (`Slice`, `MutSlice`, `StringSlice`, `MutSlicePair`, `SlicePair`, `local [mut] ptr`):

* **General transitive read-only rule on all read-only borrows:** Accessing a nested `single mut ptr` field through **any** read-only path—explicit `local ptr T`, automatic read-only value parameters, read-only `self` in non-mutating methods, direct `let` local bindings of a composite (`let h: Holder`), `at(i)`, `for local`, or a top-level `let` global—treats that nested pointer as read-only (forbidding field writes, `mutating fn` calls, and `local mut ptr` borrows through it). This prevents `f(h, h)` on a `Holder { items: single mut ptr Array<Int> }` from simultaneously slicing through one read-only alias and resizing through the other.
  * Direct local `let` variables holding a `single mut ptr` directly (e.g., `let p: single mut ptr Person := ...; p.age := 42`) retain their existing shallow mutability because they have a single local root already guarded by lexical borrow locks.
  * Calling methods on a `synchronized object` reached through a read-only borrow remains allowed because its monitor synchronizes access.
* **Restrict `multiple mut ptr` coercions at call sites (`LP009`):** Tighten the pointer-conversion rules so `multiple mut ptr T` may coerce **only** to `local multiple ptr T`—never to `local ptr T` or `local mut ptr T` (raising `LP009`, conversion not permitted). This guarantees that any `local ptr` parameter is free of untracked mutable aliases (safe as a `@lifetime(...)` source) and any `local mut ptr` parameter maintains exclusive access.
* **No borrowed views through `multiple mut ptr` or `local multiple ptr` paths (post auto-deref):** Reject deriving any borrowed view (`slice`, `mutSlice`, `at`, `atMut`, `splitAt`, `splitAtMut`, `for local [mut]`, or passing as a `@lifetime(...)` source) from any expression whose access path traverses a `multiple mut ptr` or `local multiple ptr` anywhere along its dereference or field chain—whether directly (`p.slice(...)`) or nested (`w.shared.arr.slice(...)`). Also forbid `local multiple ptr` parameters from appearing in `@lifetime(...)`.
* **Intermediate mutable view locking:** Whenever a borrow (`at`, `atMut`, `slice`, `mutSlice`, `splitAt`, `splitAtMut`, or `for local [mut]`) is derived from an existing mutable local view (`MutSlice<T>` or `local mut ptr T`), the lexical lock table must lock **both** the intermediate view binding (with the new borrow's Read or Exclusive mode) **and** retain its underlying root provenance (e.g., `nums`) for transitive return checking.
* **Mutable global locks vs. `@sideEffects(State)`:** While any mutable top-level `var` global holds an active Read or Exclusive lexical borrow lock, reject **all** calls whose effective side effects include `State` (preventing indirect mutation of the locked global). Calls with `@pure` or non-`State` effects (such as `IO.Console`) remain allowed.
* **Safe reassignment of `var` local views and `local struct` fields:** For any assignment `dst := rhs` where `dst` is a `local` variable or a field of a `local` composite (such as `pair.left`):
  * **Scope-depth check:** Every root path in `rhs`'s provenance must be declared in the same or an enclosing lexical scope relative to `dst`.
  * **Provenance update:** Update/bind `rhs`'s root provenance and lock mode to `dst`'s active lock entry for `dst`'s remaining scope (tracked per field path so assigning `pair.left` does not disturb `pair.right`).
  * **Self-narrowing replacement:** Reassigning a mutable local view from itself (e.g., `ms := ms.mutSlice(1, ms.count())`) is permitted as an atomic lock replacement—checking `ms` as the source, then replacing `ms`'s lock with the narrowed view while keeping all root container locks intact.
* **`invocation` lock inheritance:** When `invocation f(args...)` captures any `local` value (including a temporary view like `invocation sumWindow(nums.slice(0, 3))`), the resulting `single ptr Invocation<R>` is tainted as `local` (non-escaping) **and** inherits the union of all captured local arguments' root provenances and lock modes into the lexical borrow-lock table for the invocation binding's scope.
* **Strict `@lifetime(...)` mutability check:** Any callable returning a mutable `local` type (`local mut ptr T`, `local MutSlice<T>`, `local MutSlicePair<T>`) must declare `mut` on every listed source parameter (`@lifetime(mut p)`) or `copy` of a mutable `local` parameter. Returning a mutable view under a plain read-only `@lifetime(p)` is a compile-time error (`LP004`).

---

## 2. In-Place Borrowed Element Access (`at`, `atMut`, and `swap`)

Because `get(i)` and `a[i]` copy elements by value and are rejected for non-copyable `T` (`single [mut] ptr`, `deinit` types, or composites containing them), Phase 3 adds zero-copy in-place element borrowing and element swapping.

### Required API

Update `Contiguous<T>` and `MutContiguous<T>` in `std.collections` (implemented explicitly via `implements` by `Array<T>`, `FixedArray<T, comptime N: Int>`, `Slice<T>`, and `MutSlice<T>`, noting that `local object` declarations may implement typespecs):

```lila
public typespec Contiguous<T> = object {
    fn count() -> Int
    @lifetime(self)
    fn asSlice() -> local Slice<T>
    @lifetime(self)
    fn at(index: Int) -> local ptr T
}

public typespec MutContiguous<T> = Contiguous<T> & object {
    @lifetime(mut self)
    mutating fn asMutSlice() -> local MutSlice<T>
    @lifetime(mut self)
    mutating fn atMut(index: Int) -> local mut ptr T
    mutating fn swap(i: Int, j: Int)
}
```

* `Slice<T>` implements `Contiguous<T>` (`count`, `asSlice`, `at` only; never `atMut` or `swap`).
* `Array<T>`, `FixedArray<T, comptime N: Int>`, and `MutSlice<T>` implement `MutContiguous<T>` (and thus `Contiguous<T>`).

### Semantics & Rules

* **Works for all element types `T`:** `at`, `atMut`, and `swap` work for both copyable and non-copyable `T` (including `Array<single ptr WorkItem>` and arrays of `deinit` objects), performing zero element copies.
* **`swap(i, j)` semantics:** Validates `0 <= i < count` and `0 <= j < count` (mapped to `offset + i` / `offset + j` on `MutSlice`). When `i == j`, it is a no-op. Otherwise, it exchanges the two buffer slots directly in `__Buffer<T>` with zero copies and zero `deinit` invocations—enabling in-place sorting, reversing, and partitioning on non-copyable collections.
* **Always-checked bounds on `at` / `atMut`:** Runtime verifies `0 <= index < count`, raising a standard runtime bounds trap on failure.
* **Scoped interior borrowing:** Heap pointers (`single` / `multiple`) still cannot point to array elements or struct fields, but `local [mut] ptr T` returned from `at` / `atMut` is explicitly allowed as a stack-scoped interior borrow because the owning container is lexically locked against reallocation, resizing, or destruction while the pointer lives.
* **Container & intermediate locking:** `at(i)` places a Read lock on the receiver and its root container; `atMut(i)` places an Exclusive lock on the receiver and its root container.
* **No moving out with `takes`:** Calling `takes` on an element borrowed via `atMut(i)` (even when `T` is `single [mut] ptr U`) is a compile-time error, preventing uninitialized buffer holes.
* **`synchronized object` elements:** Restrict LILA's "no pointers to `synchronized object`" rule strictly to heap pointers (`single` / `multiple`), permitting `local [mut] ptr MySyncObj` as a borrowed container slot so `Array<MySyncObj>` monomorphizes cleanly with `at` and `atMut`.
* **Nested pointer elements (`Array<single [mut] ptr U>`):**
  * `local [mut] ptr (single [mut] ptr U)` and `local [mut] ptr (multiple [mut] ptr U)` are valid types when produced by `at` / `atMut`.
  * Field access (`.field`) and method calls (`.method(...)`) auto-dereference through the outer `local` pointer to the inner pointer target (respecting the transitive read-only rule for `local ptr`).
  * Passing `local ptr (single [mut] ptr U)` where `local ptr U` is expected—or `local mut ptr (single mut ptr U)` where `local mut ptr U` is expected—auto-dereferences at the call site.
* **In-place mutation vs. whole-slot replacement:** Because LILA has no unary `*p := v` write-through operator, `atMut(i)` supports in-place field writes (`elem.x := 5`) and `mutating fn` calls (`elem.update()`). Whole-element replacement uses `arr[i] := val` / `slice.set(i, val)` (which runs deterministic cleanup on the overwritten slot), and reordering non-copyable elements uses `swap(i, j)`.
* **`isolated` and `@pure` compatibility:** `self.isolatedArr.at(i)` works in any method; `self.isolatedArr.atMut(i)` and `self.isolatedArr.swap(i, j)` work in `mutating fn`, `init`, and `deinit`. `at` is `@pure`; `atMut` and `swap` obey standard `@pure` rules (allowed on function-local `var` containers, disallowed on parameters or `self`).

---

## 3. Disjoint Mutable Splitting (`splitAtMut` & `splitAt`)

To let divide-and-conquer algorithms mutate two non-overlapping halves of the same container simultaneously without violating exclusive locking, add a trusted disjoint splitter.

### Required API

Define in `std.collections` and re-export in `std.prelude`:

```lila
public local struct MutSlicePair<T> {
    left: local MutSlice<T>
    right: local MutSlice<T>
}

public local struct SlicePair<T> {
    left: local Slice<T>
    right: local Slice<T>
}
```

Expose on `MutSlice<T>`, `Array<T>`, `FixedArray<T, comptime N: Int>`, and `MutContiguous<T>`:

```lila
@lifetime(mut self)
public mutating fn splitAtMut(mid: Int) -> local MutSlicePair<T>
```

And for symmetry on `Slice<T>`, `MutSlice<T>`, `Array<T>`, `FixedArray<T, comptime N: Int>`, and `Contiguous<T>`:

```lila
@lifetime(self)
public fn splitAt(mid: Int) -> local SlicePair<T>
```

### Rules & Soundness Requirements

* **Half-open bounds check:** Splits `[0, len)` into `left = [0, mid)` and `right = [mid, len)`. At runtime, `0 <= mid <= len` must hold (`mid == 0` yields an empty `left`; `mid == len` yields an empty `right`; values outside `0..len` trigger a runtime bounds error).
* **Trusted internal primitive:** `splitAtMut` constructs `left` and `right` via a trusted compiler/runtime primitive whose bounds check guarantees the two ranges are strictly disjoint.
* **Field-path-disjoint exclusivity (critical rule):**
  * Extend LILA's exclusivity checker and lexical lock table to track **disjoint field paths** of the same struct binding (`pair.left` vs. `pair.right`).
  * Using `pair.left` and `pair.right` simultaneously in the same call or expression (e.g., `swapHalves(mut pair.left, mut pair.right)` or `pair.left.set(0, pair.right.get(0))`) must be **allowed**.
  * Overlapping paths (`pair.left` with `pair.left`, or `pair` with `pair.left`) must still be **rejected** (`LP007`).
  * **Recursive splitting:** Calling `var sub := pair.left.splitAtMut(k)` exclusively locks `pair.left` (while keeping the root container locked via `pair`), leaving `pair.right` independently readable and mutable.
* **Locality & non-copyability:** `MutSlicePair<T>` is automatically `local` and non-copyable because it contains `local MutSlice<T>` fields. Callers operate on `pair.left` and `pair.right` in place, pass them to functions, or derive sub-slices from them.
* **Whole-container lock:** The source container remains exclusively locked until `pair`'s lexical scope ends.

---

## 4. Borrowed Iteration (Stage 3A Implemented in Phase 3; Stage 3B Deferred)

Iteration rolls out with **Stage 3A** implemented in Phase 3 (direct compiler-lowered loops grounded in explicit typespec conformance, requiring zero generic-system changes), while **Stage 3B** (locality-polymorphic generics for fallible borrowed returns or external iterators) is deferred to a follow-up phase.

### Stage 3A (Core Phase 3): Direct Slice & Borrowed `for` Loops

Support three collection loop forms—all resolved via **explicit typespec conformance** (honoring LILA's "no structural duck typing" rule):

1. **By-value collection/slice iteration** (copyable `T` only):
   ```lila
   for item in collection { ... }
   ```
   Extends existing `for item in collection` so `Slice<T>` and `MutSlice<T>` work alongside `Array<T>` and `FixedArray<T, N>` (still rejected when `T` is non-copyable). **Holds a Read lock** on the collection and its root container for the entire loop body so the collection cannot be mutated or resized mid-iteration.
2. **Read-only borrowed iteration** (any `T`, including non-copyable):
   ```lila
   for local item in collection { ... }
   ```
   Requires `collection` to explicitly conform to `Contiguous<T>` (`Array`, `FixedArray`, `Slice`, `MutSlice`, or any user type with `implements Contiguous<T>`). Binds `item: local ptr T` as an immutable binding for each iteration.
3. **Mutable borrowed iteration** (any `T`, including non-copyable):
   ```lila
   for local mut item in collection { ... }
   ```
   Requires `collection` to explicitly conform to `MutContiguous<T>` (`Array`, `FixedArray`, `MutSlice`, or any user type with `implements MutContiguous<T>`). Binds `item: local mut ptr T` as an immutable binding for each iteration.

#### Rules for Stage 3A

* **Direct index lowering:** Evaluate the collection expression once before iteration begins, and lower directly to a `0` to `count - 1` index loop (executing 0 times when `count == 0`, with no integer overflow/underflow).
* **Mutable target requirement:** `for local mut item in c` requires `c` to be a mutable l-value (`var` variable, `local mut ptr` container, `var` `MutSlice`, or `self.<isolatedVar>` inside `mutating fn`/`init`/`deinit`). Rejected on `let` bindings, read-only `Slice<T>`, non-mutating `self`, `multiple mut ptr` / `local multiple ptr` paths, and range expressions (`0..<5` or `0..5`).
* **Loop-wide container locking:**
  * `for item in c` and `for local item in c` hold a **Read lock** on `c` and its root container for the entire loop body.
  * `for local mut item in c` holds an **Exclusive lock** on `c` and its root container for the entire loop body (blocking all direct reads, writes, and extra borrows on `c`).
  * Locks release when the loop exits (normally, via `break`, or via `return`).
* **Iteration-scoped escape & early return:**
  * `item` cannot be assigned to a variable declared outside the loop or passed to `takes`.
  * **Early return allowed:** `return item` inside a `for local [mut] item in param` loop is **permitted** when the enclosing function has a matching `@lifetime(param)` (or `@lifetime(mut param)` for `for local mut`), because returning exits the loop immediately and transfers the lock to the caller.
  * *Pattern note (while Stage 3B is deferred):* Because `local ptr T` is non-nullable, non-panicking search functions in Stage 3A either take a fallback (`@lifetime(arr, fallback) fn findOrFallback<T>(arr: local ptr Array<T>, fallback: local ptr T) -> local ptr T`) or return an `Optional<Int>` index that the caller passes to `arr.at(idx)`.
* **Temporary collections:** Iterating over a fresh rvalue (`for local item in [1, 2, 3]` or `for local item in makeItems()`) binds it to a hidden local variable for the loop's duration and cleans it up on exit; returning `item` from a temporary collection is rejected (no parameter provenance).
* **`isolated` fields:** `for item`, `for local`, and `for local mut` all work directly on `self.<isolatedField>` (with `for local` and `for local mut` supporting non-copyable elements).

### Stage 3B (Deferred Follow-Up): Locality-Polymorphic Generics (`<local? T>`)

> [!NOTE]
> **Deferred:** Stage 3B is explicitly out of scope for the current Phase 3 implementation milestone and reserved for a follow-up phase.

* **Planned capabilities:** Opt-in `<local? T>` on `union Optional<local? T>` and `union Result<local? T, local? E>`, `tryAt(i) -> local Optional<local ptr T>`, conditional locality, `match` scrutinee locking with branch provenance unions, while keeping unannotated `<T>` strictly escapable and existing `unwrapOr`/`expect` helpers restricted to escapable copyable `T`.

---

## 5. Extended `@lifetime(...)` Dependency Forms

Extend Phase 2's `@lifetime(param, ...)` / `@lifetime(mut param, ...)` with two additional forms. Multiple parameters in `@lifetime(...)` may mix `copy` and standard dependencies (e.g., `@lifetime(copy a, b)` or `@lifetime(copy a, copy b)`).

### `@lifetime(immortal)`

* **Purpose:** Allows returning a `local` read-only view (e.g., an empty `Slice<T>` or a `StringSlice` backed by a string literal or immutable top-level `let` global) without locking any caller argument.
* **Provided stdlib helpers:**
  * `@lifetime(immortal) public fn emptySlice<T>() -> local Slice<T>` in `std.collections` (re-exported in `std.prelude`).
  * `@lifetime(immortal) public fn emptyStringSlice() -> local StringSlice` in `std.string` (re-exported in `std.prelude`).
* **Callee verification rules:**
  * Return type **must be read-only** (`local mut ptr T`, `local MutSlice<T>`, and `local MutSlicePair<T>` are unconditionally forbidden under `@lifetime(immortal)`).
  * Every returned local pointer/view must originate solely from: (1) a zero-length empty view, (2) a compile-time constant, string literal, or top-level `let` global whose type contains **no** `single mut ptr` or `multiple mut ptr`, or (3) another `@lifetime(immortal)` call.
  * Returning a borrow of a callee-local variable, mutable `var` global, or ordinary parameter is a compile-time error.
* **Caller behavior:** The returned value retains its `local` type for uniformity, carries an empty provenance set `{}` (locking nothing), and may be returned along any branch of any `@lifetime(...)` function.

### `@lifetime(copy source)`

* **Purpose:** Explicitly copies/inherits the underlying root provenance and lock mode of a `local` parameter `source` **without** locking `source`'s own binding (enabling slice-narrowing loops like `while not s.isEmpty() { s := s.slice(1, s.count()) }`).
* **Used by stdlib sub-slicers:** `Slice.slice`, `MutSlice.slice`, `MutSlice.mutSlice`, and `StringSlice.subslice` declare `@lifetime(copy self)` so sub-slicing does not lock the parent slice binding and allows in-place narrowing reassignments (`s := s.slice(1, s.count())`, `ms := ms.mutSlice(1, ms.count())`).
* **Callee verification rules:**
  * `source` must have a `local` type (`local [mut|multiple] ptr`, `local object`, or `local struct`), excluding `local multiple ptr`.
  * Every returned local pointer/field must originate from provenance **carried by** `source` (or be `immortal`)—never a pointer to `source`'s own parameter stack slot.
  * Returning a mutable `local` view requires `source` itself to be a mutable `local` type.
* **Caller behavior:**
  * The returned view inherits `source`'s root provenance set and lock mode directly.
  * When `source` is an **immutable** `local` view (`Slice`, `StringSlice`, `local ptr`), `source`'s own binding is **not** locked.
  * When `source` is a **mutable** `local` view (`MutSlice`, `local mut ptr`), `source` is exclusively locked while another binding holds the derived view—except in direct self-reassignment (`ms := ms.mutSlice(1, ms.count())`), which atomically replaces `ms`'s lock per Section 1.

---

## 6. `comptime` Reflection (`reflect.isLocal`) & Concurrency Integration

Pass 5 reflection currently checks raw pointer kinds via `reflect.pointerAccess(T)` (which returns `""` for composite local views).

### `reflect.isLocal(T) -> Bool`

* **Signature & inputs:** Compile-time only (Pass 5 `comptime` blocks/expressions and specialized generics / `takes comptime` functions). Must accept **both** type expressions (`reflect.isLocal(Slice<Int>)`) and `ReflectType` handles (`reflect.isLocal(param.type())`), matching existing `reflect.*` predicates.
* **Interaction with `reflect.kind`:** `reflect.kind(T)` continues to return `"object"` for `local object` and `"struct"` for `local struct`.
* **Truth table:**

| Type `T` | `reflect.isLocal(T)` |
| --- | --- |
| `local ptr U`, `local mut ptr U`, `local multiple ptr U` | `true` |
| Any `local object` or `local struct` (`Slice<T>`, `MutSlice<T>`, `StringSlice`, `MutSlicePair<T>`, `SlicePair<T>`, etc.) | `true` |
| Local closure `local ptr (...) -> R` | `true` |
| `alias` resolving to any local type above | `true` |
| All escapable types (primitives, `String`, `Array`, `FixedArray`, ordinary `struct`/`object`/`union`/`newtype`, `single`/`multiple` pointers, `synchronized object`, `Invocation`, `LiThreadHandle`, copyable/`single ptr` closures) | `false` |

*(Non-local `newtype` declarations cannot wrap `local` types per Phase 2, so `newtype` never resolves to a local type here.)*

### `LiThreads` Standard-Library Update

Update the `comptime` transferability check in `LiThreads.launch` to query `reflect.isLocal(argType)` (and recursively across fields/variants of composites) and reject any `local` view or composite via `compileError(...)`—removing any need for compiler special cases for slices.

---

## 7. First-Class Range Expressions & Bracket Slicing Sugar

LILA currently restricts `..` to `for var in start..end` as a **closed (inclusive)** range, while `.slice(start, end)` uses **half-open** bounds `[start, end)`. Phase 3 promotes ranges to first-class values and adds bracket slicing without breaking existing `for` loops.

### Range Operators & Precedence

* **`start..end`** — Closed (inclusive) range `[start, end]`, producing `ClosedRange<T>`.
* **`start..<end`** — Half-open (exclusive end) range `[start, end)`, producing `Range<T>`.
* **Lexer:** Match `..<` as a single token without mislexing `1..5` or `1..<5` as floating-point literals.
* **Precedence & associativity:** Non-associative (`a..b..c` is a parse error); sits **below** `bitOr` (and all arithmetic/shift operators, so `0..n - 1` still parses as `0..(n - 1)`) and **above** comparisons (`==`, `!=`, `<`, etc., so `r == 0..<5` parses cleanly).
* **Type rules:** Both bounds must share the same `Integer` type (untyped literals default to `Int` / `Int64`).
* **Open-ended range forms (`start..`, `..<end`, `..end`, `..`):** Restricted **strictly to bracket indexing** (`c[start..]`, `c[..<end]`, `c[..end]`, `c[..]`) rather than general expressions, avoiding grammar ambiguity with unary negative literals (`-1` vs. binary `- 1`).

### Standard Range Types, Printing & `for` Loop Support

* Define value structs `Range<T: Integer>` (`start: T`, `end: T`) and `ClosedRange<T: Integer>` (`start: T`, `end: T`) in `std.ranges` and re-export both in `std.prelude`, supporting structural `==`, `!=`, and `comptime` evaluation.
* **Custom `print`/`println` formatting:** Format `Range` as `<start>..<<end>` (e.g., `0..<5`) and `ClosedRange` as `<start>..<end>` (e.g., `1..5`), matching `Array`'s dedicated built-in formatting rather than default alphabetical struct printing (`Range(end: 5, start: 0)`).
* **Native `for` loop lowering:** Extend `for i in expr` to accept any `Range<T>` or `ClosedRange<T>` expression (inline or stored in a variable), lowered **natively** by the compiler (never via `count()`/`get()`, so wide ranges such as `-9223372036854775808..<9223372036854775807` never overflow `Int` count) and executing 0 times when empty (`start >= end` for `Range`; `start > end` for `ClosedRange`).
* Reject `for local [mut] i in rangeExpr` at compile time.

### Uniform `.slice` Naming & Bracket Slicing Sugar

* **Uniform method names:** Replace Phase 2's `Slice.subslice` / `MutSlice.subslice` / `MutSlice.mutSubslice` with `.slice(start, end)` (on `Slice<T>` and `MutSlice<T>`, returning `local Slice<T>`) and `.mutSlice(start, end)` (on `MutSlice<T>`, returning `local MutSlice<T>`), annotated with `@lifetime(copy self)` so `Array`, `FixedArray`, `Slice`, and `MutSlice` share one uniform naming scheme.
* **Type-directed bracket desugaring** on `Array<T>`, `FixedArray<T, N>`, `Slice<T>`, and `MutSlice<T>`:
  * `c[idx]` (`idx: Int`) → existing `c.get(idx)` / `c.set(idx, val)`.
  * `c[start..<end]` or `c[r]` (`r: Range<Int>`) → `c.slice(r.start, r.end)`.
  * `c[start..end]` or `c[r]` (`r: ClosedRange<Int>`) → inclusive slice over `[r.start, r.end]`, validating `0 <= r.start <= r.end < c.count()` without overflowing `r.end + 1` at `Int` maximum (inverted bounds `start > end` trigger a runtime bounds error, matching `.slice`).
  * Open-ended bracket forms: `c[start..]` → `[start, count)`, `c[..<end]` → `[0, end)`, `c[..end]` → `[0, end]`, `c[..]` → `c.asSlice()`.
  * **Strict index type:** Bracket slicing requires `Range<Int>` / `ClosedRange<Int>` (rejecting `Range<Int32>` per LILA's no-implicit-widening rule).
  * **Read-only by default:** `c[range]` always returns a read-only `local Slice<T>` and Read-locks `c`. Assigning to a bracket slice (`c[1..<4] := ...`) is a compile-time error; mutable slicing stays explicit via `.mutSlice(start, end)`.
* **`String` and `StringSlice` boundary:** Keep `String` and `StringSlice` on explicit byte-named slicing methods rather than `str[a..<b]` bracket sugar so callers never mistake UTF-8 byte offsets for Unicode character indices.

---

## 8. Implementation Order & Verification Matrix

Phase 3 can be implemented and tested incrementally in this order:

1. **Cross-cutting soundness hardening (Section 1):** General transitive read-only rule on all read-only paths (keeping shallow mutability only on direct `let p: single mut ptr T`), banning `multiple mut ptr` → `local [mut] ptr` coercions (`LP009`), banning views along any path traversing `multiple mut ptr` / `local multiple ptr`, intermediate mutable view locking, blocking `@sideEffects(State)` calls while a mutable `var` global is locked, `local` reassignment scope-depth checks, `invocation` lock inheritance, and `@lifetime` mutability enforcement (`LP004`).
2. **`reflect.isLocal(T)` & `LiThreads` transferability update (Section 6).**
3. **`at`, `atMut`, and `swap` on `Contiguous<T>` / `MutContiguous<T>` (Section 2):** Bounds checks, `synchronized object` local-pointer allowance, nested pointer auto-deref, and `takes` rejection.
4. **Stage 3A borrowed `for` loops & by-value loop locking (Section 4):** Read-locking `for item in c`, explicit `Contiguous`/`MutContiguous` checks for `for local` / `for local mut`, early provenanced returns, temporaries, and `isolated` fields.
5. **Field-path-disjoint exclusivity + `splitAtMut` / `splitAt` / `MutSlicePair<T>` / `SlicePair<T>` (Section 3):** Including recursive splitting and `std.collections` / `std.prelude` exports.
6. **Extended `@lifetime(immortal)` and `@lifetime(copy source)` (Section 5):** Including `emptySlice<T>()`, `emptyStringSlice()`, uniform `.slice`/`.mutSlice` with `@lifetime(copy self)`, mixed-source `@lifetime(...)`, and self-narrowing loops.
7. **First-class `Range` / `ClosedRange` (`std.ranges`), `..<`, custom range printing, and bracket slicing sugar (Section 7).**
8. **Update `docs/LANGUAGE_REFERENCE.md`** with Phase 3 details once implementation and tests pass. *(Stage 3B `<local? T>` remains deferred to a future milestone.)*

### Essential Soundness Tests (Must Reject / Must Accept)

* **Reject** mutating `b.items.clear()` inside `fn f(a: Holder, b: Holder)`, `fn f(a: local ptr Holder, b: local ptr Holder)`, or direct `let h := Holder(...)` where `Holder` contains `single mut ptr Array<Int>` (and reject mutating `self.items` inside a non-mutating method or mutating a top-level `let` global's nested `single mut ptr`), while accepting direct `let p: single mut ptr Person := ...; p.age := 42`.
* **Reject** passing `multiple mut ptr Array<Int>` to a `local ptr Array<Int>` or `local mut ptr Array<Int>` parameter with `LP009`.
* **Reject** `w.shared.arr.slice(...)`, `p.at(0)`, `p.atMut(0)`, `p.splitAtMut(1)`, and `for local item in w.shared.arr` whenever any dereference step traverses a `multiple mut ptr` or `local multiple ptr`.
* **Reject** `ms.set(0, 99)` while `let r := ms.at(0)` is live, and reject holding `let m1 := ms.atMut(0)` and `let m2 := ms.atMut(0)` together on a `MutSlice`.
* **Reject** calling any `@sideEffects(State)` function while a mutable `var` global holds an active `slice`, `at`, `atMut`, `splitAtMut`, or `for [local [mut]]` lock (while allowing `@pure` and `@sideEffects(IO.Console)` calls).
* **Reject** mutating `nums` inside `for item in nums { nums.clear() }` or `for item in ms { ms.set(0, 1) }`.
* **Reject** assigning an inner-scope view into an outer-scope `var` view or `pair.left` field (`pair.left := temp.mutSlice(0, 2)`).
* **Reject** mutating `nums` while `let inv := invocation sumWindow(nums.slice(0, 3))` is in scope, and reject `LiThreads.launch(takes inv)` via `reflect.isLocal(T)`.
* **Reject** `takes elem` on an element from `atMut(i)` or `for local mut`.
* **Reject** `@lifetime(arr)` (missing `mut`) on a function returning `local mut ptr T` or `local MutSlice<T>` (`LP004`), and reject `@lifetime(immortal)` on mutable return types, local variables, mutable globals, or `let` globals containing `single mut ptr` / `multiple mut ptr`.
* **Reject** `for local item in customObj` when `customObj` defines `count()` and `at()` structurally without declaring `implements Contiguous<T>`.
* **Accept** `swap(i, j)` on `Array<single ptr WorkItem>` and `MutSlice<single ptr WorkItem>` with zero copies/deinit; `swapHalves(mut pair.left, mut pair.right)` and recursive `pair.left.splitAtMut(k)` alongside `pair.right` (while rejecting overlapping `pair.left` / `pair.left` or direct container access); `Array<MySyncObj>` with `.at(i)` and `.atMut(i)`; `findOrFallback` returning `item` early from `for local item in arr` under `@lifetime(arr, fallback)`; `emptySlice<Int>()` / `emptyStringSlice()`; narrowing loops `s := s.slice(1, s.count())` using `@lifetime(copy self)`; and `println(0..<5)` printing `0..<5`.
