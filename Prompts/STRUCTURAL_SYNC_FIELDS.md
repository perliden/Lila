# LILA Structural `sync (const | mut) ptr` in User `struct` and `union` Specification

**Status:** Final implementation specification (draft reviewed against the compiler, runtime, standard library, tests, and docs)

**Baseline Alignment:** sync const ptr, Tuples, Generalized Whole-Value `take` & `take fn`, `@effects` / `@banEffects` + `Adapts`, Callables & Invocations v2, Non-take Parameter Auto-Borrowing & Strict Ownership Transfer, and Static Members (`static fn` / `static let`).

**Goal:** Allow user-defined `struct`, `local struct`, and `union` declarations (concrete, generic `<T>`, conditionally local `<local? T>`, and recursive unions) to hold `sync (const | mut) ptr` C fields and payloads directly—eliminating the gap between tuples/built-in containers and named data types without adding a new sync struct keyword or weakening `view` / `mut` / `isolated` / `synchronized object` invariants.

---

## 1. Where `sync (const | mut) ptr` Is Permitted vs. Forbidden

| Declaration / Type Form | Direct or Transitive `sync (const \| mut) ptr`? | Notes |
| :--- | :--- | :--- |
| `struct`, `local struct` | Yes | Concrete and generic (`struct Tagged<T>`, `<local? T>`) |
| `union` | Yes | Concrete, generic, recursive and mutually recursive unions; recursive unions remain `Escapable`-only and cannot hold local payloads |
| `alias` | Transparent | Aliases resolve to their target; they never hide a sync field from any check |
| Built-in containers & tuples (`Array`, `FixedArray`, `Optional`, `Result`, `(A, B)`) | Yes | Unchanged |
| Unboxed closures & invocation structs (`__LilaClosure_N`, `__LilaInvocation_N`) | Yes | Unchanged (Callables v2); captured fields are stored state |
| `single mut ptr T` | Yes | Matches `single mut ptr Array<sync mut ptr C>`; remains unborrowable and non-freezable; one-way freeze, `multiple const ptr` promotion, and `link T` absorption are rejected |
| `object`, `local object`, `isolated object`, `synchronized object` | No | Preserves isolated defaults and view/mut self purity; the ban is on **fields/storage** (including `isolated` fields). Methods may still accept/return/local-hold containsSync values subject to ordinary effect and ceiling rules. Stdlib object collections `Deque`, `Map`, `Set` remain rejected in v1 (generic monomorphization must reject them too) |
| `newtype` | No (v1) | Reject a newtype whose underlying type—directly, via alias, or via generic instantiation—contains sync |
| `single const ptr T`, `multiple const ptr T`, `link T` | No | Unchanged: no reachable sync behind const, shared immutable, or `RegionHeap` pointers; `link T` pointee and composites mixing `link T` with sync are rejected |
| `view T`, `mut T` | No | Unborrowable whenever `containsSync(T)` is true, including `view (single mut ptr AppContext)` and any container/tuple/local composite holding sync |
| Erased closures & boxed invocations (`single const ptr (P...) -> R`, `view (P...) -> R`, `single const ptr Invocation<R>`) | Captures/environment only | Reject capturing stored containsSync values. Do **not** count sync types appearing only in function parameter/return signatures, `Invocation<R>` / `LiThreadHandle<R>` result payloads, `Pending<R>`, or channel-handle type arguments as stored state |

```lila
struct AppContext {
    metrics: sync mut ptr Metrics
    cache: sync const ptr Cache
    env: String
}

@effects(Sync.Write)
fn recordHit(ctx: AppContext) {
    ctx.metrics.increment()
}
```

- No new keyword: no new AST declaration kind, no new `reflect.kind`, no new IR type/instruction.
- A struct field must be a copyable sync handle or other valid field type; bare `synchronized object` values still do not exist.
- A `where`-declared `struct`/`union` follows normal struct/union rules, except it still cannot be stored in any object field (which would make the object transitively containsSync) and cannot mix `link T` with sync (inside an `isolated object` `where` clause).

---

## 2. Structural `containsSync(T)` Derivation (Least Fixed Point)

`containsSync(T)` is **existential reachability of stored sync handles through value storage**:

- Initialize true for `sync const ptr C` and `sync mut ptr C`; false for other leaf types.
- Propagate true to a deterministic least fixed point (or SCC topological classification) through:
  - `Array<U>`, `FixedArray<U, N>`, `Optional<U>`, `Result<U, E>`, tuples,
  - `struct`, `local struct`, `union` fields/variant payloads (concrete substituted field types), including direct/mutual recursion cycles through unions and intervening structs,
  - `single mut ptr U`, buffer/local composite storage,
  - compiler-synthesized unboxed closure / invocation capture fields.
- Never memoize a tentative false along a recursive back-edge. Query orientation is least-fixed-point (reachability); capability queries such as `Copyable`/`NoDeinit`/`Frozen` use greatest-fixed-point semantics across cycles and must not share a naive traversal.
- Storage only:
  - Resolve aliases; reject `newtype` wrappers at declaration/monomorphization.
  - Evaluate concrete substituted nominal field types at monomorphization. Phantom generic type arguments that do not occur in stored fields do not make a value containsSync.
  - Do **not** treat function/erased-closure signatures, `Invocation<R>`/`LiThreadHandle<R>`/`Pending<R>` result payloads, or `channelHandle<T>` type arguments as stored sync state. (Unboxed closure/invocation captured fields are stored and are counted.)
- Provide a shared helper returning a deterministic witness path (field/variant chain) for diagnostics, not just `Bool`; field/variant declaration order is deterministic.
- Cache keys include active/local type-parameter context and module generation (incremental REPL/cache correctness).

Capability lattice (unchanged derivation):
- `Escapable`, `Copyable`, `NoDeinit` derive structurally from fields/variants. `AppContext` is `Escapable & Copyable & NoDeinit`; adding `single mut ptr`, a local field, or `deinit` makes it `!Copyable`/`!Escapable` as usual.
- `Frozen` is structurally false whenever `containsSync(T)` is true (sync handles are `!Frozen`).
- Copying/dropping a sync handle (including as part of a Copyable composite) is internal atomic refcount/ARC retain-release, classified as effect-free/Pure; lock-free `public let` reads emit no `Sync` effect. Only monitor method calls and `Sync`-deinit drops contribute Sync effects.

Borrow-only mutable local partition:
- A `!Copyable` type `T` qualifies as a borrow-only mutable local (eligible for Exclusive reborrow on non-take `<local? T>` parameters) only when `!containsSync(T)` in addition to `!Copyable & !Escapable & NoDeinit` with no owned/deinit/callable/channel fields.
- Consequently `local struct MutScopedCtx { win: local MutSlice<Int>; metrics: sync mut ptr Metrics }` cannot auto-reborrow into non-take parameters and must be passed with `take` (whole-value move keeps backing borrow locks active until block exit).
- Copyable `local struct ScopedCtx { data: local Slice<Int>; metrics: sync mut ptr Metrics }` passes by value copy carrying the `local Slice`'s lexical Read-lock provenance and remains `!Escapable`; formalize provenance for copies/returns under existing local rules.

---

## 3. Inherited sync Rules & Cross-Feature Semantics

Every struct/local struct/union with `containsSync(T)` inherits all existing sync invariants.

### 3.1 Unborrowability & Container Boundaries

- Any user-spelled `view U` or `mut U` with `containsSync(U)`—including 2-level nested borrows (`view (single mut ptr AppContext)`) and generic instantiation (`fn f<T>(x: view T)` with `AppContext`)—is a compile-time error.
- Built-in containers (`Array`, `FixedArray`): `Array<AppContext>` and `FixedArray<AppContext, N>` gate all borrow APIs: `at`, `atMut`, `tryAt`, `tryAtMut`, `slice*`, `mutSlice`, `asSlice`, `asMutSlice`, `splitAt*`, `iter`, `iterMut`, `withSlice`, `withMutSlice`, `for view`, `for mut`, bracket slicing `arr[..]`, free `std.collections.{tryAt,tryAtMut,iter,iterMut}`, and `MoveSlice.consumeEachView`. Also reject `Contiguous<T>`/`MutContiguous<T>` conformance and all helpers/parallel APIs requiring it; `Slice`/`MutSlice`/`StringSlice` views over sync elements cannot be formed.
- Value operations remain working: `count`, `isEmpty`, `get`/`a[i]`, `set`/`a[i] := v`, `add`, `insert`, `remove`, `clear`, `for ctx in arr` when Copyable (element copies). For `!Copyable` containsSync elements, whole-array `for` follows existing non-copyable element rules (specify/reject rather than implicitly borrow); additions/removals/moves follow existing `take`/move rules.
- `Deque`, `Map`, `Set` remain objects and reject containsSync type arguments at monomorphization.
- Alias/newtype/where/generic cases reuse the same shared `containsSync` witness.

### 3.2 Parameter Passing, `where` Inference & Ownership Transfer

- **Copyable containsSync struct/union:** Passes by value copy (field copies; each sync handle refcount incremented), never auto-borrowed. This applies to concrete parameters, explicit generic `x: T` monomorphized with such a type, method/operator parameters, and unboxed closure `fn __call` receiver copies. Concrete `take x: AppContext` parameters remain rejected per the existing Copyable rule; generic `fn f(take x: T)` follows existing Copyable normalization and copies at monomorphization.
- **`!Copyable` containsSync:** Cannot auto-borrow and cannot copy; passing to non-take value parameter is a compile-time error. Pass via `take` (`fn f(take x: MixedCtx)`), fresh rvalue, or direct field access. Explicit generic `x: T` instantiated with `!Copyable` containsSync also rejects; `take x: T` works.
- **`Callable*(view P)` compatibility:** Still requires `P` not sync-bearing; passing a by-value `AppContext` parameter to a required `view AppContext` slot is rejected.
- **`LilaWhereInference`:** Untyped helper with Copyable containsSync infers value-copy parameter (not `view`). With `!Copyable` containsSync or `single mut ptr AppContext`, view is invalid → diagnostic directs annotating `take x: ...`. Untyped `take x` preserves ownership. Update `WHERE_MODULES.md`.
- **`let` deep-immutability exception:** `let` still forbids field assignment, whole-value mutation, mutating methods on the containing value, `take`, and binding reassignment. Reading a `Copyable` sync handle field (or array/tuple element, or immutable capture field) yields an independent handle copy, so mutating methods on the monitor target are allowed even through `let` or rvalues (`ctx.metrics.increment()` on `let ctx`/`MixedCtx`). Contrast `single mut ptr` fields (unchanged). Reassigning a handle field requires `var ctx`, a `single mut ptr AppContext` place, or `deinit`'s implicit mutable `self`.
- **Destructive `take` on `Optional<T>`:** Applies to mutable `Optional<T>` places for every `!Copyable & Escapable` `T`, including containsSync payloads, through `var` places, `let single mut ptr` places, and `self` in `deinit`/`init`/`mutating fn`/`take fn`; `take m.slot` on a mutable field inside a containsSync struct also works regardless of whether the slot type contains sync (no `view`/`mut` is formed). Immutable `let`/`take` parameters perform whole-value moves. Partial non-Optional field moves remain banned. Pure-Read Conditions still reject `take`.
- **Pointer conversions on `single mut ptr AppContext`:** Freeze to `single const ptr AppContext`, promotion to `multiple const ptr`, and absorption into `link T` are rejected. Boxing/constructing fresh `single mut ptr AppContext` remains allowed; direct field access/mutation and destructive `take` on non-getter fields work.
- **Expected-type downgrade `sync mut ptr -> sync const ptr`:** Applies to fresh expressions in expected-type positions: annotated `let`/`var`, function call arguments and return values, labeled/positional struct and union variant construction (including nested), `Some`/`Ok`/tuple/array element expected types, field reassignment (`ctx.cache := mutCache`), and array-element/subscript assignment. Existing named values/containers/arrays never covary (`Box<sync mut ptr C>` does not convert to `Box<sync const ptr C>`); ordinary direct pointer-variable downgrade remains unchanged. Unannotated generic construction `Box(val: mutCache)` infers `Box<sync mut ptr C>` without premature downgrade. `take` is not required for the sync downgrade.
- **Globals:** ordinary top-level `let`/`var` globals follow existing rules (non-`Frozen` reads require `Globals.Read`; no new `Frozen` requirement is added to top-level `public let` globals; whole-value `take` on globals remains forbidden; `comptime` constants and `@lifetime(immortal)` require `Frozen`; object `public let` fields still require `Frozen`).

### 3.3 `union` Methods, Custom Operators, Static Members & `match`

- **Non-mutating `fn` methods:**
  - On Copyable containsSync union, `self` passes by value copy (never `view Self`). Returning a `!Escapable` borrow/local value derived from the copied `self`—including `@lifetime(self)`/`@lifetime(mut self)`, explicit `@lifetime` annotations, or `take fn` returning a borrow into consumed self—is a compile-time error.
  - On `!Copyable` containsSync union, calling user-declared non-consuming `fn` methods is a compile-time error—use `take fn` (consuming self) or consuming `match take u`.
  - Built-in tag metadata predicates `Optional.{isSome,isNone}`, `Result.{isOk,isErr}`, and `std.channels` result-union `is*` tag predicates (`isSent`, `isDisconnected`, `isFull`, `isValue`, `isClosed`, `isEmpty`) remain permitted on `!Copyable` containsSync payloads and in Pure-Read Conditions.
  - `Optional.filter` and any Optional/Result helper or callback slot forming `view T`/`mut T` of a containsSync payload is rejected; consuming helpers (`map`, `unwrapOr`, `expect`, `ok`, `err`, etc.) work. Free `std.optional.isSome`/`isNone` helpers take `view Optional<T>` and are rejected for containsSync payloads—use the built-in method form.
- **Custom operator declarations:** Permitted when all containsSync operands are Copyable (operands passed by value copy; rejected inside Pure-Read Conditions under Snapshot-First). Rejected when a containsSync operand is `!Copyable` (operators forbid `take` and cannot auto-borrow containsSync). This applies to operators on any owner taking containsSync operands, not only unions. Structs still cannot declare operators.
- **`static let` & `static fn`:**
  - `static let` does not require `Frozen`; it requires the existing compile-time literal/constructor initializer forms. A containsSync union may declare non-sync literal/variant constants (e.g., `MetricsSink.Disabled`); a live sync handle cannot be created in a static/comptime initializer, so sync-handle constants are impossible. Reads remain `Pure`. `static let` on a containsSync union never stores a live handle. Structs still have no static members.
  - `static fn` follows ordinary parameter passing: Copyable Self by value copy; `!Copyable` Self parameters require `take`; static functions cannot be `take fn` or `mutating`.
- **`match` statements:**
  - Copyable containsSync unions use value-copy match; `var` bindings/nested patterns work on the copy, and guards obey Pure-Read rules.
  - `!Copyable` containsSync unions permit consuming `match take u` and fresh-rvalue `match makeState()`; reject addressable read-only borrow match, exclusive reborrow match (mutable/`mut` place), and addressable borrow through pointers. Guarded move-bound arms stay rejected.
  - `Optional<AppContext>` / `Result<AppContext,E>` use value-copy match; `Optional<MixedCtx>` / `Result<MixedCtx,E>` are consuming-only.

### 3.4 Pure-Read Conditions (Snapshot-First)

Inside `if`, `else if`, `match` arm `if` guards, and `and`/`or` RHS:

- Rejected: passing a containsSync struct/union as a call argument, closure capture initializer value, method receiver (user fn/take fn/custom operator), copying a sync handle itself, or calling any monitor method through a field (`if ctx.metrics.get() > 0`), `take`, and dropping a temporary whose `effectiveDeinitEffects` includes `Sync`.
- Permitted:
  - Reading a non-sync field (`if ctx.env == "prod"`, `if arr[0].env == "prod"`), including via a copyable value chain.
  - Lock-free `public let` (`Frozen`) field reads through a sync field (`if ctx.metrics.limit > 0`, `if arr[0].metrics.limit > 0`); the field-projection carve-out applies only when the final read is a lock-free `Frozen` field. `ctx.metrics` handle itself is not a valid capture/pass.
  - Built-in tag/container metadata reads and `std.channels` result-union tag predicates (`opt.isSome()`, `res.isOk()`, `result.isSent()`, `arr.count()`, `arr.isEmpty()`, etc.).
  - Unboxed closure capture of a non-sync result projection: `[ctx.env]` and `[ctx.metrics.limit]` produce non-sync closures and are permitted when the projection read is permitted; `[ctx]`/`[ctx.metrics]` are containsSync captures and rejected.
  - Constructing/dropping a fresh Copyable containsSync temporary with no deinit effect is permitted if construction itself is Pure; a `Sync`-deinit temporary is rejected at the drop site.

### 3.5 Built-In `==`/`!=`, `print`/`println`, `deinit`, `comptime`, Globals & Effects

- Built-in `==`/`!=`, `print`/`println`, and `Debug.println` are rejected on any containsSync struct/union (structural field validation already makes sync handles uncomparable/unprintable). A Copyable containsSync union may define custom `operator ==`/`!=` (overriding `==` does not auto-generate `!=`).
- `struct deinit`:
  - Runs normally on containsSync structs; inside `deinit`, `self` has implicit mutable field access (including `self.metrics := ...` and `self.metrics.increment()`), `take self.slot` on mutable `Optional<T>` fields is permitted, and passing `view self`/`mut self`/value/take self out remains forbidden.
  - Top-level/where struct `deinit` checks under all effects; local struct `deinit` inherits the enclosing callable's effect bound (so a Sync call inside a local struct deinit in a Pure caller may fail at declaration). Struct deinit is still conservatively impure in `@effects(Pure)`.
  - Sync effects emitted inside deinit propagate via `effectiveDeinitEffects` to every drop site, rejecting drops inside synchronized object methods (`@banEffects(..., Sync)`), Pure-Read Conditions (`@banEffects(Globals.Write, Sync)`), and `@effects(Pure)` (already impure-conservative).
- `comptime`: constructing a synchronized object / live sync handle remains forbidden. Types containing sync may be reflected and comptime functions may accept/pass/match/copy/drop non-sync variants of containsSync unions (e.g., `MetricsSink.Disabled`), including in `comptime if`; constructing/matching sync variants remains rejected. `Debug.println` remains unprintable.
- Copy/drop of sync handles is effect-free; synchronized object methods may locally hold/pass Copyable containsSync values without emitting Sync, but monitor calls and Sync-deinit drops are rejected by the ceiling.

### 3.6 Closures, Invocations & Concurrency Transferability

- Unboxed closures:
  - Capturing `[ctx]` (Copyable containsSync) produces a Copyable containsSync closure; non-mutating `fn __call` receiver copies by value, and calling `ctx.metrics.increment()` records `Sync.Write` in `__call`. Multiple calls work.
  - Copyable containsSync closures cannot be `view F`/`mut F` borrowed, boxed, stored behind `single const ptr`/`multiple const ptr`, used in Pure-Read Conditions, or passed to `std.parallel`.
  - Capturing `[take mixed]` (`!Copyable` containsSync) produces a `!Copyable` containsSync closure. A non-consuming `Callable` receiver cannot be called (unborrowable/non-copyable); define closure tier/invocation so either the closure is consuming `CallableOnce` or non-consuming sync-capturing `!Copyable` closures are rejected—no uncallable tier is produced.
  - `[var ...]`/`[mut path]` captures produce `CallableMut`, which requires `mut F`; combinations with sync captures are rejected (or normalized to consuming with explicit semantics) rather than producing uncallable closures.
  - `[ctx.env]` / `[ctx.metrics.limit]` non-sync captures yield non-sync closures, permitted in Pure-Read and `Frozen` when pure/contained.
  - Erased closures (`single const ptr (P...) -> R`, `view (P...) -> R`) reject containsSync captures; parameter/return signatures are not captures. Boxed `single const ptr Invocation<R>` rejects containsSync captured target/arguments; unboxed invocation structs allow them and consume/drop captures in order. `Invocation<R>` / `LiThreadHandle<R>` result payloads remain exempt; a thread/invocation returning AppContext works when other checks pass.
- `std.threads.launch` & `std.channels` (`oneshot`, `channel`, `mpsc`, `mpmc`): permitted for Escapable containsSync structs/unions, subject to existing Globals-deinit, non-transferable-field, erased-closure, and invocation/thread-handle checks. `std.internal.checkTypeTransferable` already recurses `reflect.fields`/`variants` and allows `ReflectPointerAccess.Sync`; channel result unions' tag predicates work for containsSync payloads.
- `std.parallel.offload`, `join2–4`, `scopedJoin2–4`, `scopedRun2–4`, Layer 2 `std.parallel`, and `std.parallel.pipe`: rejected. `std.parallel` uses its own validators in `parallel.lila` (rejecting `ReflectPointerAccess.Sync` and ambient deinit effects, plus `Frozen` callable/capture requirements for Layer 2); `std.parallel.pipe` uses `std.internal.checkTypeTransferableNoSync` in `pipe.lila`.

---

## 4. Reflection, IR & Backend ABI

- **Reflection:** No new `reflect.*` functions. `reflect.fields(T)`/`reflect.variants(T)` expose sync fields/payloads with `pointerAccess == .sync` and `isPointerMutable`; `reflect.fields` on unboxed closures exposes capture fields. `reflect.isFrozen(T)` is false structurally whenever `containsSync(T)`. `reflect.isCopyable`/`isEscapable`/`isLocal`/`isNoDeinit` derive structurally. `reflect.deinitSideEffects` remains shallow.
- **LilaIR / LilaVM / C:**
  - Zero new IR instructions or runtime primitives.
  - Update LilaType and IR storage queries (shared least-fixed-point `containsSync`; `LilaIR.isBorrowedValueType`, `irTypeContainsSyncPointer`, `lilaTypeContainsSyncPtr`) to recurse nominal struct/union fields with cycle safety and storage-only semantics. `paramPassMode` returns `.byValue` for Copyable containsSync aggregates and `.ownedTransfer` for `take` `!Copyable` ones.
  - LilaVM uses Swift ARC-managed `VMSynchronizedBox` references; copies/drops of struct/union/closure fields share/increment/release automatically (no manual IR refcount ops), and synchronized object handles are not value-dropped. Ensure copies share identity and no user deinit runs on synchronized object drop.
  - C backend uses generated `lila_retain_*`/`lila_release_*` helpers, which already recurse struct fields and union variants (`needsCRelease` sees `syncObjectType`). Audit RC-only aggregates (only sync fields, `typeNeedsDrop == false`), mixed aggregates (sync + `single mut ptr` or other drop fields), deinit-bearing structs, and recursive unions to ensure each sync field is retained/released exactly once and no drop helper double-releases. Ensure C parameter ABI retains RC params on entry and releases on exit according to pass mode.
  - Cache/REPL: memo keys include active/local type params and module generation; bump cache schema if serialized metadata changes; keep witness traversal deterministic.

---

## 5. Codebase Audit Points

1. Lift the blanket user-composite sync ban selectively: keep object/local object/isolated object/synchronized object fields and newtype banned; lift for struct, local struct, union (concrete, generic `<T>`, `<local? T>`, recursive) in declaration checks (`ScopeResolution`, `GenericMonomorphization`), and ensure object generic collections (`Deque`/`Map`/`Set`) and user generic objects still reject containsSync at monomorphization. Keep built-in `Array`/`FixedArray` and built-in unions (including stdlib channel result unions) allowed.
2. Unify least-fixed-point storage-only `containsSync(T)` across passes: replace per-kind whitelists in `PointerTypeValidation.containsSyncPtr`, `EffectsAndAssignability.containsSynchronizedMatch`/`containsSyncPointerHandle` (keep bare synchronized-object predicate separate), IR queries, and stdlib reflection traversal; plus `LilaWhereInference`, `conformsToContiguous`, closure capture validation, `StaticMembers`, pure-read validators, and cache invalidation.
3. Parameter modes & receivers: `LilaIR.paramPassMode`/`isBorrowedValueType`, C ABI, `LilaWhereInference`, method call checking/lowering for union `fn`, custom operators, unboxed closure `__call` receivers (Copyable copy; `!Copyable` consumption rules), and `let` handle-field mutating call carve-out.
4. Borrow/unborrowable/containers: verify all `view`/`mut` restrictions (user-spelled + generic instantiation), Array/FixedArray borrow API gating including `asSlice`/`asMutSlice`/Contiguous/free helpers, `MoveSlice`, `for view`/`for mut`, `std.internal.checkTypeTransferable`, parallel validators.
5. Union methods/operators/match/static: value-copy self for Copyable containsSync union `fn`, `@lifetime(self)`/borrow-return rejection, `!Copyable` non-consuming method rejection with Optional/Result/channel result metadata exemptions, custom operators, consuming/fresh match vs borrow/reborrow rejections, static constant literal rule, static fn parameter rules.
6. Pure-Read Conditions: implement formal field-projection carve-out (including lock-free `Frozen` public let, non-sync field reads, container/tuple projection, channel result predicates), reject containsSync args/capture values/method receivers/monitor calls/`take`/Sync-deinit temp drops, and allow permitted capture projections.
7. Deinit/comptime/effects: verify implicit mutable `deinit` self, destructive `take self.slot`, local/top-level deinit effect bound, `effectiveDeinitEffects` propagation at all drop sites, comptime non-sync variant rules, copy/drop effect-free classification.
8. Reflection/IR/backend: update queries and backend helpers as above; test VM, C, and comptime parity.

---

## 6. Conformance Test Matrix

### Positive
- Concrete/generic/local/recursive struct and union declarations holding `sync (const | mut) ptr`, in VM, C, comptime.
- Copyable containsSync structs/unions pass by value copy (including explicit generic `x: T`, method/operator self, closure receiver); `!Copyable` pass via `take`; fresh rvalue copy/move.
- `let ctx`/`let MixedCtx`/rvalue/array element/tuple field/capture monitor mutation allowed; field reassignment requires `var`/`single mut ptr`/deinit self; contrast `single mut ptr` field.
- Expected-type downgrade in annotated let/var, call args/returns, labeled/positional/nested constructors, `Some`/`Ok`, tuple/array element expected type, field and subscript assignment; unannotated generic construction keeps mut; named container covariance rejected.
- Array/FixedArray value operations and `for ctx in arr` (Copyable); `single mut ptr AppContext` field access/mutation; destructive `take` on mutable `Optional<MixedCtx>` and non-sync Optional fields through var/let single mut ptr/deinit.
- Copyable containsSync union value-copy `fn`/operators/match/static let (non-sync variant)/static fn; `!Copyable` `take fn`, consume match take/fresh rvalue, Optional/Result/channel result tag predicates.
- `Optional` consuming helpers (`map`, `unwrapOr`, `expect`) work; `Optional.filter`/view callbacks rejected.
- Pure-Read: `if ctx.env`, `if ctx.metrics.limit > 0`, `if arr[0].env`, `if arr[0].metrics.limit`, metadata/channel predicates, `[ctx.env]`, `[ctx.metrics.limit]`; fresh pure Copyable sync temp allowed; pure Sync-deinit temp rejected.
- `struct deinit` self mutation/monitor call/take self.slot; Sync deinit effects propagate to drop sites and reject synchronized/Pure-Read/Pure contexts.
- Comptime non-sync variant construct/match/copy/drop/function pass; reflect on containsSync types; sync variant construction rejected.
- Unboxed closures `[ctx]` Callable multi-call, `[take mixed]` consuming rule, `[mut path]` rejection; unboxed invocation; `std.threads.launch` returning AppContext; `LiThreadHandle<AppContext>`; channels sending AppContext/MixedCtx and result predicates.
- `std.channels` with struct bundling endpoint + sync metrics; `checkTypeTransferable` recursion.

### Negative
- containsSync in object/local object/isolated object/synchronized object fields, `Deque`/`Map`/`Set`, `newtype` (direct/alias/generic), `single const ptr`, `multiple const ptr`, `link T`, isolated `where` mixing link+sync, object where field.
- `view`/`mut` AppContext, 2-level nested borrows, generic `view T`/`mut T`, `Callable(view AppContext)`, all Array/FixedArray borrow APIs including `asSlice`/`asMutSlice`/Contiguous/free helpers/MoveSlice, `for view`/`for mut`.
- Passing `!Copyable` containsSync to non-take param / untyped where helper; generic instantiation with view/mut; one-way freeze of `single mut ptr AppContext`; variable/container covariance.
- `!Copyable` union user `fn`/operator/addressable borrow match/exclusive reborrow; `@lifetime(self)`/borrow return on Copyable union; `Optional.filter`; free `std.optional.isSome` on containsSync Optional.
- Pure-Read rejecting containsSync args, capture values, monitor calls, user union methods, custom operators, `take`, Sync-deinit temp drops; built-in equality/print/Debug on containsSync.
- Unboxed closure `view F`/`mut F`, boxing, `[var]`/`[mut]` + sync combos, erased captures, boxed invocation captures; parallel offload/join/scoped/Layer 2/pipe rejection.
- Comptime sync variant construction/monitor call; static let sync handle; object `public let` field and `comptime` constant of containsSync type; duplicate/borrow-moved misuse; malformed lifecycle state.

### Diagnostics / Regression
- Assert specific error cases and `SourceSpan`s for every new rejection.
- Phantom generic args not containsSync; mutual recursive union/struct cycles; deterministic witness paths; generic monomorphization diagnostics.
- RC-only struct, mixed sync+single-ptr struct, sync+deinit struct, recursive union copy/drop in VM/C; channel endpoint teardown Sync effects; no double retain/release or deinit on synchronized object drop.

---

## 7. Documentation Update Checklist

- `docs/LANGUAGE_REFERENCE.md`: §3 Pure-Read (Snapshot-First field-projection carve-out & channel predicates), §4 let deep-immutability exception + printable types, §5 parameters/by-value copy + closures v1 limits reconciliation + where inference, §6 struct/where/newtype, §7 union methods/operators/static/match, §8 pointers/tables/unborrowability/single-ptr conversions, §9 borrowing/local composite/`@lifetime`, §10 typespecs/`<local? T>`/Frozen/Callable(view P), §12 sync/threads/channels/parallel, §13 Array containers/Contiguous, §14 roadmap narrow item 2.
- `docs/language/SYNCHRONIZED_OBJECTS.md`, `POINTERS_AND_OWNERSHIP.md`, `BORROWING_AND_LIFETIMES.md`, `CHANNELS.md`, `ISOLATED_OBJECTS.md`, `TUPLES.md`, `CLOSURES.md`, `INVOCATIONS_AND_THREADS.md`, `SIDE_EFFECTS.md`, `STATIC_MEMBERS.md`, `TYPESPECS_AND_GENERICS.md`, `WHERE_MODULES.md`, `PARALLEL.md`, `IR_ABI.md`, `STANDARD_LIBRARY.md`: reconcile all containsSync rules for struct/local struct/union, exemptions, field projection, by-value passing, let handle copies, deinit/effects, closures/concurrency, reflection/IR.

---

## Resolved Clarifications (review fold-in)

- Erased/boxed ban is capture/environment storage based; function parameter/return signatures and `Invocation<R>`/`LiThreadHandle<R>`/`Pending<R>`/channel-handle result/type payloads are not stored sync state.
- `std.channels` result-union tag predicates are exempt alongside built-in `Optional`/`Result` metadata, in methods and Pure-Read Conditions; `Optional.filter`/view callbacks and free `std.optional.isSome` remain rejected for containsSync payloads.
- `static let` has no `Frozen` requirement; containsSync union may hold non-sync literal/variant constants; live sync handles cannot be created in static/comptime initializers.
- `let` freezes slots/whole-value mutation but not monitor targets reached by copying a sync handle; single mut ptr fields unchanged.
- Sync handle copy/drop and lock-free public let reads are effect-free; only monitor calls/Sync-deinit drops emit Sync.
- Sync-capturing closures/invocations obey unborrowability; `!Copyable`/mutable-tier closure invocation rules must avoid uncallable tiers.
- `std.parallel` rejection uses `parallel.lila` validators (plus `pipe.lila` `checkTypeTransferableNoSync`), not a single transfer.lila path.
- LilaVM uses ARC-managed synchronized boxes; C uses existing recursive retain/release helpers; no new IR instructions.
- Recursive unions remain Escapable-only; `<local? T>` sync lift applies to struct/union, not objects; phantom generic args follow stored fields.
- Alias is transparent; newtype direct/aliased/generic wrappers rejected; globals follow existing Frozen/Globals rules.
