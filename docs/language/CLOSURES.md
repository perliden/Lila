# First-Class Functions, Unboxed Closures & Callable Tiers

This document specifies LILA's three-tier unboxed callable hierarchy (`Callable`, `CallableMut`, `CallableOnce`), zero-allocation unboxed struct closures (`__LilaClosure_N`), named function items (`__LilaFnItem_*`), unboxed deferred invocations (`__LilaInvocation_N`), plain non-capturing function pointers (`(P...) -> R`), explicitly boxed/local erased closures (`single const ptr (P...) -> R` / `view (P...) -> R`), capture syntax, effect inference, reflection contract, and concurrency rules. For the built-in `Callable*` typespec grammar and generic bounds, see [TYPESPECS_AND_GENERICS.md](TYPESPECS_AND_GENERICS.md). For deferred invocations and threads, see [INVOCATIONS_AND_THREADS.md](INVOCATIONS_AND_THREADS.md). For a concise overview, see [LANGUAGE_REFERENCE.md](../LANGUAGE_REFERENCE.md#first-class-function-types--closures).

---

## 1. Callable Categories

LILA separates **zero-allocation unboxed callables** (the default for closures, named function items, and `invocation` expressions) from **plain raw function pointers** and **explicitly erased closures**:

| Callable Kind | Concrete Type | Capabilities | Call Lowering |
| :--- | :--- | :--- | :--- |
| **Named `fn` / `where` helper** | Unique zero-sized function item (`__LilaFnItem_<name>`) | `Escapable & Copyable & NoDeinit` (`Frozen` iff non-ambient) | Direct static call |
| **Unboxed closure literal** | Unique anonymous `__LilaClosure_N` struct | Derived structurally from captures; `.mut`/`.once` are unconditionally `!Copyable` & `!Frozen` | Direct static call to compiler-internal `__call` |
| **Unboxed deferred invocation** | Unique anonymous `__LilaInvocation_N` struct (`CallableOnce() -> R`) | Derived structurally from captured target/args; unconditionally `!Copyable` & `!Frozen` | Direct static call to compiler-internal `take fn __call()` |
| **Plain function pointer** | `[@effects(...) \| @banEffects(...)] (P...) -> R` | Strictly non-capturing 1-word pointer; `Escapable & Copyable & NoDeinit` (`Frozen` iff non-ambient) | Indirect call (`R (*)(P...)` in C) |
| **Boxed erased closure** | `single const ptr [@effects(...)] (P...) -> R` | `!Copyable`, **`!NoDeinit`**, **`!Frozen`** (non-atomic reverse-order unique release) | Indirect call (`LilaClosureEnv` fat pointer) |
| **Local erased closure** | `view [@effects(...)] (P...) -> R` | `!Escapable`, `!Frozen`, copyable borrow of `Copyable & NoDeinit` captures | Indirect call (stack env, no heap alloc) |

---

## 2. Three-Tier Unboxed Callable Hierarchy

LILA provides three sealed, compiler-derived callable typespecs that form a strict subtype chain:

```text
Callable(P...) -> R   <:   CallableMut(P...) -> R   <:   CallableOnce(P...) -> R
```

| Typespec | Synthesized `__call` | Invocation Rules | Capabilities |
| :--- | :--- | :--- | :--- |
| `Callable(P...) -> R` | `fn __call(P...) -> R` | Callable repeatedly through `let` or `view F` | Structural (`Frozen` iff all fields `Frozen` & non-ambient) |
| `CallableMut(P...) -> R` | `mutating fn __call(P...) -> R` | Requires `var f` or `mut f` (`let` rejected) | Unconditionally `!Copyable` and `!Frozen` |
| `CallableOnce(P...) -> R` | `take fn __call(P...) -> R` | Consuming call `(take f)(...)` or fresh rvalue `(fn [...] ...)()` | Unconditionally `!Copyable` and `!Frozen` |

- `Callable(P...) -> R` satisfies `CallableMut(P...) -> R` and `CallableOnce(P...) -> R`.
- `CallableMut(P...) -> R` satisfies `CallableOnce(P...) -> R` (but not `Callable`).
- `CallableOnce(P...) -> R` does not satisfy `CallableMut` or `Callable`.
- **`Callable*(view P)` compatibility:** A concrete by-value or auto-borrowed parameter `P` (no `take`, no `mut`) satisfies a required `view P` slot when `P: Escapable` and `P` is not sync-bearing (`!containsSync(P)`). Passing a by-value `AppContext` parameter (or any containsSync struct/union/container) to a required `view AppContext` slot is rejected because `view` targets containing sync handles are unborrowable.
- **Explicit closure `take` inference:** When a closure literal has an omitted parameter type and is passed to `(take P...) -> R` / `Callable*(take P...) -> R` where `P` resolves non-copyable, the closure header must write `take` (`fn (take x) = ...`). Omitting `take` is accepted when the slot resolves Copyable; explicit `take` on a Copyable-resolved slot normalizes away. Non-`take` parameters always auto-borrow read-only and leave caller bindings `Live`.

```lila
// Calling each tier:
fn runMut<local? F: @effects(Contained) CallableMut() -> Int>(take f: F) -> Int {
    var fm := take f
    return fm() + fm()
}

fn runOnce<local? F: @effects(Contained) CallableOnce() -> Int>(take f: F) -> Int {
    return (take f)()
}

fn main() {
    let counter := fn [var count := 0] () -> Int {
        count := count + 1
        return count
    }
    // `counter` is CallableMut; pass ownership into runMut:
    println(runMut(take counter)) // 3 (1 + 2)
}
```

---

## 3. Unboxed Struct Closures & Extended Capture Rules

When an anonymous closure (`fn [captures...] (params...) -> R = expr` / `{ ... }`) or standalone named local closure appears in an unannotated `let`/`var` binding or in a context expecting a generic `F: Callable*(...)`, the compiler synthesizes a unique anonymous struct type prior to monomorphization and `LilaIR`:

- Omit `[...]` when non-capturing (empty `[]` is a syntax error); a 0-capture closure synthesizes a 0-field zero-sized struct.
- Every captured enclosing local, parameter, or `self` must be listed explicitly in `[...]`:

| Capture Syntax | Storage & Mutability | Required Source Capability |
| :--- | :--- | :--- |
| `[x]`, `[cfg.scale]`, `[alias := expr]` | Immutable `private let` copy | `Copyable` — includes `sync (const \| mut) ptr` and Copyable containsSync structs/unions in unboxed closures; Copyable composites copy by value (field copies, handle refcounts incremented) |
| `[var x]`, `[var alias := expr]` | Mutable `private var` copy (local state inside closure) | `Copyable`, but combining `[var]`/`[mut]` captures with any sync-bearing capture is rejected (no uncallable/mutating-sync tier) |
| `[mut path]` | Mutable local borrow (`mut T`) — yields `!Escapable` closure | Addressable mutable place; exclusive lexical lock; rejected if the path/result `containsSync` (unborrowable) |
| `[take x]` | Owned move (mutable if `x` is a mutable value / `single mut ptr`) | `!Copyable & Escapable` (including `!Copyable` containsSync structs/unions; or destructive `Optional<T>` place) |

### Automatic `__call` Receiver Selection

The compiler infers the weakest valid `__call` receiver from the closure body:

1. If the body `take`s any captured field or consumes a captured value via a `take fn` / consuming method → **`take fn __call`** (`CallableOnce`).
2. Else if the body mutates any `[var ...]` field, mutates through a `[mut ...]` capture, or mutates through a captured `[take b]` where `b` is a `single mut ptr` → **`mutating fn __call`** (`CallableMut`).
3. Otherwise → **`fn __call`** (`Callable`).

```lila
struct Accum { total: Int }

fn main() {
    var box: single mut ptr Accum := Accum(total: 10)
    var bump := fn [take box] (delta: Int) -> Int {
        box.total := box.total + delta
        return box.total
    }
    println(bump(5))  // 15 (CallableMut inferred from mutation through owned single mut ptr)
    println(bump(20)) // 35
}
```

### Sync-Bearing Captures, Tiers & Boundaries

- **Copyable containsSync captures:** Capturing `[ctx]` where `ctx: AppContext` is a Copyable containsSync struct/union produces a Copyable containsSync closure. Its non-mutating `fn __call` receiver copies captured fields by value (each sync handle refcount-incremented), and monitor calls inside the body (e.g. `ctx.metrics.increment()`) record `Sync.Write` in `__call`'s effects. Calling the closure multiple times works because each invocation copies the captured handle. `Frozen` is false whenever any capture is sync-bearing.
- **`!Copyable` containsSync captures:** Capturing `[take mixed]` where `MixedCtx` is `!Copyable` containsSync produces a `!Copyable` containsSync closure. Because a non-consuming `Callable` receiver cannot be called (neither copied nor borrowed), such closures are forced consuming (`CallableOnce`), invoked as `(take f)(...)` or as a fresh rvalue; no uncallable non-consuming sync-capturing tier is produced. `[var ...]` / `[mut path]` combined with sync captures are rejected.
- **Unborrowability of sync-capturing callables:** Any closure whose captured fields are containsSync (including `view F` / `mut F` of it) is unborrowable and cannot be boxed, stored behind `single const ptr` / `multiple const ptr`, or passed where `Callable*(view P)` borrows it. It cannot be used in Pure-Read Conditions when a containsSync argument/capture is required, and is rejected by `std.parallel` (including Layer 2 `Frozen` bounds, `offload`, `pipe`).
- **Pure-Read capture rules:** Unboxed closure captures of permitted non-sync projections (`[ctx.env]`, `[ctx.metrics.limit]`) produce non-sync closures and are permitted inside Pure-Read Conditions. Direct containsSync captures (`[ctx]`, `[ctx.metrics]`) are rejected.
- **Erased & boxed captures:** Erased closures (`single const ptr (P...) -> R` and `view (P...) -> R`) reject captures of stored containsSync values. Boxed `single const ptr Invocation<R>` rejects a containsSync captured target/arguments; unboxed `__LilaInvocation_N` structs allow them and consume/drop captures in order. Function parameter/return signatures, `Invocation<R>` / `LiThreadHandle<R>` result payloads, `Pending<R>`, and channel-handle type arguments are not stored sync state and do not trigger capture rejection.
- **Invocations:** Unboxed invocation structs (`__LilaInvocation_N`) may capture containsSync values subject to the same copy/`take` rules (Copyable by value copy, `!Copyable` via `take`); dropping an unexecuted invocation drops captures in reverse order and enforces `effectiveDeinitEffects`.

---

## 4. Plain Function Pointers vs. Explicit Type Erasure

### Plain Function Pointers (`(P...) -> R`)

Plain `(P...) -> R` is strictly a **1-word non-capturing function pointer**:

- Accepts named function items (`__LilaFnItem_*`), 0-capture unboxed closure variables, and non-capturing closure literals.
- **Rejects capturing closures** with a diagnostic pointing to generic `Callable`/`CallableMut`/`CallableOnce` bounds or explicit `single const ptr (...) -> R` / `view (...) -> R`.
- Satisfies `Escapable & Copyable & NoDeinit`. Satisfies `Frozen` iff its effect set is non-ambient (`Pure` or `Contained`).
- Lowers to a bare C function pointer `R (*)(P...)` via `LilaFnPtr_<key>` and `lila_raw_thunk_<fid>`, and to `VMValue.function(funcID:)` in LilaVM.

```lila
@effects(Pure) fn add(a: Int, b: Int) -> Int = a + b
@effects(Pure) fn mul(a: Int, b: Int) -> Int = a * b

// Plain non-capturing function pointers are Frozen and Copyable:
let ops: Array<@effects(Pure) (Int, Int) -> Int> := [add, mul]
let shared: multiple const ptr @effects(Pure) (Int, Int) -> Int := add
```

### Boxed & Local Erased Closures (`single const ptr (...) -> R`, `view (...) -> R`)

Explicitly type-erased closures use a 2-word `LilaClosureEnv` fat pointer (`IRType.erasedClosure(sig)`):

- **`single const ptr [@effects(...)] (P...) -> R`:** Heap-allocated unique owner (`!Copyable`, **`!NoDeinit`**, **`!Frozen`**). Supports generalized `[take x]` captures (including `deinit` types) as long as every captured field's `effectiveDeinitEffects` fits within the erased closure's `E_allowed` effect ceiling. Released non-atomically in reverse capture order via `lila_closure_release_unique`.
- **`view [@effects(...)] (P...) -> R`:** Non-escaping local borrow (`!Escapable`, `!Frozen`) for copyable `NoDeinit` captures (and read-only `link T`). Rejects `[take ...]` captures (use `single const ptr (...) -> R` or an unboxed closure).
- **Explicit boxing:** Read-only capturing `Callable` variables can be boxed explicitly into `single const ptr (...) -> R` or `view (...) -> R` via explicit type annotation or `take job` boxing; plain `(P...) -> R` never silently boxes.

---

## 5. Minimal Effect Inference, Default `Globals` Ban & `@strictness`

- **Unannotated unboxed closure literals:** Forbid `Globals`, `Globals.Read`, and `Globals.Write` by default. Within that ceiling, infer the minimal concrete `LilaEffectSet` (`Pure`, `Contained`, or minimal ambient union).
- **Explicitly annotated closures (including erased):** An explicit `@effects(...)` annotation is an exact allowlist checked against the body and may explicitly opt into `Globals`, `Globals.Read`, or `Globals.Write` (e.g., `@effects(Globals.Read) fn (x: Int) -> Int = x + counter`).
- **Closures inside `@effects(<Base>, Adapts)`:** Closure literal bodies inherit the enclosing Adapts deferral context; invoking the closure contributes its effects to the enclosing specialization summary.
- **`@strictness`:** Unannotated unboxed closure literals are exempt from `[missingEffects]` and `[broadEffects]`. Explicitly annotated closures participate normally. Generic functions invoking at least one unannotated `Callable*` bound suppress `[broadEffects]`.

---

## 6. Reflection (`reflect.*`) & Transferability

- `reflect.kind(T)` returns `"closure"` for `__LilaClosure_N` / `__LilaInvocation_N`, `"functionItem"` for `__LilaFnItem_*`, and `"function"` for plain `(P...) -> R`.
- `reflect.isUnboxedCallable(T) -> Bool` returns `true` for unboxed closures, invocations, and function items.
- `reflect.fields(T)` returns captured fields in declaration order (empty for function items and 0-capture closures).
- `reflect.sideEffects(T)`, `reflect.hasSideEffect(T, eff)`, and `reflect.isPure(T)` report the callable's concrete `LilaEffectSet` (including specialized `Adapts` summaries).
- `reflect.deinitSideEffects(T)` returns `[Pure]` (shallow; transitive field `deinit` effects are checked by recursing over `reflect.fields(T)`).
- `std/internal/transfer.lila` and `std/parallel/parallel.lila` accept plain non-capturing non-ambient `(P...) -> R`, reject boxed/local erased closures (`single const ptr (...) -> R`, `view (...) -> R`), and structurally validate unboxed callables via `reflect.fields(F)`.
