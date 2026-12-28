# First-Class Functions, Unboxed Closures & Function Items

This document specifies LILA's first-class erased function types, zero-allocation unboxed struct closures (`__LilaClosure_N`), named function items (`__LilaFnItem_*`), explicit capture syntax, minimal effect inference, coercion rules, reflection contract, and concurrency restrictions. For the built-in `Callable` typespec grammar and generic bounds, see [TYPESPECS_AND_GENERICS.md](TYPESPECS_AND_GENERICS.md). For a concise overview, see [LANGUAGE_REFERENCE.md](../LANGUAGE_REFERENCE.md#first-class-function-types--closures).

---

## 1. Callable Categories

LILA has two representations of callable values—erased first-class function types and zero-allocation unboxed callables (anonymous closure structs and named function items):

| Callable Kind | Concrete Type | Capabilities | Call Lowering |
| :--- | :--- | :--- | :--- |
| **Named `fn` / `where` helper** | Unique zero-sized function item (`__LilaFnItem_<name>`) | `Escapable & Copyable & NoDeinit` (`Frozen` iff non-ambient) | Direct static call (inlinable in C) |
| **Unboxed closure literal** | Unique anonymous `__LilaClosure_N` struct | Derived structurally from captured fields (`Frozen` iff all fields `Frozen` & non-ambient) | Direct static call to compiler-internal `__call` |
| **Erased function** | `[@effects(...) \| @banEffects(...)] (P...) -> R` | `Escapable & Copyable & NoDeinit`, **`!Frozen`** | Indirect call |
| **Erased owned / local closure** | `single const ptr (P...) -> R` / `view (P...) -> R` | Existing pointer/local capabilities, **`!Frozen`** | Indirect call |

All four categories satisfy compatible `Callable(P...) -> R` generic bounds (see [TYPESPECS_AND_GENERICS.md](TYPESPECS_AND_GENERICS.md#21-the-built-in-callable-typespec)).

---

## 2. Erased Function Types

An erased function type is written:

```text
[@effects(...) | @banEffects(...)] ([take] P1, [take] P2, ...) -> R
```

- Parameter names are not part of the type; `->` is right-associative (`() -> (Int) -> Int`).
- Default parameter values (`:= expr`) are **not** allowed in function types or closure parameter lists. Calling through a function variable, parameter, or closure is positional-only (passing a labeled argument is a compile-time error).
- Referencing a named function with default parameters as a value (`let f := createWindow`) yields its full-arity signature (`(String, Int, Int, Bool, Bool) -> Window`); defaults do not synthesize partial-application wrappers or overloads.
- Unannotated erased function types default to `@banEffects(Globals)` (`Outside, Concurrency, Blocking`).
- **`!Frozen` & Concurrency Loophole Closed:** Plain erased function types `(P...) -> R` (as well as `single const ptr (P...) -> R` and `view (P...) -> R`) do **not** satisfy `Frozen`. They are unconditionally rejected inside `multiple const ptr`, `std.threads.launch`, `std.parallel.offload`, `std.channels.*`, `std.parallel` Layer 2 / scoped fork-join, and `std.parallel.pipe`. Use unboxed closures or named function items for thread-safe and parallel callables.
- Function-type subtyping is contravariant in parameters, covariant in return type, and covariant in effect sets (`actualEffects ⊆ expectedEffects`).

---

## 3. Unboxed Struct Closures & Capture Rules

When an anonymous closure (`fn [captures...] (params...) -> R = expr` / `{ ... }`) or standalone named local closure (`fn name [captures...] (...) ...` outside statement-level `where`) appears in an unannotated `let`/`var` binding or in a context expecting a generic `F: Callable(...)`, the compiler synthesizes a unique anonymous struct type prior to monomorphization and `LilaIR`:

```lila
let factor: Float64 := 2.5
let scale := fn [factor] (x: Float64) -> Float64 = x * factor

// Conceptually desugars to:
// struct __LilaClosure_1 {
//     private let factor: Float64
//     @effects(Pure)
//     fn __call(x: Float64) -> Float64 = x * self.factor
// }
```

- `__call` is strictly compiler-internal; calling `f.__call(...)` directly is rejected as an undefined member error (using the user-facing function signature).
- Unboxed closures and function items do **not** synthesize `==`/`!=` (nor `Equatable`/`Comparable`/`Hashable`) and are unprintable (`print`/`println` rejected).
- Uninstantiated generic functions cannot be referenced as function-item values.
- Non-ambient unboxed closures and function items evaluate natively in `comptime` as ordinary structs and static calls.

### Capture Rules

- Omit `[...]` when non-capturing (empty `[]` is a syntax error); a 0-capture closure synthesizes a 0-field zero-sized struct.
- Every captured enclosing local, parameter, or `self` must be listed explicitly in `[...]`:
  - **Copy captures (`[x]`, `[cfg.scale]`, `[alias := expr]`):** Evaluated eagerly left-to-right in the enclosing scope and stored in `private let` fields (requires `Copyable`). Accepts `Frozen` values, `multiple const ptr`, `view U`, `local Slice<U>`, `Optional<view U>`, and read-only `link T` inside `isolated object`.
  - **Move captures (`[take x]`):** Generalized from `single (const | mut) ptr` to any `!Copyable & Escapable` whole variable/parameter (`single (const | mut) ptr`, `isolated object`, `deinit` types, non-copyable composites/unions/tuples) or destructive extraction on a mutable `Optional<T>` place (`T: !Copyable & Escapable`). Ownership and `effectiveDeinitEffects` transfer into the closure struct; fields drop in reverse capture declaration order when the closure drops.
- **Read-only captures inside body:** Captured fields are immutable `private let` fields inside a non-mutating `__call`. Mutating a captured field, mutating through a captured `single mut ptr` field, or `take`-ing a captured field inside an unboxed closure body is rejected.
- **Creation-time checks & Pure-Read Conditions:** Capture initializers run in the enclosing scope at closure creation time and obey the enclosing callable's allowed effects, move states, borrow locks, and Pure-Read Conditions (`[take x]` and mutating/effectful `[alias := expr]` are rejected in Pure-Read Conditions; local `var` mutation strictly inside a closure body defined within a condition remains permitted).
- **Local captures & lexical locks:** Capturing any `!Escapable` value (`view U`, `local Slice<U>`, `Optional<view U>`) or read-only `link T` inside `isolated object` synthesizes a local struct (`!Escapable`, `!Frozen`) that inherits lexical Read locks on its root containers. Owned `[take p]` escapable captures may coexist with local captures in a local struct closure; owned fields drop before lexical borrow locks release.
- **Structural capability derivation:**
  - `Escapable`, `Copyable`, and `NoDeinit` derive strictly from the captured fields via existing composite rules.
  - `Frozen` holds iff every captured field satisfies `Frozen` **and** `__call` has no ambient effects (`Pure` or `Contained`).
  - `effectiveDeinitEffects` is the union of `effectiveDeinitEffects(field)` across all captured fields, enforced at closure drop sites.

```lila
struct Header {
    prefix: String
    deinit { println("drop header") }
}

@effects(IO.Console)
fn applyOwned<F: Callable(Int) -> String>(take f: F, n: Int) -> String = f(n)

fn ownedCaptureExample() {
    let hdr := Header(prefix: "id-")
    let fmt := fn [take hdr] (n: Int) -> String = hdr.prefix ++ std.convert.intToString(n)
    println(applyOwned(take fmt, 7)) // Prints "id-7", then "drop header"
}
```

### Explicit v1 Capture Bans

- Bare `mut T` borrows (`[m]` or `[mut x]`) and `!Escapable` `[take x]` captures (such as `local MutSlice<T>` or local `deinit` guards).
- `synchronized object` and `sync (const | mut) ptr C` (and containers holding them).
- `isolated` fields of an object except read-only `link T` inside `isolated object` methods (yielding a local struct closure).
- Mutating or `take`-ing a captured field (or mutating through a captured `single mut ptr`) inside the closure body.
- `CallableOnce`, `CallableMut`, and direct `invocation closure(...)` target syntax are deferred to v2.

---

## 4. Minimal Effect Inference, Default `Globals` Ban & `@strictness`

- **Unannotated unboxed closure literals:** Forbid `Globals`, `Globals.Read`, and `Globals.Write` by default. Within that non-`Globals` ceiling, the compiler infers the minimal concrete `LilaEffectSet` directly from the body:
  - No ambient effects and purity-compliant → `@effects(Pure)`.
  - No ambient effects, mutates a `mut` parameter or calls a `Contained` helper on a non-local target → `@effects(Contained)`.
  - Invokes non-`Globals` ambient effects (`Outside`, `Concurrency`, `Blocking`) → minimal union of used effects.
  - For recursive named local closures (`fn rec [n] (x: Int) -> Int = ...`), self-recursive edges contribute no additional effects during fixed-point computation.
- **Explicitly annotated unboxed closure literals:** An explicit `@effects(...)` annotation is an exact allowlist checked against the body and **may explicitly opt into `Globals`, `Globals.Read`, or `Globals.Write`** (e.g., `@effects(Globals.Read) fn (x: Int) -> Int = x + counter`). `@banEffects(...)` remains forbidden on concrete closure literals.
- **Closures inside `@effects(<Base>, Adapts)`:** Closure literal bodies inherit the enclosing Adapts deferral context during parametric checking. Constructing/returning a closure does not widen the enclosing specialization; its concrete inferred `__call` carries any specialized adapting effects. Invoking the closure inside the Adapts body (directly or through another Adapts callee) contributes those effects to the enclosing specialization summary. Explicit closure annotations remain hard contracts. `Adapts` itself is forbidden on closure literals.
- **No effect widening bypass:** Constructing a closure does not execute its body; its inferred or declared body effects are checked wherever it is invoked or bound to an annotated `Callable` (so `Globals`-annotated closures are rejected at thread, channel, `std.parallel`, and `pipe` boundaries).
- **`@strictness` diagnostics:**
  - Unannotated unboxed closure literals are exempt from `[missingEffects]` and `[broadEffects]` in `moderate` and `laborious`.
  - Explicitly annotated unboxed closure literals participate in `[broadEffects]` and `[redundantEffects]` normally.
  - Generic functions invoking at least one unannotated (effect-agnostic) `Callable` bound suppress `[broadEffects]` during declaration-time strictness checking.

---

## 5. Erased-Context Lowering, Coercion & Statement-Level `where`

- **Erased-expected contexts (zero double allocation):** When a closure literal appears where an erased function type is expected (e.g., `let f: (Int) -> Int := ...`, `Array<(Int) -> Int>`, `nums.withSlice(0, 3, fn [t] (w) = ...)`), it lowers directly via the existing erased closure path:
  - **Copyable function value:** `@effects(...) (P...) -> R` (non-capturing, or `@effects(Pure)` capturing copyable `Escapable & NoDeinit` values / `multiple const ptr`).
  - **Owned closure:** `single const ptr (P...) -> R` (non-`Pure` capturing, or `@effects(Pure)` with `[take p]` on `single ptr`).
  - **Local non-escaping closure:** `view (P...) -> R` (capturing `!Escapable` copyable `NoDeinit` values or read-only `link T`).
  - Erased closures retain their v1 limits (no `Globals*`, `NoDeinit` captures only, no mixing local/`link` captures with `[take p]`).
- **Zero-cost variable coercion:** Named function items (`__LilaFnItem_*`) and 0-capture unboxed closure variables implicitly coerce to compatible erased `(P...) -> R` types (subject to effect subtyping) with zero allocation.
- **No silent heap boxing:** Passing a previously bound capturing unboxed closure variable (`let f := fn [x] (y) = x + y`) where an erased `(P...) -> R` or `single const ptr (P...) -> R` is expected is a compile-time error. Annotate the binding with the erased type or accept a generic `Callable` parameter.
- **Unannotated array literals & `var` bindings:**
  - `[f1, f2]` with distinct function items or compatible non-capturing closures unifies to the common erased `(P...) -> R` element type.
  - `var g := fn (x: Int) -> Int = x + 1` receives its unique unboxed type `__LilaClosure_N`; reassigning `g` to a different closure requires an explicit erased type annotation (`var g: (Int) -> Int := ...`).
- **Statement-level `where`:** Attaches local helper/closure `fn` declarations to a single statement. Statement-level `where` closures attached to erased-expected calls stay erased and reject `@effects(Globals*)`. Non-capturing nested `fn` declarations inside function bodies should live in function-level `where` clauses (warned as `[nestedNonCapturingFunction]` under `moderate` and `laborious`).

---

## 6. Reflection (`reflect.*`) & Transferability

- `reflect.kind(T)` returns `"closure"` for `__LilaClosure_N` and `"functionItem"` for `__LilaFnItem_*` (`"function"` remains strictly for erased `(P...) -> R`).
- `reflect.isUnboxedCallable(T) -> Bool` returns `true` for `__LilaClosure_N` and `__LilaFnItem_*`, and `false` for erased `(P...) -> R` and all other types (`reflect.isFunction(T)` remains `true` strictly for erased `(P...) -> R`; `reflect.isStruct(T)` returns `false` for unboxed callables).
- `reflect.fields(T)` returns `Array<ReflectFieldInfo>` of captured fields (empty `[]` for function items and 0-capture closures).
- `reflect.sideEffects(T)`, `reflect.hasSideEffect(T, eff)`, and `reflect.isPure(T)` accept a `ReflectType` of an unboxed closure or function item, reporting `__call` or the function's concrete `LilaEffectSet`. For instantiated `@effects(<Base>, Adapts)` function items (`min<Int>`), the reported set is the specialized summary and `Frozen` is derived from those specialized effects (`min<Int>` Frozen; `min<LoggingId>` with `IO.Console` not Frozen). `reflect.annotations` still reports `"effects"` only (arguments/Adapts are not exposed as a separate annotation).
- `reflect.deinitSideEffects(T)` returns `[Pure]` (shallow; transitive field `deinit` effects are checked by recursing over `reflect.fields(T)`).
- `reflect.isEscapable(T)`, `reflect.isLocal(T)`, `reflect.isCopyable(T)`, `reflect.isNoDeinit(T)`, `reflect.hasDeinit(T)`, and `reflect.isFrozen(T)` report exact structurally derived capabilities.
- `std/internal/transfer.lila` and `std/parallel/parallel.lila` unconditionally reject `reflect.isFunction(t)` and structurally validate `reflect.isUnboxedCallable(t)` (rejecting `GlobalsRead`/`GlobalsWrite` in `transfer.lila`, rejecting any ambient effect in `std.parallel`, and recursively validating all captured fields).

