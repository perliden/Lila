# Function-Associated Modules (`where`)

The `where` keyword introduces a function-associated local compile-time module containing declarations that belong specifically to the immediately preceding callable declaration.

A `where` module provides a private namespace for organizing helper functions, compile-time constants, types, typespecs, aliases, and module imports without introducing them into the surrounding module's namespace.

---

## 1. Overview & Motivation

In many programs, a function needs small helper functions, intermediate data types, or compile-time constants that exist solely to support that function's implementation. Placing those helpers at the enclosing module level pollutes the module namespace, while placing them directly inside the function body mixes implementation logic with supporting definitions and currently requires full explicit parameter and return type annotations on every helper.

A `where` module attaches directly to a callable declaration, keeping the callable's primary body concise and readable while confining all supporting declarations to a private, zero-overhead compile-time namespace.

---

## 2. Examples

### Multiple Declarations (Braced Form)

```lila
open Collections

func calculateAverage(values: Array<Int>) -> Float {
    return Float(sum(values)) / Float(count(values))
}
where {
    func sum(values) -> Int {
        var total := 0
        for v in values {
            total := total + v
        }
        return total
    }

    func count(values) = values.count()

    struct Statistics {
        min: Int
        max: Int
    }
}
```

### Single Declaration (Braceless Form)

When the `where` module contains only one declaration, braces may be omitted:

```lila
func squareSum(a: Int, b: Int) -> Int {
    return square(a) + square(b)
}
where
    func square(x) = x * x
```

The single declaration may also appear on the same line as `where`:

```lila
func squareSum(a: Int, b: Int) -> Int = square(a) + square(b)
    where func square(x) = x * x
```

### Types, Constants, Recursion, Generics, and Object Methods

```lila
func formatStats(a: Int, b: Int) -> String {
    let stats := PairStats(low: minVal(a, b), high: maxVal(a, b))
    if stats.low == stats.high {
        return "equal"
    }
    return "ordered"
}
where {
    struct PairStats {
        low: Int
        high: Int
    }

    func minVal(x, y) = ifLess(x, y)
    where
        func ifLess(p, q) -> Int {
            if p < q { return p }
            return q
        }

    func maxVal(x, y) -> Int {
        if x > y { return x }
        return y
    }
}

func scaleTwice<T: Number>(value: T, factor: T) -> T {
    return step(step(value, factor), factor)
}
where
    func step(v, f) = v * f

object Counter {
    private var count: Int := 0

    public mutating func addTwice(delta: Int) {
        self.count := self.count + twice(delta)
    }
    where
        func twice(x) = x + x
}
```

---

## 3. Syntax & Formal Grammar

`where` is a reserved keyword in LILA.

### Placement & Delimiter Rules

1. **Association**: A `where` module attaches to the immediately preceding callable declaration.
2. **At Most One Clause**: Any callable may have at most one `where` module. Specifying a second `where` clause after a `where` module is a parse error.
3. **Newlines Before `where`**: Optional spaces, comments, and newlines are permitted between the callable's body (`}` or `= expr`) and the `where` keyword.
4. **Braced Form**:
   - Written `where { ... }`.
   - The opening `{` must appear on the **same line** as `where` (matching `module Name { ... }`). Placing `{` on a subsequent line is a parse error.
   - An empty `where {}` block is permitted as a no-op.
   - Declarations inside `where { ... }` are separated by newlines, `;`, or multi-line block comments, following standard LILA statement-separator rules.
5. **Braceless Single-Declaration Form**:
   - Written `where <where_decl>`.
   - The declaration may appear on the same line as `where` or on a subsequent line, and may carry leading annotations (`@pure`, `@sideEffects(...)`).
   - Only one declaration is permitted in the braceless form.
6. **Nested `where` Clauses**:
   - A `func` (or `comptime func` or `object` callable) declared inside a `where` module may itself have a `where` clause, attaching to that immediately preceding declaration.
7. **Eligible Callables**:
   - Free `func` declarations (top-level, inside `module`, or local inside blocks).
   - `comptime func` declarations.
   - Expression-bodied (`= expr`) functions.
   - Generic functions (`func name<T, ...>(...)`).
   - `object` methods (`[mutating] func`), initializers (`func init`), deinitializers (`deinit`), and custom operators (`operator`).

### Formal EBNF

```ebnf
callable_with_where ::= callable_decl [ newlines_opt where_clause ]

where_clause        ::= "where" inline_spaces_opt "{" where_decl_list_opt "}"
                      | "where" spaces_or_newlines where_decl

where_decl_list_opt ::= sep_opt ( where_decl ( sep where_decl )* sep_opt )?

where_decl          ::= annotations_opt "func" ... ( callable_body ) [ newlines_opt where_clause ]
                      | annotations_opt "comptime" "func" ... ( callable_body ) [ newlines_opt where_clause ]
                      | "let" ident ( ":" type )? ":=" expr
                      | "struct" ...
                      | "union" ...
                      | annotations_opt "object" ...
                      | "newtype" ...
                      | "alias" ...
                      | "sealed"? "typespec" ...
                      | "comptime" "{" stmt_list "}"
                      | "open" dotted_module_path
```

---

## 4. Permitted and Forbidden Declarations

### Permitted Declarations

A `where` module shares the declarative capabilities of an ordinary LILA module:

- `func` and `comptime func` (both block-bodied `{ ... }` and expression-bodied `= expr`, including generic functions)
- `let` immutable compile-time constants (evaluated once at compile time and topologically ordered, with circular constant cycles rejected at compile time)
- `struct`, `union`, `object` (including `isolated`/`private`/`public` members, `init`, `deinit`, and `operator` inside that `object`)
- `typespec` and `sealed typespec`
- `newtype`
- `alias` (type aliases, parameterized/generic type aliases, typespec aliases, and function aliases)
- `comptime { ... }` compile-time verification blocks
- `open <ModulePath>` directives

### Forbidden Constructs

The following are rejected at compile time inside a `where` module:

- **Mutable variables (`var`)**: Ordinary LILA modules disallow module-level `var` declarations; `where` modules likewise forbid `var` to keep `where` free of hidden mutable module state.
- **Executable statements**: Runtime statements (`if`, `while`, `for`, `match`, `return`, `break`, `continue`, assignments, `print`/`println`, bare expressions) cannot appear directly inside `where`.
- **Top-level visibility modifiers**: `public`, `private`, and `isolated` are forbidden directly on declarations inside `where`, because all `where` declarations are inherently private to the enclosing callable. (Member visibility inside an `object` declared within `where` remains valid.)
- **Named submodules**: `module Name { ... }` and file-level `module` headers are forbidden inside `where`.

### Scope of `open` Inside `where`

An `open <ModulePath>` inside a `where` module brings that module's public declarations into scope **only within the `where` module itself**. It does not leak into the enclosing callable's body or into outer scopes.

---

## 5. Scope, Capturing, Generics, Shadowing & Escaping

### Module Association & No Capture

- A `where` module is a compile-time local module, **not** a closure block.
- Declarations inside `where` **cannot capture or reference** the enclosing callable's parameters or local variables (nor local variables of outer enclosing functions). Attempting to reference an enclosing parameter or local variable from inside `where` is a compile-time error.
- Declarations inside `where` **can** reference:
  - Sibling declarations within the same `where` module (order-independent; forward references and mutual recursion are supported).
  - Declarations from the enclosing module, outer `open`ed modules, top-level modules, and globals (subject to `@sideEffects(State)` for mutable `var` globals).
  - Modules opened via `open` inside the `where` module.

### Enclosing Generic & Compile-Time Parameters

- When an enclosing function or `object` declares generic type parameters or `comptime` parameters (e.g., `func process<T: Number, comptime N: Int>(x: T)`), those parameters are in scope throughout its `where` module.
- `where` declarations (helpers, structs, unions, objects, constants) may use those enclosing generic/comptime parameters directly and are specialized along with the enclosing generic declaration during monomorphization.

### Enclosing `object` Context

When `where` is attached to an `object` method, `func init`, `deinit`, or `operator`:

- `where` helpers do **not** receive an implicit `self` and cannot reference `self` or access `isolated` fields directly (compile-time error).
- `Self`, the enclosing `object`'s associated types, generic parameters, and type-level `private` members on explicit instances of that `object` type remain accessible, consistent with LILA's type-level `private` rules.

### Lookup Order & Signature Isolation

- Inside the enclosing callable's **signature** (parameter list and return type), `where` declarations are **not** in scope. This guarantees private `where`-local types (`struct`, `union`, `object`, `newtype`) cannot escape through the enclosing function's signature.
- Inside the enclosing callable's **body**, name lookup searches:
  1. Local variables, parameters, and inner block declarations (innermost to outermost)
  2. The callable's `where` module declarations (and `where` union variant names)
  3. Enclosing lexical scopes and modules

### Name Collisions & Shadowing

- **Compile-Time Errors**:
  - Redefining built-in types or built-in typespecs.
  - Duplicate declaration names within the same `where` module.
  - Declaring a `where` symbol with the same name as a visible module (`nameShadowsModule`).
  - Declaring a `where` symbol with the same name as the enclosing function.
  - Declaring a `where` symbol with the same name as any parameter of the enclosing callable.
- **Compile-Time Warning (Permitted Shadowing)**:
  - A `where` declaration **may** shadow an outer declaration (a declaration in an outer module, an outer `open`ed module, or an outer local scope). Doing so is valid and resolves to the `where` declaration inside both the `where` module and the enclosing callable's body, and emits a compile-time **warning**.

### First-Class Function Escaping

- Because LILA functions are stateless function pointers with zero runtime closure allocation, non-generic `where` functions **may** be returned or passed as first-class function values (matching an expected `(P1, ...) -> R` type, or packaged into `invocation` / `LiThreads.launch`).
- Private `where` types still cannot appear in any enclosing function signature.

---

## 6. Type Inference Rules

Non-generic `func` declarations inside a `where` module support compile-time parameter and return type inference.

### Syntax & Annotation Rules

1. **Parameter Types Optional**: Any or all parameters of a non-generic `where` function may omit `: Type` (e.g., `func scale(x, factor: Int)` or `func add(a, b)`).
2. **Return Type Optional**: Omitting `-> ReturnType` on a non-generic `where` function indicates that the return type should be inferred—valid for both expression-bodied (`= expr`) and block-bodied (`{ ... }`) functions. Explicit `-> Void` or `-> Type` remains permitted.
3. **Explicit `takes` Parameters**: A `takes` parameter may omit its type annotation (`func consume(takes item)`) and infer it from `takes` call sites, or specify an explicit type.
4. **Generic `where` Functions**: Functions inside `where` that declare their own generic parameters (`func helper<T>(...)`) require explicit parameter and return types (identical to standard LILA generic functions).

### Monomorphic Signature Requirement

- Every non-generic `where` function must resolve to a **single, unambiguous concrete signature**.
- LILA does not perform implicit let-polymorphism on unannotated `where` functions and does not perform implicit numeric widening.
- Calling an unannotated `func id(x) = x` with both `Int` and `String`—or with both `Int32` and `Int64`—is a compile-time type conflict error. Use explicit generic parameters (`func id<T>(x: T) -> T = x`) when polymorphism is desired.

### Sources of Type Information

The compiler solves signatures over all `where` functions in the module jointly to a fixed point using:

1. **Direct Call Sites**: Calls from the enclosing callable's body, sibling `where` functions (including chained calls and direct/mutual recursion), and `where` `let` initializers.
2. **Function-Value References**: References to a `where` function in contexts with an expected function type `(P1, ...) -> R` (such as `return helper`, `let f: (Int) -> Int := helper`, or passing `helper` to a higher-order function).
3. **Body Constraints**: Constraints inferred from the helper's own body when unambiguous, such as:
   - Passing a parameter to a function/constructor/method with a known parameter type.
   - Same-type binary operators (`+`, `-`, `*`, `/`, `<`, `<=`, `>`, `>=`, `==`, `!=`) where one side has a known concrete type and the other is an unannotated parameter.
4. **Return Statements**:
   - For `= expr`, the return type unifies with the type of `expr`.
   - For `{ ... }`, all `return expr` statements unify to a single concrete return type. If a block body has no `return expr` statements (only bare `return` or falling off the end), its return type infers to `Void`.
5. **Standard Literal Defaulting**: Untyped integer and floating-point literals passed at call sites or returned from bodies default to `Int` (`Int64`) and `Float` (`Float64`) unless another call site or body constraint fixes a specific integer or floating-point type (for example, `square(a) + square(5)` where `a: Int32` unifies `x` to `Int32`).

### Inference Failure Cases

Compilation fails with an error when:

- An unannotated parameter cannot be determined (e.g., an uncalled, unreferenced helper with unannotated parameters).
- Mutual or self-recursion creates an ungrounded cycle with no concrete return type (e.g., `func a(x) = b(x)` and `func b(x) = a(x)` called with `Int` but with no base return expression).
- Two call sites, return paths, or body constraints require incompatible concrete types.
- A block body mixes bare `return` (`Void`) with `return expr` (non-`Void`).

---

## 7. Side Effects, Purity & Compile-Time Execution

### Side-Effect & Purity Inheritance

Consistent with `object` member inheritance, the enclosing callable establishes the effect bound for its `where` module:

- Unannotated `where` functions inherit the enclosing callable's effective `@sideEffects(...)` set and `@pure` status.
  - Inside `func main()` (which defaults to all effects), unannotated `where` helpers may perform I/O such as `println` without extra annotations.
  - Inside `@pure func f()`, unannotated `where` helpers are `@pure`.
  - Inside `@sideEffects(IO.Console) func f()`, unannotated `where` helpers inherit `@sideEffects(IO.Console)`.
- Explicit `@sideEffects(...)` or `@pure` annotations on a `where` function may **restrict** permissions further, but may **never exceed** the enclosing callable's permitted effects (compile-time error).

### `comptime`, `reflect.*`, and REPL

- **Compile-Time Evaluation**: Effect-free `where` functions and `where`-local `comptime func`s may be evaluated at compile time (inside `comptime { ... }`, `comptime <expr>`, or module/where `let` constant initializers).
- **Reflection (`reflect.*`)**: Types declared inside a `where` module carry canonical `where`-scoped names of the form `<enclosing>.where.<Name>` when inspected via `reflect.name(T)` or diagnostics.
- **Interactive REPL**: Functions with braced or braceless `where` modules may be defined and invoked interactively in the REPL.

---

## 8. Relationship to Ordinary Modules & Runtime Representation

| Aspect | Ordinary `module` | Function-Associated `where` Module |
|---|---|---|
| Purpose | Organize reusable declarations across a program | Organize declarations private to one callable |
| Importable / Qualifiable (`open`, `Mod.x`) | Yes (subject to `public`/`private`) | No (never externally addressable) |
| Visibility Modifiers | `public` / `private` | Implicitly private to enclosing callable |
| Mutable Module `var` | Forbidden | Forbidden |
| Signature Type Inference | Explicit types required | Parameter & return type inference supported |
| Runtime Overhead | Zero runtime module objects | Zero runtime module objects |

---

## 9. Diagnostics Summary

| Condition | Kind |
|---|---|
| `where` declaration shadows an outer declaration (module, opened, or local) | **Warning** |
| Second `where` clause on the same callable | Parse Error |
| Opening `{` of `where` on a different line | Parse Error |
| Stray `where` without preceding callable | Parse Error |
| `var`, `public`/`private`/`isolated`, `module`, or executable statement inside `where` | Compile Error |
| `where` declaration name matches enclosing function, enclosing parameter, or visible module | Compile Error |
| `where` declaration references enclosing function parameter or local variable (or `self`) | Compile Error |
| `where` helper annotation exceeds enclosing callable's `@sideEffects` / `@pure` bound | Compile Error |
| Uninferable parameter/return type, ungrounded inference cycle, or conflicting inferred types | Compile Error |
| Circular dependency among `where` `let` constants | Compile Error |
