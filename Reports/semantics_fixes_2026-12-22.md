# Semantics Fixes (2026-12-22)

Implements the five semantics entries from `docs/CODE_HEALTH.md`:

1. **Native file-scope destructuring lowering** — removed the hidden `$__tuple_destructure` global expansion in `ScopeResolution.swift`; `LilaIRLowerer` now registers each top-level binding once and emits a single grouped initializer that moves non-copyable elements, drops `_` wildcards in reverse order, preserves per-binding mutability/visibility metadata, and classifies module-level destructuring with other module constants.
2. **Field-backed borrowed tuple views** — read-only pointer destructuring (`StatementLowering.swift.bindReadOnlyPointerDestructure`) and borrowed `match`/loop pattern bindings (`collectPatternBindings`) now build view pointers from `refField`/`refPointer` field references instead of stack copies; VM `refPointer`/union field refs support read-only field projections.
3. **Global fresh-rvalue ownership transfer** — non-copyable value parameters use owned-transfer mode; call-site lowering derives transfer from parameter types (including indirect/function-value calls), removes all channel name-prefix special cases, preserves partial guards for later-argument traps, and consumes owned values through buffer/channel intrinsics.
4. **Bare `mut T` whole-target assignment** — `StatementChecking.checkVariableAssignment` accepts assignments through `.pointer(.local(isMutable: true), pointee)` bindings, validates 2-level pointer/link slot borrows, and lowers them to immediate-pointee `refPointer` + `storeRef(dropOld:)`.
5. **Drop-site `deinit` effects outside `@sideEffects(Pure)`** — added aggregate `deinitEffects(of:)` computation (including nested/generic fields, objects, structs, unions, buffers, pointers) and checked `deinitEffects ⊆ allowedEffects` for owned locals/temporaries, destructuring, rvalue `match`, and object/struct drops; local `struct` `deinit` inherits its enclosing callable's effect bound while `Pure` conservatively rejects `struct` `deinit`.

Updated `docs/language/{BORROWING_AND_LIFETIMES,SIDE_EFFECTS,TUPLES,CHANNELS}.md` and added `Tests/LilaSemanticsFixesTests.swift`.
