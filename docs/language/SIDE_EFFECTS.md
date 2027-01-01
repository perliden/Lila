# Side Effects, Purity & Pure-Read Conditions

This document specifies LILA's 4-domain side-effect lattice, `@effects(...)`, `@banEffects(...)`, `@effects(Pure)` and `@effects(Contained)`, `deinit` effect behavior, object effect inheritance, and Pure-Read Conditions (Snapshot-First). For documentation/style diagnostics, see [STRICTNESS_LEVELS.md](STRICTNESS_LEVELS.md).

---

## 1. The 4-Domain Effect Lattice

Side effects are represented as a 15-bit `LilaEffectSet` (`UInt16`). Bit 0 is the internal `localMutation` bit so that:

- **`Pure`** is `0` (`[]`).
- **`Contained`** is `{localMutation}` (`1 << 0`).
- Every ambient effect set implicitly includes `localMutation`.

This collapses purity and effect subtyping into a single `actual ⊆ allowed` check.

### Bottom Two Tiers (No Ambient Effects)

- **`Pure`** (`@effects(Pure)`): Zero ambient effects and zero caller-visible mutation.
- **`Contained`** (`@effects(Contained)`): Zero ambient effects, but permits mutating explicit `mut` parameters, `self` (`mutating fn`), `take` parameters, and `single mut ptr` arguments.

Combining `Pure` or `Contained` with any other category is a parse error, except `@effects(<Base>, Adapts)` (an explicit `Pure`/`Contained`/ambient base plus the contextual `Adapts` modifier for generic declarations; see §8).

### Four Orthogonal Ambient Domains

All child effects use **flat spelling** (write `IO.Console`, `Channels.Send`, `Threads`, `Sync.Read`—never `Outside.*` or `Concurrency.*`):

1. **`Outside`** — External world:
   - `IO` (`IO.Console`, `IO.FileSystem`, `IO.Network`)
     - `std.io` output (`print`, `println`, `write`, `writeLine`, `eprint`, `eprintln`, `flush`): `IO.Console` (non-blocking). The value-printing functions are `@effects(IO.Console, Adapts)` and propagate concrete `Formattable.format` effects at monomorphization; `flush` stays `@effects(IO.Console)`.
     - `std.io.readLine`: `IO.Console, Blocking`
     - `std.fs.*`: `IO.FileSystem, Blocking`
   - `Environment` (`std.env.*`)
   - `Time` (`std.time.monotonicNow`, `unixTimestampMs`: `Time`; `std.time.sleep`: `Time, Blocking`)
   - `Random` (`std.random` free functions: `Random`; `Rng` methods: `Contained`)
2. **`Concurrency`** — Cross-thread coordination & shared state:
   - `Channels` (`Channels.Send`, `Channels.Recv`): constructors use `Channels`; blocking ops add `Blocking`. See [CHANNELS.md](CHANNELS.md).
   - `Threads`: `std.threads.launch` uses `Threads`; `std.threads.join` uses `Threads, Blocking`.
   - `Sync` (`Sync.Read`, `Sync.Write`): non-mutating vs. mutating calls on external `sync (const | mut) ptr T` handles. Lock-free `public let` (`Frozen`) reads, reentrant `self.helper()` calls, and copying or dropping a sync handle (including as part of a Copyable containsSync struct/union/container) emit no `Sync` effect—those copies/drops are internal atomic refcount/ARC work classified as effect-free (`Pure`). Only monitor method calls and `Sync`-deinit drops contribute `Sync` effects.
3. **`Blocking`** — Operations that may park, sleep, or block the current thread/task.
4. **`Globals`** — Mutable top-level global memory:
   - `Globals.Read`: reading or read-only borrowing a mutable `var` global, or reading any non-`Frozen` top-level `let` global. (Reading a `Frozen` top-level `let` global is effect-free.)
   - `Globals.Write`: whole-variable reassignment `g := expr` (when `expr` does not read `g`), or mutating through a non-`Frozen` global. Compound read-modify-write (`g.f := v`, `g[i] := v`, `mutating fn` on `g`, `mut g`, `for mut`, `take g`) requires both `Globals.Read` and `Globals.Write` (formatted canonically as `Globals`).

> [!NOTE]
> **Migration Note:** `Globals` replaces the earlier `State` category; writing `State`, `State.Read`, or `State.Write` emits a targeted migration error.

---

## 2. Exact `@effects(Pure)` Rules

Inside `@effects(Pure)`:

- **Forbidden:** Ambient effects, `mut` borrow parameters, `take` parameters, `mutating fn`, mutating parameters/`self`/captures/mutable globals, `take` on external `single ptr` or `Optional<single ptr>`.
- **Permitted:**
  - Local `var` mutation and local heap allocation + local mutation.
  - Read-only access to `mut ptr` fields/targets (provided they are never mutated or taken).
  - **Direct calls to named `@effects(Contained)` helpers/methods/initializers/operators and monomorphized unboxed callables (`Callable` bound to a function item or unboxed closure) whose mutated or taken targets are purely function-local** (no external mutable provenance).
    - Consequently, `for item in localArr.iter()` works inside `@effects(Pure)` when `localArr` is a function-local `var` array, while `for item in paramArr.iter()` fails because `SliceIter` carries external parameter provenance.
  - Local values satisfying `NoDeinit`, or `object`s whose `deinit` has effective effects `⊆ Contained`.
- **Strict / Conservative:**
  - Indirect calls (erased `(P...) -> R` function values, invocations, abstract typespec requirements) stay strict (`actual ⊆ allowed`).
  - `object` `deinit` cannot be `@effects(Pure)` (strictest valid annotation is `@effects(Contained)`), and an unannotated `object` `deinit` inherits its enclosing object's effect bound rather than inferred `usedEffects`.
  - `struct` `deinit` has no `@effects(...)` syntax. A top-level/`where` `struct` `deinit` checks under `allowedEffects = .all`; a local `struct` declared inside a callable inherits that callable's effect bound (so a Sync call inside a local struct deinit in a `@effects(Pure)`/narrow caller may fail at declaration). Its recorded `usedEffects` become `deinitEffects` (exposed via `reflect.deinitSideEffects(T)`), and `struct` `deinit` is conservatively treated as impure by `@effects(Pure)`. Inside `deinit`, `self` has implicit mutable field access (including `self.metrics := ...`, `self.metrics.increment()`, and destructive `take self.slot` on mutable `Optional<T>` fields), while passing `view self`/`mut self`/value/`take self` out remains forbidden.
  - **Drop-site `deinit` effects:** Every owned local or temporary drop — local variables, fresh temporaries (including fresh non-`take` argument temporaries and omitted default-argument temporaries, which are caller-owned and dropped at the end of the enclosing full expression in reverse evaluation order), `_` destructuring discards, whole-target `mut` overwrites (`m := rhs`), rvalue `match` subjects, `take` parameters that may drop unmoved, container overwrites/teardowns, nested fields, generic containers, and objects/structs — computes the aggregate `deinitEffects`/`effectiveDeinitEffects` of the dropped type and requires `deinitEffects ⊆ allowedEffects`. Non-`take` parameters never generate a callee drop site: their drop effects are checked against the caller. Inside `@effects(Pure)`, any ambient-effect `deinit` (including conservatively impure `struct` `deinit` and Sync-deinit drops) fails with `[pureViolation]`. Inside a non-`Pure` narrowed `@effects(...)` caller, dropping a value whose `deinit` requires an effect outside the caller's bound fails with a side-effect error naming the deinit drop (e.g. `dropping local variable 'r' ... whose 'deinit' requires 'IO.Console'`). Sync effects emitted inside `deinit` propagate via `effectiveDeinitEffects` to every drop site (variables, temporaries, `_` discards, nested fields/containers/unions), rejecting drops inside synchronized object methods (`@banEffects(..., Sync)`), Pure-Read Conditions (`@banEffects(Globals.Write, Sync)`), and `@effects(Pure)` (already impure-conservative). Copying/dropping sync handles themselves is effect-free. Locals that are returned or moved out before scope exit are not drop sites in the callee.

```lila
struct Res { id: Int, deinit { println(self.id) } }   // deinitEffects = IO.Console

@effects(Contained)
fn makeRes() -> Res = Res(id: 1)                     // returning a fresh value does not drop it

@effects(Contained)
fn bad() {
    let r := makeRes()                               // rejected: dropping 'r' requires IO.Console, not permitted by Contained
    println(r.id)
}

@effects(IO.Console, Blocking)
fn ok() {
    let r := makeRes()                               // allowed: IO.Console ⊆ allowed effects
    println(r.id)
}
```

---

## 3. Default Permissions & Exact-Allowlist Rule

An explicit `@effects(...)` annotation completely replaces the default.

| Declaration / Context | Unannotated Default | Notes |
| :--- | :--- | :--- |
| Top-level / nested `fn`, methods on `object` / `local object` / `isolated object`, `union` methods | `@banEffects(Globals)` (`Outside, Concurrency, Blocking`) | Forbids `Globals` |
| `object` / `local object` / `isolated object` / `union` headers | `@banEffects(Globals)` | Members inherit unless explicitly narrowed |
| Behavioral `typespec` requirements & unannotated `Callable` / `CallableMut` / `CallableOnce` bounds | **Effect-agnostic** | Checked at monomorphization; explicit annotations are hard contracts |
| Defaulted behavioral `typespec` requirements | Inherits the requirement's annotation; if unannotated, effect-agnostic | An unannotated default's concrete effects are computed per implementor from its direct effects plus requirements it calls; explicit annotations on the requirement are hard contracts for both overrides and the default |
| Plain function pointers `(P...) -> R`, erased closures (`single const ptr (P...) -> R`, `view (P...) -> R`), `Invocation<R>` | `@banEffects(Globals)` | Forbids `Globals`; erased-box captures must satisfy `deinitEffects(field) ⊆ boxEffects` |
| Unboxed closure literals (inline or standalone) | Ceiling `@banEffects(Globals)`; infers minimal `Pure`, `Contained`, or non-`Globals` `usedEffects` | Explicit `@effects(...)` may opt into `Globals`, `Globals.Read`, or `Globals.Write`; exempt from `[missingEffects]` / `[broadEffects]` when unannotated |
| Local argument closures (`map`, `withSlice`, etc.) | Body allows `Outside, Concurrency, Blocking`; infers `Pure`, `Contained`, or narrowed `usedEffects` | Keeps effect-free callbacks pure |
| `where` helpers | Inherits enclosing declaration's bound | May narrow; cannot widen |
| `synchronized object` | `@effects(Contained)` | Hard ceiling `@banEffects(Globals, Blocking, Threads, Sync)`; forbids `Pure` |
| Top-level entry `fn main()` & REPL | All effects (`Outside, Concurrency, Blocking, Globals`) | Explicit annotation restricts `main()` |
| `comptime` functions / blocks / expressions | `@effects(Contained)` | Rejects all ambient effects (`Debug.println` allowed) |

---

**Default methods & effect contracts:** An unannotated default method stays effect-agnostic at the interface. When an implementor inherits it, the body is validated under the implementor's effective effect bound (or the `synchronized object` ceiling), so a `Pure` caller can call a default whose concrete body and called requirements are `Pure`, while an impure requirement behind the same default is rejected only for callers/implementors that require purity. An annotated default (for example `@effects(Pure)`) makes that contract part of the requirement: every override and the inherited body must satisfy it, even if the default is never called. `@effects(<Base>, Adapts)` requirements reached through an inherited default remain lazy and are checked against the concrete specialization. See [docs/language/TYPESPECS_AND_GENERICS.md](TYPESPECS_AND_GENERICS.md#default-implementations).

## 4. Forbidden-Effect Ceilings (`@banEffects(...)`)

`@banEffects(E1, E2, ...)` computes `LilaEffectSet.all - {E1, E2, ...}` (preserving `localMutation`).

- **Allowed positions:**

  1. Behavioral `typespec` method and operator requirements.
  2. `Callable` typespec bounds (including after `&` in intersections) and first-class function types / callback parameters (`cb: @banEffects(Globals.Write) (Int) -> Bool`).
  3. `Invocation<R>` type annotations (`single const ptr @banEffects(Globals) Invocation<Int>`).
  4. Type headers (`object`, `local object`, `isolated object`, `synchronized object`, `union`; on `synchronized object`, the lowered set must exclude `Globals, Blocking, Threads, Sync`).
  5. Top-level entry `fn main()`.
- **Forbidden positions:** Ordinary concrete `fn` (including non-entry `fn main()` and `comptime fn`), `where` helpers, object/union methods, `init`, `deinit`, operators, and concrete closure literals.
- **Validation:** Mutually exclusive with `@effects(...)`. Empty `@banEffects()`, `Pure`, `Contained`, and `none` are parse errors. Subtracting all four ambient domains lowers to `@effects(Contained)` and emits `[redundantEffects]` in `moderate`/`laborious`.

| Built-In Restriction | Equivalent Forbidden-Effect Mask |
| :--- | :--- |
| Unannotated `fn`, `object`, `union`, closures, function types, `Invocation<R>` | `@banEffects(Globals)` |
| Pure-Read Conditions & Short-Circuit RHS | `@banEffects(Globals.Write, Sync)` |
| Active mutable-global Read (`view`) borrow lock | `@banEffects(Globals.Write)` |
| Active mutable-global Exclusive (`mut`) borrow lock | `@banEffects(Globals)` |
| `synchronized object` ceiling | `@banEffects(Globals, Blocking, Threads, Sync)` |
| `std.threads.launch` invocation parameter | `@banEffects(Globals)` |

---

## 5. Canonical Formatting & Object Effect Inheritance

Canonical order: `Pure` or `Contained`; otherwise **`Outside` → `Concurrency` (`Channels`, `Threads`, `Sync`) → `Blocking` → `Globals`**, collapsing complete umbrellas (`IO`, `Outside`, `Channels`, `Sync`, `Concurrency`, `Globals`).

Members declaring effects outside their enclosing object/union bound fail with `[methodExceedsObjectEffects]`.

### Default Parameter Expressions

- Every parameter default expression (`name: Type := defaultExpr`) is checked at declaration time against the callee's effective declared side-effect bound (`@effects(...)`, `@effects(Pure)`, enclosing type `@banEffects(...)`, or unannotated default `@banEffects(Globals)`).
- A `@effects(Pure)` callable's defaults must be `Pure`; a `@effects(Contained)` callable's defaults must satisfy `Contained`; a `@effects(Time)` callable may default `atMs: Int := std.time.unixTimestampMs()`.
- At each call site omitting a defaulted parameter, the default expression's effects are also checked against the caller's permitted effects.

---

## 6. Pure-Read Conditions & Short-Circuit RHS (Snapshot-First)

To prevent partial-move, conditional-mutation, and lock-ordering / TOCTOU bugs, LILA enforces **Pure-Read Condition** rules (equivalent mask `@banEffects(Globals.Write, Sync)`) in four positions:

1. Every `if` condition.
2. Every `else if` condition.
3. Every `match` arm boolean `if` guard.
4. The RHS of short-circuiting `and` and `or` in **any** expression position (outside `if`/`else if`/`match` guards, the leftmost LHS evaluates unconditionally and is unrestricted; `while cond` is unrestricted on its top-level LHS; `xor` is eager and unrestricted).

### Forbidden in Pure-Read Conditions

- `take` moves or destructive extractions (including closure `[take x]` captures, `take` on named `!Copyable` values, calling consuming `take fn` on a `!Copyable` receiver, `std.threads.join(take h)`, `oneshot.send(take tx, ...)`, `oneshot.recv(take rx)`).
- `mut` borrow arguments and passing borrow-only mutable locals (`mut U`, `local MutSlice<T>`, `MutSliceIter<T>`) by value under Exclusive reborrow.
- `mutating fn` calls (including `sync mut ptr T`, `Iterator.next()`, channel `send`/`trySend`/`recv`/`tryRecv`, and generic typespec requirements), plus `MpmcSender.clone()`, `MpmcReceiver.clone()`, and `MpscSender.clone()` (which mutate endpoint refcounts and allocate a fresh `single mut ptr`).
- Calls whose effective effects include `Globals.Write` or `Globals`.
- **Fresh temporary deinit effects in Pure-Read Conditions:** A fresh `!Copyable` rvalue passed to a non-`take` parameter is caller-owned; if its `effectiveDeinitEffects` violates the Pure-Read Condition mask (`@banEffects(Globals.Write, Sync)`), the call is rejected at the caller's drop site (e.g. `if cond and check(Res())` where `Res.deinit` writes a global, or dropping a temporary whose `effectiveDeinitEffects` includes `Sync`). Passing a fresh rvalue directly to a `take` parameter is owned by the callee and checked against the callee's effect bound. A fresh Copyable containsSync temporary with no deinit effect may be constructed/dropped when construction itself is Pure; a `Sync`-deinit temporary is rejected at the drop site.
- **Snapshot-First & field-projection carve-out for containsSync values:** Forbidden are passing a containsSync struct/union (or sync handle/container holding one) as a call argument, as a closure capture initializer **value** (`[ctx]`, `[ctx.metrics]`), as a method receiver (user `fn`/`take fn`/custom operator), copying a sync handle itself, calling any monitor method through a field (`if ctx.metrics.get() > 0`), `take`, and dropping a temporary whose `effectiveDeinitEffects` includes `Sync`. Also included: all monitor-locking calls on external `sync (const | mut) ptr T` handles (both mutating and non-mutating), calling higher-order callback methods on sync-bearing containers (`optCounter.filter(...)`, `Optional.filter`, any callback slot forming `view T`/`mut T` of a containsSync payload), and calling consuming `take fn` methods on `Optional<sync ...>` / `Optional<AppContext>` / `Result<MixedCtx, E>` (even though `sync` handles are `Copyable`). Custom operators with Copyable containsSync operands are rejected under Snapshot-First.

### Permitted in Pure-Read Conditions

- Reads, comparisons, indexing, slicing, and `view` borrows of non-sync values.
- **Field-projection carve-out:** Reading a non-sync field (`if ctx.env == "prod"`, `if arr[0].env == "prod"`, including via a copyable value chain) is permitted. Lock-free `public let` (`Frozen`) field reads through a sync field (`if ctx.metrics.limit > 0`, `if arr[0].metrics.limit > 0`) are permitted **only when the final read is a lock-free `Frozen` field**; `ctx.metrics` itself is not a valid capture/pass. Unboxed closure capture of a permitted non-sync projection (`[ctx.env]`, `[ctx.metrics.limit]`) yields a non-sync closure and is permitted; `[ctx]`/`[ctx.metrics]` are containsSync captures and rejected.
- Non-callback container metadata and tag reads (`count()`, `isEmpty()`, `isSome()`, `isNone()`, `isOk()`, `isErr()`), plus `std.channels` result-union tag predicates (`isSent()`, `isDisconnected()`, `isFull()`, `isValue()`, `isClosed()`, `isEmpty()`) even for containsSync payloads.
- Non-mutating `self.<method>()` calls inside a `synchronized object`'s own method (where `self`'s monitor is already held).
- Channel `isClosed()` and pure result-union predicates (`isSent()`, `isValue()`, etc.). (`MpmcSender.clone()`, `MpmcReceiver.clone()`, and `MpscSender.clone()` are forbidden.)
- `@effects(Globals.Read)` helpers, non-mutating/non-`take` `Outside`, `Threads`, and `Blocking` calls (for example, `std.io.readLine()` and `std.time.sleep(...)` are allowed by the effect mask because neither `Blocking`, `Outside`, nor `Threads` is in `@banEffects(Globals.Write, Sync)`).
- `Debug.println(...)`, `fmt"..."` whose slots and resolved formatter bodies satisfy all Pure-Read rules (including local-safe `StringBuilder` helpers), and local `var` mutations strictly inside a closure literal defined within the condition. `fmt"{counter.get()}"`, sync-bearing receivers/formatters (Snapshot-First), `Globals.Write`/`Sync` formatter effects, `mut` call arguments, and `take` slots are rejected.
- **Omitted default arguments:** When a call inside a Pure-Read Condition omits a defaulted parameter, the omitted default expression must also satisfy all Pure-Read rules (forbidding `take`, `mut`, `mutating fn`, `Globals.Write`, and `Sync`).

---

## 7. `Debug.println(value)`

Built-in debug-only helper available without imports:

- Writes to `stderr` in debug builds (default / `--debug`) and prints at compile time during `comptime` evaluation.
- Bypasses effect, purity, monitor, Pure-Read Condition, and `comptime` restrictions for the `Debug.println` call itself, while still type-, borrow-, and effect-checking its argument under the enclosing context.
- Contributes zero effects to inferred effect sets in debug builds.
- In release builds (`-O` / `--release`), emits `[debugPrintInRelease]` and strips the entire call (including its argument expression) to a no-op after static checking.

---

Static function declarations use the same effect rules as free functions; they do not acquire a receiver's effects. Static constants are initialized once at program startup (per concrete generic instantiation) and their initializer effects are validated once at declaration (a `@effects(Pure)` owner requires a pure initializer); reading a static constant is `Pure` and does not charge constructor or initialization effects to the read site. See [STATIC_MEMBERS.md](STATIC_MEMBERS.md).

## 8. Adaptive Generic Side Effects (`@effects(<Base>, Adapts)`)

Generic wrappers around effect-agnostic `Callable` bounds or behavioral typespec requirements (`Comparable`, `Iterator`, `Equatable`, user typespecs) can declare an explicit base effect set plus the contextual `Adapts` modifier:

```lila
@effects(Pure, Adapts)
fn min<T: Comparable>(a: T, b: T) -> T {
    if a.compare(b) <= 0 { return a }
    return b
}

@effects(Contained, Adapts)
fn countItems<T, I: Iterator<T>>(it: mut I) -> Int {
    var n := 0
    for _ in it { n := n + 1 }
    return n
}
```

* **Syntax & positions:** `Adapts` is contextual only inside `@effects(...)`/`@banEffects(...)` (never reserved elsewhere). Bare `@effects(Adapts)` and `@effects(Pure, IO.Console, Adapts)`/`@effects(Contained, Time, Adapts)` are `invalidAnnotation` errors; `Adapts` inside `@banEffects(...)` is also rejected. Valid positions: generic top-level/nested `fn`, generic `where` helpers declaring their own type parameter, methods/`fn init`/operators on generic `object`/`local object`/`isolated object`/`union` declarations, and Tier 1 generic instance methods on those owners (whether or not the owner itself is generic; see [GENERIC_METHODS.md](GENERIC_METHODS.md)). Forbidden on non-generic declarations, `fn main()`, `deinit`, `comptime fn`, `synchronized object` members, type headers, typespec requirements, function types, `Invocation<R>`, `Callable` bounds, and closures. Canonical formatting is `<CanonicalBase>, Adapts`.
* **Base vs. specialization:** `<Base>` is the exact effect allowance of the declaration's own non-deferred body. At declaration time all non-deferred operations are checked strictly against `<Base>` (Pure structural rules still apply to `Pure` base). Only the effect-allowance check for four exhaustive adapting categories defers to monomorphization: (1) generic `Callable` invocations (including `__pipeCallSinkGuarded<T,F>`) and callback intrinsics, (2) behavioral typespec requirement method/operator dispatches (including Tier 2 generic method requirements), (3) nested Adapts calls with open type arguments, and (4) T-dependent generic drop-site `deinit` effects. Concrete called Adapts specializations with fully concrete type arguments are ordinary concrete calls.
* **Non-`take` parameters are not adapting drop sites:** A plain non-`take` parameter `x: T` never owns its argument and never drops it; accepting a fresh `!Copyable` temporary with effectful `deinit` does not require `Adapts`, and the zero-adapting-operation `[redundantEffects]` warning does not count non-`take` `x: T` as an adapting drop site. Owned `take x: T` parameters that may drop unmoved inside the callee remain Adapting Category 4 drop sites.
* **Specialization summary:** Each concrete specialization computes `effectiveEffects`, `isPure`, signature-conservative plus actual `mutatedParamIndices`/`mutatesSelf` (for Pure local-target gating), and actual `bodyMutatedParamIndices`/`bodyMutatesSelf` (for Pure-Read Conditions). Ambient effects union `<Base>` ambient bits and all propagated adapted ambient effects. With no ambient effects, a `Pure` base remains `Pure` only when every propagated callee is Pure or `Contained` with no external mutated/taken targets and every dropped generic value satisfies pure-deinit; otherwise it specializes to `Contained`. A `Contained` base stays `Contained`. Nested Adapts callees rebase their parameter/self mutation provenance onto actual caller arguments; read-only external views do not mark mutation. Direct self-recursion contributes identity and mutual recursion uses a least fixed point.
* **Pure-deinit:** Reuses the existing `satisfiesPureDeinit` rules verbatim (no global tightening): `NoDeinit` types, objects with `deinit` effects `⊆ Contained` and pure fields, recursively pure composites/containers, `Invocation<R>` with effects `⊆ Contained` (captured arguments checked separately at construction). `struct`/`local struct` with `deinit` are conservatively impure in Pure.
* **`fmt"..."` and `Formattable`:** Interpolated expressions are checked before lowering. A `fmt"..."` is `Pure` when every slot expression and resolved `.format(mut __sb)` call is `Pure` or local-safe `Contained`. Compiler-internal `StringBuilder` locals in `std.string` formatting helpers are local-safe state and do not trigger Pure-Read Condition or `@effects(Pure)` rejections. `Formattable.format` is an unannotated effect-agnostic behavioral requirement: `@effects(Contained)` formatters work inside `@effects(Pure)` callers when their mutation targets the local `out` builder; effectful formatters propagate through `@effects(<Base>, Adapts)` (Category 2 dispatch). Inside Pure-Read Conditions (`@banEffects(Globals.Write, Sync)`), slots must themselves satisfy Pure-Read rules (no `take`, no `mut` call arguments/mutating calls, no `Globals.Write`/`Sync` effects, Snapshot-First for sync-bearing receivers). `Debug.println` stays structural and does not invoke custom `Formattable.format`.
* **Generic wrapper deinit split:** Dropping `Box<T>` runs `Box.deinit`'s explicit body under its own fixed declared/inherited bound, then structurally drops fields. Structural `T` field teardown is allowed even when `Box.deinit` is `Contained` and `T` needs `IO.Console`; `effectiveDeinitEffects(Box<LoggingId>)` includes `IO.Console` while shallow `reflect.deinitSideEffects(Box<LoggingId>)` reports only `deinit`'s direct effects. Inside an Adapts body, concrete T-independent `Box.deinit` effects are checked against `<Base>` at declaration time; T-dependent inner effects propagate at monomorphization.
* **Consuming range (`MoveSlice<T>`) effects:** `MoveSlice<T>` uses a `@banEffects(Globals)` header with an explicit `@effects(Contained) deinit`, so shallow `reflect.deinitSideEffects(MoveSlice<T>)` reports `[Contained]` while drop sites propagate `effectiveDeinitEffects(T)`. `takeMove` is `@effects(Contained)`; `splitAt`, `splitBalanced`, and `consumeEachView` are `@effects(Contained, Adapts)` so element cleanup/callback effects specialize in the caller's bound. Dropping or splitting an ambient-`deinit` `MoveSlice<T>` under a narrower bound or `Pure` is rejected; local `Pure` operations on Pure-ownable elements are permitted. See [MOVE_SLICES.md](MOVE_SLICES.md).
* **Caller rules:** A specialization is checked at the call site with existing rules: `Pure` callers allow `Pure` or `Contained` specializations whose mutated/taken targets map to caller-local roots (matching `isContainedDirectCallLocalSafe`); Pure-Read Conditions additionally reject any specialization with actual mutated parameters/self (internal local mutations remain allowed); `comptime` requires `⊆ Contained`; normal callers require `effectiveEffects ⊆ callerAllowedEffects` plus existing global borrow locks and synchronized-object ceilings. No new Pure sync/channel restriction is added.
* **Lazy headers and hard contracts:** Enclosing generic object/union header violations for Adapts members fail lazily on first member invocation/construction/reference (`[methodExceedsObjectEffects]`), not merely when naming or constructing the type. For an explicitly annotated typespec requirement, `<Base>` must satisfy `reqEffects` at implements time and any concrete specialization exceeding it fails lazily on contract use; instantiating a generic whose bound requires that explicit contract with a violating specialization rejects immediately at instantiation. This includes Tier 2 generic method requirements: a generic `@effects(<Base>, Adapts)` implementing method is checked against each explicit requirement contract when that method specialization is created.
* **Function items, invocations & reflection:** Instantiated Adapts function items and coerced function values carry specialized effects and derive `Frozen` from them (`min<Int>` Frozen, `min<LoggingId>` with `IO.Console` not Frozen). `invocation f<T>(...)` stamps the specialization effects immediately (omitted default expressions are checked against the caller and never widen the stamped effects). `reflect.sideEffects`/`hasSideEffect`/`isPure` report specialized/stamped effects; `reflect.annotations` still reports only `"effects"`. Inside an Adapts body, `std.threads.launch` checks effects against the enclosing specialization's summary.
* **Closures & defaults:** Closure literal bodies inside an Adapts body inherit the deferral context; constructing/returning a closure does not widen the enclosing specialization, while invoking it contributes its concrete specialized `__call` effects. Explicit closure annotations remain hard contracts. Adapting operations in omitted default expressions are excluded from the callee summary and checked against the caller only when the default is omitted.
* **Strictness:** `@effects(<Base>, Adapts)` satisfies `[missingEffects]`. `[broadEffects]` is re-enabled on `Outside`/`Concurrency` umbrella bases against non-deferred body usage only. `[redundantEffects]` covers duplicate `Adapts`, duplicate/subsumed base entries, and a template-level zero-adapting-operation warning (counting closure bodies, suppressed whenever any `comptime if`/`comptime match` branch can adapt, and excluding drops statically proven `NoDeinit`).
