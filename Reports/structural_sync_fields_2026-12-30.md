# Structural `sync (const | mut) ptr` Fields Implementation Report — 2026-12-30

Source prompt: [Prompts/STRUCTURAL_SYNC_FIELDS.md](../Prompts/STRUCTURAL_SYNC_FIELDS.md).

## Implemented

- Lifted the user-composite sync-storage ban for `struct`, `local struct`, generic/`<local? T>` structs/unions, and recursive unions in declaration and monomorphization checks. Kept the ban on all object kinds (`object`, `local object`, `isolated object`, `synchronized object` fields including `isolated` fields), `Deque`/`Map`/`Set` object collections, `newtype` wrappers (including aliased/generic instantiations), `single const ptr`/`multiple const ptr`/`link T`, and mixed link+sync composites.
- Made structural `containsSync` storage-only for resolved nominals: traverses substituted fields/variants/aliases/newtypes and skips phantom generic arguments, function/erased-closure signatures, `Invocation<R>`/`LiThreadHandle<R>`/`Pending<R>` result payloads, and channel-handle type arguments. Cycle-safe traversal gives least-fixed-point reachability.
- Updated LilaIR pass-mode/storage queries (`irTypeContainsSyncPointer`, `lilaTypeContainsSyncPtr`, new `irTypeIsCopyable` helper) so copyable containsSync structs/unions/closure receivers pass by value in VM and C, with `.ownedTransfer` for `take` `!Copyable` values.
- Added `!Copyable` containsSync union restrictions: user non-consuming `fn` methods, custom operators, and addressable borrow/exclusive-reborrow `match` are rejected, while built-in `Optional`/`Result` and `std.channels` result-union tag predicates remain available (including in Pure-Read Conditions).
- Added Copyable containsSync union value-copy receivers in IR lowering, rejected `@lifetime(self)`/borrow returns on containsSync union methods, and validated custom-operator operands by value copy vs `!Copyable` rejection.
- Tightened Pure-Read Condition method-receiver rejection for containsSync user unions while preserving the field-projection carve-out for non-sync fields and lock-free `Frozen` public-let reads; permitted unboxed closure capture projections (`[ctx.env]`, `[ctx.metrics.limit]`) while rejecting handle captures.
- Unified closure capture rules: unboxed Copyable containsSync closures stay `Callable` with copy receivers; `!Copyable` containsSync closures normalize to consuming `CallableOnce`; mutable `[var]`/CallableMut combinations with sync captures are rejected; closure invocation in Pure-Read Conditions is rejected; erased/boxed invocation captures remain rejected. `Invocation<R>`/`LiThreadHandle<R>` result payloads remain exempt.
- Enforced `!containsSync` in the borrow-only mutable local partition so `MutScopedCtx` cannot auto-reborrow; Copyable `ScopedCtx` copies retain local Slice borrow provenance.
- Updated `LilaWhereInference` untyped-helper failures for non-copyable sync-bearing values (hint to annotate `take`).
- Rejected `Contiguous`/`MutContiguous` conformance on containsSync types.
- Bumped compilation-cache schema version to 18 for the semantic change.

## Tests and verification

- Added `Tests/LilaStructuralSyncFieldsTests.swift` covering struct/union sync storage, value-copy matching, VM/C parity, expected-type downgrade, ownership/generic/where inference, unborrowability and container gates, phantom generics, union methods/operators/match/metadata exemptions, Pure-Read field projection and rejections, closures/invocations/threads/channels/parallel, deinit effects/comptime/statics/reflection, and local composite copy/reborrow.
- Updated pre-existing tests that asserted the old blanket user-struct/union sync-field ban and pipe error wording.
- Fixed the logged C backend recursive-union limitation: union fields that close a value-layout cycle back to their owning union are now stored through refcounted `LilaRecBox_*` heap indirections in the C backend, with cycle-aware union struct emission, topological ordering, construct/get/refField access, and retain/release/drop/trace/equality/format handling. Recursive, mutually recursive, and structurally recursive union programs now build and match LilaVM output in C.
- Consolidated the sync container borrow-method gate list (`syncGatedContainerBorrowMethods`) and unified LilaType `containsSync`/synchronized-object containment on one storage-only structural witness walker (`containsSyncWitness`); IR nominal containment delegates to the single IRType walker.
- `swift build --build-tests` succeeds with 0 warnings; full `swift test` passes (1142 tests) in debug mode.

## Findings

- The C recursive-union bug and duplicated gate/walker debt logged during this work were resolved before commit; `docs/CODE_HEALTH.md` has no open entries from this feature.
