# Implementation Report: MPMC Channels (`std.channels.mpmc`)

- **Date:** 2026-12-23
- **Prompt / Specification:** [Prompts/MPMC_CHANNELS.md](../Prompts/MPMC_CHANNELS.md)
- **Verification:** `swift build --build-tests` passed with **0 warnings**; full debug `swift test` passed (**863 tests, 0 failures**).

## Summary of Changes

### 1. Standard Library
- Added [LilaStandardLibrary/std/channels/mpmc/mpmc.lila](../LilaStandardLibrary/std/channels/mpmc/mpmc.lila) defining `MpmcSender<T>`, `MpmcReceiver<T>`, `bounded<T>`, `rendezvous<T>`, `splitSender<T>`, `splitReceiver<T>`, `closeSender<T>`, and `closeReceiver<T>`.
- Updated [LilaStandardLibrary/std/channels/results.lila](../LilaStandardLibrary/std/channels/results.lila) to re-export `MpmcSender` and `MpmcReceiver` under `std.channels`.

### 2. AST, IR, Metadata & Layout Classification
- [Sources/LilaCompiler/LilaAST/ASTTypesAndEffects.swift](../Sources/LilaCompiler/LilaAST/ASTTypesAndEffects.swift): added `mpmcSender`, `mpmcReceiver`, `mpmcSplitReceiver`, `mpmcCloseReceiver`, `oneShotRecv`, `channelCloseReceiver`, `mpscCloseReceiver`, `channelReceiverTypeNames`, and `channelReceiverTeardownFunctions` to `LilaStdlibNames`.
- [Sources/LilaCompiler/LilaIR.swift](../Sources/LilaCompiler/LilaIR.swift): added `channelMpmcBounded`, `channelMpmcRendezvous`, `channelMpmcCloneSender`, and `channelMpmcCloneReceiver` to `IRIntrinsic` and `IRChannelIntrinsic`.
- [Sources/LilaCompiler/LilaIntrinsicMetadata.swift](../Sources/LilaCompiler/LilaIntrinsicMetadata.swift) & [Sources/LilaCompiler/LilaStdlibIntrinsics.swift](../Sources/LilaCompiler/LilaStdlibIntrinsics.swift): registered the four new intrinsics in all exhaustive switches and descriptor tables.
- [Sources/LilaCompiler/IRLayoutClassification.swift](../Sources/LilaCompiler/IRLayoutClassification.swift): classified `MpmcSender` and `MpmcReceiver` as `.channelEndpoint`.

### 3. Type Checker, Transitive Drop Effects & Pure-Read Conditions
- [Sources/LilaCompiler/LilaTypeChecker/ChannelChecking.swift](../Sources/LilaCompiler/LilaTypeChecker/ChannelChecking.swift): added `mpmcSender`/`mpmcReceiver` endpoint registration, exposed `channelEndpointBaseName`, added `channelReceiverElementType` covering all four receiver types, and implemented type/effect checking for the four new intrinsics.
- [Sources/LilaCompiler/LilaTypeChecker/EffectsAndAssignability.swift](../Sources/LilaCompiler/LilaTypeChecker/EffectsAndAssignability.swift): propagated transitive `deinitEffects(of: T)` (cycle-safe via `visited`) in `deinitEffectsInner` for all four receiver types (`OneShotReceiver`, `Receiver`, `MpscReceiver`, `MpmcReceiver`), added `channelReceiverTeardownExtraEffects` for `closeReceiver` / `mpmc.splitReceiver` call sites, and added `channelReceiverBodyExtraEffects` to widen monomorphized stdlib bodies (including `oneshot.recv`, which moves its payload out before `rx` exits scope). Shallow `reflect.deinitSideEffects` remains `[ChannelsRecv]`.
- [Sources/LilaCompiler/LilaTypeChecker/CallChecking.swift](../Sources/LilaCompiler/LilaTypeChecker/CallChecking.swift): enforced transitive teardown effects at `closeReceiver`/`splitReceiver` call sites and widened `allowedEffects` inside their monomorphized stdlib bodies (plus `oneshot.recv`).
- [Sources/LilaCompiler/LilaTypeChecker/GenericMonomorphization.swift](../Sources/LilaCompiler/LilaTypeChecker/GenericMonomorphization.swift): included transitive `deinitEffects(of: T)` when computing `Invocation` effective effects for all receiver teardown functions in `channelReceiverTeardownFunctions`.
- [Sources/LilaCompiler/LilaTypeChecker/Diagnostics.swift](../Sources/LilaCompiler/LilaTypeChecker/Diagnostics.swift), [Sources/LilaCompiler/LilaTypeChecker/PolicyValidators.swift](../Sources/LilaCompiler/LilaTypeChecker/PolicyValidators.swift), & [Sources/LilaCompiler/LilaTypeChecker/MemberAndOperatorChecking.swift](../Sources/LilaCompiler/LilaTypeChecker/MemberAndOperatorChecking.swift): explicitly rejected `MpmcSender.clone()`, `MpmcReceiver.clone()`, and `MpscSender.clone()` inside Pure-Read Conditions via `PureReadConditionValidator.forbidChannelEndpointClone`.

### 4. LilaVM Runtime
- [Sources/LilaCompiler/LilaVM/VMChannels.swift](../Sources/LilaCompiler/LilaVM/VMChannels.swift): added `VMChannelFamily.mpmc`, dual `receiverEndpoints`/`receiverCount` tracking, `cloneReceiverEndpoint`, partial vs. last-receiver close semantics, drain-aware `MpmcReceiver.isClosed()` (`senderClosed && bufferedCount == 0`), and disabled debug self-deadlock tracking on `mpmc`.
- [Sources/LilaCompiler/LilaVM/VMChannelIntrinsics.swift](../Sources/LilaCompiler/LilaVM/VMChannelIntrinsics.swift) & [Sources/LilaCompiler/LilaVM/VMIntrinsicsAndArithmetic.swift](../Sources/LilaCompiler/LilaVM/VMIntrinsicsAndArithmetic.swift): dispatched the four new MPMC intrinsics.

### 5. C11 Backend & Runtime
- [Runtime/C/lila_runtime.h](../Runtime/C/lila_runtime.h): added `LILA_CHAN_FAMILY_MPMC` and declared `lila_channel_mpmc_clone_sender` / `lila_channel_mpmc_clone_receiver`.
- [Runtime/C/lila_runtime.c](../Runtime/C/lila_runtime.c): added `receiver_count` tracking, implemented MPMC clone entry points, updated `lila_channel_receiver_is_closed` for drain-aware MPMC semantics, hardened `elem_size == 0` ring/drop paths (using a stack dummy address for ZST `deinit`), and rewrote `lila_channel_close_receiver` to perform zero-allocation ring detach under lock, signal waiters under lock, release the lock, and never dereference the core after unlock.
- [Sources/LilaCompiler/LilaCBackend/CIntrinsicEmitter.swift](../Sources/LilaCompiler/LilaCBackend/CIntrinsicEmitter.swift): emitted C11 calls for the four new MPMC intrinsics.

### 6. Tests
- [Tests/LilaChannelsTests.swift](../Tests/LilaChannelsTests.swift): added 11 MPMC tests covering all 12 rows of the specification's Verification Matrix (N:M fan-out/fan-in, partial receiver drop & drain-aware `isClosed()`, last-receiver drop FIFO `deinit` & blocked sender wake, drop-outside-lock self-referential reentrancy, M:N rendezvous stress & `completed` precedence, rendezvous close with parked peers, `bounded(0)` / `bounded(-1)` / `split*` edge cases and traps, `single const ptr` freeze / `view` `clone()` / Pure-Read rejection, transitive `MpmcReceiver<T>` drop-effect propagation + shallow `reflect.deinitSideEffects` + recursive cycle-breaking, monitor opt-in & transferability, and zero-sized structs with `deinit`).
- [Tests/LilaCBackendTests.swift](../Tests/LilaCBackendTests.swift): added `testMpmcChannelsBoundedRendezvousDrainAndReentrancy` asserting VM/C11 parity for N:M fan-out/fan-in, partial/last receiver drop, `isClosed()`, self-referential drop-outside-lock reentrancy, rendezvous `completed` precedence & parked sender close, and zero-sized structs with `deinit`.

### 7. Documentation & Code Health
- Archived specification in [Prompts/MPMC_CHANNELS.md](../Prompts/MPMC_CHANNELS.md).
- Updated [docs/LANGUAGE_REFERENCE.md](../docs/LANGUAGE_REFERENCE.md), [docs/language/CHANNELS.md](../docs/language/CHANNELS.md), [docs/language/MODULES.md](../docs/language/MODULES.md), [docs/language/STANDARD_LIBRARY.md](../docs/language/STANDARD_LIBRARY.md), [docs/language/POINTERS_AND_OWNERSHIP.md](../docs/language/POINTERS_AND_OWNERSHIP.md), and [docs/language/SIDE_EFFECTS.md](../docs/language/SIDE_EFFECTS.md).
- Logged and subsequently resolved v1 receiver (`Receiver`, `MpscReceiver`, `OneShotReceiver`) transitive `T.deinit` drop-effect parity in the same pass, leaving [docs/CODE_HEALTH.md](../docs/CODE_HEALTH.md) with zero open entries.

## Findings & Notes
- Initial `CallChecking.swift` edit matched a generic-function-value helper in addition to `checkGenericFunctionCallInternal`; the extraneous match was removed before building.
- All 5 initial failures in the first test run were test-source syntax typos (annotations on struct `deinit`, multiline `+`, `match` in expression position, missing `take` on `SelfRx.init` parameter and `return take c2`, and calling `closeSender(take c1)` while `view` borrow `v` was in scope).
- The initial v1 receiver parity debt (`Receiver<T>`, `MpscReceiver<T>`, `OneShotReceiver<T>`) was resolved by unifying `channelReceiverElementType`, `channelReceiverTeardownExtraEffects`, and `channelReceiverBodyExtraEffects` across all four channel topologies, with regression coverage in `testAllChannelReceiversPropagateTransitiveDeinitEffects`.
