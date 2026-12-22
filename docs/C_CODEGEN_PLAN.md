# LILA C Code Generation Plan

> **Implementation Status:** All planned stages (**0b, 1, 2a, 2b, 3a, 3b, and 4**) are **implemented and verified** (`Runtime/C/lila_runtime.{h,c}`, `Sources/LilaCompiler/LilaCBackend.swift`, `Sources/LilaCompiler/LilaCBackend/*.swift`, `lila emit-c` / `lila build` in `Sources/LilaCLI/main.swift`, `std.collections` in-place buffer mutations, and 21 differential/concurrency tests in `Tests/LilaCBackendTests.swift`).

This document is the living implementation plan for LILA's C backend ([ROADMAP.md](ROADMAP.md) item **3a: Transpilation to C**). It targets **C11** compiled with the host C compiler (`cc`, defaulting to host `gcc`/`clang`, overrideable via `--cc` or `CC`).

Related specifications:

- [IR_ABI.md](language/IR_ABI.md) — IR-owned value types, ABI layout rules, drop/deinit ABI, monitor unwind contract, and verifier checks.
- [POINTERS_AND_OWNERSHIP.md](language/POINTERS_AND_OWNERSHIP.md) — pointer taxonomy, `take` transfers, conversions, and eligibility rules.
- [BORROWING_AND_LIFETIMES.md](language/BORROWING_AND_LIFETIMES.md) — automatic read-only parameter borrows, explicit `view`/`mut` borrows, and `@lifetime(...)`.
- [ISOLATED_OBJECTS.md](language/ISOLATED_OBJECTS.md) — `isolated object`, per-instance `RegionHeap`, and `link T` (`multiple mut ptr T`) confinement.
- [STANDARD_LIBRARY.md](language/STANDARD_LIBRARY.md) — stdlib modules and typed intrinsic result boundaries.
- [ROADMAP.md](ROADMAP.md) — backlog items referenced by this plan (macros, FFI/backend stdlib, `print()` rework, LLVM backend).

---

## 1. Step 0 Audit Status (Complete vs. Remaining C-Backend Gaps)

### Already Complete (as of commit `664f3da`)

The pre-backend IR and intrinsic boundary cleanup is already complete (see `Reports/ir_residual_debt_2026-12-22.md` and [IR_ABI.md](language/IR_ABI.md)):

- **Self-contained `IRModule` & `IRLayoutTable`** ([LilaIR.swift](../Sources/LilaCompiler/LilaIR.swift), [IRValueTypes.swift](../Sources/LilaCompiler/IRValueTypes.swift)):
  - Exact `IRType` with `.any` removed across IR, layout metadata, and `IRVerifier`.
  - Deterministic ABI sizing, alignment, field offsets, union tag/payload layout, and ordered method tables (`methodID` numeric indices).
  - IR-owned special-layout classification (`specialKind` + numeric `fieldRoles`/`variantRoles`) for `Range`, `ClosedRange`, `Array`, `FixedArray`, `Slice`, `MutSlice`, `StringSlice`, channel endpoints, `Optional`, `Result`, `FsError`, channel result unions, and reflection unions.
  - Per-element buffer storage drop contract (`IRBufferLayout` / `IRBufferDropStrategy`).
  - Indirect cleanup ABI (`T_deinit(T*)` / `T_drop(T*)`), `IRDropRecord`, `IRDestructorRecord`, synthesized union drop functions, `IRMonitorUnwindContract`, and `IRParam.passMode` / `IRParam.requiresReference`.
- **Typed stdlib intrinsic boundary** ([LilaIntrinsicMetadata.swift](../Sources/LilaCompiler/LilaIntrinsicMetadata.swift), [LilaStdlibIntrinsics.swift](../Sources/LilaCompiler/LilaStdlibIntrinsics.swift)):
  - Replaced positional `["ok", ...]` envelopes with `IntrinsicTypedResultContract`, numeric `LilaFsErrorCode` variant tags matching `std.fs.FsError`, and `IRIntrinsic.scalarIntrinsicTable`.

### Remaining C-Specific Gaps Hidden by LilaVM

LilaVM relies on Swift ARC, Swift `Array` COW semantics, and tagged `VMValue` registers. The following gaps do not break the VM but must be handled explicitly by the C backend:

1. **ARC-managed heap types report `typeNeedsDrop == false`:** In [LilaIR.swift](../Sources/LilaCompiler/LilaIR.swift), `IRLayoutTable.typeNeedsDrop` returns `false` for `String`, `multiple const ptr`, `syncObjectType`, `captureCell`, and trivial `__Buffer<T>` (e.g., `Array<Int64>`). The IR therefore emits no `dropValue`/`dropIfLive` or retain/release ops for them—C codegen must manage their lifetimes explicitly.
2. **`IRInst.copy` is ambiguous:** The IR uses `copy` for trivial scalar copies, ownership moves, and copies of heap-backed values (`String`, `__Buffer<T>`, `multiple const ptr`, closures).
3. **Comptime-only artifacts remain in `IRModule`:** Functions marked `isComptimeOnly`, plus comptime-only instructions/types (`.compileError`, `.reflect`, `.reflectMethod`, `.reflectDescriptor`, `.invocationInfo`), are still present in the module and must be skipped by C emission.
4. **Zero-sized types (ZSTs):** `IRType.void`, empty structs, and unit union variants cannot be emitted as bare C `void` locals/fields or ISO C empty `struct {}`. They must be normalized to a 1-byte `LilaUnit` placeholder where storage is required (and omitted for `Void` params/returns/registers).
5. **`IRConst.uninitialized`:** Emitted during object construction before `fn init` populates fields; must lower to zero-initialization `(T){0}` in C, and initial stores must not attempt to drop uninitialized storage.
6. **`IRInst.intrinsic` carries `IRTypeDescriptor`:** `typeArgs` currently stores `[IRTypeDescriptor]` rather than lowered `[IRType]`, forcing backends to re-lower descriptors (see Section 5).

---

## 2. Approved Design Decisions

| Area | Decision |
| --- | --- |
| **Memory reclamation for ARC-managed types** (`String`, `__Buffer<T>`, `multiple const ptr`, `syncObject`, `captureCell`, closures) | Design refcounted C runtime layouts in Step 0b/1; wire full atomic `retain`/`release` (and finalized buffer copy semantics) in Step 2 so Step 1 stays minimal and cleanly testable. |
| **`isolated object` region reclamation** | Arena-only reclamation on `isolated object` drop in Step 2a, followed by a shadow-root stack + generated trace hooks for per-region mark-and-sweep GC in Step 2b (matching `Tests/LilaVMRegionGCTests.swift`). |
| **Trap / panic behavior (v1)** | Print diagnostic message to `stderr` and terminate via `exit(1)` (abort semantics; OS reclaims process memory/locks). `IRMonitorUnwindContract` remains available if unwinding traps or worker-thread diagnostic propagation are added later. |
| **CLI & runtime packaging** | Expose `lila emit-c` and `lila build [-o <out>] [--cc=<compiler>]` on `LilaCLI`. Bundle `lila_runtime.h` and `lila_runtime.c` inside the repository (e.g., `Runtime/C/` or a SwiftPM resource bundle) so `lila build` and `swift test` work from any working directory. |
| **Default host C compiler** | Use `cc` (overrideable via `--cc` / `CC`). On Linux hosts with GCC (e.g., GCC 15.2) and no `clang`, everything must compile cleanly under standard C11 with `-Wall -Wextra` and zero warnings. |

---

## 3. Phased Implementation Plan

### Step 0b — C Backend Architecture & Runtime ABI Contract

- Define `lila_runtime.h` / `lila_runtime.c` layout primitives:
  - `LilaUnit` (1-byte ZST placeholder)
  - `LilaString` (refcounted UTF-8 byte buffer with byte length and NUL terminator)
  - `LilaBuffer` (refcounted storage + capacity + optional/sparse `init_flags` bitmap, layout designed to support either eager clone or COW depending on Section 4)
  - `LilaClosure` (fat `{ fn_ptr, env_ptr }` closure representation)
  - `LilaSingleBox` / `LilaRcBox` (unique heap allocation vs atomic refcounted box; plan conversion path for `single -> multiple const`)
  - `LilaRegion` (chunked region allocator compatible with future mark-and-sweep slot metadata)
  - `LilaSyncBox` (atomic RC + `pthread_mutex_t` configured `PTHREAD_MUTEX_RECURSIVE`)
- Define deterministic, collision-free C identifier mangling for nominal types, functions, globals, methods, and locals.
- Wire `LilaCBackend` module/target and `LilaCLI` subcommands (`lila emit-c`, `lila build [-o <out>] [--cc=<compiler>]`).
- **Gate before Step 3a:** Complete the **Buffer COW Investigation** (Section 4) before finalizing `__Buffer<T>` copy semantics.

### Step 1 — Minimal Core C Codegen + Differential Test Harness

Get an end-to-end `LilaIR -> C -> cc` pipeline working on core language features with differential verification against `LilaVM`:

- **Types & layouts:** Emit topologically ordered C `typedef struct` and tagged `union` definitions from `IRLayoutTable` (skipping `isComptimeOnly` functions/types/instructions), normalizing ZSTs to `LilaUnit` and lowering `IRConst.uninitialized` to `(T){0}`.
- **Control flow & calls:** Lower CFG basic blocks to flat C with `bb_N:` labels and `goto`, local register variables, direct calls, and parameter passing honoring `IRParam.passMode` and `requiresReference`.
- **Closures & cells:** Emit `allocCell`, `loadCell`, `storeCell`, `makeClosure`, `loadCapture`, and `callIndirect` (including auto-deref of pointer-to-closure values) using fat `{ fn_ptr, env_ptr }` pointers plus trampolines for non-capturing functions.
- **In-place references (`Ref<T>`):** Lower `refLocal`, `refGlobal`, `refCell`, `refPointer`, `refField` (with static `autoDerefPointer` resolution from `IRType`), `loadRef`, `storeRef`, and `swapRef` directly to C pointers `T*`.
- **Globals & entry lifecycle:** Emit global initializers executed in `module.globalInitOrder` before `main()`, respecting `initGroupID` (grouped destructuring initializers run once) and per-global moved flags (`takeGlobal` / `markGlobalMoved`). Map `main()`'s `Int32` / `Int64` (checked) / `Void` return value to process exit code.
- **Checked arithmetic, shifts, and conversions (full VM parity):**
  - Signed/unsigned `+`, `-`, `*` via `__builtin_{add,sub,mul}_overflow` (or portable inline helpers).
  - Unary `-` overflow trap on `INT{8,16,32,64}_MIN`.
  - Signed `div` / `mod` trap on divisor `0` **and** `INT_MIN / -1`, `INT_MIN % -1` (avoiding `SIGFPE`).
  - **Float division-by-zero trap** (`r == 0.0` for `Float32`/`Float64`), matching [VMIntrinsicsAndArithmetic.swift](../Sources/LilaCompiler/LilaVM/VMIntrinsicsAndArithmetic.swift).
  - Strict shift bounds trap unless `0 <= rhs < bitWidth`, and **unsigned logical right shift** even on signed integers.
  - Checked `numericConvert`: int narrowing/sign overflow, float-to-int `NaN`/`Inf`/out-of-range after truncating toward zero, and finite `Float64` overflowing to `Inf` in `Float32`.
- **Minimal runtime & synthesized helpers:**
  - `lila_panic(const char* msg)` printing to `stderr` and calling `exit(1)`.
  - Minimal `__ioWrite` / `__ioWriteLine`.
  - Compiler-synthesized monomorphized `lila_fmt_<T>` and `lila_eq_<T>` helpers driven by `IRLayoutTable`'s `specialKind`, `fieldRoles`, and `variantRoles` for primitives, strings, structs, tuples, and unions so `println` and `assertEq` work in core tests.
- **Differential test harness (`Tests/`):** Compile LILA programs to C and native binaries via `cc`, run both `LilaVM` and the compiled binary, and assert identical stdout, exit code, and trap/non-zero behavior.

### Step 2a — Ownership, Pointers, `deinit` & Arena Regions

- `single (const | mut) ptr` heap allocation, `dropValue` / `dropIfLive`, indirect `T_deinit(T*)` followed by reverse-order field drops, and synthesized union `T_drop(T*)`.
- `view` / `mut` borrows lowered to plain C pointers.
- `multiple const ptr` with atomic refcounting and `convertPointer` (`single -> multiple const`).
- Atomic refcounting (`retain`/`release`) for `String`, `captureCell`, `closure` environments, and finalized `__Buffer<T>` lifecycle.
- `isolated object` + `LilaRegion` chunked arena: `pushRegion` / `popRegion`, `allocPointer(.multiple(true))`, `convertPointer(.single(true) -> .multiple(true))`, and teardown order `deinit` -> reverse fields -> `disposeRegion`.

### Step 2b — Per-Region Mark-and-Sweep GC

- Emit a lightweight shadow root stack **only** inside `isolated object` methods and their `where` helpers (since `link T` is statically confined there).
- Generate per-type `trace` functions from `IRLayoutTable`.
- Trigger mark-and-sweep collection per `LilaRegion` at allocation threshold (matching `regionGCAllocationThreshold` and `Tests/LilaVMRegionGCTests.swift`).

### Step 3a — Core Stdlib Intrinsics

- **`__Buffer<T>`:** `bufAlloc`, `bufGet`, `bufSet`, `bufSetMut`, `bufClear`, `bufClearMut`, `bufLen`, `bufAt`, `bufAtMut`, `bufSwap`, `bufResize`, `bufTake`, `bufShiftLeft`, `bufShiftRight`, `bufMutDup`, `bufEmpty`.
  - Track sparse initialization (`skipsUninitializedSlots == true`).
  - Implement `IRBufferDropStrategy` (`.none` no-op vs `.traverseElements` reverse traversal skipping uninitialized slots).
  - Implement finalized buffer copy semantics decided by the Section 4 investigation.
- **Strings:** Unicode-scalar semantics for `__strLen`, `__strCharAt`, `__strSlice`, `__strCodePointAt`, `__strFromCodePoint`, `__strIndexOf`, `__strLastIndexOf`, `__strToLower`, `__strToUpper`, `__strTrim`, `__strTrimStart`, `__strTrimEnd`; UTF-8 byte length and scalar-boundary validation for `__strByteLen`, `__strValidateUtf8Range`, `__strByteSlice`.
- **Numeric conversion, math & PRNG:** Shortest round-trip float formatting matching Swift (`1.0` -> `"1.0"`, not `%g`'s `"1"`), strict float parsing (trim whitespace, reject `0x` hex floats and `_`), `std.math` helpers, and SplitMix64 PRNG intrinsics.
- **Built-in traits & console I/O:** `__builtinCompare`, `__builtinHash`, console I/O (`__ioReadLine`, `stderr`, `__ioFlush`), `Debug.println` / `__debugNoOp`.
- **Extended formatting & equality:** Extend synthesized `lila_fmt_<T>` and `lila_eq_<T>` to `Array`, `FixedArray`, `Slice`, `MutSlice`, and `StringSlice` using `IRLayoutTable` numeric field roles.

### Step 3b — OS & Host Stdlib Intrinsics

- **`std.fs`:** POSIX implementations returning typed `Result<..., FsError>` using `LilaFsErrorCode` numeric variant tags (`readText`, `writeText`, `appendText`, `exists`, `isFile`, `isDir`, `removeFile`, `removeDir`, `createDirAll`, `listDir`).
- **`std.env`:** Forward `argc`/`argv` via `lila_runtime_init(int argc, char** argv)`; mutex-serialized `getenv`, `setenv`, `unsetenv`, `getcwd`, and `chdir`.
- **`std.time`:** `clock_gettime` (`CLOCK_REALTIME` / `CLOCK_MONOTONIC`) and `nanosleep`.
- **`std.random`:** `getrandom` / `/dev/urandom` backing `__randUInt64`.

### Step 4 — Concurrency (1:1 pthreads v1)

- **`synchronized object`:** `LilaSyncBox` with `PTHREAD_MUTEX_RECURSIVE` (matching `LilaReentrantMonitor` reentrancy) and atomic refcount.
- **`Invocation<R>` & `LiThreadHandle<R>`:**
  - `createInvocation` and `__executeInvocation` (including dropping borrowed arguments after callee return).
  - Unconsumed `Invocation` drop cleans up captured/moved args.
  - `__spawnUnchecked` (1:1 `pthread_create`) and `__joinThread` (`pthread_join` returning result).
  - Dropping an unjoined `LiThreadHandle` detaches the thread and guarantees orphaned return-value cleanup whether the worker finishes before or after detach.
- **Thread-safe globals:** Mutex protection for mutable global reads/writes across threads.
- **`std.channels`:** All 5 channel flavors behind `lila_runtime.h` using mutex + condvar queues:
  1. `OneShot`
  2. SPSC `Bounded`
  3. SPSC `Rendezvous` (capacity 0 synchronous handoff)
  4. `MpscBounded`
  5. `MpscRendezvous` (capacity 0 synchronous handoff)
  - Store per-element destructor callback on channel state so closing/destroying a channel drops unread buffered elements.

Keeping Steps 3 and 4 strictly behind `lila_runtime.h` allows validating the entire test suite on Linux with pthreads first, and later swapping in `io_uring`/`libuv` or M:N scheduling without rewriting C codegen.

---

## 4. Open Investigation: Is COW Actually Needed for `__Buffer<T>`?

> **Mandatory investigation before locking Step 3a's buffer implementation.**

### Why COW Might Be Unnecessary

- **Automatic read-only parameter borrows:** `IRParamPassMode.borrowReadOnly` already eliminates copies on function calls for `Array`, `FixedArray`, `Deque`, `Map`, `Set`, `String`, structs, non-synchronized objects, and unions ([BORROWING_AND_LIFETIMES.md](language/BORROWING_AND_LIFETIMES.md)).
- **`!Copyable` containers cannot be copied at all:** Containers holding `single ptr`, `deinit` types, `isolated object`, `channelHandle`, `Invocation`, `LiThreadHandle`, or `mut` borrows are statically `!Copyable` ([TypespecCapabilities.swift](../Sources/LilaCompiler/LilaTypespecChecker/TypespecCapabilities.swift)). COW is never exercised on them.
- **Narrow trigger surface:** Only explicit copies of live `Copyable` container lvalues (e.g., `var b := a` on `Array<Int>`) actually need separate backing buffers.

### COW Complexity & Cost in C

- **Eager split on mutable borrows:** `bufAtMut`, `MutSlice`, and `bufMutDup` return raw interior pointers (`T*`). If a buffer could be shared under COW, every mutable borrow creation must check uniqueness and eagerly split **before** returning `T*`.
- **Per-operation overhead:** Atomic refcount increments/decrements and uniqueness checks on mutations, resizes, swaps, shifts, and drops complicate both runtime code and compiler optimization.

### Options to Evaluate

| Option | Pros | Cons |
| --- | --- | --- |
| **1. Eager deep clone on lvalue copy + move elision** | Zero refcount/uniqueness checks in hot loops; trivial interior pointers (`MutSlice`/`bufAtMut`); simpler C runtime. | $O(N)$ copy when a user actually writes `var b := a` on a live `Copyable` `Array` and never mutates either. |
| **2. Atomic RC + COW** | Matches Swift `Array` behavior in LilaVM; $O(1)$ read-only snapshots of `Copyable` collections. | Complex borrow/uniqueness invariants; atomic RC traffic on copy/drop; eager COW checks on `bufAtMut`/`MutSlice`. |
| **3. Language change: `!Copyable` dynamic collections + explicit `.clone()`** | Eliminates hidden $O(N)$ copies altogether; keeps `FixedArray<T, N>` `Copyable` when `T: Copyable`; best fit for C & LLVM. | Breaking change for code that implicitly copies `Array`/`Map`/`Set`/`Deque`. |

### Concrete Investigation Actions & Initial Audit Findings (2026-12-22)

1. **Stdlib & test audit (`LilaStandardLibrary/std/`, `Tests/`):**
   - `std.collections.array` and `std.collections.fixed_array` already mutate storage in place using `__bufSetMut<T>(mut self.storage, ...)`.
   - **Key finding:** `std.collections.set` (`set.lila:117, 144, 157`), `std.collections.map` (`map.lila:134, 149, 166, 184`), and `std.collections.deque` (`deque.lila:79, 88`) still assign `self.buckets := __bufSet<...>(self.buckets, ...)` / `self.storage := __bufSet<...>(self.storage, ...)`. Under eager cloning without move elision, those would become $O(N)$ per `set`/`insert`/`push` instead of $O(1)$. Converting them to `__bufSetMut<T>(mut self.buckets, ...)` is a prerequisite cleanup before Stage 3a regardless of Option 1 vs. 2.
   - Outside those self-updates, explicit `.clone()` is already used in `std.collections.algorithms` (`algorithms.lila:125, 180`), `LilaStandardLibraryTests.swift:197`, `LilaIsolationTests.swift:634`, and `LilaExternalIteratorsTests.swift:117` — suggesting real implicit lvalue copies of dynamic collections are rare.
2. **Next step before locking Step 3a:** Evaluate lowering `FixedArray<T, comptime N>` as an inline C array (`T data[N]`) rather than a heap-allocated `__Buffer<T>`.
3. **Finalized decision (2026-12-22):** Implemented **Option 2 (Atomic RC + COW)** on `LilaBuffer` combined with converting all `std.collections` self-copies (`set.lila`, `map.lila`, `deque.lila`) to in-place `__bufSetMut`/`__bufClearMut`. This preserves full semantic parity with `LilaVM` while keeping normal mutations strictly in-place ($O(1)$) when uniquely owned (`rc == 1`). Future evolution to Option 3 (`!Copyable` dynamic collections) remains available as an independent language change.

---

## 5. Compiler & IR Improvements for C (and Future LLVM) Codegen

1. **Distinguish `move` vs. `copy` in `LilaIR`** (or add a dedicated IR ownership/ARC lowering pass): Currently `IRInst.copy` conflates trivial scalar copies, last-use moves, and deep/RC copies. Explicit move/copy/retain/release info prevents redundant clones and atomic RC traffic in both C and LLVM.
2. **Separate native memory-lifecycle metadata from `typeNeedsDrop`:** Keep `IRLayoutTable.typeNeedsDrop` for language-level `deinit`/ownership obligations (or introduce `typeNeedsRelease` / `IRMemoryLifecycle`) so C/LLVM can distinguish `noOp`, `refCounted`, `heapBox`, `bufferStorage`, and `userDeinit`.
3. **Uniform const-pointer ABI for `.borrowReadOnly` aggregates:** Implemented in `LilaCBackend` (passing non-pointer/non-ref `.borrowReadOnly` parameters by pointer in direct calls, preventing dangling stack addresses for `@lifetime(self)` borrows like `Array.asSlice()` and avoiding stack copies). Consider promoting this into `IRParam` lowering/ABI rules directly so `LilaVM` also avoids retaining dead callee frames via `VMRef.frameReg`.
4. **Inline fixed-size array IR representation for `FixedArray<T, comptime N>`:** Lower `FixedArray<T, N>` to an inline C array (`T data[N]`) with zero heap allocation and zero buffer refcounting.
5. **Store lowered `irTypeArgs: [IRType]` on `IRInst.intrinsic`:** Keep `IRTypeDescriptor` only if diagnostics need it; storing lowered `IRType` avoids descriptor re-lowering in backends and lets `IRModule.collectBufferElementTypes()` capture nominal intrinsic type arguments directly.
6. **Pre-backend `IRModule` strip / DCE pass:** Remove `isComptimeOnly` functions, comptime-only layouts/types, and unreachable monomorphized stdlib code before emitting C to shrink generated files and speed up `cc`.
7. **Verify first-init vs. overwrite for `IRConst.uninitialized`:** Ensure IR guarantees initial field stores in `fn init` never set `dropOld = true` on uninitialized memory.
8. **Propagate `SourceSpan` as `#line` directives / panic locations:** Emit `#line` mappings (or call-site strings in debug builds) from `IRModule.functionSourceSpans` for better runtime panic diagnostics and native debugger (`gdb`/`lldb`) stepping.

---

## 6. Possible Language Changes & Refinements to Consider

These are optional design proposals—**not blockers** for Steps 1–4—that would further improve native C/LLVM codegen ergonomics and performance:

1. **Make dynamic heap collections `!Copyable` with explicit `.clone()`:** Apply to `Array`, `Map`, `Set`, `Deque`, and `StringBuilder`, while keeping `FixedArray<T, N>` (when `T: Copyable`) and `String` `Copyable`. Eliminates hidden $O(N)$ copies and removes the need for buffer COW.
2. **Dense-by-contract buffer initialization:** Eliminate the per-slot `init_flags` bitmap in release builds for containers that already maintain contiguous `len` invariants (`Array`, `Deque`, `FixedArray`), keeping sparse initialization checks under `--debug`.
3. **Revisit float division-by-zero traps (`1.0 / 0.0`):** Adopting IEEE-754 `Inf`/`NaN` removes a branch on every floating-point division and avoids blocking C/LLVM auto-vectorization and SIMD.
4. **Clarify `String` Unicode semantics & indexing ergonomics:** Standardize on refcounted NUL-terminated UTF-8 storage, steer APIs away from $O(N)$ scalar random access (`charAt(i)`), and explicitly specify ASCII vs. full-Unicode rules for `toLower`, `toUpper`, and `trim*` so C and Swift match without pulling in ICU.
5. **Formalize cross-backend float-to-string formatting:** Specify a deterministic shortest round-trip algorithm (e.g., Ryu/Dragonbox) rather than depending on Swift's `String(x)` vs. libc `%g`.
6. **Minimal `@extern("C")` FFI & backend-conditional macros (`Roadmap 1e + 4a`):** Allow stdlib OS modules (`std.fs`, `std.env`, `std.time`, `std.random`) to bind libc/POSIX directly without adding new `IRIntrinsic` enum cases for every host call.
7. **Migrate `print`/`println`/`__formatValue` to a `Display`/`Debug` typespec or macro (`Roadmap 4b`):** Reduces reliance on compiler-synthesized formatting over `specialKind` / `fieldRoles` metadata.
8. **Formalize abort-on-panic vs. unwinding semantics in [LANGUAGE_REFERENCE.md](LANGUAGE_REFERENCE.md):** Explicitly document whether `deinit` executes on runtime traps/panics so VM, C, and LLVM backends share one guaranteed contract.
