# Implementation Report: Non-take Parameter Auto-Borrowing & Strict Ownership Transfer

- **Prompt:** [`Prompts/non_take_parameter_auto_borrowing_and_strict_ownership_transfer.md`](../Prompts/non_take_parameter_auto_borrowing_and_strict_ownership_transfer.md)
- **Date:** 2026-12-30
- **Baseline:** `main` @ `180e156` (Callables & Invocations v2)

## Summary of Changes

1. **Core parameter ownership invariant**
   - Non-`take` single-pointer parameters are classified as read-only `.borrowed` (rather than owned transfer) in both type checking (`paramAccessMode`) and IR (`paramPassMode`; non-take single ptr → `borrowReadOnly`).
   - Single-pointer arguments may auto-borrow only into read-only borrowed parameters; unborrowable sync-bearing `!Copyable` values are rejected with a targeted pointer error.
   - `CheckedVarBinding` now tracks `isAutoBorrowedReadOnlyParam`; non-take parameters reject `take`, mutation through unique pointers, mutable borrow aliasing, and copying/returning ownership-bearing values. Generic `x: T` monomorphized to `single ptr`/composite stays read-only.
   - Fresh non-`take` rvalue argument temporaries: caller-owned drop-site effect checking, Pure-Read Condition deinit mask checks, and reverse-order caller cleanup; non-take single-pointer rvalues are recorded as caller temporaries while `take` single-pointer rvalues remain callee-owned (partial guard only until the call commits).
   - Short-circuit RHS temporaries are projected into outer registers and tracked with conditional drop records tied to a runtime move/drop flag so they drop at full-expression end only when the RHS ran.
   - `@lifetime(x)` views derived from fresh temporaries cannot be bound or returned; direct nested argument use remains valid.

2. **Strict `take` marker & declaration rules**
   - Removed legacy monomorphized-copy marker acceptance for non-take parameters (retained only for normalized generic `take T` / `Callable*(take T)` rechecks).
   - Removed bare-single-pointer canonicalization from `LilaFunctionParam`; concrete single-pointer parameters in erased function types and `Callable*` bounds now fail declaration validation unless written `take`.
   - Removed legacy function-type `single ptr` take-equivalence branches in `TypeSubstitution.unifyType` and `TypespecCapabilities.callableParamMatches`.
   - Removed legacy stdlib owned-transfer hook (`LilaStdlibNames.legacyOwnedTransferParams`) and forced-transfer plumbing.
   - Custom operator parameters reject `take` in object/union/type-policy declarations; non-copyable operator operands now auto-borrow read-only instead of being rejected.

3. **Constructors, closures, stdlib, and `where`**
   - Auto constructors and literals accept `take` for ownership-bearing fields; explicit `init` requires `take` to store `!Copyable` fields; first store into an uninitialized no-default `self` field in `init` no longer drops zeroed/uninitialized storage.
   - Untyped closure parameters against `(take P...)` / `Callable*(take P...)` require explicit `take` for non-copyable resolved types and normalize explicit `take` away for copyable ones.
   - Stdlib collection mutators now declare `take` (`Array.add/set/insert`, `FixedArray.set`, `MutSlice.set`, `Deque.pushFront/Back`, `Map.set(take key, take value)`, `Set.insert`); internal call sites preserve/move ownership; `fold`/`foldChunks` take their initial accumulator; `filledFixedArray` requires `T: Copyable`. Subscript assignment lifts `take` into the `set` argument marker.
   - Container mutator call effects now include T/K/V-dependent drop-site effects for methods that discard stored elements (`Array.set/clear`, `Deque.clear`, `Map.set/remove/clear`, `Set.insert/remove/clear`), checked against the caller/Pure-Read conditions.
   - Untyped `where` inference normalizes single-pointer call sites to `view U` (unifying `single ptr U`, `U`, and `view U`) and rejects unborrowable sync/Invocation/erased-closure pointees with an explicit annotation hint.

4. **Reflection metadata**
   - Non-take generic parameters (including monomorphized `single ptr` specializations) report `ReflectParamAccess.Value`, `isMutable=false`, `isTransferred=false`.
   - Explicit generic `take` parameters preserve `Take` through monomorphization via new `LilaParam.isGenericTake` (propagated through cache DTOs; cache schema bumped to 14).
   - Concrete `take` value parameters report `Take` and concrete `take single ptr` report `Single` with expected mutability/transfer flags in both `reflect.params` and `reflect.args`.

5. **Docs & tests**
   - Updated `docs/LANGUAGE_REFERENCE.md` and language docs (`BORROWING_AND_LIFETIMES`, `POINTERS_AND_OWNERSHIP`, `CLOSURES`, `TYPESPECS_AND_GENERICS`, `SIDE_EFFECTS`, `CHANNELS`, `STANDARD_LIBRARY`, `PARALLEL`, `WHERE_MODULES`), including v2-stale sections (`Optional.filter`, closure v1 limits, oneshot.send, printable single pointers).
   - Added `Tests/LilaNonTakeParameterAutoBorrowingTests.swift` with 18 positive/negative conformance tests (VM + C parity where runtime).
   - Migrated existing tests for strict take markers, bare function types, operator take ban, relaxed non-copyable operators, and generic collection mutator calls.

## Verification

- `swift build --build-tests`: 0 errors, 0 warnings.
- Full debug test suite (`swift test --skip-build --parallel`): 1118/1118 passed, 0 failures.

## Findings Logged to `docs/CODE_HEALTH.md`

- `[Bug]` `self` field first-store detection in `fn init` uses `defaultFunc == nil` rather than per-path initialization tracking: a no-default `var` field assigned more than once inside `init` can skip dropping an earlier assigned value.
