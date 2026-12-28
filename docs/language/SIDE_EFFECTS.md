# Side Effects, Purity & Pure-Read Conditions

This document specifies LILA's 4-domain side-effect lattice, `@sideEffects(...)`, `@forbidSideEffects(...)`, `@sideEffects(Pure)` and `@sideEffects(Contained)`, `deinit` effect behavior, object effect inheritance, and Pure-Read Conditions (Snapshot-First). For documentation/style diagnostics, see [STRICTNESS_LEVELS.md](STRICTNESS_LEVELS.md).

---

## 1. The 4-Domain Effect Lattice

Side effects are represented as a 15-bit `SideEffectSet` (`UInt16`). Bit 0 is the internal `localMutation` bit so that:

- **`Pure`** is `0` (`[]`).
- **`Contained`** is `{localMutation}` (`1 << 0`).
- Every ambient effect set implicitly includes `localMutation`.

This collapses purity and effect subtyping into a single `actual ⊆ allowed` check.

### Bottom Two Tiers (No Ambient Effects)

- **`Pure`** (`@sideEffects(Pure)`): Zero ambient effects and zero caller-visible mutation.
- **`Contained`** (`@sideEffects(Contained)`): Zero ambient effects, but permits mutating explicit `mut` parameters, `self` (`mutating fn`), `take` parameters, and `single mut ptr` arguments.

Combining `Pure` or `Contained` with any other category is a parse error.

### Four Orthogonal Ambient Domains

All child effects use **flat spelling** (write `IO.Console`, `Channels.Send`, `Threads`, `Sync.Read`—never `Outside.*` or `Concurrency.*`):

1. **`Outside`** — External world:
   - `IO` (`IO.Console`, `IO.FileSystem`, `IO.Network`)
     - `std.io` output (`print`, `println`, `write`, `writeLine`, `eprint`, `eprintln`, `flush`): `IO.Console` (non-blocking)
     - `std.io.readLine`: `IO.Console, Blocking`
     - `std.fs.*`: `IO.FileSystem, Blocking`
   - `Environment` (`std.env.*`)
   - `Time` (`std.time.monotonicNow`, `unixTimestampMs`: `Time`; `std.time.sleep`: `Time, Blocking`)
   - `Random` (`std.random` free functions: `Random`; `Rng` methods: `Contained`)
2. **`Concurrency`** — Cross-thread coordination & shared state:
   - `Channels` (`Channels.Send`, `Channels.Recv`): constructors use `Channels`; blocking ops add `Blocking`. See [CHANNELS.md](CHANNELS.md).
   - `Threads`: `std.threads.launch` uses `Threads`; `std.threads.join` uses `Threads, Blocking`.
   - `Sync` (`Sync.Read`, `Sync.Write`): non-mutating vs. mutating calls on external `sync (const | mut) ptr T` handles. Lock-free `public let` (`Frozen`) reads and reentrant `self.helper()` calls emit no `Sync` effect.
3. **`Blocking`** — Operations that may park, sleep, or block the current thread/task.
4. **`Globals`** — Mutable top-level global memory:
   - `Globals.Read`: reading or read-only borrowing a mutable `var` global, or reading any non-`Frozen` top-level `let` global. (Reading a `Frozen` top-level `let` global is effect-free.)
   - `Globals.Write`: whole-variable reassignment `g := expr` (when `expr` does not read `g`), or mutating through a non-`Frozen` global. Compound read-modify-write (`g.f := v`, `g[i] := v`, `mutating fn` on `g`, `mut g`, `for mut`, `take g`) requires both `Globals.Read` and `Globals.Write` (formatted canonically as `Globals`).

> [!NOTE]
> **Migration Note:** `Globals` replaces the earlier `State` category; writing `State`, `State.Read`, or `State.Write` emits a targeted migration error.

---

## 2. Exact `@sideEffects(Pure)` Rules

Inside `@sideEffects(Pure)`:

- **Forbidden:** Ambient effects, `mut` borrow parameters, `take` parameters, `mutating fn`, mutating parameters/`self`/captures/mutable globals, `take` on external `single ptr` or `Optional<single ptr>`.
- **Permitted:**
  - Local `var` mutation and local heap allocation + local mutation.
  - Read-only access to `mut ptr` fields/targets (provided they are never mutated or taken).
  - **Direct calls to named `@sideEffects(Contained)` helpers/methods/initializers/operators and monomorphized unboxed callables (`Callable` bound to a function item or unboxed closure) whose mutated or taken targets are purely function-local** (no external mutable provenance).
    - Consequently, `for item in localArr.iter()` works inside `@sideEffects(Pure)` when `localArr` is a function-local `var` array, while `for item in paramArr.iter()` fails because `SliceIter` carries external parameter provenance.
  - Local values satisfying `NoDeinit`, or `object`s whose `deinit` has effective effects `⊆ Contained`.
- **Strict / Conservative:**
  - Indirect calls (erased `(P...) -> R` function values, invocations, abstract typespec requirements) stay strict (`actual ⊆ allowed`).
  - `object` `deinit` cannot be `@sideEffects(Pure)` (strictest valid annotation is `@sideEffects(Contained)`), and an unannotated `object` `deinit` inherits its enclosing object's effect bound rather than inferred `usedEffects`.
  - `struct` `deinit` has no `@sideEffects(...)` syntax. A top-level `struct` `deinit` checks under `allowedEffects = .all`; a local `struct` declared inside a callable inherits that callable's effect bound. Its recorded `usedEffects` become `deinitEffects` (exposed via `reflect.deinitSideEffects(T)`), and `struct` `deinit` is conservatively treated as impure by `@sideEffects(Pure)`.
  - **Drop-site `deinit` effects:** Every owned local or temporary drop — local variables, fresh temporaries, `_` destructuring discards, whole-target `mut` overwrites (`m := rhs`), rvalue `match` subjects, `take` parameters that may drop unmoved, nested fields, generic containers, and objects/structs — computes the aggregate `deinitEffects` of the dropped type and requires `deinitEffects ⊆ allowedEffects`. Inside `@sideEffects(Pure)`, any ambient-effect `deinit` (including conservatively impure `struct` `deinit`) fails with `[pureViolation]`. Inside a non-`Pure` narrowed `@sideEffects(...)` caller, dropping a value whose `deinit` requires an effect outside the caller's bound fails with a side-effect error naming the deinit drop (e.g. `dropping local variable 'r' ... whose 'deinit' requires 'IO.Console'`). Locals that are returned or moved out before scope exit are not drop sites in the callee.

```lila
struct Res { id: Int, deinit { println(self.id) } }   // deinitEffects = IO.Console

@sideEffects(Contained)
fn makeRes() -> Res = Res(id: 1)                     // returning a fresh value does not drop it

@sideEffects(Contained)
fn bad() {
    let r := makeRes()                               // rejected: dropping 'r' requires IO.Console, not permitted by Contained
    println(r.id)
}

@sideEffects(IO.Console, Blocking)
fn ok() {
    let r := makeRes()                               // allowed: IO.Console ⊆ allowed effects
    println(r.id)
}
```

---

## 3. Default Permissions & Exact-Allowlist Rule

An explicit `@sideEffects(...)` annotation completely replaces the default.

| Declaration / Context | Unannotated Default | Notes |
| :--- | :--- | :--- |
| Top-level / nested `fn`, methods on `object` / `local object` / `isolated object`, `union` methods | `@forbidSideEffects(Globals)` (`Outside, Concurrency, Blocking`) | Forbids `Globals` |
| `object` / `local object` / `isolated object` / `union` headers | `@forbidSideEffects(Globals)` | Members inherit unless explicitly narrowed |
| Behavioral `typespec` requirements & unannotated `Callable` bounds | **Effect-agnostic** | Checked at monomorphization; explicit annotations are hard contracts |
| Function types, `Invocation<R>`, erased standalone closures | `@forbidSideEffects(Globals)` | Forbids `Globals` |
| Unboxed closure literals (inline or standalone) | Ceiling `@forbidSideEffects(Globals)`; infers minimal `Pure`, `Contained`, or non-`Globals` `usedEffects` | Explicit `@sideEffects(...)` may opt into `Globals`, `Globals.Read`, or `Globals.Write`; exempt from `[missingSideEffects]` / `[broadSideEffects]` when unannotated |
| Local argument closures (`map`, `withSlice`, etc.) | Body allows `Outside, Concurrency, Blocking`; infers `Pure`, `Contained`, or narrowed `usedEffects` | Keeps effect-free callbacks pure |
| `where` helpers | Inherits enclosing declaration's bound | May narrow; cannot widen |
| `synchronized object` | `@sideEffects(Contained)` | Hard ceiling `@forbidSideEffects(Globals, Blocking, Threads, Sync)`; forbids `Pure` |
| Top-level entry `fn main()` & REPL | All effects (`Outside, Concurrency, Blocking, Globals`) | Explicit annotation restricts `main()` |
| `comptime` functions / blocks / expressions | `@sideEffects(Contained)` | Rejects all ambient effects (`Debug.println` allowed) |

---

## 4. Forbidden-Effect Ceilings (`@forbidSideEffects(...)`)

`@forbidSideEffects(E1, E2, ...)` computes `SideEffectSet.all - {E1, E2, ...}` (preserving `localMutation`).

- **Allowed positions:**
  1. Behavioral `typespec` method and operator requirements.
  2. `Callable` typespec bounds (including after `&` in intersections) and first-class function types / callback parameters (`cb: @forbidSideEffects(Globals.Write) (Int) -> Bool`).
  3. `Invocation<R>` type annotations (`single const ptr @forbidSideEffects(Globals) Invocation<Int>`).
  4. Type headers (`object`, `local object`, `isolated object`, `synchronized object`, `union`; on `synchronized object`, the lowered set must exclude `Globals, Blocking, Threads, Sync`).
  5. Top-level entry `fn main()`.
- **Forbidden positions:** Ordinary concrete `fn` (including non-entry `fn main()` and `comptime fn`), `where` helpers, object/union methods, `init`, `deinit`, operators, and concrete closure literals.
- **Validation:** Mutually exclusive with `@sideEffects(...)`. Empty `@forbidSideEffects()`, `Pure`, `Contained`, and `none` are parse errors. Subtracting all four ambient domains lowers to `@sideEffects(Contained)` and emits `[redundantSideEffects]` in `moderate`/`laborious`.

| Built-In Restriction | Equivalent Forbidden-Effect Mask |
| :--- | :--- |
| Unannotated `fn`, `object`, `union`, closures, function types, `Invocation<R>` | `@forbidSideEffects(Globals)` |
| Pure-Read Conditions & Short-Circuit RHS | `@forbidSideEffects(Globals.Write, Sync)` |
| Active mutable-global Read (`view`) borrow lock | `@forbidSideEffects(Globals.Write)` |
| Active mutable-global Exclusive (`mut`) borrow lock | `@forbidSideEffects(Globals)` |
| `synchronized object` ceiling | `@forbidSideEffects(Globals, Blocking, Threads, Sync)` |
| `std.threads.launch` invocation parameter | `@forbidSideEffects(Globals)` |

---

## 5. Canonical Formatting & Object Effect Inheritance

Canonical order: `Pure` or `Contained`; otherwise **`Outside` → `Concurrency` (`Channels`, `Threads`, `Sync`) → `Blocking` → `Globals`**, collapsing complete umbrellas (`IO`, `Outside`, `Channels`, `Sync`, `Concurrency`, `Globals`).

Members declaring effects outside their enclosing object/union bound fail with `[methodExceedsObjectEffects]`.

### Default Parameter Expressions

- Every parameter default expression (`name: Type := defaultExpr`) is checked at declaration time against the callee's effective declared side-effect bound (`@sideEffects(...)`, `@sideEffects(Pure)`, enclosing type `@forbidSideEffects(...)`, or unannotated default `@forbidSideEffects(Globals)`).
- A `@sideEffects(Pure)` callable's defaults must be `Pure`; a `@sideEffects(Contained)` callable's defaults must satisfy `Contained`; a `@sideEffects(Time)` callable may default `atMs: Int := std.time.unixTimestampMs()`.
- At each call site omitting a defaulted parameter, the default expression's effects are also checked against the caller's permitted effects.

---

## 6. Pure-Read Conditions & Short-Circuit RHS (Snapshot-First)

To prevent partial-move, conditional-mutation, and lock-ordering / TOCTOU bugs, LILA enforces **Pure-Read Condition** rules (equivalent mask `@forbidSideEffects(Globals.Write, Sync)`) in four positions:

1. Every `if` condition.
2. Every `else if` condition.
3. Every `match` arm boolean `if` guard.
4. The RHS of short-circuiting `and` and `or` in **any** expression position (outside `if`/`else if`/`match` guards, the leftmost LHS evaluates unconditionally and is unrestricted; `while cond` is unrestricted on its top-level LHS; `xor` is eager and unrestricted).

### Forbidden in Pure-Read Conditions

- `take` moves or destructive extractions (including closure `[take x]` captures, `take` on named `!Copyable` values, calling consuming `take fn` on a `!Copyable` receiver, `std.threads.join(take h)`, `oneshot.send(take tx, ...)`, `oneshot.recv(take rx)`).
- `mut` borrow arguments and passing borrow-only mutable locals (`mut U`, `local MutSlice<T>`, `MutSliceIter<T>`) by value under Exclusive reborrow.
- `mutating fn` calls (including `sync mut ptr T`, `Iterator.next()`, channel `send`/`trySend`/`recv`/`tryRecv`, and generic typespec requirements), plus `MpmcSender.clone()`, `MpmcReceiver.clone()`, and `MpscSender.clone()` (which mutate endpoint refcounts and allocate a fresh `single mut ptr`).
- Calls whose effective effects include `Globals.Write` or `Globals`.
- **Snapshot-First for `synchronized object`:** All monitor-locking calls on external `sync (const | mut) ptr T` handles (both mutating and non-mutating), passing `sync (const | mut) ptr T` (or built-in containers holding it) as an argument or closure capture initializer, calling higher-order callback methods on built-in containers holding `sync (const | mut) ptr T` (e.g., `optCounter.filter(...)`), and calling consuming `take fn` methods on `Optional<sync (const | mut) ptr C>` or `Result<sync (const | mut) ptr C, E>` (even though `sync` handles are `Copyable`).

### Permitted in Pure-Read Conditions

- Reads, comparisons, indexing, slicing, and `view` borrows.
- Lock-free `public let` (`Frozen`) field reads on `sync (const | mut) ptr T`.
- Non-callback container metadata reads (`count()`, `isEmpty()`, `isSome()`, `isNone()`, `isOk()`, `isErr()`).
- Non-mutating `self.<method>()` calls inside a `synchronized object`'s own method (where `self`'s monitor is already held).
- Channel `isClosed()` and pure result-union predicates (`isSent()`, `isValue()`, etc.). (`MpmcSender.clone()`, `MpmcReceiver.clone()`, and `MpscSender.clone()` are forbidden.)
- `@sideEffects(Globals.Read)` helpers, non-mutating/non-`take` `Outside`, `Threads`, and `Blocking` calls (for example, `std.io.readLine()` and `std.time.sleep(...)` are allowed by the effect mask because neither `Blocking`, `Outside`, nor `Threads` is in `@forbidSideEffects(Globals.Write, Sync)`).
- `Debug.println(...)`, and local `var` mutations strictly inside a closure literal defined within the condition.
- **Omitted default arguments:** When a call inside a Pure-Read Condition omits a defaulted parameter, the omitted default expression must also satisfy all Pure-Read rules (forbidding `take`, `mut`, `mutating fn`, `Globals.Write`, and `Sync`).

---

## 7. `Debug.println(value)`

Built-in debug-only helper available without imports:

- Writes to `stderr` in debug builds (default / `--debug`) and prints at compile time during `comptime` evaluation.
- Bypasses effect, purity, monitor, Pure-Read Condition, and `comptime` restrictions for the `Debug.println` call itself, while still type-, borrow-, and effect-checking its argument under the enclosing context.
- Contributes zero effects to inferred effect sets in debug builds.
- In release builds (`-O` / `--release`), emits `[debugPrintInRelease]` and strips the entire call (including its argument expression) to a no-op after static checking.
