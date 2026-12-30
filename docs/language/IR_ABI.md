# IR Types, ABI Metadata & Backend Contracts

This document specifies the IR-owned metadata that `IRModule`, `BytecodeModule`, `IRLayoutTable`, instructions, and constants expose to non-VM backends (C/LLVM) and the checks enforced by `IRVerifier`.

---

## 1. IR-Owned Value Metadata

IR metadata contains only IR-owned value records; AST/checker types are converted during lowering and are not stored in IR structures:

- **Types:** `IRType` is the structural lowered type; `IRTypeDescriptor` preserves source-level descriptive/name metadata (including generic arguments, pointers, function/effect annotations, and reflection descriptors) for layouts, params, globals, intrinsic type arguments, and `reflect` targets. `IRPointerKind`, `IRReflectType`, `IRVisibility`, `IRConstValue`, and `IRUnaryOp`/`IRBinaryOp` are IR-owned mirrors.
- **Effects/annotations:** `IREffectSet` mirrors the 15-bit canonical effect bitmask; `IREffect`, `IRLifetimeSource`, and `IRAnnotations` are IR-owned.
- **Invocation metadata:** `IRConst.invocationInfo` carries `IRInvocationDescriptor` (target names, typed args, return descriptor, IR annotations/effects, local-access flag).
- **Callable signatures:** `IRType.function`, `.invocation`, and `.threadHandle` carry `IRFunctionSignature` (`params`, `returnType`, `effects`, and ordered `IRCaptureSignature` records). A closure's hoisted `IRFunction.captures` uses the same ordered capture descriptors; `IRFunction.captureCount == captures.count`. `makeClosure`/`createInvocation`/`loadCapture` are verified against the callee/capture metadata.
- **Parameters and methods:** `IRFunction.params`, `IRMethodEntry.params`, and `IRObjectLayout.initParams` are lowered `[IRParam]` values (descriptor + exact `IRType` + pass mode + by-reference flag). Union method `isMutating` is preserved from source lowering.
- **Ordered method tables:** `IRObjectLayout.methods` and `IRUnionLayout.methods` are deterministic arrays sorted by `(funcID, name)`. `methodID` is the numeric array index; `methodEntry(named:)`/`methodEntry(id:)`/`methodIndex(named:)` are compile-time/lookup helpers. VM reflect-method dispatch and bytecode `reflectMethod` carry a numeric `methodID` (no runtime `String` dictionary lookup for object/union methods).
- **Sync storage metadata & queries:** `struct`/`local struct`/`union` layouts may contain `sync (const | mut) ptr` fields/variant payloads directly (objects and newtypes still reject them). There are **zero new IR types, instructions, or runtime primitives**. `LilaIR.isBorrowedValueType`, `irTypeContainsSyncPointer`, and `lilaTypeContainsSyncPtr` share a least-fixed-point **storage-only** `containsSync` query that recurses nominal struct/union fields/variants with cycle safety (aliases resolve; phantom generic arguments do not contribute; function/erased-closure signatures, `Invocation<R>`/`LiThreadHandle<R>`/`Pending<R>` result payloads, and channel-handle type arguments are not stored sync state; unboxed closure/invocation capture fields are counted). `paramPassMode` returns `.byValue` for Copyable containsSync aggregates (field-copy / ARC retain) and `.ownedTransfer` for `take` `!Copyable` ones; unborrowable `view`/`mut` targeting containsSync types are rejected before lowering.

`IRLayoutTable.lowerType(_:)` throws `IRTypeLoweringError` for unknown nominal or unsupported runtime types; lowering does not silently erase unresolved types. Empty buffer literals lower to their exact `buffer<element>` type using the checked expression/binding/field type. `IRType` has no `.any` case; every register, field, parameter, global, and instruction type is exact (see §6).

- **Special-layout classification:** `IRStructLayout.specialKind`/`fieldRoles`, `IRObjectLayout.specialKind`/`fieldRoles`, and `IRUnionLayout.specialKind`/`variantRoles` store IR-owned classification for stdlib/builtin layouts (`range`, `closedRange`; `array`, `fixedArray`, `slice`, `mutSlice`, `stringSlice`, `channelEndpoint`; `optional`, `result`, `fsError`, channel result unions, `reflectSideEffect`, `reflectPointerAccess`). Field roles are numeric indices (`start`/`end`, `storage`/`length`/`capacity`, `buffer`/`offset`/`base`/`byteOffset`/`byteLength`, `handle`); union roles store numeric variant indices, `fsErrorRoles`/`reflectSideEffectRoles` in declaration order, and the channel-result `channelElementType` descriptor. Classification happens once during layout registration in `LilaIRLowerer` using canonical stdlib names/known field order; `VMTypeMetadata`, `VMValuesAndBoxes`, `VMChannelIntrinsics`, `LilaVMComptimeEvaluator`, and `VMIntrinsicsAndArithmetic` consume only this stored numeric metadata. Renaming layout/field strings in IR after lowering cannot change VM formatting, equality, reflection, or channel result construction.

---

## 2. Deterministic ABI Layouts

`IRLayoutTable.finalizeABI()` computes deterministic layout metadata (also revalidated by `IRVerifier`):

### Primitive and pointer sizes

| Type | Size (bytes) | Alignment |
| --- | ---: | ---: |
| `Int8`/`UInt8`/`Bool` | 1 | 1 |
| `Int16`/`UInt16` | 2 | 2 |
| `Int32`/`UInt32`/`Float32` | 4 | 4 |
| `Int64`/`UInt64`/`Float64` | 8 | 8 |
| `String`, buffers, pointers, refs, capture cells, channel handles, closures, invocations, thread handles, synchronized object handles | 8 | 8 |
| `Void` | 0 | 1 |

- **Structs (`representation: .value`):** fields are laid out in declaration order with natural alignment; each `IRStructFieldLayout` has `offset`, `size`, and `alignment`. Struct `size` is padded to max field alignment.
- **Objects:** `representation` is `.value` for ordinary objects, `.regionHeap` for `isolated object` (per-instance region owner), and `.sharedHandle` for synchronized objects (boxed monitor handle). Fields carry offsets/sizes/alignments.
- **Unions (`representation: .value`):** `tagEncoding` is `.uint32VariantIndex` (4-byte unsigned variant index), `tagWidth == 4`. The payload starts at `payloadOffset = alignUp(4, max(tagAlignment, maxVariantAlignment))`; each `IRUnionVariantLayout` records `payloadOffset`, `payloadSize`, and `payloadAlignment`, and each variant field has an offset relative to the variant payload start. Union `size` is the aligned tag+payload extent.
- **Sync fields in struct/union layouts:** A `sync (const | mut) ptr T` field is laid out as an 8-byte, 8-aligned handle field in `IRStructLayout` (declaration order, natural alignment) or in an `IRUnionVariantLayout` payload (same field offset rules). No new layout representation is introduced; `synchronized object` itself remains `.sharedHandle` behind `sync` pointers. Aggregates are classified as **RC-only** (all managed storage consists of sync handles, so `typeNeedsDrop == false`) versus **drop-managed** (mixed sync + `single mut ptr`/`single const ptr`/deinit fields, deinit-bearing structs, recursive unions) where drop helpers also release sync handle references.
- **Builtin layouts:** `IRLayoutTable.builtinLayouts` records sizes/alignments/representations/destructor ABIs for `string`, `buffer`, `channelHandle`, `closure`, `captureCell`, `invocation`, `threadHandle`, `ref`, and `invocationInfo` (no `any` layout).
- **Buffer storage layouts:** `IRLayoutTable.bufferLayouts` is a deterministic array (sorted by element type mangled name) of `IRBufferLayout` records per buffer element type. Each record stores `elementType`, `elementSize`, `elementAlignment`, `elementNeedsDrop`, the element `elementDestructor` record, `skipsUninitializedSlots == true` (sparse/optional elements are skipped), and `dropStrategy`: `.none` for scalar/no-drop element storage (cheap no-op) or `.traverseElements` for non-trivial element storage. `IRLayoutTable.bufferLayout(for:)` resolves the contract; `IRDropRecord.bufferLayout` embeds it on buffer `dropValue`/`dropIfLive` records, and the IR dump emits a `-- Buffer Storage Drop Layouts --` section.
- **Globals:** `IRGlobal` carries `needsDrop`, `destructor` (`IRDestructorRecord`), and `hasMovedState` (runtime storage tracks a moved bit for `take`).
- **Value recursion:** inline nominal value cycles (e.g. `struct A { b: B }` / `struct B { a: A }`) are invalid and rejected by `IRVerifier` (`recursiveLayout`). Recursion through an indirection (`pointer`, `ref`, capture cell, buffer, channel, callable) is pointer-mediated and legal.

---

## 3. Drop / Deinit ABI

There is one indirect cleanup ABI for nominal values and all destructor entries:

- **`T_deinit(T*)` / `T_drop(T*)`:** the sole `self` parameter is passed indirectly as `IRType.ref(T)` with `IRParamPassMode.borrowMutable`. The VM invokes deinit frames with a ref-box argument. Struct/object deinit functions, synthesized union drop functions, and any lowered synchronized-object teardown helpers follow this ABI (`synchronized object` self is `.ref(.syncObjectType(id))`, not by-value; user-defined `deinit` remains disallowed on `synchronized object` in surface LILA).
- **Struct/object destructor records:** `IRDestructorRecord` carries `abi` (`.userDeinitThenFields` when a source `deinit` exists, else `.valueRecord`/`.none`), `deinitFunc`, and `dropsFieldsAfterDeinit`. Fields are dropped in reverse declaration order after `deinit` returns.
- **Unions:** when `needsDrop` is true, lowering synthesizes a tag-switched drop function `T_drop(T*)` stored in `IRUnionLayout.deinitFunc`; its body loads the union through `self`, reads the tag, switches on variants, and drops active variant fields that need drop. `IRUnionLayout.destructor.abi == .synthesizedUnionDrop`.
- **Recursive union C lowering:** value-recursive union fields that close a layout cycle back to their owning union (including cycles through struct/object fields) are emitted in C through refcounted `LilaRecBox_*` heap indirections. Construct/get/refField access, retain/release/drop, tracing, equality, and formatting dereference these boxes; special/built-in unions (`Optional`, `Result`, channel/reflect result unions) are never boxed internally, so the user-union side of a cycle carries the indirection. LilaVM continues to store recursive union values directly.
- **Drop instructions:** `IRInst.dropValue` and `dropIfLive` carry an `IRDropRecord` with the exact `type`, `needsDrop`, `destructor` record, and storage representation. `IRLayoutTable.dropRecord(for:)` is the single source of these records.
- **Drop table:** `typeNeedsDrop` returns true for single-owner pointers, invocations, thread handles, nominal layouts marked `needsDrop`, **closures/functions** (captures must be released; `destructorABI == .closureCaptures`), and **channel handles** (`destructorABI == .channelHandle`). Synchronized objects are shared handles and are not value-dropped (user `deinit` is disallowed on `synchronized object`; any synthesized teardown helper follows `T_deinit(T*)`).
- **Buffer storage drop contract:** buffer storage uses one IR-owned drop contract per element type (`IRBufferLayout`). The VM schedules buffer values as a single dedicated `dropBuffer` action driven by the stored strategy. `.none` returns immediately without scanning elements or pushing per-element drops (scalar/trivial elements). `.traverseElements` walks initialized slots once in reverse index order, skips `nil`/uninitialized slots, and drops each element using the stored element type/strategy (recursively for nested buffers and deinit frames). Buffers of deinit structs therefore drop elements last-to-first before continuing with outer fields.
- **Sync-handle RC ownership & backends:** The VM represents sync handles with Swift ARC-managed `VMSynchronizedBox` references, so copies/drops of struct/union/closure fields sharing a handle automatically retain/release via ARC (no manual IR refcount ops; synchronized object handles themselves are not value-dropped and user `deinit` never runs on synchronized object drop). The C backend uses generated `lila_retain_*`/`lila_release_*` helpers that already recurse struct fields and union variants (`needsCRelease` sees `syncObjectType`); RC-only aggregates (`typeNeedsDrop == false`), mixed aggregates (sync + `single`/other drop fields), deinit-bearing structs, and recursive unions must each retain/release every sync field exactly once with no double-release, and C parameter ABI retains RC parameters on entry and releases on exit according to pass mode. Copying/dropping a sync handle is effect-free (internal atomic refcount/ARC); only monitor calls and `Sync`-deinit drops emit `Sync`.

---

## 4. Monitor Trap/Unwind Contract

Monitor enter/exit (`lockMonitor`/`unlockMonitor`) is still explicitly balanced on all normal CFG paths and `return`. For trap/unreachable edges (runtime errors, `panic`, non-exhaustive match traps, etc.), IR carries an explicit unwinding contract:

- `IRFunction.monitorUnwind: IRMonitorUnwindContract` has `policy == .unlockActiveLIFO` when the function uses monitors, and deterministic per-site records `(blockID, instructionIndex or nil for terminator, monitors)` listing the active monitor stack at every trapping instruction/terminator where monitors are held.
- `IRBasicBlock.trapUnwindMonitors` lists the ordered active monitors that may need release on a trap edge from that block.
- **Backend contract:** if a trap/unreachable edge exits a frame, the backend must unlock every monitor held by that frame in reverse acquisition order (LIFO), equivalent to the VM's `frame.heldMonitors` cleanup. A non-VM backend can implement this by consulting the contract sites.
- `IRVerifier` recomputes the expected contract from CFG dataflow and rejects missing/stale metadata (`invalidMonitorUnwindContract`).

---

## 5. Verifier Checks

`IRVerifier.verify` validates:

- module/function/block/local/register/operand ID bounds and def-before-use;
- drop-guard, monitor, and region balance across CFG merges and returns;
- nominal IDs inside every `IRType` (locals, params, returns, captures, layout fields, globals, instruction inline types) and synchronized-object type IDs;
- function params/paramRegs agreement, method/init/deinit signature metadata agreement (including `T_deinit(T*)` self ABI and method `isMutating` self mode), and capture signature indices;
- layout ABI metadata consistency when finalized (sizes/alignments/offsets, union tag/payload, builtin layouts, buffer storage layouts, destructors, global drop/moved state);
- special-layout metadata validity: special kinds must carry all required role indices within field/variant bounds, `fsErrorRoles`/`reflectSideEffectRoles` must cover every variant, and channel result unions must store `channelElementType`; roles without a special kind are rejected;
- buffer storage drop metadata: `IRBufferLayout` size/alignment/needsDrop/destructor/strategy must match recomputation, and `IRDropRecord` destructor/buffer metadata must match `IRLayoutTable.dropRecord(for:)` for `dropValue`/`dropIfLive`;
- value-recursive layouts (unless explicitly disabled for the bytecode compiler's early comptime pass; direct verification defaults to rejecting them);
- callee arity and argument/result type compatibility (`callDirect`, `callIndirect`, `createInvocation`, `makeClosure`, intrinsics, `reflectMethod` numeric method IDs);
- union variant indices in `constructUnion`, `switchTag` (tracked from `getUnionTag` provenance), and union variant field indices;
- move/drop metadata (`IRDropRecord` type and `needsDrop` agreement).

---

## 6. Exact IR Types (No `.any`)

`IRType` and `IRBuiltinLayoutKind` have no `.any` case. Source/IR lowering emits exact types for every audited path (empty buffer literals, buffer-intrinsic pointer/ref wrappers, reflect descriptor method results, indirect calls, and unknown nominal/unsupported lookups throw `IRTypeLoweringError` instead of erasing). `IRVerifier` type compatibility no longer has an `.any` wildcard; synthetic/hand-built IR must use exact IR types, and buffer/intrinsic/reflect/verifier fixtures have been migrated accordingly. AST/checker diagnostic type descriptors (`LilaType`, `IRTypeDescriptor`) retain their existing source-level spellings; the removal applies to `IRType` and IR layout metadata only.

---

## 7. Generalized `take`, Consuming Methods & Drop Flags

- **`IRMethodEntry.isConsuming`:** Records `take fn` consuming receivers; `self` is passed by value (`.objectType`/`.unionType`), not `.ref(...)`, and ownership transfers into the callee.
- **`IRFunctionSignature.paramIsTake`:** Populated from AST function types and `IRFunction.params.map { $0.passMode == .ownedTransfer }` so indirect calls preserve `.ownedTransfer` semantics without dropping caller-side temporaries prematurely.
- **Zero-overhead drop flags & `pushConditionalDropGuard`:** `FunctionLowerer` classifies droppable locals/parameters/`self` into `.alwaysLive` (0 flags, unconditional `pushDropGuard`), `.alwaysMovedTopOfScope` (0 flags, guard popped at the unique unconditional move site), and `.needsFlag` (stack `Bool` `isMoveFlag` local with `pushConditionalDropGuard(reg:flag:)` covering normal exit, early `return`, `break`/`continue`, and VM trap unwind). `take comptime` invocation descriptor parameters skip drop guards because `setupComptimeInvParams` replaces them with non-droppable `.invocationInfo` slots.
- **C Backend `.uninitialized` Unions:** `case .uninitialized` emits sentinel tag `0xFFFFFFFFu` for `.unionType` so `storeRef(..., dropOld: true)` on first `init` assignment is a safe no-op matching `LilaVM`.
