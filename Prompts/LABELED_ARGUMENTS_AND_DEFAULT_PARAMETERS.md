# Specification: Labeled Function Arguments & Default Parameters

Date: 2026-12-24

## Scope
Optional parameter labels at function/method/constructor/invocation call sites, positional-then-labeled mixing, strict declaration-order checking (no reordering), default parameter values gated on labeled passing (following the callee's declared side effects), and C#-style exposed parameter names (no Swift-style `_` label suppression).

- **Backend / VM Impact:** None — completely resolved and erased during call checking before IR lowering; `LilaIR` and `LilaVM` require zero changes.
- **Out of Scope:** Function overloading, labels inside first-class function types `(P1, P2) -> R`, argument reordering, Swift-style `_` label suppression, and changing existing struct, auto-generated object, or union variant constructor rules (which remain all-positional or all-labeled).

## 1. Core Rules
- **Optional labels on regular parameters (C#-style):** Every parameter declared in `fn`, `comptime fn`, object/union methods, explicit `fn init`, `where` helpers, or generic functions exposes its parameter name as an optional call-site label. Calls may pass required arguments positionally (`add(1, 2)`) or with labels (`add(a: 1, b: 2)`). There is no `_` suppression syntax; parameter names documented in a public API (especially on defaulted parameters) are treated by convention as part of the public API contract.
- **Positional-then-labeled mixing:** A call may pass zero or more leading positional arguments followed by labeled arguments (`pipe.stage(validateRecord, workers: 4)`). Passing a positional argument after a labeled argument is a compile-time error.
- **Strict declaration order (no reordering):** Every labeled argument must appear in the same relative order as in the callee's parameter list. Out-of-order labels and duplicate labels are compile-time errors.
- **Default parameters require labeled passing:**
  - Declaration syntax: `name: Type := defaultExpr`.
  - Call-site rule: A parameter with a default value may be omitted (evaluating its default) or passed explicitly with its label (`workers: 4`). Passing a defaulted parameter positionally is a compile-time error.
  - Declaration placement: Placing defaulted parameters after required parameters keeps positional-then-labeled calls natural and lets callers omit any subset of defaulted parameters. If a required parameter appears after a defaulted parameter, it must be passed by label whenever the earlier default is omitted.
- **No overloading & no type-level labels:** Parameter labels never disambiguate function names and are not part of first-class function types `(P1, P2) -> R`. Calling through a function variable, parameter, or closure stays positional-only.

## 2. Syntax, Grammar & Prohibitions
```text
ParamDecl := ('take')? ('comptime')? Ident ':' Type (':=' Expr)?
CallArg   := (Ident ':')? Expr
```

### 2.1 Allowed vs. Forbidden Default Parameter Positions
| Declaration / Parameter Context | Labeled Call Sites? | Default Values (`:= expr`)? | Notes |
| :--- | :--- | :--- | :--- |
| Top-level `fn`, `comptime fn`, generic `fn` | Yes | Yes | On regular value / `view` / `take` parameters |
| Object / union methods & explicit `fn init` | Yes | Yes | Explicit `fn init` only (auto-generated constructors keep existing field-default rules) |
| Typed `where` helper parameters | Yes | Yes | Untyped inferred `where` parameters (`fn clamp(a, b)`) forbid defaults; explicit `: Type` is required |
| `invocation f(...)` | Yes | Yes | Explicit args and omitted defaults evaluate eagerly left-to-right when constructing `Invocation<R>` |
| Function aliases (`alias calc = f`) | Yes | Yes | Preserves the target's parameter labels and default values transparently |
| `typespec` method requirements | Yes (via requirement names) | No | Conforming methods must match exact parameter arity (extra defaulted params do not satisfy a shorter requirement) |
| Closures (`fn (...)`), function types `(P) -> R` | No | No | Calls through function values / closures are positional-only |
| Custom `operator`, `deinit`, `fn main()` | No | No | Fixed arity / non-callable directly with labels |
| `mut T` parameters | Yes (`dst: mut x`) | No | Default expressions produce temporary rvalues, never addressable mutable places |
| `take comptime` parameters | Yes (`job: take inv`) | No | Requires a statically unique call-site `Invocation<R>` |

### 2.2 Ownership Markers, Contextual Keywords & `|>` Integration
- Ownership markers (`take`, `mut`) stay on the value side (`combine(first: 2, second: take owned)`, `merge(dst: mut graph, src: viewGraph)`).
- Contextual keywords (`take`, `view`, `const`, `sync`, `link`) use 1-token `:` lookahead so `f(take: 2, view: 1)` parses as labeled arguments while `f(take p)` parses `take` as ownership transfer.
- Forward pipe `|>`: `x |> pipe.stage(validateRecord, workers: 4)` desugars directly to `pipe.stage(x, validateRecord, workers: 4)`. Piping into a function whose first parameter has a default value (`"Alice" |> greet()`) fails with the defaulted-parameter-passed-positionally diagnostic.

## 3. Semantics of Default Expressions & Generic / `typespec` Resolution
- **Callee-scope resolution:** `defaultExpr` is name-resolved and type-checked in the callee's enclosing module scope (not the caller's). `defaultExpr` cannot reference other parameters of the same callable or `self`.
- **Call-site evaluation order:** Omitted default expressions are evaluated at the call site (once per call, never cached at declaration time), strictly left-to-right in declaration order after the caller's explicit arguments.
- **Local / `<local? T>` defaults:** A parameter with a `!Escapable` or `<local? T>` type may declare a default only if `defaultExpr` carries `@lifetime(immortal)` provenance.
- **Declaration-time side-effect check:** Every `defaultExpr` must satisfy the callee's effective declared side-effect bound (`@sideEffects(...)`, `@sideEffects(Pure)`, enclosing type header's `@forbidSideEffects(...)`, or unannotated default `@forbidSideEffects(Globals)`).
- **Call-site checks:** Omitted default effects are checked against the caller's permitted side effects (including `comptime` and narrowed contexts), and inside Pure-Read Conditions (`if` / `else if`, `match` guard, `and` / `or` RHS) every omitted default must also satisfy Pure-Read Condition rules.
- **`typespec` label resolution:** Calls through a generic type parameter constrained by a behavioral typespec resolve argument labels against the typespec requirement's parameter names, while concrete calls resolve against the concrete method's parameter names.
- **First-class function values:** Referencing a function with default parameters as a value yields its full-arity function type.

## 4. Clarifications Resolved
1. **Evaluation order when an omitted default precedes an explicit labeled argument:** Explicit arguments evaluate left-to-right first, then omitted defaults evaluate left-to-right in parameter declaration order (matching §3.1 literally). Handled in `LilaIRLowerer` (`lowerCallArgs` and `lowerCreateInvocation`) with zero changes to `LilaIR`, `LilaBytecode`, `LilaVM`, `LilaCBackend`, or `IRVerifier`.
2. **Conforming methods declaring defaults on matching-arity parameters:** Allowed. Conforming methods with matching arity may declare default values on parameters satisfying a `typespec` requirement (extra defaulted parameters still do not satisfy a shorter requirement). Generic calls through `T: Spec` use the typespec's signature (positional allowed, requirement parameter names), while concrete calls use the concrete method's defaults and parameter names.
3. **`where` scoping for `defaultExpr`:** Enclosing scope only. A `where` helper's `defaultExpr` may reference sibling items in its enclosing `where` module (plus outer module scope); a function's own attached trailing `where` block is not in scope for its header parameter defaults; an object's `where` block is in scope only for `isolated` method defaults (not `public`/`private`/`init`), matching `docs/language/WHERE_MODULES.md`.
4. **`@strictness` `usedEffects` contribution:** Side effects used inside `defaultExpr` contribute to the callee's `usedEffects` for `[missingSideEffects]` suggestions and `[broadSideEffects]` checks.
