# LILA Basic Standard Library (v1)

**Updated: 30 November 2026 — Normative Language & Library Specification**

The LILA Standard Library lives in `LilaStandardLibrary/std/` under the single reserved top-level namespace `std`. It provides core data structures, value combinators, Unicode-safe string processing, numeric/text conversions, math, console and filesystem I/O, environment and time utilities, deterministic and system randomness, assertions, and structured thread concurrency.

---

## 1. Design Principles

1. **Effect-Honest & `comptime`-Friendly by Default**:
   - Pure computation modules (`std.optional`, `std.result`, `std.cmp`, `std.assert`, `std.collections`, `std.string`, `std.convert`, `std.math`, `std.path`, `std.random.Rng`, `std.time.Duration`/`Instant`) use `@pure` for non-mutating operations free of unconstrained generic `Equatable`/`Comparable` calls, and `@sideEffects(none)` for `mutating` object methods, functions performing local object mutation (`arrayWithCapacity`, `filledFixedArray`, `map`/`filter`/`sort`/`range`/`zip`, `split`/`join`/`replace`/`repeat`/`chars`/`lines`, `path.normalize`), and generic `Equatable`/`Comparable` helpers (`assertEq`, `std.cmp.*`, `contains`/`indexOf`/`binarySearch`). All of them execute freely inside compile-time `comptime` contexts.
   - Effectful operations declare exact categories from LILA's effect hierarchy: `IO.Console` (`std.io`), `IO.FileSystem` (`std.fs`), `Environment` (`std.env`), `Time` (`std.time`), and `Random` (`std.random`).
2. **Recoverable Errors Use `Optional<T>` and `Result<T, E>`**:
   - Unchecked bounds traps (`a[i]` / `a.get(i)`) and failed `assert` / `panic` calls trap on programmer errors.
   - Fallible queries (`tryGet`, `pop`, `first`, `last`, `Map.get`, `indexOf`, `readLine`, `env.get`) return `Optional<T>`.
   - Parsing and filesystem/environment failures return `Result<T, Err>` with structured `union` errors (`ParseError`, `FsError`) composable via prefix `try`.
3. **Free Functions for Primitives & Unions; Methods for `object`s**:
   - Because LILA types have complete single-site declarations without external extensions and `union`/`String` do not carry user-defined methods, operations on `String`, `Optional<T>`, and `Result<T, E>` are module-level functions (`std.string.*`, `std.optional.*`, `std.result.*`), while stateful value containers (`Array`, `FixedArray`, `Map`, `Set`, `Deque`, `StringBuilder`, `Rng`, `Duration`, `Instant`) are `object`s with methods and `implements` conformances.
   - Higher-order functions (`map`, `filter`, `fold`, `sortBy`, `andThen`, etc.) take stateless first-class function values, pairing naturally with `where` helper functions.
4. **Value Semantics Everywhere**:
   - All standard library containers (`Array`, `FixedArray`, `Map`, `Set`, `Deque`, `StringBuilder`) are value-semantic `object`s backed by `__Buffer<T>`, supporting `isolated` ownership and compile-time isolation checks.
5. **Thin Compiler Intrinsic Core (`__*`)**:
   - Compiler/VM `__*` intrinsics and `__Buffer<T>` are gated exclusively to standard-library modules (`isStdlib == true`). Algorithms, data structures, integer formatting/parsing, path normalization, and combinators are implemented directly in `.lila`.

---

## 2. Module Tree Overview

```text
LilaStandardLibrary/
└── std/
    ├── prelude/        # Auto-opened lower-precedence re-exports (Array, FixedArray, assert, assertEq, panic)
    ├── assert/         # Runtime & compile-time assertions, panic
    ├── optional/       # Optional<T> combinators
    ├── result/         # Result<T, E> combinators
    ├── cmp/            # Ordering, compare, min, max, clamp
    ├── collections/    # Array, FixedArray, Map, Set, Deque, algorithms, IndexedCollection
    ├── string/         # UTF-8 String utilities and StringBuilder
    ├── convert/        # ParseError, text <-> number/bool conversion, toString<T>
    ├── math/           # Constants, integer math, IEEE 754 float math
    ├── io/             # Console I/O (write, writeLine, eprint, eprintln, readLine, flush)
    ├── fs/             # FsError and UTF-8 filesystem operations
    ├── path/           # Pure POSIX-style path manipulation
    ├── env/            # CLI arguments, environment variables, current directory
    ├── time/           # Duration, Instant, clocks, sleep
    ├── random/         # Deterministic @pure Rng and @sideEffects(Random) helpers
    └── threads/        # Structured thread launch & join (migrated from LiThreads)
```

---

## 3. Module Specifications

### 3.1 `std.prelude` (Implicit Lower-Precedence Prelude)
Automatically opened in every file at a lookup tier below local scopes, enclosing modules, explicit `open`s, and top-level modules (user declarations shadow prelude names without errors):
- `public open std.collections { Array, FixedArray }`
- `public open std.assert { assert, assertEq, panic }`

*(Built-in compiler prelude types `Int*`, `UInt*`, `Float*`, `String`, `Bool`, `Void`, `Optional<T>`, `Result<T, E>`, `Invocation<R>`, `LiThreadHandle<R>`, `ReflectType`, built-in typespecs, `print`, and `println` remain available globally as before.)*

---

### 3.2 `std.assert`
All runtime helpers are `@pure` so assertions work inside `@pure` functions and `comptime` blocks:
- `@pure public func panic(message: String) -> Void` — traps with `message` (or triggers `comptimeError` in `comptime` evaluation).
- `@pure public func assert(condition: Bool, message: String) -> Void` — traps if `!condition`.
- `@pure public func assertEq<T: Equatable>(actual: T, expected: T) -> Void` — traps with formatted actual vs. expected values when `actual != expected`.
- `public comptime func staticAssert(condition: Bool, message: String) -> Void` — calls `compileError(message)` when `!condition`.

---

### 3.3 `std.optional` (`@pure`)
Combinators for built-in `Optional<T>` (`Some(value: T) | None`):
- `isSome<T>(opt: Optional<T>) -> Bool`
- `isNone<T>(opt: Optional<T>) -> Bool`
- `unwrapOr<T>(opt: Optional<T>, fallback: T) -> T`
- `unwrapOrElse<T>(opt: Optional<T>, fallbackFn: @pure () -> T) -> T`
- `expect<T>(opt: Optional<T>, message: String) -> T`
- `map<T, U>(opt: Optional<T>, f: @pure (T) -> U) -> Optional<U>`
- `andThen<T, U>(opt: Optional<T>, f: @pure (T) -> Optional<U>) -> Optional<U>`
- `filter<T>(opt: Optional<T>, pred: @pure (T) -> Bool) -> Optional<T>`
- `orElse<T>(opt: Optional<T>, alt: Optional<T>) -> Optional<T>`
- `okOr<T, E>(opt: Optional<T>, err: E) -> Result<T, E>`

---

### 3.4 `std.result` (`@pure`)
Combinators for built-in `Result<T, E>` (`Ok(value: T) | Err(error: E)`):
- `isOk<T, E>(res: Result<T, E>) -> Bool`
- `isErr<T, E>(res: Result<T, E>) -> Bool`
- `unwrapOr<T, E>(res: Result<T, E>, fallback: T) -> T`
- `unwrapOrElse<T, E>(res: Result<T, E>, f: @pure (E) -> T) -> T`
- `expect<T, E>(res: Result<T, E>, message: String) -> T`
- `map<T, U, E>(res: Result<T, E>, f: @pure (T) -> U) -> Result<U, E>`
- `mapErr<T, E, F>(res: Result<T, E>, f: @pure (E) -> F) -> Result<T, F>`
- `andThen<T, U, E>(res: Result<T, E>, f: @pure (T) -> Result<U, E>) -> Result<U, E>`
- `orElse<T, E, F>(res: Result<T, E>, f: @pure (E) -> Result<T, F>) -> Result<T, F>`
- `ok<T, E>(res: Result<T, E>) -> Optional<T>`
- `err<T, E>(res: Result<T, E>) -> Optional<E>`

---

### 3.5 `std.cmp` (`@pure`)
- `public union Ordering = | Less | Equal | Greater`
- `compare<T: Comparable>(a: T, b: T) -> Ordering`
- `min<T: Comparable>(a: T, b: T) -> T`
- `max<T: Comparable>(a: T, b: T) -> T`
- `clamp<T: Comparable>(value: T, low: T, high: T) -> T` (traps if `low.compare(high) > 0`)

---

### 3.6 `std.collections`
Multi-file module (`array.lila`, `fixed_array.lila`, `map.lila`, `set.lila`, `deque.lila`, `algorithms.lila`) sharing `module std.collections`:

- **Typespec**:
  - `public typespec IndexedCollection = object { type Element; func count() -> Int; func get(index: Int) -> Element }`
- **`public object Array<T>`** (implements `IndexedCollection` with `type Element = T`):
  - Existing: `init()`, `count() -> Int`, `capacity() -> Int`, `isEmpty() -> Bool`, `get(index: Int) -> T`, `mutating func set(index: Int, value: T)`, `mutating func add(value: T)`, `mutating func remove(at: Int) -> T`, `mutating func clear()`
  - Added: `mutating func reserve(minCapacity: Int)`, `first() -> Optional<T>`, `last() -> Optional<T>`, `tryGet(index: Int) -> Optional<T>`, `mutating func pop() -> Optional<T>`, `mutating func insert(at: Int, value: T)`, `mutating func swap(i: Int, j: Int)`, `mutating func reverse()`, `slice(start: Int, end: Int) -> Array<T>`, `mutating func appendAll(other: Array<T>)`, `clone() -> Array<T>`
  - Factory: `@pure public func arrayWithCapacity<T>(capacity: Int) -> Array<T>`
- **`public object FixedArray<T, comptime N: Int>`** (implements `IndexedCollection` with `type Element = T`):
  - Existing: `count() -> Int`, `isEmpty() -> Bool`, `get(index: Int) -> T`, `mutating func set(index: Int, value: T)`
  - Added: `tryGet(index: Int) -> Optional<T>`, `first() -> Optional<T>`, `last() -> Optional<T>`, `toArray() -> Array<T>`
  - Factory: `@pure public func filledFixedArray<T, comptime N: Int>(value: T) -> FixedArray<T, N>`
- **`public struct Entry<K, V> { key: K, value: V }`** and **`public object Map<K: Hashable & Equatable, V>`** (open-addressing hash table with linear probing and tombstones):
  - `init()`, `count() -> Int`, `isEmpty() -> Bool`, `containsKey(key: K) -> Bool`, `get(key: K) -> Optional<V>`
  - `mutating func set(key: K, value: V) -> Optional<V>` (returns previous value if key existed)
  - `mutating func remove(key: K) -> Optional<V>`
  - `mutating func clear()`, `keys() -> Array<K>`, `values() -> Array<V>`, `entries() -> Array<Entry<K, V>>`
- **`public object Set<T: Hashable & Equatable>`**:
  - `init()`, `count() -> Int`, `isEmpty() -> Bool`, `contains(value: T) -> Bool`
  - `mutating func insert(value: T) -> Bool` (returns `true` if newly inserted), `mutating func remove(value: T) -> Bool`, `mutating func clear()`, `toArray() -> Array<T>`
  - `unionWith(other: Set<T>) -> Set<T>`, `intersectionWith(other: Set<T>) -> Set<T>`, `differenceWith(other: Set<T>) -> Set<T>`, `isSubsetOf(other: Set<T>) -> Bool`
- **`public object Deque<T>`** (growable circular buffer, implements `IndexedCollection`):
  - `init()`, `count() -> Int`, `isEmpty() -> Bool`, `get(index: Int) -> T`
  - `peekFront() -> Optional<T>`, `peekBack() -> Optional<T>`
  - `mutating func pushFront(value: T)`, `mutating func pushBack(value: T)`
  - `mutating func popFront() -> Optional<T>`, `mutating func popBack() -> Optional<T>`, `mutating func clear()`
- **Collection Algorithms & Helpers (`@pure`)**:
  - `public struct Pair<A, B> { first: A, second: B }`
  - `contains<T: Equatable>(items: Array<T>, target: T) -> Bool`
  - `indexOf<T: Equatable>(items: Array<T>, target: T) -> Optional<Int>`
  - `map<T, U>(items: Array<T>, f: @pure (T) -> U) -> Array<U>`
  - `filter<T>(items: Array<T>, pred: @pure (T) -> Bool) -> Array<T>`
  - `fold<T, Acc>(items: Array<T>, initial: Acc, combine: @pure (Acc, T) -> Acc) -> Acc`
  - `any<T>(items: Array<T>, pred: @pure (T) -> Bool) -> Bool`
  - `all<T>(items: Array<T>, pred: @pure (T) -> Bool) -> Bool`
  - `find<T>(items: Array<T>, pred: @pure (T) -> Bool) -> Optional<T>`
  - `countWhere<T>(items: Array<T>, pred: @pure (T) -> Bool) -> Int`
  - `sort<T: Comparable>(items: Array<T>) -> Array<T>`
  - `sortBy<T>(items: Array<T>, cmp: @pure (T, T) -> Int) -> Array<T>`
  - `binarySearch<T: Comparable>(sortedItems: Array<T>, target: T) -> Optional<Int>`
  - `zip<A, B>(a: Array<A>, b: Array<B>) -> Array<Pair<A, B>>`
  - `range(start: Int, end: Int) -> Array<Int>` (half-open `[start, end)`, returns empty if `start >= end`)

---

### 3.7 `std.string` (`@pure`)
Multi-file module (`string.lila`, `builder.lila`). All character indices and lengths operate on **Unicode scalar values** (`length`), while `byteLength` exposes UTF-8 byte count:
- `length(s: String) -> Int`, `byteLength(s: String) -> Int`, `isEmpty(s: String) -> Bool`
- `charAt(s: String, index: Int) -> Optional<String>`
- `slice(s: String, start: Int, end: Int) -> Optional<String>`
- `indexOf(s: String, needle: String) -> Optional<Int>`, `lastIndexOf(s: String, needle: String) -> Optional<Int>`
- `contains(s: String, needle: String) -> Bool`, `startsWith(s: String, prefix: String) -> Bool`, `endsWith(s: String, suffix: String) -> Bool`
- `trim(s: String) -> String`, `trimStart(s: String) -> String`, `trimEnd(s: String) -> String` (trims Unicode whitespace)
- `toLower(s: String) -> String`, `toUpper(s: String) -> String`
- `replace(s: String, from: String, to: String) -> String`, `repeat(s: String, count: Int) -> String`
- `split(s: String, sep: String) -> Array<String>`, `lines(s: String) -> Array<String>`, `chars(s: String) -> Array<String>`, `join(parts: Array<String>, sep: String) -> String`
- `public object StringBuilder`: `init()`, `count() -> Int`, `isEmpty() -> Bool`, `mutating func append(s: String)`, `mutating func appendLine(s: String)`, `func toString() -> String`, `mutating func clear()`

---

### 3.8 `std.convert` (`@pure`)
- `public union ParseError = | EmptyInput | InvalidFormat(input: String) | Overflow(input: String)`
- Formatting:
  - `toString<T>(value: T) -> String` (generic printable formatter backed by `__formatValue`)
  - `intToString(n: Int) -> String`
  - `uintToString(n: UInt64) -> String`
  - `floatToString(x: Float) -> String`
  - `boolToString(b: Bool) -> String`
- Parsing (trims surrounding ASCII whitespace where appropriate, handles minimum signed integer bounds cleanly):
  - `parseInt(s: String) -> Result<Int, ParseError>`
  - `parseInt32(s: String) -> Result<Int32, ParseError>`
  - `parseUInt64(s: String) -> Result<UInt64, ParseError>`
  - `parseFloat(s: String) -> Result<Float, ParseError>`
  - `parseBool(s: String) -> Result<Bool, ParseError>` (`"true"` / `"false"`)

---

### 3.9 `std.math` (`@pure`)
Multi-file module (`constants.lila`, `integer.lila`, `float.lila`):
- **Constants (`public let`)**: `PI`, `TAU`, `E`, `SQRT2`, `LN2` (all `Float`)
- **Integer & Generic**:
  - `abs<T: SignedInt>(x: T) -> T`
  - `absFloat<T: FloatingPoint>(x: T) -> T`
  - `sign<T: SignedInt>(x: T) -> T` (`-1`, `0`, `1`)
  - `rem<T: Integer>(a: T, b: T) -> T` (truncating remainder `a - (a / b) * b`; traps on `b == 0`)
  - `powInt(base: Int, exp: Int) -> Int` (traps if `exp < 0`)
  - `gcd(a: Int, b: Int) -> Int`, `lcm(a: Int, b: Int) -> Int`
- **Floating-Point (`Float` / `Float64`)**:
  - `sqrt`, `cbrt`, `pow(base: Float, exp: Float) -> Float`, `exp`, `log`, `log2`, `log10`
  - `floor`, `ceil`, `round`, `trunc`
  - `sin`, `cos`, `tan`, `asin`, `acos`, `atan`, `atan2(y: Float, x: Float) -> Float`, `hypot(x: Float, y: Float) -> Float`
  - `isNaN(x: Float) -> Bool`, `isInfinite(x: Float) -> Bool`, `isFinite(x: Float) -> Bool`

---

### 3.10 `std.io` (`@sideEffects(IO.Console)`)
*(Built-in `print` and `println` remain compiler-builtin prelude keywords.)*
- `write<T>(value: T) -> Void`
- `writeLine<T>(value: T) -> Void`
- `eprint<T>(value: T) -> Void` (writes to `stderr`)
- `eprintln<T>(value: T) -> Void` (writes to `stderr` with newline)
- `readLine() -> Optional<String>` (`None` on EOF)
- `flush() -> Void`

---

### 3.11 `std.fs` (`@sideEffects(IO.FileSystem)`)
- `public union FsError = | NotFound(path: String) | PermissionDenied(path: String) | AlreadyExists(path: String) | IsDirectory(path: String) | NotDirectory(path: String) | InvalidUtf8(path: String) | IoFailure(message: String)`
- `readText(path: String) -> Result<String, FsError>`
- `writeText(path: String, content: String) -> Result<Void, FsError>`
- `appendText(path: String, content: String) -> Result<Void, FsError>`
- `exists(path: String) -> Bool`, `isFile(path: String) -> Bool`, `isDir(path: String) -> Bool`
- `createDir(path: String) -> Result<Void, FsError>` (creates parent directories as needed)
- `removeFile(path: String) -> Result<Void, FsError>`, `removeDir(path: String) -> Result<Void, FsError>`
- `listDir(path: String) -> Result<Array<String>, FsError>`

---

### 3.12 `std.path` (`@pure`)
Pure POSIX-style path manipulation:
- `join(a: String, b: String) -> String`
- `dirname(p: String) -> String`
- `basename(p: String) -> String`
- `extension(p: String) -> Optional<String>` (extension without leading `.`)
- `stem(p: String) -> String`
- `isAbsolute(p: String) -> Bool`
- `normalize(p: String) -> String`

---

### 3.13 `std.env` (`@sideEffects(Environment)`)
- `args() -> Array<String>`
- `get(key: String) -> Optional<String>`
- `currentDir() -> Result<String, std.fs.FsError>`

---

### 3.14 `std.time`
- Pure value objects (`@sideEffects(none)` / `@pure`):
  - `public object Duration implements Comparable, Equatable`:
    - `asNanoseconds() -> Int64`, `asMilliseconds() -> Int64`, `asSeconds() -> Float`
    - `compare(other: Duration) -> Int`
    - `operator +(a: Duration, b: Duration) -> Duration`, `operator -(a: Duration, b: Duration) -> Duration`
  - Factories: `@pure public func durationFromNanoseconds(ns: Int64) -> Duration`, `durationFromMilliseconds(ms: Int64) -> Duration`, `durationFromSeconds(s: Float) -> Duration`
  - `public object Instant implements Comparable, Equatable`:
    - `elapsedSince(earlier: Instant) -> Duration`
    - `compare(other: Instant) -> Int`
- Effectful functions (`@sideEffects(Time)`):
  - `monotonicNow() -> Instant`
  - `unixTimestampMs() -> Int64`
  - `sleep(duration: Duration) -> Void`

---

### 3.15 `std.random`
- Pure deterministic PRNG:
  - `public object Rng`:
    - `public func init(seed: UInt64)`
    - `public mutating func nextUInt64() -> UInt64`
    - `public mutating func nextInt(min: Int, max: Int) -> Int` (inclusive `[min, max]`, traps if `min > max`)
    - `public mutating func nextFloat() -> Float` (half-open `[0.0, 1.0)`)
    - `public mutating func nextBool() -> Bool`
- System randomness (`@sideEffects(Random)`):
  - `seed() -> UInt64`
  - `nextInt(min: Int, max: Int) -> Int`
  - `nextFloat() -> Float`
  - `nextBool() -> Bool`

---

### 3.16 `std.threads`
Migrated from `LiThreads.lila`:
- `public func launch<R>(takes comptime function: single ptr @sideEffects(IO, Environment, Time, Random) Invocation<R>) -> single ptr LiThreadHandle<R>`
- `public func join<R>(takes handle: single ptr LiThreadHandle<R>) -> R`

---

## 4. Runtime Intrinsic Surface (`__*`)

Only standard-library modules (`LilaModuleNode.isStdlib == true`) may reference `__Buffer<T>` or invoke `__*` intrinsics. Every intrinsic maps 1:1 to a dedicated `IRIntrinsic` executed identically by `LilaVM`, `LilaInterpreter`, `LilaVMComptimeEvaluator`, and `LilaComptimeEvaluator` (with effectful intrinsics rejected in `comptime` contexts):
- **Buffer & Formatting (`@pure`)**: `__bufAlloc`, `__bufLen`, `__bufGet`, `__bufSet`, `__bufClear`, `__trap`, `__formatValue`, `__builtinCompare`, `__builtinHash`
- **String (`@pure`)**: `__strLen`, `__strByteLen`, `__strCharAt`, `__strSlice`, `__strCodePointAt`, `__strFromCodePoint`, `__strIndexOf`, `__strLastIndexOf`, `__strToLower`, `__strToUpper`, `__strTrim`, `__strTrimStart`, `__strTrimEnd`, `__floatToString`, `__parseFloatValid`, `__parseFloatValue`
- **Math (`@pure`)**: `__mathSqrt`, `__mathCbrt`, `__mathPow`, `__mathExp`, `__mathLn`, `__mathLog2`, `__mathLog10`, `__mathFloor`, `__mathCeil`, `__mathRound`, `__mathTrunc`, `__mathFmod`, `__mathSin`, `__mathCos`, `__mathTan`, `__mathAsin`, `__mathAcos`, `__mathAtan`, `__mathAtan2`, `__mathHypot`, `__mathIsNaN`, `__mathIsInfinite`, `__mathIsFinite`
- **Deterministic PRNG (`@pure`)**: `__rngNext`, `__rngMix`, `__rngToUnitFloat`
- **System (runtime-only)**: `__ioWrite`, `__ioWriteLine`, `__ioWriteErr`, `__ioWriteErrLine`, `__ioReadLine`, `__ioFlush`, `__fsReadText`, `__fsWriteText`, `__fsAppendText`, `__fsExists`, `__fsIsFile`, `__fsIsDir`, `__fsCreateDirAll`, `__fsRemoveFile`, `__fsRemoveDir`, `__fsListDir`, `__envArgs`, `__envGet`, `__envSet`, `__envUnset`, `__envCwd`, `__envSetCwd`, `__timeMonotonicNanos`, `__timeNowUnixNanos`, `__timeSleepMillis`, `__randUInt64`, `__executeInvocation`, `__spawnUnchecked`, `__joinThread`

---

## 5. Recommended Future Features (Non-Module Language Gaps)

1. **`Iterable` / `Iterator` Protocol & Generalized `for..in`**:
   - *Current gap*: `for x in coll` is hardcoded to collections exposing `count() -> Int` and `get(index: Int) -> T`. That works for `Array`, `FixedArray`, and `Deque`, but excludes `Map`, `Set`, lazy ranges, and string scalar/byte streams without materializing a temporary `Array`.
   - *Recommendation*: Introduce a `typespec Iterator = object { type Item; mutating func next() -> Optional<Item> }` and `typespec Iterable = object { type Iter: Iterator; func iter() -> Iter }`, and desugar `for x in coll` to iterator polling (keeping indexed fast-paths for contiguous buffers).
2. **Borrowed Immutable & Mutable Views (`Slice<T>`, `StrView`, Borrowed Parameters)**:
   - *Current gap*: Passing `Array<T>`, `Map<K, V>`, or `Set<T>` by value to algorithms like `std.collections.map(items, f)` or `std.collections.sort(items)` logically copies the container unless callers pass `local ptr` explicitly.
   - *Recommendation*: Add lightweight borrowed view types (`Slice<T>`, `MutSlice<T>`, `StrView`) and/or ergonomic read-only borrowed parameter passing (`borrow` / implicit `local ptr` inference at call sites) so collection algorithms and string slicing operate in $O(1)$ without extra allocations.
3. **`UInt8` / `Int8` and Binary Byte Buffers (`Bytes`)**:
   - *Current gap*: LILA omits 8-bit integers (`Int8`, `UInt8`), limiting `std.fs` and `std.io` to UTF-8 `String`s and preventing clean binary file I/O, compression, hashing, cryptography, and `IO.Network` sockets.
   - *Recommendation*: Add `UInt8` / `Int8` primitives, a `std.bytes.Bytes` container, binary `std.fs.readBytes` / `writeBytes`, and a Unicode scalar `Char` type so `std.string.chars` doesn't allocate 1-char `String`s.
4. **Modulo (`%`), Bitwise Operators, and Explicit Wrapping Arithmetic**:
   - *Current gap*: LILA has no `%`, `&`, `|`, `^`, `~`, `<<`, `>>`, and integer arithmetic always traps on overflow. While overflow trapping is ideal as the default, bit-level algorithms (`Map`/`Set` hashing, `Rng`, bitsets, checksums) cannot be written in pure LILA without intrinsics.
   - *Recommendation*: Add `%`, bitwise operators on `Integer`, and explicit wrapping/saturating methods or operators (e.g., `wrappingAdd`, `wrappingMul`).
5. **Closures / Lambdas (or Capture-Explicit Anonymous Functions)**:
   - *Current gap*: Higher-order helpers (`std.collections.filter`, `std.optional.map`, `std.result.andThen`) require declaring a named function or a `where` helper, and cannot capture local context (e.g., filtering an array against a local threshold variable).
   - *Recommendation*: Introduce anonymous function expressions `|x| ...` or `func(x) => ...`, ideally with explicit capture lists or `@pure` value-capture semantics that preserve LILA's pointer/isolation safety and `comptime` compatibility.
6. **Multiple Initializers, Static Type Methods/Constants & Default Arguments**:
   - *Current gap*: An `object` can have at most one `func init` and has no static methods or static constants. This forces factory functions (`arrayWithCapacity`, `filledFixedArray`, `durationFromMilliseconds`) and prevents `Int32.max`, `Float64.nan`, `Array.withCapacity(16)`, or `Duration.fromSeconds(5)`.
   - *Recommendation*: Allow named constructors or static methods/constants on `struct`/`object`/`union`, plus optional default parameter values (`func slice(start: Int := 0, ...)`).
7. **String Interpolation & `Display` / `Formattable` Typespec**:
   - *Current gap*: Formatting strings requires `++` chains and `std.convert.toString(...)`, and `print`/`println` use hardcoded compiler formatting rules that user types cannot customize.
   - *Recommendation*: Add a `Formattable` typespec (e.g., `func format() -> String`) honored by `print`/`println`/`std.convert.toString` and string interpolation (`"x = \(x)"`).

---

## 6. String Architecture: Free Functions (`std.string`) vs. Object-Based `String`

In v1, `String` remains a built-in primitive value type while string operations live as `@pure` module functions in `std.string` (`std.string.split(s, ",")`, `std.string.trim(s)`). An alternative long-term design is making `String` an `object` (similar to `Array<T>`) where operations are methods (`s.trim().split(",")`).

### Pros of Object-Based `String`
1. **Method-Chaining Ergonomics & Discoverability**: `s.trim().toLower().startsWith("ok")` reads left-to-right without nesting calls or importing `std.string` separately, and IDEs/autocomplete can surface every string capability directly on a `String` value.
2. **Unified Language Model**: `Array<T>`, `Map<K, V>`, `Set<T>`, and `StringBuilder` are already `object`s. Making `String` an `object` removes the asymmetry where `[1, 2].count()` is a method while `std.string.length(s)` is a free function.
3. **Cleaner `typespec` Conformances & Encapsulation**: `object String` can explicitly declare `implements Equatable, Comparable, Hashable, IndexedCollection` and hide internal UTF-8 storage, cached scalar counts, or future small-string optimizations behind `isolated`/`private` fields.

### Cons of Object-Based `String`
1. **Monolithic Single-Declaration Constraint**: Because LILA intentionally forbids external extensions ([LANGUAGE_REFERENCE.md](../docs/LANGUAGE_REFERENCE.md#L646)), *every* method on `String` would have to live inside one `object String { ... }` block. Specialized helpers (case folding, splitting, regex/pattern matching, parsing) could not easily be added in separate submodules without falling back to free functions anyway.
2. **Tight Compiler/Stdlib Coupling**: Unlike `Array<T>`, `String` appears in `compileError("...")`, `reflect.name(T) -> String`, `reflect.*` descriptors, module-constant `comptime` folding, and error messages. Promoting `String` to a stdlib `object` couples core compiler diagnostics and reflection directly to the stdlib's `String` layout.
3. **Copy-Cost & Mutability Trap**: Under LILA's strict value semantics, passing `String` into methods/functions copies its fields unless immutable buffer sharing is implemented. Making `String` an `object` with `mutating` methods also blurs the line with `StringBuilder`, whereas keeping `String` an immutable primitive and `StringBuilder` a mutable `object` makes performance costs explicit.

### What Would Be Required to Move to Object-Based `String`
1. **Byte Storage & Copy-Free Immutable Buffer**: Introduce `UInt8` (or a compiler-managed immutable UTF-8 byte buffer `__Bytes`) so `object String` stores valid UTF-8 directly rather than `Array<UInt8>` indirection, and share immutable buffers safely (without breaking `isolated` exclusivity) so copying a `String` is $O(1)$.
2. **Compiler Literal & Operator Wiring**: Desugar `"..."` literals to `std.string.String` (just as `[...]` desugars to `std.collections.Array`), support `String` in `std.prelude` unconditionally, preserve `comptime` `String` generic arguments (`comptime tag: String`), and wire `++`, `==`, `!=`, `.compare`, `.hash`, `print`/`println`, and `reflect.*` to `object String`.
3. **Core-vs-Companion Split**: Keep only fundamental intrinsic operations on `object String` (`byteLength`, `length`, `isEmpty`, `slice`, `contains`, `startsWith`, `endsWith`, `trim`, `split`, `toLower`, `toUpper`, `chars`) while keeping `StringBuilder`, numeric parsing (`std.convert`), and formatting as companion modules.

---

## 7. Other Language Shortcomings & Suggestions for Improvement

Observations surfaced while designing and building the standard library:

1. **No Compile-Time Definite-Return Analysis**: Reaching the end of a non-`Void` function without executing `return` is currently caught only at runtime. Adding static definite-return analysis (just as `init` already enforces definite field initialization) would catch missing returns at compile time across all branches and `match` arms.
2. **`print` and `println` Are Parser Keywords, Not Regular Functions**: Because `print` and `println` are hard-coded in `LilaLexicon.keywords` and `LilaStmt.builtInCall`, they cannot be qualified (`std.io.println`), shadowed cleanly, or passed as `@sideEffects(IO.Console) (String) -> Void` first-class function values. Turning them into regular `std.prelude` functions (backed by a generic printable intrinsic or `Formattable` typespec) would simplify the grammar and make I/O uniform.
3. **No `else if` Syntax**: Multi-branch condition chains (common in `std.convert`, `std.path`, `std.fs` error mapping, and `std.collections` binary search) require nested `else { if ... { } else { ... } }`, adding extra indentation. Allowing `else if cond { ... }` as sugar would markedly improve readability.
4. **No Generic Function Aliases**: `alias` supports parameterized types (`alias PairOf<T> = Pair<T, T>`) and non-generic functions, but cannot alias a generic function—limiting clean re-export/renaming of generic utilities outside `public open { ... }`.
5. **No `union` Methods**: Algebraic unions (`Optional<T>`, `Result<T, E>`, `Ordering`) cannot declare methods or operators inline. Allowing read-only methods on `union`s would enable `opt.unwrapOr(0)` and `res.isOk()` directly while preserving LILA's single-declaration completeness guarantee.
6. **Large Value-Copy Overhead Without Read-Only Borrows**: Pure algorithms like `std.collections.map(items, f)` or `std.collections.contains(items, x)` accept `items: Array<T>` by value, copying the backing buffer when `items` is large. Adding lightweight read-only borrow parameters (or automatic copy-free borrowing for non-mutating parameters) would preserve value semantics conceptually while avoiding hidden $O(n)$ copies.
7. **Limited `match` Ergonomics (Statement-Only & No Guards)**: `match` cannot be used as an expression (`let x := match opt { ... }`) and lacks literal/boolean guards (`Some(v) if v > 0 => ...`), forcing verbose temporary `var` declarations or nested `if`s.
