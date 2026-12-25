# Specification: Parallel Fork-Join & Scoped Slice Partitioning (`std.parallel` Layers 1 & 2)

**Status:** Implementation-ready specification (reconciled against `docs/LANGUAGE_REFERENCE.md` §1–§14, `Prompts/LABELED_ARGUMENTS_AND_DEFAULT_PARAMETERS.md`, `docs/language/PARALLEL_PIPE.md`, and planned `std.parallel` core `offload`/`collect`)
**Module:** `std.parallel` (extends the planned `offload` / `collect` / `Pending<R>` core; sibling of `std.parallel.pipe`)
**Effect Class:** Strictly non-ambient (`@sideEffects(Contained)` everywhere — usable inside `@sideEffects(Pure)`, `@sideEffects(Contained)`, `synchronized object`, and `comptime` without channels, `Threads`, or `Blocking` effects).
**Target Backends:** Both `LilaVM` and the C11 backend (`LilaCBackend` + `Runtime/C/lila_runtime.{h,c}`).

## Prerequisites

- **`std.parallel` core (must land first):** `offload`, `collect`, `Pending<R>` (with `@sideEffects(Contained) deinit`), fixed core-sized worker pool with bounded-queue inline fallback, claim-own-task waiting, deterministic trap capture, and synchronous `comptime` fallback in both `LilaVM` and `Runtime/C/lila_runtime.{h,c}` (not yet implemented in the repository).
- **Labeled function arguments & default parameter values:** Positional-then-labeled mixing, strict declaration order, defaulted parameters labeled or omitted (implemented).
- **Tuples `(R1, R2, ...)`** and fresh non-copyable rvalue ownership transfer (implemented).
- **Scoped slices (`local Slice<T>`, `local MutSlice<T>`)** and `@lifetime(...)` provenance (implemented).
- **Multiple `take comptime` parameters on a single generic callable (for `join2`–`join4`):** Already supported by the compiler (`CallChecking.swift`, `LilaVMComptimeEvaluator.swift`, `LilaIRLowerer.swift`); see Compiler Prerequisites below for the two remaining compiler updates needed.

### Compiler Prerequisites (Required for Layers 1 & 2)

1. **`Invocation<R>` pure-`deinit` relaxation (`EffectsAndAssignability.swift`):** Relax `satisfiesPureDeinitInner` (which currently returns `false` unconditionally for `.invocation`) so `@sideEffects(Pure)` / `@sideEffects(Contained)` `Invocation<R>` values whose captured arguments satisfy pure `deinit` are permitted as locals/temporaries inside `@sideEffects(Pure)` callers. Together with `Pending<R>` declaring `@sideEffects(Contained) deinit`, this enables `offload(invocation ...)`, `join2`–`join4`, and `collectAll` inside `@sideEffects(Pure)`.
   - *Note:* Per existing LILA rules (`docs/LANGUAGE_REFERENCE.md` §6, §11), `struct` `deinit` remains conservatively rejected inside `@sideEffects(Pure)` callers regardless of deduced effects; only `object` with `@sideEffects(Contained) deinit` is allowed inside `@sideEffects(Pure)` (non-ambient `struct` `deinit` remains permitted in `@sideEffects(Contained)` callers).
2. **Generalize hidden-local-access check for `take comptime` invocations (`CallChecking.swift`):** Generalize the fallback local-access check currently hardcoded to `std.threads.launch` so `std.parallel.{offload,join2,join3,join4}` also reject invocations carrying hidden local access.
3. **Shared ZST-safe $O(1)$ FIFO move-drain helper:** Generalize/share the internal ZST-safe $O(1)$ array element move-drain helper already implemented for `std.parallel.pipe` (`__pipeArrayTakeAt`) so `std.parallel` (`collectAll` and Layer 2 output assembly) reuses it cleanly across both `LilaVM` and `LilaCBackend`.
4. **Explicit `Pending<R>` reflection check:** Because `Pending<R>` declares `@sideEffects(Contained) deinit`, transitive ambient-`deinit` checks alone will not reject `Pending<R>` from crossing into another `std.parallel` task or slice; expose an internal reflection predicate (e.g., `reflect.isPending(t)` or canonical type check) alongside `reflect.isInvocation(t)` / `reflect.isThreadHandle(t)`.

## Clarifications Resolved

1. **Non-copyable `Acc` in `foldChunks*` and bare `isolated object` boundary:**
   - `foldChunks` / `foldChunksWith` allow `Copyable` `Acc` and `single (const | mut) ptr U` `Acc` (handling `single` via `comptime if reflect.pointerAccess(Acc) == ReflectPointerAccess.Single` + `take` in `combine` and return). Bare non-pointer `!Copyable` `Acc` (e.g., `deinit` structs/objects, bare `isolated object`, tuples holding `single ptr`) is rejected at compile time with a diagnostic directing callers to wrap the accumulator in `single mut ptr` (because LILA forbids value moves on ordinary non-copyable locals).
   - Bare `isolated object` elements (`Array<IsolatedObj>`, `FixedArray<IsolatedObj, N>`) are permitted as **Layer 2 slice inputs** (`In` / `T`), because each element owns an independent `RegionHeap` with zero cross-element aliasing. For **outputs** (`Out` in `map*`/`mapChunks*`, `Acc` in `foldChunks*`) and all Layer 1 arguments/returns (`join2`–`join4`, `collectAll`), bare `isolated object` is rejected and must be wrapped in `single (const | mut) ptr IsolatedObj` (matching `std.threads`, `std.channels`, and `std.parallel.pipe`).
2. **`data` parameter mode on `forEachChunkMut*` and `forEachMut*`:** Keep `data: mut MutSlice<T>` for explicit `mut` visibility at call sites and symmetry with the chunk callback `(mut MutSlice<T>) -> Void`. Callers bind `var ms := nums.asMutSlice()` or `var ms := nums.mutSlice(start, end)` before passing `mut ms` (temporaries cannot bind to `mut`).
3. **Backend & prerequisite scope:** Target **both** `LilaVM` and the C11 backend (`LilaCBackend` + `Runtime/C/lila_runtime.{h,c}`), and track the `Invocation<R>` pure-`deinit` relaxation and generalized hidden-local-access check in this specification's compiler prerequisites alongside `std.parallel` core.
4. **Archive location:** Saved in `Prompts/PARALLEL_FORK_JOIN_AND_SLICE_PARTITIONING.md`.

## Out of Scope (Tracked Separately)

- Layer 3 chained pure parallel pipelines (`std.parallel.batch` — separate follow-up specification)
- General concurrent/I/O streaming pipelines (`std.parallel.pipe` over `LiThreads` + `std.channels.mpmc` — already implemented)
- Capturing closures across worker boundaries (v1 callbacks remain non-capturing plain functions; share read-only data via `Ctx: Frozen` in `*With` variants)

---

## 1. Architecture & Non-Ambient Safety Guarantees

Layers 1 and 2 build directly on the `std.parallel` worker pool without introducing channels, user-visible thread handles, or effect-system escape hatches:

- **Zero ambient effects (`@sideEffects(Contained)`):** Every function in Layers 1 and 2 declares `@sideEffects(Contained)` (forbidding `Outside`, `Concurrency`, `Blocking`, and `Globals`).
  - Inside `@sideEffects(Contained)` callers: usable directly on both parameter and local data.
  - Inside `@sideEffects(Pure)` callers: permitted under `docs/LANGUAGE_REFERENCE.md` §11 whenever any mutated (`mut`) or moved (`take`) targets are purely function-local (read-only `Slice` operations like `map`, `mapChunks`, and `foldChunks` work directly on read-only parameter arrays/slices).
  - Inside `synchronized object`: permitted under `@forbidSideEffects(Globals, Blocking, Threads, Sync)` (deadlock-free, holding the monitor until the call returns, matching `offload`/`collect`; `Pending<R>` is `!NoDeinit` and therefore automatically disallowed in `synchronized object` fields).
  - Inside `comptime`: executes synchronously left-to-right inline, producing identical results and traps.
- **Deadlock-free nesting & predictable fallback:** Both layers reuse `std.parallel`'s bounded-queue inline fallback (when the pool/queue is saturated) and claim-own-task waiting (when a submitted task is still `Queued`), plus executing the final branch/chunk inline on the calling thread. Nested parallel calls cannot starve the worker pool or cause stack-leaping on unrelated tasks.
- **Strict scoped borrow safety (Layer 2):** Layer 2's scoped chunk runner guarantees that every `Running` worker task finishes before the function returns or propagates a trap, so the backing `Array` / `FixedArray`'s lexical borrow lock is never released while any worker touches a sub-slice.
- **Deterministic order & left-to-right traps:** All results, reductions, and runtime traps behave identically across 1 core, $N$ cores, inline fallback, and `comptime`.

---

## 2. Layer 1: Multi-Task Fork-Join (`join2`–`join4` & `collectAll`)

### 2.1 Public API

```lila
// Heterogeneous 2-, 3-, and 4-way fork-join returning a tuple.
// Submits the first (k - 1) invocations to the worker pool and runs the final invocation inline.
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

// Homogeneous dynamic batch collection in strict FIFO order.
// Works with both `let handles: single mut ptr Array<single const ptr Pending<R>> := []` + `collectAll(take handles)`
// and fresh array literals `collectAll([offload(...), offload(...)])` (empty literals require explicit `<R>`, e.g. `collectAll<Int>([])`).
@sideEffects(Contained)
public fn collectAll<R>(
    take pending: single mut ptr Array<single const ptr Pending<R>>
) -> Array<R>
```

*Return type note:* Returning bare `Array<R>` works in stdlib even for non-copyable `R` (matching `std.channels.mpsc.split`). Callers that need to move or return a non-copyable result array can wrap the fresh rvalue directly (`let out: single mut ptr Array<...> := collectAll(take handles)`).

### 2.2 Compile-Time Checks (`take comptime` + `reflect.*`)

Because `reflect.deinitSideEffects(T)` is shallow (`docs/LANGUAGE_REFERENCE.md` §14) and `std.internal.checkTypeTransferable` only rejects `Globals` in `deinit`, `std.parallel` uses a dedicated recursive `comptime` non-ambient sendability validator (walking fields, variants, `Array`/`FixedArray` via `reflect.isArray` + `reflect.elementType`, tuples, newtypes, and `single` pointees):

- **`join2`–`join4`:** Each invocation parameter runs the exact same compile-time validation as `std.parallel.offload`:
  - Rejects `Void` for every `Ri` (enforced both by tuple/generic type validity and explicit `not reflect.isVoid(Ri)`).
  - Rejects `!Escapable` (`view`, `mut`, local composites), `Invocation`, `LiThreadHandle`, `Pending`, bare `isolated object` (require `single (const | mut) ptr`), standalone `link T` (`ReflectPointerAccess.Isolated`), `sync (const | mut) ptr` (`ReflectPointerAccess.Sync`), capturing closures, function types permitting any ambient effect, and any argument or return type whose recursive `reflect.deinitSideEffects` traversal contains any ambient effect (`Outside`, `Concurrency`, `Blocking`, `Globals` — i.e., anything other than `Pure` or `Contained`).
- **`collectAll<R>`:** `Void` is rejected statically by LILA's generic type-argument validation (and guarded by `not reflect.isVoid(R)`). Recursively verifies `R` has no ambient `deinit` effects (and each `Pending<R>` element was already validated at `offload(...)` time).

### 2.3 Execution, Trap Determinism & Cleanup

- **`join2`–`join4`:**
  1. Submits invocations `0 ..< k - 1` via `offload(...)`.
  2. Executes the final invocation (`k - 1`) inline on the calling thread under the same trap-capture hook (critical: prevents an inline trap on `b` from bypassing an earlier trap on `a`).
  3. Collects results strictly left-to-right (`0, 1, ..., k - 1`):
     - If invocation `i` trapped, deterministically drops every already-collected value `0 ..< i` (in reverse order), drops all remaining `Pending` handles `i + 1 ..< k - 1` (canceling `Queued` tasks and discarding traps per `Pending.deinit`), drops the inline result/trap of `k - 1` if `i < k - 1`, and re-raises `i`'s trap.
     - When all succeed, returns `(r0, r1, ...)`.
- **`collectAll`:**
  - Drains `pending` in FIFO order (`0, 1, ..., n - 1`) using the shared ZST-safe $O(1)$-per-element non-copyable FIFO move-drain helper, calling `collect(take p)` on each element and appending to the output `Array<R>`.
  - On empty input, returns `[]`.
  - If `pending[i]` traps, `collectAll` drops all already-collected elements `0 ..< i` (in reverse order) and drops remaining `Pending<R>` handles `i + 1 ..< n` (canceling `Queued` tasks and discarding their traps), then re-raises `pending[i]`'s trap.
- **Pure-Read Conditions:** Both `join2`–`join4` and `collectAll` accept `take` parameters and are therefore rejected automatically in Pure-Read Conditions (`docs/LANGUAGE_REFERENCE.md` §3).

---

## 3. Layer 2: Scoped Slice Partitioning

Layer 2 divides a single contiguous slice (`local Slice<T>` or `mut MutSlice<T>`) into disjoint, non-overlapping sub-slices and executes them in parallel on the `std.parallel` worker pool with zero input copying and zero intermediate chunk allocation.

### 3.1 Deterministic Balanced Partitioning Formula

Given slice length `n := data.count()` and effective partition count `p`:

- If `n == 0`, execute 0 chunks (return `[]` for `mapChunks`/`map`, return `init` for `foldChunks`, no-op for `forEachChunkMut`/`forEachMut`).
- Otherwise, compute `k := min(p, n)` (guaranteed `1 <= k <= n`), `base := n div k`, and `rem := n mod k`.
- For each chunk index `i` in `0 ..< k`:
  - `chunkLen := base + (if i < rem { 1 } else { 0 })` (always `>= 1` — every chunk passed to a callback is guaranteed non-empty).
  - `chunkStart := i * base + min(i, rem)`.
  - `chunkEnd := chunkStart + chunkLen`.
- Chunks cover `0 ..< n` contiguously with zero overlap.
- **Why `parts` is required on `*Chunks*` APIs and defaults to `0` (auto) on element-wise APIs:**
  - In `mapChunks`, `forEachChunkMut`, and `foldChunks` (and their `*With` variants), the callback receives a slice and can observe chunk sizes or reduction boundaries (including non-associative `Float64` folding). Requiring explicit `parts: Int` (`>= 1`) guarantees 100% host-core-count-independent determinism across all machines and `comptime`.
  - In `map` and `forEachMut` (and their `*With` variants), the callback sees only one element at a time (`view In` or `mut T`), so both the output and the lowest-index failing element are mathematically invariant to `parts`. Defaulting `parts: Int := 0` auto-sizes `p := poolWorkerCount` (`>= 1`; `1` in `comptime`) while allowing explicit override via `parts: N`.

### 3.2 Public API

All `*With` variants take `ctx: Ctx` constrained by `Ctx: Frozen` — accepting both small `Frozen` values (`Float64`, `Int`, struct configs) with zero heap allocation and `multiple const ptr BigTable` with zero copying (since `multiple const ptr U: Frozen` per `docs/LANGUAGE_REFERENCE.md` §10).

```lila
// --- Chunk-level APIs (explicit `parts: Int >= 1` required for strict determinism) ---

// 1. Read-only chunk map (1 output element per non-empty chunk, in chunk order)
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

// 2. In-place disjoint mutable chunk transform (zero heap allocation)
//    `data` and callback parameter use `mut MutSlice<T>` for explicit `mut` visibility
//    at call sites and symmetry with function types (mutating methods such as `for mut`
//    and `chunk[i] := ...` require mutable borrow access). Callers bind
//    `var ms := nums.asMutSlice()` (or `var ms := nums.mutSlice(s, e)`) before passing `mut ms`.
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

// 3. Deterministic chunk fold: runs `mapChunk` on each non-empty chunk in parallel,
//    then folds `init` with each `chunkAcc` via `combine` strictly left-to-right.
//    `Acc` must be `Copyable` or `single (const | mut) ptr U` (for `single` pointers,
//    `foldChunks*` dispatches via `comptime if` using `take`).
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

// --- Element-wise APIs (`parts: Int := 0` auto-sizes to pool width; output invariant to `parts`) ---

// 4. Parallel element map (preserves exact input order; zero copy of input elements)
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

// 5. Parallel in-place element mutation (zero heap allocation)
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

### 3.3 Compile-Time Safety Validation (`comptime` + `reflect.*`)

Every Layer 2 function validates its element and result types (`In`, `T`, `Out`, `Acc`) at compile time using a recursive `comptime` traversal (tracking a `visited` set for recursive types and a `sealedIsolated: Bool` flag):

- **Bans `Void`:** `Out` (in `mapChunks*` / `map*`) and `Acc` (in `foldChunks*`) cannot be `Void` (already rejected statically by LILA's generic type-argument validation before `comptime` runs, and guarded defensively by `not reflect.isVoid(...)`).
- **Rejects thread-unsafe / non-sendable interior types recursively** across fields, variants, `Array`/`FixedArray`, tuples, newtypes, and `single` pointees:
  - Unsealed `ReflectPointerAccess.Isolated` (`link U` when `sealedIsolated == false` — prevents data races across aliased `isolated object` `RegionHeap` nodes if `Array<link Node>` or `Array<Optional<link Node>>` is sliced).
  - `ReflectPointerAccess.Sync` (`sync (const | mut) ptr U` — already excluded from slices, checked defensively on `Out`/`Acc` too).
  - `!Escapable` (`reflect.isLocal`).
  - `Invocation<R>`, `LiThreadHandle<R>`, `Pending<R>`.
  - Capturing closures and function types permitting any ambient effect.
- **Non-ambient `deinit` requirement:** Every reachable type inside `In`, `T`, `Out`, and `Acc` must have non-ambient `reflect.deinitSideEffects` (`Pure` or `Contained` only — ensures overwriting `chunk[i] := newVal` in `forEachChunkMut`/`forEachMut` or dropping partial outputs on a trap never executes `IO`, `Channels`, `Blocking`, or `Globals` on a worker pool thread).
- **Asymmetry between slice inputs (`In`, `T`) and outputs/accumulators (`Out`, `Acc`):**
  - **Slice inputs (`In`, `T`):** Permit `single (const | mut) ptr U` (with non-ambient `deinit`), `deinit` structs/objects (with non-ambient `deinit`), and **bare `isolated object` elements** (`Array<IsolatedObj>`, `FixedArray<IsolatedObj, N>` — each element owns an independent `RegionHeap` with zero cross-element aliasing). When traversing `In`/`T`, encountering `reflect.isIsolated(t)` sets `sealedIsolated := true` before recursing into its fields so internal `link U` fields are permitted while ambient `deinit`, `sync`, and closures are still checked.
  - **Outputs (`Out` in `mapChunks*`/`map*`):** Reject bare `isolated object` (require `single (const | mut) ptr IsolatedObj`, matching Layer 1, `std.threads`, `std.channels`, and `std.parallel.pipe`). `single (const | mut) ptr U` and non-ambient `deinit` structs/objects remain valid `Out` types.
  - **Accumulators (`Acc` in `foldChunks*`):** Must satisfy `reflect.isCopyable(Acc)` or `reflect.pointerAccess(Acc) == ReflectPointerAccess.Single` (plus the non-ambient sendability check above, rejecting bare `isolated object`). Bare non-pointer `!Copyable` `Acc` (e.g., `deinit` structs/objects, bare `isolated object`, tuples holding `single ptr`) is rejected with a `compileError` instructing callers to wrap the accumulator in `single mut ptr`. When `Acc` is `single (const | mut) ptr U`, `foldChunks*` uses `comptime if reflect.pointerAccess(Acc) == ReflectPointerAccess.Single` to move via `take` into `combine` and on return.

### 3.4 Scoped Runtime Execution & Unconditional Join-On-Trap Invariant

- **Validation traps:**
  - `mapChunks*`, `forEachChunkMut*`, `foldChunks*`: `parts <= 0` → runtime trap (`"parts must be >= 1"`).
  - `map*`, `forEachMut*`: `parts < 0` → runtime trap (`"parts must be >= 0"`).
- **Dispatch (`k >= 1` chunks):**
  - Chunks `0 ..< k - 1` are submitted to the internal scoped runtime entry point (`lila_parallel_scoped_run` in `Runtime/C/lila_runtime.{h,c}` and the matching `LilaVM` worker pool entry point), using the same bounded-queue inline fallback as `offload`.
  - Chunk `k - 1` executes inline on the calling thread under trap capture.
  - When `k == 1` or inside `comptime`, chunk `0` runs directly inline with zero pool synchronization.
- **Unconditional join before return or trap propagation:**
  - After chunk `k - 1` finishes, the calling thread iterates `i` from `0` to `k - 2`:
    - If chunk `i` is `Queued`: atomically claims it (`Queued -> Running`) and executes it inline under trap capture (or cancels it without running if an earlier chunk `j < i` already trapped!).
    - If chunk `i` is `Running`: waits until the worker transitions it to `Completed`.
  - **Memory-safety invariant:** Every `Running` worker must reach `Completed` before the scoped call returns or re-raises a trap, guaranteeing no worker can ever read or write the caller's backing buffer after the borrow lock releases.
- **Trap priority & cleanup:**
  - After all chunks have completed (or been canceled from `Queued`), scan `0 ..< k` left-to-right for the first trapped chunk `firstErr`.
  - If `firstErr` exists: drop all produced `Out`/`Acc` values from succeeding chunks (and `init` in `foldChunks`) deterministically in reverse order, then re-raise `firstErr`'s trap (preserving its exact `SourceSpan` and message).
  - *Note on in-place mutation traps (`forEachChunkMut*` / `forEachMut*`):* If chunk `i` traps while a higher-index chunk `j > i` was already `Running`, chunk `j` may have partially mutated its disjoint elements before completing. Inside `@sideEffects(Pure)`, only function-local arrays can be passed to `forEach*Mut*`, so the local array is dropped on trap unwind and observational purity remains intact.
- **Element-wise `map*` assembly:**
  - In `map` / `mapWith`, each chunk writes directly into its pre-allocated disjoint output segment (or produces a chunk `Array<Out>` moved/concatenated left-to-right on completion via the ZST-safe move-drain helper), yielding a single flat `Array<Out>` with `out.count() == data.count()` and `out[i] == f(data.at(i))`.
- **Pure-Read Conditions:**
  - `forEachChunkMut*` and `forEachMut*` accept `mut` parameters → automatically rejected in Pure-Read Conditions (`docs/LANGUAGE_REFERENCE.md` §3).
  - `mapChunks*`, `map*`, and read-only `foldChunks*` take read-only `local Slice<T>` (and `Frozen` `ctx`) → permitted in Pure-Read Conditions (a `take` in `foldChunks(..., initial: take p, ...)` is still rejected by `forbidTake`).

---

## 4. Usage Examples

```lila
open std.parallel

// 1. Layer 1: Heterogeneous fork-join returning a tuple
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

// 2. Layer 1: Dynamic fan-out with `collectAll` inside `@sideEffects(Pure)`
@sideEffects(Pure)
fn computeAll(seeds: Array<Int>) -> Array<Int> {
    let handles: single mut ptr Array<single const ptr Pending<Int>> := []
    for seed in seeds {
        handles.add(offload(invocation heavyHash(seed)))
    }
    return collectAll(take handles)
}

// 3. Layer 2: Divide mutable array into 4 parts with `Frozen` scalar context (zero allocation)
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

// 4. Layer 2: Sum an array in 4 parts inside `@sideEffects(Pure)` (zero copy, deterministic)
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

// 5. Layer 2: Element-wise auto-partitioned map inside `@sideEffects(Pure)`
@sideEffects(Pure)
fn squareView(x: view Int) -> Int = x * x

@sideEffects(Pure)
fn squareAll(nums: Array<Int>) -> Array<Int> {
    return map(nums.asSlice(), squareView)      // `parts` omitted -> auto-sized to pool width
}
```

---

## 5. Verification & Test Matrix

All runtime cases below must be verified on **both** `LilaVM` and the C11 backend (`LilaCBackend`), with negative tests asserting the specific expected error case (and `SourceSpan` where applicable).

### Must Accept & Run Correctly

- **Layer 1 (`join2`–`join4`):** Returns exact tuples across heterogeneous return types (`(Int, String)`, `(single mut ptr A, Float64, Bool)`, 4-tuples), transfers `single mut ptr` via `take`, shares `multiple const ptr`, works inside `@sideEffects(Pure)` (on local/read-only inputs), `@sideEffects(Contained)`, `synchronized object`, and `comptime`.
- **Layer 1 (`collectAll`):** Works with `take handles`, fresh non-empty literal `[offload(...), offload(...)]`, and empty `collectAll<Int>([])`, preserves strict FIFO order, and works with non-copyable `R` (`single mut ptr`) and ZSTs with `deinit`.
- **Layer 1 deterministic traps:** When `join2(a, b)` traps in both `a` (on worker) and `b` (running inline), `a`'s trap always wins and `b`'s value/trap cleans up cleanly; in `collectAll`, the lowest-index failing `Pending` wins and drops/cancels all other handles cleanly.
- **Layer 2 balanced partitioning:** Verify exact chunk boundaries for `n == 0` (0 callback invocations), `n < parts` (`k == n` non-empty chunks of size 1), `n == parts`, and uneven splits (`n == 10, parts == 4` → `[3, 3, 2, 2]`).
- **Layer 2 in-place mutation (`forEachChunkMut*`, `forEachMut*`):** Zero-copy in-place updates on `Array<Float64>`, `FixedArray<Int, 16>`, sub-slices (`var sub := nums.mutSlice(2, 10); forEachMut(mut sub, ...)`), and non-copyable `Array<single mut ptr Item>` / `Array<IsolatedObj>`.
- **Layer 2 `foldChunks*` determinism & `single ptr` accumulator:** Non-associative `Float64` fold produces bit-identical output across `parts: 4` on multi-core runtime (both backends) and `comptime`; `foldChunks` with `Acc = single mut ptr Accumulator` moves cleanly via `take` and drops intermediate results properly on trap.
- **Layer 2 `*With` context:** Accepts plain `Frozen` scalars/structs (`Float64`, `ScaleCfg`) AND `multiple const ptr BigTable`.
- **Deadlock-free nesting:** `map` / `mapChunks` / `join2` calling nested `map` / `join2` / `offload` across more tasks than pool workers completes cleanly with zero deadlock.
- **Scoped trap safety & lowest-index trap:** When chunk 1 and chunk 2 both trap in `mapChunks` / `map` / `forEachChunkMut`, all `Running` workers finish before the call unwinds (no use-after-free), partial `Out` values run `deinit`, and chunk 1's trap always wins.
- **Purity & monitors:** `map`, `mapChunks`, `foldChunks` work on read-only parameter arrays inside `@sideEffects(Pure)`; `forEachChunkMut` / `forEachMut` work on function-local `var` arrays inside `@sideEffects(Pure)`; all Layer 1 & 2 functions work inside `synchronized object` and `comptime`.

### Must Reject / Trap

- **Compile-time rejections:**
  - `Void` return type on `join2`–`join4` (via `Invocation<Void>`), `collectAll`, `mapChunks*`, `foldChunks*`, `map*`.
  - Ambient-effect callbacks (`IO.Console`, `Blocking`, `Channels`, `Threads`, `Sync`, `Globals`) passed to any Layer 1 or Layer 2 API.
  - `forEachChunkMut*` / `forEachMut*` mutating a parameter/external array inside `@sideEffects(Pure)`.
  - Passing an inline temporary (`nums.asMutSlice()` or `nums.mutSlice(2, 10)`) directly to `mut MutSlice<T>` without binding `var ms` first.
  - Non-`Frozen` `Ctx` passed to `*With` variants (e.g., `single mut ptr`, `isolated object`, `sync mut ptr`).
  - `Slice<link Node>` / `MutSlice<link Node>` (or `Slice<Optional<link Node>>`) inside an `isolated object` passed to any Layer 2 function (rejected via unsealed `ReflectPointerAccess.Isolated`).
  - Bare `isolated object` in `Out` (`map*`/`mapChunks*`), `Acc` (`foldChunks*`), or Layer 1 arguments/returns (`join2`–`join4`, `collectAll`).
  - Bare non-pointer `!Copyable` `Acc` (e.g., `deinit` struct/object, tuple holding `single ptr`) in `foldChunks*`.
  - Element/output types with transitive ambient `deinit` effects (e.g., `Array<single mut ptr MpmcSender<Int>>`) rejected in Layer 1 and Layer 2.
  - `sync (const | mut) ptr`, `Invocation`, `LiThreadHandle`, `Pending`, `!Escapable` captures, or capturing closures passed into `join2`–`join4` or Layer 2 callbacks.
  - `join2`–`join4`, `collectAll`, `forEachChunkMut*`, and `forEachMut*` inside Pure-Read Conditions (plus `foldChunks` with a `take` argument in Pure-Read Conditions).
  - Passing defaulted `parts` positionally on `map*` / `forEachMut*`, or out-of-order labels.
- **Runtime traps:**
  - `parts: 0` or `parts: -1` on `mapChunks*`, `forEachChunkMut*`, `foldChunks*`.
  - `parts: -1` on `map*`, `forEachMut*`.

---

## 6. Documentation & Verification Checklist

- Update `docs/LANGUAGE_REFERENCE.md` §12 / §13 and `docs/language/STANDARD_LIBRARY.md` (plus a dedicated `docs/language/PARALLEL.md` if created alongside `std.parallel` core) with `std.parallel` Layers 1 & 2 (`join2`–`join4`, `collectAll`, `mapChunks*`, `forEachChunkMut*`, `foldChunks*`, `map*`, `forEachMut*`) and clear LILA examples.
- Implement `lila_parallel_scoped_run` across **both** runtime boundaries (`Runtime/C/lila_runtime.{h,c}` + `LilaCBackend`, and `LilaVM` worker pool), sharing the existing bounded-queue inline fallback, claim-own-task, ZST-safe FIFO move-drain, and trap-capture primitives.
- Write a post-implementation report in `Reports/` referencing `Prompts/PARALLEL_FORK_JOIN_AND_SLICE_PARTITIONING.md`.
- Confirm `swift build --build-tests` succeeds with 0 warnings and the full `swift test` suite passes in `-Onone` debug mode.
