# Invocations & Threads (`invocation`, `std.threads`)

This document specifies deferred call invocations (`invocation`, `Invocation<R>`, `std.prelude.execute`), deprecated `take comptime` specialization, and structured thread launching/joining (`std.threads.launch`, `LiThreadHandle<R>`, `std.threads.join`). For unboxed closures and the `Callable*` hierarchy, see [CLOSURES.md](CLOSURES.md); for message passing, see [CHANNELS.md](CHANNELS.md); for shared monitors, see [SYNCHRONIZED_OBJECTS.md](SYNCHRONIZED_OBJECTS.md).

---

## 1. Deferred Invocations (`invocation`, `execute`, `Invocation<R>`)

By default, `invocation target(args...)` desugars into a zero-allocation **unboxed** anonymous struct (`__LilaInvocation_N`) implementing `CallableOnce() -> R`:

- **Named functions & instantiated `Adapts` generics:** `invocation compute(a, b)` or `invocation min<LoggingId>(x, y)`.
- **Callable values & closures:** `invocation cb(a)` (`Callable`), `invocation (take mutCb)(a)` (`CallableMut`), and `invocation (take onceCb)(a)` (`CallableOnce`).

```lila
@effects(Pure) fn add(a: Int, b: Int) -> Int = a + b

fn main() {
    let job := invocation add(20, 22)
    println(execute(take job)) // 42

    let mutCb := fn [var acc := 10] (x: Int) -> Int {
        acc := acc + x
        return acc
    }
    let job2 := invocation (take mutCb)(5)
    println(execute(take job2)) // 15
}
```

- **Generic instance methods:** `invocation receiver.method<TypeArgs>(args...)` captures the receiver and arguments eagerly and stamps the specialization's concrete effects (including `Adapts` summaries); read-only receivers capture by value/borrow, mutating receivers capture an exclusive borrow, and consuming receivers transfer ownership. See [GENERIC_METHODS.md](GENERIC_METHODS.md#invocation-targets).

### Evaluation & Semantics

- Arguments evaluate **eagerly left-to-right** when the `invocation` expression runs. Labeled arguments and omitted default parameter expressions are supported on named-function `invocation f(...)`; explicit arguments evaluate left-to-right first, followed by omitted defaults left-to-right in declaration order. For `Optional<single (const | mut) ptr T>`, destructive `take opt` writes `None` back immediately during argument evaluation.
- Calling a `comptime fn` or a nested local function captured by another nested function is rejected.
- Passing `isolated` fields/state or standalone `link T` is rejected (bare transferable `isolated object` values move via `take`).
- **Local captures (`view`, `mut`, local composites):** `invocation` permits `view`, `mut`, and local composite arguments, synthesizing a local struct (`!Escapable`, `!Frozen`) that inherits lexical borrow locks so it cannot escape local scope or cross threads.
- **Deterministic drop:** Dropping an unexecuted invocation runs `deinit` on captured owned arguments in reverse declaration order. ContainsSync captures follow normal copy/`take` rules (Copyable containsSync structs/unions copy by value with handle refcounts; `!Copyable` containsSync values require `take`), and their `effectiveDeinitEffects` (including `Sync` deinit drops) check against the enclosing bound at drop sites.
- **`std.prelude.execute`:** Declared directly in `std.prelude` as:
  ```lila
  @effects(Contained, Adapts)
  public fn execute<R, local? F: CallableOnce() -> R>(take job: F) -> R {
      return (take job)()
  }
  ```
  Works in `@effects(Pure)` callers when the job is pure or caller-local `Contained`.

### Erased `single const ptr Invocation<R>` (5 Expected-Type Contexts)

When an `invocation` expression appears directly in one of the five expected-type contexts expecting `single const ptr [@effects(...)] Invocation<R>`, the compiler lowers it directly to a heap-allocated erased invocation handle (no double allocation):

1. `let` / `var` binding with explicit `single const ptr Invocation<R>` type annotation.
2. Assignment to a variable/field of type `single const ptr Invocation<R>`.
3. `return` statement in a function returning `single const ptr Invocation<R>`.
4. Function/method/constructor argument with parameter type `single const ptr Invocation<R>`.
5. Explicit boxing via `take job` from an already-bound unboxed `CallableOnce` invocation variable into an expected `single const ptr Invocation<R>` slot.

- **Deinit ceiling:** Every captured owned argument's `effectiveDeinitEffects` must fit within the erased `Invocation<R>`'s `E_allowed` effect set.
- **Boxed captures vs. result payloads:** Boxed `single const ptr Invocation<R>` rejects containsSync captured targets/arguments (stored capture state), while `Invocation<R>` / `LiThreadHandle<R>` result payloads (`R` itself) are not stored sync state and remain exempt: a thread or erased invocation returning `AppContext` works when the other transferability/deinit checks pass. Unboxed `__LilaInvocation_N` structs may capture containsSync values and consume/drop captures in order.
- `single const ptr [@effects(...)] Invocation<R>` conforms to `CallableOnce() -> R` (`!Copyable`, `!Frozen`, `!NoDeinit`).
- Unannotated `Invocation<R>` defaults to `@banEffects(Globals)` (`Outside, Concurrency, Blocking`).
- `multiple const ptr Invocation<R>`, `==`/`!=`, and `print`/`println` are rejected.

### Adaptive Generic Targets & Stamped Effects

- Constructing `invocation f<T>(...)` for a generic `@effects(<Base>, Adapts)` target stamps the concrete specialization's computed effect set and `isPure` immediately at construction time.
- Omitted default parameter expressions are evaluated and checked against the enclosing caller at `invocation` construction time; they never widen the stamped target specialization effects.

---

## 2. `take comptime` Parameters (Deprecated)

`take comptime` remains accepted by the parser and compiler for backward compatibility, **but is deprecated** and no longer used by `std.threads` or `std.parallel`. Prefer generic `F: CallableOnce() -> R` (or `CallableMut` / `Callable`) bounds, which preserve full static type/effect/transferability information via `reflect.*` without requiring `take comptime`:

```lila
// Deprecated:
fn runLegacy<R>(take comptime job: single const ptr Invocation<R>) -> R

// Preferred (v2):
@effects(Contained, Adapts)
fn run<R, local? F: CallableOnce() -> R>(take job: F) -> R = (take job)()
```

---

## 3. Threads (`std.threads`)

`std.threads` provides task-backed concurrency using unboxed `CallableOnce() -> R` bounds with compile-time effect and transferability checks:

### Signatures

```lila
@effects(Threads)
public fn launch<R, F: @banEffects(Globals) CallableOnce() -> R>(
    take job: F
) -> single const ptr LiThreadHandle<R>

@effects(Threads, Blocking)
public fn join<R>(take handle: single const ptr LiThreadHandle<R>) -> R
```

### Static Guarantees on `launch`

1. **`Globals` ban:** The `@banEffects(Globals)` bound rejects any job permitting `Globals`, `Globals.Read`, or `Globals.Write` (`Outside`, `Concurrency`, and `Blocking` remain allowed).
2. **Caller effect coverage:** Using `reflect.callerPermitsSideEffect`, `launch` verifies the caller permits `Threads` **and** every side effect required by `F`.
3. **Compile-time transferability (`std.internal.checkTypeTransferable`):** Structurally inspects `F` (via `reflect.fields(F)`) and `R`:
   - **Accepted:** `Frozen` values, bare transferable `isolated object`s (and composites/unions holding them), `single (const | mut) ptr` (including to a sealed `isolated object`), `multiple const ptr` of `Frozen`, `sync (const | mut) ptr`, **`Escapable` containsSync `struct`/`local struct`/`union` values** (the check recursively inspects `reflect.fields`/`reflect.variants` and allows `ReflectPointerAccess.Sync`), plain non-capturing function pointers forbidding `Globals`, unboxed callables (`Callable`/`CallableMut`/`CallableOnce`, including `invocation` structs) whose captured fields are transferable, and containers/composites/tuples of transferable elements. Result payloads `Invocation<R>` / `LiThreadHandle<R>` and channel-handle type arguments are not treated as stored sync state.
   - **Rejected:** `!Escapable` (`view`, `mut`, local composites), `Invocation<R>` handles, `LiThreadHandle<R>`, standalone `link T`, boxed/local erased closures (`single const ptr (...) -> R`, `view (...) -> R`) and boxed invocation captures storing containsSync values, functions permitting `Globals`, and types whose `deinit`/`effectiveDeinitEffects` uses `Globals` (including containsSync structs/unions with such deinit).
   - Dropping an unexecuted job runs `deinit` on captured `!Copyable` fields in reverse declaration order and enforces their `effectiveDeinitEffects` (including `Sync` deinit effects against the caller's bound / ceiling).

### Joining, Detachment & Errors

- `std.threads.join(take handle)` blocks until the thread finishes (`Threads, Blocking`) and returns `R`.
- Dropping an unjoined `LiThreadHandle<R>` detaches the thread cleanly; any owned result produced by a detached thread is dropped automatically on completion.
- An unhandled runtime error in a worker thread fails the program with a `threadError` identifying the worker (`LiThread-N`).
- `LiThreadHandle<R>` is `!Copyable` and `!NoDeinit`, and rejects `==`/`!=` and `print`/`println`.
