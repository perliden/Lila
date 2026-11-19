# LILA Language Reference (Current Implementation)

This document describes the exact grammar, type system, operators, statements, and runtime semantics currently implemented in the **LILA** prototype compiler and interpreter.

---

## 1. Types & Literals

### Types
LILA currently recognizes three primitive types and open custom type names:

| Type Name | Description | Example Values |
|---|---|---|
| `Int32` | 32-bit signed integer | `-2147483648` to `2147483647` |
| `String` | UTF-8 double-quoted string | `"Hello, world!\n"` |
| `Bool` | Boolean truth value | `true`, `false` |
| `<Identifier>` | Custom type name (e.g., `Point`) | *Syntax accepted in annotations; not yet instantiable* |

### Literals
- **Integer Literals**: Decimal integers within signed 32-bit bounds (`-2147483648` .. `2147483647`). Literals exceeding bounds are rejected at parse time.
- **String Literals**: Enclosed in double quotes (`"..."`). Supported escape sequences:
  - `\n` (newline)
  - `\t` (tab)
  - `\r` (carriage return)
  - `\0` (null byte)
  - `\\` (backslash)
  - `\"` (double quote)
  *Raw unescaped line breaks and unrecognized escape codes cause parse errors.*
- **Boolean Literals**: Keywords `true` and `false`.

---

## 2. Operators & Precedence

Operators are evaluated according to the following precedence levels (highest to lowest):

| Level | Operators | Associativity | Description | Type Rules |
|---|---|---|---|---|
| **1. Primary** | `(expr)`, literals, variables | N/A | Grouping and atomic values | - |
| **2. Multiplicative** | `*`, `/` | **Left** | Multiplication and integer division | `Int32 * Int32 -> Int32`<br>`Int32 / Int32 -> Int32` |
| **3. Additive & Concat** | `+`, `-`, `++` | **Left** | Arithmetic add/subtract and string concatenation | `Int32 + Int32 -> Int32`<br>`Int32 - Int32 -> Int32`<br>`String ++ String -> String` |
| **4. Comparison** | `==`, `!=`, `<`, `<=`, `>`, `>=` | **Non-associative** | Equality and relative ordering | `T == T -> Bool`<br>`T != T -> Bool`<br>`Int32 [<, <=, >, >=] Int32 -> Bool` |

> [!IMPORTANT]
> **Minus Handling**:
> - `-` immediately preceding digits in operand position is part of a negative literal (e.g., `-5`).
> - After an operand, `-` is binary subtraction (`10 - 5`, `a - 5`, `a - -5`).
> - Unary minus on variables or parenthesized expressions (e.g. `-x`, `-(a + b)`) is **not supported** and produces a parse error.
>
> **Non-associative Comparisons**:
> - Chaining comparisons such as `a < b < c` is rejected at parse time. You must write `(a < b)` explicitly or combine them once logical operators exist.

---

## 3. Statements & Declarations

### Variable Declarations
Variables are declared with an explicit type annotation and initialized with `:=`:

```lila
let count: Int32 := 10
var message: String := "Status: " ++ "active"
let isReady: Bool := true
```

- **`let`**: Immutable binding.
- **`var`**: Mutable variable (mutation statements `message := ...` are slated for a future update).

### Built-in Functions
- `print(expr)`: Evaluates `expr` and writes its string representation without a trailing newline.
- `println(expr)`: Evaluates `expr` and writes its string representation followed by a newline `\n`.

### Conditional Branching (`if` / `else`)
```lila
if count > 0 {
    println("Positive")
} else {
    println("Zero or negative")
}
```

- Condition must evaluate to a `Bool` (non-boolean conditions produce a runtime `typeMismatch`).
- Empty blocks `{}` are permitted.
- **Same-line `else` rule**: `else` must appear on the same line as the closing `}` of the `if` block (`} else {`). Placing `else` on a newline is rejected because a newline terminates the `if` statement.
- **No `else if`**: `else if` is disallowed. Use nested blocks instead:
  ```lila
  if a > 0 {
      println("positive")
  } else {
      if a < 0 {
          println("negative")
      } else {
          println("zero")
      }
  }
  ```

---

## 4. Whitespace, Separators & Scoping

### Statement Terminators
- Newlines (`\n`, `\r\n`) and semicolons (`;`) serve as statement terminators.
- Multiple consecutive blank lines and semicolons collapse into a single terminator.
- Inside parentheses `( ... )`, newlines are ignored, allowing multi-line expressions.
- The final statement before a closing `}` or at the end of a file does not require a terminator.

### Lexical Scoping
- Blocks (`{ ... }`) introduce a new nested scope.
- Inner scopes can **shadow** variables from outer scopes.
- Declaring two variables with the same name in the **same** local scope throws a `duplicateVariable` error.
- Variables declared inside an inner block are cleaned up upon block exit and cannot be accessed from outside.

---

## 5. Complete Code Examples

### Example 1: Multi-line Program with Branching
```lila
let count: Int32 := 20
var name: String := "Hello " ++ "world"

if count == 20 {
    println(name)
} else {
    print("No")
}
```

### Example 2: Operator Precedence & Parentheses
```lila
let a: Int32 := 10 + 2 * 5       // a = 20 (multiplication first)
let b: Int32 := (10 + 2) * 5     // b = 60 (parentheses override)
let c: Int32 := 24 / 4 / 2       // c = 3  (left-associative: (24 / 4) / 2)
let s: String := "Total: " ++ "100"

println(s)
println(b)
```

### Example 3: Scoping and Shadowing
```lila
let x: Int32 := 10

if x == 10 {
    let x: Int32 := 99    // Shadows outer x inside this block
    println(x)            // Prints 99
}

println(x)                // Prints 10 (outer x is unaffected)
```

---

## 6. What is NOT Yet Implemented

The following features were intentionally excluded from this initial subset:
1. **Comments**: Neither `//` nor `/* ... */` are recognized yet.
2. **Variable Reassignment**: No `name := expr` statement yet for `var` bindings.
3. **Loops**: No `while`, `for`, or loop control statements (`break`, `continue`).
4. **Logical Operators**: No short-circuit `&&` or `||`, and no unary `!`.
5. **Unary Minus / Negation**: `-x` is not supported (only negative literals like `-5`).
6. **Functions**: No user-defined `func` or custom subroutines.
7. **Custom Type Instantiation**: Custom type names parse in annotations, but structs/constructors do not yet exist.
8. **Arrays & Collections**: No list/tuple/map literals or indexing.
