# LILA Language Reference

This document describes the syntax, type system, typespecs, generics, operators, statements, program structure, and runtime semantics implemented in the **LILA** compiler and virtual machine (`LilaVM`).

---

## 1. Program Structure & Entry Point

### Program Structure
A LILA program consists of top-level declarations:
- **Module Imports**: Standard-library import directives (`import Collections`, `import Collections.Array`).
- **Variable Declarations**: Global constants (`let`) and global variables (`var`), with optional explicit type annotations and initializer expressions.
- **Newtype Declarations**: Distinct nominal wrapper types (`newtype`) backed by existing types, with optional `implements` clauses.
- **Alias Declarations**: Compile-time type aliases (including instantiated or parameterized generic types), typespec aliases, and function aliases (`alias`).
- **Typespec Declarations**: Compile-time capability, category, and behavioral specifications (`typespec` / `sealed typespec`).
- **Struct Declarations**: Lightweight value record types (`struct`) with public fields, optional generic parameters, and optional `implements` clauses.
- **Union Declarations**: Tagged algebraic sum types (`union`) with variants, associated fields, optional generic parameters, automatic recursive indirection, and optional `implements` clauses.
- **Object Declarations**: Encapsulated value types (`object`) with visibility modifiers, fields, constructors, methods, operators, associated type bindings, optional generic parameters, and optional `implements` clauses.
- **Function Declarations**: User-defined subroutines (`fn`), including generic functions, `comptime fn` compile-time functions, and the required entry point `main()`.
- **Compile-Time Blocks**: Compile-time verification and evaluation blocks (`comptime { ... }`).

> [!IMPORTANT]
> **Top-Level Declarations vs. Executable Statements**:
> Global `let` and `var` declarations (including initializer expressions, which may call functions and reference earlier globals) and `comptime { ... }` blocks are permitted at the top level. Standalone runtime executable statements (such as `if`, `match`, `while`, `for`, `break`, `continue`, `return`, assignments, and bare expression statements such as `println(...)`) are **not permitted** at the top level of a file. All runtime executable code must reside inside functions, object methods/initializers/operators, or global variable initializers. Placing a standalone executable statement at the top level raises a compile-time error.

> [!NOTE]
> **Compile-Time Checking vs. Runtime Execution**:
> Before running a program, LILA performs compile-time type-checking, typespec verification, side-effect and purity verification, generic monomorphization, compile-time `comptime` evaluation (including read-only reflection), definite-return analysis, and lowering passes that validate types, resolve `alias` and `newtype` declarations, verify typespec conformances, generic constraints, definite-return paths, and `match` exhaustiveness/reachability, check literal ranges, and reject mixed-type arithmetic, visibility violations, effect violations, and mutability errors at compile time. Typespecs, aliases, newtypes, `comptime` blocks/functions, and unspecialized generic templates are completely erased, evaluated, or monomorphized before execution, introducing zero runtime polymorphism or dynamic dispatch. Arithmetic integer overflow, numeric conversion overflow, division by zero, and bounds checks are enforced at runtime.

### Entry Point (`fn main`) & Runtime Errors
Execution of a LILA program begins with the `main` function:
```lila
fn main() {
    println("Hello, world!")
}
```

- **Parameters & Generics**: `main` must not be generic and accepts no parameters (`fn main()`).
- **Return Type & Exit Codes**:
  - `main` may omit the return type or return `Void`: the program exits with code `0`.
  - `main` may return `Int32` or `Int` (`Int64`): the returned value becomes the process exit code (an `Int64` value outside `Int32` range produces a runtime conversion overflow error). Note that POSIX operating systems and shells observe process exit statuses modulo 256 (`0..255`).
    ```lila
    fn main() -> Int {
        println("Exiting with status 0")
        return 0
    }
    ```
- **Missing Entry Point**: If a file does not define `fn main()` (directly or via a function alias), compilation halts with a missing entry point error.
- **Forward References & Global Initialization**:
  - Type declarations (`struct`, `union`, `object`, `newtype`), `typespec`s, `alias`es, and `fn` declarations within a scope may be referenced before their textual declaration order (including from global initializers).
  - Global `let` and `var` bindings are checked and initialized in declaration order before `main()` is invoked. A global initializer may read earlier globals, but cannot reference globals declared later in the file.
  - Global bindings are accessible throughout `main()`, functions, and object methods. If a global initializer triggers a runtime error, execution halts immediately before `main()` runs.
- **Error Reporting**: Parse errors, compile-time errors, and runtime errors print a descriptive diagnostic message to `stderr` and terminate standalone program execution with exit code `1`. When source text is available, compile-time and runtime diagnostics carry a `SourceSpan` (`LilaCompileError.span` / `LilaRuntimeError.span`) pointing at the offending token/expression, and the CLI prefixes the diagnostic with `file:line:column:`. Diagnostics render canonical user-facing type spellings and never print synthetic/mangled compiler names (such as `$__iter_*`, `func#N`, `__op_*`, or `__mono` generic names).

### Interactive Mode (REPL)
In interactive REPL mode (`lila`), immediate statements and expressions can be executed directly line-by-line without defining or wrapping code in `fn main()`. Non-`Void` top-level expressions print their result automatically. Type definitions, `typespec`, `newtype`, `alias`, generic functions, and variables persist across lines in the REPL session; attempting to redeclare an already defined name in the same session raises a compile-time duplicate declaration error.

---

## 2. Types & Literals

LILA provides platform-independent fixed-width numeric types, strings, booleans, `Void`, user-defined `struct`, `union`, and `object` types, first-class function types, generic type instantiations, associated type projections, nominal `newtype`s, and compile-time `alias`es. All numeric types have fixed widths regardless of whether the host or target is 32-bit or 64-bit; there are no platform-dependent native-sized numeric types.

### Integer Types

#### Signed Integers
| Type | Width | Minimum | Maximum |
|---|---:|---:|---:|
| `Int8` | 8 bits | `-128` | `127` |
| `Int16` | 16 bits | `-32,768` | `32,767` |
| `Int32` | 32 bits | `-2,147,483,648` | `2,147,483,647` |
| `Int64` | 64 bits | `-9,223,372,036,854,775,808` | `9,223,372,036,854,775,807` |

#### Unsigned Integers
| Type | Width | Minimum | Maximum |
|---|---:|---:|---:|
| `UInt8` | 8 bits | `0` | `255` |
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
| `Void` | Unit / no return value | *Valid only as a function/method return type* |
| `Self` | Current conforming/enclosing type | *Valid inside `typespec`, `object`, `union` variant fields, and `implements`* |
| `(P1, P2) -> R` | First-class function type (right-associative) | `(Int, Int) -> Int`, `() -> (Int) -> Void` |
| `(T1, T2, ...)` | Positional tuple type (arity ≥ 2; no 0- or 1-tuples) | `(Int, String)`, `(local Slice<Int>, local Slice<Int>)` |
| `<Identifier>` | User-defined `struct`, `union`, `object`, `newtype`, `alias`, or type parameter | `Point(x: 10, y: 20)`, `CustomerID(42)` |
| `Name<T1, T2>` | Instantiated generic `object`, `struct`, `union`, or parameterized `alias` | `Box<Int32>`, `Optional<Int>`, `Result<Int, String>` |
| `T.Assoc` | Associated type projection | `C.Element`, `Self.Element` |

> [!NOTE]
> **Tuples**:
> - Tuples are fixed-arity, positional, anonymous product types with arity ≥ 2. `()` and `(T,)` / `(e,)` are rejected with dedicated parse errors; `(T)` and `(e)` remain grouping.
> - Literals evaluate strictly left-to-right and support trailing commas for arity ≥ 2 (`(1, "hi",)`). Expected tuple types propagate element-by-element for numeric literal sizing, unqualified union variants, `take` freezing/conversions, and fresh-literal `sync mut ptr` → `sync const ptr` downgrade; unannotated `(1, 2.5)` defaults to `(Int, Float)` and `(None, None)` is a type-inference error.
> - Elements are accessed positionally with compile-time integer indices: `pair.0`, `pair.1`. Chained indexing such as `nested.0.1` parses as sequential tuple accesses when the token after `.` is a plain non-negative base-10 integer/float split; dynamic indices (`pair.i`), exponents, and hex floats are rejected.
> - `(P) -> R` remains a function type; `((T1, T2)) -> R` is a one-parameter function taking a tuple; `view (T1, T2)` is a read-only borrow of a tuple while `view (P) -> R` is a local closure type (disambiguated by `->` lookahead).
> - `local (T1, T2)` is rejected: tuple locality is inferred structurally from its elements. A tuple satisfies `Escapable`, `Copyable`, `NoDeinit`, or `Frozen` iff every element does, and never implicitly conforms to behavioral typespecs (such as `Equatable` or `Comparable`).
> - Tuples are supported inside `newtype`, `struct`, `object`, `union`, `Array`, `FixedArray`, `Optional`, `Result`, and `<local? T>`, subject to the same locality/`Frozen`/`NoDeinit`/`sync`/`link` rules as composites. Tuples containing any `sync (const | mut) ptr` reject built-in equality, printing, borrowing, user-composite storage, and `single const ptr`/`multiple const ptr`/`link T` wrappers; existing named sync-bearing tuples do not implicitly covary to `sync const ptr` element types.

> [!NOTE]
> **`Void` Restrictions**:
> `Void` is valid only as a function or method return type (including in function types such as `(Int) -> Void`). It cannot be used as the type of a variable, parameter, `struct`/`object`/`union` field, `newtype` underlying type, associated type binding, or generic type argument.

> [!NOTE]
> **Typespecs Are Constraints, Not Value Types**:
> Typespec names (such as `Number` or `Container`) cannot be used as concrete types for variables, fields, parameters, or return values (e.g., `let x: Number := 1` is a compile-time error). Use generic type parameters constrained by a typespec instead: `fn f<T: Number>(x: T)`.

### Literals
- **Integer Literals**:
  - Supported bases: decimal (`42`), binary (`0b1100`, `0B1100`), octal (`0o77`, `0O77`), and hexadecimal (`0xFF`, `0XFF`), with optional interior underscore digit separators (`1_000_000`, `0b1100_1010`, `0xFF_00`).
  - Default to `Int` (`Int64`) when no integer type context is provided (`let a := 100` has type `Int64`).
  - Adopt the declared integer type directly when assigned to a binding, parameter, field, or operand with an explicit integer type (`let b: Int8 := -128`, `let c: UInt16 := 500`), or when used in a generic context constrained by an integer typespec (`T: Integer`, `T: SignedInt`, `T: UnsignedInt`).
  - Integer literals do **not** implicitly convert to floating-point types (`let f: Float := 1` is a compile-time error; write `1.0` or `Float(1)`).
  - The compiler verifies at compile time that the literal fits within the destination integer type's range (e.g., `let v: UInt8 := 256` or `let u: UInt16 := -1` fails to compile).
  - Minimum signed integer literals (`-128` for `Int8`, `-32768` for `Int16`, `-2147483648` for `Int32`, `-9223372036854775808` for `Int64`) are valid directly as literals (including in non-decimal bases such as `-0x80`).
  - Type suffixes such as `100u32` or `100u64` are not supported and produce a parse error.
- **Floating-Point Literals**:
  - Written with a decimal point and fractional digits (with optional scientific exponent `[eE][+-]?[0-9]+`, e.g., `3.14`, `-0.5`, `1.0e20`).
  - Default to `Float` (`Float64`) when no `Float32` context is provided (`let pi := 3.141592653589793` has type `Float64`).
  - Adopt `Float32` when assigned in a `Float32` context (`let smallPi: Float32 := 3.14159`) or constructed explicitly with `Float32(3.14159)`, and adopt a generic type parameter constrained by `FloatingPoint`.
- **Generic Literal & Negation Note**:
  - Inside a generic body constrained only by `T: Number`, integer and float literals default to concrete `Int64` and `Float64` (because `Number` includes both integer and floating-point types), and unary `-` on a value of type `T: Number` is rejected because `Number` includes unsigned integer types. Constrain by `SignedInt` or `FloatingPoint` when generic negation is required.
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

- **Conversion Overflow**:
  - Integer-to-integer and float-to-integer conversions produce a runtime conversion overflow error if the value lies outside the destination type's representable range.
  - Float-to-integer conversions truncate toward zero before range checking, except that negative floating-point values (`< 0.0`, such as `-0.5`) produce a runtime conversion overflow error when converting to unsigned integer types; converting `NaN` or infinity (`+inf`, `-inf`) to any integer type also produces a runtime conversion overflow error.
  - Converting a finite `Float64` outside `Float32`'s finite range produces a runtime conversion overflow error; non-finite `Float64` values (`NaN`, `+inf`, `-inf`) convert to the corresponding non-finite `Float32` values.
- **Floating-Point Precision**: Converting `Float64` to `Float32` uses IEEE 754 binary32 round-to-nearest, ties-to-even rounding when the value is within `Float32` finite range.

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

### Checked Integer Arithmetic, Bitwise Operations, IEEE 754 Floats & Division
- **Checked Integer Overflow**: All integer arithmetic (`+`, `-`, `*`, `div`, `mod`, and unary `-` on signed integers) is always checked in every build configuration. Overflow or unsigned underflow produces a runtime integer overflow error; silent wrapping is not permitted.
- **Floating-Point vs. Integer Division (`/` vs. `div` and `mod`)**:
  - `/` is exclusively for floating-point division (`Float32` and `Float64`); using `/` with integer operands produces a compile-time diagnostic directing to `div` and `mod`.
  - `div` is exclusively for integer division and truncates toward zero (e.g., `7 div 2 == 3`, `-7 div 3 == -2`).
  - `mod` is exclusively for integer remainder following truncating division (e.g., `-7 mod 3 == -1`, `7 mod -3 == 1`).
- **Bitwise Operations (`bitAnd`, `bitOr`, `bitXor`, `bitNot`, `shl`, `shr`)**:
  - Available for integer types only (`Int8`–`Int64`, `UInt8`–`UInt64`).
  - Operate on the fixed-width two's complement (signed) or unsigned bit representation of the integer type without arithmetic overflow.
  - `shl` (left shift) and `shr` (logical right shift) both fill vacated bits with zero (`0`), including for negative signed integers (`Int8(-1) shr 1 == 127`).
  - The shift amount must have the same integer type as the left operand and must lie in `0..<bitWidth`; negative shift amounts or shift amounts `>= bitWidth` produce a runtime error (or compile-time error in `comptime`).
- **Floating-Point Arithmetic (IEEE 754)**: Floating-point `+`, `-`, `*`, and unary `-` on `Float32` and `Float64` are not overflow-checked and follow IEEE 754 semantics: overflow produces positive or negative infinity (`inf` / `-inf`), and invalid operations such as subtracting infinities produce `nan`.
- **Division by Zero (Intentional Language Rule)**: Unlike standard IEEE 754 floating-point division, dividing by zero (`0`, `0.0`, or `-0.0`) produces a runtime division-by-zero error for **both** integer operations (`div`, `mod`) and floating-point division (`/` on `Float32` and `Float64`).

---

## 4. Operators & Precedence

Operators are evaluated according to the following precedence levels (highest to lowest):

| Level | Operators | Associativity | Description | Type Rules |
|---|---|---|---|---|
| **1. Primary & Postfix** | `(expr)`, literals, `[e1, e2]`, variables, `self`, `f(...)`, `f<T>(...)`, `T(...)`, `p.x`, `p.m(...)`, `a[i]`, `expr(...)` | **Left** (postfix chaining) | Grouping, atomic values, array literals, calls, generic calls, conversions, member access, method calls, subscripting | - |
| **2. Unary** | `-`, `not`, `bitNot` | **Right** | Arithmetic negation, Boolean NOT, and bitwise NOT | `-SignedInt -> SignedInt`<br>`-Float -> Float`<br>`not Bool -> Bool`<br>`bitNot Integer -> Integer`<br>Or custom `operator -(v: Self)` / `operator not(v: Self)` / `operator bitNot(v: Self)` |
| **3. Multiplicative** | `*`, `/`, `div`, `mod` | **Left** | Multiplication, floating-point division, integer division, and integer remainder | `N * N -> N` (same numeric type `N`)<br>`F / F -> F` (same `FloatingPoint` type `F`)<br>`I div I -> I`, `I mod I -> I` (same `Integer` type `I`)<br>Or custom `operator *` / `/` / `div` / `mod` |
| **4. Additive & Concat** | `+`, `-`, `++` | **Left** | Arithmetic add/subtract and string concatenation | `N + N -> N`, `N - N -> N`<br>`String ++ String -> String`<br>Or custom `operator +` / `-` / `++` |
| **5. Shift** | `shl`, `shr` | **Left** | Logical bit shift left and right (zero-fill) | `I shl I -> I`, `I shr I -> I` (same `Integer` type `I`)<br>Or custom `operator shl` / `shr` |
| **6. Bitwise AND** | `bitAnd` | **Left** | Fixed-width bitwise AND | `I bitAnd I -> I` (same `Integer` type `I`)<br>Or custom `operator bitAnd` |
| **7. Bitwise XOR** | `bitXor` | **Left** | Fixed-width bitwise XOR | `I bitXor I -> I` (same `Integer` type `I`)<br>Or custom `operator bitXor` |
| **8. Bitwise OR** | `bitOr` | **Left** | Fixed-width bitwise OR | `I bitOr I -> I` (same `Integer` type `I`)<br>Or custom `operator bitOr` |
| **9. Range** | `..`, `..<` | **Non-associative** | Closed (`[start, end]`) and half-open (`[start, end)`) integer ranges | `I .. I -> ClosedRange<I>`, `I ..< I -> Range<I>` (same `Integer` type `I`) |
| **10. Comparison** | `==`, `!=`, `<`, `<=`, `>`, `>=` | **Non-associative** | Equality and relative ordering | `T == T -> Bool`, `T != T -> Bool` (supported non-`Void` types; excludes function types and un-overridden composites containing function types)<br>`N [<, <=, >, >=] N -> Bool` (same numeric type `N`)<br>Or custom `operator ==` / `!=` / `<` / `<=` / `>` / `>=` (any non-`Void` return type) |
| **11. Boolean AND** | `and` | **Left** | Short-circuiting Boolean conjunction | `Bool and Bool -> Bool` |
| **12. Boolean XOR** | `xor` | **Left** | Boolean exclusive OR | `Bool xor Bool -> Bool` |
| **13. Boolean OR** | `or` | **Left** | Short-circuiting Boolean disjunction | `Bool or Bool -> Bool` |

### Built-In Equality Summary
| Type | Built-In `==` / `!=` Behavior |
|---|---|
| Numeric types (`Int*`, `UInt*`, `Float*`) | Value equality (standard IEEE 754 comparisons for floats) |
| `Bool` | Value equality |
| `String` | UTF-8 content equality |
| `struct` | Structural field-by-field equality (compile error if any field contains a function type) |
| `object` | Structural field-by-field equality (unless overridden via `operator ==`/`!=`; compile error if any field contains a function type without custom override) |
| `union` | Structural equality by variant and field values (compile error if any variant field contains a function type) |
| Tuple `(T1, T2, ...)` | Structural element-by-element equality on copyable tuples (including copyable read-only local tuples such as `(view Int, String)`, comparing `view T` by pointed-to value) iff every element supports built-in equality; rejected on non-copyable tuples such as `(mut Int, Int)` or `(single mut ptr A, Int)`, on tuples containing `sync (const \| mut) ptr`, and on `link T`-bearing tuples |
| `newtype` | Equality of underlying value (compile error if underlying type contains a function type) |
| Function types (`(P) -> R`) | Not supported (compile-time error) |
| `link T` / `Optional<link T>` / `view (link T)` | $O(1)$ slot-identity equality inside `isolated object` (`link`-bearing `struct`s/`union`s reject built-in `==` / `!=`) |

> [!NOTE]
> **Short-Circuit Evaluation & Pure-Read Short-Circuit RHS**:
> - `and` evaluates its left operand first; if `false`, the right operand is not evaluated.
> - `or` evaluates its left operand first; if `true`, the right operand is not evaluated.
> - **Pure-read short-circuit RHS**: In any expression position (`let`, `var`, assignment, `return`, `while`, function call, etc.), the right-hand operand of `and` and `or` is a restricted pure-read condition context enforcing Snapshot-First for synchronized handles: `take`, `mut` arguments, `mutating fn` calls, `@sideEffects(Globals.Write)` / `@sideEffects(Globals)` calls, all monitor-locking calls on external `sync (const | mut) ptr T` (both mutating and non-mutating `fn` calls), passing `sync (const | mut) ptr T` (or built-in containers holding it) as an argument or closure capture initializer, and higher-order callback methods on built-in containers holding `sync (const | mut) ptr T` are forbidden on the RHS. Reads, `view` borrows, lock-free `public let` (`Frozen`) field reads on `sync (const | mut) ptr T`, non-callback container metadata reads (`count()`, `isEmpty()`, `isSome()`, `isNone()`, `isOk()`, `isErr()`), non-mutating `self.<method>()` calls inside a `synchronized object`'s own method, `@sideEffects(Globals.Read)` helpers, and `Outside` external effects (`IO`, `Environment`, `Time`, `Random`) remain permitted. Outside `if` / `else if` / `match` guards, the leftmost LHS of `and` / `or` evaluates unconditionally and is unrestricted.
> - `xor` evaluates both operands unconditionally and does not restrict either operand outside `if` / `else if` / `match` guards.
>
> **Unary Minus & Negative Literals**:
> - In prefix / expression-start position (such as `-42`, `-0x80`, `f(-5)`, or `1 + -2`), `-` immediately followed by digits parses as a negative literal (allowing minimum signed literals like `-128`, `-32768`, `-2147483648`, and `-9223372036854775808`).
> - Because `-` immediately followed by digits parses as a negative literal primary, postfix operators bind directly to it (`-5.abs()` parses as `(-5).abs()`), whereas unary `-` on non-literal expressions has lower precedence than postfix operators (`-x.abs()` parses as `-(x.abs())`).
> - After an expression (such as `x-1` or `5-3`), `-` always parses as binary subtraction.
> - Unary `-` applied to signed integer variables or subexpressions checks for overflow at runtime (e.g., negating `-9223372036854775808` throws a runtime integer overflow error). Unary `-` on unsigned integer types is a compile-time error.
>
> **Non-associative & Custom Comparisons**:
> - Chaining comparisons such as `a < b < c` is rejected at parse time. Use Boolean operators instead: `(a < b) and (b < c)`.
> - Custom comparison operators may return any non-`Void` type (not strictly `Bool`). Overriding `operator ==` does not automatically generate `operator !=`; define both if both are needed.
>
> **Disambiguating `<` vs. Generic Arguments**:
> - After an identifier in expression position, `<...>` parses as a generic argument list when followed by `(...)` (e.g., `f<Int32>(x)`) or `.Variant` (e.g., `Result<Int, String>.Ok(1)`) and the bracketed tokens form valid type or compile-time arguments; otherwise `<` parses as the less-than operator (`a < b`).
>
> **Range Operators (`..` and `..<`)**:
> - `start..end` produces a closed (inclusive) `ClosedRange<T>` value `[start, end]`, and `start..<end` produces a half-open (exclusive end) `Range<T>` value `[start, end)`, where both bounds share an `Integer` type `T` (defaulting untyped integer literals to `Int` / `Int64`). Both are non-associative (`a..b..c` is a syntax error) and sit below bitwise OR (`0..n - 1` parses as `0..(n - 1)`) and above comparisons (`r == 0..<5`).
> - Open-ended forms (`start..`, `..<end`, `..end`, `..`) are valid strictly inside bracket slicing expressions (`c[start..]`, `c[..<end]`, `c[..end]`, `c[..]`).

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
- **Built-in Names**: Variable names cannot shadow built-in type or typespec names (such as `Int`, `String`, or `Number`).

### Tuple Types, Literals & Destructuring Bindings
Tuples are native positional product values (see the Tuple note in Section 2). They can be bound as a whole (`let pair := (1, "hi")`; `var` allows reassigning `pair` or individual elements `pair.0 := ...`) or destructured directly with `let`:

```lila
let pair := (1, "hi")
println(pair.0)                              // 1
let (a, b) := pair                           // copies copyable elements
let (var left, var right) := arr.splitAtMut(mid) // per-element var
let (first, _) := makePair()                 // wildcard discard
let ((x, y), z) := nestedPair                // nested tuple patterns
let (intVal, floatVal): (Int32, Float32) := (1, 2.5)
```

- **Destructuring `let`**: Supported in function, method, and block bodies and at file scope for non-local tuples. The optional whole-pattern annotation must be a tuple type of matching arity. Per-element `var` is written inside the pattern (`let (var a, var b) := ...`); it is rejected on bare borrow elements (`view T` / `mut T`). Duplicate binding names and refutable patterns are compile-time errors. `let (a, b) := try openPair()` consumes the fresh rvalue tuple unwrapped by `try` on `Result<(A, B), E>`.
- **Moves & immediate cleanup**: Fresh rvalue destructuring (`let (a, b) := ...`) is permitted for any tuple including non-copyable tuples holding `single (const | mut) ptr` or `deinit` types; elements move directly into the bindings with zero copies. Discarding a non-copyable/`deinit` element with `_` runs its cleanup immediately at the end of the `let` statement (multiple discarded elements run in deterministic reverse positional order), enforcing the enclosing function's effect bounds. Named non-copyable tuple variables stay pinned to their declaring scope; `let (a, b) := pair` and `take pair` are rejected, while copyable named tuples can be destructured/copied and `pair.0` reads normally.
- **File-scope visibility**: `public` and `fileprivate` apply to every binding in a file-scope destructuring pattern. `public` rejects any `var` element and requires every bound element type to satisfy `Frozen`; `var` elements become mutable globals subject to `@sideEffects(Globals)`.
- **Tuple `for` loops**: `for (a, b) in expr`, `for (var a, b) in expr`, `for (k, _) in entries`, and nested `for ((a, b), c) in expr` desugar over the existing loop lowering and destructure each yielded tuple. `for view (a, b) in c` and `for mut (a, b) in c` iterate `Contiguous<(A, B)>` / `MutContiguous<(A, B)>` and bind elements as read-only borrows/values or a disjoint sibling `mut` lock group over the current element while keeping the container locked; nested `for mut ((a, b), c)` recursively splits sibling locks. Per-element `var` is rejected inside `for view` / `for mut`; tuple destructuring over scalar ranges (`for (a, b) in 1..5`) and `for var (a, b)` / `var (a, b) := ...` are rejected (use per-element `var`).
- **Explicit exclusions**: No destructuring reassignment (`(a, b) := (b, a)`), no parameter-list destructuring, and no implicit tuple splatting/auto-tupling (`f(pair)` into a two-parameter function is rejected; `g((1, "hi"))` is required for a single tuple parameter).

### Variable Reassignment
Mutable variables declared with `var` can be reassigned with `:=`:

```lila
var count: Int32 := 0
count := count + 1
```

Reassigning to a `let` binding or assigning a value of mismatched type produces a compile-time error.

### Newtype Declarations (`newtype`)
A `newtype` introduces a distinct nominal type backed by an existing concrete/instantiated type (primitive, `struct`, `union`, `object`, generic instantiation, or another `newtype`), optionally declaring typespec conformance (`implements`):

```lila
typespec TemperatureUnit

newtype CustomerID = Int
newtype OrderID = Int
newtype SpecialCustomerID = CustomerID
newtype Celsius = Float implements TemperatureUnit
```

- **Nominal Identity**: `CustomerID`, `OrderID`, and `Int` are three distinct, incompatible types at compile time. Unrelated newtypes (`CustomerID` vs `OrderID`) are never implicitly interchangeable at any strictness level.
- **Strictness-Controlled Immediate Conversions**:
  - Implicit conversions between a `newtype` and its **immediate** underlying type (in either direction: underlying → newtype or newtype → underlying) depend on the active `@strictness(...)` level:
    - **`easy`** *(default)*: Implicit conversion permitted with no warning.
    - **`moderate`**: Implicit conversion permitted with a compiler warning (`[implicitNewtypeConversion]`).
    - **`laborious`**: Compilation error; explicit conversion required.
  - Multi-step nested chains (e.g., `Int` ↔ `SpecialCustomerID` when `SpecialCustomerID = CustomerID`) are **not** implicitly convertible at any level; only a single step with the immediate underlying type is covered.
- **Explicit Bidirectional Conversions**:
  - Supported at all three strictness levels (and removes the warning under `moderate`):
  - Wrap an underlying value: `let id: CustomerID := CustomerID(42)`
  - Unwrap to the underlying type: `let raw: Int := Int(id)`
  - Unwrapping and converting to a *different* numeric type are separate steps (`Int32(Int(id))`, not `Int32(id)`).
  - Unwrapping and rewrapping between unrelated newtypes requires explicit steps (`OrderID(Int(customer))`).
  - Nested newtypes convert explicitly in both directions with intermediate or original underlying types:
    ```lila
    let special := SpecialCustomerID(42)
    let baseId := CustomerID(special)
    let rawInt := Int(special)
    ```
- **No Automatic Forwarding**: Newtypes do not inherit operators (`+`, `-`, `<`), struct fields, object methods, or typespec conformances from their underlying type; unwrap explicitly or declare `implements` directly on the newtype (`==` and `!=` remain available between two values of the same newtype unless its underlying type contains a function type).
- **Conformance on `newtype`**: Because a `newtype` declaration has no body, a `newtype` can only conform to marker typespecs or behavioral typespecs whose requirements are satisfied solely by built-in `==`/`!=` (such as `Equatable`).
- **Restricted Underlying Types**: A `newtype` cannot wrap `!Escapable` (`local` / `view` / `mut`) types or `link`-bearing types (`link U` or composites containing `link U`), ensuring `newtype` never strips locality or isolation provenance.
- **Cycle Detection**: Circular or recursive newtype definitions (such as `newtype A = B; newtype B = A`) fail at compile time.
- **Representation**: Newtypes are resolved and erased during type checking, adding no runtime wrappers or overhead.

### Alias Declarations (`alias`)
The `alias` keyword introduces a compile-time alternative name for an existing type (including instantiated or parameterized generic types and function types), typespec, or function:

```lila
alias CustomerID = Int
alias Text = String
alias IntBox = Box<Int>
alias PairOf<T> = Pair<T, T>

fn calculateSomething(value: Int) -> Int {
    return value * 2
}

alias calculate = calculateSomething
```

- **Type Aliases**: Completely interchangeable with the aliased type (no new identity, no conversion required). Multiple aliases may refer to the same underlying type, including built-ins, `struct`s, `union`s, `object`s, instantiated generics, function types, `newtype`s, and other type aliases.
- **Parameterized Type Aliases**: `alias Name<T, ...> = TargetType` defines a compile-time parameterized alias supporting type parameters and compile-time parameters (alias type parameters cannot carry typespec constraints; constrain the aliased target type instead).
- **Typespec Aliases**: Refer to an existing typespec and may be used in constraints and `implements` clauses.
- **Function Aliases & Generic Function Aliases**: Refer directly to the target function (or another function alias) without introducing wrapper calls. Both bare (`alias calc = calculateSomething`), fully specialized (`alias intId = id<Int>`), partially specialized (`alias mapToStr<T> = std.collections.map<T, String>`), and reordered/chained (`alias flip<B, A> = pair<A, B>`) generic function aliases are supported, including as first-class function values when the target type arguments are known or inferable from context.
- **Scope & Validation**: Aliases may appear at top level, in `where` clauses, or inside block scopes and follow lexical scoping rules. Unresolved targets, circular alias definitions, arity mismatches, invalid constraint specializations, built-in type/typespec redefinitions, and attempts to alias variables or constants are rejected at compile time.

| Feature | `alias` | `newtype` |
|---|---|---|
| Introduces a new type identity | No | Yes |
| Compatible with underlying type | Yes | Controlled by `@strictness` (`easy`: silent, `moderate`: warning, `laborious`: error; immediate underlying type only) |
| Requires explicit conversions | No | Required in `laborious` (recommended in `moderate`; always required across unrelated newtypes) |
| Runtime overhead | None | None (erased at compile time) |
| Supported targets | Types, parameterized types, typespecs, functions, and parameterized/specialized generic functions | Concrete / instantiated types |

### Struct Declarations & Instantiation
Structs define lightweight composite value types with always-public mutable fields and no methods. Structs may optionally declare generic parameters and `implements` conformances:

```lila
// Field declarations can be newline-separated or comma-separated
struct Point {
    x: Int32
    y: Int32
}

struct Pair<A, B> {
    first: A
    second: B
}
```

- **Instantiation**:
  Constructed using the struct name as a constructor call, with either **all-labeled** arguments (in any order) or **all-positional** arguments (matching field declaration order); mixing labeled and positional arguments is an error:
  ```lila
  let p1: Point := Point(x: 10, y: 20)
  let p2 := Point(10, 20)
  let pair := Pair<Int32, String>(1, "one")
  let inferredPair := Pair(1, "one")
  ```
- **Member Access, Mutability & Equality**:
  - Access fields via dot syntax (`p1.x`).
  - Structs follow value semantics: a `let` binding makes the entire struct and all of its fields immutable (`let p := Point(10, 20); p.x := 30` is a compile-time error). Individual fields can only be mutated on a `var` binding (`var p := Point(10, 20); p.x := 30`).
  - Structs support built-in structural equality (`==`, `!=`) unless any field contains a function type.
  - Directly or mutually recursive structs (without an intervening `union` or function type introducing indirection) are rejected at compile time.

### Objects, Isolated Objects, Methods, Associated Types & Operators (`object`, `isolated object`)
Objects define encapsulated value types with explicit visibility, `let`/`var` fields, optional default field initializers, an optional `fn init`, an optional `deinit`, methods, optional associated type bindings (`type Assoc = Type`), and optional custom operators (`operator <op>(...) -> Ret`), plus optional generic parameters and `implements` conformances:

```lila
object Person {
    private var age: Int32 := 0
    public let name: String

    fn init(name: String, age: Int32) {
        self.name := name
        self.age := age
    }

    public fn getAge() -> Int32 {
        return self.age
    }

    public mutating fn setAge(age: Int32) {
        self.age := age
    }
}
```

- **Visibility (`isolated` / `private` / `public`) Across Object Kinds**:
  - `isolated`, `private`, and `public` are mutually exclusive visibility modifiers.
  - **`object` / `local object`**:
    - Fields default to **`isolated`** when visibility is omitted (`isolated`, `private`, and `public` are all permitted).
    - Methods and `operator` declarations default to **`private`** when visibility is omitted; methods may be marked `isolated`, `private`, or `public`, while `operator`s may be `private` or `public` (not `isolated`).
    - `fn init` defaults to **`public`** when visibility is omitted (and cannot be marked `isolated`).
  - **`isolated object` & `synchronized object`** (symmetric visibility):
    - **`private` is forbidden** on both fields and methods (and on `fn init` and `operator`s).
    - Omitted visibility defaults to **`isolated`** on both fields and methods (`fn init` defaults to **`public`** and is `public`-only).
    - `public` fields are restricted to **`public let`** whose type `T` satisfies **`T: Frozen`** (verified statically at declaration time, or via a `T: Frozen` generic constraint on generic declarations); `public var` is a compile-time error. Because `let` prevents reassignment after `fn init` and `Frozen` guarantees transitive deep immutability, `public let` fields are deeply immutable (readable on `other` inside methods, through `single const ptr`, and lock-free on `synchronized object`s).
    - On `isolated object`, custom `operator` declarations must be **`public`** (`operator` cannot be `isolated` or `private`). On `synchronized object`, custom `operator` declarations are disallowed.
  - `private` is type-level: an `object` or `local object`'s methods, `init`, and `operator` bodies may access `private` fields and methods on `self` and on other instances of the same object type, while external code and other object types cannot.
  - `isolated` is **per-instance**: an `isolated` field or `isolated` method (`[isolated] [mutating] fn ...`) can only be accessed or called when the immediate syntactic target is the literal `self` inside a method, `init`, or `deinit` of that object (never on another instance `other.helper()`, a local variable, or a chained path `self.child.helper()`). Calling `self.isolatedHelper(...)` inside `fn init` requires all fields to be definitely initialized first. An `isolated` method cannot satisfy a `typespec` requirement (all `implements` requirements must be `public`), and on `object`, `local object`, and `isolated object` may return `@lifetime(self)` / `@lifetime(mut self)` / `@lifetime(copy ...)` borrows (including borrows of `where`-declared types).
- **Whole-Object `isolated object` Rules**:
  - **Non-copyable by default**: Every `isolated object` is non-copyable by default (even if its declared fields are otherwise copyable). A local `isolated object` stays pinned to its declaring scope (accessible via `view` / `mut` borrows); to transfer ownership across functions, return a value, store in a field, or send across `std.threads`, allocate it as `single (const | mut) ptr` and move it with `take`.
  - **Shared per-instance isolation domain**: All `isolated` fields of an `isolated object` instance share one isolation domain. Because `other` can only be accessed through `public` methods and deeply immutable `public let` (`T: Frozen`) fields, internal mutable state can never cross between two instances.
  - **Operators & Printing**: Built-in structural `==` / `!=` and direct `print` / `println` are rejected on `isolated object`s (define custom `public operator ==` or expose read methods instead).
  - **No `comptime`**: `isolated object`s cannot be constructed or have methods invoked during `comptime` evaluation.
- **Fields (`let` / `var`)**:
  - Must specify `let` or `var` and an explicit type annotation, with an optional default initializer (`:= expr`). Default field initializers cannot reference `self` or other fields of the object.
  - Directly or mutually recursive objects (without an intervening `union` or function type introducing indirection) are rejected at compile time.
- **Constructors (`fn init` vs. Automatic Constructor)**:
  - An object may declare at most one explicit initializer (`[public | private] fn init(...) { ... }`), which cannot be marked `mutating` and cannot specify a `-> ReturnType`.
  - Default field initializers are evaluated before the `init` body. Inside `init`, the compiler enforces **compile-time definite initialization** across all control-flow paths: an individual field `self.f` cannot be read or borrowed until definitely initialized, a `let` field (including one with a default initializer) can be assigned at most once along any path, `self` as a whole cannot be used or used to call `self.method(...)` until every field is definitely initialized (`self.init(...)` is not supported), and every field must be initialized before `init` returns.
  - When no explicit `fn init` is declared, an automatic `public` constructor is generated. It evaluates default field initializers first and accepts **either** all-labeled arguments (in any order, overriding defaults) **or** all-positional arguments (in field declaration order, with trailing defaulted fields optional); mixing labeled and positional arguments is an error. For `single (const | mut) ptr` fields, the automatic constructor requires a fresh allocation or `take <place>`; for non-copyable composite fields, it requires a fresh rvalue expression, because a non-copyable value cannot be copied from an existing variable. Note that the auto-generated constructor exposes all declared fields, including `isolated` and `private` fields; declare an explicit `fn init` when internal fields should not be caller-supplied.
- **Deinitializers (`deinit { ... }`)**:
  - An object (or `struct`) may declare at most one `deinit { ... }` block (no parameters, no `-> ReturnType`, no `mutating`, no visibility modifier; objects may annotate `@sideEffects(...)` within the object's effect bound; `deinit` cannot be marked `@sideEffects(Pure)`).
  - Inside `init` and `deinit`, `self` has temporary local mutable access (`self` cannot escape via return, storage, or capture).
  - Types declaring `deinit` are non-copyable (and do not satisfy `NoDeinit`), cannot be owned by `multiple const ptr` (shared ownership would make the time of destruction unpredictable), and clean up by running `deinit` first followed by fields in reverse declaration order. To transfer ownership of a `deinit` type across functions, slots, or threads, heap-allocate it as `single (const | mut) ptr T` and move the pointer with `take`.
- **`self` & Methods**:
  - All member methods inside `object` require `fn`.
  - Inside methods, `init`, and `deinit`, fields and sibling methods must always be accessed explicitly via `self.field` and `self.method(...)`.
- **Associated Type Bindings (`type AssocName = Type`)**:
  - Supply concrete or parameterized types for typespecs requiring associated types (e.g., `type Element = T`). Inside the object's signatures, `Element` or `Self.Element` resolves to the bound type.
- **Custom Operators (`[public | private] operator <op>(...) -> Ret`)**:
  - Overloadable binary operators: `+`, `-`, `*`, `/`, `div`, `mod`, `++`, `shl`, `shr`, `bitAnd`, `bitXor`, `bitOr`, `==`, `!=`, `<`, `<=`, `>`, `>=` (require 2 parameters, at least one of type `Self`, non-`Void` return type).
  - Overloadable unary operators: `-`, `not`, `bitNot` (require 1 parameter of type `Self`, non-`Void` return type).
  - Operators cannot be marked `mutating` or `isolated`, and `self` is not used directly inside operator bodies; access parameters explicitly instead (e.g., `a.x + b.x`). Because `isolated` fields are per-instance (`self` only), operator bodies cannot access `isolated` fields directly on their parameters (access them through methods or declare the field `private`), and invoking a custom operator on a non-copyable operand is rejected (the operand would have to be copied into the operator).
- **Mutating Methods & Value Semantics**:
  - Objects use **value semantics**: assignment and parameter passing copy the value (unless non-copyable, e.g. containing a `single (const | mut) ptr` or a `deinit` struct/object), and `==` / `!=` compare structurally (unless overridden by a custom `operator ==` / `!=`, or if a field contains a function type or `sync (const | mut) ptr` without custom equality).
  - Declaring `let p: Person := ...` makes a value binding deeply immutable: neither `p.publicVar := ...` nor calling a `mutating fn` on `p` is allowed. Only direct `let p: single mut ptr Person` and `let s: sync mut ptr MySync` bindings permit mutation through the heap handle.
  - Methods that modify `self` fields or call `self.mutatingMethod()` must be marked with `mutating fn`. Calling a `mutating fn` on an immutable binding or temporary value (e.g. `Person("A", 1).setAge(2)`) fails at compile time (except mutating calls on `sync mut ptr T` rvalues, which refer to a live shared monitor; `sync const ptr T` rejects all mutating calls).

#### Object Isolation (`isolated` fields)

`isolated` establishes a per-instance exclusive-ownership boundary around an object's internal data, enforced statically with zero runtime overhead:

- **Allowed Types**: Everything reachable from an `isolated` field must be exclusively owned, internally region-confined (`link T` inside `isolated object` only), or deeply immutable (`Frozen`). `sync (const | mut) ptr` anywhere reachable inside an `isolated` field's type (or behind `link T`) is a compile-time error across `object`, `local object`, and `isolated object`. `multiple mut ptr` (`link T`) is rejected on non-isolated `object` / `local object` / `synchronized object` declarations and permitted strictly within `isolated object` boundaries (and any `isolated object` field mentioning `link T` must declare an explicit `fn init`). Deeply immutable `multiple const ptr T` (requiring `T: Frozen`) is permitted in `isolated` fields across `object`, `local object`, `isolated object`, and `synchronized object`, and carries no isolation provenance.
- **Acquisition**: Pointer-bearing data enters an `isolated` field only by constructing a fresh value locally (including from a call returning freshly owned data) or receiving ownership via `take`.
- **Pointer-Free / Copyable Values**: Values of pointer-free types (primitives, stateless function references, and composites built solely from pointer-free types) never carry isolation provenance and may be copied and returned freely.
- **Scoped Use & Non-Escape Whitelist**: Isolated pointer-bearing access may only be used in place along paths rooted at `self.<isolatedField>`, passed to `view` / `mut` borrow parameters, bound to a local `let alias: view T := self.<isolatedField>`, inspected in-place by a read-only borrow `match` arm, passed to built-in `print`/`println`, or borrowed in-place by `for..in` / `for view` / `for mut` (enforcing exclusivity). It cannot be returned, stored in globals or any field (even on `self`), written through a pointer dereference, captured by a nested `fn`, or stripped via `newtype` wrapping/unwrapping, composite construction, or custom `operator`s. When a field is declared as `isolated var slot: Optional<single (const | mut) ptr T>`, ownership of its pointer **can** be moved out via destructive `take self.slot`, leaving `None` behind (`self.slot := None`).
- **Transitive Path Isolation**: Any member access `e.f` rooted at an `isolated` field remains isolated regardless of `f`'s declared visibility, and `self` inside a method is treated as a local receiver (mutating method calls also enforce exclusivity between the receiver and the arguments: an argument rooted at `self` may not overlap the data the method modifies).
- **Non-Copyable Buffers & `deinit`**: `__Buffer<T>` (and thus `Array<T>` / `FixedArray<T, N>`) is non-copyable when `T` is non-copyable, by-value element extraction (`__bufGet` / `get` / `a[i]` / `for..in`) is rejected for non-copyable `T`, and `struct` / `object` `deinit` blocks cannot leak references to `self` or non-copyable/pointer fields, since `self` is only temporarily accessible while the value is being destroyed.

### Functions
User-defined functions are declared with `fn`, optionally with generic parameters:

```lila
fn add(a: Int, b: Int) -> Int {
    return a + b
}

fn greet(name: String) {
    println("Hello, " ++ name ++ "!")
}
```

- **No Overloading**: Functions cannot be overloaded; function names must be unique within their scope.
- **Parameters (Immutable by Default & Automatic Read-Only Borrows)**:
  - All function, method, operator, `init`, `where`-helper, and closure parameters are **immutable bindings by default** (`let` semantics): reassigning a parameter (`x := ...`) or mutating fields/calling `mutating` methods on an ordinary value parameter (`xs.add(...)`, `p.x := ...`) is rejected at compile time. To obtain a local mutable copy, explicitly declare a `var` binding (e.g., `var copy := xs`). Mutating *through* mutable borrow/pointer parameters (`mut T`, `sync mut ptr T`, or owned `take single mut ptr T` transferred into a mutable slot) remains allowed.
  - Non-pointer aggregate, buffer, string, and generic value parameters (`String`, `Array`, `FixedArray`, `Map`, `Set`, `Deque`, `struct`, non-synchronized `object`, `union`, and abstract `T`) are **automatically read-only borrowed** under the hood (zero copy and zero callee drop overhead), while scalars, closures, `multiple const ptr`, `sync (const | mut) ptr`, and value containers containing `sync (const | mut) ptr` (O(N) atomic refcount copy) pass by value.
  - Static exclusivity (see Section 5.6) rejects overlapping mutating/exclusive and addressable borrowed paths (such as `arr.appendAll(arr)`, `box.appendFrom(box.items)`, or `merge(mut a, a)`), as well as borrowing a mutable global into a call with `@sideEffects(Globals)` / `@sideEffects(Globals.Write)`. Multiple simultaneous read-only borrows of the same variable (`sum(xs, xs)`) are always permitted.
  - Parameters belong to the function body's scope: declaring a local variable with the same name directly in the function body raises a compile-time duplicate declaration error, while inner blocks (`if`, `while`, `for`, `match`) may shadow parameters.
- **Return Type**:
  - Specified with `-> ReturnType`.
  - Omitted for void procedures (defaults to `Void`).
- **Return Statement & Compile-Time Definite Return**:
  - `return expr` returns a value matching the declared return type.
  - Bare `return` exits a void function early.
  - Every non-`Void` function, closure, object method/operator, and `union` method/operator undergoes **compile-time definite-return analysis**: every control-flow path must terminate via `return` or diverge (`__trap`, `std.assert.panic`, `compileError`, or an unconditional `while true` loop with no reachable `break`). Missing return paths are rejected at compile time.
- **Recursion**: Functions (including generic functions) can call themselves recursively and resolve through lexical scoping.
- **Single-Expression Functions (`= expr`)**: Functions (including `comptime fn`), object methods, and operators whose body is a single expression can use `= expr` instead of `{ return expr }`:
  ```lila
  fn isPositive(n: Int32) -> Bool = n > 0
  fn square(n: Int32) -> Int32 = n * n
  @sideEffects(IO.Console)
  fn printHello() -> Void = println("Hello!")
  ```
  - The return type **must** be explicitly declared (including `-> Void`).
  - The expression may start on the same line or on the next line after `=`.
  - Semantics, type checking, and side-effect checking are identical to `{ return expr }`.

### Loops & Loop Control
LILA provides both `while` loops and range-based closed `for` loops:

#### While Loops
```lila
var count := 5
while count > 0 {
    count := count - 1
}
```

#### Range-based, Collection & Iterator For Loops
`for` supports integer ranges (`start..end`, `start..<end`, or any stored `Range<T>` / `ClosedRange<T>`), borrowed local `Contiguous`/`MutContiguous` iteration (`for view` / `for mut`), external `Iterator<local? Item>` iteration (`for` / `for var`), and structural by-value collection iteration:

```lila
for i in 1..5 {
    println(i)
}

for i in 0..<5 {
    println(i)
}

for item in [10, 20, 30] {
    println(item)
}

for view item in items {
    println(item.val)
}

for mut item in items {
    item.val := item.val + 1
}

for item in items.iter() {
    println(item.val)
}

for var chunk in chunksMutIter {
    chunk.set(0, 99)
}
```
- **Tuple Destructuring in `for` Loops**: `for (a, b) in expr` (and nested patterns, wildcards, per-element `var` in by-value/iterator loops, and `for view` / `for mut` over `Contiguous<(A, B)>` / `MutContiguous<(A, B)>`) destructures each yielded tuple; see the destructuring rules in Section 5. Tuple patterns are rejected on scalar range loops.
- **Dispatch Order & Ambiguity Guard**:
  1. **Integer Ranges (`start..end`, `start..<end`, `Range<T>`, `ClosedRange<T>`)**: Bounds are evaluated once before iteration begins and must share an `Integer` type (defaulting to `Int` / `Int64`). If `start > end` (for `ClosedRange`) or `start >= end` (for `Range`), the loop executes 0 times. Both closed and half-open loops handle type limits such as `Int.max` and `Int.min` natively without overflow. `for view`, `for mut`, and `for var` over a scalar range are compile-time errors.
  2. **Borrowed Contiguous Iteration (`for view item in c` and `for mut item in c`)**: Zero-copy iteration binding `item` as `view T` (via `at(i)`) or `mut T` (via `atMut(i)`). Requires explicit conformance to `Contiguous<T>` (`for view`) or `MutContiguous<T>` (`for mut`)—structural duck typing and `Iterator` types are rejected. Places a Read lock (`for view`) or Exclusive lock (`for mut`) on `c` and its root provenance; `for mut` additionally requires a mutable, addressable collection. Returning the loop variable from a `@lifetime(...)`-annotated function is permitted when provenance traces to a listed parameter, and rejected for temporary collections. Inside `for view item in items`, assigning `item` (e.g., `best := Some(item)`) into an enclosing `var best: Optional<view T> := None` is allowed whenever `items` lives in a scope enclosing `best` (and rejected for loop-local temporaries such as `for view item in makeTemp()`). Inside `for mut item in items`, assigning `item` into an outer `var` remains rejected because holding an Exclusive lock across iterations collides with the next iteration's Exclusive borrow. Disallowed on containers holding `sync (const | mut) ptr T`. Supports `isolated` fields in `self`.
  3. **Mutable-Binding Iterator Loop (`for var item in expr`)**: Explicit opt-in exception to immutable loop bindings that matches explicit `Iterator<Item>` conformance only (unambiguously selecting `Iterator<Item>` even on dual-conforming types, while rejecting ranges, structural-only collections, `view`/`mut` modifier combinations, and bare `view U` or `mut U` `Item` types since LILA forbids `var` bindings on bare borrows). Binds `var item: Item` per iteration for movable values and local composites (such as `local MutSlice<T>` or `local Slice<T>`).
  4. **Unqualified `for item in expr` (Iterator vs. Structural Collection, Mutually Exclusive)**:
     - **Explicit `Iterator<Item>`**: Dispatches to `Iterator.next()` when the target implements `Iterator<Item>`. An rvalue target (`nums.iter()`, `nums.iterMut()`) is bound to a hidden loop-local `var __it`; an existing place (`for item in it`) must be a mutable addressable l-value (`var` binding, mutable field, `mut` parameter, or `single mut ptr` binding) and is Exclusively locked for each iteration body (forbidding calling `it.next()` inside the loop). Because `Iterator.next()` is a `mutating fn`, `for [var] item in iter` is unavailable inside `@sideEffects(Pure)` functions.
     - **Structural By-Value Collection**: Dispatches to `count() -> Int` and `get(Int) -> T` when no `Iterator<Item>` conformance is present. Places a lexical **Read lock** on the iterated collection and its root provenance for the duration of the loop body (forbidding mutations such as `nums.clear()` or `ms.set(...)`, while rejecting non-copyable elements). Supported on collections holding copyable handles such as `multiple const ptr T` and `sync (const | mut) ptr T`.
     - **Ambiguity Guard**: If a type implements `Iterator<Item>` AND either conforms to `Contiguous<T>` or exposes structural `count() -> Int` + `get(Int) -> T`, unqualified `for item in x` is a compile-time ambiguity error (use `x.asSlice()`, `x.iter()`, `for view`, or `for var`).
- **Iterator Loop Provenance, `deinit`-Before-Unlock & Globals**:
  - `for [var] item in iter` lowers over statement `match __it.next()` across all three payload categories: copyable read-only/escapable payloads (`SliceIter<T>` holds a Read lock on `inherited`, allowing `best := Some(item)` into enclosing `var best: Optional<view T>` whenever the backing container outlives `best`, and a Read `cursorLock` when iterating a mutable `MutSlice`), borrow-only mutable local payloads (`MutSliceIter<T>` holds an Exclusive `cursorLock` on `__it` plus Exclusive `inherited` and rejects outer-var assignment, while permitting early `return Some(item)` across `@lifetime(...)` when the backing container or `mut` iterator parameter survives), and ownership/`deinit`-bearing payloads (`single ptr` moves via `take item` or drops on arm exit, and local `deinit` types such as `Guard<view Int>` run `deinit` deterministically on normal exit, `continue`, `break`, or `return` strictly before their borrow locks release).
  - Iterating a mutable `var` global via `globalArr.iter()` / `iter(globalArr)` requires `Globals.Read` and holds a Read lock on `globalArr` (permitting `@sideEffects(Globals.Read)` calls inside the loop while rejecting `Globals.Write`/`Globals`). Iterating via `globalArr.iterMut()` / `iterMut(mut globalArr)` requires `Globals.Read` + `Globals.Write` and holds an Exclusive lock on `globalArr` (rejecting all `Globals`, `Globals.Read`, and `Globals.Write` calls inside the loop).
- Except when `for var item in iter` is used, the loop variable binding itself is immutable (`let`) and scoped to each iteration.

#### Loop Control (`break` and `continue`)
- `break`: Immediately terminates the innermost enclosing loop (`while` or `for`), including when executed inside an `if` or `match` arm.
- `continue`: Skips to the next iteration of the innermost enclosing loop, including when executed inside an `if` or `match` arm.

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

### Conditional Branching (`if` / `else if` / `else`)
```lila
if count > 0 {
    println("Positive")
} else if count < 0 {
    println("Negative")
} else {
    println("Zero")
}
```

- Every condition must evaluate to a `Bool`.
- **Same-line `else` / `else if` rule**: `else` must appear on the same line as the closing `}` of the preceding `if` block (`} else {` or `} else if ... {`), and `if` must appear on the same line as `else`, because statements are newline-terminated and a newline after `}` closes the `if` statement.
- **Pure-Read Conditions**: The entire condition expression of every `if` and `else if` clause enforces Snapshot-First memory and ownership safety:
  - **Forbidden**: `take` moves/extractions (including closure `[take x]` captures), `mut` borrow arguments, `mutating fn` method calls (including on `sync mut ptr T` and generic `typespec` requirements), calls with `@sideEffects(Globals.Write)` or `@sideEffects(Globals)`, all monitor-locking calls on external `sync (const | mut) ptr T` (including direct non-mutating `fn` calls on bindings or rvalues—snapshot the value in a `let` binding before the condition to avoid conditional locking and TOCTOU races), passing `sync (const | mut) ptr T` (or `Array`/`FixedArray`/`Optional`/`Result` holding it) as an argument or closure capture initializer, and higher-order callback methods on containers holding `sync (const | mut) ptr T` (e.g., `optCounter.filter(...)`).
  - **Permitted**: Reads, comparisons, indexing, slicing, `view` borrows, lock-free `public let` (`Frozen`) field reads on `sync (const | mut) ptr T` (e.g., `counter.limit > 10`), non-callback container metadata reads (`counters.count()`, `optCounter.isSome()`), non-mutating `self.<method>()` calls inside a `synchronized object`'s own method (where `self`'s monitor is already held), `@sideEffects(Globals.Read)` helpers, `Outside` external effects (`IO`, `Time`, `Environment`, `Random`), and local `var` mutations strictly inside a closure literal body defined within the condition.
  - Because `else if` conditions are also pure-read, lazy mutating fallbacks must be written inside a nested `else` block:
    ```lila
    if fastCheck(data) {
        // ...
    } else {
        let ok := tryMut(mut data)
        if ok {
            // ...
        }
    }
    ```

### Console Output Functions (`print` / `println`) & `Debug.println`
- `print<local? T>(value: T) -> Void` and `println<local? T>(value: T) -> Void` are regular `@sideEffects(IO.Console)` locality-polymorphic generic functions defined in `std.io` (along with `write`, `writeLine`, `eprint`, `eprintln`, and `flush`; `readLine` requires `@sideEffects(IO.Console, Blocking)`) and auto-opened via `std.prelude` (not parser keywords):
  - They can be qualified (`std.io.println(x)`), shadowed by user declarations (`fn println`, `let println`), aliased (`alias log = std.io.println<String>`), and passed as `@sideEffects(IO.Console) (T) -> Void` first-class function values.
  - Passing a `view T`, `mut T`, or conditionally local composite (`Optional<view T>`, `Optional<mut T>`, `Pair<...>`) is supported (exclusively reborrowing borrow-only mutable local arguments for the duration of the call and formatting `view`/`mut` payloads by pointed-to value whenever `T` is printable).
  - `print` writes the formatted representation of `value` without a trailing newline; `println` appends `\n`.
- **`Debug.println(value)`**: Built-in debug-only helper (available without imports) that accepts the same printable single-argument forms as `println(...)` and enforces the same non-printable type bans:
  - Writes to `stderr` in debug builds (default / `--debug`), and prints at compile time during `comptime` evaluation.
  - Bypasses effect, purity, monitor, pure-read condition, and `comptime` restrictions for the `Debug.println` call itself, while still fully type-checking, borrow-checking, and effect-checking its argument expression under the enclosing context.
  - Contributes zero effects to inferred effect sets in debug builds (never alters `[missingSideEffects]` or `[broadSideEffects]` suggestions).
  - In release builds (`-O` / `--release`), emits `[debugPrintInRelease]` for each call and strips the entire call—including its argument expression—to a no-op (while still running full static checks on the argument expression).

- **Printable Types & Formats**:
  - Integers, `Float32`/`Float64`, `Bool` (`true`/`false`), and `String` (raw characters) format directly.
  - `newtype` values print using their underlying representation.
  - `Array<T>` and `FixedArray<T, N>` print as `[elem0, elem1, ...]`.
  - `struct` and `object` values print as `TypeName(fieldA: valA, fieldB: valB)` with fields sorted alphabetically by field name.
  - Tuples print positionally as `(elem0, elem1, ...)` (for example `println((1, "hi"))` and `Debug.println((1, "hi"))` both print `(1, hi)`). Both copyable and borrow-only local tuples are printable iff every element is printable; tuples containing `sync (const | mut) ptr`, `link T`, functions, or other unprintable elements are rejected.
  - `union` values print as `VariantName` (for zero-field variants) or `VariantName(field1: val1, ...)` with fields in declaration order.
  - `Void`, functions/pointers to functions, `Invocation<R>`, `LiThreadHandle<R>`, `synchronized object`s, and composites containing any of those unprintable types (including `view`/`mut` pointers to them) cannot be passed to `print` or `println` (compile-time error).

---

## 5.5 Standard Library, Imports & Collections

LILA provides primitive types (`Int*`, `UInt*`, `Float*`, `String`, `Bool`, `Void`), `Optional<T>`, and `Result<T, E>` globally, re-exports core helpers (`Array`, `FixedArray`, `Slice`, `MutSlice`, `Contiguous`, `MutContiguous`, `Iterator`, `SliceIter`, `MutSliceIter`, `emptySlice`, `tryAt`, `tryAtMut`, `iter`, `iterMut`, `StringSlice`, `emptyStringSlice`, `Range`, `ClosedRange`, `assert`, `assertEq`, `panic`, `print`, `println`) via `std.prelude`, and organizes standard modules under `LilaStandardLibrary/std/`.

### Module Imports (`import`)
Top-level `import` declarations load standard-library directories (`import Collections`) or individual module files (`import Collections.Array`, `import Collections.FixedArray`). Duplicate imports are deduplicated and cyclic imports are rejected at compile time.

### `FixedArray<T, comptime N: Int>`
Fixed-size, inline-compatible value-semantic array implementing `IndexedCollection` and `MutContiguous<T>` (and thus `Contiguous<T>`) with a compile-time non-negative size `N`:
```lila
import Collections

var fixed: FixedArray<Int, 4> := [10, 20, 30, 40]
println(fixed.count())     // 4
fixed[1] := 25             // Desugars to fixed.set(1, 25)
println(fixed[1])          // 25
```
- **API**: `count() -> Int`, `isEmpty() -> Bool`, `get(index: Int) -> T`, `mutating fn set(index: Int, value: T)`, scoped callbacks `withSlice(start, end, body)` and `mutating fn withMutSlice(start, end, body)`, and zero-copy views `slice(start: Int, end: Int) -> local Slice<T>`, `asSlice() -> local Slice<T>`, `mutSlice(start: Int, end: Int) -> local MutSlice<T>`, and `asMutSlice() -> local MutSlice<T>`.
- **Indexing & Iteration**: `a[i]` desugars to `a.get(i)`; `a[i] := v` requires a mutable l-value and desugars to `a.set(i, v)`.

### `Array<T>`
Dynamically sized, contiguous value-semantic array implementing `IndexedCollection` and `MutContiguous<T>` (and thus `Contiguous<T>`):
```lila
import Collections

var numbers: Array<Int> := [10, 20, 30]
numbers.add(40)
numbers.remove(at: 1)
println(numbers.count())    // 3
println(numbers.capacity())
for n in numbers {
    println(n)
}
numbers.clear()
```
- **API**: `init()`, `count() -> Int`, `capacity() -> Int`, `isEmpty() -> Bool`, `get(index: Int) -> T`, `mutating fn set(index: Int, value: T)`, `mutating fn add(value: T)`, `mutating fn remove(at: Int) -> T`, `mutating fn clear()`, scoped callbacks `withSlice(start, end, body)` and `mutating fn withMutSlice(start, end, body)`, and zero-copy views `slice(start: Int, end: Int) -> local Slice<T>`, `asSlice() -> local Slice<T>`, `mutSlice(start: Int, end: Int) -> local MutSlice<T>`, and `asMutSlice() -> local MutSlice<T>`.
- **Literals & Inference**: Non-empty literals `[10, 20, 30]` infer `Array<T>`; empty `[]` requires an explicit `Array<T>` or `FixedArray<T, 0>` type context.
- **Value Semantics & Equality**: Copying or passing an `Array<T>` or `FixedArray<T, N>` preserves value semantics (no implicit reference counting or copy-on-write). `==` and `!=` compare active elements logically when `T` supports equality. Both `Array<T>` and `FixedArray<T, N>` are supported in `comptime` code and can be returned from `comptime fn`s.

### Zero-Copy Scoped Views (`Slice<T>`, `MutSlice<T>`, `StringSlice`), `std.ranges` & Contiguous Typespecs
Both `Array<T>` and `FixedArray<T, comptime N: Int>` support scoped zero-copy views tied lexically to their backing container (see [Local Access, Scoped Views & `@lifetime(...)`](#local-access-scoped-views-local-object--local-struct--lifetime)):

- **Callback Slicing (`withSlice` / `withMutSlice`)**: Invokes a non-escaping callback directly with a `local Slice<T>` (`withSlice(start, end, body)`) or `local MutSlice<T>` (`withMutSlice(start, end, body)`), locking the container for the duration of the callback and forbidding the view from returning or capturing into escaping closures.
- **`Contiguous<T>` and `MutContiguous<T>`**: Behavioral typespecs in `std.collections` (implemented explicitly by `Array<T>`, `FixedArray<T, N>`, `Slice<T>`, and `MutSlice<T>`):
  - `Contiguous<T>` explicitly annotates its requirements with `@sideEffects(Pure)`: `@sideEffects(Pure) count() -> Int`, `@lifetime(self) @sideEffects(Pure) fn asSlice() -> local Slice<T>`, `@lifetime(self) @sideEffects(Pure) fn at(index: Int) -> view T`, and `@lifetime(self) @sideEffects(Pure) fn splitAt(mid: Int) -> (local Slice<T>, local Slice<T>)`.
  - `MutContiguous<T>` refines `Contiguous<T>` and explicitly annotates its added requirements with `@sideEffects(Contained)`: `@lifetime(mut self) @sideEffects(Contained) mutating fn asMutSlice() -> local MutSlice<T>`, `@lifetime(mut self) @sideEffects(Contained) mutating fn atMut(index: Int) -> mut T`, `@sideEffects(Contained) mutating fn swap(i: Int, j: Int)`, and `@lifetime(mut self) @sideEffects(Contained) mutating fn splitAtMut(mid: Int) -> (local MutSlice<T>, local MutSlice<T>)`.
  - Because these requirements carry explicit effect contracts, generic helpers such as `iter<T, C: Contiguous<T>>` and `iterMut<T, C: MutContiguous<T>>` remain `@sideEffects(Contained)` parametrically.
- **Zero-Copy Element Borrowing, Fallible Access & Swapping (`at`, `atMut`, `tryAt`, `tryAtMut`, `swap`)**: `at(i)` returns a read-locked `view T`, `atMut(i)` returns an exclusively locked `mut T` (forbidding `take` on the borrowed element), and `swap(i, j)` exchanges slots directly in place with zero copies or `deinit` calls—enabling `Array` and `MutSlice` of non-copyable elements (`single const ptr WorkItem`, `deinit` types). `Array<T>`, `FixedArray<T, N>`, `Slice<T>`, and `MutSlice<T>` also expose direct fallible methods `tryAt(index: Int) -> Optional<view T>` (and `tryAtMut(index: Int) -> Optional<mut T>` on mutable types) returning `None` on out-of-bounds indices instead of trapping; free generic helpers `tryAt<T, C: Contiguous<T>>(c: view C, index: Int)` and `tryAtMut<T, C: MutContiguous<T>>(c: mut C, index: Int)` are also exported by `std.collections` and `std.prelude` for custom escapable `Contiguous`/`MutContiguous` implementors. Borrow APIs (`at`, `atMut`, `tryAt`, `tryAtMut`, `slice*`, `mutSlice`, `asSlice`, `asMutSlice`, `splitAt`, `splitAtMut`, `iter`, `iterMut`, `withSlice`, `withMutSlice`, `for view`, `for mut`) are disallowed on containers directly or indirectly holding `sync (const | mut) ptr T`. Calling value-copying methods (`get`, `tryGet`, `first`, `last`, `clone`, `appendAll`, `toArray`) on collections of non-copyable elements remains rejected.
- **External Borrowed Iterators (`Iterator<local? Item>`, `SliceIter<T>`, `MutSliceIter<T>`, `iter`, `iterMut`)**:
  - `typespec Iterator<local? Item> = object { @lifetime(mut self) mutating fn next() -> Optional<Item> }` defines the standard iterator protocol in `std.collections` (re-exported via `std.prelude`). Because `next()` has no effect annotation, it is **effect-agnostic**: conforming iterators may have any valid effect set (`@sideEffects(Pure)`, `@sideEffects(Contained)`, `Outside`, or `Globals`), and generic callers are effect-checked at monomorphization against the concrete iterator's `next()` implementation.
  - `local object SliceIter<T> implements Iterator<view T>` and `local object MutSliceIter<T> implements Iterator<mut T>` expose explicit `@sideEffects(Pure) public fn init(slice: ...)` (hiding the private `index: Int := 0` cursor) and `@lifetime(copy self) @sideEffects(Contained) public mutating fn next()`. `SliceIter<T>` has no mutable local fields (`containsMutableLocal == false`), so multiple concurrent `let a := it.next(); let b := it.next()` views coexist under a Read lock (`cursorLock` on `ms` when created via `ms.iter()`, permitting concurrent reads of `ms` and blocking writes until `it` drops). `MutSliceIter<T>` places an Exclusive `cursorLock` on `self` during each live `Optional<mut T>` element (use `for item in ms.iterMut()` or `while true { match it.next() { ... } }`).
  - Direct entry points: `Array<T>`, `FixedArray<T, N>`, `Slice<T>`, and `MutSlice<T>` expose `@sideEffects(Pure)` `.iter() -> local SliceIter<T>`; `Array<T>`, `FixedArray<T, N>`, and `MutSlice<T>` expose `.iterMut() -> local MutSliceIter<T>` (carrying `@lifetime(copy self)` on `Slice`/`MutSlice`).
  - Free generic helpers `iter<T, C: Contiguous<T>>(c: view C)` (`@sideEffects(Contained) @lifetime(c)`) and `iterMut<T, C: MutContiguous<T>>(c: mut C)` (`@sideEffects(Contained) @lifetime(mut c)`) accept custom escapable `Contiguous`/`MutContiguous` types without modifying `Contiguous<T>`/`MutContiguous<T>`.
  - Because `Iterator.next()` is a `mutating fn`, calling `it.next()`, `arr.iterMut()`, `iterMut(mut arr)`, or passing `MutSliceIter<T>` by value under Exclusive reborrow is rejected in Pure-Read Conditions (`if`, `else if`, `match` `if` guards, and `and`/`or` Pure-Read Short-Circuit RHS, including `while ready and it.next().isSome()`), and `Iterator.next()` / `for [var] item in iter` are currently unavailable inside `@sideEffects(Pure)` functions.
- **Disjoint Splitting (`splitAt` / `splitAtMut` returning tuples)**: `splitAt(mid)` on `Array<T>`, `FixedArray<T, N>`, `Slice<T>`, `MutSlice<T>`, and `Contiguous<T>` returns `(local Slice<T>, local Slice<T>)` (`@lifetime(self)` on `Array`/`FixedArray`/`Contiguous`, `@lifetime(copy self)` on `Slice`/`MutSlice`); `splitAtMut(mid)` on `Array<T>`, `FixedArray<T, N>`, `MutSlice<T>`, and `MutContiguous<T>` returns `(local MutSlice<T>, local MutSlice<T>)` (`@lifetime(mut self)` on `Array`/`FixedArray`/`MutContiguous`, `@lifetime(copy self)` on `MutSlice`). Both split `[0, len)` into `[0, mid)` and `[mid, len)`, trapping if `mid < 0` or `mid > len`. Destructure the result with `let (left, right) := arr.splitAt(mid)` or `let (var left, var right) := arr.splitAtMut(mid)`; while bound, the backing container remains exclusively/read locked, while the sibling bindings form a disjoint lock group so `swapHalves(mut left, mut right)` and recursive `let (var a, var b) := left.splitAtMut(k)` work side-by-side. The former `SlicePair<T>` / `MutSlicePair<T>` wrapper structs have been removed.
- **`Slice<T>`** (`local object Slice<T>`): Copyable, read-only contiguous window over `Array<T>` or `FixedArray<T, N>`. `at(index)`, `tryAt(index)`, `asSlice()`, `slice(start, end)`, and `splitAt(mid)` all carry `@lifetime(copy self)`, and `count()`, `isEmpty()`, `get(index)` (`win[i]`), and `toArray()` remain available. Holding a `Slice<T>` places a **Read lock** on its backing container. `emptySlice<T>() -> local Slice<T>` (`@lifetime(immortal)`) produces an empty slice without locking any container.
- **`MutSlice<T>`** (`local object MutSlice<T>`): Non-copyable, exclusive mutable contiguous window over `Array<T>` or `FixedArray<T, N>`. All borrow-returning methods (`at`, `atMut`, `tryAt`, `tryAtMut`, `asSlice`, `asMutSlice`, `slice`, `mutSlice`, `splitAt`, `splitAtMut`) carry `@lifetime(copy self)` (overriding the `mutating fn` default via typespec `@lifetime` sub-contracting), alongside `count()`, `isEmpty()`, `get(index)` (`win[i]`), `mutating fn set(index, value)` (`win[i] := v`), `swap(i, j)`, and `toArray() -> Array<T>`. Functions taking a mutable slice declare `param: local MutSlice<T>` or `param: mut MutSlice<T>`. Holding a `MutSlice<T>` places an **Exclusive lock** on its backing container.
- **Channels (`std.channels`, submodules `std.channels.oneshot`, `std.channels.channel`, `std.channels.mpsc`)**: Split-endpoint message passing with non-copyable `single mut ptr` endpoint handles. `std.channels` defines and re-exports the endpoint types (`OneShotSender<T>`, `OneShotReceiver<T>`, `Sender<T>`, `Receiver<T>`, `MpscSender<T>`, `MpscReceiver<T>`) and pure result unions; it is not auto-exported by `std.prelude`.
  - **API**: `oneshot.create<T>()` returns `(single mut ptr OneShotSender<T>, single mut ptr OneShotReceiver<T>)`; `channel.bounded<T>(capacity)` / `channel.rendezvous<T>()` return `(single mut ptr Sender<T>, single mut ptr Receiver<T>)`; `mpsc.bounded<T>(capacity)` / `mpsc.rendezvous<T>()` return `(single mut ptr MpscSender<T>, single mut ptr MpscReceiver<T>)`. `mpsc.split(take tx, count)` consumes the sender and returns `Array<single mut ptr MpscSender<T>>` (negative count traps; `count == 0` closes the channel). `MpscSender.clone()` creates an additional sender. Endpoint methods: mutating `send`/`trySend` (`MpscSender`/`Sender`), mutating `recv`/`tryRecv` (`MpscReceiver`/`Receiver`, `tryRecv` on `OneShotReceiver`), `isClosed()` on `Sender`/`Receiver`/`MpscSender`/`MpscReceiver`; consuming free functions: `oneshot.send(take tx, value)`, `oneshot.recv(take rx)`, `channel.closeSender(take tx)`, `channel.closeReceiver(take rx)`, `mpsc.closeSender(take tx)`, `mpsc.closeReceiver(take rx)`. `SendResult<T> = Sent | Disconnected(value: T)`, `TrySendResult<T> = Sent | Full(value: T) | Disconnected(value: T)`, `RecvResult<T> = Value(value: T) | Closed`, `TryRecvResult<T> = Value(value: T) | Empty | Closed`, with pure predicates `isSent`/`isDisconnected`, `isSent`/`isFull`/`isDisconnected`, `isValue`/`isClosed`, and `isValue`/`isEmpty`/`isClosed`.
  - **Delivery & cleanup**: Bounded buffers are FIFO with capacity limits; capacity `0`/`rendezvous` waits for a receiver handoff. Failed sends return the unsent payload in `Disconnected(value)`/`Full(value)`. Closing a sender lets receivers drain buffered payloads before `Closed`; dropping/closing a receiver drains unread payloads deterministically in FIFO order via payload `deinit` and wakes blocked senders with `Disconnected(value)`. Blocked waiters queue FIFO and are removed/resumed on task cancellation.
  - **Effects**: Constructors declare `@sideEffects(Channels)`. Blocking `send`/`recv`/`oneshot.recv` declare their `Channels.Send` or `Channels.Recv` effect plus `Blocking`; non-blocking operations, close helpers, `isClosed`, `clone`, `split`, and endpoint `deinit` declare only their `Channels.Send`/`Channels.Recv` effect. `@sideEffects(Pure)`/`comptime` reject channel construction, operations, and owned endpoint cleanup; `synchronized object` methods may opt into non-blocking `Channels.Send`/`Channels.Recv` but cannot call blocking operations (`Blocking` ceiling). Endpoint methods and free functions taking `take` are rejected in Level 1 pure-read conditions, while `isClosed()` and pure result predicates are permitted.
  - **Type & debug rules**: Channel element types are checked at compile time with the shared transferability predicate used by `std.threads.launch`, rejecting local borrows/views (`view`, `local` types), bare isolated/link handles and closures, `Invocation`/`LiThreadHandle`/capturing closures, functions permitting `Globals`, and types whose effective `deinit` (directly or through fields/variants) requires `Globals`. Endpoints reject built-in `==`/`!=` and printing and are rejected as fields in `multiple ptr`, `synchronized object`, `link` nodes, and v1 closures. In debug builds (`--debug`, default), parking a blocking 1:1/oneshot operation checks whether the paired opposite endpoint is live and owned by the same `LiThread` and raises an immediate self-deadlock runtime error; transfer through `std.threads.launch` or channel send clears endpoint owner IDs, and release builds (`-O`/`--release`) disable the check.
- **`StringSlice`** (`local object StringSlice`, exported by `std.string` and `std.prelude`): Zero-copy, read-only UTF-8 byte window over a `String`. Created via `std.string.asSlice(s)`, `std.string.sliceBytes(s, start, end)`, or `@lifetime(immortal) emptyStringSlice()`. Exposes `byteCount() -> Int`, `isEmpty() -> Bool`, `@lifetime(copy self) fn subslice(startByte: Int, endByte: Int) -> local StringSlice`, and `toString() -> String`. Byte ranges are runtime-validated against string bounds and UTF-8 scalar boundaries (`__trap` on invalid range or mid-code-point split).
- **`Range<T: Integer>`, `ClosedRange<T: Integer>` (`std.ranges`, re-exported by `std.prelude`), & Bracket Slicing Sugar**: Value structs created by `start..<end` and `start..end`, supporting `==`/`!=`, `comptime`, and custom formatting (`0..<5`, `1..5`). `Array`, `FixedArray`, `Slice`, and `MutSlice` support read-only bracket slicing (`c[start..<end]`, `c[start..end]`, `c[r]` where `r` is `Range<Int>` / `ClosedRange<Int>`, `c[start..]`, `c[..<end]`, `c[..end]`, and `c[..]`), returning `local Slice<T>` and Read-locking `c`. Non-`Int` ranges (e.g. `Range<Int32>`), assigning to a bracket slice (`c[1..<3] := ...`), and bracket slicing on `String` / `StringSlice` (kept strictly on byte-named helpers) are rejected at compile time.

```lila
fn sumSlice(s: local Slice<Int>) -> Int {
    var total := 0
    var i := 0
    while i < s.count() {
        total := total + s[i]
        i := i + 1
    }
    return total
}

fn scaleInPlace(data: mut MutSlice<Int>, factor: Int) {
    var i := 0
    while i < data.count() {
        data[i] := data[i] * factor
        i := i + 1
    }
}

fn main() {
    var nums: Array<Int> := [10, 20, 30, 40]
    {
        var win := nums.mutSlice(1, 3)   // Exclusive lock on `nums`
        scaleInPlace(mut win, 2)         // Modifies nums[1..3] in place -> [40, 60]
    }                                    // `win` drops out of scope -> lock released
    let ro := nums.asSlice()             // Read lock on `nums`
    println(sumSlice(ro))                // 150
}
```

---

## 5.6 Pointers, Access Modes & Ownership

Ordinary values (numbers, `String`, `struct`, `object`, `union`, `Array`) are copied or read-only borrowed as described elsewhere in this reference. A **pointer** is an explicit, typed handle to a value allocated on the heap. Pointers provide explicit control over **who owns a value** (and therefore when it is cleaned up) and **who may change it**.

### Pointer Types

All explicit heap pointer types follow a single grammar with required aliasing and mutability modifiers, plus the idiomatic shorthand `link T` for `multiple mut ptr T` inside `isolated object`:

```
(single | multiple | sync) (const | mut) ptr T
link T   // exact shorthand for `multiple mut ptr T` inside `isolated object`
```

Borrowed references use `view T` (read-only) and `mut T` (exclusive read-write).

| Surface Syntax | Owners / Sharing | Pointee Access | Cleanup & Notes |
|---|---|---|---|
| `single const ptr T` | Exactly one (unique) | Deeply immutable | Requires `T: Escapable`; deterministic `deinit` / free; moved via `take`; `!Copyable` and `!Frozen`; `NoDeinit` iff `T: NoDeinit`; no reachable `sync (const \| mut) ptr` |
| `single mut ptr T` | Exactly one (unique) | Mutable | Requires `T: Escapable`; deterministic `deinit` / free; moved via `take`; `!Copyable` and `!Frozen`; `NoDeinit` iff `T: NoDeinit`; one-way freeze to `single const ptr T` or absorption into `link T` |
| `multiple const ptr T` | Multiple (shared, atomic refcount) | Deeply immutable | Copyable; requires `T: Frozen`; thread-safe |
| `link T` (`multiple mut ptr T`) | Multiple (internally aliasable inside `isolated object`; cycles allowed) | Receiver-gated (`fn` = read-only, `mutating fn` / `init` / `deinit` = mutable) | Confined strictly to `self`; allocated in per-instance `RegionHeap`; requires `T: Escapable & NoDeinit`; `Escapable & Copyable & NoDeinit` (not `Frozen`) |
| `sync const ptr T` | Multiple (monitor-guarded) | Read-only (non-mutating `fn` and `public let` only) | `Escapable & Copyable & NoDeinit` (not `Frozen`, atomic refcount); `T` must be `synchronized object`; implicit one-way downgrade from `sync mut ptr T`; unborrowable; allowed in `Array`/`FixedArray`/`Optional`/`Result` (not user composites) |
| `sync mut ptr T` | Multiple (monitor-guarded) | Monitor-guarded mutable | `Escapable & Copyable & NoDeinit` (not `Frozen`, atomic refcount); `T` must be `synchronized object`; unborrowable; allowed in `Array`/`FixedArray`/`Optional`/`Result` (not user composites) |
| `view T` | Stack-borrowed | Deeply immutable (transitive, copyable in scope) | `!Escapable`, `Copyable`, `NoDeinit`, `!Frozen`; non-owning, second-class borrow; dropping never runs `T.deinit` |
| `mut T` | Stack-borrowed (exclusive) | Read and write (non-copyable) | `!Escapable`, `!Copyable`, `NoDeinit`, `!Frozen`; non-owning, second-class exclusive borrow; dropping releases lock only |

- **Both modifiers are required**: `const` and `mut` must always be spelled explicitly; bare `ptr T`, `mut ptr T`, `const ptr T`, `single ptr T`, `multiple ptr T`, `link ptr T`, and `sync ptr T` are compile-time errors everywhere (`link (P) -> R` is also rejected—use `view (P) -> R`).
- **`link T` (`multiple mut ptr T`) confinement**: `link T` and its exact synonym `multiple mut ptr T` are permitted strictly inside `isolated object` bodies, `isolated` methods, `init`, `deinit`, and `struct` / `union` / `alias` declarations inside an `isolated object`'s `where` clause (provided no nested `isolated object`, `synchronized object`, or `sync` pointer is reachable). They are strictly forbidden outside `isolated object`, in `where` function signatures, and in all `public` field/method, `init`, `operator`, and `type Assoc = ...` signatures. Diagnostics display `link T` primarily (with secondary notes mentioning `(multiple mut ptr T)` where helpful).
- **Removed `local ... ptr T` forms**: All `local ... ptr T` forms are removed in favor of `view T` and `mut T`. (Revisiting `sync const ptr` inside `isolated object` / `link T` is left for a future extension.)
- **Printing & Equality on `link T`**: Built-in `==` and `!=` work in $O(1)$ on `link T`, `Optional<link T>`, and `view (link T)` (comparing internal slot identity), while built-in `==` / `!=` are rejected on `struct`s / `union`s containing `link T` (and `view`s thereof). `print` and `println` are rejected on `link T` and `link`-bearing composites.
- **Deep immutability**: `single const ptr T`, `multiple const ptr T`, and `view T` are deeply immutable—reaching a nested `single mut ptr` field through any read-only pointer or borrow treats that nested pointer as read-only as well. Direct `let p: single mut ptr T` and `let s: sync mut ptr SyncObj` bindings allow mutation through the heap handle.
- **No null pointers, interior pointers, or raw pointers**: Every pointer always refers to a live heap allocation (use `Optional<single (const | mut) ptr T>` for nullable unique slots).

### Allocation

There is no `new` operator. Initializing or assigning a fresh value expression `T(...)` to a variable or field whose declared type is a pointer type allocates the value on the heap (or, for `link T` / `multiple mut ptr T` inside an `isolated object`, on `self`'s per-instance `RegionHeap`) and stores the pointer. Inside an `isolated object`, allocating or mutating through `link T` requires a mutable context (`mutating fn`, `init`, `deinit`, or default field initializer). Constructing a `synchronized object` (`Counter()`) always produces a `sync mut ptr Counter` handle directly (which implicitly downgrades to `sync const ptr Counter` when bound, assigned, passed, returned, or placed in a container expecting `sync const ptr Counter`; bare `Counter` has no standalone value type). Declarations without a pointer type stay ordinary values: `let p := Person(name: "Ann", age: 30)` is an ordinary `Person` value.

```lila
struct Person {
    name: String
    age: Int32
}

fn main() {
    let a: single const ptr Person := Person(name: "Ann", age: 30)  // allocates; deeply immutable
    let b: single mut ptr Person := Person(name: "Bob", age: 41)    // allocates; read-write
    b.age := 42                                                     // OK: mutable pointee
    // a.age := 31                                                  // compile-time error: deeply immutable
}
```

### Transferring Ownership (`take`)

Ownership transfer uses `take` and applies strictly to `single (const | mut) ptr T` and `Optional<single (const | mut) ptr T>`:

- **Static moved-from tracking (`single (const | mut) ptr T` variables & parameters)**:
  - Parameter prefixes (`fn process(take data: single const ptr Person)`), call sites (`process(take person)`), closure captures (`[take person]`), invocations (`invocation f(take person)`), `std.threads.launch`, `take comptime`, and explicit returns (`return take person`) transfer ownership with `take`.
  - After `take p`, `p` is statically marked moved-from and cannot be read until reassigned (if `p` is a `var`).
  - Fresh rvalue expressions (`Person(...)`, function call results) construct directly into their destination without writing `take`.
- **No value moves on ordinary non-copyable types**: Ordinary non-copyable variables (`deinit` structs/objects or composites holding `single (const | mut) ptr`) never use `take` and remain pinned to their declaring scope. To transfer ownership across functions, return a local value, store in an `Optional` slot, or send across threads, allocate it as `single (const | mut) ptr T` and move with `take`.
- **One-way absorption (`single mut ptr T -> link T`) & teardown**: Inside an `isolated object`'s `mutating fn`, `init`, or `deinit`, transferring a `single mut ptr T` (requiring `T: Escapable & NoDeinit`) into a `link T` destination (`let node: link Node := take p`, `self.head := Some(take p)`, `self.nodes.add(take p)`, `self.helper(take p)`) permanently absorbs that allocation into `self`'s `RegionHeap` (`single const ptr T -> link T` is rejected). On teardown of an `isolated object`, `deinit` runs first while `RegionHeap` is still live (and may allocate or mutate `link T` nodes), then direct fields drop in reverse declaration order, and finally `RegionHeap` reclaims all internal `link T` nodes while freeing any `single` allocations and decrementing any `multiple const ptr` refcounts owned by those nodes.
- **Destructive `take` on `Optional<single (const | mut) ptr T>` (`Optional.take()` removed)**:
  - Extracting an `Optional<single (const | mut) ptr T>` from a mutable `Optional` place (`var` binding, `take opt` parameter, `mut` borrow, mutable field path including through `let single mut ptr` or `self.<isolated var>`) atomically extracts the current `Optional` value and writes `None` back in place, without marking the place moved-from.
  - Disallowed inside `@sideEffects(Pure)` functions, on array indexing (`a[i]`), along any field path traversing an internally aliased `link T` node (extractable unique `Optional<single ...>` slots must live directly on `self` or along unique `single` chains), under active borrow locks / `for..in` iteration locks, and requires `@sideEffects(Globals)` (or `Globals.Read, Globals.Write`) where global state mutation applies. `take` on a `mut (single ... ptr U)` place suggests wrapping in `Optional<single ... ptr U>`.
- **Contextual keywords**: `take`, `view`, `const`, `sync`, and `link` are contextual keywords (usable as value/member/method names like `list.take(5)`, `let view := 1`, `let sync := true`, `let link := 1`, `node.link()`, `for link in links`, while disallowed as user type names; `mut`, `single`, `multiple`, and `ptr` remain reserved).

```lila
fn send(take data: single const ptr Person) { /* owns data until the function ends */ }

fn main() {
    let p: single const ptr Person := Person(name: "Ann", age: 30)
    send(take p)
    // println(p.name)                  // compile-time error: p was moved by take
    send(Person(name: "Bob", age: 41))  // temporary: no `take` needed

    var slot: Optional<single mut ptr Person> := Some(Person(name: "Cal", age: 25))
    match take slot {
        Some(cal) => { println(cal.name) }
        None => {}
    }
    println(slot.isNone())              // true: destructive take replaced slot with None
}
```

### Local Borrows (`view T` / `mut T`), Scoped Views (`local object` / `local struct`) & `@lifetime(...)`

`view T` and `mut T` are second-class, stack-scoped borrows: the caller retains ownership, and borrowed values cannot outlive the scope or parameter provenance from which they were derived.

- **Borrow forms**:
  - `view T`: deeply immutable read-only borrow (copyable within scope). Accepts ordinary values, `single (const | mut) ptr T`, `multiple const ptr T`, `link T` (inside `isolated object`), `mut T`, `view T`, and `isolated object`s (as well as `single (const | mut) ptr` to `isolated object`). Cannot borrow `synchronized object` or `sync (const | mut) ptr T` (including containers holding `sync (const | mut) ptr T`).
  - `mut T`: exclusive mutable borrow (non-copyable). Caller passes `mut <place>` at call sites, or binds directly via `let m: mut T := mut <place>`. Values accessed through or transitively containing `link T` always pass by reference for `mut T` (never copy-in/copy-out), preserving updates across cyclic internal aliases. Reading an internal `link T` field through `view T` or `mut T` yields a read-only `view` (and read-locks a `mut T` root for the resulting `view`'s scope). Similarly, `match` on an `Optional<link T>` / `link`-bearing union through a read-only `self`, `view`, `mut`, or read-only `link` binds `view` with a Read lock on the root, while matching directly on `self.<field>` or `node.<field>` inside `mutating fn` / `init` / `deinit` binds `link T` by value without a Read lock.
  - **Direct local borrow aliases**: `let v: view T := <place>` and `let m: mut T := mut <place>` (plus temporary `mut T` returns like `let m: mut T := arr.atMut(0)`) create stack-scoped aliases protected by lexical borrow locks for the remainder of the `let` block. Using `var` on local borrow bindings is rejected.
  - **2-level nested borrows**: `view (single (const | mut) ptr U)`, `view (multiple const ptr U)`, `view (link U)`, `mut (single (const | mut) ptr U)`, `mut (multiple const ptr U)`, and `mut (link U)` (inside `isolated object`; allows slot-handle rebinding while traversing fields through `mut (link U)` downgrades to `view`) are valid (and disambiguated from local closure types `view (P) -> R` via `->` lookahead), auto-dereferencing cleanly on member access and method calls.
- **`local object` and `local struct` composite views**: Composite declarations prefixed with `local` (`local object Slice<T>`, `local object MutSlice<T>`) may store `view` / `mut` fields and other `local` composite fields. Type annotations write `local TypeName` (e.g., `local Slice<Int>`, `let win: local MutSlice<Int>`). Ordinary non-`local` `object`s, `isolated object`s, `struct`s, and `union`s cannot store `local` views or `view`/`mut` fields.
- **Non-escape invariants & closures**: Any `view` / `mut` borrow, `local` composite value, or internal `link T` handle cannot be assigned to globals, stored in fields of non-`local` types, captured by escaping closures, or transferred across `std.threads.launch` (standalone `link T`). Inside an `isolated object`, a non-escaping local closure passed immediately as a call argument (`view (...) -> R`) may capture `link T` read-only (placing a Read lock on `self`). `invocation f(args...)` cannot capture `link T` and inherits borrow locks for any local borrows it captures, keeping them active for the lifetime of the `invocation` binding. Inside methods, `self` is a local receiver; inside `init` and `deinit`, `self` has temporary local mutable access.
- **Copyability is orthogonal to locality**: A `local` composite whose fields are copyable (such as `Slice<T>` or `StringSlice`, which contain only `view` and scalar fields) can be copied freely within its lexical scope. Any `local` composite containing a `mut` borrow (such as `MutSlice<T>`) is **non-copyable** to preserve exclusive write access.
- **Declaration-local `@lifetime(...)` provenance**: Functions and methods returning a local view tie the returned view's lifetime directly to input parameter provenance using `@lifetime(...)`:
  - **Method defaults**: On `object`, `local object`, `isolated object`, and `union` declarations, non-mutating methods returning a local view default implicitly to `@lifetime(self)`; `mutating fn` methods returning a local view default implicitly to `@lifetime(mut self)`. Returning a mutable local view requires `@lifetime(mut ...)` or `@lifetime(copy ...)` on a mutable local source.
  - **`isolated object` view returns & `single const ptr` access**: Methods on `isolated object` (both `public` and `isolated`) integrate with `@lifetime(...)` (`self`, `mut self`, `copy ...`, `immortal`), placing Read (`@lifetime(self)`) or Exclusive (`@lifetime(mut self)`) borrow locks on the `isolated object` in the caller. A `single const ptr` to an `isolated object` enforces transitive read-only access (allowing only non-mutating `public fn` calls, including `@lifetime(self)` view returns, and reading `public let` fields). Returning a borrow/slice/view derived through an internal `link T` handle or field from a `public` method on `isolated object` is rejected even with `@lifetime(...)` (revisiting returning views/slices/iterators from inside an `isolated object` to external callers is deferred to a future extension; inside `isolated` methods and `where` helpers, borrows derived from `link T` are permitted).
  - **Zero borrows on `synchronized object`**: No method on a `synchronized object` — neither `public` nor `isolated` — may declare `@lifetime(...)` or return `view T`, `mut T`, or any local composite type (such as `local Slice<T>` or `local MutSlice<T>`). Monitor locks release on return and do not compose with lexical borrow locks.
  - **Free functions**: Must explicitly declare `@lifetime(...)` listing every parameter from which the returned view may originate, unless `@lifetime(immortal)` applies.
  - **`@lifetime(immortal)`**: Permits returning a read-only local view backed solely by an empty view (`__bufEmpty`, `emptySlice<T>()`, `emptyStringSlice()`), a string literal, an immutable top-level `let` global without `single mut ptr`, or another `@lifetime(immortal)` call, without locking any caller argument. Forbidden on mutable return types and local / `var`-global sources.
  - **Two-component `@lifetime(copy source)` provenance**: Every local value tracks two components—**`inherited`** (ancestor containers and intermediate outer mutable sources, locked under the result's required access mode and checked at return/assignment scope boundaries) and **`cursorLock`** (co-existence locks on immediate mutable sources while both the source and derived borrow remain alive):
    - **Immutable source -> Read-only result**: No `cursorLock`; `inherited` carries **Read** locks. (Immutable source -> Mutable result is a compile-time error.)
    - **Mutable source -> Read-only result** (e.g., `ms.slice(...)`, `ms.tryAt(...)`, `ms.splitAt(...)`): Places a **Read `cursorLock`** on `source` (permitting concurrent reads of `ms` while blocking writes until the derived view exits scope) and **Read** locks on `inherited`.
    - **Mutable source -> Mutable result** (e.g., `ms.mutSlice(...)`, `ms.atMut(...)`, `ms.splitAtMut(...)`): Places an **Exclusive `cursorLock`** on `source` (skipped on direct self-narrowing `ms := ms.mutSlice(...)`) and **Exclusive** locks on `inherited`.
    - **Single upward-transfer boundary & mixed-field callee guard**: Function `return` (checked against `@lifetime(...)`) is the single upward-transfer boundary. When a `return` destroys a function-local source, its own lock and `cursorLock` drop cleanly while `inherited` (including surviving outer intermediate views and root containers) transfers outward in full. Inside any callable marked `@lifetime(copy source)`, every returned borrow must trace strictly to `source`'s local fields (or bare `source` itself), rejecting attempts to return borrows of owned/non-local fields of `source`.
  - **Universal `self` / `mut` escape guard**: Outside `fn init(...)`, assigning into a field of `self` (`self.val := rhs`) or into a `mut`/parameter destination (`p.first := rhs`) is permitted only when every root in `rhs`'s provenance is already a subset of the destination's provenance (or immortal, such as `None`). Storing external `local` or `<local? T>` borrows into `self` or another parameter is a compile-time error.
  - **Multi-parameter union & transitivity**: `@lifetime(a, b)` unions provenance from both parameters so the caller keeps both locked; derived views propagate provenance transitively back to their intermediate mutable views (`MutSlice`) and root containers (`nums`), and `for view` / `for mut` loops permit early provenanced returns under `@lifetime(...)`.

```lila
@lifetime(a, b)
fn pickSlice(a: view Array<Int>, b: view Array<Int>, useFirst: Bool) -> local Slice<Int> {
    if useFirst {
        return a.asSlice()
    }
    return b.asSlice()
}
```

### Converting Between Pointer Types

Ownership-transferring conversions use `take`:

| From | To | Allowed? |
|---|---|---|
| `single mut ptr T` | `single const ptr T` | Yes, with `take` (write access is given up permanently) |
| `single const ptr T` | `single mut ptr T` | No: deeply immutable cannot become mutable |
| `single const ptr T` | `multiple const ptr T` | Yes, with `take` when `T: Frozen` |
| `single mut ptr T` | `multiple const ptr T` | Yes, with `take` when `T: Frozen` (the value is frozen) |
| `Optional<single mut ptr T>` | `Optional<single const ptr T>` | Yes, with destructive `take` or expected-type `Some(take p)` |
| `multiple const ptr T` | `single (const \| mut) ptr T` | No: other owners may still exist |
| `single (const \| mut) ptr T` / `multiple const ptr T` | `view T` | Yes: temporary read-only borrow, no `take` |
| `single mut ptr T` | `mut T` | Yes, with `mut <place>` |
| `single mut ptr U` | `link U` | Yes, with `take` (when `U: Escapable & NoDeinit`, inside `isolated object` `mutating fn` / `init` / `deinit`) |
| `single const ptr T` | `link T` | No: read-only unique pointer cannot become mutable `link` |
| `link T` | `view T` | Yes: temporary read-only borrow inside `isolated object` |
| `link T` | `mut T` | Yes, with `mut <place>` inside `mutating fn` / `init` / `deinit` (passed by reference; single-lock-root exclusivity) |
| `sync mut ptr T` | `sync const ptr T` | Yes: implicit one-way downgrade, no `take` (atomic refcount copy) |
| `sync const ptr T` | `sync mut ptr T` | No: read-only monitor handle cannot upgrade to mutable |
| `sync (const \| mut) ptr T` | `view T` / `mut T` | No: `sync (const \| mut) ptr` cannot be borrowed directly |

```lila
let p: single mut ptr Person := Person(name: "Ann", age: 30)
let shared: multiple const ptr Person := take p   // p is frozen & shared (Person: Frozen); p is moved
```

### Which Types May Sit Behind Which Pointers

| Type behind the pointer | `single mut ptr` | `single const ptr` | `multiple const ptr` | `link T` (inside `isolated object`) | `sync (const \| mut) ptr` |
|---|---|---|---|---|---|
| `Frozen` value types (primitives, `String`, `Array<T: Frozen>`, `struct`/`object`/`union`/tuple with no `deinit` and deeply immutable fields) | Yes | Yes | Yes | Yes | No (`T` must be `synchronized object`) |
| `single const ptr U` / `single mut ptr U` (external heap ownership, `U: Escapable`) | Yes | Yes | **No** (`single` is `!Copyable` and not `Frozen`) | **Yes iff `U: Escapable & NoDeinit`** (standard heap; freed on node reclaim / teardown; no reachable `sync` ptr) | No |
| `struct` / `object` with `deinit`, or containing `single` ptr to `deinit` type | Yes | Yes | **No** (`T: Frozen` required) | **No** (`T: NoDeinit` required) | No |
| `isolated object` (with or without `deinit`) | Yes (`single`) | Yes (`single`) | **No** (`isolated object` is not `Frozen`) | **No** (nested `isolated object` behind `link` is disallowed) | No |
| `Array<sync (const \| mut) ptr C>`, `FixedArray<sync (const \| mut) ptr C, N>`, `Optional<sync (const \| mut) ptr C>`, `Result<sync (const \| mut) ptr C, E>` | **Yes** | **No** (no reachable `sync (const \| mut) ptr` behind `single const ptr`) | **No** (`sync (const \| mut) ptr` is not `Frozen`) | **No** (`sync` pointers are forbidden anywhere reachable behind `link T`) | No |
| `Invocation<R>`, `LiThreadHandle<R>` | Yes (`single`) | Yes (`single`) | **No** | **No** (not `NoDeinit`) | No |
| `synchronized object` | **No** | **No** | **No** | **No** | **Yes** (exclusive handle form) |
| `!Escapable` types (`view U`, `mut U`, `local` composites, `Optional<view U>`) | **No** (`U: Escapable` required) | **No** (`U: Escapable` required) | **No** (`T: Frozen` required) | **No** (`T: Escapable & NoDeinit` required) | No |
| `Void` | No | No | No | No | No |

### Non-Copyable Values

A value is **non-copyable** (`!Copyable`) if it has a `deinit`, holds a `single (const | mut) ptr` or `mut` borrow, is a resource handle (`Invocation<R>`, `LiThreadHandle<R>`, channel endpoint), is a bare `isolated object` or `synchronized object`, or contains a non-copyable value (such as `local object MutSlice<T>` or `local object MutSliceIter<T>`). Non-copyable values cannot be duplicated by assignment, by passing them as ordinary value arguments, by element extraction from collections (`get`, `a[i]`, `for..in`), or as operands of custom operators. To move a value across functions or store it in movable slots, heap-allocate it behind `single (const | mut) ptr T` (or `Optional<single (const | mut) ptr T>`) and transfer via `take`. A collection (`__Buffer<T>`, `Array<T>`, `FixedArray<T, N>`) of non-copyable elements is itself non-copyable. Note that `Copyable` is strictly orthogonal to `Escapable` (`view Int` and `local Slice<T>` are `!Escapable & Copyable`; `single const ptr Int` is `Escapable & !Copyable`).

### Exclusivity & Lexical Borrow Locks

LILA enforces exclusivity both within individual call expressions and across the lexical lifetime of any bound `view`, `mut`, or `local` slice:

- **Within-call exclusivity**: A mutable access (`mut x`, a `mutating` method receiver, a `mut` argument, or a `var` mutable view parameter) may not overlap any other access to the same variable or to a path inside it. For example, `arr.appendAll(arr)`, `box.appendFrom(box.items)`, and `merge(mut a, a)` are compile-time errors.
- **Method receiver vs. arguments**: A mutating method call checks its receiver against its arguments: arguments rooted at `self` may not overlap the data the method modifies.
- **Mutable globals & `@sideEffects(Globals)` / `Globals.Write`**: A mutable global may not be passed as a read-only borrowed parameter (or receiver) into a call whose effects include `@sideEffects(Globals.Write)` or `@sideEffects(Globals)` (calls with only `@sideEffects(Globals.Read)` are allowed), and may not be passed as a `mut` argument (or `mutating` receiver) into a call with any `Globals` effect (`Globals`, `Globals.Read`, or `Globals.Write`).
- **Lexical borrow locks**: Binding a `view`, `mut`, or `local` slice returned under `@lifetime(...)` (or via direct `let v: view T := ...` / `let m: mut T := mut ...`) locks its root provenance for the remainder of the binding's lexical scope:
  - **Read lock** (e.g., `let v: view T := x`, `let win := nums.slice(1, 3)`, `nums[1..<3]`, `nums.at(0)`, `let ss := asSlice(s)`, `for view item in c`, or a read-only borrow `match` arm): multiple concurrent reads and additional read-only views are allowed, while any mutation (`nums.add(4)`), `mutSlice`, `atMut`, `splitAtMut`, or ownership transfer (`take`) is rejected.
  - **Exclusive lock** (e.g., `let m: mut Data := mut x`, `let win := nums.mutSlice(1, 3)`, `nums.atMut(0)`, `let p := nums.splitAtMut(2)`, or `for mut item in c`): direct reads and mutations on the locked root fail while the exclusive borrow is in scope (access proceeds solely through the exclusive borrow or a nested reborrow).
  - **Field-path-disjoint exclusivity & sibling-disjoint lock groups**: Accessing distinct non-overlapping fields of a `local struct` or tuple (such as `pair.0` and `pair.1`) in the same call or alongside recursive sub-splits is allowed, while overlapping paths remain rejected. Bindings destructured from one disjoint split (`let (var left, var right) := arr.splitAtMut(mid)` or `for mut (a, b) in pairs`, including nested `for mut ((a, b), c)`) form a disjoint sibling lock group sharing the backing root's lock: sibling bindings do not conflict with each other, while the root container stays locked until all siblings leave scope. Tuples are also included in within-tuple-literal exclusivity: `(arr.atMut(0), arr.atMut(1))` and `(arr.at(0), arr.atMut(0))` are rejected, while `(arr.at(0), arr.at(1))` and disjoint paths `(take self.a, take self.b)` are allowed.
  - **Mutable globals with active borrow locks**: While any mutable `var` global holds an active Read borrow lock, calling functions whose effective side effects include `Globals.Write` (or parent `Globals`) fails, while `@sideEffects(Globals.Read)`, `@sideEffects(Outside)`, `@sideEffects(Pure)`, and `@sideEffects(Contained)` calls remain allowed. While a mutable `var` global holds an active Exclusive borrow lock, any call with `Globals`, `Globals.Read`, or `Globals.Write` fails (while `@sideEffects(Outside)`, `@sideEffects(Contained)`, and `@sideEffects(Pure)` remain allowed).
- **Single lock root for `isolated object` / `link T`**: Because internal `link T` nodes may alias and form cycles within an `isolated object`, `self`'s internal isolation domain acts as one lock root for `view`/`mut` borrows of `link T`: multiple `view` borrows from `self` in the same call (`compare(n1, n2)`) are allowed, one `mut` borrow from `self` (`edit(mut n1)`) in a `mutating fn` is allowed, while two `mut` borrows or a `mut` + `view` borrow from `self` in the same call (`bad(mut n1, mut n2)`, `bad(mut n1, n2)`) are rejected. Passing `link T` (or `Optional<link T>`) arguments directly into an `isolated` method on `self` (`self.linkNodes(self.head, self.tail)`) is permitted; overlapping `view` / `mut` borrows alongside `self` remain rejected. Reading a `link` field through a `view T` or `mut T` borrow downgrades to `view` (and read-locks a `mut T` root for the derived `view`'s scope).
- Any number of simultaneous **read-only** accesses to the same data (`sum(xs, xs)`) are always allowed.

---

## 6. Typespecs & Generics

LILA uses **typespecs** as a unified, compile-time-only mechanism for describing behavioral requirements, operator requirements, type categories, and semantic capabilities. Typespecs do **not** create runtime interface objects or dynamic dispatch; generic code is verified parametrically at declaration time and monomorphized statically at compile time.

### Behavioral Typespecs
A behavioral typespec uses `= object { ... }` to specify required associated types, public fields (`let` / `var`), public methods (`[mutating] fn`), and public operators (`operator`):

```lila
typespec Container = object {
    fn count() -> Int
    fn isEmpty() -> Bool
}

typespec Describable = object {
    fn describe() -> String
}
```

- Inside a behavioral typespec, `Self` refers to the conforming type.
- Requirements in a typespec cannot be marked `private`, field requirements cannot specify `:=` default values, and method/operator requirements cannot specify `{ ... }` bodies or `init`.
- Typespec requirements are satisfied by `public` members of a conforming type. A `var` field requirement requires a `var` field, while a `let` field requirement is satisfied by either `let` or `var`. A non-`mutating` method requirement requires a non-`mutating` method, while a `mutating` method requirement is satisfied by either `mutating` or non-`mutating`.
- **Effect-Agnostic Requirements & Explicit Contracts**: An unannotated method or operator requirement in a behavioral typespec is **effect-agnostic**: it imposes no effect or purity constraint at `implements` time, allowing implementors with any valid effect set (`@sideEffects(Pure)`, `@sideEffects(Contained)`, `Outside`, `Globals`, etc.) to conform. During generic declaration checking, calls to effect-agnostic requirements are deferred; because generics are statically monomorphized, all soundness checks (enclosing `@sideEffects`/`@sideEffects(Pure)` bounds, Level 1 pure-read conditions, mutable-global borrow locks, `synchronized object` restrictions, and `comptime`) are enforced at monomorphization against the resolved concrete implementation. An explicit `@sideEffects(Pure)`, `@sideEffects(...)`, or `@forbidSideEffects(...)` requirement remains a hard contract checked both at `implements` time (`implEffects ⊆ reqEffects`, plus `@sideEffects(Pure)` when required) and parametrically inside generic bodies.

### Built-In Typespecs & Built-In Type Conformances
LILA pre-defines nine **sealed**, compiler-derived built-in typespecs: four orthogonal capability typespecs (`Escapable`, `Copyable`, `NoDeinit`, `Frozen`) and five numeric categories:

```text
                NoDeinit
                   ▲
                   │
               Copyable        Escapable
                   ▲               ▲
                   └───────┬───────┘
                           │
                         Frozen
                           ▲
                           │
                         Number
                      ┌────┴────┐
                   Integer  FloatingPoint
                  ┌───┴───┐
             SignedInt UnsignedInt
```

| Built-In Typespec | Meaning / Membership |
|---|---|
| `Escapable` | Compiler-derived capability satisfied by types that may escape their declaring lexical scope (`!isLocal(T)`). Implicitly carried by every unannotated generic type parameter `<T>` and every associated type requirement. Orthogonal to both `NoDeinit` and `Copyable`. |
| `Copyable` | Compiler-derived capability satisfied by types that may be copied implicitly without violating unique ownership, exclusivity, or `deinit` (`Copyable => NoDeinit`). Includes primitives, `view U`, `local Slice<T>`, `local SliceIter<T>`, `local StringSlice`, `multiple const ptr U`, `sync (const \| mut) ptr C`, `link U`, and plain/local closures; excludes `single (const \| mut) ptr`, `mut U`, `MutSlice<T>`, `MutSliceIter<T>`, `deinit` types, bare `isolated object` / `synchronized object`, `Invocation`, `LiThreadHandle`, and channel endpoints. |
| `NoDeinit` | Compiler-derived capability satisfied by types that run no custom `deinit` or deterministic resource teardown on drop (strictly decoupled from escapability). `view U`, `mut U`, `Slice<T>`, `MutSlice<T>`, `SliceIter<T>`, `MutSliceIter<T>`, `StringSlice`, `sync (const \| mut) ptr C`, and `link U` all satisfy `NoDeinit` regardless of `T`; `single (const \| mut) ptr U` satisfies `NoDeinit` iff `U: NoDeinit`; `Invocation<R>`, `LiThreadHandle<R>`, channel endpoints, and types declaring `deinit` (such as `Guard<view Int>`) do not satisfy `NoDeinit`. |
| `Frozen` | Compiler-derived capability satisfied by deeply immutable, copyable, escapable, thread-safe types (`Frozen => Escapable & Copyable & NoDeinit`). Permits primitives, `String`, `Range`/`ClosedRange`, `Array`/`FixedArray`/`Optional`/`Result` of `Frozen` (`Void` in `Result<Void, E>` acts as `Frozen`), `multiple const ptr U`, non-ambient plain function types (`@sideEffects(Pure)` / `@sideEffects(Contained)`), and deeply immutable copyable value composites; excludes `single (const \| mut) ptr`, `link T`, `sync (const \| mut) ptr`, `local`, `isolated object`, `synchronized object`, `Invocation`, `LiThreadHandle`, channel handles, and effectful/owned/local closures. |
| `SignedInt` | `Int8 \| Int16 \| Int32 \| Int64` |
| `UnsignedInt` | `UInt8 \| UInt16 \| UInt32 \| UInt64` |
| `Integer` | `SignedInt \| UnsignedInt` |
| `FloatingPoint` | `Float32 \| Float64` |
| `Number` | `Integer \| FloatingPoint` |

Built-in sealed typespecs cannot be redefined or listed in a user `implements` clause, are verified statically at compile time, and erase completely during monomorphization. User typespec definitions may compose them freely with `&` and behavioral typespecs (e.g., `typespec Key = Escapable & Copyable & Equatable & Hashable`, `typespec Storable = Escapable & NoDeinit`). Implication rules: `Copyable => NoDeinit`, `Frozen => Escapable & Copyable & NoDeinit`, and `Number => Frozen`.

LILA also pre-defines three **behavioral** typespecs (which cannot be redefined, and may be implemented inline by user-defined types; their requirements are unannotated and therefore **effect-agnostic**):

| Built-In Typespec | Required Members |
|---|---|
| `Equatable` | `operator ==(a: Self, b: Self) -> Bool`, `operator !=(a: Self, b: Self) -> Bool` |
| `Comparable` | `fn compare(other: Self) -> Int` |
| `Hashable` | `fn hash() -> UInt64` |

Built-in value types (`Int8`–`Int64`, `UInt8`–`UInt64`, `Float32`, `Float64`, `String`, `Bool`) retain `@sideEffects(Pure)` implementations of `==`, `!=`, `compare`, and `hash`, so `@sideEffects(Pure)` generic callers (such as `@sideEffects(Pure) fn min<T: Comparable>(a: T, b: T) -> T`) continue to pass at monomorphization. Built-in value types are a special case whose implementations and conformances are provided directly by the compiler and runtime:

| Built-In Types | Compiler-Registered Conformances |
|---|---|
| `Int8`, `Int16`, `Int32`, `Int64` (`Int`) | `Equatable`, `Comparable`, `Hashable`, `SignedInt`, `Integer`, `Number` |
| `UInt8`, `UInt16`, `UInt32`, `UInt64` | `Equatable`, `Comparable`, `Hashable`, `UnsignedInt`, `Integer`, `Number` |
| `Float32`, `Float64` (`Float`) | `Equatable`, `Comparable`, `Hashable`, `FloatingPoint`, `Number` |
| `String`, `Bool` | `Equatable`, `Comparable`, `Hashable` |

Built-in value types expose `.compare(other: Self) -> Int` (returning `-1`, `0`, or `1`, with `false < true` for `Bool`) and `.hash() -> UInt64` directly at compile time and runtime. This central compiler registration applies only to built-in types and is not an extension mechanism available to user code.

### Hierarchical Composition (`&`, `|`) & Transitive Conformance
Typespecs compose using intersection (`&`, higher precedence), union (`|`, lower precedence), and parentheses `( ... )`:
- **Intersection (`A & B`)**: A type must satisfy both `A` and `B`. Behavioral refinements can also be composed inline: `typespec RichContainer = Container & object { fn clear() }`. When both typespecs declare the same method or operator requirement, an explicit effect contract (`@sideEffects(Pure)`, `@sideEffects(...)`, or `@forbidSideEffects(...)`) takes precedence over an effect-agnostic requirement, and two explicit contracts combine by intersection (`reqA ∩ reqB`, requiring `@sideEffects(Pure)` if either specifies `@sideEffects(Pure)`). Generic parameters can combine constraints directly:
  ```lila
  fn process<T: Container & Comparable>(value: T) -> Int {
      return value.count()
  }
  ```
- **Union Typespecs (`A | B`)**: A type satisfies either `A` or `B`. Union typespecs cannot be implemented directly via `implements`; types implement one of the constituent typespecs. For shared requirements, if either branch is effect-agnostic the combined requirement is effect-agnostic; if both are explicit their allowed effect sets union (`reqA ∪ reqB`, `@sideEffects(Pure)` only if both are `@sideEffects(Pure)`). *(Note: union typespecs `A | B` are compile-time constraint compositions, distinct from algebraic `union` value types in Section 8.)*
- **Transitive Conformance**: If `Sequence = Container & Iterable`, any type implementing `Sequence` automatically satisfies `Container` and `Iterable` without re-declaring them. Similarly, `SignedInt` implies `Integer`, `Integer` and `FloatingPoint` imply `Number`, and `Number` implies `Equatable`, `Comparable`, and `Hashable`.

### Semantic / Marker Typespecs
A typespec with no `= ...` body defines a semantic / marker typespec representing a programmer-declared property that the compiler does not infer structurally:

```lila
typespec ThreadSafe
typespec Serializable
```

Marker typespecs are nominal: two distinct marker typespecs are never equivalent, and conformance must be declared explicitly.

### Complete Type Declarations & Explicit Conformance (`implements`)
Every user-defined type in LILA must have its complete definition in one place. Its declaration defines all fields, methods, operators, associated types, and typespec conformances together:

```lila
object UserId implements Comparable, Hashable {
    public let value: UInt64

    public fn compare(other: UserId) -> Int {
        if self.value < other.value { return -1 }
        if self.value > other.value { return 1 }
        return 0
    }

    public fn hash() -> UInt64 {
        return self.value
    }
}
```

- **No External Extensions or Retroactive Conformances**: LILA does not support external type extensions, extension methods, or retroactive conformances. Another module or declaration cannot add methods, operators, fields, associated types, or typespec conformances to an existing type, or override existing implementations.
- **No Structural Duck Typing**: Structural similarity alone never establishes conformance to a behavioral or marker typespec. Omitting `implements` prevents a type from satisfying the corresponding generic constraint even if all methods or built-in operators match structurally.
- **Conformance Uniqueness**: A type can conform to a given typespec only once: duplicate conformances—including transitive duplicates where one typespec equals or implies the other (such as implementing both `Sequence` and `Container` when `Sequence = Container & Iterable`)—are compile-time errors. Implementing two independent typespecs that both refine a common ancestor (diamond refinement, e.g., `A = Base & X` and `B = Base & Y`) is permitted.
- **Helps isolation checking**: Requiring all methods and conformances to reside inside a type's single declaration establishes a clear, complete boundary for LILA's isolation model so that external code cannot introduce unanticipated access to a type's internal state. 

### Sealed Typespecs (`sealed typespec`)
`sealed typespec` restricts which types may implement a typespec. Use `for TypeA, TypeB` to specify an explicit allow-list of base type names (including built-in types or generic type base names):
```lila
sealed typespec KernelHandle for DeviceHandle, PipeHandle = object {
    fn close()
}
```
A `sealed typespec` without `for` allows no user implementations.

### Generics & Type Inference
Functions, `object`s, `struct`s, `union`s, `typespec`s, and parameterized `alias`es can declare generic parameters `<T, U: Constraint>`:

```lila
fn calculate<T: Number>(a: T, b: T) -> T {
    return a + b
}

typespec IndexedContainer<T> = object {
    fn get(index: Int) -> T
}
```

- **Explicit & Inferred Type Arguments**: Type arguments can be passed explicitly (`calculate<Int32>(a, b)`, `CompareBox<Int32>(42)`) or inferred from argument types, expected return/assignment types (`let b: CompareBox<Int32> := CompareBox(42)`), and constrained type parameters (`<E, C: IndexedContainer<E>>`).
- **Parametric Body Checking & Monomorphization**: Generic bodies are statically checked at declaration time against their parameter constraints, and specialized at compile time into concrete monomorphized code with zero runtime overhead. For generic `object`s with `isolated` fields of type parameter `T`, concrete `multiple const ptr`, `sync mut ptr`, and `local` violations are rejected at declaration time, unconstrained `T` is checked provisionally, and full isolation and copyability rules are enforced when each concrete instantiation is monomorphized.
- **Locality-Polymorphic Generics (`<local? T>`)**:
  - **Implicit `Escapable` default (`<T>`)**: Every unannotated generic type parameter `<T>` implicitly carries the bound `T: Escapable` (without implying `Copyable` or `NoDeinit`). Passing `view T`, `mut T`, `local Slice<T>`, or `Optional<view T>` to `<T>` is a compile-time error. Associated type requirements in typespecs remain implicitly `Escapable`.
  - **Opt-in `<local? T>`**: Non-recursive `union`s, `struct`s, `object`s, `fn`s, `typespec`s, and parameterized aliases may mark type parameters `<local? T>` (preceding any `comptime` parameters), suppressing implicit `Escapable` and accepting both `Escapable` and `!Escapable` instantiations. Explicit `view T` or `mut T` on a bare `<local? T>` type parameter is rejected, and user-defined `<local? T>` types still reject `sync (const | mut) ptr T`.
  - **Valid and contradictory bounds on `<local? T>`**: `<local? T: NoDeinit>`, `<local? T: Copyable>`, and behavioral/marker typespecs that do not imply `Escapable` (e.g., `<local? T: Equatable>`) are valid. Any constraint on `<local? T>` that equals or transitively implies `Escapable`—including `Escapable`, `Frozen`, `Number`, `Integer`, `SignedInt`, `UnsignedInt`, `FloatingPoint`, or any user typespec refining `Escapable`—is rejected at declaration time with a diagnostic instructing the user to remove `local?`. Any union participating in a direct or mutual recursion cycle (even through `struct` or `object` fields) cannot declare `<local? T>` and cannot be instantiated with any `local` payload—guaranteeing all local unions stay strictly stack-allocated without boxing.
  - **Parametric checking & borrow-only reborrowing**: Inside `<local? T>`, values of type `T` are checked conservatively (cannot escape to globals, escapable `<U>`, non-local non-polymorphic fields, or escaping closures), and callables whose return type depends on `<local? T>` must declare `@lifetime(...)`. Calling a constructor (`Some(elem)`) or `<local? T>` value parameter (`pick(m1, m2, flag)`) with a borrow-only mutable local variable (`mut U` or `local MutSlice<U>`, with no `deinit` or `single ptr`) requires no call-site `mut` marker and passes the value under an **Exclusive** `cursorLock` for the resulting scope.
  - **Conditionally local storage & `deinit`**: Types declared without `local` keep their outer spelling (`Optional<view Int>`, `Pair<local Slice<Int>, Int>`). Any concrete instantiation with `isLocal(Type) == true` uses stack-compatible inline value storage (never boxed/heap-allocated behind `single`, `multiple`, or `sync` pointers). Generic types with `deinit` run `deinit` deterministically at scope exit while their borrow locks remain active, releasing locks immediately after `deinit` completes. `var` bindings are allowed on conditionally local structs and unions (such as `var opt: Optional<view Int> := None`).
- **Compile-Time Generic Parameters (`comptime`)**: Generic parameter lists may include compile-time constants (`comptime N: Int`, `String`, `Bool`, or fixed-width integers) and compile-time non-generic function parameters (`comptime cmp: (T, T) -> Bool`). Compile-time parameters must follow all type parameters, cannot be inferred from value arguments, and must be supplied explicitly when instantiating.
- **Typespec Effect, Purity & `@lifetime` Sub-Contracting Contracts**: Behavioral `typespec` method and operator requirements may include `@sideEffects(...)`, `@sideEffects(Pure)`, and `@lifetime(...)` annotations (unannotated user-defined requirements default to `@sideEffects(Outside)`). Implementations must be at least as restrictive for effects/purity (`implEffects ⊆ reqEffects`, and `@sideEffects(Pure)` when required) and satisfy a sub-contract that is equal or more permissive for lifetimes: `@lifetime(immortal)` satisfies any requirement; `@lifetime(copy self)` satisfies `@lifetime(self)` and `@lifetime(mut self)`; `@lifetime(self)` satisfies `@lifetime(mut self)` when the return type is read-only (`containsMutableLocal == false`).

### Associated Types
Behavioral typespecs can declare associated types (`type Name` or `type Name: Constraint`) that conforming types bind via `type Name = ConcreteType`:

```lila
typespec Iterable = object {
    type Element: Number
    fn first() -> Element
}

fn firstDouble<C: Iterable>(c: C) -> C.Element {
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

Both built-in types (via built-in operators and compiler-registered conformances such as `Equatable`) and user-defined `object`s (via `operator` declarations) can satisfy operator requirements.

---

## 7. First-Class Functions & Closures

Named functions and closures are first-class values. A function type is written `[@sideEffects(...) | @forbidSideEffects(...)] (P1, P2) -> R` (`() -> Int`, `(Int) -> Void`, `@sideEffects(Pure) (Int) -> Int`, `@sideEffects(Contained) (Int) -> Int`, `@sideEffects(IO.Console) (String) -> Void`, `@forbidSideEffects(Globals.Write) (Int) -> Bool`); parameter names are not part of the type, and `->` is right-associative (`() -> (Int) -> Int`). `@forbidSideEffects(...)` lowers directly to the subtracted `SideEffectSet` (e.g., `@forbidSideEffects(Globals.Write)` lowers to and prints canonically as `@sideEffects(Outside, Concurrency, Blocking, Globals.Read)`). When omitted, a function type defaults to `@forbidSideEffects(Globals)` (`Outside, Concurrency, Blocking`) (equivalently `@forbidSideEffects(Globals)`).

```lila
alias IntOperation = (Int, Int) -> Int

fn add(a: Int, b: Int) -> Int { return a + b }
fn apply(op: IntOperation, a: Int, b: Int) -> Int { return op(a, b) }
fn getOperation() -> IntOperation { return add }

struct Holder<T> {
    value: T
}

fn main() {
    var op: IntOperation := add      // no call, no allocation
    println(op(1, 2))
    println(apply(add, 3, 4))
    println(getOperation()(5, 6))    // calling a function-valued expression

    let h := Holder<(Int, Int) -> Int>(value: add)
    println(h.value(7, 8))
}
```

- **Closure Syntax & Explicit Captures**: Anonymous closures (`fn [captures...] (params...) -> R = expr` or `{ ... }`) and named local closures (`fn name [captures...] (...) ...`) omit `[]` when non-capturing (`fn (x) = x + 1`; empty `[]` is a syntax error). All captures of enclosing parameters, locals, and `self` must be listed explicitly in `[...]`: value/read-only path captures (`[x]`, `[cfg.scale]`, `[alias := cfg.limit]`), `multiple const ptr` / `view` shares, ownership transfers of `single (const | mut) ptr` variables via `[take ptrVar]`, or destructive extraction via `[take optVar]` on `Optional<single (const | mut) ptr T>`.
- **Closure Categories via Existing Pointer Types**:
  - Non-capturing closures and `@sideEffects(Pure)` closures capturing copyable values / `multiple const ptr` have ordinary copyable function type (`@sideEffects(...) (P...) -> R`).
  - Non-pure capturing closures (including default `@forbidSideEffects(Globals)` and `@sideEffects(Contained)`) and `@sideEffects(Pure)` closures capturing a `single (const | mut) ptr` have `single const ptr (...) -> R` ownership (`take` to transfer, borrowable as `view`).
  - Strictly local closures capturing `!Escapable` values (such as `view U`, `local Slice<U>`, or `Optional<view U>`) have `view (...) -> R`, require all captures to satisfy **`Copyable & NoDeinit`** (rejecting `mut U`, `local MutSlice<T>`, `Guard<view Int>`, and combining local/link captures with `[take p]`), and cannot escape their call site (local access cannot be returned, stored, or captured beyond the call).
- **v1 Inference, Effect Limits & Statement `where`**: v1 closures support `@sideEffects(Pure)`, `@sideEffects(Contained)`, and any `Outside`/`Concurrency`/`Blocking`-subset `@sideEffects(...)` (while rejecting `Globals`, `Globals.Read`, and `Globals.Write`). All captured values must satisfy `NoDeinit` (uniformly permitting `view U`, `local Slice<U>`, and `Optional<view U>` without special-case exemptions while rejecting `deinit` types, `Guard<view Int>`, `Invocation`, and `LiThreadHandle`). Local closures passed directly to function arguments (including `std.collections` `map`/`filter`/`fold` or `withSlice`/`withMutSlice` via statement-level `where` or inline arguments) allow `Outside`, `Concurrency`, and `Blocking` effects in their body and infer parameter types, return type, `@sideEffects(Pure)` (when effect-free and purity-compliant), `@sideEffects(Contained)`, or their narrowed `usedEffects` set from context; standalone closures default to `@forbidSideEffects(Globals)` (`Outside, Concurrency, Blocking`) when unannotated, require explicit parameter types, and require `-> ReturnType` on `= expr` bodies. Capturing `!NoDeinit` types, `synchronized object` / `sync (const | mut) ptr` (or containers holding `sync (const | mut) ptr`), `isolated` fields, `mut` borrows, bare non-copyable composites, mutating captured value copies, `take` on captured `single` pointers inside the body, and using closures with `invocation` / `std.threads.launch` are disallowed in v1 (`Specifications/CLOSURES.md`).
- **Representation & Lifetime**: Named functions and copyable closures act as value-typed function references (equality `==`/`!=`, printing `print`/`println`, and uninstantiated generic function values remain unsupported). Nested non-capturing `fn` declarations inside function bodies should live in function-level `where` clauses (warned under `moderate` and `laborious` profiles). See [Specifications/CLOSURES.md](../Specifications/CLOSURES.md).

---

## 8. Union Types & Pattern Matching

Tagged unions declare explicit variants with zero, one, or multiple named associated fields, optional `implements` clauses, optional generic parameters, and optional read-only methods, private helpers, associated type bindings, and custom operators inside a `{ ... }` member block:

```lila
union ParseError =
    | UnexpectedToken(token: String, line: Int32)
    | EmptyInput
    | OutOfBounds {
    public fn isEOF() -> Bool {
        match self {
            EmptyInput => return true
            _ => return false
        }
    }
}

union Result<local? T, local? E> =
    | Ok(value: T)
    | Err(error: E)

union List<T> =
    | Empty
    | Node(value: T, next: List<T>)
```

- **Construction**: Variants can be constructed unqualified (`Ok(42)`, `EmptyInput`, `UnexpectedToken(line: 12, token: ";")`) when unambiguous or guided by expected type, or qualified (`Result.Ok(42)`, `Result<Int, String>.Ok(42)`, `List<Int>.Empty`). Variant constructors accept all-labeled arguments (in any order) or all-positional arguments (in field declaration order). Variant construction produces two-component provenance equal to the union of its local arguments' provenance (with empty/immortal provenance for variants carrying no local arguments such as `None`, `Err("msg")`, or `Ok()`).
- **Recursive & Mutually Recursive Unions**: Self-referential and mutually recursive unions (including generic unions and recursion passing through `struct`/`object` fields) are supported directly without manual `Box` or `indirect` wrappers; recursive indirection is managed automatically while preserving value semantics. Any union participating in direct or mutual recursion is escapable-only (`<local? T>` and local payloads are rejected before lowering so local unions are always stack-allocated).
- **Union Methods & Operators**: A `union` may optionally declare `fn` methods (with read-only `self`), `associated` type bindings (`type Assoc = Type`), and `operator`s (`==`, `+`, unary `-`, etc.) inside `{ ... }` after its variants. Unions remain immutable algebraic values: `mutating fn`, stored `let`/`var` fields, `init`, `deinit`, `isolated`, and method names colliding with variant names are rejected.
- **Pattern Matching (`match` Statements)**:
  `match` is strictly a statement (`match res { ... }`)—mirroring `if`—with arms separated by newlines, `;`, or `,`. Because `match` never produces a value expression, it uses purely lexical push/pop scopes for arm borrow locks; to return a local view from a `match`, use explicit `return` inside each arm of a `@lifetime(...)`-governed function or `where` helper. Patterns support variants (`Variant(bindings...)`), `var` binding prefixes (`Some(var ms)`), zero-field variants (`EmptyInput`), qualified patterns (`Result.Ok(v)`), nested union patterns (`Node(head, Node(second, _))`), literal subpatterns (`Int`, `Bool`, `String`, such as `Some(0)` or `Some(true)`), wildcards (`_`), and optional boolean guards (`pattern if cond => ...`):
  ```lila
  fn describeResult(res: Result<List<Int>, ParseError>) -> String {
      match res {
          Ok(Empty) => return "empty list"
          Ok(Node(head, _)) if head > 0 => return "positive head"
          Ok(Node(_, _)) => return "non-positive head"
          Result.Err(UnexpectedToken(tok, 0)) => return "bad token at line 0: " ++ tok
          Result.Err(UnexpectedToken(tok, _)) => return "bad token: " ++ tok
          _ => {
              println("other error")
              return "other error"
          }
      }
  }
  ```
  - Subpatterns bind variant fields **positionally** in declaration order; individual fields can be ignored with `_` or matched against integer, boolean, or string literals.
  - **Tuple patterns**: A tuple scrutinee `match pair { (a, b) => ... }` and nested tuple patterns inside union payloads (`Ok((a, b))`) accept any valid sub-pattern per element slot (literals, union variants, wildcards, nested tuples, bindings/`var`). Product exhaustiveness is checked over every element domain (e.g., `(Some(_), Some(_))`, `(Some(_), None)`, and `(None, _)` exhaust `(Optional<A>, Optional<B>)`; open domains such as `Int`/`String` require a wildcard or binding), guarded arms do not contribute to coverage, and arms subsumed by earlier unguarded arms are unreachable errors. Tuple `match` supports the same three payload modes as unions: consuming rvalue tuple matches test all tags/literals before moving any element, forbid `if` guards on move-bound non-copyable arms, and immediately drop `_`-discarded non-copyable elements in reverse positional order upon entering the arm; read-only borrow matches on named ownership/`deinit` tuples, `view`/const scrutinees, or copyable read-only local tuples place a Read lock and bind view borrows (forbidding `var` bindings and permitting guards); exclusive reborrow matches on direct bindings, `mut` borrows, or borrow-only mutable local tuples (`(mut Int, Int)`, `(local MutSlice<Int>, Int)`) place an Exclusive lock across guard and arm, allow `var` bindings on mutable `var`/`mut`/rvalue scrutinees (rejected on immutable `let`), and reject nested `match` on the same locked scrutinee.
  - **Three-Category `match` Payload Modes & `var` Pattern Bindings**:
    1. **Addressable ownership/`deinit`-bearing union** (escapable or local, e.g. `Optional<single mut ptr U>` or `Optional<Guard<view Int>>`): **Read-only borrow `match`** binding `view Payload` (nested `mut` downgraded to `view`) under a **Read lock**; `var` pattern forbidden; `if` guards allowed; original scrutinee runs `deinit` once at its scope exit.
    2. **`take opt` or fresh rvalue ownership/`deinit`-bearing union**: **Consuming `match`** moving payload into arm (`Some(g)` or `Some(var g)`); `if` guards rejected on move-bound arms; moved local `deinit` payloads run `deinit` once at arm exit while inherited locks stay active.
    3. **Read-only `view` / `const` / read-only `self` scrutinee on borrow-only mutable local payload** (e.g. `view Optional<mut U>`, `view Optional<local MutSlice<U>>`, `view Pair<...>` projection): **Read-only borrow `match` (deeply downgraded)** binding `view U` / read-only `view` under a **Read lock**; `var` pattern forbidden; `if` guards allowed.
    4. **Direct binding (`let`/`var`), `mut` borrow, or rvalue of borrow-only mutable local payload** (`Optional<mut U>`, `Optional<local MutSlice<U>>`): **Exclusive reborrow `match`** binding `mut U` (or `local MutSlice<U>`, or mutable `var ms` when scrutinee is a `var` binding, `mut` borrow, or rvalue—rejected on immutable `let` scrutinees) under an **Exclusive lock** covering arm and guard; `if` guards allowed; nested `match` on the same scrutinee is rejected while locked.
    5. **Copyable read-only local payload** (`Optional<view U>`, `Optional<local Slice<U>>`): **Read-only borrow `match`** binding `view U` / `local Slice<U>` under a **Read lock**; `var` pattern forbidden on immutable `let` / `view` scrutinees; `if` guards allowed.
    - Matching a temporary (`match arr.tryAtMut(0) { ... }`) locks its root only for the `match` statement and releases locks unconditionally at the closing `}` (upward transfer occurs only via explicit `return`). Likewise, `for [var] item in iter` lowers over `while true { match __it.next() { Some([var] item) => { ... } None => { break } } }` across all three payload categories with pure-read `if` guards available in manual `match it.next()` loops.
  - Boolean guards (`pattern if cond => ...`) require a `Bool` condition, may reference variables bound by that arm's pattern, and enforce the unified Snapshot-First Pure-Read Condition rules (forbidding `take`, `mut` arguments, `mutating fn` calls, `Globals.Write` / `Globals` calls, all monitor-locking calls on external `sync (const | mut) ptr T`, `sync (const | mut) ptr T` argument/capture passing, and higher-order callbacks on containers holding `sync (const | mut) ptr T`, while permitting lock-free `public let` field reads and non-mutating `self.<method>()` calls inside a `synchronized object`'s own method). Because guards may evaluate to `false` at runtime, guarded arms are excluded from coverage during static exhaustiveness checking.
  - Each arm (`pattern [if guard] => body`) accepts either a braced `{ ... }` block of zero or more statements (a lexical scope with no implicit trailing value-expression semantics) or a single non-block statement (such as `return expr`, `break`, `continue`, an assignment, a variable declaration, a call statement such as `panic("empty")`, or nested control flow). An exhaustive `match` statement satisfies definite return if and only if every arm diverges (`return`, `panic`, `__trap`, `compileError`, or an infinite loop).
  - In nested patterns, an identifier matching a variant name of the expected union is treated as a variant pattern (so omitting `(...)` on a variant that carries fields produces an arity mismatch error rather than binding a variable). An unqualified pattern identifier that is ambiguous between a visible declaration and a union variant is a compile-time ambiguity error instead of being resolved to one of them.
  - Pattern bindings are normally **immutable** (`let`) and scoped to their matching branch; `var <ident>` (valid only directly before a binding identifier inside a variant subpattern) is an explicit opt-in exception permitted only in consuming matches or exclusive reborrow matches over mutable `var`, `mut`, or rvalue scrutinees.
  - Each variable name can be bound **at most once** within the same pattern arm (reusing a binding name in the same arm is a compile-time error).
  - Wildcard `_` at the top level of an arm matches all remaining uncovered variants; nested `_` matches any value for that field.
  - `break` and `continue` inside a `match` arm target the innermost enclosing loop (`while` or `for`).
- **Exhaustiveness & Reachability**: The compiler rejects non-exhaustive matches (reporting missing variants, including boolean literal coverage and all missing nested subpatterns such as `Some(Ok)` and `Some(Err)`) and unreachable/duplicate branches at compile time.
- **Operations & Printing**: Copyable read-only local unions (`Optional<view T>`, `Optional<local Slice<T>>`) support structural equality (`==`, `!=`, comparing `view T` by pointed-to value equality) iff the payload type supports equality; non-copyable local unions (`Optional<mut T>`, `Optional<local MutSlice<T>>`, `Result<mut T, E>`) reject built-in `==`/`!=`. Both copyable and borrow-only local unions support `print`/`println` whenever payloads are printable.
- **Built-In Prelude Unions, `try` & Method Availability**: `Optional<local? T>` (`| Some(value: T) | None`) and `Result<local? T, local? E>` (`| Ok(value: T) | Err(error: E)`) are built-in locality-polymorphic generic unions available everywhere without imports (cannot be redefined). Built-in method availability and `try` are gated per payload locality:
  - `Optional<local? T>`: `Some(...)`, `None`, `match`, `isSome()`, and `isNone()` are always available; `unwrapOr`, `unwrapOrElse`, `expect`, `orElse`, and `filter` require `T: Escapable & Copyable` (use `match` for `!Escapable` or `!Copyable` payloads). Destructive `take` remains strictly restricted to mutable `Optional<single (const | mut) ptr T>` places.
  - `Result<local? T, local? E>`: `Ok(...)`, `Err(...)`, `match`, `isOk()`, and `isErr()` are always available; `unwrapOr`, `expect`, and `ok` require `T: Escapable & Copyable`; `err` requires `E: Escapable & Copyable`; **`unwrapOrElse` requires both `T: Escapable & Copyable` and `E: Escapable & Copyable`**; `Result<Void, local? E>` exposes `Ok()`, `Err(...)`, `match`, `isOk()`, `isErr()`, and `err()` (when `E: Escapable & Copyable`).
  - **`try` on local `Result`**: Using the `try` error-propagation operator on any `Result<T, E>` (or inside a function returning a `Result<T, E>`) where `isLocal(T)` or `isLocal(E)` is a compile-time error; use `match` instead.
  - `std.optional.{isSome, isNone}` and `std.result.{isOk, isErr}` free functions are also locality-polymorphic (`<local? ...>`).

---

## 9. Side-Effect & Purity System

LILA verifies memory-safety and ambient side effects statically at compile time via `@sideEffects(...)` and `@forbidSideEffects(...)` annotations. Standalone `@pure` and `@sideEffects(none)` have been **hard-removed** and replaced by `@sideEffects(Pure)` and `@sideEffects(Contained)`. Type-system effect semantics are identical across all `@strictness(...)` levels; `@strictness(...)` governs only missing-annotation, broad-umbrella, and redundancy diagnostics.

### Default Permissions & Exact-Allowlist Rule

| Declaration / Context | Unannotated Default | Notes |
|---|---|---|
| Top-level / nested `fn`, methods on normal / `local` / `isolated` `object`, `union` methods | `@forbidSideEffects(Globals)` (`Outside, Concurrency, Blocking`) | Forbids `Globals`; permits `Outside`, `Concurrency`, `Blocking` |
| Normal / `local` / `isolated` `object` / `union` headers | `@forbidSideEffects(Globals)` (`Outside, Concurrency, Blocking`) | Members inherit the type's bound unless explicitly narrowed |
| Behavioral `typespec` method / operator requirements | **Effect-agnostic** (unconstrained) | Checked at monomorphization against concrete implementor; explicit annotations remain hard contracts |
| Function types (`(P) -> R`), `Invocation<R>`, and standalone closures | `@forbidSideEffects(Globals)` (`Outside, Concurrency, Blocking`) | Allows `Outside`, `Concurrency`, `Blocking` while rejecting `Globals` |
| Local argument closures (`map(...)`, `withSlice(...)`, etc.) | Body allows `Outside, Concurrency, Blocking`; infers `@sideEffects(Pure)`, `@sideEffects(Contained)`, or narrowed `usedEffects` | Keeps effect-free callbacks pure while allowing ambient calls when needed |
| `where` helper functions | Inherits enclosing declaration's bound | May explicitly narrow (`@sideEffects(Pure)`, `@sideEffects(Contained)`); cannot widen |
| `synchronized object` | `@sideEffects(Contained)` | Hard ceiling `@forbidSideEffects(Globals, Blocking, Threads, Sync)`; may opt into non-blocking `Outside` or `Channels` effects (e.g. `@sideEffects(IO.Console)`, `@sideEffects(Time)`, `@sideEffects(Channels.Send)`); forbids `Pure`, `Globals`, `Blocking`, `Threads`, and `Sync` |
| Top-level `fn main()` & REPL statements | All effects (`Outside, Concurrency, Blocking, Globals`) | Full permissions by default; explicit `@sideEffects(...)` or `@forbidSideEffects(...)` restricts `main()` |
| `comptime` functions / blocks / expressions | `@sideEffects(Contained)` | Rejects all ambient effects (`Outside`, `Concurrency`, `Blocking`, `Globals`) |

An explicit `@sideEffects(...)` annotation replaces the default completely (it never merges with the default): e.g., `@sideEffects(Time)` forbids `IO.Console`, and `@sideEffects(Globals.Read)` forbids `Outside`, `Concurrency`, `Blocking`, and `Globals.Write`.

### Forbidden-Effect Ceilings (`@forbidSideEffects(...)`) & Unified Rules
`@forbidSideEffects(E1, E2, ...)` defines an allowed effect set by subtracting the listed ambient categories from the full effect universe (`SideEffectSet.all - {E1, E2, ...}` while always preserving the internal `localMutation` bit):
- `@forbidSideEffects(Globals)` is equivalent to `@sideEffects(Outside, Concurrency, Blocking)`.
- `@forbidSideEffects(Globals.Write)` is equivalent to `@sideEffects(Outside, Concurrency, Blocking, Globals.Read)`.
- Diagnostics and pretty-printed types display the canonical `@sideEffects(...)` form.

**Allowed positions** (contract and upper-bound ceiling positions):
- Behavioral `typespec` method and operator requirements.
- First-class function types / callback parameters (e.g., `cb: @forbidSideEffects(Globals.Write) (Int) -> Bool`, `view @forbidSideEffects(Globals.Write) (Int) -> Bool`).
- `Invocation<R>` type annotations (e.g., `single const ptr @forbidSideEffects(Globals) Invocation<Int>`).
- Type declaration headers (`object`, `local object`, `isolated object`, `synchronized object`, and `union`). On `synchronized object`, the lowered allowed set must exclude `Globals`, `Blocking`, `Threads`, and `Sync` (e.g., `@forbidSideEffects(Globals, Blocking, Threads, Sync)` is valid; `@forbidSideEffects(Globals, Blocking)` or `@forbidSideEffects(Time)` is rejected).
- Top-level entry `fn main()` (whole-program architectural ceiling).

**Forbidden positions**: Ordinary concrete `fn` declarations (including non-entry/nested/module `fn main()` and `comptime fn`), `where` helpers, object/union methods, `init`, `deinit`, object/union operators, and closures. Concrete bodies use allowlist `@sideEffects(...)`.

**Validation & redundancy**: `@forbidSideEffects(...)` and `@sideEffects(...)` are mutually exclusive. Empty `@forbidSideEffects()`, `@forbidSideEffects(Pure)`, `@forbidSideEffects(Contained)`, and `@forbidSideEffects(none)` are parse errors. Subtracting all ambient domains (e.g., `@forbidSideEffects(Outside, Concurrency, Blocking, Globals)`) lowers cleanly to `@sideEffects(Contained)` and emits a `[redundantSideEffects]` warning under `moderate` and `laborious` suggesting `@sideEffects(Contained)`. Duplicates and subsumed children inside `@forbidSideEffects(...)` likewise emit `[redundantSideEffects]` warnings in `moderate` and `laborious` (silent in `easy`).

LILA's built-in effect restrictions share this exact forbidden-effect mask model:

| Language Rule / Context | Equivalent Forbidden-Effect Mask |
|---|---|
| Unannotated `fn`, `object`, `union`, closures, function types, `Invocation<R>` | `@forbidSideEffects(Globals)` |
| Level 1 pure-read conditions (`if` / `else if`, `match` guards, `and`/`or` RHS) | `@forbidSideEffects(Globals.Write, Sync)` (unannotated helpers allowed when no `sync` ptr is passed) |
| Active mutable-global Read (`view`) borrow lock | `@forbidSideEffects(Globals.Write)` |
| Active mutable-global Exclusive (`mut`) borrow lock | `@forbidSideEffects(Globals)` |
| `synchronized object` ceiling (validates header & members) | `@forbidSideEffects(Globals, Blocking, Threads, Sync)` |
| `std.threads.launch` invocation parameter | `@forbidSideEffects(Globals)` |

### Effect Lattice & 4-Domain Hierarchy
Side effects are represented as a 15-bit `SideEffectSet` (`UInt16`), with bit 0 reserved for the internal `localMutation` bit so that `Pure` is `0`, `Contained` is `{localMutation}`, and every ambient effect implicitly includes `localMutation`, collapsing purity and effect subtyping into a single `actual ⊆ allowed` check.

**Bottom Two Tiers (No Ambient Effects)**:
- **`Pure`** (`@sideEffects(Pure)`, bitmask `0`) — Zero ambient effects and zero caller-visible mutation. Forbids `mut` borrow parameters, `take` parameters, `mutating fn`, mutating `self` or external pointers, and `take` on external `single ptr`. Allows local `var` mutation, local heap allocation + local mutation, read-only access to `mut ptr` fields/targets (provided they are never mutated or taken), direct calls to named `@sideEffects(Contained)` helpers/methods/initializers/operators on purely local targets (no external mutable provenance), and local values satisfying `NoDeinit` or having `@sideEffects(Contained)` `deinit`. Indirect calls (closures, function values, invocations, abstract typespec requirements) remain strict (`actual ⊆ allowed`); relaxing indirect `@sideEffects(Contained)` calls from `@sideEffects(Pure)` is reserved for future investigation. Cannot be combined with `Contained` or any ambient effect.
- **`Contained`** (`@sideEffects(Contained)`, replaces `none`, `{localMutation}`) — No ambient effects (`Outside`, `Concurrency`, `Blocking`, `Globals`), but permits mutating explicit `mut` parameters, `self` (`mutating fn`), `take` parameters, and `single mut ptr` arguments. Cannot be combined with `Pure` or any ambient effect.

**Four Orthogonal Ambient Domains** (all use **flat child spelling** — write `IO.Console`, `Channels.Send`, `Threads`, `Sync.Read`, never `Outside.*` or `Concurrency.*`):
- **`Outside`** — External world only:
  - `IO` (subsumes `IO.Console`, `IO.FileSystem`, `IO.Network`): `std.io` output functions (`print`, `println`, `write`, `writeLine`, `eprint`, `eprintln`, `flush`) require `IO.Console`; `std.io.readLine` requires `IO.Console, Blocking`; all public `std.fs` functions require `IO.FileSystem, Blocking`.
  - `Environment`
  - `Time` (`std.time.monotonicNow` / `unixTimestampMs` require `Time`; `std.time.sleep` requires `Time, Blocking`)
  - `Random`
- **`Concurrency`** — Cross-thread coordination and shared concurrent state:
  - `Channels` (subsumes `Channels.Send`, `Channels.Recv`): `std.channels` constructors require `Channels`, blocking `send`/`recv` also require `Blocking`, and endpoint `isClosed`/non-blocking ops use their granular child effect; `synchronized object` may opt into non-blocking `Channels.Send`/`Channels.Recv` but never `Blocking`.
  - `Threads` (`std.threads.launch` requires `Threads`; `std.threads.join` requires `Threads, Blocking`)
  - `Sync` (subsumes `Sync.Read`, `Sync.Write` — non-mutating vs. mutating method calls on a `sync (const | mut) ptr T` handle; reading a lock-free `public let` `Frozen` field on a monitor and reentrant `self.helper()` calls emit no `Sync` effect)
- **`Blocking`** — Any operation that may park, sleep, or block the current thread/task (composed with `IO.Console` for `readLine`, `IO.FileSystem` for `std.fs.*`, `Time` for `std.time.sleep`, and `Threads` for `std.threads.join`).
- **`Globals`** — Mutable top-level global memory (renamed from `State`; writing `State` / `State.Read` / `State.Write` emits a targeted migration error):
  - `Globals.Read` (reading or read-only borrowing a mutable top-level `var` global, or reading a non-`Frozen` top-level `let` global)
  - `Globals.Write` (whole-variable reassignment `g := expr` on a mutable `var` global when `expr` does not read `g`, or mutating through a non-`Frozen` global; compound read-modify-write ops such as `g.f := v`, `g[i] := v`, `mutating fn` on `g`, `mut g`, `for mut`, and `take g` / `take g.slot` require both `Globals.Read` and `Globals.Write`, canonically formatted as `Globals`)
  - Reading a top-level `let` global is effect-free **only when its type is `Frozen`**; otherwise it requires `Globals.Read`.
  - `Globals` subsumes both `Globals.Read` and `Globals.Write`. `std.threads.launch`, `@sideEffects(Pure)`, `synchronized object`, and `comptime` reject all `Globals` effects.

### Canonical Formatting & Redundancy Rules
All diagnostics, function types, and strictness suggestions format effect sets deterministically: `Pure` (empty) or `Contained` (only `localMutation`); otherwise **`Outside` → `Concurrency` (`Channels`, `Threads`, `Sync`) → `Blocking` → `Globals`**, collapsing complete umbrellas (`IO`, `Outside`, `Channels`, `Sync`, `Concurrency`, `Globals`) when all child bits are set. Combining `Pure` or `Contained` with any other category is a parse error. Overlapping/duplicate lists normalize via set union; under `@strictness(moderate)` and `@strictness(laborious)`, duplicates (including `@sideEffects(Pure, Pure)`, `@sideEffects(Contained, Contained)`, `@sideEffects(Time, Time)`, `@sideEffects(Blocking, Blocking)`) and subsumed children (e.g., `@sideEffects(Outside, IO)`, `@sideEffects(Concurrency, Channels.Send)`, `@sideEffects(Concurrency, Sync)`, `@sideEffects(Globals, Globals.Read)`) emit `[redundantSideEffects]` warnings, whereas complete sibling lists normalize silently.

### Object Effect Bounds & Inheritance
An `object` or `union` declaration specifies an upper bound on effects permitted to its members (`@forbidSideEffects(Globals)` if omitted; `@sideEffects(Contained)` on `synchronized object`):
```lila
@sideEffects(IO.Console, Globals)
object Logger {
    public fn log(msg: String) {        // inherits IO.Console, Globals
        println(msg)
    }
    @sideEffects(IO.Console)
    public fn printOnly(msg: String) {  // restricts further
        println(msg)
    }
    @sideEffects(Pure)
    public fn label() -> String {       // restricts to @sideEffects(Pure)
        return "logger"
    }
}
```
Members that declare an explicit `@sideEffects(...)` outside the object's bound fail at compile time (`[methodExceedsObjectEffects]`).

### `@strictness(...)` Documentation Checks
Under `@strictness(...)`:
- **`easy`**: Unannotated declarations, explicit broad umbrellas, and duplicate/subsumed effect lists produce zero effect-documentation warnings.
- **`moderate`**: Emits `[missingSideEffects]` warnings with exact canonical suggestions (`@sideEffects(Pure)`, `@sideEffects(Contained)`, or minimal ambient set) on unannotated functions and once per unannotated method-bearing `object`/`union` (exempting `where` helpers, single-expression `= expr` functions, members of annotated objects/unions, `synchronized object`, field-only objects, variant-only unions, and `fn main()`), plus `[redundantSideEffects]` warnings on duplicate/subsumed entries.
- **`laborious`**: Promotes `[missingSideEffects]` to a compile error (including single-expression `= expr` functions, while preserving `where`, annotated-parent, `synchronized`, and `fn main()` exemptions), emits `[broadSideEffects]` warnings on explicit `@sideEffects(Outside)` or `@sideEffects(Concurrency)` whose body uses a strictly narrower ambient effect set (suppressing `[broadSideEffects]` on generic declarations/types invoking effect-agnostic typespec requirements as well as on `@forbidSideEffects(...)` headers and `fn main()`), and emits `[redundantSideEffects]` warnings on duplicate/subsumed entries and full-universe `@forbidSideEffects(...)`.
- Explicit `@forbidSideEffects(...)` on a type header counts as an explicit effect annotation (satisfying `[missingSideEffects]` on the header and its unannotated members in `moderate` and `laborious`).
- During parametric strictness analysis, calls to effect-agnostic typespec requirements contribute `Pure` / empty ambient effects to `usedEffects`.

---

## 10. Compile-Time Execution & Read-Only Reflection

LILA executes compile-time code in **Pass 5**, after static type checking and generic monomorphization.

### `comptime` Constructs
- **`comptime fn`**: Functions marked `comptime fn` execute only at compile time, cannot declare runtime side effects or be called/referenced at runtime, and are stripped from the lowered runtime AST.
- **`take comptime` Parameters**: A runtime function or generic function may declare a `take comptime` parameter of type `single const ptr Invocation<R>` (e.g. `fn run<R>(take comptime job: single const ptr Invocation<R>) -> R`). Each call site with a statically unique invocation is specialized at compile time, allowing `comptime { ... }` blocks and `comptime <expr>` inside the function body to inspect the concrete invocation via `reflect.*`. Calling `reflect.invocation` requires the passed `Invocation<R>` variable to have a statically unique origin along the control-flow path.
- **`comptime <expr>`**: Prefix unary expression that evaluates `<expr>` at compile time (returning primitives, `struct`s, `object`s without a custom `fn init`, `union`s, or non-`comptime` function references) and folds the result directly into a constant expression.
- **`comptime { ... }`**: Compile-time block (at top level or inside functions/objects) that executes statements at compile time (e.g., to validate invariants with `compileError`) and is removed before runtime execution.
- **`compileError(msg)`**: Valid only in `comptime` contexts; halts compilation with a user-defined `String` error message if executed.

### Restrictions & Resource Bounds
- Runtime I/O (`print`/`println`), blocking operations (`Blocking`), and reading/writing mutable `var` globals are rejected inside `comptime` contexts (immutable `let` globals, ordinary effect-free functions, and `Debug.println(...)` may be evaluated at compile time).
- Compile-time evaluation enforces a step limit (`100,000` steps) and call recursion depth limit (`128`).
- Reflection descriptor values (`ReflectType`, `ReflectFieldInfo`, `ReflectVariantInfo`, `ReflectParamInfo`) cannot escape a `comptime` context to runtime variables, fields, parameters, or return values.

### Read-Only Reflection (`reflect.*`)
Inside `comptime` contexts (and abstractly inside generic functions or `take comptime` functions, where they evaluate after specialization), `reflect.*` provides read-only inspection. Type handles use the built-in compile-time type `ReflectType` (supporting `==`, `!=`, and `.name() -> String`):

| Call | Return Type / Value |
|---|---|
| `reflect.name(T)` | `String` canonical display name of type `T` |
| `reflect.kind(T)` | `String` (`"struct"`, `"object"`, `"union"`, `"newtype"`, `"tuple"`, `"function"`, `"invocation"`, `"threadHandle"`, or `"primitive"`) |
| `reflect.isStruct(T)`, `reflect.isObject(T)`, `reflect.isIsolated(T)`, `reflect.isSynchronized(T)`, `reflect.isUnion(T)`, `reflect.isNewtype(T)` | `Bool` (`reflect.isIsolated(T)` returns `true` for `isolated object` declarations, while `reflect.isObject(T)` also returns `true` and `reflect.kind(T)` returns `"object"`; distinct from `ReflectFieldInfo.isIsolated()`) |
| `reflect.isPointer(T)`, `reflect.isPointerMutable(T)`, `reflect.isEscapable(T)`, `reflect.isLocal(T)`, `reflect.isCopyable(T)`, `reflect.isNoDeinit(T)`, `reflect.hasDeinit(T)`, `reflect.isFrozen(T)`, `reflect.isConcrete(T)`, `reflect.isVoid(T)`, `reflect.isFunction(T)`, `reflect.isArray(T)`, `reflect.isTuple(T)`, `reflect.isInvocation(T)`, `reflect.isThreadHandle(T)` | `Bool` — every built-in capability typespec maps 1-to-1 to a query: `reflect.isEscapable(T)` (`true` iff `T: Escapable`), `reflect.isLocal(T)` (`!reflect.isEscapable(T)`), `reflect.isCopyable(T)` (`true` iff `T: Copyable`), `reflect.isNoDeinit(T)` (`true` iff `T: NoDeinit`), `reflect.hasDeinit(T)` (`!reflect.isNoDeinit(T)`, strictly meaning user `deinit` or deterministic resource teardown such as `Invocation`/`LiThreadHandle`/channel endpoints), and `reflect.isFrozen(T)` (`true` iff `T: Frozen`). For example, `view Int`, `SliceIter<Int>`, and `Optional<view Int>` report `isEscapable == false`, `isCopyable == true`, `isNoDeinit == true`, `hasDeinit == false`; `Guard<view Int>` reports `isEscapable == false`, `isCopyable == false`, `isNoDeinit == false`, `hasDeinit == true`; `single const ptr Int` reports `isEscapable == true`, `isCopyable == false`, `isNoDeinit == true`, `hasDeinit == false`, `isFrozen == false`. |
| `reflect.tupleArity(T)` / `reflect.tupleElement(T, index: Int)` | `Int` / `ReflectType` (`tupleArity` is a compile-time error if `T` is not a tuple; `tupleElement` is a compile-time error if `T` is not a tuple or `index` is out of bounds; both accept type expressions and `ReflectType` handles, and `reflect.name((A, B))` formats as `(A, B)` using canonical scalar spellings, e.g. `(Int64, String)`) |
| `reflect.pointerAccess(T)` | `ReflectPointerAccess` (`Single`, `Multiple`, `Sync`, `Isolated`, `Local`, `NotAPointer`; `link T` / `multiple mut ptr T` yields `Isolated` and `reflect.isPointerMutable(link T) == true`; `Sync` covers both `sync mut ptr T` and `sync const ptr T`, distinguished by `reflect.isPointerMutable(T)`) |
| `reflect.pointee(T)`, `reflect.elementType(T)`, `reflect.underlyingType(T)` | `ReflectType` inner/element/underlying type handle |
| `reflect.fields(T)` | `Array<ReflectFieldInfo>` (`.name()`, `.typeName()`, `.type() -> ReflectType`, `.isMutable()`, `.isPublic()`, `.isIsolated()`) |
| `reflect.variants(T)` | `Array<ReflectVariantInfo>` (`.name()`, `.fieldCount()`, `.fieldName(i)`, `.fieldType(i)`, `.fieldTypeHandle(i) -> ReflectType`) |
| `reflect.params(f)` / `reflect.args(target)` | `Array<ReflectParamInfo>` (`.name()`, `.typeName()`, `.type() -> ReflectType`, `.access()` returning `"value"`, `"view"`, `"mut"`, `"take"`, `"isolated"`, etc., `.isMutable()`, `.isTransferred()`) |
| `reflect.returnType(target)` | `ReflectType` return type handle of function or `Invocation` |
| `reflect.annotations(target)` | `Array<String>` annotation names |
| `reflect.sideEffects(target)` / `reflect.getFuncSideEffects(f)` / `reflect.getObjSideEffects(T)` | `Array<ReflectSideEffect>` (`Pure \| Contained \| Outside \| IO \| IOConsole \| IOFileSystem \| IONetwork \| Environment \| Time \| Random \| Concurrency \| Channels \| ChannelsSend \| ChannelsRecv \| Threads \| Sync \| SyncRead \| SyncWrite \| Blocking \| Globals \| GlobalsRead \| GlobalsWrite`; returns `[ReflectSideEffect.Pure]` for `@sideEffects(Pure)`, `[ReflectSideEffect.Contained]` for `@sideEffects(Contained)`, otherwise canonically collapsed variants) |
| `reflect.hasAnnotation(target, name)` | `Bool` |
| `reflect.hasSideEffect(target, effect)` | `Bool` (takes `ReflectSideEffect`; hierarchy-aware across all 4 domains: `Outside` covers `IO*`/`Environment`/`Time`/`Random`; `IO` covers `IO*`; `Concurrency` covers `Channels*`/`Threads`/`Sync*`; `Channels` covers `ChannelsSend`/`ChannelsRecv`; `Sync` covers `SyncRead`/`SyncWrite`; `Globals` covers `GlobalsRead`/`GlobalsWrite`; `Pure` satisfies `Pure` and `Contained`; `Contained` matches when no ambient effects are present) |
| `reflect.callerSideEffects()` | `Array<ReflectSideEffect>` permitted in the enclosing caller (`[ReflectSideEffect.Pure]` when `@sideEffects(Pure)`) |
| `reflect.callerPermitsSideEffect(effect)` | `Bool` (takes `ReflectSideEffect`; hierarchy-aware check against the enclosing caller's permissions) |
| `reflect.isPure(target)` | `Bool` |
| `reflect.deinitSideEffects(T)` | `Array<ReflectSideEffect>` (`[Pure]` when `T` declares no `deinit`; effective/deduced `deinit` effects otherwise) |

```lila
struct Config { port: Int32, host: String }

comptime {
    if reflect.fields(Config).count() != 2 {
        compileError("Config must have 2 fields")
    }
}
```

---

## 11. Comments, Whitespace & Scoping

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

### Statement Terminators & Multiline Expressions
- Newlines (`\n`, `\r\n`), semicolons (`;`), and block comments containing a newline (`/* ... */`) serve as statement terminators.
- Inside parentheses `( ... )` and generic angle-bracket lists `< ... >` (as well as after `|` or `&` in typespec expressions), newlines are ignored, allowing multi-line parameter, type-argument, and argument lists.
- Outside parentheses and angle-bracket lists, newlines terminate the statement; to split a binary expression across multiple lines, wrap it in parentheses:
  ```lila
  let total := (
      firstValue +
      secondValue
  )
  ```
- The final statement before a closing `}` or at the end of a file does not require a terminator.

### Lexical Scoping
- Blocks (`{ ... }`), loops, `match` arms, and function/method bodies introduce a new nested scope.
- Inner scopes can **shadow** variables from outer scopes.
- Declaring two variables or parameters with the same name in the same scope raises a compile-time duplicate declaration error.
- Variables declared in inner blocks go out of scope upon block exit; their bindings end and their values are no longer accessible.

---

## 12. Complete Code Examples

### Example 1: Fixed-Width Numerics, Newtypes, and Aliases
```lila
alias UserName = String
newtype Celsius = Float
newtype CustomerID = Int

fn toFahrenheit(temp: Celsius) -> Float {
    return Float(temp) * 1.8 + 32.0
}

alias convertToF = toFahrenheit

fn main() -> Int {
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

    fn init(name: String, age: Int32) {
        self.name := name
        self.age := age
    }

    public fn getAge() -> Int32 {
        return self.age
    }

    public mutating fn haveBirthday() {
        self.age := self.age + 1
    }
}

fn main() {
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

fn addVectors(v1: Vector2D, v2: Vector2D) -> Vector2D {
    return Vector2D(x: v1.x + v2.x, y: v1.y + v2.y)
}

var position: Vector2D := Vector2D(x: 0, y: 0)
let velocity: Vector2D := Vector2D(x: 5, y: 10)

fn main() {
    for step in 1..3 {
        position := addVectors(position, velocity)
    }

    println(position.x) // Prints 15
    println(position.y) // Prints 30
}
```

### Example 4: Typespecs, Generics, Associated Types, Operators, and Built-In Conformances
```lila
typespec Addable = object {
    operator +(a: Self, b: Self) -> Self
}

typespec ValueContainer = object {
    type Element: Number
    fn first() -> Element
}

object Vec2 implements Addable {
    private var x: Int32
    private var y: Int32

    public fn init(x: Int32, y: Int32) {
        self.x := x
        self.y := y
    }

    public fn sumComponents() -> Int32 {
        return self.x + self.y
    }

    public operator +(a: Self, b: Self) -> Self {
        return Vec2(a.x + b.x, a.y + b.y)
    }
}

object ValueBox<T: Number> implements ValueContainer {
    type Element = T
    public let val: T
    public fn first() -> T { return self.val }
}

object UserId implements Comparable, Hashable {
    public let value: UInt64

    public fn compare(other: UserId) -> Int {
        if self.value < other.value { return -1 }
        if self.value > other.value { return 1 }
        return 0
    }

    public fn hash() -> UInt64 {
        return self.value
    }
}

fn combine<T: Addable>(a: T, b: T) -> T {
    return a + b
}

fn maxVal<T: Comparable>(a: T, b: T) -> T {
    if a.compare(b) >= 0 {
        return a
    }
    return b
}

fn extract<C: ValueContainer>(c: C) -> C.Element {
    return c.first()
}

fn main() {
    let sumVec := combine(Vec2(1, 2), Vec2(3, 4))
    println(sumVec.sumComponents()) // Prints 10

    let bigger: UInt32 := maxVal(UInt32(10), UInt32(25))
    println(bigger) // Prints 25

    let maxId := maxVal(UserId(value: 10), UserId(value: 42))
    println(maxId.value) // Prints 42
    println(maxId.hash())

    let box := ValueBox<Int32>(val: 77)
    println(extract(box)) // Prints 77
}
```

---

## 13. Invocations & Concurrency (`invocation`, `LiThreads`)

LILA provides built-in deferred call invocations (`invocation`, `Invocation<R>`, `execute`) and task-backed structured concurrency via the `LiThreads` standard library module (`LiThreads.launch`, `LiThreads.join`, or `launch` / `join` after `open LiThreads`):

### Invocations (`invocation`, `Invocation<R>`, `execute`)
- **`invocation f(args...)`**: Evaluates `args...` eagerly left-to-right (before any `take` ownership transfer commits) and packages `f` with its bound arguments into a single-use `single const ptr Invocation<R>` value.
  - Passing `isolated` fields or isolated object state into an `invocation` is rejected at compile time. Targeting a nested local function that is captured by another nested function is also rejected at compile time (call it directly or hoist it to module scope).
  - Capturing `view` arguments taints the invocation so it cannot escape the local scope.
  - If an `Invocation<R>` is dropped without being consumed by `execute` or `std.threads.launch`, its captured owned resources are deterministically cleaned up (`deinit`) in reverse argument order.
- **Effect Annotations on `Invocation<R>`**: Effect annotations (`@sideEffects(...)` or `@forbidSideEffects(...)`) attach directly to `Invocation<R>` (never to pointer modifiers):
  - `single const ptr @sideEffects(Pure) Invocation<Int>`
  - `single const ptr @sideEffects(IO.Console) Invocation<Void>`
  - `single const ptr @forbidSideEffects(Globals) Invocation<Int>`
  - Unannotated `Invocation<R>` defaults to `@forbidSideEffects(Globals)` (`Outside, Concurrency, Blocking`).
  - Subtyping permits passing a narrower-effect invocation (e.g., `@sideEffects(Pure)` or `@sideEffects(Contained)`) where a wider `@sideEffects(...)` invocation is expected.
  - `multiple const ptr Invocation<R>` is rejected (an invocation is single-use and must have exactly one owner), and `Invocation<R>` cannot be compared with `==` or printed.
- **`execute(take inv)`**: Consumes a `single const ptr Invocation<R>`, runs the bound call on the current thread, requires the caller's permitted `@sideEffects` to cover the invocation's effects, and returns `R`.

### Launching & Joining Threads (`std.threads.launch`, `LiThreadHandle<R>`, `std.threads.join`)
- **`@sideEffects(Threads) public fn launch<R>(take comptime function: single const ptr @forbidSideEffects(Globals) Invocation<R>) -> single const ptr LiThreadHandle<R>`**: Consumes a `single const ptr @forbidSideEffects(Globals) Invocation<R>` and runs it concurrently, returning a unique `single const ptr LiThreadHandle<R>`. Requires `Threads`.
  - **Globals & Transferability**: The `@forbidSideEffects(Globals)` parameter type rejects `Globals`, `Globals.Read`, and `Globals.Write` invocations during normal type checking (`Outside`, `Concurrency`, and `Blocking` remain allowed). Compile-time `comptime` reflection checks in `std.threads` enforce cross-thread transferability (`view`/`mut`/`local` arguments, `Invocation` / `LiThreadHandle` values, bare `isolated object` values, standalone `ReflectPointerAccess.Isolated` (`link T`) handles, and any `struct`/`object`/`union`/`Array`/`newtype`/tuple containing non-transferable members are rejected—tuple elements are recursively checked via `reflect.isTuple`, `reflect.tupleArity`, and `reflect.tupleElement` so transferable tuples such as `(Int, single mut ptr A)` or `(Int, sync const ptr C)` are accepted; `single (const | mut) ptr` including `single (const | mut) ptr` to an `isolated object` whose internal `link T` graph is sealed and whose external fields are transferable, `multiple const ptr` of `Frozen`, and `sync (const | mut) ptr` handles transfer cleanly).
  - **Effects**: Callers must be permitted `Threads` and the invocation's side effects (checked via `reflect.callerPermitsSideEffect`).
- **`@sideEffects(Threads, Blocking) std.threads.join(take handle) -> R`**: Consumes a `single const ptr LiThreadHandle<R>`, waits for the launched thread to finish, and returns its result `R`. Requires `Threads, Blocking`.
- **Detachment & Thread Errors**: Dropping an unjoined `LiThreadHandle<R>` detaches the thread cleanly; any owned result produced by a detached thread is cleaned up automatically when the thread completes. An unhandled runtime error in a worker thread fails the program with a `threadError` identifying the worker thread (`LiThread-N`).

```lila
struct WorkItem {
    value: Int
    deinit { println("cleaned") }
}

@sideEffects(Contained) fn process(take item: single const ptr WorkItem) -> Int {
    return item.value * 2
}

fn main() {
    let item: single const ptr WorkItem := WorkItem(value: 21)
    let handle := std.threads.launch(invocation process(take item))
    let result := std.threads.join(take handle)
    println(result) // Prints 42
}
```

### Synchronized Objects (`synchronized object` and `sync (const | mut) ptr T`)
A `synchronized object` provides shared, heap-allocated mutable state protected by a per-instance reentrant monitor across threads:

- **Declaration & Default Effect Discipline**: Declared with `[ @sideEffects(...) | @forbidSideEffects(...) ] [public | private] synchronized object Name[<T, ...>] [implements ...] { ... }`. Unannotated `synchronized object` headers default to `@sideEffects(Contained)`; explicit opt-in to any non-blocking `Outside` or `Channels` effects (e.g., `@sideEffects(IO.Console)`, `@sideEffects(Time)`, `@sideEffects(Channels.Send)`) or `@forbidSideEffects(...)` whose lowered set excludes `Globals`, `Blocking`, `Threads`, and `Sync` (such as `@forbidSideEffects(Globals, Blocking, Threads, Sync)`) is permitted, while `@sideEffects(Pure)` and any header or method allowing `Globals`, `Blocking`, `Threads`, or `Sync` are rejected.
- **Explicit `sync (const | mut) ptr T` Handle Form**: There is no bare value form for `synchronized object` (except as the pointee of `sync (const | mut) ptr T`, `reflect.*` targets, and `self` inside the object's own methods). Instantiating `Counter()` returns `sync mut ptr Counter` directly, which implicitly downgrades one-way (without `take`) to read-only `sync const ptr Counter` (permitting only non-mutating `public fn` calls and lock-free `public let` reads; upgrading `sync const ptr T -> sync mut ptr T` is always rejected). Inside a `synchronized object`'s own methods, `self` has type `sync mut ptr Self` in `mutating fn` and `sync const ptr Self` in non-mutating `fn`.
- **Containers, Borrowing & Operations**:
  - Forbidden directly or transitively as a field or variant payload of any user-defined `struct`, `union`, `object`, `isolated object`, `local struct`, `local object`, or `synchronized object`.
  - Allowed as type arguments to `Array<T>`, `FixedArray<T, N>`, `Optional<T>`, and `Result<T, E>` (atomic refcounted handle semantics; containers are invariant so `Array<sync mut ptr C>` does not convert to `Array<sync const ptr C>`). Built-in `==`/`!=` and `print`/`println` are rejected on `sync (const | mut) ptr T` and containers holding it. Passing containers holding `sync (const | mut) ptr T` to value parameters copies O(N).
  - Any `view` or `mut` targeting `sync (const | mut) ptr T` or containers holding it, as well as borrow-returning container APIs (`at`, `atMut`, `tryAt`, `tryAtMut`, `slice*`, `mutSlice`, `asSlice`, `asMutSlice`, `splitAt`, `splitAtMut`, `iter`, `iterMut`, `withSlice`, `withMutSlice`, `for view`, `for mut`), are rejected. No method on a `synchronized object` (neither `public` nor `isolated`) may declare `@lifetime(...)` or return `view T`, `mut T`, or any local composite type. Calling mutating methods on `sync mut ptr` rvalues (`counters[i].increment()`, `getCounter().increment()`) is permitted; calling mutating methods on `sync const ptr` bindings or rvalues is rejected.
- **Fields & Members**: `private` is forbidden on both fields and methods; omitted visibility defaults to `isolated` on both fields and methods (`fn init` defaults to `public` and is `public`-only). `public` fields are restricted to `public let` with `T: Frozen` (readable lock-free from any thread without acquiring the monitor). All fields must satisfy `Escapable & NoDeinit` (allowing `NoDeinit` `isolated object` fields whose internal `link` graph is sealed). `deinit`, reachable `sync (const | mut) ptr` fields, reachable `link U` fields (directly or through wrappers such as `Array<link U>` or structs), and `operator` declarations are disallowed.
- **Automatic Synchronization & Deadlock Prevention**: Receivers and arguments evaluate before locking, reentrant `self.method(...)` and `self.isolatedHelper(...)` calls execute without re-locking or deadlocking (and emit no `Sync` effect), contending threads wait asynchronously in FIFO order, and monitors release on every exit path. Calling methods on another synchronized object (`Sync.Read` / `Sync.Write`), blocking operations (`Blocking`), spawning/joining threads (`Threads`), and mutable global accesses (`Globals`) are all enforced uniformly by the monitor's `@forbidSideEffects(Globals, Blocking, Threads, Sync)` ceiling — and `@sideEffects(Contained)` callbacks/invocations are allowed inside monitors. Non-blocking console output (`std.io.print`/`println`, `@sideEffects(IO.Console)`) may be opted into explicitly on a monitor header.

See [Specifications/SYNCHRONIZED_OBJECTS.md](../Specifications/SYNCHRONIZED_OBJECTS.md) and [Specifications/POINTER_MODEL_AND_OWNERSHIP_V2.md](../Specifications/POINTER_MODEL_AND_OWNERSHIP_V2.md).

---

## 14. Declaration-Associated Modules (`where`)

A `where` clause attaches a private, compile-time local module directly to the immediately preceding declaration (`fn`, `comptime fn`, `object` / `local object` / `isolated object` / `synchronized object` header/block, or `object` `init` / `deinit` / methods / operators):

- **Syntax**: Braced `where { ... }` (with `{` on the same line as `where`) or braceless single-declaration `where <decl>`.
- **Permitted Declarations**: `fn`, `comptime fn`, compile-time `let` constants, `struct`, `union`, `object`, `local struct`, `local object`, `newtype`, `alias`, `typespec`/`sealed typespec`, `comptime { ... }`, and module-scoped `open` directives. Mutable `var` declarations, visibility modifiers, nested `module` declarations, and executable statements directly inside `where` are disallowed.
- **Object-Level `where` Clauses**: Any `object`, `local object`, `isolated object`, or `synchronized object` declaration may attach one `where { ... }` / `where <decl>` block. Types and aliases declared in an object's `where` clause may be used in `isolated` fields (all object kinds), `private` fields (`object` / `local object`), `init` / `deinit` / method / operator bodies, and `isolated` method signatures (including `@lifetime(...)` borrows on non-synchronized objects), and are strictly forbidden outside the object, in `public` fields, in `type Assoc = ...` bindings, and in all `public`, `private`, `init`, and `operator` signatures. Inside an `isolated object`, `where` type definitions (`struct`, `union`, `alias`) may contain `link T` (`multiple mut ptr T`), while `where` free functions cannot accept or return `link T` (use `view Node` instead); non-`isolated` `where` clauses forbid `link T` everywhere. Any object declaring a field whose type references a `where`-declared type or `link T` must declare an explicit `fn init` (even if that field has a default initializer), preventing the auto-generated public constructor from exposing a `where`-private or internal `link` type. Object `where` items do not capture `self` or the enclosing object's type/comptime parameters, inherit the enclosing object's `@sideEffects`/`@sideEffects(Pure)` bound, and are checked once without duplicating symbols during generic monomorphization.
- **No Capture & Privacy**: `where` modules do not capture enclosing parameters, local variables, or `self`, and their declarations cannot be referenced outside the enclosing callable or object. Shadowing an outer declaration emits a compile-time warning, while colliding with the enclosing declaration name, its parameter/field/method names, or a visible module name is a compile error.
- **Type Inference & Effects**: Non-generic `where` functions on callables may omit parameter and return types when unambiguously determinable by monomorphic inference, and inherit the enclosing declaration's effective `@sideEffects`/`@sideEffects(Pure)` bound unless narrowed explicitly.

See the complete specification in [Specifications/WHERE_MODULES.md](../Specifications/WHERE_MODULES.md).

---

## 15. What is NOT Yet Implemented

The following features remain outside the current language version:
1. **Local-Polymorphic Generics & Future `isolated object` Extensions**: `Optional<local? T>` / `Optional<view T>`, revisiting returning `@lifetime` slices/iterators/borrows derived through internal `link T` from `public` methods on `isolated object`, nested `isolated object` behind `link T`, and `sync const ptr` inside `isolated object` / `link T`.
2. **Additional Future Pointer & Ownership Extensions**: storing `sync (const | mut) ptr T` in user-defined composites, destructive `take` on `Result` and user-defined unions, `take self` method receivers, `@allocator(arena)`, and `@threadlocal`.
3. **Additional Standard Library Collections & Features**: `Map<K, V>`, `Set<T>`, channels/message passing, manual locking, runtime existential dispatch, packages, value-constrained newtypes, static type members, and `mut` / `deinit` captures in v1 closures.
