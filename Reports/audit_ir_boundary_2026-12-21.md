# Pre-Backend IR & Standard Library Boundary Audit

- **Date:** 2026-12-21
- **Subsystem:** `LilaIR` / `IRLayoutTable` / `LilaStdlibIntrinsics` / intrinsic metadata
- **Audited Files:**
  - `Sources/LilaCompiler/LilaIR.swift`
  - `Sources/LilaCompiler/IRVerifier.swift`
  - `Sources/LilaCompiler/LilaBytecode.swift`
  - `Sources/LilaCompiler/LilaIRLowerer.swift`
  - `Sources/LilaCompiler/LilaIRLowerer/ExpressionLowering.swift`
  - `Sources/LilaCompiler/LilaIRLowerer/StatementLowering.swift`
  - `Sources/LilaCompiler/LilaIRLowerer/FunctionLowerer.swift`
  - `Sources/LilaCompiler/LilaIntrinsicMetadata.swift`
  - `Sources/LilaCompiler/LilaStdlibIntrinsics.swift`
  - `Sources/LilaCompiler/LilaVM/VMIntrinsicsAndArithmetic.swift`
  - `Sources/LilaCompiler/LilaTypeChecker/CallChecking.swift`
  - `Sources/LilaCompiler/LilaTypeChecker/ExpressionChecking.swift`
  - `Sources/LilaCompiler/LilaAST/ASTTypesAndEffects.swift`
  - `Sources/LilaCompiler/LilaTypespecChecker/TypespecCapabilities.swift`
  - `Specifications/IR_AND_BYTECODE_VM.md`, `Specifications/STANDARD_LIBRARY.md`
- **Verification:** `swift build --build-tests` (0 warnings), full `swift test` in debug (`-Onone`) — see Verification at end.

---

## 1. IR Self-Containment

### 1.1 What Is Self-Contained Today

No `LilaTypeEnv`, mutable checker state, or AST node is stored in `IRModule`, `IRFunction`, `IRLayoutTable`, or `BytecodeModule`. All AST/checker type references in IR are pure value types (`LilaType`, `LilaEffectSet`, `LilaAnnotations`, `LilaVisibility`, `LilaPointerKind`, `LilaParam`, `InvocationDescriptor`, `LilaReflectType`, unary/binary op enums). A backend can consume `IRModule` + `IRLayoutTable` without running name resolution, type inference, or AST traversal.

Backend-relevant information present in IR:
- **Exact types:** every local/parameter/return/field/global has `IRType` (plus `LilaType` metadata); numeric widths, strings, buffers, channels, pointers, refs, capture cells, nominal structs/objects/unions, and comptime descriptors are distinguished.
- **Drop/deinit hooks:** `IRStructLayout.deinitFunc`, `IRObjectLayout.deinitFunc`, transitive `needsDrop` flags on all three nominal layouts, explicit `dropValue` / `dropIfLive` / move flags / drop guards / region push-pop instructions.
- **Monitor enter/exit:** explicit `lockMonitor` / `unlockMonitor`, with LIFO balance verified across CFG edges and on `return`; `IRFunction.isSynchronizedMethod` / `IRObjectLayout.isSynchronized` identify receivers.
- **Pass modes:** `IRParam.passMode` covers value, read-only borrow, mutable borrow, owned transfer, shared pointer; `IRParam.requiresReference` was added to flag cyclic `link T` graphs.

### 1.2 Fixes Applied

1. **Removed IR layout resolution's dependency on `LilaTypeChecker.mangleType`:**
   - Moved canonical mangling to `LilaType.mangledName` (`ASTTypesAndEffects.swift`); `LilaTypeChecker.mangleType` now delegates to it.
   - `IRLayoutTable.resolveNominal` and IR lowerer/VM channel sites use `mangledName`, so IR layout/type queries no longer call into the type checker.
2. **Added exact-type `IRLayoutTable` queries for backends:**
   - `typeNeedsDrop(IRType)` (matches lowering's `needsDropForIRType`, including `.syncObjectType == false` and conservative `.any == true`).
   - `isBorrowedValueType(IRType)`.
   - `containsLinkPointer(IRType)` / `containsLinkPointer(LilaType)` (transitive across nominal layouts and pointers/buffers/refs/captures).
   - `requiresReferencePass(LilaType)`.
   - `paramPassMode(for:isTake:isMutable:)` overload that does not require an AST `LilaParam`.
   - Bounds-safe nominal lookups in `typeNeedsDrop(_ lilaType:)`.
3. **Added explicit cyclic `mut T` pass-by-reference metadata:**
   - `IRParam.requiresReference` is populated for all lowered params and `self` receivers/init/deinit when the type graph transitively contains `multiple mut ptr T` (`link T`), and shown as `[byref]` in `ir.dump()`.
   - Struct `deinit` registration now populates fields before computing self metadata, so `requiresReference` sees the complete graph.
   - Aligned `IRLayoutTable.isBorrowedValueType` with the checker's rule that ordinary link-bearing values are not automatically read-only-borrowed.
4. **Removed exact-type erasure in lowering:**
   - Synthetic reflect-array `storage` fields now use `.buffer(<exact element IRType>)` instead of `.buffer(.any)`.
   - Uninitialized object-field registers in both normal and isolated-object `init` paths now use each field's exact `irType` instead of `.any`.
   - `ExpressionLowering.needsDropForIRType` delegates to `IRLayoutTable.typeNeedsDrop(IRType)` (one drop table).
   - `recomputeNeedsDrop()` now recomputes from base conditions so stale flags cannot survive incremental lowering.
5. **Deterministic layout metadata:**
   - Added `IRObjectLayout.orderedMethods` and `IRUnionLayout.orderedMethods` sorted by `(funcID, name)` for deterministic C emission.

### 1.3 Remaining IR Boundary Gaps / Findings

- **[Debt] AST/checker value types remain embedded in IR metadata:** `LilaType` on struct/object/union fields, globals, params, `numericConvert`, `intrinsic(typeArgs:)`, `reflect(targetType:)`; `LilaEffectSet`/`LilaAnnotations` on functions; `LilaParam` on method/init entries; `InvocationDescriptor` (defined in `TypeEnv.swift`) in `IRConst.invocationInfo`. They are pure values, but a backend still depends on AST-side type semantics/strings. A future IR-native `IRType`/signature surface would decouple them fully.
- **[Debt] Type-poor IR type variants:** `IRType.function`, `.invocation`, `.threadHandle` carry no parameter/return/effect signature, so `callIndirect`, closure calls, invocations, and threads cannot be fully typed from IR alone. `IRFunction.captureCount` exists but capture types/order are not recorded in the layout. `IRType.pointer(.sync, ...)` collapses to the pointee type in `lowerType`.
- **[Debt] ABI/layout metadata missing:** no computed sizes/alignments/field offsets, union tag width/encoding, or variant payload offsets; no explicit value-vs-heap/reference/region representation for objects; no layout records for strings, buffers (including optional-element initialized state), channels, closures, invocations, refs, capture cells, or `.any`. Backend must derive all of this from `IRType`/layouts.
- **[Debt] Drop metadata holes:** `dropValue`/`dropIfLive` carry only a register; backend must look up `fn.locals[reg].type`. `typeNeedsDrop` treats `.function`, `.channelHandle`, and buffer storage release as non-droppable even though VM drops closure captures and channel handles own shared boxes. Unions have no `deinitFunc` (synthesized from variants is needed). Globals lack `needsDrop`, destructor scheduling, and moved-state metadata. `IRParam`/method entries can disagree with actual `IRFunction.params` (`IRMethodEntry.params` is still `[LilaParam]`, union methods hardcode `isMutating: false`).
- **[Debt] Monitor/trap contract:** monitor balance is verifier-checked on `return`, but trap/unreachable paths rely on VM frame-held monitor cleanup rather than explicit unlock instructions; a C backend must replicate frame-based unwinding or lower trap paths with unlocks. Synchronized-object `deinit` declares a by-value `.syncObjectType` self parameter while the VM invokes `deinit` with a ref-box argument; a unified drop/deinit ABI should be specified.
- **[Debt] Lowerer still uses `.any` intentionally in places:** empty buffer literals (`.buffer(.any)`), reflect/descriptor fallback calls, and buffer-intrinsic first-arg pointer wrappers (`.ref(.buffer(.any))`, `.pointer(..., .any)`). Backends must recover real types from `typeArgs` or avoid those wrappers.
- **[Debt] IRVerifier does not validate `IRType` nominal IDs** (some synthetic tests intentionally use placeholder `syncObjectType(0)` with empty object tables), nor instruction operand type compatibility, callee arity, or layout/function metadata agreement. Its `switchTag` variant check is effectively dead because lowered tag registers are `.int64`. Value-recursive layouts are also not rejected by IR verification.
- **[Debt] String-keyed metadata/VM runtime lookups remain:** object/union method maps are `[String: IRMethodEntry]`; channel result building looks up mangled union and variant names at runtime; VM formatting/equality/comptime reflection sniff field names and mangled name prefixes; `LilaStdlibNames` are string constants.

---

## 2. Intrinsic Contract Cleanup

### 2.1 Findings Before Cleanup

`LilaStdlibIntrinsics` returned positional `[String]` buffers with ad-hoc status vocabularies that Lila stdlib decoded by index:
- `__ioReadLine` -> `["ok", line]` / `["eof", ""]` (`std.io.readLine`)
- `__fsReadText`/writes/removes/create-dir -> `["ok", payload]` / `[fsCode, detail]`
- `__fsListDir` -> `["ok", entry...]` (no length field; `std.fs.listDir` loops from index 1) / `[fsCode, detail]`
- `__envGet` -> `["ok", value]` / `["missing", ""]`
- `__envCwd` -> `["ok", cwd]`
- `__envSetCwd` -> `["ok", ""]` / `["err", message]`
- `__envArgs` -> raw `[arg...]`

`ScalarValue.stringBuffer([String])` erased these distinctions. Scalar dispatch was string-name based across five pure and three effectful helpers with silent `default: return nil`. Intrinsic contracts were spread across four places: `IRIntrinsic` raw enum, `LilaIntrinsicMetadata` result shape, `CallChecking.stdlibIntrinsicTable` (params/return/effects), and `LilaStdlibIntrinsics` runtime switches. `VMIntrinsicsAndArithmetic.scalarValue(from:)` silently mapped unsupported VM values to `.void`.

### 2.2 Changes Applied

1. **Typed Swift result contracts (`LilaStdlibIntrinsics.swift`):**
   - Added `LilaFsErrorCode` (`not_found`, `permission_denied`, `already_exists`, `is_dir`, `not_dir`, `invalid_utf8`, `io_failure`), `LilaFsError`, and typed result enums:
     - `LilaReadLineResult` (`.line(String)` / `.endOfFile`)
     - `LilaFsResult` (`.success` / `.text(String)` / `.entries([String])` / `.failure(LilaFsError)`)
     - `LilaEnvironmentGetResult` (`.value(String)` / `.missing`)
     - `LilaCurrentDirectoryResult` (`.path(String)`)
     - `LilaOperationResult` (`.success` / `.failure(String)`)
   - Each result exposes `bufferElements` — the single documented encoder for the canonical `__Buffer<String>` ABI.
   - Added typed implementation methods (`ioReadLineResult`, `fsReadTextResult`, `fsWriteTextResult`, `fsAppendTextResult`, `fsRemoveFileResult`, `fsRemoveDirResult`, `fsCreateDirAllResult`, `fsListDirResult`, `envGetResult`, `envCwdResult`, `envSetCwdResult`). Existing `[String]` methods remain as thin `bufferElements` compatibility wrappers.
   - Replaced `ScalarValue.stringBuffer([String])` with `.stringBuffer(LilaStringBuffer)` carrying a typed payload (`.readLine`, `.fileSystem`, `.environmentGet`, `.currentDirectory`, `.operation`, `.arguments`); VM materializes `__Buffer<String>` from `elements` at the boundary.
2. **Typed `IRIntrinsic` dispatch:**
   - `LilaStdlibIntrinsics.executePureScalarIntrinsic(_:args:)` and `executeEffectfulScalarIntrinsic(_:args:host:)` now take `IRIntrinsic` and switch exhaustively (no `default`, no raw-name dispatch).
   - VM `handleIntrinsic` no longer uses a catch-all `default:` for scalar intrinsics; every `IRIntrinsic` case (including channel cases) is explicit.
   - `scalarValue(from:)` now throws a runtime type mismatch for non-scalar values instead of silently coercing to `.void`.
3. **Single intrinsic metadata table (`LilaIntrinsicMetadata.swift`):**
   - Added `LilaIntrinsicSignature` (params, return type, effects) and `IRIntrinsic.scalarSignature` / `IRIntrinsic.scalarIntrinsicTable`.
   - `CallChecking.stdlibIntrinsicTable` and `isStdlibIntrinsicName` now delegate to the metadata table; duplicate 90-line signature table removed.
   - `IRIntrinsic` conforms to `CaseIterable`.
   - Added `IntrinsicStringBufferContract` (`readLine`, `fileSystemStatusPayload`, `fileSystemStatusList`, `environmentGet`, `environmentCurrentDirectory`, `operationStatus`, `stringList`) exposed as `IRIntrinsic.stringBufferContract`, documenting exact positional result layouts for backends.
   - `IRIntrinsic.isSourceCallableStdlibIntrinsicName` explicitly excludes compiler-synthesized intrinsics (`__builtinCompare`, `__builtinHash`, `__executeInvocation`, `__spawnUnchecked`, `__joinThread`, `__debugPrintln`, `__debugNoOp`) from stdlib source calls (preserving prior routing).
4. **Documentation:**
   - `Specifications/STANDARD_LIBRARY.md` now lists the complete intrinsic surface, compiler-only intrinsics, typed contracts, error codes, and exact `__Buffer<String>` shapes.
   - `Specifications/IR_AND_BYTECODE_VM.md` updated for current `IRType`/instructions, `IRParam.requiresReference`, `IRLayoutTable` query surface, and documented backend gaps.

### 2.3 Remaining Intrinsic/ABI Gaps

- **[Debt] Lila-level `__Buffer<String>` envelopes remain positional at the language boundary.** Swift-side contracts are typed and documented, but `std.io`/`std.fs`/`std.env` still decode index 0/1 (and `fsListDir` length-1 loop). Moving these to typed builtin/result unions (like channel result unions) would eliminate positional magic entirely, at the cost of new stdlib union types and intrinsic result shapes.
- **[Debt] Filesystem error mapping is still duplicated** between Swift `LilaFsErrorCode`/`classifyFsError` and `LilaStandardLibrary/std/fs/fs.lila:decodeFsError` string comparisons. They must stay in sync; consider sharing a generated enum or adding a cross-layer parity test.
- **[Debt] Traps and runtime diagnostics are stringly typed** (`LilaIntrinsicTrap.trapped(String)`, `LilaRuntimeError` messages). Backend traps need structured trap codes/kinds and a C-compatible error channel if diagnostics are to match exactly.
- **[Debt] Host callback ABI (`LilaRuntimeHost`) has implicit ownership/UTF-8/EOF semantics** (String output callback, `String?` read line, `[String]` args). A C runtime needs an explicit ownership/lifetime contract for returned strings and buffers.
- **[Debt] Channel/channel-adjacent runtime lookups still use string mangling and variant/field names** (`VMChannelIntrinsics`, VM formatting/equality/reflection). C lowering should use numeric type/variant IDs and fixed field indices.

---

## 3. Verification

Added `Tests/LilaIRBoundaryAuditTests.swift` covering:
- typed intrinsic result encoding and canonical `__Buffer<String>` layouts;
- typed `IRIntrinsic` scalar dispatch and non-scalar rejection;
- single-source intrinsic metadata/signature/string-buffer contracts and source-callable classification;
- exact-type `IRLayoutTable` drop/link/pass-reference queries and deterministic `orderedMethods`;
- lowered IR `requiresReference` flags for cyclic `mut Node` vs ordinary `mut Pair`, and isolated-object method self parameters.

Commands:
- `swift build --build-tests` — 0 warnings.
- `swift test` (full suite, debug `-Onone`) — 708 tests, 0 failures.
