# Consuming Array Ranges (`MoveSlice<T>`)

`std.collections.MoveSlice<T>` is an owned, consuming, FIFO range over elements
detached from an `Array<T>`. It is the runtime representation returned by
`takeMove` and is re-exported by `std.prelude` together with the free helpers
`takeMove`, `splitAt`, `splitBalanced`, and `consumeEachView`.

```lila
open std.collections

struct Job {
    id: Int,
    deinit { println("drop:" ++ std.convert.toString(self.id)) }
}

fn main() {
    var jobs: Array<Job> := [Job(1), Job(2), Job(3), Job(4)]
    let range := takeMove(mut jobs)          // jobs is empty and reusable
    let (var left, var right) := splitAt(take range, 2)
    for job in take left {
        println("left:" ++ std.convert.toString(job.id))
    }
    // Unconsumed right elements drop in reverse order: 4 then 3.
    println(jobs.isEmpty())
}
```

---

## 1. Ownership, Layout & Lifecycle

- `MoveSlice<T>` is an `object` in `std.collections` implementing `Iterator<T>`.
  It holds the shared detached root handle, a `cursor`, and an exclusive `end`
  index. Multiple slices produced by `splitAt`/`splitBalanced` share the same
  root safely through atomic reference counting.
- `MoveSlice<T>` is **owning and `!Copyable`**, with an explicit
  `@effects(Contained) deinit`. It is `Escapable` but `!NoDeinit`, so it cannot
  be stored in `synchronized object` fields, copied implicitly, or placed behind
  `multiple const ptr`.
- Every element is owned by exactly one live slice range. Moving an element out
  clears its slot; dropping a non-empty slice clears its remaining suffix in
  **reverse order** (`end - 1` down to `cursor`). Dropping a slice after a
  successful split never touches elements owned by the returned slices.
- `MoveSlice<T>` is unprintable (`print`, `println`, `Debug.println`, `fmt"..."`)
  and does not support built-in `==`/`!=`.
- `MoveSlice<T>` supports zero-sized element types (including zero-sized types
  with custom `deinit`). Unique detach, splits, `next`, and metadata reads are
  O(1); shared-source detach clones (to preserve array-copy semantics), and
  element cleanup/user callbacks traverse elements as expected.
- Random-access insertion/removal and `FixedArray<T, N>` consumption are out of
  scope; use `Array` for random-access mutation.

## 2. Construction & Source `Array` Semantics

```lila
@effects(Contained)
public fn takeMove<T>(items: mut Array<T>) -> MoveSlice<T>
```

- `takeMove` detaches the backing storage of `items` in O(1) and returns a slice
  covering all old elements. The source `items` becomes empty and remains fully
  reusable (`add`, `reserve`, `takeMove` again, etc.).
- Taking from an empty array takes a dedicated empty-root fast path and does not
  detach/allocate; the source stays empty and reusable.
- If the source array was copied before `takeMove`, the copy keeps its own
  elements: detach clones shared storage when necessary, preserving value
  semantics. The detached elements are owned solely by the returned range.
- `Array<T>.init()` starts with capacity `0` (lazy empty storage); the first
  allocation happens on mutation/`reserve`/`add`. This avoids backing allocation
  for empty splits and empty arrays while preserving normal `capacity()` and
  growth behavior afterward.
- `takeMove` is `@effects(Contained)`. It has a targeted compiler exemption so
  `takeMove(mut array)` accepts `Array<T>` even when `containsSync(T)`; general
  user functions taking `mut Array<sync-bearing>` remain rejected by the normal
  borrow rules.

## 3. Public API

```lila
@banEffects(Globals)
public object MoveSlice<T> implements Iterator<T> {
    @effects(Pure) public fn remaining() -> Int
    @effects(Pure) public fn isEmpty() -> Bool
    @effects(Contained) public mutating fn next() -> Optional<T>
    @effects(Contained, Adapts) public take fn splitAt(mid: Int) -> (MoveSlice<T>, MoveSlice<T>)
    @effects(Contained, Adapts) public take fn splitBalanced(parts: Int) -> Array<MoveSlice<T>>
    @effects(Contained, Adapts) public take fn consumeEachView<local? F: CallableMut(view T) -> Void>(take f: F) -> Void
    @effects(Contained) deinit
}
```

Free-function forms delegate to the methods and are also re-exported by
`std.prelude`:

```lila
@effects(Contained, Adapts)
public fn splitAt<T>(take ms: MoveSlice<T>, mid: Int) -> (MoveSlice<T>, MoveSlice<T>)

@effects(Contained, Adapts)
public fn splitBalanced<T>(take ms: MoveSlice<T>, parts: Int) -> Array<MoveSlice<T>>

@effects(Contained, Adapts)
public fn consumeEachView<T, local? F: CallableMut(view T) -> Void>(
    take ms: MoveSlice<T>,
    take f: F
) -> Void
```

### `remaining`, `isEmpty`, `next`

- `remaining()` returns `end - cursor`; `isEmpty()` is `cursor >= end`; both are
  `@effects(Pure)` metadata reads.
- `next()` (`@effects(Contained)`) pops the next element in FIFO order, advances
  `cursor`, and returns `Some(take element)`; it returns `None` once empty.
- `MoveSlice<T>` conforms to `Iterator<T>`, so `for item in take ms` drains it
  FIFO via `next()`. `break`/`return` drops the remaining suffix in reverse.

### `splitAt(take ms, mid)`

- Consumes `ms` and returns `(left, right)` where `left` covers the first `mid`
  elements and `right` covers the remainder, preserving order and sharing the
  root safely.
- `mid` must satisfy `0 <= mid <= remaining()`. `mid == 0` leaves `left` empty
  and `right` owning the original range; `mid == remaining()` leaves `right`
  empty.
- On invalid `mid` (`mid < 0` or `mid > remaining()`), the remaining owned
  elements are cleared explicitly in reverse order before trapping with
  `"MoveSlice splitAt index out of bounds"`, in both VM and C backends.

### `splitBalanced(take ms, parts)`

- Consumes `ms` and partitions it into balanced contiguous slices preserving
  order. With `n = remaining()` and `k = min(parts, n)`:
  - `base = n div k`, `rem = n mod k`;
  - chunk `i` (`0 <= i < k`) has length `base + (1 if i < rem else 0)`, starting
    at the running offset.
  - For example, 10 elements into 4 parts yields sizes `[3, 3, 2, 2]`; 2 elements
    into 5 parts yields 2 chunks of size 1.
- `parts <= 0` clears the remaining elements explicitly in reverse order and
  traps with `"splitBalanced parts must be >= 1"`.
- An empty slice (`n == 0`) returns an empty `Array<MoveSlice<T>>` for any valid
  `parts >= 1` (the source slice is emptied).
- Returned slices are ordered and independent; consuming/dropping one never
  double-drops elements owned by another.

### `consumeEachView(take ms, take f)`

- Consumes `ms` and invokes `f` once per remaining element in FIFO order with a
  `view T` borrow of the element in place. `F` is constrained by
  `CallableMut(view T) -> Void` (so mutable/local captures and `call`/`mut`
  tiers supported by `CallableMut` are accepted).
- The element stays owned by the slice while the callback runs. After the
  callback returns normally, its slot is cleared and the cursor advances; each
  element is dropped/moved **exactly once**.
- If the callback traps, VM cleanup drops the still-owned suffix in reverse
  order (elements after the current one in reverse, then the current element
  last); normal completion clears each element immediately after its callback.
- `consumeEachView` is rejected for `containsSync(T)` because the callback would
  form a `view T` borrow of a sync-bearing element. `takeMove`, `next`,
  `splitAt`, and `splitBalanced` remain available for sync-bearing `T`.

## 4. Effects, Capabilities & Reflection

- The object header is `@banEffects(Globals)` rather than `@effects(Contained)`
  so `Adapts` members can specialize to element/callback effects without
  inheriting a fixed object bound. `deinit` is explicitly `@effects(Contained)`.
  Shallow `reflect.deinitSideEffects(MoveSlice<T>)` is `[Contained]`.
- **Transitive drop effects:** dropping or dropping-by-split of `MoveSlice<T>`
  checks `effectiveDeinitEffects(T)` in addition to `[Contained]`. A caller under
  a narrower/ambient-free bound cannot acquire an ambient `T.deinit` through a
  `MoveSlice<T>` drop. `splitAt`, `splitBalanced`, and `consumeEachView` are
  `@effects(Contained, Adapts)` and propagate actual `T`/callback effects at the
  call site; a call is rejected when the caller's effect bound cannot cover them.
- **Pure:** `remaining`, `isEmpty`, and local `takeMove`/split/consume operations
  on `Pure`-ownable elements (`Plain`, `Int`, local `Pure` closures, etc.) are
  accepted inside `@effects(Pure)`. Dropping an owning `MoveSlice<T>` with
  ambient `T.deinit` effects inside `Pure` is rejected. Calls to `takeMove`,
  `next`, `splitAt`, `splitBalanced`, and `consumeEachView` on `!Copyable` or
  `mut` values are forbidden in Pure-Read Conditions (e.g. `if ms.next()...`).
- **Capabilities:** `reflect.kind(MoveSlice<T>) == "object"`, `isEscapable ==
  true`, `isLocal == false`, `isCopyable == false`, `hasDeinit == true`,
  `isNoDeinit == false`, `isFrozen == false`. `reflect.isMoveSlice(MoveSlice<T>)`
  is `true`; `reflect.elementType(MoveSlice<T>)` is `T`.
- **`containsSync`:** `MoveSlice<T>` is not borrowable as a view/slice, but
  FIFO `next`/splits operate by moving values and work on sync-bearing `T`.
  `consumeEachView` remains rejected by the borrow gating above. Synchronized
  object fields reject `MoveSlice<T>` (`NoDeinit` is required) and equality,
  formatting, `multiple const ptr`, and print/Debug are rejected as noted above.
- **Erased/unboxed closures:** capturing a `MoveSlice` by `[take ms]` in a
  boxed erased closure (`single const ptr (...) -> ...`) and unboxed closures is
  supported; box cleanup drops the owned range in reverse order. Local `view`
  erased closures reject `[take ...]` captures per existing closure rules.

## 5. Thread Safety, Channels & `std.parallel`

- The detached root is reference-counted with atomic operations and may be
  shared by split slices across threads or tasks. Each slice owns a disjoint
  cursor/end range; concurrent access to the same slice is still a normal data
  race (use one slice per task).
- **Channels/threads:** `std.threads.launch` and channel transfer validate
  `MoveSlice<T>` transitively through `T`, so transferable `T` (including plain
  structs, `single const ptr` values, etc.) can be moved through channels/threads
  as a `MoveSlice<T>`; non-transferable `T`, `Globals`-using `deinit`, or sync
  handles are rejected according to the normal transfer rules.
- **`std.parallel`:** `validateParallelValueType`/`validateScopedParallelType`
  special-case `reflect.isMoveSlice(t)`: the element type `T` is validated with
  bare `isolated object` permitted, so `offload`/`join*`/`scoped*` accept
  `MoveSlice<IsolatedGraph>` (each isolated object owns an independent region).
  Elements with `sync` pointers, ambient-deinit effects, non-transferable
  attributes, or erased/ambient callables are still rejected. `consumeEachView`
  in a Pure/Contained parallel context follows the normal `Adapts` effect and
  callback checks.

## 6. Runtime & Comptime Parity

- VM (`LilaVM`), C backend (`Runtime/C/lila_runtime.{h,c}`), and `comptime`
  support `takeMove`, `next`, `splitAt`, `splitBalanced`, `consumeEachView`,
  reverse suffix cleanup, shared-root reference counting, and zero-sized types.
- The C backend represents the root with a refcounted `LilaBuffer*` handle:
  detach preserves O(1) when uniquely owned and clones shared storage when an
  `Array` copy still references the original buffer; the source array is reset
  to a fresh typed empty buffer so subsequent `add`/reuse works.
- Generated C functions establish trap frames when they own guarded drops,
  monitors, GC root frames, or region-stack pushes. On `panic`/trap, the runtime
  longjmps to the innermost frame, runs guarded drops in reverse scope order,
  unlocks held monitors, restores GC/region frames, and rethrows the original
  message to enclosing frames. Owned-transfer call arguments disarm matching
  caller drop guards at the call site so moved values are cleaned up once by
  their callee. `lila_move_root_clear` is idempotent for repeated cleanup of
  shared slices, matching VM behavior.
- Validation traps (`splitAt`, `splitBalanced`) clear the remaining elements
  explicitly before trapping so cleanup is deterministic in both backends.

## 7. Non-Goals & Known Boundaries

- `std.parallel.batch` builds on `MoveSlice<T>`: `fromDrain`/`fromDrainMap`
  detach the source array into a `MoveSlice<T>` in O(1), `flatMap` drains
  returned arrays and drops unconsumed suffixes in reverse order, and
  `ChunkedArray.toArray` flattens stored chunks through move-drains. See
  [PARALLEL.md](PARALLEL.md#7-layer-3-stdparallelbatch).
- No random-access removal, insertion, indexing (`get`/`at`/subscript), or
  `FixedArray` consumption is provided.
