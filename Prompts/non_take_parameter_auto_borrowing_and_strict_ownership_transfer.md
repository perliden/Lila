# LILA Non-take Parameter Auto-Borrowing & Strict Ownership Transfer Specification

**Status:** Implemented (2026-12-30), baseline Callables & Invocations v2 (`180e156`).

**Goal:** Unify ownership across LILA so that only a parameter explicitly declared with `take` consumes its argument. Every plain parameter `x: T` (without `take` or `mut`) is read-only borrowed, or copied by value for scalars / `sync`-bearing copyable values, and leaves the caller's binding `Live`.

## Resolved Clarifications / Decisions

- Target current `main` (Callables & Invocations v2 already landed). `MoveSlice<T>` does not exist in the repository and was removed from scope.
- `oneshot.send` already declared `take value: T` in code; only documentation was stale.
- `std.optional.filter` follows v2 (consuming `take opt`, `CallableOnce(view T) -> Bool`) and docs now match.
- Custom operator parameters forbid `take` everywhere (requirements and implementations). Custom operators on `!Copyable` operands are relaxed to read-only auto-borrowing, while still forbidding isolated-field access.
- Call-site `take` is rejected on every non-`take` parameter (including Copyable arguments), except retained source markers during monomorphized-copy / deferred-template rechecking of normalized generic `take T` slots.
- Non-`take` parameters are never consumable inside the callee: `take x`, `mut x`, mutation through unique pointers, and copying/returning ownership-bearing values from borrowed parameters are rejected parametrically (including generic `T` before monomorphization).
- Concrete `single (const | mut) ptr U` parameters (including aliases, erased-closure pointers, and `Callable*`/function-type parameters) must declare `take`; `view U` / `view (P...) -> R` borrows instead.
- Function-type `take` compatibility for bare single pointers is removed; `(Graph) -> R` and `(take Graph) -> R` remain distinct. Plain vs erased closures from v2 are preserved.
- Reflection reports `Value` / `!isMutable` / `!isTransferred` for non-`take` generic parameters (even when monomorphized to `single ptr`), `Take` for concrete/generic `take` value parameters, and `Single` + mutable + transferred for concrete `take single ptr` parameters. Explicit generic `take` preserves `Take` through monomorphization via `LilaParam.isGenericTake`.
- Untyped `where` helpers infer `view U` from valid `single (const | mut) ptr U` call sites (unifying with `U` and `view U`), reject unborrowable sync/Invocation/erased-closure pointees with an annotation hint, and infer bare `!Copyable` composites.
- `@lifetime(x)` from a fresh temporary is statement-scoped: direct use as an argument (`println(peek(Res()))`) is allowed; binding the returned view (`let v := peek(Res())`) or returning it is rejected.
- Conditional/short-circuit RHS temporaries drop at the end of the enclosing full expression, guarded by a move/drop flag; fresh argument temporaries drop in reverse evaluation order at statement end, including trap unwinds and default arguments.
- Container mutators `Array.add/set/insert`, `FixedArray.set`, `MutSlice.set`, `Deque.pushFront/pushBack`, `Map.set(take key, take value)`, `Set.insert` use `take`; lookup/removal params stay non-`take`; internal T/K/V drops (`Array.set/clear`, `Deque.clear`, `Map.set/remove/clear`, `Set.insert/remove/clear`) check deinit effects at the caller. `a[i] := take p` lifts the `take` marker.
- Constructors and variant/tuple/array literals are owning positions (`take` for `!Copyable`/generic fields, fresh rvalues move). Explicit `fn init` requires `take` to store `!Copyable` fields; non-`take` read-only fields are not dropped on first initialization.
- Copyable-only generic helpers (`std.cmp.min/max/clamp`, `find`, `filledFixedArray`, etc.) stay non-`take`; `filledFixedArray` gained an explicit `T: Copyable` bound.
- `@effects(Pure)` generic wrappers taking only non-`take` `x: T` need no `Adapts`; fresh temporary deinit effects are checked against the caller. Fresh temporaries in Pure-Read Conditions whose deinit violates `@banEffects(Globals.Write, Sync)` are rejected. Non-`take` `x: T` is not an Adapts Category 4 drop site.

## Core Rules Implemented

1. Non-take parameters never consume, never run `deinit` on borrowed arguments, and stay deeply read-only inside the callee (including generic `x: T` monomorphized to `single ptr`/ownership-bearing composites).
2. Passing `take` to a non-`take` parameter is rejected everywhere (named moves, destructive Optional extraction, pipe forwarding, constructors returning to non-take params).
3. Concrete single-pointer parameters and function-type/Callable-bound single-pointer parameters require `take`; bare single-pointer forms are declaration errors.
4. Fresh `!Copyable` rvalues passed to non-`take` parameters are caller-owned temporaries materialized/borrowed by the caller and dropped in reverse evaluation order at full-expression end (with conditional and trap-unwind handling).
5. Closures passed to `(take P...) -> R` / `Callable*(take P...) -> R` require `fn (take x)` when `P` resolves non-copyable; copyable instantiations accept omitted `take` and normalize explicit `take`.
6. `where` inference, `@lifetime`, Pure-Read condition checks, reflection metadata, and stdlib collection mutation signatures align with the invariant.

## Documentation & Tests

- Updated `docs/LANGUAGE_REFERENCE.md`, `docs/language/{BORROWING_AND_LIFETIMES,POINTERS_AND_OWNERSHIP,CLOSURES,TYPESPECS_AND_GENERICS,SIDE_EFFECTS,CHANNELS,STANDARD_LIBRARY,PARALLEL,WHERE_MODULES}.md`.
- Added `Tests/LilaNonTakeParameterAutoBorrowingTests.swift` (18 tests) covering positive/negative conformance, C backend parity, reflection, lifetime, where inference, constructors, closures, operators, Pure-Read temp effects, and collection mutators.
- Migrated existing tests to the strict invariant.
