# Second-Class References and Swift-Style Scoped Slices for LILA

## 1. Short Introduction to Second-Class References

A **first-class** value can move freely through a program: passed into functions, returned to callers, assigned to globals, and stored inside heap-allocated data structures. A **second-class** value, reviving ALGOL's "downward funarg" stack discipline, gives up upward return and persistent storage in exchange for simple, compile-time lifetime safety.

As formalized by Osvald et al. (OOPSLA 2016) with the λ^{1/2} calculus and `@local` annotations, strict second-class values obey three non-escape invariants:

1. **No upward return:** Functions cannot return a second-class value to an enclosing caller.
2. **No persistent storage:** Second-class values cannot be stored in global variables, heap allocations, or ordinary `struct`/`object` fields that could outlive their defining scope.
3. **No escaping closure capture:** Escaping first-class closures cannot capture second-class values; only another non-escaping second-class closure may close over them.

Applied to pointers, these rules produce **second-class references**. Borrowed references flow strictly downward into function calls and callbacks and expire when the call frame ends, so the compiler prevents dangling pointers and aliased mutation without Rust-style generic lifetime parameters (`<'a>`), outlives constraints, or variance rules.

LILA already implements this strict downward-only tier through `local [mut|multiple] ptr` pointers paired with per-instance `isolated` object fields and static diagnostics (`LP005` scope escape, `LP007` exclusivity conflicts, `LP008` escaping closures).

The single practical limitation of strict downward-only borrowing is that functions cannot return zero-copy borrowed views, such as array or string slices, to callers. Relaxing the first rule just enough to allow **non-escapable view types whose lifetimes are tied directly to an input parameter** (the model of Swift 6.2's `~Escapable`, `Span`, and `@lifetime` dependency annotations) unlocks ergonomic slices while keeping generic lifetime parameters out of LILA.

---

## 2. The Swift-Style Scoped View Model on LILA

Swift 6.2 avoids `<'a>` lifetime parameters by combining two ideas: restricting borrowed views to **second-class non-escapable types** (`~Escapable` structs such as `Span` and `MutableSpan`), and binding any returned view directly to a source parameter on the declaration (`@lifetime(borrow self)`, `@lifetime(copy source)`).

This maps almost one-to-one onto LILA's grammar, which already uses keyword modifiers (`local`, `isolated`, `mutating fn`, `takes`) and `@`-prefixed declaration contracts (`@pure`, `@sideEffects(...)`):

| Swift 6.2+ Concept | LILA Equivalent | Role in the Type System |
| --- | --- | --- |
| `~Escapable` composite type | `local object` / `local struct` | Stack-bound composite view allowed to hold `local [mut] ptr` fields (`LP005`/`LP008`) |
| `Span<T>` (`Copyable, ~Escapable`) | `local object Slice<T>` | Copyable, read-only contiguous view over `Array<T>` and `FixedArray<T, comptime N: Int>` |
| `MutableSpan<T>` (`~Copyable, ~Escapable`) | `local object MutSlice<T>` | Non-copyable, exclusive mutable contiguous view over mutable buffers |
| `UTF8Span` / substring view | `local object StringSlice` | Zero-copy, UTF-8-validated read-only view over a `String` |
| `@lifetime(borrow self)` / `@lifetime(copy x)` | `@lifetime(self)` / `@lifetime(mut self)` / `@lifetime(x)` | Declaration-local provenance binding a returned `local` view to caller-owned argument(s) |
| Law of Exclusivity | Extended `LP007` borrow locks | Locks the backing container in the caller (read-locked or exclusively locked) while a view is live |

### 2.1 Generalized `local` Composite Types (`local object` and `local struct`)

Today `local` applies only to pointer types (`local ptr T`, `local mut ptr T`, `local multiple ptr T`). Generalizing `local` to composite declarations (`local object Name<...>`, `local struct Name<...>`) establishes three rules:

* **Permitted internal pointers:** A `local object` or `local struct` may store `local [mut|multiple] ptr` fields and other `local` composite fields. Ordinary (escapable) `object`s, `struct`s, and `union`s remain prohibited from containing `local` fields.
* **Transitive non-escape enforcement:** Any value of a `local` composite type inherits LILA's existing non-escape rules. It cannot be assigned to globals or fields of non-`local` types, captured by escaping closures (`LP008`), stored in persistent `invocation`s, transferred across `LiThreads.launch`, or returned upward unless bound by `@lifetime(...)` (`LP005`).
* **Copyability remains orthogonal to locality:** Just as Swift separates `Copyable` from `Escapable`, a `local object Slice<T>` whose fields are copyable (`local ptr __Buffer<T>` and `Int`) can be copied freely into local bindings and passed to multiple read-only helpers within its scope. `local object MutSlice<T>` contains a `local mut ptr __Buffer<T>` and is therefore **non-copyable** (`LP011`), guaranteeing exclusive write access.

### 2.2 Declaration-Local `@lifetime(...)` Provenance

Instead of generic lifetime variables, any callable **returning** a `local` composite view (or `local [mut] ptr`) declares which input parameter(s) govern the lifetime of the returned value using `@lifetime(...)`, mirroring Swift's attribute and LILA's `@pure`/`@sideEffects` syntax.

* **Required only when returning `local` types:** `@lifetime(...)` is required (explicitly for free functions, implicitly defaulted for methods) only on callables whose return type is `local`. Callables that merely *accept* `local` views and return non-`local` values (for example `sumWindow(data: local Slice<Int>) -> Int`) need no `@lifetime` annotation.
* **Method defaults:** On a non-mutating `object` method returning a `local` view, `@lifetime(self)` is the implicit default. On a `mutating fn` returning a `local` mutable view, `@lifetime(mut self)` is the implicit default. Writing `@lifetime(self)` explicitly remains valid for documentation.
* **Free functions:** Standalone functions returning a `local` view must specify `@lifetime(param)` or `@lifetime(mut param)` explicitly so callers know which argument governs the returned view and remains locked.
* **Multi-parameter origin union:** If a function may return a view derived from either of two parameters, `@lifetime(a, b)` instructs the caller to keep both `a` and `b` locked until the returned view exits scope.
* **Transitive sub-slicing:** When a method on `local Slice<T>` derives a smaller window (`subslice`), `@lifetime(self)` propagates the slice's root provenance back to the caller's original backing container (e.g. `nums`).
* **Future extensibility:** Using `@lifetime(...)` keeps the annotation open to further forms in later phases without a new attribute, such as `@lifetime(immortal)` and `@lifetime(copy source)`.

### 2.3 Caller-Side Container Locks (`LP007`) and `isolated` Compatibility

When a caller binds a returned view (`let win := nums.slice(1, 4)`), the static checker records a provenance edge linking `win` to its root variable `nums` (or `self.<isolatedField>` inside an object method):

* **Read lock (`local Slice<T>`):** While `win` is in scope, `nums` is **read-locked**. Reading `nums[0]`, calling `nums.count()`, or creating another read-only slice is permitted. Calling any `mutating fn` (`add`, `remove`, `clear`, `set`), assigning a field, or moving via `takes` fails at compile time with `LP007`.
* **Exclusive lock (`local MutSlice<T>`):** While `win` is in scope, `nums` is **exclusively locked**. Neither reads nor mutations through `nums` are permitted until `win` goes out of scope (`LP007`), preventing aliased writes and reallocation use-after-free.
* **Per-instance `isolated` boundaries stay intact:** An `object` holding `isolated var data: Array<Int>` can expose `@lifetime(self) public fn dataView() -> local Slice<Int>`. External callers get zero-copy read access while the owning object stays read-locked, and `LP005`/`LP008` guarantee that no pointer to the `isolated` field can escape into the heap.

### 2.4 LILA Code Examples

#### Example 1: Defining `Slice<T>` and `MutSlice<T>`

Both slice types wrap LILA's existing contiguous `__Buffer<T>` representation with an `offset` and `len`, providing `get` (and `set` on `MutSlice<T>`) so the existing bracket desugaring (`win[i]` to `win.get(i)`, `win[i] := v` to `win.set(i, v)`) works automatically.

```lila
local object Slice<T> {
    isolated let buf: local ptr __Buffer<T>
    isolated let offset: Int
    isolated let len: Int

    public fn init(buf: local ptr __Buffer<T>, offset: Int, len: Int) {
        self.buf := buf
        self.offset := offset
        self.len := len
    }

    public fn count() -> Int = self.len
    public fn isEmpty() -> Bool = self.len == 0

    // Valid for copyable T (non-copyable by-value extraction remains LP011 until Phase 3)
    public fn get(index: Int) -> T {
        return __bufGet(self.buf, self.offset + index)
    }

    @lifetime(self)
    public fn subslice(start: Int, end: Int) -> local Slice<T> {
        return Slice<T>(self.buf, self.offset + start, end - start)
    }
}

local object MutSlice<T> {
    isolated let buf: local mut ptr __Buffer<T>
    isolated let offset: Int
    isolated let len: Int

    public fn init(buf: local mut ptr __Buffer<T>, offset: Int, len: Int) {
        self.buf := buf
        self.offset := offset
        self.len := len
    }

    public fn count() -> Int = self.len
    public fn isEmpty() -> Bool = self.len == 0

    public fn get(index: Int) -> T {
        return __bufGet(self.buf, self.offset + index)
    }

    public mutating fn set(index: Int, value: T) {
        __bufSet(self.buf, self.offset + index, value)
    }

    @lifetime(mut self)
    public mutating fn mutSubslice(start: Int, end: Int) -> local MutSlice<T> {
        return MutSlice<T>(self.buf, self.offset + start, end - start)
    }
}
```

#### Example 2: Read-Only Slicing, Shared Reads, and Lexical Scope Unlock

`local Slice<Int>` acts as a concrete currency type across both `Array<Int>` and `FixedArray<Int, N>`, so algorithms accept slices directly with zero copying and no lifetime annotations (they return `Int`, not a `local` type). Plain lexical `{ ... }` blocks release borrow locks deterministically.

```lila
import Collections

@pure
fn sumWindow(data: local Slice<Int>) -> Int {
    var total := 0
    if data.count() > 0 {
        for i in 0..data.count() - 1 {
            total := total + data[i]
        }
    }
    return total
}

fn main() {
    var nums: Array<Int> := [10, 20, 30, 40, 50]
    let fixed: FixedArray<Int, 4> := [1, 2, 3, 4]

    {
        let win := nums.slice(1, 4)        // [20, 30, 40]; `nums` is read-locked
        let win2 := win                    // OK: `local Slice<Int>` is copyable in scope
        println(win[0])                    // Prints 20
        println(nums[0])                   // OK: concurrent read on read-locked `nums`
        println(sumWindow(win2))           // Prints 90

        // nums.add(60)                    // COMPILE ERROR (LP007): `nums` is read-locked
    }                                      // `win` and `win2` expire -> lock released

    nums.add(60)                           // OK: safe to mutate and reallocate now
    println(sumWindow(fixed.slice(0, 4)))  // Prints 10 (same function works on FixedArray)
}
```

#### Example 3: Exclusive Mutable Slicing (`local MutSlice<T>`)

`mutSlice(start, end)` yields an exclusive `local MutSlice<T>`, upgrading the caller's lock on `nums` so neither reads nor writes can alias the mutated buffer.

```lila
import Collections

fn scaleInPlace(var data: local MutSlice<Int>, factor: Int) {
    if data.count() > 0 {
        for i in 0..data.count() - 1 {
            data[i] := data[i] * factor
        }
    }
}

fn main() {
    var nums: Array<Int> := [10, 20, 30, 40, 50]

    {
        var win := nums.mutSlice(1, 4)     // `nums` is exclusively locked (LP007)
        scaleInPlace(win, 2)               // Mutates indices 1..3 in place -> [40, 60, 80]

        // println(nums[0])                // COMPILE ERROR (LP007): exclusive lock blocks reads
        // nums.add(60)                    // COMPILE ERROR (LP007): exclusive lock blocks writes
    }                                      // `win` expires -> exclusive lock released

    nums.add(60)                           // OK
    println(nums)                          // Prints [10, 40, 60, 80, 50, 60]
}
```

#### Example 4: Free Functions, Sub-Slicing Provenance, and Multi-Source `@lifetime(a, b)`

Free functions declare `@lifetime(...)` explicitly; transitive calls preserve root provenance back to the caller's owning container. Passing a variable (`left`) to a `local ptr` parameter is LILA's existing implicit borrow at the call site, and `asSlice()` comes from the `Contiguous<T>` typespec.

```lila
import Collections

@lifetime(arr)
fn firstHalf<T>(arr: local ptr Array<T>) -> local Slice<T> {
    let mid := arr.count() div 2
    return arr.slice(0, mid)
}

@lifetime(a, b)
fn pickLonger<T>(a: local Slice<T>, b: local Slice<T>) -> local Slice<T> {
    if a.count() >= b.count() {
        return a
    } else {
        return b
    }
}

fn main() {
    var left: Array<Int> := [1, 2, 3, 4]
    var right: Array<Int> := [10, 20]

    {
        let h := firstHalf(left)           // Provenance: `h -> left`
        let sub := h.subslice(0, 1)        // Transitive provenance: `sub -> left`
        let chosen := pickLonger(sub, right.asSlice())
        // Origin union: both `left` and `right` remain read-locked while `chosen` is live
        println(chosen[0])
    }

    left.add(5)                            // OK: both locks released
    right.add(30)                          // OK
}
```

#### Example 5: Unified Contiguous Typespecs and `StringSlice`

`typespec`s are verified parametrically and erased during monomorphization with zero runtime dispatch, so a pair of contiguous typespecs unifies `Array<T>` and `FixedArray<T, comptime N: Int>`. The same `local object` pattern gives `String` zero-copy UTF-8 views:

```lila
typespec Contiguous<T> = object {
    @lifetime(self)
    fn asSlice() -> local Slice<T>
}

typespec MutContiguous<T> = Contiguous<T> & object {
    @lifetime(mut self)
    mutating fn asMutSlice() -> local MutSlice<T>
}

local object StringSlice {
    isolated let base: local ptr String
    isolated let byteOffset: Int
    isolated let byteLength: Int

    public fn byteCount() -> Int = self.byteLength
    public fn isEmpty() -> Bool = self.byteLength == 0

    @lifetime(self)
    public fn subslice(startByte: Int, endByte: Int) -> local StringSlice { ... }
}
```

#### Example 6: Static Safety Rejections (`LP005`, `LP007`, `LP008`)

```lila
// 1. Escape via ordinary struct field (LP005):
// struct BadCache { cached: local Slice<Int> }  // ERROR LP005: non-local struct cannot hold local field

// 2. Returning a view of a callee-local container (LP005):
// fn dangling() -> local Slice<Int> {
//     let temp: Array<Int> := [1, 2, 3]
//     return temp.slice(0, 2)                   // ERROR LP005: returned local view not bound to a parameter
// }

// 3. Escaping closure capture (LP008):
// fn makeEscaping(s: local Slice<Int>) -> () -> Int {
//     return fn [s] () -> Int = s[0]            // ERROR LP008: closure capturing local view cannot escape
// }

// 4. Thread transfer rejection (LP005 / LiThreads comptime check):
// LiThreads.launch(invocation sumWindow(win))   // ERROR: local view cannot cross thread boundary
```

---

## 3. Implementation Plan: Phases 1 and 2

`Array<T>` and `FixedArray<T, comptime N: Int>` already share an internal contiguous `__Buffer<T>` backing representation and lower to `LilaVM` after generic monomorphization and Pass 5 `comptime` evaluation, so slices can be delivered in two self-contained phases.

### 3.1 Phase 1: Foundation Using Existing `local ptr` Rules (Zero New Return Semantics)

Phase 1 validates the memory representation, bounds checks, and standard-library APIs in `LilaVM` and `LilaStandardLibrary/Collections` using LILA's **existing** downward-only `local ptr` rules, with no changes to return-value escape analysis.

1. **Internal view layout and always-checked bounds in `LilaVM`:**
   * Implement the contiguous fat-view payload `(base: local [mut] ptr __Buffer<T>, offset: Int, length: Int)` (matching Swift's pointer-plus-length `Span` layout).
   * **Phase 1 view type representation:** Because the `local object` declaration form does not exist until Phase 2, Phase 1 exposes the view to callbacks as a **compiler-internal/builtin view type** (`Slice<T>` / `MutSlice<T>` names, with the API of Example 1: `count`, `isEmpty`, `get`/`[i]`, `set`/`[i] :=` on `MutSlice`, and subslicing). The checker treats it as non-escapable only through the existing `local ptr` parameter type of the callback. Phase 2 replaces the builtin with the library-defined `local object Slice<T>` / `MutSlice<T>` while **keeping the same API**, so Phase 1 callers keep compiling.
   * Use half-open slice indices `[start, end)` consistent with LILA's always-checked integer arithmetic:
     * On creation, validate `0 <= start`, `start <= end`, and `end <= backing.count()`, then compute `length := end - start` (overflow-free after the range check).
     * On element access `win[i]` (`get`/`set`), validate `0 <= i` and `i < length` in `LilaVM`, then forward to `__bufGet(base, offset + i)` or `__bufSet(base, offset + i, value)` with zero heap allocation.
   * Keep existing `LP011` enforcement intact: by-value element extraction (`get`/`win[i]`) remains disallowed when `T` is non-copyable (`single ptr`, `deinit` types).

2. **Callback-scoped slicing using existing non-escaping closures:**
   * Expose `withSlice(start: Int, end: Int, body: local ptr (local ptr Slice<T>) -> R) -> R` and `withMutSlice(start: Int, end: Int, body: local ptr (local mut ptr MutSlice<T>) -> R) -> R` on `Array<T>` and `FixedArray<T, comptime N: Int>`.
   * Safety relies on checks LILA already implements: the view lives strictly inside the `withSlice` frame, `body` has type `local ptr (...) -> R` (`LP005`/`LP008`), and receiver-aware `LP007` exclusivity blocks overlapping `self`-rooted mutable access during the call.
   * *Known v1 closure boundary:* LILA v1 closures support `@pure` and `@sideEffects(none)` only and disallow capturing `local mut ptr` from an enclosing scope, so Phase 1 callbacks serve primarily for effect-free/pure reductions and buffer validation until Phase 2 unlocks directly returned slices.

```lila
import Collections

fn main() {
    let nums: Array<Int> := [10, 20, 30, 40, 50]
    let sum := nums.withSlice(1, 4, fn (win) {
        var acc := 0
        if win.count() > 0 {
            for i in 0..win.count() - 1 {
                acc := acc + win[i]
            }
        }
        return acc
    })
    println(sum) // Prints 90
}
```

### 3.2 Phase 2: Generalized `local object` Views and `@lifetime(...)` Provenance

Phase 2 unlocks full Swift-style slice ergonomics (`let win := nums.slice(1, 4)`, `var win := nums.mutSlice(1, 4)`, sub-slicing, `StringSlice`) via four compiler and standard-library updates.

#### Step 1: Generalize `local` to composite declarations (`local object` / `local struct`)

* **Parser & AST:** Allow an optional `local` modifier before `object` and `struct` declarations (`local object Slice<T> { ... }`) and in type annotations referencing them (`local Slice<T>`).
* **Locality virality check:** During static type checking, allow `local [mut|multiple] ptr` fields and other `local` composite fields inside `local object` / `local struct` bodies, while rejecting any non-`local` `object`, `struct`, `union`, or `newtype` that transitively contains a `local` type (`LP005`).
* **Copyability & reuse of escape checks:** Compute composite copyability using LILA's existing recursive rule, making `local Slice<T>` copyable within scope and `local MutSlice<T>` non-copyable (`LP011`) because it holds a `local mut ptr`. Route all `local` composite values through the existing `LP005`/`LP008` non-escape whitelist (blocking globals, non-`local` fields, escaping closures, persistent `invocation`s, and `LiThreads` transfers).

#### Step 2: Declaration-local `@lifetime(...)` provenance checking

* **Annotation grammar & defaults:** Parse `@lifetime(source1, ...)` and `@lifetime(mut source1, ...)` alongside `@pure` and `@sideEffects(...)`. When a method on an `object` returns a `local` type without an explicit `@lifetime(...)`, default to `@lifetime(self)` for non-mutating methods and `@lifetime(mut self)` for `mutating fn`. Require explicit `@lifetime(...)` on free functions returning a `local` type. Do not require it on callables that only accept `local` parameters and return non-`local` types.
* **Callee verification:** Inside any callable returning a `local` value, verify along every `return` path that the returned `local` value (and every `local` pointer inside a newly constructed `local` composite) originates solely from the parameters listed in `@lifetime(...)`, rejecting returns derived from unlisted parameters or callee-local variables (`LP005`).
* **Transitive provenance chaining:** At each call site returning a `local` type, substitute the callee's `@lifetime(...)` parameter names with the caller's argument root provenance sets. For `let sub := win.subslice(0, 2)`, `win`'s root set (`{nums}`) propagates to `sub` at any depth. For `@lifetime(a, b)`, take the union of both arguments' root sets.

#### Step 3: Extend `LP007` exclusivity to container borrow locks

* **Lexical lock table:** Maintain a lightweight per-scope active-borrow map in the borrow/exclusivity pass mapping each active `local` binding `v` to `(rootPaths, lockMode: Read | Exclusive)`.
* **Access checking:** Whenever an expression accesses a variable `x` (or an `isolated` field path `self.<field>`):
  * If `x` has an active `Read` lock: allow non-mutating reads, read-only methods, `local [multiple] ptr` borrows, and additional `@lifetime(x)` read views; reject `mutating fn` calls, field/subscript writes (`x[i] := v`), `local mut ptr` borrows, `@lifetime(mut x)` calls, and `takes x` with `LP007`.
  * If `x` has an active `Exclusive` lock: reject *all* reads, writes, borrows, and `takes` directly through `x` with `LP007`.
* **Deterministic lexical release:** When a lexical block `{ ... }` exits, remove all entries owned by `local` bindings declared in that block, immediately unlocking their root containers. No non-lexical CFG solver is needed in Phase 2.

#### Step 4: Standard library collections, `StringSlice`, and `LilaVM` lowering

* **Contiguous collection API:** Define `local object Slice<T>`, `local object MutSlice<T>`, `typespec Contiguous<T>`, and `typespec MutContiguous<T>` in `LilaStandardLibrary/Collections`, implementing `slice(start, end)`, `mutSlice(start, end)`, `asSlice()`, and `asMutSlice()` inline on both `Array<T>` and `FixedArray<T, comptime N: Int>`. These replace the Phase 1 builtin view type with the same API.
* **`StringSlice`:** Implement `local object StringSlice` over `local ptr String` (`byteOffset`, `byteLength`) with UTF-8 code-point boundary validation on creation so slices never split a multi-byte sequence.
* **Method syntax over range sugar:** `..` is currently parsed only inside `for var in start..end` rather than as a general expression operator, so Phase 2 keeps explicit method calls (`nums.slice(1, 4)`, `nums.mutSlice(1, 4)`) to avoid parser ambiguity.
* **`LilaVM` overhead:** `@lifetime(...)`, `local` escape checks, `LP007` borrow locks, and `Contiguous<T>` typespecs are verified and erased at compile time, so `LilaVM` executes slices as plain stack-allocated three-field descriptors (`base`, `offset`, `length`) with zero GC, zero reference counting, and zero dynamic dispatch.

### Summary of Compiler and Runtime Changes (Phases 1 and 2)

| Component | Phase 1 (Callback Foundation) | Phase 2 (Swift-Style `local` Views & `@lifetime`) |
| --- | --- | --- |
| **Parser & AST** | None | Add `local` modifier on `object`/`struct` and `@lifetime(...)` annotation |
| **Type & Escape Pass (`LP005`/`LP008`/`LP011`)** | Reuse existing `local ptr` closure checks; builtin view type | Add transitive locality virality for `local` composites + callee `@lifetime(...)` verification |
| **Exclusivity Pass (`LP007`)** | Reuse existing call-site receiver exclusivity | Add lexical borrow-lock table (`Read` vs. `Exclusive`) with transitive root provenance |
| **Standard Library (`Collections`)** | `withSlice` / `withMutSlice` on `Array` & `FixedArray` | `Slice<T>`, `MutSlice<T>`, `StringSlice`, `Contiguous<T>`, `MutContiguous<T>`, `slice`/`mutSlice` |
| **`LilaVM` Runtime** | Fat view descriptor + checked half-open bounds over `__Buffer<T>` | Reuses Phase 1 descriptor & bounds checks; adds UTF-8 boundary check for `StringSlice` |

### Deferred to Phase 3

* In-place borrowed access for non-copyable collection elements (`at(i) -> local ptr T`, `atMut(i) -> local mut ptr T`)
* Disjoint mutable splitting (`splitAtMut`)
* Borrowed `for` loops and locality-polymorphic generic iterators (`Optional<local? T>`)
* Extended `@lifetime(...)` forms (`@lifetime(immortal)`, `@lifetime(copy ...)`)
* `reflect.isLocal(T)` support for `LiThreads`
* Range-expression bracket sugar (`arr[1..4]`)
