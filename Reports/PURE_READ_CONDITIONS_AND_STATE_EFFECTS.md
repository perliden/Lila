# Implementation Report: Hierarchical `State.Read` / `State.Write` Effects & Pure-Read Conditions (Level 1)

## Summary
Implemented hierarchical `State.Read` / `State.Write` side effects and Level 1 (Memory & Ownership Safety) pure-read condition enforcement entirely at compile time in `LilaCompiler`, with zero IR, bytecode, or VM changes.

## Compiler Changes

### Part 1: Hierarchical `State.Read` and `State.Write` Effects
- **Effect Hierarchy (`Sources/LilaCompiler/LilaAST/ASTTypesAndEffects.swift`)**:
  - Added `LilaEffect.stateRead` (`"State.Read"`) and `LilaEffect.stateWrite` (`"State.Write"`) under `State`.
  - Updated `LilaEffectSet.permits(_:)` with an exhaustive switch so `State` subsumes both `State.Read` and `State.Write`, `{State.Read, State.Write}` satisfies `State`, and `State.Read` / `State.Write` are independent sibling effects. Added `permitsStateRead`, `permitsStateWrite`, and `hasAnyState`.
- **Global Access Classification (`PolicyValidators.swift`, `EffectsAndAssignability.swift`, `StatementChecking.swift`, `ExpressionChecking.swift`, `MemberAndOperatorChecking.swift`, `ClosuresAndWhere.swift`, `PointerConversionAndCalls.swift`, `LoweringBuilders.swift`)**:
  - Replaced `isWrite: Bool` in `checkVariableAccess` / `checkVariableAccessEffects` with `VariableAccessKind` (`.read`, `.write`, `.readWrite`).
  - Reads, non-mutating calls, `view` borrows, slicing, `for`/`for view`, and read-only `match` on mutable `var` globals require `State.Read`.
  - Whole-variable reassignment `g := expr` requires `State.Write` on the LHS (plus any reads in `expr`).
  - Field/element mutations, `mutating fn`, `mut` arguments, `for mut`, `take g` / `[take g]`, and destructive `take g.slot` require `State.Read, State.Write` on mutable `var` globals.
  - Mutating through an immutable `let` global owning `single mut ptr T` requires `State.Write` (while `sync mut ptr T` globals remain free).
- **Borrow Locks, Exclusivity, Concurrency & Reflection (`PointerTransfersAndLifetimes.swift`, `PointerConversionAndCalls.swift`)**:
  - Updated `checkMutableGlobalLocksForCall` and `checkCallSiteBorrowExclusivity` so active Read borrow locks on mutable `var` globals permit `State.Read` callees while rejecting `State.Write` / `State`, and active Exclusive borrow locks reject `State`, `State.Read`, and `State.Write`.
  - Verified `@pure`, `synchronized object`, `comptime`, and `std.threads.launch` reject `State`, `State.Read`, and `State.Write`, and `reflect.*` hierarchy queries handle `"State"`, `"State.Read"`, and `"State.Write"`.

### Part 2: Pure-Read Conditions & Short-Circuit RHS (Level 1)
- **Inline Context Tracking (`LilaTypeChecker.swift`, `StatementChecking.swift`, `PatternMatchingAndUnions.swift`, `ExpressionChecking.swift`, `ClosuresAndWhere.swift`, `WhereTypeInference.swift`)**:
  - Added `ConditionRestrictionContext` (`.ifCondition`, `.elseIfCondition`, `.matchGuard`, `.shortCircuitAndRHS`, `.shortCircuitOrRHS`) and `readOnlyConditionContext` / `isCheckingElseIfBranch` on `CheckContext`, using flat save/restore (no extra `-Onone` closure frames) and resetting cleanly across `withMonomorphizedBody`, `checkCallableBody`, and closure bodies.
  - Applied restrictions recursively to `if` / `else if` conditions, `match` arm `if` guards (replacing the old ad-hoc `cannotMoveInMatchGuard` check), and RHS of `and` / `or` everywhere (leaving `xor`, `while` top-level conditions, and leftmost LHS outside conditions unrestricted, and clearing restriction inside closure literal bodies while still checking closure capture lists).
- **Enforcement & Diagnostics (`PolicyValidators.swift`, `Diagnostics.swift`, `PointerTypeValidation.swift`, `PointerConversionAndCalls.swift`, `GenericMonomorphization.swift`, `MemberAndOperatorChecking.swift`, `ConstructorAndInferenceChecking.swift`, `PatternMatchingAndUnions.swift`, `LoweringBuilders.swift`)**:
  - Added `LilaCompileError.pureReadConditionViolation(String)` and `PureReadConditionValidator` forbidding `take` (before `movedVariables` mutation), `mut` arguments, `mutating fn` calls (concrete, `sync mut ptr`, and parametric generic `typespec` requirements), `State.Write` / `State` calls, passing `sync mut ptr T` (or `Array`/`FixedArray`/`Optional`/`Result` holding it via `containsSyncMutPtr`), and higher-order callbacks on built-in containers holding `sync mut ptr T`.

## Existing Codebase & Test Migrations
- **`Sources/LilaCompiler/LilaTypeChecker/TypeEnv.swift` (`Optional<T>.filter`)**: Extracted `pred(v)` into `let $__keep := pred(v)` before `if $__keep` so instantiating `Optional<sync mut ptr T>` (triggered transitively by `Array<sync mut ptr T>`) compiles cleanly under Level 1.
- **`LilaStandardLibrary/std/optional/optional.lila` & `LilaStandardLibrary/std/collections/algorithms.lila`**: Extracted `pred(...)` / `cmp(...)` calls into local `let` bindings prior to `if` conditions in `filter`, `any`, `all`, `find`, `countWhere`, and `sortBy`.
- **`Tests/LilaArithmeticAndBitwiseTests.swift` (`testBooleanOperatorsAndShortCircuit`)** & **`Tests/LilaVMTests.swift` (`testVMArithmeticConversionsAndShortCircuit`)**: Migrated `and`/`or` RHS test helpers from `@sideEffects(State)` to `@sideEffects(IO.Console)` while preserving runtime short-circuit verification.
- **`Tests/LilaLanguageImprovementsTests.swift` (`testMatchGuardAndLiteralSubpatternErrors`)**: Updated assertion from `.pointerError` to `.pureReadConditionViolation`.
- *(Note on spec example `[v := tryPop(mut s)]`)*: LILA's v1 closure capture grammar supports `[x, take p, alias := path]` where `path` is a member-access path rather than an arbitrary expression, so closure capture-list tests cover `[take item]` under restricted contexts.

## Documentation & Code Health
- Updated `docs/LANGUAGE_REFERENCE.md` Sections 4, 5, 5.6, 8, 9, and 10.
- Updated `docs/CODE_HEALTH.md` with the `sync const ptr T` follow-up investigation item, per-expression `SourceSpan` architectural gap, and mutable-global/parser structural notes.
- Added comprehensive test suite in `Tests/LilaPureReadConditionsAndStateEffectsTests.swift` (10 test methods covering Part 1 and Part 2 accept/reject matrices and `-Onone` deep-chain stress test).

## Verification
- `swift build` and full `swift test` results recorded below after final edits.
