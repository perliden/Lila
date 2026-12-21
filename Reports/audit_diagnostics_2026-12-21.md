# Diagnostic & SourceSpan Accuracy Audit

- **Date:** 2026-12-21
- **Subsystem:** Diagnostics, `SourceSpan` propagation, CLI error rendering, VM runtime traps, negative-test assertions
- **Audited Files:**
  - `Sources/LilaCompiler/LilaTypeChecker/Diagnostics.swift`
  - `Sources/LilaCompiler/LilaAST/ASTTypesAndEffects.swift`
  - `Sources/LilaCompiler/LilaAST/SourceSpan.swift`
  - `Sources/LilaCompiler/DiagnosticSourceSpan.swift` *(new)*
  - `Sources/LilaCompiler/LilaTypeChecker.swift`
  - `Sources/LilaCompiler/LilaTypeChecker/ExpressionChecking.swift`
  - `Sources/LilaCompiler/LilaTypeChecker/StatementChecking.swift`
  - `Sources/LilaCompiler/LilaTypeChecker/ScopeResolution.swift`
  - `Sources/LilaCompiler/LilaTypeChecker/GenericMonomorphization.swift`
  - `Sources/LilaCompiler/LilaTypeChecker/CallChecking.swift`
  - `Sources/LilaCompiler/LilaTypeChecker/ClosuresAndWhere.swift`
  - `Sources/LilaCompiler/LilaTypeChecker/MemberAndOperatorChecking.swift`
  - `Sources/LilaCompiler/LilaTypeChecker/PostCheckAudits.swift`
  - `Sources/LilaCompiler/LilaModuleSystem/ModuleTreeBuilder.swift`
  - `Sources/LilaCompiler/LilaModuleSystem/ModuleResolver.swift`
  - `Sources/LilaCompiler/LilaModuleSystem/ModuleTreeModel.swift`
  - `Sources/LilaCompiler/LilaAST/ASTDeclarations.swift`
  - `Sources/LilaCompiler/LilaRuntime.swift`
  - `Sources/LilaCompiler/LilaVM.swift`
  - `Sources/LilaCompiler/LilaVM/VMExecutionLoop.swift`
  - `Sources/LilaCompiler/LilaVM/VMIntrinsicsAndArithmetic.swift`
  - `Sources/LilaCompiler/LilaVM/VMValuesAndBoxes.swift`
  - `Sources/LilaCompiler/LilaVM/VMChannelIntrinsics.swift`
  - `Sources/LilaCompiler/LilaVMComptimeEvaluator.swift`
  - `Sources/LilaCompiler/LilaIRLowerer/ExpressionLowering.swift`
  - `Sources/LilaCLI/main.swift`
  - `Tests/LilaDiagnosticsAuditTests.swift` *(new)*
  - Existing negative-test suites in `Tests/`
- **Verification:** `swift build --build-tests` (0 warnings), full `swift test` in debug (`-Onone`) — see Verification at end.

---

## 1. Span Coverage

### 1.1 What Was Wrong

- `LilaCompileError` and `LilaRuntimeError` carried no source position. Only `LilaParseError` and module warnings had spans; type errors, pointer/borrow-lock conflicts, and VM traps printed bare messages with no file/line/column.
- `LilaParsedFile` did not retain original source text or the lexer token stream after parsing, so the checker and VM had no path back from a failing expression/instruction to its token span.
- `LilaRunner.run(source:)` discarded the `SourceSpanTable` produced by `parseLilaWithSpans` and routed through the statement-only checking entry point.
- Module-level resolver errors (`strictnessMissingDocumentation`) were thrown before any checker span context existed.

### 1.2 Fixes Applied

1. **Retained source/token metadata through compilation:**
   - `LilaParsedFile` now carries optional `source` text and pre-lexed `tokens` (defaulting to empty for synthesized files).
   - `LilaModuleTree` records `fileSources`/`fileTokens` keyed by file path/name; `LilaRunner.parseSourceFiles`, `run(source:)`, and stdlib caching populate them.
   - `LilaTypeChecker.checkAndLowerProgram(files:)` builds a `DiagnosticSourceIndex` and maps each flattened top-level statement back to its declaration `SourceSpan` via `ProgramSymbolIndex`/`tree.declSpans`.
2. **Exact expression-first localization (`DiagnosticSourceSpan.swift`):**
   - Projects the currently checked `LilaExpr`/`LilaStmt` into token anchors (literals, identifiers, member/method/call chains, operators, ranges, conversions, `take`/`try`/reflection prefixes, pattern names) and matches them inside the declaration span with context scoring (prefers `:=`/`return`/call positions, penalizes declaration-name positions and cross-line matches, and honors a per-declaration search offset).
   - `checkExprFull` wraps each expression check and `checkStatement` wraps each statement check, attaching the innermost matching span to the thrown `LilaCompileError` before unwinding. Declaration/header errors fall back to quoted tokens from the diagnostic message (`locate(diagnosticMessage:)`), then the declaration span.
   - `PostCheckAudits` and `LilaVMComptimeEvaluator.evaluatePass` also attach spans for errors raised after body checking (e.g. definite return, generic-instantiation `compileError`).
3. **Runtime trap localization:**
   - `LilaVM` receives user source/token metadata from `LilaRunner.executeCheckedProgram`.
   - The VM execution loop catches `LilaRuntimeError` around each instruction and locates the failing token via the failing `BytecodeOp`, per-frame opcode execution counts (so repeated `div`/`+`/`Int8(...)`/call sites select the failing occurrence), scalar argument hints for stdlib index traps, and the call stack (searching caller frames when the trap originates inside stdlib, e.g. subscript `a[5]` → `Array.get` → `__trap("Array index out of bounds")`).
   - Runtime spans cover division/modulo by zero, arithmetic overflow, numeric conversion overflow, shift errors, subscript/bounds traps, and `panic`/`__trap` messages.
4. **Structured access and CLI rendering:**
   - Added `LilaCompileError.span` and `LilaRuntimeError.span` (backed by a bounded process-wide side table keyed by diagnostic value so existing enum case shapes/equality/pattern matching stay source-compatible).
   - The CLI prefixes compile/runtime diagnostics with `SourceSpan.description` (`file:line:column:`) when a span is available.
   - Module-resolver `missingDocumentation` errors now attach the declaration span before throwing.
   - Worker-thread runtime trap spans are preserved onto the wrapping `threadError`.

### 1.3 Verification Examples

- `let x: Int32 := "hi"` → span at the `"hi"` literal (`2:21`, length 4).
- Borrow-lock conflict `xs.add(4)` while `v` holds a read borrow → span at `xs` in `xs.add(4)`, not the `let v` declaration.
- `map`/`for..in` iterator conflict → no `$__iter_*` name; span at the mutation site.
- `1 div 0`, `x + y` overflow, `Int8(999)` conversion overflow, `a[5]` bounds trap → spans at `div`, `+`, `Int8(`, and `[` respectively.

---

## 2. No Leaked Compiler Internals / Canonical Type Spellings

### 2.1 What Was Wrong

- Generic monomorphization recursion errors used raw mangled keys (`Box__mono<Int64>`), and monomorphized object/union member display names used `mangled`.
- Runtime `undefinedFunction` printed `fn#<id>`; VM value type names and intrinsic mismatches printed `__Buffer`, `__Buffer/Int64`, `__ChannelHandle<...>`.
- `LilaRuntimeError.uninitializedField` / `cannotAssignToImmutableField` printed `#<fieldIndex>` instead of field names.
- Borrow-lock and liveness errors could interpolate synthetic variables (`$__iter_coll#N`, `$__iter#N`, `$__for_iter_lock`, `$__tuple_destructure`, `__stmt_closure_*`, `__inv_meta`), and callable diagnostics could expose raw canonical keys (`method:Type.m`, `func:...`, `outer.where.helper`, `__fpN.` fileprivate prefixes, `foo#N`).
- Tuple type spelling special-cased `Int64`/`Float64` to `Int`/`Float` while scalar `descriptionName`/`reflect.name(Int)` used `Int64`/`Float64`.

### 2.2 Fixes Applied

1. **Canonical type renderer (`LilaType.displayName(forStoredTypeName:)`):**
   - Decodes internal mangled stored type names (`.custom` from runtime erasure): `Foo__mono<...>` → `Foo<...>`, `__Tuple<...>` → `(T1, T2)`, `__Buffer$T` → `Array<T>`, `__ChannelHandle$T` → `ChannelHandle<T>`, local/pointer wrappers (`SingleMutPtr<...>`, `View<...>`, `Local<...>`, `Mut<...>`), including trailing `.member` suffixes.
   - Removed the tuple `Int`/`Float` alias special case so tuple names match scalar canonical spellings (`(Int64, String)`), updated `Specifications/TUPLES.md` and the tuple reflection test.
   - `.buffer`/`.channelHandle` descriptions now render `Array<T>`/`ChannelHandle<T>` instead of `__Buffer`/`__ChannelHandle`.
2. **Diagnostic formatting utility (`LilaDiagnosticFormatting`):**
   - `displayName` / `callableDisplayName` map synthetic locals (`$__iter_*`, `$__iter_coll#N`, `$__iter`, `$__for_iter_lock`, `$__tuple_*`, `$__keep`, `__inv_meta`, `__stmt_closure_*`), operators (`__op_add_2` → `operator +`, etc.), `fn#N`, fresh `name#N` suffixes, fileprivate `__fpN.` prefixes, and `outer.where.helper` → `outer.helper`.
   - Applied at throw sites and as a defensive `canonicalMessage` pass in `LilaCompileError.description`, `LilaCompileWarning.description`, and `LilaRuntimeError.description`, including embedded `__mono`/`__Tuple` decoding.
3. **Compiler throw-site fixes:**
   - `GenericMonomorphization` uses canonical `type.descriptionName` for recursion-limit errors and mono member display names; `CallChecking` builds canonical specialization display names and uses them for strictness/definite-return diagnostics.
   - `ClosuresAndWhere` no longer reports `pending.mangledName` for statement-level `where` closures.
   - `StatementChecking` uses the callable display name rather than internal `ctx.callable.key` for lifetime/link-borrow errors.
   - `ExpressionChecking` displays canonical function names for compile-time function-as-value errors.
   - `ConstructorAndInferenceChecking`/`CallChecking` mangled type/argument payloads are decoded by `undefinedType`/`comptimeArgumentRequired`/`cannotInferTypeArgument` descriptions.
4. **VM runtime fixes:**
   - `pushCallFrame` no longer emits `fn#id`; invalid IDs report `undefined function` without an internal identifier, while valid `VMValue`/field diagnostics render decoded struct/object/union names.
   - VM intrinsic expected types changed from `__Buffer/Int64` to `Array<Int64>`, etc.; `typeName` decodes generic nominal names and channel handles.
   - `uninitializedField` / `cannotAssignToImmutableField` resolve the field name from the module layout rather than printing `#index`.
   - Channel result-layout errors use `LilaType.descriptionName` (`SendResult<Int64>`) rather than mangled union keys; `strippedFunctionName` sanitizes display names and no longer falls back to `fn#id`.
   - `LilaVMComptimeEvaluator` no longer advertises internal `__Buffer` in `reflect.elementType` errors.

---

## 3. Test Assertion Strength

### 3.1 Audited Weak Patterns

- Literal `XCTAssertTrue(err is LilaCompileError)` assertions that accepted any compile error.
- `assertCompileError` helpers in `LilaStep6Tests` (accepted any `LilaCompileError`) and `LilaChannelsTests` (only checked non-empty description).
- `assertThrowsAsync(try await ...)` calls with no error-checking closure.
- Negative tests with no `SourceSpan` assertion even for diagnostics that carry spans.

### 3.2 Fixes Applied

- Added `Tests/LilaDiagnosticsAuditTests.swift` with:
  - exact `LilaCompileError.span` line/column/length assertions for type mismatch and borrow-lock conflicts;
  - exact `LilaRuntimeError.span` assertions for division by zero, integer overflow, conversion overflow, and array bounds traps;
  - canonical tuple spelling assertions (diagnostic values and `reflect.name`);
  - synthetic/mangled-name hygiene assertions for `$__iter_*`, `#N`, `fn#N`, `__op_*`, `__mono`, `__Tuple`.
- Strengthened all `XCTAssertTrue(err is LilaCompileError)` sites to assert the concrete enum case/equality (`LilaArithmeticAndBitwiseTests`, `LilaStep4Tests`, `LilaRuntimeTests`, `LilaSynchronizedObjectTests`, `LilaStep6Tests`).
- Converted `LilaStep6Tests.assertCompileError` to require an exact `expected: LilaCompileError` and updated all call sites; converted `LilaChannelsTests.assertCompileError` to require a case-matching predicate plus non-nil `span` and updated all call sites (including the rejected-transferability loop, accepting either `pointerError` or stdlib `comptimeError` transfer-check messages).
- Strengthened deinit-effect tests in `LilaPointerTests` to assert `sideEffectNotPermitted` / `methodExceedsObjectEffects`, and replaced `LilaStep6Tests` closure-parameter test's unhandled throw with a concrete `closureError` assertion.
- Parser-heavy suites still have some broad helpers/calls; logged in `docs/CODE_HEALTH.md` for follow-up rather than rewriting hundreds of parser regression cases in this pass.

---

## 4. Verification

- `swift build --build-tests` — 0 warnings.
- `swift test` (full suite, debug `-Onone`) — 713 tests, 0 failures.
