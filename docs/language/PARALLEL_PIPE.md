# Streaming Parallel Pipelines (`std.parallel.pipe`)

`std.parallel.pipe` provides vertical, channel-backed streaming parallel pipelines wired together with bounded `std.channels.mpmc` queues and the forward pipe operator `|>`. It is not auto-exported by `std.prelude`; access it via `open std.parallel.pipe as pipe` or qualified paths.

*(Note: For structured, non-ambient `std.parallel` Core + Layers 1 & 2 — `offload`, `collect`, `Pending<R>`, `join2`–`join4`, `collectAll`, and scoped slice partitioning — see [PARALLEL.md](PARALLEL.md). `std.parallel.batch` remains a planned future sibling for chained pure parallel pipelines.)*

---

## 1. Execution Model

| Property | `std.parallel.pipe` |
| :--- | :--- |
| Execution model | Vertical: long-lived worker threads connected by bounded `std.channels.mpmc` queues |
| Effect class | Ambient: `@effects(Channels, Threads, Blocking)` (default compute); `@effects(Outside, Concurrency, Blocking)` (`stageIO`); `@effects(Channels, Threads, Blocking, Adapts)` (`forEach`, propagating the exact sink effects) |
| Backpressure | Bounded per-stage channel buffers (`buffer: Int := 64`; `0` = rendezvous; `< 0` traps) |
| Ownership | Every combinator consumes and returns a uniquely owned `single mut ptr Pipe<T>` |
| Intermediate `take` | Not needed along `|>`; each stage returns a fresh rvalue `single mut ptr Pipe<Out>` |

```lila
open std.parallel.pipe as pipe
open std.collections { Array }

@effects(Contained)
fn parseChunk(take chunk: single mut ptr RawChunk) -> single mut ptr Array<Record> { ... }

@effects(Pure)
fn validateRecord(rec: Record) -> Record { ... }

@effects(Pure)
fn keepValid(rec: Record) -> Optional<Record> { ... }

@effects(Pure)
fn compressRecord(rec: Record) -> single mut ptr Compressed { ... }

let results := take rawChunks
    |> pipe.from(buffer: 64)
    |> pipe.flatMap(parseChunk)
    |> pipe.stage(validateRecord, workers: 4)
    |> pipe.filterMap(keepValid)
    |> pipe.stage(compressRecord)
    |> pipe.collect()
```

---

## 2. Public API Surface

All defaulted parameters (`buffer`, `batchSize`, `workers`, `ordered`) must be passed with their label or omitted, and labels appear in declaration order.

### Sources (`@effects(Channels, Threads, Blocking)`)

```lila
public fn from<T>(
    take items: single mut ptr Array<T>,
    buffer: Int := 64,
    batchSize: Int := 0
) -> single mut ptr Pipe<T>

public fn fromReceiver<T>(
    take rx: single mut ptr MpmcReceiver<T>,
    buffer: Int := 64
) -> single mut ptr Pipe<T>
```

- `batchSize == 0` auto-batches non-`String` `Copyable` primitives (`Int*`, `UInt*`, `Float*`, `Bool`) in chunks of 512 via body-level `comptime if`, and defaults to `Single` (`1`) for `String`, structs, objects, and `single (const | mut) ptr`.
- `batchSize == 1` forces `Single`; `batchSize > 1` forces `Batch` chunks; `batchSize < 0` traps.

### Default Middle Stages (`@effects(Channels, Threads, Blocking)`)

```lila
public fn stage<In, Out, F: @effects(Contained) Callable(take In) -> Out & Frozen>(
    take up: single mut ptr Pipe<In>,
    f: F,
    workers: Int := 1,
    ordered: Bool := false,
    buffer: Int := 64
) -> single mut ptr Pipe<Out>

public fn filterMap<In, Out, F: @effects(Contained) Callable(take In) -> Optional<Out> & Frozen>(
    take up: single mut ptr Pipe<In>,
    f: F,
    workers: Int := 1,
    ordered: Bool := false,
    buffer: Int := 64
) -> single mut ptr Pipe<Out>

public fn flatMap<In, Out, F: @effects(Contained) Callable(take In) -> single mut ptr Array<Out> & Frozen>(
    take up: single mut ptr Pipe<In>,
    f: F,
    workers: Int := 1,
    ordered: Bool := false,
    buffer: Int := 64
) -> single mut ptr Pipe<Out>

public fn rebatch<T>(
    take up: single mut ptr Pipe<T>,
    batchSize: Int := 512,
    buffer: Int := 64
) -> single mut ptr Pipe<T>
```

*(Note: `pipe.stageWith` has been removed in favor of zero-allocation inline captures on unboxed closures.)*

- `workers <= 0` traps. `workers == 1` preserves input order with zero reorder overhead.
- `rebatch` adjusts batch granularity mid-pipeline (`batchSize == 0` re-applies the auto heuristic, `batchSize == 1` unbatches to `Single`, `batchSize < 0` traps), flushes any non-empty partial batch on normal EOF, drops partial batches on cancellation, and skips `Empty` tombstones.

### Opt-In I/O Middle Stage (`@effects(Outside, Concurrency, Blocking)`)

```lila
public fn stageIO<In, Out, F: @banEffects(Globals) Callable(take In) -> Out & Copyable>(
    take up: single mut ptr Pipe<In>,
    f: F,
    workers: Int := 1,
    ordered: Bool := false,
    buffer: Int := 64
) -> single mut ptr Pipe<Out>
```

`stageIO` intentionally requires `Copyable` (not `Frozen`) because I/O callables have ambient effects and are `!Frozen`. Thread safety is enforced by `Copyable`, implicit `Escapable`, and `std.internal.checkTypeTransferableNoSync` rejecting `Globals*` and validating all captured fields.

### Terminals

```lila
@effects(Channels, Threads, Blocking)
public fn collect<T>(take up: single mut ptr Pipe<T>) -> single mut ptr Array<T>

@effects(Channels, Threads, Blocking)
public fn takeN<T>(take up: single mut ptr Pipe<T>, count: Int) -> single mut ptr Array<T>

@effects(Channels, Threads, Blocking, Adapts)
public fn forEach<T, local? F: @banEffects(Globals) Callable(take T) -> Void>(
    take up: single mut ptr Pipe<T>,
    sink: F
) -> Void

@effects(Channels, Threads, Blocking)
public fn toReceiver<T>(take up: single mut ptr Pipe<T>, buffer: Int := 64) -> single mut ptr MpmcReceiver<T>
```

- `forEach` executes on the calling thread and uses `<local? F>`, permitting both local view captures (`fn [prefixView] (x) = ...`) and owned `[take sinkHandle]` captures.
- `takeN(count: 0)` cancels immediately, joins workers, discards any trap, and returns `[]`. `count < 0` traps.
- `forEach` is `Adapts`: its own base is `Channels, Threads, Blocking`, and `__pipeCallSinkGuarded<T,F>` propagates the concrete sink's effects (while still enforcing the callback's `@banEffects(Globals)` hard ceiling). A caller narrowed to e.g. `@effects(IO.Console, Channels, Threads, Blocking)` can pass an `IO.Console` sink without widening to `Outside`/`Concurrency`.
- Narrowed callers invoking `stageIO` must allow `Outside, Concurrency, Blocking` (unannotated functions and `fn main()` satisfy this by default).

---

## 3. Inline Captures & Opt-In I/O Examples

```lila
open std.parallel.pipe as pipe

struct Schema {
    minScore: Int
}

@effects(IO.Console)
fn fetchLabel(id: Int, prefix: String) -> String = prefix ++ std.convert.intToString(id)

fn main() {
    let schema: multiple const ptr Schema := Schema(minScore: 10)
    var scores: single mut ptr Array<Int> := Array<Int>()
    scores.add(5)
    scores.add(12)
    let verdicts := take scores
        |> pipe.from(buffer: 32)
        |> pipe.stage(fn [schema] (x) = x >= schema.minScore, workers: 4, ordered: true)
        |> pipe.collect()
    println(verdicts.get(1)) // true

    let prefix := "item-"
    var ids: single mut ptr Array<Int> := Array<Int>()
    ids.add(1)
    ids.add(2)
    take ids
        |> pipe.from(buffer: 16, batchSize: 1)
        |> pipe.stageIO(fn [prefix] (id) = fetchLabel(id, prefix), workers: 4, ordered: true)
        |> pipe.forEach(fn [prefix] (line) { println(prefix ++ line) })
}
```

---

## 4. Ordering, Cancellation, Traps & `deinit`

- **Bounded-window ordering (`ordered: true`, `workers > 1`):** Sequence numbers attach per internal `PipeEnvelope<T>`. A sequencer pulls a credit token (`window = max(buffer, workers * 2)`) before dispatching each envelope; workers emit `Empty(seq)` tombstones when `filterMap`/`flatMap` drops all items; a reorderer emits consecutive envelopes starting at `nextExpected`, drops `Empty` tombstones, and releases credit tokens back to the sequencer.
- **Cancellation & deadlock freedom:** An internal `PipeControl` handle tracks cancellation and registers every internal channel core. Cancelling (from `Pipe<T>.deinit`, `takeN`, a worker trap, a `forEach` sink trap, or dropping the last receiver returned by `toReceiver`) marks all registered channels aborted and wakes all parked `send`/`recv` waiters (including `fromReceiver`'s external adapter). Buffered items in aborted channels are drained in FIFO order outside channel locks.
- **Trap propagation:** Workers run under a runtime trap-capturing wrapper (both `LilaVM` and the C11 backend via thread-local `setjmp`/`longjmp`). The first worker trap records its error/message, cancels the pipeline, lets workers exit cleanly, and is deterministically re-raised by `collect`, `takeN`, or `forEach` after joining all workers. A sink trap inside `forEach` cancels and joins upstream before re-raising. Abandoned `Pipe<T>.deinit` and `toReceiver` cancel and join cleanly while discarding worker traps.
- **`Pipe<T>` capabilities & transitive drop effects:**
  - `Escapable`, `!Copyable`, `!NoDeinit`, `!Frozen`, unprintable, rejects `==`/`!=`.
  - Shallow `reflect.deinitSideEffects(Pipe<T>)` reports `[ReflectSideEffect.Channels, ReflectSideEffect.Threads, ReflectSideEffect.Blocking]`.
  - Static drop-site checking on `Pipe<T>.deinit` and every `std.parallel.pipe` combinator propagates `effectiveDeinitEffects(T)`.
- **Transferability (v2):** Uses `std.internal.checkTypeTransferableNoSync` — accepts transferable values, `single (const | mut) ptr U` (including sealed `isolated object` and channel endpoints), `multiple const ptr U` (`U: Frozen`), plain 1-word function pointers `(P...) -> R` without `GlobalsRead`/`GlobalsWrite` (and `multiple const ptr ((P...) -> R)` / `single const ptr ((P...) -> R)` with the same restriction), and valid unboxed callables (`reflect.isUnboxedCallable(t)` without `GlobalsRead`/`GlobalsWrite` and with transferable captured fields); rejects erased closure types (`reflect.kind(pointee) == "erasedClosure"`, i.e., `single const ptr (P...) -> R` and `view (P...) -> R`), `Void`, `!Escapable`, bare `isolated object`, standalone `link T`, `sync (const | mut) ptr U`, any containsSync type (struct/local struct/union, containers, or closures capturing sync values), `Invocation<R>`, `LiThreadHandle<R>`, nested `Pipe<U>`, and types with transitive `Globals`-using `deinit`.
- **Non-copyable value types & ZSTs:** Elements with `ReflectPointerAccess.Single` move via `take`. Non-copyable non-pointer values (such as zero-sized structs with `deinit` or tuples holding `single ptr`) transport exclusively in `Batch` packets via O(1) internal move-drain helpers so every item drops exactly once.
