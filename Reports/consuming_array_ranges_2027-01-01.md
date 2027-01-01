# Consuming Array Ranges (`std.collections.MoveSlice<T>`) Implementation Report

Date: 2027-01-01

Original prompt/archive: `Prompts/consuming_array_ranges.md`

## Summary

Implemented owned consuming ranges over detached `Array<T>` storage end-to-end:

- Added `std.collections.MoveSlice<T>` in
  `LilaStandardLibrary/std/collections/move_slice.lila`, implementing
  `Iterator<T>` with `remaining`, `isEmpty`, `next`, consuming `splitAt`,
  `splitBalanced`, `consumeEachView`, and reverse-suffix `deinit`.
- Added `takeMove`, free `splitAt`/`splitBalanced`/`consumeEachView` helpers, and
  re-exported `MoveSlice`, `takeMove`, `splitAt`, `splitBalanced`,
  `consumeEachView` from `std.prelude`.
- Added a new compiler/runtime builtin root handle `__MoveRoot<T>` rather than
  reusing copy-on-write `__Buffer<T>`: new `LilaType.moveRoot`,
  `IRType.moveRoot`, `IRBuiltinLayoutKind.moveRoot`, intrinsic operations
  `__moveRootEmpty/Detach/Take/Clear/At`, VM `VMMoveRootBox` with recursive lock
  and atomic-root semantics, C `LilaBuffer*` reference-counted representation,
  and `__bufEmptyVal` lazy empty `Array` support.
- Added type checking, lowering, DTO/cache persistence, reflection
  (`reflect.isMoveSlice`, `reflect.elementType`, array-like moveRoot handling),
  effects deinit propagation, phase/purity/sync gating, print/equality rejection,
  and C/VM/comptime parity.
- Added `Tests/LilaMoveSliceTests.swift` covering VM/C parity, comptime and IR
  verification, cleanup/trap behavior, negative diagnostics with `SourceSpan`,
  reflection/capabilities, effects/purity, sync gating, threads/channels, and
  parallel transfer.
- Follow-up bug fixes:
  - C backend panic unwinding for guarded drops/monitors/GC/regions with
    owned-transfer guard disarming and idempotent move-root clear.
  - Static drop-effect analysis tracks `Array` bindings definitely emptied by
    `takeMove(mut arr)` and invalidates the proof on repopulation/non-read access.
- Updated documentation:
  - `docs/LANGUAGE_REFERENCE.md` (§1 prelude, §13 API + example, §14 reflection)
  - `docs/language/MOVE_SLICES.md` (new detailed spec)
  - `docs/language/STANDARD_LIBRARY.md`
  - `docs/language/MODULES.md`
  - `docs/language/PARALLEL.md`
  - `docs/language/CHANNELS.md`
  - `docs/language/SIDE_EFFECTS.md`
  - `docs/language/SYNCHRONIZED_OBJECTS.md`
- Logged two open findings in `docs/CODE_HEALTH.md` (C trap unwinding, source
  array drop-effect false positive).

## Audit Adaptations / Contradictions Resolved

1. **`std.parallel.batch` does not exist** in the repository (only a planned
   reference in `PARALLEL.md`); batch/pipe integration was omitted.
2. **Object header effects:** `@effects(Contained)` on the object header would
   bind every member to a fixed Contained ceiling and reject `Adapts`
   specializations for ambient element/callback effects. `MoveSlice<T>` uses
   `@banEffects(Globals)` with explicit `@effects(Contained) deinit`, so shallow
   `reflect.deinitSideEffects(MoveSlice<T>)` remains `[Contained]` while
   `splitAt`/`splitBalanced`/`consumeEachView` specialize via
   `@effects(Contained, Adapts)`.
3. **Object `deinit` cannot be `Pure`:** per existing language rules, shallow
   deinit reflection for `MoveSlice<T>` reports `[Contained]`, not `[Pure]`.
4. **Type-level `private`:** because LILA `private` is module/type-level and free
   functions cannot access `MoveSlice` fields, the consuming helpers are public
   methods on `MoveSlice` with free functions delegating to them.
5. **Empty Array / split behavior:** `Array<T>.init()`/empty literals now use
   lazy capacity `0` storage (`__bufEmptyVal`) and `reserve` allocates on demand;
   `splitBalanced` on an empty slice returns an empty `Array<MoveSlice<T>>`
   without backing allocation. C detach resets source storage to a fresh typed
   empty buffer so reuse works after detach.
6. **Source-array copies & detach:** C detach preserves value semantics by
   cloning shared storage when `rc > 1`; unique storage is adopted O(1).
7. **Sync element handling:** `takeMove(mut Array<T>)` has a targeted monomorph
   exemption for sync-bearing `T` (general user `mut Array<sync>` remains
   rejected); `next`/splits work on sync-bearing `T`; `consumeEachView` stays
   borrow-gated and rejected. `MoveSlice` fields in synchronized objects remain
   rejected by `NoDeinit`.
8. **Parallel isolated elements:** `validateParallelValueType`/
   `validateScopedParallelType` special-case `MoveSlice<T>` to validate `T` with
   bare `isolated object` allowed, enabling `MoveSlice<IsolatedGraph>` across
   `offload` while preserving normal rejections for bare isolated objects in
   other contexts.
9. **Trap cleanup semantics:** validation traps (`splitAt` invalid index,
   `splitBalanced parts <= 0`) explicitly clear remaining elements in reverse
   before trapping in both VM and C. `consumeEachView` keeps the current slot
   live during the callback and clears it afterward (exactly-once cleanup);
   VM callback-trap cleanup drops the suffix in reverse with the current slot
   last. General C runtime panic unwinding remains a pre-existing limitation
   (logged in `docs/CODE_HEALTH.md`).
10. **Callback lifetime:** `consumeEachView` adapts the draft wording to keep
    cursor at the current index until callback return so trap cleanup cannot
    double-drop or skip the current element.

## Notable Supporting Fixes

During implementation/caching verification, two pre-existing cache-correctness
bugs surfaced and were fixed:

- **Generic method specializations and cached specializations:** specialized
  generic methods of generic owners are now stamped into already-instantiated
  owner definitions, and `injectGenericMethodSpecializations` also recovers
  specialized methods carried by replayed `instantiatedObjects`/`instantiatedUnions`
  cache deltas. This fixed stale/missing `MoveSlice<T>.consumeEachView__mono<...>`
  declarations when cache entries were reused across compilations.
- **Dynamic stdlib declaration plan/chunk cache keys:** `PortableIRChunkPlanner`
  plan cache was keyed only by declaration name, so monomorphized/closure-
  specialized stdlib declarations with reused canonical names could reuse a
  stale digest/IR chunk (exposed by different closure capture shapes). Dynamic
  names (`__mono<`, `#`, `__closure`) now bypass the name plan cache and the
  plan cache key version was bumped to `v5`.
- Added `isMoveSlice` to the parser's reflect type-argument query set so
  `reflect.isMoveSlice(MoveSlice<T>)` parses in expression contexts.
- Updated C pipeline append (`emitPipeAppendValue`) to allocate a typed
  `LilaBuffer` when appending to a lazy cap-0 `Array`, avoiding direct
  `lila_buffer_resize` on the immortal empty buffer (which has `elem_size` 0).
- Bumped cache schema version to 23 and `LilaCacheDTOFormat.version` to 9.
- Removed a pre-existing duplicate `.moveRoot` case warning in
  `LilaVMComptimeEvaluator`.

## Tests & Verification

- `Tests/LilaMoveSliceTests.swift` (18 tests) covers:
  - sequential FIFO drain, source empty/reuse, empty `takeMove`, partial drain
    with early `break`, reverse cleanup, zero-sized types with/without deinit,
    split shapes/order and boundary indices; array-copy detach behavior was also
    scratch-verified in VM and C (mutating both copy and source after detach);
  - `consumeEachView` callable/mut captures and normal VM/C parity;
  - VM/C parallel offload, threads, MPMC channels, offload of
    `MoveSlice<IsolatedGraph>`, channel transfer of `MoveSlice<Mixed>` and
    `MoveSlice<Graph>`, erased-closure `[take moveSlice]` cleanup, ambient-deinit/sync rejection;
  - reflection capabilities, `deinitSideEffects == [Contained]`, Pure flow and
    Pure-Read rejection, comptime execution and IR verifier;
  - runtime validation traps with reverse drops in VM/C and `consumeEachView`
    callback trap cleanup in VM;
  - negative diagnostics with spans: sync `consumeEachView` (pointer/struct/
    array elements), `takeMove` Pure/borrow violations, offload ambient-deinit
    and sync elements, multiple const ptr, synchronized object field, print/
    fmt/Debug/equality, Pure-Read conditions, ambient remap.
- Verification gates run at completion:
  - `swift build --build-tests`: succeeded with **0 warnings**.
  - Full `swift test` (debug `-Onone`): **1215 tests, 0 failures**
    (`Executed 1215 tests, with 0 failures (0 unexpected) in 466.452 seconds`).

## Follow-Up Bug Fixes (2027-01-01)

Both open findings logged during the initial pass were fixed and removed from
`docs/CODE_HEALTH.md`:

1. **C backend trap unwinding (`panic`/trap local cleanup):**
   - Added `LilaDropGuard`, `lila_drop_guards_unwind`, `lila_trap_detach`,
     `lila_trap_raise_owned`, and region stack depth save/restore to
     `Runtime/C/lila_runtime.{h,c}`.
   - Generated C functions with guarded drops, held monitors, GC root frames, or
     region-stack pushes now establish a trap frame with `setjmp`/`longjmp`;
     cleanup runs guarded drops in reverse scope order, unlocks held monitors,
     pops GC/region frames, and rethrows the original message to outer frames.
   - `emitCallDirect` disarms caller drop guards for `ownedTransfer` arguments so
     moved values are cleaned up once by the callee instead of freeing/dropping
     shared roots twice during cross-frame unwinding.
   - `lila_move_root_clear` is idempotent for already-cleared slots to match VM
     cleanup semantics.
   - `testConsumeEachViewTrapCleanup` now verifies C stdout/stderr/exit parity in
     addition to VM; callback trap cleanup drops `drop:3`, `drop:2` with original
     `boom` message and no ASAN errors (also verified validation-trap C outputs).

2. **Static drop-effect false positive after `takeMove(mut arr)`:**
   - Added `FlowState.definitelyEmptiedCollections` (with branch, loop, break,
     speculative-default, scope, and callable-reset snapshots) and invalidation
     in `checkVariableAccessEffects` for any non-read access (mutation, `mut`
     borrow, `take`) plus `markMoved`/`markLive`.
   - `recordTakeMoveSourceEmptied` records direct local `mut Array<T>` source
     arguments after `takeMove` specialization succeeds; pending local/parameter
     deinit checks skip emptied source arrays.
   - Added `testTakeMoveSourceArrayDropEffects` covering positive narrow-effect
     return plus negative repopulated/conditional-repopulation cases.

## Limitations / Follow-Ups

- `std.parallel.batch` is absent; no pipe/batch integration was added.
- Random-access removal/insertion and `FixedArray` consumption are out of scope.
- C detach of an array that has live copies clones the backing buffer (needed
  for copy semantics); unique detach remains O(1).
