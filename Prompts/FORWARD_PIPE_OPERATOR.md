# Forward Pipe Operator (`|>`) Specification

**Status:** implemented (2026-12-23; self-contained lexer/parser/AST desugaring with zero IR, bytecode, runtime, or type-system prerequisites).

---

## 1. Overview & Motivation

The forward pipe operator `|>` threads a left-hand expression into the **first argument position** of a right-hand call expression, enabling left-to-right dataflow pipelines without currying, partial application, overloading, UFCS, or external type extensions.

Because `|>` desugars directly into ordinary call AST nodes during parsing, piped expressions automatically inherit all downstream compiler checks—type inference, generics, `@lifetime(...)` provenance, lexical borrow locks, `@pure` / `@sideEffects(...)` / `@forbidSideEffects(...)`, pure-read conditions, and `comptime` evaluation.

---

## 2. Core Desugaring Rules

### 2.1 Basic Rewrite

```lila
x |> f()              // desugars to: f(x)
x |> f(a, b)          // desugars to: f(x, a, b)
x |> f<Int>(a)        // desugars to: f<Int>(x, a)
x |> Mod.f(a, b)      // desugars to: Mod.f(x, a, b)
x |> Mod.f<T>(a)      // desugars to: Mod.f<T>(x, a)
x |> Wrapper(a)       // desugars to: Wrapper(x, a)
x |> Some()           // desugars to: Some(x)
x |> f() |> g(c)      // desugars to: g(f(x), c)
```

### 2.2 Explicit Call-Form RHS Required (Bare `x |> f` Rejected)

The right-hand side of `|>` **must** be a call expression with explicit parentheses `(...)`. Bare function references (`x |> f`, `x |> Mod.f`) and bare variants (`x |> Result<Int, String>.None`) are compile-time parse errors.

* Keeps 1-argument and multi-argument pipeline steps visually uniform (`x |> trim() |> split(",")`).
* Supports explicit generic type arguments cleanly (`x |> parse<Int>()`).
* Eliminates ambiguity with function-typed values and closures (`x |> makeHandler()` always desugars to `makeHandler(x)`, never `(makeHandler())(x)`).

### 2.3 Valid RHS Call Forms, Postfix Chains & Evaluation Order

Any postfix call expression with explicit parentheses is valid on the RHS:
* Free function calls: `f(...)`, `f<T>(...)`
* Module-qualified calls: `Mod.f(...)`, `Mod.f<T>(...)`
* Type/struct/union constructors: `Wrapper(...)`, `Result<Int, String>.Ok(...)`
* Method calls on a receiver: `obj.m(...)`, `obj.m<T>(...)`
* Indirect calls on callable expressions: `getHandler()(...)`, `(fnRef)(...)`, `(fn(v: Int) -> Int = v + 1)()`
* Chained postfix calls: `lhs` is inserted into the **outermost** call (`x |> a().b()` → `a().b(x)`).
* Parenthesized whole-RHS calls (`x |> (f())`) are rejected to prevent ambiguity with indirect calls; remove the outer parentheses or add `()` to invoke the returned callable (`x |> (getHandler())(a)`).

**Evaluation order:**
* For free functions, module functions, and constructors (`lhs |> f(a, b)` → `f(lhs, a, b)`): `lhs` evaluates first, then `a`, then `b`, then `f` is invoked—matching LILA's eager left-to-right argument evaluation.
* For method calls (`lhs |> obj.m(a)` → `obj.m(lhs, a)`): because desugaring produces a standard method call, the receiver `obj` evaluates before `lhs` and `a` under normal method-call evaluation order.
* For indirect calls (`lhs |> getHandler()(a)` → `getHandler()(lhs, a)`): the callee expression `getHandler()` evaluates before `lhs` and `a` under standard callee-first evaluation order.

### 2.4 Ownership Transfer (`take`) on LHS, Disallowing `mut` on LHS, & Contextual `take`

* **`take` on the starting LHS is supported:**
  ```lila
  take x |> consume(a)          // desugars to: consume(take x, a)
  take self.slot |> consume(a)  // desugars to: consume(take self.slot, a)
  ```
  * Matches LILA's pointer-only `take` rule (`single [const|mut] ptr T` variables and destructive `take` on mutable `Optional<single [const|mut] ptr T>` fields).
  * Because `take` is a contextual keyword, `take` is parsed as ownership transfer only when followed by required whitespace and a valid target starter that is **not** a binary keyword operator (`div`, `mod`, `shl`, `shr`, `bitAnd`, `bitOr`, `bitXor`, `and`, `or`, `xor`, `in`). Thus `take(x) |> f()`, `take |> f()`, `take.field |> f()`, `take[0] |> f()`, `take + 1 |> f()`, `take div 2 |> f()`, `take<Int>() |> f()`, and `x |> take()` all continue to parse cleanly when `take` is a value or function name.
  * Intermediate pipeline results are fresh rvalues that already move/construct directly without `take`, so `take` is only meaningful on the initial LHS of a pipe chain.
  * In LILA's parser, `UnaryParser` already parses prefix `take <expr>` as `.take(operand)` (used in `return take x`, `match take slot`, tuples, etc.); `PipeForwardParser` unwraps `.take(inner)` into `LilaCallArg(label: nil, marker: .take, expr: inner)` matching `CallArgsParser`.
  * `take <target>` continues onto `|>` across newlines and comments via the same narrow continuation lookahead as any other LHS (`take x\n    |> consume()`).
* **`mut` on the LHS is disallowed:**
  * `mut x |> transform(a)` is a parse error. In-place mutating functions typically return `Void` and do not chain; keeping `mut` in standard call syntax (`transform(mut x, a)` or `x.transform(a)`) preserves a clear visual distinction between value-transforming pipelines and in-place mutation.
* **`take` / `mut` inside RHS arguments remain valid:**
  * Only `mut` on the pipe LHS and `take`/`mut` directly before the RHS call (`x |> take f()`, `x |> mut f()`) are disallowed.
  * Arguments passed inside the RHS parentheses continue to accept `take` and `mut` normally (`x |> combine(take y)` → `combine(x, take y)`, `x |> addInto(mut total)` → `addInto(x, mut total)`).

### 2.5 Labeled Arguments Note

Labeled function arguments are not currently supported in LILA. If labeled function arguments are added in the future, `x |> f(label: a)` will follow the call checker's positional-first argument rules. For existing struct/union constructors that accept all-labeled or all-positional arguments (e.g., `Vector2D(x: 1, y: 2)`), piping inserts a positional first argument, so piping into a labeled constructor call is rejected by the existing constructor checker.

---

## 3. Lexer, Grammar, Precedence & Multiline Rules

### 3.1 Lexer Token

* `LilaLexer` represents operators uniformly via `.operatorSymbol(String)`. `"|>"` is added to `LilaLexer.multiCharOperators` (longest-match first), so `|>` lexes greedily as `.operatorSymbol("|>")` while bare `|` remains `.operatorSymbol("|")` and `||` remains `.operatorSymbol("||")`.
* **No conflicts:** Does not collide with union/typespec `|`, boolean `or`, bitwise `bitOr`, return arrow `->`, or match arm arrow `=>`.
* `|>` is **not** overloadable via `operator`.

### 3.2 Operator Precedence & Associativity

Insert `|>` at **Level 10**—strictly **below Range (`..`, `..<`, Level 9)** and **above Comparison (`==`, `!=`, `<`, `<=`, `>`, `>=`, Level 11)**—shifting Comparison, `and`, `xor`, and `or` down by one level:

| Level | Operators | Associativity |
| :--- | :--- | :--- |
| 1–8 | Primary/Postfix, Unary, `*`/`/`/`div`/`mod`, `+`/`-`/`++`, `shl`/`shr`, `bitAnd`, `bitXor`, `bitOr` | *(unchanged)* |
| 9 | `..`, `..<` | Non-associative |
| **10** | **`\|>`** | **Left-associative** |
| 11 | `==`, `!=`, `<`, `<=`, `>`, `>=` | Non-associative |
| 12 | `and` | Left |
| 13 | `xor` | Left |
| 14 | `or` | Left |

### 3.3 Multiline Continuation & Comment Lookahead Rules

1. **Before `|>` (continuation lookahead):** After parsing an expression at Level 9 (or a previous `|>` step), peek past any sequence of newlines (`\n`, `\r\n`), line comments (`// ...`), and block comments (`/* ... */`, including nested and multi-line block comments). If the next non-trivia token is `|>`, consume the intervening trivia and continue parsing the pipe step. Otherwise, leave the trivia in place so normal statement termination and doc comments are completely unaffected.
2. **Semicolons still terminate:** A `;` is **never** skipped by continuation lookahead. `x; |> f()` terminates the statement at `;` and reports a parse error on the leading `|>`.
3. **After `|>`:** Immediately after consuming `|>`, ignore any newlines and comments before parsing the RHS call expression, allowing either leading-pipe or trailing-pipe formatting.
4. **Control-flow headers & REPL:** Inside `if`, `else if`, `while`, and `match` scrutinees, the condition/scrutinee ends at `{`, so multi-line pipes work naturally. In the interactive REPL, a line ending with trailing `|>` (after stripping comments) waits for additional input.

### 3.4 RHS Parsing, Rejection of Non-Call RHS & AST Spans

* The RHS of `|>` is parsed at **Level 9 (Range)**, keeping precedence strictly consistent with the precedence table.
* Because Level 9 includes binary, range, and unary expressions, `x |> f() + 1`, `x |> not f()`, and `x |> -f()` parse as non-call RHS nodes and are rejected with a diagnostic advising parentheses: `'(x |> f()) + 1'`.
* Parenthesized whole-RHS expressions (`x |> (f())`) are rejected to prevent ambiguity with indirect calls.
* Desugaring constructs a standard call AST node with `lhs` (or `take inner`) prepended as argument 0. The rewritten call node's span covers `lhs.start..rhs.end` (or `take.start..rhs.end`) while preserving `lhs` and `rhs` child spans inside `ParserSyntaxRecorder`, so type/borrow diagnostics point accurately to the piped argument and target call.

---

## 4. Interaction with LILA Semantics (Automatic via Desugaring)

* **Fresh rvalues & `view` borrows**
* **`@lifetime(...)` provenance & borrow locks**
* **Level 1 pure-read conditions**
* **Effects & `@pure`**
* **Pass 5 `comptime`**
* **REPL**

---

## 5. Parse-Time Diagnostics

| Invalid Input | Diagnostic |
| :--- | :--- |
| `x \|> f`, `x \|> Mod.f`, `x \|> Result<Int, String>.None`, `x \|> 42` | `right-hand side of '\|>' must be a call expression (e.g., 'x \|> f()')` |
| `x \|> f() + 1`, `x \|> not f()`, `x \|> -f()` | `right-hand side of '\|>' must be a call expression; wrap the pipe in parentheses: '(x \|> f()) + 1'` |
| `x \|> (f())` | `right-hand side of '\|>' must be a call expression, not a parenthesized expression; remove outer parentheses or add '()' for an indirect call` |
| `mut x \|> transform()` | `'mut' is not allowed on the left-hand side of '\|>'; use standard call syntax 'transform(mut x)'` |
| `x \|> take f()` | `'take' cannot appear on the right-hand side of '\|>'` |
| `x \|> mut f()` | `'mut' cannot appear on the right-hand side of '\|>'` |
| `x; \|> f()` or `\|> f()` | `unexpected token '\|>' at start of expression` |

---

## 6. Folded Clarifications (Resolved Before Implementation)

1. Resolved the Section 3.4 drafting contradiction to normatively parse the RHS at Level 9 (Range), explicitly rejecting unary-wrapped RHS forms (`x |> not f()`, `x |> -f()`).
2. Generalized contextual `take` disambiguation beyond `take(` to also preserve variables named `take` in `take |> f()`, `take.field |> f()`, `take[0] |> f()`, `take + 1 |> f()`, `take<T>() |> f()`, and before binary keyword operators (`take div 2`, `take and other`). Shared the predicate across `UnaryParser` and `CallArgsParser`.
3. Documented indirect-call callee-first evaluation order (`getHandler()` before `lhs` and args), chained postfix insertion into the outermost call (`x |> a().b()` → `a().b(x)`), and explicit rejection of parenthesized whole-RHS calls (`x |> (f())`).
4. Clarified that `take`/`mut` inside RHS argument lists (`x |> combine(take y)`, `x |> addInto(mut total)`) remain valid.
5. Specified exact desugared AST span preservation (`lhs.start..rhs.end` or `take.start..rhs.end`, preserving child spans for `lhs` and `rhs`) and aligned with `LilaLexer`'s `.operatorSymbol("|>")` representation and `UnaryParser`'s existing prefix `take` node.
