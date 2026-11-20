# LILA Language Reference

This document describes the exact grammar, type system, operators, statements, program structure, and runtime semantics implemented in the **LILA** compiler and interpreter.

---

## 1. Program Structure & Entry Point

### Program Structure
A LILA program consists of top-level declarations:
- **Variable Declarations**: Global constants (`let`) and global variables (`var`).
- **Struct Declarations**: Lightweight value record types (`struct`) with public fields and no methods.
- **Object Declarations**: Encapsulated value types (`object`) with visibility modifiers, fields, constructors, and methods.
- **Function Declarations**: User-defined subroutines (`func`), including the required entry point `main()`.

> [!IMPORTANT]
> **No Top-Level Executable Statements**:
> Executable statements (such as `if`, `while`, `for`, assignments, function/method calls, and expressions) are **not permitted** at the top level of a file. All executable code must reside inside functions or object methods/initializers. Placing an executable statement at the top level raises a runtime error.

### Entry Point (`func main`)
Execution of a LILA program begins with the `main` function:
```lila
func main() {
    println("Hello, world!")
}
```

- **Parameters**: `main` takes no parameters (`func main()`).
- **Return Type & Exit Codes**:
  - `main` may omit the return type or return `Void`: the program exits with code `0`.
  - `main` may return an `Int32`: the returned value becomes the process exit code.
    ```lila
    func main() -> Int32 {
        println("Exiting with status 0")
        return 0
    }
    ```
- **Missing Entry Point**: If a file does not define `func main()`, the runtime halts with a `missing entry point 'main'` error.
- **Global Initialization**: Global `let` and `var` bindings are initialized in declaration order before `main()` is invoked. They are accessible throughout `main()` and all other functions and object methods.

### Interactive Mode (REPL)
In interactive REPL mode (`lila`), immediate statements and expressions can be executed directly line-by-line without defining or wrapping code in `func main()`.

---

## 2. Types & Literals

### Types
LILA recognizes four primitive types and user-defined custom `struct` and `object` types:

| Type Name | Description | Example Values |
|---|---|---|
| `Int32` | 32-bit signed integer | `-2147483648` to `2147483647` |
| `String` | UTF-8 double-quoted string | `"Hello, world!\n"` |
| `Bool` | Boolean truth value | `true`, `false` |
| `Void` | Unit / no return value | *Return type for side-effecting functions and methods* |
| `<Identifier>` | Custom `struct` or `object` type name (e.g., `Point`, `Person`) | `Point(x: 10, y: 20)`, `Person(30)` |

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

## 3. Operators & Precedence

Operators are evaluated according to the following precedence levels (highest to lowest):

| Level | Operators | Associativity | Description | Type Rules |
|---|---|---|---|---|
| **1. Primary & Postfix** | `(expr)`, literals, variables, `self`, `f(...)`, `p.x`, `p.m(...)` | Left | Grouping, atomic values, calls, member access, and method calls | - |
| **2. Unary** | `-`, `!` | **Right** | Arithmetic negation and logical NOT | `-Int32 -> Int32`<br>`!Bool -> Bool` |
| **3. Multiplicative** | `*`, `/` | **Left** | Multiplication and integer division | `Int32 * Int32 -> Int32`<br>`Int32 / Int32 -> Int32` |
| **4. Additive & Concat** | `+`, `-`, `++` | **Left** | Arithmetic add/subtract and string concatenation | `Int32 + Int32 -> Int32`<br>`Int32 - Int32 -> Int32`<br>`String ++ String -> String` |
| **5. Comparison** | `==`, `!=`, `<`, `<=`, `>`, `>=` | **Non-associative** | Equality and relative ordering | `T == T -> Bool`<br>`T != T -> Bool`<br>`Int32 [<, <=, >, >=] Int32 -> Bool` |
| **6. Logical AND** | `&&` | **Left** | Short-circuiting logical conjunction | `Bool && Bool -> Bool` |
| **7. Logical OR** | `\|\|` | **Left** | Short-circuiting logical disjunction | `Bool \|\| Bool -> Bool` |

> [!NOTE]
> **Short-Circuit Evaluation**:
> - `&&` evaluates its left operand first; if `false`, the right operand is not evaluated.
> - `||` evaluates its left operand first; if `true`, the right operand is not evaluated.
>
> **Unary Minus & Literals**:
> - `-` immediately followed by digits in operand position parses as a negative literal (e.g., `-2147483648`).
> - `-` applied to variables or subexpressions (e.g., `-x`, `-(a + b)`) evaluates unary arithmetic negation with signed 32-bit overflow checking (negating `-2147483648` throws an overflow runtime error).
>
> **Non-associative Comparisons**:
> - Chaining comparisons such as `a < b < c` is rejected at parse time. Use logical operators instead: `(a < b) && (b < c)`.

---

## 4. Statements & Declarations

### Variable Declarations
Variables are declared with an explicit type annotation and initialized with `:=`:

```lila
let count: Int32 := 10
var message: String := "Status: " ++ "active"
let isReady: Bool := true
```

- **`let`**: Immutable binding. Attempting to reassign raises a runtime error.
- **`var`**: Mutable variable binding.

### Variable Reassignment
Mutable variables declared with `var` can be reassigned with `:=`:

```lila
var count: Int32 := 0
count := count + 1
```

Reassigning to a `let` binding throws `cannotAssignToImmutableVariable`. Assigning a value of mismatched type throws `typeMismatch`.

### Struct Declarations & Instantiation
Structs define lightweight composite value types with always-public mutable fields and no methods:

```lila
// Field declarations can be newline-separated or comma-separated
struct Point {
    x: Int32
    y: Int32
}

struct Size { width: Int32, height: Int32 }
```

- **Instantiation**:
  Constructed using the struct name as a constructor call, with labeled arguments or positional arguments matching field order:
  ```lila
  let p1: Point := Point(x: 10, y: 20)
  let p2: Point := Point(10, 20)
  ```
- **Member Access & Mutation**:
  Access fields via dot syntax (`p1.x`). If the variable was declared with `var`, individual fields can be mutated (`origin.x := 100`).

### Objects & Methods (`object`)
Objects define encapsulated value types with explicit visibility, `let`/`var` fields, optional default field initializers, an optional `func init`, and methods:

```lila
object Person {
    private var age: Int32 := 0
    public let name: String

    func init(name: String, age: Int32) {
        self.name := name
        self.age := age
    }

    public func getAge() -> Int32 {
        return self.age
    }

    public mutating func setAge(age: Int32) {
        self.age := age
    }
}
```

- **Visibility (`public` / `private`)**:
  - Fields and methods default to **`private`** when visibility is omitted.
  - `func init` defaults to **`public`** when visibility is omitted.
  - Privacy is type-level: an object's methods and `init` may access `private` fields and methods on `self` and on other instances of the same object type, while external code and other object types cannot.
- **Fields (`let` / `var`)**:
  - Must specify `let` or `var` and an explicit type annotation, with an optional default initializer (`:= expr`).
- **Constructors (`func init` vs. Automatic Constructor)**:
  - Explicit initializers must be written `[public | private] func init(...) { ... }` (cannot be marked `mutating` and cannot specify a `-> ReturnType`).
  - Default field initializers are evaluated before the `init` body. Inside `init`, both `var` and `let` fields may be assigned via `self.field := expr` (a `let` field can be assigned at most once during `init`). Every field must be initialized by the end of `init`.
  - When no explicit `func init` is declared, an automatic `public` constructor is generated. It evaluates default field initializers first and accepts labeled arguments (overriding defaults) or positional arguments (with trailing defaulted fields optional).
- **`self` & Methods**:
  - All member methods inside `object` require `func`.
  - Inside methods and `init`, fields and sibling methods must always be accessed explicitly via `self.field` and `self.method(...)`.
- **Mutating Methods & Value Semantics**:
  - Objects currently use **value semantics**: assignment and parameter passing copy the value, and `==` / `!=` compare structurally.
  - Declaring `let p: Person := ...` makes the entire object immutable: neither `p.publicVar := ...` nor calling a `mutating func` on `p` is allowed.
  - Methods that modify `self` fields or call `self.mutatingMethod()` must be marked with `mutating func`. Calling a `mutating func` on an immutable binding or temporary value (e.g. `Person("A", 1).setAge(2)`) fails at runtime.

### Functions
User-defined functions are declared with `func`:

```lila
func add(a: Int32, b: Int32) -> Int32 {
    return a + b
}

func greet(name: String) {
    println("Hello, " ++ name ++ "!")
}
```

- **Return Type**:
  - Specified with `-> ReturnType`.
  - Omitted for void procedures (defaults to `Void`).
- **Return Statement**:
  - `return expr` returns a value matching the declared return type.
  - Bare `return` exits a void function early.
- **Recursion**: Functions can call themselves recursively and resolve through lexical scoping.

### Loops & Loop Control
LILA provides both `while` loops and range-based closed `for` loops:

#### While Loops
```lila
var count: Int32 := 5
while count > 0 {
    count := count - 1
}
```

#### Range-based For Loops (Closed Range)
Iterates over a closed integer range from `start` up to and including `end`:

```lila
for i in 1..5 {
    println(i)
}
```
If `start > end`, the loop executes 0 times. The loop variable is an immutable local binding scoped to each iteration.

#### Loop Control (`break` and `continue`)
- `break`: Immediately terminates the innermost loop.
- `continue`: Skips to the next iteration of the innermost loop.

```lila
for i in 1..10 {
    if i == 3 {
        continue
    }
    if i == 7 {
        break
    }
    println(i)
}
```

### Conditional Branching (`if` / `else`)
```lila
if count > 0 {
    println("Positive")
} else {
    println("Zero or negative")
}
```

- Condition must evaluate to a `Bool`.
- **Same-line `else` rule**: `else` must appear on the same line as the closing `}` of the `if` block (`} else {`).
- **No `else if`**: Use nested blocks inside `else { if ... }`.

### Built-in Functions
- `print(expr)`: Evaluates `expr` and writes its string representation without a trailing newline.
- `println(expr)`: Evaluates `expr` and writes its string representation followed by a newline `\n`.

---

## 5. Comments, Whitespace & Scoping

### Comments
- **Line Comments**: Start with `//` and continue to the end of the line or end of file:
  ```lila
  // This is a line comment
  let x: Int32 := 10 // trailing comment
  ```
- **Block Comments**: Enclosed in `/* ... */`, can span multiple lines, and support nesting:
  ```lila
  /* Multi-line comment
     /* Nested comment block */
     End of outer comment */
  let y: Int32 := 20
  ```

### Statement Terminators
- Newlines (`\n`, `\r\n`) and semicolons (`;`) serve as statement terminators.
- Inside parentheses `( ... )`, newlines are ignored, allowing multi-line parameter and argument lists.
- The final statement before a closing `}` or at the end of a file does not require a terminator.

### Lexical Scoping
- Blocks (`{ ... }`), loops, and function/method bodies introduce a new nested scope.
- Inner scopes can **shadow** variables from outer scopes.
- Declaring two variables or parameters with the same name in the same scope throws a duplicate declaration error.
- Variables declared in inner blocks are deallocated upon block exit.

---

## 6. Complete Code Examples

### Example 1: Objects, Encapsulation, and Mutating Methods
```lila
object Person {
    private var age: Int32 := 0
    public let name: String

    func init(name: String, age: Int32) {
        self.name := name
        self.age := age
    }

    public func getAge() -> Int32 {
        return self.age
    }

    public mutating func haveBirthday() {
        self.age := self.age + 1
    }
}

func main() {
    var alice: Person := Person("Alice", 30)
    alice.haveBirthday()
    println(alice.name)     // Prints Alice
    println(alice.getAge()) // Prints 31
}
```

### Example 2: Functions, Structs, and Field Mutation
```lila
struct Vector2D {
    x: Int32
    y: Int32
}

func addVectors(v1: Vector2D, v2: Vector2D) -> Vector2D {
    return Vector2D(x: v1.x + v2.x, y: v1.y + v2.y)
}

var position: Vector2D := Vector2D(x: 0, y: 0)
let velocity: Vector2D := Vector2D(x: 5, y: 10)

func main() {
    for step in 1..3 {
        position := addVectors(position, velocity)
    }

    println(position.x) // Prints 15
    println(position.y) // Prints 30
}
```

### Example 3: Recursive Factorial with While and Exit Code
```lila
func factorial(n: Int32) -> Int32 {
    if n <= 1 {
        return 1
    }
    return n * factorial(n - 1)
}

func main() -> Int32 {
    var i: Int32 := 1
    while i <= 5 && true {
        print(i)
        print("! = ")
        println(factorial(i))
        i := i + 1
    }
    return 0
}
```

---

## 7. What is NOT Yet Implemented

The following features remain outside the current language version:
1. **Arrays & Collections**: No list/tuple/map literals or array indexing (`arr[i]`).
2. **References & Reference Semantics**: Objects and structs currently operate with value/copy semantics.
3. **Inheritance / Protocols**: Objects do not yet support inheritance or interfaces/protocols.
