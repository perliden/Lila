# LILA Tuples Specification (v1 — Final)

**Status**: Final implementation-ready specification — aligned with pointer-only `take`, statement-only `match`, conditionally local generics (`<local? T>`), `NoDeinit`/`Frozen`, `sync (const | mut) ptr T`, `link T`, and `@sideEffects(Pure)` / `@sideEffects(Contained)` / `@forbidSideEffects(...)`.

Tuples provide lightweight, positional, anonymous product types for multi-value returns (such as `let (var left, var right) := arr.splitAtMut(mid)` and, forward-looking, `let (tx, rx) := Channel.bounded<Int>(4)`) without introducing wrapper structs, partial-move tracking, or exceptions to LILA's ownership rules.

---

## 1. Core Syntax, Grammar & Parser Rules

- **Arity ≥ 2 only (`(T1, T2, ...)`)**:
  - No 0-tuples (`Void` already exists).
  - No 1-tuples: `(T)` and `(expr)` remain plain parenthesized grouping. `(T,)` and `(expr,)` emit a dedicated parse error noting that 1-tuples do not exist in LILA.
  - Trailing commas are permitted on arity ≥ 2 for multi-line formatting (`(a, b,)`).
- **Positional-only access (`.0`, `.1`, ...)**:
  - Tuples have unnamed elements; use a `struct` when named fields are desired.
  - Tuple indices are compile-time integer literals only (dynamic indexing like `t.i` is rejected).
- **Chained indexing (`nested.0.1`)**:
  - When `.` is followed by a float literal token, the parser splits it into sequential tuple index accesses (`.0` then `.1`) only if both halves are plain non-negative base-10 integer literals (rejecting exponents such as `1e2`, hex floats, or out-of-bounds indices).
- **Parser disambiguation with function types and `view`**:
  - Lookahead for `->` immediately after the matching closing `)` separates `(Int, String)` (tuple type) from `(Int, String) -> Bool` (2-parameter function type).
  - The same `->` lookahead separates `view (Int, String)` (read-only borrow of a tuple) from `view (Int, String) -> Bool` (local closure type).
  - A 1-parameter function taking a tuple writes `((Int, String)) -> Bool`.
- **Tuple literals, `take`, and evaluation order**:
  - Tuple literals `(e1, e2, ...)` evaluate strictly left-to-right. Runtime errors halt execution without unwinding, so half-constructed tuples are never observable.
  - Element positions accept `take` on unique pointers directly (e.g., `return (take a, take b)`), matching struct constructor moves.
  - **Expected-type propagation**: Expected tuple types propagate element-by-element for:
    - numeric literal sizing: `let p: (Int32, Float32) := (1, 2.5)`
    - unqualified union variants: `return (Some(take p), None)`
    - `take` freezing/sharing: `(take mutPtr, 1)` → `(single const ptr T, Int)`
    - fresh-literal `sync mut ptr T` → `sync const ptr T` downgrade: `let p: (sync const ptr C, Int) := (counter, 1)`
    - Unannotated `(1, 2.5)` defaults to `(Int, Float)`; `(None, None)` is a type-inference error.
- **Destructuring `let` bindings**:
  - Basic: `let (a, b) := expr` and `let (a, b) := try openPair()` (consuming the fresh rvalue tuple unwrapped by `try` on `Result<(A, B), E>`).
  - Optional whole-pattern type annotation: `let (a, b): (Int, String) := expr`.
  - Per-element `var`: `let (var left, var right) := arr.splitAtMut(mid)` (rejected on bare borrow bindings `view T` / `mut T`, matching LILA's rule for `var` bindings).
  - Wildcard discards: `_` ignores an element (e.g., `let (first, _) := makePair()`). Multiple `_` in one pattern are valid; duplicate binding names (`let (x, x) := ...`) are compile-time errors.
  - Nested patterns: `let ((a, b), c) := expr`.
  - **Scope & visibility**: Permitted in function, method, and block bodies, and at file scope for non-local tuples (where any `var` element becomes a mutable global subject to `@sideEffects(Globals)`). Visibility modifiers (`public`, `fileprivate`) are permitted on file-scope destructuring `let` and apply to all bindings in the pattern; `public` rejects any `var` element and requires every bound element type to satisfy `Frozen`, matching top-level `public let`.
- **`for` loop tuple destructuring**:
  - **Iterator & by-value loops**: `for (a, b) in expr` and per-element `var` (`for (var a, b) in expr`, `for (k, _) in entries`, nested `for ((a, b), c) in expr`) desugar directly over LILA's existing `for` loop lowering by destructuring the yielded tuple (`let (a, b) := __item`), preserving all dispatch order, ambiguity guard, provenance, and deinit-before-unlock rules.
  - **Borrowed contiguous loops (`for view` / `for mut`)**:
    - `for view (a, b) in c` (over `Contiguous<(A, B)>`) Read-locks `c` and binds each element as a read-only `view` borrow (or copyable read-only value), allowing nested tuple patterns and `_`.
    - `for mut (a, b) in c` (over `MutContiguous<(A, B)>`) Exclusively locks `c` and binds `a: mut A` and `b: mut B` as a disjoint sibling lock group over the current element, allowing side-by-side mutation of both elements in the loop body while keeping `c` exclusively locked. Supports nested tuple patterns (e.g., `for mut ((a, b), c) in arr`) and `_` discards, recursively splitting nested tuple elements into a disjoint sibling `mut` lock group while keeping the backing container exclusively locked.
    - Per-element `var` is rejected inside `for view` and `for mut` (bare borrows cannot be `var`), and tuple destructuring is rejected on scalar ranges (`for (a, b) in 1..5`).
- **Explicit v1 syntactic exclusions**:
  - No `var (a, b) := ...` or `for var (a, b) in ...` (use per-element `var`: `let (var a, var b) := ...` and `for (var a, var b) in ...`).
  - No destructuring reassignment (`(a, b) := (b, a)`).
  - No parameter-list destructuring (`fn f((a, b): (Int, String))`).
  - No implicit tuple splatting or auto-tupling: calling a 2-parameter `fn f(a: Int, b: String)` with `f(pair)` is rejected, and calling a 1-parameter `fn g(p: (Int, String))` requires `g((1, "hi"))`.

---

## 2. Statement-Only `match` & Refutable Tuple Patterns

LILA `match` is strictly statement-only. Tuple patterns are supported both directly on tuple scrutinees (`match pair { ... }`) and nested inside union payloads (`match res { Ok((a, b)) => ..., Err(e) => ... }`):

- **Allowed sub-patterns**: Each element slot recursively accepts any valid LILA pattern—literals (`(0, y)`), union variants (`(Some(a), None)`), wildcards (`_`), nested tuples (`((a, b), c)`), and bindings (`x` / `var x`, subject to the same `var` rules as destructuring `let`).
- **Product exhaustiveness & reachability**:
  - A `match` over `(T1, T2, ...)` is exhaustive iff every combination of the element types' domains is covered by unguarded arms (e.g., `(Some(_), Some(_))`, `(Some(_), None)`, and `(None, _)` exhaust `(Optional<A>, Optional<B>)`; open domains such as `Int` or `String` require a wildcard or binding).
  - Guarded arms are excluded from static coverage, and an arm is rejected as unreachable if it is fully subsumed by earlier unguarded arms.
- **Three-category `match` payload modes** (mirroring `Optional<local? T>` / `Result<local? T, local? E>`):
  - **Consuming rvalue `match`** (ownership/`deinit`-bearing rvalue tuple):
    - All tags and literals across the tuple pattern are tested before moving any element into a binding (*test-before-move*). If element `.1` fails to match `0` in `(Some(p), 0)`, element `.0` was only inspected, never moved, so later arms still observe the intact rvalue.
    - `if` guards are forbidden on arms that move owned non-copyable elements out of an rvalue tuple.
    - Any non-copyable or `deinit` element matched by `_` in the selected arm is dropped immediately in reverse positional order upon entering the arm.
  - **Read-only borrow `match`** (addressable ownership/`deinit`-bearing named tuple, `view` / `const` / read-only `self` scrutinee, or copyable read-only local tuple):
    - Places a Read lock on the scrutinee for the matched arm, binds pointer/non-copyable elements as `view` borrows (deeply downgrading any nested `mut` / `local MutSlice`), forbids `var` bindings on immutable/`view` scrutinees, and permits `if` guards (enforcing Snapshot-First Pure-Read Condition rules).
  - **Exclusive reborrow `match`** (direct binding, `mut` borrow, or rvalue of a borrow-only mutable local tuple such as `(mut Int, Int)` or `(local MutSlice<Int>, Int)`):
    - Places an Exclusive lock on the scrutinee across guard and arm, binds `mut U` / `local MutSlice<U>` (with per-element `var` permitted when the scrutinee is a `var` binding, `mut` borrow, or rvalue, and rejected on immutable `let` scrutinees), permits `if` guards, and rejects nested `match` on the same locked scrutinee.

---

## 3. Ownership, Moves, Cleanup & Parameter Passing

- **Copyability**: A tuple `(T1, T2, ...)` is copyable iff every element type `Ti` is copyable.
- **Fresh rvalue destructuring** (`let (a, b) := ...`, `let (a, b) := try ...`):
  - Permitted for any tuple, including non-copyable tuples holding `single (const | mut) ptr`, `deinit` types, or `isolated object`.
  - Each element moves directly into its binding with zero copies; no named tuple variable ever enters a moved-from or partially moved state.
- **Immediate cleanup on `_` discard**:
  - Discarding a non-copyable or `deinit` element with `_` runs its `deinit` (and frees any `single ptr`) immediately at the end of the `let` statement (or upon entering a `match` arm / `for` iteration) rather than deferring to scope exit (e.g., `let (first, _) := makeDeinitPair()` runs `deinit` on the second element immediately; forward-looking: `let (tx, _) := Channel.bounded<Int>(4)` closes the receiver immediately).
  - When multiple elements are discarded in one statement (`let (_, a, _) := ...`), immediate `deinit` executes in deterministic reverse positional order (`.2` then `.0`), enforcing the enclosing function's `@sideEffects(...)` / `@forbidSideEffects(...)` bounds.
- **Named tuple variables** (`let pair := ...`): Behave identically to anonymous struct variables:
  - **Copyable tuple**: `let (a, b) := pair` copies elements; `pair.0` / `pair.1` read normally; `var pair` permits reassigning `pair` or individual elements (`pair.0 := ...`).
  - **Non-copyable tuple**: Stays pinned to its declaring scope. `let (a, b) := pair` and `take pair` are rejected; elements are accessed via `view` / `mut` borrows.
  - **Shallow mutability on `let` tuples with `single mut ptr`**: Matches struct locals—`let pair := (a, b); pair.0.mutate()` is permitted, while reassigning `pair.0 := ...` is rejected. Behind `view`, auto-borrowed parameters, `single const ptr`, `multiple const ptr`, or `let` globals, all elements are deeply immutable.
- **Destructive `take` on `Optional<single (const | mut) ptr T>` elements**:
  - Permitted on a mutable named tuple (`var pair: (Optional<single mut ptr A>, Int)` → `take pair.0`), through a `let p: single mut ptr (Optional<single mut ptr A>, Int)` (`take p.0`), and through a `m: mut (Optional<single mut ptr A>, Int)` borrow (`take m.0`), replacing the element with `None`—matching mutable struct fields.
  - Subject to all standard destructive `take` rules (disallowed in `@sideEffects(Pure)` on non-local targets, through `link T` paths, under active borrow locks, or on mutable globals without `@sideEffects(Globals)`).
  - Does not apply to `Optional<(single mut ptr A, Int)>` (destructive `take` remains strictly `Optional<single (const | mut) ptr T>`).
- **Deterministic `deinit` order**: A named tuple variable containing `deinit` elements runs `deinit` in reverse element order (`.N-1` down to `.0`) at lexical scope exit—and for local tuples, strictly before releasing any borrow locks.
- **Auto-borrowed parameters & `sync`-bearing tuples**:
  - Ordinary non-pointer tuples are automatically read-only borrowed as value parameters (zero copy), matching `struct`.
  - Copyable tuples containing `sync (const | mut) ptr` pass by value (atomic refcount copy), matching built-in containers holding `sync` pointers.
  - A named mixed tuple holding both `sync (const | mut) ptr` and a non-copyable element (e.g., `(sync mut ptr Counter, single mut ptr Handle)`) can neither be auto-borrowed nor copied by value, so passing the named tuple as a whole value parameter is rejected (callers destructure on return or pass `.0` and `.1` individually).

---

## 4. Type System, Locality, Borrowing & Pointer Integration

- **Conditional locality (`isLocal` / `containsMutableLocal`)**:
  - Computed structurally as part of LILA's least fixed-point locality analysis: a tuple is local iff any element has `isLocal == true`, and `containsMutableLocal` is `true` iff any element has `containsMutableLocal == true`.
  - Writing an explicit `local (T1, T2)` prefix in a type annotation is rejected as a syntax/type error—tuple locality is strictly inferred structurally from its element types (matching `Optional<local T>`).
  - Local tuples use inline, stack-compatible storage (never boxed or heap-allocated) and are rejected behind `single`, `multiple`, and `sync` heap pointers, in globals, in non-local fields, and in escaping closures.
- **Within-tuple-literal exclusivity**:
  - Evaluating `(e1, e2, ...)` enforces the same within-call exclusivity rules across sibling element expressions as function call arguments—rejecting `(arr.atMut(0), arr.atMut(1))` or `(arr.at(0), arr.atMut(0))`, while allowing disjoint paths like `(take self.a, take self.b)` and multiple read borrows `(arr.at(0), arr.at(1))`.
- **Borrowing & sibling-disjoint lock groups**:
  - Named local tuples inherit field-path-disjoint exclusivity (`pair.0` vs. `pair.1`), matching `local struct`.
  - Destructuring a local tuple rvalue transfers each element's provenance to its binding. Bindings destructured from the same disjoint split (e.g., `let (var left, var right) := arr.splitAtMut(mid)` under `@lifetime(mut self)` or `for mut (a, b) in pairs`) form a disjoint sibling lock group sharing one Exclusive lock on the backing root (`arr`): `left` and `right` do not conflict with each other (allowing `merge(mut left, mut right)` and side-by-side mutation), while `arr` remains exclusively locked until all sibling bindings leave scope.
  - For multi-source `@lifetime(a, b)` returning `(view Int, view Int)`, because LILA's `@lifetime` tracks one root set per return value, both bindings conservatively inherit `{a, b}`.
  - Nested 2-level mutable borrows (`mut (view T, Int)`): The universal escape guard applies to tuple element assignments (`m.0 := shorterView`), rejecting writes of shorter-lived local provenance into `mut` parameters.
- **Valid heap-pointer and composite contexts**:
  - Tuples may appear behind `single (const | mut) ptr (A, B)`, `multiple const ptr (A, B)` (iff `Frozen`), and `link (A, B)` (inside `isolated object` iff `NoDeinit`, non-local, and no `sync` pointers), with auto-dereference on `.0` / `.1` (`p.0`, `v.0`).
  - Fresh non-copyable tuples construct directly into heap pointers (`let p: single mut ptr (single mut ptr A, Int) := (take a, 1)`), union payloads (`Ok((take a, take b))`), and `return makePair()` forwarding.
  - Tuples are valid inside `newtype`, `struct`, `object`, `union`, `Array`, `FixedArray`, `Optional`, `Result`, and `<local? T>` (subject to locality, `Frozen`, `NoDeinit`, `sync`, and `link` rules).
- **`NoDeinit` & `Frozen`**:
  - A tuple satisfies `NoDeinit` iff `!isLocal` and every element satisfies `NoDeinit` (matching `Optional<local? T>` and `struct` in current LILA).
  - A tuple satisfies `Frozen` iff `!isLocal` and every element satisfies `Frozen`.
- **`sync (const | mut) ptr T` inside tuples (Allowed)**:
  - Matches built-in `Optional`, `Result`, `Array`, and `FixedArray`, enabling helpers that return e.g. `(sync mut ptr Counter, single mut ptr Handle)` or `(sync const ptr Config, Int)`.
  - **No tuple covariance**: Implicit element-wise `sync mut ptr T` → `sync const ptr T` downgrade applies only to fresh tuple literals under an expected type (`let p: (sync const ptr C, Int) := (counter, 1)`). An existing variable of type `(sync mut ptr C, Int)` does not implicitly convert to `(sync const ptr C, Int)`.
  - A tuple containing any `sync (const | mut) ptr` automatically inherits all `sync` restrictions: rejected inside user `struct`/`object`/`union`, rejected behind `single const ptr` / `multiple const ptr` / `link T`, unborrowable via `view` / `mut` (and containers like `Array<(sync mut ptr Counter, Int)>` inherit the `sync`-container ban on `at`/`atMut`/`slice`/`for view`/`for mut`), excluded from `==`/`!=` and `print`/`println`/`Debug.println`, and subject to Snapshot-First rules in Level 1 conditions.
- **`link T` inside tuples**:
  - Permitted only inside `isolated object` methods and `where` helpers; confined to the isolated object (cannot escape or appear in method signatures); passes by reference for `mut` (never copy-in/copy-out); reading `.i` through `view` or `mut` downgrades to `view`; disables built-in `==`/`!=` and `print`/`println`/`Debug.println`.
- **Built-in `==`/`!=`, `print`/`println`, `Debug.println`, and behavioral typespecs**:
  - Copyable tuples (including copyable read-only local tuples such as `(view Int, String)`, comparing `view T` by pointed-to value) support structural `==` and `!=` iff every element supports built-in `==`/`!=`. Non-copyable tuples (including mutable local tuples such as `(mut Int, Int)` and `(single mut ptr A, Int)`) reject built-in `==`/`!=`.
  - Both copyable and borrow-only local tuples support `print`, `println`, and `Debug.println` iff every element is printable, formatting as `(a, b)` and enforcing the same non-printable type bans.
  - **Behavioral typespecs (`Equatable`, `Comparable`, `Hashable`, etc.)**: Tuples do not implicitly conform to behavioral typespecs in v1, preserving LILA's No Structural Duck Typing invariant.
- **`comptime` & `reflect.*`**:
  - Tuples are usable in `comptime` (subject to the standard rule that local tuples cannot escape `comptime` into runtime).
  - Canonical `reflect.name((A, B))` formats element names using the same canonical spellings as scalar `reflect.name` (so `(Int, String)` formats as `(Int64, String)`).
  - `reflect.kind(T)` returns `"tuple"`.
  - Add three reflection helpers—all accepting both type expressions and `ReflectType` handles:
    - `reflect.isTuple(T) -> Bool`
    - `reflect.tupleArity(T) -> Int` (compile-time error if `T` is not a tuple)
    - `reflect.tupleElement(T, index: Int) -> ReflectType` (compile-time error if `T` is not a tuple or `index` is out of bounds)
  - `std.threads.launch` transferability checks recurse into tuple elements via `reflect.isTuple`, `reflect.tupleArity`, and `reflect.tupleElement`. (Forward-looking: `std.channels` will apply the same recursive check once implemented.)

---

## 5. Standard Library Migration: `splitAt` / `splitAtMut`

Migrate disjoint slice splitting from nominal pair structs to native tuples across `std.collections` and `std.prelude`:

- Updated signatures on `Array<T>`, `FixedArray<T, comptime N: Int>`, `Slice<T>`, `MutSlice<T>`, `Contiguous<T>`, and `MutContiguous<T>`:

```lila
// On Array<T>, FixedArray<T, N>, Contiguous<T>: @lifetime(self)
// On Slice<T>, MutSlice<T>: @lifetime(copy self)
@sideEffects(Pure)
public fn splitAt(mid: Int) -> (local Slice<T>, local Slice<T>)

// On Array<T>, FixedArray<T, N>, MutContiguous<T>: @lifetime(mut self)
// On MutSlice<T>: @lifetime(copy self)
@sideEffects(Contained)
public mutating fn splitAtMut(mid: Int) -> (local MutSlice<T>, local MutSlice<T>)
```

- **Removal of wrapper structs**: Remove `SlicePair<T>` and `MutSlicePair<T>` from `LilaStandardLibrary/std/collections` and `std.prelude`, and migrate all call sites and tests to tuple destructuring (`let (left, right) := arr.splitAt(mid)` and `let (var left, var right) := arr.splitAtMut(mid)`).

---

## 6. LilaVM, Lowering & Migration Checklist

- **Representation & lowering**:
  - Lower tuples as fixed-layout positional aggregates (identical to anonymous structs, with inline stack-compatible storage for local tuples).
  - Lower `let (a, b) := expr` and `for (a, b) in expr` by moving/initializing each element directly into its target binding slot without copying non-copyable elements, and emitting immediate reverse-order teardown for `_` discards.
  - Lower refutable tuple `match` arms via a decision tree / pattern-matrix compiler that evaluates all tag/literal checks before emitting element moves for the winning arm.
- **Migration checklist (v1)**:
  - `std.collections` & `std.prelude`: Migrate `splitAt` / `splitAtMut` to `(local Slice<T>, local Slice<T>)` / `(local MutSlice<T>, local MutSlice<T>)` and remove `SlicePair<T>` / `MutSlicePair<T>`.
  - `std.threads`: Update `comptime` transferability checks in `LilaStandardLibrary/std/threads/threads.lila` to detect tuples (`reflect.isTuple(t)`) and recurse across `0..<reflect.tupleArity(t)` using `reflect.tupleElement(t, i)`.
  - `docs/LANGUAGE_REFERENCE.md`: Document tuple types/literals, `let` (including file-scope visibility) and `for` (including nested `for mut`) destructuring, statement-only refutable tuple `match`, sibling-disjoint borrow locking, `Debug.println` tuple formatting, updated `splitAt`/`splitAtMut` signatures, and `reflect.kind(T) == "tuple"` / `reflect.isTuple` / `reflect.tupleArity` / `reflect.tupleElement`.
- **Forward-looking note (`std.channels`)**:
  - `LilaStandardLibrary/std/channels` is not yet implemented. When `std.channels` is added, `Channel.bounded<T>(...)` should return the sender/receiver pair as a tuple, and its `comptime` transferability checks should recurse into tuple elements using `reflect.isTuple`, `reflect.tupleArity`, and `reflect.tupleElement`.

---

## 7. Verification Matrix

### Accept

- Multi-return rvalue destructuring of non-copyable tuples using user-defined pointer/`deinit` pair helpers: `let (a, b) := makePair()` (returning `(single mut ptr A, single mut ptr B)`), `return (take a, take b)`, and `let (a, b) := try openPair()`.
- Immediate reverse-order `deinit` on `let (_, a, _) := ...` (verified via drop-order side effects before scope exit).
- File-scope destructuring `let` with visibility modifiers: `public let (A, B) := (1, "hi")` (both `Frozen`) and `fileprivate let (var c, d) := (0, 2)` (with `var` element requiring `@sideEffects(Globals)`).
- Chained indexing `nested.0.1`, `view (Int, String)` vs. `view (Int, String) -> Bool`, and `((Int, String)) -> Bool`.
- Expected-type propagation: `let p: (Int32, Float32) := (1, 2.5)`, `return (Some(take p), None)`, freezing `(take mutPtr, 1)` to `(single const ptr T, Int)`, and fresh-literal downgrade `let p: (sync const ptr C, Int) := (counter, 1)`.
- Nested destructuring `let ((a, b), c) := ...` and `for` tuple destructuring: `for (a, b) in pairs`, `for (var a, _) in mutPairsIter`, `for view (a, b) in arrOfPairs`, `for mut (a, b) in arrOfPairs` (mutating both `a` and `b` side-by-side), and nested `for mut ((a, b), c) in nestedPairs` (recursively splitting into disjoint sibling `mut` locks while keeping the backing container exclusively locked).
- Statement-only `match` with irrefutable (`Ok((a, b))`) and refutable (`(Some(p), 0)` / `(Some(p), _)` / `(None, _)`) tuple patterns across all three modes: consuming test-before-move on rvalues, read-only `view` bindings with `if` guards on named non-copyable tuples, and Exclusive reborrow `match` (including `var` bindings and `if` guards) on `(mut Int, Int)` / `(local MutSlice<Int>, Int)`.
- Migrated `splitAt` / `splitAtMut` with sibling-disjoint mutable destructuring: `let (var left, var right) := arr.splitAtMut(mid)` followed by `merge(mut left, mut right)` and recursive `let (var a, var b) := left.splitAtMut(k)` while `arr` stays locked until scope exit.
- Destructive `take` on `var pair.0`, `single mut ptr p.0`, and `mut` borrow `m.0` of `(Optional<single mut ptr A>, Int)`.
- Returning `(sync mut ptr Counter, single mut ptr Handle)` and `(sync const ptr Config, Int)`, plus auto-deref through `single ptr (Int, String)`.
- Structural `==`/`!=` on copyable tuples (including `(view Int, String)`), `println((1, "hi"))` → `(1, hi)`, `Debug.println((1, "hi"))` → `(1, hi)`, `NoDeinit`/`Frozen` inference (`false` for local tuples), `comptime` tuples, `reflect.name((Int, String)) == "(Int64, String)"`, and `reflect.kind(T) == "tuple"` / `reflect.isTuple` / `reflect.tupleArity` / `reflect.tupleElement` on both type expressions and `ReflectType` handles.
- `std.threads.launch` accepting a transferable tuple (e.g., `(Int, single mut ptr A)` or `(Int, sync const ptr C)`).

### Reject

- 0-tuple `()` as a type/value and 1-tuple `(Int,)` / `(1,)` with a dedicated diagnostic.
- Explicit `local` prefix on tuple type annotations: `local (Int, String)` and `local (local Slice<Int>, Int)`.
- `public let (var a, b) := (1, 2)` and `public let (a, b) := (makeHandle(), 2)` (non-`Frozen` element) at file scope.
- `var (a, b) := ...`, `for var (a, b) in ...`, `for (a, b) in 1..5`, `for view (var a, b) in ...`, `(a, b) := (b, a)`, `fn f((a, b): ...)`, `let (x, x) := ...`, and tuple splatting `f(pair)` into a 2-arg function.
- Destructuring or `take`-ing from a named non-copyable tuple (`let pair := makePair(); let (a, b) := pair`).
- `if` guards on move-bound consuming rvalue tuple `match` arms, non-exhaustive tuple `match` matrices, unreachable tuple arms, and `var` bindings in read-only borrow `match`.
- Within-tuple-literal exclusivity violations: `(arr.atMut(0), arr.atMut(1))` and `(arr.at(0), arr.atMut(0))`.
- Storing shorter-lived local provenance through `mut (view Int, Int)` (`m.0 := localView`).
- `var` on bare borrow elements (`let (var v, x) := (arr.at(0), 1)`).
- Tuple covariance on `sync` variables (`let p: (sync mut ptr C, Int) := ...; let q: (sync const ptr C, Int) := p`), passing a named mixed `(sync mut ptr Counter, single mut ptr Handle)` as a whole value parameter, storing a `sync`-bearing tuple in a user `struct` or behind `single const ptr`, borrowing it with `view`/`mut`, or using it with `==`/`println`/`Debug.println`.
- Built-in `==`/`!=` on non-copyable or mutable local tuples (`(mut Int, Int)`, `(single mut ptr A, Int)`).
- Passing `(Int, String)` to `<T: Equatable>` (no implicit behavioral conformance).
- Sending a local tuple (or a tuple containing a non-transferable element such as `link T` or `multiple mut ptr T`) across `std.threads.launch`, or calling `reflect.tupleArity` on a non-tuple / `reflect.tupleElement` out of bounds.
