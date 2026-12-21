# LILA 0.0.1 — Readme

**LILA** is an experimental programming language written in Swift, exploring different approaches to language design, with a particular interest in concurrency, memory management, compile-time computation, and controlled side effects.

Rather than simply following established conventions, LILA experiments with alternative ways of approaching fundamental programming concepts:

- **Concurrency** — lightweight threads (`LiThread`s) and *synchronized objects*.
- **Memory management** — explicit memory control, deterministic cleanup, and different pointer models. LILA also introduces *isolated objects*, inspired by region-based approaches such as Verona, which structure memory and object relationships while giving useful guarantees for safe concurrency.
- **Compile-time computation and reflection** — programs can inspect and reason about types and other language constructs at compile time.
- **Side-effect system** — function annotations describe and constrain side effects, so the compiler can enforce restrictions.
- **Strictness levels** — three levels (Easy, Moderate, Laborious) let programmers choose how strictly the compiler enforces certain rules.

> [!NOTE]
> LILA is in its early stages. **0.0.1 is an initial milestone, not a production-ready language.** Many ideas are experimental, and both design and implementation will keep evolving.

The overarching goal: explore what languages could look like when concurrency, memory management, and compile-time capabilities are fundamental parts of the design rather than features added on top.

Further reading: [docs/LANGUAGE_REFERENCE.md](docs/LANGUAGE_REFERENCE.md), [docs/ROADMAP.md](docs/ROADMAP.md), the living deep-dive docs under [docs/language/](docs/language/), the historical [Prompts](Prompts/) archive, and the runnable programs in [Examples](Examples/).

---

## Contents

1. [Hello, world](#1-hello-world)
2. [Basic syntax](#2-basic-syntax)
3. [The pointer model](#3-the-pointer-model)
4. [Side-effect system](#4-side-effect-system)
5. [Strictness levels](#5-strictness-levels)
6. [Synchronized objects and thread safety](#6-synchronized-objects-and-thread-safety)
7. [Isolated objects](#7-isolated-objects)
8. [Compile-time computation and reflection](#8-compile-time-computation-and-reflection)
9. [How `launch()` checks thread safety](#9-how-launch-checks-thread-safety)

---

## 1. Hello, world

From [Examples/hello.lila](Examples/hello.lila):

```lila
let count: Int32 := 20
var name: String := "Hello " ++ "LILA world!"

fn main() {
    if count == 20 {
        println(name)
    } else {
        println("Count was not 20")
    }
}
```

Output: `Hello LILA world!`

Notes: `fn main()` is the entry point; `:=` is used for both initialization and assignment; `++` concatenates strings.

---

## 2. Basic syntax

### Variables
`let` is immutable, `var` is mutable. Both use `:=`. Types are inferred when omitted.

```lila
let count := 10                  // Int (Int64)
let pi := 3.141592653589793      // Float (Float64)
let small: Int32 := 100          // explicit type
var message: String := "Status: " ++ "active"
message := "done"                // reassignment also uses :=
```

Only declarations and `comptime` blocks may appear at the top level of a file; executable statements must live inside functions.

### Functions
```lila
fn add(a: Int, b: Int) -> Int {
    return a + b
}

fn square(n: Int) -> Int = n * n      // single-expression form

fn greet(name: String) {
    println("Hello, " ++ name ++ "!")
}
```
Parameters are immutable by default. Functions cannot be overloaded.

### Control flow
```lila
if x > 0 { println("positive") } else if x == 0 { println("zero") } else { println("negative") }

var n := 5
while n > 0 { n := n - 1 }

for i in 1..5 { println(i) }            // closed range
for item in [10, 20, 30] { println(item) }
```
`break` and `continue` are supported.

### Structs, unions and `match`
From [Examples/step7_unions.lila](Examples/step7_unions.lila):

```lila
struct Point { x: Int  y: Int }

union List<T> =
    | Empty
    | Node(value: T, next: List<T>)

fn sumList(xs: List<Int>) -> Int {
    match xs {
        Empty => { return 0 }
        Node(value, next) => { return value + sumList(next) }
    }
}
```
`match` must be exhaustive.

### Objects
Objects encapsulate state with visibility modifiers, constructors and methods:
```lila
object Account {
    public let id: Int
    private var balance: Int := 0
    public mutating fn deposit(n: Int) { self.balance := self.balance + n }
    public fn getBalance() -> Int = self.balance
}
```

### Optional and Result
`Optional<T>` (`Some(x)` / `None`) and `Result<T, E>` (`Ok` / `Err`) are ordinary unions; `try` propagates errors (see [Examples/optional.lila](Examples/optional.lila), [Examples/result_and_try.lila](Examples/result_and_try.lila)).

### Generics, collections, modules
```lila
open std.collections

fn main() {
    var xs: Array<Int> := []
    xs.add(1)
    println(xs.count())
}
```
Generic functions and types use `<T>`. Modules are covered in [Examples/modules.lila](Examples/modules.lila). Closures, typespecs, newtypes and aliases have their own examples in the Examples folder.

---

## 3. The pointer model

Pointer types combine an **ownership kind** and a **mutability**:

| Type | Meaning |
|---|---|
| `single ptr T` (`ptr T`) | Unique owner, read-only |
| `single mut ptr T` (`mut ptr T`) | Unique owner, mutable |
| `multiple ptr T` | Shared, read-only (garbage-collected reference) |
| `multiple mut ptr T` | Shared, mutable |
| `local ptr T`, `local mut ptr T`, `local multiple ptr T` | Temporary borrow from the caller (parameters only); caller keeps ownership |

Key rules:

- `single` is the default; `multiple` must always be written.
- **Read-only by default**; `mut` is part of the pointer type and independent of `let`/`var` (`var` lets the *variable* be reassigned, `mut` lets the *pointee* change).
- **`single` pointers need no GC**: ownership is unique so lifetime is known statically, and cleanup is deterministic via `deinit`. `multiple` pointers behave like ordinary GC references.
- A `multiple ptr` (read-only) is a promise about the data: while it exists, no mutable pointer to that value exists anywhere.
- There is no null pointer.

### Ownership transfer with `takes`
```lila
struct Resource {
    id: Int
    deinit { println(id) }
}

fn consumeResource(takes r: single ptr Resource) {
    println(100 + r.id)
}

fn main() {
    var r1: single mut ptr Resource := Resource(id: 1)
    consumeResource(takes r1)          // prints 101, then deinit prints 1
    r1 := Resource(id: 2)
    r1 := Resource(id: 3)              // old value (2) deinit runs immediately
    consumeResource(Resource(id: 4))   // fresh temporary needs no `takes`
}
```
Cleanup is deterministic: reverse declaration order at scope exit, immediately on reassignment, and in the callee after a `takes`.

### Local borrows
```lila
fn setValue(d: local mut ptr Data, v: Int) { d.value := v }

var x := Data(value: 1)
setValue(mut x, 5)        // `mut` marks mutable access at the call site
```
A local borrow cannot escape the call.

### Converting between pointer kinds (via `takes`)
```lila
var p: single mut ptr Data := Data(value: 20)
let frozen: multiple ptr Data := takes p               // freeze

var q: single mut ptr Data := Data(value: 30)
var shared1: multiple mut ptr Data := takes q          // share mutably
let shared2 := shared1
shared2.value := 35                                    // shared1.value is now 35
```
See [Examples/pointers.lila](Examples/pointers.lila) and [docs/language/POINTERS_AND_OWNERSHIP.md](docs/language/POINTERS_AND_OWNERSHIP.md).

---

## 4. Side-effect system

Functions declare what effects they may have. **An unannotated function defaults to `@sideEffects(none)`**; `main()` is unrestricted.

| Annotation | Meaning |
|---|---|
| `@pure` | No effects; also no concurrency spawning, no global state |
| `@sideEffects(none)` | Default; no observable effects |
| `@sideEffects(IO.Console)` | Console I/O (`IO` also covers `IO.FileSystem`, `IO.Network`) |
| `@sideEffects(Environment, Time, Random, State)` | Other categories; `State` allows mutating global `var`s |

Effects are hierarchical (`IO` subsumes `IO.Console`), and the compiler verifies that a function only calls others whose effects it permits. Function types can carry annotations, with effect subtyping.

```lila
let APP_VERSION: Int := 1      // immutable global: effect-free
var eventCount: Int := 0       // mutable global: needs @sideEffects(State)

@pure
fn sumUpTo(n: Int) -> Int {
    var acc := 0
    for i in 1..n { acc := acc + i }   // local mutation is fine in @pure
    return acc + APP_VERSION
}

@sideEffects(IO.Console)
fn logConsole(msg: String) { println(msg) }

@sideEffects(State)
fn tick() -> Int {
    eventCount := eventCount + 1
    return eventCount
}
```
See [Examples/side_effects.lila](Examples/side_effects.lila).

---

## 5. Strictness levels

Set per file or module with `@strictness(...)`:

| Level | Behavior |
|---|---|
| `easy` (default) | Low friction for learning, prototyping and the REPL; implicit newtype ↔ underlying conversions allowed |
| `moderate` | Warnings: unused locals/parameters/imports, unnecessary `var`, missing docs, implicit newtype conversions |
| `laborious` | Those become **errors**, and `try` is forbidden — `Result` must be handled explicitly with `match` |

```lila
@strictness(laborious)
module math_helpers

open std.collections { Array }

/// Returns the first element plus `base`, or an error if empty.
public fn adjustedFirst(values: Array<Int>, _label: String, base: Int) -> Result<Int, String> {
    // ...must use explicit `match`, not `try`
}
```

Strictness is purely a compile-time layer: **fundamental safety (types, pointers, isolation, effects, exhaustiveness, checked arithmetic) is enforced at every level**, and runtime behavior is identical. Files and modules can adopt different levels independently. See [docs/language/STRICTNESS_LEVELS.md](docs/language/STRICTNESS_LEVELS.md).

---

## 6. Synchronized objects and thread safety

A `synchronized object` is a shared-reference object whose methods are serialized across threads. Handles alias the same instance (no copying), and calls are reentrant (`self.method()` doesn't deadlock). It must be marked `@sideEffects(none)`.

- `isolated var` fields are mutable state, accessible only through `self` (statically confined) and guarded by the object's lock.
- `public let` / `private let` immutable fields are lock-free.
- `mutating fn` methods may be called even on a `let` binding (interior mutability).

From [Examples/synchronized_objects.lila](Examples/synchronized_objects.lila):

```lila
@sideEffects(none)
synchronized object Counter {
    isolated var value: Int := 0

    public mutating fn increment() { self.value := self.value + 1 }
    public mutating fn add(delta: Int) { self.value := self.value + delta }
    public fn getValue() -> Int = self.value
}

fn bumpMany(counter: Counter, times: Int) {
    var i := 0
    while i < times { counter.increment(); i := i + 1 }
}

fn main() {
    let counter := Counter()
    let h1 := std.threads.launch(invocation bumpMany(counter, 50))
    let h2 := std.threads.launch(invocation bumpMany(counter, 50))
    std.threads.join(takes h1)
    std.threads.join(takes h2)
    println(counter.getValue())   // 100, no data race
}
```

Generic synchronized objects (e.g. `BoundedQueue<T>`) and conformance to `typespec`s are also supported.

### Launching threads
Work is described as a deferred **invocation** — `invocation f(args...)` evaluates arguments eagerly, left to right, and produces an `Invocation<R>` that can be run later with `execute(takes inv)` or on another thread with `launch`. From [Examples/concurrency.lila](Examples/concurrency.lila):

```lila
open std.threads

let h1 := launch(invocation square(9))                  // returns a value
let h2 := launch(invocation logMessage("from-worker"))  // Void worker

let pkt: single ptr Resource := Resource(id: 5)
let h3 := launch(invocation bumpResource(takes pkt))    // move a single ptr to the thread

let shared: multiple ptr Box := Box(val: 21)
let h4 := launch(invocation readSharedBox(shared))      // share an immutable multiple ptr

println(join(takes h1))
```

What may cross threads:

| Argument | Accepted when |
|---|---|
| Plain value | Its type (checked recursively) contains only values, acceptable pointers, and `synchronized object`s |
| `single ptr` | Moved with `takes`; the sender gives up access |
| Immutable, non-`local` `multiple ptr` | Nobody can mutate it, so sharing is safe |

**Rejected:** any `multiple mut ptr`, anything `local`, nested `Invocation`/thread handles, and types containing them. Workers may use `IO`, `Environment`, `Time`, `Random` effects, but **not `State`** (unsynchronized globals).

---

## 7. Isolated objects

Inspired by region-based approaches such as Verona, an `object`'s `isolated` fields may hold pointer-bearing state (`single mut ptr`, `Array`, structs wrapping pointers) that is statically confined to the instance: no outside alias can exist, and it is only acquired via fresh allocation or `takes`. Omitted visibility on object fields defaults to `isolated`.

```lila
object IsolatedWorker {
    isolated var primary: single mut ptr Buffer := Buffer(size: 10)
    isolated var history: Array<Int> := []

    public fn init(takes primary: single mut ptr Buffer) {
        self.primary := takes primary
    }
    public mutating fn expand(delta: Int) {
        growBuffer(mut self.primary, delta)       // local borrow, cannot escape
        self.history.add(self.primary.size)
    }
}
```
A shared `multiple ptr` cannot be `isolated` (declare it `private`). See [Examples/isolation.lila](Examples/isolation.lila) and [docs/language/ISOLATED_OBJECTS.md](docs/language/ISOLATED_OBJECTS.md).

---

## 8. Compile-time computation and reflection

`comptime fn` runs functions at compile time; `comptime { ... }` blocks verify and compute during compilation; `reflect.*` queries types and functions. `compileError("...")` rejects the program.

```lila
comptime fn factorial(n: Int) -> Int {
    if n <= 1 { return 1 }
    return n * factorial(n - 1)
}

comptime {
    let fields := reflect.fields(Account)
    if fields.count() != 3 or not fields[0].isPublic() {
        compileError("Account field metadata mismatch")
    }
}
```
Reflection covers fields (name, type, visibility, mutability, `isolated`), union variants, function parameters (access kind, `takes`), return types, purity, and side effects, plus `reflect.isSynchronized(T)`. See [Examples/comptime_and_reflection.lila](Examples/comptime_and_reflection.lila).

---

## 9. How `launch()` checks thread safety

`launch` is not a compiler built-in: it is **written in LILA** in `std.threads`, using `takes comptime` and `reflect.*`.

At runtime, an `Invocation<R>` hides its contents. But at compile time every `invocation f(args)` expression knows exactly which function and arguments it has. A function whose parameter is `takes comptime` is **compiled once per call site** (like a generic), keyed by the target function, return type, effects, and each argument's type and access kind. The `comptime` block inside `launch` then runs on that specialized copy and can see the real arguments of this particular call:

```lila
public fn launch<R>(
    takes comptime function: single ptr @sideEffects(IO, Environment, Time, Random) Invocation<R>
) -> single ptr LiThreadHandle<R> {
    comptime {
        // 1. Effects: every effect of the job must be permitted by the caller
        let effs := reflect.sideEffects(function)
        var i := 0
        while i < effs.count() {
            if not reflect.callerPermitsSideEffect(effs[i]) {
                compileError("thread worker requires side effect '" ++ effs[i] ++ "' not permitted by caller")
            }
            i := i + 1
        }
        // 2. Every argument and the return type must be safe to transfer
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

1. **Compile time:** the `comptime` block (and the parameter's effect-annotated type, which excludes `State`) rejects the program if any argument, return type, or effect is unsafe to move to another thread. `checkTypeTransferable` recursively walks types, rejecting `multiple mut ptr`, `local` access, and invocation/handle types.
2. **Runtime:** once checks pass, the invocation is handed to the real spawner `__spawnUnchecked`, which is private to standard-library modules so user code cannot bypass the checks.

A wrapper that forwards an invocation to `launch` must mark its own parameter `take comptime` too, or the visibility is lost and the call is rejected. See [docs/language/INVOCATIONS_AND_THREADS.md](docs/language/INVOCATIONS_AND_THREADS.md).

---

*LILA 0.0.1 — an initial milestone. Expect change.*
