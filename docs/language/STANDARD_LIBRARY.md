# Standard Library Reference (`std`)

LILA ships its standard library under `LilaStandardLibrary/std/`. All modules follow the 4-domain side-effect lattice (`@effects(Pure)`, `@effects(Contained)`, `Outside`, `Concurrency`, `Blocking`, `Globals`).

---

## 1. Module Tree & Prelude

- **`std.prelude`** *(implicitly open in every file and module)*:
  - `std.collections`: `Array`, `FixedArray`, `Slice`, `MutSlice`, `Contiguous`, `MutContiguous`, `Iterator`, `SliceIter`, `MutSliceIter`, `emptySlice`, `tryAt`, `tryAtMut`, `iter`, `iterMut`, `MoveSlice`, `takeMove`, `splitAt`, `splitBalanced`, `consumeEachView`
  - `std.string`: `StringSlice`, `emptyStringSlice`, `Formattable`, `StringBuilder`
  - `std.ranges`: `Range`, `ClosedRange`
  - `std.assert`: `assert`, `assertEq`, `panic`
  - `std.io`: `print`, `println`
- **All other modules** (use qualified paths or explicit `open`): `std.assert`, `std.channels` (`oneshot`, `channel`, `mpsc`, `mpmc`), `std.cmp`, `std.collections`, `std.convert`, `std.env`, `std.fs`, `std.io`, `std.math`, `std.optional`, `std.parallel`, `std.parallel.pipe`, `std.path`, `std.random`, `std.ranges`, `std.result`, `std.string`, `std.threads`, `std.time`.

---

## 2. Core & Utility Modules

### `std.assert`
- `@effects(Pure)`: `panic(message: String)`, `assert(condition: Bool, message: String)`
- `@effects(Pure, Adapts)`: `assertEq<T: Equatable>(actual: T, expected: T)`
- `comptime fn`: `staticAssert(condition: Bool, message: String)`

### `std.optional` & `std.result`
- Locality-polymorphic checks (`@effects(Pure)`): `std.optional.isSome<local? T>(opt: view Optional<T>)`, `isNone`, `std.result.isOk<local? T, local? E>(res: view Result<T, E>)`, `isErr`. `Optional.filter` is consuming (`take fn`) with `CallableOnce(view T) -> Bool` (`@effects(Contained, Adapts)`) and supports `!Copyable` `T: Escapable`. For `containsSync` payloads (`Optional<AppContext>`, `Optional<MixedCtx>`, channel result unions, etc.), `Optional.filter` and any Optional/Result callback slot forming `view T`/`mut T` are rejected, and the free `std.optional.isSome`/`isNone`/`std.result.isOk`/`isErr` view helpers are rejected—use the built-in `isSome()`/`isNone()`/`isOk()`/`isErr()` tag methods (and channel result `is*` predicates), which remain permitted including on `!Copyable` payloads and in Pure-Read Conditions. Consuming helpers (`map`, `unwrapOr`, `expect`, `ok`, `err`) still work.
- Built-in consuming `take fn` methods on `Optional<local? T>` and `Result<local? T, local? E>` are gated on `Escapable`: `expect`, `expectErr` (on `Result` and `Result<Void, local? E>`), `unwrapOr`, `ok`, and `err`; callback methods `Optional.{unwrapOrElse, orElse, filter}` and `Result.unwrapOrElse` desugar directly to `std.optional.*` / `std.result.*` (`CallableOnce`, `@effects(Contained, Adapts)`).
- Consuming free helpers (`@effects(Contained, Adapts)`, taking `take opt` / `take res` and `local? F: CallableOnce(...)`, `take f: F`): `unwrapOr`, `unwrapOrElse`, `expect`, `expectErr`, `map`, `filter` (consuming `take opt: Optional<T>`, `CallableOnce(view T) -> Bool`), `andThen`, lazy `orElse`, `okOr` (and `ok`, `err`, `mapErr`, `orElse` on `Result`).

### `std.cmp`
- `union Ordering` (`Less | Equal | Greater`)
- `@effects(Pure, Adapts)`: `compare<T: Comparable>(a, b) -> Ordering`, `min<T: Comparable>(a, b) -> T`, `max<T: Comparable>(a, b) -> T`, `clamp<T: Comparable>(value, low, high) -> T` (Pure for built-in scalars; propagates custom `Comparable` implementation effects).

### `std.convert`
- `union ParseError` (`EmptyInput | InvalidFormat(input: String) | Overflow(input: String)`)
- `@effects(Pure)`: `toString<local? T>(value: T)`, `boolToString`, `floatToString`, `intToString`, `uintToString`, `parseBool`, `parseInt`, `parseInt32`, `parseUInt64`, `parseFloat` (returning `Result<..., ParseError>`).
- `public union NumericConversionError implements Equatable = | OutOfRange | NotANumber | Infinite`
  - Explicitly implements `Equatable` so it works with generic `T: Equatable` helpers (such as `std.assert.assertEq`) as well as `==`/`!=`.
- **Checked numeric conversions (`Number -> Number`, `@effects(Pure)`):**
  - `tryConvert<From: Number, To: Number>(value: From) -> Result<To, NumericConversionError>`
  - Typed helpers: `tryInt8`, `tryInt16`, `tryInt32`, `tryInt64`, `tryUInt8`, `tryUInt16`, `tryUInt32`, `tryUInt64`, `tryFloat32`, `tryFloat64`
  - Aliases: `public alias tryInt = tryInt64`, `public alias tryFloat = tryFloat64`
  - Exact 1-to-1 parity with trapping `TargetType(expr)` in VM, `comptime`, and C codegen: returns `Ok(To(value))` iff `To(value)` succeeds without trapping, and `Err(...)` iff `To(value)` would trap.
  - Lossless/identity pairs (including `Float32 -> Float64` and any `Integer -> Float`) always return `Ok(To(value))`.
  - Float → integer widens `Float32` to `Float64` first, checks `d != d` (`Err(NotANumber)`) strictly before `(d - d) != 0.0` (`Err(Infinite)`), rejects `d < 0.0` for unsigned targets (`-0.0` yields `Ok(0)`), and checks exact pre-truncation bounds (`Int8`: `(-129.0, 128.0)`, `Int16`: `(-32769.0, 32768.0)`, `Int32`: `(-2147483649.0, 2147483648.0)`, `Int64`: `[-9223372036854775808.0, 9223372036854775808.0)`, `UInt8`: `[0.0, 256.0)`, `UInt16`: `[0.0, 65536.0)`, `UInt32`: `[0.0, 4294967296.0)`, `UInt64`: `[0.0, 18446744073709551616.0)`).
  - `Float64 -> Float32` preserves `NaN`, `+inf`, and `-inf` as `Ok(Float32(value))`. Finite values strictly within the IEEE 754 overflow midpoint `±(2 - 2^-24) * 2^127` (`±340282356779733661637539395458142568448.0`) round to nearest, ties-to-even (returning `Ok(Float32(value))`); values at or beyond the midpoint return `Err(OutOfRange)`.
- **Saturating integer conversions (`Integer -> Integer`, `@effects(Pure)`):**
  - `saturatingConvert<From: Integer, To: Integer>(value: From) -> To`
  - Typed helpers: `saturatingInt8`, `saturatingInt16`, `saturatingInt32`, `saturatingInt64`, `saturatingUInt8`, `saturatingUInt16`, `saturatingUInt32`, `saturatingUInt64`
  - Alias: `public alias saturatingInt = saturatingInt64`
  - Clamps out-of-range values to `To`'s minimum or maximum bound (e.g., `saturatingUInt8(-5) == UInt8(0)`, `saturatingUInt8(300) == UInt8(255)`). Floating-point types are intentionally excluded so `NaN` never silently maps to an integer.

```lila
open std.convert { NumericConversionError, tryInt8, tryUInt8, saturatingUInt8 }

@effects(Pure)
fn parseByte(x: Int) -> Result<UInt8, NumericConversionError> {
    return tryUInt8(x)
}

@effects(Pure)
fn clampByte(x: Int) -> UInt8 {
    return saturatingUInt8(x) // -5 -> 0, 300 -> 255
}
```

### `std.math`
- Constants: `PI`, `TAU`, `E`, `SQRT2`, `LN2` (`Float`).
- Integer/generic (`@effects(Pure)`): `abs<T: SignedInt>`, `absFloat<T: FloatingPoint>`, `sign<T: SignedInt>`, `rem<T: Integer>`, `powInt`, `gcd`, `lcm`.
- Float (`@effects(Pure)`): `sqrt`, `cbrt`, `pow`, `exp`, `log`, `log2`, `log10`, `floor`, `ceil`, `round`, `trunc`, `sin`, `cos`, `tan`, `asin`, `acos`, `atan`, etc.

### `std.ranges`
- `struct Range<T: Integer>` (`start..<end`), `struct ClosedRange<T: Integer>` (`start..end`).

---

## 3. Collections (`std.collections`)

### Value Containers
- **`Array<T>`** (`implements IndexedCollection, MutContiguous<T>`): Dynamic contiguous array (`init`, `count`, `capacity`, `isEmpty`, `get`, `set(index:take value:)`, `add(take value:)`, `insert(at:take value:)`, `remove(at:)`, `clear`, `at`, `atMut`, `tryAt`, `tryAtMut`, `swap`, `slice*`, `asSlice`, `mutSlice`, `asMutSlice`, `splitAt`, `splitAtMut`, `iter`, `iterMut`, `withSlice(start, end, take body)`, `withMutSlice(start, end, take body)`, `toArray`) + `arrayWithCapacity<T>(capacity)`. Empty `Array<T>.init()`/literals use lazy capacity `0` storage (no backing allocation until `reserve`/mutation), and `takeMove` resets the source to empty reusable storage.
  - **ContainsSync elements:** `Array<AppContext>` / `Array<MixedCtx>` (sync handles, sync-bearing structs/unions, or nested containers) support only **value operations**: `count`, `isEmpty`, `get`/`a[i]`, `set`/`a[i] := v`, `add`, `insert`, `remove`, `clear`, and structural `for ctx in arr` when the element type is Copyable (element copies). For `!Copyable` containsSync elements, whole-array `for` follows existing non-copyable element rules (rejected rather than implicitly borrowed) and additions/removals/moves follow existing `take`/move rules. All borrow/slice/iterator APIs (`at`, `atMut`, `tryAt`, `tryAtMut`, `slice*`, `mutSlice`, `asSlice`, `asMutSlice`, `splitAt*`, `iter`, `iterMut`, `withSlice`, `withMutSlice`, `for view`, `for mut`, bracket slicing) and `Contiguous<T>`/`MutContiguous<T>` conformance/helpers are rejected for sync-bearing elements; `Slice`/`MutSlice`/`StringSlice` views over sync elements cannot be formed.
- **`FixedArray<T, comptime N: Int>`** (`implements IndexedCollection, MutContiguous<T>`): Fixed-size contiguous array (same borrow/slice/iter API; `tryGet`, `first`, `last`; `set(index:take value:)`) + `filledFixedArray<T: Copyable, comptime N: Int>(value)`. ContainsSync elements follow the same value-only support and borrow/`Contiguous` rejection as `Array<T>`.
- **`MoveSlice<T>`** (`implements Iterator<T>`, `@banEffects(Globals)`, `@effects(Contained)` deinit): Owned consuming FIFO range over elements detached from `Array<T>`; `Escapable`, `!Copyable`, `!NoDeinit`, unprintable, no equality. Public API: `@effects(Pure)` `remaining()`/`isEmpty()`, `@effects(Contained) mutating next()`, `@effects(Contained, Adapts)` consuming `splitAt(take mid)`/`splitBalanced(take parts)`/`consumeEachView(take f)`, plus `takeMove<T>(mut Array<T>) -> MoveSlice<T>` and matching free helpers re-exported by `std.prelude`. Detach/splits/`next` are O(1); dropping clears remaining elements in reverse; split traps clear explicitly before trapping. Shallow `reflect.deinitSideEffects(MoveSlice<T>) == [Contained]`; drop sites propagate `effectiveDeinitEffects(T)`. `takeMove` accepts `mut Array<T>` even for `containsSync(T)`, `next`/splits work on sync-bearing elements, while `consumeEachView` is rejected for `containsSync(T)`. `std.parallel`/channels/threads validate `MoveSlice<T>` through `T` (parallel permits bare `isolated object` elements); `reflect.isMoveSlice`/`reflect.elementType` expose it. See [MOVE_SLICES.md](MOVE_SLICES.md).
- **`Deque<T>`** (`implements IndexedCollection`, `@effects(Contained)`): Double-ended queue (`init`, `count`, `isEmpty`, `get`, `peekFront`, `peekBack`, `pushFront(take value:)`, `pushBack(take value:)`, `popFront`, `popBack`, `clear`). As an object, `Deque` rejects containsSync type arguments at monomorphization (same for `Map` and `Set`).
- **`Map<K: Hashable & Equatable, V>`** (`@effects(Contained)`): Hash map with `struct Entry<K, V>` (`init`, `count`, `isEmpty`, `containsKey`, `get`, `set(take key:take value:)`, `remove(key)`, `clear`, `keys`, `values`, `entries`).
- **`Set<T: Hashable & Equatable>`** (`@effects(Contained)`): Hash set (`init`, `count`, `isEmpty`, `contains`, `insert(take value:)`, `remove(value)`, `clear`, `toArray`, `unionWith`, `intersectionWith`, `differenceWith`, `isSubsetOf`).

### Contiguous Typespecs, Slices & Iterators

- **ContainsSync element restriction:** `Contiguous<T>`/`MutContiguous<T>` conformance/requirement satisfaction is rejected when `containsSync(T)`, so borrow/slice/iterator/parallel APIs requiring it (including the free generic helpers and `MoveSlice.consumeEachView`) cannot be used with sync-bearing elements; `Slice<T>`/`MutSlice<T>`/`StringSlice` views over sync elements cannot be formed. `Array`/`FixedArray` retain value-only operations listed above.
- **`Contiguous<T>`** (`@effects(Pure)` on all requirements):
  - `count() -> Int`
  - `@lifetime(self) fn asSlice() -> local Slice<T>`
  - `@lifetime(self) fn at(index: Int) -> view T`
  - `@lifetime(self) fn splitAt(mid: Int) -> (local Slice<T>, local Slice<T>)`
- **`MutContiguous<T>`** (`Contiguous<T> & ...`, `@effects(Contained)` on added requirements):
  - `@lifetime(mut self) mutating fn asMutSlice() -> local MutSlice<T>`
  - `@lifetime(mut self) mutating fn atMut(index: Int) -> mut T`
  - `mutating fn swap(i: Int, j: Int)`
  - `@lifetime(mut self) mutating fn splitAtMut(mid: Int) -> (local MutSlice<T>, local MutSlice<T>)`
- **`local object Slice<T>`** (`Copyable`, `implements Contiguous<T>`): `@lifetime(copy self)` on all borrow-returning methods; `emptySlice<T>()` (`@lifetime(immortal) @effects(Pure)`). VM formatting renders `[elem0, ...]` over active `[offset, offset + len)` elements; equality compares active elements.
- **`local object MutSlice<T>`** (`!Copyable`, `implements MutContiguous<T>`): `@lifetime(copy self)` on all borrow-returning methods. VM formatting renders the active window as `[elem0, ...]`.
- **`typespec Iterator<local? Item>`**: `@lifetime(mut self) mutating fn next() -> Optional<Item>` (**effect-agnostic**).
- **`local object SliceIter<T>`** (`implements Iterator<view T>`): `@lifetime(copy self) @effects(Contained) mutating fn next() -> Optional<view T>`.
- **`local object MutSliceIter<T>`** (`implements Iterator<mut T>`): `@lifetime(copy self) @effects(Contained) mutating fn next() -> Optional<mut T>`.
- **Free generic helpers (`@effects(Contained)`):**
  - `@lifetime(c) tryAt<T, C: Contiguous<T>>(c: view C, index: Int) -> Optional<view T>`
  - `@lifetime(mut c) tryAtMut<T, C: MutContiguous<T>>(c: mut C, index: Int) -> Optional<mut T>`
  - `@lifetime(c) iter<T, C: Contiguous<T>>(c: view C) -> local SliceIter<T>`
  - `@lifetime(mut c) iterMut<T, C: MutContiguous<T>>(c: mut C) -> local MutSliceIter<T>`

### Algorithms (`std.collections`)
- `struct Pair<A, B>`
- `@effects(Pure, Adapts)`: `contains<T: Equatable>`, `indexOf<T: Equatable>`, `binarySearch<T: Comparable>`, `sort<T: Comparable>`.
- `@effects(Contained, Adapts)`: `map<T, U>`, `filter<T>`, `fold`, `any`, `all`, `find`, `countWhere`, `sortBy` (accepting `local? F: CallableMut(...)`, `take <param>: F`).
- `@effects(Pure)`: `fold<T, Acc>`, `any<T>`, etc.

---

## 4. Strings & Paths (`std.string`, `std.path`)

### `std.string`
- **`@effects(Pure)`:** `length`, `byteLength`, `isEmpty`, `charAt`, `slice`, `indexOf`, `lastIndexOf`, `contains`, `startsWith`, `endsWith`, `trim`, `trimStart`, `trimEnd`, `toLower`, `toUpper`.
- **`@effects(Contained)`:** `replace`, `repeat`, `chars`, `split`, `lines`, `join`.
- **`public typespec Formattable`** (re-exported by `std.prelude`): `object { fn format(out: mut StringBuilder) }` (unannotated effect-agnostic requirement). Built-in scalars (`Int*`, `UInt*`, `Float*`, `Bool`, `String`) and `local StringSlice` conform automatically; objects/unions may declare `implements Formattable`. `@effects(Pure, Adapts) toString<local? T: Formattable>(value: T) -> String` renders through a local `StringBuilder`.
- **`local object StringSlice`** (`@effects(Contained)` header; Pure methods): Zero-copy UTF-8 byte window (`byteCount`, `isEmpty`, `@lifetime(copy self) subslice(startByte, endByte)`, `toString`, `@effects(Contained) format(out: mut StringBuilder)` implementing `Formattable`), plus `asSlice(s)`, `sliceBytes(s, start, end)`, and `@lifetime(immortal) emptyStringSlice()`. VM formatting prints the logical substring text, and `==`/`!=` compare the sliced UTF-8 bytes across different backing strings and offsets.
- **`object StringBuilder`** (`@effects(Contained)`): `init`, `@effects(Pure)` `count`/`isEmpty`/`toString`, and `@effects(Contained)` `append(String)`, `appendLine(String)`, `clear`. (There is no `appendSlice` or `withCapacity` method in the current API.)
- **`fmt"..."` interpolation:** Opt-in `fmt` prefix immediately before `"`; plain strings stay literal. Supports `{{`/`}}` brace escaping, full expressions `{expr}`, debug `{expr:?}` (structural, with quoted/escaped strings/slices), static `Formattable`-first dispatch with structural fallback, left-to-right segment checks, and comptime/VM/C parity. `std.io.{print,println,write,writeLine,eprint,eprintln}` use the same default dispatch and are `@effects(IO.Console, Adapts)`; `Debug.println` remains strictly structural.

### `std.path`
- `@effects(Pure)`: `isAbsolute`, `join`, `dirname`, `basename`, `extension`, `stem`.
- `@effects(Contained)`: `normalize`.

---

## 5. System & Concurrency Modules

### `std.io`
- **`@effects(IO.Console)`** (non-blocking): `flush()`.
- **`@effects(IO.Console, Adapts)`** (non-blocking; dispatches `Formattable` then structural printable fallback and propagates custom formatter effects): `print<local? T>`, `println<local? T>`, `write<local? T>`, `writeLine<local? T>`, `eprint<local? T>`, `eprintln<local? T>`.
- **`@effects(IO.Console, Blocking)`**: `readLine() -> Optional<String>`.

### `std.fs`
- `union FsError`
- **`@effects(IO.FileSystem, Blocking)`**: `readText`, `writeText`, `appendText`, `exists`, `isFile`, `isDir`, `createDir`, `removeFile`, `removeDir`, `listDir`.

### `std.env`
- **`@effects(Environment)`**: `args() -> Array<String>`, `get(key: String) -> Optional<String>`, `currentDir() -> Result<String, FsError>`.

### Intrinsic result boundaries (`std.io`, `std.fs`, `std.env`)

The runtime intrinsics beneath these modules materialize structured Lila values directly, with no positional string-buffer status/payload envelopes:
- `__ioReadLine` and `__envGet` materialize `Optional<String>` (`Some` / `None`);
- `__envArgs` materializes `Array<String>`;
- `__fsReadText` and `__envCwd` materialize `Result<String, FsError>`;
- `__fsWriteText`, `__fsAppendText`, `__fsRemoveFile`, `__fsRemoveDir`, `__fsCreateDirAll`, and `__envSetCwd` materialize `Result<Void, FsError>`;
- `__fsListDir` materializes `Result<Array<String>, FsError>`.

`std.fs.FsError` variant order is the shared numeric ABI tag order:
`NotFound`, `PermissionDenied`, `AlreadyExists`, `IsDirectory`, `NotDirectory`, `InvalidUtf8`, `IoFailure`.
Swift-side `LilaFsErrorCode` uses those exact numeric tags and exposes the same variant names, verified by a cross-layer parity test. Filesystem path variants carry the requested path; `IoFailure` carries the diagnostic message.

### `std.time`
- `@effects(Pure)`: `object Duration` (`asNanoseconds`, `asMilliseconds`, `asSeconds`, `compare`, `+`, `-`, `==`, `!=`), `durationFromNanoseconds`, `durationFromMilliseconds`, `durationFromSeconds`, `object Instant` (`elapsedSince`, `compare`, `==`, `!=`).
- **`@effects(Time)`**: `monotonicNow() -> Instant`, `unixTimestampMs() -> Int64`.
- **`@effects(Time, Blocking)`**: `sleep(duration: Duration) -> Void`.

### `std.random`
- **`@effects(Contained)`**: `object Rng` (`init(seed: UInt64)`, `nextUInt64`, `nextInt(min, max)`, `nextFloat`, `nextBool`).
- **`@effects(Random)`**: `seed() -> UInt64`, `nextInt(min, max)`, `nextFloat`, `nextBool`.

### `std.threads` & `std.channels`
- See [INVOCATIONS_AND_THREADS.md](INVOCATIONS_AND_THREADS.md) and [CHANNELS.md](CHANNELS.md).

### `std.parallel`
- Strictly non-ambient (`@effects(Contained)`) structured parallelism: Core (`Pending<R>`, `offload`, `collect`), Layer 1 (`join2`–`join4`, `collectAll`), scoped fork-join (`scopedJoin2`–`scopedJoin4` for `Escapable` tuple results and `scopedRun2`–`scopedRun4` for in-place `Void` work with scoped local borrows), and Layer 2 (`mapChunks`, `forEachChunkMut`, `foldChunks`, `map`, `forEachMut` constrained by `@effects(Contained) Callable(...) -> ... & Frozen`; `*With` variants removed in favor of inline captures). Works inside `@effects(Pure)` (on local/read-only data), `synchronized object`, and `comptime`. See [PARALLEL.md](PARALLEL.md).

### `std.parallel.pipe`
- Vertical, channel-backed streaming parallel pipelines (`Pipe<T>`, `from`, `fromReceiver`, `stage`, `filterMap`, `flatMap`, `rebatch`, `stageIO`, `collect`, `takeN`, `forEach` with `<local? F>`, `toReceiver`; `stageWith` removed in favor of inline captures). `std.internal.transfer.lila` and `std.parallel` unconditionally reject erased function types (`reflect.isFunction`) and structurally validate unboxed callables (`reflect.isUnboxedCallable`). See [PARALLEL_PIPE.md](PARALLEL_PIPE.md).

### `std.parallel.batch`
- Horizontal, strictly non-ambient (`@effects(Contained)`) lazy batch pipelines over bounded in-memory data: sources `fromSlice`, `fromSliceMap`, `fromDrain`, `fromDrainMap`; lazy stages `map`, `filterMap`, `flatMap`; deterministic terminals `collect`, `collectChunks`, `fold`, `takeN`, `any`, `all`, `count`; and `ChunkedArray<T>` (`count`, `isEmpty`, `chunkCount`, `chunk`, consuming `toArray`). Callbacks are `@effects(Contained) ... & Frozen`; pipelines work in `@effects(Pure)` when valid, inside `synchronized object`, and in `comptime`, with VM/C/comptime parity for FIFO order, lowest-index traps, atomic short-circuiting, and exactly-once cleanup. See [PARALLEL.md](PARALLEL.md#7-layer-3-stdparallelbatch).
