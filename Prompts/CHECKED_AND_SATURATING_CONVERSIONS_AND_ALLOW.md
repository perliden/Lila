# Checked & Saturating Numeric Conversions, `[trappingNumericConversion]`, and `@allow(...)` Specification

**Status:** Implementation-ready specification (reconciled against `docs/LANGUAGE_REFERENCE.md` §1–§14, body-level `comptime if` / `comptime match`, IEEE 754 semantics, and review clarifications resolved 2026-12-26)

---

## 1. Overview

This specification adds three cohesive features to LILA:

1. **Checked numeric conversions (`std.convert.try*`):** `@sideEffects(Pure)` helpers returning `Result<To, NumericConversionError>` with 1-to-1 parity with trapping `TargetType(expr)` conversions.
2. **Saturating integer conversions (`std.convert.saturating*`):** `@sideEffects(Pure)` `Integer -> Integer` helpers clamping out-of-range values to the destination type's minimum or maximum bound.
3. **`[trappingNumericConversion]` + `@allow(...)`:** A `@strictness` warning on potentially trapping `TargetType(expr)` conversions (`moderate` and `laborious`), paired with a general `@allow(...)` annotation scoped strictly to declarations and statements (no file-level `@allow(...)`) for suppressing warning-level diagnostics without ever suppressing compile errors.

Zero new IR opcodes, bytecode instructions, or VM intrinsics are required.

---

## 2. `std.convert`: Checked & Saturating Numeric Conversions

> **Module path:** The existing standard library file is `LilaStandardLibrary/std/convert/convert.lila`. All new types, functions, and aliases below live in that file.

### 2.1 Error Union

```lila
public union NumericConversionError implements Equatable =
    | OutOfRange
    | NotANumber
    | Infinite
```

- Explicitly declares `implements Equatable` so it works in generic `T: Equatable` helpers (such as `assertEq`), since LILA has no structural duck typing.
- Satisfies `Escapable`, `Copyable`, `NoDeinit`, `Frozen`, is printable, and supports built-in `==` / `!=`.

### 2.2 Checked Conversions (`Number -> Number`)

```lila
@sideEffects(Pure)
public fn tryConvert<From: Number, To: Number>(value: From) -> Result<To, NumericConversionError>

@sideEffects(Pure) public fn tryInt8<From: Number>(value: From) -> Result<Int8, NumericConversionError>
@sideEffects(Pure) public fn tryInt16<From: Number>(value: From) -> Result<Int16, NumericConversionError>
@sideEffects(Pure) public fn tryInt32<From: Number>(value: From) -> Result<Int32, NumericConversionError>
@sideEffects(Pure) public fn tryInt64<From: Number>(value: From) -> Result<Int64, NumericConversionError>
@sideEffects(Pure) public fn tryUInt8<From: Number>(value: From) -> Result<UInt8, NumericConversionError>
@sideEffects(Pure) public fn tryUInt16<From: Number>(value: From) -> Result<UInt16, NumericConversionError>
@sideEffects(Pure) public fn tryUInt32<From: Number>(value: From) -> Result<UInt32, NumericConversionError>
@sideEffects(Pure) public fn tryUInt64<From: Number>(value: From) -> Result<UInt64, NumericConversionError>
@sideEffects(Pure) public fn tryFloat32<From: Number>(value: From) -> Result<Float32, NumericConversionError>
@sideEffects(Pure) public fn tryFloat64<From: Number>(value: From) -> Result<Float64, NumericConversionError>

public alias tryInt = tryInt64
public alias tryFloat = tryFloat64
```

**Exact 1-to-1 Parity With `TargetType(expr)`:** For every numeric pair `(From, To)` and value `v`, `tryConvert<From, To>(v)` returns `Ok(To(v))` if and only if `To(v)` succeeds without trapping, and `Err(...)` if and only if `To(v)` would trap with a conversion overflow:

- **Lossless / identity pairs** (`T -> T`, signed → wider signed, unsigned → wider unsigned, unsigned → strictly wider signed, `Float32 -> Float64`, any `Integer -> Float`): always return `Ok(To(value))`.
- **Narrowing / cross-sign `Integer -> Integer`:** return `Ok(To(value))` when `value` lies within `To`'s representable range, otherwise `Err(OutOfRange)`. Check bounds using exact literal values in type `From` (never mixed-type arithmetic):
  - Signed → narrower signed: compare against `To`'s exact min and max literals (both fit in `From`).
  - Unsigned → narrower unsigned: compare `value > ToMax` (lower bound `0` is always satisfied).
  - Signed → unsigned: reject `value < 0`; if `From` is strictly wider than `To`, also reject `value > ToMax`.
  - Unsigned → signed (when `From` width ≥ `To` width): reject `value > ToMax` (lower bound `0` is always satisfied).
- **`Float -> Integer` (truncates toward zero):**
  - Widen `Float32` to `Float64` first (`let d := Float64(value)`). Widening `Float32 -> Float64` is lossless for every bit pattern (including `-0.0`, subnormals, `NaN`, and `±inf`), halves the float-to-int logic, and eliminates `Float32` 24-bit significand rounding bugs (e.g., `Int32.max` rounding up to `2147483648.0` and `-2147483649.0` rounding to `-2147483648.0`, which would falsely reject `Int32.min`).
  - Check `NaN` strictly before `Infinite`:
    ```lila
    if d != d { return Err(NotANumber) }
    if (d - d) != 0.0 { return Err(Infinite) }
    ```
    `d != d` must run first because `NaN - NaN` is `NaN`, making `(d - d) != 0.0` also true for `NaN`. Use `(d - d) != 0.0` rather than `1.0 / 0.0` because LILA intentionally traps on floating-point division by zero.
  - **Unsigned negative check:** When `To` is unsigned, reject `d < 0.0` (e.g., `-0.5`) with `Err(OutOfRange)`. `-0.0 < 0.0` is false, so `-0.0` succeeds and yields `Ok(0)`, matching `TargetType(-0.0)`.
  - **Exact pre-truncation bounds** (verified bit-for-bit against both `LilaVM`'s `convertFloatToInt` in `Sources/LilaCompiler/LilaVM/VMIntrinsicsAndArithmetic.swift` and `Runtime/C/lila_runtime.h`'s `lila_conv_f64_to_*`):
    - `Int8`: `d > -129.0` and `d < 128.0`
    - `Int16`: `d > -32769.0` and `d < 32768.0`
    - `Int32`: `d > -2147483649.0` and `d < 2147483648.0`
    - `Int64`: `d >= -9223372036854775808.0` and `d < 9223372036854775808.0`
    - `UInt8`: `d >= 0.0` and `d < 256.0`
    - `UInt16`: `d >= 0.0` and `d < 65536.0`
    - `UInt32`: `d >= 0.0` and `d < 4294967296.0`
    - `UInt64`: `d >= 0.0` and `d < 18446744073709551616.0`
  - Out-of-bounds values return `Err(OutOfRange)`.
- **`Float64 -> Float32`:**
  - `NaN`, `+inf`, `-inf` → `Ok(Float32(value))` (preserves non-finite IEEE 754 values, matching `Float32(expr)`).
  - Finite values: verified against both `VMIntrinsicsAndArithmetic.swift:convertNumeric` and `Runtime/C/lila_runtime.h:lila_conv_f64_to_f32`, which both convert via IEEE 754 round-to-nearest, ties-to-even and trap when `d.isFinite && !Float(d).isFinite`. The exact overflow midpoint is `(2 - 2^-24) * 2^127 = 340282356779733661637539395458142568448.0` (values strictly below that midpoint in magnitude round to finite `Float32.max` / `-Float32.max`; values at or beyond it overflow to `±inf`). Finite values outside that cutoff return `Err(OutOfRange)`; finite values within it return `Ok(Float32(value))`.

### 2.3 Saturating Conversions (`Integer -> Integer` Only)

```lila
@sideEffects(Pure)
public fn saturatingConvert<From: Integer, To: Integer>(value: From) -> To

@sideEffects(Pure) public fn saturatingInt8<From: Integer>(value: From) -> Int8
@sideEffects(Pure) public fn saturatingInt16<From: Integer>(value: From) -> Int16
@sideEffects(Pure) public fn saturatingInt32<From: Integer>(value: From) -> Int32
@sideEffects(Pure) public fn saturatingInt64<From: Integer>(value: From) -> Int64
@sideEffects(Pure) public fn saturatingUInt8<From: Integer>(value: From) -> UInt8
@sideEffects(Pure) public fn saturatingUInt16<From: Integer>(value: From) -> UInt16
@sideEffects(Pure) public fn saturatingUInt32<From: Integer>(value: From) -> UInt32
@sideEffects(Pure) public fn saturatingUInt64<From: Integer>(value: From) -> UInt64

public alias saturatingInt = saturatingInt64
```

- Values below `To`'s minimum clamp to `To`'s minimum (e.g., `saturatingUInt8(-5) == 0`, `saturatingInt8(-200) == -128`).
- Values above `To`'s maximum clamp to `To`'s maximum (e.g., `saturatingUInt8(300) == 255`, `saturatingInt8(200) == 127`).
- Lossless / identity pairs convert directly without branching.
- Floating-point inputs are intentionally excluded (`From: Integer, To: Integer`) so `NaN` never silently maps to an arbitrary integer.

### 2.4 Pure-LILA Implementation via `comptime if`

Implement `tryConvert` and `saturatingConvert` in `LilaStandardLibrary/std/convert/convert.lila` using body-level `comptime if` and `reflect.typeOf(From)` / `reflect.typeOf(To)`, guarding post-check `To(value)` conversions with `@allow(trappingNumericConversion)`. Because `comptime if` prunes inactive branches during monomorphization, each concrete `(From, To)` specialization lowers to only the minimal range check (or a direct cast for lossless pairs) and behaves identically in `LilaVM`, `comptime`, and C codegen.

### 2.5 Bounded-Generic Numeric Conversions (`TargetType(expr)`)

Extend `TargetType(expr)` in the type checker (`CallChecking.swift` and `ConstructorAndInferenceChecking.swift`) so numeric-bounded generic type parameters (`Number`, `Integer`, `SignedInt`, `UnsignedInt`, `FloatingPoint`, or any typespec implying them) are accepted as source (`From`) and/or target (`To`) in ordinary generic functions, lowering to concrete `.numericConvert` during monomorphization (in addition to `comptime if` specializations).

---

## 3. Strictness Lint: `[trappingNumericConversion]`

| Conversion Category | `easy` | `moderate` | `laborious` |
| :--- | :--- | :--- | :--- |
| Lossless concrete numeric conversion (`T -> T`, signed → wider signed, unsigned → wider unsigned, unsigned → strictly wider signed, `Float32 -> Float64`, any `Integer -> Float`) | Silent | Silent | Silent |
| Lossless bounded-generic conversion (every concrete pair in `FromBound × ToBound` is lossless — see below) | Silent | Silent | Silent |
| **Statically in-range** untyped compile-time numeric literal conversion (including unary negation & parentheses: `Int8(-1)`, `Int8(-128)`, `Int8((-1))`, `UInt8(255)`, `Float32(-3.14)`) | Silent | Silent | Silent |
| Potentially trapping numeric conversion (narrowing int, signed ↔ unsigned other than unsigned → strictly wider signed, `Float -> Integer`, `Float64 -> Float32`, **out-of-range** untyped numeric literals such as `Int8(200)`, `Int8(-129)`, `UInt8(-1)`, `UInt8(-0.5)`, `Int8(128.0)`, `Float32(1.0e100)`, typed bindings like `let n: Int := 1; Int8(n)`, or bounded generics where at least one concrete `(From, To)` pair can trap) | Silent | Warning | Warning |

- **Bounded-generic upper-bound check:** Inspect the typespec upper bounds of `From` and `To`; stay silent whenever every concrete `(f, t)` pair in `FromBound × ToBound` converts without trapping.
  - Silent examples:
    - `T: Number | Integer | SignedInt | UnsignedInt | FloatingPoint` → `Float64`
    - `T: Integer | SignedInt | UnsignedInt` → `Float32`
    - `T: SignedInt` → `Int64`
    - `T: UnsignedInt` → `UInt64`
  - Warning examples:
    - `T: UnsignedInt` → `Int64` (fails on `UInt64`)
    - `T: Number` → `Int32`
    - `From: Number, To: Number`
- **Template warning deduplication:** For ordinary (non-`comptime if` / `comptime match`) generic functions, emit `[trappingNumericConversion]` **once** during parametric checking (suppressing duplicate warnings on monomorphized copies via `isCheckingMonomorphizedCopy`, matching `debugPrintInRelease`). For generics containing `comptime if` / `comptime match`, parametric checking is deferred so each specialization's winning branch is checked directly.
- **Literal exemption scope:** Exempt **only statically in-range** untyped numeric literals (including unary `-` and grouping parentheses). Out-of-range untyped numeric literal conversions (`Int8(200)`, `Int8(-129)`, `UInt8(-1)`, `UInt8(-0.5)`, `Int8(128.0)`, `Float32(1.0e100)`) **do** emit `[trappingNumericConversion]` in `moderate`/`laborious`, while preserving their existing runtime-trap behavior (they are not turned into compile errors). Typed bindings (`let n: Int := 1; Int8(n)`) and general expressions also warn.
- **`comptime` contexts:** Applies identically inside `comptime fn` and `comptime { ... }` blocks (consistent with checking `comptime fn` bodies as reusable functions).
- **Never escalates to error:** Remains a warning under `@strictness(laborious)`.
- **`newtype` exclusion:** Does not fire on `newtype` wrapping/unwrapping (`CustomerID(n)`, `Int(cid)`), which remains governed by `[implicitNewtypeConversion]`.
- **Diagnostic formatting & wording:** Follow `LilaCompileWarning.description`, which renders `Warning: [<id>] <message>` (and `<span >: Warning: [<id>] <message>` when a span is attached):
  ```text
  Warning: [trappingNumericConversion] converting '<From>' to '<To>' may trap on overflow; use 'std.convert.try<To>(...)', 'std.convert.saturating<To>(...)', or suppress with '@allow(trappingNumericConversion)'
  ```
  Omit the `saturating<To>(...)` suggestion whenever `From` or `To` is floating-point (or when `From` / `To` is an abstract type parameter, point to `std.convert.tryConvert<From, To>(...)` / `std.convert.saturatingConvert<From, To>(...)` as appropriate).

---

## 4. Warning Suppression Annotation: `@allow(...)`

### 4.1 Syntax, Placement & Attribute Ordering

```text
AllowAttr := '@allow' '(' Ident (',' Ident)* ')'
```

**Allowed positions (declarations and statements only):**

- **Declarations:**
  - Top-level and member declarations: `fn`, `comptime fn`, `object`, `local object`, `isolated object`, `synchronized object`, `struct`, `local struct`, `union`, `newtype`, `alias`, `typespec`, `sealed typespec`, `let`, `var`, `[public] open`, `fn init`, `deinit`, `operator`, and `where` declarations.
  - Inline braced `[public | private | fileprivate] module Name { ... }` declarations (may appear in either order with `@strictness(...)`).
  - Object `let`/`var` fields (e.g., for `missingDocumentation`).
  - Associated type bindings (`type E = ...`).
  - Behavioral `typespec` method and operator requirements (e.g., for `redundantSideEffects`).
  - **Parser note for `open`:** Explicitly extend the parser to accept `@allow(...)` before `[public] open ...` so `@allow(unusedOpen)` can be placed directly on an `open` directive.
- **Statements:** Any statement inside a block (`let`, `var`, assignment, `return`, `if`, `while`, `for`, `match`, `comptime if`, `comptime match`, `comptime { ... }`, expression statement, braced `{ ... }` block, and single-statement match arms such as `Some(x) => @allow(trappingNumericConversion) return Int32(x)`).
  - `@allow(...)` on a statement also covers any statement-level `where` clause attached to that statement.

**Attribute & doc-comment ordering:**

- Parses in the same prefix attribute loop as `@sideEffects(...)`, `@forbidSideEffects(...)`, and `@lifetime(...)` — **before** visibility and modifier keywords (`public`, `private`, `fileprivate`, `isolated`, `mutating`). Writing `public @allow(...) fn` is a parse error.
- **Relaxed doc-comment rule:** `///` and `/** ... */` doc comments attach to the immediately following declaration whether placed **before, between, or after** prefix `@...` attributes (`@allow(...)`, `@sideEffects(...)`, `@forbidSideEffects(...)`, `@lifetime(...)`), while still preceding visibility/modifier keywords. (Update `docs/language/STRICTNESS_LEVELS.md` and `docs/LANGUAGE_REFERENCE.md` to reflect this unified rule.)
- Multiple `@allow(...)` annotations on the same target union their ID sets.

**Forbidden positions (rejected with parse/compile errors):**

- File-level `@allow(...)` (before braceless `[public | private] module a.b`, or standalone at statement position 0 without an immediately following declaration or inline braced `module Name { ... }`).
- `else if`-level `@allow(...)` (place it on the `if`, an enclosing block, or a statement inside the `else if` branch).
- Parameter-level `@allow(...)` (place it on the enclosing callable declaration).
- Pattern-level `@allow(...)` (place it on the `match` statement or single-statement arm body).
- Expression-level `@allow(...)` (e.g., `let x := @allow(...) Int32(y)` — place it on the statement instead).
- Anonymous closure expressions, function types, and `Invocation<R>` types.

**Lexical scoping & reflection:**

- An `@allow(id)` suppresses matching warnings anywhere within the annotated declaration, statement, or block (including nested blocks, expressions, winning `comptime if` / `comptime match` branches, and attached `where` clauses).
- **No "unused `@allow`" warning in v1:** An `@allow(id)` whose warning does not fire (or whose diagnostic is inactive under the current `@strictness` profile) stays silent so code compiles cleanly across `easy`, `moderate`, and `laborious`.
- **Excluded from `reflect.*`:** `@allow(...)` is purely a compile-time lint suppression (like `@strictness`) and is **not** exposed in `reflect.annotations(target)` or `reflect.hasAnnotation(target, "allow")`.

### 4.2 Supported Diagnostic IDs & "Warnings Only" Invariant

**Core invariant:** `@allow(...)` suppresses a diagnostic **only** when its active severity is **Warning**. It never suppresses compile-time errors — including diagnostics that escalate from Warning to Error under `@strictness(laborious)`.

- **Always-warning IDs** (suppressible in all applicable modes, including `laborious`):
  - `trappingNumericConversion`
  - `broadSideEffects`
  - `nestedNonCapturingFunction`
  - `redundantSideEffects`
  - `debugPrintInRelease`
  - `whereShadowing` (assign this canonical ID to the existing `where` outer-declaration shadowing warning, rendered as `Warning: [whereShadowing] ...`)
- **Escalating IDs** (suppressible when Warning in `easy`/`moderate`; **NOT** suppressed when Error in `laborious`):
  - `unusedLocal`
  - `unusedParameter`
  - `discardedResult`
  - `unusedOpen`
  - `unnecessaryMutability`
  - `missingDocumentation`
  - `implicitNewtypeConversion`
  - `missingSideEffects`

### 4.3 Validation & Parse Errors

- **Empty list:** `@allow()` is a parse error.
- **Unknown diagnostic ID:** `@allow(nonExistent)` is a compile-time error listing valid warning IDs.
- **Error-only diagnostic IDs:** `@allow(tryForbidden)` and `@allow(unexaminedResult)` are compile-time errors (`'<id>' is an error-only diagnostic and cannot be suppressed with '@allow(...)'`).
- **Duplicate IDs:** `@allow(unusedLocal, unusedLocal)` deduplicates silently in v1.
- **Active error under `laborious`:** When `@allow(unusedLocal)` is placed on code compiled under `@strictness(laborious)` and an unused local exists, the `laborious` compile error still fires normally.

---

## 5. Compiler Architecture, Multi-Pass Threading & Documentation Checklist

### Parser & AST (`LilaParser/`, `LilaAST/`)

- Parse `@allow(id, ...)` in the prefix attribute loop on declarations (including `[public] open ...`, inline braced `module Name { ... }`, `local struct`, `sealed typespec`, object `let`/`var` fields, associated type bindings, and behavioral `typespec` method/operator requirements) and statements (including single-statement match arms).
- Relax doc-comment attachment in `StatementList` / `AnnotationListParser` (and member loops) so `///` and `/** ... */` attach to declarations whether placed before, between, or after prefix `@...` attributes.
- Reject file-level, `else if`-level, parameter-level, pattern-level, expression-level, anonymous closure, function-type, and `Invocation<R>` `@allow(...)`.
- Store statement-level `@allow(...)` payloads indirectly (e.g., `indirect case allowWarnings(AllowWarningsStmt)` or reference-boxed), matching the `ComptimeIfStmt` / `ComptimeMatchStmt` pattern to preserve Linux `-Onone` debug stack-frame headroom.
- Store parsed allowed-warning sets on declaration nodes (e.g., `Set<AllowableWarningID>`), keeping them excluded from `LilaAnnotations.rawNames` so `reflect.annotations` / `reflect.hasAnnotation` do not expose `"allow"`.
- Add `.allowWarnings` explicitly to `LilaASTVisitor`, `LilaASTRewriter`, and all exhaustive `LilaStmt` switches (no `default:` catch-all branches), keeping it transparent to type checking, ownership/borrow checking, effect checking, capture analysis, IR lowering, and bytecode emission.
- Validate empty `@allow()`, unknown IDs, and error-only IDs (`tryForbidden`, `unexaminedResult`) with exact `SourceSpan`s.

### Multi-Pass Warning Threading (CRITICAL)

Suppressible warnings are emitted across multiple compiler passes — not solely `LilaStrictnessChecker`. Thread a lexical stack of active allowed warning IDs across every pass that emits a suppressible warning:

1. **`ModuleResolver` / `where` resolution:** `whereShadowing`, `missingDocumentation`, and `unusedOpen` (and `PostCheckAudits` deferred `unusedOpen` if emitted there).
2. **`LilaTypeChecker`:**
   - `[trappingNumericConversion]` in numeric conversion checking (with bounded-generic support, statically in-range literal exemption, and single parametric warning for ordinary generics).
   - `implicitNewtypeConversion`.
   - `debugPrintInRelease` (currently emitted during type checking in `MemberAndOperatorChecking.swift:515`).
   - Monomorphized generic / elaborated `comptime if` / `comptime match` winning branches.
3. **`LilaStrictnessChecker`:** `unusedLocal`, `unusedParameter`, `discardedResult`, `unusedOpen`, `unnecessaryMutability`, `missingDocumentation`, `missingSideEffects`, `broadSideEffects`, `nestedNonCapturingFunction`, `redundantSideEffects`.

- Gate **only** warning emissions on `!activeAllowedWarnings.contains(id)`; never gate errors.
- Preserve existing `ComptimeElaborator` dead-branch skipping (body-local warnings stay silent on pruned branches; winning branches inherit enclosing `@allow(...)` scopes).
- Assign the canonical ID `whereShadowing` to the existing `where` outer-declaration shadowing warning (`ModuleDeclAndWhereResolution.swift:790`).

### Standard Library (`LilaStandardLibrary/std/convert/convert.lila`)

- Add `NumericConversionError` (`implements Equatable`), `tryConvert`, `tryInt8`…`tryFloat64`, `tryInt`/`tryFloat`, `saturatingConvert`, `saturatingInt8`…`saturatingUInt64`, and `saturatingInt`.
- Guard post-check `To(value)` calls with `@allow(trappingNumericConversion)`.

### Documentation

- Update `docs/LANGUAGE_REFERENCE.md`:
  - §2 (checked & saturating conversions, `Float32 -> Float64` widening note, and bounded-generic `TargetType(expr)` support).
  - §11 (`[trappingNumericConversion]` row in the strictness matrix, `whereShadowing` ID, relaxed doc-comment ordering with prefix `@...` attributes, and `@allow(...)` subsection including placement rules, no file-level `@allow(...)`, and exclusion from `reflect.*`).
  - §13 (`std.convert`).
- Update `docs/language/STRICTNESS_LEVELS.md` (including updating the doc-comment placement rule on line 87) and `docs/language/STANDARD_LIBRARY.md`.
- Write post-implementation report in `Reports/` referencing this prompt.

### Verification Tests

- **Parity tests (`tryConvert` / `try*`):** Every boundary value across all 100 `(From, To)` numeric pairs (`Int8`…`Int64` min/max, `UInt8`…`UInt64` max, `0`, `-0.0`, `-0.5`, `-128.9`, `127.9`, `Float32(Int32.min)`, `Float32(Int32.max)`, `NaN`, `+inf`, `-inf`, `Float64 -> Float32` exact midpoint cutoff and non-finite preservation), verifying both runtime and `comptime` match `TargetType(expr)` 1-to-1; confirm `NumericConversionError` satisfies `Equatable` (e.g., `assertEq`).
- **Saturating tests (`saturatingConvert` / `saturating*`):** Under-min, over-max, in-range, signed ↔ unsigned, lossless pairs, and `comptime` evaluation; negative compile test confirming floats are rejected by `saturatingConvert`.
- **`[trappingNumericConversion]` tests:**
  - Silent in `easy`; warning in `moderate` and `laborious`.
  - Silent on all concrete lossless pairs, lossless bounded-generic conversions (`T: SignedInt -> Int64`, `T: UnsignedInt -> UInt64`, `T: Integer -> Float32`, `T: Number -> Float64`), and **statically in-range** untyped numeric literals including negated/parenthesized forms (`Int8(-128)`, `Int8((-1))`, `UInt8(255)`, `Float32(-3.14)`).
  - Warning on **out-of-range** untyped numeric literal conversions (`Int8(200)`, `Int8(-129)`, `UInt8(-1)`, `UInt8(-0.5)`, `Int8(128.0)`, `Float32(1.0e100)`) while keeping their runtime traps intact.
  - Warning on typed bindings (`let n: Int := 1; Int8(n)`), trapping bounded generics (`T: UnsignedInt -> Int64`), and inside `comptime fn` / `comptime { ... }`.
  - Emits once parametrically for ordinary generic functions (no duplicate per specialization).
  - Does not fire on `newtype` wrapping/unwrapping.
  - Suppressed by statement-level and declaration-level `@allow(trappingNumericConversion)`.
  - Hint omits `saturating*` for floats and suggests `tryConvert` / `saturatingConvert` appropriately for abstract type parameters.
- **`@allow(...)` tests:**
  - Suppression of all always-warning IDs in `moderate`/`laborious` (including `debugPrintInRelease` in `-O`/`--release`, `whereShadowing`, `broadSideEffects`, `nestedNonCapturingFunction`, `redundantSideEffects`).
  - Suppression of escalating IDs in `easy`/`moderate` (including `@allow(unusedOpen)` before `[public] open ...`, single-statement match arm `Some(x) => @allow(trappingNumericConversion) return Int32(x)`, statement-level `where` coverage, inline braced `module Name { ... }`, `local struct`, `sealed typespec`, object fields, associated type bindings, and behavioral `typespec` requirements).
  - Non-suppression of escalating IDs when they become errors under `@strictness(laborious)` (e.g., `@allow(unusedLocal)` still errors).
  - Unused `@allow(...)` remains silent across all strictness levels.
  - Attribute & doc-comment ordering (`@allow(...)` before visibility/modifiers; `public @allow(...) fn` rejected; doc comments before, between, and after prefix `@...` attributes; multiple `@allow(...)` union; duplicate ID deduplication).
  - Rejected positions: file-level `@allow(...)`, `else if`-level, parameter-level, pattern-level, expression-level, anonymous closures, function types, and `Invocation<R>` types.
  - Validation errors: empty `@allow()`, unknown ID, error-only IDs (`tryForbidden`, `unexaminedResult`).
  - `reflect.annotations` / `reflect.hasAnnotation` do not include `"allow"`.
  - Multi-pass / monomorphization / `comptime if` winning-branch inheritance.
- **Build & test gate:** Confirm `swift build --build-tests` succeeds with zero warnings and the full `swift test` suite passes in `-Onone` debug mode (plus release-mode verification of `debugPrintInRelease`).

---

## 6. Clarifications Resolved (2026-12-26)

1. **Bounded-generic `TargetType(expr)` & warning deduplication:** Extend `TargetType(expr)` to accept numeric-bounded generic type parameters as source and/or target (lowering to `.numericConvert` during monomorphization). Ordinary (non-`comptime if`) generic functions emit `[trappingNumericConversion]` once parametrically (suppressing duplicates on monomorphized copies via `isCheckingMonomorphizedCopy`); `comptime if`/`comptime match` generics check each specialization's winning branch.
2. **Literal exemption scope:** Exempt only **statically in-range** untyped numeric literals (including unary `-` and parentheses). Out-of-range untyped literal conversions (`Int8(200)`, `UInt8(-1)`, `UInt8(-0.5)`, `Float32(1.0e100)`, etc.) warn in `moderate`/`laborious` while keeping their existing runtime-trap behavior.
3. **Doc-comment ordering:** Relax the doc-comment rule so `///` and `/** ... */` attach to the declaration whether placed before, between, or after prefix `@...` attributes (`@allow`, `@sideEffects`, `@forbidSideEffects`, `@lifetime`), while still preceding visibility/modifier keywords.
4. **Edge declaration placements & `reflect.annotations`:** Allow `@allow(...)` on inline braced `[public | private | fileprivate] module Name { ... }` (in either order with `@strictness(...)`), `local struct`, `sealed typespec`, object `let`/`var` fields, associated type bindings, and behavioral `typespec` method/operator requirements. Keep `@allow(...)` forbidden on file-level directives, anonymous closures, function types, and `Invocation<R>` types. Exclude `@allow(...)` from `reflect.annotations` / `reflect.hasAnnotation`.
5. **Verified codebase alignment:** Stdlib file is `LilaStandardLibrary/std/convert/convert.lila`. Both `LilaVM` and `Runtime/C/lila_runtime.h` match the pre-truncation float-to-int bounds bit-for-bit and use IEEE 754 round-to-nearest ties-to-even for `Float64 -> Float32` with exact overflow midpoint `(2 - 2^-24) * 2^127 = 340282356779733661637539395458142568448.0`. Warnings format as `Warning: [<id>] ...`, and `debugPrintInRelease` is emitted in `MemberAndOperatorChecking.swift`.
