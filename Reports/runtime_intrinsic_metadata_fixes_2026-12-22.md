# Runtime Intrinsic Result, VM Metadata & Slice Formatting Fixes

- **Date:** 2026-12-22
- **Context:** Implements three `docs/CODE_HEALTH.md` debt entries in an isolated runtime worktree (without editing `docs/CODE_HEALTH.md` or `docs/LANGUAGE_REFERENCE.md`).

## 1. Typed Intrinsic Results & Shared FS Error Tags
- Replaced positional string-buffer intrinsic envelopes with typed Lila result values:
  - `__ioReadLine`, `__envGet` -> `Optional<String>`
  - `__envArgs` -> `Array<String>`
  - `__fsReadText`, `__envCwd` -> `Result<String, std.fs.FsError>`
  - `__fsWriteText`, `__fsAppendText`, `__fsRemoveFile`, `__fsRemoveDir`, `__fsCreateDirAll`, `__envSetCwd` -> `Result<Void, std.fs.FsError>`
  - `__fsListDir` -> `Result<Array<String>, std.fs.FsError>`
- Updated `LilaIntrinsicMetadata` (`scalarSignature`, `descriptor`, `typedResultContract`), `LilaStdlibIntrinsics` typed result enums/`ScalarValue`, and VM materialization of Optional/Result/Array/FsError values.
- Removed `std.fs.decodeFsError` and all positional `__bufGet`/`__bufLen` decoding from `std.io`, `std.fs`, and `std.env`.
- `LilaFsErrorCode` now uses numeric raw tags aligned with `std.fs.FsError` variant order, with `variantName`; added a cross-layer parity test.
- Missing/malformed layouts now throw clear `LilaRuntimeError.invalidControlFlow` errors instead of falling through or trapping.
- Updated `docs/language/STANDARD_LIBRARY.md` for typed intrinsic boundaries, FS error tag order, and slice/string formatting/equality.

## 2. Numeric VM Type/Variant/Field Metadata
- Added `Sources/LilaCompiler/LilaVM/VMTypeMetadata.swift`, built once from `BytecodeModule` at `LilaVM` init/update, with arrays keyed by IR type IDs and precomputed special-layout field indices, union variant names/field names, deterministic `orderedMethods` arrays, channel result union/variant IDs per element type, and reflection union variant IDs.
- Removed repeated runtime string lookups from `VMChannelIntrinsics` (channel result unions/variants, handle tuple layout, endpoint handle field), `VMValuesAndBoxes` (formatting/equality field and name-prefix sniffing), `VMExecutionLoop` (method lookup via precomputed ordered method metadata), and `LilaVMComptimeEvaluator` (array/union/reflection lookups).
- Added `Tests/LilaVMRuntimeMetadataTests.swift` covering Array/FixedArray/Slice/MutSlice/StringSlice/Range/ClosedRange/tuple/channel result unions and out-of-order fields.

## 3. Slice / MutSlice / StringSlice Formatting & StringSlice Equality
- VM formatting now renders Slice/MutSlice active windows as `[elem0, ...]` (with `<uninit>` for uninitialized elements) and StringSlice as its logical substring text.
- `StringSlice ==` now compares logical sliced UTF-8 bytes across different backing strings/offsets, handling direct string, pointer-backed, and ref-backed base fields.
- Extended Slice content equality to MutSlice and preserved Array/Slice active-element semantics using numeric metadata.

## Verification
- `swift build --build-tests` — 0 warnings.
- Full `swift test` (debug `-Onone`) — 721 tests, 0 failures.
