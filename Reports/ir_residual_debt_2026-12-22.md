# IR/VM Residual Debt Fixes — 2026-12-22

- **Prompt archive:** `Prompts/IR_RESIDUAL_DEBT.md`
- **Context:** Resolved the three remaining IR/VM debt entries in `docs/CODE_HEALTH.md` in an isolated worktree (without editing `docs/CODE_HEALTH.md` or `docs/LANGUAGE_REFERENCE.md`, per task instructions).

## 1. IR-Owned Special-Layout Classification (`IRLayoutTable`)

- Added IR-owned metadata types in `LilaIR.swift`: `IRStructSpecialKind`/`IRStructFieldRoles` (`range`, `closedRange`, `start`/`end`), `IRObjectSpecialKind`/`IRObjectFieldRoles` (`array`, `fixedArray`, `slice`, `mutSlice`, `stringSlice`, `channelEndpoint`; numeric `storage`/`length`/`capacity`/`buffer`/`offset`/`base`/`byteOffset`/`byteLength`/`handle` roles), and `IRUnionSpecialKind`/`IRUnionVariantRoles` (`optional`, `result`, `fsError` role order, channel result unions with `channelElementType`, `reflectSideEffect`, `reflectPointerAccess`).
- Added `IRLayoutClassification.swift`: compile-time classifier uses canonical stdlib/builtin type names and declaration field order to populate special kinds and numeric role indices once during `LilaIRLowerer` layout registration (structs/unions/objects, reflect unions, synthetic reflect arrays). `IRLayoutTable.finalizeABI()` only fills metadata for legacy/hand-built layouts whose metadata is still empty.
- `VMTypeMetadata` now builds display kinds, channel result metadata, Optional/Result/FsError metadata, and reflection union metadata exclusively from stored special kinds/role indices; removed layout/field/variant name sniffing and mangled-name parsing. Channel metadata is keyed by canonical mangled type strings with lookup support for both `.generic` and `.custom` spellings. `VMIntrinsicsAndArithmetic` uses stored FsError role-to-code variant mappings; `VMChannelIntrinsics` uses the normalized channel metadata lookup and typed channel dropped-value drops.
- IR dump now emits `[special=...]` role annotations and a deterministic `-- Buffer Storage Drop Layouts --` section. `IRVerifier` validates special-kind metadata (required roles, bounds, role counts, channel element types) and compares special metadata against recomputed finalization.

## 2. `.any` Removed from `IRType` / IR Metadata

- Removed `IRType.any` and `IRBuiltinLayoutKind.any` plus all switches, drop/ABI/type helpers, builtin layout record, lowerer defensive paths, and verify/lowering compatibility wildcards.
- `IRVerifier.typesCompatible` no longer treats `.any` as matching every type; source lowering emits exact IR types and throws on unknown nominal/unsupported types.
- Migrated synthetic IR fixtures/tests (`LilaIRBoundaryAuditTests`, `LilaIRVerifierAndLayoutTests`, metadata tests) to exact types. AST/checker `LilaType`/`IRTypeDescriptor` diagnostic spellings remain unchanged.
- Updated `docs/language/IR_ABI.md` §6 to specify exact IR types with no `.any`.

## 3. Buffer-Storage Drop Contract & Dedicated VM Traversal

- Added `IRBufferDropStrategy` (`.none`, `.traverseElements`) and `IRBufferLayout` (`elementType`, size/alignment, `elementNeedsDrop`, `elementDestructor`, `skipsUninitializedSlots`, strategy).
- `IRLayoutTable.bufferLayouts` stores deterministic per-element-type contracts (collected from layouts/globals/all function types/instructions and refreshed by `IRModule.finalizeABI()`); `IRBufferLayout`/`IRDropRecord.bufferLayout` carries the contract on buffer drop records.
- `IRVerifier` validates buffer layout metadata against recomputation and checks `IRDropRecord` destructor/buffer metadata agreement; IR dump exposes each buffer layout and drop strategy.
- VM `DropAction` now has a dedicated `dropBuffer(elements:layout:remaining:)` action. `enqueueDrop` converts typed buffer values into this single action; scalar/no-drop buffers (`.none`) return with no element scan or per-element pushes. Non-trivial buffers traverse initialized slots once in reverse index order, skipping `nil`/uninitialized slots and preserving deinit ordering (including nested buffers and deinit frames). IR drop records, field/union/array storage, channel dropped values, buffer intrinsic replacements, invocation borrowed drops, and cell/ref replacements propagate exact IR types; runtime fallback derives a cheap strategy when no static type is available.

## Tests

- Added `Tests/LilaIRResidualDebtTests.swift` covering:
  - lowered special-layout and union-role metadata plus IR dump contents;
  - VM metadata using stored roles after layout/field renames (Array formatting, FsError role map);
  - verifier rejection of malformed special metadata and tampered buffer/drop metadata;
  - buffer layout strategies/sizes/destructors for scalar, deinit struct, and nested buffers;
  - VM single `dropBuffer` action for scalar no-op, deinit-struct buffer with uninitialized slots, and nested buffers with reverse deinit ordering;
  - `Array<Res>` deinit ordering across uninitialized capacity.
- Updated existing metadata/verifier/boundary tests for explicit special metadata and `.any` removal.

## Verification

- `swift build --build-tests` — 0 warnings.
- Full `swift test` (debug `-Onone`) — 756 tests, 0 failures.

## Findings / Caveats

- `docs/CODE_HEALTH.md` entries were intentionally left untouched per parent instructions; parent integration can remove the three resolved bullets.
- VM drop fallback for a buffer value with no static IR type infers no-drop vs traversal from non-nil runtime elements; all lowering/VM paths with type metadata use exact `IRBufferLayout` contracts.
