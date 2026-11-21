# LILA Language Reference

This document describes the exact grammar, type system, typespecs, generics, operators, statements, program structure, and runtime semantics implemented in the **LILA** compiler and interpreter.

---

## 1. Program Structure & Entry Point

### Program Structure
A LILA program consists of top-level declarations:
- **Variable Declarations**: Global constants (`let`) and global variables (`var`), with optional explicit type annotations.
- **Newtype Declarations**: Distinct nominal wrapper types (`newtype`) backed by existing types, with optional `sealed` and `implements` clauses.
- **Alias Declarations**: Compile-time type aliases (including instantiated generic types) and function aliases (`alias`).
- **Typespec Declarations**: Compile-time capability, category, and behavioral specifications (`typespec` / `sealed typespec`).
- **Struct Declarations**: Lightweight value record types (`struct` / `sealed struct`) with public fields, optional generic parameters, and optional `implements` clauses.
- **Object Declarations**: Encapsulated value types (`object` / `sealed object`) with visibility modifiers, fields, constructors, methods, operators, associated type bindings, optional generic parameters, and optional `implements` clauses.
- **External Conformance Extensions**: Retroactive conformance declarations (`extend`) adding typespec conformance, methods, operators, and associated types to existing or generic types.
- **Function Declarations**: User-defined subroutines (`func`), including generic functions and the required entry point `main()`.

> [!IMPORTANT]
> **No Top-Level Executable Statements**:
> Executable statements (such as `if`, `while`, `for`, assignments, function/method calls, and expressions) are **not permitted** at the top level of a file. All executable code must reside inside functions, object methods/initializers/operators, or `extend` methods/operators. Placing an executable statement at the top level raises a compile-time error.

> [!NOTE]
> **Compile-Time Checking vs. Runtime Execution**:
> Before running a program, LILA performs a static type-checking, typespec verification, generic monomorphization, and lowering pass (`LilaTypeChecker`) that validates types, resolves `alias` and `newtype` declarations, verifies typespec conformances and generic constraints, checks literal ranges, and rejects mixed-type arithmetic, visibility violations, and mutability errors at compile time. Typespecs, aliases, newtypes, `extend` blocks, and unspecialized generic templates are completely erased or monomorphized before execution, introducing zero runtime polymorphism or dynamic dispatch. Arithmetic overflow, numeric conversion overflow, division by zero, and dynamic `init` field checks are enforced at runtime.

### Entry Point (`func main`)
Execution of a LILA program begins with the `main` function:
```lila
func main() {
    println("Hello, world!")
}
```

- **Parameters & Generics**: `main` must not be generic and takes no parameters (`func main()`).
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
- **Global Initialization**: Global `let` and `var` bindings are initialized in declaration order before `main()` is invoked. They are accessible throughout `main()`, functions, object methods, and `extend` blocks.

### Interactive Mode (REPL)
In interactive REPL mode (`lila`), immediate statements and expressions can be executed directly line-by-line without defining or wrapping code in `func main()`. Type definitions, `typespec`, `extend`, `newtype`, `alias`, generic functions, and variables persist across lines in the REPL session.

---

## 2. Types & Literals

LILA provides platform-independent fixed-width numeric types, strings, booleans, `Void`, user-defined `struct` and `object` types, generic type instantiations, associated type projections, nominal `newtype`s, and compile-time `alias`es. All numeric types have fixed widths regardless of whether the host or target is 32-bit or 64-bit; there are no platform-dependent native-sized numeric types.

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
| Type Name | Description | Example Values / Syntax |
|---|---|---|
| `String` | UTF-8 double-quoted string | `"Hello, world!\n"` |
| `Bool` | Boolean truth value | `true`, `false` |
| `Void` | Unit / no return value | *Return type for side-effecting functions and methods* |
| `Self` | Current conforming/enclosing type | *Valid inside `typespec`, `object`, `struct`, and `extend`* |
| `<Identifier>` | User-defined `struct`, `object`, `newtype`, `alias`, or type parameter | `Point(x: 10, y: 20)`, `CustomerID(42)` |
| `Name<T1, T2>` | Instantiated generic `object` or `struct` | `Box<Int32>`, `Pair<Int, String>` |
| `T.Assoc` | Associated type projection | `C.Element`, `Self.Element` |

> [!NOTE]
> **Typespecs Are Constraints, Not Value Types**:
> Typespec names (such as `Number` or `Container`) cannot be used as concrete types for variables, fields, parameters, or return values (e.g., `let x: Number := 1` is a compile-time error). Use generic type parameters constrained by a typespec instead: `func f<T: Number>(x: T)`.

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
| **1. Primary & Postfix** | `(expr)`, literals, variables, `self`, `f(...)`, `f<T>(...)`, `T(...)`, `p.x`, `p.m(...)` | Left | Grouping, atomic values, calls, generic calls, conversions, member access, method calls | - |
| **2. Unary** | `-`, `!` | **Right** | Arithmetic negation and logical NOT | `-SignedInt -> SignedInt`<br>`-Float -> Float`<br>`!Bool -> Bool`<br>Or custom `operator -(v: Self)` / `operator !(v: Self)` |
| **3. Multiplicative** | `*`, `/` | **Left** | Multiplication and division | `N * N -> N`, `N / N -> N` (same numeric type `N`)<br>Or custom `operator *` / `operator /` |
| **4. Additive & Concat** | `+`, `-`, `++` | **Left** | Arithmetic add/subtract and string concatenation | `N + N -> N`, `N - N -> N`<br>`String ++ String -> String`<br>Or custom `operator +` / `-` / `++` |
| **5. Comparison** | `==`, `!=`, `<`, `<=`, `>`, `>=` | **Non-associative** | Equality and relative ordering | `T == T -> Bool`, `T != T -> Bool` (non-Void)<br>`N [<, <=, >, >=] N -> Bool` (same numeric type `N`)<br>Or custom `operator ==` / `!=` / `<` / `<=` / `>` / `>=` |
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
A `newtype` introduces a distinct nominal type backed by an existing type (primitive, `struct`, `object`, generic instantiation, or another `newtype`), optionally marked `sealed` and optionally declaring typespec conformance (`implements`):

```lila
newtype CustomerID = Int
newtype OrderID = Int
newtype SpecialCustomerID = CustomerID
sealed newtype Celsius = Float implements Printable
```

- **Nominal Identity**: `CustomerID`, `OrderID`, and `Int` are three distinct, incompatible types at compile time.
- **Explicit Bidirectional Conversions**:
  - Wrap an underlying value: `let id: CustomerID := CustomerID(42)`
  - Unwrap to the underlying type: `let raw: Int := Int(id)`
  - Nested newtypes convert directly in both directions with intermediate or original underlying types (`SpecialCustomerID(42)`, `CustomerID(specialId)`, `Int(specialId)`).
- **No Automatic Forwarding**: Newtypes do not inherit operators (`+`, `-`, `<`), struct fields, object methods, or typespec conformances from their underlying type; unwrap explicitly or use `extend` / `implements` on the newtype (`==` and `!=` remain available between two values of the same newtype).
- **Cycle Detection**: Circular or recursive newtype definitions (such as `newtype A = B; newtype B = A`) fail at compile time.
- **Representation**: Newtypes are resolved and erased during type checking, adding no runtime wrappers or overhead.

### Alias Declarations (`alias`)
The `alias` keyword introduces a compile-time alternative name for an existing type (including generic instantiations), typespec, or function:

```lila
alias CustomerID = Int
alias Text = String
alias IntBox = Box<Int>

func calculateSomething(value: Int) -> Int {
    return value * 2
}

alias calculate = calculateSomething
```

- **Type Aliases**: Completely interchangeable with the aliased type (no new identity, no conversion required). Multiple aliases may refer to the same underlying type, including built-ins, `struct`s, `object`s, instantiated generics, `newtype`s, and other type aliases.
- **Typespec Aliases**: Refer to an existing typespec and may be used in constraints and `implements` clauses.
- **Function Aliases**: Refer directly to the target function with identical parameters, return type, and behavior without introducing wrapper calls.
- **Scope & Validation**: Aliases follow lexical scoping rules. Unresolved targets, circular alias definitions, built-in type/typespec redefinitions, and attempts to alias variables or constants are rejected at compile time.

| Feature | `alias` | `newtype` |
|---|---|---|
| Introduces a new type identity | No | Yes |
| Compatible with underlying type | Yes | No |
| Requires explicit conversions | No | Yes |
| Runtime overhead | None | None (erased at compile time) |
| Supported targets | Types, typespecs, and functions | Concrete / instantiated types |

### Struct Declarations & Instantiation
Structs define lightweight composite value types with always-public mutable fields and no methods. Structs may optionally be marked `sealed`, declare generic parameters, and declare `implements` conformances:

```lila
// Field declarations can be newline-separated or comma-separated
struct Point {
    x: Int32
    y: Int32
}

sealed struct Pair<A, B> {
    first: A
    second: B
}
```

- **Instantiation**:
  Constructed using the struct name as a constructor call, with labeled arguments or positional arguments matching field order:
  ```lila
  let p1: Point := Point(x: 10, y: 20)
  let p2 := Point(10, 20)
  let pair := Pair<Int32, String>(1, "one")
  let inferredPair := Pair(1, "one")
  ```
- **Member Access & Mutation**:
  Access fields via dot syntax (`p1.x`). If the variable was declared with `var`, individual fields can be mutated (`origin.x := 100`).

### Objects, Methods, Associated Types & Operators (`object`)
Objects define encapsulated value types with explicit visibility, `let`/`var` fields, optional default field initializers, an optional `func init`, methods, optional associated type bindings (`type Assoc = Type`), and optional custom operators (`operator <op>(...) -> Ret`), plus optional `sealed`, generic parameters, and `implements` conformances:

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
  - Fields, methods, and `operator` declarations default to **`private`** when visibility is omitted.
  - `func init` defaults to **`public`** when visibility is omitted.
  - Privacy is type-level: an object's methods, `init`, and `operator` bodies may access `private` fields and methods on `self` and on other instances of the same object type, while external code, `extend` blocks, and other object types cannot.
- **Fields (`let` / `var`)**:
  - Must specify `let` or `var` and an explicit type annotation, with an optional default initializer (`:= expr`).
- **Constructors (`func init` vs. Automatic Constructor)**:
  - Explicit initializers must be written `[public | private] func init(...) { ... }` (cannot be marked `mutating` and cannot specify a `-> ReturnType`).
  - Default field initializers are evaluated before the `init` body. Inside `init`, both `var` and `let` fields may be assigned via `self.field := expr` (a `let` field can be assigned at most once during `init`). Every field must be initialized by the end of `init`.
  - When no explicit `func init` is declared, an automatic `public` constructor is generated. It evaluates default field initializers first and accepts labeled arguments (overriding defaults) or positional arguments (with trailing defaulted fields optional).
- **`self` & Methods**:
  - All member methods inside `object` require `func`.
  - Inside methods and `init`, fields and sibling methods must always be accessed explicitly via `self.field` and `self.method(...)`.
- **Associated Type Bindings (`type AssocName = Type`)**:
  - Supply concrete or parameterized types for typespecs requiring associated types (e.g., `type Element = T`). Inside the object's signatures, `Element` or `Self.Element` resolves to the bound type.
- **Custom Operators (`[public | private] operator <op>(...) -> Ret`)**:
  - Overloadable binary operators: `+`, `-`, `*`, `/`, `++`, `==`, `!=`, `<`, `<=`, `>`, `>=` (require 2 parameters, at least one of type `Self`, non-`Void` return type).
  - Overloadable unary operators: `-`, `!` (require 1 parameter of type `Self`, non-`Void` return type).
  - Operators cannot be marked `mutating`, and `self` is not used directly inside operator bodies; access parameters explicitly instead (e.g., `a.x + b.x`).
- **Mutating Methods & Value Semantics**:
  - Objects currently use **value semantics**: assignment and parameter passing copy the value, and `==` / `!=` compare structurally (unless overridden by a custom `operator ==` / `!=`).
  - Declaring `let p: Person := ...` makes the entire object immutable: neither `p.publicVar := ...` nor calling a `mutating func` on `p` is allowed.
  - Methods that modify `self` fields or call `self.mutatingMethod()` must be marked with `mutating func`. Calling a `mutating func` on an immutable binding or temporary value (e.g. `Person("A", 1).setAge(2)`) fails at compile time.

### Functions
User-defined functions are declared with `func`, optionally with generic parameters:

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
- **Recursion**: Functions (including generic functions) can call themselves recursively and resolve through lexical scoping.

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

## 6. Typespecs & Generics

LILA uses **typespecs** as a unified, compile-time-only mechanism for describing behavioral requirements, operator requirements, type categories, and semantic capabilities. Typespecs do **not** create runtime interface objects or dynamic dispatch; generic code is verified parametrically at declaration time and monomorphized statically at compile time.

### Behavioral Typespecs
A behavioral typespec uses `= object { ... }` to specify required associated types, public fields (`let` / `var`), public methods (`[mutating] func`), and public operators (`operator`):

```lila
typespec Container = object {
    func count() -> Int
    func isEmpty() -> Bool
}

typespec Comparable = object {
    func compare(other: Self) -> Int32
}
```

- Inside a behavioral typespec, `Self` refers to the conforming type.
- Requirements in a typespec cannot be marked `private`, field requirements cannot specify `:=` default values, and method/operator requirements cannot specify `{ ... }` bodies or `init`.
- Typespec requirements are satisfied by `public` members of a conforming type (or public members added via `extend`). A `var` field requirement requires a `var` field, while a `let` field requirement is satisfied by either `let` or `var`. A non-`mutating` method requirement requires a non-`mutating` method, while a `mutating` method requirement is satisfied by either `mutating` or non-`mutating`.

### Built-In & User Type Categories
LILA pre-defines five **sealed** numeric category typespecs:

| Built-In Typespec | Meaning / Membership |
|---|---|
| `SignedInt` | `Int16 \| Int32 \| Int64` |
| `UnsignedInt` | `UInt16 \| UInt32 \| UInt64` |
| `Integer` | `SignedInt \| UnsignedInt` |
| `FloatingPoint` | `Float32 \| Float64` |
| `Number` | `Integer \| FloatingPoint` |

Built-in numeric typespecs cannot be redefined or manually implemented by user types.

### Hierarchical Composition (`&`, `|`) & Transitive Conformance
Typespecs compose using intersection (`&`, higher precedence), union (`|`, lower precedence), and parentheses `( ... )`:
- **Intersection (`A & B`)**: A type must satisfy both `A` and `B`. Behavioral refinements can also be composed inline: `typespec RichContainer = Container & object { func clear() }`.
- **Union (`A | B`)**: A type belongs to either `A` or `B`. Union typespecs cannot be implemented directly via `implements`; types implement one of the constituent typespecs.
- **Transitive Conformance**: If `Sequence = Container & Iterable`, any type implementing `Sequence` automatically satisfies `Container` and `Iterable` without re-declaring them. Similarly, `SignedInt` implies `Integer`, which implies `Number`.

### Semantic / Marker Typespecs
A typespec with no `= ...` body defines a semantic / marker typespec representing a programmer-declared property that the compiler does not infer structurally:

```lila
typespec ThreadSafe
typespec Serializable
```

Marker typespecs are nominal: two distinct marker typespecs are never equivalent, and conformance must be declared explicitly.

### Explicit Conformance (`implements`)
Types declare conformance explicitly via `implements`:

```lila
object Array<T> implements Container<T> {
    ...
}
```

Structural similarity alone never establishes conformance to a behavioral or marker typespec. Omitting `implements` prevents a type from satisfying the corresponding generic constraint even if all methods match structurally.

### External Conformance (`extend`)
Existing types—including built-in types, `struct`s, `object`s, `newtype`s, and generic types—can gain additional typespec conformances via `extend`:

```lila
extend UInt32 implements Comparable {
    public func compare(other: Self) -> Int32 {
        if self < other { return -1 }
        if self > other { return 1 }
        return 0
    }
}

extend<T: Comparable> Box<T> implements Comparable {
    public func compare(other: Self) -> Int32 {
        return self.value.compare(other.value)
    }
}
```

- Members declared in `extend` default to `public` and cannot be `private`, `mutating`, `init`, or stored fields (`let`/`var`).
- Extension methods on `object` types do not have access to the object's `private` fields or `private` methods.
- Built-in operators on built-in types (e.g., `+` on `Int32`) cannot be redefined in `extend`.
- **Uniqueness & Conflict Rules**:
  - A type can conform to a given typespec only once (duplicate conformances—including transitive duplicates such as implementing both `Sequence` and `Container`, or `extend Int` alongside `extend Int64`—are compile-time errors).
  - Overlapping generic/conditional conformances to the same typespec on the same base type constructor (e.g., `extend<T: Integer> Box<T> implements S` together with `extend<T: Number> Box<T> implements S`) are rejected at compile time. Provably disjoint concrete specializations (e.g., `extend Box<Int32> implements S` and `extend Box<String> implements S`) are permitted.

### Sealed Types & Sealed Typespecs (`sealed`)
- **Sealed Types (`sealed object`, `sealed struct`, `sealed newtype`)**: May declare their own inline `implements` clauses, but prohibit any external `extend` declarations.
- **Sealed Typespecs (`sealed typespec`)**: Restrict which types may implement them. Use `for TypeA, TypeB` to specify an explicit allow-list of base type names (including built-in types or generic type base names):
  ```lila
  sealed typespec KernelHandle for DeviceHandle, PipeHandle = object {
      func close()
  }
  ```
  A `sealed typespec` without `for` allows no external implementations.

### Generics & Type Inference
Functions, `object`s, `struct`s, `typespec`s, and `extend` declarations can declare generic type parameters `<T, U: Constraint>`:

```lila
func calculate<T: Number>(a: T, b: T) -> T {
    return a + b
}

typespec Container<T> = object {
    func get(index: Int) -> T
}
```

- **Explicit & Inferred Type Arguments**: Type arguments can be passed explicitly (`calculate<Int32>(a, b)`, `Box<Int32>(42)`) or inferred from argument types, expected return/assignment types (`let b: Box<Int32> := Box(42)`), and constrained type parameters (`<E, C: Container<E>>`).
- **Parametric Body Checking & Monomorphization**: Generic bodies are statically checked at declaration time against their parameter constraints, and specialized at compile time into concrete monomorphized code with zero runtime overhead.

### Associated Types
Behavioral typespecs can declare associated types (`type Name` or `type Name: Constraint`) that conforming types bind via `type Name = ConcreteType`:

```lila
typespec Iterable = object {
    type Element: Number
    func first() -> Element
}

func firstDouble<C: Iterable>(c: C) -> C.Element {
    return c.first() + c.first()
}
```

### Operator Requirements
Typespecs can require unary or binary operators using `operator <op>(params) -> ReturnType`:

```lila
typespec Addable = object {
    operator +(a: Self, b: Self) -> Self
}
```

Both built-in types (via built-in operator support) and user-defined `object`s/`extend`s (via `operator` declarations) can satisfy operator requirements.

---

## 7. Comments, Whitespace & Scoping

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
- Inside parentheses `( ... )` and generic angle-bracket lists `< ... >`, newlines are ignored, allowing multi-line parameter, type-argument, and argument lists.
- The final statement before a closing `}` or at the end of a file does not require a terminator.

### Lexical Scoping
- Blocks (`{ ... }`), loops, and function/method bodies introduce a new nested scope.
- Inner scopes can **shadow** variables from outer scopes.
- Declaring two variables or parameters with the same name in the same scope raises a compile-time duplicate declaration error.
- Variables declared in inner blocks are deallocated upon block exit.

---

## 8. Complete Code Examples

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

### Example 4: Typespecs, Generics, Associated Types, Operators, and `extend`
```lila
typespec Addable = object {
    operator +(a: Self, b: Self) -> Self
}

typespec Comparable = object {
    func compare(other: Self) -> Int32
}

typespec ValueContainer = object {
    type Element: Number
    func first() -> Element
}

object Vec2 implements Addable {
    private var x: Int32
    private var y: Int32

    public func init(x: Int32, y: Int32) {
        self.x := x
        self.y := y
    }

    public func sumComponents() -> Int32 {
        return self.x + self.y
    }

    public operator +(a: Self, b: Self) -> Self {
        return Vec2(a.x + b.x, a.y + b.y)
    }
}

object Box<T: Number> implements ValueContainer {
    type Element = T
    public let val: T
    public func first() -> T { return self.val }
}

extend UInt32 implements Comparable {
    public func compare(other: Self) -> Int32 {
        if self < other { return -1 }
        if self > other { return 1 }
        return 0
    }
}

func combine<T: Addable>(a: T, b: T) -> T {
    return a + b
}

func maxVal<T: Comparable>(a: T, b: T) -> T {
    if a.compare(b) >= 0 {
        return a
    }
    return b
}

func extract<C: ValueContainer>(c: C) -> C.Element {
    return c.first()
}

func main() {
    let sumVec := combine(Vec2(1, 2), Vec2(3, 4))
    println(sumVec.sumComponents()) // Prints 10

    let bigger: UInt32 := maxVal(UInt32(10), UInt32(25))
    println(bigger) // Prints 25

    let box := Box<Int32>(val: 77)
    println(extract(box)) // Prints 77
}
```

---

## 9. What is NOT Yet Implemented

The following features remain outside the current language version:
1. **Arrays & Collections**: No list/tuple/map literals or array indexing (`arr[i]`).
2. **References & Reference Semantics**: Objects and structs currently operate with value/copy semantics.
3. **Runtime Polymorphism / Dynamic Dispatch**: Typespecs are strictly compile-time constraints; existential/interface values and virtual dispatch are not supported.
4. **Multi-File Modules & Imports**: Programs are compiled from single source units without module import declarations.
5. **Value-Constrained Newtypes**: Value range refinements (e.g., `newtype Percent = Int 0..100`) are not yet supported.

## First-Class Functions (Basic Features Step 6)

Named functions are values. A function type is written `(P1, P2) -> R` (`() -> Int`, `(Int) -> Void`); parameter names are not part of the type, and `->` is right-associative (`() -> (Int) -> Int`).

```lila
alias IntOperation = (Int, Int) -> Int

func add(a: Int, b: Int) -> Int { return a + b }
func apply(op: IntOperation, a: Int, b: Int) -> Int { return op(a, b) }
func getOperation() -> IntOperation { return add }

func main() {
    var op: IntOperation := add      // no call, no allocation
    println(op(1, 2))
    println(apply(add, 3, 4))
    println(getOperation()(5, 6))    // calling a function-valued expression
}
```

- Function values can be stored in variables, struct/object fields (`obj.callback(x)`), and generic type arguments (`Box<(Int) -> Int>`).
- Signatures must match exactly, otherwise a compile-time type error is reported.
- Calls through function values take positional arguments only (no labels).
- Not supported: anonymous functions, closures, function equality, printing function values, and generic functions as values.
