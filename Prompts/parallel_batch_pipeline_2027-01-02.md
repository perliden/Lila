# LILA Parallel Batch Pipelines Specification (`std.parallel.batch`, Layer 3)

**Status:** Implementation prompt archive (updated from the 2027-01-02 draft with review clarifications folded in)  
**Date:** 2027-01-02  
**Module:** `std.parallel.batch` (submodule of `std.parallel`, complementing the streaming I/O/channel `std.parallel.pipe`)

## Goal

Add a purely non-ambient, push-fused parallel batch pipeline library under
`std.parallel.batch` for bounded, in-memory data:

- Sources: zero-copy read-only slices (`fromSlice`, `fromSliceMap`) and
  consuming mutable arrays (`fromDrain`, `fromDrainMap`).
- Lazy, O(1), zero-allocation intermediate stages (`map`, `filterMap`,
  `flatMap`) with static `Frozen` closures and no `*With` duplicates.
- Deterministic terminals (`collect`, `collectChunks`, `fold`, `takeN`, `any`,
  `all`, `count`) with FIFO ordering, deterministic lowest-index traps, and
  atomic `minDecisive` short-circuiting.
- A `ChunkedArray<T>` segmented output type.
- Full VM, C backend, and `comptime` parity, with the same non-ambient
  validation model as `std.parallel` Layers 1–2.

The effect class is `@effects(Contained)` for free pipeline functions, so
callbacks may be `Pure` or `Contained` and pipelines work inside
`@effects(Pure)`, `@effects(Contained)`, synchronized objects, and `comptime`
with zero Channels, Threads, Blocking, Sync, or Globals effects. `ChunkedArray`
metadata accessors (`count`, `isEmpty`, `chunkCount`, `chunk`) are
`@effects(Pure)`.

## Resolved Clarifications & Sensible Defaults

1. **Pure-Read Conditions and generic `take` normalization.** Fresh-rvalue
   `fromSlice`/`fromSliceMap` pipelines are intended to be permitted in
   Pure-Read Conditions when the plan is Copyable, no `mut` is used, and no
   explicit `take` marker appears. This relies on concrete Copyable
   `BatchPlan` instantiations normalizing generic `take` parameters to
   by-value copies. Implement and test that normalization; if the compiler
   cannot support it, the Pure-Read allowance must be dropped or dedicated
   compiler support added.
2. **Named drain-plan borrow lifetime.** Lazy `fromDrain` plans hold an
   exclusive borrow of the source array. Because LILA has no NLL early unlock,
   a named `let plan := fromDrain(mut items)` keeps `items` locked until the
   plan's enclosing block exits, even after the terminal consumes it. Temporary
   pipelines (`fromDrain(mut items) |> collect()`) release at the end of the
   full expression. Document this and test both forms; do not change lazy-drop
   semantics.
3. **`ChunkedArray` segments and flattening.** `collectChunks` omits empty
   chunk segments. `chunkCount()` equals the number of stored non-empty
   segments, and `chunk(i)` indexes those stored segments (`0 <= i <
   chunkCount`). `toArray` is a consuming `take fn toArray() -> Array<T>` so it
   works for both Copyable and `!Copyable` `T`; Copyable receivers copy via
   normal `take fn` call rules.
4. **Explicit `batchSize > 0`.** Explicit batch size is an exact maximum chunk
   size: `k = ceil(n / batchSize)` with no pool-width cap. The
   `2 * poolWorkerCount` cap applies only to auto-sized `batchSize == 0`.
5. **`collectChunks` determinism.** With auto `parts`/`batchSize`, segment
   boundaries depend on host pool width. Element order and flattened contents
   are deterministic; chunk layout is host-independent only with explicit
   `parts`/`batchSize`. Keep defaults optional and document this precisely.
6. **Public visibility.** Public signatures expose `BatchPlan`, source types,
   step types, `Step`, and `Sink`; LILA visibility rules require these to be
   public. Expose them as opaque implementation-detail types with private
   fields and private constructors; do not promise a custom-source/custom-step
   extension API.
7. **Source-map architecture.** Sources are data-only (`SliceSource<In>`,
   `DrainSource<In>`). View mapping is an initial `ViewMapStep<In, Out, F>` so
   `BatchPlan<Source, Src, Cur, S>` always satisfies `S: Step<Src, Cur>`.
   `ViewMapStep.driveSlice` and `.driveMove` both inspect elements through
   `view In` and never move `In` into the callback.
8. **No impossible `driveSlice` for `!Copyable` roots.** Split slice and drain
   identity steps (`SliceIdentityStep<T: Copyable>`, `DrainIdentityStep<T>`) or
   otherwise guarantee that a step over `!Copyable` input never requires
   copying items out of a read-only slice. Stage wrappers delegate to the
   inner step and do not themselves require copying `In`.
9. **`fold` details.** `parts` is required and `parts >= 1` traps before
   draining. Within each chunk the first surviving item initializes the chunk
   accumulator without calling `step`; subsequent items call
   `step(take acc, take out)`. Caller combines non-empty chunk accumulators
   left-to-right starting from `initial`, including when only one chunk
   survives. Empty/all-filtered input returns `initial` without calling `step`
   or `combine`. Lowest-index chunk trap wins for `fold` as for other
   terminals. On trap, `initial`, partial accumulators, and unconsumed work are
   dropped deterministically.
10. **Empty/vacuous semantics.** `any` on empty/filtered-empty input is
    `false`; `all` is `true`. `takeN(0)` validates, drains/drops a DrainSource
    without running stages, and returns `[]`. `takeN` truncates the
    concatenated per-chunk FIFO prefix to exactly `count`.
11. **Auto pool sizing guard.** Use `max(1, poolWorkerCount)` in auto-sizing
    formulas so non-empty input never silently produces zero chunks.
12. **Bare `isolated object` policy.** Keep the draft restriction: permitted
    only as read-only input `In` of `fromSliceMap`/`fromDrainMap`; rejected in
    `fromDrain` `T`, all outputs, and `fold` `T`. This intentionally differs
    from `MoveSlice<IsolatedObj>` transferability; direct users to
    `fromDrainMap` or `single (const | mut) ptr`.
13. **Trap messages.** Keep exact validation strings from the draft and use
    `"ChunkedArray chunk index out of bounds"` for `ChunkedArray.chunk`.

## Public API (`std.parallel.batch`)

Every free function is `@effects(Contained)`. Required leading arguments may
be positional or labeled; defaulted parameters (`:= ...`) must be passed by
label or omitted, in declaration order.

### Sources

```lila
open std.parallel.batch as batch

// Zero-copy read-only slice source for Copyable elements.
@lifetime(copy data)
@effects(Contained)
public fn fromSlice<T: Copyable>(
    data: local Slice<T>,
    parts: Int := 0
) -> local BatchPlan<local SliceSource<T>, T, T, SliceIdentityStep<T>>

// Zero-copy read-only slice source that maps each element through `view In`.
@lifetime(copy data)
@effects(Contained)
public fn fromSliceMap<In, Out, F: @effects(Contained) Callable(view In) -> Out & Frozen>(
    data: local Slice<In>,
    f: F,
    parts: Int := 0
) -> local BatchPlan<local SliceSource<In>, In, Out, ViewMapStep<In, Out, F>>

// Zero-copy consuming source for mutable arrays.
@lifetime(mut items)
@effects(Contained)
public fn fromDrain<T>(
    items: mut Array<T>,
    batchSize: Int := 0
) -> local BatchPlan<local DrainSource<T>, T, T, DrainIdentityStep<T>>

// Zero-copy consuming source that inspects each element through `view In`.
@lifetime(mut items)
@effects(Contained)
public fn fromDrainMap<In, Out, F: @effects(Contained) Callable(view In) -> Out & Frozen>(
    items: mut Array<In>,
    f: F,
    batchSize: Int := 0
) -> local BatchPlan<local DrainSource<In>, In, Out, ViewMapStep<In, Out, F>>
```

- `fromSlice`/`fromSliceMap` lock `data` read-only for the plan lifetime.
- `fromDrain`/`fromDrainMap` are lazy: plan creation does not mutate `items`;
  draining happens only in a valid terminal. Dropping an unexecuted plan leaves
  `items` intact. Valid terminals detach into `MoveSlice<T>` in O(1), leaving
  `items` empty and reusable (subject to the lexical borrow-lock rule for named
  plans).
- `fromSlice*` `parts == 0` auto-sizes to `max(1, poolWorkerCount)`; `parts > 0`
  uses `k = min(parts, n)`. `parts < 0` traps `"parts must be >= 0"`.
- `fromDrain*` `batchSize == 0` auto-clamps:
  `defaultMax = 512` for non-`String` Copyable primitives, else `32`;
  `effective = min(defaultMax, max(1, n div (poolWorkerCount * 2)))`;
  `k = min(ceil(n / effective), max(1, poolWorkerCount * 2))` (0 when `n == 0`).
  `batchSize > 0` uses `k = ceil(n / batchSize)`. `batchSize < 0` traps
  `"batchSize must be >= 0"` before borrowing/mutating `items`.

### Intermediate stages (strictly O(1) and lazy)

```lila
@lifetime(copy plan)
@effects(Contained)
public fn map<local? Source, Src, In, Out,
              S: Step<Src, In>,
              F: @effects(Contained) Callable(take In) -> Out & Frozen>(
    take plan: local BatchPlan<Source, Src, In, S>,
    f: F
) -> local BatchPlan<Source, Src, Out, MapStep<S, Src, In, Out, F>>

@lifetime(copy plan)
@effects(Contained)
public fn filterMap<local? Source, Src, In, Out,
                    S: Step<Src, In>,
                    F: @effects(Contained) Callable(take In) -> Optional<Out> & Frozen>(
    take plan: local BatchPlan<Source, Src, In, S>,
    f: F
) -> local BatchPlan<Source, Src, Out, FilterMapStep<S, Src, In, Out, F>>

@lifetime(copy plan)
@effects(Contained)
public fn flatMap<local? Source, Src, In, Out,
                  S: Step<Src, In>,
                  F: @effects(Contained) Callable(take In) -> Array<Out> & Frozen>(
    take plan: local BatchPlan<Source, Src, In, S>,
    f: F
) -> local BatchPlan<Source, Src, Out, FlatMapStep<S, Src, In, Out, F>>
```

- Stages build a lazy type-level chain with no runtime work or allocation.
- `S: Step<Src, In>` is implicitly `Frozen` per the `Step` contract.
- Transaction callbacks take `In` and transform to `Out`; predicate callbacks
  auto-borrow read-only. `Frozen` closures guarantee safe sharing across workers
  and reject ambient effects.
- `flatMap` drains returned `Array<Out>` through `MoveSlice<Out>`; early stop
  drops unconsumed suffixes in reverse order.

### Terminals

```lila
@effects(Contained)
public fn collect<local? Source, Src, Out, S: Step<Src, Out>>(
    take plan: local BatchPlan<Source, Src, Out, S>
) -> Array<Out>

@effects(Contained)
public fn collectChunks<local? Source, Src, Out, S: Step<Src, Out>>(
    take plan: local BatchPlan<Source, Src, Out, S>
) -> ChunkedArray<Out>

@effects(Contained)
public fn fold<local? Source, Src, T, S: Step<Src, T>,
               FStep: @effects(Contained) Callable(take T, take T) -> T & Frozen,
               FCombine: @effects(Contained) Callable(take T, take T) -> T & Frozen>(
    take plan: local BatchPlan<Source, Src, T, S>,
    take initial: T,
    step: FStep,
    combine: FCombine,
    parts: Int
) -> T

@effects(Contained)
public fn takeN<local? Source, Src, Out, S: Step<Src, Out>>(
    take plan: local BatchPlan<Source, Src, Out, S>,
    count: Int
) -> Array<Out>

@effects(Contained)
public fn any<local? Source, Src, Out, S: Step<Src, Out>,
              F: @effects(Contained) Callable(Out) -> Bool & Frozen>(
    take plan: local BatchPlan<Source, Src, Out, S>,
    pred: F
) -> Bool

@effects(Contained)
public fn all<local? Source, Src, Out, S: Step<Src, Out>,
              F: @effects(Contained) Callable(Out) -> Bool & Frozen>(
    take plan: local BatchPlan<Source, Src, Out, S>,
    pred: F
) -> Bool

@effects(Contained)
public fn count<local? Source, Src, Out, S: Step<Src, Out>>(
    take plan: local BatchPlan<Source, Src, Out, S>
) -> Int
```

- `collect` materializes surviving items in exact FIFO input order.
- `collectChunks` keeps per-chunk output arrays without final flattening; empty
  chunks are omitted.
- `takeN` validates `count >= 0` before draining; `count < 0` traps
  `"takeN count must be >= 0"`. `count == 0` drains/drops without stages.
- `fold` validates `parts >= 1` before draining; `parts <= 0` traps
  `"parts must be >= 1"`.
- Traps resolve by lowest input/chunk index; traps strictly after a decisive
  short-circuit point are discarded.

### `ChunkedArray<T>`

```lila
public object ChunkedArray<T> {
    @effects(Pure)
    public fn count() -> Int
    @effects(Pure)
    public fn isEmpty() -> Bool
    @effects(Pure)
    public fn chunkCount() -> Int
    @effects(Pure)
    @lifetime(self)
    public fn chunk(index: Int) -> local Slice<T>
    @effects(Contained)
    public take fn toArray() -> Array<T>
}
```

- Private fields/init; constructed only by `collectChunks`.
- Holds non-empty per-chunk arrays in FIFO order.
- `chunk` traps `"ChunkedArray chunk index out of bounds"` for `index < 0` or
  `index >= chunkCount()`.
- Capabilities (`Escapable`, `Copyable`, `NoDeinit`, `Frozen`) derive from `T`.

## Execution Model & Determinism

- **Horizontal push fusion:** terminal wraps a terminal `Sink` once per chunk
  through owning stage sinks (`MapSink`, `FilterMapSink`, `FlatMapSink`) and
  drives each input slice or `MoveSlice` through one fused loop.
- **Type-level abstraction:** internal `Sink<In>` and `Frozen` `Step<In, Out>`
  typespecs use generic methods and are erased/monomorphized with zero dynamic
  dispatch. Source view mapping is an initial `ViewMapStep`. `BatchPlan` is an
  opaque local composite storing source metadata, stages, and any borrowed
  source provenance; use a representation compatible with LILA's ban on
  partial field moves (e.g. tuple/1-variant union/take accessor).
- **Lazy plan invariants:** stages and source creation do no work; dropping an
  unexecuted plan does nothing; invalid terminal arguments trap before draining.
- **Uniform drain cleanup:** every valid terminal on `DrainSource` detaches
  first; source arrays end empty. Unconsumed `MoveSlice` suffixes drop in
  reverse order on normal exit, early exit, and worker traps; each element's
  deinit runs exactly once.
- **Atomic `minDecisive` short-circuiting:** shared atomic starts at `k`.
  Workers reaching a decisive result (`any` true, `all` false, `takeN` local
  count) atomically lower `minDecisive` to their chunk index and stop their own
  loop. Chunks with index greater than `minDecisive` stop early; chunks with a
  lower index continue so earlier decisive results/traps win. For slice
  sources all scoped workers join before returning/trapping. For drain sources
  Pending handles resolve in FIFO chunk order; remaining higher-index handles
  are dropped (canceling queued work, waiting for running work, discarding
  traps after the decisive point, and cleaning suffixes). Lowest-index trap at
  or before the decisive chunk wins; traps after it are discarded.
- **Validate/compile checks:** reuse the recursive `std.parallel` validation
  model (Void, containsSync, sync pointers, link U, !Escapable, Invocation,
  LiThreadHandle, Pending, channel handles, erased closures, ambient effects,
  ambient-deinit) with the bare-isolated policy above. Require Pure/Contained
  transitive effective deinit effects for source/intermediate/output/
  accumulator types.
- **Comptime:** executes inline deterministically with one logical worker and
  identical results/traps/cleanup.

## Conformance & Verification

Positive coverage: Pure and Contained pipelines over slices and drains;
Pure-Read Condition fresh slice rvalues; inline Frozen captures; `fromSliceMap`
ordinary by-value callbacks; non-Copyable items through `fromSliceMap`,
`fromDrain`, `fromDrainMap`; deinit exactly once across normal completion,
`takeN(0)`, early exit, traps, and reverse suffix cleanup; lazy plan drop;
trap-before-drain; explicit/auto batching; `ChunkedArray` segment omission,
bounds, and non-Copyable `toArray`; deterministic `fold` across cores/comptime
and trap cleanup; `minDecisive` and lowest-index trap priority; nested batch
inside map callback, synchronized object method, and `comptime`; labeled args;
VM/C/comptime parity; named-plan borrow-lock documentation test.

Negative coverage: ambient/non-Frozen/erased callbacks; containsSync, link,
non-Escapable, Void, unsupported handle types, ambient-deinit; bare isolated
outputs; `!Copyable` passed to `fromSlice`; invalid defaulted argument forms;
escaping BatchPlan; fromDrain in Pure on non-local arrays; Pure-Read rejection
of fromDrain and explicit take; mut on pipe LHS; runtime trap messages for
parts/batchSize/fold/takeN/chunk.

## Required Documentation Updates

- `docs/LANGUAGE_REFERENCE.md` §§12–14: document `std.parallel.batch` alongside
  Layers 1–2 and `std.parallel.pipe`; remove it from “not implemented.”
- `docs/language/PARALLEL.md`: add Layer 3 section/cross-link and remove stale
  “planned future sibling” note.
- `docs/language/PARALLEL_PIPE.md`: update sibling note.
- `docs/language/MOVE_SLICES.md` §7: replace “does not exist” note.
- `docs/language/STANDARD_LIBRARY.md`: document `std.parallel.batch` API.
- Add examples (Pure slice pipeline, inline capture, map view, drain cleanup,
  explicit rebalancing, ChunkedArray, fold, short-circuiting).
- Prompt archive: this file. Implementation report: `Reports/parallel_batch_pipeline_2027-01-02.md`.

## Implementation Clarifications (Resolved During Implementation)

- **Copyable view-map callbacks:** `fromSliceMap`/`fromDrainMap` accept both `view In` callbacks and ordinary by-value `Copyable` callbacks. For `Copyable In`, `ViewMapStep.driveSlice` obtains a value copy via `Slice.get(i)` and calls the callback (which may take it by value or borrow it as a view); for non-`Copyable In`, it passes `Slice.at(i)` as `view In`. `fromSliceMap`/`fromDrainMap` therefore continue to accept bare isolated-object `In`.
- **Named drain-plan borrow lock:** The compiler now keeps lexical borrow locks of moved `!Copyable` local composites active until the enclosing block exits, while preserving the existing release-on-move behavior for consumed invocation handles. A named `fromDrain`/`fromDrainMap` plan therefore remains exclusive to `items` until its block exits even after terminal consumption; temporary `|>` pipelines release at full-expression end.
- **Consuming `toArray` receiver:** Non-Copyable `ChunkedArray<T>` requires ordinary `take fn` receiver syntax `(take chunks).toArray()`; Copyable `ChunkedArray<T>` accepts `chunks.toArray()`.
- **`fold` callback naming:** Public `step`/`combine` callbacks are forwarded to an internal helper so user callbacks (including a function named `step` passed for both `step:` and `combine:`) do not collide with the public parameter name during generic lowering.
- **Cache schema:** `genericMethodLoweredByOwner` is journaled and stored as its own additive check delta; schema version bumped to `24`.
