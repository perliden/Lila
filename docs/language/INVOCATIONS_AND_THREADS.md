# Invocations & Threads (`invocation`, `std.threads`)

This document specifies deferred call invocations (`invocation`, `Invocation<R>`, `execute`), `take comptime` specialization, and structured thread launching/joining (`std.threads.launch`, `LiThreadHandle<R>`, `std.threads.join`). For message passing, see [CHANNELS.md](CHANNELS.md); for shared monitors, see [SYNCHRONIZED_OBJECTS.md](SYNCHRONIZED_OBJECTS.md).

---

## 1. Deferred Invocations (`invocation`, `Invocation<R>`, `execute`)

`invocation f(args...)` captures a direct call to a named function and its evaluated arguments into a unique, single-use `single const ptr Invocation<R>` value.

### Evaluation & Semantics

- Arguments evaluate **eagerly left-to-right** when the `invocation` expression runs (before execution begins). Labeled arguments and omitted default parameter expressions are supported on `invocation f(...)`; explicit arguments evaluate left-to-right first, followed by omitted defaults left-to-right in declaration order. For `Optional<single (const | mut) ptr T>`, destructive `take opt` writes `None` back immediately during argument evaluation.
- Calling a closure, function-valued variable, `comptime fn`, or a nested local function captured by another nested function is rejected.
- Passing `isolated` fields/state or standalone `link T` is rejected (bare transferable `isolated object` values move via `take`).
- **Local captures (`view`, `mut`, local composites):** `invocation` permits `view`, `mut`, and local composite arguments, tainting the invocation with local provenance and lexical borrow locks so it cannot escape local scope or cross threads.
  - Note on reflection: `reflect.isLocal(ps[0].type())` returns `true` for a captured local argument in `reflect.args(inv)`, whereas `reflect.isLocal(reflect.typeOf(single const ptr Invocation<R>))` returns `false` because the handle type itself erases captured argument types. `std.threads.launch` enforces transferability by inspecting `reflect.args(inv)` / `reflect.params(inv)`.
  - Moving an invocation handle via `take` transfers its captured borrow locks while preserving each capture's original shared/exclusive mode. Passing multiple invocation values as sibling arguments therefore permits shared-read captures and field-disjoint mutable captures, but still rejects overlapping mutable accesses.
- **Deterministic drop:** Dropping an unexecuted `Invocation<R>` runs `deinit` on captured owned arguments in reverse order.
- **`execute(take inv) -> R`:** Consumes the `single const ptr Invocation<R>`, runs the bound call on the current thread, requires the caller's permitted effects to cover the invocation's effects, and returns `R`.

### Adaptive Generic Targets & Stamped Effects

- Constructing `invocation f<T>(...)` for a generic `@effects(<Base>, Adapts)` target stamps the concrete specialization's computed effect set and `isPure` immediately at construction time (not the declaration's base/ceiling). This governs `Invocation<R>` subtyping, pure-deinit checks, unexecuted drop effects, and `std.threads.launch`.
- Omitted default parameter expressions are evaluated and checked against the enclosing caller at `invocation` construction time; they never widen the stamped target specialization effects.
- `reflect.sideEffects(inv)`, `reflect.hasSideEffect(inv, eff)`, and `reflect.isPure(inv)` report the stamped effects; `std.threads.launch` validates them against the caller's allowed effects (plus its `@banEffects(Globals)` parameter type).
- An instantiated Adapts function item (e.g., `min<Int>` via a function item value/alias) similarly carries specialized effects, and its `Frozen` capability is derived from them (`min<Int>` Frozen; `min<LoggingId>` specialized to `IO.Console` is not Frozen).

### Effect Annotations & Subtyping

- Attach effect annotations directly to `Invocation<R>`:
  - `single const ptr @effects(Pure) Invocation<Int>`
  - `single const ptr @effects(IO.Console) Invocation<Void>`
  - `single const ptr @banEffects(Globals) Invocation<Int>`
- Unannotated `Invocation<R>` defaults to `@banEffects(Globals)` (`Outside, Concurrency, Blocking`).
- Subtyping permits passing a narrower-effect invocation where a wider-effect invocation is expected (`actualEffects ⊆ expectedEffects`).
- `multiple const ptr Invocation<R>`, `==`/`!=`, and `print`/`println` are rejected.

---

## 2. `take comptime` Parameters

A runtime or generic function may declare:

```lila
fn run<R>(take comptime job: single const ptr Invocation<R>) -> R
```

Each call site passing a statically unique invocation specializes the function at compile time, allowing `comptime { ... }` blocks and `comptime <expr>` inside the body to inspect the invocation's arguments, return type, and effects via `reflect.*`. A wrapper forwarding an invocation to `std.threads.launch` must also mark its parameter `take comptime`.

---

## 3. Threads (`std.threads`)

`std.threads` provides task-backed concurrency with compile-time effect and transferability checks:

### Signatures

```lila
@effects(Threads)
public fn launch<R>(
    take comptime function: single const ptr @banEffects(Globals) Invocation<R>
) -> single const ptr LiThreadHandle<R>

@effects(Threads, Blocking)
public fn join<R>(take handle: single const ptr LiThreadHandle<R>) -> R
```

### Static Guarantees on `launch`

1. **`Globals` ban:** The `@banEffects(Globals)` parameter type rejects any invocation permitting `Globals`, `Globals.Read`, or `Globals.Write` (`Outside`, `Concurrency`, and `Blocking` remain allowed).
2. **Caller effect coverage:** Using `reflect.callerPermitsSideEffect`, `launch` verifies the caller permits `Threads` **and** every side effect required by the invocation.
3. **Compile-time transferability (`std.internal.checkTypeTransferable`):** Recursively inspects every argument type and the return type:
   - **Accepted:** `Frozen` values, bare transferable `isolated object`s (and composites/unions holding them), `single (const | mut) ptr` (including to a sealed `isolated object` whose internal `link` graph is confined and whose external fields are transferable), `multiple const ptr` of `Frozen`, `sync (const | mut) ptr`, functions forbidding `Globals`, and `Array`/`FixedArray`/`struct`/`object`/`union`/`newtype`/tuples whose elements/fields are transferable.
   - **Rejected:** `!Escapable` (`view`, `mut`, local composites), `Invocation<R>`, `LiThreadHandle<R>`, standalone `link T` (`ReflectPointerAccess.Isolated`), capturing closure pointers, functions permitting `Globals`, and types whose `deinit` (via `reflect.deinitSideEffects`) uses `Globals`.
   - Dropping an unexecuted `Invocation<R>` runs `deinit` on captured bare `!Copyable` arguments in reverse declaration order and enforces their `effectiveDeinitEffects`.

### Joining, Detachment & Errors

- `std.threads.join(take handle)` blocks until the thread finishes (`Threads, Blocking`) and returns `R`.
- Dropping an unjoined `LiThreadHandle<R>` detaches the thread cleanly; any owned result produced by a detached thread is dropped automatically on completion.
- An unhandled runtime error in a worker thread fails the program with a `threadError` identifying the worker (`LiThread-N`).
- `LiThreadHandle<R>` is `!Copyable` and `!NoDeinit`, and rejects `==`/`!=` and `print`/`println`.
