# Code Health Cleanup — 2026-12-22

- **Context:** Resolved all findings in `docs/CODE_HEALTH.md` from the 2026-12-20/2026-12-21 audits (Native Tuples, Channels, Pre-Backend IR & Stdlib Boundary, Diagnostic & SourceSpan Accuracy, Documentation & Language Reference), plus all debt entries from the earlier cleanup references in that file.
- **Related reports:** `Reports/audit_diagnostics_2026-12-21.md`, `Reports/audit_ir_boundary_2026-12-21.md`, `Reports/semantics_fixes_2026-12-22.md`, `Reports/runtime_intrinsic_metadata_fixes_2026-12-22.md`.

## 1. Diagnostics & SourceSpan Accuracy

- **Exact parser-recorded spans:** added `DiagnosticSyntaxSpans.swift` with a parser-side `ParserSyntaxRecorder` recording per-statement/expression occurrences (exact spans + normalized structural signatures + child nodes) without enlarging `LilaExpr`/`LilaStmt`. Instrumented expression/statement parsers and threaded exact span lookup through type checking, comptime evaluation, lowered AST (`CheckedExprSpanTable`), IR (`IRFunctionSourceSpans`), bytecode, VM runtime trap localization, monomorphized generic scopes, and stdlib generic call sites. Repeated identical subexpressions/calls, generics checked out of source order, and stdlib `compileError` sites now point at exact occurrences.
- **Task-isolated span storage:** replaced process-wide value-keyed span lookup with per-task stores keyed by current task identity and reset at compilation/execution boundaries, preserving public `LilaCompileError`/`LilaRuntimeError` case shapes. Added concurrency regression tests for equal diagnostic values produced concurrently at different spans.
- **Negative-test strength:** strengthened weak helpers/assertions in `LilaWhereModuleTests`, `LilaConcurrencyTests`, `LilaExternalIteratorsTests`, `LilaParserTests`, `LilaParserRegressionTests`, and remaining broad parser/compiler negative tests to require concrete variants/messages and `SourceSpan`/line-column assertions. Fixed `var` declaration syntax-error translation leaking `Parsing.Parse` wrapper text.
- **Tests:** added `Tests/LilaDiagnosticSpanPrecisionTests.swift`; updated existing span expectations to exact parser spans.

## 2. Native Tuples, Channels & Language Semantics

- **File-scope destructuring:** removed hidden `$__tuple_destructure` global expansion. `LilaIRLowerer` now registers one global per binding plus a single grouped initializer that evaluates the RHS once, moves non-copyable elements once, drops `_` discards in reverse order, preserves per-element `var` mutability/visibility, and classifies module-constant destructuring for compile-time evaluation; VM supports grouped runtime/lazy-comptime global initialization.
- **Borrowed tuple/variant views:** read-only pointer destructuring and borrowed match/loop pattern bindings now use `refField`/`refPointer` field references to original storage instead of pointers to copied field registers; VM read/write field refs support union payloads.
- **Fresh non-copyable rvalue ownership transfer:** non-copyable value parameters use owned-transfer mode; call-site lowering derives transfer from parameter types (including indirect/function-value calls), removes all channel name-prefix special cases, preserves partial drop guards for later-argument traps, and moves values through buffer/channel intrinsics. Fixes `Array.add(Res(...))` double-drop and alias/wrapper channel sends.
- **Bare `mut T` assignment/rebinding:** `checkVariableAssignment` accepts assignments through `.pointer(.local(isMutable: true), pointee)` bindings and lowers to immediate-pointee `refPointer` + `storeRef(dropOld:)`; supports `mut T` parameters/aliases/`for mut`, and 2-level `mut (single (const|mut) ptr U)` / `mut (multiple const ptr U)` / `mut (link U)` slots while preserving deep pointee/link immutability.
- **Drop-site `deinit` effects:** added aggregate `deinitEffects` computation across structs, objects, unions, generics, nested fields, buffers, tuples, pointers and containers; enforces `deinitEffects ⊆ allowedEffects` for owned locals/temporaries, destructuring discards, rvalue matches, and object/struct drops. `Pure` retains `pureViolation`; narrowed non-`Pure` callers receive a side-effect error. Local `struct` `deinit` inherits its enclosing callable's effect bound.
- **Tests:** added `Tests/LilaSemanticsFixesTests.swift`; existing tuple/channel/pointer/side-effect suites updated/kept green.

## 3. Pre-Backend IR & Stdlib Boundary

- **IR-native metadata:** added `IRValueTypes.swift` / `IRASTBridge.swift` with IR-owned pointer/visibility/reflection/effect/annotation/operator/type-descriptor/invocation-descriptor/callable-signature records. Removed stored AST/checker types from IR layouts, functions, params, globals, instructions, constants, and bytecode metadata; union method `isMutating` preserved.
- **Callable signatures & `.any` removal:** `IRType.function/.invocation/.threadHandle` carry signatures/capture descriptors; `lowerType` throws on unknown nominal/unsupported types instead of silently `.any`; source lowering emits exact types for empty buffers, buffer intrinsics, reflect descriptor calls, and indirect calls.
- **ABI layout/cleanup metadata:** `IRLayoutTable.finalizeABI()` computes deterministic sizes/alignments/offsets, union tag width/encoding & payload metadata, representations, builtin layout records (string/buffer/channel/closure/cell/invocation/thread/ref/info/any), global `needsDrop`/destructor/moved-state metadata, typed `IRDropRecord` on `dropValue`/`dropIfLive`, synthesized tag-switched union deinit functions, and a unified `T_deinit(T*)`/`T_drop(T*)` ref-self ABI including synchronized objects.
- **Monitor trap/unwind contract:** added `IRMonitorUnwindContract` per function and per-block `trapUnwindMonitors`; verifier recomputes/checks contract sites and IR dump exposes them.
- **Verifier hardening:** validates nominal IDs in all IR types, params/locals agreement, method/init/deinit signatures & self ABI, callee arity, operand type compatibility, union variant/field indices, layout/drop metadata agreement, and value-recursive layouts (`-Onone` synthetic fixtures updated). Reflection field references on union payloads are validated against variant field types.
- **Numeric method tables:** replaced object/union method dictionaries with ordered arrays, numeric `methodID`s, lookup helpers, deterministic `orderedMethods`, and numeric VM reflect-method dispatch.
- **Typed intrinsic results & FS errors:** `std.io`/`std.fs`/`std.env` intrinsics now materialize typed Lila values directly (`Optional<String>`, `Array<String>`, `Result<T, std.fs.FsError>`) with no positional `__Buffer<String>` status/payload envelopes or index decoding. Removed `decodeFsError`; `LilaFsErrorCode` numeric tags/variant names match `std.fs.FsError` declaration order with a cross-layer parity test.
- **VM numeric runtime metadata:** added `LilaVM/VMTypeMetadata.swift`, precomputing type/field/variant/method/channel/reflection metadata once so VM hot paths avoid runtime string/name-prefix lookups; removed runtime string dictionary method fallback.
- **Slice/StringSlice VM semantics:** `Slice`/`MutSlice` format active windows as `[elem0, ...]`; `StringSlice` formats logical substring text and `==`/`!=` compare logical UTF-8 byte spans across backing strings/offsets. `MutSlice` active-window equality is supported in VM equality where invoked.
- **Docs:** added `docs/language/IR_ABI.md`; updated `docs/language/STANDARD_LIBRARY.md`, `docs/language/BORROWING_AND_LIFETIMES.md`, `docs/language/CHANNELS.md`, `docs/language/SIDE_EFFECTS.md`, `docs/language/TUPLES.md`, and `docs/LANGUAGE_REFERENCE.md`.
- **Tests:** added `Tests/LilaIRBackendHardeningTests.swift`, `Tests/LilaVMRuntimeMetadataTests.swift`; updated IR/layout/verifier/boundary fixtures.

## 4. Verification

- `swift build --build-tests` — 0 warnings.
- Full `swift test` in debug (`-Onone`) — 746 tests, 0 failures (final run after integration).

## 5. Remaining Larger Restructurings

Logged as follow-up debt in `docs/CODE_HEALTH.md` (2026-12-22 section):
1. Explicit located-diagnostic wrapper and pruning of per-task diagnostic span store registry.
2. Parser-recorded spans for declaration-header/type-only diagnostics (currently expression/statement occurrences are exact).
3. IR-owned special-layout classification/field roles so VM type metadata does not classify by stdlib layout/field names at init.
4. Full `.any` removal from synthetic/legacy IR compatibility after fixture migration.
5. Buffer-storage-level destructor traversal for scalar buffers (currently element-driven for scalar buffer storage).
