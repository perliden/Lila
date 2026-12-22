# C Code Generation — Stages 0b, 1, 2a, and 2b (2026-12-22)

- **Prompt archive:** `Prompts/C_CODEGEN_STAGES_0B_TO_2B.md`
- **Living plan:** `docs/C_CODEGEN_PLAN.md`

## Summary of Changes

### Stage 0b — C11 Runtime, Backend Driver, CLI & COW Audit
- Added `Runtime/C/lila_runtime.h` and `Runtime/C/lila_runtime.c`:
  - `LilaUnit` zero-sized type placeholder, `lila_runtime_init`, `lila_panic` (abort-on-panic to `stderr` + `exit(1)`), `lila_check_not_moved`.
  - Atomic refcounted UTF-8 `LilaString` with immortal literal macro `LILA_DEFINE_STR_LIT`, `LilaStrBuilder`, primitive formatting (shortest round-trip float formatting with `.0` suffix matching LilaVM), console I/O, `lila_cmp_*`, and exact FNV-1a 64-bit `lila_hash_*` discriminant tags.
  - Warning-free checked arithmetic (`__builtin_{add,sub,mul}_overflow`), unary negation overflow, signed/unsigned div/mod traps, float div-by-zero traps, strict shift-bound checks with unsigned logical right shifts, and checked numeric conversions across all 10 numeric types.
  - Heap box header (`LilaBoxHeader`), capture cell header (`LilaCellHeader`), fat closure representation (`LilaClosure` / `LilaClosureEnv`), basic `LilaBuffer` container, and per-instance `LilaRegion` + shadow-root mark-and-sweep GC primitives.
- Added `Sources/LilaCompiler/LilaCBackend.swift` (`LilaCBackendError`, `LilaCBuildOptions`, `LilaCRunResult`, `LilaCBackend.locateRuntimeDirectory`, `emitC`, `compileToBinary`, `compileProgram`, `compileAndRun`) targeting `cc` (`$CC` or `--cc`, `-std=c11 -Wall -Wextra`).
- Added `emit-c` and `build` subcommands plus `-o`/`--output`, `--cc`, and `--keep-c` flags to `Sources/LilaCLI/main.swift`.
- **Buffer COW Audit finding (recorded in `docs/C_CODEGEN_PLAN.md` §4):**
  - `std.collections.array` and `std.collections.fixed_array` already use `__bufSetMut<T>(mut self.storage, ...)`.
  - `std.collections.set` (`set.lila:117, 144, 157`), `std.collections.map` (`map.lila:134, 149, 166, 184`), and `std.collections.deque` (`deque.lila:79, 88`) still assign `self.buckets := __bufSet(...)` / `self.storage := __bufSet(...)`, which must be switched to `__bufSetMut` prior to Stage 3a regardless of the eager-clone vs. COW decision.
  - Outside those self-updates, explicit `.clone()` is already used in `algorithms.lila` and tests, indicating implicit lvalue copies of dynamic collections are rare.

### Stage 1 — Minimal Core C Codegen & Differential Harness
- Added `Sources/LilaCompiler/LilaCBackend/CManglingAndTypes.swift`:
  - Comptime-only filtering, deterministic reachability traversal (entry point, globals in `globalInitOrder`, callees, closures, nominal `deinitFunc`s), topological ordering of embedded nominal value types, collision-free C mangling, and cycle-safe `needsCRelease` / `isRCOnlyManaged` / `mayReachRegionSlot` queries.
- Added `Sources/LilaCompiler/LilaCBackend/CTypeAndHelperEmitter.swift`:
  - Forward declarations, topologically ordered structs/objects/tagged unions (ZST normalized to `uint8_t _dummy` / `_empty`), wrapper box/cell/slot types, interned immortal string literals, and on-demand synthesized `lila_retain_*`, `lila_release_*`, `lila_drop_*`, `lila_trace_*`, `lila_eq_*`, and `lila_fmt_*` helpers (reusing runtime `lila_fmt_*` for primitives).
- Added `Sources/LilaCompiler/LilaCBackend/CFunctionEmitter.swift`:
  - Globals with moved flags and GC root registration, `main(int argc, char** argv)` entry handling (`Void`/`Int32`/`Int64`), closure thunks for `callIndirect`, block-scoped return epilogues releasing RC-only locals and owned closures, and exhaustive `IRInst` / `IRTerminator` lowering.

### Stage 2a — Ownership, Pointers, `deinit` & Arena Regions
- `single (const | mut) ptr` allocation, `dropValue`/`dropIfLive`, `T_deinit(T*)` followed by reverse-order field drops (including RC-only fields inside mixed `needsDrop` aggregates), and synthesized union `T_drop(T*)` plus RC-only active-variant cleanup.
- `view`/`mut` borrows lowered to plain C pointers, `multiple const ptr` atomic refcounting with zero-realloc `single -> multiple const` ownership transfer, atomic RC for `String`/`captureCell`/`closure`, and owned-transfer closure parameter handling (no extra retain on `.ownedTransfer` closure params so callee exit drops `[take ...]` captures deterministically).
- `isolated object` `LilaRegion` creation, `pushRegion`/`popRegion`, `single mut -> link` absorption, and teardown order (`deinit` -> reverse fields -> `lila_region_dispose`).

### Stage 2b — Per-Region Mark-and-Sweep GC
- Shadow-root stack frames emitted only in functions with locals where `mayReachRegionSlot` is true, plus global root registration for region-reaching globals.
- Per-type generated `lila_trace_*` functions traversing `link` slots, boxes, refs, capture cells, closures, buffers, structs, objects, and unions.
- Allocation-threshold GC trigger (`LILA_REGION_GC_THRESHOLD = 256`) invoked **after** storing newly allocated slots into rooted destination registers.

## Fixes Made During Verification
- Skipped emitting duplicate `static` declarations/bodies for primitive `lila_fmt_*` functions already declared in `lila_runtime.h`.
- Wrapped `emitReturnEpilogue` in a C block scope `{ ... }` to prevent `_ret` redeclaration across basic blocks.
- Fixed integer-valued `Float32`/`Float64` literal emission (`1f` -> `1.0f`).
- Removed remaining `default:` branches over `IRType` in `CFunctionEmitter.swift` and removed duplicate `.int64` pattern warning in `emitMain`.

## Tests & Verification
- Added `Tests/LilaCBackendTests.swift` (15 tests):
  - Runtime discovery & deterministic `emitC` output
  - `main()` exit codes (`Void`, `Int32`, `Int64`, overflowing `Int64`)
  - All-width integer/float/string arithmetic, bitwise ops, logical right shifts on signed negatives, numeric conversions
  - All 14 arithmetic/shift/conversion/float-div-by-zero/`panic` traps verified differentially against `LilaVM`
  - Control flow, recursion, globals, grouped destructuring (`initGroupID`)
  - Empty ZST structs, tuples, objects (`fn init`, defaults, `mutating fn`), tagged unions, `Result` + `try`, formatting & equality
  - Closures, `[base]` and `[take state]` captures, escaping `single const ptr` closures, higher-order `view @sideEffects(Pure) (...)` calls
  - Deterministic `deinit` ordering, `single mut -> single const` freeze, destructive `take` on `Optional<single mut ptr>`
  - `[take p]` closure capture drop at block exit
  - `mut` borrows, 2-level `mut (single const ptr)` rebind, `multiple const ptr` sharing & identity equality, string concat loop
  - `Debug.println` in both debug and release modes
  - `isolated object` cyclic `link` graph, `single mut -> link` absorption, teardown ordering
  - Region GC mark-and-sweep across 700-node churn (differential)
  - Direct C runtime GC probe verifying `live_count == 1`, `600` unreachable cyclic slots dropped during collect, root preserved (`99`), and `601` total drops after dispose
  - `lila emit-c` and `lila build` CLI end-to-end smoke test
- Verification results:
  - `cc -std=c11 -Wall -Wextra -Werror -c Runtime/C/lila_runtime.c -o /dev/null` — **0 warnings**.
  - `swift build --build-tests` — **0 warnings**.
  - Full debug `swift test` — **772/772 existing tests passed**, 1 test-source annotation typo in `testClosuresMutableCapturesAndHigherOrder` (`@sideEffects(Pure)` missing on closure param) fixed afterward; re-ran `swift test --filter LilaCBackendTests` — **15/15 passed (0 failures)**.
