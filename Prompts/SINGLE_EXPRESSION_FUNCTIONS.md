# LILA: Single-Expression Functions

**Normative Language Specification**

## 1. Purpose

Allow concise function declarations when the function body consists of a single expression. This reduces boilerplate and makes anonymous functions less necessary for simple operations.

**Design decision:** LILA supports single-expression function declarations using `=`, following the general approach used by Kotlin.

> [!NOTE]
> Single-expression functions are **not** lambdas or closures, and they have **no** lazy execution or similar delayed-evaluation semantics. They are ordinary LILA declarations whose body is written concisely as a single expression instead of a brace-delimited block.

---

## 2. Syntax

Use `=` between the declaration signature and its expression.

```lila
fn isPositive(n: Int32) -> Bool = n > 0

fn square(n: Int32) -> Int32 = n * n

fn add(a: Int32, b: Int32) -> Int32 = a + b

@sideEffects(IO.Console)
fn printHello() -> Void = println("Hello!")
```

### Multi-Line Formatting

The expression after `=` may start either on the same line as `=` or on the next line (using standard expression whitespace handling):

```lila
fn f(x: Int32) -> Int32 =
    x * 2
```

### Applicable Declarations

Single-expression `= expr` syntax is supported uniformly across:

- **Standalone functions**: top-level and local `fn` declarations, generic functions, and `comptime fn` declarations.
- **Object methods**: both `fn` and `mutating fn` methods inside `object` declarations.
- **Object operators**: `operator` declarations inside `object` declarations.

```lila
comptime fn twice(n: Int) -> Int = n * 2

fn identity<T>(x: T) -> T = x

object Vec2 {
    public var x: Int32
    public var y: Int32

    public fn sum() -> Int32 = self.x + self.y

    public mutating fn bumpX() -> Int32 {
        self.x := self.x + 1
        return self.x
    }

    public mutating fn bumpTwice() -> Int32 = self.bumpX() + self.bumpX()

    public operator +(lhs: Vec2, rhs: Vec2) -> Vec2 =
        Vec2(x: lhs.x + rhs.x, y: lhs.y + rhs.y)
}
```

---

## 3. Semantics

- The expression is evaluated when the function (or method/operator) is called — there is no lazy execution or deferred evaluation.
- Its resulting value is automatically returned.
- No explicit `return` keyword is needed.
- **Explicit return type required**: The return type must be explicitly declared on all single-expression declarations. Omitting the return type — including omitting `-> Void` (for example, `fn printHello() = println("Hello!")` or `fn square(n: Int32) = n * n`) — is rejected as a syntax error, even though block-bodied functions may omit `-> Void`.
- Functions returning `Void` can also use this syntax when `-> Void` is written explicitly (e.g., `fn printHello() -> Void = println("Hello!")`).
- The expression must be a single valid LILA expression.
- All standard LILA compile-time checks apply identically to single-expression declarations, including type checking, side-effect annotations (e.g., `@sideEffects(IO.Console)` when calling `println`), pointer/ownership rules, isolation rules, and `comptime` restrictions.

---

## 4. Equivalent Block Syntax

Single-expression functions are syntactic sugar for ordinary function bodies.

For example:

```lila
fn square(n: Int32) -> Int32 = n * n
```

Is equivalent to:

```lila
fn square(n: Int32) -> Int32 {
    return n * n
}
```

Both forms must have identical compile-time checking and identical runtime behaviour.

---

## 5. Implementation Scope & Design Boundaries

- Extend the parser for standalone functions (`fn`, `comptime fn`), object methods (`fn`, `mutating fn`), and object `operator` declarations to recognize `=` (distinct from `==`) after the signature.
- Reject single-expression declarations that omit an explicit `-> ReturnType` (including `-> Void`) with a syntax error.
- Allow optional whitespace and newlines after `=` before parsing the body expression.
- Parse the function body as an expression and desugar it directly into the same single-return block representation (`{ return expr }`), requiring no separate AST node.
- Support `print(...)` and `println(...)` calls in expression position so `-> Void = println(...)` parses as a valid expression, while keeping bare `print`/`println` keywords without `(` rejected as expressions.
- Reuse the existing expression evaluation, type-checking, side-effect checking, and lowering mechanisms.
- No lambda/closure syntax, return-type inference, lazy evaluation, or other function features are introduced as part of this specification. (Note: closures were designed separately in [CLOSURES.md](CLOSURES.md), where they also reuse `= expr` for single-expression closure bodies.)
