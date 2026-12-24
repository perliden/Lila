# Implementation Report: Streaming Parallel Pipelines (`std.parallel.pipe`)

**Date:** 2026-12-24
**Prompt:** [Prompts/PARALLEL_PIPE.md](../Prompts/PARALLEL_PIPE.md)
**Docs:** [docs/language/PARALLEL_PIPE.md](../docs/language/PARALLEL_PIPE.md), [docs/LANGUAGE_REFERENCE.md](../docs/LANGUAGE_REFERENCE.md), [docs/language/STANDARD_LIBRARY.md](../docs/language/STANDARD_LIBRARY.md)

## Summary

Implemented the standalone `std.parallel.pipe` module end-to-end across the compiler front end, typed IR, **both** execution backends (`LilaVM` and `LilaCBackend` + `Runtime/C/lila_runtime.{h,c}`), the standard library, test suites, and living language documentation.

## Resolved Clarifications

1. **Standalone module:** `std.parallel.pipe` lives at `LilaStandardLibrary/std/parallel/pipe/pipe.lila`. Sibling modules (`std.parallel.batch`, `std.parallel.offload`, `std.parallel.collect`) are framed as planned future work in docs.
2. **Both backends:** Implemented full `PipeControl`, trap-capturing worker spawn, abortable `recv`, `onLastReceiverDrop`, guarded `forEach` sink call, and ZST-safe O(1) FIFO array move-drain in both `LilaVM` and C11 (`LilaCBackend` + `Runtime/C`).
3. **Internal control & channel hooks:** Added opaque compiler-internal `__PipeControlHandle` wrapped in `fileprivate object PipeControl` stored as `Optional<single mut ptr PipeControl>` on `Pipe<T>` (preserving destructive `take`). Kept abortable `recv` and `onLastReceiverDrop` internal to `std.parallel.pipe`.
4. **`Sync` exclusion:** Refactored `std.internal.transfer` to add `checkTypeTransferableNoSync`, leaving `checkTypeTransferable` unchanged for `std.threads` and `std.channels`.
5. **Edge cases:** `takeN(count: 0)` cancels immediately, joins workers, discards any trap, and returns `[]`; `rebatch` skips `Empty` tombstones; `toReceiver` discards upstream traps after cancelling and closing the returned receiver.
6. **Indirect `take` calls:** `f(take item)` works through existing `paramAccessMode` rules for first-class function parameters with `single (const | mut) ptr U` parameters.

## Key Changes

### Compiler, Type Checker & IR
- Added `LilaStdlibNames.{parallelPipePrefix, pipeType, pipeControlType, pipeCombinatorFunctions}` and `LilaType.pipeControlHandle` in `ASTTypesAndEffects.swift`.
- Added `IRType.pipeControlHandle`, `IRDestructorABI.pipeControlHandle`, `IRBuiltinLayoutKind.pipeControlHandle`, `IRPipeIntrinsic`, and 13 internal `__pipe*` intrinsics in `LilaIR.swift`, `LilaIntrinsicMetadata.swift`, `LilaStdlibIntrinsics.swift`, `IRValueTypes.swift`, `IRASTBridge.swift`, `IRVerifier.swift`, and exhaustive switches across the compiler.
- Added `Sources/LilaCompiler/LilaTypeChecker/PipeChecking.swift` for checking all 13 `__pipe*` intrinsics (gated to `std.parallel.pipe`) and allowing `std.parallel.pipe` combinators to access `private` `Pipe<T>` internals (`init`, `takeRx`, `takeWorkers`, `takeControl`) without exposing `fileprivate` types (`PipeEnvelope`, `PipeControl`).
- Added transitive `effectiveDeinitEffects` propagation for `Pipe<T>.deinit` and all `std.parallel.pipe` combinators in `EffectsAndAssignability.swift`.
- Registered `__pipeArrayTakeAt` in `bufTakeVariables` in `StatementChecking.swift` and added `.pipeCallSinkGuarded` temp handling in `ExpressionLowering.swift`.

### `LilaVM` Runtime
- Extended `VMChannels.swift` with `aborted`, `onLastReceiverDrop`, `abort()`, `drainBufferedIfAborted()`, `setOnLastReceiverDrop(_:)`, and `blockingRecvAbortable(endpoint:thread:control:)`.
- Added `Sources/LilaCompiler/LilaVM/VMPipe.swift` implementing `VMPipeControlBox` (lock-guarded, `@unchecked Sendable` with documented safety invariant and strict `ctrl.lock` → `channel.lock` ordering), `spawnPipeWorker`, suspension handlers, `pipeArrayTakeAt`, and `pipeOptionalPush`.

### C11 Backend & Runtime
- Extended `Runtime/C/lila_runtime.{h,c}` with thread-local `LilaTrapFrame` (`lila_trap_push`/`lila_trap_pop` + `longjmp` in `lila_panic`), channel `aborted` and `on_last_receiver_drop` (detached under `st->lock`, cancelled outside `st->lock`), full `LilaPipeControl` API, `lila_channel_recv_abortable`, and `lila_pipe_spawn`.
- Updated `CManglingAndTypes.swift`, `CTypeAndHelperEmitter.swift`, `CFunctionEmitter.swift`, and `CIntrinsicEmitter.swift` for C-managed RC `LilaPipeControl*` and all 13 `IRPipeIntrinsic` emitters.

### Standard Library
- Refactored `LilaStandardLibrary/std/internal/transfer.lila` with `checkTypeTransferableNoSync`.
- Implemented `LilaStandardLibrary/std/parallel/pipe/pipe.lila` with `Pipe<T>`, `PipeEnvelope<T>` (3-variant union, since LILA has no struct match patterns), `PipeControl`, `from`, `fromReceiver`, `stage`, `stageWith`, `filterMap`, `flatMap`, `rebatch`, `stageIO`, `collect`, `takeN`, `forEach`, and `toReceiver`.
- Ordered stages (`workers > 1, ordered: true`) use a credit-gated `MpmcChannel<Bool>` (`window = max(buffer, workers * 2)`) between sequencer and reorderer with `Empty` tombstones for instant cancellation wakeup.

### Fixes Discovered During Testing
1. **`Pipe<T>` member visibility:** `init`, `takeRx`, `takeWorkers`, and `takeControl` required explicit `private` because `init` defaults to `.public`, which caused `PublicSignatureVisibilityChecker` to reject `Pipe<T>` exposing `fileprivate` `PipeEnvelope`/`PipeControl`.
2. **Pure-read conditions & leftover calls:** Replaced 3 leftover `sendEnvelope` calls and hoisted all `mut`/`take` helper calls out of `if` conditions in `pipe.lila` (including `stageIOWorker`).
3. **`__PipeControlHandle` pass mode (`LilaIR.swift`):** `paramPassMode` originally fell through to `.ownedTransfer` because `typeNeedsDrop(.pipeControlHandle)` is `true`, causing `PipeControl(handle: rawCtrl)` to emit `markMoved` on `rawCtrl` and fail at runtime with `use of moved variable 'rawCtrl' after 'take'`. Returning `.sharedPointer` for `.pipeControlHandle` preserves refcounted C11 retain/release without move-marking.
4. **Mutable by-value `Array` lowering (`PipeChecking.swift`):** `mpmc.splitReceiver`/`splitSender` return by-value `Array<...>`, and `checkMutArray` returned `lowered[0].expr` without preserving `lowered[0].marker == .mut`. Wrapping in `.mutBorrow(...)` when `marker == .mut` ensures both `single mut ptr Array<T>` and by-value `Array<T>` lower uniformly to `.pointer(.local(isMutable: true), .objectType(Array))` across both backends.
5. **Stdlib reachability pruning with deferred `comptime if`/`comptime match` (`ModuleResolver.swift`, `ModuleStmtResolution.swift`):** Because `std.parallel.pipe` is the first stdlib module using body-level `comptime if`, `captureDeferredContext` unconditionally setting `hasDeferredComptimeControlFlow = true` disabled `pruneUnreachableStdlibDeclarations()` and `emitUnusedOpenDiagnostics()` globally for every program—leaking unpruned stdlib declarations (including `std.parallel.pipe` and `std.convert.ParseError`) into unrelated tests and slowing compilation dramatically. Tracking `hasUserDeferredComptimeControlFlow` separately from `deferredComptimeModules: Set<ModuleID>` restores pruning whenever user code neither contains deferred comptime control flow nor reaches a stdlib module that does.

## Verification
- Expanded `Tests/LilaParallelPipeTests.swift` (28 tests) covering the full §6 Must Accept and Must Reject/Trap matrices with exact error-case assertions and non-nil `SourceSpan` checks.
- Added 4 C11 differential tests (`assertMatchesVM` / `assertTrapsLikeVM`) in `Tests/LilaCBackendTests.swift`.
- Documentation updated in `docs/LANGUAGE_REFERENCE.md` (§12), `docs/language/STANDARD_LIBRARY.md` (§1, §5), and `docs/language/PARALLEL_PIPE.md`.
- Verified `swift build --build-tests` succeeded with **0 errors and 0 warnings**.
- Verified full `swift test --skip-build` suite in debug (`-Onone`) mode: **941/941 tests passed** (0 failures, 0 unexpected) in 920.44s (down from 3590.65s after restoring stdlib reachability pruning).
