# C Codegen Stages 3a, 3b, and 4 Implementation Report

**Date:** 2026-12-22
**Status:** Complete (all stages 0b, 1, 2a, 2b, 3a, 3b, and 4 implemented and verified)

## Summary of Changes

### 1. `std.collections` In-Place Buffer Cleanup
- Converted value-returning `__bufSet`/`__bufClear` self-copies to in-place `__bufSetMut`/`__bufClearMut` in:
  - `LilaStandardLibrary/std/collections/set.lila` (4 sites)
  - `LilaStandardLibrary/std/collections/map.lila` (5 sites)
  - `LilaStandardLibrary/std/collections/deque.lila` (6 sites)
- Verified with `LilaStandardLibraryTests` (7/7 passed).

### 2. C11 + POSIX + pthreads Runtime (`Runtime/C/lila_runtime.{h,c}`)
- Added `#define _POSIX_C_SOURCE 200809L` and POSIX/pthread headers.
- **Stage 3a (`__Buffer<T>`, Unicode strings, math, PRNG, `readLine`):**
  - Full atomic-RC + COW `LilaBuffer` with immortal empty singleton (`LILA_RC_IMMORTAL`), `elem_retain_fn`, sparse `init_flags`, `ensure_unique`, `len`, `get_ptr`, `at_mut_ptr`, `set_mut`/`set_val`, `clear_mut`/`clear_val`, `swap`, `resize`, `take`, `shift_right`, `shift_left`, `mut_dup`, `format_window`, and `eq_window`.
  - All 14 Unicode-scalar string operations (`str_len`, `str_byte_len`, `str_validate_utf8_range`, `str_byte_slice`, `str_char_at`, `str_slice`, `str_code_point_at`, `str_from_code_point`, `str_index_of`, `str_last_index_of`, `str_to_lower`, `str_to_upper`, `str_trim`, `str_trim_start`, `str_trim_end`) plus `lila_str_eq_range` and strict RFC 3629 `lila_utf8_validate`.
  - Strict `lila_parse_float_valid`/`value`, all 24 `double` math wrappers, SplitMix64 `lila_rng_*`, and `getline`-backed `lila_io_read_line`.
- **Stage 3b (POSIX host OS):**
  - `std.fs` (`read_text`, `write_text`, `append_text`, `exists`, `is_file`, `is_dir`, `remove_file`, recursive `remove_dir`, `create_dir_all`, sorted `list_dir`) mapped to `LilaFsErrorCode` (`0..6`).
  - Mutex-serialized `std.env` (`get`, `set`, `unset`, `args` from `argv[1..<argc]`, `cwd`, `set_cwd`).
  - `std.time` (`now_unix_nanos`, `monotonic_nanos`, `sleep_millis` with `EINTR` loop and negative trap) and `std.random` (`/dev/urandom`-backed `lila_rand_u64`).
- **Stage 4 (1:1 pthreads concurrency):**
  - `lila_globals_lock()`/`unlock()` for thread-safe global reads/writes.
  - `LilaSyncHeader` with atomic RC, `PTHREAD_MUTEX_RECURSIVE` `monitor`, and `fields_lock`.
  - `LilaInvocation` (mutex-guarded one-shot execution + unconsumed payload drop) and `LilaThreadHandle` (`pthread_create`/`pthread_join` + detached orphan-result cleanup).
  - `std.channels` (`OneShot`, SPSC `Bounded`/`Rendezvous`, MPSC `Bounded`/`Rendezvous`) with ring buffer, FIFO sender/receiver waiter queues, per-waiter condition variables, and FIFO unread-payload draining outside the channel lock on receiver close.

### 3. C Backend (`Sources/LilaCompiler/LilaCBackend*.swift`)
- `LilaCBackend.swift`: passes `invocationFuncIDs` to `CTypeAndHelperEmitter` and links with `-pthread`.
- `CManglingAndTypes.swift`:
  - Fixed nominal mangling collision by changing prefixes from `s`/`o`/`u` to `st`/`ob`/`un` (resolving `u8` collision between `UInt8` and `unionType(8)`).
  - Added `nonComptimeSyncObjectIDs`, `isCManagedRC`, `isInvocationOrThreadHandle`, `bufferFmtElemTypes`/`bufferEqElemTypes`, `retainVoidTypes`, and `LilaChannelEndpoint*` typing for `.channelHandle`.
  - Added `isPassedByConstPtr(_:)` so `.borrowReadOnly` non-pointer/non-ref parameters are passed by pointer in direct C calls.
- `CTypeAndHelperEmitter.swift`:
  - Emits `lila_sync_<oid>` structs and `lila_sync_drop_<oid>` finalizers (passing `&v` to synchronized `deinit`).
  - Emits `lila_retain_void_*`, `lila_fmt_void_*`, `lila_eq_void_*`, and lifecycle helpers for `syncObjectType`, `channelHandle`, `invocation`, and `threadHandle`.
  - Extends `emitEqBody` and `emitFmtBody` for `Array`, `FixedArray`, `Slice`, `MutSlice`, and `StringSlice` using `IRLayoutTable` numeric roles.
  - Emits monomorphized `LilaInvPayload_<funcID>`, `lila_inv_run_<funcID>` (dropping borrowed args after return), and `lila_inv_drop_unconsumed_<funcID>`.
  - Updates `functionSignature` (and `emitInvocationHelpers`) to pass `.borrowReadOnly` non-pointer/non-ref parameters by pointer while keeping `thunkSignature` uniform by value.
- `CIntrinsicEmitter.swift` (new): exhaustive dispatch for all 78 `IRIntrinsic` cases (zero `default:`, zero `unsupportedIntrinsic`), handling both pointer-arg and value-arg forms of `bufSet` and materializing stdlib unions/tuples directly from `IRLayoutTable` metadata.
- `CFunctionEmitter.swift`:
  - Delegates `.intrinsic` to `CIntrinsicEmitter`.
  - Protects globals with `lila_globals_lock()`/`unlock()`.
  - Implements `.constructSyncObject`, `.lockMonitor`, `.unlockMonitor`, `.createInvocation`, and `syncObject` `getField`/`refField`.
  - Passes `.borrowReadOnly` parameters by pointer in `emitCallDirect` / `emitClosureThunk`, forwards `paramPtrExpr` in `refLocal`, and tracks per-block `blockPtrExpr` for `loadRef`/`derefPointer`.

### 4. Key Bugs Caught & Fixed During Verification
1. **Nominal mangling collision (`u8`):** `uint8` and `unionType(8)` collided on `lila_fmt_u8`; fixed with `st`/`ob`/`un` prefixes.
2. **Const-discard warning on `bufGet`:** Removed `const` from cast in `CIntrinsicEmitter` `.bufGet`.
3. **Synchronized `deinit` self indirection:** Passed `&v` instead of `v` in `emitSyncDropHelpers`.
4. **Dangling `self`-field borrow in `@lifetime(self)` methods (`Array.asSlice()`):** `asSlice()` previously took `self` by value and returned `&r0.f0` from its own stack frame after `lila_release_ob4(&r0)` nulled it. Fixed by passing `.borrowReadOnly` non-pointer/non-ref parameters by pointer in `LilaCBackend`, preserving live caller addresses across direct calls.

### 5. Tests Added (`Tests/LilaCBackendTests.swift`)
- `testStage3aCollectionsCOWAndReverseDrop` (plus UTF-8 mid-scalar boundary trap)
- `testStage3aStringsMathConvertRngAndReadLine`
- `testStage3bFsEnvTimeAndRandom`
- `testStage4SynchronizedObjectReentrantAndMultiThread`
- `testStage4ThreadsInvocationsAndOrphanCleanup`
- `testStage4ChannelsOneShotSpscAndMpsc`

## Verification Results
- `cc -std=c11 -Wall -Wextra -Werror -pthread -c Runtime/C/lila_runtime.c -o /dev/null`: **0 warnings**
- `swift build --package-path /home/loa/Src/Lila --build-tests`: **0 warnings, 0 errors**
- `swift test --package-path /home/loa/Src/Lila --filter LilaCBackendTests`: **21/21 passed (0 failures)**
- Full debug `swift test --package-path /home/loa/Src/Lila`: **793/793 passed (0 failures, 292.369s)**
