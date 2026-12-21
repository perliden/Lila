# Invocations and Thread Launching (`invocation`, `std.threads.launch`)

**Phase 1 Concurrency Specification — Decided & Implemented (updated to current LILA syntax)**

*(Originally titled **LILA: Invocations and `LiThread.launch`**; updated with all confirmed design decisions from the specification review and aligned with current LILA syntax: `fn`, keyword Boolean operators `not`/`and`/`or`, and `std.threads.launch` / `std.threads.join`.)*

---

## 1. Overview

### 1.1 The problem

`std.threads.launch` (originally prototyped as `LiThread.launch`) starts a new thread that runs some function. Before it does, the compiler has to be sure that nothing unsafe is handed to that thread. A typical danger is a mutable pointer that the original thread could keep using at the same time as the new one. To check this, `launch` needs to see which function will run and which arguments it will receive, before anything actually runs.

An ordinary function call does not allow that. In `launch(processData(data))`, `processData` would run immediately, and `launch` would only receive its result. So the language needs a way to prepare a call without performing it, and to pass that prepared call around as a value. That is what an invocation is.

### 1.2 What an invocation is

An invocation is a stored call. It remembers which function to run and which argument values to run it with. The arguments are worked out at the moment the invocation is created, but the function itself does not run until somebody executes the invocation. You can think of it as a sealed work order: it names the job and carries everything the job needs, and nothing happens until the order is handed to someone who carries it out.

```lila
let job := invocation processData(takes data)
```

Here `invocation` is a keyword, `processData(takes data)` is the call being prepared, and `job` holds the result. Its type is `single ptr Invocation<R>`, where `R` is the type that `processData` returns.

### 1.3 Three separate steps

The design keeps three things apart, and this separation is what makes the compile-time checking possible:

1. **Prepare.** The `invocation` expression packs a function and its evaluated arguments together. Nothing runs.
2. **Transfer.** `takes` moves single-owner resources into the invocation. The caller loses access to them.
3. **Execute.** `execute` runs the invocation on the current thread. `std.threads.launch` runs it on a new thread instead. Either way, the choice of where the work runs is separate from preparing it.

Because preparing and executing are separate, `launch` gets a moment in between where it can inspect the prepared call and refuse it if it is unsafe.

### 1.4 What this is not

There are no implicit captures inside an `invocation`. Everything an invocation uses is named explicitly as an argument at the place where it is created. If a function needs some data, that data is an explicit argument.

*(Note: While v1 closures with explicit capture lists `[...]` were later added in [CLOSURES.md](CLOSURES.md), invocations and closures remain separate constructs: `invocation` binds a named function call and eagerly evaluated arguments for single-use deferred execution or thread launching, whereas closures are function values that cannot be used directly with `invocation` or `std.threads.launch`.)*

Single-expression functions (`= expr`) and first-class function references already exist in the Language Reference (sections 5 and 7), so they are not repeated here. `lazy`, a related but separate idea, is out of scope for this spec.

---

## 2. What the reference already provides

This design reuses several existing language features instead of inventing new ones. The table lists each feature and what it is used for here.

| Existing feature | How this spec uses it |
|---|---|
| Function values are copyable function pointers with no heap allocation (reference section 7) | An invocation is a different thing: a stored call together with its evaluated arguments. Plain function references stay as they are. |
| Function types carry `@sideEffects(...)` or `@pure`, and default to `@sideEffects(none)` (reference sections 7 and 9) | `Invocation<R>` carries the same kind of annotation (attached directly to `Invocation<R>`), so side effects can still be checked even though the invocation hides which function it holds. |
| Functions cannot be overloaded (reference section 5) | The call after `invocation` names one specific function, so there is never any doubt about which one is meant. |
| Unhandled runtime errors (traps/panics) halt the program rather than unwinding an exception hierarchy (reference section 1) | `execute` and `std.threads.join` return the function's result `R` directly, rather than wrapping runtime traps/panics in a `Result<R, E>` (recoverable domain errors use `Result<T, E>` and `try` explicitly at the application level). |
| `comptime` blocks run in a compiler pass (Pass 5) that comes after generic specialization, and `reflect.*` already offers read-only inspection (reference section 10) | `std.threads.launch` does its safety checks in a `comptime` block, using an extended `reflect` API (`reflect.params` / `reflect.args`, `reflect.returnType`, `reflect.sideEffects`, `reflect.callerPermitsSideEffect`, and `ReflectType` traversal). |
| Stateless function references count as pointer-free values (the isolation rules) | They are allowed as arguments to `launch`, like any other plain value. |

---

## 3. Pointer rules this design relies on

The full pointer rules belong to the pointer specification. They are summarised here because this design depends on them. First, a quick reminder of the vocabulary:

- A `single ptr` has exactly one owner. It can be handed to someone else with `takes`, and then the old owner can no longer use it.
- A `multiple ptr` can be held by many places at once. The data it points to is immutable.
- A `multiple mut ptr` can also be held by many places, but the data can be changed through it.
- `local` access is a temporary permission for the duration of a call. It cannot be stored or returned.

The design relies on these rules, each followed by why it matters here:

- **`Invocation<R>` is single access and cannot be copied (Decided).** It behaves like a type with a `deinit`: it can be moved only with `takes`, and it can never be owned by a `multiple` pointer (Decided, rule `LP013` — the same rule applies to `LiThreadHandle<R>`). *Why it matters:* an invocation may contain a single-owner resource, and copying the invocation would let two copies use that one resource.
- **Local access stays local (Decided).** If an invocation contains local access, the invocation itself cannot leave the function, so it can never be launched on another thread. Isolated data can only be passed to `local` parameters, so non-copyable isolated data cannot be put into an invocation at all. *Why it matters:* this gives thread safety for local data for free, with no extra rule needed inside `execute`.
- **Immutability of `multiple ptr` is shallow for now (Decided).** A `multiple ptr` guarantees that the object it points to is not changed, but it says nothing about other objects reachable from that object. *Why it matters:* `launch` must check the deeper structure itself, using the type walk in section 6.2.
- **`takes` is written before the parameter name, applies only to `single` pointers, and is not needed for a temporary (Decided).** *Why it matters:* it explains why `std.threads.launch(invocation f(x))` needs no `takes` at the call site, while moving a named variable (`std.threads.launch(takes job)`) does. Applying `takes` directly to a temporary expression produces `LP010`.
- **`local multiple ptr` is a read-only view (Decided).** It may point to data that another mutable alias can still change. *Why it matters:* a read-only view is not a promise of immutability, so it is never allowed to cross threads.

---

## 4. The `invocation` expression

### 4.1 Creating an invocation

```lila
let job := invocation processData(takes data)
```

When this line runs, three things happen in order:

1. Every argument expression is evaluated, left to right.
2. Every `takes` argument is moved into the invocation. The caller can no longer use those variables.
3. The function's identity and the argument values are stored. `processData` itself does not run.

All evaluation happens before any transfer (**Decided**), so an argument that fails (for instance via `panic(...)`) cannot leave an invocation half-built with some resources already moved; any temporary resources created by earlier non-moved arguments are still cleaned up before the error propagates.

The rules for what may follow the keyword:

- **Decided:** the keyword is `invocation`, and the expression type is `single ptr Invocation<R>` (read-only), where `R` is the function's return type.
- **Decided:** what follows the keyword must be a direct call of a named function — including explicit generic calls (`invocation compute<Int32>(x)`), type-inferred generic calls (`invocation compute(x)`), and function aliases. Anything else — such as `invocation 42`, `invocation f(x).y`, object method calls (`invocation obj.m(x)`), or calling a function-valued variable or closure (`invocation fnVar(x)`) — is a compile-time error.
- **Decided:** arguments are evaluated immediately. The invocation stores the results, not the expressions. For example `invocation f(10 + 7)` stores `17`. Calls that are nested inside the arguments also run immediately. Only the outermost call is deferred.
- The call-site rules are the same as for a direct call: `takes` and `mut` are written wherever the function's parameters require them.
- **Decided:** creating an `invocation` with a `local` argument is permitted so that the invocation can be executed locally in the same scope with `execute`. The resulting invocation is statically marked as containing local access (`containsLocalAccess`), which prevents it from escaping the function (`LP005`), being stored in a global, or being passed to `std.threads.launch`.

### 4.2 The type `Invocation<R>`

- **Decided:** `Invocation<R>` is a built-in prelude type. The record that stores the call is allocated on the heap, and the runtime representation hides which function and argument types are inside. This hidden allocation is acceptable.
- **Decided:** `Void` is permitted as the return type argument in `Invocation<Void>` (and `LiThreadHandle<Void>`, with `R = Void` inferred seamlessly in `execute`, `launch`, and `join`), even though `Void` remains disallowed for general generic types, variables, and fields.
- **Decided:** the `invocation` expression has type `single ptr Invocation<R>` (read-only). You move a named variable with `takes`. A temporary, as in `std.threads.launch(invocation f(x))`, needs no `takes`.
- **Decided — Effect annotation placement:** `Invocation<R>` carries an effect annotation directly on `Invocation`, and **only** there (never on pointer modifiers):
  - Valid: `single ptr @pure Invocation<Int>`, `single ptr @sideEffects(IO.Console) Invocation<Void>`, defaulting to `single ptr @sideEffects(none) Invocation<R>`.
  - Syntax error (rejected at parse time): attaching `@pure` or `@sideEffects(...)` to pointer modifiers such as `@pure single ptr Invocation<Int>`, `@sideEffects(IO) ptr Invocation<R>`, or `@sideEffects(IO) local ptr Int`.

  The annotation is taken from the target function when the invocation is created. As with function types, an invocation with narrower effects is accepted wherever a broader one is expected (for example, an `@pure` invocation is accepted where `@sideEffects(IO)` is expected, and an `@sideEffects(IO.Console)` invocation is accepted where `@sideEffects(IO)` is expected, but not the other way around).
- Only the `invocation` expression creates an `Invocation`. User code cannot construct one directly, nor can `Invocation<R>` values be compared with `==`/`!=` or passed to `print`/`println`.

### 4.3 Cleanup

**Decided:** an invocation owns the resources that were moved into it until the moment it is executed or launched. If it is dropped without ever being executed — for instance because the scope ends — those resources are cleaned up (`deinit`) in the reverse order in which they were bound. This mirrors how a `deinit` cleans up fields. No reference counting is involved.

### 4.4 Executing with `execute`

```lila
fn execute<R>(takes function: single ptr Invocation<R>) -> R
```

`execute` is part of the built-in compiler prelude. It runs the stored call on the current thread, waits for it to finish, and returns its result.

```lila
let job := invocation processData(takes data)
let result := execute(takes job)
// execute(takes job) a second time would be a compile-time error: job was already moved
```

- **Decided:** `execute` consumes the invocation. An invocation runs once. A second use of the same variable is rejected by the compiler (`LP001`: use of moved variable after `takes`), so no runtime bookkeeping is needed and there is no "already used" runtime error. If you need work that can be repeated, that is the job of `lazy` (which is out of scope here).
- **Decided:** `execute` is provided by the compiler. Its side effects are those of the invocation's type, and they are checked at the call site, the same way calling a function value is checked. For example, a `@pure` caller cannot execute a `@sideEffects(none)` invocation, and a `@sideEffects(none)` caller cannot execute an `@sideEffects(IO.Console)` invocation.
- An unhandled runtime error inside the function halts the program, exactly as it would in a direct call. This is why `execute` returns `R` directly and not `Result<R, E>`.

---

## 5. Inspecting an invocation at compile time

### 5.1 Why `launch` can see inside an invocation

At runtime an `Invocation<R>` hides what is inside it: only the return type `R` is visible in its type. But at compile time, every place that creates an invocation knows exactly which function was named and what the arguments are. The challenge is to get that knowledge to `launch`.

The solution reuses an idea the compiler already has. A generic function is compiled once per set of type arguments, so `max<Int32>` and `max<String>` are separate copies. In the same way, a function that inspects an `Invocation` parameter (`takes comptime ...`) is compiled once per call site. The key that identifies each copy additionally contains the target function, its return type, its effects/purity, and the name, type, and access/mutability/transfer kind of each argument. The `comptime` block inside `launch` then runs on that specialized copy, which is why it can look at the real arguments of this particular call.

### 5.2 Rules for inspection

- **Decided:** inspection only looks. It never runs the function.
- **Decided:** inspection sees static types and access kinds, not runtime values. For `invocation f(10 + 7)` it sees an `Int32` or `Int` argument (whichever `f` declares), but not the number `17`. That value exists only at runtime.
- **Decided:** the parameter of an `Invocation` that must be visible at compile time is marked with the existing `comptime` keyword, written **after `takes`**: `takes comptime <name>: single ptr ... Invocation<R>`. Writing `comptime takes` is a syntax error, and placing `comptime` on a parameter whose type is not `single ptr Invocation<R>` (or without `takes`) is rejected (`LP012`).
- **Decided:** the description must be statically unique, meaning the compiler can tell along the control-flow path at the call site exactly which invocation is being passed.
  - **Accepted:** an `invocation` expression passed directly, a local variable assigned once from one (or deterministically reassigned to a single statically known invocation), or a parameter forwarded from an enclosing `takes comptime` parameter.
  - **Rejected:** a value that comes out of an `if` or `match` where branches produce different invocations, a `var` reassigned conditionally or inside a loop, or a parameter of an ordinary (non-`comptime`) function, because in those cases the compiler cannot know statically what is inside.
- **Decided:** a wrapper function that forwards an invocation to `launch` has to mark its own parameter `takes comptime` to forward the compile-time visibility as well. Otherwise the information is lost at the wrapper and the call is rejected.
- **Decided:** when a check fails, the error is reported at the call site and names the offending argument (for example via `compileError(...)` reporting the parameter name, type, or offending access kind).

### 5.3 Additions to the reflection API (Spec-Aligned `ReflectType` Model)

The language reference originally had `reflect.args`, `reflect.returnType`, and effect reflection returning only `String`s and accepting only functions. The current descriptors only giving type names as text is not enough for the recursive type walk, which has to follow a type into its fields and then into those fields' types.

Following the spec-aligned design (**Decided — Option B**):

- **`ReflectType` (compile-time-only type handle):** Type queries return `ReflectType`, which supports `.name() -> String`, equality comparisons (`==` and `!=`), and storage in compile-time collections such as `Array<ReflectType>`. Like other reflection descriptors, `ReflectType` cannot escape a `comptime` context to runtime.
- **`reflect.returnType(target) -> ReflectType`:** Accepts either a function or an `Invocation`, returning a `ReflectType` handle rather than a raw `String` (call `.name()` when a display string is needed).
- **Unified function and `Invocation` support:**
  - `reflect.params(target)` and `reflect.args(target)` accept both functions and `Invocation` parameters/values, returning `Array<ReflectParamInfo>` describing bound arguments / parameters.
  - `reflect.returnType(target)` returns `ReflectType` for both functions and `Invocation`.
  - `reflect.annotations(target)`, `reflect.sideEffects(target)`, `reflect.getFuncSideEffects(target)`, `reflect.hasAnnotation(target, name)`, `reflect.hasSideEffect(target, name)`, and `reflect.isPure(target)` accept both functions and `Invocation`.
  - `reflect.callerSideEffects() -> Array<String>` and `reflect.callerPermitsSideEffect(name: String) -> Bool` expose the enclosing runtime caller's permitted effects to `comptime` blocks inside specialized `takes comptime` functions such as `std.threads.launch`.

| Type / Query | Members & Return Types |
|---|---|
| `ReflectType` | `.name() -> String`; supports `==` and `!=` |
| `ReflectParamInfo` | `.name() -> String`, `.typeName() -> String`, `.type() -> ReflectType`, `.access() -> String` (`"value"`, `"single"`, `"multiple"`, or `"local"`), `.isMutable() -> Bool`, `.isTransferred() -> Bool` |
| `ReflectFieldInfo` | `.name() -> String`, `.typeName() -> String`, `.type() -> ReflectType`, `.isMutable() -> Bool`, `.isPublic() -> Bool`, `.isIsolated() -> Bool` |
| `ReflectVariantInfo` | `.name() -> String`, `.fieldCount() -> Int`, `.fieldName(i) -> String`, `.fieldType(i) -> String`, `.fieldTypeHandle(i) -> ReflectType` |
| `ReflectType` predicates & stepping | `reflect.isPointer(t)`, `reflect.pointerAccess(t)`, `reflect.isPointerMutable(t)`, `reflect.pointee(t) -> ReflectType`, `reflect.isArray(t)`, `reflect.elementType(t) -> ReflectType`, `reflect.isNewtype(t)`, `reflect.underlyingType(t) -> ReflectType`, `reflect.isStruct(t)`, `reflect.isObject(t)`, `reflect.isSynchronized(t)`, `reflect.isUnion(t)`, `reflect.isFunction(t)`, `reflect.isVoid(t)`, `reflect.isConcrete(t)`, `reflect.isInvocation(t)`, `reflect.isThreadHandle(t)`, `reflect.fields(t)`, `reflect.variants(t)` |

---

## 6. Thread Launching (`std.threads.launch`, originally `LiThread.launch`)

In the initial prototype, thread launching lived on a compiler-backed namespace `LiThread.launch` paired with a free prelude `join` function; once LILA's module system and `std.*` standard library landed, `launch` and `join` moved to the `std.threads` standard library module (`std.threads.launch` and `std.threads.join`, or `launch` / `join` after `open std.threads`), while `Invocation<R>`, `LiThreadHandle<R>`, `ReflectType`, and `execute` remain in the implicit compiler prelude.

### 6.1 What a `launch` call does

```lila
std.threads.launch(invocation clientHandler(takes socket, channel))
```

In `std.threads`, `launch` is implemented directly in LILA using `takes comptime` and `reflect.*` over private compiler intrinsics:

```lila
public fn launch<R>(
    takes comptime function: single ptr @sideEffects(IO, Environment, Time, Random) Invocation<R>
) -> single ptr LiThreadHandle<R> {
    comptime {
        let effs := reflect.sideEffects(function)
        var i := 0
        while i < effs.count() {
            let eff := effs[i]
            if not reflect.callerPermitsSideEffect(eff) {
                compileError("thread worker requires side effect '" ++ eff ++ "' not permitted by caller")
            }
            i := i + 1
        }
        let params := reflect.params(function)
        var j := 0
        while j < params.count() {
            checkTypeTransferable(params[j].type(), Array<String>())
            j := j + 1
        }
        checkTypeTransferable(reflect.returnType(function), Array<String>())
    }
    return __spawnUnchecked(takes function)
}
```

Here `checkTypeTransferable` stands for a compile-time helper function that performs the recursive type walk described in section 6.2. The parameter is marked with the existing `comptime` keyword, written after `takes` (**Decided**). For an `Invocation`, `comptime` means that its static description is available at compile time: the function, its return type and effects, and each argument's type and access kind. It does not mean that the runtime values are. A wrapper that forwards an invocation to `launch` marks its own parameter the same way.

The call goes through two phases:

1. **At compile time**, the `comptime` block (and the parameter's type annotation) checks side effects and inspects every argument and return type of the invocation, rejecting the program if any argument or effect is not safe to move to another thread.
2. **At runtime**, once the checks have passed, the invocation is handed to the real thread-spawning mechanism (`__spawnUnchecked`). The new thread executes it and becomes responsible for the transferred resources, including cleaning them up.

User code must not be able to call the spawning mechanism directly, because that would bypass the checks. Private intrinsics (`__spawnUnchecked`, `__joinThread`) are therefore restricted exclusively to standard-library modules (`std.threads`) and rejected if referenced from user code.

#### Side-effect rules on `launch` (**Decided**)

- **Worker effects permitted:** Because unannotated functions default to `@sideEffects(none)`, `launch` cannot require `@sideEffects(none)` or worker threads could never print or use I/O, clocks, environment, or randomness. The parameter type of `launch` is therefore `single ptr @sideEffects(IO, Environment, Time, Random) Invocation<R>`, permitting I/O, environment, time, and random operations in worker threads.
- **`@sideEffects(State)` rejected:** Because mutable top-level `var` globals currently have no cross-thread synchronization, `State` is intentionally excluded from `launch`'s parameter type; launching an `@sideEffects(State)` invocation fails statically at compile time.
- **Caller effect requirements:** `launch` itself is `@sideEffects(none)` (and non-`@pure`):
  - A `@pure` caller cannot call `launch` (spawning a concurrent thread violates purity).
  - A caller marked `@sideEffects(none)` (such as `acceptLoop` in section 7) *can* call `launch` for a `@sideEffects(none)` invocation without polluting its signature.
  - At each specialized call site, `launch` verifies `reflect.callerPermitsSideEffect(eff)` for every effect on the launched invocation so a restricted caller cannot smuggle disallowed effects (such as `IO.Console`) onto a worker thread.

### 6.2 What may cross to another thread

In Phase 1, three kinds of argument are accepted:

| Kind of argument | Accepted when |
|---|---|
| A plain value, including a stateless function reference | The type, checked recursively, contains only values and acceptable pointers (and transferable shared objects such as `synchronized object`s). |
| A `single ptr` | It is moved with `takes`, and the type it points to passes the recursive check. Moving it is safe because the original thread gives up its access. |
| An immutable `multiple ptr` that is not `local` | The type it points to passes the recursive check. Nobody can change the data, so sharing it is safe. |

**Rejected:** any `multiple mut ptr`, anything `local` (including `local multiple ptr`), any invocation that inherited local access, `Invocation<R>` or `LiThreadHandle<R>` values inside arguments or return types, and any type that contains one of the rejected kinds of pointer.

#### The type walk (**Decided**)

Immutability of `multiple ptr` is shallow, so `launch` cannot trust a pointer just because it is immutable. Instead, `checkTypeTransferable` inspects the argument's type and every field inside it, recursively:

- Plain values and immutable `multiple ptr` fields are accepted. For the latter, the walk continues into the type they point to.
- Owned `single ptr` fields are accepted, and the walk continues into the type they point to.
- Any `multiple mut ptr` field is rejected.
- Any `local` pointer is rejected.
- For `Array` and `FixedArray`, the walk checks the element type.
- For `newtype`, the walk checks the underlying type.
- For `union`, the walk checks every field of every variant.
- Recursive types, such as lists and trees, track a list of type names already visited so that the walk terminates cleanly.
- Types whose concrete type is not known at compile time are rejected. Typespecs are compile-time only today, so this matters only if existential values are ever added.
- An ordinary `object` with `isolated` fields can cross only as a whole, through a `single ptr` transfer (because `multiple ptr` to a mutable/isolated interior is disallowed or checked via `isolated` access rules).
- *(Later extension: `synchronized object`s were subsequently added in [SYNCHRONIZED_OBJECTS.md](SYNCHRONIZED_OBJECTS.md) and are safely transferable across `std.threads` because their monitor serializes concurrent access.)*

This walk is the complete safety check. An unsafe invocation fails to compile, so there is no runtime validation step that could fail. That also avoids a hard question: who owns the resources if a `launch` is rejected after they were already moved in? It cannot happen.

### 6.3 The result, the handle and errors

`launch` returns right away, without waiting for the new thread to finish. What it returns is a handle to the thread, and this section describes how that handle, the thread's result, and runtime errors behave.

- **Decided:** `launch` returns a `single ptr LiThreadHandle<R>`, where `R` is the return type of the launched function. Like `Invocation<R>`, the handle is single access, cannot be copied, cannot be placed behind a `multiple ptr` (`LP013`), and cannot be compared (`==`/`!=`) or printed.
- **Decided:** `std.threads.join(takes handle) -> R` waits until the thread has finished and returns its result `R`. Because `join` `takes` the handle, joining twice is a compile-time error (`LP001`).
- **Decided:** dropping the handle without joining it detaches the thread. The thread keeps running, and its result is cleaned up when it finishes (whether the worker finishes before or after the handle goes out of scope). Fire-and-forget is simply ignoring the returned handle, as in the worked example in section 7. The alternative — waiting for the thread when the handle goes out of scope — would make leaving a scope block unexpectedly.
- **Decided:** the result is checked like an argument. It travels back to the thread that joins, so the `comptime` block in `launch` also runs the transfer check on the function's return type. A `single ptr` result transfers ownership to the joiner. A `multiple mut ptr` result is rejected.
- **Decided:** a runtime error in any thread halts the whole program, exactly as in the main thread, and the message names the thread (`runtime error in thread 'LiThread-N': ...`). Failing to create the thread halts the program too. This matches the rule that LILA has no recoverable panic/trap model, and it is why `join` returns a plain `R` and not a `Result`. The cost is that one failing thread takes the whole program down. Letting only the failed thread die, and reporting the failure through `join`, would need an error model and a rule for cleaning up a thread that stops halfway, so it is left for later. Changing `join` to return a `Result<R, E>` then would be possible, because `join` is separate from general functions.
  - **Async runtime error propagation:** Because `LilaRunner` / `LilaVM` execute asynchronously across Swift `Task`s, calling `exit(1)` inside a thread would kill an embedding host or `XCTest` runner. Instead, when any worker throws an unhandled runtime error, the shared thread coordinator atomically records the first error as `LilaRuntimeError.threadError(thread: "LiThread-N", message: ...)`, cancels all remaining active worker tasks, and propagates that error out of any waiting `join` as well as at execution suspension/completion boundaries of `main`. The CLI then prints the message to `stderr` and exits with status `1`.
- **Decided:** the program ends when `main` returns. Detached threads that are still running are cancelled rather than awaited, and nothing guarantees that their cleanup runs unless `main` waits for them. Anyone who needs the result or guaranteed cleanup calls `join`.

```lila
let handle := std.threads.launch(invocation compute(takes input))
// ... do other work on this thread ...
let answer := std.threads.join(takes handle)
```

### 6.4 Later: limiting side effects

A natural next step is a compile-time sandbox, in the spirit of `seccomp`, that limits what the launched function may do.

**Decided annotation rule (§5):** because `Invocation<R>` carries an effect annotation directly on `Invocation`, and an invocation with narrower effects is accepted where a broader one is expected, a function can state the effects it allows directly in its parameter type — for example `single ptr @sideEffects(IO.Console) Invocation<R>`. The compiler then rejects anything with broader effects through the effect rules that already exist, and no reflection loop is needed. `std.threads.launch` already uses this pattern (`single ptr @sideEffects(IO, Environment, Time, Random) Invocation<R>`) to forbid `State` globally while still inspecting `reflect.sideEffects` / `reflect.callerPermitsSideEffect` for caller permission checking.

---

## 7. A worked example

This example is illustrative. It shows how the pieces fit together in current syntax.

```lila
fn clientHandler(takes socket: single ptr Socket, channel: multiple ptr Channel) {
    // serve one client
}

fn acceptLoop(takes socket: single ptr Socket, channel: multiple ptr Channel) {
    std.threads.launch(invocation clientHandler(takes socket, channel))
}
```

- **At compile time**, the compiler specializes `launch` for this call. The `comptime` block sees two arguments (plus the return type `Void` and the invocation's effects). The first argument is a `single ptr` that is moved in with `takes`, which is allowed if `Socket` passes the type walk. The second is an immutable `multiple ptr` that is not `local`, which is allowed if `Channel` passes the type walk. If `channel` had been a `multiple mut ptr`, compilation would stop here with an error that points at this call site and names the offending argument.
- **At runtime**, the arguments are evaluated, `socket` is moved into the invocation (so `acceptLoop` can no longer use it), and the stored call is allocated on the heap. The invocation is handed to the spawning mechanism (`__spawnUnchecked`). The new thread executes `clientHandler(socket, channel)` and is responsible for the `socket` from then on.
- The `LiThreadHandle<Void>` that `launch` returns is ignored here, so the thread is detached and `acceptLoop` carries on immediately. Section 6.3 describes the handle.

---

## 8. Execution environment

- **Asynchronous Swift `Task` runtime (`async throws`) (Decided — §6):** The interpreter/VM and CLI (`LilaCLI`) are asynchronous (`async throws` / `await`), spawning `LiThread`s as genuinely concurrent `Task.detached` tasks backed by per-task temporary frame stacks (`@TaskLocal`) and a thread-safe coordinator with cooperative yielding. Making execution `async` enables LILA programs to run truly multithreaded and concurrently atop Swift `Task`s rather than serializing execution synchronously.
- Originally implemented directly inside an `async throws` Swift tree-walking interpreter, concurrent thread execution now runs on `LilaVM` over a shared compiled `BytecodeModule` (`Specifications/IR_AND_BYTECODE_VM.md`) following the retirement of the tree-walking interpreter.
- Machine code generation will start with one global garbage collector for everything. That makes sharing immutable `multiple ptr` data between threads trivially correct.
- Per-thread garbage collection is a later goal. Immutability is fixed when an object is allocated, so immutable objects could be placed in a shared heap with no change to the language.

---

## 9. Out of scope for Phase 1 & subsequent status

- `lazy`. If it returns, it would run its function once and remember the result, and it would be limited to one thread until synchronization exists. *(Still out of scope.)*
- Synchronized objects (`synchronized object`). *(Out of scope for Phase 1; subsequently designed and implemented in [SYNCHRONIZED_OBJECTS.md](SYNCHRONIZED_OBJECTS.md).)*
- Per-thread garbage collection and `Send()` / `backgroundExecute()` worker pools. *(Planned in [ROADMAP.md](../docs/ROADMAP.md).)*
- Reusable invocations, closures with captures, anonymous functions, and partial application. *(v1 explicit-capture closures were subsequently added separately in [CLOSURES.md](CLOSURES.md); `invocation` remains single-use without captures, and closures cannot be wrapped in `invocation` or launched directly.)*
- Capturing local variables inside nested `fn` declarations without an explicit closure capture list. *(Statement-level non-capturing helpers belong in `where`; explicit captures require `[...]` per [CLOSURES.md](CLOSURES.md).)*

---

## 10. Decisions summary

| Item | Status | Final Resolution |
|---|---|---|
| Keyword `invocation`, type `Invocation<R>`, `execute`, `std.threads.launch`, `LiThreadHandle<R>`, `std.threads.join` | Decided | Confirmed; `Invocation<R>`, `LiThreadHandle<R>`, `ReflectType`, and `execute` are in the compiler prelude, while `launch`/`join` live in `std.threads` (originally `LiThread.launch` / `join`). |
| Arguments are evaluated immediately left-to-right before any `takes` transfer; target function is not executed | Decided | Confirmed; eval failures leave no `takes` variable half-moved. |
| Only a direct call of a named function (incl. generics and function aliases) may follow `invocation` | Decided | Object method calls (`obj.m()`) and function-value/closure calls (`fnVar()`) are rejected. |
| `Invocation` is single access and cannot be copied; hidden heap allocation is fine; `multiple ptr` disallowed (`LP013`) | Decided | Confirmed for both `Invocation<R>` and `LiThreadHandle<R>`. |
| `Invocation` owns captured resources; unconsumed drops clean up in reverse binding order | Decided | Mirrors `deinit` field cleanup without reference counting. |
| Effect annotations attach directly to `Invocation<R>` only (never to pointer modifiers) | Decided | Valid: `single ptr @pure Invocation<R>`, `single ptr @sideEffects(...) Invocation<R>`; syntax error on `@pure single ptr ...` or `@sideEffects(...) ptr ...`. |
| `Void` permitted specifically for `Invocation<Void>` and `LiThreadHandle<Void>` | Decided | General generics, variables, and fields continue to forbid `Void`. |
| `local` arguments allowed in `invocation`, tainting it with `LP005` non-escape | Decided | Executable locally via `execute`; rejected from escaping function or crossing threads. |
| `execute(takes function: single ptr Invocation<R>) -> R` | Decided | Compiler-provided prelude, single-use checked at compile time (`LP001`), checks invocation effects at call site, returns `R` directly. |
| `takes comptime` parameter for `Invocation` inspection (keyword after `takes`) | Decided | Restricted to `single ptr Invocation<R>` (`LP012`), `comptime takes` rejected at parse time, specialized per statically unique call site. |
| Spec-aligned reflection API (`ReflectType` handles, `reflect.returnType -> ReflectType`, `ReflectParamInfo` / `ReflectFieldInfo` extensions) | Decided | Implemented (Option B); `.name()` provides display strings when needed. |
| `launch` implemented in LILA with `comptime` transferability type walk over private `__spawnUnchecked` | Decided | `launch` is `@sideEffects(none)` (non-`@pure`), rejects `@sideEffects(State)` via parameter type, checks caller effects via `reflect.callerPermitsSideEffect`, and performs recursive visited-set type walk. |
| `launch` returns `single ptr LiThreadHandle<R>`; `join(takes handle) -> R`; drop-to-detach | Decided | Return type `R` undergoes the same recursive transfer check as arguments. |
| Async Swift `Task` runtime (`async throws`) & thread error halting | Decided | Genuine concurrent execution atop `Task.detached`; worker runtime error records `threadError(thread:message:)`, cancels siblings, halts `main`, and exits CLI with code `1` naming the thread. |
| Stateless function references allowed as `launch` arguments | Decided | Treated as pointer-free values during the transfer check. |
