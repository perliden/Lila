# Forward Pipe Operator (`|>`)

The forward pipe operator `|>` threads a left-hand expression into the **first argument position** of a right-hand call expression. It is a pure lexer/parser AST desugaring with zero runtime, IR, bytecode, or type-system overhead.

---

## 1. Core Desugaring Rules

```lila
x |> f()              // f(x)
x |> f(a, b)          // f(x, a, b)
x |> f<Int>(a)        // f<Int>(x, a)
x |> Mod.f(a, b)      // Mod.f(x, a, b)
x |> Mod.f<T>(a)      // Mod.f<T>(x, a)
x |> Wrapper(a)       // Wrapper(x, a)
x |> Some()           // Some(x)
x |> Result<Int, String>.Ok()  // Result<Int, String>.Ok(x)
x |> f() |> g(c)      // g(f(x), c)
```

### Explicit Call-Form RHS Required

The right-hand side of `|>` **must** be a call expression with explicit parentheses `(...)`. Valid RHS forms are:

* Free function calls: `f(...)`, `f<T>(...)`
* Module-qualified calls: `Mod.f(...)`, `Mod.f<T>(...)`
* Struct and union constructors: `Wrapper(...)`, `Some()`, `Result<Int, String>.Ok(...)`
* Method calls: `obj.m(...)`, `obj.m<T>(...)`
* Indirect calls on callable expressions: `getHandler()(a)`, `(fnRef)(a)`, `(fn(v: Int) -> Int = v + 1)()`
* Chained postfix calls: `lhs` is inserted into the **outermost** call (`x |> makeHelper().run(a)` desugars to `makeHelper().run(x, a)`).

Bare references (`x |> f`, `x |> Mod.f`, `x |> Result<Int, String>.None`), literals (`x |> 42`), and parenthesized whole-RHS calls (`x |> (f())`) are parse errors.

---

## 2. Evaluation Order

* **Free functions, module functions, and constructors** (`lhs |> f(a, b)` → `f(lhs, a, b)`): `lhs` evaluates first, then `a`, then `b`, then `f` is called.
* **Method calls** (`lhs |> obj.m(a)` → `obj.m(lhs, a)`): the receiver `obj` evaluates before `lhs` and `a` under normal method-call order.
* **Indirect calls** (`lhs |> getHandler()(a)` → `getHandler()(lhs, a)`): the callee expression `getHandler()` evaluates before `lhs` and `a` under standard callee-first order.

---

## 3. Precedence & Associativity

`|>` sits at **Level 10**—strictly below Range (`..`, `..<`, Level 9) and above Comparison (`==`, `!=`, `<`, `<=`, `>`, `>=`, Level 11)—and is **left-associative**:

```lila
1 + 2 |> double()                               // double(1 + 2)
0..<5 |> sumRange()                             // sumRange(0..<5)
items |> count() > 0                            // count(items) > 0
a |> isValid() and b |> isValid()               // isValid(a) and isValid(b)
(5 |> double()) + 1                             // explicit parens required
not (0 |> isValid())                            // explicit parens required
-(5 |> double())                                // explicit parens required
```

Because the RHS is parsed at **Level 9 (Range)**, forms like `x |> f() + 1`, `x |> not f()`, and `x |> -f()` parse as non-call RHS expressions and are rejected with a diagnostic suggesting parenthesization (`(x |> f()) + 1`).

`|>` is **not** overloadable via `operator`.

---

## 4. Multiline Continuation & Comments

Outside parentheses, LILA normally terminates statements at newlines and multi-line block comments. Inside a `|>` chain, a narrow continuation rule applies:

* **Before `|>`:** The parser peeks past newlines (`\n`, `\r\n`), line comments (`// ...`), and block comments (`/* ... */`, including nested and multi-line block comments). If the next non-trivia token is `|>`, that trivia is consumed and the pipeline continues; otherwise, the trivia is left untouched so statement termination and doc comments are unaffected.
* **After `|>`:** Newlines and comments immediately after `|>` are ignored before parsing the RHS call.
* **Semicolons always terminate:** `;` is never skipped (`x; |> f()` terminates the statement at `;` and reports a parse error on `|>`).
* **Control-flow headers & REPL:** Multi-line pipes work inside `if`, `else if`, `while`, and `match` scrutinees (terminated by `{`), single-expression `fn ... = ...` bodies, and `where`-attached statements. In the interactive REPL, a line ending with trailing `|>` waits for the next line.

```lila
let result := input
    // leading pipe style
    |> trim()
    /* nested /* block */
       comment */
    |> parse()

let other := input |>
    // trailing pipe style
    trim() |>
    parse()
```

---

## 5. Ownership Transfer (`take`), Borrowing & `mut`

### `take` on the LHS

```lila
take p |> consume(delta)           // consume(take p, delta)
take self.slot |> idOpt()          // idOpt(take self.slot)
take p
    |> consume(delta)              // multiline continuation supported
```

* Supports any whole `!Copyable` variable or `take` parameter (including `single (const | mut) ptr T`, `isolated object`, `deinit` objects/structs, and non-copyable `local` composites — keeping backing container borrow locks active until the enclosing block exits) as well as destructive `take` on mutable `Optional<T>` places (`!Copyable & Escapable`).
* Intermediate pipeline results are fresh rvalues and already move/construct directly without `take`, so `take` is only needed on the initial LHS.
* Contextual `take` is preserved: `take` is treated as ownership transfer only when followed by required whitespace and a valid target starter that is not a binary keyword operator (`div`, `mod`, `shl`, `shr`, `bitAnd`, `bitOr`, `bitXor`, `and`, `or`, `xor`, `in`). Variables or functions named `take` continue to work in `take(x) |> f()`, `take |> f()`, `take.field |> f()`, `take[0] |> f()`, `take + 1 |> f()`, `take div 2 |> f()`, `take<Int>() |> f()`, and `x |> take()`.

### `mut` on the LHS Disallowed

`mut x |> transform(a)` is a parse error. Keep in-place mutation in standard call or method syntax (`transform(mut x, a)` or `x.transform(a)`).

### `take` & `mut` Inside RHS Arguments

Only `mut` on the pipe LHS and `take`/`mut` directly before the RHS call (`x |> take f()`, `x |> mut f()`) are disallowed. Arguments inside the RHS parentheses remain unrestricted:

```lila
x |> combine(take owned)           // combine(x, take owned)
x |> addInto(mut total)            // addInto(x, mut total)
```

### Labeled Arguments, Default Parameters & Constructors

The RHS of `|>` may mix leading positional arguments with trailing labeled arguments and omit defaulted parameters:

```lila
let fields := rawLine |> splitText(",", maxParts: 4)
// desugars to: splitText(rawLine, ",", maxParts: 4)
```

* Piping into a function whose **first** parameter has a default value (e.g., `"Alice" |> greet()` where `fn greet(name: String := "world")`) desugars to `greet("Alice")` and fails with the defaulted-parameter-passed-positionally diagnostic.
* Struct, auto-generated object, and union variant constructors accepting all-labeled arguments (e.g., `Point(x: 1, y: 2)`) continue to reject piping (`1 |> Point(y: 2)`), because `|>` inserts a positional first argument.

---

## 6. Automatic Semantic Integration & Diagnostics

Because desugaring completes during parsing, all downstream checks apply identically to the rewritten call AST:

* **Fresh rvalues & `view` borrows:** Intermediate values pass seamlessly into owned or `view T` parameters.
* **`@lifetime(...)` provenance & borrow locks:** `nums |> pick(1) |> readVal()` preserves borrow provenance and lexical Read/Exclusive locks.
* **Pure-read conditions:** `if take p |> check() { ... }` and `ok and take p |> check()` are rejected as pure-read condition violations.
* **Effects & `comptime`:** `@pure` / `@sideEffects(...)` / `@forbidSideEffects(...)` and `comptime (3 |> double() |> add(1))` check and fold directly on the desugared calls.
* **Source spans:** The desugared call node spans `lhs.start..rhs.end` (or `take.start..rhs.end`) while keeping `lhs` and `rhs` child spans intact for diagnostics.

### Parse-Time Diagnostics

| Invalid Input | Diagnostic |
| :--- | :--- |
| `x \|> f`, `x \|> Mod.f`, `x \|> Result<Int, String>.None`, `x \|> 42` | `right-hand side of '\|>' must be a call expression (e.g., 'x \|> f()')` |
| `x \|> f() + 1`, `x \|> not f()`, `x \|> -f()` | `right-hand side of '\|>' must be a call expression; wrap the pipe in parentheses: '(x \|> f()) + 1'` |
| `x \|> (f())` | `right-hand side of '\|>' must be a call expression, not a parenthesized expression; remove outer parentheses or add '()' for an indirect call` |
| `mut x \|> transform()` | `'mut' is not allowed on the left-hand side of '\|>'; use standard call syntax 'transform(mut x)'` |
| `x \|> take f()` | `'take' cannot appear on the right-hand side of '\|>'` |
| `x \|> mut f()` | `'mut' cannot appear on the right-hand side of '\|>'` |
| `x; \|> f()` or `\|> f()` | `unexpected token '\|>' at start of expression` |
