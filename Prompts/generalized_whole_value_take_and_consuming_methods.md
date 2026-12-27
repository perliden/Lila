# LILA Generalized Whole-Value `take` & Consuming Methods (`take fn`) Specification

**Status:** Finalized specification (audited against `LANGUAGE_REFERENCE.md`, `|>`, tuples, `MoveSlice<T>`, Level 1 Pure-Read Conditions / Snapshot-First, and `<local? T>`)  
**Scope:** Generalizes `take` from `single (const | mut) ptr T` to all whole `!Copyable` values; generalizes destructive `Optional` extraction; adds `take fn` consuming method receivers; adds `take` to first-class function parameter types; unlocks `try (take res)` on named `!Copyable` `Result` variables; migrates `Optional` and `Result` unwrapping helpers to `take fn`; defines static move tracking and drop-flag lowering.  
**Explicitly Out of Scope:** Partial struct/tuple field moves (`take s.field`), `'a` lifetime annotations, move-by-default semantics on `Copyable` types, destructive `take` on `Result` or user-defined unions, `take` on bare `mut T`/`view T` borrows, calling `take fn` through pointer auto-deref, and generalizing closure `[take x]` captures (deferred to the unboxed closures specification).

## 1. Core Guardrails
- Copy-by-default is untouched: Ordinary `Copyable` values (`Int`, `String`, plain structs, `Array<Int>`, `multiple const ptr T`, `sync (const | mut) ptr T`) continue to copy freely without `take`.
- Whole-value moves only: Every movable binding is statically `Live`, `Moved`, or `MaybeMoved`—never half-initialized.
- Explicit destructive call sites: A bare `!Copyable` variable name in a call argument, `try` operand, or method receiver never silently consumes the caller's binding.
- Zero `'a` lifetimes: Move tracking is orthogonal to lexical borrow locking (`view`, `mut`, `local`, `@lifetime(...)`).

## 2. Whole-Value `take` Semantics
### 2.1 Movable Targets & Exclusions
`take` transfers ownership of any whole `!Copyable` local variable or `take` parameter:
- `single (const | mut) ptr T`
- `isolated object` (stack-movable without wrapping in `single mut ptr`)
- `deinit` objects and structs
- Composites, unions, and tuples transitively containing any `!Copyable` field
- Non-copyable local composites and unions (e.g., `local MutSlice<T>`, `local BatchPlan`, local `deinit` guards)

Explicit Exclusions:
- No global whole-value `take`: Whole-value `take` is forbidden on top-level `let`/`var` globals. Movable global state must use `var g: Optional<T>` with destructive `Optional` extraction (§2.3), requiring `@sideEffects(Globals.Write)`.
- No `take` on bare `mut T` or `view T`.
- No partial moves: `take s.field` and `take pair.0` remain compile-time errors on non-`Optional` fields.
- Fresh rvalues require no `take`.
- Whole-value destructuring: `let (a, b) := take pair` moves all elements out of a `!Copyable` tuple variable and marks `pair` `Moved`.
- `take` parameter mutability follows LILA's standard immutable-parameter (`let`) rule; shallow mutability on `let single mut ptr T` parameters remains unchanged.
- Boxing a moved value into `single ptr`: `let p: single mut ptr Graph := take g` (and `single const ptr Graph`) is permitted (requiring `Graph: Escapable`).
- Pointer-only conversions remain pointer-only (freezing `single mut ptr -> single const ptr`, promoting `single -> multiple const ptr`, absorbing `single mut ptr -> link T`).

### 2.2 Generic `take` Parameters & `Copyable` Ergonomics
- At a `Copyable` concrete call site (`T = Int`, `String`, etc.): callers may pass `f(n)` (copy) or `f(take n)` (still copy).
- At a `!Copyable` concrete call site: callers must write `f(take item)` or pass a fresh rvalue.
- Inside generic bodies on unconstrained `<T>`: `take expr` is always valid; binding is uniformly marked statically `Moved` during parametric checking; at monomorphization it lowers to a move if `!Copyable` and a copy if `Copyable`.
- Concrete `Copyable` non-generic `take` parameters (`fn bad(take x: Int)`) remain compile-time errors.

### 2.3 Generalized Destructive `Optional` Extraction & Precedence
Destructive `take place` generalizes from `Optional<single (const | mut) ptr T>` to `Optional<T>` for any `!Copyable & Escapable` `T`:
- Mutable `Optional<T>` places (`var opt`, `mut Optional<T>`, mutable field/tuple path ending in `var` field of type `Optional<T>`) -> destructive extraction (writes `None` back, keeps `place` `Live`, counts as mutable access).
- Immutable `let` bindings and `take` parameters of type `Optional<T>` -> whole-value move (marks `opt` `Moved`).
- Unchanged restrictions: forbidden through subscripts, read-only roots, and `link T`; field-path-disjoint exclusivity applies unchanged.
- Permitted in `deinit`: destructive `take self.slot` on mutable `Optional<T>` fields is allowed inside `deinit`.

### 2.4 First-Class Function Types With `take` Parameters
- `(take Graph) -> Int` and `(Graph) -> Int` are distinct, incompatible function types.
- Invoking a function value with a `take` parameter follows §2.2.
- Backward compatibility for `single ptr`: `(take single (const | mut) ptr U) -> Out` is canonical; `(single (const | mut) ptr U) -> Out` remains equivalent.

## 3. Consuming Methods (`take fn`)
### 3.1 Declaration Syntax & Receiver Semantics
- `take fn` supported on `object`, `local object`, `isolated object`, `union`, and behavioral `typespec`s (note: structs in LILA do not currently support methods).
- `self` inside `take fn` is owned and mutable (like `init`/`deinit`).
- Forbidden calling `take fn` on `self` from `fn`/`mutating fn`/`init`/`deinit`. Permitted inside `take fn` via `(take self).other()`.
- Forbidden declaring `take fn` on `synchronized object`, and forbidden calling `take fn` through pointers or borrows (`view`, `mut`, `multiple const ptr`, `link`, `single const ptr`, `single mut ptr`).
- Call-site syntax: fresh rvalue `openFile(path).expect(...)`, named `!Copyable` variable `(take res).expect(...)`, mutable `Optional<T>` place `(take self.cached).expect(...)`, named `Copyable` variable `opt.expect(...)` or `(take opt).expect(...)`.
- `@sideEffects(Pure)` allows `take fn` on local variables/`take` parameters.
- Level 1 Pure-Read Conditions forbid `take fn` on `!Copyable` variables, destructive `take place`, and `Optional<sync ...>` / `Result<sync ..., E>` (Snapshot-First).

### 3.2 `Optional<local? T>` & `Result<local? T, local? E>` Migration
- `Optional<local? T>` (`T: Escapable`): `public take fn expect(message: String) -> T`, `public take fn unwrapOr(take fallback: T) -> T`, `public take fn unwrapOrElse(fallbackFn: view @sideEffects(Pure) () -> T) -> T`, `public take fn orElse(f: view @sideEffects(Pure) () -> Optional<T>) -> Optional<T>`. (`isSome`/`isNone` stay `fn`; `filter` stays `T: Escapable & Copyable`.)
- `Result<local? T, local? E>`: `public take fn expect(message: String) -> T` (`T: Escapable`), `public take fn expectErr(message: String) -> E` (`E: Escapable`), `public take fn unwrapOr(take fallback: T) -> T` (`T: Escapable`), `public take fn unwrapOrElse(f: view @sideEffects(Pure) (take E) -> T) -> T` (`T: Escapable & E: Escapable`), `public take fn ok() -> Optional<T>` (`T: Escapable`), `public take fn err() -> Optional<E>` (`E: Escapable`; also on `Result<Void, local? E>`). (`isOk`/`isErr` stay `fn`.)
- `!Escapable` instantiations continue to reject these methods.
- Drop-site `effectiveDeinitEffects` propagate accurately.

## 4. Static Move Tracking, Control Flow & Drop Flags
- States: `Live`, `Moved`, `MaybeMoved`.
- Use-after-move rejected on `Moved` and `MaybeMoved`.
- `var` whole-variable reassignment transitions back to `Live`.
- Conditional moves yield `MaybeMoved` at join and allocate a stack boolean drop flag. Bindings statically `Live` or `Moved` on all paths emit zero drop-flag overhead.
- Moving an outer binding inside a loop is rejected unless every path back to the loop header unconditionally reassigns or exits.
- Borrow locks & within-call/within-tuple exclusivity enforced.
- Drop-site effects transferred on unconditional move; retained on `MaybeMoved`.

## 5. Interactions With Existing LILA Features
- Parsing: `take fn`, `(take expr).method(...)`, `(take T) -> R`, `try (take expr)` / `try take expr`, `take x |> consume(a)`.
- `local` / `!Escapable` composites keep backing borrow lock active until block exit.
- Statement-only `match take x { ... }` works on any `!Copyable` union or tuple; `if` guards remain forbidden on move-bound arms.
- Closure `[take x]` captures remain restricted to `single (const | mut) ptr T` and `Optional<single (const | mut) ptr T>`.
- `invocation` & concurrency: bare `isolated object` and transferable `!Copyable` values pass via `take` without `single mut ptr`; dropping unexecuted `Invocation<R>` runs `deinit` in reverse order.

---

## Clarifications Resolved During Implementation

- **A1 (`Optional.orElse` & stdlib free functions):** Change built-in `Optional.orElse` to lazy `public take fn orElse(f: view @sideEffects(Pure) () -> Optional<T>) -> Optional<T>` (updating existing callers/tests). Keep existing parameter labels (`message`, `fallback`, `fallbackFn`) on unchanged built-in `Optional`/`Result` methods for labeled-argument compatibility. Add `Result.expectErr(message: String) -> E` (`public take fn`, gated on `E: Escapable`, also on `Result<Void, local? E>`). Update `LilaStandardLibrary/std/optional/optional.lila` and `LilaStandardLibrary/std/result/result.lila` free functions to match (using `take` parameters, lazy `orElse`, and adding `std.result.expectErr`).
- **A2 (`ReflectParamAccess` union):** Add a built-in synthetic union `ReflectParamAccess` with variants `["Value", "Take", "Single", "Multiple", "Sync", "Isolated", "Local"]` and migrate `ReflectParamInfo.access()` to return `ReflectParamAccess` (returning `.Take` when `type.pointerKind == nil && isTake`, `.Value` when `type.pointerKind == nil && !isTake`, and `.Single`/`.Multiple`/`.Isolated`/`.Sync`/`.Local` for pointer parameters; `isTransferred()` remains `Bool` returning `isTake`). Update existing reflection tests and docs.
- **A3 (`MoveSlice<T>` & stdlib generic `take`):** Defer `MoveSlice<T>` (not yet in repo). Update `std.channels` senders (`channel.lila`, `mpsc.lila`, `mpmc.lila`, `oneshot.lila`) `send` / `trySend` to `take value: T` so bare `!Copyable` values (including bare `isolated object`s) transfer over channels. Leave `Array<T>` / `Deque<T>` / `FixedArray<T>` / `MutSlice<T>` public method signatures unchanged for now.
- **A4 (Typespecs & generic `(take T) -> R`):** In behavioral typespecs, `take fn` matches strictly (`methodReq.isConsuming == impl.isConsuming`). When a generic function type `(take T) -> R` (e.g., `Result.unwrapOrElse`'s `f: view @sideEffects(Pure) (take E) -> T`) is monomorphized with a concrete `Copyable` type `E` (such as `String` or `Int`), normalize `isTake` to `false` so existing `Copyable` callers remain 100% source-compatible.
