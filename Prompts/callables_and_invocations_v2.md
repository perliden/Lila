# LILA Callables & Invocations Specification (v2)

**Status:** Finalized implementation prompt (v0.0.2; intentional hard breaks accepted)
**Date:** 2026-12-28
**Prerequisites (Already Implemented in Tree):**

- Generalized Whole-Value `take` & Consuming Methods (`take fn`)
- Unboxed Struct Closures & `Callable` Typespecs (v1)
- Adaptive Generic Side Effects (`@effects(<Base>, Adapts)`)
- Effect Annotation & Diagnostic ID Shortening (`@effects`, `@banEffects`, `[missingEffects]`, `[broadEffects]`, `[redundantEffects]`)
- `std.parallel` Layers 1–2 (`offload`, `join2–4`, `scopedJoin2–4`, `scopedRun2–4`, `Callable`-based Layer 2) and `std.parallel.pipe` (`Callable`-based stages and `Adapts` `forEach`)

**Goal:** Unify invocation, `CallableOnce`, `CallableMut`, and legacy erased/boxed closures on top of `@effects(<Base>, Adapts)`:

- Add `CallableMut` and `CallableOnce` to complete the three-tier unboxed callable hierarchy aligned with `fn` / `mutating fn` / `take fn`.
- Desugar `invocation` into unboxed `CallableOnce() -> R` structs, removing `take comptime` **usages** from `execute`, `std.threads.launch`, `std.parallel.offload`, `join2–4`, `scopedJoin2–4`, and `scopedRun2–4` (while keeping the language's `take comptime` syntax/internal support accepted and deprecated for now).
- Narrow plain `(P...) -> R` to a guaranteed 1-word non-capturing function pointer (restoring `Frozen`, `NoDeinit`, and thread transferability) and align `single const ptr (P...) -> R`, `view (P...) -> R`, and `single const ptr Invocation<R>` strictly as explicit type erasure.
- Exhaustively migrate all synchronous callback-taking standard-library helpers (`std.collections`, `std.optional`, `std.result`, `pipe.forEach`, and built-in prelude/slice methods) onto `@effects(<Base>, Adapts)` + `CallableOnce` / `CallableMut` without introducing general generic methods on user types.

---

## Resolved Decisions (v0.0.2)

1. **`Callable*(view P)` compatibility (resolved):** Preserve frictionless named predicates via a general callable-conformance rule.
   - A concrete callable whose parameter is by-value/auto-borrowed `P` (no `take`, no `mut`) satisfies a required `Callable*` parameter `view P` whenever `P: Escapable` and `P` is **not sync-bearing** (contains no `sync (const | mut) ptr` / synchronized object handle).
   - Mirroring v1's `Callable*(take P)` normalization for `Copyable P`.
   - When `P` is `Copyable` (e.g. `fn isPositive(x: Int) -> Bool`), the monomorphized call dereferences/copies `view P` into the value parameter `P` (safe because `P` is a value copy).
   - When `P` is `!Copyable` (e.g. `fn isLarge(g: Graph) -> Bool`), LILA's non-`take` parameter is already an automatic read-only borrow—identical in safety and ABI to `view Graph`.
   - Implement this in the shared callable conformance / parameter-matching logic (`callableParamMatches`, `satisfiesCallableConstraint`, applicable typespec implication paths if needed) and adapt call emission/lowering as needed so named functions like `isPositive(x: Int) -> Bool` continue to work directly with `Optional.filter` / `std.optional.filter`, and `std.parallel.map(nums.asSlice(), double)` works with ordinary `fn double(x: Int) -> Int` without a closure wrapper.
   - Non-`Copyable` named functions taking a by-value/auto-borrowed non-sync `Escapable` parameter similarly match `Callable*(view P)`.
2. **`take comptime` (resolved):** Keep it accepted and deprecated for now; do NOT remove the grammar/type-checker/comptime machinery.
   - Remove all **uses** of `take comptime` from the standard-library concurrency stack (`execute`, `launch`, `offload`, `join2–4`, `scopedJoin2–4`, `scopedRun2–4`).
   - Keep existing `take comptime` syntax/internal specialization support accepted (existing tests/wrappers continue to compile); mark it deprecated in docs/comments.
   - Keep `<T, comptime N: Int>` compile-time generic parameters untouched.

---

## Explicitly Out of Scope / Deferred

- `MoveSlice` (deferred per Generalized `take`; not in repository).
- `std.parallel.batch` (module does not exist; future batch will follow `offload` / Layer 2 Callable & `Frozen` rules).
- `!Escapable` return types `R` on `Callable*` bounds (deferred until higher-order `@lifetime`).
- `Callable*` inside `|` typespec union bounds or `implements` clauses.
- General generic methods on user `object` / `union` declarations.
- Capturing non-link `isolated` fields of an object, or `[take x]` on `!Escapable` locals in user closure syntax.
- General partial field moves on user structs/objects (do NOT add publicly; see internal consuming `__call` lowering below).

---

## 1. The Unified Three-Tier Callable Typespec Hierarchy

v2 extends v1's sealed, compiler-derived `Callable` typespec into three tiers mirroring LILA's three method receiver modes (`fn`, `mutating fn`, `take fn`):

```text
[@effects(...) | @banEffects(...)] Callable(P1, ...) -> R      // fn __call (read-only self)
[@effects(...) | @banEffects(...)] CallableMut(P1, ...) -> R   // mutating fn __call (exclusive mutable self)
[@effects(...) | @banEffects(...)] CallableOnce(P1, ...) -> R  // take fn __call (consuming self)
```

- Parser must recognize all three keywords (`Callable`, `CallableMut`, `CallableOnce`) in generic bounds, typespec aliases, and associated type constraints; all three are sealed (`implements` forbidden; `|` union bounds forbidden; aliases containing them sealed).
- Add an explicit `CallableTier` enum (`.call`, `.mut`, `.once`) carried in AST/typespec representation, capabilities, checked callable info, reflection metadata, and cache DTOs.

### 1.1 Subtyping, Call-Site Rules & Pure-Read Conditions

| Typespec | Synthesized Receiver | Call-Site Requirement (Named Variable `f`) | Satisfied By |
| :--- | :--- | :--- | :--- |
| `Callable(P...) -> R` | `fn __call` | `f(args...)` (any number of calls; `let`, `var`, `view F`, or `mut F` as applicable) | `Callable`, named `fn` / `where` function items, plain non-capturing `(P...) -> R`, `single const ptr (P...) -> R`, `view (P...) -> R` |
| `CallableMut(P...) -> R` | `mutating fn __call` | `f(args...)` on `var f` or `f: mut F` (multiple calls; `let f` rejected); fresh rvalues allowed as mutable temporaries | Everything above + `CallableMut` closures |
| `CallableOnce(P...) -> R` | `take fn __call` | `(take f)(args...)` (single call, marks `!Copyable` `f` `Moved`; fresh rvalue `expr(args...)` requires no `take`) | Everything above + `CallableOnce` closures, unboxed invocation (`__LilaInvocation_N`), `single const ptr Invocation<R>` |

- **Strict tier subsumption:** `Callable` ⇒ `CallableMut` ⇒ `CallableOnce` in satisfaction order. Define `tierRank: call = 0, mut = 1, once = 2`. A concrete callable of rank `r` satisfies a required bound tier of rank `q` iff `r <= q` (read-only callables satisfy all three bounds; mutating callables satisfy `CallableMut`/`CallableOnce`; consuming callables/invocations only `CallableOnce`).
  - Function items and plain/erased function values are tier `.call` (read-only).
  - Concrete unboxed closure tier is inferred from its synthesized `__call` receiver.
  - Unboxed invocation and type-erased `single const ptr Invocation<R>` are tier `.once`.
- **Tier intersections:** `Callable*` intersections with matching signatures combine effect contracts (`reqA ∩ reqB`) and use the strictest requirement tier (minimum rank: `call` if any branch is `Callable`, else `mut` if any `CallableMut`, else `once`). Conflicting signatures remain declaration-time errors.
- **Call-site syntax:**
  - Fresh rvalue `CallableOnce` / `CallableMut`: `(invocation compute(1))()`, `makeTask()()`, `(fn [take buf] () = hash(take buf))()`, and `(fn [mut s] (x) { s := s + x })(5)` require no `take` marker.
  - Named `CallableOnce` binding or generic `F: CallableOnce(...)` parameter: `(take f)(args...)` is required—mirroring `(take res).expect(...)` and remaining unambiguous against function call `take(...)`.
  - During parametric checking, `(take f)(args...)` marks `f` statically `Moved`; at monomorphization it moves `!Copyable F` and copies/invokes `Copyable F` (e.g., named function item or Frozen closure), leaving concrete Copyable sources usable when appropriate. On non-owning `view`/`mut`/pointer receivers, reject `(take f)` (consuming a borrow is not permitted).
  - Explicit `(take f)(...)` is unconditionally rejected inside Pure-Read Conditions, even when concrete `F` is a Copyable function item or Copyable closure.
  - Named `CallableMut` binding: calling `f(args...)` requires `var f` or `f: mut F` (fresh rvalue temporaries are mutable temporaries). Calling `f(args...)` on immutable `let f` fails with a diagnostic advising `var f`; `(take f)(args...)` remains valid as a single-use `CallableOnce` call. Calling `CallableMut` is always rejected in Pure-Read Conditions.
  - Direct call on a named `CallableOnce` binding without `take` (`f(...)`) is rejected with guidance to use `(take f)(...)`; fresh rvalues allow direct `(...)()`.
- **Generic `CallableMut` parameter ergonomics:** Loop-consuming higher-order functions (e.g. `std.collections.map`, `pipe.forEach`) accept `take f: F` and bind `var fMut := take f` internally—allowing callers to pass fresh closure literals (`fn [mut sum] (x) { ... }`) and Copyable named functions with zero call-site markers, while keeping `!Copyable` variable moves explicit via `take f`. Ensure `var fMut := take f` works under Generalized `take` for both abstract `F` and monomorphized Copyable/!Copyable specializations.
- **Inherited v1 rules:**
  - Explicit `-> R` required (`R: Escapable`); parameter slots `Pi` may be `!Escapable` (`view T`, `mut T`, `local Slice<T>`, `<local? P>`).
  - Positional-only parameters (no labels/defaults inside `Callable*` bounds).
  - Generic `CallableMut(take P)` / `CallableOnce(take P)` follow v1's `Copyable` instantiation normalization; `Callable(take P)` behavior unchanged.
  - Unannotated forms are effect-agnostic while explicitly annotated forms enforce `concreteEffects ⊆ reqEffects` (plus purity when `Pure`).
  - Valid in generic bounds, `<local? F: ...>`, and `&` intersection aliases; forbidden in `implements` and `|`.
- **Pure-Read Conditions (Snapshot-First):**
  - Any explicit `(take f)(...)` call is rejected.
  - Fresh rvalue `CallableOnce` calls (`(fn () = true)()`, `(invocation ...)()`) remain permitted iff their capture initializers and body satisfy Pure-Read Condition rules (no `[take x]`, `[mut x]`, sync, `CallableMut`, `Globals.Write`, or `Sync`).
  - Calling `CallableMut` is rejected.
  - Calling `Callable` (`fn __call`) inside a Pure-Read Condition verifies its concrete `LilaEffectSet` against `@banEffects(Globals.Write, Sync)` (including deferred generic `Callable` calls at monomorphization).
- **`Callable*(view T)` compatibility rule (resolved):** In callable parameter matching, a required `view P` parameter is satisfied by a concrete by-value/auto-borrowed `P` parameter (no `take`, no `mut`) when `P: Escapable` and `P` is not sync-bearing; at monomorphization copy/deref for `Copyable P` or pass as read-only borrow for `!Copyable P`. This rule is general for all `Callable*` tiers, not special-cased to `std.optional.filter`.

### 1.2 Integration With `@effects(<Base>, Adapts)`

v2 extends `SIDE_EFFECTS.md` §8's Adapts rules across all three tiers:

- **Adapting Category (1) generalized:** Invocations of generic `Callable`, `CallableMut`, and `CallableOnce` parameters—including `(take f)(args...)`, `fMut(args...)`, and `__pipeCallSinkGuarded<T, F>`—are deferred adapting operations under `@effects(<Base>, Adapts)`.
- **`take f: F` parameters in Adapts summaries:**
  - Generic wrappers declaring `take f: F` must use `@effects(Contained, Adapts)` (or an ambient base + `Adapts`), since `@effects(Pure, Adapts)` enforces Pure structural rules at declaration time and forbids `take` parameters.
  - For `@effects(Pure)` callers (`isContainedDirectCallLocalSafe`), `f` is tracked in `mutatedParamIndices` when moved/mutated; read-only parameters such as `xs: Array<T>` are not in `mutatedParamIndices`. Thus `std.collections.fold(paramArr, 0, fn (acc, x) = acc + x)` and `execute(invocation compute(x))` work directly inside `@effects(Pure)` whenever `f` is caller-local (fresh closure, local binding, or Copyable function) and has no ambient effects.
  - For Pure-Read Conditions (`bodyMutatedParamIndices`): a `take` parameter's local transfer/consumption inside the callee (`take f`, `match take opt`, `(take f)(...)`) must NOT be recorded as a caller-visible body mutation merely because the parameter is consumed locally; binding `var fMut := take f` mutates only the callee's local `fMut`, not the caller's read-only arguments. Consequently:
    - `std.collections.any(xs, pred)` and `optInt.filter(fn (x) = x > 0).isSome()` remain permitted in Pure-Read Conditions when called without `take` (copying Copyable `pred`/`optInt`, no sync, concrete effects satisfy `@banEffects(Globals.Write, Sync)`).
    - Explicit `take pred`, `take opt`, `Optional<sync ...>`, or `[mut x]`/`[take x]` closures are rejected at call site or closure creation site.
    - Keep `param.isTake` in conservative `mutatedParamIndices`; only exclude local take-transfers of `take` parameters from `bodyMutatedParamIndices`. Mutations of `mut` borrow parameters and actual external mutable targets remain body mutations.
- **Callable closure creation in Adapts:** Closure bodies inherit the enclosing Adapts deferral context during parametric checking as in v1; construction/returning does not widen specialization effects; concrete inferred `__call` effects propagate where invoked.

---

## 2. Unboxed Closure Extensions (`CallableMut`, `CallableOnce` & Sync Captures)

### 2.1 Capture Forms, Field Mutability & Sync Call/Pass Rules

v2 extends v1's `[x]`, `[cfg.scale]`, `[alias := expr]`, and `[take x]` with three capture capabilities.

**Capture syntax & representation changes:**

- Extend `LilaCaptureSpec` with capture mode + full expression initializer support (current parser only supports paths for `alias := path`; `var`/`mut` are reserved keywords so capture parsing must explicitly handle them):
  - **Copy captures (`[x]`, `[cfg.scale]`, `[alias := expr]`):** parse `expr` as a general expression, evaluate eagerly left-to-right in the enclosing scope, synthesize `private let` fields (requires `Copyable` result). Mutating a plain `[x]` copy capture inside the closure body is a compile error with a diagnostic guiding the user to `[var x]` or `[var alias := expr]`.
  - **Mutable owned value captures (`[var x]` / `[var alias := expr]`):** `[var x]` copies a `Copyable` variable into a `private var` field; `[var alias := expr]` evaluates an arbitrary expression eagerly left-to-right under normal effect/borrow/move rules into a `private var` owned field (allow owning fresh/moved `!Copyable` results; `[var x]` itself requires `Copyable`). Mutating the field affects only the closure's own state, never an outer variable.
  - **Exclusive mutable borrow captures (`[mut path]`):** capture `mut T` to an enclosing mutable `var` binding, `mut` parameter, `single mut ptr` pointee, or mutable field path as a `private var` field of type `mut T` inside a synthesized local struct closure. Place an Exclusive lexical borrow lock on the captured path (and root container) for the closure's lifetime; obey field-path-disjoint exclusivity; reject inside Pure-Read Conditions. Because the closure is a synthesized local struct (not a bare borrow), `var f := fn [mut x] (...) { ... }` is valid. Support field paths consistently (including read/write rewriting/lvalue resolution for captured path prefixes); reject capture-path mutation unless it is a mutable capture form (`[mut ...]`/`[var ...]`/mutated `[take ...]`).
  - **Move captures (`[take x]`):** valid strictly on `!Copyable & Escapable` whole values (`single (const | mut) ptr`, `isolated object`, `deinit` types, non-copyable composites/unions/tuples) or destructive extraction on mutable `Optional<T>` places (`T: !Copyable & Escapable`). Passing a `Copyable` value such as `Array<Int>` to `[take x]` remains a compile error; use `[var arr]` to own a mutable copy. Synthesize `private var` if the body mutates the captured field or mutates through a captured `single mut ptr` (e.g. `[take graph]` calling `graph.push(v)`, `[take ptr]` writing `ptr.field := v`); synthesize `private let` otherwise.
- Add capture-field mutability metadata to checked synthesized structs / callable info and reflection (synthesized closure fields report `isMutable` matching let/var; `isPublic == false`, `isIsolated == false`).
- Parser/AST/cache updates: expression initializers inside captures require recursive cache DTO encoding; bump cache schema/DTO/lowered identity versions (see §8).

**Sync pointer captures (`sync (const | mut) ptr C`):**

- Compiler-internal unboxed closures (`__LilaClosure_N`, `__LilaInvocation_N`) **may** capture `sync (const | mut) ptr C` (and built-in containers holding it) by value, matching `std.threads.launch(invocation worker(counter))`. This applies to user-written unboxed closure literals as well.
- Synthesized closure/invocation structs must be explicitly exempt from the user-struct/union/object sync-field ban (keep `cannotStoreSyncPtr` for user declarations). Distinguish a `sync (const | mut) ptr` handle from a bare `synchronized object` value (current `containsSynchronizedObject` conflates both—split helpers).
- Exact call, pass & borrow rules (mirroring `Array<sync mut ptr C>`):
  - Direct call `f(args...)`: permitted on a named sync-capturing `Callable` closure (`__call` dispatch passes by value copy without creating user-visible `view`/`mut` borrow). Calling a mutating `fn` on a captured `sync mut ptr C` stays `Callable` (`fn __call`), with `Sync.Write` recorded in `__call`'s `LilaEffectSet` (existing synchronized-object method call exception in `MemberAndOperatorChecking` can be leveraged, but effect/inference/capture handling must be explicit). Do NOT infer a mutating `__call` for sync-handle method calls.
  - User-visible borrows (`view F` / `mut F`): rejected (including at monomorphization when passed to `fn helper<F>(x: view F)`).
  - Ordinary by-value parameters (`f: F`, including generic value/take params): passed by value copy (atomic refcount copy on captured sync handles, never auto-borrowed).
  - Generic `take` parameters (`launch<R, F>(take job: F)`): follow Generalized `take` rules—a `Copyable` sync-capturing closure accepts both `launch(f)` (copies `f`, leaving `f` Live) and `launch(take f)`, while a `!Copyable` closure (or invocation) requires `launch(take f)` or a fresh rvalue.
  - Bans preserved: derives `!Frozen` (rejected by `multiple const ptr`, synchronized object, `std.parallel.offload`, `join2–4`, `scopedJoin2–4`, `scopedRun2–4`, Layer 2 `std.parallel`, and `std.parallel.pipe`); rejected behind `single const ptr` (including `single const ptr (P...) -> R` and `single const ptr Invocation<R>`); rejected as a capture initializer or call argument inside Pure-Read Conditions (Snapshot-First); transfers cleanly across `std.threads.launch` and `std.channels` (unless boundary requires `noSync`).
  - C/VM struct layout/drop/retain/trace must handle sync handle fields (IR lowering already maps `.pointer(.sync, ...)` to sync object types; ensure copy/drop paths are correct).

### 2.2 Automatic `__call` Receiver Selection & Capabilities

The compiler automatically selects the most general `__call` receiver for every unboxed closure literal—no new closure receiver keywords:

- **`take fn __call` (`CallableOnce` only):** selected if the body moves (`take`) any captured owned field out of `self` (e.g. `fn [take buf] () -> Hash = computeHash(take buf)` or `fn [take tx] (v: Int) = oneshot.send(take tx, v)`), or consumes a captured `CallableOnce` via `(take cb)(...)`. Default: permit `take` of owned `[take]`/`[var]` capture fields (and captured `CallableOnce` fields); reject `take` on immutable borrow/copy captures. Track this as a compiler-internal consuming-receiver requirement.
- **`mutating fn __call` (`CallableMut` & `CallableOnce`):** selected if rule (1) does not apply AND any of:
  - capture list contains `[mut x]`, `[var x]`, or `[var alias := expr]`;
  - body mutates a `[take x]`-captured owned field or mutates through a captured `single mut ptr` (e.g. `[take graph]` calling `graph.push(v)`, `[take ptr]` writing `ptr.field := v`);
  - body invokes a captured `CallableMut` field.
- **`fn __call` (`Callable`, `CallableMut` & `CallableOnce`):** default otherwise (all captured fields `private let` and transitively read-only, matching v1). Calling a mutating `fn` on a captured `sync mut ptr C` stays `fn __call` (`Callable`).
- **Unconditional capability rule:** Every closure inferred as `CallableMut` (`mutating fn __call`) or `CallableOnce` (`take fn __call`) is unconditionally `!Copyable` and `!Frozen`, overriding field-level copyability. `Escapable` and `NoDeinit` still derive structurally from captured fields (`[mut x]` makes the closure `!Escapable`). Function items remain `Copyable`/`Frozen` (per effects) even when satisfying `CallableMut`/`CallableOnce` requirements.
- **Effect inference:** unannotated unboxed closures keep v1 minimal effect inference under default `@forbidSideEffects(Globals)`. Mutating/consuming synthesized `__call` bodies with no ambient effects infer at least `Contained` (not `Pure`); read-only closures retain v1 `Pure` inference. Explicit annotations remain exact allowlists/contracts; `@banEffects(...)` remains forbidden on concrete closure literals.
- **Local-target `@effects(Pure)` checking:** Calling a monomorphized `CallableMut` or `CallableOnce` inside `@effects(Pure)` follows LILA's local-target `@effects(Contained)` rule—permitted iff the closure itself is function-local/rvalue AND none of its captured `[mut x]` borrows or mutated targets trace to a non-local parameter or `self`. Track capture provenance for `[mut x]` as exclusive provenance of the captured path/root; `[var]`/`[take]` owned fresh fields do not inherit external mutable provenance solely from creation.
- **Pure-Read Conditions (Snapshot-First) on closure creation:** capturing `[take x]`, `[mut x]`, sync pointers, or effectful/mutating capture initializer expressions inside a Pure-Read Condition is rejected. Defining a closure with a pure `[var alias := expr]` initializer or local `var` mutations strictly inside its body remains permitted (though invoking `CallableMut` or `(take f)(...)` inside the condition is rejected).

**Closure body checking & lowering architecture note (implementation default):**

- Current synthesized `__call` is a plain `funcDecl` with explicit self parameter and no mutating/consuming receiver support; capture bindings in bodies are immutable and blanket v1 checks reject capture mutation/take/partial field moves (`ClosuresAndWhere`, `StatementChecking`, `EffectsAndAssignability`, `ExpressionChecking`).
- Implement a permissive/recording closure-body pass: mark capture bindings mutable/immutable by capture form, record `needsMutating`/`needsConsuming` when mutation/take of allowed capture kinds or `CallableMut`/`CallableOnce` capture invocation occurs, then finalize receiver mode and validate illegal operations (immutable `[x]` mutation with `[var x]` hint, mutation through `[take]` ptr requiring mutating, etc.).
- Add receiver tier/mode to `CheckedUnboxedCallableInfo`, `IRCallableStructTarget`, reflection metadata, and IR lowering. `mutating fn __call` receives mutable receiver access; call sites lower mutable receiver refs/temporaries when legal.
- `take fn __call` lowering default: compiler-internal unpacking prologue moves/copies capture fields into ordered local bindings and suppresses whole-`self` drop, letting normal move tracking/drop flags drop un-consumed fields in reverse capture order and moved fields zero times. Keep this internal to synthesized `__call` receivers; do NOT add general partial field moves to user code.

---

## 3. Unifying `invocation` With Unboxed `CallableOnce() -> R`

### 3.1 Desugaring Semantics

An invocation expression desugars directly in the frontend to an anonymous, uniquely owned (`!Copyable`, `!Frozen`) 0-argument unboxed closure struct satisfying `CallableOnce() -> R`:

```lila
// Source:
let job := invocation computeHash(cfg, take buf)

// Conceptual frontend desugaring:
struct __LilaInvocation_1 {
    private let __arg0: multiple const ptr Config
    private let __arg1: single mut ptr ByteBuf

    @effects(Pure) // derived from concrete/specialized target `computeHash`
    public take fn __call() -> Hash =
        computeHash(self.__arg0, take self.__arg1)
}
```

Default internal field naming: `__target` (when the target is a callable value) and `__arg0`, `__arg1`, … in evaluation order; these appear in `reflect.fields(F)`.

**Target capture modes (covering named functions, `Callable`, `CallableMut`, and `CallableOnce`):**

- Named `fn` / `where` helper (including instantiated `@effects(<Base>, Adapts)` generics): zero captured target state; `__call` inherits the concrete/specialized target's exact `LilaEffectSet` and `isPure`.
- `Callable` value (Copyable): `invocation cb(args...)` copies `cb` into `private let __target: F` (no `take` required; `cb` stays Live). If `cb` is `!Copyable` read-only `Callable` (e.g. captures non-copyable/deinit state), it requires explicit `take` and is stored owned (`private let`/`var` as needed) and invoked/consumed safely in `__call`.
- `CallableMut` value (`!Copyable`): requires explicit `invocation (take cb)(args...)` for a named variable (marking `cb` statically Moved), or no `take` for a fresh `CallableMut` rvalue. Stores `private var __target: F` and invokes `self.__target(args...)` inside `take fn __call` (where `self` is owned and mutable). Stateful `[var count := 0]` targets remain `Escapable` and thread-transferable; `[mut outer]` targets yield a local struct invocation (usable in `execute` and `scopedJoin`/`scopedRun`, rejected by `launch`/`offload`).
- `CallableOnce` value or `!Copyable` Callable: requires explicit `invocation (take cb)(args...)` for a named variable (marking `cb` Moved), or no `take` for a fresh rvalue. Stores `private let __target: F` and invokes `(take self.__target)(args...)` inside `take fn __call`.
- Parser/typechecker must accept invocation target expressions beyond named functions: callable variables/fields (`invocation cb(a)`), consuming targets `invocation (take cb)(a)`, fresh rvalue calls, and `(take cb)` callee syntax in general; preserve targeted diagnostics for non-callable targets.

**Eager evaluation order and cleanup (preserved verbatim):**

- Target value (if any) evaluates first, then explicit arguments evaluate left-to-right (supporting labeled arguments), then omitted default parameter expressions evaluate left-to-right in declaration order—before any `take` transfer commits.
- Argument evaluation uses temp/cleanup guards so a later trap drops earlier evaluated-owned temps, and only after all succeed does capture struct construction / moved-variable commit occur (match existing invocation failure cleanup test). Omitted defaults are checked against caller effects and never widen `__LilaInvocation_N.__call`'s derived `LilaEffectSet`.

**Argument capture rules by target parameter mode:**

- Copyable by-value / auto-borrowed parameter: copy into `private let` field.
- `!Copyable` argument to an auto-borrowed read-only parameter (e.g. `fn inspect(g: Graph)`):
  - Addressable variable/place (`invocation inspect(g)`): capture as `view Graph` into a local struct field (Read-locking `g`; valid in `execute` and `scopedJoin`/`scopedRun`, rejected by `launch`/`offload` as `!Escapable`).
  - Fresh rvalue (`invocation inspect(Graph())`): move into an owned `private let` field (`Escapable`), passed to `inspect(self.__arg0)` and dropped at end of `__call`.
- `take` parameter (or fresh `!Copyable` rvalue to a `take` parameter): move into `private let` field via Generalized `take`; moved out inside `take fn __call`.
- `view T` parameter: capture `view T` into a local struct field (lexical Read lock on root).
- `mut T` parameter: capture `mut T` into a local struct field (Exclusive lexical lock on root).
- Borrow-only mutable local (`local MutSlice<T>`): capture via Exclusive reborrow (or `take` if target parameter is `take`), yielding a local struct carrying the Exclusive lock.
- Named functions/args `Callable*(view T)` compatibility rule applies consistently; argument evaluation/coercion should not alter eager order or double-drop.

**Deterministic teardown & uniqueness:** Because `__LilaInvocation_N` lowers `__call` as `take fn __call`, an unboxed invocation is always `!Copyable` and `!Frozen` even when all captured arguments are Copyable (it is structurally `Escapable`/`NoDeinit` based on fields). Dropping an unexecuted invocation destroys captured owned fields (and captured target, if any) in reverse declaration order and enforces their `effectiveDeinitEffects` via normal struct drop checking.

### 3.2 Replacing `take comptime` on Concurrency Primitives (stdlib usages removed; syntax kept deprecated)

Because `F` preserves every captured argument's type and the target's `LilaEffectSet` through monomorphization, `execute`, `std.threads.launch`, `std.parallel.offload`, `join2–join4`, `scopedJoin2–scopedJoin4`, and `scopedRun2–scopedRun4` drop `take comptime` from their standard-library signatures:

```lila
// 1. Synchronous execution (Adapts: propagates F's concrete effects; works in Pure on local jobs)
@effects(Contained, Adapts)
public fn execute<R, local? F: CallableOnce() -> R>(take job: F) -> R {
    return (take job)()
}

// 2. Thread launch (rejects Globals; validates transferability & caller effects via comptime reflect.*)
@effects(Threads)
public fn launch<R, F: @banEffects(Globals) CallableOnce() -> R>(
    take job: F
) -> single const ptr LiThreadHandle<R>

// 3. Worker-pool offload (non-ambient; validates pool transferability via comptime reflect.*)
@effects(Contained)
public fn offload<R, F: @effects(Contained) CallableOnce() -> R>(
    take job: F
) -> single const ptr Pending<R>

// 4. Heterogeneous fork-join (join2..join4; R1..Rk: Escapable & non-Void)
@effects(Contained)
public fn join2<R1, R2,
                F1: @effects(Contained) CallableOnce() -> R1,
                F2: @effects(Contained) CallableOnce() -> R2>(
    take a: F1,
    take b: F2
) -> (R1, R2)

// 5. Scoped borrowed fork-join (scopedJoin2..4 & scopedRun2..4; permits !Escapable view/mut captures)
@effects(Contained)
public fn scopedJoin2<R1, R2,
                      local? F1: @effects(Contained) CallableOnce() -> R1,
                      local? F2: @effects(Contained) CallableOnce() -> R2>(
    take a: F1,
    take b: F2
) -> (R1, R2)

@effects(Contained)
public fn scopedRun2<local? F1: @effects(Contained) CallableOnce() -> Void,
                     local? F2: @effects(Contained) CallableOnce() -> Void>(
    take a: F1,
    take b: F2
) -> Void
```

- Zero call-site breakage on existing invocation calls: `std.threads.launch(invocation worker(take buf))`, `std.parallel.offload(invocation compute(cfg))`, `scopedRun2(invocation sortInPlace(mut pair.left), invocation sortInPlace(mut pair.right))`, `execute(take inv)` keep identical syntax—now also accepting 0-argument closures directly (`std.parallel.offload(fn [cfg, take buf] () = compute(cfg, take buf))`) and deferred jobs returned/wrapped by generic helpers.
- Caller effect verification in `std.threads.launch`: inside `launch`'s `comptime { ... }` block, `reflect.sideEffects(F)` is verified against `reflect.callerPermitsSideEffect(eff)` (including inside `@effects(<Base>, Adapts)` bodies, checking against enclosing specialization summary per `SIDE_EFFECTS.md` §8).
- Transferability checks in concurrency std functions use `reflect.fields(F)` and `reflect.typeOf(R)` / field types rather than `reflect.args(inv)` for unboxed generic jobs:
  - `launch`: check transferability of captured fields (`allowLocal: false`, `allowSync: true`, `forbidGlobals` boundary) and `R`, in addition to caller effect coverage and `@banEffects(Globals)` on job.
  - `offload`/`join2–4`: validate value types with `allowLocal: false`, `noSync: true`, non-ambient effects for callbacks and returns; `offload`/join reuse existing `validateParallelValueType`.
  - `scopedJoin`/`scopedRun`: validate with `allowLocal: true`, `noSync: true`; existing `validateScopedParallelType` semantics (view/mut/local slices/local deinit guards allowed; exposed `link U`, `sync`, nested handles/erased callables, ambient deinit rejected; sealed isolated object via one view/mut root).
  - Within-call exclusivity across sibling arguments still enforces disjoint lexical borrow locks (field-disjoint `mut pair.left`/`mut pair.right` accepted; overlapping mut/mut or mut/view rejected).
- **Runtime lowering (LilaVM & C) — default architecture:**
  - Introduce heap task payload/trampoline mechanism for `launch`/`offload`/`join2–4`: payload holds moved `job: F`; compiler synthesizes per-monomorphization run thunk `run(void* payload) -> R` (invokes `(take job)()`) and drop thunk `drop(void* payload)` (destroys `F` if a queued `Pending<R>` / unrun task is cancelled/dropped). Do not reuse old `LilaInvocation` box for generic jobs.
  - Scoped fork-join (`scopedJoin2–4`/`scopedRun2–4`): every running worker joins before return or trap unwind, so `job: F` stays on caller stack frame and passes a direct stack pointer to scoped runner with zero task-payload heap allocation for `F` (worker bookkeeping may allocate queue records). Preserve Sink/trap ordering and cleanup.
  - Keep internal `__pipeSpawn`/erased Invocation paths where needed by `std.parallel.pipe` workers; direct erased lowering in expected `single const ptr Invocation<Void>` context covers `invocation adapter(...)` internal uses.
  - `take comptime` syntax/internal specialization support remains accepted but deprecated; remove its usages from the std concurrency stack (and remove/retire `parallelInvocationTakeComptimeFunctions` gating as appropriate while preserving `take comptime` behavior for user APIs/tests).

### 3.3 Type-Erased `single const ptr Invocation<R>` (Heterogeneous Tasks Only)

`single const ptr [@effects(...) | @banEffects(...)] Invocation<R>` is retained strictly as an explicit heap-boxed type-erasure handle for heterogeneous task storage (e.g. `Array<single const ptr Invocation<Int>>`):

- **Exact expected-type propagation for direct erased lowering:** Unannotated `let inv := invocation f(args...)` always infers the unboxed struct `__LilaInvocation_N`. Direct erased `single const ptr Invocation<R>` lowering (zero double allocation) triggers when `invocation f(args...)` or a 0-arg closure literal appears in one of these five concrete expected-type contexts:
  1. Explicitly typed `let` / `var` binding (`let inv: single const ptr Invocation<Int> := invocation ...`).
  2. Assignment RHS to an existing `single const ptr Invocation<R>` variable, field, or subscript.
  3. Call argument where the parameter type is concretely `single const ptr Invocation<R>`.
  4. `return` statement inside a callable returning `single const ptr Invocation<R>`.
  5. Typed container, tuple, or union-variant literal expecting `single const ptr Invocation<R>` (e.g. `Array<single const ptr Invocation<Int>>`, `Some(invocation ...)` with expected `Optional<single const ptr Invocation<Int>>`).
- Ensure expected types propagate through all five contexts in the type checker.
- **Explicit boxing from an unboxed `CallableOnce() -> R`:** Writing `let inv: single const ptr Invocation<R> := take job` explicitly heap-boxes an `Escapable` `CallableOnce() -> R` value. Default: allow this explicit `take job` boxing in any expected `single const ptr Invocation<R>` context (not just `let`), matching LILA's no-new rule. Boxing a `!Escapable` (local) job or a sync-capturing job into `single const ptr Invocation<R>` is rejected (`!Escapable` / no reachable sync behind `single const ptr`).
- **Capabilities & erased-capture deinit effect mapping:** `single const ptr Invocation<R>` is `Escapable`, `!Copyable`, `!NoDeinit`, `!Frozen`, and satisfies `CallableOnce() -> R` (so `execute(take inv)` works unchanged).
  - Every effect annotation on `Invocation<R>` lowers to a concrete `LilaEffectSet E_allowed`: `@effects(Y)` = `Y`; `@banEffects(X)` = `LilaEffectSet.all - X`; implicit default `@banEffects(Globals)` = `{Outside, Concurrency, Blocking}` (plus local-mutation bit as existing `LilaEffectSet` canonical representation).
  - At creation / boxing time: require `effectiveDeinitEffects(field) ⊆ E_allowed` for every captured field, AND require `satisfiesPureDeinit(field)` when box is `@effects(Pure)`.
  - At drop sites: if box is `@effects(Pure)` or `@effects(Contained)`: `effectiveDeinitEffects(box) = Contained` and `satisfiesPureDeinit(box) == true`; otherwise: `effectiveDeinitEffects(box) = E_allowed` and `satisfiesPureDeinit(box) == false`.
  - `single const ptr Invocation<R>` is unconditionally rejected by transferability in `launch`, `offload`, `join2–4`, `scopedJoin2–4`, `scopedRun2–4`, `std.parallel.pipe`, and `std.channels.*`.
- **Reflection/representation default:** internal `LilaType.invocation(returnType:effects:)` remains the pointee payload type; user-facing handle `single const ptr Invocation<R>` is `.pointer(.single, .invocation)`; report `reflect.kind(T) == "invocation"`, `reflect.isInvocation(T) == true`, `reflect.isPointer(T) == false` for the user-facing handle (and consistently for bare `.invocation` compatibility annotations). Keep bare `Invocation<R>` parsing/capability behavior for compatibility with existing capability lattice tests/allow diagnostics unless intentionally migrated. Keep rejecting `multiple const ptr Invocation<R>`.

---

## 4. Aligning Legacy Erased & Boxed Function Types

### 4.1 Plain `(P...) -> R`: Strictly Non-Capturing 1-Word Function Pointer

Plain `[@effects(...) | @banEffects(...)] ([take] P1, ...) -> R` drops v1's hidden capture box and becomes a guaranteed non-capturing, zero-allocation 1-word raw function pointer:

- **Allowed values:** named functions (`fn`), `where` helpers, non-capturing closure literals (`fn (x: Int) -> Int = x + 1`), and 0-capture unboxed closure variables (subject to effect subtyping).
- **Rejected values:** Any capturing closure literal (`fn [x] (y) = x + y`) is a compile-time error when coerced/assigned to plain `(P...) -> R`, with a diagnostic guiding the user to:
  - use an unannotated binding / generic `Callable` / `CallableMut` / `CallableOnce` parameter (zero allocation), or
  - annotate with `single const ptr (P...) -> R` or `view (P...) -> R` for explicit type-erased storage.
- **Frozen, NoDeinit & thread transferability restored:** Because `(P...) -> R` can never hide a capture environment:
  - Non-ambient `(P...) -> R` (`@effects(Pure)` or `@effects(Contained)`) satisfies `Frozen` (and `Escapable`, `Copyable`, `NoDeinit`). Ambient function types are `Copyable`/`NoDeinit` but not `Frozen`.
  - `std/internal/transfer.lila` accepts bare plain `(P...) -> R` (`reflect.isFunction(t)`) whenever its `LilaEffectSet` satisfies the boundary (`!Globals` for launch/channels/pipe.stageIO; `Contained`/`Pure` for offload/join/scoped/pipe.stage).
  - `multiple const ptr` of plain non-ambient `(P...) -> R` is permitted (`Frozen` pointee); update current `isFrozenType` special case that rejects all function pointees and old v1 negative tests accordingly. `multiple const ptr` of boxed erased functions remains `!Frozen`.
- **Runtime/ABI change (important — v1 `.function` is capture-boxed):**
  - Current `.function` lowers to C `LilaClosure { fn, env }` with `LilaClosureEnv*` thunks and VM `.closure(fid, caps)`. Plain function types must become a distinct raw representation:
    - C: bare `R (*)(P...)` C function pointer (C FFI callback compatible), no env parameter/capture cells; delete atomic `LilaClosureEnv.rc` refcounting for plain tier.
    - LilaVM: `.function(funcID)` with zero `VMCaptureCell` allocation.
    - Keep a separate IR/VM/C representation for boxed/local erased closures (`single const ptr`/`view`), with unique non-atomic teardown for `single const ptr` and stack-local handling for `view`. Update call-indirect/equality/format/retain-release/trace/closure lowering/portable IR/cache DTOs accordingly.

### 4.2 Explicitly Type-Erased Closures (`single const ptr (P...) -> R` & `view (P...) -> R`)

Boxed and local erased closures remain strictly for heterogeneous collections (`Array<single const ptr (Int) -> Int>`) and non-generic dynamic dispatch:

| Property | `single const ptr (P...) -> R` | `view (P...) -> R` |
| :--- | :--- | :--- |
| Capabilities | `Escapable`, `!Copyable`, `!NoDeinit`, `!Frozen` | `!Escapable`, `Copyable`, `NoDeinit`, `!Frozen` |
| Permitted captures | Copyable Escapable values + generalized `[take x]` (`!Copyable & Escapable`: single ptr, isolated object, deinit types, channels, destructive `Optional<T>`) | Copyable & NoDeinit values (`Frozen`, multiple const ptr, view U, local Slice<U>, Optional<view U>, read-only `link T`) |
| Forbidden captures | `!Escapable` (`view`, `mut`, local), `sync (const \| mut) ptr`, non-link isolated fields, `[var ...]`/`[mut ...]` | `mut U`, local MutSlice<T>, `[take x]`, `!NoDeinit` (deinit types), `sync (const \| mut) ptr`, `[var ...]` |
| Effects | Default `@banEffects(Globals)`; explicit `@effects(Globals*)` opt-in permitted | Default `@banEffects(Globals)`; explicit `@effects(Globals*)` opt-in permitted |
| Erased deinit invariant | Exact same `E_allowed` mapping as `single const ptr Invocation<R>` (§3.3) | N/A (all captures NoDeinit) |
| Thread/channel transfer | Rejected by transferability (`captures erased`) | Rejected (`!Escapable` and captures erased) |

- Intentional `!NoDeinit` trade-off: `single const ptr (P...) -> R` allows deinit captures via generalized `[take x]`, erases deinit presence, and is always `!NoDeinit` (matching `single const ptr Invocation<R>`). Stateless callbacks in synchronized-object fields or isolated `link` nodes use plain non-capturing (P...) -> R (NoDeinit, Frozen if non-ambient).
- Current erased closure capture validation rejects deinit/sync/isolated objects and only accepts limited `[take]` on `single ptr`; relax for `single const ptr (P...) -> R` per table and add `E_allowed` deinit invariant checks at closure creation/boxing. Current `validateClosureAnnotations` forbids `Globals` on all erased closures; allow explicit `@effects(Globals*)` opt-in on boxed/local erased closures per table while keeping default `@banEffects(Globals)` and forbidding `@banEffects(...)` on concrete closure literals.
- Explicit boxing from unboxed closures:
  - In an explicitly annotated `single const ptr (P...) -> R` context, a closure literal lowers directly into the heap-boxed erased closure (zero double allocation).
  - An already-bound Escapable unboxed **read-only `Callable`** closure variable `c` can be explicitly boxed via `let b: single const ptr (P...) -> R := take c` (or `c` if Copyable), provided `c` has no reachable `sync (const | mut) ptr` captures and satisfies the `E_allowed` deinit invariant. Default: reject boxing `CallableMut`/`CallableOnce` closures into erased function types (they cannot be safely called through a non-consuming erased function); use `single const ptr Invocation<R>` for one-shot erasure.
- Runtime cleanup: `single const ptr (P...) -> R` is uniquely owned, never shared across threads, and requires no atomic refcounting in C (plain free after running captured destructors in reverse order); strictly single-task in LilaVM. `view` local erased closures use local-stack lifetimes.

---

## 5. Exhaustive Standard Library Callback Migration (`@effects(<Base>, Adapts)`)

Making plain `(P...) -> R` strictly non-capturing requires migrating every synchronous callback-taking API in std to `<local? F: CallableMut/Once(...)>` with `@effects(<Base>, Adapts)`. No general generic methods on user object/union declarations are introduced.

### 5.1 Complete Free-Function Migration Table

Every existing container/element parameter type is preserved; only the callback parameter, effect annotation, and (where noted) consuming `take` ownership change. Preserve existing parameter names/labels/order and existing generic type parameter names/order where possible (use `Fn` for callback type params where a `F` name already exists, e.g. `std.result.mapErr<T, E, F, local? Fn: ...>`).

| Module | Function(s) | Effect Annotation | Callback Bound & Mode | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `std.prelude` / core | `execute` | `@effects(Contained, Adapts)` | `local? F: CallableOnce() -> R`, `take job: F` | Replaces compiler-hardcoded `execute`/`__executeInvocation`; usable in `@effects(Pure)` on local jobs. Make available through prelude auto-open/resolution without breaking unqualified `execute(...)`. |
| `std.collections` | `map, filter, fold, any, all, find, countWhere, sortBy` | `@effects(Contained, Adapts)` | `local? F: CallableMut(...), take f: F` | Exhaustive list of all 8 callback algorithms in `std/collections/algorithms.lila`; `fold/any/all` widen base from Pure to `@effects(Contained, Adapts)` (still directly callable in `@effects(Pure)` and Pure-Read Conditions on read-only inputs + Pure closures). Preserve param names (`f`, `pred`, `combine`, `cmp`) and existing callback parameter modes (`T`, `(Acc,T)->Acc`, `(T,T)->Int`). |
| `std.optional` | `unwrapOrElse, orElse, map, filter, andThen` | `@effects(Contained, Adapts)` | `local? F: CallableOnce(...), take f: F` | Exhaustive list of all 5 callback helpers (`std/optional/optional.lila`). `unwrapOrElse`/`orElse`: `CallableOnce() -> T` / `CallableOnce() -> Optional<T>`. `map`: `CallableOnce(take T) -> U`; `andThen`: `CallableOnce(take T) -> Optional<U>`. `filter`: intentionally switches to consuming `take opt: Optional<T>, T: Escapable`, callback `CallableOnce(view T) -> Bool`. Keep labels (`fallbackFn` for unwrapOrElse, `pred` for filter, `f` for others). |
| `std.result` | `unwrapOrElse, orElse, map, mapErr, andThen` | `@effects(Contained, Adapts)` | `local? Fn: CallableOnce(...), take f: Fn` | Exhaustive list of all 5 callback helpers (`std/result/result.lila`). `unwrapOrElse`/`orElse`/`mapErr`: `CallableOnce(take E) -> ...`; `map`/`andThen`: `CallableOnce(take T) -> ...`. Preserve existing type params `<T,E,F>` names/order; callback param name `Fn` avoids clash with error type `F`. |
| `std.parallel.pipe` | `forEach` | `@effects(Channels, Threads, Blocking, Adapts)` | `local? F: @banEffects(Globals) CallableMut(take T) -> Void`, `take sink: F` | Upgrade v1 `Callable` to `CallableMut` + `take sink: F`; inside bind `var sinkMut := take sink` and pass `mut sinkMut` to `__pipeCallSinkGuarded<T, F>`. Requires intrinsic type checker/IR/VM/C updates so sink mutation persists across items (currently sink is passed/copied into child VM). |

Parallel multi-worker APIs already migrated in v1 — unchanged except benefiting from new tier/capability rules: `std.parallel` Layer 2 (`map`, `forEachMut`, `mapChunks`, `forEachChunkMut`, `foldChunks`) and `std.parallel.pipe` middle stages (`stage`, `filterMap`, `flatMap`, `stageIO`) remain multi-call `Callable` (`& Frozen` / `& Copyable`).

### 5.2 Built-In Prelude & Collection Method Desugaring

Existing method syntax on compiler-built-in types upgrades to `CallableOnce` with `@effects(Contained, Adapts)` effect propagation via frontend desugaring (zero general generic-method machinery required for user declarations):

| Built-In Type | Method(s) | Effect Propagation | Callback Bound & Semantics |
| :--- | :--- | :--- | :--- |
| `Optional<local? T>` (`T: Escapable`) | `take fn unwrapOrElse`, `take fn orElse`, `take fn filter` | `@effects(Contained, Adapts)` | Desugar directly to `std.optional.{unwrapOrElse, orElse, filter}` (`CallableOnce`); `filter` intentionally switches to consuming `take fn` (unlocking `!Copyable T`, while `Copyable Optional<T>` stays source-compatible via auto-copy); preserve Pure-Read condition rejection for `Optional<sync (const \| mut) ptr C>` via updated callback detection for generic `Callable*` params. |
| `Result<local? T, local? E>` (`T, E: Escapable`) | `take fn unwrapOrElse` | `@effects(Contained, Adapts)` | Desugar directly to `std.result.unwrapOrElse` (`CallableOnce(take E) -> T`); preserve Pure-Read rejection for `Result<sync ..., E>`. |
| `Array<T>`, `FixedArray<T, N>`, `Slice<T>`, `MutSlice<T>` | `withSlice(start, end, take body)`, `withMutSlice(start, end, take body)` | `@effects(Contained, Adapts)` | Accept `local? F: CallableOnce(local Slice<T>) -> R` / `CallableOnce(local MutSlice<T>) -> R` (`R: Escapable`); `withSlice` only Read-locks `self` (so `self` is not in `bodyMutatedParamIndices` — works in `@effects(Pure)` and Pure-Read Conditions when body is read-only/pure); `withMutSlice` Exclusively locks `mut self` (works in `@effects(Pure)` only on function-local arrays and is rejected in Pure-Read Conditions). |

**Built-in method implementation defaults:**

- Current `Optional`/`Result` callback methods are defined in `TypeEnv` and monomorphized union methods; `std.optional`/`std.result` modules are not currently auto-opened by `std.prelude`. Desugar method calls in `MemberAndOperatorChecking` into canonical calls to those std functions (implicitly loaded/reachable without exposing names in user scope), preserving labels, consuming receiver resolution, receiver-vs-argument borrow checks, Pure-Read snapshot checks, and diagnostics mentioning the original method name (e.g. `filter`/`unwrapOrElse`) where existing tests expect them.
- Update `shouldSkipBuiltInUnionMethod` (Optional `filter` no longer skipped for `!Copyable T`; still gated on `Escapable`), built-in method metadata (`take fn` for `filter`), and monomorphization/type-checker gating.
- Update `PureReadConditionValidator.forbidBuiltInContainerCallbackIfSyncPtr` to detect generic `Callable*`-bound callback parameters, not only erased `.function` params.
- Current `withSlice`/`withMutSlice` special case in `MemberAndOperatorChecking.checkWithSliceMethodCall` expects an erased function and rejects call-site markers; rework it to synthesize/expect unboxed `CallableOnce`, support `take body` markers/copying, infer omitted closure return types as today, and participate in Adapts summary/mutation reporting.

### 5.3 `std.prelude`/`execute` and `pipe.forEach` implementation notes

- Move `execute` from hardcoded `CallChecking` name intercept / `__executeInvocation` intrinsic to a real generic std function (or canonical prelude binding) with the §3.2 signature. Ensure `execute(take inv)` works unchanged for unboxed invocations and `single const ptr Invocation<R>`, and Pure local-job behavior matches §1.2.
- `__pipeCallSinkGuarded<T, F>` must accept `mut sink` (`F` or pointer type as designed), check `F: @banEffects(Globals) CallableMut(take T) -> Void`, record concrete sink effects into Adapts collectors, lower mutation through the caller's `sinkMut` so state persists across all items, and update VM (`VMPipe.swift`) and C (`CIntrinsicEmitter.swift`) emitters plus IR intrinsic metadata/caches. Current `PipeChecking` ignores argument markers and accepts only value sink; update both checking and runtime.

---

## 6. Reflection (`reflect.*`) & Transferability (`std/internal/transfer.lila`)

### 6.1 Updated `reflect.*` Contract

| Query | v2 Semantics |
| :--- | :--- |
| `reflect.kind(T)` | `"function"` (strictly non-capturing plain `(P...) -> R`), `"functionItem"` (`__LilaFnItem_*`), `"closure"` (unboxed `__LilaClosure_N` across all 3 tiers & desugared `__LilaInvocation_N`), `"invocation"` (`single const ptr Invocation<R>` user-facing erased handle; bare `.invocation` compatibility consistent), `"pointer"` (incl. erased `single const ptr (P...) -> R`, `view (P...) -> R`) |
| `reflect.isFunction(T)` | `true` strictly for plain non-capturing `(P...) -> R` |
| `reflect.isUnboxedCallable(T)` | `true` for `"closure"` (all 3 tiers + desugared invocation) and `"functionItem"` (`isStruct(T)` remains false) |
| `reflect.isInvocation(T)` | `true` for the `single const ptr Invocation<R>` user-facing handle (and consistent with §3.3 default for bare `.invocation`); `false` for other pointers/functions |
| `reflect.isPointer(T)` | `false` for user-facing `single const ptr Invocation<R>` handle per default; true for erased function pointers |
| `reflect.fields(T)` | Captured fields on `"closure"` (including captured target `__target` and arguments `__arg0...` on desugared invocation; `isMutable`/`isPublic`/`isIsolated` per §2.1); `[]` on `"functionItem"` |
| `reflect.sideEffects(T)` / `hasSideEffect` / `isPure` | Works on `"function"`, `"functionItem"`, `"closure"`, and `"invocation"` `ReflectType` handles (reporting specialized Adapts effects and stamped erased `Invocation<R>` effects) |
| `reflect.deinitSideEffects(T)` | Shallow; for callables returns `[Pure]`; for `single const ptr Invocation<R>` and `single const ptr (P...) -> R` reports the §3.3/§4.2 `E_allowed`/`Contained` mapping; update VM `deinitEffects` to share/mirror type-checker logic (currently returns pure for most non-struct types) |
| Capability queries (`isEscapable`, `isLocal`, `isCopyable`, `isNoDeinit`, `hasDeinit`, `isFrozen`) | Full v2 structural/tier/pointer-kind semantics (§1.1, §2.2, §4.1, §4.2); synthesized closure fields mutability reflected per §2.1 |

### 6.2 Unified `std/internal/transfer.lila` Rules

Implement a shared recursion with explicit boundary options (`forbidGlobals` vs require `Contained`, `allowSync`, `allowLocal`, `behindSinglePtr`) used by `std/internal/transfer.lila` and `std/parallel/parallel.lila` (`validateParallelValueType` / `validateScopedParallelType`) to avoid drift.

**Accepts:**

- Plain non-capturing `(P...) -> R` (`reflect.isFunction(t)` directly, NOT behind a pointer) whenever its `reflect.sideEffects(t)` satisfies the boundary:
  - `!Globals` (no `GlobalsRead`/`GlobalsWrite`) for launch/channels/pipe.stageIO;
  - `Contained`/`Pure` for offload/join2–4/scopedJoin2–4/scopedRun2–4/pipe.stage.
- Unboxed callables (`reflect.isUnboxedCallable(t)` — function items, closures of all 3 tiers, and desugared invocation): accepted when `reflect.sideEffects(t)` satisfies the boundary AND every captured field in `reflect.fields(t)` recursively passes the boundary's transferability check (including `allowLocal: true` for scopedJoin/scopedRun, `noSync: true` for offload/join/scoped/pipe, `forbidGlobals` for launch/channels, and transitive `reflect.deinitSideEffects` effect checks).
- Existing accepted values: `Frozen`, transferable isolated objects/pointers, `single (const|mut) ptr` (with sealed isolated rules), `multiple const ptr` of `Frozen`, `sync (const|mut) ptr` when `allowSync`, containers/composites/tuples recursion.

**Unconditionally rejects:**

- Type-erased capturing closures: `reflect.isPointer(t) && reflect.isFunction(reflect.pointee(t))` (i.e. `single const ptr (P...) -> R` and `view (P...) -> R`, and any composite containing them).
- Type-erased `Invocation<R>`: `reflect.isInvocation(t)` (`single const ptr Invocation<R>` and any composite containing it).
- Existing bans: `!Escapable` when `allowLocal: false`, bare isolated object when disallowed, standalone `link T`, `Invocation`/`LiThreadHandle`/`Pending`, nested `Pipe`, `sync` when `noSync`, types with ambient/forbidden `deinit` effects, mutable `multiple ptr`, `Void` in pipe helpers.

---

## 7. Target Unified Callable Model

| Layer | Type / Syntax | Allocation | Thread-Safe? | Primary Use |
| :--- | :--- | :--- | :--- | :--- |
| Unboxed callables (default) | `Callable`, `CallableMut`, `CallableOnce` (incl. invocation & named fn items) | None (inline struct / 0-byte item) | Checked structurally via `Frozen` / `reflect.fields(F)` | `std.parallel` (Layers 1–2, offload, scopedJoin/scopedRun), pipe, launch, execute, stdlib combinators |
| Raw function pointer | `(P...) -> R` (strictly non-capturing) | None (1-word pointer) | Yes (`Frozen` & `NoDeinit` if non-ambient; `!Globals` for launch) | Stateless dispatch tables, `Frozen` fn fields, synchronized object / link callbacks, C FFI |
| Type-erased boxed callables | `single const ptr (P...) -> R`, `view (P...) -> R`, `single const ptr Invocation<R>` | Heap / fat pointer / box | No (captures erased; current-thread only) | Heterogeneous Arrays of capturing closures or one-shot tasks |

---

## 8. Implementation Guidance By Area / Watchlist

### Parser & AST (`LilaParser`, `LilaAST`, `LilaCacheDTOs`)

- Parse `CallableMut`/`CallableOnce` everywhere `Callable` is parsed; update `builtInTypespecNames`, sealed checks (`implements` diagnostics), `TypespecAndGenericParsers`, `ASTDeclarations`, `ASTTypesAndEffects`, cache DTOs, visitors, substitution, module resolution/reachability, structural fingerprints, diagnostics formatting.
- Parse capture forms with expression initializers and `var`/`mut` modes; extend `LilaCaptureSpec` and all exhaustive switches/cache DTOs/visitors/lowering.
- Parse `(take f)(args...)` call syntax and invocation callable target forms; ensure postfix calls on parenthesized closure/invocation/take expressions parse and lower.
- Add callable tier/receiver mode + capture field mutability metadata to cache DTOs and bump:
  - `Sources/LilaCompiler/LilaCompilationCache.swift` `schemaVersion`
  - `Sources/LilaCompiler/LilaCacheDTOs/CoreAndIRPrimitivesDTOs.swift` `LilaCacheDTOFormat.version`
  - `Sources/LilaCompiler/LoweredProgramCacheIdentity.swift`
  - portable IR/chunk DTO versions as needed
- Keep exhaustive switches free of `default:` on compiler enums; expand cached check-state/DTO serialization for new fields.

### Type Checker / Typespec Checker / Adapts (`LilaTypeChecker`, `LilaTypespecChecker`)

- Add tier to `LilaTypespecExpr.callable`, `CallableCapability`, `CheckedUnboxedCallableInfo`, `ConcreteCallableSignature`, `concreteCallableInfo`, `unboxedCallableInfo`/`unboxedCallableCalls`.
- Implement satisfaction matrix (`tierRank`), `Callable*(take P)` and `Callable*(view P)` parameter matching, non-sync-bearing check for `view P` rule, intersection rules/conflicts, and type-level `constraintImplies`.
- Enforce call-site rules (`let` vs `var`/mut for `CallableMut`, `(take f)` vs direct/fresh rvalue for `CallableOnce`, direct named Callable restrictions, Pure-Read rejections, diagnostics without internal names).
- Implement automatic receiver inference and capture-mode checks, sync capture allowlist/exemptions, field mutability metadata, capability overrides, `Callable*` closure effect inference.
- Implement invocation desugaring/expected-type direct erasure/explicit boxing/capture argument rules/eager evaluation cleanup; keep `take comptime` syntax working.
- Update Adapts category (1) for all tiers and `(take f)`, and `bodyMutatedParamIndices` exclusion for local take-param transfers.
- Update `PureReadConditionValidator.forbidBuiltInContainerCallbackIfSyncPtr` for generic `Callable*` params, sync capture creation/args, and CallableMut/once call rules.
- Update `shouldSkipBuiltInUnionMethod`, built-in Optional/Result method desugaring in `MemberAndOperatorChecking`, `withSlice`/`withMutSlice`, `execute` prelude resolution, and `pipe.forEach`/intrinsic checking.

### IR / VM / C Backend / Runtime

- IR/VM/C separation of plain raw function pointer vs boxed/local erased closure; update `IRType`, `IRFunctionSignature`, `LoweredAST`, portable IR, cache DTOs, lowerers, C types/thunks/retain-release/trace/format/equality/call-indirect/intrinsics, VM value/closure handling and comptime evaluator.
- Callable struct receiver modes/targets: extend `IRCallableStructTarget` (receiver tier/mode), call lowering for read-only/mutating/consuming receivers, `std.parallel`/pipe/VM/C target consumers, and reflection metadata.
- New concurrency task payload/trampoline lowering for `launch`/`offload`/`join2–4`/scoped APIs; update `Runtime/C/lila_runtime.h/.c`, VM intrinsics/thread coordinator/parallel pool/pipe, `CIntrinsicEmitter`, intrinsic metadata/DTOs, and remove old Invocation-box assumptions where superseded while keeping internal pipe/erased paths as needed.
- `__pipeCallSinkGuarded` mutable sink ABI and mutation persistence across items.
- Update comptime evaluator (`LilaVMComptimeEvaluator`, `ComptimeElaborator`, `LilaReflectTypeQueries`, `ReflectMetadata`) for callable tiers, field mutability, invocation handles, reflect kind/isInvocation/fields/sideEffects/deinitSideEffects, and comptime invocation of new `__call` modes.

### Standard Library

- `LilaStandardLibrary/std/prelude` / core: add real generic `execute`.
- `LilaStandardLibrary/std/threads/threads.lila`: new generic `launch` signature/comptime checks.
- `LilaStandardLibrary/std/parallel/parallel.lila`: new generic `offload`, `join2–4`, `scopedJoin2–4`, `scopedRun2–4` signatures/checks; update transfer validators for plain functions, unboxed closures, erased rejection; retain Layer 2 Callable/Frozen APIs.
- `LilaStandardLibrary/std/parallel/pipe/pipe.lila`: migrate `forEach` to `CallableMut` + `take sink` + mutable intrinsic call; update `__pipeSpawn`/intrinsics as needed; stages unchanged.
- `LilaStandardLibrary/std/collections/algorithms.lila`: migrate all 8 callback algorithms to gated/Adapts `CallableMut`/`take` and use local `var fMut := take f`; preserve labels/types.
- `LilaStandardLibrary/std/optional/optional.lila` & `std/result/result.lila`: migrate all 5 callback helpers each to `CallableOnce`/`take`/`Contained, Adapts`; update `filter` to consuming `take opt` + `CallableOnce(view T) -> Bool`; preserve labels/type params.
- `LilaStandardLibrary/std/internal/transfer.lila`: shared boundary-aware transferability rules; accept non-capturing plain functions with effect checks; reject erased closure pointers and erased Invocation; keep no-sync/globals/deinit checks.
- Add `LilaStdlibNames` entries/update intrinsic metadata sets; remove obsolete `*With`/take-comptime function markers only where no longer needed.

### Existing Tests / Migration & Documentation

Expect intentional test migrations (update tests, not weaken semantics):

- Plain `(P...) -> R` annotations with capturing closures (many existing tests) now error or must use explicit `single const ptr`/`view`/generic `Callable`.
- Capability lattice expectations: non-ambient plain functions Frozen true; `single const ptr (P...) -> R` NoDeinit false; erased Invocation deinit mapping; CallableMut/Once closures !Copyable/!Frozen.
- `let inv := invocation ...` now unboxed CallableOnce closure (not `Invocation<R>` pointer); equality/print diagnostics must use user-facing callable display (e.g. `CallableOnce() -> Int` / callable display, no internal `__LilaInvocation`/`__call` leaks); update existing expected messages. Explicit `single const ptr Invocation<R>` contexts still work.
- `std.optional.filter` consumers/`view T` compatibility; `std.threads.launch`/`offload`/`join`/scoped tests; `pipe.forEach` sink tests; `withSlice` tests; `std.collections` tests.
- Keep `take comptime` existing tests passing (feature kept/deprecated) while adding tests that generic concurrency APIs no longer require it.
- Update living docs per AGENTS.md:
  - `docs/LANGUAGE_REFERENCE.md`
  - `docs/language/CLOSURES.md`
  - `docs/language/TYPESPECS_AND_GENERICS.md`
  - `docs/language/SIDE_EFFECTS.md`
  - `docs/language/INVOCATIONS_AND_THREADS.md`
  - `docs/language/PARALLEL.md`
  - `docs/language/PARALLEL_PIPE.md`
  - `docs/language/STANDARD_LIBRARY.md`
  - `docs/language/POINTERS_AND_OWNERSHIP.md`
  - Scrub remaining legacy "v1"/"Level 1" capture/closure wording in CLOSURES/POINTERS docs during this pass; document `take comptime` as deprecated and the `Callable*(view P)` compatibility rule.
- Archive/record findings in `docs/CODE_HEALTH.md` only for concrete medium/large issues (e.g. if discovered), with dated entries.

---

## 9. Conformance Test Checklist

### Positive

- `CallableOnce` closures moving `[take buf]`, `[take graph]`, or `[take tx]` inside their body, invoked via `(take f)()` and passed directly to `execute`, `std.threads.launch`, and `std.parallel.offload`.
- `invocation` targeting named fn, instantiated Adapts generics (`invocation min<LoggingId>(...)`), `Callable` (`invocation cb(a)`), `CallableMut` (`invocation (take mutCb)(a)` with `[var count := 0]` crossing launch/offload and `[mut outer]` working in `execute`/`scopedJoin2`), and `CallableOnce` (`invocation (take onceCb)(a)`).
- Addressable `!Copyable` auto-borrow (`invocation inspect(g)`) working in `execute` and `scopedJoin2`; fresh rvalue `invocation inspect(Graph())` working in launch/offload.
- Sync-capturing unboxed closures: direct `f()` call on named `let f := fn [counter] () = counter.inc()` (classified `Callable`), `launch(f)` and `launch(take f)` on Copyable sync closure, and `launch(invocation worker(counter))`.
- `scopedJoin2–4` and `scopedRun2–4` accepting unboxed invocation and inline `[mut pair.left]` / `[view slice]` closures without `take comptime`.
- `CallableMut` closures with `[mut sum]`, `[var count := 0]`, `[take graph]` (`graph.push(v)`), and `[take singleMutPtr]` (`ptr.field := v`) working on `var f`, `withSlice`, `withMutSlice`, all 8 `std.collections` helpers, and `pipe.forEach`.
- `@effects(Contained, Adapts)` propagation across all migrated helpers: `std.collections.{fold, any, all, map, filter, find, countWhere, sortBy}` and `std.optional`/`std.result` helpers working in `@effects(Pure)` callers with pure closures AND in `@effects(IO.Console)` / `main()` with `println` closures; `if std.collections.any(xs, fn [k] (x) = x > k)` and `if optInt.filter(fn (x) = x > 0).isSome()` working in Pure-Read Conditions; named `isPositive(x: Int) -> Bool` accepted by `Optional.filter`/`std.optional.filter` via `Callable*(view P)` rule; named `double(x: Int) -> Int` accepted by `std.parallel.map(nums.asSlice(), double)`.
- `Optional.{unwrapOrElse, orElse, filter}`, `Result.unwrapOrElse`, and `std.optional`/`std.result` `{map, mapErr, andThen, orElse}` with `[take fallback]` on `!Copyable` `Graph` / `single mut ptr` payloads, zero allocation.
- Plain non-capturing `(Int) -> Int` satisfying `Frozen` & `NoDeinit`, stored in `multiple const ptr`, `synchronized object`, and `link` nodes, crossing launch/offload/channels, and compiling to a 1-word C function pointer.
- Heterogeneous `Array<single const ptr (Int) -> Int>` (generalized `[take graph]`) and `Array<single const ptr Invocation<Int>>` (all 5 expected-type contexts + explicit `take job` boxing), executing via `execute(take inv)` and dropping in reverse order.
- Full LilaVM, C backend, and comptime parity across all cases; `reflect.kind`/`isInvocation`/`fields`/`sideEffects`/deinit-effect mapping tests for callable tiers, invocations, plain functions, and erased handles.

### Negative (assert specific expected error kind/message and SourceSpan where applicable)

- Calling a `CallableOnce` variable twice (`(take f)(); (take f)()`) or without `take` (`f()`) rejected.
- Calling a `CallableMut` variable on an immutable `let f` binding without `take`, or mutating a plain `[x]` copy capture (without `[var x]`), or writing `[take arr]` on Copyable `Array<Int>` rejected.
- `invocation mutCb(a)` without `take` on a named `CallableMut` variable rejected.
- Copying a `CallableMut` closure (`let b := a` or passing to Layer 2 `Callable & Frozen` APIs) rejected (`!Copyable`, `!Frozen`).
- Assigning a capturing closure literal (`fn [x] (y) = x + y`) to plain `(Int) -> Int` rejected with guidance to use generic `Callable*` or explicit `single const ptr`/`view`.
- Passing type-erased `single const ptr Invocation<R>`, `single const ptr (P...) -> R`, or `view (P...) -> R` to launch, offload, join2, scopedJoin2, pipe, or `std.channels` rejected.
- Borrowing a sync-capturing closure via `view F` / `mut F`, storing it behind `single const ptr` / `multiple const ptr` / `single const ptr Invocation<R>`, passing it to offload/pipe/scopedJoin/scopedRun, or using it in a Pure-Read Condition rejected.
- Explicit `(take f)(...)` inside a Pure-Read Condition rejected (even when `F` is a Copyable function item or closure); calling `CallableMut` or capturing `[mut x]` / `[take x]` in a Pure-Read Condition rejected.
- Passing an addressable `!Copyable` auto-borrowed `invocation inspect(g)` to launch or offload rejected (`!Escapable`).
- Overlapping borrows across sibling arguments of `scopedRun2(invocation f(mut nums), invocation g(nums))` rejected.
- Erased-capture deinit ceiling enforcement: boxing a closure whose captured deinit uses `Globals.Write` into default `@banEffects(Globals)` `single const ptr (Int) -> Int` / `single const ptr Invocation<Int>` rejected; boxing a `Channels.Send` deinit into `@effects(Pure)` box rejected; dropping a default `@banEffects(Globals)` box inside `@effects(Contained)` rejected.
- `single const ptr (P...) -> R` rejected by `NoDeinit`, synchronized object fields, and `link` nodes.
- Calling a `Callable*(view P)` requirement with a concrete callable taking by-value `P` when `P` is sync-bearing or `!Escapable` rejected (per §1.1 compatibility rule guards).

---

## 10. Suggested Implementation Order (from plan review)

1. **Shared type/AST/cache infrastructure:** `CallableTier` enum + `CallableMut`/`CallableOnce` parsing/typespec conformance; capture expression/mode AST + parser + visitors/substitution/module resolution + cache DTO/schema bumps; synthesized field mutability metadata; invocation handle/reflection shape; field mutability/reflect metadata DTO updates.
2. **Closure receiver analysis + lowering:** permissive body recording pass, capture mutability/sync exemptions, capability overrides (`!Copyable`/`!Frozen` etc.), synthesized `__call` mutating/consuming receiver modes, field-unpack prologue for take-fn, IR `IRCallableStructTarget` receiver mode + VM/C/comptime dispatch, `std.parallel`/pipe callback consumer updates.
3. **Invocation + erasure constraints:** unboxed `__LilaInvocation_N` lowering/eager cleanup; expected-type erased Invocation lowering (5 contexts) + explicit `take job` boxing; `single const ptr Invocation<R>` CallableOnce conformance; plain function-pointer IR/VM/C representation split (before/alongside stdlib migration); boxed/local erased closure alignment (`!NoDeinit`, generalized `[take]`, `E_allowed` deinit mapping, explicit read-only Callable boxing); `reflect`/transferability updates.
4. **Fixpoint/Adapts/Pure-Read updates:** tiered call checking, `Callable*(view P)` rule, Adapts category (1) for all tiers and local take-transfer body-mutation exclusion, Pure-Read restrictions, diagnostics.
5. **Standard library migration & concurrency runtime:** `execute` prelude function; `std.collections`/`std.optional`/`std.result` helpers; built-in Optional/Result method desugaring + `withSlice`/`withMutSlice`; `pipe.forEach` mutable intrinsic ABI across checker/IR/VM/C; generic `launch`/`offload`/join/scoped signatures + comptime checks + task payload/trampoline runtime (VM/C); keep `take comptime` syntax deprecated.
6. **Cleanup, docs, tests:** legacy erased boxing cleanup, C runtime removal of atomic Tier-1B refcounting for plain closures, comptime evaluator parity, migrate existing tests, add conformance tests, update all docs, scrub legacy v1/Level-1 phrasing, update `LilaCompileError` diagnostic formatting/messages, and verify (see below).

---

## 11. Required Verification & Deliverables (AGENTS.md)

- `swift build --build-tests` must succeed with **0 warnings** across all library, executable, and test targets.
- The **full** `swift test` suite must pass in debug (`-Onone`) mode (targeted `--filter` runs are fine while iterating; run the complete suite before finishing; note full suite takes several minutes and may need batching due to `LilaParallelPipeTests` duration).
- Negative tests must assert specific expected error case/variant (and `SourceSpan` where applicable), not merely that an error was thrown.
- Save an implementation report under `Reports/` (e.g. `Reports/callables_and_invocations_v2_YYYY-MM-DD.md`) referencing this prompt and summarizing changes/findings, including any bugs discovered/fixed.
- This prompt is saved in `Prompts/` alongside existing historical prompts; living docs are `docs/LANGUAGE_REFERENCE.md` and `docs/language/`; log medium/large code-health findings in `docs/CODE_HEALTH.md` (deduplicate first; remove entries when fixed).
- Scratch files for OpenCode agents belong under `.opencode/tmp/` (never `/tmp` or outside project).
