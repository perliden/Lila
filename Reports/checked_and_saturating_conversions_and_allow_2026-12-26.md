# Checked & Saturating Numeric Conversions, `[trappingNumericConversion]`, and `@allow(...)`

- **Date:** 2026-12-26
- **Prompt:** [`Prompts/CHECKED_AND_SATURATING_CONVERSIONS_AND_ALLOW.md`](../Prompts/CHECKED_AND_SATURATING_CONVERSIONS_AND_ALLOW.md)

## Summary of Changes

### 1. Standard Library (`LilaStandardLibrary/std/convert/convert.lila`)
- Added `public union NumericConversionError implements Equatable = | OutOfRange | NotANumber | Infinite` (usable with generic `T: Equatable` helpers such as `std.assert.assertEq`).
- Added `@sideEffects(Pure)` checked numeric conversions with 1-to-1 parity with trapping `TargetType(expr)` across VM, `comptime`, and C codegen:
  - `tryConvert<From: Number, To: Number>(value: From) -> Result<To, NumericConversionError>`
  - `tryInt8`, `tryInt16`, `tryInt32`, `tryInt64`, `tryUInt8`, `tryUInt16`, `tryUInt32`, `tryUInt64`, `tryFloat32`, `tryFloat64`
  - `public alias tryInt = tryInt64`, `public alias tryFloat = tryFloat64`
- Added `@sideEffects(Pure)` saturating integer conversions (floating-point types intentionally excluded):
  - `saturatingConvert<From: Integer, To: Integer>(value: From) -> To`
  - `saturatingInt8`, `saturatingInt16`, `saturatingInt32`, `saturatingInt64`, `saturatingUInt8`, `saturatingUInt16`, `saturatingUInt32`, `saturatingUInt64`
  - `public alias saturatingInt = saturatingInt64`
- Implemented `tryConvert` and `saturatingConvert` using direct `reflect.name(From)` / `reflect.name(To)` comparisons inside single `comptime if ... else if ... else` chains and `comptime match`, avoiding repeated `comptime fn` helper evaluations per specialization and guarding post-check conversions with `@allow(trappingNumericConversion)`.

### 2. Bounded-Generic Numeric Conversions & `[trappingNumericConversion]`
- Extended `CallChecking.swift` and `ConstructorAndInferenceChecking.swift` so numeric-bounded generic type parameters (`Number`, `Integer`, `SignedInt`, `UnsignedInt`, `FloatingPoint`) can serve as source and/or target in `TargetType(expr)` conversions.
- Added `[trappingNumericConversion]` (Silent in `easy`, Warning in `moderate` and `laborious`, never escalates to Error):
  - Exempts concrete lossless pairs, bounded-generic lossless pairs (all `(f, t)` in `FromBound × ToBound` lossless), statically in-range untyped numeric literals (including unary `-` and parentheses), and `newtype` wrap/unwrap.
  - Warns on out-of-range untyped literals (keeping runtime traps intact), typed bindings, trapping bounded generics (single parametric warning for ordinary generics; winning elaborated branches for `comptime if`/`comptime match`), and inside `comptime fn` / `comptime { ... }`.
  - Omits `saturating*` hints whenever floating-point is possible and points to `std.convert.tryConvert<From, To>(...)` / `std.convert.saturatingConvert<From, To>(...)` when `To` is abstract.

### 3. `@allow(...)` Warning Suppression & `[whereShadowing]`
- **AST, Diagnostics & Cache (schema v5 → v6):**
  - Added `LilaWarningID` (6 always-warning IDs + 8 escalating IDs) and compact deterministic bitset `LilaAllowedWarnings` in `ASTTypesAndEffects.swift`.
  - Added indirect/boxed `.allowWarnings(AllowWarningsPayload)` statement node in `ASTExprAndStmt.swift`, `unwrappingAllow` / `unwrappingDocAndAllow` helpers, and explicit exhaustive handling across `ASTVisitorAndRewriter`, module system, type checker, `ScopeResolution`, `PostCheckAudits`, `WhereTypeInference`, `LoweredASTBuilder`, and diagnostics.
  - Added `LilaCompileError.Kind` cases `unknownAllowWarning(id:validIDs:)`, `allowErrorOnlyDiagnostic(id:)`, and `allowNotAllowed(_:)`.
  - Excluded `@allow` from `LilaAnnotations.rawNames` so it is invisible to `reflect.annotations` / `reflect.hasAnnotation`.
  - Updated cache DTOs, `LilaCompilationCache.swift` (`schemaVersion = 6`), `LilaStdlibResolutionCache.swift`, `LilaStdlibFrontendCache.swift`, `LilaUserDeclarationCache.swift`, and `Tests/LilaCacheDTOTests.swift` fixtures.
- **Parser (`LilaParser/`):**
  - Accepted `@allow(...)` in the prefix attribute loop on declarations (including `[public] open`, `local struct`, `sealed typespec`, object `let`/`var` fields, associated type bindings, behavioral `typespec` requirements, `fn init`, `deinit`, `operator`, `where` declarations), inline braced `module Name { ... }` (in either order with `@strictness(...)`), and statements (including single-statement match arms and statement-level `where`).
  - Relaxed doc-comment ordering so `///` and `/** ... */` may appear before, between, or after prefix `@...` attributes (still preceding visibility/modifiers).
  - Rejected empty `@allow()`, unknown IDs, error-only IDs (`tryForbidden`, `unexaminedResult`) with exact `SourceSpan`s, file-level `@allow(...)`, `else if`-level, parameter-level, pattern-level, expression-level, closure expressions, function types, `Invocation<R>` types, and visibility/modifiers before `@allow(...)`.
- **Multi-Pass Warning Threading:**
  - Threaded active `LilaAllowedWarnings` across `ModuleResolver` (`whereShadowing` — canonical ID added to existing `where` shadowing warning — plus `missingDocumentation`), `LilaTypeChecker` (`trappingNumericConversion`, `implicitNewtypeConversion`, monomorphized generics, winning `comptime if`/`comptime match` branches), and `LilaStrictnessChecker` (all strictness lints and release-mode `debugPrintInRelease`).
  - Enforced the "Warnings Only" invariant: suppression gates only `.warning` emissions, never errors (including escalating IDs under `@strictness(laborious)`).

### 4. Performance Improvement, Frontend Cache Fix & Code Health
- Added `tryFastEvalPureSelector` in `Sources/LilaCompiler/LilaTypeChecker/ComptimeElaborator.swift` to evaluate pure `reflect.name` / `reflect.typeOf` / boolean / string / equality selector expressions directly without lowering and compiling the entire program into a fresh `BytecodeModule`.
- Combined with streamlining `std/convert/convert.lila`, this reduced `testCheckedConversionsAll100PairsRuntimeAndComptime` from >200s (and >14% RAM) to **3.3s**, `testSaturatingConversionsRuntimeAndComptime` from 37.3s to **1.2s**, and `testNumericConversionErrorEquatableAndAliases` from 14.4s to **0.7s**.
- **Preloaded stdlib signature-readiness ordering fix:** Adding `comptime if` to `std.convert` placed it in `deferredComptimeModules`, disabling stdlib pruning when `std.convert` is opened and exposing a pre-existing ordering mismatch between cached and uncached builds. Fixed in `Sources/LilaCompiler/LilaStdlibFrontendCache.swift` and `Sources/LilaCompiler/LilaTypeChecker/ScopeResolution.swift` by collecting preloaded stdlib signature groups (`PreloadedStdlibSignatureGroups`) and readying them inside `retryDeferredInstantiations` (after `deferFunctionConstants` is restored) in the exact uncached interleaving order, resolving all `LilaPortableIRChunkTests` IR/C11 union ID mismatches (`union#47..61`).
- Logged `[Debt]` entries in `docs/CODE_HEALTH.md` for:
  - `ComptimeElaborator.evaluateSelectorExpr` O(N²) rebuild of all program declarations on non-fast-path selectors.
  - `ModuleResolver.deferredComptimeModules` module-granularity pruning bailout (should track deferred comptime control flow per declaration).

### 5. Documentation & Tests
- Updated living documentation:
  - `docs/LANGUAGE_REFERENCE.md` (§2, §11, §13)
  - `docs/language/STRICTNESS_LEVELS.md` (rule matrix, `[trappingNumericConversion]`, `[whereShadowing]`, relaxed doc-comment ordering, full `@allow(...)` section)
  - `docs/language/STANDARD_LIBRARY.md` (`std.convert` checked & saturating conversion APIs and exact boundary rules)
- Added comprehensive test suite `Tests/LilaCheckedConversionsAndAllowTests.swift` (11 test methods covering all 100 `(From, To)` checked conversion pairs in runtime & `comptime`, trapping parity, `NumericConversionError: Equatable`, saturating conversions & float rejection, bounded-generic conversions & `[trappingNumericConversion]`, all 6 always-warning IDs including release-mode `debugPrintInRelease` and `[whereShadowing]`, all 8 escalating IDs and non-suppression in `laborious`, placements/doc-comment ordering/reflection exclusion/`comptime if` inheritance, rejected positions, and validation errors with exact `SourceSpan`s).

## Verification Findings
- **`swift build --build-tests`:** Completed with **0 warnings** and exit code 0 across all library, executable, and test targets.
- **`LilaCheckedConversionsAndAllowTests`:** 11/11 passed.
- **`LilaPortableIRChunkTests`:** 7/7 passed after the `retryDeferredInstantiations` ordering fix.
- **Full `swift test` (debug `-Onone` mode):** **1,023/1,023 tests passed** (0 failures, 0 unexpected) in 571.844 seconds.
- **Other observations:**
  - Built-in `Result<T, E>` does not declare `implements Equatable` (it supports built-in `==`/`!=` directly, while `NumericConversionError` implements `Equatable` for generic `T: Equatable` helpers).
  - Entry files are exempt from `[missingDocumentation]` per `ModuleResolver.swift:436`, so the laborious `missingDocumentation` non-suppression test uses a named `module docs_test` header.
