# LILA Consuming Array Ranges (`std.collections.MoveSlice<T>`)

## Goal

Add an owned, consuming range abstraction over detached `Array<T>` storage so
programs can take ownership of an array's elements, split the owned range in
O(1), drain it FIFO, consume element views, and use it through the language's
ownership, effect, reflection, and concurrency systems end-to-end (compiler,
VM, C backend, comptime, stdlib, documentation, tests).

## Public API (re-exported by `std.prelude`)

```lila
@banEffects(Globals)
public object MoveSlice<T> implements Iterator<T> {
    @effects(Pure) public fn remaining() -> Int
    @effects(Pure) public fn isEmpty() -> Bool
    @effects(Contained) public mutating fn next() -> Optional<T>

    @effects(Contained, Adapts)
    public take fn splitAt(mid: Int) -> (MoveSlice<T>, MoveSlice<T>)

    @effects(Contained, Adapts)
    public take fn splitBalanced(parts: Int) -> Array<MoveSlice<T>>

    @effects(Contained, Adapts)
    public take fn consumeEachView<local? F: CallableMut(view T) -> Void>(take f: F) -> Void

    @effects(Contained) deinit
}

@effects(Contained)
public fn takeMove<T>(items: mut Array<T>) -> MoveSlice<T>

@effects(Contained, Adapts) public fn splitAt<T>(take ms: MoveSlice<T>, mid: Int) -> (MoveSlice<T>, MoveSlice<T>)
@effects(Contained, Adapts) public fn splitBalanced<T>(take ms: MoveSlice<T>, parts: Int) -> Array<MoveSlice<T>>
@effects(Contained, Adapts) public fn consumeEachView<T, local? F: CallableMut(view T) -> Void>(take ms: MoveSlice<T>, take f: F) -> Void
```

* `MoveSlice<T>` is an owning `!Copyable`, `Escapable`, `!NoDeinit` object whose
  shared root handle is thread-safe (atomic refcounting). Slices from a split
  share the root and own disjoint `[cursor, end)` ranges.
* `takeMove` detaches non-empty array storage in O(1), leaves the source array
  empty and reusable, preserves copies of the source array (detach clones shared
  storage when needed), and uses a no-detach empty-root fast path for empty
  arrays.
* `next()` pops FIFO and clears the moved slot. Dropping a non-empty slice clears
  `[cursor, end)` in reverse order; moved elements are never dropped twice.
* `splitAt(mid)` validates `0 <= mid <= remaining()`, otherwise clears remaining
  elements explicitly and traps `"MoveSlice splitAt index out of bounds"`.
* `splitBalanced(parts)` uses `k = min(parts, n)`, `base = n div k`,
  `rem = n mod k`; `parts <= 0` clears remaining elements explicitly and traps
  `"splitBalanced parts must be >= 1"`; empty slice with valid parts returns
  `Array<MoveSlice<T>>()`.
* `consumeEachView` invokes `CallableMut(view T) -> Void` in FIFO order; the
  element slot remains live during the callback, is cleared on normal return,
  and is cleaned up on trap without double-drop.

## Effects, Capabilities & Restrictions

* `MoveSlice<T>` has `@banEffects(Globals)` header + explicit `@effects(Contained)`
  `deinit`; shallow `reflect.deinitSideEffects(MoveSlice<T>) == [Contained]`.
  Drop sites propagate `effectiveDeinitEffects(T)`; split/consume helpers use
  `Adapts` so concrete `T`/callback effects specialize in the caller's bound.
  Local `Pure` operations on Pure-ownable `T` work; ambient `T.deinit` under
  narrower bounds or `Pure` is rejected; Pure-Read Conditions reject consuming
  operations/mutating calls on `MoveSlice`.
* Capabilities: `Escapable`, `!Copyable`, `hasDeinit`, `!NoDeinit`, `!Frozen`;
  unprintable (`print`/`println`/`Debug.println`/`fmt` rejected); built-in
  `==`/`!=` rejected; `multiple const ptr` rejected; `synchronized object`
  fields rejected (`NoDeinit` required); struct fields allowed.
* Reflection: `reflect.kind(MoveSlice<T>) == "object"`;
  `reflect.isMoveSlice(MoveSlice<T>)`; `reflect.elementType(MoveSlice<T>) == T`;
  existing capability/effect reflection queries follow the rules
  above. `reflect.*` parser accepts `isMoveSlice` as a type-argument query.
* `containsSync(T)`: `takeMove(mut Array<T>)` has a targeted compiler exemption
  so it works even for sync-bearing `T` (general user `mut Array<sync>` remains
  banned); `MoveSlice<T>.next`, `splitAt`, `splitBalanced` work on sync-bearing
  elements (they move values); `consumeEachView` is borrow-gated and rejected.
* Parallel/channel/thread transfer validates `MoveSlice<T>` recursively through
  `T`; `std.parallel` permits bare `isolated object` elements of `MoveSlice<T>`
  (e.g. `offload` of `MoveSlice<IsolatedGraph>`), while still rejecting `sync`,
  ambient-deinit, and non-transferable elements. Splits can cross threads and
  channels when `T` is transferable.
* `Array<T>.init()`/empty literals use lazy capacity `0` storage; `reserve`/
  mutation allocates on demand, and `takeMove` resets the source to fresh empty
  storage so reuse works in VM/C.

## Backend & Comptime Requirements

* VM, C backend (`Runtime/C/lila_runtime.{h,c}`), and `comptime` parity for
  construction, next, splits, consumeEachView, reverse suffix cleanup, zero-sized
  types, shared-root refcounting, source reuse, array-copy detach semantics,
  channel/thread/parallel transfer, and validation traps.
* Validation traps (`splitAt`, `splitBalanced`) clear remaining elements
  explicitly before trapping in both VM and C.
* VM callback trap cleanup drops remaining suffix in reverse (current slot last);
  C matches via function trap frames and guarded-drop unwinding (see follow-up).

## Documentation, Prompt & Report Deliverables

* `docs/LANGUAGE_REFERENCE.md` §1 prelude + §13 section + §14 reflection table.
* `docs/language/MOVE_SLICES.md` (new focused spec) and updates to
  `STANDARD_LIBRARY.md`, `MODULES.md`, `PARALLEL.md`, `CHANNELS.md`,
  `SIDE_EFFECTS.md`, `SYNCHRONIZED_OBJECTS.md`.
* `Prompts/consuming_array_ranges.md` (this archive) and
  `Reports/consuming_array_ranges_2027-01-01.md`.
* Tests in `Tests/LilaMoveSliceTests.swift` covering positive VM/C parity,
  comptime/IR verification, cleanup/traps, negative compile diagnostics with
  spans, capabilities/reflection, Pure/Pure-Read, sync handling, and
  channel/thread/parallel transfer.
* `swift build --build-tests` 0 warnings; full debug `swift test` passing.

## Adapted Resolutions from Audit

* The draft referenced `std.parallel.batch`, which does not exist in this
  repository; batch/pipe integration is out of scope.
* The draft's `@effects(Contained)` object header conflicts with `Adapts` member
  specialization (fixed header bounds reject ambient callback effects). The
  implemented header is `@banEffects(Globals)` with explicit
  `@effects(Contained) deinit`, preserving `DeinitSideEffects == [Contained]`.
* Draft `splitBalanced`/`splitAt` `@effects(Contained)` without `Adapts` cannot
  propagate ambient `T.deinit` specialization; implemented as
  `@effects(Contained, Adapts)` (free functions and methods).
* Because LILA `private` is type-level, `MoveSlice`'s consuming helpers are
  public methods on the object with free functions delegating to them.
* Empty `Array` storage is lazy capacity 0 so `splitBalanced` empty results do
  not allocate and C detach reset uses a fresh typed empty buffer.
* Random-access removal and `FixedArray` consumption remain out of scope.

## Follow-up Resolutions (2027-01-01)

* **C trap unwinding fixed:** generated C functions now establish trap frames
  for guarded drops/monitors/GC/regions, unwind guarded drops in reverse on
  panic, unlock held monitors, restore runtime frames, and rethrow the original
  trap message. Owned-transfer call arguments disarm caller guards so moved
  values are not double-cleaned; `lila_move_root_clear` is idempotent.
* **`takeMove` source-array drop effects fixed:** flow analysis tracks local
  `Array` bindings that are definitely emptied by `takeMove(mut arr)` (including
  branch/loop/break joins) and clears that proof on reassignment or any non-read
  access (mutation, `mut` borrow, or `take`), so narrow-effect functions no
  longer falsely charge pre-detach element `deinit` effects while repopulated
  arrays still require them.
