# Structured Non-Ambient Parallelism (`std.parallel`)

`std.parallel` provides structured, strictly non-ambient data and task parallelism built on a fixed core-sized worker pool in both `LilaVM` and the C11 runtime (`Runtime/C/lila_runtime.{h,c}`). It is not auto-exported by `std.prelude`; access it via `open std.parallel` or qualified paths.

*(Note: `std.parallel.pipe` provides channel-backed streaming pipelines — see [PARALLEL_PIPE.md](PARALLEL_PIPE.md). `std.parallel.batch` remains a planned future sibling for chained pure parallel pipelines.)*

---

## 1. Execution Model & Non-Ambient Safety Guarantees

| Property | `std.parallel` (Core, Layer 1 & Layer 2) |
| :--- | :--- |
| Effect class | `@effects(Contained)` everywhere (forbids `Outside`, `Concurrency`, `Blocking`, `Globals`) |
| Usable in `@effects(Pure)` | Yes, when any `mut` or `take` targets are purely function-local (read-only slice APIs work on parameter arrays/slices) |
| Usable in `synchronized object` | Yes, under `@banEffects(Globals, Blocking, Threads, Sync)` (holds the monitor until return) |
| Usable in `comptime` | Yes, executes synchronously left-to-right inline with identical results and traps |
| Worker pool & fallback | Fixed core-sized pool with bounded-queue inline fallback and claim-own-task waiting |
| Nesting | Deadlock-free: final branch/chunk runs inline; saturated queues fall back inline |
| Determinism | Identical results, reduction order, and lowest-index traps across 1 core, $N$ cores, inline fallback, and `comptime` |

---

## 2. Core: `Pending<R>`, `offload`, and `collect`

```lila
public object Pending<R> {
    @effects(Contained)
    deinit // Cancels Queued tasks, waits for Running tasks, drops produced value, discards trap
}

@effects(Contained)
public fn offload<R, F: @effects(Contained) CallableOnce() -> R>(
    take task: F
) -> single const ptr Pending<R>

@effects(Contained)
public fn collect<R>(
    take pending: single const ptr Pending<R>
) -> R
```

- `offload` validates `task` at compile time via recursive `reflect.*` checks (accepting unboxed invocations, `CallableOnce` closures, or boxed `single const ptr Invocation<R>`), submits it to the worker pool (executing inline if the bounded queue is full), and returns `single const ptr Pending<R>`.
- `collect` waits for completion (atomically claiming the task inline if it is still `Queued`), re-raises any captured trap on the calling thread, or returns `R`.
- Dropping an uncollected `Pending<R>` cancels it if `Queued`, waits for completion if `Running`, runs `deinit` on any produced value, and discards any captured trap.
- `Invocation<R>` satisfies pure-`deinit` requirements when its effect set is a subset of `@effects(Contained)` and all captured argument types satisfy pure-`deinit`.

---

## 3. Layer 1: Multi-Task Fork-Join (`join2`–`join4` & `collectAll`)

```lila
@effects(Contained)
public fn join2<R1, R2, F1: @effects(Contained) CallableOnce() -> R1, F2: @effects(Contained) CallableOnce() -> R2>(
    take a: F1,
    take b: F2
) -> (R1, R2)

// join3/join4 follow the same generic CallableOnce pattern for 3–4 branches.

@effects(Contained)
public fn collectAll<R>(
    take pending: single mut ptr Array<single const ptr Pending<R>>
) -> Array<R>
```

- **`join2`–`join4`:** Submit the first `k - 1` tasks to the worker pool and run the final task inline under trap capture. Results and traps resolve strictly left-to-right; if branch `i` traps, already-collected results `0 ..< i` and remaining handles `i + 1 ..< k` are dropped/cancelled cleanly before re-raising branch `i`'s trap.
- **`collectAll`:** Drains `pending` in FIFO order using an $O(1)$-per-element non-copyable move-drain. Works with both `take handles` and fresh array literals `[offload(...), offload(...)]`, returns `[]` on empty input, and on trap cancels/drops remaining handles, drops already-collected outputs in reverse order, and re-raises the lowest-index failing task's trap.
- Because `join2`–`join4` and `collectAll` take ownership parameters, they are rejected inside Pure-Read Conditions.

---

## 4. Scoped Fork-Join (`scopedJoin2`–`scopedJoin4` & `scopedRun2`–`scopedRun4`)

`join2`–`join4` reject local captures because a `Pending<R>` handle can outlive the caller's frame. Scoped fork-join permits `!Escapable` captures (`<local? F>`) by guaranteeing that every worker joins before the call returns:

```lila
@effects(Contained)
public fn scopedJoin2<R1, R2, local? F1: @effects(Contained) CallableOnce() -> R1, local? F2: @effects(Contained) CallableOnce() -> R2>(
    take a: F1,
    take b: F2
) -> (R1, R2)

@effects(Contained)
public fn scopedRun2<local? F1: @effects(Contained) CallableOnce() -> Void, local? F2: @effects(Contained) CallableOnce() -> Void>(
    take a: F1,
    take b: F2
) -> Void

// scopedJoin3/4 and scopedRun3/4 follow the same pattern for 3–4 branches.
```

- **Two families:** `scopedJoin*` returns a heterogeneous tuple and therefore requires every `Ri` to be non-`Void` and `Escapable`. `scopedRun*` handles in-place `Void` work such as disjoint `MutSlice` partitions. LILA tuples cannot contain `Void`, and the language has no function overloading.
- **Scoped captures:** `view T`, `mut T`, local slices, local unboxed closures, and local composites containing these are accepted recursively. Captured local borrows keep their lexical locks until the call joins. Overlapping sibling borrows are rejected, while shared reads and field-disjoint borrows (including pre-bound invocations over `splitAtMut` halves) are permitted.
- **Still rejected:** `sync` pointers, **any containsSync struct/union/closure (including a closure capturing a sync handle or Copyable containsSync value)**, nested `Invocation`/LiThreadHandle/`Pending`/channel handles, erased closure pointers (`reflect.kind(pointee) == "erasedClosure"`), ambient-effectful callables, types whose transitive `deinit` has ambient effects, and exposed `link` captures. A distinct isolated object may be captured through `view`/`mut` as one sealed lock root. `MoveSlice<T>` is validated recursively through its element type `T` and permits bare `isolated object` elements (so `offload(invocation f(takeMove(mut arrayOfIsolated)))` is accepted because each element owns an independent region), while still rejecting sync, ambient-deinit, and non-transferable elements. Rejection is enforced by `std.parallel`'s own validators in `parallel.lila` (not a single `transfer.lila` path).
- **Execution:** Branches `0 ..< k - 1` go to the bounded pool and branch `k - 1` runs inline under trap capture, matching `join2`–`join4`. Every running worker is joined before return or trap propagation. Traps resolve left-to-right; successful results are dropped in reverse order on failure.
- **Trap effects:** All branches before the first trapped branch complete. Branches after it may complete or be cancelled depending on scheduling, so their effects are unspecified; safety, cleanup, and first-trap priority are deterministic.
- **Allocation boundary:** No public scoped handle or result allocation is introduced. Worker-pool bookkeeping still allocates task records internally.
- **Contexts:** Usable in `@effects(Pure)` when `mut`/`take` targets are purely local, in `synchronized object` methods, and in `comptime` (synchronous left-to-right fallback). Because they take ownership (`take`), calls are rejected in Pure-Read Conditions.

```lila
@effects(Contained)
fn fillRec(slice: mut MutSlice<Int>, base: Int) {
    if slice.count() <= 1 {
        if slice.count() == 1 { slice.set(0, base) }
        return
    }
    let (var left, var right) := slice.splitAtMut(slice.count() div 2)
    scopedRun2(
        invocation fillRec(mut left, base),
        invocation fillRec(mut right, base + left.count())
    )
}
```

---

## 5. Layer 2: Scoped Slice Partitioning

Layer 2 partitions a contiguous `local Slice<T>` or `mut MutSlice<T>` into `k := min(p, n)` disjoint, non-empty balanced chunks covering `0 ..< n` contiguously with zero input copying:

- `base := n div k`, `rem := n mod k`
- For chunk `i` in `0 ..< k`: `chunkLen := base + (if i < rem { 1 } else { 0 })`, `chunkStart := i * base + min(i, rem)`.
- On `n == 0`, 0 chunks execute (returning `[]` for `mapChunks*`/`map*`, `initial` for `foldChunks*`, no-op for `forEach*Mut*`).

### Public API

```lila
// Chunk-level APIs (`parts: Int >= 1` required for strict host-independent determinism)
@effects(Contained)
public fn mapChunks<In, Out, F: @effects(Contained) Callable(local Slice<In>) -> Out & Frozen>(
    data: local Slice<In>,
    f: F,
    parts: Int
) -> Array<Out>

@effects(Contained)
public fn forEachChunkMut<T, F: @effects(Contained) Callable(mut MutSlice<T>) -> Void & Frozen>(
    data: mut MutSlice<T>,
    f: F,
    parts: Int
)

@effects(Contained)
public fn foldChunks<
    T,
    Acc,
    FMap: @effects(Contained) Callable(local Slice<T>) -> Acc & Frozen,
    FCombine: @effects(Contained) Callable(take Acc, take Acc) -> Acc & Frozen
>(
    data: local Slice<T>,
    take initial: Acc,
    mapChunk: FMap,
    combine: FCombine,
    parts: Int
) -> Acc

// Element-wise APIs (`parts: Int := 0` auto-sizes to pool width; output invariant to `parts`)
@effects(Contained)
public fn map<In, Out, F: @effects(Contained) Callable(view In) -> Out & Frozen>(
    data: local Slice<In>,
    f: F,
    parts: Int := 0
) -> Array<Out>

@effects(Contained)
public fn forEachMut<T, F: @effects(Contained) Callable(mut T) -> Void & Frozen>(
    data: mut MutSlice<T>,
    f: F,
    parts: Int := 0
)
```

*(Note: The former `*With` variants — `mapChunksWith`, `forEachChunkMutWith`, `foldChunksWith`, `mapWith`, and `forEachMutWith` — have been removed in favor of zero-allocation inline captures on unboxed closures.)*

### Key Rules & Compile-Time Validation

- **Parameter name `initial` on `foldChunks`:** Because `init` is a reserved keyword in LILA, `foldChunks` names the initial accumulator parameter `take initial: Acc` (matching `std.collections.fold`, which consumes its initial accumulator with `take initial: Acc`; copyable callers still pass literals/values normally).
- **`foldChunks` accumulator rule:** `Acc` must be `Copyable` or `single (const | mut) ptr U` (handled via `comptime if reflect.pointerAccess(Acc) == ReflectPointerAccess.Single` with `take`). Bare non-pointer `!Copyable` accumulators are rejected at compile time. For `single mut ptr` accumulators, callers bind `let initAcc: single mut ptr Acc := ...` and pass `initial: take initAcc`.
- **Inline `Frozen` captures:** Layer 2 callbacks are constrained by `@effects(Contained) Callable(...) -> ... & Frozen`. Callers may pass named function items or inline unboxed closures capturing `Frozen` values and `multiple const ptr` handles (e.g., `fn [factor] (x) = x * factor`) with zero heap allocation and full C loop inlining.
- **Mutable slice binding:** `forEachChunkMut` and `forEachMut` take `data: mut MutSlice<T>`, so callers bind `var ms := nums.asMutSlice()` inside a lexical scope and pass `mut ms`.
- **Primitive borrow auto-deref:** Local borrows (`view`/`mut`) of numeric primitives, `Bool`, and `String` auto-dereference in built-in operators and explicit numeric conversions (`Int(x)`, `Float64(x)`), enabling concise kernels like `for mut x in chunk { x := x * factor }` and `fn sq(x: view Int) -> Int = x * x`. Direct escape into a non-pointer target remains forbidden.
- **Recursive non-ambient sendability validation:** All `std.parallel` APIs validate element/argument/return/callback types via `validateParallelValueType` / `validateScopedParallelType` using `reflect.*`:
  - Rejects `Void` returns/outputs/accumulators.
  - Unconditionally rejects erased function types (`reflect.isFunction(t)` — `(P...) -> R`, `single const ptr (P...) -> R`, `view (P...) -> R`, and composites holding them).
  - Structurally validates unboxed callables (`reflect.isUnboxedCallable(t)`), rejecting any ambient effect (must be `Pure` or `Contained`) and recursively validating all captured fields in `reflect.fields(t)`.
  - Rejects `Pending<R>`, `Invocation<R>`, `LiThreadHandle<R>`, `!Escapable` (`view`/`mut`/local composites outside scoped fork-join), `sync (const | mut) ptr`, **any containsSync struct/local struct/union and any sync-capturing closure** (inherited through `reflect.fields`/`reflect.variants`), unsealed `link U` (`ReflectPointerAccess.Isolated`), mutable `multiple` pointers, and any type whose transitive `effectiveDeinitEffects` includes ambient effects (`Outside`, `Concurrency`, `Blocking`, `Globals`). `std.parallel.pipe` separately applies `std.internal.checkTypeTransferableNoSync` in `pipe.lila` to reject sync-bearing payloads and `Pipe<T>` types.
  - **Layer 2 `Frozen` requirement:** Layer 2 callbacks are bounded by `@effects(Contained) Callable(...) -> ... & Frozen`. Since every containsSync type is structurally `!Frozen`, sync-bearing closures/captures cannot satisfy Layer 2 callback bounds; only non-sync `Frozen` captures (e.g. `fn [factor] (x) = x * factor`) are accepted.
  - Bare `isolated object` elements (e.g., `Array<IsolatedObj>`) are allowed in **Layer 2 slice inputs (`In`/`T`)** only because each element owns an independent `RegionHeap`; outputs (`Out`, `Acc`) and Layer 1 arguments/returns reject bare `isolated object` (wrap in `single ptr`), except that `MoveSlice<T>` elements are validated with bare `isolated object` permitted across offload/scoped/thread/channel transfer.
- **Unconditional join-on-trap invariant:** Scoped Layer 2 execution guarantees every `Running` worker finishes before the call returns or propagates a trap (preventing use-after-free on the caller's backing buffer), drops produced partial outputs in reverse order, and re-raises the lowest-index failing chunk's trap.
- **Runtime `parts` validation:** `parts <= 0` traps with `"parts must be >= 1"` on `mapChunks`/`forEachChunkMut`/`foldChunks`; `parts < 0` traps with `"parts must be >= 0"` on `map`/`forEachMut`.
- **Pure-Read Conditions:** `forEachChunkMut` and `forEachMut` accept `mut` parameters and are rejected in Pure-Read Conditions; `mapChunks`, `foldChunks`, and `map` over read-only slices are permitted (unless passing `take` for a `single ptr` `Acc` in `foldChunks`).

---

## 6. Usage Examples

```lila
open std.parallel

@effects(Contained)
fn buildReport(
    cfg: multiple const ptr Config,
    take rawA: single mut ptr ByteBuf,
    take rawB: single mut ptr ByteBuf
) -> Report {
    let (stats, checksum) := join2(
        invocation computeStats(cfg, take rawA),
        invocation computeChecksum(take rawB)
    )
    return Report(stats, checksum)
}

@effects(Pure)
fn sumChunk(chunk: local Slice<Float64>) -> Float64 {
    var total := 0.0
    for view x in chunk {
        total := total + x
    }
    return total
}

@effects(Pure)
fn add(a: Float64, b: Float64) -> Float64 = a + b

@effects(Pure)
fn parallelSum(nums: Array<Float64>) -> Float64 {
    return foldChunks(nums.asSlice(), initial: 0.0, mapChunk: sumChunk, combine: add, parts: 4)
}

@effects(Contained)
fn scaleAll(nums: mut Array<Float64>, factor: Float64) {
    var ms := nums.asMutSlice()
    forEachChunkMut(mut ms, fn [factor] (chunk) {
        for mut x in chunk {
            x := x * factor
        }
    }, parts: 4)
}

@effects(Pure)
fn scaleAndSquare(nums: Array<Int>, factor: Int) -> Array<Int> {
    return map(nums.asSlice(), fn [factor] (x) = (x * factor) * (x * factor))
}
```
