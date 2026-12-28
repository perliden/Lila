# LILA Unboxed Struct Closures & `Callable` Typespecs Specification (v1)

**Status:** Implemented (2026-12-27)
**Prerequisites:** LILA Generalized Whole-Value `take` & Consuming Methods (`take fn`) Specification
**Goal:** Introduce zero-allocation, inlined, type-preserving unboxed closures and named function items via a built-in `Callable` typespec; close the erased-closure concurrency loophole in `Frozen`, `std/internal/transfer.lila`, and `std/parallel/parallel.lila`; and unlock ergonomic inline captures across `std.parallel` Layer 2, `std.parallel.pipe`, `std.parallel.offload`, and `std.threads.launch` with minimal LilaIR, LilaVM, and C backend changes.

---

## v1 Scope Guardrails & Explicit Exclusions

- **Additive & backward-compatible:** Existing erased function types (`(P...) -> R`, `single const ptr (P...) -> R`, `view (P...) -> R`) remain intact for heterogeneous collections (`Array<(Int) -> Int>`) and existing synchronous stdlib APIs.
- **Multi-call `Callable` only:** Captured fields are immutable `private let` fields inside a non-mutating `fn __call`. Call-once `CallableOnce` (`take fn __call` consuming captures inside the body) and mutable `CallableMut` (`mutating fn __call` / `[mut x]` captures) are deferred to v2.
- **Frontend struct desugaring:** Unboxed closures lower to anonymous struct types with a static `__call` method prior to LilaIR, reusing existing monomorphization, drop flags, `Frozen`, `local`, `NoDeinit`, `comptime`, LilaVM, and C codegen machinery.
- **Explicitly Out of Scope for v1:** `CallableOnce`, `CallableMut`, capturing bare `mut T` or `[mut x]`, `[take x]` on `!Escapable` locals, capturing `synchronized object` / `sync (const | mut) ptr` (and containers holding it), `!Escapable` return types `R` on `Callable`, `Callable` inside typespec unions (`|`), and direct `invocation closure(...)` target syntax.

---

## 1. The Built-In `Callable` Typespec

`Callable` is a sealed, compiler-derived behavioral typespec (alongside `Escapable`, `Copyable`, `NoDeinit`, and `Frozen`) that reuses LILA's function-signature grammar inside generic bounds and typespec intersection aliases:

```text
[@sideEffects(...) | @forbidSideEffects(...)] Callable(P1, P2, ...) -> R
```

- **Explicit return type required:** `-> R` is always required (including `-> Void`), matching first-class function types `(P...) -> R`.
- **Valid positions & sealing:**
  - Valid in generic parameter bounds (`<F: ...>`, `<local? F: ...>`), typespec intersection compositions (`typespec BatchFn<In, Out> = @sideEffects(Contained) Callable(take In) -> Out & Frozen`), and associated type constraints.
  - Any term in an `&` intersection bound may carry a leading `@sideEffects(...)` or `@forbidSideEffects(...)` before `Callable` (e.g., `F: Frozen & @sideEffects(Contained) Callable(In) -> Out`).
  - Sealed: User declarations cannot write `implements Callable(...) -> ...`.
  - No typespec unions (`|`): `Callable` is disallowed inside `|` union typespec bounds in v1.
- **Locality & return-type constraints:**
  - `Callable` is orthogonal to `Escapable`: unannotated `<F: Callable(...)>` implicitly requires `F: Escapable`; `<local? F: Callable(...)>` accepts both escapable and `!Escapable` (local) callables.
  - In v1, the return type `R` must satisfy `Escapable` (`!Escapable` returns from `Callable` are rejected until higher-order `@lifetime` exists). Parameter slots `Pi` may be `!Escapable` (`view T`, `mut T`, `local Slice<T>`, `<local? P>`).
- **Parameter passing modes, labels & generic `take P` compatibility:**
  - Each parameter slot `Pi` accepts by-value `T`, `take T`, `view T`, or `mut T`, matching first-class function types under Generalized `take`. Parameters are strictly positional (no labels or defaults inside `Callable` bounds); passing a named function with defaulted parameters matches its full-arity signature.
  - Generic `Callable(take P)` instantiation rule: Because declaring `take` on a concretely `Copyable` parameter is a compile error (Generalized `take` §2.2):
    - When a generic parameter `P` in `Callable(take P)` instantiates to a `Copyable` type (`Int`, `Float64`, `String`, `Frozen` struct), `Callable(take P)` accepts concrete callables whose parameter is by-value `P` (e.g., `fn double(x: Int) -> Int`).
    - When `P` instantiates to a `!Copyable` type (`Graph`, `WorkItem`, `single mut ptr U`), `Callable(take P)` requires `take P` (plus backward-compatible bare `(single (const | mut) ptr U)` per Generalized `take` §2.4).
    - Calling `f(take elem)` inside a generic body follows Generalized `take` §2.2 (moving when `P` is `!Copyable` and copying when `P` is `Copyable`).
  - `Callable(P)` (without `take`) matches by-value/auto-borrowed `P` (and backward-compatible `take single (const | mut) ptr U` when `P` is `single (const | mut) ptr U`).
- **Effect contracts & composition (`&`):**
  - Annotated (`@sideEffects(Pure)`, `@sideEffects(Contained)`, `@sideEffects(...)`, `@forbidSideEffects(...)`): hard contract verified at instantiation (`concreteEffects ⊆ reqEffects`, plus purity when `Pure`).
  - Unannotated (`Callable(P...) -> R`): effect-agnostic, matching LILA's behavioral typespecs (`LANGUAGE_REFERENCE.md` §10–§11). Calls to `f(...)` are deferred parametrically and verified at monomorphization against the caller's allowed effects, `@sideEffects(Pure)` local-target rules, Pure-Read Conditions (`@forbidSideEffects(Globals.Write, Sync)`), active global borrow locks, `synchronized object` (`@forbidSideEffects(Globals, Blocking, Threads, Sync)`), and `comptime` (`@sideEffects(Contained)`).
  - Intersection (`&`): Under `A & B`, an explicit effect contract overrides an effect-agnostic `Callable`, and two explicit contracts intersect (`reqA ∩ reqB`).
- **Call syntax:** Values of type `F: Callable(P...) -> R` are called directly as `f(args...)`. Calling a monomorphized unboxed closure or function item inside `@sideEffects(Pure)` follows direct-call rules (a `@sideEffects(Contained)` concrete callable is permitted iff all mutated/taken arguments are purely function-local), while erased `(P...) -> R` instantiations remain strict indirect calls.

---

## 2. Unboxed Closure Synthesis, Captures & Minimal Effect Inference

When an anonymous closure (`fn [captures...] (params...) -> R = expr` / `{ ... }`) or named local closure (`fn name [captures...] (...) ...`) appears in a context expecting a generic `F: Callable(...)` or in an unannotated `let`/`var` binding, the compiler synthesizes a unique, anonymous, compiler-internal struct type (`__LilaClosure_N`) with `private let` capture fields and a compiler-internal `__call` method.

### 2.1 Capture Rules & Exclusions

- Zero captures (`fn (x: Int) -> Int = x * 2`): Synthesizes a 0-field zero-sized struct (empty `[]` remains a syntax error).
- Copy captures (`[x]`, `[cfg.scale]`, `[alias := expr]`): Evaluates capture expressions eagerly left-to-right in the enclosing scope and stores copies in `private let` fields (requires `Copyable`). Accepts `Frozen` values, `multiple const ptr`, `view U`, `local Slice<U>`, `Optional<view U>`, and read-only `link T` inside `isolated object`.
- Move captures (`[take x]`): Generalized from `single (const | mut) ptr` to any `!Copyable & Escapable` whole variable/parameter (`single (const | mut) ptr`, `isolated object`, `deinit` types, non-copyable composites/unions/tuples) or destructive extraction on a mutable `Optional<T>` place (`T: !Copyable & Escapable`) per Generalized `take` §2.1 & §2.3. Ownership and `effectiveDeinitEffects` transfer into the closure struct; fields drop in reverse capture declaration order when the closure drops.
- Explicit v1 capture bans:
  - Bare `mut T` borrows (`[m]` or `[mut x]`) and `!Escapable` `[take x]` captures (such as `local MutSlice<T>` or local `deinit` guards) are rejected with clear diagnostics.
  - `synchronized object` and `sync (const | mut) ptr C` (and containers holding them) remain disallowed in closure captures.
  - `isolated` fields of an object remain disallowed except read-only `link T` inside `isolated object` methods (yielding a local struct closure).
  - Mutating or `take`-ing a captured field inside the closure body is disallowed (including mutating through captured `single mut ptr` fields).
- Creation-time checks & Pure-Read Conditions (Snapshot-First): Capture initializers run in the enclosing scope at closure creation time and obey the enclosing callable's allowed effects, move states, borrow locks, and Level 1 Pure-Read Conditions (`[take x]` and mutating/effectful `[alias := expr]` are rejected in Pure-Read Conditions; local `var` mutation strictly inside a closure body defined within a condition remains permitted).
- Local captures & lexical locks: Capturing any `!Escapable` value (`view U`, `local Slice<U>`, `Optional<view U>`) or read-only `link T` inside `isolated object` synthesizes a local struct (`!Escapable`, `!Frozen`) that inherits lexical Read locks on its root containers. Owned `[take p]` escapable captures may coexist with local captures in a local struct closure; owned fields drop before lexical borrow locks release.
- Structural capability derivation:
  - `Escapable`, `Copyable`, and `NoDeinit` derive strictly from the captured fields via existing composite rules.
  - `Frozen` holds iff every captured field satisfies `Frozen` AND `__call` has no ambient effects (`@sideEffects(Pure)` or `@sideEffects(Contained)`).
  - `effectiveDeinitEffects(__LilaClosure_N)` is the union of `effectiveDeinitEffects(field)` across all captured fields, enforced at closure drop sites.

### 2.2 Minimal Effect Inference & Default `Globals` Ban

- Unannotated unboxed closure literals forbid `Globals`, `Globals.Read`, and `Globals.Write` by default. Within that non-`Globals` ceiling, the compiler infers the minimal concrete `SideEffectSet` (`Pure`, `Contained`, or minimal union of non-`Globals` ambient effects). For recursive named local closures, self-recursive edges contribute no additional effects when computing fixed-point `usedEffects`.
- Explicitly annotated unboxed closure literals remain an exact allowlist checked against the body and may explicitly opt into `Globals`, `Globals.Read`, or `Globals.Write`. `@forbidSideEffects(...)` remains forbidden on concrete closure literals.
- Constructing a closure does not execute its body; inferred or declared body effects are checked wherever the closure is invoked or bound to an annotated `Callable`.
- `@strictness` diagnostics: Unannotated unboxed closure literals are exempt from `[missingSideEffects]` and `[broadSideEffects]`; explicitly annotated unboxed closure literals participate normally; generic functions invoking at least one unannotated (effect-agnostic) `Callable` bound suppress `[broadSideEffects]`.

---

## 3. Function Items, Conformance & Coercion to Erased Types

Four callable categories satisfy `Callable(P...) -> R`:

| Callable Kind | Concrete Type | Capabilities | Call Lowering |
| :--- | :--- | :--- | :--- |
| Named `fn` / `where` helper | Unique zero-sized function-item type (`__LilaFnItem_<name>`) | `Escapable & Copyable & NoDeinit` (`Frozen` iff non-ambient) | Direct static call |
| Unboxed closure literal | Unique anonymous `__LilaClosure_N` struct | Derived structurally from captures (`Frozen` iff fields `Frozen` & non-ambient) | Direct static call to `__call` |
| Erased function `(P...) -> R` | `(P...) -> R` | `Escapable & Copyable & NoDeinit`, `!Frozen` | Indirect call |
| Erased owned/local closure | `single const ptr (P...) -> R` / `view (P...) -> R` | Existing pointer/local properties (`!Frozen`) | Indirect call |

- Erased-expected contexts lower closure literals directly via the existing erased closure path unchanged.
- Named function items and 0-capture unboxed closure variables implicitly coerce to compatible erased `(P...) -> R` types with zero allocation.
- Passing a previously bound capturing unboxed closure variable where an erased `(P...) -> R` / `single const ptr (P...) -> R` is expected is a compile-time error.
- An unannotated array literal `[f1, f2]` whose elements are distinct function items or compatible non-capturing closures unifies to the common erased `(P...) -> R` element type.
- An unannotated `var g := fn (x: Int) -> Int = x + 1` receives the unique unboxed type `__LilaClosure_N`.
- `__LilaClosure_N` and `__LilaFnItem_*` do not synthesize `==`/`!=` (nor `Equatable`/`Comparable`/`Hashable`), are unprintable, cannot be instantiated from uninstantiated generic functions, and evaluate natively in `comptime`.

---

## 4. Bidirectional Inference for Generic `Callable` Arguments

When type-checking a call to a generic function with parameter `f: F` constrained by `F: [...] Callable(P1, ..., Pn) -> R` and the argument is a closure literal (including through `|>`):

1. Substitute any type parameters already resolved from earlier arguments into `P1, ..., Pn`.
2. Propagate resolved parameter types into omitted closure parameter annotations.
3. Type-check the closure body to infer its return type and minimal `SideEffectSet` (enforcing the default `@forbidSideEffects(Globals)` ceiling unless explicitly annotated).
4. Unify the inferred return type against `R`, verify the effect and capability bounds on `F`, and bind `F := __LilaClosure_N`.

---

## 5. Reflection (`reflect.*`) & Transferability (`std/internal/transfer.lila`)

- `reflect.kind(T)` returns `"closure"` for `__LilaClosure_N` and `"functionItem"` for `__LilaFnItem_*` (`"function"` remains strictly for erased `(P...) -> R`).
- `reflect.isUnboxedCallable(T) -> Bool` returns `true` for `__LilaClosure_N` and `__LilaFnItem_*`, and `false` otherwise.
- `reflect.fields(T)` returns `Array<ReflectFieldInfo>` of captured fields (empty `[]` for function items and 0-capture closures).
- `reflect.sideEffects(T)`, `reflect.hasSideEffect(T, eff)`, and `reflect.isPure(T)` accept `ReflectType` of an unboxed closure or function item.
- `reflect.deinitSideEffects(T)` returns `[Pure]` (shallow).
- `reflect.isEscapable(T)`, `reflect.isLocal(T)`, `reflect.isCopyable(T)`, `reflect.isNoDeinit(T)`, `reflect.hasDeinit(T)`, and `reflect.isFrozen(T)` report exact derived capabilities.
- Erased `(P...) -> R` is removed from `Frozen`.
- `std/internal/transfer.lila` unconditionally rejects any type with `reflect.isFunction(t)` and structurally validates `reflect.isUnboxedCallable(t)` (rejecting `GlobalsRead`/`GlobalsWrite` and recursively validating `reflect.fields(t)`).

---

## 6. Standard Library Parallel API Alignment

- `std.parallel.batch`: deferred (module does not yet exist).
- `std.parallel.pipe`:
  - `stage`, `filterMap`, `flatMap`: `F: @sideEffects(Contained) Callable(take In) -> ... & Frozen`.
  - `stageIO`: `F: @forbidSideEffects(Globals) Callable(take In) -> Out & Copyable`.
  - `forEach`: `public fn forEach<T, local? F: @forbidSideEffects(Globals) Callable(take T) -> Void>(take up: single mut ptr Pipe<T>, sink: F) -> Void`.
  - `stageWith` / `stageWithWorker` removed.
- `std.parallel` Layer 2:
  - `map`, `mapChunks`, `forEachChunkMut`, `forEachMut`, `foldChunks` migrated to `Callable(...) -> ... & Frozen`.
  - `mapChunksWith`, `forEachChunkMutWith`, `foldChunksWith`, `mapWith`, `forEachMutWith` and their four `*With` intrinsics removed.
- `std.threads.launch` & `std.parallel.offload`: unboxed closures pass cleanly as arguments to `invocation helper(f, ...)` / `invocation helper(take ownedF, ...)`.

---

## Approved Clarifications Resolved During Implementation

User response: *"As recommended. Please proceed coding."*

1. **`std.parallel.batch`:** Deferred to a future task because the module does not exist yet in the repository.
2. **Removal of `*With` combinators:** Remove `pipe.stageWith` / `stageWithWorker` and the five `std.parallel` Layer 2 `*With` APIs (`mapChunksWith`, `forEachChunkMutWith`, `foldChunksWith`, `mapWith`, `forEachMutWith`) along with their four `*With` intrinsics; migrate existing tests to inline captures.
3. **`pipe.forEach` signature:** `public fn forEach<T, local? F: @forbidSideEffects(Globals) Callable(take T) -> Void>(take up: single mut ptr Pipe<T>, sink: F) -> Void`.
4. **Parallel transferability checks:** Update both `validateParallelValueType` and `validateScopedParallelType` in `LilaStandardLibrary/std/parallel/parallel.lila` (in addition to `LilaStandardLibrary/std/internal/transfer.lila`) to unconditionally reject `reflect.isFunction(t)` and structurally validate `reflect.isUnboxedCallable(t)` (rejecting ambient effects for `std.parallel` and recursively checking captured fields).
5. **`foldChunks` signature:** `FMap: @sideEffects(Contained) Callable(local Slice<T>) -> Acc & Frozen`, `FCombine: @sideEffects(Contained) Callable(take Acc, take Acc) -> Acc & Frozen`.
6. **Standalone named local closures & statement-level `where`:** Standalone `fn name [captures...] ...` (outside statement-level `where`) synthesizes `__LilaClosure_N`; passing a bound capturing unboxed variable to erased `(P...) -> R` / `single const ptr (P...) -> R` is rejected; statement-level `where` closures attached to erased-expected calls stay erased; statement-level `where` `.closureDecl` rejects `@sideEffects(Globals*)` (`isUnboxed: false`). Unannotated array literals `[f1, f2]` and multi-return closure branches unify to erased `(P...) -> R`.
7. **`Callable` validation & reflection details:** Reject conflicting `Callable` intersections at declaration time; combine effect contracts (`reqA ∩ reqB`) on same-signature intersections. Match contravariant parameters / covariant returns (plus `Callable(take P)` `Copyable` normalization and backward-compatible bare `single ptr`). Reject concrete `Callable(take Int) -> Int` at declaration time. `__call` is strictly compiler-internal; `reflect.isStruct(T)` returns `false` for unboxed callables. Allow `Callable` in generic bounds, typespec aliases, and associated type constraints (not `implements` or `|`).
