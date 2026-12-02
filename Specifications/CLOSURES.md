# Closures

**Normative Language Specification — v1 Design (2026-12-01)**

A closure in LILA is an anonymous or statement-local function that carries captured bindings from its creating lexical scope alongside its code.

LILA's closure model follows one guiding principle: **a closure behaves like an object whose fields are its captures.** Every rule LILA already enforces for reading, writing, copying, borrowing, moving (`takes`), and isolating data applies uniformly to a closure's captured environment. Closures introduce no exceptions or loopholes around LILA's pointer, effect, or concurrency guarantees.

Version 1 is deliberately minimal: it covers common pure and owned-state patterns safely and leaves room for future extensions without invalidating v1 code.

---

## 1. Overview & Core Principles

1. **Explicit Capture Lists**: Every closure explicitly declares what it captures in `[...]` immediately after `fn` (or after the closure name). Implicit capture of outer variables is forbidden.
2. **Reuse of Existing Pointer Categories**: Copyable closures use plain function types `(P...) -> R`. Single-access closures and strictly local closures use LILA's existing `single ptr` and `local ptr` modifiers (`single ptr (P...) -> R`, `local ptr (P...) -> R`).
3. **Reuse of Existing Effect Discipline**: Closures in v1 are restricted to `@pure` and `@sideEffects(none)`. Wider effects (`IO`, `State`, `Time`, `Random`, `Environment`) are forbidden.
4. **No `deinit` Captures in v1**: Closures cannot capture `deinit`-bearing types in v1, keeping destruction timing out of stored closure containers until explicit `@deinits` tracking is designed.
5. **Local Convenience, Standalone Explicitness**: Local closures passed directly at a call site infer parameter types, return type, and effect level; standalone closures stored or returned must state them explicitly.
6. **Consistent LILA Syntax**: Closure bodies use LILA's standard syntax (`:=`, explicit `return` in `{ ... }` blocks, `= expr` for single-expression bodies, explicit `-> ReturnType` on standalone closures).

---

## 2. Illustrative Examples

### Standalone `@pure` Copyable Closure

```lila
fn main() {
    let offset := 10
    let addOffset := @pure fn [offset] (x: Int) -> Int = x + offset
    println(addOffset(5)) // 15
}
```

### Non-Capturing and Local Inline Closures

```lila
open std.collections

fn scaleAll(values: Array<Int>, k: Int) -> Array<Int> {
    let doubled := map(values, fn (x) = x * 2)
    return map(doubled, fn [k] (x) = x * k)
}
```

### Named Local Closure in Statement-Level `where`

```lila
open std.collections

fn scaleAllNamed(values: Array<Int>, k: Int) -> Array<Int> {
    return map(values, scale)
    where
        fn scale [k] (x) = x * k
}
```

### Local Closure Capturing a Read-Only `local ptr`

```lila
struct Config {
    factor: Int
}

fn applyLocal(items: Array<Int>, f: local ptr @pure (Int) -> Int) -> Int {
    var sum := 0
    for item in items {
        sum := sum + f(item)
    }
    return sum
}

fn runWithConfig(items: Array<Int>, cfg: local ptr Config) -> Int {
    // Strictly local closure capturing `cfg`: type is `local ptr @pure (Int) -> Int`
    return applyLocal(items, fn [cfg] (x) = x * cfg.factor)
}
```

### Stateful `@sideEffects(none)` Single-Access Closure

```lila
object Counter {
    public var value: Int := 0
}

fn callTwice(f: local ptr @sideEffects(none) () -> Int) -> Int {
    return f() + f()
}

fn takeAndCallOnce(takes f: single ptr @sideEffects(none) () -> Int) -> Int {
    return f()
}

fn main() {
    let counter := mut Counter(value: 0)
    let next := @sideEffects(none) fn [takes counter] () -> Int {
        counter.value := counter.value + 1
        return counter.value
    }
    // `counter` can no longer be used here: it was moved into `next`.

    println(callTwice(next))          // borrows `next` as `local ptr`: prints 3 (1 + 2)
    println(takeAndCallOnce(takes next)) // transfers ownership via `takes`: prints 3
    // `next` can no longer be used here: it was moved.
}
```

### Member Path Captures, Aliased Captures, and Function-Level `where`

```lila
struct Settings {
    scale: Int
    limit: Int
}

fn adjustValues(cfg: Settings, raw: Int) -> Int {
    return clampAndScale(raw)
    where {
        fn clampAndScale [cfg.scale, maxVal := cfg.limit] (v: Int) -> Int {
            if v > maxVal {
                return maxVal * cfg.scale
            }
            return v * cfg.scale
        }
    }
}

// Function-level `where`: ordinary non-capturing helpers (no access to `a`, `b`, or locals)
fn squareSum(a: Int, b: Int) -> Int {
    return square(a) + square(b)
}
where
    fn square(x) = x * x
```

---

## 3. Syntax & Formal Grammar

### Inline and Named Closures

- **Inline closure expression**: Written anywhere an expression is expected.
  - Non-capturing: `[@pure | @sideEffects(none)] fn (params...) [-> ReturnType] ( { ... } | = expr )`
  - Capturing: `[@pure | @sideEffects(none)] fn [captures...] (params...) [-> ReturnType] ( { ... } | = expr )`
- **Named closure declaration** (inside a callable body or statement-level `where`):
  - `[@pure | @sideEffects(none)] fn name [captures...] (params...) [-> ReturnType] ( { ... } | = expr )`
- **Non-capturing closures omit `[]`**: A closure with no captures simply omits the bracketed capture list (`fn (x) = x + 1`). Writing an empty capture list `[]` is not required and is rejected as an empty capture list syntax error.
- **Standard LILA body rules apply**:
  - Assignments inside closure bodies use `:=`.
  - Block-bodied (`{ ... }`) non-`Void` closures require explicit `return expr` statements.
  - Standalone `= expr` closures require an explicit `-> ReturnType` (matching standard LILA single-expression functions); only `{ ... }` void closures may omit `-> Void`.
  - Local closures may omit parameter types, `-> ReturnType`, and effect annotations (inferred per §5).

### Capture List Grammar

```ebnf
closure_expr        ::= annotations_opt "fn" capture_list? "(" param_list_opt ")"
                        return_type_opt callable_body

named_closure_decl  ::= annotations_opt "fn" ident capture_list "(" param_list_opt ")"
                        return_type_opt callable_body

capture_list        ::= "[" capture_item ( "," capture_item )* ","? "]"

capture_item        ::= "takes" ident
                      | ident ":=" capture_path
                      | capture_path

capture_path        ::= ( ident | "self" ) ( "." ident )*

callable_body       ::= block
                      | "=" expr
```

- `takes ident` moves a bare `single [mut] ptr` variable into the closure.
- `capture_path` captures a value by copy or a read-only pointer by sharing; inside the closure body, the captured path is referenced using the same path (e.g. `cfg.scale` or `self.scale`).
- `ident ":=" capture_path` binds the captured path under a new local alias `ident` inside the closure body (e.g. `maxVal := cfg.limit`).
- Duplicate capture names or conflicting aliases within the same capture list are compile-time errors.

### Statement-Level `where` Clauses

A `where` clause may attach directly to an **expression-bearing statement** inside a callable body (`return`, `let`/`var`, assignments, or bare expression statements; not control-flow block headers such as `if`, `while`, `for`, or `match`).

```ebnf
stmt_with_where     ::= expr_bearing_stmt [ newlines_opt stmt_where_clause ]

stmt_where_clause   ::= "where" inline_spaces_opt "{" stmt_where_decl_list_opt "}"
                      | "where" spaces_or_newlines stmt_where_decl

stmt_where_decl     ::= named_closure_decl
                      | annotations_opt "fn" ident "(" param_list_opt ")" return_type_opt callable_body
```

1. **Supported Forms**: Both braceless single-declaration (`where fn scale [k] (x) = x * k`) and braced multi-declaration (`where { ... }` with `{` on the same line as `where`) are supported.
2. **Permitted Declarations**: In v1, statement-level `where` permits only `fn` declarations (closures with `[...]` or local non-capturing helpers). Type declarations (`struct`, `union`, `object`), `let` constants, `open`, and nested `module`s remain restricted to function-level `where` modules (`WHERE_MODULES.md`).
3. **Evaluation & Move Timing**: Any closures defined in a statement-level `where` are constructed at the execution point of the attached statement, before its expression is evaluated:
   - Only parameters and local variables declared **strictly before** the attached statement are in scope for capture.
   - Any `takes` move in a statement-level `where` closure takes effect at that statement; the moved variable cannot be used in subsequent statements (and cannot also be used elsewhere in the same attached statement, enforcing `LP001`/`LP007`).
4. **Precedence on Single-Expression Functions**: On a single-expression function (`fn foo(k: Int) -> Int = expr where ...`), `where` continues to parse as a **function-level `where` module** (preserving backward compatibility with `WHERE_MODULES.md`, where `k` is not in scope). To use a statement-level `where` closure inside `foo`, write either a block body (`{ return expr where ... }`) or an inline closure (`= map(xs, fn [k] (x) = ...)`).

---

## 4. Capture Rules

### Capture Matrix

| Captured Source | Allowed in v1? | Capture Form | Semantics & Constraints |
|---|---|---|---|
| Copyable plain value (`Int`, `Bool`, `String`, copyable `struct`/`object`/`union`, copyable function value) | **Yes** | `[x]` / `[p.f]` / `[a := p.f]` | Copied at closure creation; immutable inside closure body. |
| `multiple ptr T` (read-only shared pointer) | **Yes** | `[p]` / `[obj.p]` / `[a := obj.p]` | Shared read-only; closure may only read through `p`. |
| `single [mut] ptr T` (pointee has no `deinit`) | **Yes** | `[takes p]` | Ownership moved into closure (`LP001` afterward); mutable if `single mut ptr`. |
| `local ptr T` / `local multiple ptr T` (read-only) | **Yes (local only)** | `[p]` / `[obj.p]` / `[a := obj.p]` | Produces a non-escaping `local ptr` closure (`LP005`/`LP008`). |
| `local mut ptr T` | **No** | — | Rejected in v1 (`local mut ptr` cannot be captured). |
| `multiple mut ptr T` | **No** | — | Rejected; shared writable aliases cannot outlive or escape into closures. |
| Any type with `deinit` (direct or transitive) | **No** | — | Rejected in v1 (see §10 Deferred Features). |
| Bare non-copyable composite (e.g. `struct`/`object`/`union` containing `single ptr`, no `deinit`) | **No** | — | Rejected directly (`LP010`/`LP011`); wrap in `single [mut] ptr` and move via `[takes box]`. |
| `synchronized object` (direct or nested) | **No** | — | Rejected in v1 (documented for future reconsideration; see §7). |
| `isolated` object field | **No** | — | Rejected in v1 (preserves non-escape isolation; see §10). |

### Capture Rules in Detail

1. **Explicit Listing Only (No Implicit Capture)**: Referencing an enclosing parameter, local variable, or `self` inside a closure body without listing it (or a path rooted at it, or an alias bound to it) in `[...]` is a compile-time error.
2. **Member Paths and Aliases**:
   - `[cfg.limit]` and `[maxVal := cfg.limit]` are permitted **only** when the resolved target is a copyable value or a read-only `multiple ptr` / `local [multiple] ptr`.
   - `takes` cannot be applied to member paths or aliases (`[takes obj.field]` is rejected per `LP010`); only a bare local/parameter variable holding a `single [mut] ptr` may be moved with `takes`.
   - Capturing a member path or alias evaluates that path once when the closure is created and captures the resulting value or read-only pointer (not a reference to the enclosing container).
3. **Bare Non-Copyable Composites**:
   - Consistent with LILA's existing rule that `takes` only transfers `single [mut] ptr` variables (`LP010`) and non-copyable composite values cannot be copied (`LP011`), a bare `struct`/`object`/`union` variable containing a `single ptr` cannot be captured directly in v1.
   - Programmers holding non-copyable state that should move into a closure allocate it behind a `single [mut] ptr` and write `[takes box]`. (If LILA later extends `takes` to bare non-copyable values, closure capture lists can adopt it uniformly.)
4. **No `takes` on Captured Pointers Inside the Body**:
   - A closure may be invoked multiple times. Giving away an owned captured pointer via `takes` inside the closure body would leave subsequent invocations without the resource, and is therefore a compile-time error.
5. **No Mutation of Captured Value Copies**:
   - All captured plain values (including `var` bindings from the outer scope, member paths, and aliases) are **immutable** inside the closure body. Reassigning a captured value or mutating fields of a captured value `struct`/`object` is a compile-time error.
   - To hold mutable private state across calls, a closure must own a `single mut ptr` moved in via `[takes ptrVar]` and mutate through that pointer (under `@sideEffects(none)`).
6. **Capturing Global `let` Constants and Module Functions**:
   - Top-level/module immutable `let` constants, types, and non-capturing functions are resolved via normal lexical/module scope and do **not** need to be listed in `[...]`. Mutable `var` globals require `@sideEffects(State)`, which is disallowed in v1 closures.

---

## 5. Type System, Ownership, and Effect Levels

### Effect Levels (v1)

A closure in v1 may have only one of two effect levels:

1. **`@pure`**:
   - Cannot mutate any state (neither external state nor owned `single mut ptr` captures).
   - May read captured values and read-only pointers (`multiple ptr`, `local ptr`, or read-only access through an owned `single ptr`).
   - May call only `@pure` functions/methods/closures.
2. **`@sideEffects(none)`**:
   - Performs no external side effects (`IO`, `State`, `Time`, `Random`, `Environment`).
   - May mutate data behind an owned `single mut ptr` captured via `takes`, and call `@pure` or `@sideEffects(none)` functions/methods/closures.

Any closure body that performs `IO`, accesses mutable `var` globals (`State`), uses `Time`/`Random`/`Environment`, spawns/joins `LiThreads`, or calls a function with wider effects is a **compile-time error**.

### Type Representation via Existing Pointer Syntax

Closures reuse LILA's existing pointer modifiers directly in type annotations, parameters, fields, and returns:

| Closure Kind | Effective LILA Type | Copyable? | Calling & Transfer Rules |
|---|---|---|---|
| Non-capturing closure | `[@pure \| @sideEffects(none)] (P...) -> R` | **Yes** | Behaves as a plain function value (copyable, storable, callable freely; see §10 on `@sideEffects(none)` non-capturing closures). |
| `@pure` capturing only values & `multiple ptr` | `@pure (P...) -> R` | **Yes** | Freely copyable, storable in structs/objects/collections, and callable concurrently. |
| `@pure` capturing any `single [mut] ptr` | `single ptr @pure (P...) -> R` | **No** | Single-owner (`LP002`). Transferred with `takes`; borrowed for calls via `local ptr @pure (P...) -> R`. |
| `@sideEffects(none)` capturing any value / `multiple ptr` / `single [mut] ptr` | `single ptr @sideEffects(none) (P...) -> R` | **No** | Single-owner (`LP002`). Transferred with `takes`; borrowed for calls via `local ptr @sideEffects(none) (P...) -> R`. |
| Strictly local closure capturing `local [multiple] ptr` | `local ptr [@pure \| @sideEffects(none)] (P...) -> R` | **No** | Cannot escape scope, be returned, or be stored in heap/fields (`LP005`, `LP008`). Callable directly or passed to `local ptr` parameters. |

- **Pointer Conversion Compatibility**:
  - A plain function value or copyable closure `T_fn` (where `T_fn` is `[@pure | @sideEffects(none)] (P...) -> R`) converts implicitly to `local ptr T_fn` at call sites, and a `single ptr T_fn` borrows implicitly as `local ptr T_fn` at call sites (enforcing `LP007` exclusivity while borrowed).
  - Higher-order functions (such as `std.collections.map` or user utilities) that declare callback parameters as `local ptr @pure (T) -> U` or `local ptr @sideEffects(none) (T) -> U` therefore accept named functions, copyable closures, `single ptr` closures, and `local ptr` closures uniformly.
  - Because `single ptr` closures are non-copyable (`LP002`, `LP011`), placing one inside a `struct`, `object`, or `union` makes that composite non-copyable as well, and placing one behind `multiple ptr` is rejected (`LP013`).
  - Existing effect/purity subtyping applies within matching pointer categories (`@pure` satisfies `@sideEffects(none)`).

### Local vs. Standalone Inference

| Context | Examples | Parameter & Return Types | Effect Level |
|---|---|---|---|
| **Local closure** | Inline argument (`map(xs, fn [k] (x) = x * k)`), or statement-level `where` closure passed directly as a call argument in that statement | **Inferred** from the expected parameter type of the callee (explicit annotations optional if unambiguous) | **Inferred** from body (`@pure` if pure, otherwise `@sideEffects(none)`); must satisfy expected effect bound |
| **Standalone closure** | Stored in `let`/`var`, returned, placed in a composite/array, or statement-level `where` closure not passed directly as a call argument | **Explicitly required** (parameter types and `-> ReturnType`, except `Void` blocks) | **Explicitly required** (`@pure` or `@sideEffects(none)`) |

- If a standalone closure is annotated `@pure` but mutates through an owned `single mut ptr` or calls a `@sideEffects(none)` function, compilation fails with a clear error pointing to the offending operation.
- If a local closure captures a `local [multiple] ptr` and is stored in a variable or returned (escaping its local call site), compilation fails with `LP005`/`LP008`.

### Calling Stateful Closures on `let` vs `var` Bindings

In v1, declaring a single-access stateful closure with `let` (`let next := @sideEffects(none) fn [takes counter] () -> Int { ... }`) prevents **re-assigning** the `next` variable (`next := other` is rejected), while **calling** `next()` is permitted even though `next` is bound with `let`.

> [!NOTE]
> **Documented Design Tension (`let` vs `var`):** Allowing `next()` to mutate owned `single mut ptr` state when `next` is bound with `let` matches LILA's shallow-mutability rule on `let` bindings of `single mut ptr`, but differs from `object` methods where calling a `mutating fn` requires a `var` binding. This behavior may be tightened in a future version (for example, requiring `var` or a `mutating` qualifier when calling a `@sideEffects(none)` closure).

---

## 6. Nested `fn` Declarations & Strictness Levels

1. **No Implicit Capture in Nested `fn`**:
   - Ordinary nested `fn` declarations inside a function/method body (written without a `[...]` capture list) **may no longer implicitly capture** outer parameters or local variables. Any reference to an enclosing parameter or local inside a bare nested `fn` is a compile-time error instructing the programmer either to add an explicit capture list `[...]` or to pass the value as a parameter.
   - Adding an explicit capture list `fn helper [x] (...)` turns the nested `fn` into a named closure subject to all rules in §§3–5.
2. **Strictness Diagnostic for Non-Capturing Nested `fn`**:
   - A bare non-capturing nested `fn` inside a callable body is permitted under `@strictness(easy)`, but because it captures nothing, it is cleaner as a helper in a function-level `where` module.
   - Under `@strictness(moderate)` and `@strictness(laborious)`, declaring a non-capturing nested `fn` inside a callable body emits a **warning** (`[nestedNonCapturingFunction]`): *"non-capturing nested function 'name' should be placed in a function-level 'where' clause"*. (Under `laborious`, per strictness rules, warnings may be promoted if configured as diagnostics, or remain advisory — see `STRICTNESS_LEVELS.md` for warning-to-error promotion rules: specifically in `laborious`, strictness checks become compile errors, encouraging clean separation into `where`.)

---

## 7. Interactions with Other Language Features

### `comptime` Evaluation & Reflection

- Closures are **fully supported** inside `comptime { ... }` blocks, `comptime fn`, and `comptime <expr>` whenever their captures and operations are valid at compile time:
  - `@pure` closures capturing compile-time values (and non-capturing closures) can be created, stored in `comptime` variables, passed to higher-order `comptime` helpers, and invoked during compile-time evaluation.
  - Runtime heap pointers (`single`/`multiple`/`local` pointers) remain forbidden inside `comptime` contexts per LILA's existing `comptime` rules.
  - Compile-time closures cannot escape to runtime (`comptime` closure values are erased/rejected if returned across the comptime-to-runtime boundary, matching existing function-escape rules).

### `invocation` and `LiThreads.launch`

- **`invocation` (Deferred Invocations)**: Closures **cannot** be used as the callee of an `invocation ...` expression in v1 (neither for `execute(takes inv)` nor for `LiThreads.launch(...)`).
- **`LiThreads.launch`**: Closures **cannot** be launched onto another thread via `LiThreads.launch(...)` in v1.
- Both restrictions are intentional v1 simplifications and are documented for future extension once capture transferability, `@pure` closure thread-safety, and single-owner closure movement across threads are specified.

### `synchronized object`

- **Capturing `synchronized object`**: A closure **cannot** capture a `synchronized object` (directly or nested inside a captured value/pointer) in v1. Even though a `synchronized object` is copyable and thread-safe, allowing a `@sideEffects(none)` closure to capture one would let the closure mutate shared external state rather than solely its own owned captures, and complicates transitive monitor/deadlock reasoning. This restriction may be revisited in a future version.
- **Calling Closures Inside `synchronized object`**: Consistent with `SYNCHRONIZED_OBJECTS.md` §8.3, invoking a closure value inside a `synchronized object` method is permitted only if the closure type is `@pure` (e.g. `@pure (T) -> Bool` or `local ptr @pure (T) -> Bool`). Invoking a `@sideEffects(none)` closure inside a synchronized context is a compile-time error.

### Equality, Printing, and Generics

- **No Equality (`==`, `!=`) or Printing (`print`/`println`)**: Function/closure types continue to disallow built-in `==`, `!=`, `print`, and `println`.
- **No Generic Closures**: Closure literals and named closures cannot declare their own generic `<T>` type parameters in v1 (though they may appear inside generic functions and reference the enclosing function's type parameters and `comptime` parameters).

---

## 8. Diagnostics Reference

### Reused Pointer & Ownership Diagnostics

| Code | Trigger in Closure Context |
|---|---|
| `LP001` | Using a `single [mut] ptr` variable after it was moved into a closure via `[takes p]`, or using a `single ptr` closure after passing it with `takes`. |
| `LP002` | Attempting to copy/duplicate a `single ptr` closure (e.g. assigning `let b := a`, passing by value without `takes`, or calling a `single ptr` closure where copying is required). |
| `LP005` | Returning, storing in a field/global, or otherwise escaping a `local ptr` closure that captured a `local [multiple] ptr`. |
| `LP007` | Conflicting simultaneous borrow/use of a `single ptr` closure or of a `local ptr` variable captured by a local closure in the same call expression. |
| `LP008` | Writing a `local ptr` closure type in a struct/object/union field or global declaration. |
| `LP010` | Writing `[takes expr]` on a non-`single-ptr` variable or on a member path (`[takes obj.field]`), or attempting to `takes` a captured pointer inside a closure body. |
| `LP011` | Capturing a bare non-copyable composite value without `single ptr`, or implicitly copying a non-copyable closure. |
| `LP013` | Attempting to create a `multiple ptr` to a single-access closure. |

### Closure-Specific Compile Errors & Strictness Diagnostics

| Diagnostic | Condition & Illustrative Message |
|---|---|
| **Implicit capture** | Using outer identifier `x` inside a closure or nested `fn` without listing it in `[...]`: *"'x' is used in the closure but not in its capture list"*. |
| **Writable shared capture** | Capturing `multiple mut ptr`: *"'buf' is a multiple-access writable pointer and cannot be captured by a closure; capture a read-only pointer, a copy, or move in a single-access pointer"*. |
| **Mutable local capture** | Capturing `local mut ptr`: *"'buf' is a local mutable pointer and cannot be captured by a closure in v1"*. |
| **`deinit` capture** | Capturing a type with `deinit` (directly or nested): *"'sock' has a 'deinit' and cannot be captured by closures in v1"*. |
| **Synchronized object capture** | Capturing a `synchronized object`: *"'counter' is a synchronized object and cannot be captured by closures in v1"*. |
| **Isolated field capture** | Capturing an `isolated` field (`[self.secret]`): *"cannot capture isolated field 'secret' in a closure"*. |
| **Mutating captured value** | Reassigning or mutating a captured plain value inside the body: *"cannot mutate captured value 'count'; closures in v1 may only mutate through an owned 'single mut ptr'"*. |
| **`takes` inside closure body** | Writing `takes p` on a captured pointer inside the closure body: *"'p' is captured by the closure and cannot be given away inside it, because the closure may be called more than once"*. |
| **Wider effect in closure** | Performing `IO`, `State`, `Time`, `Random`, `Environment`, or thread operations in a closure: *"closures in v1 only support '@pure' or '@sideEffects(none)'"*. |
| **Standalone explicitness** | Omitting effect annotation, parameter types, or return type on a standalone closure: *"standalone closures must explicitly declare '@pure' or '@sideEffects(none)', parameter types, and return type"*. |
| **Unsupported `invocation` / `launch`** | Using a closure as the callee of `invocation` or passing to `LiThreads.launch`: *"closures cannot be used with 'invocation' or 'LiThreads.launch' in v1"*. |
| `[nestedNonCapturingFunction]` | Under `@strictness(moderate)` / `@strictness(laborious)`: *"non-capturing nested function 'helper' should be placed in a function-level 'where' clause"*. |

---

## 9. Compiler & Runtime Architecture Notes

1. **AST & Parsing (`LilaParser`, `LilaAST`)**:
   - Extend `LilaExpr` with a closure expression node carrying explicit annotations, capture specs (`copyPath`, `moveVar`, `aliasPath`), parameters, optional return type, and body.
   - Extend `LilaStmt` / statement parsing to attach optional statement-level `where` declarations to expression-bearing statements inside blocks.
   - Extend `FuncDeclarationParser` to accept an optional `[captures...]` list after the function name for nested closures.
2. **Type, Effect & Pointer Checking (`LilaTypeChecker`, `LilaPointerChecker`, `LilaStrictnessChecker`)**:
   - Enforce capture rules, resolve capture-list types/paths at the creation statement, infer local closure parameter/return types and effects, and map closure types to plain, `single ptr`, or `local ptr` function types before pointer checking runs.
   - Reuse `LilaPointerChecker` (`LP001`–`LP016`) on closure creation (`takes` moves, `local ptr` non-escape) and closure usage (`single ptr` non-copyability, `local ptr` borrowing).
   - Remove implicit-capture fallback in nested `fn` checking and add the `[nestedNonCapturingFunction]` strictness check in `LilaStrictnessChecker`.
3. **IR, Bytecode & VM (`LilaIR`, `LilaBytecode`, `LilaVM`, `LilaVMComptimeEvaluator`)**:
   - `LilaIR` and `LilaVM` already represent every function value as a fat pair `(funcID, captures[])` with `MAKE_CLOSURE` and `CALL_VALUE` (`IR_AND_BYTECODE_VM.md` §2.7).
   - Because v1 forbids mutating captured value copies and captures owned mutable state via `single mut ptr` values, v1 closures do **not** require heap-allocated mutable upvalue capture cells—every capture in `captures[]` is simply a read-only value or pointer slot copied/moved at `MAKE_CLOSURE` time.
   - Cleanup of owned `single [mut] ptr` captures inside a `single ptr` closure is handled deterministically when the `single ptr` closure box itself is dropped (since `deinit` captures are forbidden in v1, freeing the closure environment simply frees the captured `single` pointer boxes it owns).

---

## 10. Design Trade-Offs & Deferred Features

### Recorded Design Trade-Offs

#### 1. Freely Copyable Non-Capturing Closures (Adopted in v1)
Under Rule 5, a `@sideEffects(none)` closure that captures state is single-access (`single ptr`), whereas a **non-capturing** `@sideEffects(none)` closure (`fn (x: Int) -> Int = x + 1`) has no captured environment and is freely copyable, matching ordinary named functions.
- **Pros**:
  - Zero friction and full consistency with named functions: `fn (x: Int) -> Int = x + 1` and a named `fn addOne(x: Int) -> Int = x + 1` have the exact same type `(Int) -> Int` and copyability.
  - Existing code expecting copyable `(P) -> R` function values works unchanged.
- **Cons**:
  - Slight asymmetry in Rule 5: adding a capture to a `@sideEffects(none)` closure changes its type from copyable `(P) -> R` to non-copyable `single ptr (P) -> R`, even if the capture is not mutated (though a non-mutating closure can simply be marked `@pure`).

#### 2. Capturing `isolated` Object Fields (Rejected in v1)
Today, `isolated` fields may only be accessed along `self.<field>` inside the owning object's methods and may be passed downward only via `local [mut|multiple] ptr` parameters (`LP005` prevents escape).
- **Pros of allowing in the future**:
  - Would let an object method pass a local closure over its `isolated` collection/buffer directly to helpers like `map` or `filter` without first copying the isolated field or extracting a helper method.
- **Cons (why rejected in v1)**:
  - Increases risk of accidental escape or aliasing violations across closure boundaries unless restricted strictly to non-escaping `local ptr` closures with additional origin tracking.
  - Complicates `synchronized object` guarantees (where `isolated` fields must remain strictly confined under the monitor lock) if closures were ever stored or moved.

#### 3. `let` vs `var` on Stateful Closure Variables (Tension Documented)
In v1, a `let`-bound stateful closure (`let next := @sideEffects(none) fn [takes counter] () -> Int { ... }`) cannot be reassigned to a different closure, yet calling `next()` is allowed and mutates the owned `single mut ptr`.
- **Tension**: Calling `next()` mutates the closure's owned state much like calling a `mutating fn` on an object, which in LILA normally requires a `var` binding (`var obj := ...`).
- **Future options**: Keep shallow mutability for `let`-bound `single mut ptr` closures, or require `var` (and/or a `mutating` function type qualifier) to invoke `@sideEffects(none)` stateful closures.

#### 4. Mutating Captured Value Copies (Rejected in v1)
Allowing a `@sideEffects(none)` closure to mutate plain value copies it captured (treating them as private fields of the closure) was considered and deferred.
- **Pros**:
  - Convenient for small counters/accumulators without allocating a wrapper `object` behind `single mut ptr`.
  - Self-contained state matches many other languages and the "closure as an object" mental model.
- **Cons (why rejected in v1)**:
  - Creates two ways to hold mutable closure state (mutated value copies vs. moved `single mut ptr`) instead of one.
  - Weakens the intuition that a closure over plain values gives consistent results across calls.
  - Forces single-access + mutating-call semantics even on closures with no pointer captures, and requires tracking which captures are mutated.

### Deferred Future Extensions

1. **`deinit` Objects in Captures**: Compute a transitive "contains `deinit`" property on types and closure types (e.g. `@deinits`), requiring explicit acknowledgement on containers/variables (such as `List<@deinits ...>`) and specifying reverse-capture-order destruction so destruction timing is never a silent surprise.
2. **Launching & Deferred Invocations (`LiThreads.launch` and `invocation`)**: Allow transferable `@pure` closures and `takes` of `single ptr` closures in `invocation` and `LiThreads.launch`.
3. **Capturing `synchronized object`**: Revisit whether `@pure` or `@sideEffects(none)` closures may capture `synchronized object` handles and how transitive monitor/deadlock checking applies across stored closures.
4. **Mutating Captured Value Copies**: Revisit if real programs find the `single mut ptr` pattern too verbose for small stateful closures.
5. **Standalone Type & Effect Inference**: Optionally infer parameter/return types and effect levels for standalone `let f := fn [...] (...) = ...` bindings when unambiguous.
6. **Bare Non-Copyable Composite `takes`**: If LILA extends `takes` to move bare non-copyable composite variables (without `single ptr`), allow `[takes s]` in capture lists uniformly.
7. **Wider Effect Levels**: Allow closures with `@sideEffects(IO, ...)` when needed for event handlers or callbacks.
8. **Call-Once Closures**: Allow a closure to `takes` a captured `single ptr` inside its body when the closure type guarantees at-most-once invocation.
9. **Local Mutable Pointer Captures**: Consider allowing `local mut ptr` in strictly non-escaping local closures passed to synchronous higher-order functions (e.g. `forEach`).
10. **Mutable Captures Shared Between Closures**: Remains out as long as `multiple mut ptr` cannot be captured.
