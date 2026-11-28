# Synchronized Objects (`synchronized object`)

A `synchronized object` is an implicitly shared, heap-allocated object type with a per-instance reentrant monitor that provides safe, data-race-free, and deadlock-resistant access to shared mutable state across `LiThreads`.

---

## 1. Overview & Motivation

Ordinary LILA `object` declarations use value semantics (copying on assignment and parameter passing) and rely on explicit pointers (`single`, `multiple`, `local`) when heap sharing is desired. While `multiple ptr` allows sharing immutable data across `LiThreads`, `multiple mut ptr` is intentionally rejected across threads to prevent unsynchronized data races.

A `synchronized object` fills this gap safely without requiring manual lock management for ordinary operations:

- **Implicit Shared Placement**: Instantiating a `synchronized object` allocates it on the shared heap together with its dedicated per-instance monitor. Assigning or passing the value shares the same instance across variables and `LiThreads`.
- **Automatic Synchronization**: The runtime acquires the instance's monitor before entering any method and guarantees release on every exit path, including early returns and runtime errors.
- **Isolated Mutable State**: Mutable fields must be `isolated`, reusing LILA's zero-overhead static isolation rules to ensure mutable internal state never escapes the object's boundary.
- **Strict Effect Discipline**: Every `synchronized object` must explicitly declare `@sideEffects(none)` and is statically prevented from performing external side effects or thread operations.
- **Static Deadlock Prevention**: Calls from inside a `synchronized object` to methods on any other synchronized object instance (directly or transitively) are rejected at compile time, preventing circular lock-wait cycles by construction.

`isolated` and `synchronized` have distinct, complementary roles:
- `isolated` statically confines access to an object's internal data to that instance (`self`).
- `synchronized` dynamically serializes concurrent access to an object's methods across `LiThreads`.

---

## 2. Examples

### Shared Counter Across `LiThreads`

```lila
@sideEffects(none)
synchronized object Counter {
    isolated var value: Int := 0

    public mutating func increment() {
        self.value := self.value + 1
    }

    public mutating func add(delta: Int) {
        self.value := self.value + delta
    }

    public func getValue() -> Int {
        return self.value
    }
}

func bumpMany(counter: Counter, times: Int) {
    var i := 0
    while i < times {
        counter.increment()
        i := i + 1
    }
}

func main() {
    let counter := Counter()
    let h1 := LiThreads.launch(invocation bumpMany(counter, 100))
    let h2 := LiThreads.launch(invocation bumpMany(counter, 100))
    LiThreads.join(takes h1)
    LiThreads.join(takes h2)
    println(counter.getValue()) // Prints 200
}
```

### Generics, `public let`, Reentrant `self` Calls, and `where` Helpers

```lila
open Collections

@sideEffects(none)
public synchronized object BoundedQueue<T> {
    public let name: String
    public let capacity: Int
    isolated var items: Array<T> := []

    public func init(name: String, capacity: Int) {
        self.name := name
        self.capacity := capacity
    }

    public func count() -> Int {
        return self.items.count()
    }

    public func isFull() -> Bool {
        // Reentrant call on `self`: succeeds without deadlocking
        return self.count() >= self.capacity
    }

    public mutating func tryPush(item: T) -> Bool {
        if self.isFull() {
            return false
        }
        self.items.add(item)
        return true
    }

    public mutating func tryPop() -> Optional<T> {
        if self.items.isEmpty() {
            return None
        }
        return Some(self.items.remove(at: 0))
    }

    public func remainingCapacity() -> Int {
        return clampNonNegative(self.capacity - self.count())
    }
    where
        func clampNonNegative(n: Int) -> Int {
            if n < 0 { return 0 }
            return n
        }
}
```

### Conformance to a `typespec`

```lila
typespec Incrementable = object {
    mutating func increment()
    func getValue() -> Int
}

@sideEffects(none)
synchronized object AtomicCounter implements Incrementable {
    isolated var count: Int := 0

    public mutating func increment() {
        self.count := self.count + 1
    }

    public func getValue() -> Int {
        return self.count
    }
}

func stepTwice<T: Incrementable>(target: T) -> Int {
    target.increment()
    target.increment()
    return target.getValue()
}
```

---

## 3. Syntax & Formal Grammar

`synchronized` is a reserved keyword in LILA.

### Placement & Modifier Order Rules

1. **Mandatory Annotation First**: Annotations (`@sideEffects(none)`) must appear **before** any visibility modifier and before `synchronized`, matching existing LILA declaration syntax.
2. **Visibility Before `synchronized`**: Optional module visibility (`public` or `private`, defaulting to `private`) appears immediately before `synchronized` (mirroring `public sealed typespec`).
3. **Only Modifies `object`**: `synchronized` must be immediately followed by `object`. Using `synchronized` before `struct`, `union`, `func`, `typespec`, `newtype`, `alias`, or individual object members is a parse error.
4. **Valid Scopes**: A `synchronized object` may be declared anywhere an ordinary `object` is permitted:
   - Top level of a file
   - Inside a `module` block or file-level module
   - Inside a local function/statement block
   - Inside a `where` module (without a top-level `public`/`private` modifier, consistent with `where` module rules)
   - Interactively in the REPL

### Formal EBNF

```ebnf
synchronized_object_decl ::= annotations visibility_opt "synchronized" "object" ident
                             generic_params_opt conformances_opt "{" sync_member_list_opt "}"

visibility_opt           ::= ( "public" | "private" )?

sync_member_list_opt     ::= sep_opt ( sync_member ( sep sync_member )* sep_opt )?

sync_member              ::= "type" ident "=" type_expr
                           | member_vis_opt ( "let" | "var" ) ident ":" type_expr ( ":=" expr )?
                           | annotations_opt ( "public" | "private" )? "func" "init" "(" param_list_opt ")" block [ newlines_opt where_clause ]
                           | annotations_opt ( "public" | "private" )? "mutating"? "func" ident "(" param_list_opt ")" return_type_opt callable_body [ newlines_opt where_clause ]

member_vis_opt           ::= ( "isolated" | "private" | "public" )?
```

*(Note: `deinit` and `operator` are parsed within the object member grammar and rejected with clear compile-time diagnostics when declared on a `synchronized object`.)*

---

## 4. Shared-Reference Placement, Instantiation & Mutability

### Implicit Shared Heap Placement

Unlike ordinary `object` types (which use value/copy semantics), a `synchronized object` has **implicit shared reference semantics**:

- Calling the constructor `Counter(...)` allocates a synchronized object box on the shared heap containing the initialized field storage and a dedicated per-instance reentrant monitor, returning a shared handle of type `Counter`.
- Assigning `let c2 := c`, storing `c` in a struct/union/array/field, returning `c`, or passing `c` as an argument to a function, method, or `invocation` **copies the shared handle** — never the object's fields or monitor. Both `c` and `c2` reference the exact same synchronized instance.
- Passing `c` to a function parameter `param: Counter` shares the same underlying instance; mutations performed via `param.increment()` are visible through `c` and across all `LiThreads` holding a handle to that instance. (Reassigning the local parameter variable itself, e.g. `param := Counter()`, only rebinds the local handle variable, matching standard LILA parameter semantics.)

### Interior Mutability & `mutating func`

- **External Call Sites**: Because the instance's monitor safely serializes all mutations, calling a `mutating func` on a synchronized object is permitted on **both `let` and `var` bindings** (as well as expressions and fields that evaluate to a synchronized object, e.g. `let c := Counter(); c.increment()` or `counters[0].increment()`).
  - `let c := Counter()` prevents rebinding `c := otherCounter`, while permitting synchronized method calls including `mutating func`.
  - `var c := Counter()` additionally allows rebinding `c`.
- **Internal `self` Enforcement**: Inside the `synchronized object`'s own methods, LILA's `mutating func` vs. `func` distinction is **strictly enforced** on `self`:
  - A non-`mutating func` may read `self`'s fields and call non-`mutating` `self.method()`, but **cannot** assign to `self.<varField>`, call mutating methods on `self.<varField>`, or call `self.<mutatingMethod>()`.
  - A `mutating func` may mutate `self`'s `isolated var` fields and call both `func` and `mutating func` on `self`.
  - Preserving this strict internal distinction keeps synchronized objects directly compatible with a future reader-writer synchronization upgrade (Section 11).

### Returning `self`

- Inside `func init`, `self` has temporary initialization-only access and **cannot escape** via return, storage, or passing out (`LP005`), guaranteeing no other thread can observe a partially initialized instance.
- Inside a normal method (`func` or `mutating func`), `return self` is permitted (returning a shared handle to the already-initialized instance of type `Self`). Passing `self` to a helper function is only allowed if that helper obeys the deadlock-prevention rules in Section 8 (i.e., cannot call methods on synchronized objects).

### Interaction with Explicit Pointer Types

Because a `synchronized object` is already an implicitly shared heap handle, placing a `synchronized object` directly behind an explicit pointer type is **forbidden** at compile time (analogous to `LP009` pointer-to-pointer rejection):

- `single ptr Counter`, `single mut ptr Counter` — **compile error** (`LP009`)
- `multiple ptr Counter`, `multiple mut ptr Counter` — **compile error** (`LP009`)
- `local ptr Counter`, `local mut ptr Counter`, `local multiple ptr Counter` — **compile error** (`LP009`)

Composites containing a `synchronized object` field (such as `struct AppState { counter: Counter }`) **may** be placed behind `single [mut] ptr`, `multiple [mut] ptr`, or `local [mut|multiple] ptr` as usual, subject to standard pointer and `LiThreads` rules.

### Disallowed Built-In Operations: Equality (`==`, `!=`) & Direct Printing

- **No Built-In Equality (`==`, `!=`)**: Comparing two `synchronized object` values with `==` or `!=` is a **compile-time error**. Locking two instances for structural comparison risks deadlock, and silently switching from structural to reference equality would be inconsistent with ordinary `object`s.
  - Composites (`struct`, `union`, ordinary `object`) that contain a `synchronized object` field likewise do not support built-in structural `==`/`!=` (unless the composite defines a custom `operator ==`/`!=`).
- **No Direct `print` / `println`**: Passing a `synchronized object` directly to `print(...)` or `println(...)` is a **compile-time error** (consistent with `Invocation<R>` and `LiThreadHandle<R>`). Expose and call an explicit read method (e.g. `println(counter.getValue())`) instead.

---

## 5. Fields, Isolation, Visibility & Members

### Mutable Fields (`var`)

- Every mutable field (`var`) in a `synchronized object` **must have `isolated` visibility**.
  - `isolated var name: T [:= expr]` — **permitted** (recommended explicit style).
  - `var name: T [:= expr]` — **permitted** (omitted field visibility defaults to `isolated` in LILA).
  - `private var name: T` — **compile-time error**.
  - `public var name: T` — **compile-time error**.
- All existing LILA `isolated` field rules apply to `isolated` fields of a `synchronized object`:
  - `isolated` fields can only be accessed when the immediate syntactic target is the literal `self` inside a method or `func init` of that object (never on `other.field` or from outside).
  - Types containing `multiple ptr` or `multiple mut ptr` anywhere reachable are forbidden in `isolated` fields.
  - `single [mut] ptr T` (where `T` contains no `deinit`, `Invocation`, `LiThreadHandle`, or `multiple [mut] ptr`), `Array<T>`, `FixedArray<T, N>`, and pointer-free types are permitted in `isolated` fields; pointer-bearing isolated values remain confined by LILA's non-escape rules.
  - **Isolation Transparency of Synchronized Handles**: A `synchronized object` handle itself is thread-safe and protected by its own monitor. Therefore, a `synchronized object` type `OtherSync` (or a composite containing it, such as `Array<OtherSync>`) **is permitted** inside an `isolated` field (for example, `BoundedQueue<Counter>`) and carries no isolation-escape taint when copied or returned as a handle, while still remaining subject to Section 8's prohibition against calling methods on it from inside a synchronized context.

### Immutable Fields (`let`)

- Immutable fields (`let`) may be declared `isolated let`, `private let`, or `public let` (defaulting to `isolated` when visibility is omitted).
- **Deep Immutability & Thread-Safety Requirement**:
  - `private let` and `public let` fields must be **deeply immutable and thread-transferable**. Their types must **not** contain:
    - `single ptr` or `single mut ptr`
    - `multiple mut ptr`
    - `local` pointer types
    - `Invocation<R>` or `LiThreadHandle<R>`
    - Any type with `deinit`
  - Permitted `private let` / `public let` types include: primitives, pointer-free structs/unions/ordinary objects, `Array`/`FixedArray` of deeply immutable transferable elements, immutable `multiple ptr` to deeply immutable transferable types, stateless function references, and `synchronized object` handles.
  - `isolated let` fields follow standard `isolated` field rules (plus the shared-lifetime resource restriction below).
- **Lock-Free Reads**: Because `let` fields are definitely initialized before the synchronized object reference escapes construction and can never be modified afterward, reading `obj.publicLetField` from outside (or `other.privateLetField` from within another method of the same type) does **not** acquire the monitor.

### Shared-Lifetime Resource Restrictions (Consistent with `LP013`)

Because a `synchronized object` has shared lifetime across bindings and `LiThreads` without deterministic single-owner destruction:

- **`deinit` Is Forbidden**: A `synchronized object` cannot declare `deinit` (compile-time error).
- **No `deinit`-Bearing or Thread-Handle Fields**: No field of a `synchronized object` (`var` or `let`, of any visibility) may contain (directly, inside a struct/union/object/array/newtype, or behind `single [mut] ptr`) any type that:
  - declares `deinit`, or
  - is `Invocation<R>` or `LiThreadHandle<R>`.
  This guarantees consistent resource-lifetime semantics with `LP013` and ensures reclaiming an unreachable synchronized object never runs side-effecting destructors on an arbitrary thread.

### Disallowed Members

- **`operator` Declarations**: Custom `operator` declarations are **forbidden** inside a `synchronized object` (compile-time error). Binary operators accept two operands (`a + b`) and would require locking multiple instances, creating deadlock risk; unary operators in LILA do not receive `self`.
- **`deinit` Declarations**: Forbidden (compile-time error, as noted above).

### Constructors, Default Initializers, Methods, Associated Types & `where` Modules

- **Default Field Initializers**: Evaluated before `func init` (if present), cannot reference `self` or other fields, and are checked under `@sideEffects(none)` and Section 8's synchronized-context restrictions.
- **Explicit `func init`**: Optional (`[public | private] func init(...) { ... }`, defaults to `public`, cannot be `mutating` or `isolated`, no return type). Enforces LILA's compile-time definite-initialization rules, `@sideEffects(none)`, `LP005` non-escape of `self`, and Section 8's rules.
- **Automatic Constructor**: Generated when no explicit `func init` is declared, following standard LILA `object` rules (all-labeled or all-positional arguments, overriding defaults; `single [mut] ptr` fields require a fresh allocation or `takes <var>`).
- **Methods**: `[public | private] [mutating] func name(...) [-> Ret]` (defaults to `private`, cannot be `isolated`), supporting both `{ ... }` and `= expr` forms.
- **Associated Types**: `type AssocName = Type` is supported for typespec conformance.
- **`where` Modules**: Methods and `func init` may attach braced or braceless `where` modules. All `where` declarations inherit `@sideEffects(none)` and execute under Section 8's synchronized-context restrictions.

---

## 6. Mandatory `@sideEffects(none)`, Purity & Thread-Operation Bans

### Mandatory `@sideEffects(none)` Header

Every `synchronized object` declaration **must explicitly carry `@sideEffects(none)`**:

```lila
@sideEffects(none)
synchronized object Counter { ... }
```

- **Omitted `@sideEffects(none)`**: Compile-time error, even though ordinary unannotated `object`s default to `@sideEffects(none)`.
- **Non-Empty `@sideEffects(...)`**: Any non-empty effect category (`IO`, `IO.Console`, `IO.FileSystem`, `IO.Network`, `Environment`, `Time`, `Random`, `State`) on the `synchronized object` or on any of its members is a compile-time error.
- **`@pure` on Header**: Annotating a `synchronized object` header with `@pure` (either instead of or in addition to `@sideEffects(none)`) is a compile-time error.

### Permitted vs. Prohibited Operations

Enforced transitively across all called functions, methods, constructors, and `where` helpers:

- **Prohibited**:
  - Reading or modifying mutable top-level `var` globals (`State`)
  - Console output (`print`, `println` — `IO.Console`)
  - File system or network I/O (`IO.FileSystem`, `IO.Network`, `IO`)
  - Environment, time, or random effects (`Environment`, `Time`, `Random`)
  - Calling any function, method, or `Invocation` requiring any non-empty effect
  - Launching or joining threads: calling `LiThreads.launch`, `LiThreads.join`, `__spawnUnchecked`, or `__joinThread` directly or transitively (see Section 8)
- **Permitted**:
  - Reading and mutating `self`'s own `isolated` state (within `mutating func` / `func init`)
  - Reading immutable `let` globals
  - Local `var` mutation and heap allocation (e.g. `Array`, structs, objects, `single [mut] ptr`)
  - Calling effect-free, monitor-free functions and methods on ordinary objects/structs/unions

### Interaction with `@pure`

- Methods and `func init` of a `synchronized object` **cannot be marked `@pure`** (compile-time error).
  - **Rationale**: Even a non-`mutating` method on a `synchronized object` observes mutable shared state that other `LiThreads` can modify concurrently, and acquires a runtime monitor. It is therefore not referentially transparent.
- Consequently, a `@pure` function can **never** construct a `synchronized object` or invoke any method on a `synchronized object` (calling a non-`@pure` method/constructor from `@pure` is already rejected by LILA's purity checker). Reading an immutable `public let` field of a `synchronized object` passed into a `@pure` function remains permitted.
- **Payoff for Higher-Order Calls**: Because `@pure` code can never call any synchronized object method or `LiThreads` primitive, `@pure` function values (e.g., `@pure (T, T) -> Bool` comparators) are statically guaranteed to be monitor-free and may be called safely inside a `synchronized object` (Section 8.3).

*(Special diagnostic output, such as a future `debug.print` mechanism, is intentionally deferred and outside v1.)*

---

## 7. Automatic Synchronization, Reentrancy & Exit Semantics

### Per-Instance Reentrant Monitor

Each `synchronized object` instance owns an independent reentrant exclusive monitor:

- At most one `LiThread` may execute methods on a given instance at any time.
- Different instances of the same or different `synchronized object` types have separate monitors and execute concurrently without blocking one another.

### Call Lifecycle & Evaluation Order

When any thread invokes `receiver.method(arg1, arg2, ...)` on a `synchronized object`:

1. **Evaluate Before Locking**: `receiver` and all call arguments `arg1, arg2, ...` are evaluated left-to-right **before** acquiring `receiver`'s monitor.
   - *Important consequence*: In ordinary (non-synchronized) code, an expression such as `counterA.add(counterB.getValue())` acquires and releases `counterB`'s monitor while evaluating the argument, and only afterward acquires `counterA`'s monitor. No two monitors are ever held simultaneously, so nested argument expressions in ordinary code cannot deadlock.
2. **Acquire Monitor**:
   - If the monitor is unowned, the calling `LiThread` becomes the owner with recursion depth `1`.
   - If the calling `LiThread` already owns the monitor (reentrant call via `self.otherMethod(...)`), the recursion depth increments by `1` immediately without waiting.
   - If another `LiThread` owns the monitor, the calling `LiThread` suspends in a FIFO wait queue until ownership is transferred to it.
3. **Execute Body**: The method executes with exclusive access to `self`'s fields.
4. **Guaranteed Release on Every Exit Path**:
   - On exit, the recursion depth decrements by `1`. When it reaches `0`, ownership is released and the next waiting `LiThread` (if any) is resumed.
   - Release is guaranteed on **every** exit path:
     - Normal completion (falling off the end of a `Void` method)
     - `return expr` and early `return`
     - Runtime errors (e.g. checked integer overflow, division by zero, array bounds `__trap`, missing return value)
     - Task cancellation

### `LiThread`-Identity Reentrancy & Runtime Fairness

- Monitor ownership is keyed by **`LiThread` identity** (e.g. `"main"`, `"LiThread-1"`, `"LiThread-2"`, ...), **not** by OS pthread identity. Because `LiThreads` execute on cooperative async tasks that may migrate across OS threads at suspension points, keying on `LiThread` identity ensures reentrancy works reliably without deadlocking or misidentifying owners.
- Waiting `LiThreads` must be suspended asynchronously in FIFO order (never blocking an OS worker thread in a cooperative thread pool with a raw mutex wait), preventing cooperative thread-pool starvation and guaranteeing progress under contention.

### Construction (`func init`)

- During construction, the newly allocated synchronized instance is not yet reachable by any other thread. Default field initializers and `func init` execute exclusively; if `func init` calls `self.method()` after all fields are definitely initialized, acquiring the instance's own monitor succeeds immediately and reentrantly.

---

## 8. Deadlock Prevention: Prohibition on Calls to Other Synchronized Objects

To prevent circular lock dependencies (both cross-type `A -> B -> C -> A` and same-type `a1 -> a2` vs. `a2 -> a1`), LILA statically guarantees that **no `LiThread` can acquire the monitor of a second synchronized object while holding a monitor**.

### Synchronized Execution Context

The following code regions constitute a **synchronized execution context** for a `synchronized object S`:
- Every `func` and `mutating func` body of `S`
- `func init` of `S`
- Default field initializer expressions of `S`
- All `where` module functions, `where` `let` initializers, and nested local `func` declarations inside members of `S`

### 8.1 Direct Method Calls

Inside a synchronized execution context for `S`:

- **Permitted**:
  - `self.method(...)` where the receiver is the literal `self` (reentrant on the already-held monitor).
  - Reading `other.publicLetField` or `other.privateLetField` on another synchronized object (lock-free immutable field read).
  - Constructing a fresh synchronized object `OtherSync(...)` (the fresh instance is thread-local until `init` completes and cannot participate in a lock cycle; `OtherSync`'s own `init` is independently checked under Section 8).
- **Forbidden (Compile-Time Error)**:
  - Calling any method `target.method(...)` where `target` has a `synchronized object` type (whether a different synchronized object type `T` **or** another expression of the same type `S`, such as `other.getValue()` or `self.peer.increment()`), whenever `target` is **not** the literal `self`.
  - Note: Because `where` helpers do not have `self`, a `where` helper inside `S` cannot call any method on any `synchronized object` (including `S`).

### 8.2 Transitive Call-Graph Enforcement (`mayAcquireMonitor`)

The compiler computes a static boolean property `mayAcquireMonitor` across all callables (free `func`s, `where` helpers, local nested `func`s, ordinary `object` methods, `init`s, `deinit`s, custom `operator`s, and monomorphized generic instances) via a fixed-point analysis over the call graph:

A callable `f` has `mayAcquireMonitor = true` if its body (directly or transitively):
1. Calls any method on any `synchronized object` (other than literal `self.method(...)` inside that synchronized object itself); or
2. Calls `LiThreads.launch`, `LiThreads.join`, `__spawnUnchecked`, or `__joinThread`; or
3. Performs a disallowed indirect call (Section 8.3); or
4. Calls another callable `g` with `mayAcquireMonitor = true`.

Inside any synchronized execution context for `S`:
- Calling any callable `f` with `mayAcquireMonitor = true` is a **compile-time error** (diagnostics should identify the offending call and, when transitive, the call chain leading to the synchronized method or thread operation).

### 8.3 Indirect Calls, `execute`, and Generic Type Parameters

- **Function Values (`callValue`) and `execute(takes inv)`**:
  - Invoking a function value `fn(args...)` or `execute(takes inv)` inside a synchronized context (or inside any callable reached from a synchronized context) is **only permitted if the function type or `Invocation` type is `@pure`** (e.g. `@pure (T, T) -> Bool` or `single ptr @pure Invocation<R>`).
  - Invoking a non-`@pure` function value or non-`@pure` `Invocation` inside a synchronized context is a **compile-time error**, because it could dynamically invoke a method on another synchronized object or launch/join a thread.
- **Generic Type Parameters**:
  - Inside a generic `synchronized object S<T: Spec>`, calling `x.method(...)` on a value of abstract type `T` is checked upon monomorphization of `S<ConcreteType>`:
    - If `ConcreteType` is an ordinary type whose `method` has `mayAcquireMonitor = false`, compilation succeeds.
    - If `ConcreteType` is a `synchronized object`, or an ordinary `object` whose `method` has `mayAcquireMonitor = true`, monomorphization fails with a **compile-time error**.

---

## 9. Generics, Typespecs, `LiThreads`, `comptime` & Reflection

### Generics

- `synchronized object Name<T, ...>` supports type parameters (with optional typespec constraints) and `comptime` value/function parameters.
- Each monomorphized specialization is checked against all synchronized-object rules:
  - `isolated` field ownership rules (rejecting `multiple [mut] ptr` in `isolated` fields)
  - `private let` / `public let` deep-immutability and transferability rules
  - Shared-lifetime resource restriction (rejecting `deinit`-bearing types, `Invocation`, `LiThreadHandle` in fields)
  - Section 8 transitive monitor-call checks on instantiated `T` methods

### Typespecs (`implements`)

- A `synchronized object` may declare `implements Spec1, Spec2, ...` for marker or behavioral typespecs.
- A `synchronized object` **cannot** implement a typespec that requires:
  - a mutable field (`var field: T`), because `public var` fields are forbidden on synchronized objects; or
  - an `operator` requirement (including built-in `Equatable`), because `operator` declarations are forbidden on synchronized objects.
- Built-in `Comparable` (`func compare(other: Self) -> Int`) and `Hashable` (`func hash() -> UInt64`) may be implemented only if the method bodies obey all synchronized object rules (for example, `compare` may only inspect `private let` / `public let` fields on `other`, never call methods on `other`).

### `LiThreads` Integration

- Every `synchronized object` type is **directly transferable across `LiThreads`**:
  - May be passed directly as an argument in `invocation fn(counter, ...)` to `LiThreads.launch(...)`
  - May be returned as the result `R` of a launched `LiThread` (`LiThreads.join(...) -> Counter`)
  - May appear inside transferable composites (`struct`, `union`, `Array`, `FixedArray`, ordinary `object`, `newtype`, and `single`/`multiple ptr` to such composites) crossing `LiThreads`
- In `LilaStandardLibrary/LiThreads.lila`, `isTransferableType` recognizes synchronized objects via compile-time reflection:
  ```lila
  if reflect.isSynchronized(t) { return true }
  ```
  checked before descending into `reflect.fields(t)` for objects.

### Compile-Time Execution (`comptime`) & Read-Only Reflection (`reflect.*`)

- **No `comptime` Instantiation**: Constructing a `synchronized object` or calling methods on one inside `comptime <expr>`, `comptime { ... }`, `comptime func`, or a module/`where` `let` constant initializer is a **compile-time error** (synchronized monitors exist only at runtime).
- **Reflection Support (`reflect.*`)**: Inspecting a `synchronized object` type at compile time is fully supported:
  - **New Query**: `reflect.isSynchronized(T) -> Bool` — returns `true` if `T` is a `synchronized object` type (concrete or monomorphized generic), and `false` for all other types (ordinary `object`, `struct`, `union`, pointers, primitives, etc.).
  - `reflect.isObject(T)` returns `true` for synchronized objects.
  - `reflect.kind(T)` returns `"object"` for synchronized objects (use `reflect.isSynchronized(T)` to distinguish synchronized from ordinary objects).
  - `reflect.name(T)`, `reflect.isConcrete(T)`, `reflect.fields(T)`, `reflect.annotations(T)`, `reflect.hasAnnotation(T, "sideEffects")`, `reflect.sideEffects(T)`, `reflect.getObjSideEffects(T)` (always `[]`), and `reflect.isPure(T)` (always `false`) all operate on synchronized object types.

---

## 10. Relationship to Ordinary Objects & Implementation Architecture

### Comparison: `object` vs. `synchronized object`

| Aspect | Ordinary `object` | `synchronized object` |
|---|---|---|
| Semantics | Value type (copies on assignment/pass) | Implicit shared heap reference (copies handle) |
| Per-Instance Monitor | None | Automatic reentrant exclusive monitor |
| Calling `mutating func` on `let` Binding | Forbidden | Permitted (monitor serializes interior mutation) |
| Calling `mutating func` in non-mutating `func` on `self` | Forbidden | Forbidden |
| `@sideEffects(none)` Annotation | Optional (default) | **Mandatory** (explicit on declaration) |
| Non-Empty `@sideEffects(...)` | Allowed | Forbidden |
| `@pure` Methods | Allowed (non-mutating) | Forbidden |
| Mutable Fields (`var`) | `isolated`, `private`, or `public` | **`isolated` only** |
| Immutable Fields (`let`) | `isolated`, `private`, or `public` | `isolated`, `private`, or `public` (`private`/`public` must be deeply immutable & transferable; lock-free reads) |
| `deinit` / `deinit`-Bearing Fields | Allowed (non-copyable) | Forbidden (shared lifetime, matching `LP013`) |
| Custom `operator` | Allowed | Forbidden |
| Built-In `==` / `!=` and `print`/`println` | Allowed (when fields allow) | Forbidden |
| Explicit Pointers (`single`/`multiple`/`local ptr T`) | Allowed | Forbidden directly (`LP009`) |
| Calling Other Synchronized Objects | Allowed | Forbidden directly and transitively (only `self.method(...)`) |
| `LiThreads.launch` / `join` Inside Methods | Allowed (if effects permit) | Forbidden directly and transitively |
| Direct Cross-`LiThread` Transfer | By value (if fields transferable) | Always transferable as shared handle |
| `comptime` Instantiation | Allowed (without custom `init`) | Forbidden (`reflect.*` type inspection allowed) |

### Compiler & Runtime Implementation Notes (Reference)

When implementing this specification in the LILA compiler and interpreter:

1. **AST & Parser (`LilaAST.swift`, `LilaParser.swift`, `LilaModuleSystem.swift`)**:
   - Add `"synchronized"` to `LilaLexicon.keywords`.
   - Add `isSynchronized: Bool = false` to `LilaStmt.objectDecl` (and to `RawObjectDecl`, `CheckedObjectDef`, and runtime `LilaObjectDef`).
   - Support `[public | private] synchronized object` (after annotations) in top-level, module, block, `where`, and REPL parsers.
2. **Type Checker, Isolation & Deadlock Analysis (`LilaTypeChecker.swift`, `LilaPointerChecker.swift`, `LilaTypespecChecker.swift`)**:
   - Validate mandatory explicit `annotations.sideEffects == .none && !annotations.isPure` on synchronized objects.
   - Enforce field visibility (`var` must be `.isolated`; `private`/`public` `let` deeply immutable/transferable; no `deinit`-bearing/`Invocation`/`LiThreadHandle` fields), forbid `deinit`/`operator`/`@pure` members, forbid `==`/`!=` and `print`/`println`, forbid explicit pointers directly to synchronized object types (`LP009`), allow `mutating func` calls on `let`/rvalue synchronized receivers, and treat synchronized handles as isolation-transparent in `LilaPointerChecker`.
   - Implement fixed-point `mayAcquireMonitor` call-graph pass and validate all synchronized execution contexts (Section 8).
   - Reject synchronized object construction/calls inside `comptime` evaluation.
3. **Reflection & Standard Library (`LilaComptimeEvaluator.swift`, `LilaTypeChecker.swift`, `LilaStandardLibrary/LiThreads.lila`)**:
   - Add `reflect.isSynchronized(T) -> Bool` in typechecking and `LilaComptimeEvaluator`.
   - Update `isTransferableType` in `LiThreads.lila` to return `true` when `reflect.isSynchronized(t)`.
4. **Interpreter Runtime (`LilaInterpreter.swift`)**:
   - Introduce `LilaSynchronizedBox` (`final class: @unchecked Sendable`) holding the mutable field dictionary `[String: LilaValue]` and an async FIFO reentrant monitor (`LilaReentrantMonitor`) keyed by `LilaTaskContext.threadName` (`"main"` when nil).
   - Add `.synchronizedObject(type: String, box: LilaSynchronizedBox)` to `LilaValue`.
   - In `.methodCall`, evaluate receiver and arguments first, acquire `box.monitor` for the current `LiThread`, execute the method body with `defer` releasing the monitor on all exit paths, and commit updated fields back to `box` under the lock before release.
   - For `public let` / `private let` `.memberAccess`, read directly from `box` without acquiring the monitor.

---

## 11. Future Extensions (Non-Normative)

The following capabilities are intentionally deferred beyond v1 and remain compatible with this specification:

1. **Reader-Writer Synchronization**:
   - A future runtime may replace the exclusive per-instance monitor with a fair, writer-preferring reader-writer lock:
     - Non-`mutating func` acquires a shared read lock (allowing concurrent readers).
     - `mutating func` acquires an exclusive write lock.
   - Because LILA already statically forbids a non-`mutating func` from calling a `mutating func` on `self`, read-to-write lock-upgrade deadlocks are prevented by construction.
   - Fairness (writer preference / FIFO queuing) will ensure waiting writers are not starved by continuous streams of incoming readers.
2. **`Sendable` Typespec Integration**:
   - Once a formal `Sendable` typespec is introduced, every `synchronized object` will automatically satisfy `Sendable`.
3. **Diagnostic Output (`debug.print`)**:
   - A dedicated diagnostic channel exempt from application `@sideEffects(none)` may be considered separately for debugging synchronized code.
4. **Manual Multi-Object Locking**:
   - Atomic operations spanning multiple shared objects will be addressed separately by the planned manual locking feature (`@manualLocking`, `LockStore`, `withLock`).

---

## 12. Diagnostics Summary

| Condition | Kind |
|---|---|
| `synchronized` used on anything other than `object` (`struct`, `union`, `func`, etc.) | Parse Error |
| Annotations placed after `public`/`private` or after `synchronized`, or visibility placed after `synchronized` | Parse Error |
| `synchronized object` omits explicit `@sideEffects(none)` | Compile Error |
| `synchronized object` (or member) declares non-empty `@sideEffects(...)` or `@pure` on header | Compile Error |
| Method or `func init` of a `synchronized object` marked `@pure` | Compile Error |
| `private var` or `public var` field in a `synchronized object` | Compile Error |
| `private let` or `public let` field with non-transferable or mutable-pointer type | Compile Error |
| `isolated` field reaching a `multiple [mut] ptr` | Compile Error |
| Any field of a `synchronized object` containing a `deinit`-bearing type, `Invocation<R>`, or `LiThreadHandle<R>` | Compile Error |
| `deinit` or `operator` declared inside a `synchronized object` | Compile Error |
| `synchronized object` implements a typespec requiring a `var` field or `operator` (e.g. `Equatable`) | Compile Error |
| Explicit pointer type directly wrapping a `synchronized object` (`single`/`multiple`/`local [mut] ptr SyncObj`) | Compile Error (`LP009`) |
| `==` or `!=` on a `synchronized object` (or composite containing one without custom operator) | Compile Error |
| Direct `print(...)` or `println(...)` on a `synchronized object` | Compile Error |
| Direct call `target.method(...)` on a `synchronized object` inside a synchronized context where `target` is not literal `self` | Compile Error |
| Transitive call from a synchronized context to a function/method that calls a `synchronized object` method | Compile Error |
| Direct or transitive call to `LiThreads.launch`, `LiThreads.join`, `__spawnUnchecked`, or `__joinThread` from a synchronized context | Compile Error |
| Calling a non-`@pure` function value or non-`@pure` `execute(takes inv)` from a synchronized context | Compile Error |
| Monomorphizing a generic `synchronized object` with a type argument whose invoked method may acquire a monitor | Compile Error |
| Constructing or invoking a `synchronized object` inside a `comptime` context | Compile Error |
| Escaping `self` from `func init` of a `synchronized object` | Compile Error (`LP005`) |
