# Code Health Residual Debt Cleanup — 2026-12-22

- **Prompt archive:** `Prompts/CODE_HEALTH_RESIDUAL_DEBT.md`
- **Context:** Resolved all five remaining debt entries in `docs/CODE_HEALTH.md` from the 2026-12-22 post-cleanup section.
- **Related reports:** `Reports/located_diagnostic_error_wrapper_2026-12-22.md`, `Reports/ir_residual_debt_2026-12-22.md`.

## 1. Per-Instance Diagnostic Spans / Store Removal

- Converted `LilaCompileError` and `LilaRuntimeError` to structs carrying a nested `Kind` enum plus stored `span: SourceSpan?`; preserved case-style static factories, identical descriptions, and kind-only `Equatable` so construction and equality assertions remain ergonomic.
- Deleted `LilaDiagnosticSpanStore` and its task-keyed registry from `LilaAST/SourceSpan.swift`; removed all attach/reset/lookup side-table calls.
- Span localization now returns copied errors via `withSpan(_:)` through the type checker, module resolver/tree builder, comptime evaluator, VM traps, and worker-task error wrapping.
- Migrated compiler/test error pattern matches to `.kind`.
- Added regression tests for manual equal-error isolation, stable repeated span queries, concurrent compile/runtime tasks, task/await boundaries, and thread-error span propagation.

## 2. Declaration Header & Type-Node Parser Spans

- Extended `DiagnosticSyntaxSpans.swift` with `SyntaxSpanKind` and parser-recorded spans for type annotations, type names/arguments, generic argument lists, parameters, fields, variants, declaration names/headers, alias targets, module paths, and typespec requirements.
- Instrumented `LexiconAndPrimitives.swift`, `StatementAndDeclParsers.swift`, `TypespecAndGenericParsers.swift`, and `LilaParser.swift` (including end indices for parser error spans).
- Threaded declaration/field/parameter/type header contexts through `LilaTypeChecker`, `ScopeResolution`, `StatementChecking`, `GenericMonomorphization`, `TypeEnv`, module tree/resolver, and comptime type-origin fallback.
- Diagnostics raised from declaration headers/type-only syntax (e.g. `FixedArray<Int, -2>` in a signature, unknown field/param/return types, duplicate declarations/parameters, bad alias/newtype targets, missing documentation/side effects, public signature exposure) now point at the exact offending parser occurrence instead of falling back to the declaration start/message quote.
- Added `Tests/LilaHeaderDiagnosticSpanTests.swift` with exact line/column/length assertions.

## 3. IR-Owned Special-Layout Roles, Exact IR Types & Buffer Storage Drop

- Added IR-owned special-layout metadata (`IRStructLayout.specialKind/fieldRoles`, `IRObjectLayout.specialKind/fieldRoles`, `IRUnionLayout.specialKind/variantRoles`) populated once during lowering via `IRLayoutClassification.swift` for ranges, Array/FixedArray/Slice/MutSlice/StringSlice, channel endpoints, Optional/Result, channel result unions, FsError, and reflection unions.
- `VMTypeMetadata` and VM runtime paths now consume stored numeric roles/variant IDs rather than layout/field/variant name sniffing. IR dump/verifier validate the metadata.
- Removed `IRType.any` and `IRBuiltinLayoutKind.any` entirely, including lowering/verifier/VM compatibility wildcards; migrated synthetic IR fixtures/tests to exact IR types.
- Added `IRBufferDropStrategy`, `IRBufferLayout`, `IRLayoutTable.bufferLayouts`, and `IRDropRecord.bufferLayout`; `finalizeABI`/verifier/dump cover the contracts. VM uses one dedicated `dropBuffer` action driven by the stored layout strategy (no-op for scalar/trivial buffers; reverse slot traversal for non-trivial initialized elements, skipping uninitialized slots).
- Updated `docs/language/IR_ABI.md` (§1 special-layout roles, §2 buffer storage layouts, §3 buffer drop contract, §5 verifier checks, §6 exact IR types).
- Added `Tests/LilaIRResidualDebtTests.swift`; updated IR/layout/verifier/VM runtime metadata tests.

## Integration / Verification

- Integrated workstream commits into `main`, resolving conflicts between the new struct errors and header/type span propagation.
- `swift build --build-tests` — 0 warnings.
- Full `swift test` in debug (`-Onone`) — 772 tests, 0 failures.
- No open `docs/CODE_HEALTH.md` entries remain.
