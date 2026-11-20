# LILA Language Reference

This document describes the exact grammar, type system, operators, statements, program structure, and runtime semantics implemented in the **LILA** compiler and interpreter.

---

## 1. Program Structure & Entry Point

### Program Structure
A LILA program consists of top-level declarations:
- **Variable Declarations**: Global constants (`let`) and global variables (`var`), with optional explicit type annotations.
- **Newtype Declarations**: Distinct nominal wrapper types (`newtype`) backed by existing types.
- **Alias Declarations**: Compile-time type aliases and function aliases (`alias`).
- **Struct Declarations**: Lightweight value record types (`struct`) with public fields and no methods.
- **Object Declarations**: Encapsulated value types (`object`) with visibility modifiers, fields, constructors, and methods.
- **Function Declarations**: User-defined subroutines (`func`), including the required entry point `main()`.

> [!IMPORTANT]
> **No Top-Level Executable Statements**:
> Executable statements (such as `if`, `while`, `for`, assignments, function/method calls, and expressions) are **not permitted** at the top level of a file. All executable code must reside inside functions or object methods/initializers. Placing an executable statement at the top level raises a compile-time error.

> [!NOTE]
> **Compile-Time Checking vs. Runtime Execution**:
> Before running a program, LILA performs a static type-checking and resolution pass (`LilaTypeChecker`) that validates types, resolves `alias` and `newtype` declarations, verifies literal ranges, and rejects mixed-type arithmetic, visibility violations, and mutability errors at compile time. Arithmetic overflow, numeric conversion overflow, division by zero, and dynamic `init` field checks are enforced at runtime.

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
  - `main` may return `Int32` or `Int` (`Int64`): the returned value becomes the process exit code (an `Int64` value outside `Int32` range produces a runtime conversion overflow error).
    ```lila
    func main() -> Int {
        println("Exiting with status 0")
        return 0
    }
    ```
- **Missing Entry Point**: If a file does not define `func main()` (directly or via a function alias), compilation halts with a `missing entry point 'main'` error.
- **Global Initialization**: Global `let` and `var` bindings are initialized in declaration order before `main()` is invoked. They are accessible throughout `main()` and all other functions and object methods.

### Interactive Mode (REPL)
In interactive REPL mode (`lila`), immediate statements and expressions can be executed directly line-by-line without defining or wrapping code in `func main()`. Type definitions, `newtype`, `alias`, functions, and variables persist across lines in the REPL session.

---

## 2. Types & Literals

LILA provides platform-independent fixed-width numeric types, strings, booleans, `Void`, user-defined `struct` and `object` types, nominal `newtype`s, and compile-time `alias`es. All numeric types have fixed widths regardless of whether the host or target is 32-bit or 64-bit; there are no platform-dependent native-sized numeric types.

### Integer Types

#### Signed Integers
| Type | Width | Minimum | Maximum |
|---|---:|---:|---:|
| `Int16` | 16 bits | `-32,768` | `32,767` |
| `Int32` | 32 bits | `-2,147,483,648` | `2,147,483,647` |
| `Int64` | 64 bits | `-9,223,372,036,854,775,808` | `9,223,372,036,854,775,807` |

#### Unsigned Integers
| Type | Width | Minimum | Maximum |
|---|---:|---:|---:|
| `UInt16` | 16 bits | `0` | `65,535` |
| `UInt32` | 32 bits | `0` | `4,294,967,295` |
| `UInt64` | 64 bits | `0` | `18,446,744,073,709,551,615` |

#### Integer Alias
- `Int` is a built-in alias for `Int64` (always 64-bit signed, regardless of platform).

### Floating-Point Types
| Type | Width | Format |
|---|---:|---|
| `Float32` | 32 bits | IEEE 754 binary32 |
| `Float64` | 64 bits | IEEE 754 binary64 |

#### Floating-Point Alias
- `Float` is a built-in alias for `Float64` (always 64-bit binary64, regardless of platform).

### Other Built-In & User-Defined Types
| Type Name | Description | Example Values |
|---|---|---|
| `String` | UTF-8 double-quoted string | `"Hello, world!\n"` |
| `Bool` | Boolean truth value | `true`, `false` |
| `Void` | Unit / no return value | *Return type for side-effecting functions and methods* |
| `<Identifier>` | User-defined `struct`, `object`, `newtype`, or `alias` name | `Point(x: 10, y: 20)`, `CustomerID(42)` |

### Literals
- **Integer Literals**:
  - Default to `Int` (`Int64`) when no integer type context is provided (`let a := 100` has type `Int64`).
  - Adopt the declared integer type directly when assigned to a binding, parameter, struct/object field, or operand with an explicit integer type (`let b: Int32 := 200`, `let c: UInt16 := 500`).
  - The compiler verifies at compile time that the literal fits within the destination integer type's range (e.g., `let v: UInt16 := 70000` or `let u: UInt16 := -1` fails to compile).
  - Minimum signed integer literals (`-32768` for `Int16`, `-2147483648` for `Int32`, `-9223372036854775808` for `Int64`) are valid directly as literals.
  - Type suffixes such as `100u32` or `100u64` are not supported and produce a parse error.
- **Floating-Point Literals**:
  - Written with a decimal point and fractional digits (with optional scientific exponent `[eE][+-]?[0-9]+`, e.g., `3.14`, `-0.5`, `1.0e20`).
  - Default to `Float` (`Float64`) when no `Float32` context is provided (`let pi := 3.141592653589793` has type `Float64`).
  - Adopt `Float32` when assigned in a `Float32` context (`let smallPi: Float32 := 3.14159`) or constructed explicitly with `Float32(3.14159)`.
- **String Literals**: Enclosed in double quotes (`"..."`). Supported escape sequences: `\n`, `\t`, `\r`, `\0`, `\\`, `\"`. Raw unescaped line breaks and unrecognized escape codes cause parse errors.
- **Boolean Literals**: Keywords `true` and `false`.

---

## 3. Numeric Conversions & Arithmetic Rules

### Explicit Numeric Conversions
All conversions between numeric types must be explicit using `TargetType(expr)`. Implicit conversions are never allowed, even when widening (e.g., `Int32` to `Int64`, or `Float32` to `Float64`).

```lila
let a: Int32 := 100
let b: Int64 := Int64(a)

let c: Float32 := Float32(3.14)
let d: Float64 := Float64(c)

let e: Float := Float(b)
```

- **Conversion Overflow**: Explicit conversions from integer-to-integer or float-to-integer (and finite `Float64`-to-`Float32` exceeding `Float32` finite bounds) produce a runtime `conversionOverflow` error if the value lies outside the destination type's representable range. Float-to-integer conversions truncate toward zero before range checking.
- **Floating-Point Precision**: Converting `Float64` to `Float32` uses IEEE 754 binary32 round-to-nearest, ties-to-even rounding when the value is within `Float32` range.

### Mixed-Type Arithmetic
Arithmetic and relative comparisons between different numeric types produce a **compile-time error**. One operand must be explicitly converted first:

```lila
let a: Int32 := 10
let b: Int64 := 20
// let bad := a + b            // Compile-time error
let ok := Int64(a) + b         // Valid: Int64

let n: Int := 10
let x: Float := 2.5
let sum := Float(n) + x        // Valid: Float (Float64)
```

### Checked Integer Arithmetic & Division
- **Checked Integer Overflow**: All integer arithmetic (`+`, `-`, `*`, `/`, and unary `-` on signed integers) is always checked in every build configuration. Overflow or unsigned underflow produces a runtime `integerOverflow` error; silent wrapping is not permitted.
- **Division by Zero**: Dividing by zero produces a runtime `divisionByZero` error for both integer types and floating-point types (`Float32` and `Float64`).
- **Integer Division Truncation**: Integer division truncates toward zero (e.g., `7 / 2 == 3`, `-7 / 2 == -3`).

---

## 4. Operators & Precedence

Operators are evaluated according to the following precedence levels (highest to lowest):

| Level | Operators | Associativity | Description | Type Rules |
|---|---|---|---|---|
| **1. Primary & Postfix** | `(expr)`, literals, variables, `self`, `f(...)`, `T(...)`, `p.x`, `p.m(...)` | Left | Grouping, atomic values, calls, conversions, member access, method calls | - |
| **2. Unary** | `-`, `!` | **Right** | Arithmetic negation and logical NOT | `-SignedInt -> SignedInt`<br>`-Float -> Float`<br>`!Bool -> Bool` |
| **3. Multiplicative** | `*`, `/` | **Left** | Multiplication and division | `N * N -> N`, `N / N -> N` (same numeric type `N`) |
| **4. Additive & Concat** | `+`, `-`, `++` | **Left** | Arithmetic add/subtract and string concatenation | `N + N -> N`, `N - N -> N`<br>`String ++ String -> String` |
| **5. Comparison** | `==`, `!=`, `<`, `<=`, `>`, `>=` | **Non-associative** | Equality and relative ordering | `T == T -> Bool`, `T != T -> Bool` (non-Void)<br>`N [<, <=, >, >=] N -> Bool` (same numeric type `N`) |
| **6. Logical AND** | `&&` | **Left** | Short-circuiting logical conjunction | `Bool && Bool -> Bool` |
| **7. Logical OR** | `\|\|` | **Left** | Short-circuiting logical disjunction | `Bool \|\| Bool -> Bool` |

> [!NOTE]
> **Short-Circuit Evaluation**:
> - `&&` evaluates its left operand first; if `false`, the right operand is not evaluated.
> - `||` evaluates its left operand first; if `true`, the right operand is not evaluated.
>
> **Unary Minus & Literals**:
> - `-` immediately followed by digits parses as a negative literal (allowing minimum signed literals like `-32768`, `-2147483648`, and `-9223372036854775808`).
> - `-` applied to signed integer variables/subexpressions checks for overflow at runtime (e.g., negating `Int64.min` throws `integerOverflow`). Unary `-` on unsigned integer types is a compile-time error.
>
> **Non-associative Comparisons**:
> - Chaining comparisons such as `a < b < c` is rejected at parse time. Use logical operators instead: `(a < b) && (b < c)`.

---

## 5. Statements & Declarations

### Variable Declarations & Type Inference
Variables are declared with `let` (immutable) or `var` (mutable) and initialized with `:=`. Explicit type annotations are optional when the type can be inferred from the initializer expression:

```lila
let count := 10                        // Inferred Int (Int64)
let pi := 3.141592653589793            // Inferred Float (Float64)
let smallCount: Int32 := 100           // Explicit Int32
var message: String := "Status: " ++ "active"
let isReady := true                    // Inferred Bool
```

- **`let`**: Immutable binding. Attempting to reassign raises a compile-time error.
- **`var`**: Mutable variable binding.

### Variable Reassignment
Mutable variables declared with `var` can be reassigned with `:=`:

```lila
var count: Int32 := 0
count := count + 1
```

Reassigning to a `let` binding or assigning a value of mismatched type produces a compile-time error.

### Newtype Declarations (`newtype`)
A `newtype` introduces a distinct nominal type backed by an existing type (primitive, `struct`, `object`, or another `newtype`):

```lila
newtype CustomerID = Int
newtype OrderID = Int
newtype SpecialCustomerID = CustomerID
newtype Celsius = Float
```

- **Nominal Identity**: `CustomerID`, `OrderID`, and `Int` are three distinct, incompatible types at compile time.
- **Explicit Bidirectional Conversions**:
  - Wrap an underlying value: `let id: CustomerID := CustomerID(42)`
  - Unwrap to the underlying type: `let raw: Int := Int(id)`
  - Nested newtypes convert directly in both directions with intermediate or original underlying types (`SpecialCustomerID(42)`, `CustomerID(specialId)`, `Int(specialId)`).
- **No Automatic Forwarding**: Newtypes do not inherit operators (`+`, `-`, `<`), struct fields, or object methods from their underlying type; unwrap explicitly before performing operations (`==` and `!=` remain available between two values of the same newtype).
- **Cycle Detection**: Circular or recursive newtype definitions (such as `newtype A = B; newtype B = A`) fail at compile time.
- **Representation**: Newtypes are resolved and erased during type checking, adding no runtime wrappers or overhead.

### Alias Declarations (`alias`)
The `alias` keyword introduces a compile-time alternative name for an existing type or function:

```lila
alias CustomerID = Int
alias Text = String

func calculateSomething(value: Int) -> Int {
    return value * 2
}

alias calculate = calculateSomething
```

- **Type Aliases**: Completely interchangeable with the aliased type (no new identity, no conversion required). Multiple aliases may refer to the same underlying type, including built-ins, `struct`s, `object`s, `newtype`s, and other type aliases.
- **Function Aliases**: Refer directly to the target function with identical parameters, return type, and behavior without introducing wrapper calls.
- **Scope & Validation**: Aliases follow lexical scoping rules. Unresolved targets, circular alias definitions, built-in type redefinitions, and attempts to alias variables or constants are rejected at compile time.

| Feature | `alias` | `newtype` |
|---|---|---|
| Introduces a new type identity | No | Yes |
| Compatible with underlying type | Yes | No |
| Requires explicit conversions | No | Yes |
| Runtime overhead | None | None (erased at compile time) |
| Supported targets | Types and functions | Types |

### Struct Declarations & Instantiation
Structs define lightweight composite value types with always-public mutable fields and no methods:

```lila
// Field declarations can be newline-separated or comma-separated
struct Point {
    x: Int32
    y: Int32
}

struct Size { width: Int, height: Int }
```

- **Instantiation**:
  Constructed using the struct name as a constructor call, with labeled arguments or positional arguments matching field order:
  ```lila
  let p1: Point := Point(x: 10, y: 20)
  let p2 := Point(10, 20)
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
  - Methods that modify `self` fields or call `self.mutatingMethod()` must be marked with `mutating func`. Calling a `mutating func` on an immutable binding or temporary value (e.g. `Person("A", 1).setAge(2)`) fails at compile time.

### Functions
User-defined functions are declared with `func`:

```lila
func add(a: Int, b: Int) -> Int {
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
var count := 5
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
Range bounds must share the same integer type (defaulting to `Int` / `Int64` when untyped literals are used). If `start > end`, the loop executes 0 times. The loop variable is an immutable local binding scoped to each iteration.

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

## 6. Comments, Whitespace & Scoping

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
- Declaring two variables or parameters with the same name in the same scope raises a compile-time duplicate declaration error.
- Variables declared in inner blocks are deallocated upon block exit.

---

## 7. Complete Code Examples

### Example 1: Fixed-Width Numerics, Newtypes, and Aliases
```lila
alias UserName = String
newtype Celsius = Float
newtype CustomerID = Int

func toFahrenheit(temp: Celsius) -> Float {
    return Float(temp) * 1.8 + 32.0
}

alias convertToF = toFahrenheit

func main() -> Int {
    let name: UserName := "Alice"
    let id := CustomerID(42)
    let roomTemp := Celsius(20.0)
    let small: Int16 := 500
    let expanded := Int64(small) + Int(id)

    println(name)
    println(convertToF(roomTemp))
    println(expanded)
    return 0
}
```

### Example 2: Objects, Encapsulation, and Mutating Methods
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
    var alice := Person("Alice", 30)
    alice.haveBirthday()
    println(alice.name)     // Prints Alice
    println(alice.getAge()) // Prints 31
}
```

### Example 3: Functions, Structs, and Field Mutation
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

---

## 8. What is NOT Yet Implemented

The following features remain outside the current language version:
1. **Arrays & Collections**: No list/tuple/map literals or array indexing (`arr[i]`).
2. **References & Reference Semantics**: Objects and structs currently operate with value/copy semantics.
3. **Inheritance / Protocols**: Objects do not yet support inheritance or interfaces/protocols.
4. **Value-Constrained Newtypes**: Value ranges (e.g., `newtype Percent = Int 0..100`) and generics are not yet supported.
