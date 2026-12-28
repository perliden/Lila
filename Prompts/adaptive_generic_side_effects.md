# LILA Adaptive Generic Side Effects Specification (`@sideEffects(<Base>, Adapts)`)

Status: Finalized implementation specification (standalone pre-requisite for Callables & Invocations v2).
Prerequisites: 4-Domain Side-Effect System (`Pure`, `Contained`, `Outside`, `Concurrency`, `Blocking`, `Globals`, `@forbidSideEffects`), Effect-Agnostic Behavioral Typespecs, `@allow(...)` Warning Suppression, and Unboxed Struct Closures & Callable Typespecs (v1).
Backend / Runtime Impact: None (100% compile-time; zero LilaIR, LilaVM, or C runtime changes).

## Clarifications folded into this revision

- `mutatedParamIndices` and `mutatesSelf` are **signature-conservative plus actual**: they include declared `mut`/`take` parameters, mutable pointer/mutable-local parameter types, and `mutating fn`/`take fn` receivers even if the body does not use them, matching `isContainedDirectCallLocalSafe`. Actual body/rebased mutations are additionally tracked separately as `bodyMutatedParamIndices` / `bodyMutatesSelf` for Pure-Read Condition gating.
- No new restrictions are imposed on `Pure`. The old `usesSyncOrChannel` gate is removed; Pure local-target rules mirror the existing `isContainedDirectCallLocalSafe` behavior exactly. Sync/channel safety remains governed by existing effects and Snapshot-First rules.
- `pure-deinit` reuses the existing `satisfiesPureDeinitInner` behavior verbatim; it is **not** a global tightening:
  - `NoDeinit` types (including primitives, `String`, views/mut borrows, slices/iterators, `multiple const ptr`, `sync (const | mut) ptr`, `link`, plain/local closures, and internal opaque handles) → `true`.
  - `struct` / `local struct`: `false` if it declares `deinit`; otherwise recursive over fields.
  - `object` / `local object` / `isolated object`: if it declares `deinit`, requires effective deinit effects `⊆ Contained` and recursive pure-deinit over fields; synchronized objects → `true`; otherwise recursive over fields.
  - `union`, tuples, `Array`, `FixedArray`, `single (const | mut) ptr`, `localComposite`, `buffer` → recursive over payload/element/pointee types.
  - `Invocation<R>`: `effects ⊆ Contained` (captured-argument pure-deinit is checked separately at construction).
  - `Pending<R>` / opaque handles: current compiler behavior (`pendingHandle`/`channelHandle`/`pipeControlHandle` are accepted as NoDeinit-like); `LiThreadHandle<R>` is `false`; channel receiver endpoints and `Pipe<T>` inherit their object deinit effects (not subset `Contained`).
- Generic object wrapper `Box<T>.deinit` keeps the split rule below. Generic `struct` deinit keeps existing struct-deinit semantics (no annotation, explicit body checked under existing all-effects/enclosing rule, `satisfiesPureDeinit` false for any struct with `deinit`); structural field teardown propagates `effectiveDeinitEffects(T)` through normal `effectiveDeinitEffects` recursion.
- Monomorphized Adapts bodies are checked with the computed specialization summary as their effective allowance (and a collecting pass); declaration-time Pure structural checks remain tied to `<Base>`. A call to an Adapts declaration with fully concrete type arguments is a concrete call, not an adapting operation.
- Explicit-contract generic instantiation enforcement applies to all generic declarations (fn, object, union, struct, alias) whose type-parameter bound requires an explicitly annotated typespec.
- `std.collections.sort` uses `@sideEffects(Pure, Adapts)`; `std.assert.assertEq` uses `@sideEffects(Pure, Adapts)`.

---

## 1. Syntax & Grammar

`Adapts` is a contextual modifier valid exclusively inside `@sideEffects(...)` annotations on generic declarations, always paired with an explicit `<Base>` effect specification:

```lila
@sideEffects(Pure, Adapts)
@sideEffects(Contained, Adapts)
@sideEffects(E1, E2, ..., Adapts)
```

Rules:
- Bare `@sideEffects(Adapts)` emits an `invalidAnnotation` compile error: `'Adapts' requires an explicit base effect set, e.g. '@sideEffects(Contained, Adapts)' or '@sideEffects(Pure, Adapts)'`.
- `Adapts` may appear anywhere in the comma-separated list and formats canonically as `<CanonicalBase>, Adapts`. Duplicate `Adapts` emits `[redundantSideEffects]` in `moderate`/`laborious` (silent in `easy`).
- `Pure` and `Contained` remain mutually exclusive with each other and with ambient categories, except each may be paired with `Adapts`. `@sideEffects(Pure, IO.Console, Adapts)` and `@sideEffects(Contained, Time, Adapts)` emit `invalidAnnotation`.
- Contextual recognition: `Adapts` is recognized inside both `@sideEffects(...)` and `@forbidSideEffects(...)` argument lists (never a reserved keyword elsewhere). Inside `@forbidSideEffects(...)` it emits targeted `invalidAnnotation`: `'Adapts' is not allowed inside '@forbidSideEffects(...)'`.

## 2. Valid vs. Forbidden Declaration Positions

| Position | Allowed? | Rules |
| :--- | :--- | :--- |
| Generic top-level/nested `fn` | Yes | Must declare at least one generic type parameter (`<T, ...>` or `<local? T, ...>`). |
| Methods / `fn init` / operators on generic types | Yes | Valid on generic `object`, `local object`, `isolated object`, and `union`. `struct`/`local struct` have no methods; their `deinit` cannot `Adapts`. `<Base>` must satisfy the enclosing type header bound at declaration time; concrete specializations are checked lazily at first use. |
| Generic `where` helpers (`where fn helper<U>(...)`) | Yes | `where` items never capture enclosing type parameters, so the helper itself must declare at least one generic type parameter `<U, ...>`. `<Base>` must satisfy the enclosing declaration's effective bound (`<Base> ⊆ enclosingBound`; if enclosing is `Pure`, `<Base>` must be `Pure`). Each specialization called from the enclosing declaration is verified against the enclosing bound. |
| Unannotated `where` helpers / nested non-generic fns inside an Adapts function | — | Inherit `<Base>` without `Adapts`, preserving explicitness. |
| Non-generic `fn`, non-generic `where` helper, or method on a non-generic type | No | Compile error: `'Adapts' is only valid on generic functions and methods of generic types`. |
| `fn main()`, `deinit`, `comptime fn` | No | Compile error. |
| Type headers (`object`, `union`, `synchronized object`, local/isolated headers) | No | Type headers are upper-bound ceilings. Methods on `synchronized object` also reject `Adapts`. |
| Contract/type positions | No | Forbidden on behavioral typespec requirements, function types `(P...) -> R`, `Invocation<R>`, `Callable(...) -> R` bounds, and closure literals. |

## 3. Semantics: Parametric Checking & Monomorphization Specialization

### 3.1 Declaration-Time (Parametric) Checking

Only effect-allowance checking defers; everything else stays enforced:

- Ownership/move legality, borrow exclusivity, `take`/`mut` argument passing, and Pure structural signature rules (for `@sideEffects(Pure, Adapts)`: no `mut` borrow params, no `take` params, not `mutating fn`, no non-local mutation) remain enforced at declaration time.
- Non-deferred operations—concrete calls, comptime function-parameter calls, direct global reads/writes, local mutations, concrete local deinit drops, non-adapting operations in default expressions—are checked strictly against `<Base>` with existing rules.
- Inside `@sideEffects(Pure, Adapts)`, an adapting call with a local target (`f(mut localVar)`, `f(take localVar)`) is valid parametrically; it stays Pure iff the concrete callee is Pure or `Contained`-local. Mutating or taking an external root is rejected.
- The following four categories are the exhaustive adapting operations whose **effect-allowance check** defers to monomorphization and which are recorded as adapting dependencies:
  1. **Generic Callable invocations and callback-invoking intrinsics**
     - Calling `f(args...)` on a generic `F: [...] Callable(...) -> ...` (effect-agnostic, ceiling-bounded `@forbidSideEffects(...)`, or explicitly annotated `@sideEffects(...)`; extends to `CallableMut`/`CallableOnce` in v2).
     - Invoking `__pipeCallSinkGuarded<T, F>` in `std.parallel.pipe`: intrinsic base effects `@sideEffects(Channels, Threads, Blocking)` (checked against `<Base>` at declaration time) plus propagation of concrete `F` effects at monomorphization.
  2. **Behavioral typespec requirement calls (explicit and implicit)**: calls/operators on constrained generic type parameters, including explicit method calls (`a.compare(b)`, `it.next()`), implicit loop dispatches (`for ... in it` via `Iterator.next`, `for view`/`for mut` via `Contiguous`/`MutContiguous`), and operator dispatches (`a == b`, user operator typespecs), whether requirement is effect-agnostic or explicitly annotated.
  3. **Nested Adapts calls**: calling another generic `Adapts` function/method whose specialized effects depend on open abstract type arguments. (A call with fully concrete type arguments is a concrete operation.)
  4. **T-dependent generic drop-site deinit effects**: dropping values whose type contains an abstract generic type parameter `T` propagates `effectiveDeinitEffects(T)` to the caller.

- **Generic wrapper `Box<T>.deinit` split**: dropping `Box<T>` runs `Box.deinit`'s explicit body (if any), then structural field teardown in reverse order.
  - `lowerMonomorphizedObjectDeinit` continues checking the explicit body against `Box.deinit`'s fixed declared/inherited bound; explicitly dropping a `LoggingId` inside a `@sideEffects(Contained) Box.deinit` body is still rejected at monomorphization.
  - Structural teardown of `self.value: T` after the explicit body is allowed even when `Box.deinit` is `@sideEffects(Contained)` and `T` requires `IO.Console`: `effectiveDeinitEffects(Box<LoggingId>) = directDeinitEffects(Box) ∪ effectiveDeinitEffects(LoggingId)`. Shallow `reflect.deinitSideEffects(Box<LoggingId>)` reports only `directDeinitEffects(Box)`.
  - In an Adapts body dropping `Box<T>`, the known concrete T-independent effects (`directDeinitEffects(Box)`, its declared or header-inherited bound—never inferred) are checked against `<Base>` at declaration time; only T-dependent inner `effectiveDeinitEffects(T)` defers to monomorphization.
- **Closures**: closure literal bodies inside an Adapts body inherit the enclosing Adapts deferral context during parametric checking. Constructing/returning a closure does not execute its body and does not widen `S`; the closure's concrete inferred `__call` carries specialized adapting effects. If invoked inside `S` (directly or through another Adapts callee), its concrete specialized effects contribute to `S`'s summary. Capture initializers are checked at creation time normally. Explicit closure annotations remain hard contracts.
- **Constructing `invocation`**: does not execute target body and is not an adapting operation; argument evaluation is checked at construction as normal.
- **`comptime if` / `comptime match` conditions**: always evaluate under `@sideEffects(Contained)`.
- **Default parameter expressions**: non-adapting operations in `defaultExpr` remain checked against `<Base>` at declaration. Adapting operations in `defaultExpr` are excluded from the callee's specialization summary and stamped function-item effects, and are checked against the caller (including `invocation f(...)`, Pure-Read Conditions, and `comptime`) only when the default is omitted.
- **Hard ceilings on generic bounds**: explicit effect annotation on a `Callable` bound or typespec requirement remains a hard contract rejecting disallowed callables at instantiation; `Adapts` propagates the concrete actual (possibly narrower) effects rather than the declared ceiling.

### 3.2 Monomorphization Specialization Summary

Each concrete specialization `S = (decl, concreteTypeArgs)` computes:

```text
effectiveEffects: SideEffectSet
isPure: Bool
mutatedParamIndices: Set<Int>      // signature-conservative ∪ actual rebased mutations
mutatesSelf: Bool                  // signature-conservative (mutating/take fn) ∪ actual rebased
bodyMutatedParamIndices: Set<Int>  // actual body/rebased mutations only
bodyMutatesSelf: Bool
originDescriptions: [String]       // diagnostic origins of propagated effects
```

Computation:
1. Elaborate body-level `comptime if`/`comptime match` winning branches first.
2. Collect concrete summaries of reachable adapting operations (including invoked closures with adapting bodies; excluding default expressions):
   - Concrete Callable target's effects/isPure/classification (including via `__pipeCallSinkGuarded<T,F>`).
   - Concrete typespec method/operator implementation effects/isPure/classification.
   - Specialized summary of nested Adapts callee, rebasing provenance onto `S`'s actual arguments/receiver:
     - For each `i ∈ T.mutatedParamIndices` (and `T.mutatesSelf` on receiver), inspect actual argument/receiver expression.
     - If rooted in `S`'s function-local `var` and all provenance roots are local to `S` (including when `containsMutableLocal(arg)`), the mutation stays local.
     - If rooted in `S`'s parameter `k` or `self`, or carries external mutable provenance, record `k` in `S`'s mutations (or `mutatesSelf`).
     - Read-only external arguments/views passed to Contained callees do not mark mutation (matching `isContainedDirectCallLocalSafe`).
   - `effectiveDeinitEffects` and pure-deinit status of every dropped generic value.
3. Combine with `<Base>`:
   - `ambient = Base.ambientBits ∪ (⋃ propagated.ambientBits)`.
   - Case 1 (ambient non-empty): `effectiveEffects = ambient` (normalized, including implicit `localMutation`), `isPure = false`.
   - Case 2 (ambient empty, Base == Pure): stays `Pure` iff every propagated callee is Pure or a direct `@sideEffects(Contained)` call (including nested Adapts specialization) whose mutated/taken targets are purely local to `S` (`mutatedParamIndices.isEmpty && !mutatesSelf`) and every dropped generic value satisfies pure-deinit. Otherwise `Contained` (isPure false).
   - Case 3 (ambient empty, Base == Contained): `Contained`, preserving mutation sets.
4. Recursion:
   - Direct self-recursive call to identical `S` contributes identity (`Pure`, empty mutations, false self mutation).
   - Mutually recursive Adapts specializations compute least fixed point over the finite specialization call graph.

## 4. Caller-Site Enforcement & Language Interactions

### 4.1 Summary Gating Matrix

| Caller Context | Gating Condition on `S` |
| :--- | :--- |
| `@sideEffects(Pure)` caller | Allowed if `S.isPure == true`; or if `S.effectiveEffects == Contained` and every index in `S.mutatedParamIndices` (and `S.mutatesSelf`) maps to a caller-local `var` root (with local provenance for `containsMutableLocal`), matching existing `isContainedDirectCallLocalSafe` semantics. No new sync/channel argument ban beyond existing rules. |
| Pure-Read Conditions (Snapshot-First) | Requires `S.effectiveEffects ⊆ @forbidSideEffects(Globals.Write, Sync)`, standard call-site bans (no take, mut, mutating fn, Snapshot-First sync arguments), and `S.bodyMutatedParamIndices.isEmpty && !S.bodyMutatesSelf` (internal local var mutation stays allowed). |
| `comptime` | Requires `S.effectiveEffects ⊆ Contained` plus existing comptime rules. |
| Normal ambient callers | Requires `S.effectiveEffects ⊆ callerAllowedEffects`, plus existing global borrow locks and synchronized object ceilings. |

Diagnostics name both `S` and the adapting origins that introduced disallowed effects.

### 4.2 Lazy Failure for Enclosing Type Headers & Explicit Typespec Contracts

- **Enclosing generic type header (`[methodExceedsObjectEffects]`)**: for an Adapts method, `mutating fn`, operator, or `fn init` on a generic object/union, `<Base>` is checked against the header at declaration; exceeding the header for concrete `ConcreteT` fails lazily at first invocation, construction (`fn init`), or callable reference/coercion of that member—not while naming/constructing `Box<ConcreteT>` without using that member.
- **Adapts methods implementing behavioral typespec requirements**:
  - On unannotated (effect-agnostic) requirement: conforms unconditionally at implements time; concrete specialized effects checked wherever invoked.
  - On explicitly annotated hard-contract requirement (`@sideEffects(...)`/`@forbidSideEffects(...)`): `<Base>` must satisfy `reqEffects` (and Pure if required) at implements time. Instantiating any generic whose bound requires that explicit contract with `BoxedKey<LoggingId>` rejects immediately at instantiation (even if the generic body never invokes the requirement); merely naming/constructing/storing `BoxedKey<LoggingId>` without using the strict contract stays allowed.

### 4.3 Function Items, Frozen, Invocation<R>, Threads, Reflection

- Instantiated Adapts function items (`__LilaFnItem_*`) and coerced `(P...) -> R` / `Callable(...) -> R` values carry their specialized `SideEffectSet` and `isPure`; `Frozen` is computed from those specialized effects (`min<Int>` Frozen, `min<LoggingId>` with `IO.Console` not Frozen). `reflect.isFrozen`, transfer checks, and unboxed-closure `__call` capability derivation use those effects.
- `invocation min<LoggingId>(a,b)` stamps the specialization's computed effects/isPure immediately onto `Invocation<R>` (governing Pure-deinit checks, subtyping, unexecuted drop effects, and `std.threads.launch`). Omitted default expressions are checked against the caller at invocation construction and do not widen stamped target effects.
- Reflection: `reflect.sideEffects`, `reflect.hasSideEffect`, `reflect.isPure` on ReflectType handles of instantiated function-item types or `Invocation<R>` targets report specialized/stamped effects. `reflect.annotations` remains `"sideEffects"` only (no `Adapts` annotation name). Inside Adapts body, `std.threads.launch` `reflect.callerPermitsSideEffect` uses the enclosing specialization's computed effective effects.

## 5. Strictness & `@allow(...)`

- `@sideEffects(<Base>, Adapts)` counts as explicit effect annotation (`[missingSideEffects]` satisfied).
- `[broadSideEffects]` (laborious): non-Adapts generics calling effect-agnostic typespecs still suppress. For Adapts, re-enabled on `<Base>` against non-deferred body usage only; fires only on `Outside`/`Concurrency` umbrellas in `<Base>` (never IO, Channels, Sync, Globals, Contained); propagated adapting effects never contribute.
- `[redundantSideEffects]`: duplicate Adapts; duplicate/subsumed entries inside `<Base>`; template-level zero-adapting-operation check:
  - Checked syntactically on generic template including closure bodies.
  - Fires if no branch contains any adapting-eligible operation.
  - Suppressed if any branch of `comptime if`/`comptime match` contains one regardless of instantiation/flags.
  - T-dependent drop counts only when dropped type is not statically proven `NoDeinit` from bounds (`fn ignore<T: Copyable>(x:T){}` and `Array<T>` with `T: NoDeinit/Frozen/Number` emit warning).
- Existing `broadSideEffects` / `redundantSideEffects` `@allow` IDs suppress normally; no new IDs.

## 6. Standard Library Scope (Included)

- `std.parallel.pipe.forEach`: `@sideEffects(Channels, Threads, Blocking, Adapts)`; `__pipeCallSinkGuarded<T,F>` in `PipeChecking.swift` uses intrinsic base `@sideEffects(Channels, Threads, Blocking)` and propagates concrete sink effects.
- `std.parallel.pipe.stageIO` remains `@sideEffects(Outside, Concurrency, Blocking)` (hands callback to worker).
- `std.cmp.{compare, min, max, clamp}`: `@sideEffects(Pure, Adapts)`.
- `std.collections.{contains, indexOf, binarySearch, sort}`: `@sideEffects(Pure, Adapts)`.
- `std.assert.assertEq`: `@sideEffects(Pure, Adapts)`.
- Explicitly deferred: `Map`/`Set` methods/headers, `std.collections.{map,filter,fold,any,all,find,countWhere,sortBy}`, `std.optional.*`, `std.result.*`, `execute`.

## 7. Compiler, Cache & Documentation Checklist

- Parser/AST: contextual `Adapts` in `@sideEffects`/`@forbidSideEffects`; `adaptsEffects`/`adaptsCount` on `LilaAnnotations`; invalidAnnotation diagnostics; canonical formatting.
- Cache/DTO/hash/journal plumbing for annotations and specialization summaries (`adaptsSummaries`, template `sawAdaptingOperation`); update `IRAnnotations` and cache DTO conversions.
- Declaration checks: positions, generic requirements, where-helper bounds/inheritance, nested non-generic inheritance, default-expression exclusions.
- Monomorphization: collect specialization summaries (fixed point/recursion, provenance rebasing, drops, wrapper split, `__pipeCallSinkGuarded`), enforce caller matrix, lazy header/contract checks, function-item/Frozen/Invocation stamping, reflection metadata.
- Strictness: missing/broad/redundant/zero-adapting warnings with `@allow`.
- Stdlib updates as §6.
- Documentation: `LANGUAGE_REFERENCE.md` (§10, §11, §12, §14), `SIDE_EFFECTS.md`, `STRICTNESS_LEVELS.md`, `CLOSURES.md`, `TYPESPECS_AND_GENERICS.md`, `INVOCATIONS_AND_THREADS.md`, `PARALLEL_PIPE.md`, `STANDARD_LIBRARY.md`.
