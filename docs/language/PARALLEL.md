# Structured Non-Ambient Parallelism (`std.parallel`)

`std.parallel` provides structured, strictly non-ambient data and task parallelism built on a fixed core-sized worker pool in both `LilaVM` and the C11 runtime (`Runtime/C/lila_runtime.{h,c}`). It is not auto-exported by `std.prelude`; access it via `open std.parallel` or qualified paths.

*(Note: `std.parallel.pipe` provides channel-backed streaming pipelines — see [PARALLEL_PIPE.md](PARALLEL_PIPE.md). `std.parallel.batch` remains a planned future sibling for chained pure parallel pipelines.)*

---

## 1. Execution Model & Non-Ambient Safety Guarantees

| Property | `std.parallel` (Core, Layer 1 & Layer 2) |
| :--- | :--- |
| Effect class | `@sideEffects(Contained)` everywhere (forbids `Outside`, `Concurrency`, `Blocking`, `Globals`) |
| Usable in `@sideEffects(Pure)` | Yes, when any `mut` or `take` targets are purely function-local (read-only slice APIs work on parameter arrays/slices) |
| Usable in `synchronized object` | Yes, under `@forbidSideEffects(Globals, Blocking, Threads, Sync)` (holds the monitor until return) |
| Usable in `comptime` | Yes, executes synchronously left-to-right inline with identical results and traps |
| Worker pool & fallback | Fixed core-sized pool with bounded-queue inline fallback and claim-own-task waiting |
| Nesting | Deadlock-free: final branch/chunk runs inline; saturated queues fall back inline |
| Determinism | Identical results, reduction order, and lowest-index traps across 1 core, $N$ cores, inline fallback, and `comptime` |

---

## 2. Core: `Pending<R>`, `offload`, and `collect`

```lila
public object Pending<R> {
    @sideEffects(Contained)
    deinit // Cancels Queued tasks, waits for Running tasks, drops produced value, discards trap
}

@sideEffects(Contained)
public fn offload<R>(
    take comptime task: single const ptr @sideEffects(Contained) Invocation<R>
) -> single const ptr Pending<R>

@sideEffects(Contained)
public fn collect<R>(
    take pending: single const ptr Pending<R>
) -> R
```

- `offload` validates `task` at compile time via recursive `reflect.*` checks, submits it to the worker pool (executing inline if the bounded queue is full), and returns `single const ptr Pending<R>`.
- `collect` waits for completion (atomically claiming the task inline if it is still `Queued`), re-raises any captured trap on the calling thread, or returns `R`.
- Dropping an uncollected `Pending<R>` cancels it if `Queued`, waits for completion if `Running`, runs `deinit` on any produced value, and discards any captured trap.
- `Invocation<R>` satisfies pure-`deinit` requirements when its effect set is a subset of `@sideEffects(Contained)` and all captured argument types satisfy pure-`deinit`.

---

## 3. Layer 1: Multi-Task Fork-Join (`join2`–`join4` & `collectAll`)

```lila
@sideEffects(Contained)
public fn join2<R1, R2>(
    take comptime a: single const ptr @sideEffects(Contained) Invocation<R1>,
    take comptime b: single const ptr @sideEffects(Contained) Invocation<R2>
) -> (R1, R2)

@sideEffects(Contained)
public fn join3<R1, R2, R3>(
    take comptime a: single const ptr @sideEffects(Contained) Invocation<R1>,
    take comptime b: single const ptr @sideEffects(Contained) Invocation<R2>,
    take comptime c: single const ptr @sideEffects(Contained) Invocation<R3>
) -> (R1, R2, R3)

@sideEffects(Contained)
public fn join4<R1, R2, R3, R4>(
    take comptime a: single const ptr @sideEffects(Contained) Invocation<R1>,
    take comptime b: single const ptr @sideEffects(Contained) Invocation<R2>,
    take comptime c: single const ptr @sideEffects(Contained) Invocation<R3>,
    take comptime d: single const ptr @sideEffects(Contained) Invocation<R4>
) -> (R1, R2, R3, R4)

@sideEffects(Contained)
public fn collectAll<R>(
    take pending: single mut ptr Array<single const ptr Pending<R>>
) -> Array<R>
```

- **`join2`–`join4`:** Submit the first `k - 1` invocations to the worker pool and run the final invocation inline under trap capture. Results and traps resolve strictly left-to-right; if branch `i` traps, already-collected results `0 ..< i` and remaining handles `i + 1 ..< k` are dropped/cancelled cleanly before re-raising branch `i`'s trap.
- **`collectAll`:** Drains `pending` in FIFO order using an $O(1)$-per-element non-copyable move-drain. Works with both `take handles` and fresh array literals `[offload(...), offload(...)]`, returns `[]` on empty input, and on trap cancels/drops remaining handles, drops already-collected outputs in reverse order, and re-raises the lowest-index failing task's trap.
- Because `join2`–`join4` and `collectAll` take ownership parameters, they are rejected inside Pure-Read Conditions.

---

## 4. Scoped Fork-Join (`scopedJoin2`–`scopedJoin4` & `scopedRun2`–`scopedRun4`)

`join2`–`join4` reject local captures because a `Pending<R>` handle can outlive the caller's frame. Scoped fork-join permits `!Escapable` captures by guaranteeing that every worker joins before the call returns:

```lila
@sideEffects(Contained)
public fn scopedJoin2<R1, R2>(
    take comptime a: single const ptr @sideEffects(Contained) Invocation<R1>,
    take comptime b: single const ptr @sideEffects(Contained) Invocation<R2>
) -> (R1, R2)

@sideEffects(Contained)
public fn scopedRun2(
    take comptime a: single const ptr @sideEffects(Contained) Invocation<Void>,
    take comptime b: single const ptr @sideEffects(Contained) Invocation<Void>
) -> Void

// scopedJoin3/4 and scopedRun3/4 follow the same pattern for 3–4 branches.
```

- **Two families:** `scopedJoin*` returns a heterogeneous tuple and therefore requires every `Ri` to be non-`Void` and `Escapable`. `scopedRun*` handles in-place `Void` work such as disjoint `MutSlice` partitions. LILA tuples cannot contain `Void`, and the language has no function overloading.
- **Scoped captures:** `view T`, `mut T`, local slices, and local composites containing these are accepted recursively. Captured local borrows keep their lexical locks until the call joins. Overlapping sibling borrows are rejected, while shared reads and field-disjoint borrows (including pre-bound invocations over `splitAtMut` halves) are permitted.
- **Still rejected:** `sync` pointers, nested `Invocation`/LiThreadHandle/`Pending`/channel handles, capturing closures, ambient invocation effects, and types whose transitive `deinit` has ambient effects. A distinct isolated object may be captured through `view`/`mut` as one sealed lock root; standalone/exposed `link` captures are rejected.
- **Execution:** Branches `0 ..< k - 1` go to the bounded pool and branch `k - 1` runs inline under trap capture, matching `join2`–`join4`. Every running worker is joined before return or trap propagation. Traps resolve left-to-right; successful results are dropped in reverse order on failure.
- **Trap effects:** All branches before the first trapped branch complete. Branches after it may complete or be cancelled depending on scheduling, so their effects are unspecified; safety, cleanup, and first-trap priority are deterministic.
- **Allocation boundary:** No public scoped handle or result allocation is introduced. Worker-pool bookkeeping still allocates task records internally.
- **Contexts:** Usable in `@sideEffects(Pure)` when `mut`/`take` targets are purely local, in `synchronized object` methods, and in `comptime` (synchronous left-to-right fallback). Because the parameters are `take comptime`, calls are rejected in Pure-Read Conditions.

```lila
@sideEffects(Contained)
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
@sideEffects(Contained)
public fn mapChunks<In, Out>(
    data: local Slice<In>,
    f: @sideEffects(Contained) (local Slice<In>) -> Out,
    parts: Int
) -> Array<Out>

@sideEffects(Contained)
public fn mapChunksWith<In, Out, Ctx: Frozen>(
    data: local Slice<In>,
    f: @sideEffects(Contained) (local Slice<In>, Ctx) -> Out,
    ctx: Ctx,
    parts: Int
) -> Array<Out>

@sideEffects(Contained)
public fn forEachChunkMut<T>(
    data: mut MutSlice<T>,
    f: @sideEffects(Contained) (mut MutSlice<T>) -> Void,
    parts: Int
)

@sideEffects(Contained)
public fn forEachChunkMutWith<T, Ctx: Frozen>(
    data: mut MutSlice<T>,
    f: @sideEffects(Contained) (mut MutSlice<T>, Ctx) -> Void,
    ctx: Ctx,
    parts: Int
)

@sideEffects(Contained)
public fn foldChunks<T, Acc>(
    data: local Slice<T>,
    initial: Acc,
    mapChunk: @sideEffects(Contained) (local Slice<T>) -> Acc,
    combine: @sideEffects(Contained) (Acc, Acc) -> Acc,
    parts: Int
) -> Acc

@sideEffects(Contained)
public fn foldChunksWith<T, Acc, Ctx: Frozen>(
    data: local Slice<T>,
    initial: Acc,
    mapChunk: @sideEffects(Contained) (local Slice<T>, Ctx) -> Acc,
    combine: @sideEffects(Contained) (Acc, Acc) -> Acc,
    ctx: Ctx,
    parts: Int
) -> Acc

// Element-wise APIs (`parts: Int := 0` auto-sizes to pool width; output invariant to `parts`)
@sideEffects(Contained)
public fn map<In, Out>(
    data: local Slice<In>,
    f: @sideEffects(Contained) (view In) -> Out,
    parts: Int := 0
) -> Array<Out>

@sideEffects(Contained)
public fn mapWith<In, Out, Ctx: Frozen>(
    data: local Slice<In>,
    f: @sideEffects(Contained) (view In, Ctx) -> Out,
    ctx: Ctx,
    parts: Int := 0
) -> Array<Out>

@sideEffects(Contained)
public fn forEachMut<T>(
    data: mut MutSlice<T>,
    f: @sideEffects(Contained) (mut T) -> Void,
    parts: Int := 0
)

@sideEffects(Contained)
public fn forEachMutWith<T, Ctx: Frozen>(
    data: mut MutSlice<T>,
    f: @sideEffects(Contained) (mut T, Ctx) -> Void,
    ctx: Ctx,
    parts: Int := 0
)
```

### Key Rules & Compile-Time Validation

- **Parameter name `initial` on `foldChunks*`:** Because `init` is a reserved keyword in LILA, `foldChunks` and `foldChunksWith` name the initial accumulator parameter `initial: Acc` (matching `std.collections.fold`).
- **`foldChunks*` accumulator rule:** `Acc` must be `Copyable` or `single (const | mut) ptr U` (handled via `comptime if reflect.pointerAccess(Acc) == ReflectPointerAccess.Single` with `take`). Bare non-pointer `!Copyable` accumulators are rejected at compile time. For `single mut ptr` accumulators, callers bind `let initAcc: single mut ptr Acc := ...` and pass `initial: take initAcc`.
- **Shared read-only context (`*With`):** `Ctx: Frozen` accepts small `Frozen` values (scalars, structs) with zero heap allocation and `multiple const ptr U` with zero copying.
- **Mutable slice binding:** `forEachChunkMut*` and `forEachMut*` take `data: mut MutSlice<T>`, so callers bind `var ms := nums.asMutSlice()` inside a lexical scope and pass `mut ms`.
- **Non-capturing callbacks:** Layer 2 callbacks must be non-capturing functions (or non-capturing closures). Both inline capturing closures (`fn [k] ...`) and bound capturing closures are rejected at compile time; pass shared read-only state via `*With` and `Ctx: Frozen`.
- **Primitive borrow auto-deref:** Local borrows (`view`/`mut`) of numeric primitives, `Bool`, and `String` auto-dereference in built-in operators and explicit numeric conversions (`Int(x)`, `Float64(x)`), enabling concise kernels like `for mut x in chunk { x := x * factor }` and `fn sq(x: view Int) -> Int = x * x`. Direct escape into a non-pointer target remains forbidden.
- **Recursive non-ambient sendability validation:** All `std.parallel` APIs validate element/argument/return types via `reflect.*`:
  - Rejects `Void` returns/outputs/accumulators.
  - Rejects `Pending<R>`, `Invocation<R>`, `LiThreadHandle<R>`, `!Escapable` (`view`/`mut`/local composites), `sync (const | mut) ptr`, unsealed `link U` (`ReflectPointerAccess.Isolated`), mutable `multiple` pointers, capturing closure pointers, and any type whose transitive `effectiveDeinitEffects` includes ambient effects (`Outside`, `Concurrency`, `Blocking`, `Globals`).
  - Bare `isolated object` elements (e.g., `Array<IsolatedObj>`) are allowed in **Layer 2 slice inputs (`In`/`T`)** only because each element owns an independent `RegionHeap`; outputs (`Out`, `Acc`) and Layer 1 arguments/returns reject bare `isolated object` (wrap in `single ptr`).
- **Unconditional join-on-trap invariant:** Scoped Layer 2 execution guarantees every `Running` worker finishes before the call returns or propagates a trap (preventing use-after-free on the caller's backing buffer), drops produced partial outputs in reverse order, and re-raises the lowest-index failing chunk's trap.
- **Runtime `parts` validation:** `parts <= 0` traps with `"parts must be >= 1"` on `mapChunks*`/`forEachChunkMut*`/`foldChunks*`; `parts < 0` traps with `"parts must be >= 0"` on `map*`/`forEachMut*`.
- **Pure-Read Conditions:** `forEachChunkMut*` and `forEachMut*` accept `mut` parameters and are rejected in Pure-Read Conditions; `mapChunks*`, `foldChunks*`, and `map*` over read-only slices are permitted (unless passing `take` for a `single ptr` `Acc` in `foldChunks*`).

---

## 6. Usage Examples

```lila
open std.parallel

@sideEffects(Contained)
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

@sideEffects(Pure)
fn sumChunk(chunk: local Slice<Float64>) -> Float64 {
    var total := 0.0
    for view x in chunk {
        total := total + x
    }
    return total
}

@sideEffects(Pure)
fn add(a: Float64, b: Float64) -> Float64 = a + b

@sideEffects(Pure)
fn parallelSum(nums: Array<Float64>) -> Float64 {
    return foldChunks(nums.asSlice(), initial: 0.0, mapChunk: sumChunk, combine: add, parts: 4)
}

@sideEffects(Contained)
fn scaleChunk(chunk: mut MutSlice<Float64>, factor: Float64) {
    for mut x in chunk {
        x := x * factor
    }
}

@sideEffects(Contained)
fn scaleAll(nums: mut Array<Float64>, factor: Float64) {
    var ms := nums.asMutSlice()
    forEachChunkMutWith(mut ms, scaleChunk, ctx: factor, parts: 4)
}

@sideEffects(Pure)
fn squareView(x: view Int) -> Int = x * x

@sideEffects(Pure)
fn squareAll(nums: Array<Int>) -> Array<Int> {
    return map(nums.asSlice(), squareView)
}
```
