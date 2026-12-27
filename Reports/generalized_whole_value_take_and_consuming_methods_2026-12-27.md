# Implementation Report: Generalized Whole-Value `take` & Consuming Methods (`take fn`)

- **Date:** 2026-12-27
- **Prompt Archive:** [`Prompts/generalized_whole_value_take_and_consuming_methods.md`](../Prompts/generalized_whole_value_take_and_consuming_methods.md)
- **Clarifications Locked:** A1–A4 (lazy `Optional.orElse`, `ReflectParamAccess` synthetic union, `std.channels` `take value: T` + deferring `MoveSlice<T>` + `legacyOwnedTransferParams`, exact `take fn` matching in behavioral typespecs + Copyable `(take T) -> R` normalization)

## Summary of Changes

### AST, IR, Reflection, Cache & DTOs
- Generalized `LilaFunctionParam` (`isTake` + `type`) on function types, `LilaObjectMethod.isConsuming`, `LilaSelfMode.consuming`, `IRMethodEntry.isConsuming`, `IRFunctionSignature.paramIsTake`, and `IRInst.pushConditionalDropGuard(reg:flag:)`.
- Added synthetic built-in union `ReflectParamAccess` (`Value | Take | Single | Multiple | Sync | Isolated | Local`) returned by `ReflectParamInfo.access()`.
- Bumped compilation cache `schemaVersion` (6 → 7) and portable DTO version (3 → 4).
- Removed the blanket `typeNeedsDrop -> .ownedTransfer` heuristic from `paramPassMode` in `Sources/LilaCompiler/LilaIR.swift`, adding `forceOwnedTransfer: Bool = false` to both overloads and populating `IRFunctionSignature.paramIsTake` from `params.map { $0.passMode == .ownedTransfer }`.

### Parser, Type Checker, Borrow Checker & Move Checker
- Parsed `take fn` on objects, unions, and behavioral typespecs, plus contextual `take` parameter prefixes in first-class function types.
- Generalized `take` to all whole `!Copyable` locals and `take` parameters (`isolated object`, `deinit` objects/structs, composites/unions/tuples, non-copyable `local` composites), preserving exclusions on globals, bare `mut`/`view`, partial field/tuple moves, and closure `[take x]` captures.
- Implemented generic `take` parameter Copyable ergonomics (`containsAbstractTypeParam` for generic composites like `Optional<T>`/`Result<T, E>`), monomorphized Copyable lowering (including Copyable non-`single` pointers like `sync ptr` / `multiple const ptr`), and Copyable `(take T) -> R` normalization.
- Implemented `Optional<T>` destructive extraction precedence (mutable places extract and write `None`, staying `Live`, including `take self.slot` in `deinit`; immutable `let`/`take` params move as a whole).
- Implemented `take fn` receiver checking, exact behavioral typespec matching, Level 1 Pure-Read & Snapshot-First enforcement (including `Optional<sync ...>` / `Result<sync ..., E>`), and per-arm `checkLocalValuePureDeinit` for non-addressable/`take` `match` subjects.
- Audited all `LilaObjectMethod(...)` construction sites to preserve `isConsuming`.
- Migrated built-in `Optional<local? T>` and `Result<local? T, local? E>` unwrapping methods (`expect`, `expectErr`, `unwrapOr`, `unwrapOrElse`, lazy `orElse`, `ok`, `err`) to `take fn` gated on `Escapable`.
- Added `LilaStdlibNames.legacyOwnedTransferParams` to preserve legacy container buffer-store signatures (`Array`, `Deque`, `FixedArray`, `MutSlice`, `Set`, `Map`).
- Allowed bare transferable `isolated object`s (and composites/unions containing them) across `invocation`, `std.threads.launch`, and channels.

### IR Lowerer, LilaVM & C Backend
- Implemented 3-state drop-flag analysis (`DropFlagNeed`: `.alwaysLive`, `.alwaysMovedTopOfScope`, `.needsFlag`) in `FunctionLowerer.swift`, emitting stack boolean `isMoveFlag` locals and `pushConditionalDropGuard` only for `MaybeMoved` bindings and skipping drop guards for `take comptime` invocation descriptor parameters.
- Handled consuming `self` by value in `FunctionLowerer.swift` and `ExpressionLowering.swift` (excluding `.consuming` from `loadRef` on `selfReg`).
- Fixed C backend `.uninitialized` emission for `.unionType` to use sentinel tag `0xFFFFFFFFu` so `storeRef(..., dropOld: true)` on first `init` assignment is a safe no-op matching `LilaVM`.

### Standard Library
- `LilaStandardLibrary/std/internal/transfer.lila`: allowed bare transferable `isolated object`s.
- `LilaStandardLibrary/std/optional/optional.lila` & `std/result/result.lila`: updated free helpers to `take` params, lazy `orElse`, `(take T) -> U` / `(take E) -> T` callbacks, added `std.result.expectErr`, and switched `take`-parameter free helpers from `@sideEffects(Pure)` to `@sideEffects(Contained)`.
- `LilaStandardLibrary/std/channels/{channel,mpsc,mpmc,oneshot}`: updated `send`/`trySend` to `take value: T`.

### Tests & Documentation
- Added `Tests/LilaGeneralizedTakeAndConsumingMethodsTests.swift` (26 tests covering positive VM+C differential runs, `IRVerifier` zero-overhead move flags, VM trap drop-guard unwinding, and specific negative `LilaCompileError` + `SourceSpan` assertions).
- Updated `Tests/LilaLanguageImprovementsTests.swift`, `Tests/LilaStandardLibraryTests.swift`, `Tests/LilaConcurrencyTests.swift`, `Tests/LilaIsolatedObjectsTests.swift`, `Tests/LilaParserTests.swift`, `Tests/LilaParserRegressionTests.swift`, `Tests/LilaPhase4ArchitectureTests.swift`, `Tests/LilaASTVisitorTests.swift`, `Tests/LilaIRLoweringRegressionTests.swift`, `Tests/LilaCacheDTOTests.swift`, and `Examples/comptime_and_reflection.lila`.
- Updated `docs/LANGUAGE_REFERENCE.md` (§3, §5, §6, §7, §8, §12, §14) and `docs/language/{POINTERS_AND_OWNERSHIP,ISOLATED_OBJECTS,BORROWING_AND_LIFETIMES,SIDE_EFFECTS,TYPESPECS_AND_GENERICS,STANDARD_LIBRARY,CHANNELS,INVOCATIONS_AND_THREADS,IR_ABI,TUPLES,FORWARD_PIPE,SYNCHRONIZED_OBJECTS}.md`.

## Key Bugs Found & Fixed During Testing
1. `EffectsAndAssignability.swift` (`hasExternalMutableProvenance`, `isExternalVariableRoot`): `.consuming` `self` and owned `take` parameters were treated as external mutable provenance.
2. `PolicyValidators.swift` (`checkVariableAccessEffects`): transferring an owned `take` parameter triggered `pure function cannot modify parameter '...'`.
3. `PatternMatchingAndUnions.swift`: whole-subject `checkLocalValuePureDeinit` rejected `match take self` on built-in `Optional`/`Result` methods; replaced with per-arm discarded/unmoved binding checks.
4. `TypeEnv.swift`: `Optional.Some(take v)` / `Optional.Some(take e)` used call-site `marker: .take` on variant field `_0` instead of expression `.take(...)`.
5. `GenericMonomorphization.swift`: eagerly monomorphized consuming methods on `Optional<StructWithDeinit>` / `Result<StructWithDeinit, E>` kept `isPure = true` while `satisfiesPureDeinit` conservatively returns `false` for structs with `deinit`.
6. `PointerTypeValidation.swift`: `validateTakePointerType` passed `.other(context: "parameter")` instead of `position` (blocking `local` non-copyable `take` params) and used `isAbstractType` instead of `containsAbstractTypeParam` (blocking `take opt: Optional<T>`).
7. `PointerConversionAndCalls.swift`: monomorphized Copyable `(take T) -> R` normalized to `(T) -> R` needed to accept `arg.marker == .take` inside monomorphized generic bodies.
8. `ExpressionChecking.swift`: `checkTakeExpr` rejected Copyable non-`single` pointers (e.g., `sync ptr`) inside monomorphized generic bodies (`Optional<sync const ptr Box>.expect`) and checked `isAbstractType` instead of `containsAbstractTypeParam`.
9. `ExpressionLowering.swift`: `lowerSelfRef` emitted `loadRef` on consuming `selfReg` (which holds a value `.objectType`, not a `.ref`).
10. `CFunctionEmitter.swift`: `.uninitialized` `.unionType` zero-initialized to `{0}` (matching variant `0` `Some`), causing `storeRef(..., dropOld: true)` in `init` to drop a phantom `Handle(id: 0)`; fixed with sentinel tag `0xFFFFFFFFu`.
11. `LilaIR.swift`: `IRFunction.signature` omitted `paramIsTake`, causing indirect calls through function values (like `sendFn := std.channels.oneshot.send<Res>`) to drop transferred rvalues prematurely.
12. `TypeSubstitution.swift`: `unifyType(.function)` rejected unifying `(take T) -> U` with concrete Copyable `(Int) -> Int`.
13. `FunctionLowerer.swift`: `setupParamPrologue` pushed drop guards for `take comptime` invocation descriptor parameters that `setupComptimeInvParams` overwrote with `hasDropGuard: false`, causing unbalanced drop guards in `std.parallel.join2`.
14. `LilaReflectMetadata.swift`, `ModuleExprResolution.swift`, `TypeEnv.swift`: synthetic `ReflectParamAccess` (containing `Value`, `Take`, `Single`, `Multiple`, `Sync`, `Isolated`, `Local`) collided with user union variants (e.g., `Step.Value` in `LilaRuntimeTests`) and broke `BuiltinReflectUnionKind.unionContainingVariant`'s unique-owner assumption; excluded `Reflect*` unions from unqualified variant lookup (they are always referenced qualified).

## Verification Status
- Updated 5 outdated test expectations revealed by the full suite run (`Tests/LilaChannelsTests.swift`, `Tests/LilaLocalityPolymorphismTests.swift`, `Tests/LilaPureReadConditionsAndStateEffectsTests.swift`, `Tests/LilaStep5Tests.swift`, `Tests/CrossFeatureSoundness/TakeAndControlFlowTests.swift`).
- `swift build --build-tests`: **passed with 0 warnings** across all library, executable, and test targets (1.04s).
- Full `swift test --parallel` suite (debug `-Onone`): **1057/1057 passed, 0 failures** (verified in `scratch/full_swift_test_final.log`).
- Targeted suite re-run before full pass (`LilaChannelsTests`, `LilaLocalityPolymorphismTests`, `LilaPureReadConditionsAndStateEffectsTests`, `LilaRuntimeTests`, `LilaStep5Tests`, `TakeAndControlFlowTests`, `LilaGeneralizedTakeAndConsumingMethodsTests`): all passed.
