# Strictness Levels (`@strictness`)

`@strictness(...)` configures compile-time lint, documentation, and style diagnostics without altering type soundness, pointer safety, isolation, effect checking, checked arithmetic, or runtime behavior.

---

## 1. Syntax, Placement & Precedence

`strictness` is not a reserved keyword—it is recognized only as `@strictness(...)`. The three case-sensitive level arguments are `easy` (default), `moderate`, and `laborious`.

### Allowed Placements

1. **File-level module header:** Immediately before a braceless `[public | private] module <path>` header (after optional doc comments).
   ```lila
   @strictness(laborious)
   module my.app.core
   ```
2. **Entry file (no `module` header):** At statement position `0`, provided the immediately following declaration is not an inline braced `module <path> { ... }` block.
   ```lila
   @strictness(moderate)

   fn main() {
       println("Hello!")
   }
   ```
3. **Inline nested module:** Immediately before `[public | private | fileprivate] module <path> { ... }` (always precedes visibility modifiers, follows doc comments).
   ```lila
   @strictness(laborious)
   public module StrictHelpers {
       /// Doubles `x`.
       @effects(Pure)
       public fn double(x: Int) -> Int = x * 2
   }
   ```

At entry-file position `0`, `@strictness(...)` immediately before an inline braced `module Name { ... }` always attaches to that inline module rather than the entry file.

### Forbidden Placements

- Multiple `@strictness(...)` directives on the same header/module.
- Non-module declarations (`fn`, `struct`, `object`, `union`, `newtype`, `alias`, `typespec`, `let`, `var`, `open`), function types, callable bodies, and `where` modules.
- Top-level `@strictness(...)` in interactive REPL mode (use `:strictness <level>` or an inline `@strictness(...) module Name { ... }` instead).

### CLI & REPL Configuration

- **CLI:** `lila run|check|dump-ir --strictness=easy|moderate|laborious <files-or-dirs...>` (default: `easy`).
- **REPL:** `:strictness` prints the active level; `:strictness easy|moderate|laborious` sets it for subsequent inputs.

### Precedence (Highest to Lowest)

1. Innermost enclosing inline `@strictness(...) module { ... }`
2. Enclosing file-level `@strictness(...)`
3. CLI `--strictness=<level>`
4. Default: `easy`

Narrower scopes may freely tighten or loosen strictness. `where` modules inherit their enclosing declaration's level. Implicitly loaded `LilaStandardLibrary/` files use their own in-file annotations rather than the user's `--strictness` flag.

---

## 2. Complete Rule Matrix

| Rule ID | Check Description | `easy` (default) | `moderate` | `laborious` |
| :--- | :--- | :--- | :--- | :--- |
| `unusedLocal` | Unused local variables and pattern bindings (`_` / `_prefix` exempt) | Warning | Warning | Error |
| `discardedResult` | Standalone `Result<T, E>` expression discarded | Warning | Warning | Error |
| `unusedParameter` | Unused callable parameters (`_` / `_prefix` exempt) | Off | Warning | Error |
| `unusedOpen` | Unused `open` directives and selective imports | Off | Warning | Error |
| `unnecessaryMutability` | Unmutated `var` bindings and non-mutating `mutating fn` (exempt if required by typespec) | Off | Warning | Error |
| `missingDocumentation` | Missing `///` or `/** ... */` doc comment on `public` declarations/members | Off | Warning | Error |
| `tryForbidden` | Use of prefix `try` operator on `Result<T, E>` | Off | Off | Error |
| `unexaminedResult` | `Result<T, E>` not explicitly matched, returned, or forwarded on all paths | Off | Off | Error |
| `nestedNonCapturingFunction` | Non-capturing nested `fn` inside a function body (instead of `where`) | Off | Warning | Warning |
| `implicitNewtypeConversion` | Immediate single-step implicit conversion between a `newtype` and its underlying type | Off | Warning | Error |
| `missingEffects` | Unannotated functions & method-bearing objects/unions | Off | Warning (exempts `where`, `= expr`, annotated parents, `synchronized object`, field-only/variant-only types, `fn main()`) | Error (includes `= expr`; preserves `where`, annotated-parent, `synchronized object`, field-only/variant-only types, `fn main()` exemptions) |
| `redundantEffects` | Duplicate/subsumed effects in `@effects`/`@banEffects`, duplicate `Adapts`, template zero-adapting-ops `Adapts`, or full-universe `@banEffects` | Off | Warning | Warning |
| `broadEffects` | Explicit `@effects(Outside)` or `@effects(Concurrency)` wider than used effects | Off | Off | Warning (suppressed on non-Adapts generics calling effect-agnostic typespecs, `@banEffects` headers, `fn main()`; re-enabled on non-deferred `<Base>` usage for Adapts) |
| `trappingNumericConversion` | Potentially trapping `TargetType(expr)` conversion (excludes concrete/bounded-generic lossless pairs, statically in-range untyped literals, and `newtype` wrap/unwrap) | Off | Warning | Warning |
| `whereShadowing` | Declaration in a `where` module shadows an outer declaration | Warning | Warning | Warning |

Separately from `@strictness`, release builds (`-O` / `--release`) emit a `[debugPrintInRelease]` **warning** (never escalated to an error by `laborious`) for each `Debug.println(...)` call and strip it to a no-op.

---

## 3. Notes on Specific Rules

- **`missingEffects` & `@banEffects`:** An explicit `@banEffects(...)` on a type header counts as an explicit annotation, satisfying `[missingEffects]` for the header and its unannotated members. Side effects inside parameter default expressions (`name: Type := defaultExpr`) contribute to the callee's `usedEffects` for `[missingEffects]` suggestions and `[broadEffects]` checks.
- **Effect-agnostic typespecs:** During parametric strictness analysis, calls to effect-agnostic typespec requirements contribute `Pure` to `usedEffects`.
- **Typespec default implementations:** A default body is checked once under the `@strictness` level of the file declaring its `typespec`. Inheriting that default does not emit `[missingEffects]`, `[missingDocumentation]`, or `[broadEffects]` against the implementing type's file.
- **Adaptive generic declarations (`@effects(<Base>, Adapts)`):**
  - Counts as an explicit annotation for `[missingEffects]`.
  - `[broadEffects]` is re-enabled against non-deferred body usage in `<Base>` only (propagated adapting effects never contribute); it still fires only on `Outside`/`Concurrency` umbrella bases.
  - `[redundantEffects]` also fires on duplicate `Adapts`, duplicate/subsumed entries in `<Base>`, and a template-level zero-adapting-operation check (syntactically over the generic template including closure bodies; suppressed if any branch of `comptime if`/`comptime match` contains an adapting-eligible operation; T-dependent drops count only when the dropped type is not statically proven `NoDeinit` from generic bounds).
  - Existing `@allow(broadEffects)` / `@allow(redundantEffects)` suppress normally; no new warning IDs.
- **Unexamined `Result`:** In `laborious`, every `Result<T, E>` value must be consumed by `match`, `return`, assignment/argument forwarding, or a consuming method before exiting scope or being overwritten; discarding with `_` is an error.
- **`trappingNumericConversion`:** Fires under `moderate` and `laborious` (never escalates to an error) when `TargetType(expr)` can trap at runtime, including inside `comptime fn` and `comptime { ... }`. Lossless concrete pairs (`T -> T`, signed → wider signed, unsigned → wider unsigned, unsigned → strictly wider signed, `Float32 -> Float64`, any integer → float), lossless bounded-generic pairs (where every concrete `(f, t)` in `FromBound × ToBound` is lossless), statically in-range untyped numeric literals (including unary `-` and parentheses such as `Int8(-128)` and `Int8((-1))`), and `newtype` wrapping/unwrapping remain silent. Out-of-range untyped literals (such as `Int8(128)` or `UInt8(-1)`) still warn and trap if executed. Ordinary generic functions emit a single parametric warning rather than duplicating per instantiation; generic functions using `comptime if`/`comptime match` check winning elaborated branches. The hint omits `saturating*` whenever floating-point is possible and points to `std.convert.tryConvert<From, To>(...)` / `std.convert.saturatingConvert<From, To>(...)` when `To` is an abstract type parameter.
- **`whereShadowing`:** Always emits a warning (never escalated to an error) when a `where` helper or type shadows an outer declaration; suppress on either the enclosing declaration or the `where` declaration with `@allow(whereShadowing)`.
- **Doc comments:** `///` line comments and `/** ... */` block comments attach to the immediately following declaration and may appear before, between, or after prefix `@...` attributes (such as `@allow(...)`, `@effects(...)`, and `@lifetime(...)`), while still preceding visibility and modifier keywords (`public`, `private`, `fileprivate`, `isolated`, `mutating`).

---

## 4. Warning Suppression (`@allow(...)`)

`@allow(...)` surgically suppresses **warning-level** diagnostics inside the annotated declaration, statement, or block without ever weakening type soundness or suppressing compile-time errors.

### Syntax & Ordering

```lila
AllowAttr := '@allow' '(' Ident (',' Ident)* ')'
```

- Parses in the same prefix attribute loop as `@effects(...)`, `@banEffects(...)`, and `@lifetime(...)` — **before** visibility and modifier keywords (`public @allow(...) fn` is a parse error).
- May appear before or after `///` / `/** ... */` doc comments and in any order alongside other prefix `@...` attributes.
- Multiple `@allow(...)` annotations on the same target union their ID sets; duplicate IDs (e.g., `@allow(unusedLocal, unusedLocal)`) deduplicate silently.
- Excluded from `reflect.annotations` and `reflect.hasAnnotation`.
- Unused `@allow(...)` annotations stay silent across all strictness levels so code compiles cleanly under `easy`, `moderate`, and `laborious`.

### Allowed Placements

- **Declarations:** Top-level and member declarations (`fn`, `comptime fn`, `object`, `local object`, `isolated object`, `synchronized object`, `struct`, `local struct`, `union`, `newtype`, `alias`, `typespec`, `sealed typespec`, `let`, `var`, `[public] open`, object `let`/`var` fields, associated type bindings, behavioral `typespec` requirements, `fn init`, `deinit`, `operator`, and `where` declarations).
- **Inline braced modules:** `@allow(...)` before `[public | private | fileprivate] module Name { ... }`, in either order with `@strictness(...)`.
- **Statements:** Any statement inside a block (`let`, `var`, assignment, `return`, `if`, `while`, `for`, `match`, `comptime if`, `comptime match`, `comptime { ... }`, expression statement, braced `{ ... }`, and single-statement match arms such as `Some(x) => @allow(trappingNumericConversion) return Int32(x)`). Statement-level `@allow(...)` also covers any statement-level `where` clause attached to that statement.

```lila
@allow(unusedOpen)
open std.math { sqrt }

@allow(missingDocumentation)
@strictness(laborious)
public module Internal {
    @effects(Pure)
    public fn narrow(x: Int) -> Int32 {
        @allow(trappingNumericConversion)
        return Int32(x)
    }

    @effects(Pure)
    public fn fromOpt(opt: Optional<Int>) -> Int32 {
        match opt {
            Some(x) => @allow(trappingNumericConversion) return Int32(x)
            None => return 0
        }
    }
}
```

### Forbidden Placements

- **File-level `@allow(...)`** (before a braceless `module` header or standalone at statement position `0`) — keep suppressions surgical to declarations and statements.
- `else if`-level `@allow(...)` (place it on the `if`, an enclosing block, or a statement inside the branch).
- Parameter-level, pattern-level, and expression-level `@allow(...)` (e.g., `let x := @allow(...) Int32(y)`).
- Anonymous closure expressions, function types, and `Invocation<R>` types.
- Visibility or modifier keywords before `@allow(...)` (e.g., `public @allow(...) fn`).

### "Warnings Only" Invariant & Supported IDs

`@allow(...)` suppresses a diagnostic **only** when its active severity is `Warning`. It never suppresses compile-time errors — including escalating IDs when compiled under `@strictness(laborious)`.

- **Always-warning IDs** (suppressible in all applicable modes, including `laborious`):
  - `trappingNumericConversion`
  - `broadEffects`
  - `nestedNonCapturingFunction`
  - `redundantEffects`
  - `debugPrintInRelease`
  - `whereShadowing`
- **Escalating IDs** (suppressible when `Warning` in `easy`/`moderate`; **not** suppressed when `Error` in `laborious`):
  - `unusedLocal`
  - `unusedParameter`
  - `discardedResult`
  - `unusedOpen`
  - `unnecessaryMutability`
  - `missingDocumentation`
  - `implicitNewtypeConversion`
  - `missingEffects`

### Validation Errors

- Empty `@allow()` is a parse error.
- Unknown diagnostic ID (e.g., `@allow(nonExistent)`) is a compile-time error listing all valid warning IDs.
- Error-only diagnostic IDs (`@allow(tryForbidden)` and `@allow(unexaminedResult)`) are compile-time errors because they can never be warnings.
- An escalating ID placed under `@strictness(laborious)` still produces its normal compile-time error when violated.

### Lexical Scoping & Multi-Pass Threading

`@allow(...)` applies lexically across the annotated declaration, statement, or block—including nested blocks, expressions, attached `where` clauses, monomorphized generics, and winning `comptime if` / `comptime match` branches. It is honored across every pass that emits a suppressible warning: module/`where` resolution (`whereShadowing`), type checking (`trappingNumericConversion`, `implicitNewtypeConversion`), strictness checking (all strictness lints), and release-mode `Debug.println(...)` stripping (`debugPrintInRelease`).
