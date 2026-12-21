# LILA 0.0.2 — Readme

**LILA** is an experimental programming language written in Swift, exploring different approaches to language design, with a particular interest in concurrency, memory management, compile-time computation, and controlled side effects.

Rather than simply following established conventions, LILA experiments with alternative ways of approaching fundamental programming concepts:

- **Concurrency** — lightweight threads (`LiThread`s), *synchronized objects*, and ownership-safe *channels*.
- **Memory management** — explicit memory control, deterministic cleanup, second-class borrows with lifetimes, and explicit pointer models. LILA also introduces *isolated objects*, inspired by region-based approaches such as Verona, which structure memory and object relationships while giving useful guarantees for safe concurrency.
- **Compile-time computation and reflection** — programs can inspect and reason about types and other language constructs at compile time.
- **Side-effect system** — function annotations describe and constrain side effects across a 4-domain lattice, so the compiler can enforce restrictions.
- **Strictness levels** — three levels (`easy`, `moderate`, `laborious`) let programmers choose how strictly the compiler enforces certain rules.

> [!NOTE]
> LILA is in its early stages. **0.0.2 is an early milestone, not a production-ready language.** Many ideas are experimental, and both design and implementation will keep evolving.

The overarching goal: explore what languages could look like when concurrency, memory management, and compile-time capabilities are fundamental parts of the design rather than features added on top.

Further reading: [docs/LANGUAGE_REFERENCE.md](docs/LANGUAGE_REFERENCE.md), [docs/ROADMAP.md](docs/ROADMAP.md), the living deep-dive docs under [docs/language/](docs/language/), the historical [Prompts](Prompts/) archive, and the runnable programs in [Examples](Examples/).

---

## Important changes since 0.0.1

- **A big pointer model revamp** — explicit `(single | multiple | sync) (const | mut) ptr T` grammar, `link T` (`multiple mut ptr T`) confined to `isolated object` regions, `view T` / `mut T` stack borrows, `take` ownership transfer (including destructive `take` on `Optional<single ptr T>`), and `sync const ptr T`.
- **Second-class borrows implementation completed (upwards borrowing): slices, iterators, `for`, and lifetimes** — `@lifetime(...)`, `Slice<T>` / `MutSlice<T>` / `StringSlice`, locality-polymorphic generics (`<local? T>`), external iterators (`Iterator<local? Item>`, `SliceIter`, `MutSliceIter`), and `for view` / `for mut` / `for var`.
- **Channels** — `std.channels` with split-endpoint `oneshot`, 1:1 SPSC `channel`, and N:1 `mpsc` (bounded and rendezvous) plus debug self-deadlock detection.
- **Tuples** — native `(T1, T2, ...)` types with positional `.0`/`.1` access, destructuring `let`, tuple `match` patterns with product exhaustiveness, tuple `for` loops, and reflection support.
- **Side-effect system reorganization** — 4-domain orthogonal lattice (`Outside`, `Concurrency`, `Blocking`, `Globals`), `@sideEffects(Pure)` and `@sideEffects(Contained)`, `@forbidSideEffects(...)`, and updated defaults/ceilings.
- **Several other language refinements** — unified built-in capability lattice (`Escapable`, `Copyable`, `NoDeinit`, `Frozen`, `Number`), `isolated object` and `synchronized object` refinements, `match` as a statement, and non-mutating pure-read `if` conditions.
- **A ton of cleanups and bug fixes** — compiler modularization, pre-backend IR & stdlib boundary audit, expression-level `SourceSpan` diagnostics and VM runtime trap localization, and fixes across all compiler phases and the VM.

---

## Contents

1. [Hello, world](#1-hello-world)
2. [Basic syntax](#2-basic-syntax)
3. [The pointer model and borrowing](#3-the-pointer-model-and-borrowing)
4. [Side-effect system](#4-side-effect-system)
5. [Strictness levels](#5-strictness-levels)
6. [Synchronized objects, threads, and channels](#6-synchronized-objects-threads-and-channels)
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
`break` and `continue` are supported. `if` conditions are pure-read (non-mutating). `for` also supports `for view`, `for mut`, `for var`, and tuple destructuring.

### Tuples
Fixed-arity (≥ 2) positional product types support `.0`/`.1` access, destructuring `let`, `match`, and `for`:

```lila
let pair := (42, "ok")
let (code, label) := pair
println(pair.0)
```
See [docs/language/TUPLES.md](docs/language/TUPLES.md).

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
`match` is a statement and must be exhaustive.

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
Generic functions and types use `<T>` (with `<local? T>` for locality-polymorphic generics). Modules are covered in [Examples/modules.lila](Examples/modules.lila). Closures, typespecs, newtypes and aliases have their own examples in the Examples folder.

---

## 3. The pointer model and borrowing

Heap pointer types always state both an **aliasing/ownership kind** and a **mutability**, while stack-scoped borrows use `view T` and `mut T`:

| Type | Meaning |
|---|---|
| `single const ptr T` | Unique owner, deeply immutable (`deinit` on drop) |
| `single mut ptr T` | Unique owner, mutable (`deinit` on drop) |
| `multiple const ptr T` | Shared, deeply immutable (`T: Frozen`, atomic refcount, thread-safe) |
| `link T` (`multiple mut ptr T`) | Shared, mutable inside an `isolated object` (confined to `self`'s `RegionHeap`) |
| `sync const ptr T` / `sync mut ptr T` | Shared, monitor-guarded handles to a `synchronized object` |
| `view T` / `mut T` | Stack-scoped borrows (deeply immutable / exclusive mutable) |

Key rules:

- **Both modifiers are mandatory** on heap pointers: write `single const ptr T`, `single mut ptr T`, `multiple const ptr T`, etc.
- **Mutability is independent of `let`/`var`**: `var` lets the *binding* be reassigned; `mut` lets the *pointee* change.
- **Deep immutability**: `single const ptr T`, `multiple const ptr T`, and `view T` are transitively read-only.
- **No null pointers**: use `Optional<single (const | mut) ptr T>`, which supports one-step destructive `take` (extracting the value and leaving `None`).
- **Deterministic cleanup**: `single` pointers run `deinit` deterministically without GC; `multiple const ptr` and `sync` pointers use atomic reference counting; `link T` nodes are reclaimed with their owning `isolated object`'s `RegionHeap`.

### Ownership transfer with `take`
```lila
struct Resource {
    id: Int
    deinit { println(id) }
}

@sideEffects(IO.Console)
fn consumeResource(take r: single const ptr Resource) {
    println(100 + r.id)
}

fn main() {
    var r1: single mut ptr Resource := Resource(id: 1)
    consumeResource(take r1)           // freezes to single const ptr; prints 101, then deinit prints 1
    r1 := Resource(id: 2)
    r1 := Resource(id: 3)              // old value (2) deinit runs immediately
    consumeResource(Resource(id: 4))   // fresh temporary needs no `take`
}
```
Cleanup is deterministic: reverse declaration order at scope exit, immediately on reassignment, and in the callee after a `take`.

### Local borrows, upwards borrowing, slices, and lifetimes
```lila
fn setValue(d: mut Data, v: Int) { d.value := v }

var x := Data(value: 1)
setValue(mut x, 5)        // `mut` marks exclusive mutable access at the call site
let v: view Data := x     // read-only stack borrow
```
Functions can also return borrows tied to their inputs via `@lifetime(...)`, powering `Slice<T>`, `MutSlice<T>`, `StringSlice`, disjoint splits (`let (var left, var right) := arr.splitAtMut(2)`), and external iterators (`SliceIter`, `MutSliceIter`).

### Converting between pointer kinds (via `take`)
```lila
var p: single mut ptr Data := Data(value: 20)
let readonly: single const ptr Data := take p          // drop mutability

var q: single mut ptr Data := Data(value: 30)
let shared: multiple const ptr Data := take q          // freeze to thread-safe shared ptr (Data: Frozen)
```
See [Examples/pointers.lila](Examples/pointers.lila), [docs/language/POINTERS_AND_OWNERSHIP.md](docs/language/POINTERS_AND_OWNERSHIP.md), and [docs/language/BORROWING_AND_LIFETIMES.md](docs/language/BORROWING_AND_LIFETIMES.md).

---

## 4. Side-effect system

Functions declare what effects they may have using a **4-domain orthogonal lattice** plus two bottom tiers (`Pure` and `Contained`). **Unannotated functions default to `@forbidSideEffects(Globals)`** (permitting `Outside`, `Concurrency`, and `Blocking`, while forbidding global state); `main()` allows all effects.

| Annotation / Domain | Meaning |
|---|---|
| `@sideEffects(Pure)` | Zero ambient effects and zero caller-visible mutation (local `var` mutation is allowed) |
| `@sideEffects(Contained)` | Zero ambient effects; permits mutating `mut`/`take`/`self` targets |
| `Outside` | `IO` (`IO.Console`, `IO.FileSystem`, `IO.Network`), `Environment`, `Time`, `Random` |
| `Concurrency` | `Channels` (`Channels.Send`, `Channels.Recv`), `Threads`, `Sync` (`Sync.Read`, `Sync.Write`) |
| `Blocking` | Operations that may park, sleep, or block the current thread |
| `Globals` | `Globals.Read`, `Globals.Write` — reading/mutating non-`Frozen` or `var` globals |
| `@forbidSideEffects(...)` | Ceiling annotation permitting all effects except those listed |

Effects are hierarchical (`IO` subsumes `IO.Console`, `Concurrency` subsumes `Channels`, `Threads`, `Sync`), and the compiler verifies that every call stays within the caller's permitted effects. Function types can carry annotations, with effect subtyping.

```lila
let APP_VERSION: Int := 1      // Frozen immutable global: effect-free
var eventCount: Int := 0       // mutable global: needs @sideEffects(Globals)

@sideEffects(Pure)
fn sumUpTo(n: Int) -> Int {
    var acc := 0
    for i in 1..n { acc := acc + i }   // local mutation is fine in @sideEffects(Pure)
    return acc + APP_VERSION
}

@sideEffects(IO.Console)
fn logConsole(msg: String) { println(msg) }

@sideEffects(Globals)
fn tick() -> Int {
    eventCount := eventCount + 1
    return eventCount
}
```
See [Examples/side_effects.lila](Examples/side_effects.lila) and [docs/language/SIDE_EFFECTS.md](docs/language/SIDE_EFFECTS.md).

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

## 6. Synchronized objects, threads, and channels

### Synchronized objects
A `synchronized object` provides shared, heap-allocated mutable state guarded by a per-instance reentrant FIFO monitor. Constructing one returns a `sync mut ptr T` handle directly (which implicitly downgrades one-way to read-only `sync const ptr T`).

- Defaults to `@sideEffects(Contained)` with a hard ceiling of `@forbidSideEffects(Globals, Blocking, Threads, Sync)` — preventing lock-ordering deadlocks.
- `isolated var` fields are mutable state confined to `self` and guarded by the monitor; `public let` (`Frozen`) fields are lock-free.
- `mutating fn` methods may be called even on a `let` `sync mut ptr` binding (interior mutability).

From [Examples/synchronized_objects.lila](Examples/synchronized_objects.lila):

```lila
@sideEffects(Contained)
synchronized object Counter {
    isolated var value: Int := 0

    public mutating fn increment() { self.value := self.value + 1 }
    public mutating fn add(delta: Int) { self.value := self.value + delta }
    public fn getValue() -> Int = self.value
}

fn bumpMany(counter: sync mut ptr Counter, times: Int) {
    var i := 0
    while i < times { counter.increment(); i := i + 1 }
}

fn main() {
    let counter := Counter()
    let h1 := std.threads.launch(invocation bumpMany(counter, 50))
    let h2 := std.threads.launch(invocation bumpMany(counter, 50))
    std.threads.join(take h1)
    std.threads.join(take h2)
    println(counter.getValue())   // 100, no data race
}
```

Generic synchronized objects (e.g. `BoundedQueue<T>`) and conformance to `typespec`s are also supported. See [docs/language/SYNCHRONIZED_OBJECTS.md](docs/language/SYNCHRONIZED_OBJECTS.md).

### Launching threads
Work is described as a deferred **invocation** — `invocation f(args...)` evaluates arguments eagerly, left to right, and produces an `Invocation<R>` that can be run later with `execute(take inv)` or on another thread with `launch`. From [Examples/concurrency.lila](Examples/concurrency.lila):

```lila
open std.threads

let h1 := launch(invocation square(9))                  // returns a value
let h2 := launch(invocation logMessage("from-worker"))  // Void worker

let pkt: single const ptr Resource := Resource(id: 5)
let h3 := launch(invocation bumpResource(take pkt))     // move a single ptr to the thread

let shared: multiple const ptr Box := Box(val: 21)
let h4 := launch(invocation readSharedBox(shared))      // share an immutable multiple const ptr

println(join(take h1))
```

What may cross threads:

| Argument | Accepted when |
|---|---|
| Plain value | Its type (checked recursively) is `Escapable` and contains only transferable values/pointers |
| `single (const \| mut) ptr` | Moved with `take`; the sender gives up access |
| `multiple const ptr` | Deeply immutable (`T: Frozen`), so sharing is safe |
| `sync (const \| mut) ptr` | Monitor-guarded handle to a `synchronized object` |

**Rejected:** `!Escapable` borrows/locals, standalone `link T`, nested `Invocation`/thread handles, bare `isolated object`, capturing closures, and types whose `deinit` uses `Globals`. Workers may use `Outside`, `Concurrency`, and `Blocking` effects, but **not `Globals`**.

### Channels (`std.channels`)
`std.channels` provides split-endpoint, ownership-safe message passing using unique `single mut ptr` handles across `oneshot`, 1:1 SPSC `channel`, and N:1 `mpsc` (bounded and rendezvous), with debug-mode self-deadlock detection:

```lila
open std.channels

let (tx, rx) := channel.bounded<Int>(4)
let _ := tx.send(42)
match rx.recv() {
    Value(v) => { println(v) }
    Closed => { println("closed") }
}
```
See [docs/language/CHANNELS.md](docs/language/CHANNELS.md).

---

## 7. Isolated objects

Inspired by region-based approaches such as Verona, `isolated` fields on an `object` hold pointer-bearing state (`single mut ptr`, `Array`, structs wrapping pointers) that is statically confined to the instance: no outside alias can exist, and it is only acquired via fresh allocation or `take`. Omitted visibility on object fields defaults to `isolated`.

```lila
object IsolatedWorker {
    isolated var primary: single mut ptr Buffer := Buffer(size: 10)
    isolated var history: Array<Int> := []

    public fn init(take primary: single mut ptr Buffer) {
        self.primary := take primary
    }
    public mutating fn expand(delta: Int) {
        growBuffer(mut self.primary, delta)       // local borrow, cannot escape
        self.history.add(self.primary.size)
    }
}
```

Whole-object **`isolated object`** types go further: they own a per-instance `RegionHeap` that supports internal cyclic/graph mutable pointers via **`link T`** (`multiple mut ptr T`), confined strictly inside `self` and reclaimed deterministically when the object is dropped. A `single ptr` to a sealed `isolated object` can be transferred safely across threads or channels. See [Examples/isolation.lila](Examples/isolation.lila) and [docs/language/ISOLATED_OBJECTS.md](docs/language/ISOLATED_OBJECTS.md).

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
Reflection covers fields (name, type, visibility, mutability, `isolated`), union variants, tuples (`isTuple`, `tupleArity`, `tupleElement`), capabilities (`isEscapable`, `isCopyable`, `isSynchronized`), function parameters (access kind, `take`), return types, purity, and side effects. See [Examples/comptime_and_reflection.lila](Examples/comptime_and_reflection.lila).

---

## 9. How `launch()` checks thread safety

`launch` is not a compiler built-in: it is **written in LILA** in `std.threads`, using `take comptime` and `reflect.*`.

At runtime, an `Invocation<R>` hides its contents. But at compile time every `invocation f(args)` expression knows exactly which function and arguments it has. A function whose parameter is `take comptime` is **compiled once per call site** (like a generic), keyed by the target function, return type, effects, and each argument's type and access kind. The `comptime` block inside `launch` then runs on that specialized copy and can see the real arguments of this particular call:

```lila
@sideEffects(Threads)
public fn launch<R>(
    take comptime function: single const ptr @forbidSideEffects(Globals) Invocation<R>
) -> single const ptr LiThreadHandle<R> {
    comptime {
        // 1. Effects: every effect of the job must be permitted by the caller
        let effs := reflect.sideEffects(function)
        var i := 0
        while i < effs.count() {
            let eff := effs[i]
            if not reflect.callerPermitsSideEffect(eff) {
                compileError("thread worker requires side effect '" ++ reflectSideEffectName(eff) ++ "' not permitted by caller")
            }
            i := i + 1
        }
        // 2. Every argument and the return type must be safe to transfer
        let params := reflect.params(function)
        var j := 0
        while j < params.count() {
            checkTypeTransferable(params[j].type(), false, Array<String>())
            j := j + 1
        }
        checkTypeTransferable(reflect.returnType(function), false, Array<String>())
    }
    return __spawnUnchecked(take function)
}
```

1. **Compile time:** the `comptime` block (and the parameter's `@forbidSideEffects(Globals)` contract) rejects the program if any argument, return type, or effect is unsafe to move to another thread. `checkTypeTransferable` (shared with `std.channels`) recursively walks types, rejecting `!Escapable` borrows, standalone `link T`, bare `isolated object`, invocation/handle types, and `Globals`-touching `deinit`s.
2. **Runtime:** once checks pass, the invocation is handed to the real spawner `__spawnUnchecked`, which is private to standard-library modules so user code cannot bypass the checks.

A wrapper that forwards an invocation to `launch` must mark its own parameter `take comptime` too, or the visibility is lost and the call is rejected. See [docs/language/INVOCATIONS_AND_THREADS.md](docs/language/INVOCATIONS_AND_THREADS.md).

---

*LILA 0.0.2 — an early milestone. Expect change.*
