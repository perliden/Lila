# Strictness Levels (`@strictness`)

**Updated: 30 November 2026 — Normative Language Specification**

LILA Strictness Levels are **compile-time diagnostic and explicitness profiles** (`easy`, `moderate`, `laborious`) that govern how demanding the compiler is about programming practices, documentation, cleanliness, and explicit error handling. Strictness Levels scale compiler discipline progressively without altering LILA's fundamental safety guarantees or runtime semantics.

---

## 1. Overview & Design Principles

LILA defines three ordered strictness levels:

1. **`easy`** *(default)* — Prioritizes convenience and low friction for learning, prototyping, scripts, and the interactive REPL. Existing unannotated code compiles under `easy` by default, and implicit conversions between a `newtype` and its immediate underlying type are permitted without warnings.
2. **`moderate`** — Balances convenience with compiler warnings, encouraging documentation, clean imports and bindings, minimal mutability, and explicit newtype conversions without blocking iterative development.
3. **`laborious`** — Requires maximum explicitness and discipline. Promotes all strictness checks (including implicit newtype conversions) to hard compile-time errors and replaces convenience `try` propagation with mandatory explicit handling of `Result<T, E>` values.

### Core Design Principles

1. **Fundamental safety is never optional.** Type correctness, memory and pointer safety (`takes`, `local ptr`, `single`/`multiple`), object isolation, `synchronized object` deadlock and isolation rules, `match` exhaustiveness, checked integer arithmetic, unrelated newtype incompatibility, and `@sideEffects` / `@pure` verification remain hard compile-time or runtime guarantees at every level, including `easy`.
2. **Strictness controls additional requirements.** Documentation completeness, unused variables/parameters/imports, unnecessary mutability, implicit immediate newtype conversions, and explicit `Result` handling become progressively more demanding across levels.
3. **Explicitness over convenience.** Particularly in `laborious`, programmers must explicitly acknowledge outcomes and communicate intent rather than relying on convenience shortcuts such as `try`.
4. **No change to language semantics.** Lowered `LilaIR`, register bytecode, and runtime execution behavior are identical across all three levels for any program that compiles. Strictness is purely a compile-time analysis layer with zero runtime overhead and full cross-level interoperability.
5. **Gradual adoption.** Individual source files and inline nested modules can adopt stricter (or looser) levels independently, even across sibling files contributing to the same multi-file logical module.

---

## 2. Examples

### Progressive Tightening (`easy` → `moderate` → `laborious`)

Consider a small module written at `easy` level:

```lila
// math_helpers.lila (defaults to easy)
module math_helpers

open std.collections { Array, Map }   // Map is unused

public fn positiveSum(values: Array<Int>, label: String) -> Result<Int, String> {
    var total := 0                    // Never mutated after initialization
    let unusedTag := "v1"             // Unused local -> Warning in easy

    for v in values {
        if v < 0 {
            return Err("negative value")
        }
    }

    let first := try getFirst(values) // `try` allowed in easy and moderate
    return Ok(total + first)
}

fn getFirst(values: Array<Int>) -> Result<Int, String> {
    if values.count() == 0 {
        return Err("empty")
    }
    return Ok(values[0])
}
```

- Under **`easy`**: emits a single warning for `unusedTag` (`[unusedLocal]`); `Map`, `label`, `var total`, missing documentation on `positiveSum`, and `try` are accepted silently.
- Under **`moderate`**: emits warnings for `unusedTag` (`[unusedLocal]`), `label` (`[unusedParameter]`), `Map` (`[unusedOpen]`), `var total` (`[unnecessaryMutability]`), and missing doc comment on `positiveSum` (`[missingDocumentation]`). `try` remains permitted.
- Under **`laborious`**: all of those issues become **compile errors**, and `try getFirst(values)` is rejected (`[tryForbidden]`) until rewritten with explicit `match`:

```lila
@strictness(laborious)
module math_helpers

open std.collections { Array }

/// Returns the first element of `values` plus `base`, or an error if `values` is empty.
public fn adjustedFirst(values: Array<Int>, _label: String, base: Int) -> Result<Int, String> {
    let offset := base

    match getFirst(values) {
        Ok(first) => {
            return Ok(first + offset)
        }
        Err(err) => {
            return Err(err)
        }
    }
}

fn getFirst(values: Array<Int>) -> Result<Int, String> {
    if values.count() == 0 {
        return Err("empty")
    }
    return Ok(values[0])
}
```

### Multi-File Gradual Adoption

Sibling files contributing to the same logical module may independently declare different strictness levels:

```lila
// math/legacy.lila
@strictness(moderate)
module math

/// Legacy helper still undergoing cleanup.
public fn legacyStep(x: Int) -> Result<Int, String> {
    return Ok(try validatePositive(x))
}
```

```lila
// math/core.lila
@strictness(laborious)
module math

/// Validated core helper compiled under maximum strictness.
public fn validatePositive(x: Int) -> Result<Int, String> {
    if x <= 0 {
        return Err("must be positive")
    }
    return Ok(x)
}
```

### Inline Module Overrides (Tightening and Loosening)

Narrower scopes override enclosing scopes freely in either direction:

```lila
@strictness(moderate)
module app

/// Moderate by default across `app`, but `verified` requires laborious checks.
@strictness(laborious)
public module verified {
    /// Parses and validates a port number with explicit Result handling.
    public fn parsePort(raw: Int) -> Result<Int, String> {
        match checkRange(raw) {
            Ok(port) => { return Ok(port) }
            Err(reason) => { return Err(reason) }
        }
    }

    fn checkRange(n: Int) -> Result<Int, String> {
        if n < 1 || n > 65535 {
            return Err("port out of range")
        }
        return Ok(n)
    }

    // Narrower scope may also loosen strictness locally when appropriate.
    @strictness(easy)
    module scratch {
        public fn quickDebug(x: Int) -> Int {
            let note := "debug" // Warning [unusedLocal] in easy, not an error
            return x
        }
    }
}
```

---

## 3. Syntax, Configuration & Scoping

### No New Reserved Keyword

`strictness` is **not** a reserved keyword in LILA. It is recognized solely as an annotation name immediately following `@` (`@strictness(...)`), consistent with `@pure` and `@sideEffects(...)`. Outside `@strictness(...)`, `strictness` remains a valid ordinary identifier for variables, functions, types, and modules.

### Level Identifiers

The three valid level arguments are lowercase, case-sensitive tokens:

- `easy`
- `moderate`
- `laborious`

Any other token, empty parentheses `@strictness()`, missing parentheses `@strictness`, or multiple arguments `@strictness(moderate, laborious)` is a **parse error**.

### Source Annotation (`@strictness(...)`) Placement Rules

`@strictness(<level>)` is permitted only in the following three positions:

1. **File-Level Module Header**: Immediately before a file-level braceless `[public | private] module <path>` header (following optional leading whitespace, comments, or an optional header doc comment). Applies to the entire source file.
2. **Entry File (`<entry>`, no file-level `module` header)**: At statement position `0` (before the first top-level item), **provided** the immediately following declaration is **not** an inline braced `module <path> { ... }` block. Applies to the entire entry file.
3. **Inline Nested Module**: Immediately before `[public | private | fileprivate] module <path> { ... }` (inside a module file, entry file, or another inline module). Applies to that inline module and all declarations and submodules nested within it unless overridden deeper.

#### Disambiguation Rule at Entry-File Position `0`

When `@strictness(<level>)` immediately precedes an inline braced `[public | private | fileprivate] module <path> { ... }` block—even at the very start of an entry file—it **always** attaches to that inline module rather than the enclosing entry file.

To set file-level strictness on an entry file whose first declaration is an inline module, pass `--strictness=<level>` on the CLI or place an `open` directive or another top-level declaration before the inline module.

#### Forbidden Placements

- Placing more than one `@strictness(...)` on the same file header or the same inline `module` declaration is a **parse error**.
- Placing `@strictness(...)` on any non-module declaration (`fn`, `comptime fn`, `struct`, `union`, `object`, `synchronized object`, `newtype`, `alias`, `typespec`, `let`, `var`, `open`), on function types, inside function/method/initializer/operator bodies, or inside `where` modules is rejected (`strictnessNotAllowed`).
- Annotations on inline `module` declarations must appear **before** visibility modifiers (`public`, `private`, `fileprivate`) and **after** any documentation comment (`///` or `/** ... */`), matching LILA's standard annotation ordering (`doc_comment_opt strictness_attr_opt visibility_opt "module" ...`).

### Formal EBNF

```ebnf
strictness_attr     ::= "@strictness" inline_spaces_opt "(" inline_spaces_opt strictness_level inline_spaces_opt ")"
strictness_level    ::= "easy" | "moderate" | "laborious"

source_file         ::= leading_trivia file_strictness_opt file_module_header? top_item_list_opt
file_strictness_opt ::= strictness_attr sep   /* when not immediately preceding inline braced `module` */

nested_module_decl  ::= doc_comment_opt strictness_attr_opt ( "public" | "private" | "fileprivate" )?
                        "module" inline_spaces dotted_module_path inline_spaces_opt "{" module_item_list_opt "}"

doc_comment         ::= line_doc_comment+ | block_doc_comment
line_doc_comment    ::= "///" (!newline any_char)* newline
block_doc_comment   ::= "/**" (!"*" | "*" !"/" ) block_comment_body "*/"
```

Doc comments always precede annotations and visibility modifiers on all documentable declarations:

```ebnf
annotated_decl      ::= doc_comment_opt annotations_opt visibility_opt declaration_core
```

### CLI & REPL Configuration

#### CLI Option (`--strictness=<level>`)

The `lila` CLI accepts `--strictness=easy`, `--strictness=moderate`, or `--strictness=laborious` on all execution and checking subcommands:

- `lila run [--strictness=<level>] ...`
- `lila check [--strictness=<level>] ...`
- `lila dump-ir [--strictness=<level>] ...`
- `lila [--strictness=<level>] <files-or-dirs...>`
- `lila [--strictness=<level>]` (interactive REPL)

Passing an unknown level or missing value (e.g., `--strictness=pedantic` or `--strictness=`) prints a diagnostic error to `stderr` and exits with code `1`.

#### Interactive REPL

- The REPL defaults to `easy` (or the `--strictness=<level>` passed on launch).
- `:strictness` prints the current session strictness level.
- `:strictness easy|moderate|laborious` updates the active session strictness for subsequent REPL inputs (existing already-compiled declarations are not retroactively re-checked).
- Inline `module name { ... }` blocks entered in the REPL may carry `@strictness(...)`, while standalone file-level `@strictness(...)` directives are rejected (matching file-level `module` headers).

### Precedence & Override Semantics

Narrower scopes **freely override** enclosing scopes; a nested scope may either tighten or loosen strictness. At any source location, the effective strictness level is determined by the first matching source from highest to lowest precedence:

1. **Innermost enclosing inline `@strictness(...) module { ... }`**
2. **Enclosing file-level `@strictness(...)`**
3. **CLI `--strictness=<level>`** (or compiler API `strictness` parameter)
4. **Default:** `easy`

Additional scoping rules:

- **`where` modules** inherit the effective strictness of their immediately enclosing callable declaration.
- **Multi-file logical modules**: File-level `@strictness(...)` is scoped to its physical `.lila` file. Sibling files declaring the same `module` path may use different strictness levels without conflict.
- **Unannotated inline modules**: An inline `module { ... }` without its own `@strictness(...)` inherits the effective strictness of its enclosing file or outer inline module.

### Standard Library (`std`) Handling

- When `LilaStandardLibrary/` is loaded implicitly as the standard library for a user program (`isStdlib == true`), user-supplied `--strictness=<level>` does **not** apply to standard library files. Standard library files are checked under their own in-file `@strictness(...)` annotations (defaulting to `easy`).
- When `LilaStandardLibrary/` files are passed explicitly as primary targets (for example, `lila check --strictness=laborious LilaStandardLibrary/`), `--strictness=<level>` applies to those targets normally so standard library maintainers can verify strictness compliance.

---

## 4. Strictness Rule Matrix

The table below is the normative summary of all strictness rules across the three levels:

| Rule ID | Check Description | `easy` | `moderate` | `laborious` |
|---|---|---|---|---|
| `unusedLocal` | Unused local variables and pattern bindings | **Warning** | **Warning** | **Error** |
| `discardedResult` | Standalone expression of type `Result<T, E>` discarded | **Warning** | **Warning** | **Error** |
| `unusedParameter` | Unused callable parameters | Off | **Warning** | **Error** |
| `unusedOpen` | Unused `open` directives and selective imports | Off | **Warning** | **Error** |
| `unnecessaryMutability` | Unmutated `var` bindings and non-mutating `mutating fn`s | Off | **Warning** | **Error** |
| `missingDocumentation` | Missing doc comment on `public` declarations/members | Off | **Warning** | **Error** |
| `tryForbidden` | Use of prefix `try` syntax | Off *(Allowed)* | Off *(Allowed)* | **Error** |
| `unexaminedResult` | `Result<T, E>` not explicitly matched or forwarded | Off | Off | **Error** |
| `implicitNewtypeConversion` | Implicit conversion between a `newtype` and its immediate underlying type | Off *(Allowed)* | **Warning** | **Error** |

### Diagnostic Format

- **Warnings** emit `LilaCompileWarning` with a stable rule tag prefix:
  `Warning: [<ruleId>] <message>`
- **Errors** emit `LilaCompileError` with a stable rule tag prefix:
  `compile error: [<ruleId>] <message>`

---

## 5. Detailed Rule Specifications

### 5.1 Unused Local Variables & Pattern Bindings (`unusedLocal`)

- **Severities**: `easy` = Warning, `moderate` = Warning, `laborious` = Error.
- **Scope**: Applies to:
  - Local `let` and `var` declarations inside `fn`, `comptime fn`, `object` methods, `fn init`, `deinit`, `operator`, and `comptime { ... }` blocks.
  - Loop variables introduced by `for x in start..end { ... }`.
  - Pattern variable bindings introduced in `match` arms (e.g., `Ok(val)`, `Some(x)`, `Variant(a, b)`).
- **Definition of "Used"**: A binding is used if and only if it is **read** at least once within its lexical scope. Reassigning or mutating a `var` without ever reading its value (`var x := 0; x := 1`) does **not** count as a read and still triggers `unusedLocal`.
- **Suppression**:
  - The wildcard `_` does not create a binding and never triggers `unusedLocal`.
  - Any binding whose identifier begins with `_` (e.g., `_unused`, `_tmp`) suppresses `unusedLocal`.
- **Scope Boundary**: Entry-file top-level `let`/`var` globals and module-level `let` constants are not checked by `unusedLocal` in this specification.

### 5.2 Unused Parameters (`unusedParameter`)

- **Severities**: `easy` = Off, `moderate` = Warning, `laborious` = Error.
- **Scope**: Applies to all explicit parameters of `fn`, `comptime fn`, `object` / `synchronized object` methods, `fn init`, `operator` declarations, and `where`-module helpers (excluding the implicit `self` parameter of object members).
- **Suppression**: A parameter named `_` or starting with `_` (e.g., `_context: Context`) suppresses `unusedParameter`. Because LILA function and method calls pass arguments positionally, renaming an unused parameter to `_name` preserves full source and `typespec` conformance compatibility.
- **Exemptions**: Abstract method and operator signatures declared inside a `typespec` (which have no body) are exempt.

### 5.3 Unused `open` Directives (`unusedOpen`)

- **Severities**: `easy` = Off, `moderate` = Warning, `laborious` = Error.
- **Scope**: Applies to file-level, inline-module, block-local, and `where`-local `open` directives across all three `open` forms:
  1. **Whole-module open (`open M`)**: Flagged if zero declarations, types, union variant constructors, or child modules in the directive's lexical scope resolve through `M`.
  2. **Module alias (`open M as Alias`)**: Flagged if `Alias` is never referenced in the directive's lexical scope.
  3. **Selective open (`open M { a, b as c }`)**: Tracked **per item**; each imported item (or `as` alias) that is never referenced in the directive's lexical scope produces a diagnostic naming that item.
- **Exemptions**:
  - `public open ...` re-exports are never flagged as unused (they form part of the module's public API surface).
  - The compiler's implicit low-precedence `std.prelude` open is never flagged.

### 5.4 Unnecessary Mutability (`unnecessaryMutability`)

- **Severities**: `easy` = Off, `moderate` = Warning, `laborious` = Error.
- **Scope**: Covers two constructs:
  1. **`var` bindings** (local `var` declarations and entry-file top-level `var` declarations): Flagged when the binding is never mutated after initialization. Any of the following counts as a mutation:
     - Direct reassignment (`x := expr`).
     - Field or subscript mutation through the binding (`x.field := expr`, `x[i] := expr`).
     - Calling a `mutating` method on `x` (`x.append(v)`).
     - Passing `x` or any of its fields/elements as a mutable local borrow (`mut x`, `mut x.field`).
  2. **`mutating fn` methods** on `object` or `synchronized object`: Flagged when the method body never mutates `self`. Any of the following counts as mutating `self`:
     - Field or subscript assignment on `self` (`self.count := ...`, `self.items[i] := ...`).
     - Calling another `mutating` method on `self`.
     - Passing `self` or `self.field` via `mut self` or `mut self.field`.
- **Exemptions**:
  - A `mutating fn` whose `mutating` qualifier is required to satisfy an implemented `typespec` method requirement is exempt.
  - A local `var` that is never read at all emits `unusedLocal` and does **not** emit a redundant `unnecessaryMutability` diagnostic.
  - `public var` fields on `object`s are exempt because external callers may mutate them. (Analysis of `private` / `isolated` object `var` fields is deferred beyond this version.)

### 5.5 Documentation Comments (`missingDocumentation`)

- **Severities**: `easy` = Off, `moderate` = Warning, `laborious` = Error.

#### Lexical Syntax

LILA recognizes two documentation comment forms:

1. **Line doc comment (`///`)**: Begins with exactly three slashes (`///`) and runs to the end of the line.
   - Four or more leading slashes (`////...`) form an **ordinary comment**, not a doc comment (allowing visual divider bars such as `////////`).
   - Consecutive `///` lines separated only by single newlines and horizontal whitespace merge into a single multi-line doc comment.
2. **Block doc comment (`/** ... */`)**: Begins with `/**` followed by a character other than `*` or `/`, and ends at the matching `*/` (supporting nested `/* ... */` comments like ordinary block comments).
   - Empty `/**/` and banner comments starting with three or more asterisks (`/*** ... */`) are **ordinary comments**, not doc comments.

#### Attachment & Content Rules

- A doc comment attaches to the immediately following declaration, preceding any `@strictness(...)`, `@pure`, `@sideEffects(...)`, and visibility modifiers (`public`, `private`, `fileprivate`).
- One or more blank lines or an intervening ordinary comment (`// ...` or `/* ... */`) detaches the doc comment from any following declaration. Unattached doc comments do not cause an error in this version.
- To satisfy `missingDocumentation`, an attached doc comment must contain at least one non-whitespace character (ignoring leading `*` line decorations in `/** ... */` blocks and leading whitespace). Empty `///` lines or `/**   */` do not satisfy `missingDocumentation`.

#### Required Targets

In a `moderate` or `laborious` scope, a non-empty attached doc comment is required on:

1. **Module-level `public` declarations** (in file-level or inline named modules):
   - `public fn`, `public comptime fn`
   - `public let`
   - `public struct`, `public union`, `public object`, `public synchronized object`
   - `public newtype`, `public alias`
   - `public typespec`, `public sealed typespec`
   - Inline `public module name { ... }`
2. **`public` members of a `public object` or `public synchronized object`**:
   - `public let` and `public var` fields
   - `public fn init`
   - `public [mutating] fn` methods
   - `public operator` declarations

#### Exemptions

- `private` and `fileprivate` declarations (and `private`/`isolated` members inside `public` objects).
- Declarations inside `where` modules.
- `deinit` blocks.
- `struct` fields, `union` variants, and abstract signatures inside `typespec` / `sealed typespec` bodies.
- File-level braceless `module <path>` headers (doc comments before a file-level module header are permitted, not required).
- Declarations in the `<entry>` file (including `fn main()`), unless wrapped inside an inline `public module { ... }` block.
- `public open ...` re-export directives.

### 5.6 Discarded `Result<T, E>` Values (`discardedResult`)

- **Severities**: `easy` = Warning, `moderate` = Warning, `laborious` = Error.
- **Definition**: Triggered whenever a standalone expression statement has a resolved static type of `Result<T, E>` (including `Result<Void, E>`, `alias`es resolving to `Result<T, E>`, and specialized generic calls returning `Result<T, E>`).
- **Notes**:
  - A standalone `try expr` statement in `easy` or `moderate` has resolved type `T` (for example, `Void` for `try validate(...)`), so it is **not** a discarded `Result`.
  - Binding a `Result` to `_` (`let _ := fallible()`) silences `discardedResult` in `easy` and `moderate`, because the programmer explicitly discarded the value with `let _ :=`. (In `laborious`, `let _ := fallible()` is rejected by `unexaminedResult` below.)

### 5.7 Explicit Error Handling in `laborious` (`tryForbidden` & `unexaminedResult`)

In `laborious` scopes, programmers must explicitly handle `Result<T, E>` outcomes rather than propagating errors implicitly with `try` or silently discarding them.

#### `tryForbidden`

- **Severities**: `easy` = Off, `moderate` = Off, `laborious` = **Error**.
- **Rule**: Any use of prefix `try <expr>` inside a `laborious` scope—whether in block-bodied functions, single-expression `= expr` functions, object methods, `fn init`, `comptime fn`, or `where` helpers—is a compile-time error.

#### `unexaminedResult`

- **Severities**: `easy` = Off, `moderate` = Off, `laborious` = **Error**.
- **Rule**: Every expression or binding of type `Result<T, E>` produced within a `laborious` scope must be explicitly examined or explicitly transferred/forwarded.

##### Permitted Consumers of a `Result<T, E>` Value

1. **Explicit `match` on `Ok` and `Err`**:
   - Matching the `Result` value with explicit `Ok(...)` and `Err(...)` variant arms.
   - A catch-all arm (`_ => ...` or a bare variable `other => ...`) that swallows either or both variants without naming `Ok` and `Err` explicitly is **rejected** (`unexaminedResult`).
   - Explicit `Ok(_) => ...` and `Err(_) => ...` in separate arms **are** permitted, because both outcomes are explicitly named and acknowledged.
2. **Direct return / forwarding**:
   - `return resExpr` or single-expression `fn f(...) -> Result<T, E> = resExpr`.
3. **Explicit transfer**:
   - Passing a `Result` value as an argument to a function, method, `Result`-helper (such as `unwrapOr`), or constructor, or storing it into an object/struct field or collection.
4. **Deferred local binding**:
   - Assigning a `Result` value to a named local `let` or `var` (`let r := readConfig()`) is permitted **provided** `r` is subsequently consumed by (1), (2), or (3) along every reachable non-returning path before leaving scope or being overwritten by reassignment.

##### Rejected Patterns in `laborious`

- Bare `Result` expression statement (`readConfig()` — reported as `discardedResult` error).
- Binding a `Result` to `_` or an `_`-prefixed variable (`let _ := readConfig()` or `let _r := readConfig()`) without consuming it via (1), (2), or (3).
- Leaving a local `Result` variable unconsumed when its scope exits (or overwriting a `var r: Result<...>` before consuming its previous value).
- Using a catch-all `_` or bare identifier arm in a `match` over `Result<T, E>` instead of explicit `Ok` and `Err` arms.

##### Examples (`Result<T, E>` in `laborious`)

```lila
@strictness(laborious)
module config_loader

/// Reads raw config text.
public fn readRaw(path: String) -> Result<String, String> {
    if path == "" {
        return Err("empty path")
    }
    return Ok("port=8080")
}

/// Direct Result forwarding without `try` is valid.
public fn loadDefault() -> Result<String, String> {
    return readRaw("default.conf")
}

/// Explicit handling required when transforming or inspecting Result.
public fn loadLength(path: String) -> Result<Int, String> {
    match readRaw(path) {
        Ok(text) => {
            return Ok(text.length())
        }
        Err(err) => {
            return Err("config failed: " ++ err)
        }
    }
}

/// Result<Void, E> must also be explicitly matched or returned.
public fn checkValid(path: String) -> Result<Void, String> {
    match readRaw(path) {
        Ok(_) => {
            return Ok()
        }
        Err(err) => {
            return Err(err)
        }
    }
}
```

### 5.8 Implicit Newtype Conversions (`implicitNewtypeConversion`)

- **Severities**: `easy` = Off *(implicit conversion permitted silently)*, `moderate` = **Warning**, `laborious` = **Error**.
- **Scope**: Applies to implicit conversions in **both directions** between a `newtype` and its **immediate** underlying type (`Underlying → Newtype` and `Newtype → Underlying`):
  ```lila
  newtype Customer = Int
  let customer: Customer := 123   // implicit Int -> Customer
  let id: Int := customer         // implicit Customer -> Int
  ```
- **Explicit Conversions**: Explicit conversions (`Customer(123)`, `Int(customer)`) are supported at all three strictness levels and remove the `moderate` warning.
- **Unrelated Newtypes Remain Incompatible**: Implicit conversions between unrelated newtypes (`newtype CustomerId = Int; newtype ProductId = Int`) are **always a compile-time error** at every level, including `easy`. Explicit unwrapping and rewrapping (`ProductId(Int(customer))`) is required.
- **Nested Newtypes**: Only conversions between a `newtype` and its **immediate** underlying type are controlled by strictness levels; multi-step nested chains (e.g., `Int` ↔ `SpecialCustomerId` where `newtype SpecialCustomerId = CustomerId`) are not implicitly converted at any level (use explicit conversions).
- **Non-Forwarding & Safety Preserved**: Newtypes remain distinct nominal types—operators, struct fields, object methods, and `typespec` conformances are never forwarded implicitly, and pointer/isolation safety rules (`takes`, `isolated`) remain hard errors at all levels.

---

## 6. Interaction with Existing Language Features

### `@sideEffects(...)` and `@pure`

- Existing `@sideEffects(...)` and `@pure` enforcement remains a **hard compile-time error** at every strictness level (`easy`, `moderate`, and `laborious`).
- Strictness levels never downgrade effect or purity violations to warnings.

### Generics and `comptime`

- Generic declarations (`fn`, `struct`, `union`, `object`) and `comptime fn` / `comptime { ... }` blocks are checked under the effective strictness level of their defining lexical scope.
- Lexical checks (`unusedLocal`, `unusedParameter`, `unusedOpen`, `unnecessaryMutability`, `missingDocumentation`, `tryForbidden`) report at most once per source declaration rather than repeating per monomorphized specialization.
- Type-dependent checks (`discardedResult`, `unexaminedResult`) recognize both concrete `Result<T, E>` types and generic return/expression types that resolve to `Result<T, E>` upon specialization.

### `where` Modules

- Declarations inside a `where` module inherit the effective strictness of the enclosing callable declaration.
- `@strictness(...)` is forbidden inside `where` modules (`strictnessNotAllowed`).
- `unusedLocal`, `unusedParameter`, `unusedOpen`, `unnecessaryMutability`, `discardedResult`, `tryForbidden`, and `unexaminedResult` all apply normally inside `where` helpers; `missingDocumentation` does not apply to `where` declarations because all `where` items are inherently private.

### Cross-Level Interoperability

- Because strictness levels do not change type signatures, calling conventions, memory representation, `LilaIR`, or runtime behavior, code compiled at any strictness level can freely import, call, conform to typespecs from, and pass values to code compiled at any other strictness level (including `std`).

---

## 7. Compiler Architecture & Implementation Roadmap

Implementing this specification integrates cleanly into the existing compiler pipeline:

1. **[LilaAST.swift](file:///home/loa/Src/Lila/Sources/LilaCompiler/LilaAST.swift)**:
   - Add `public enum LilaStrictnessLevel: String, Equatable, Hashable, Sendable, CaseIterable { case easy, moderate, laborious }`.
   - Add `docComment: String?` metadata on documentable AST declarations (`fn`, `comptimeFunc`, `let`, `var`, `struct`, `union`, `object`, `synchronizedObject`, `newtype`, `alias`, `typespec`, `moduleDecl`, object members).
   - Add `strictness: LilaStrictnessLevel?` to `LilaStmt.moduleDecl` and a file-level `.strictnessDirective(LilaStrictnessLevel)` statement node.
2. **[LilaParser.swift](file:///home/loa/Src/Lila/Sources/LilaCompiler/LilaParser.swift)**:
   - Capture `///` line doc comments and `/** ... */` block doc comments (excluding `////...`, `/**/`, and `/***...`) and attach them across intervening single-line trivia to the immediately following declaration before annotations/visibility.
   - Parse `@strictness(easy | moderate | laborious)` and validate placement rules (allowing only before file-level `module` headers, at entry-file statement index `0` when not followed by inline `module`, and before inline `module <path> { ... }`; rejecting duplicates and forbidden placements).
3. **[LilaModuleSystem.swift](file:///home/loa/Src/Lila/Sources/LilaCompiler/LilaModuleSystem.swift)**:
   - Resolve the effective `LilaStrictnessLevel` for each file and inline module according to the precedence chain (inline `@strictness` > file `@strictness` > CLI `--strictness` > `.easy`, respecting the `isStdlib` exemption).
   - Attach resolved strictness metadata to lowered declarations/scopes and record usage of `open`, `open ... as ...`, and selective `open ... { ... }` items during name resolution for `unusedOpen`.
4. **`Sources/LilaCompiler/LilaStrictnessChecker.swift`** *(new pass)*:
   - Run as a post-type-checking static analysis pass invoked from [LilaTypeChecker.swift](file:///home/loa/Src/Lila/Sources/LilaCompiler/LilaTypeChecker.swift) (after types, aliases, and `typespec` conformances are resolved, and before IR lowering) to check `unusedLocal`, `unusedParameter`, `unnecessaryMutability`, `missingDocumentation`, `discardedResult`, `tryForbidden`, and `unexaminedResult`.
5. **[LilaTypeChecker.swift](file:///home/loa/Src/Lila/Sources/LilaCompiler/LilaTypeChecker.swift)**:
   - Add `LilaCompileError` cases for strictness errors (`strictnessNotAllowed`, `strictnessUnusedLocal`, `strictnessUnusedParameter`, `strictnessUnusedOpen`, `strictnessUnnecessaryMutability`, `strictnessMissingDocumentation`, `strictnessTryForbidden`, `strictnessDiscardedResult`, `strictnessUnexaminedResult`, `strictnessImplicitNewtypeConversion`).
   - Thread `strictness: LilaStrictnessLevel = .easy` through `checkProgramWithWarnings`.
6. **[LilaInterpreter.swift](file:///home/loa/Src/Lila/Sources/LilaCompiler/LilaInterpreter.swift)** & **[main.swift](file:///home/loa/Src/Lila/Sources/LilaCLI/main.swift)**:
   - Add `--strictness=easy|moderate|laborious` option parsing across `run`, `check`, `dump-ir`, default file execution, and REPL startup.
   - Add `:strictness` / `:strictness <level>` REPL command support.
7. **Test Suite (`Tests/LilaStrictnessTests.swift`)**:
   - Verify all 9 rules across all 3 levels, scope override precedence (both tightening and loosening), multi-file module contributions, `where` inheritance, `std` exemption vs. explicit stdlib check, doc-comment edge cases (`////`, `/**/`, `/***`, blank-line detachment), `Result<T, E>` consumption/forwarding rules, immediate newtype conversion rules, and CLI/REPL flags.

---

## 8. Design Notes & Future Extensions (Non-Normative)

The following extensions are intentionally deferred beyond this specification:

1. **Alternative Name (`rigorous`)**: `rigorous` is retained as a potential alternative name for `laborious` if future feedback favors it, though `laborious` is normative in this specification.
2. **Project & Package Manifest Configuration**: Once LILA introduces a package manifest format, project-wide and package-wide default strictness configuration will slot between CLI flags and file-level `@strictness(...)` in precedence.
3. **Function Contracts (`requires` / `ensures` / invariants)**: When LILA adds contracts, they can integrate naturally with Strictness Levels (optional in `easy`, encouraged/warned in `moderate`, mandatory on public functions in `laborious`).
4. **Explicit Effect & Annotation Mandates**: Future revisions of `laborious` may disallow relying on implicit `@sideEffects(none)` (requiring explicit `@pure` or `@sideEffects(...)` on every function and object), require explicit type annotations on `let`/`var` bindings, require explicit `public`/`private` modifiers on module declarations, or disallow single-expression `= expr` function shorthand.
5. **Expanded Static Hygiene & Error Rules**:
   - Flagging `private`/`isolated` `var` fields on `object`s that are never mutated after `init`.
   - Flagging unused `private` / `fileprivate` module-level declarations.
   - Flagging unattached/dangling doc comments and checking structured doc-comment tags (parameters, return value, errors).
   - Tightening `laborious` `Result` rules to optionally forbid `Err(_)` wildcards or trapping helpers such as `expect(...)`.
6. **Targeted Diagnostic Suppression**: A scoped suppression annotation (e.g., `@allow(unusedParameter)`) if underscore prefixes prove insufficient for future rules.

---

## 9. Diagnostics Summary

| Condition | Rule / Code | `easy` | `moderate` | `laborious` |
|---|---|---|---|---|
| Invalid level name, missing/extra argument, or duplicate `@strictness(...)` on same target | Parse Error | Parse Error | Parse Error | Parse Error |
| `@strictness(...)` placed on non-module declaration, inside function/method, or inside `where` | `strictnessNotAllowed` | Compile Error | Compile Error | Compile Error |
| Invalid `--strictness=...` CLI argument | CLI Error | Exit Code 1 | Exit Code 1 | Exit Code 1 |
| Unused local `let`/`var`, `for` variable, or `match` binding (without `_` prefix) | `unusedLocal` | **Warning** | **Warning** | **Compile Error** |
| Standalone expression of type `Result<T, E>` discarded | `discardedResult` | **Warning** | **Warning** | **Compile Error** |
| Unused callable parameter (without `_` prefix) | `unusedParameter` | Off | **Warning** | **Compile Error** |
| Unused `open`, `open as`, or selective `open { item }` import | `unusedOpen` | Off | **Warning** | **Compile Error** |
| Unmutated `var` binding or non-mutating `mutating fn` (not required by `typespec`) | `unnecessaryMutability` | Off | **Warning** | **Compile Error** |
| Missing non-empty `///` or `/** ... */` doc comment on `public` declaration or `public` object member | `missingDocumentation` | Off | **Warning** | **Compile Error** |
| Use of prefix `try` expression | `tryForbidden` | Off | Off | **Compile Error** |
| `Result<T, E>` value not explicitly matched (`Ok` & `Err`), forwarded, or transferred | `unexaminedResult` | Off | Off | **Compile Error** |
| Implicit conversion between a `newtype` and its immediate underlying type | `implicitNewtypeConversion` | Off | **Warning** | **Compile Error** |
| `@sideEffects(...)` / `@pure` violation *(fundamental language rule)* | Existing effect errors | Compile Error | Compile Error | Compile Error |
