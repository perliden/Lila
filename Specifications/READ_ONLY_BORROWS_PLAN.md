# Read-Only Borrows in LILA (Option B)

**Status:** Implemented (Option B — converted cleanly all at once, no transition phases)  
**Target Shortcoming:** [STANDARD_LIBRARY.md §7, item 6](STANDARD_LIBRARY.md#L361)  
**Audience:** Language designers, compiler contributors, and everyday LILA developers

---

## 1. The Big Idea (In Plain English)

Imagine you have a thick reference binder with 10,000 pages of customer records, and you want a coworker to count how many records match a filter.

You have two ways to hand it over:

1. **Copy-by-value (what LILA specifies today):** You walk to a photocopier, copy all 10,000 pages, hand them the duplicate binder, let them write notes in the margins if they want, and throw the duplicate away when they finish. That keeps your original binder 100% safe, even if your coworker scribbling on a parameter wouldn't hurt your copy — **except copying 10,000 pages is slow and wastes memory.**
2. **Read-only borrow (what this plan adds):** You place your open binder on the table, tell your coworker *"You can read any page you need right now, while you're standing here, and you may not write in it or carry it back to your desk."* When they finish counting, you still have your untouched original binder, and **zero pages were photocopied.**

In programming terms: right now, passing a large value like `Array<Int>`, `Map<String, User>`, `Set<String>`, `Deque<Job>`, `String`, or a large `struct` or `object` into a read-only helper such as `contains`, `binarySearch`, `fold`, or `sum` conceptually copies the whole value (and inside LILA today, function parameters are even local mutable copies!). When LILA compiles to native C (`3a`) and LLVM (`3b`), copying a million-element array just to check `contains(items, target)` becomes a major hidden $O(n)$ performance trap.

Read-only borrows let LILA keep its simple "values act like independent values" mental model while avoiding pointless copying under the hood.

---

## 2. Why Not Just Use `local ptr T` Everywhere Today?

LILA *already* has temporary, non-escaping read-only pointers: `local ptr T` (and `local multiple ptr T`). They are already used in a few places, such as passing closures to `map`, `filter`, and `fold` in `std.collections` ([algorithms.lila](../LilaStandardLibrary/std/collections/algorithms.lila)), or passing non-copyable/isolated data safely to helpers.

So why can't we just rewrite every function in `std` to take `local ptr Array<T>`? Four everyday ergonomic and expressiveness problems get in the way:

1. **Noisy function signatures everywhere:** Writing `fn total(xs: local ptr Array<Int>, bonus: Int)` and `fn search(xs: local ptr Array<Int>, key: local ptr String)` turns ordinary data-processing signatures into pointer soup.
2. **Double-API / generic mismatch:** A function expecting `T` and a function expecting `local ptr T` have different parameter types—especially when passed as first-class function values or constrained by a `typespec` such as `IndexedCollection`. If `contains` took `local ptr Array<T>`, any caller passing `contains` where `(Array<T>, T) -> Bool` is expected wouldn't type-check.
3. **Literal and temporary awkwardness (historical/strictness friction):** While LILA supports coercing temporaries or variables to `local ptr` in some positions (`LP014`/`LP004` still care about `single` vs `mut` vs fresh expressions and copying `local ptr` values fails `LP002`), users still have to think about pointer rules (`LP002`, `LP008`, etc.) when all they wanted was to pass an ordinary array to `sum(myArray)`!
4. **Parameters are mutable local copies today:** Because ordinary LILA parameters like `xs: Array<Int>` act as local `var` copies inside the function body, the compiler *cannot* silently pass a read-only pointer if the function might reassign `xs := Array<Int>()` or call a `mutating` method on `xs`.

---

## 3. Three Possible Approaches (Compared in Plain English)

Before picking a design, let's compare the three realistic ways LILA could solve large read-only copies:

### Option A: Explicit `borrow` Parameter Modifier
Programmers write `borrow` on parameters that should be borrowed instead of copied:

```lila
public fn contains<T: Equatable>(borrow items: Array<T>, target: T) -> Bool {
    // `items` cannot be mutated or reassigned, and cannot escape this call.
    for x in items {
        if x == target {
            return true
        }
    }
    return false
}
```

- **How callers use it:** Callers simply write `contains(myArray, 42)` — no `&` or marker at the call site!
- **Pros:**
  - Crystal clear in documentation and function signatures which parameters are zero-copy read-only borrows.
  - Works immediately with existing `var`-parameter functions (nothing existing breaks, because unannotated parameters stay mutable local copies unless opted into `borrow`).
  - Integrates naturally with `@strictness(laborious)` where teams may *want* performance/alias guarantees spelled out explicitly.
- **Cons:**
  - Authors must remember to write `borrow` on every read-only function taking a `String`, `Array`, `Map`, `struct`, or `object` — otherwise they silently get slow copies.
  - Splits function types if `borrow` is part of the signature (`(borrow Array<Int>) -> Bool` vs `(Array<Int>) -> Bool`), unless handled carefully.

### Option B: Automatic Compiler Borrowing (With Immutable-by-Default Parameters)
Instead of asking authors to annotate every parameter with `borrow`, the language flips the default for ordinary parameters to **immutable by default** (matching `let`, which is already LILA's default for bindings!), and lets the compiler automatically decide whether to pass by register/value (for small types like `Int`, `Float`, `Bool`, small structs) or by non-escaping read-only borrow (for `String`, `Array`, `Map`, large structs, `object`s, and unconstrained generics `T`):

```lila
public fn contains<T: Equatable>(items: Array<T>, target: T) -> Bool {
    // `items` is read-only unless explicitly marked or shadowed with a local `var`.
    // The compiler borrows `items` with zero copying!
    ...
}
```

And if a function truly *wants* its own local copy to mutate (like `sort` cloning an array), it simply writes `var arr := items` inside the body (or writes a local copy modifier).

- **How callers use it:** Unchanged (`contains(myArray, 42)`), zero markers, zero signature noise.
- **Pros:**
  - **Fast by default without clutter:** Beginners and stdlib authors alike write plain, readable signatures (`fn contains(items: Array<T>, target: T) -> Bool`) and get zero-copy performance automatically.
  - Unifies `let`-by-default bindings with immutable-by-default parameters (fewer mental surprises: `x.push(...)` won't accidentally mutate a forgotten parameter copy).
  - Works seamlessly for generic code (`fn identityOrCompare<T>(a: T, b: T)` doesn't have to guess whether `T` is 8 bytes or 8 megabytes).
- **Cons:**
  - Existing LILA functions that *do* mutate or reassign their by-value parameters (such as assigning `n := n - 1` or calling `items.sortInPlace()` on a parameter directly) are a **breaking change** if parameters become immutable without a migration window.
  - Because borrowing is invisible in the signature, you need clear static alias/exclusivity rules (`LP007` and `LP005`) so calling two functions or passing the same variable twice behaves predictably.

### Option C: Copy-on-Write (CoW) Buffers Inside Stdlib Collections
Keep by-value parameter passing conceptually identical, and make `__Buffer<T>` (and `String`) use reference-counted Copy-on-Write handles internally (similar to Swift's `Array` / `String`, and what `LilaVM`'s backing Swift `[VMValue?]` happens to benefit from in the interpreter today).

- **How callers use it:** Completely unchanged; copying an `Array` only bumps a reference count in $O(1)$, and only makes a fresh buffer when a `mutating` method modifies a shared buffer (`refCount > 1`).
- **Pros:**
  - Requires **zero changes** to LILA's syntax, parameter mutability rules, or aliasing rules (`LP007`).
  - Makes returning collections, storing slices/copies in structs, and closing over collections fast too — not just function parameters!
- **Cons:**
  - **Conflicts with LILA's deterministic memory and `isolated` / `single ptr` philosophy:** Reference counting adds atomic/non-atomic retain/release traffic everywhere, hides allocation points (`a.set(...)` can suddenly become an $O(n)$ copy if an unseen copy exists), does not help large user-defined `struct`s or value `object`s that aren't backed by `__Buffer<T>`, and makes `C` / `LLVM` codegen + `isolated` reasoning harder (an `isolated` `__Buffer` inside a struct shouldn't share hidden heap refcounts across owners!).

---

## 4. Chosen & Implemented Design: Option B (Direct All-at-Once Conversion)

Because LILA is pre-release, LILA adopted **Option B directly across the entire language with no transition phases**:

> **Implemented Semantics (Option B):**
> 1. **Immutable-by-default parameters everywhere:** Every parameter of every `fn`, generic `fn`, `object` `init`/method/operator, `union` method/operator, `where` helper, and closure is an immutable binding (`let` semantics). Reassigning a parameter (`x := ...`) or mutating an ordinary value parameter (`xs.add(...)`, `p.x := ...`, `foo(mut xs)`) is rejected at compile time (`cannotAssignToImmutableVariable` / `LP004`). To obtain a local mutable copy, write `var copy := param`. Mutating *through* mutable pointer parameters (`local mut ptr`, `multiple mut ptr`, `takes single mut ptr`) continues to work unchanged.
> 2. **Automatic read-only borrow classification:** Small scalars and handles (`Int*`, `UInt*`, `Float*`, `Bool`, `Void`, functions, `synchronized object`, scalar `newtype`s) pass `.byValue`. Potentially large values (`String`, `__Buffer`, `Array`, `FixedArray`, `Map`, `Set`, `Deque`, `struct`, non-synchronized `object`, `union`, and abstract type parameters `T`) pass automatically as read-only `.borrowed` parameters (`IRParam.passMode == .borrowed`) with zero signature clutter.
> 3. **Static aliasing & exclusivity (`LP007`):**
>    - Multiple simultaneous read-only borrows of the same variable (`sum(xs, xs)`, `bag.compareWith(bag.items)`) are allowed.
>    - Overlapping exclusive (`mut` / `takes` / `mutating` receiver) and addressable borrowed paths (`arr.appendAll(arr)`, `holder.appendFrom(holder.items)`, `merge(mut a, a)`) are rejected with `LP007`.
>    - Scalar fields of a mutating receiver (`counter.add(counter.count)`) and temporary rvalue expressions (`names.add(names[0])`) are allowed because they produce standalone values before the call begins.
>    - Passing an addressable **mutable global** (`var g := ...`) to a borrowed parameter of a function carrying `@sideEffects(State)` is rejected with `LP007` (copy into a local `let snap := g` first); passing mutable globals to `@pure` / `@sideEffects(none)` / `@sideEffects(IO)` functions, or passing immutable `let` globals to `@sideEffects(State)` functions, is allowed.
> 4. **Zero callee drop-overhead & deterministic temporary `deinit`:**
>    - Borrowed parameters are owned by the caller, not the callee: `LilaIRLowerer` omits `needsDrop` / move flags / `dropIfLive` on borrowed parameters and refines `typeNeedsDrop(.buffer(elem))` to `typeNeedsDrop(elem)` (eliminating O(n) drop scans on `Array<Int>`, `Array<String>`, etc.).
>    - Non-addressable droppable temporaries passed to borrowed parameters (e.g. `peek(Res(id: 1))` or `execute(takes invocation peek(Res(id: 2)))`) are cleaned up deterministically by the caller at statement end (or by `LilaVM` when the invocation frame completes).

### Possible Future Extensions (Aligned in Compiler Internals)
The compiler's internal borrow & ownership abstractions are now unified so that replacing `local [mut] ptr` with explicit borrowing later requires minimal surgery rather than a rewrite:

- **Shared internal vocabulary already in place:**
  - `LilaBorrowKind` (`.shared`, `.exclusive`) in `LilaAST.swift` with `LilaPointerKind.borrowKind` mapping `local [multiple] ptr` → `.shared` and `local mut ptr` → `.exclusive`.
  - `BorrowCapability` (`.valueCopy`, `.sharedBorrow`, `.exclusiveBorrow`, `.ownedTransfer`, `.persistentShared`) and the centralized `checkCallSiteBorrowExclusivity(...)` pass in `LilaPointerChecker.swift`, handling `for..in`, mutable-global `@sideEffects(State)`, arg-vs-arg, and receiver-vs-arg `LP007` uniformly for both `local [mut] ptr` and Option B borrows.
  - `CheckedVarBinding.parameterBinding(for:...)` in `LilaTypeChecker.swift` centralizing all callable parameter bindings (and reusing `localOrigin` for tied-borrow provenance).
  - `IRParamPassMode` (`.byValue`, `.borrowReadOnly`, `.borrowMutable`, `.ownedTransfer`, `.sharedPointer`) in `LilaIR.swift`, `LilaIRLowerer.swift`, and `LilaVM.swift`, where `calleeOwnsParameter` (`== .ownedTransfer`) is the single source of truth for parameter drops and `borrow` / `mut borrow` / `takes` ABI lowering.
- **Planned follow-up language features building on this foundation:**
  - **Tied return borrows (`-> borrow T`, `Optional<borrow T>`):** Returning zero-copy read-only views *out* of collections (`map.getRef(k)`, `text.slice(a, b)`) tied to `self` or a named input parameter, plus local `borrow x := ...` bindings.
  - **Replacing `local ptr` with `borrow` / `mut borrow`:** Unifying `local ptr` on objects, values, and non-escaping closures onto the same borrow syntax (making plain closure parameters non-escaping `.borrowReadOnly` by default and `takes` for escaping closures).
  - **Copy-on-Write (CoW) for stdlib collections:** Complementary O(1) value assignment/storage sharing (`let b := bigArray`) if needed alongside Option B's zero-copy parameter passing.

---

## 5. Plain-English Safety Q&A (How Borrowing Fits LILA's Rules)

One of the hardest parts of adding borrows in any systems language is avoiding subtle bugs when aliases, concurrency, and closures mix. Here is every edge case answered in plain English:

### Q1: What if I pass the *same* collection twice, and one argument mutates it? (`LP007`)
Suppose you have `foo(mut a, a)` or `merge(mut list, list)` — one parameter wants mutable/exclusive access (`mut` or `takes`) and the other is a read-only borrow of the **exact same variable** `list`.
- **The danger:** `merge` loops through the read-only borrow of `list` while pushing into the mutable `list`, growing the buffer and corrupting what it's reading!
- **LILA's rule:** LILA **already** solves this via `LP007` ("conflicting access")! Anytime a call passes two overlapping paths where at least one is exclusive (`mut`, `takes`, or a `mutating fn` receiver like `arr.appendAll(arr)`), `LilaPointerChecker` rejects it at compile time!
- **What about `arr.appendAll(other)` when `other` is borrowed?** If someone calls `arr.appendAll(arr)`, `LP007` blocks it cleanly because `self` is `mutating` (exclusive) and `other` borrows the same `arr`. If someone calls `sum(a, a)` where *both* are read-only borrows, both callers are only reading — **two simultaneous read-only borrows of the same variable are 100% safe and allowed!**

### Q2: What if the *inside* of a function mutates a global variable while holding a read-only borrow to it?
Suppose `var g: Array<Int> := [1, 2, 3]` is a module global, and `fn tricky(borrow xs: Array<Int>)` modifies `g.clear()` directly while still reading `xs`!
- **How we prevent it cleanly:**
  1. In `easy`/`moderate`/`laborious` LILA, any function mutating global state must already declare `@sideEffects(State)` (functions without `@sideEffects(State)` — including **all `@pure` and `@sideEffects(none)` stdlib algorithms** — literally *cannot* touch mutable globals!).
  2. For functions that *do* have `@sideEffects(State)`: either disallow passing a mutable global (or path reachable from `@sideEffects(State)`) as a read-only borrow unless no mutable global access occurs, OR only enable zero-copy borrowing when the target is proven free of global aliasing (for `@pure` and `@sideEffects(none)` functions — which are the 95% case — this aliasing hazard **cannot happen at all**!).

### Q3: What about `multiple mut ptr` aliases and Roadmap Item `1d`?
Suppose someone has *two* persistent shared mutable pointers (`var p1: multiple mut ptr Array<Int> := ...; var p2 := p1`) and passes `*p1` as a read-only borrow to `process(...)`, and `process` ALSO receives `mut p2` (or another `@sideEffects(State)` path accesses `p2`)!
- Look at [POINTERS_ACCESS_AND_LIFETIME.md §5.2](POINTERS_ACCESS_AND_LIFETIME.md#L282): LILA intentionally distinguishes persistent `multiple mut ptr` from local exclusive paths, and **Roadmap Item `1d`** (*"Runtime checks for multiple writable pointers"*) is specifically planned to catch dynamic aliasing conflicts across shared mutable pointers!
- Static `LP007` catches direct path overlap (`p1` with `mut p1`, or `box.arr` with `mut box`), and once Roadmap `1d` adds lightweight runtime borrow guards on `multiple mut ptr` dereferences, even indirect aliasing across `p1` vs `p2` is caught cleanly.
- Meanwhile, when borrowing a **non-pointer value** (`var arr := [1, 2, 3]`), **an `isolated` field**, or a **`single [mut] ptr` pointee**, there *are* no other aliases in the entire program — static `LP007` gives **100% compile-time certainty with zero runtime checks**.

### Q4: Can a read-only borrow escape into a variable, struct, return value, or closure? (`LP005`)
Remember the binder analogy: *"you may look while standing here, not take it back to your desk."*
- **Returning or storing a copy of a borrowed value:** If the type is **copyable** (`Array<Int>`, `String`, `Point`), doing `let copy := borrowedParam` or `return borrowedParam` simply makes an explicit value copy at that rare escape site (or calls `.clone()`), rather than letting a hidden pointer outlive the caller! Wait: in strict `borrow` mode (Option A), requiring explicit `.clone()` (or copying on explicit binding) makes the copy completely visible instead of hiding an $O(n)$ copy.
- **Closures:**
  - A **non-escaping `local ptr` closure** passed down the stack (e.g., `filter(xs, |x| check(borrowedParam, x))`) lives strictly shorter than the borrowed parameter, so capturing a read-only borrow inside a `local ptr` closure is safe as long as `LP007` prevents simultaneously mutating `borrowedParam`!
  - An **escaping closure** (stored in a variable, returned, or launched onto a thread) **cannot capture a borrowed reference** without copying a value snapshot (`LP005` blocks escaping references to local lifetimes, matching LILA's existing rule for `local ptr`!).

### Q5: How does borrowing interact with `isolated` fields and `takes`?
Read-only borrows actually make `isolated` fields **dramatically easier to use**!
- Today in LILA ([ISOLATION_MODEL_AND_RULES.md](ISOLATION_MODEL_AND_RULES.md)), an `object` with an `isolated items: Array<single ptr Item>` field cannot extract or copy `self.items` to pass to helper functions unless those helpers explicitly accept `local ptr Array<...>`!
- With read-only borrows, calling a helper `countMatching(self.items, predicate)` works naturally as a non-escaping read-only borrow — respecting every single `isolated` invariant (`self.items` stays owned exclusively by `self`, cannot escape (`LP005`), and cannot conflict with a simultaneous `self.mutatingMethod()` (`LP007`)).
- Calling `takes` on a borrowed parameter is forbidden (just as `takes` cannot move out of a `local ptr` or field — `LP010`), because the caller still owns the value!

### Q6: What about `synchronized object` and threads (`std.threads.launch`)?
- **`synchronized object`:** Synchronized objects are already implicitly shared handles guarded by per-instance monitors (`Synchronized` methods lock on call). They are small handles, not large value buffers, so they don't need value-copy borrowing (passing the handle shares the monitor as today). And because a borrowed parameter *cannot* outlive the synchronous call frame, a borrow is never sent across `std.threads.launch` (`LP005` / `takes comptime Invocation<R>` already rejects local captures in `invocation`).

### Q7: What about `comptime` evaluation?
- In `comptime` blocks and `comptime fn`, execution happens inside the compiler VM cleanly before codegen. Semantically, an immutable read-only borrow behaves identically to an unmutated value: `comptime` checks the exact same immutability (`LP003`), exclusivity (`LP007`), and non-escape (`LP005`) rules, so `comptime` and runtime stay 100% consistent.

### Q8: What happens during `for x in borrowedItems` iteration?
- LILA's `for..in` loop already borrows indexable collections in place and tracks `ctx.iteratedPaths` to forbid mutating the collection while looping (`LP007`)! Allowing `for x in borrowedItems` fits the existing loop borrow tracker seamlessly, and forbids mutating `borrowedItems` (which is already immutable inside the function anyway!).

---

## 6. Compiler & Stdlib Implementation Map (When Ready to Implement)

When LILA is ready to implement this plan, the changes are clean, modular, and follow existing compiler boundaries:

| Area | File(s) | Planned Work |
|---|---|---|
| **1. Syntax & AST** *(for explicit `borrow` in Phase 1)* | `LilaAST.swift`, `LilaParser.swift` | Add `isBorrow: Bool` (mutually exclusive with `isTakes` and `mut`) to `LilaParam`; parse `borrow name: Type` in parameter lists (disallowed alongside `local`/`single`/`multiple`/`mut` pointer modifiers if redundant, or clearly defined). |
| **2. Immutability & Purity Analysis** | `LilaTypeChecker.swift`, `LilaPointerChecker.swift` | Enforce `isMutable: false` on `borrow` bindings (`LP003`); add a simple post-check / flow pass on unannotated parameters in ordinary functions to tag non-mutated, non-escaping parameters as `isAutoBorrowed`. Reuse `resolveAccessPath` and `LP007` overlap checks at call sites so `foo(mut x, x)` is rejected whenever `x` is borrowed! |
| **3. Escape & Closure Rules** | `LilaPointerChecker.swift`, `LilaIRLowerer.swift` (`CaptureAnalyzer`) | Block returning/storing/escaping-closure-capturing a raw `borrow` of a non-copyable or local-only source (`LP005`); allow `local ptr` non-escaping closures to read borrowed params safely; copy explicitly where a copyable value is materialized locally (`let copy := borrowed`). |
| **4. IR & Bytecode Lowering** | `LilaIR.swift`, `LilaIRLowerer.swift`, `LilaVM.swift` | Add a read-only parameter-passing hint (`byRef` / `IRParamMode.borrowed`) on `IRFuncParam` and allow `LilaIRLowerer` to pass `refLocal`/`refGlobal`/`refField` pointers directly for borrowed slots without copying aggregate memory; in C (`3a`) / LLVM (`3b`) backends, emit `const T*` for large borrowed structs/objects/unions/arrays. |
| **5. Standard Library Adoption** | `std/collections/*`, `std/string/*`, `std/cmp/*` | Annotate read-only collection/string parameters with `borrow` (Phase 1) or immutable parameters (Phase 2), starting with `algorithms.lila`, `map.lila`, `set.lila`, `deque.lila`, and `string.lila`. |
| **6. Strictness Migration** | `LilaStrictnessChecker.swift` | In Phase 2, add an optional strictness warning (e.g., `[mutatedParameter]`) under `moderate` and an error under `laborious` whenever an unannotated parameter is mutated directly instead of creating a local `var copy := param`, giving users a smooth, predictable migration path before Phase 2 flips defaults. |

---

## 7. Summary

| Aspect | Outcome with This Plan |
|---|---|
| **Caller syntax** | Clean and unchanged: `contains(myArray, 42)` — no `&` clutter |
| **Performance** | Zero $O(n)$ copies for `Array`, `Map`, `Set`, `Deque`, `String`, `struct`, `object`, and `union` parameters |
| **Safety** | Protected statically by `LP003` (immutability), `LP005` (non-escape), and `LP007` (aliasing/exclusivity), plus Roadmap `1d` for `multiple mut ptr` |
| **Isolation & `deinit`** | Works seamlessly with `isolated` fields and non-copyable `single ptr` / `deinit` types without hidden reference counting |
| **Migration risk** | **Zero breaking changes** in Phase 1; gradual warning-driven transition in Phase 2; native C/LLVM `const T*` speedup in Phase 3 |
