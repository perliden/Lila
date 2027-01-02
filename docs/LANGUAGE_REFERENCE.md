# LILA Language Reference

This document describes the syntax, type system, typespecs, generics, ownership and borrowing rules, side-effect system, concurrency primitives, standard library, and runtime semantics implemented in the **LILA** compiler and virtual machine (`LilaVM`).

---

## Table of Contents

1. [Program Structure, Modules & Entry Point](#1-program-structure-modules--entry-point)
2. [Primitive Types, Literals & Conversions](#2-primitive-types-literals--conversions)
3. [Operators, Expressions & Pure-Read Conditions](#3-operators-expressions--pure-read-conditions)
4. [Bindings, Control Flow & Console Output](#4-bindings-control-flow--console-output)
5. [Functions, Closures & `where` Modules](#5-functions-closures--where-modules)
6. [Composite Value Types (`struct`, `object`, `newtype`, `alias`, Tuples)](#6-composite-value-types-struct-object-newtype-alias-tuples)
7. [Algebraic Unions & Pattern Matching](#7-algebraic-unions--pattern-matching)
8. [Pointers, Ownership & `isolated object`](#8-pointers-ownership--isolated-object)
9. [Scoped Borrowing, Local Views & `@lifetime`](#9-scoped-borrowing-local-views--lifetime)
10. [Typespecs & Generics](#10-typespecs--generics)
11. [Side Effects, Purity & `@strictness`](#11-side-effects-purity--strictness)
12. [Concurrency (`invocation`, `std.threads`, `synchronized object`, `std.channels`, `std.parallel`, `std.parallel.pipe`, `std.parallel.batch`)](#12-concurrency-invocation-stdthreads-synchronized-object-stdchannels-stdparallel-stdparallelpipe-stdparallelbatch)
13. [Standard Library & Collections](#13-standard-library--collections)
14. [Compile-Time Execution, Read-Only Reflection & Roadmap](#14-compile-time-execution-read-only-reflection--roadmap)

---

## 1. Program Structure, Modules & Entry Point

### Top-Level Declarations

A LILA source file consists of top-level declarations:

* **Module Directives:** `module` declarations (`module Foo.Bar`, inline `module Name { ... }`), `[public] open` directives (`open std.channels`, `open std.collections as cols`, `open std.string { StringSlice, asSlice }`), and `@strictness(...)` directives. (LILA has no `import` keyword.)
* **Global Variable Declarations:** Global constants (`let`) and global variables (`var`), with optional explicit type annotations and initializer expressions.
* **Newtype Declarations:** Distinct nominal wrapper types (`newtype`) backed by existing escapable types, with optional `implements` clauses.
* **Alias Declarations:** Compile-time type aliases (including instantiated or parameterized generic types), typespec aliases, and function aliases (`alias`).
* **Typespec Declarations:** Compile-time capability, category, and behavioral specifications (`typespec` / `sealed typespec`).
* **Struct Declarations:** Lightweight value record types (`struct` / `local struct`) with public fields, optional `deinit`, optional generic parameters, and optional `implements` clauses.
* **Union Declarations:** Tagged algebraic sum types (`union`) with variants, associated fields, optional read-only methods/operators, optional generic parameters, automatic recursive indirection, and optional `implements` clauses.
* **Object Declarations:** Encapsulated types (`object`, `local object`, `isolated object`, `synchronized object`) with visibility modifiers, fields, constructors, methods, operators, associated type bindings, optional generic parameters, and optional `implements` clauses.
* **Function Declarations:** User-defined subroutines (`fn`), including generic functions, `comptime fn` compile-time functions, and the required entry point `main()`.
* **Compile-Time Blocks:** Compile-time verification and evaluation blocks (`comptime { ... }`).

> [!IMPORTANT]
> **Top-Level Declarations vs. Executable Statements:** Global `let` and `var` declarations (whose initializers may call functions and reference earlier globals) and `comptime { ... }` blocks are permitted at the top level. Standalone runtime executable statements (`if`, `match`, `while`, `for`, `break`, `continue`, `return`, assignments, and bare expression statements such as `println(...)`) are **not** permitted at the top level of a file. All runtime executable code must live inside functions, object methods/initializers/operators, or global variable initializers.

> [!NOTE]
> **Static Checking vs. Runtime Checks:** Before execution, LILA performs compile-time type-checking, typespec verification, ownership/borrow/exclusivity checking, side-effect and purity verification, generic monomorphization, compile-time `comptime` evaluation (including read-only reflection), definite-return analysis, and `match` exhaustiveness/reachability analysis. Typespecs, aliases, newtypes, `comptime` blocks/functions, and generic templates are completely erased, evaluated, or monomorphized before execution—introducing zero runtime polymorphism or dynamic dispatch. Arithmetic integer overflow, numeric conversion overflow, division by zero, and bounds checks are enforced at runtime.

### Entry Point (`fn main`) & Runtime Errors

Execution of a standalone LILA program begins at `fn main()`:

```lila
fn main() -> Int {
    println("Hello, LILA!")
    return 0
}
```

* **Signature:** `main` must not be generic and takes no parameters (`fn main()`).
* **Return Type & Exit Codes:**
  * Omitting the return type or returning `Void` exits with status `0`.
  * Returning `Int32` or `Int` (`Int64`) sets the process exit code (an `Int64` outside `Int32` range triggers a runtime conversion overflow error; POSIX shells observe exit statuses modulo 256).
* **Missing Entry Point:** Failing to define `fn main()` (directly or via a function alias) halts compilation with a missing entry point error.
* **Forward References & Global Initialization:**
  * Type declarations, typespecs, aliases, and `fn` declarations within a scope may be referenced before their textual declaration order (including from global initializers).
  * Global `let` and `var` bindings are checked and initialized strictly in declaration order before `main()` runs. A global initializer may reference earlier globals, not later ones. If a global initializer fails at runtime, execution halts before `main()` runs.
* **Error Reporting:** Parse errors, compile-time errors, and runtime errors print a diagnostic message to `stderr` and terminate standalone execution with exit code `1`. When source text is available, diagnostics carry a `SourceSpan` (`file:line:column:`) pointing at the exact offending expression/statement, declaration header, parameter/field, or type-argument occurrence recorded by the parser (including repeated identical subexpressions, monomorphized generic bodies, stdlib call sites, and VM trap sites), and render canonical user-facing type spellings (never internal/mangled compiler names such as `$__iter_*`, `func#N`, `__op_*`, or `__mono`). Diagnostic spans are stored per error instance, so concurrent compilations and manually constructed equal error values cannot overwrite or inherit another diagnostic's location.

### Interactive Mode (REPL)

In interactive REPL mode (`lila`), statements and expressions execute directly line-by-line without wrapping code in `fn main()`. Non-`Void` top-level expressions print their results automatically. Type declarations, `typespec`, `newtype`, `alias`, generic functions, and variables persist across lines; redeclaring an existing name raises a duplicate declaration error.

### Modules, `open` & `std.prelude`

LILA organizes its standard library under `LilaStandardLibrary/std/` (`std.prelude`, `std.assert`, `std.channels` with `oneshot`/`channel`/`mpsc`/`mpmc`, `std.cmp`, `std.collections`, `std.convert`, `std.env`, `std.fs`, `std.io`, `std.math`, `std.optional`, `std.parallel`, `std.parallel.pipe`, `std.parallel.batch`, `std.path`, `std.random`, `std.ranges`, `std.result`, `std.string`, `std.threads`, `std.time`).

* **Implicit Prelude (`std.prelude`):** Primitive types, `Optional<T>`, `Result<T, E>`, `Debug.println`, `reflect.*`, and core standard-library types and helpers (`Array`, `FixedArray`, `Slice`, `MutSlice`, `Contiguous`, `MutContiguous`, `Iterator`, `SliceIter`, `MutSliceIter`, `emptySlice`, `tryAt`, `tryAtMut`, `iter`, `iterMut`, `MoveSlice`, `takeMove`, `splitAt`, `splitBalanced`, `consumeEachView`, `StringSlice`, `emptyStringSlice`, `Range`, `ClosedRange`, `assert`, `assertEq`, `panic`, `print`, `println`) are automatically available without explicit `open` directives.
* **Modules & `open`:** LILA has no `import` keyword—the compiler discovers `.lila` files from the provided inputs and standard library, merges files sharing the same `module` header, and uses `[public] open Module[.Submodule...] [as Alias | { item [as alias], ... }]` solely to bring exported symbols into unqualified scope (also permitted without `public` inside `where` blocks). Non-prelude modules such as `std.channels`, `std.fs`, and `std.time` are accessed via qualified paths or opened explicitly. See [docs/language/MODULES.md](language/MODULES.md).

### Comments, Whitespace & Lexical Scoping

* **Line Comments:** `//` continues to the end of the line.
* **Nested Block Comments:** `/* ... */` can span multiple lines and nest cleanly (`/* outer /* inner */ outer */`).
* **Statement Terminators & Multiline Expressions:**
  * Newlines (`\n`, `\r\n`), semicolons (`;`), and block comments containing a newline terminate statements.
  * Inside `( ... )`, `< ... >` generic argument lists, and after `|` or `&` in typespec expressions, newlines are ignored.
  * For forward pipelines (`|>`), newlines, line comments (`// ...`), and block comments (`/* ... */`, including nested/multi-line ones) are skipped immediately before `|>` (when `|>` is the next non-trivia token) and immediately after `|>`. Semicolons (`;`) always terminate statements:
    ```lila
    let result := input
        |> trim()
        |> parse()
    ```
  * Wrap multi-line binary expressions in parentheses:
    ```lila
    let total := (
        firstValue +
        secondValue
    )
    ```
  * The final statement before `}` or end-of-file does not require a terminator.
* **Lexical Scoping:** Blocks (`{ ... }`), loops, `match` arms, and function/method bodies introduce nested scopes. Inner scopes may shadow outer bindings; duplicate declarations in the same scope are compile-time errors. Local bindings drop deterministically upon block exit.

---

## 2. Primitive Types, Literals & Conversions

LILA provides platform-independent fixed-width numeric types, strings, booleans, `Void`, composite value types, tuples, first-class function types, pointers, generics, associated type projections, nominal newtypes, and compile-time aliases. There are no platform-dependent native-sized integer types.

### Fixed-Width Numeric Types

#### Signed Integers

| Type | Width | Minimum | Maximum |
| :--- | :--- | :--- | :--- |
| `Int8` | 8 bits | `-128` | `127` |
| `Int16` | 16 bits | `-32,768` | `32,767` |
| `Int32` | 32 bits | `-2,147,483,648` | `2,147,483,647` |
| `Int64` | 64 bits | `-9,223,372,036,854,775,808` | `9,223,372,036,854,775,807` |

* `Int` is a built-in alias for `Int64` (always 64-bit signed).

#### Unsigned Integers

| Type | Width | Minimum | Maximum |
| :--- | :--- | :--- | :--- |
| `UInt8` | 8 bits | `0` | `255` |
| `UInt16` | 16 bits | `0` | `65,535` |
| `UInt32` | 32 bits | `0` | `4,294,967,295` |
| `UInt64` | 64 bits | `0` | `18,446,744,073,709,551,615` |

#### Floating-Point Types

| Type | Width | Format |
| :--- | :--- | :--- |
| `Float32` | 32 bits | IEEE 754 binary32 |
| `Float64` | 64 bits | IEEE 754 binary64 |

* `Float` is a built-in alias for `Float64` (always 64-bit binary64).

### Other Built-In & Composite Types

| Type Syntax | Description | Example |
| :--- | :--- | :--- |
| `String` | UTF-8 string value | `"Hello, world!\n"` |
| `Bool` | Boolean truth value | `true`, `false` |
| `Void` | Unit / no return value | `fn log(s: String) -> Void`, `Result<Void, String>`, `Invocation<Void>` |
| `Self` | Enclosing or conforming type | Inside `typespec`, `object`, `union`, and `implements` |
| `(T1, T2, ...)` | Positional tuple (arity ≥ 2) | `(Int, String)`, `(local MutSlice<Int>, local MutSlice<Int>)` |
| `(P1, P2) -> R` | First-class function type (right-associative) | `(Int, Int) -> Int`, `() -> (Int) -> Void` |
| `<Identifier>` | User-defined type, `newtype`, `alias`, or type parameter | `Point`, `CustomerID` |
| `Name<T1, T2>` | Instantiated generic type or parameterized alias | `Box<Int32>`, `Optional<view Int>`, `Result<Int, String>` |
| `T.Assoc` | Associated type projection | `C.Element`, `Self.Element` |

> [!NOTE]
> **`Void` Restrictions:** `Void` is valid as a function/method return type (including in function types such as `(Int) -> Void`) and as the unit result argument of built-in `Result<Void, local? E>` and `Invocation<Void>`. It cannot be used as the type of a variable, parameter, struct/object/union field, tuple element, `newtype` underlying type, associated type binding, or ordinary generic type argument.

> [!NOTE]
> **Typespecs Are Constraints, Not Value Types:** Typespec names (such as `Number` or `Container`) cannot be used as concrete types (`let x: Number := 1` is a compile-time error). Use a constrained generic type parameter instead: `fn f<T: Number>(x: T)`.

### Literals

* **Integer Literals:**
  * Supported bases: decimal (`42`), binary (`0b1100`, `0B1100`), octal (`0o77`, `0O77`), and hexadecimal (`0xFF`, `0XFF`), with optional interior underscore separators (`1_000_000`, `0xFF_00`).
  * Default to `Int` (`Int64`) when untyped; adopt the destination integer type when typed (`let b: Int8 := -128`, `let c: UInt16 := 500`) or constrained by `T: Integer`, `T: SignedInt`, or `T: UnsignedInt`.
  * Do not implicitly convert to floats (`let f: Float := 1` is a compile-time error; write `1.0` or `Float(1)`).
  * Compile-time range checking rejects out-of-range literals (`let v: UInt8 := 256`, `let u: UInt16 := -1`). Minimum signed literals (`-128`, `-32768`, `-2147483648`, `-9223372036854775808`, `-0x80`) are valid directly.
  * Type suffixes like `100u32` are parse errors.
* **Floating-Point Literals:**
  * Require a decimal point and fractional digits, with optional exponent `[eE][+-]?[0-9]+` (`3.14`, `-0.5`, `1.0e20`).
  * Default to `Float` (`Float64`); adopt `Float32` in a `Float32` context or `T: FloatingPoint`.
* **Generic `T: Number` Note:** Inside a generic body constrained only by `T: Number`, untyped integer/float literals default to concrete `Int64`/`Float64`, and unary `-` on `T: Number` is rejected because `Number` includes unsigned integers. Constrain by `SignedInt` or `FloatingPoint` when generic negation is required.
* **String Literals:** Double-quoted (`"..."`). Supported escapes: `\n`, `\t`, `\r`, `\0`, `\\`, `\"`. Raw line breaks and unknown escape codes are parse errors.
* **Interpolated String Literals (`fmt"..."`):** An opt-in formatting literal written with the non-reserved identifier `fmt` immediately before `"` (zero whitespace; `fmt "..."` and `myfmt"..."` are not interpolation). Plain `"..."` remains 100% literal.
  * Literal segments use the same escapes as plain strings; literal braces are escaped greedily left-to-right (`{{` → `{`, `}}` → `}`), so `fmt"{{{x}}}"` is `{` + interpolation + `}` and `fmt"{{}}"` is `{}`. Unmatched single braces, empty `{}`, `\{`/`\}`, unknown escapes, and raw newlines are parse errors.
  * `{expr}` enters normal LILA expression parsing (nested quotes, labeled arguments, closures, comments, pipelines `|>`, and nested `fmt"..."` are supported; statements remain illegal). A top-level `take` or `mut` in a slot is rejected.
  * `{expr:?}` requests the structural debug representation (bypassing custom formatting), with `String`/`StringSlice`/pointer-to-string values quoted and escaped (`"a\nb\t\"c\\"`). `:?` is the only specifier in v1; `:spec` is a parse error when `spec != ?`, and `: ?` is rejected.
  * `fmt"..."` is illegal in match string-literal pattern positions (even with no slots); use a plain string literal there.
  * A literal-only `fmt"..."` folds to a plain string constant. Formatting is statically dispatched (Formattable custom formatting preferred, structural fallback otherwise) and works in `comptime`, LilaVM, and C codegen.

```lila
let name := "Ada"
let age := 36
let msg := fmt"My name is {name}, I am {age} years old."
let json := fmt"{{\"host\": \"{name}\", \"age\": {age}}}"
let debug := fmt"name={name:?}"                 // name="Ada"
let nested := fmt"Outer {fmt"inner {age}"}"     // Outer inner 36
let brace := fmt"{{{age}}}"                     // {36}
```
* **Boolean Literals:** `true` and `false`.

### Explicit Numeric Conversions & Arithmetic Rules

All conversions between numeric types must be explicit via `TargetType(expr)`. Implicit conversions—even widening—are never allowed, and mixed-type arithmetic or relative comparisons are compile-time errors.

```lila
fn numericDemo() {
    let a: Int32 := 100
    let b: Int64 := Int64(a) + 25        // Explicit widening required
    let ratio: Float := Float(b) / 4.0   // `/` is floating-point only

    let q := -7 div 3                    // -2 (truncates toward zero)
    let r := -7 mod 3                    // -1
    let shifted := Int8(-1) shr 1        // 127 (logical zero-fill right shift)

    println(ratio)
    println(q)
    println(r)
    println(shifted)
}
```

* **Conversion Overflow:**
  * Integer-to-integer and float-to-integer conversions trap with a runtime conversion overflow error if out of range.
  * Float-to-integer truncates toward zero before range checking, except any negative float (`< 0.0`, e.g., `-0.5`) overflows when converting to an unsigned integer (`-0.0` succeeds and yields `0`); `NaN`, `+inf`, and `-inf` always overflow when converting to any integer.
  * `Float32 -> Float64` is always lossless (including `-0.0`, subnormals, `NaN`, `+inf`, and `-inf`).
  * Finite `Float64` values strictly within the IEEE 754 overflow midpoint `±(2 - 2^-24) * 2^127` (`±340282356779733661637539395458142568448.0`) convert to `Float32` using round-to-nearest, ties-to-even; finite values at or beyond the midpoint trap on conversion. Non-finite `Float64` (`NaN`, `+inf`, `-inf`) converts to the matching `Float32` value.
* **Bounded-Generic Numeric Conversions:** Inside generic functions constrained by numeric typespecs (`Number`, `Integer`, `SignedInt`, `UnsignedInt`, `FloatingPoint`), `TargetType(expr)` supports abstract source and/or target types (for example, `fn widen<T: SignedInt>(x: T) -> Int64 = Int64(x)` or `fn cast<From: Number, To: Number>(x: From) -> To = To(x)`).
* **Checked & Saturating Conversions (`std.convert`):**
  * Use `std.convert.tryConvert<From: Number, To: Number>(value)` or typed helpers (`tryInt8`…`tryInt64`, `tryUInt8`…`tryUInt64`, `tryFloat32`, `tryFloat64`, `tryInt`, `tryFloat`) to obtain `Result<To, NumericConversionError>` with exact 1-to-1 parity with trapping `TargetType(expr)`.
  * Use `std.convert.saturatingConvert<From: Integer, To: Integer>(value)` or typed helpers (`saturatingInt8`…`saturatingUInt64`, `saturatingInt`) to clamp out-of-range integers to the destination minimum or maximum. Floating-point types are intentionally excluded from saturating conversions so `NaN` never silently maps to an integer.

```lila
open std.convert { NumericConversionError, tryInt8, tryUInt8, saturatingUInt8 }

@effects(Pure)
fn safeConversions(x: Int, f: Float) -> (Result<Int8, NumericConversionError>, Result<UInt8, NumericConversionError>, UInt8) {
    let checkedInt := tryInt8(x)        // Ok(Int8(x)) or Err(NumericConversionError.OutOfRange)
    let checkedFloat := tryUInt8(f)     // Err(NotANumber) / Err(Infinite) / Err(OutOfRange) / Ok(...)
    let clamped := saturatingUInt8(x)   // -5 -> 0, 300 -> 255
    return (checkedInt, checkedFloat, clamped)
}
```
* **Checked Integer Arithmetic:** All integer `+`, `-`, `*`, `div`, `mod`, and unary `-` are always overflow-checked in every build configuration. Overflow or unsigned underflow traps at runtime; silent wrapping is never permitted.
* **Division (`/` vs. `div` & `mod`):**
  * `/` operates strictly on `Float32` / `Float64` (integers emit a diagnostic directing to `div` and `mod`).
  * `div` performs truncating integer division (`7 div 2 == 3`, `-7 div 3 == -2`).
  * `mod` returns the matching remainder (`-7 mod 3 == -1`, `7 mod -3 == 1`).
* **Bitwise Operations (`bitAnd`, `bitOr`, `bitXor`, `bitNot`, `shl`, `shr`):**
  * Integer types only; operate on fixed-width two's complement (signed) or unsigned bit patterns without arithmetic overflow.
  * Both `shl` and `shr` fill vacated bits with `0` (logical shift, even for negative signed integers).
  * The shift amount must share the left operand's integer type and lie in `0..<bitWidth` (otherwise runtime error, or compile-time error in `comptime`).
* **IEEE 754 Floats & Division by Zero:**
  * Floating-point `+`, `-`, `*`, and unary `-` follow IEEE 754 (`inf`/`-inf`/`nan`, not overflow-checked).
  * **Intentional Language Rule:** Dividing by zero (`0`, `0.0`, `-0.0`) traps with a runtime division-by-zero error for **both** integer (`div`, `mod`) and floating-point (`/`) division.

---

## 3. Operators, Expressions & Pure-Read Conditions

### Precedence Table (Highest to Lowest)

| Level | Operators | Associativity | Description | Type Rules |
| :--- | :--- | :--- | :--- | :--- |
| 1. Primary & Postfix | `(expr)`, literals, `(e1, e2)`, `[e1, e2]`, identifiers, `self`, `f(...)`, `f<T>(...)`, `T(...)`, `p.x`, `t.0`, `p.m(...)`, `a[i]`, `expr(...)` | Left (postfix chaining) | Grouping, literals, tuples, arrays, calls, conversions, member/tuple/method/subscript access | — |
| 2. Prefix & Unary | `-`, `not`, `bitNot`, `take`, `mut`, `comptime`, `invocation`, `try` | Right | Arithmetic negation, Boolean NOT, bitwise NOT, ownership move, mutable borrow argument, compile-time eval, deferred invocation, `Result` error propagation | `-SignedInt -> SignedInt`, `-Float -> Float`, `not Bool -> Bool`, `bitNot Integer -> Integer`, `try Result<T, E> -> T`, or custom unary operator |
| 3. Multiplicative | `*`, `/`, `div`, `mod` | Left | Multiply, float divide, integer divide, integer remainder | `N * N -> N`, `F / F -> F`, `I div I -> I`, `I mod I -> I`, or custom operator |
| 4. Additive & Concat | `+`, `-`, `++` | Left | Add, subtract, string concatenation | `N + N -> N`, `N - N -> N`, `String ++ String -> String`, or custom operator |
| 5. Shift | `shl`, `shr` | Left | Logical left/right bit shift (zero-fill) | `I shl I -> I`, `I shr I -> I`, or custom operator |
| 6. Bitwise AND | `bitAnd` | Left | Fixed-width bitwise AND | `I bitAnd I -> I`, or custom operator |
| 7. Bitwise XOR | `bitXor` | Left | Fixed-width bitwise XOR | `I bitXor I -> I`, or custom operator |
| 8. Bitwise OR | `bitOr` | Left | Fixed-width bitwise OR | `I bitOr I -> I`, or custom operator |
| 9. Range | `..`, `..<` | Non-associative | Closed (`[start, end]`) and half-open (`[start, end)`) integer ranges | `I .. I -> ClosedRange<I>`, `I ..< I -> Range<I>` (same `Integer` type `I`) |
| 10. Forward Pipe | `\|>` | Left | Threads LHS into argument 0 of RHS call AST | Desugars to RHS call; requires explicit call `(...)` |
| 11. Comparison | `==`, `!=`, `<`, `<=`, `>`, `>=` | Non-associative | Equality and relative ordering | `T == T -> Bool`, `T != T -> Bool`, `N [rel] N -> Bool`, or custom operator (any non-`Void` return type) |
| 12. Boolean AND | `and` | Left | Short-circuiting conjunction (Pure-Read RHS) | `Bool and Bool -> Bool` |
| 13. Boolean XOR | `xor` | Left | Eager exclusive OR | `Bool xor Bool -> Bool` |
| 14. Boolean OR | `or` | Left | Short-circuiting disjunction (Pure-Read RHS) | `Bool or Bool -> Bool` |

### Forward Pipe Operator (`|>`)

The forward pipe operator `|>` desugars directly into standard call AST nodes during parsing, inserting the left-hand expression as the **first argument** of the right-hand call. It is not overloadable via `operator` and automatically inherits type checking, generics, `@lifetime(...)` provenance, borrow locks, effect/purity checking, pure-read condition rules, and `comptime` evaluation.

```lila
let result := 3
    |> double()          // double(3) -> 6
    |> add(1)            // add(6, 1) -> 7

let valid := items |> count() > 0           // count(items) > 0
let sum := 0..<5 |> sumRange()              // sumRange(0..<5)
let moved := take ptr |> consume(1)         // consume(take ptr, 1)
let both := 2 |> combine(take owned)        // combine(2, take owned)
let fields := rawLine |> splitText(",", maxParts: 4)  // splitText(rawLine, ",", maxParts: 4)
```

* **Explicit call-form RHS required:** Bare references (`x |> f`, `x |> Mod.f`), literals (`x |> 42`), and parenthesized whole-RHS calls (`x |> (f())`) are parse errors. Indirect calls (`x |> getHandler()(a)`) and chained postfix calls (`x |> makeHelper().run(a)` → `makeHelper().run(x, a)`) are supported.
* **Labeled trailing arguments & defaults:** The RHS may mix leading positional arguments with trailing labeled arguments (`x |> pipe.stage(validateRecord, workers: 4)` → `pipe.stage(x, validateRecord, workers: 4)`). Piping into a function whose **first** parameter has a default value (e.g., `"Alice" |> greet()` where `fn greet(name: String := "world")`) desugars to `greet("Alice")` and fails with the defaulted-parameter-passed-positionally diagnostic. Piping into labeled struct, auto-generated object, or union variant constructors remains rejected.
* **RHS parsed at Level 9 (Range):** Forms like `x |> f() + 1`, `x |> not f()`, and `x |> -f()` are rejected with a diagnostic instructing you to parenthesize the pipe (`(x |> f()) + 1`).
* **Ownership:** `take` is allowed on the starting LHS (`take p |> consume(1)`, `take self.slot |> idOpt()`) and inside RHS arguments (`x |> combine(take p)`). `mut` is disallowed on the LHS (`mut x |> transform()` is a parse error) but allowed inside RHS arguments (`x |> addInto(mut total)`).

See [docs/language/FORWARD_PIPE.md](language/FORWARD_PIPE.md) for formal rules, evaluation order, contextual `take` disambiguation, and diagnostics.

### Parsing & Precedence Notes

* **Unary Minus & Negative Literals:** In prefix/expression-start position (`-42`, `-0x80`, `f(-5)`, `1 + -2`), `-` immediately followed by digits parses as a negative literal primary (so `-5.abs()` parses as `(-5).abs()`), whereas unary `-` on non-literal expressions has lower precedence than postfix operators (`-x.abs()` parses as `-(x.abs())`). After an expression (`x-1`), `-` always parses as binary subtraction. Unary `-` on signed variables traps on overflow (e.g., negating minimum `Int64`); unary `-` on unsigned integers is a compile-time error.
* **Non-Associative Comparisons:** Chained comparisons like `a < b < c` are parse errors; write `(a < b) and (b < c)`. Overriding `operator ==` does not auto-generate `operator !=`.
* **Disambiguating `<` vs. Generic Arguments:** After an identifier in expression position, `<...>` parses as generic arguments when followed by `(...)` (e.g., `f<Int32>(x)`) or `.Variant` (e.g., `Result<Int, String>.Ok(1)`) and the tokens form valid type/comptime arguments; otherwise `<` parses as less-than.
* **Range Operators:** `start..end` yields `ClosedRange<I>` and `start..<end` yields `Range<I>` (both bounds share an `Integer` type `I`, defaulting untyped literals to `Int`). `0..n - 1` parses as `0..(n - 1)`, and `r == 0..<5` parses as `r == (0..<5)`. Open-ended forms (`start..`, `..<end`, `..end`, `..`) are valid strictly inside bracket slicing expressions (`c[start..]`, `c[..]`).
* **Short-Circuit Evaluation:** `and` skips its RHS when the LHS is `false`; `or` skips its RHS when the LHS is `true`; `xor` always evaluates both operands.

### Pure-Read Conditions (Snapshot-First)

To prevent subtle partial-move, conditional-mutation, and lock-ordering / TOCTOU bugs inside conditional evaluation, LILA enforces **Pure-Read Condition** rules across four syntactic positions:

1. Every `if` condition.
2. Every `else if` condition.
3. Every `match` arm boolean `if` guard.
4. The right-hand operand of short-circuiting `and` and `or` in **any** expression position (`let`, `var`, assignment, `return`, `while`, call arguments, etc.). Outside `if`/`else if`/`match` guards, the leftmost LHS of `and`/`or` evaluates unconditionally and is unrestricted; `while cond` itself is unrestricted on its top-level LHS.

**Forbidden in Pure-Read Conditions** (equivalent forbidden-effect mask `@banEffects(Globals.Write, Sync)`):
* `take` moves or destructive extractions (including closure `[take x]` captures, `take` on named `!Copyable` values, calling `take fn` on a `!Copyable` or containsSync receiver, and channel functions taking `take`).
* `mut` borrow arguments and passing borrow-only mutable locals (`mut U`, `local MutSlice<T>`, `MutSliceIter<T>`) by value under Exclusive reborrow.
* `mutating fn` method calls (including on `sync mut ptr T`, `Iterator.next()`, channel `send`/`recv`, and generic typespec requirements), plus `MpmcSender.clone()`, `MpmcReceiver.clone()`, and `MpscSender.clone()` (which mutate endpoint reference counts and allocate a fresh `single mut ptr`).
* Calls whose effective effects include `Globals.Write` or `Globals`.
* **Snapshot-First & field-projection carve-out for containsSync values:** Passing a `containsSync` struct/local struct/union (or `sync (const | mut) ptr T`, or a container holding one) as a call argument or closure capture initializer value (`[ctx]`, `[ctx.metrics]`), using one as a method receiver (user `fn`/`take fn`/custom operator), copying a sync handle itself, calling any monitor-locking method through a field (`if ctx.metrics.get() > 0`; **both** mutating and non-mutating `fn` calls), calling higher-order callback methods on sync-bearing containers (`optCounter.filter(...)`), and calling consuming `take fn` methods on `Optional<sync ...>`/`Optional<AppContext>`/`Result<MixedCtx, E>` (even though `sync` handles and Copyable composites are `Copyable`). Custom operators with Copyable containsSync operands are rejected under Snapshot-First.
* **Temporary drops with `Sync` deinit effects:** Dropping a fresh temporary whose `effectiveDeinitEffects` includes `Sync` is rejected at the drop site. A fresh Copyable containsSync temporary with no deinit effect may be constructed/dropped when construction itself is Pure.

**Permitted in Pure-Read Conditions:**
* Reads, comparisons, indexing, slicing, and `view` borrows of non-sync values.
* **Field-projection carve-out:** Reading a non-sync field (`if ctx.env == "prod"`, `if arr[0].env == "prod"`, including through a copyable value chain). Lock-free `public let` (`Frozen`) field reads through a sync field (`if ctx.metrics.limit > 0`, `if arr[0].metrics.limit > 0`, `if counter.limit > 10`) are permitted **only when the final read is a lock-free `Frozen` field**; `ctx.metrics` itself is not a valid capture/pass. Unboxed closure captures of permitted non-sync projections (`[ctx.env]`, `[ctx.metrics.limit]`) produce non-sync closures and are permitted; `[ctx]`/`[ctx.metrics]` are containsSync captures and rejected.
* Non-callback container metadata reads and pure tag predicates (`counters.count()`, `counters.isEmpty()`, `optCounter.isSome()`, `optCounter.isNone()`, `res.isOk()`, `res.isErr()`, `arr.count()`, `arr.isEmpty()`), plus `std.channels` result-union tag predicates (`isSent()`, `isDisconnected()`, `isFull()`, `isValue()`, `isClosed()`, `isEmpty()`) even for `!Copyable` containsSync payloads.
* Non-mutating `self.<method>()` calls inside a `synchronized object`'s own method (where `self`'s monitor is already held).
* Channel `isClosed()` and pure result-union predicates (`isSent()`, `isValue()`, etc.). (Note: `MpmcSender.clone()`, `MpmcReceiver.clone()`, and `MpscSender.clone()` are rejected.)
* **Channel, `Blocking` & `Threads` interaction:** The mask forbids `Globals.Write` and `Sync`—non-mutating, non-`take` `Blocking`, `Outside`, or `Threads` calls (such as `std.io.readLine()` and `std.time.sleep(...)`) are permitted by the effect mask; channel `send`/`trySend`/`recv`/`tryRecv` are rejected because they are `mutating fn` methods; `std.threads.join(take handle)` and `oneshot.send(take tx, ...)`/`oneshot.recv(take rx)` are rejected because of `take`.
* `@effects(Globals.Read)` helpers, `Debug.println(...)`, and local `var` mutations strictly inside a closure literal body defined within the condition.
* **Optional/Result helper restrictions:** `Optional.filter` and any Optional/Result helper or callback slot forming `view T`/`mut T` of a containsSync payload are rejected; consuming helpers (`map`, `unwrapOr`, `expect`, `ok`, `err`) work. Free `std.optional.isSome`/`isNone` helpers take `view Optional<T>` and are rejected for containsSync payloads—use the built-in `isSome()`/`isNone()` methods.

See [docs/language/SIDE_EFFECTS.md](language/SIDE_EFFECTS.md) for the complete Pure-Read Condition specification.

```lila
// Snapshot-First: read shared monitor state before branching
let current := counter.get()
if current > 0 and counter.limit >= current {   // OK: `counter.limit` is lock-free `public let`
    println(current)
}

// Lazy mutating fallback: put mutating checks inside a nested `else` block
if fastCheck(data) {
    println("fast path")
} else {
    let ok := tryMut(mut data)
    if ok {
        println("mutated fallback")
    }
}
```

### Built-In Equality (`==` / `!=`)

| Type | Built-In `==` / `!=` Behavior |
| :--- | :--- |
| Numerics (`Int*`, `UInt*`, `Float*`) | Value equality (IEEE 754 semantics for floats) |
| `Bool`, `String` | Value / UTF-8 content equality |
| `Range<T>`, `ClosedRange<T>` | Value equality on bounds |
| `newtype N = U` | Equality of underlying value `U` (rejected if `U` rejects equality) |
| `struct` | Structural field-by-field equality (rejected if any field rejects equality) |
| `object` | Structural field-by-field equality unless overridden via custom `operator ==` / `!=` (rejected if any field rejects equality without override) |
| `union` | Structural equality by variant tag and field values (rejected if any variant field rejects equality; copyable local unions like `Optional<view T>` compare `view T` by pointed-to value; non-copyable local unions like `Optional<mut T>` reject built-in `==`/`!=`) |
| Tuples `(T1, T2, ...)` | Structural element-by-element equality for copyable tuples (including `(view Int, String)`, comparing `view` by pointed-to value); rejected on non-copyable or uncomparable element types |
| `Array<T>`, `FixedArray<T, N>` | Logical active-element equality when `T` supports equality |
| `single (const \| mut) ptr T`, `multiple const ptr T` | Pointer/allocation identity equality (`true` iff both refer to the same heap allocation; rejected if `T` rejects equality) |
| `view T` | Pointed-to value equality (iff `T` supports equality; `view (link T)` compares by slot identity) |
| `mut T` | Rejected (non-copyable local type) |
| `Slice<T>` | Logical active-element equality over `[offset, offset + len)` when `T` supports equality |
| `MutSlice<T>` | Rejected (non-copyable local type; VM formatter still renders its active window as `[elem0, ...]`) |
| `StringSlice` | Logical UTF-8 byte-span equality (compares sliced content across different backing strings and offsets) |
| `link T`, `Optional<link T>`, `view (link T)` | $O(1)$ slot-identity equality inside `isolated object` (structs/unions containing `link T` reject built-in `==`/`!=`) |
| `isolated object` | Rejected (define custom `public operator ==` / `!=` instead) |
| `synchronized object`, `sync (const \| mut) ptr T`, and any `struct`/`local struct`/`union`/container/tuple/closure transitively containing sync | Rejected (a Copyable containsSync `union` may define custom `operator ==`/`!=`; overriding `==` does not auto-generate `!=`) |
| Function types `(P) -> R`, unboxed closures, function items | Rejected |
| `Invocation<R>`, `LiThreadHandle<R>`, channel endpoints | Rejected |

---

## 4. Bindings, Control Flow & Console Output

### Variable Declarations & Reassignment

Variables are declared with `let` (immutable) or `var` (mutable) and initialized or reassigned with `:=`:

```lila
let count := 10                      // Inferred Int (Int64)
let smallCount: Int32 := 100         // Explicit Int32
var message: String := "Status: " ++ "active"
message := "Status: ready"
```

* `let` bindings cannot be reassigned. For value types (`struct`, `object`, `Array`), `let` makes the entire value deeply immutable (field assignment, whole-value mutation, `mutating fn` calls on the containing value, and `take` fail). Direct `let p: single mut ptr T` and `let s: sync mut ptr C` bindings still permit mutation through the heap handle. A `let m: mut T := mut place` borrow binding also permits whole-target assignment `m := rhs` as a write through the borrow (dropping any owned old pointee); `var` remains forbidden on the borrow binding itself.
* **`let` sync-handle copy exception:** Reading a `Copyable` sync handle field (or an array element, tuple element, or immutable closure capture field) yields an independent handle copy, so mutating methods on the monitor target are allowed even through `let` or rvalues (`ctx.metrics.increment()` on `let ctx`). Reassigning a handle field (`ctx.metrics := other`) still requires `var ctx`, a `single mut ptr AppContext` place, or `deinit`'s implicit mutable `self`. This exception applies only to copying sync handles, not to mutating non-sync fields or `single mut ptr` fields (whose existing rules are unchanged).
* `var` is permitted on ordinary values, local composites (`var win := nums.mutSlice(1, 3)`), and conditionally local structs/unions (`var best: Optional<view Int> := None`). `var` is **rejected** on bare borrow bindings (`var v: view T := ...` and `var m: mut T := mut ...`).
* Variable names cannot shadow built-in type or typespec names (`Int`, `String`, `Number`, `Frozen`, etc.).

### Conditional Branching (`if` / `else if` / `else`)

```lila
if score >= 90 {
    println("A")
} else if score >= 80 {
    println("B")
} else {
    println("C")
}
```

* Conditions must evaluate to `Bool` and satisfy [Pure-Read Conditions](#pure-read-conditions-snapshot-first).
* **Same-line `else` rule:** `else` must appear on the same line as the preceding `}` (`} else {` or `} else if ... {`), and `if` must appear on the same line as `else`, because a newline after `}` closes the `if` statement.
* For compile-time dead-branch pruning inside callable bodies and `comptime { ... }` blocks, see [`comptime if` and `comptime match`](#body-level-comptime-if-and-comptime-match), which shares the exact same-line `else` / `else if` rule and strict block scoping.

### Loops & Loop Control (`while`, `for`, `break`, `continue`)

#### `while` Loops

```lila
var count := 5
while count > 0 {
    count := count - 1
}
```

`break` exits the innermost enclosing `while` or `for` loop immediately; `continue` advances to the next iteration. Both work from inside nested `if` or `match` arms.

#### `for` Loops (Ranges, Borrowed Contiguous, Iterators & Structural Collections)

```lila
struct Score {
    value: Int
}

object CounterIter implements Iterator<Int> {
    var i: Int := 0
    public mutating fn next() -> Optional<Int> {
        if self.i >= 3 { return None }
        let cur := self.i
        self.i := self.i + 1
        return Some(cur)
    }
}

fn loopExamples() {
    var scores: Array<Score> := [Score(5), Score(20)]

    // 1. Closed and half-open integer ranges
    for i in 0..<scores.count() {
        println(i)
    }

    // 2. Zero-copy read-only element borrow (`Contiguous<T>`)
    {
        var best: Optional<view Score> := None
        for view elem in scores {
            if elem.value > 10 {
                best := Some(elem)   // OK: `scores` outlives `best`
            }
        }
        println(best.isSome())
    }                                // `best` drops -> Read lock released

    // 3. Zero-copy exclusive mutable element borrow (`MutContiguous<T>`)
    for mut elem in scores {
        elem.value := elem.value * 2
    }

    // 4. External `Iterator<local? Item>` (and opt-in `for var`)
    for item in scores.iter() {
        println(item.value)
    }
    for var n in CounterIter() {
        n := n + 1
        println(n)
    }
}
```

**Complete `for` Dispatch Order & Ambiguity Guard:**

1. **Integer Ranges (`start..end`, `start..<end`, `Range<I>`, `ClosedRange<I>`):**
   * Bounds evaluate once before iteration and share an `Integer` type (defaulting untyped literals to `Int`). Empty ranges (`start > end` for closed, `start >= end` for half-open) execute 0 times. Both forms handle full integer type limits cleanly without overflow.
   * `for view`, `for mut`, and `for var` over ranges are compile-time errors.
2. **Borrowed Contiguous Iteration (`for view item in c` / `for mut item in c`):**
   * Zero-copy iteration binding `item` as `view T` (via `at(i)`) or `mut T` (via `atMut(i)`).
   * Requires explicit conformance to `Contiguous<T>` (`for view`) or `MutContiguous<T>` (`for mut`)—structural duck typing and `Iterator` types are rejected.
   * Places a Read lock (`for view`) or Exclusive lock (`for mut`) on `c` and its root provenance (`for mut` also requires a mutable, addressable collection).
   * Supports `isolated` fields in `self`; disallowed on containers or composites whose element type contains `sync (const | mut) ptr T`.
   * Inside `for view item in items`, assigning `best := Some(item)` into an outer `var best: Optional<view T>` is permitted whenever `items` lives in a scope enclosing `best` (rejected for loop-local temporaries like `for view item in makeTemp()`). Inside `for mut`, assigning `item` into an outer `var` is rejected because holding an Exclusive lock across iterations collides with the next iteration. Early `return` from a `@lifetime(...)` function is permitted when provenance traces to a listed parameter.
3. **Mutable-Binding Iterator Loop (`for var item in expr`):**
   * Explicit opt-in exception to immutable loop bindings that matches explicit `Iterator<Item>` conformance only (unambiguously selecting `Iterator<Item>` even on dual-conforming types).
   * Rejects ranges, structural-only collections, `view`/`mut` combinations, and bare `view U` or `mut U` `Item` types (since LILA forbids `var` on bare borrows). Binds `var item: Item` per iteration for movable values and local composites (such as `local MutSlice<T>` or `local Slice<T>`).
4. **Unqualified `for item in expr` (Explicit `Iterator<Item>` vs. Structural Collection):**
   * **Explicit `Iterator<Item>`:** Dispatches to `Iterator.next()` when the target implements `Iterator<Item>`. An rvalue (`nums.iter()`, `nums.iterMut()`) binds to a hidden loop-local `var __it`; an existing place (`for item in it`) must be mutable and addressable and is Exclusively locked for each iteration body (forbidding `it.next()` inside the loop). Inside `@effects(Pure)`, `for [var] item in iter` is permitted when the iterator is a direct `@effects(Contained)` type whose target and provenance are purely function-local (e.g., `for item in localArr.iter()` on a local `var` array), and rejected for external/parameter containers (whose `SliceIter` carries external provenance), indirect/abstract `Iterator`s, or ambient-effectful `next()`.
   * **Structural By-Value Collection:** When no `Iterator<Item>` conformance exists, dispatches to `count() -> Int` and `get(Int) -> T`. Places a lexical Read lock on the collection and its root provenance for the loop body, rejects non-copyable elements, and works on collections of copyable handles (`multiple const ptr T`, `sync (const | mut) ptr T`).
   * **Ambiguity Guard:** If a type implements `Iterator<Item>` **and** either conforms to `Contiguous<T>` or exposes structural `count() -> Int` + `get(Int) -> T`, unqualified `for item in x` is a compile-time ambiguity error (use `x.asSlice()`, `x.iter()`, `for view`, or `for var`).
5. **Tuple Destructuring in `for` Loops:** `for (a, b) in expr`, `for (var a, b) in expr`, `for (k, _) in entries`, nested `for ((a, b), c) in expr`, and `for view (a, b)` / `for mut (a, b)` over `Contiguous<(A, B)>` / `MutContiguous<(A, B)>` (creating disjoint sibling lock groups, including nested `for mut ((a, b), c)`) are supported. Per-element `var` inside `for view`/`for mut`, `for var (a, b)`, and tuple destructuring over scalar ranges are rejected.
6. **Iterator Provenance, `deinit`-Before-Unlock & Globals:**
   * `for [var] item in iter` lowers over statement `match __it.next()` across all three payload categories: copyable read-only/escapable payloads (`SliceIter<T>` allows `best := Some(item)` when backing storage outlives `best`), borrow-only mutable local payloads (`MutSliceIter<T>` holds an Exclusive `cursorLock` on `__it` and rejects outer-`var` assignment while allowing provenanced early `return Some(item)`), and ownership/`deinit`-bearing payloads (`single ptr` moves via `take item` or drops on arm exit; local `deinit` types like `Guard<view Int>` run `deinit` deterministically on normal exit, `continue`, `break`, or `return` strictly **before** borrow locks release).
   * Iterating a mutable `var` global via `globalArr.iter()` / `iter(globalArr)` requires `Globals.Read` and holds a Read lock on `globalArr` (allowing `Globals.Read` calls inside the loop while rejecting `Globals.Write`/`Globals`). Iterating via `globalArr.iterMut()` / `iterMut(mut globalArr)` requires `Globals` (`Globals.Read, Globals.Write`) and holds an Exclusive lock on `globalArr` (rejecting all `Globals*` calls inside the loop).
   * Except when `for var` is written, the loop binding itself is immutable (`let`) and scoped to each iteration.

### Console Output (`print` / `println`) & `Debug.println`

* **`std.io` Console Functions:** `print<local? T>(value: T) -> Void` and `println<local? T>(value: T) -> Void` are regular `@effects(IO.Console, Adapts)` locality-polymorphic generic functions defined in `std.io` (alongside `write`, `writeLine`, `eprint`, `eprintln`, and `flush`; `readLine` requires `@effects(IO.Console, Blocking)`) and auto-opened via `std.prelude`.
  * They can be qualified (`std.io.println(x)`), shadowed, aliased (`alias log = std.io.println<String>`), and passed as `@effects(IO.Console) (T) -> Void` values (specialized effects include propagated formatter effects through `Adapts`).
  * Default dispatch matches `fmt"{x}"`: pointer/borrow auto-deref, `Formattable.format` when the concrete type implements `Formattable`, otherwise the structural printable fallback. Custom formatter effects (e.g. `IO.Console`, `Sync.Read`) propagate to the caller at monomorphization; formatters returning only local `StringBuilder` mutations stay `Contained`/local-safe.
  * Passing `view T`, `mut T`, or conditionally local composites (`Optional<view T>`, `Optional<mut T>`, local tuples) is supported (exclusively reborrowing borrow-only mutable local arguments for the call and formatting `view`/`mut` payloads by pointed-to value whenever `T` is printable).
* **`Debug.println(value)`:** Built-in debug-only helper available without imports, accepting the exact same printable single-argument forms as `println(...)` and always using the structural formatter (it never calls custom `Formattable.format`):
  * Writes to `stderr` in debug builds (default / `--debug`) and prints at compile time during `comptime` evaluation.
  * Bypasses effect, purity, monitor, pure-read condition, and `comptime` restrictions for the `Debug.println` call itself, while still fully type-checking, borrow-checking, and effect-checking its argument expression under the enclosing context.
  * Contributes zero effects to inferred effect sets in debug builds (never alters `[missingEffects]` or `[broadEffects]` suggestions).
  * In release builds (`-O` / `--release`), emits `[debugPrintInRelease]` and strips the entire call—including its argument expression—to a no-op (after running all static checks on the argument).

#### Printable Types & Formats

| Type | Formatted Output |
| :--- | :--- |
| Integers, `Float32`/`Float64`, `Bool` (`true`/`false`), `String` (raw text) | Direct scalar / text representation |
| `newtype` | Underlying type's representation |
| `Range<T>` / `ClosedRange<T>` | `start..<end` / `start..end` |
| `Array<T>`, `FixedArray<T, N>` | `[elem0, elem1, ...]` |
| Tuples `(T1, T2, ...)` | `(elem0, elem1, ...)` (copyable & borrow-only local tuples printable iff all elements printable) |
| `struct`, `object` | `TypeName(fieldA: valA, fieldB: valB)` (fields sorted alphabetically by name) |
| `union` | `VariantName` or `VariantName(field1: val1, ...)` (fields in declaration order) |
| `multiple const ptr T` | Pointed-to value of `T` (iff `T` is printable) |
| `single (const \| mut) ptr T` | Pointed-to value of `T` (iff `T` is printable; `print`/`println` auto-borrow `single` pointers read-only and leave the caller's binding `Live`) |
| `view T`, `mut T` | Pointed-to value of `T` (iff `T` is printable) |
| `Slice<T>`, `MutSlice<T>` | Active-window element list `[elem0, elem1, ...]` over `[offset, offset + len)` (uninitialized slots print `<uninit>`) |
| `StringSlice` | Logical sliced UTF-8 text (no field dump; use `.toString()` to materialize a `String`) |

* **Unprintable Types (Compile-Time Error):** `Void`, erased functions/closures, unboxed closures and function items, pointers to functions, `Invocation<R>`, `LiThreadHandle<R>`, `isolated object`, `link T`, `synchronized object`, `sync (const | mut) ptr T`, channel endpoints, any `struct`/`local struct`/`union` transitively containing sync handles (e.g., `AppContext`), and any composite, tuple, container, or `view`/`mut` pointer containing any of those types.

---

## 5. Functions, Closures & `where` Modules

### Function Declarations (`fn`)

```lila
@effects(Pure)
fn add(a: Int, b: Int) -> Int {
    return a + b
}

// Single-expression form (`= expr`) requires an explicit return type
@effects(Pure)
fn square(n: Int32) -> Int32 = n * n

@effects(IO.Console)
fn printHello() -> Void = println("Hello!")
```

* **No Overloading:** Function names must be unique within their scope.
* **Parameters (Immutable by Default & Automatic Read-Only Borrows):**
  * All function, method, operator, `init`, `where`-helper, and closure parameters are immutable `let` bindings by default. Reassigning a parameter or mutating an ordinary value parameter is a compile-time error; declare a local `var copy := xs` to mutate a copy, or accept `mut T`, `sync mut ptr T`, or `take single mut ptr T`.
  * Non-pointer copyable aggregates, buffers, strings, borrow-only values, and generic value parameters (`String`, `Array`, `FixedArray`, `Deque`, `Map`, `Set`, `struct`, non-synchronized `object`, `union`, and abstract `T`) are automatically read-only borrowed under the hood (zero copy, zero callee drop overhead). **Exception — Copyable containsSync structs/unions:** despite being copyable aggregates, they pass by **value copy** (field copies; each sync handle refcount-incremented) and are never auto-borrowed, whether concrete, explicit generic `x: T` monomorphized with such a type, method/operator parameter, or unboxed closure `fn __call` receiver copy. Concrete `take x: AppContext` parameters remain rejected per the existing Copyable rule, while generic `take x: T` normalizes to a copy for Copyable instantiations. **`!Copyable` containsSync structs/unions** cannot auto-borrow and cannot copy: passing one to a non-`take` value parameter (or explicit generic `x: T` instantiated with it) is a compile-time error—use `take` (`fn f(take x: MixedCtx)`), a fresh rvalue, or direct field access; explicit generic `take x: T` works. A non-`take` parameter **never** consumes its argument: passing `take expr` to a non-`take` parameter is a compile-time error, fresh `!Copyable` rvalues remain caller-owned temporaries borrowed read-only and dropped by the caller at the end of the enclosing full expression, and a generic `x: T` monomorphized to an ownership-bearing type stays read-only borrowed inside the callee. Authors transfer ownership only with an explicit `take` parameter (`arr.add(take p)`, channel `send(take value: T)`). Concrete `single (const | mut) ptr U` parameters must be declared `take`; to borrow a unique pointer read-only write `view U`. Scalars, copyable closures, `multiple const ptr`, `sync (const | mut) ptr`, Copyable sync-bearing composites, and value containers holding `sync (const | mut) ptr` ($O(N)$ atomic refcount copy) pass by value. **`Callable*(view P)`** still requires `!containsSync(P)`; passing a by-value `AppContext` parameter to a required `view AppContext` slot is rejected (and `view`/`mut` of any containsSync type is unborrowable).
  * Static exclusivity (see [Section 9](#exclusivity--lexical-borrow-locks)) rejects overlapping mutable and addressable borrowed paths (`arr.appendAll(arr)`, `merge(mut a, a)`), while permitting multiple simultaneous read-only borrows (`sum(xs, xs)`).
  * Parameters occupy the function body's top scope: declaring a local variable with the same name directly in the body is a duplicate declaration error, whereas inner blocks (`if`, `while`, `for`, `match`) may shadow parameters.
* **Return Type & Definite Return:** Omitting `-> ReturnType` defaults to `Void`. Bare `return` exits a `Void` function early. Every non-`Void` callable undergoes compile-time definite-return analysis: every control-flow path must end in `return` or diverge (`__trap`, `std.assert.panic`, `compileError`, or an unconditional `while true` loop with no reachable `break`).
* **Single-Expression Functions (`= expr`):** Valid on `fn`, `comptime fn`, object/union methods, and operators. Must declare an explicit `-> ReturnType` (including `-> Void`). Identical in semantics to `{ return expr }`.
* **Recursion:** Functions (including generic functions) may call themselves recursively via lexical scoping.

#### Labeled Arguments & Default Parameters

LILA uses **C#-style optional parameter labels** and **label-gated default parameter values** (there is no Swift-style `_` label suppression, no argument reordering, and no overloading):

```lila
@effects(Pure)
fn splitText(
    text: String,
    delimiter: String,
    maxParts: Int := -1,
    keepEmpty: Bool := false
) -> Array<String> { ... }

// Positional, labeled, and positional-then-labeled calls
let a := splitText(rawLine, ",")
let b := splitText(rawLine, ",", keepEmpty: true)
let c := splitText(text: rawLine, delimiter: ",", maxParts: 4)
let d := rawLine |> splitText(",", maxParts: 4)

// Ownership markers remain on the value side; contextual keywords work as labels
fn copySlice(
    dst: mut Array<Int>,
    src: view Array<Int>,
    count: Int,
    dstOffset: Int := 0,
    srcOffset: Int := 0
) { ... }

copySlice(mut out, input, count: 16, srcOffset: 4)
// f(take: 2, view: 1) parses as labeled args; f(take p) remains ownership transfer
```

* **Positional-then-labeled & strict declaration order:** A call may pass zero or more leading positional arguments followed by labeled arguments. Passing a positional argument after a labeled argument, passing labels out of declaration order, or repeating a label are all compile-time errors.
* **Default parameters require labeled passing:** Parameter syntax is `name: Type := defaultExpr`. An omitted default is evaluated fresh at the call site; passing a defaulted parameter positionally (including via `|>`) is a compile-time error. If a required parameter follows a defaulted parameter, it must be passed by label whenever the earlier default is omitted.
* **Evaluation order:** At every call site (and `invocation`), explicit arguments evaluate strictly left-to-right first, followed by omitted default expressions left-to-right in parameter declaration order.
* **Scoping & lifetimes:** `defaultExpr` resolves in the callee's enclosing module scope (not the caller's), so public functions may reference module-private `let` constants or helpers safely and caller locals never shadow callee globals. `defaultExpr` cannot reference other parameters of the same callable or `self`. Inside `where` blocks, helpers see sibling `where` items and outer module scope; a function's header defaults do **not** see its own trailing `where` block; object `where` items are in scope only for `isolated` method defaults (not `public`, `private`, or `init`). Local / `<local? T>` defaults must carry `@lifetime(immortal)` provenance (e.g., `opt: Optional<view Int> := None`).
* **Allowed vs. forbidden default positions:** Defaults are allowed on top-level `fn`, `comptime fn`, generic `fn`, object/union methods, explicit `fn init`, and typed `where` helpers (and preserved transparently through function aliases `alias calc = f`). They are forbidden on closures, function types, `typespec` requirements, custom `operator`, `deinit`, entry `fn main()`, `mut T` parameters (including aliases resolving to `mut`), `take comptime` parameters, and untyped inferred `where` parameters.
* **First-class function values:** Labels are not part of `(P1, P2) -> R`. Referencing a function with defaults as a value (`let f := splitText`) yields its full-arity type (`(String, String, Int, Bool) -> Array<String>`); calling through a function variable, parameter, or closure is positional-only.

### First-Class Function Types, Unboxed Closures & Function Items

An erased first-class function type is written `[@effects(...) | @banEffects(...)] ([take] P1, [take] P2) -> R` (parameter names are not part of the type; `->` is right-associative). Unannotated erased function types default to `@banEffects(Globals)` (`Outside, Concurrency, Blocking`).

* **`take` in Function Types:** `(take Graph) -> Int` and `(Graph) -> Int` are distinct, incompatible function types because bare `!Copyable` values can be either auto-borrowed read-only or consumed. For `single (const | mut) ptr U`, `(take single (const | mut) ptr U) -> Out` is required; bare `(single (const | mut) ptr U) -> Out` and bare `Callable(single (const | mut) ptr U) -> Out` are compile-time errors (use `view U` or `view (P...) -> R` to borrow). When a generic function type `(take T) -> R` is monomorphized with a concrete `Copyable` type `T`, `take` normalizes away (`(T) -> R`). Untyped closure literals passed to `(take P...) -> R` or `Callable*(take P...) -> R` must write `take` on the parameter when `P` resolves non-copyable (`fn (take x) = ...`); omitting `take` is accepted when `P` resolves copyable, and explicit `take` on a copyable-resolved slot normalizes away.
* **`!Frozen` Erased Types:** Erased function types (`(P...) -> R`, `single const ptr (P...) -> R`, `view (P...) -> R`) are **not** `Frozen` and are unconditionally rejected across thread, channel, `std.parallel`, `std.parallel.pipe`, and `std.parallel.batch` boundaries. Use unboxed closures or named function items for thread-safe and parallel callables.

```lila
fn consumeGraph(take g: Graph) -> Int = g.size()
fn applyConsumer(take g: Graph, f: (take Graph) -> Int) -> Int = f(take g)
```

#### Closure Syntax & Explicit Captures

Anonymous closures (`fn [captures...] (params...) -> R = expr` or `{ ... }`) and named local closures (`fn name [captures...] (...) ...`) omit `[]` when non-capturing (`fn (x) = x + 1`; empty `[]` is a syntax error). Every captured enclosing local, parameter, or `self` must be listed explicitly in `[...]`:

* Copy / read-only path capture: `[x]`, `[cfg.scale]`, `[limit := cfg.maxItems]` (requires `Copyable`; accepts `Frozen` values, `multiple const ptr`, `view U`, `local Slice<U>`, `Optional<view U>`, read-only `link T` inside `isolated object`, and—in unboxed closures—`sync (const | mut) ptr` handles and Copyable containsSync structs/unions copied by value).
* Generalized move capture: `[take x]` for any `!Copyable & Escapable` whole variable/parameter (`single (const | mut) ptr T`, `isolated object`, `deinit` types, non-copyable composites/unions/tuples including `!Copyable` containsSync structs/unions) or destructive extraction on a mutable `Optional<T>` place (`T: !Copyable & Escapable`).
* **Sync captures in unboxed closures:** Capturing `[ctx]` (Copyable containsSync) produces a Copyable containsSync closure with non-mutating `fn __call` receiver copy (monitor calls record `Sync.Write`); capturing `[take mixed]` (`!Copyable` containsSync) produces a `!Copyable` consuming `CallableOnce` closure (no uncallable non-consuming tier). `[var ...]`/`[mut path]` combined with sync captures is rejected; sync-capturing closures cannot be borrowed via `view F`/`mut F`, boxed, or stored behind `single const ptr`/`multiple const ptr`. Pure-Read Conditions permit only non-sync projection captures (`[ctx.env]`, `[ctx.metrics.limit]`) and reject `[ctx]`/`[ctx.metrics]`.

#### Unboxed Struct Closures & Function Items

When a closure literal (or standalone named local closure outside statement-level `where`) appears in an unannotated `let`/`var` binding or in a context expecting a generic `F: Callable(...)`, the compiler synthesizes a unique anonymous struct type (`__LilaClosure_N`) prior to monomorphization and `LilaIR`:

```lila
@effects(Pure)
fn applyTwice<T, F: @effects(Pure) Callable(T) -> T>(x: T, f: F) -> T = f(f(x))

fn unboxedDemo(factor: Int) {
    let scale := fn [factor] (x: Int) -> Int = x * factor  // Unique __LilaClosure_N (zero heap alloc)
    println(applyTwice(3, scale))                          // Direct static calls -> 3 * factor * factor

    let items: Array<Int> := [1, 2, 3]
    let scaled := std.parallel.map(items.asSlice(), fn [factor] (x) = x * factor)
    println(scaled)
}
```

* **Capabilities & teardown:** `Escapable`, `Copyable`, and `NoDeinit` derive strictly from captured fields; `Frozen` holds iff every captured field is `Frozen` **and** `__call` has no ambient effects (`Pure` or `Contained`). Captured fields drop in reverse capture declaration order, enforcing the union of field `effectiveDeinitEffects` at drop sites. Local captures (`view U`, `local Slice<U>`, `Optional<view U>`, read-only `link T`) yield a local struct closure inheriting lexical Read locks (owned `[take p]` escapable captures may coexist and drop before borrow locks release).
* **Read-only captures:** Captured fields are immutable `private let` fields inside a compiler-internal non-mutating `__call` (calling `f.__call(...)` directly is rejected). Mutating a captured field, mutating through a captured `single mut ptr` field, or `take`-ing a captured field inside an unboxed closure body is rejected.
* **Minimal effect inference & `Globals`:** Unannotated unboxed closure bodies forbid `Globals`, `Globals.Read`, and `Globals.Write` by default, and infer the minimal `LilaEffectSet` (`Pure`, `Contained`, or minimal non-`Globals` ambient union; self-recursive named local closures contribute no self-edge effects). Explicitly annotated unboxed closure literals may opt into `Globals`, `Globals.Read`, or `Globals.Write` (e.g., `@effects(Globals.Read) fn (x: Int) -> Int = x + counter`); `@banEffects(...)` remains forbidden on concrete closure literals.
* **Function items (`__LilaFnItem_<name>`):** Named `fn` and `where` helpers satisfy `Callable` as zero-sized `Escapable & Copyable & NoDeinit` items (`Frozen` iff non-ambient), lowered as direct static calls.
* **Coercion & no silent boxing:**
  * Closure literals in erased-expected contexts (`let f: (Int) -> Int := ...`, `Array<(Int) -> Int>`, `nums.withSlice(...)`, statement-level `where` attached to erased calls) lower directly via the existing erased closure path with zero double allocation.
  * Named function items and 0-capture unboxed closure variables implicitly coerce to compatible erased `(P...) -> R` types with zero allocation.
  * Passing a previously bound **capturing** unboxed closure variable where an erased `(P...) -> R` or `single const ptr (P...) -> R` is expected is a compile-time error (no hidden heap allocation).
  * Unannotated array literals `[f1, f2]` of distinct function items or compatible non-capturing closures unify to the common erased `(P...) -> R` element type; unannotated `var g := fn (x: Int) -> Int = x + 1` has a unique unboxed type `__LilaClosure_N`.
  * Unboxed closures and function items do not synthesize `==`/`!=` (nor `Equatable`/`Comparable`/`Hashable`), are unprintable, and evaluate natively in `comptime`.

#### Three Erased Closure Ownership Categories

When lowered in an erased-expected context, LILA reuses its existing pointer/borrow tiers:

1. **Copyable Function Value (`@effects(...) (P...) -> R`):** Non-capturing closures and `@effects(Pure)` closures capturing copyable `Escapable & NoDeinit` values or `multiple const ptr`.
2. **Owned Closure (`single const ptr (P...) -> R`):** Non-pure capturing closures (including default `@banEffects(Globals)` and `@effects(Contained)`) and `@effects(Pure)` closures capturing a `single (const | mut) ptr` via `[take p]`. Moved with `take`, borrowable as `view`.
3. **Local Non-Escaping Closure (`view (P...) -> R`):** Closures capturing any `!Escapable` value (`view U`, `local Slice<U>`, `Optional<view U>`) or read-only `link T` inside an `isolated object`. Requires all captures to satisfy `Copyable & NoDeinit` (rejecting `mut U`, `local MutSlice<T>`, `Guard<view Int>`, and mixing local/`link` captures with `[take p]`) and cannot escape its call site.

* **Closure Limits & Sync Captures:**
  * Bare `mut T` borrows (`[m]`, `[mut x]`), `!Escapable` `[take x]` captures (`local MutSlice<T>`, local `deinit` guards), non-`link` `isolated` fields, and mutating/`take`-ing captured fields inside the body are disallowed in v1. **Unboxed closures may capture sync handles/composites** (see [CLOSURES.md](language/CLOSURES.md)); this reconciles the earlier blanket v1 ban. Sync-capturing unboxed closures remain unborrowable (`view F`/`mut F` rejected), cannot be boxed/stored behind `single const ptr`/`multiple const ptr`, and face concurrency/Pure-Read restrictions.
  * Erased closures (`single const ptr (P...) -> R`, `view (P...) -> R`) reject stored containsSync captures (signatures/result payloads are not captures); boxed `single const ptr Invocation<R>` rejects containsSync captured target/arguments, while unboxed invocation structs allow them. Bare `synchronized object` values do not exist; sync handle captures are allowed only in unboxed closures.
  * Erased closures and statement-level `where` closures attached to erased-expected calls continue to reject `Globals*` and require `NoDeinit` captures.
  * `CallableOnce`, `CallableMut`, unboxed `invocation` (`__LilaInvocation_N`), and direct `invocation closure(...)` target syntax are specified in [CLOSURES.md](language/CLOSURES.md) and [INVOCATIONS_AND_THREADS.md](language/INVOCATIONS_AND_THREADS.md).
  * Non-capturing nested `fn` declarations inside function bodies should be placed in `where` clauses (warned under `moderate` and `laborious`). See [docs/language/CLOSURES.md](language/CLOSURES.md).

### Declaration-Associated Modules (`where`)

A `where` clause attaches a private, compile-time local module directly to the immediately preceding declaration (`fn`, `comptime fn`, `object` / `local object` / `isolated object` / `synchronized object`, object `init` / `deinit` / method / operator, or `union` method / operator; statement-level `where` also attaches local `fn` helpers to statements):

```lila
fn formatRange(lo: Int, hi: Int) -> String {
    return bracket(clamp(lo, hi))
} where {
    let minAllowed := 0
    fn clamp(a, b) {
        if a < minAllowed { return minAllowed }
        if a > b { return b }
        return a
    }
    fn bracket(v: Int) -> String = "[" ++ std.convert.intToString(v) ++ "]"
}
```

* **Syntax:** Braced `where { ... }` (`{` on the same line as `where`) or braceless single-declaration `where <decl>`.
* **Permitted Declarations:** `fn`, `comptime fn`, compile-time `let` constants (evaluated at compile time under `comptime` rules—effect-free/compile-time expressions only; no destructuring `let`), `struct`, `union`, `object`, `local struct`, `local object`, `newtype`, `alias`, `typespec`/`sealed typespec`, `comptime { ... }`, and non-`public` `open` directives. Mutable `var`, visibility modifiers, nested modules, and executable statements directly inside `where` are disallowed.
* **No Capture & Privacy:** `where` items never capture enclosing parameters, locals, `self`, or enclosing object type/comptime parameters, and cannot be referenced outside the enclosing declaration. Shadowing an outer declaration emits a warning; colliding with the enclosing declaration name, its parameters/fields/methods, or a visible module name is a compile error.
* **Callable Inference & Effects:** Non-generic `where` helpers on callables may omit parameter and return types when unambiguously determinable by monomorphic inference, and inherit the enclosing declaration's effective effect bound (may narrow explicitly, cannot widen). Untyped helper inference with a Copyable containsSync argument infers a value-copy parameter (not `view`); with a `!Copyable` containsSync value or `single mut ptr AppContext`, `view` is invalid and the diagnostic directs annotating `take x: ...`. Explicit untyped `take x` preserves ownership.
* **Object-Level `where` Clauses:**
  * Types and aliases declared in an object's `where` block may be used in `isolated` fields (all object kinds), `private` fields (`object`/`local object`), `init`/`deinit`/method/operator bodies, and `isolated` method signatures (including `@lifetime(...)` borrows on non-synchronized objects). They are strictly forbidden outside the object, in `public` fields, in `type Assoc = ...` bindings, and in `public`, `private`, `init`, and `operator` signatures.
  * Inside an `isolated object`, `where` type definitions (`struct`, `union`, `alias`) may contain `link T` (`multiple mut ptr T`), while `where` free functions cannot accept or return `link T` (they **can** accept `view Node` or `mut Node`); non-isolated `where` clauses forbid `link T` everywhere.
  * Any object with a field referencing a `where`-declared type or `link T` **must** declare an explicit `fn init` (even if defaulted), preventing an auto-generated public constructor from leaking private/internal types.
  * Object `where` items inherit the enclosing object's effect bound and are checked once without symbol duplication across generic monomorphizations. See [docs/language/WHERE_MODULES.md](language/WHERE_MODULES.md).

---

## 6. Composite Value Types (`struct`, `object`, `newtype`, `alias`, Tuples)

### Newtype Declarations (`newtype`)

A `newtype` introduces a distinct nominal type backed by an existing escapable type, with optional `implements` conformance and zero runtime wrapper overhead:

```lila
typespec TemperatureUnit

newtype CustomerID = Int
newtype OrderID = Int
newtype SpecialCustomerID = CustomerID
newtype Celsius = Float implements TemperatureUnit

fn newtypeDemo() {
    let cid := CustomerID(42)
    let raw: Int := Int(cid)             // Explicit unwrap
    let oid := OrderID(raw)              // Unrelated newtypes require unwrap + rewrap
    let special := SpecialCustomerID(42)
    let baseId := CustomerID(special)    // Explicit multi-step unwrap
    println(oid)
    println(baseId)
}
```

* **Nominal Identity:** `CustomerID`, `OrderID`, and `Int` are distinct types; unrelated newtypes never implicitly convert at any strictness level.
* **Immediate Conversions Under `@strictness(...)`:** Implicit single-step conversion between a `newtype` and its **immediate** underlying type (either direction) is silent in `easy`, warned (`[implicitNewtypeConversion]`) in `moderate`, and rejected in `laborious`. Multi-step chains (`Int <-> SpecialCustomerID`) never implicitly convert.
* **No Automatic Forwarding:** Newtypes do not inherit operators, fields, methods, or conformances from their underlying type (except built-in `==`/`!=` when the underlying type supports it). Because a `newtype` has no body, it can declare no author-written methods; it may conform to marker typespecs, typespecs satisfied by built-in `==`/`!=` (such as `Equatable`), and typespecs whose requirements are all satisfied by inherited field-free default implementations (see §10). A default whose body reads or mutates instance fields is rejected on a `newtype`.
* **Restrictions:** Underlying type must satisfy `Escapable`, must not contain `link T` (ensuring `newtype` never strips locality or isolation provenance), and must not contain `sync (const | mut) ptr` directly, via alias, or via generic instantiation (`v1` ban); unwrapping and converting to a different numeric type requires two explicit steps (`Int32(Int(id))`); circular `newtype` chains are compile errors.

### Alias Declarations (`alias`)

`alias` creates a transparent compile-time synonym for a type (concrete, instantiated generic, or parameterized `alias PairOf<T> = Pair<T, T>`), a `typespec`, or a function (including bare, fully specialized `alias intId = id<Int>`, partially specialized, and reordered generic function aliases):

```lila
struct Box<T> { val: T }
struct Pair<A, B> { a: A; b: B }
fn calculateSomething(x: Int) -> Int = x * 2

alias Text = String
alias IntBox = Box<Int>
alias PairOf<T> = Pair<T, T>
alias calc = calculateSomething
```

| Feature | `alias` | `newtype` |
| :--- | :--- | :--- |
| New nominal type identity | No | Yes |
| Implicit compatibility with underlying type | Always | `@strictness`-controlled (immediate step only) |
| Runtime overhead | None | None |
| Supported targets | Types, parameterized types, typespecs, functions, generic functions | Concrete / instantiated `Escapable` types |

### Struct Declarations (`struct`)

Structs are lightweight value records with always-public fields, no author-written methods, optional `deinit`, optional generic parameters, and optional `implements` clauses. A struct may inherit `fn`, `mutating fn`, `take fn`, `static fn`, and `operator` default implementations from behavioral typespecs just like an object; those defaults are public methods of the struct, while structs still cannot declare methods or operators in their own body:

```lila
struct Point {
    x: Int32
    y: Int32
}

struct Pair<local? A, local? B> {
    first: A
    second: B
}

fn structDemo() {
    var p := Point(x: 10, y: 20)     // All-labeled (any order) or all-positional (no mixing)
    p.x := 30                        // Requires `var` binding
    let pair := Pair(1, "one")       // Generic type inference
    println(p)
    println(pair)
}
```

* Directly or mutually recursive structs (without an intervening `union` or function type) are compile errors.
* Structs declared with `local struct` may store `view`/`mut`/local fields (see [Section 9](#local-composite-views-local-object--local-struct)).
* **Sync fields (`struct` / `local struct`):** Concrete, generic `<T>`, conditionally local `<local? T>`, and `where`-declared structs may store `sync (const | mut) ptr` handles as fields (and transitively through containers/tuples/other structs/unions). `where`-declared structs/unions still cannot be stored in object fields and (inside an `isolated object` `where` clause) cannot mix `link T` with sync. Object fields and `newtype` remain banned; aliases are transparent. Structural `containsSync(T)` is storage-only with least-fixed-point recursion over fields/variants; capability queries (`Copyable`/`NoDeinit`/`Frozen`) use greatest-fixed-point semantics and any containsSync type is `!Frozen`. `struct`/`local struct`/`union` recursive cycles through unions/intervening structs are supported; direct struct-only cycles remain errors. `deinit` `self` has implicit mutable access and sync effects propagate via `effectiveDeinitEffects` to drop sites.

### Tuples `(T1, T2, ...)`

Tuples are lightweight, positional, anonymous product types for multi-value returns (such as channel creation and disjoint slice splits) without wrapper structs or partial-move tracking:

```lila
fn swapPair(p: (Int, String)) -> (String, Int) {
    return (p.1, p.0)
}

fn tupleDemo(arr: mut Array<Int>) {
    let pair: (Int32, Float32) := (1, 2.5)        // Element-wise literal propagation
    let (code, weight) := pair                    // Destructuring `let`
    let (var left, var right) := arr.splitAtMut(2) // Disjoint sibling lock group
    left[0] := 99
    right[0] := 100
    let (first, _) := swapPair((Int(code), "ok"))  // `_` discards & runs `deinit` immediately
    println(first)
    println(weight)
}
```

* **Arity & Indexing:** Arity $\ge 2$ only (no 0-tuples; `(T)` is grouping; `(T,)` is a parse error; trailing commas allowed for arity $\ge 2$). Elements are accessed by compile-time integer literal indices (`.0`, `.1`, ...), including chained `nested.0.1`.
* **Parser Disambiguation:** `->` lookahead after `)` separates `(Int, String)` from `(Int, String) -> Bool` and `view (Int, String)` from `view (Int, String) -> Bool`. A 1-parameter function taking a tuple writes `((Int, String)) -> Bool`.
* **Evaluation, `take` & Expected Types:** Tuple literals evaluate strictly left-to-right, enforce within-literal exclusivity across elements, accept `take` on unique pointers directly (`(take tx, take rx)`), and propagate expected element types (numeric sizing, unqualified union variants, `take` freezing/sharing, and fresh-literal `sync mut ptr -> sync const ptr` downgrade).
* **Destructuring `let`:** Supports `let (a, b) := expr`, whole-pattern annotations `let (a, b): (Int, String) := expr`, nested patterns `let ((a, b), c) := expr`, per-element `var` (`let (var left, var right) := ...`, rejected on bare `view`/`mut` borrows), `let (a, b) := try openPair()`, and `_` wildcards (running `deinit` on discarded non-copyable elements immediately in reverse positional order). At file scope, `public` / `fileprivate` apply to all bindings (`public` rejects `var` and requires `Frozen`); each binding is initialized once by a grouped initializer (no hidden tuple temporary global), non-copyable elements move once, `_` discards drop immediately in reverse order, per-element `var` bindings stay mutable globals, and module-constant destructuring folds with module constants for compile-time evaluation. Whole-value destructuring `let (a, b) := take pair` moves all elements out of a named `!Copyable` tuple variable and marks `pair` statically `Moved`; bare `let (a, b) := pair` without `take` and partial tuple moves (`take pair.0` on non-`Optional` elements) remain rejected. Fresh rvalue destructuring moves elements directly.
* **Ownership, Borrowing & Capability Lattice:** `local (T1, T2)` is rejected; tuples are conditionally local (`Escapable` iff all elements are `Escapable`), `Copyable` iff all elements are `Copyable`, `NoDeinit` iff all elements are `NoDeinit`, and `Frozen` iff all elements are `Frozen`. Named tuples containing `Optional<T>` (`!Copyable & Escapable`) support destructive `take pair.0` on mutable places (`var`, `mut`, `single mut ptr`). Tuples containing `sync (const | mut) ptr` pass by value (no implicit covariance on existing named tuples; mixed tuples holding both `sync` and `single` handles cannot be passed whole as value parameters). See [docs/language/TUPLES.md](language/TUPLES.md).
* **v1 Exclusions:** No `var (a, b) := ...`, no destructuring reassignment `(a, b) := (b, a)`, no parameter-list destructuring, no implicit splatting/auto-tupling, and no implicit behavioral typespec conformance (`Equatable`, etc.). *(Note: tuple `for` loop destructuring IS implemented; see [Section 4](#for-loops-ranges-borrowed-contiguous-iterators--structural-collections).)*

### Objects (`object`)

Objects define encapsulated value types with explicit visibility, `let`/`var` fields, optional default field initializers, an optional `fn init`, an optional `deinit`, methods, associated type bindings (`type Assoc = Type`), custom operators, generic parameters, and `implements` conformances:

```lila
object Vec2 {
    private var x: Int32
    private var y: Int32

    public fn init(x: Int32, y: Int32) {
        self.x := x
        self.y := y
    }

    public fn sum() -> Int32 = self.x + self.y

    public mutating fn translate(dx: Int32, dy: Int32) {
        self.x := self.x + dx
        self.y := self.y + dy
    }

    public operator +(a: Self, b: Self) -> Self {
        return Vec2(a.x + b.x, a.y + b.y)
    }
}
```

#### Visibility Rules Across Object Kinds

`isolated`, `private`, and `public` are mutually exclusive:

| Object Kind | Fields | Methods | `fn init` | Custom `operator` |
| :--- | :--- | :--- | :--- | :--- |
| `object` / `local object` | Default `isolated`; `isolated`, `private`, `public` allowed | Default `private`; `isolated`, `private`, `public` allowed | Default `public`; `public` or `private` (not `isolated`) | Default `private`; `public` or `private` (not `isolated`) |
| `isolated object` | Default `isolated`; `private` forbidden; `public` restricted to `public let` with `T: Frozen` | Default `isolated`; `private` forbidden; `isolated` or `public` | Default `public`; `public` only | `public` only |
| `synchronized object` | Default `isolated`; `private` forbidden; `public` restricted to `public let` with `T: Frozen` | Default `isolated`; `private` forbidden; `isolated` or `public` | Default `public`; `public` only | Disallowed |

* **`private` (Type-Level):** Accessible on `self` and on other instances (`other.field`, `other.helper()`) inside the same object's methods, `init`, and operators.
* **`isolated` (Per-Instance):** Accessible **only** when the immediate syntactic target is the literal `self` inside a method, `init`, or `deinit` (never `other.field` or chained `self.child.helper()`). Calling `self.isolatedHelper()` in `fn init` requires all fields to be definitely initialized first. `isolated` methods cannot satisfy `typespec` requirements.

#### Fields, Initializers, Deinitializers, Methods & Operators

* **Fields:** Require `let` or `var` and an explicit type annotation; optional default initializers (`:= expr`) cannot reference `self` or sibling fields. Direct/mutual recursion without an intervening `union` or function type is rejected. `object` / `local object` / `isolated object` / `synchronized object` fields—including `isolated` fields and `where`-declared containing structs/unions stored as fields—reject any `containsSync` type (use local variables/parameters/methods for such values); `public let` fields still require `Frozen`, which containsSync types never satisfy.
* **Explicit `fn init` vs. Automatic Constructor:**
  * At most one explicit `fn init(...)` (no `mutating`, no `-> ReturnType`). Default initializers run first. Definite initialization is enforced on all paths: no field may be read/borrowed before initialization, a `let` field is assigned at most once per path, whole `self` / `self.method()` cannot be used until every field is initialized, and all fields must be initialized before `init` returns.
  * When `fn init` is omitted (and no field references a `where`-declared type or `link T`), an automatic public constructor is generated accepting either all-labeled or all-positional arguments (trailing defaulted fields optional). Constructors (and union-variant, tuple, and array literals) are owning positions: for `single (const | mut) ptr` and non-copyable fields they require a fresh allocation/rvalue or `take <place>`; generic fields follow generic `take` rules. Explicit `fn init(...)` declarations follow normal parameter rules: declare `take value: T` to store a `!Copyable` value into `self.field`; a non-`take` parameter is read-only borrowed and cannot be moved or copied into a field. Note that the auto-generated constructor exposes `isolated` and `private` fields—declare an explicit `fn init` when internal fields must stay hidden.
* **Deinitializers (`deinit { ... }`):**
  * At most one `deinit { ... }` block on an `object` or `struct` (no parameters, no `-> ReturnType`, no `mutating`, no visibility modifier; `object` `deinit` may annotate `@effects(...)` within the object's bound and cannot be `@effects(Pure)`; `struct` `deinit` accepts no `@effects(...)` annotation, checks under all effects at top level/`where` or inherits the enclosing callable's effect bound when declared locally—so a Sync call inside a local struct deinit in a narrow/`Pure` caller may fail at declaration—records `usedEffects` for `reflect.deinitSideEffects(T)`, and is treated conservatively as impure by `@effects(Pure)`). Drop-site `deinit` effects are checked against the caller's `allowedEffects` for both `Pure` and narrowed non-`Pure` functions; `struct` `deinit` effects (including `Sync` monitor calls) propagate via `effectiveDeinitEffects` to every drop site (owned locals, fresh temporaries, `_` discards, rvalue matches, nested fields/containers/unions), rejecting drops inside synchronized object methods (`@banEffects(..., Sync)`), Pure-Read Conditions (`@banEffects(Globals.Write, Sync)`), and `@effects(Pure)`.
  * Inside `init` and `deinit`, `self` has implicit mutable field access (including `self.metrics := ...`, `self.metrics.increment()`, `take self.slot`, and `match take self`) and cannot escape; `view self`/`mut self`/value/`take self` out remains forbidden.
  * Cleanup runs `deinit` first, then drops fields in reverse declaration order. Types with `deinit` are non-copyable (`!Copyable`, `!NoDeinit`); they move directly by value via `take` (or behind `single (const | mut) ptr T`). Destructive `take self.slot` on mutable `Optional<T>` fields (`!Copyable & Escapable`, including containsSync payloads) is permitted inside `deinit` (writing `None` back prevents double-free). `struct` `deinit` runs normally on containsSync structs; copying/dropping sync handles is effect-free, but `Sync` effects emitted inside deinit propagate to drop sites as above.
* **`self`, `mutating fn` & `take fn`:** Fields and sibling methods must be qualified via `self.field` / `self.method()`. Methods that modify `self` fields or call `self.mutatingMethod()` require `mutating fn` and cannot be called on immutable `let` value bindings or temporaries (except mutating calls on `sync mut ptr T` rvalues).
  * **Consuming Methods (`take fn`):** Methods on `object`, `local object`, `isolated object`, `union`, and behavioral `typespec`s may declare `take fn`. Inside `take fn`, `self` is owned and mutable (matching `init`/`deinit`: `var` fields may be mutated, `let` fields remain read-only, destructive `take self.slot` and `match take self` are permitted, and another consuming method may be called via `(take self).other()`). At call sites: fresh rvalues invoke directly (`openFile(path).expect("...")`), named `!Copyable` bindings require `(take res).expect("...")`, mutable `Optional<T>` places compose (`(take self.cached).expect("...")`), and `Copyable` bindings copy cleanly (`optInt.expect("...")`). Forbidden on `synchronized object`, through pointers or borrows (`view`, `mut`, `single`, `multiple`, `link`, `sync`), and on borrowed `self` inside `fn`/`mutating fn`/`init`/`deinit`. Calling `take fn` on a local variable or `take` parameter is permitted inside `@effects(Pure)`; calling `take fn` on `!Copyable` values or `Optional`/`Result` with containsSync payloads is forbidden in Pure-Read Conditions. Behavioral `typespec` conformance matches `take fn` exactly.

```lila
object Ticket {
    var code: Int
    public fn init(code: Int) { self.code := code }
    public take fn upgrade(delta: Int) -> Ticket {
        self.code := self.code + delta
        return take self
    }
    public take fn redeem() -> Int {
        let upgraded := (take self).upgrade(100)
        return upgraded.code
    }
}
```
* **Static Members (`static let`, `static fn`):** Objects and unions (including generic owners) may declare receiverless functions and shared compile-time constants. Static members use type-qualified access (`Port.parse(80)`, `Port.maxPort`, `Box<Int>.make(1)`), default to `private`, and are never accessible through an instance value. Static functions may declare their own generic parameters and participate in normal call inference, first-class function values, forward pipe, and generic specialization; they lower to ordinary functions. `static let` does **not** require `Frozen`—it accepts literal/operator trees, constructors, and values composed from them, is initialized once at startup per concrete owner/instantiation, and reads are `Pure`; initializer effects are validated once at declaration. A containsSync union may declare non-sync literal/variant constants (e.g., `MetricsSink.Disabled`), while a live sync handle cannot be created in a static/comptime initializer. `static fn` follows ordinary parameter passing (Copyable `Self` by value copy, `!Copyable` `Self` requires `take`) and cannot be `mutating` or `take fn`. Behavioral `typespec`s may declare `static let`/`static fn` requirements that conforming objects/unions satisfy and generic bodies dispatch through type-parameter qualification (`T.make(...)`, `T.tag`). See [docs/language/STATIC_MEMBERS.md](language/STATIC_MEMBERS.md).
* **Associated Type Bindings (`type Assoc = Type`):** Bind typespec associated types; `Assoc` and `Self.Assoc` resolve to the bound type inside signatures.
* **Custom Operators (`operator <op>(...) -> Ret`):**
  * Binary: `+`, `-`, `*`, `/`, `div`, `mod`, `++`, `shl`, `shr`, `bitAnd`, `bitXor`, `bitOr`, `==`, `!=`, `<`, `<=`, `>`, `>=` (2 params, at least one `Self`, non-`Void` return).
  * Unary: `-`, `not`, `bitNot` (1 param of type `Self`, non-`Void` return).
  * Cannot be `mutating` or `isolated`, do not use `self` (cannot access `isolated` fields directly on parameters), and forbid `take` on operator parameters (operator application cannot spell explicit consumption). Non-copyable operands auto-borrow read-only like ordinary non-`take` parameters, enabling operators such as `==`/`+` on ownership-bearing values while keeping operator parameters non-consuming. **ContainsSync operands:** custom operators (on any owner, not only unions) are permitted only when every containsSync operand is Copyable (passed by value copy); an operator with a `!Copyable` containsSync operand is rejected because operators cannot use `take` and containsSync values cannot auto-borrow. ContainsSync operands are rejected inside Pure-Read Conditions under Snapshot-First; structs still cannot declare operators (a Copyable containsSync `union` may override `==`/`!=`).

---

## 7. Algebraic Unions & Pattern Matching

### Union Declarations (`union`)

Tagged unions declare named variants with zero or more named fields, optional generic parameters, optional `implements` clauses, and an optional `{ ... }` member block for read-only methods, associated types, and custom operators:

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

union List<T> =
    | Empty
    | Node(value: T, next: List<T>)
```

* **Construction:** Unqualified (`Ok(42)`, `EmptyInput`, `UnexpectedToken(line: 12, token: ";")`) when unambiguous or guided by expected type, or qualified (`Result<Int, String>.Ok(42)`). Accepts all-labeled or all-positional arguments. Provenance of a constructed variant is the union of its local arguments' provenance (immortal for variants with no local arguments such as `None`, `Err("msg")`, or `Ok()`).
* **Recursive Unions:** Direct and mutual recursion (including through `struct`/`object` fields) is automatically heap-indirect while preserving value semantics. Recursive unions are strictly `Escapable`-only (`<local? T>` and local payloads are rejected so every local union stays stack-allocated), and may hold sync handles/payloads (recursive unions cannot hold local payloads but can hold sync handles).
* **Union Members:** Non-mutating `fn` methods, consuming `take fn` methods, associated type bindings, and custom operators are allowed (`mutating fn`, stored fields, `init`, `deinit`, `isolated`, and method names colliding with variant names are rejected). Unions also inherit non-mutating `fn`, `take fn`, `static fn`, and `operator` defaults from behavioral typespecs; a `mutating fn` default cannot be inherited by a union and must be explicitly overridden with a non-mutating `fn`. Unions—including concrete, generic `<T>`, `<local? T>`, recursive, and `where`-declared unions—may hold `sync (const | mut) ptr` fields/variant payloads (see [Section 12](#synchronized-objects-synchronized-object--sync-const--mut-ptr-t)); `newtype`/object payload bans remain.
* **ContainsSync Union Methods, Operators & Match:**
  * **Copyable containsSync union:** Non-mutating `fn` methods receive `self` by **value copy** (never `view Self`). Returning a `!Escapable` borrow/local value derived from that copied `self`—including `@lifetime(self)`/`@lifetime(mut self)`, explicit `@lifetime(...)`, or a `take fn` returning a borrow into consumed `self`—is a compile-time error. Custom operators are permitted when all containsSync operands are Copyable (rejected with `!Copyable` containsSync operands, on any owner, and under Pure-Read Conditions). `match` uses value-copy binding; `var` bindings and nested patterns work on the copy; guards obey Pure-Read Conditions. `static let` requires no `Frozen` and may hold non-sync literal/variant constants (e.g., `MetricsSink.Disabled`); a live sync handle cannot be created in a static initializer. `static fn` follows ordinary parameter passing (Copyable Self by value copy, `!Copyable` Self requires `take`).
  * **`!Copyable` containsSync union:** Calling user-declared non-consuming `fn` methods is a compile-time error—use `take fn` (consuming self) or consuming `match take u`. Consuming `match take u` and fresh-rvalue `match makeState()` work; addressable read-only borrow match, exclusive reborrow match (mutable/`mut` place), and addressable borrow through pointers are rejected. Guarded move-bound arms stay rejected. Built-in tag metadata predicates (`Optional.{isSome,isNone}`, `Result.{isOk,isErr}`, and `std.channels` result-union `is*` tag predicates) remain permitted on `!Copyable` containsSync payloads and in Pure-Read Conditions. `Optional.filter` and any Optional/Result helper or callback forming `view T`/`mut T` of a containsSync payload are rejected; free `std.optional.isSome`/`isNone` (taking `view Optional<T>`) are rejected—use the built-in methods; consuming helpers (`map`, `unwrapOr`, `expect`, `ok`, `err`) work.
  * **Built-in `==`/`!=`/printing:** Rejected on any containsSync union (a Copyable containsSync union may define custom `operator ==`/`!=`; `print`/`println`/`Debug.println` remain rejected).

### Built-In Prelude Unions (`Optional` & `Result`)

`Optional<local? T>` (`| Some(value: T) | None`) and `Result<local? T, local? E>` (`| Ok(value: T) | Err(error: E)`) are built-in locality-polymorphic unions available everywhere without imports (and cannot be redefined). Unwrapping and conversion methods are consuming (`take fn`) so they work uniformly on both `Copyable` and `!Copyable` escapable payloads (preserving `Copyable` call-site compatibility):

* **`Optional<local? T>`:** `Some(...)`, `None`, `match`, `isSome()`, and `isNone()` are always available (non-consuming `fn`). Consuming `take fn` methods require `T: Escapable`: `expect(message: String) -> T`, `unwrapOr(take fallback: T) -> T`, `unwrapOrElse(take fallbackFn: F)` / lazy `orElse(take f: F)` / consuming `filter(take pred: F)` desugar to `std.optional.*` (`@effects(Contained, Adapts)`, `local? F: CallableOnce(...)`, `filter` with `CallableOnce(view T) -> Bool` and `take opt`). Destructive `take` applies to mutable `Optional<T>` places for any `!Copyable & Escapable` `T` (including containsSync payloads; immutable `let` and `take` parameters perform a whole-value move instead). **ContainsSync payload exemptions/restrictions:** built-in `isSome()`/`isNone()` tag metadata remains permitted on `!Copyable` containsSync payloads and in Pure-Read Conditions; `Optional.filter` and any Optional helper/callback slot forming `view T`/`mut T` of a containsSync payload are rejected, as are free `std.optional.isSome`/`isNone` (which take `view Optional<T>`); consuming helpers (`map`, `unwrapOr`, `expect`, etc.) work. `Optional<AppContext>` matches by value copy; `Optional<MixedCtx>` is consuming-only.
* **`Result<local? T, local? E>`:** `Ok(...)`, `Err(...)`, `match`, `isOk()`, and `isErr()` are always available (non-consuming `fn`). Consuming `take fn` methods are gated on `Escapable`: `expect(message: String) -> T` (`T: Escapable`), `expectErr(message: String) -> E` (`E: Escapable`), `unwrapOr(take fallback: T) -> T` (`T: Escapable`), `unwrapOrElse(take f: F)` (`T: Escapable & E: Escapable`, `CallableOnce(take E) -> T`), `ok() -> Optional<T>` (`T: Escapable`), and `err() -> Optional<E>` (`E: Escapable`). `Result<Void, local? E>` supports `Ok()`, `Err(...)`, `match`, `isOk()`, `isErr()`, `expectErr(message: String) -> E`, and `err()` (when `E: Escapable`). `isOk()`/`isErr()` stay permitted on `!Copyable` containsSync payloads and in Pure-Read Conditions; `Result<AppContext, E>` matches by value copy; `Result<MixedCtx, E>` is consuming-only; view-forming callbacks on containsSync payloads are rejected.
* Drop-site `effectiveDeinitEffects` propagate accurately: `Result.ok()` drops `E` on `Err`, `Result.err()` drops `T` on `Ok`, `Optional.expect`/`Result.expect` drop unused payloads on panic paths, and `unwrapOr(take fallback)` drops `fallback` on `Some`/`Ok`.
* `std.optional.{isSome, isNone}` and `std.result.{isOk, isErr}` remain `@effects(Pure)` and locality-polymorphic (`<local? ...>`), but take `view Optional<T>` / `view Result<T, E>` and are therefore rejected for containsSync payloads—use the built-in `isSome()`/`isNone()`/`isOk()`/`isErr()` methods instead; the consuming free helpers in `std.optional` and `std.result` accept `take` parameters and carry `@effects(Contained)` (still directly callable on local values inside `@effects(Pure)` callers).
* **Error Propagation Operator (`try`):** Prefix unary operator (precedence level 2) valid only inside functions returning `Result<U, E>`. Given `expr: Result<T, E>` with exact matching error type `E`, `try expr` unwraps `Ok(v)` to `v` and returns `Err(e)` immediately on error. On named `!Copyable` `Result<T, E>` variables (`T: Escapable`, `E: Escapable`), write `try (take res)` (or `try take res`), marking `res` statically `Moved`. Bare `try res` on a named `!Copyable` variable, `!Escapable(T)` / `!Escapable(E)` / local enclosing `Result`, `isolated` values, and `@strictness(laborious)` (`[tryForbidden]`) are rejected.

### Pattern Matching (`match` Statements)

`match` is **strictly a statement** (mirroring `if`, never an expression). To yield a value from a `match`, place `return` inside each arm, assign to an outer `var`, or extract a `where` helper.

```lila
fn describeResult(res: Result<List<Int>, ParseError>) -> String {
    match res {
        Ok(Empty) => return "empty list"
        Ok(Node(head, _)) if head > 0 => return "positive head"
        Ok(Node(_, _)) => return "non-positive head"
        Result.Err(UnexpectedToken(tok, 0)) => return "line 0: " ++ tok
        Result.Err(UnexpectedToken(tok, _)) => return "bad token: " ++ tok
        _ => {
            println("other error")
            return "other error"
        }
    }
}

fn matchOwnershipAndBorrows(
    slot: mut Optional<single mut ptr Int>,
    mutWindow: mut Optional<local MutSlice<Int>>
) {
    // 1. Consuming match via `take` moves the owned pointer into the arm
    match take slot {
        Some(p) => println(take p)
        None => {}
    }

    // 2. Exclusive reborrow match with opt-in `var` binding
    match mutWindow {
        Some(var ms) if ms.count() > 0 => {
            ms[0] := 42
        }
        Some(_) => {}
        None => {}
    }
}
```

* **Arm & Pattern Syntax:** Arms are separated by newlines, `;`, or `,`. Each arm (`pattern [if guard] => body`) takes a braced `{ ... }` block or a single non-block statement (`return`, `break`, `continue`, assignment, declaration, call, or nested control flow). Patterns support unqualified/qualified variants, nested union and tuple patterns (with product exhaustiveness across element domains), `Int`/`Bool`/`String` literal subpatterns, wildcards `_`, and opt-in `var <ident>` binding prefixes. Duplicate binding names in the same arm are compile errors. In nested patterns, an identifier matching a variant name of the expected union is treated as a variant pattern; ambiguous identifiers between a visible declaration and a variant are compile errors.
* **Exhaustiveness, Reachability & Definite Return:** Non-exhaustive matches and unreachable/duplicate arms are rejected at compile time. Guarded arms (`if cond`) enforce [Pure-Read Conditions](#pure-read-conditions-snapshot-first) and are excluded from static exhaustiveness coverage. An exhaustive `match` satisfies definite return iff every arm diverges. `break`/`continue` target the innermost enclosing loop.

#### Payload Binding Modes & `var` Pattern Bindings

| Scrutinee Category | Mode & Binding Type | Locks, Guards & `var` Rules |
| :--- | :--- | :--- |
| Copyable ordinary union (e.g., `Optional<Int>`) | Value copy: binds `Payload` (`Some(x)` / `Some(var x)`) | `var` permitted on `let`, `var`, and rvalue scrutinees (binds mutable local copy); rejected only on read-only `view`/`const` pointer scrutinees |
| Addressable ownership/`deinit`-bearing union (e.g., `Optional<single mut ptr U>`, `Optional<Guard<view Int>>`) | Read-only borrow `match`: binds `view Payload` (nested `mut` downgraded to `view`) | Read lock; `if` guards allowed; `var` forbidden; original scrutinee runs `deinit` once at its scope exit |
| `take opt` or fresh rvalue ownership/`deinit`-bearing union | Consuming `match`: moves payload into arm (`Some(g)` / `Some(var g)`) | `if` guards rejected on move-bound arms; moved local `deinit` payload runs `deinit` at arm exit while inherited locks stay active |
| Read-only `view` / `const` / read-only `self` on borrow-only mutable local payload | Deeply downgraded read-only borrow `match`: binds `view U` / read-only view | Read lock; `if` guards allowed; `var` forbidden |
| Direct binding (`let`/`var`), `mut` borrow, or rvalue of borrow-only mutable local payload (`Optional<mut U>`, `Optional<local MutSlice<U>>`) | Exclusive reborrow `match`: binds `mut U` / `local MutSlice<U>` | Exclusive lock across guard & arm (nested `match` on same scrutinee rejected); `if` guards allowed; `var` allowed on mutable `var`/`mut`/rvalue scrutinees (never on bare `mut U` or immutable `let`) |
| Copyable read-only local payload (`Optional<view U>`, `Optional<local Slice<U>>`) | Read-only borrow `match`: binds `view U` / `local Slice<U>` | Read lock; `if` guards allowed; `var` permitted on mutable `var` and rvalue scrutinees, forbidden on immutable `let` and read-only `view` scrutinees (and never on bare `view U`) |
| `Optional<link T>` inside `isolated object` | Direct `self.<field>` or `node.<field>` in `mutating fn`/`init`/`deinit` binds `link T` by value (no Read lock); read-only `self`/`view`/`mut`/read-only `link` binds `view` under Read lock | Follows `isolated object` confinement rules (see [Section 8](#isolated-fields--isolated-object)) |

* **ContainsSync unions:** Copyable containsSync unions (and `Optional<AppContext>` / `Result<AppContext, E>`) use value-copy match with `var` bindings/nested patterns on the copy and Pure-Read guard rules. `!Copyable` containsSync unions (and `Optional<MixedCtx>` / `Result<MixedCtx, E>`) are consuming-only: `match take u` and fresh-rvalue `match makeState()` work; addressable read-only borrow match, exclusive reborrow match (mutable/`mut` place), and addressable borrow through pointers are rejected; guarded move-bound arms stay rejected. Built-in tag predicates (`isSome`, `isNone`, `isOk`, `isErr`, channel result `is*`) remain available.
* Matching a temporary (`match arr.tryAtMut(0) { ... }`) locks its root strictly for the `match` statement and releases locks unconditionally at the closing `}` (upward transfer occurs only via explicit `return`).
* For compile-time statement-only matching with dead-arm pruning, see [`comptime if` and `comptime match`](#body-level-comptime-if-and-comptime-match). `comptime match` supports unions, tuples, `Bool`, fixed-width integers, and `String` (not `ReflectType`), forbids `var` pattern bindings, and evaluates arm guards lazily.

---

## 8. Pointers, Ownership & `isolated object`

Ordinary values follow value semantics (copied or automatically read-only borrowed). Explicit heap pointers give precise control over ownership, mutability, sharing, and deterministic cleanup.

### Pointer Grammar & Taxonomy

```text
(single | multiple | sync) (const | mut) ptr T
link T    // exact shorthand for `multiple mut ptr T` inside `isolated object`
```

Stack-scoped borrows use `view T` (read-only) and `mut T` (exclusive read-write). Both aliasing and mutability modifiers are mandatory on heap pointers: bare `ptr T`, `mut ptr T`, `const ptr T`, `single ptr T`, `multiple ptr T`, `link ptr T`, `sync ptr T`, and legacy `local ... ptr T` forms are compile-time errors everywhere (`link (P) -> R` is also rejected—use `view (P) -> R`).

| Surface Syntax | Owners / Sharing | Pointee Access | Capabilities & Notes |
| :--- | :--- | :--- | :--- |
| `single const ptr T` | Unique (1) | Deeply immutable | Requires `T: Escapable`; `Escapable`, `!Copyable`, `!Frozen`, `NoDeinit` iff `T: NoDeinit`; moved via `take`; no reachable `sync` ptr (checked at monomorphization for generic `T`) |
| `single mut ptr T` | Unique (1) | Mutable | Requires `T: Escapable`; `Escapable`, `!Copyable`, `!Frozen`, `NoDeinit` iff `T: NoDeinit`; moved via `take`; freezes to `single const ptr T` or absorbs into `link T`. If `containsSync(T)`, remains allowed (e.g. `single mut ptr AppContext`) but is unborrowable and non-freezable: one-way freeze, `multiple const ptr` promotion, and `link T` absorption are rejected; fresh boxing, direct field access/mutation, and destructive `take` on non-getter fields work |
| `multiple const ptr T` | Shared (atomic refcount) | Deeply immutable | Requires `T: Frozen`; `Escapable & Copyable & NoDeinit & Frozen`; thread-safe |
| `link T` (`multiple mut ptr T`) | Internally shared inside `isolated object` (cycles allowed) | Receiver-gated (`fn` = read-only, `mutating fn`/`init`/`deinit` = mutable) | Confined to `self`'s `RegionHeap`; requires `T: Escapable & NoDeinit`; `Escapable & Copyable & NoDeinit` (`!Frozen`); pointee must not contain sync (`link T` and composites mixing `link T` with sync rejected) |
| `sync const ptr T` | Shared (atomic refcount, monitor-guarded) | Read-only (non-mutating `fn` & lock-free `public let`) | `T` must be `synchronized object`; `Escapable & Copyable & NoDeinit` (`!Frozen`); implicit one-way downgrade from `sync mut ptr T`; unborrowable; allowed in built-in containers AND `struct`/`local struct`/`union` fields/payloads; banned in object fields and `newtype` |
| `sync mut ptr T` | Shared (atomic refcount, monitor-guarded) | Monitor-guarded mutable | `T` must be `synchronized object`; `Escapable & Copyable & NoDeinit` (`!Frozen`); unborrowable; allowed in built-in containers AND `struct`/`local struct`/`union` fields/payloads; banned in object fields and `newtype` |
| `view T` | Stack-borrowed | Deeply immutable (transitive) | `!Escapable`, `Copyable`, `NoDeinit`, `!Frozen`; dropping never runs `T.deinit` |
| `mut T` | Stack-borrowed (exclusive) | Read-write | `!Escapable`, `!Copyable`, `NoDeinit`, `!Frozen`; dropping releases lock only |

* **Deep Immutability:** `single const ptr T`, `multiple const ptr T`, and `view T` are transitively read-only—traversing a nested `single mut ptr` field through any read-only pointer or borrow yields read-only access as well.
* **No Null or Raw Pointers:** Every pointer refers to a live allocation. Use `Optional<single (const | mut) ptr T>` for nullable unique slots.

### Allocation & Ownership Transfer (`take`)

There is no `new` keyword: initializing or assigning a fresh value expression `T(...)` to a pointer-typed variable or field allocates on the heap (or on `self`'s `RegionHeap` for `link T`). Constructing a `synchronized object` (`Counter()`) directly produces a `sync mut ptr Counter`.

Ownership transfer uses **`take`** on any whole `!Copyable` local variable or `take` parameter (`single (const | mut) ptr T`, stack-movable `isolated object`, `deinit` types, non-copyable composites/unions/tuples, and non-copyable `local` composites), or destructively on mutable `Optional<T>` / `Result` places:

```lila
struct Person {
    name: String
    age: Int32
}

fn consume(take p: single const ptr Person) {
    println(p.name)
}

fn ownershipDemo() {
    let p: single mut ptr Person := Person(name: "Ann", age: 30)
    p.age := 31
    let shared: multiple const ptr Person := take p   // One-way freeze & share (`Person: Frozen`); `p` moved
    println(shared.age)

    var slot: Optional<single mut ptr Person> := Some(Person(name: "Cal", age: 25))
    match take slot {                                 // Destructive take: extracts value, writes `None` back
        Some(cal) => consume(take cal)                // One-way freeze `single mut` -> `single const`
        None => {}
    }
    println(slot.isNone())                            // true
}
```

* **Generalized Whole-Value `take` & Move Tracking:** `take` applies to any whole `!Copyable` local variable or `take` parameter (`single (const | mut) ptr T`, stack-movable `isolated object`, `deinit` objects/structs, composites/unions/tuples containing `!Copyable` fields—including `!Copyable` containsSync structs/unions—and non-copyable `local` composites). Valid in parameter prefixes (`fn f(take x: ...)`), call sites (`f(take x)`), whole-value tuple destructuring (`let (a, b) := take pair`), consuming method receivers (`(take res).expect("...")`), `try (take res)`, `match take x`, `invocation f(take x)`, `std.threads.launch`, `std.channels` `send`/`trySend`, `take comptime`, and `return take x`. Boxing into `single (const | mut) ptr T` (`let p: single mut ptr Graph := take g` when `Graph: Escapable`) is permitted, and fresh construction/boxing to `single mut ptr AppContext` remains allowed; pointer-only conversions (freeze, `single -> multiple const ptr`, `single mut ptr -> link T`) remain restricted to direct `single ptr` moves and are rejected when `T` contains sync. Copyable containsSync structs/unions are not moved by whole-value `take`—they copy (concrete `take` parameters on Copyable types remain rejected; generic `take x: T` normalizes to a copy at monomorphization). Every movable binding is statically `Live`, `Moved`, or `MaybeMoved` (with zero-overhead stack boolean drop flags emitted only for `MaybeMoved` bindings across normal exit, early `return`, `break`/`continue`, and runtime traps). Forbidden on globals (use `var g: Optional<T>`; ordinary top-level `let`/`var` globals follow normal `Globals.Read`/`Globals.Write` rules, comptime constants require `Frozen`, whole-value `take` on globals stays forbidden), bare `mut T`/`view T`, and partial struct/tuple field moves.
* **Generic `take` Parameters:** For `fn f<T>(take x: T)`, `Copyable` call sites accept `f(n)` or `f(take n)` (copying, leaving `n` `Live`, including Copyable containsSync structs/unions), `!Copyable` call sites require `f(take x)` or fresh rvalues (including `!Copyable` containsSync structs/unions), and inside generic bodies `take v` uniformly marks `v` statically `Moved` (lowering to a copy if `T` is `Copyable` at monomorphization). Explicit generic `x: T` without `take` monomorphized to `!Copyable` containsSync rejects; `take x: T` works. Concrete non-generic `Copyable` `take` parameters (`fn bad(take x: Int)`) remain compile-time errors, including Copyable containsSync types (`fn bad(take x: AppContext)`).
* **Destructive `take` on `Optional<T>` & Precedence:** Destructive `take optPlace` applies to mutable `Optional<T>` places for any `!Copyable & Escapable` `T` (including containsSync payloads; via `var`, `mut Optional<T>`, mutable field/tuple paths including through `let single mut ptr` or `self` in `mutating fn`/`take fn`/`init`/`deinit`), atomically extracting the value and writing `None` back so the place stays `Live`. A mutable `Optional<T>` field inside a containsSync struct works regardless of whether the slot type contains sync (`take m.slot`, no `view`/`mut` formed). On immutable `let` bindings and `take` parameters of type `Optional<T>`, `take opt` instead performs a whole-value move, marking `opt` statically `Moved`. Disallowed inside `@effects(Pure)` on external roots, inside Pure-Read Conditions, on `a[i]`, along any path traversing `link T`, under active borrow/`for` locks, and requires `@effects(Globals.Write)` on mutable globals. (`Optional.take()` does not exist.)
* **ContainsSync Copy/Drop Effects:** Copying or dropping a sync handle—including as part of a Copyable composite/container/closure—is internal atomic refcount/ARC work classified as effect-free (`Pure`); lock-free `public let` reads emit no `Sync` effect. Only monitor method calls and `Sync`-deinit drops contribute `Sync` effects; `struct`/`local struct` `deinit` effects propagate via `effectiveDeinitEffects` to every drop site (checked against synchronized ceilings, Pure-Read Conditions, and `@effects(Pure)`).
* **Contextual Keywords:** `take`, `view`, `const`, `sync`, and `link` are contextual keywords (valid as variable/method names such as `list.take(5)`, `let view := 1`, `node.link()`, while disallowed as user type names); `mut`, `single`, `multiple`, and `ptr` are reserved.

### Pointer Conversions & Type Eligibility

| From | To | Allowed? |
| :--- | :--- | :--- |
| `single mut ptr T` | `single const ptr T` | Yes, with `take` (permanently freezes write access); rejected when `T` contains sync (e.g. `single mut ptr AppContext`) |
| `single const ptr T` | `single mut ptr T` | No |
| `single (const \| mut) ptr T` | `multiple const ptr T` | Yes, with `take` when `T: Frozen`; rejected when `T` contains sync |
| `Optional<single mut ptr T>` | `Optional<single const ptr T>` | Yes, via destructive `take` or expected-type `Some(take p)` |
| `multiple const ptr T` | `single (const \| mut) ptr T` | No |
| `single mut ptr T` | `link T` | Yes, with `take` when `T: Escapable & NoDeinit` inside `isolated object` `mutating fn`/`init`/`deinit` (one-way absorption into `RegionHeap`); rejected when `T` contains sync |
| `single const ptr T` | `link T` | No |
| `sync mut ptr T` | `sync const ptr T` | Yes, implicit one-way downgrade (no `take`); fresh expressions in expected-type positions only (see below) |
| `sync const ptr T` | `sync mut ptr T` | No |
| `T` / `single` / `multiple const` / `mut T` | `view T` | Yes (temporary read-only borrow, no `take`) when `!containsSync(T)`; rejected when `T` contains sync (including 2-level `view (single mut ptr AppContext)` and generic `view T`/`mut T` instantiation) |
| `var T` / `single mut ptr T` | `mut T` | Yes, with `mut <place>`, when `!containsSync(T)`; rejected when `T` contains sync |
| `link T` | `view T` / `mut T` | Yes inside `isolated object` (`mut T` in mutable context; passed by reference) |
| `sync (const \| mut) ptr T` | `view T` / `mut T` | No (unborrowable) |

* **Expected-type `sync mut ptr -> sync const ptr` downgrade:** Applies to fresh expressions in expected-type positions: annotated `let`/`var`, function call arguments and return values, labeled/positional struct and union variant construction (including nested), `Some`/`Ok`/tuple/array element expected types, field reassignment (`ctx.cache := mutCache`), and array-element/subscript assignment. Existing named values/containers/arrays never covary (`Box<sync mut ptr C>` does not convert to `Box<sync const ptr C>`); unannotated generic construction `Box(val: mutCache)` infers `Box<sync mut ptr C>` without premature downgrade. `take` is not required for the sync downgrade.
* **Unborrowable `containsSync` targets:** Any user-spelled `view U` or `mut U` with `containsSync(U)`—including 2-level nested borrows like `view (single mut ptr AppContext)` and generic instantiation (`fn f<T>(x: view T)` with `AppContext`)—is a compile-time error. `single mut ptr AppContext` remains usable for direct field access/mutation and destructive `take` on non-getter fields, but freeze/promotion/absorption into `link T` are rejected.

#### Which Types May Sit Behind Which Pointers

| Pointee Type | `single mut ptr` | `single const ptr` | `multiple const ptr` | `link T` (in `isolated object`) | `sync (const \| mut) ptr` |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `Frozen` value types (primitives, `String`, `Array<T: Frozen>`, deeply immutable `NoDeinit` composites) | Yes | Yes | Yes | Yes | No |
| `single (const \| mut) ptr U` | Yes | Yes (if no reachable `sync`) | No (`single` is `!Frozen`) | Yes iff `U: Escapable & NoDeinit` & no reachable `sync` | No |
| `deinit` types (or `single ptr` to `deinit` type) | Yes | Yes | No (`!Frozen`) | No (`!NoDeinit`) | No |
| `isolated object` | Yes | Yes | No (`!Frozen`) | No (nested `isolated object` behind `link` banned) | No |
| Built-in containers AND `struct`/`local struct`/`union` holding `sync (const \| mut) ptr C` | Yes (unborrowable/non-freezable; direct field access/mutation and `take` on mutable `Optional` fields work, but freeze/promote/`link` absorption rejected) | No (no reachable `sync` behind `single const ptr`; checked at monomorphization for generic `T`) | No (`!Frozen`) | No (`sync` forbidden behind `link`) | No |
| `object`/`local object`/`isolated object`/`synchronized object` fields or `newtype` holding `sync (const \| mut) ptr C` | No (fields and newtype wrappers reject containsSync) | No | No | No (and `where` structs/unions mixing `link T` with sync rejected) | No |
| `Invocation<R>`, `LiThreadHandle<R>` | Type-valid (language constructs only produce `single const ptr`) | Yes (canonical handle form) | No | No (`!NoDeinit`) | No |
| Channel endpoints (`OneShot*`, `Sender`, `Receiver`, `Mpsc*`, `Mpmc*`) | Yes (canonical handle form) | Yes (via one-way `take` freeze; permits `isClosed()`, `MpscSender.clone()`, `MpmcSender.clone()`, `MpmcReceiver.clone()`, `deinit`; `clone()` is also callable on `view` borrows and returns an independent `single mut ptr` with no `@lifetime(self)` lock) | No | No (`!NoDeinit`) | No |
| `synchronized object` | No | No | No | No | Yes (exclusive handle form) |
| `!Escapable` (`view`, `mut`, `local`) or `Void` | No | No | No | No | No |

See [docs/language/POINTERS_AND_OWNERSHIP.md](language/POINTERS_AND_OWNERSHIP.md) for the full pointer and ownership specification.

### `isolated` Fields & `isolated object`

`isolated` establishes a static, zero-overhead per-instance exclusive-ownership boundary:

```lila
isolated object RingBuffer {
    var head: Optional<link Node> := None
    public let label: String

    public fn init(label: String) {
        self.label := label
        self.head := None
    }

    public mutating fn push(v: Int) {
        let n: link Node := Node(value: v, next: self.head)
        self.head := Some(n)
    }

    public fn peek() -> Optional<Int> {
        match self.head {
            Some(n) => return Some(n.value)
            None => return None
        }
    }
} where {
    struct Node {
        value: Int
        next: Optional<link Node>
    }
}
```

* **Allowed Types in `isolated` Fields:** Must be exclusively owned, internally region-confined (`link T` inside `isolated object` only), or deeply immutable (`multiple const ptr T` where `T: Frozen` is permitted across all object kinds and carries no isolation provenance). `sync (const | mut) ptr` is forbidden anywhere reachable inside any object field—including `isolated` fields—and inside `newtype`; it is allowed in `struct`, `local struct`, and `union` values generally, but such containsSync values cannot be stored in object fields (and `where` structs/unions cannot mix `link T` with sync).
* **Acquisition & Non-Escape:** Pointer-bearing data enters an `isolated` field only via fresh construction or `take`. Pointer-free copyable values carry no isolation provenance and copy freely. Isolated pointer-bearing access may only be used in place along `self.<field>`, passed to `view`/`mut` parameters, bound to `let alias: view T := self.<field>`, inspected via read-only `match`, printed (when printable), or borrowed by `for..in`/`for view`/`for mut`; it cannot escape via return, storage, closures, or operators. Path isolation is transitive (`self.<isolated>.f` remains isolated). Copyable containsSync values may still be held as method locals or passed into/out of methods subject to normal parameter/return rules (object fields stay banned).
* **Whole-Object `isolated object` Rules:**
  * **Non-copyable by default** (`!Copyable`, `!Frozen`; satisfies `NoDeinit` iff it declares no `deinit` and all fields satisfy `NoDeinit`). Wrap in `single (const | mut) ptr` to return or send across threads.
  * **Shared per-instance domain:** All `isolated` fields of one instance share one `RegionHeap` and one isolation domain; `other` is accessible only via `public` methods and lock-free deeply immutable `public let` (`Frozen`) fields.
  * **`link T` Confinement:** `link T` (`multiple mut ptr T`) is permitted strictly inside `isolated object` bodies, `isolated` methods, `init`, `deinit`, and `struct`/`union`/`alias` declarations in its `where` clause (never in `where` function signatures or `public`/`init`/`operator`/`type Assoc` signatures). `where`-declared structs/unions may hold `sync (const | mut) ptr` under normal structural rules, but mixing `link T` with sync in the same `where` type (or any composite) is rejected; `alias` merely resolves transparently. Allocating or mutating through `link T` requires a mutable context (`mutating fn`, `init`, `deinit`, or default field initializer).
  * **Teardown Order:** `deinit` runs first (while `RegionHeap` is still live), then direct fields drop in reverse declaration order, and finally `RegionHeap` reclaims all internal `link T` nodes (freeing any `single` allocations and decrementing any `multiple const ptr` refcounts owned by those nodes).
  * **Restrictions:** Built-in `==`/`!=`, direct `print`/`println`, and `comptime` construction/method execution are rejected on `isolated object`.

See [docs/language/ISOLATED_OBJECTS.md](language/ISOLATED_OBJECTS.md) for the full isolation and `link T` specification.

---

## 9. Scoped Borrowing, Local Views & `@lifetime`

`view T` and `mut T` are second-class, stack-scoped borrows (`!Escapable`, `NoDeinit`): callers retain ownership, and borrows cannot outlive the scope or parameter provenance from which they originate.

### Direct Borrows & 2-Level Nested Borrows

* **`view T`:** Deeply immutable, `Copyable` within scope. Accepts ordinary values, `single (const | mut) ptr T`, `multiple const ptr T`, `link T` (inside `isolated object`), `mut T`, `view T`, and `isolated object`. Rejects `synchronized object` and any `T` with `containsSync(T)`—including `sync (const | mut) ptr T`, built-in containers/struct/local struct/union holding sync, 2-level `view (single mut ptr AppContext)`, and generic `view T`/`mut T` instantiations (both are unborrowable).
* **`mut T`:** Exclusive read-write borrow (`!Copyable`). Call sites write `mut <place>`. Values accessed through or containing `link T` always pass by reference (never copy-in/copy-out). Reading a `link T` field through `view T` or `mut T` downgrades to `view` (and read-locks a `mut T` root for the derived view's scope). Whole-target assignment/rebinding (`x := rhs`) writes through the borrow and is supported for `mut T` parameters, `let m: mut T` bindings, `for mut x` bindings, and 2-level `mut (single (const | mut) ptr U)` / `mut (multiple const ptr U)` / `mut (link U)` slots; overwriting an owned pointee or pointer slot drops the old value before storing the new one. Field mutation remains deeply immutable through `mut (single const ptr U)` and `mut (multiple const ptr U)`, and downgrades to `view` through `mut (link U)`.

```lila
@effects(Contained)
fn reset(x: mut Int) { x := 0 }

fn main() {
    var n := 5
    reset(mut n)                        // n == 0
    let m: mut Int := mut n
    m := 9                              // writes through the borrow; n == 9
}
```
* **Direct Local Borrow Aliases:** `let v: view T := <place>`, `let m: mut T := mut <place>`, and `let m: mut T := arr.atMut(0)` hold lexical borrow locks for the rest of the `let`'s block. `var` is forbidden on bare borrow bindings.
* **Primitive Borrow Auto-Deref:** Local borrows (`view`/`mut`) of numeric primitives, `Bool`, and `String` auto-dereference in built-in arithmetic, comparison, logical, bitwise, concat, unary operators, and explicit numeric conversions (`Int(x)`, `Float64(x)`). Direct escape into a non-pointer target (such as `return v` where the return type is `Int`) remains forbidden.
* **2-Level Nested Borrows:** `view/mut (single (const | mut) ptr U)`, `view/mut (multiple const ptr U)`, and `view/mut (link U)` (inside `isolated object`) are valid, disambiguated from `view (P) -> R` closures by `->` lookahead, and auto-dereference on member/method access. On `mut (single const ptr U)` and `mut (multiple const ptr U)`, the pointee `U` stays deeply immutable; traversing fields through `mut (link U)` downgrades to `view`. Whole-slot assignment/rebinding (`slot := rhs`) through bare `mut` bindings (including `mut (single (const|mut) ptr U)`, `mut (multiple const ptr U)`, and `mut (link U)`) is supported as a write through the borrow and drops the old owned pointee before storing the new one.

### Local Composite Views (`local object` / `local struct`)

Prefixing a composite declaration with `local` (`local object Slice<T>`, `local object MutSlice<T>`, `local struct ScopedCtx`) allows it to store `view`/`mut` and other local composite fields; type annotations write `local TypeName`. Non-local composites cannot store local types unless declared with `<local? T>` (see [Section 10](#locality-polymorphic-generics-local-t)). Copyability is orthogonal to locality: `local Slice<T>` is `Copyable` within scope, while `local MutSlice<T>` is `!Copyable` because it holds a `mut` borrow. **Sync fields in local composites:** A Copyable `local struct ScopedCtx { data: local Slice<Int>; metrics: sync mut ptr Metrics }` passes by value copy carrying the `local Slice`'s lexical Read-lock provenance (still `!Escapable`); a `!Copyable` `local struct MutScopedCtx { win: local MutSlice<Int>; metrics: sync mut ptr Metrics }` is excluded from the borrow-only mutable local partition (`!containsSync` required for Exclusive auto-reborrow) and must be passed with `take` into non-take parameters (moving it keeps backing borrow locks active until block exit). `let` freezes the composite slots but reading the sync handle field yields an independent handle copy, so `scoped.metrics.increment()` stays allowed through `let`/rvalues while reassigning `scoped.metrics := ...` requires `var` or `deinit`'s implicit mutable `self` (see [`let` sync-handle copy exception](#variable-declarations--reassignment)).

### Declaration-Local `@lifetime(...)` Provenance

Functions and methods returning any `!Escapable` value tie the return value's lifetime directly to input parameters using `@lifetime(...)`:

```lila
@lifetime(a, b)
fn pickSlice(a: view Array<Int>, b: view Array<Int>, useFirst: Bool) -> local Slice<Int> {
    if useFirst {
        return a.asSlice()
    }
    return b.asSlice()
}

fn splitAndScale(nums: mut Array<Int>) {
    {
        let (var left, var right) := nums.splitAtMut(2)  // Exclusive lock on `nums`, sibling-disjoint
        left[0] := left[0] * 10
        right[0] := right[0] * 10
    }                                                    // Both slices drop -> `nums` unlocked
    let ro := nums.asSlice()                             // Read lock on `nums`
    println(ro.count())
}
```

* **Method Defaults:** On `object`, `local object`, `isolated object`, and `union`, non-mutating methods returning a local type default to `@lifetime(self)`; `mutating fn` methods default to `@lifetime(mut self)`. Returning a mutable local view requires `@lifetime(mut ...)` or `@lifetime(copy ...)` on a mutable local source. **ContainsSync union rejection:** Non-mutating `fn` methods on a Copyable containsSync union pass `self` by value copy, so returning any `!Escapable` borrow/local derived from that copy—including `@lifetime(self)`/`@lifetime(mut self)`, explicit `@lifetime(...)`, or a `take fn` returning a borrow into consumed `self`—is a compile-time error; on a `!Copyable` containsSync union, non-consuming user `fn` methods are rejected outright (use `take fn` or consuming `match take`). Built-in tag metadata predicates (`Optional`/`Result`/channel result `is*`) remain exempt.
* **Free Functions:** Must explicitly list every provenance parameter in `@lifetime(...)` (unless `@lifetime(immortal)` applies).
* **`@lifetime(immortal)`:** For read-only local views backed solely by empty views (`emptySlice<T>()`, `emptyStringSlice()`), string literals, immutable top-level `let` globals of `Frozen` type, or other `@lifetime(immortal)` calls—locking no caller argument. Forbidden on mutable local return types.
* **Two-Component `@lifetime(copy source)` Provenance:** Every local value tracks `inherited` (ancestor containers and outer intermediate mutable sources) and `cursorLock` (co-existence lock on an immediate mutable source while both remain alive):
  * Immutable source → Read-only result: no `cursorLock`; `inherited` carries Read locks. (Immutable → Mutable is a compile error.)
  * Mutable source → Read-only result (e.g., `ms.slice(...)`, `ms.tryAt(...)`, `ms.iter()`): Read `cursorLock` on `source` + Read locks on `inherited`.
  * Mutable source → Mutable result (e.g., `ms.mutSlice(...)`, `ms.atMut(...)`, `ms.iterMut()`): Exclusive `cursorLock` on `source` (skipped on self-narrowing `ms := ms.mutSlice(...)`) + Exclusive locks on `inherited`.
  * **Single Upward-Transfer Boundary:** Function `return` is the only upward-transfer boundary. Returning destroys function-local sources (releasing their `cursorLock`) while transferring `inherited` outward in full. Inside `@lifetime(copy source)`, every returned borrow must trace strictly to `source`'s local fields (never to owned/non-local fields of `source`).
* **Universal `self` / `mut` Escape Guard:** Outside `fn init(...)`, assigning into a field of `self` (`self.val := rhs`) or a `mut` parameter (`p.first := rhs`) is allowed only if every root in `rhs`'s provenance is already a subset of the destination's provenance (or immortal, e.g., `None`).
* **`isolated object` & `synchronized object` Boundaries:**
  * `isolated object` methods integrate with `@lifetime(...)`, placing Read/Exclusive locks on the receiver (and `single const ptr` to `isolated object` allows non-mutating `@lifetime(self)` calls). Returning a borrow derived through internal `link T` from a `public` method is rejected (permitted inside `isolated` methods and `where` helpers).
  * No method on a `synchronized object` (`public` or `isolated`) may declare `@lifetime(...)` or return any `!Escapable` type, because monitor locks release on return.

### Exclusivity & Lexical Borrow Locks

* **Within-Call Exclusivity:** Any mutable access (`mut x`, `mutating fn` receiver, or `mut` argument) cannot overlap any other access to the same variable or a path inside it (`arr.appendAll(arr)`, `box.appendFrom(box.items)`, `merge(mut a, a)` are compile errors). Mutating methods check receiver vs. arguments against `self`.
* **Lexical Borrow Locks:** Binding a local borrow locks its root provenance until the binding leaves lexical scope:
  * **Read lock:** Permits concurrent reads and additional read-only views; rejects mutations, mutable views, and `take`.
  * **Exclusive lock:** Rejects all direct reads, writes, borrows, and `take` on the locked root (access goes solely through the exclusive borrow or nested reborrows).
* **Disjoint Field & Sibling Exclusivity:** Distinct fields of a local struct (`pair.left` vs. `pair.right`) and bindings destructured from a local tuple (`let (var left, var right) := arr.splitAtMut(mid)`) form disjoint lock groups that can be mutated and sub-split concurrently while keeping the backing root locked.
* **Mutable Globals & Borrow Locks:**
  * Passing a mutable global as a read-only borrowed argument/receiver into a call with `Globals.Write`/`Globals`, or as a `mut` argument/receiver into any `Globals*` call, is rejected.
  * While a mutable `var` global holds an active Read lock, calls with `Globals.Write`/`Globals` fail (`Globals.Read`, `Outside`, `Pure`, `Contained` allowed). While it holds an Exclusive lock, all `Globals*` calls fail.
* **Single Lock Root for `isolated object` / `link T`:** Because internal `link T` nodes may alias, `self`'s isolation domain acts as one lock root: multiple `view` borrows in one call are allowed; one `mut` borrow in a `mutating fn` is allowed; `mut` + `mut` or `mut` + `view` from `self` in the same call are rejected. Passing `link T` directly into an `isolated` method on `self` (`self.linkNodes(self.head, self.tail)`) is permitted.

See [docs/language/BORROWING_AND_LIFETIMES.md](language/BORROWING_AND_LIFETIMES.md) for full borrowing and lifetime rules.

---

## 10. Typespecs & Generics

Typespecs are compile-time-only contracts describing capabilities, numeric categories, operators, and behavioral requirements. They introduce zero runtime polymorphism or dynamic dispatch.

### Built-In Capability & Numeric Typespec Lattice

LILA pre-defines nine **sealed, compiler-derived** typespecs: four orthogonal capability typespecs (`Escapable`, `Copyable`, `NoDeinit`, `Frozen`) and five numeric category typespecs (`SignedInt`, `UnsignedInt`, `Integer`, `FloatingPoint`, `Number`).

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

* **Implications:** `Copyable => NoDeinit`, `Frozen => Escapable & Copyable & NoDeinit`, `Number => Frozen & Equatable & Comparable & Hashable`. `Escapable` is strictly orthogonal to both `NoDeinit` and `Copyable`.
* Built-in sealed typespecs cannot be redefined or listed in `implements`; user typespecs may compose them freely (`typespec Key = Escapable & Copyable & Equatable & Hashable`).

| Built-In Typespec | Membership Summary |
| :--- | :--- |
| `Escapable` | Satisfied by types that may outlive their declaring lexical scope (`!isLocal(T)`). Implicitly required on every unannotated `<T>` and every associated type requirement. |
| `Copyable` | Satisfied by types copyable implicitly without violating unique ownership, exclusivity, or `deinit` (`Copyable => NoDeinit`). Includes primitives, `view U`, `local Slice<T>`, `local SliceIter<T>`, `local StringSlice`, `multiple const ptr U`, `sync (const \| mut) ptr C`, `link U`, and plain/local closures; composites (`struct`/`local struct`/`union`), containers, tuples, and unboxed closures derive `Copyable` structurally from fields/variants—so a composite of Copyable fields (including sync handles) is `Copyable` and copies by value (handle refcounts incremented). Excludes `single (const \| mut) ptr`, `mut U`, `MutSlice<T>`, `MutSliceIter<T>`, `deinit` types, bare `isolated object` / `synchronized object`, `Invocation`, `LiThreadHandle`, and channel endpoints. |
| `NoDeinit` | Satisfied by types running no custom `deinit` or deterministic resource teardown on drop (decoupled from escapability). Includes primitives, `view U`, `mut U`, `Slice<T>`, `MutSlice<T>`, `SliceIter<T>`, `MutSliceIter<T>`, `StringSlice`, `multiple const ptr U`, `sync (const \| mut) ptr C`, and `link U`; composites of `NoDeinit` fields/variants (including sync handles) satisfy `NoDeinit`; `single (const \| mut) ptr U` satisfies `NoDeinit` iff `U: NoDeinit`; excludes `deinit` types (e.g., `Guard<view Int>`), `Invocation<R>`, `LiThreadHandle<R>`, and channel endpoints. |
| `Frozen` | Satisfied by deeply immutable, copyable, escapable, thread-safe types (`Frozen => Escapable & Copyable & NoDeinit`). Permits primitives, `String`, `Range`/`ClosedRange`, `Array`/`FixedArray`/`Optional`/`Result`/tuples of `Frozen` (`Void` in `Result<Void, E>` acts as `Frozen`), `multiple const ptr U`, non-ambient **plain 1-word function pointers** `(P...) -> R` (and `multiple const ptr ((P...) -> R)`), non-ambient **unboxed** `Callable` values (`__LilaFnItem_*` and `__LilaClosure_N` with all-`Frozen` captured fields and `Pure`/`Contained` body), and deeply immutable copyable value composites. **Structurally false whenever `containsSync(T)`**—a composite/container/tuple/closure holding any sync handle is never `Frozen` even when `Escapable & Copyable & NoDeinit`. Excludes erased closure types (`single const ptr (P...) -> R`, `view (P...) -> R`), `CallableMut`/`CallableOnce` closures, `single (const \| mut) ptr`, `link T`, `sync (const \| mut) ptr`, containsSync composites/containers/closures, local types, `isolated object`, `synchronized object`, `Invocation`, `LiThreadHandle`, channel endpoints, and ambient-effectful/non-`Frozen`-capturing closures. |
| `SignedInt` / `UnsignedInt` / `Integer` / `FloatingPoint` / `Number` | `Int8..Int64` / `UInt8..UInt64` / `SignedInt \| UnsignedInt` / `Float32 \| Float64` / `Integer \| FloatingPoint` |

Concrete numeric types provide `zero`, `one`, `min`, `max`, and `bitWidth: Int`; `Float32`/`Float64` additionally provide `infinity` and `nan`. `bitWidth` is the storage width (8/16/32/64), including sign and exponent bits for floats. `min` is the most negative finite value for signed integers and floats, and zero for unsigned integers. The same constants are available through constrained type parameters (`T: Number`, `Integer`, `SignedInt`, `UnsignedInt`, `FloatingPoint`, or aliases/compositions); `infinity`/`nan` require a floating-point-guaranteeing bound. For example:

```lila
println(Int.max)          // 9223372036854775807
println(UInt8.min)        // 0
println(Float.infinity)   // inf
println(Float.nan != Float.nan) // true

fn zero<T: Number>() -> T = T.zero
fn bits<T: Number>() -> Int = T.bitWidth
```

### Built-In `Callable`, `CallableMut` & `CallableOnce` Typespecs

LILA provides a three-tier sealed, compiler-derived callable hierarchy (orthogonal to `Escapable`) for zero-allocation generic callable bounds, `&` intersection aliases, and associated type constraints:

```text
Callable(P...) -> R  <:  CallableMut(P...) -> R  <:  CallableOnce(P...) -> R
```

```text
[@effects(...) | @banEffects(...)] (Callable | CallableMut | CallableOnce)(P1, P2, ...) -> R
```

```lila
typespec Mapper<In, Out> = @effects(Contained) Callable(take In) -> Out & Frozen

@effects(Pure)
fn mapPair<T, U, F: @effects(Pure) Callable(T) -> U>(a: T, b: T, f: F) -> (U, U) {
    return (f(a), f(b))
}

fn runTwiceMut<F: CallableMut() -> Int>(mut f: F) -> Int {
    return f() + f()
}

fn runOnce<R, F: CallableOnce() -> R>(take f: F) -> R {
    return f()
}
```

* **Three tiers & call-site obligations:**
  * `Callable(P...) -> R`: read-only (`self` borrowed as `view`), callable repeatedly without `mut`/`take`.
  * `CallableMut(P...) -> R`: mutating (`mut self`), callable repeatedly; mutable closures (capturing `mut` locals, calling `mutating` methods, or mutating captured `var` bindings) infer `CallableMut`, and callers pass/invoke them with `mut`.
  * `CallableOnce(P...) -> R`: consuming (`take self`), callable at most once; closures performing `[take x]` owned moves out of captured non-copyable state infer `CallableOnce`, and callers pass/invoke them with `take`.
  * Subtyping follows `Callable <: CallableMut <: CallableOnce`, so a read-only function item or `Callable` satisfies `CallableMut` and `CallableOnce` bounds automatically.
* **Validity & sealing:** Explicit `-> R` required; `R` must satisfy `Escapable` (parameter slots `Pi` may be `!Escapable`). Unannotated `<F: Callable*(...)>` implicitly requires `F: Escapable`; `<local? F: Callable*(...)>` accepts both escapable and local callables (including `view`/`mut` captures). Forbidden in `implements` and `|` union bounds. Conflicting callable intersections are rejected at declaration time; same-signature intersections combine tiers (narrowest) and effect contracts (`reqA ∩ reqB`).
* **Parameters & `Callable*(take P)`:** Positional-only (no labels or defaults); accepts by-value `T`, `take T`, `view T`, or `mut T`. Concrete `single (const | mut) ptr` parameters must write `take` (bare single-pointer parameters are declaration errors; use `view U` to borrow). Generic `Callable*(take P)` accepts by-value `P` when `P` is `Copyable`, and requires `take P` when `P` is `!Copyable`; untyped closure literals must write `fn (take x) = ...` for non-copyable take slots and may omit `take` for copyable instantiations. Non-`take` parameters auto-borrow read-only and never consume, except Copyable containsSync composites (which pass by value copy and are never auto-borrowed). **`Callable*(view P)`** requires `!containsSync(P)`: a concrete by-value or auto-borrowed `P` (no `take`, no `mut`) satisfies a required `view P` slot when `P: Escapable` and not sync-bearing; passing a by-value `AppContext` to a required `view AppContext` slot is rejected. Matching is contravariant in parameters and covariant in return type.
* **Plain function pointers vs. erased closures (5 expected-type contexts):** Plain `(P...) -> R` (and `view ((P...) -> R)`, `single const ptr ((P...) -> R)`, `multiple const ptr ((P...) -> R)`) are 1-word, `Copyable`, `NoDeinit` C-compatible function pointers accepting only non-capturing function items or 0-capture closures. Erased closures (`single const ptr (P...) -> R`, owned non-copyable, heap-allocated; `view (P...) -> R`, local borrowed) are distinct types (`reflect.kind(pointee) == "erasedClosure"`). Closure literals and explicit boxing of read-only `Callable` values into erased closure types or `single const ptr Invocation<R>` occur only in the five expected-type contexts:
  1. Annotated `let`/`var` binding (`let f: single const ptr (Int) -> Int := fn [x] (y) = x + y`).
  2. Call argument to a parameter of that erased type.
  3. `return` expression matching the enclosing function's return type.
  4. Typed field initializer / constructor argument / collection element / tuple element with that expected type.
  5. Explicit newtype conversion wrapper (`MyCallback(expr)`).
  * Boxing a `CallableMut` or `CallableOnce` value into `single const ptr (P...) -> R`, or silently boxing a capturing unboxed closure variable, is a compile error; use generic `CallableMut`/`CallableOnce` bounds or `single const ptr Invocation<R>`. Every captured field of an erased box must satisfy `deinitEffects(field) ⊆ boxEffects` (and `satisfiesPureDeinit` for `@effects(Pure)` boxes).
* **Effect contracts & bidirectional inference:** Annotated `Callable*` bounds enforce `concreteEffects ⊆ reqEffects`. Unannotated bounds are effect-agnostic (deferred parametrically and checked at monomorphization; monomorphized unboxed callables follow direct-call rules inside `@effects(Pure)`). Closure literal arguments (including via `|>`) receive resolved parameter types from earlier arguments, infer return type and minimal non-`Globals` effects (unless annotated), unify against `R`, and bind `F := __LilaClosure_N`.


### Behavioral, Marker & Sealed Typespecs

```lila
typespec ValueContainer = object {
    type Element: Number
    fn first() -> Element
}

typespec Addable = object {
    operator +(a: Self, b: Self) -> Self
}

typespec Serializable   // Nominal marker typespec (no body)

object DeviceHandle { public fn close() {} }
object PipeHandle { public fn close() {} }

sealed typespec KernelHandle for DeviceHandle, PipeHandle = object {
    fn close()
}

object UserId implements Comparable, Hashable {
    public let value: UInt64

    public fn compare(other: UserId) -> Int {
        if self.value < other.value { return -1 }
        if self.value > other.value { return 1 }
        return 0
    }

    public fn hash() -> UInt64 = self.value
}
```

* **Built-In Behavioral Typespecs (Effect-Agnostic):** `Equatable` (`operator ==`, `operator !=` with the default `!= = not (a == b)`), `Comparable` (`fn compare(other: Self) -> Int`), and `Hashable` (`fn hash() -> UInt64`) are pre-defined with **unannotated (effect-agnostic)** requirements and cannot be redefined. Types with compiler-provided structural/primitive equality keep those built-in operators authoritative; explicit `!=` overrides the default. Built-in scalars carry compiler-registered `@effects(Pure)` conformances (`Int*` → `Equatable, Comparable, Hashable, SignedInt, Integer, Number`; `UInt*` → `... UnsignedInt, Integer, Number`; `Float*` → `... FloatingPoint, Number`; `String`, `Bool` → `Equatable, Comparable, Hashable`), exposing `.compare(other) -> Int` (`-1`/`0`/`1`, `false < true`) and `.hash() -> UInt64`.
* **`Formattable` (`std.string`, re-exported by `std.prelude`):** A stdlib behavioral typespec `typespec Formattable = object { fn format(out: mut StringBuilder) }` whose unannotated requirement is effect-agnostic. Built-in scalars (`Int*`, `UInt*`, `Float*`, `Bool`, `String`) and `local StringSlice` carry compiler-registered conformances. User `object`, `local object`, `isolated object`, `synchronized object`, and `union` types may `implements Formattable`; `struct`/`newtype` cannot declare methods and use structural fallback. Formatting pointer/borrow types follows the auto-deref rules of `fmt"..."`. `std.string.toString<local? T: Formattable>(value: T) -> String` is the corresponding `@effects(Pure, Adapts)` convenience helper. Effects of a custom `format` implementation propagate through `@effects(<Base>, Adapts)` at call sites.
* **Behavioral Requirements & Default Implementations:** Specified via `= object { ... }` (associated types, `public` `let`/`var` fields without defaults, `[mutating]` / `take` `fn` methods, `static let`/`static fn` requirements, and `operator` signatures). `fn` / `mutating fn` / `take fn` / `static fn` requirements may declare trailing method type/`comptime` parameters (`fn push<Down: Sink<Out>>(take item: In, down: mut Down) -> Bool`, `fn drain<comptime N: Int>(x: Int) -> Int`, `static fn build<T: Formattable>(value: T) -> Self`), including `<local? U>`, self-referential bounds (`<T, S: Sink<T>>`), and `Self`/`Self.Assoc` references; `operator` requirements remain non-generic. Any `fn` / `mutating fn` / `take fn` / `static fn` / `operator` requirement may optionally provide a default implementation with a block body or an expression body (`-> ReturnType = expr`); fields, `static let`, `init`, `deinit`, `private`/`isolated` members, default parameter values, and method-level `where` clauses are not allowed in v1. Defaulted requirements remain ordinary interface requirements: annotations such as `@effects(Pure)` and `@lifetime(...)` constrain every implementation, generic callers may rely on them, and reflection sees the member. An unannotated default is effect-agnostic at the interface and its effective effects are computed for each implementing type (including through calls to effect-agnostic requirements).
  * Default bodies may access only `Self` members declared by their typespec (or refined parent typespecs), never private/isolated state or `where` types of an implementor. Free functions, constants, and types resolve in the declaring module of the `typespec`, so private module helpers work consistently across modules.
  * A conforming type overrides a default simply by declaring a matching `public` member; no `override` keyword exists. Overrides must satisfy the normal conformance contract. A refining typespec (`B = A & object { ... }`) replaces a parent default with its own body; a shared ancestor default inherited through a diamond is unambiguous. Two distinct inherited default bodies for the same member are a compile-time conflict unless the implementing type overrides the member or a refining typespec resolves it (the typespec itself remains a valid bound). Default methods may call one another and may recurse; there is no `super`-style way to invoke a replaced default.
  * Defaults participate through ordinary union typespec rules: a member is available through `A | B` only when every alternative supplies it. Inherited defaults are callable through concrete, generic, local, isolated, struct/newtype (field-free), union, and synchronized-object paths. Synchronized objects receive defaults only when they satisfy monitor restrictions (no `take fn`, no `operator`, no `@lifetime`, no `!Escapable` return, and effective effects within the monitor ceiling); the implementation runs inside the object's monitor lock. `@strictness` checks a default body once at its `typespec` declaration site; inherited defaults do not emit per-implementor strictness warnings. Built-in `Equatable` supplies `operator !=(a: Self, b: Self) -> Bool = not (a == b)` as a default, so types implementing only `==` conform while an explicit `!=` (or compiler-provided primitive/newtype operator) overrides it.

  ```lila
  typespec Contiguous<T> = object {
      @effects(Pure) fn count() -> Int
      @effects(Pure) fn isEmpty() -> Bool = self.count() == 0
  }

  typespec Parseable = object {
      static fn parse(text: String) -> Optional<Self>
      static fn isValid(text: String) -> Bool = Self.parse(text).isSome()
  }

  typespec Equatable = object {
      operator ==(a: Self, b: Self) -> Bool
      operator !=(a: Self, b: Self) -> Bool = not (a == b)
  }

  struct Rect implements HasArea { width: Int; height: Int } // inherits area() from field requirements
  newtype UserId = UInt64 implements Equatable             // built-in ==/!= satisfy Equatable
  object Parser implements Parseable {
      public static fn parse(text: String) -> Optional<Parser> { /* ... */ }
      // isValid(text) is inherited
  }
  ``` A `let` field requirement accepts `let` or `var`; a `mutating fn` requirement accepts `mutating` or non-mutating; `static` functions cannot be `mutating` or `take`. Static requirement dispatch through a constrained type parameter uses `T.member(...)`/`T.member` and matches the concrete owner's public static member during monomorphization.
* **Composition (`&`, `|`) & Transitivity:** Intersection `A & B` (higher precedence) requires both (explicit effect contracts override effect-agnostic ones; two explicit contracts intersect `reqA ∩ reqB`); union `A | B` (lower precedence, cannot appear in `implements`) requires either (effect-agnostic if either branch is; otherwise union `reqA ∪ reqB`). Transitive conformances are automatic (`Sequence = Container & Iterable` implies `Container`).
* **Complete Type Declarations & Explicit `implements`:** Every type defines all fields, methods, operators, and conformances in one declaration—no external extensions, no retroactive conformances, and no structural duck typing (structural `for..in` over `count()` + `get(Int)` is the sole legacy exception). Duplicate or redundant transitive conformances are compile errors; diamond refinement (`A = Base & X`, `B = Base & Y`) is permitted.

### Generics, `<local? T>` & Sub-Contracting

```lila
@lifetime(copy a, copy b)
fn pick<local? T>(a: T, b: T, first: Bool) -> T {
    if first { return a }
    return b
}

fn maxVal<T: Comparable>(a: T, b: T) -> T {
    if a.compare(b) >= 0 { return a }
    return b
}
```

* **Type Inference & Monomorphization:** Type arguments can be passed explicitly or inferred from arguments, expected types, and constrained type parameters. Generic bodies are checked parametrically at declaration time and monomorphized statically at compile time. Calls to **effect-agnostic** typespec requirements are deferred parametrically and effect-checked at monomorphization against the concrete implementation; generic `isolated` fields of unconstrained `T` and containsSync checks are likewise finalized at monomorphization. `struct`/`local struct`/`union` generic instantiations permit substituted fields/variants containing sync (structural least-fixed-point `containsSync` over concrete substituted fields, cycle-safe; phantom arguments that never occur in stored fields do not contribute), while generic object fields, `Deque`/`Map`/`Set` object collections, `single const ptr T`, and `newtype` (direct, alias, or generic instantiation) reject containsSync substitutions at monomorphization. `alias` is transparent.
* **Generic Instance Methods (Tier 1):** Object/local/isolated/synchronized `fn`/`mutating fn`/`take fn` and union `fn`/`take fn` methods may declare method type/comptime parameters after the method name (`public fn map<U>(...) -> U`, `fn repeat<comptime N: Int>(...)`). Call-site type arguments are inferred or supplied explicitly (`receiver.method<T>(...)`; partial leading explicit arguments infer the rest), work through `|>`, and may target `invocation receiver.method<T>(...)`. Generic `init`, `deinit`, custom `operator`, and generic `operator` requirements in typespecs are forbidden, as are first-class bound generic method values. Method bodies are checked parametrically and monomorphized per concrete receiver/method type arguments; `@effects(..., Adapts)`, `@lifetime`, `where` helpers, local object/union types, receiver auto-deref, synchronized monitor rules, and `containsSync` union checks apply to each specialization. Static generic methods support explicit `<...>` (`Type.method<T>`, `Box<Int>.method<T>`) and reflection. See [docs/language/GENERIC_METHODS.md](language/GENERIC_METHODS.md).
* **Generic Typespec Method Requirements (Tier 2):** Behavioral and sealed typespec `fn` / `mutating fn` / `take fn` / `static fn` requirements may declare method type/`comptime` parameters, `<local? U>`, self-referential bounds, and `Self`/`Self.Assoc` signatures. Conformance requires exact generic arity/order/kind layout, matching `<local?>` polarity, alpha-equivalent canonical bounds (after transparent alias expansion and `&`/`|` reordering), matching receiver/static mode, ownership modes, signature, `@lifetime`, and effect contracts; generic `take U` requirements normalize to by-value when `U` is concretely `Copyable`. Contravariant bound-weakening is intentionally deferred (a looser or stricter implementing bound is rejected). Same-name generic requirements in `A & B` must be alpha-equivalent or the intersection is a declaration-time conflict; `A | B` dispatch requires alpha-equivalent branch signatures and combines effect contracts as usual. Constrained calls (`s.push<...>(...)`, `T.build<...>(...)`) resolve labels against requirement parameter names and support inference, explicit/partial leading method arguments, expected-return inference, `|>`, and `invocation`; specialization is monomorphized with zero runtime dispatch and uses the same 32-level recursion guard. Generic requirements support default bodies; Adapts implementations enforce `<Base> ⊆ reqEffects` at implements time and specialized effects against explicit contracts at concrete specialization. See [docs/language/TYPESPECS_AND_GENERICS.md](language/TYPESPECS_AND_GENERICS.md#generic-typespec-method-requirements-tier-2).

```lila
object Box<T> {
    public let value: T
    public fn init(value: T) { self.value := value }
    @effects(Pure)
    public fn map<U>(f: @effects(Pure) (T) -> U) -> Box<U> = Box<U>(f(self.value))
    public fn repeat<comptime N: Int>(x: Int) -> Int = x + N
}
fn main() {
    let b := Box<Int>(value: 4)
    println(b.map<String>(fn (x: Int) -> String = "v").value) // v
    println(b.repeat<3>(10))                                  // 13
}
```

* **Typespec Requirement Labels & Default Parameters:** Behavioral `typespec` method requirements may not declare default parameter values. Conforming methods must match exact parameter arity (extra defaulted parameters do **not** satisfy a shorter requirement), though matching-arity conforming methods may declare defaults on requirement-matching parameters. Calls through a constrained generic parameter (`fn run<P: Parser>(p: P)`) resolve argument labels against the **`typespec` requirement's** parameter names, while concrete calls resolve against the concrete method's parameter names and defaults.
* **Locality-Polymorphic Generics (`<local? T>`):**
  * Unannotated `<T>` implicitly requires `T: Escapable`.
  * `<local? T>` (preceding any `comptime` parameters) suppresses implicit `Escapable`, accepting both escapable and `!Escapable` types (including `view U`, `mut U`, local composites, `view (...) -> R` closures, and conditionally local types).
  * Valid bounds on `<local? T>` include `NoDeinit`, `Copyable`, and non-`Escapable`-implying behavioral/marker typespecs. Any bound equal to or implying `Escapable` (`Escapable`, `Frozen`, `Number`, etc.) on `<local? T>` is a declaration-time error.
  * Direct/mutual recursive unions cannot declare `<local? T>`. Explicit `view T`/`mut T` on a bare `<local? T>` parameter is rejected. The sync lift applies to `struct`, `local struct`, and `union` (concrete, `<T>`, `<local? T>`, recursive) — user `<local? T>` structs/unions may hold `sync (const | mut) ptr` fields; **objects** (`object`/`local object`/`isolated object`/`synchronized object`) and `newtype` still reject any containsSync form. A sync-bearing `<local? T>` value remains unborrowable (`view T`/`mut T` rejected) and `!Frozen`.
  * Passing a borrow-only mutable local (`mut U`, `local MutSlice<U>`) to a `<local? T>` value parameter or constructor (`Some(elem)`, `pick(m1, m2, flag)`) requires no call-site `mut` and holds an Exclusive `cursorLock`. Conditionally local types use stack-compatible inline storage, run `deinit` before releasing borrow locks, and permit `var` bindings on structs/unions (`var opt: Optional<view Int> := None`).
* **Compile-Time Generic Parameters (`comptime`):** Placed after all type parameters (e.g., `FixedArray<T, comptime N: Int>`, `comptime cmp: (T, T) -> Bool`). Cannot be inferred from value arguments and must be passed explicitly.
* **Effect & `@lifetime` Sub-Contracting:**
  * **Effects:** Unannotated typespec requirements are **effect-agnostic** (checked at monomorphization). Requirements annotated with `@effects(...)` or `@banEffects(...)` are hard contracts requiring `implEffects ⊆ reqEffects` (and `Pure` when required); an Adapts method implementing an explicit contract is checked lazily on contract use, and instantiating a generic bound requiring that explicit contract with a violating specialization is rejected immediately (including generic method specializations checked against their enclosing requirement contracts). Under `A & B`, an explicit contract takes precedence over an effect-agnostic requirement.
* **Adaptive Generic Side Effects (`@effects(<Base>, Adapts)`):** Generic functions, generic `where` helpers, and methods/init/operators on generic types may declare an explicit base effect set plus contextual `Adapts` to propagate the concrete effects of generic `Callable` invocations, behavioral typespec requirement calls, nested Adapts calls, and T-dependent generic drops to callers at monomorphization while still checking their own non-deferred body against `<Base>`. `Adapts` is forbidden on type headers, non-generic declarations, `main`, `deinit`, `comptime fn`, synchronized-object members, typespec requirements/function types/`Callable` bounds, and closures; bare `@effects(Adapts)` and `@banEffects(..., Adapts)` are `invalidAnnotation` errors. Pure structural rules, ownership/borrow rules, and non-deferred effects stay declaration-time; caller checks use the computed specialization summary (`Pure` callers allow Pure or caller-local `Contained` specializations; Pure-Read Conditions reject actual parameter/self mutations). Generic object/union header violations and explicit-contract violations fail lazily at first member/contract use (`[methodExceedsObjectEffects]`), not when naming/constructing the type. Closure bodies inherit an enclosing Adapts deferral context; omitted default expressions are excluded from callee summaries and checked against the caller when omitted. Function items and `Invocation<R>` carry specialized/stamped effects (and `Frozen` derives from specialized effects). See [SIDE_EFFECTS.md](language/SIDE_EFFECTS.md#8-adaptive-generic-side-effects-effectsbase-adapts).
  * **Lifetimes:** `@lifetime(immortal)` satisfies any requirement; `@lifetime(copy self)` satisfies `@lifetime(self)` and `@lifetime(mut self)`; `@lifetime(self)` satisfies `@lifetime(mut self)` when the return type contains no mutable local borrows.

See [docs/language/TYPESPECS_AND_GENERICS.md](language/TYPESPECS_AND_GENERICS.md) for the full typespecs and generics specification.

---

## 11. Side Effects, Purity & `@strictness`

LILA verifies memory-safety and ambient side effects statically via `@effects(...)` and `@banEffects(...)`. Effect checking semantics are identical at every `@strictness(...)` level.

### Effect Hierarchy

* **`Pure`** — Zero ambient effects and zero caller-visible mutation. Forbids `mut` borrow params, `take` params, `mutating fn`, `deinit` on `object` with ambient effects, and `synchronized object`. Permits local `var` mutation, local heap allocation + mutation, read-only access to `mut ptr` fields, direct calls to named `@effects(Contained)` helpers/methods and monomorphized unboxed callables (`Callable` bound to a function item or unboxed closure) whose mutated/taken targets are purely function-local (e.g., `for item in localArr.iter()` works on a local `var` array; indirect erased calls remain strict), and local `NoDeinit` values or `object`s with `@effects(Contained)` `deinit`. `struct` `deinit` is conservatively treated as impure in `Pure`. Drop-site `deinit` effects are checked against the enclosing callable's `allowedEffects` for all functions: owned locals, fresh temporaries, `_` destructuring discards, rvalue matches, nested fields, and containers whose `deinit` requires an effect outside the caller's bound are rejected (with `[pureViolation]` in `Pure` and a side-effect error in narrowed non-`Pure` callers).
* **`Contained`** — No ambient effects, but permits local/parameter/`self` mutation (internal `localMutation` bit; `mutating fn` with no ambient effects).
* **Four Orthogonal Ambient Domains** (flat child spelling—always write `IO.Console`, `Channels.Send`, `Threads`, `Sync.Read`; never `Outside.*` or `Concurrency.*`):
  1. **`Outside`** — External world:
     * `IO` (`IO.Console`, `IO.FileSystem`, `IO.Network`): `std.io` output uses `IO.Console`; `std.io.readLine` uses `IO.Console, Blocking`; `std.fs.*` uses `IO.FileSystem, Blocking`.
     * `Environment`
     * `Time` (`std.time.monotonicNow` / `unixTimestampMs` use `Time`; `std.time.sleep` uses `Time, Blocking`).
     * `Random`
  2. **`Concurrency`** — Cross-thread coordination & shared concurrent state:
     * `Channels` (`Channels.Send`, `Channels.Recv`): channel creation uses `Channels`; blocking ops add `Blocking`.
     * `Threads`: `std.threads.launch` uses `Threads`; `std.threads.join` uses `Threads, Blocking`.
     * `Sync` (`Sync.Read`, `Sync.Write`): non-mutating vs. mutating calls on external `sync (const | mut) ptr T` handles (lock-free `public let` `Frozen` reads, reentrant `self.helper()`, and copying/dropping sync handles inside composites emit no `Sync` effect; only monitor calls and `Sync`-deinit drops contribute).
  3. **`Blocking`** — Any operation that may park, sleep, or block the current thread/task.
  4. **`Globals`** — Top-level global memory (renamed from `State`; writing `State*` emits a migration error):
     * `Globals.Read`: reading or read-only borrowing a mutable `var` global, or reading any non-`Frozen` top-level `let` global. (Reading a `Frozen` top-level `let` global is effect-free.)
     * `Globals.Write`: whole-variable reassignment `g := expr` (when `expr` does not read `g`) or mutating through a non-`Frozen` global. Compound read-modify-write (`g.f := v`, `g[i] := v`, `mutating fn` on `g`, `mut g`, `for mut`, `take g`) requires both `Globals.Read` and `Globals.Write` (formatted as `Globals`).

### Default Permissions & Exact-Allowlist Rule

An explicit `@effects(...)` annotation replaces the default completely (it never merges with the default).

| Declaration / Context | Unannotated Default | Notes |
| :--- | :--- | :--- |
| Top-level / nested `fn`, methods on `object` / `local object` / `isolated object`, `union` methods | `@banEffects(Globals)` (`Outside, Concurrency, Blocking`) | Forbids `Globals`; permits external, concurrency & blocking effects |
| `object` / `local object` / `isolated object` / `union` headers | `@banEffects(Globals)` | Members inherit the type's bound unless explicitly narrowed |
| Behavioral `typespec` method / operator requirements & unannotated `Callable` bounds | **Effect-agnostic** | Checked at monomorphization; explicit annotations remain hard contracts |
| Function types, `Invocation<R>`, erased standalone closures | `@banEffects(Globals)` | Forbids `Globals` |
| Unboxed closure literals (inline or standalone) | Ceiling `@banEffects(Globals)`; infers minimal `Pure`, `Contained`, or non-`Globals` `usedEffects` | Explicit `@effects(...)` may opt into `Globals`, `Globals.Read`, or `Globals.Write`; unannotated exempt from `[missingEffects]` / `[broadEffects]` |
| Local argument closures (`map`, `withSlice`, etc.) | Body allows `Outside, Concurrency, Blocking`; infers `Pure`, `Contained`, or narrowed `usedEffects` | Keeps effect-free callbacks pure automatically |
| `where` helper functions | Inherits enclosing declaration's bound | May explicitly narrow; cannot widen |
| `synchronized object` | `@effects(Contained)` | Hard ceiling `@banEffects(Globals, Blocking, Threads, Sync)`; forbids `Pure`, `Globals`, `Blocking`, `Threads`, `Sync` |
| Top-level `fn main()` & REPL | All effects (`Outside, Concurrency, Blocking, Globals`) | Explicit `@effects(...)` or `@banEffects(...)` restricts `main()` |
| `comptime` functions / blocks / expressions | `@effects(Contained)` | Rejects all ambient effects (`Debug.println` allowed) |

* **Default Parameter Expressions & Pure-Read Conditions:** Every `defaultExpr` is checked at declaration time against the callee's effective declared side-effect bound (so a `@effects(Pure)` function's defaults must be `Pure`, while a `@effects(Time)` function may default `atMs: Int := unixTimestampMs()`). Default-expression effects also contribute to the callee's `usedEffects` for `@strictness` diagnostics (`[missingEffects]` / `[broadEffects]`). At call sites, every omitted default is checked against the caller's permitted effects, and inside Pure-Read Conditions (`if` / `else if`, `match` guards, `and` / `or` RHS) every omitted default must also satisfy Pure-Read rules.

### Forbidden-Effect Ceilings (`@banEffects(...)`)

`@banEffects(E1, E2, ...)` computes `LilaEffectSet.all - {E1, E2, ...}` (preserving `localMutation`):

* **Allowed positions (contract and ceiling positions only):**
  1. Behavioral `typespec` method and operator requirements.
  2. `Callable` typespec bounds (including after `&` in intersections) and first-class function types / callback parameters (`cb: @banEffects(Globals.Write) (Int) -> Bool`).
  3. `Invocation<R>` type annotations (`single const ptr @banEffects(Globals) Invocation<Int>`).
  4. Type headers (`object`, `local object`, `isolated object`, `synchronized object`, `union`; on `synchronized object`, the lowered set must exclude `Globals, Blocking, Threads, Sync`).
  5. Top-level entry `fn main()`.
* **Forbidden positions:** Ordinary concrete `fn` (including non-entry `fn main()` and `comptime fn`), `where` helpers, object/union methods, `init`, `deinit`, operators, and concrete closure literals.
* **Validation:** Mutually exclusive with `@effects(...)`. Empty `@banEffects()`, `Pure`, `Contained`, and `none` are parse errors. Subtracting all four ambient domains lowers to `@effects(Contained)` with a `[redundantEffects]` warning in `moderate`/`laborious`.

| Built-In Language Restriction | Equivalent Forbidden-Effect Mask |
| :--- | :--- |
| Unannotated `fn`, `object`, `union`, closures, function types, `Invocation<R>` | `@banEffects(Globals)` |
| Pure-Read Conditions (`if`/`else if`, `match` guards, `and`/`or` RHS) | `@banEffects(Globals.Write, Sync)` |
| Active mutable-global Read (`view`) borrow lock | `@banEffects(Globals.Write)` |
| Active mutable-global Exclusive (`mut`) borrow lock | `@banEffects(Globals)` |
| `synchronized object` ceiling | `@banEffects(Globals, Blocking, Threads, Sync)` |
| `std.threads.launch` invocation parameter | `@banEffects(Globals)` |

### Canonical Formatting & Object Effect Inheritance

Canonical order: `Pure` or `Contained`; otherwise **`Outside` → `Concurrency` (`Channels`, `Threads`, `Sync`) → `Blocking` → `Globals`**, collapsing full umbrellas (`IO`, `Outside`, `Channels`, `Sync`, `Concurrency`, `Globals`). Combining `Pure` or `Contained` with any other category is a parse error.

```lila
@effects(IO.Console, Globals)
object Logger {
    public fn log(msg: String) {        // Inherits IO.Console, Globals
        println(msg)
    }
    @effects(IO.Console)
    public fn printOnly(msg: String) {  // Narrows further
        println(msg)
    }
    @effects(Pure)
    public fn label() -> String = "logger"
}
```

Members declaring effects outside their enclosing object/union bound fail with `[methodExceedsObjectEffects]`.

### Strictness Profiles (`@strictness(easy | moderate | laborious)`)

`@strictness(...)` controls lint, documentation, and style diagnostics without altering type-system or effect soundness. Place it at the top of a file (before `module ...`, or at statement position `0` in an entry file when not immediately followed by an inline braced `module`), immediately before an inline nested `module Name { ... }`, via CLI (`--strictness=easy|moderate|laborious`), or in the REPL (`:strictness [level]`):

```lila
@strictness(moderate)
module my.app.core
```

| Check / Diagnostic | `easy` (default) | `moderate` | `laborious` |
| :--- | :--- | :--- | :--- |
| Unused local variables & pattern bindings (`unusedLocal`; `_` / `_prefix` exempt) | Warning | Warning | Compile error |
| Discarded `Result<T, E>` expressions (`discardedResult`) | Warning | Warning | Compile error |
| Unused callable parameters (`unusedParameter`; `_` / `_prefix` exempt) | Silent | Warning | Compile error |
| Unused `open` directives (`unusedOpen`) | Silent | Warning | Compile error |
| Unmutated `var` / non-mutating `mutating fn` (`unnecessaryMutability`; typespec requirements exempt) | Silent | Warning | Compile error |
| Missing `///` / `/** ... */` doc comments on `public` items (`missingDocumentation`) | Silent | Warning | Compile error |
| Prefix `try` on `Result<T, E>` (`tryForbidden`) | Silent | Silent | Compile error |
| Unexamined `Result<T, E>` values (`unexaminedResult`; `_`-discard rejected) | Silent | Silent | Compile error |
| Immediate `newtype` ↔ underlying implicit conversion (`implicitNewtypeConversion`) | Silent | Warning | Compile error |
| Nested non-capturing `fn` inside function body instead of `where` (`nestedNonCapturingFunction`) | Silent | Warning | Warning |
| Unannotated functions & method-bearing objects/unions (`missingEffects`) | Silent | Warning with canonical suggestion (exempts `where`, `= expr`, unannotated unboxed closures, annotated parents, `synchronized object`, field-only/variant-only types, `fn main()`) | Compile error (includes `= expr`; preserves `where`, unannotated unboxed closures, annotated-parent, `synchronized object`, field-only/variant-only types, and `fn main()` exemptions) |
| Duplicate or subsumed effects, duplicate `Adapts`, zero-adapting-ops `Adapts`, or full-universe `@banEffects` (`redundantEffects`) | Silent | Warning | Warning |
| Overly broad explicit `@effects(Outside)` or `@effects(Concurrency)` (`broadEffects`) | Silent | Silent | Warning (suppressed on unannotated unboxed closures, non-Adapts generics calling effect-agnostic typespecs/`Callable`, `@banEffects` headers, and `fn main()`; Adapts is checked against non-deferred `<Base>` usage) |
| Potentially trapping `TargetType(expr)` numeric conversion (`trappingNumericConversion`; lossless concrete/bounded-generic pairs, statically in-range untyped literals, and `newtype` wrap/unwrap exempt) | Silent | Warning | Warning |
| Declaration in a `where` module shadows an outer declaration (`whereShadowing`) | Warning | Warning | Warning |

* Explicit `@banEffects(...)` on a type header satisfies `[missingEffects]` for the header and its unannotated members. A default implementation in a behavioral `typespec` is checked under the strictness level at its declaration site; inheriting that default does not emit `[missingEffects]`, `[missingDocumentation]`, or `[broadEffects]` against the implementing type. Calls to effect-agnostic typespec requirements contribute `Pure` during parametric strictness analysis. Separately from `@strictness`, release builds (`-O` / `--release`) emit a `[debugPrintInRelease]` **warning** (never escalated to an error by `laborious`) for each `Debug.println(...)` call and strip it to a no-op.
* **Generic Callables with `comptime if` / `comptime match`:** Template-level lints (`unusedParameter`, `unnecessaryMutability` on `mutating fn`, `missingEffects`, `broadEffects`) are aggregated across all instantiated specializations so a parameter, mutating receiver, or effect used in one specialization is not falsely flagged because another pruned that branch; body-local lints (`unusedLocal`, `discardedResult`, `unexaminedResult`, `tryForbidden`, `debugPrintInRelease`) run per specialization strictly on the elaborated winning body.

### Warning Suppression (`@allow(...)`)

`@allow(id, ...)` suppresses active **warning-level** diagnostics lexically within an annotated declaration, statement, or block. It **never** suppresses compile-time errors — including escalating diagnostics when they become errors under `@strictness(laborious)` or error-only rules (`tryForbidden`, `unexaminedResult`).

* **Placement:** Allowed on declarations (including `[public] open`, `local struct`, `sealed typespec`, object `let`/`var` fields, associated type bindings, behavioral `typespec` requirements, `fn init`, `deinit`, `operator`, and `where` declarations), inline braced `[public|private|fileprivate] module Name { ... }` (in either order with `@strictness(...)`), and statements (including single-statement match arms and statement-level `where` clauses).
* **Ordering & reflection:** Parses before visibility/modifiers (`public @allow(...) fn` is a parse error). Doc comments (`///` and `/** ... */`) may appear before, between, or after prefix `@...` attributes. Multiple `@allow(...)` annotations union their IDs; duplicates deduplicate silently; unused `@allow(...)` stays silent. Excluded from `reflect.annotations` and `reflect.hasAnnotation`.
* **Forbidden positions:** File-level `@allow(...)` (before a braceless `module` header or standalone at position `0`), `else if`-level, parameter-level, pattern-level, expression-level, closure expressions, function types, and `Invocation<R>` types.
* **Always-warning IDs:** `trappingNumericConversion`, `broadEffects`, `nestedNonCapturingFunction`, `redundantEffects`, `debugPrintInRelease`, `whereShadowing`.
* **Escalating IDs** (suppressed only when `Warning`, never when `Error` in `laborious`): `unusedLocal`, `unusedParameter`, `discardedResult`, `unusedOpen`, `unnecessaryMutability`, `missingDocumentation`, `implicitNewtypeConversion`, `missingEffects`.

```lila
@allow(unusedOpen)
open std.math { sqrt }

@allow(missingDocumentation)
@strictness(laborious)
public module Helpers {
    @effects(Pure)
    public fn narrow(x: Int) -> Int8 {
        @allow(trappingNumericConversion)
        return Int8(x)
    }

    @effects(Pure)
    public fn pick(opt: Optional<Int>) -> Int32 {
        match opt {
            Some(v) => @allow(trappingNumericConversion) return Int32(v)
            None => return 0
        }
    }
}
```

See [docs/language/SIDE_EFFECTS.md](language/SIDE_EFFECTS.md) and [docs/language/STRICTNESS_LEVELS.md](language/STRICTNESS_LEVELS.md).

---

## 12. Concurrency (`invocation`, `std.threads`, `synchronized object`, `std.channels`, `std.parallel`, `std.parallel.pipe`, `std.parallel.batch`)

### Deferred Invocations (`invocation`, `Invocation<R>`, `execute`)

* `invocation f(args...)` evaluates `args...` (including labeled arguments and omitted default parameter expressions) eagerly left-to-right — explicit arguments first, then omitted defaults in declaration order, before any `take` commits — and produces a unique, single-use **unboxed invocation** (`CallableOnce() -> R`, zero heap allocation). It may target functions, closures, or `CallableOnce` values (with `invocation (take cb)(args...)` for `CallableOnce` / non-copyable targets).
* Passing `isolated` fields/state or targeting a nested local function captured by another nested function is rejected. `invocation` permits `view`, `mut`, and local composite arguments, tainting the invocation with local provenance and borrow locks so it cannot escape local scope or cross threads (in reflection, `reflect.isLocal(arg.type())` is `true` for captured local arguments, while `reflect.isLocal(single const ptr Invocation<R>)` is `false` because the handle type erases captured arg types; `std.threads.launch` inspects `reflect.fields` / `reflect.args`). Dropping an unexecuted invocation runs deterministic `deinit` on captured owned arguments in reverse order.
* **Explicit Erasure (`single const ptr Invocation<R>`):** In the five expected-type contexts, an unboxed invocation or `CallableOnce` boxes into `single const ptr Invocation<R>` (defaulting to `@banEffects(Globals)`). Narrower-effect invocations subtype wider ones. Constructing `invocation f<T>(...)` for an Adapts generic target stamps the concrete specialization's computed effects and `isPure` immediately; omitted default expressions are checked against the caller and do not widen the stamped target effects.
* **Pure `deinit` Rule:** An `Invocation<R>` satisfies pure-`deinit` requirements when its effect set is a subset of `@effects(Contained)` and all captured argument types satisfy pure-`deinit` (verified at `invocation` construction time inside `@effects(Pure)` callables).
* **`execute(take inv) -> R`:** Generic over `CallableOnce() -> R`; runs the bound call on the current thread after verifying the caller's permitted effects cover the invocation's effects.

### Threads (`std.threads.launch`, `LiThreadHandle<R>`, `std.threads.join`)

```lila
struct WorkItem {
    value: Int
}

@effects(Contained)
fn doubleWork(take item: single const ptr WorkItem) -> Int {
    return item.value * 2
}

fn threadDemo() {
    let item: single const ptr WorkItem := WorkItem(value: 21)
    let handle := std.threads.launch(invocation doubleWork(take item))
    let result := std.threads.join(take handle)
    println(result) // 42
}
```

* **`@effects(Threads) std.threads.launch<R, F: @banEffects(Globals) CallableOnce() -> R>(take job: F) -> single const ptr LiThreadHandle<R>`:**
  * Accepts unboxed invocations, `CallableOnce` closures, or boxed `Invocation<R>` without `take comptime` (via generic monomorphization and automatic caller-effect tracking for `reflect.callerPermitsSideEffect`).
  * Rejects `Globals*` jobs via its parameter bound; callers must permit `Threads` plus the job's effects (`reflect.callerPermitsSideEffect`).
  * **Comptime Transferability:** Accepts Escapable containsSync `struct`/`local struct`/`union` values and `sync (const | mut) ptr` handles (the shared `std.internal.checkTypeTransferable` check recursively inspects `reflect.fields`/`reflect.variants` and allows `ReflectPointerAccess.Sync`), subject to existing Globals-deinit, non-transferable-field, erased-closure, and invocation/thread-handle checks. Rejects `!Escapable` (`view`/`mut`/local) arguments, `Invocation`/`LiThreadHandle`, bare `isolated object`, standalone `link T` (`ReflectPointerAccess.Isolated`), erased closure types (`reflect.kind(pointee) == "erasedClosure"` — `single const ptr (P...) -> R`, `view (P...) -> R`) and containsSync captures stored in erased/boxed invocations, plain function pointers or unboxed callables permitting `Globals`, types whose `deinit`/`effectiveDeinitEffects` uses `Globals`, and any composite/container/tuple/unboxed-closure field containing non-transferable members (recursively inspecting tuples via `reflect.isTuple`, `reflect.tupleArity`, and `reflect.tupleElement`, and unboxed closures via `reflect.fields`). `single (const | mut) ptr` (including to a sealed `isolated object`), `multiple const ptr` of `Frozen`, `sync (const | mut) ptr`, non-`Globals` plain 1-word function pointers, and valid unboxed closures/function items transfer cleanly. `Invocation<R>` / `LiThreadHandle<R>` result payloads are not stored sync state, so a thread returning `AppContext` works when other checks pass; dropping an unexecuted job enforces captured `effectiveDeinitEffects` (including `Sync` against the caller's bound).
* **`@effects(Threads, Blocking) std.threads.join<R>(take handle: single const ptr LiThreadHandle<R>) -> R`:** Waits for completion and returns `R`. Dropping an unjoined `LiThreadHandle<R>` detaches cleanly and drops any owned result on completion; unhandled worker runtime errors fail the program with `threadError` (`LiThread-N`).

See [docs/language/INVOCATIONS_AND_THREADS.md](language/INVOCATIONS_AND_THREADS.md).

### Synchronized Objects (`synchronized object` & `sync (const | mut) ptr T`)

A `synchronized object` provides shared, heap-allocated mutable state guarded by a per-instance reentrant FIFO monitor:

```lila
synchronized object Counter {
    public let name: String          // Lock-free readable (`String: Frozen`)
    var count: Int := 0              // Implicitly `isolated`

    public fn init(name: String) {
        self.name := name
        self.count := 0
    }

    public mutating fn increment() {
        self.count := self.count + 1
    }

    public fn get() -> Int = self.count
}

fn monitorDemo() {
    let writer: sync mut ptr Counter := Counter("hits")
    let reader: sync const ptr Counter := writer   // Implicit one-way downgrade (no `take`)
    writer.increment()
    println(reader.name)                           // Lock-free read (no Sync effect)
    println(reader.get())                          // Monitor-guarded read (Sync.Read)
}
```

* **Handle Form:** No bare value form exists; `Counter()` returns `sync mut ptr Counter`, which implicitly downgrades one-way to `sync const ptr Counter` (non-mutating `public fn` and `public let` only). Inside methods, `self` is `sync mut ptr Self` in `mutating fn` and `sync const ptr Self` in non-mutating `fn`.
* **Effect Ceiling:** Defaults to `@effects(Contained)`; hard ceiling `@banEffects(Globals, Blocking, Threads, Sync)` prevents deadlocks by uniformly banning calls on other monitors (`Sync`), blocking ops (`Blocking`), thread launch/join (`Threads`), and mutable globals (`Globals`). Explicit opt-in to non-blocking `Outside` (`IO.Console`, `Time`) or non-blocking `Channels.Send`/`Channels.Recv` is permitted; `@effects(Pure)` is rejected. Reentrant `self.method()` / `self.isolatedHelper()` calls do not re-lock and emit no `Sync` effect.
* **Fields, Containers & Borrowing:** `private`, `deinit`, operators, reachable `sync (const | mut) ptr`, and reachable `link U` fields are disallowed on objects; all fields require `Escapable & NoDeinit`; `public` fields require `public let` with `T: Frozen`. **Structural sync storage:** `sync (const | mut) ptr` fields/payloads are allowed in `Array`/`FixedArray`/`Optional`/`Result`/tuples AND in `struct`, `local struct`, and `union` (concrete, generic, `<local? T>`, recursive); they remain banned in `object`/`local object`/`isolated object`/`synchronized object` fields (including `isolated` fields), `newtype`, `single const ptr`/`multiple const ptr`/`link T`, and composites mixing `link T` with sync. `Deque`/`Map`/`Set` remain objects and reject containsSync type arguments at monomorphization. Copyable containsSync values pass by value copy (never auto-borrowed); `!Copyable` requires `take`; any `view`/`mut` whose target contains sync—including 2-level/generic—is rejected, as are all Array/FixedArray borrow APIs (`at`, `atMut`, `tryAt`, `tryAtMut`, `slice*`, `mutSlice`, `asSlice`, `asMutSlice`, `splitAt*`, `iter`, `iterMut`, `withSlice`, `withMutSlice`, `for view`/`for mut`, bracket slicing, free `tryAt`/`iter` helpers, `Contiguous`/`MutContiguous`) and `Optional.filter`/free `std.optional.isSome` view helpers.
* **Copy/drop vs. monitor calls:** Copying or dropping a sync handle—including as part of a Copyable struct/union/container—is internal atomic refcount/ARC work classified as effect-free (`Pure`); lock-free `public let` (`Frozen`) reads emit no `Sync` effect. A synchronized object method may locally hold/pass Copyable containsSync values without emitting `Sync`, but monitor method calls (`Sync.Read`/`Sync.Write`) and `Sync`-deinit drops are rejected by the ceiling. Synchronized objects themselves are not value-dropped. Calling mutating methods on `sync mut ptr` rvalues is permitted.

See [docs/language/SYNCHRONIZED_OBJECTS.md](language/SYNCHRONIZED_OBJECTS.md).

### Channels (`std.channels`)

`std.channels` (submodules `std.channels.oneshot`, `std.channels.channel`, `std.channels.mpsc`, `std.channels.mpmc`; not auto-exported by `std.prelude`) provides split-endpoint, ownership-safe message passing via unique `single mut ptr` endpoint handles:

```lila
open std.channels

fn worker(take tx: single mut ptr Sender<Int>) {
    let _ := tx.send(42)
}

fn channelDemo() {
    let (tx, rx) := std.channels.channel.bounded<Int>(4)
    let handle := std.threads.launch(invocation worker(take tx))
    match rx.recv() {
        RecvResult.Value(v) => println(v)
        RecvResult.Closed => println("closed")
    }
    std.threads.join(take handle)
}

// N:M dynamic worker pool via std.channels.mpmc
fn poolProducer(take tx: single mut ptr MpmcSender<Int>, start: Int, count: Int) {
    var i := 0
    while i < count {
        match tx.send(start + i) {
            SendResult.Sent => {}
            SendResult.Disconnected(_) => { return }
        }
        i := i + 1
    }
}

fn poolConsumer(take rx: single mut ptr MpmcReceiver<Int>) -> Int {
    var sum := 0
    while true {
        match rx.recv() {
            RecvResult.Value(v) => { sum := sum + v }
            RecvResult.Closed => { return sum }
        }
    }
    return sum
}

fn poolDemo() {
    let (tx, rx) := std.channels.mpmc.bounded<Int>(8)
    var txs := std.channels.mpmc.splitSender(take tx, 2)
    var rxs := std.channels.mpmc.splitReceiver(take rx, 2)
    let t0 := txs.remove(0)
    let t1 := txs.remove(0)
    let r0 := rxs.remove(0)
    let r1 := rxs.remove(0)
    let p1 := std.threads.launch(invocation poolProducer(take t0, 1, 5))
    let p2 := std.threads.launch(invocation poolProducer(take t1, 6, 5))
    let c1 := std.threads.launch(invocation poolConsumer(take r0))
    let c2 := std.threads.launch(invocation poolConsumer(take r1))
    std.threads.join(take p1)
    std.threads.join(take p2)
    println(std.threads.join(take c1) + std.threads.join(take c2))
}
```

* **Topologies & Constructors (`@effects(Channels)`):**
  * **One-shot:** `oneshot.create<T>() -> (single mut ptr OneShotSender<T>, single mut ptr OneShotReceiver<T>)`; consuming `oneshot.send(take tx, take value: T)` (`Channels.Send`, non-blocking) and `oneshot.recv(take rx)` (`Channels.Recv, Blocking`), plus `mutating fn tryRecv()` (`Channels.Recv`). (`OneShotSender` and `OneShotReceiver` do not have `isClosed()`.)
  * **1:1 SPSC:** `channel.bounded<T>(capacity)` / `channel.rendezvous<T>()` (`capacity == 0` is rendezvous; `< 0` traps) → `(single mut ptr Sender<T>, single mut ptr Receiver<T>)`; `channel.closeSender(take tx)` (`Channels.Send`), `channel.closeReceiver(take rx)` (`Channels.Recv ∪ effectiveDeinitEffects(T)`).
  * **N:1 MPSC:** `mpsc.bounded<T>(capacity)` / `mpsc.rendezvous<T>()` → `(single mut ptr MpscSender<T>, single mut ptr MpscReceiver<T>)`; `mpsc.split(take tx, count) -> Array<single mut ptr MpscSender<T>>` (`Channels.Send`; `count == 0` closes; `< 0` traps), `MpscSender.clone()` (`Channels.Send`), `mpsc.closeSender(take tx)` (`Channels.Send`), `mpsc.closeReceiver(take rx)` (`Channels.Recv ∪ effectiveDeinitEffects(T)`).
  * **N:M MPMC:** `mpmc.bounded<T>(capacity)` / `mpmc.rendezvous<T>()` (`capacity == 0` is rendezvous; `< 0` traps) → `(single mut ptr MpmcSender<T>, single mut ptr MpmcReceiver<T>)`; `mpmc.splitSender(take tx, count) -> Array<single mut ptr MpmcSender<T>>` (`Channels.Send`), `mpmc.splitReceiver(take rx, count) -> Array<single mut ptr MpmcReceiver<T>>` (`Channels.Recv ∪ effectiveDeinitEffects(T)`), `MpmcSender<T>.clone()` (`Channels.Send`), `MpmcReceiver<T>.clone()` (`Channels.Recv`), `mpmc.closeSender(take tx)` (`Channels.Send`), `mpmc.closeReceiver(take rx)` (`Channels.Recv ∪ effectiveDeinitEffects(T)`).
* **Endpoint Methods & Result Unions (`@effects(Pure)`):**
  * `mutating send(take value: T)` (`Channels.Send, Blocking`) → `SendResult<T>` (`Sent | Disconnected(value: T)`); `mutating trySend(take value: T)` (`Channels.Send`) → `TrySendResult<T>` (`Sent | Full(value: T) | Disconnected(value: T)`).
  * `mutating recv()` (`Channels.Recv, Blocking`) → `RecvResult<T>` (`Value(value: T) | Closed`); `mutating tryRecv()` (`Channels.Recv`) → `TryRecvResult<T>` (`Value(value: T) | Empty | Closed`).
  * `isClosed()` on `Sender`/`MpscSender`/`MpmcSender` (`Channels.Send`) and `Receiver`/`MpscReceiver`/`MpmcReceiver` (`Channels.Recv`); permitted in Pure-Read Conditions alongside pure result predicates (`isSent`, `isFull`, `isDisconnected`, `isValue`, `isEmpty`, `isClosed`). On `MpmcReceiver<T>`, `isClosed()` returns `true` iff `senderCount == 0` and no unread buffered items remain. `MpmcSender.clone()`, `MpmcReceiver.clone()`, and `MpscSender.clone()` are rejected in Pure-Read Conditions.
  * Endpoint `deinit` uses `Channels.Send` on all senders. On all four receiver types (`OneShotReceiver<T>`, `Receiver<T>`, `MpscReceiver<T>`, `MpmcReceiver<T>`), static drop checks (`deinit`, `channel.closeReceiver`, `mpsc.closeReceiver`, `mpmc.closeReceiver`, `mpmc.splitReceiver`) require transitive `Channels.Recv ∪ effectiveDeinitEffects(T)` (with cycle-breaking for recursive types), while shallow `reflect.deinitSideEffects` remains `[ChannelsRecv]`. `oneshot.recv(take rx)` moves the single payload out into `RecvResult<T>` before `rx` exits scope, so callers that forward the result require only `Channels.Recv, Blocking`.
* **Delivery, Cleanup & Safety:**
  * FIFO buffering; failed sends return the unsent payload cleanly for recovery. Closing all senders lets receivers drain buffered items before observing `Closed`; dropping/closing the last receiver detaches unread items under the lock, wakes blocked senders with `Disconnected(value)`, unlocks, and destroys detached items deterministically in FIFO order outside the channel lock (including zero-sized types that declare `deinit`).
  * **Fresh payload ownership transfer:** `Sender.send`/`trySend`, `MpscSender.send`/`trySend`, `MpmcSender.send`/`trySend`, and `oneshot.send` declare `take value: T`, so passing a fresh non-copyable rvalue as the payload (directly, through a generic alias/function value, or via a wrapper helper) transfers ownership into the channel/result exactly once; callers do not separately drop the temporary. Non-`take` parameters never consume: fresh non-copyable rvalues passed to other non-`take` parameters (e.g., a read-only helper) remain caller-owned temporaries dropped at the end of the enclosing full expression. Escapable containsSync structs/unions are permitted channel payloads (Copyable by value copy; `!Copyable` via `take`); receiver teardown propagates `Channels.Recv ∪ effectiveDeinitEffects(T)` including any `Sync` emitted by payload `deinit`; result-union tag predicates (`isSent`, `isDisconnected`, `isFull`, `isValue`, `isEmpty`, `isClosed`) are permitted for Copyable and `!Copyable` containsSync payloads, including in Pure-Read Conditions, while `Optional.filter`/free `std.optional.isSome` view helpers stay rejected for containsSync payloads.
  * Element types pass the shared compile-time transferability check recursively over fields/variants (accepting Escapable containsSync composites and `sync` handles, and unconditionally rejecting erased function types/containsSync erased captures, unboxed callables permitting `Globals`, and types whose effective `deinit`/`effectiveDeinitEffects` requires `Globals`). `Invocation<R>` / `LiThreadHandle<R>` result payloads and channel-handle type arguments are not stored sync state.
  * **Debug Self-Deadlock Detection:** In debug builds (`--debug`, default), blocking on a 1:1, one-shot, or `mpsc` endpoint checks whether the paired opposite endpoint(s) are live on the same `LiThread` and raises an immediate self-deadlock error (disabled in `-O`/`--release`). Debug self-deadlock detection is not enabled on `mpmc`.

See [docs/language/CHANNELS.md](language/CHANNELS.md).

### Structured Non-Ambient Parallelism (`std.parallel`)

`std.parallel` (not auto-exported by `std.prelude`) provides strictly non-ambient (`@effects(Contained)`) task and data parallelism over a fixed core-sized worker pool with bounded-queue inline fallback, claim-own-task waiting, deterministic left-to-right traps, and synchronous `comptime` fallback in both `LilaVM` and the C11 runtime:

* **Core:** `Pending<R>` (whose `@effects(Contained) deinit` cancels `Queued` tasks, waits for `Running` tasks, drops produced values, and discards traps), `offload<R, F: @effects(Contained) CallableOnce() -> R>(take task: F) -> single const ptr Pending<R>`, and `collect(take pending) -> R`.
* **Layer 1 (Fork-Join):** `join2`–`join4` (heterogeneous 2- to 4-way fork-join returning tuples, running the last branch inline under trap capture) and `collectAll(take pending)` (FIFO $O(1)$-per-element move-drain over `Array<single const ptr Pending<R>>`).
* **Scoped Fork-Join:** `scopedJoin2`–`scopedJoin4` (tuple-returning, non-`Void` `Escapable` results) and `scopedRun2`–`scopedRun4` (`Void`, in-place). These accept recursive scoped local captures (`view`/`mut`/local slices/local unboxed closures/composites) via `<local? F: @effects(Contained) CallableOnce() -> ...>` because every running worker joins before return or trap propagation. Sibling borrows obey normal exclusivity; field-disjoint/pre-bound invocations preserve lock modes. `sync` pointers, containsSync structs/unions/closures, nested handles, erased closure pointers, ambient-effectful unboxed callables, ambient `deinit`, and exposed `link` captures remain rejected; a distinct isolated object may be captured via one sealed `view`/`mut` root. Trap priority is left-to-right; branches after the first trap may complete or be cancelled by scheduling, so their effects are unspecified while safety and cleanup remain guaranteed. No public scoped handle/result allocation is added (worker bookkeeping still allocates task records).
* **Layer 2 (Scoped Slice Partitioning):** Balanced partitioning into disjoint, non-empty chunks with zero input copying:
  * Explicit `parts: Int >= 1` for host-independent determinism: `mapChunks`, `forEachChunkMut`, `foldChunks` (initial accumulator parameter named `take initial: Acc`; supports `Copyable` or `single (const | mut) ptr U`).
  * Auto-sized `parts: Int := 0` for element-wise invariance: `map`, `forEachMut`.
  * All callbacks are constrained by `@effects(Contained) Callable(...) -> ... & Frozen`, allowing named function items and zero-allocation inline `Frozen` captures (`fn [factor] (x) = x * factor`). The former `*With` variants have been removed. Bare `isolated object` elements are permitted in Layer 2 slice inputs (`In`/`T`) only; outputs (`Out`/`Acc`) and Layer 1 args/returns require `single ptr`. Because containsSync types are structurally `!Frozen`, sync-bearing closure/capture types cannot satisfy Layer 2 callback bounds or appear as Layer 2 values. All `std.parallel` APIs reject containsSync structs/unions/closures via their own validators in `parallel.lila` (rejecting `ReflectPointerAccess.Sync` and ambient `effectiveDeinitEffects`), not a single `transfer.lila` path.
  * Unconditional join-on-trap ensures all `Running` workers finish before the call returns or propagates the lowest-index trap.

See [docs/language/PARALLEL.md](language/PARALLEL.md).

### Streaming Parallel Pipelines (`std.parallel.pipe`)

`std.parallel.pipe` provides vertical, channel-backed streaming parallel pipelines: long-lived worker threads wired together with bounded `std.channels.mpmc` queues and composed with the forward pipe operator `|>`. Its horizontal, non-ambient compute sibling `std.parallel.batch` runs chained lazy batch pipelines over bounded in-memory slices and drains.

```lila
open std.parallel.pipe as pipe
open std.collections { Array }

@effects(Contained)
fn parseChunk(take chunk: single mut ptr RawChunk) -> single mut ptr Array<Record> { ... }

@effects(Pure)
fn validateRecord(rec: Record) -> Record { ... }

@effects(Pure)
fn keepValid(rec: Record) -> Optional<Record> { ... }

@effects(Pure)
fn compressRecord(rec: Record) -> single mut ptr Compressed { ... }

// 1. Classic assembly-line pipeline with default `@effects(Contained)` stages
let results := take rawChunks
    |> pipe.from(buffer: 64)
    |> pipe.flatMap(parseChunk)
    |> pipe.stage(validateRecord, workers: 4)
    |> pipe.filterMap(keepValid)
    |> pipe.stage(compressRecord)
    |> pipe.collect()

// 2. Micro-batched primitives with explicit bounded-window ordering
let scaled := take samples
    |> pipe.from(buffer: 32, batchSize: 512)
    |> pipe.stage(normalize, workers: 4, ordered: true)
    |> pipe.stage(clampUnit)
    |> pipe.collect()

// 3. Inline Frozen capture across workers (zero heap allocation)
let verdicts := take records
    |> pipe.from(buffer: 64)
    |> pipe.stage(fn [schema] (r) = checkAgainstSchema(r, schema), workers: 4, ordered: true)
    |> pipe.collect()

// 4. Opt-in I/O middle stage and local/owned edge sink
take ids
    |> pipe.from(buffer: 32, batchSize: 1)
    |> pipe.stageIO(fn [cfg] (id) = fetchMetadata(id, cfg), workers: 8, ordered: true)
    |> pipe.stage(formatLine)
    |> pipe.forEach(fn [prefixView] (line) { println(prefixView.toString() ++ line) })
```

* **`Pipe<T>` handle & ownership flow:** Every combinator consumes and returns a uniquely owned `single mut ptr Pipe<T>`. Along `|>`, each stage returns a fresh rvalue `Pipe<Out>`, so only an existing variable at the start requires `take`. `Pipe<T>` is `Escapable`, `!Copyable`, `!NoDeinit`, `!Frozen`, unprintable, and rejects built-in `==`/`!=`.
* **Combinators & effect bounds:** Defaulted parameters (`buffer`, `batchSize`, `workers`, `ordered`) must be passed with their label or omitted, and labels appear in declaration order.
  * **Sources (`@effects(Channels, Threads, Blocking)`):** `from<T>(take items, buffer := 64, batchSize := 0)`, `fromReceiver<T>(take rx, buffer := 64)`.
  * **Default middle stages (`@effects(Channels, Threads, Blocking)`, `F: @effects(Contained) Callable(take In) -> ... & Frozen`):** `stage`, `filterMap`, `flatMap` (returns `single mut ptr Array<Out>`), `rebatch(batchSize := 512, buffer := 64)`. (`stageWith` has been removed in favor of inline captures.)
  * **Opt-in I/O middle stage (`@effects(Outside, Concurrency, Blocking)`, `F: @banEffects(Globals) Callable(take In) -> Out & Copyable`):** `stageIO`.
  * **Terminals:** `collect`, `takeN(count: Int)`, `toReceiver(buffer := 64)` (`@effects(Channels, Threads, Blocking)`); `forEach<T, local? F: @banEffects(Globals) CallableMut(take T) -> Void>(take up, sink: F)` (`@effects(Channels, Threads, Blocking, Adapts)` — runs on the calling thread, permits mutable and local view captures plus `[take x]` owned sinks, and propagates the concrete sink's effects through `__pipeCallSinkGuarded<T,F>`). Narrowed callers invoking `stageIO` must allow `Outside, Concurrency, Blocking`; `forEach` callers need only cover `Channels, Threads, Blocking` plus the sink's effects.
* **Auto micro-batching & ZST/non-copyable safety:** `batchSize == 0` uses body-level `comptime if` to batch non-`String` `Copyable` primitives (`512` elements) and default `String`, structs, objects, and `single` pointers to `Single` (`1`). Explicit `batchSize > 1` uses internal O(1) move-drain helpers safe for non-copyable types and zero-sized structs (including ZSTs declaring `deinit`). `rebatch` flushes partial batches on normal EOF, drops them on cancellation, and skips internal `Empty` tombstones.
* **Ordering, cancellation & trap propagation:** With `ordered: true` and `workers > 1`, a sequencer and reorderer maintain a credit-gated window (`max(buffer, workers * 2)`) using `Empty` tombstones for zero-output `filterMap`/`flatMap` envelopes. An internal `PipeControl` handle cancels all registered internal channels and abortable external `fromReceiver` waits on `Pipe<T>.deinit`, `takeN`, worker traps, `forEach` sink traps, or dropping the last receiver from `toReceiver`. Worker traps are captured and deterministically re-raised by `collect`, `takeN`, and `forEach` after joining all workers; abandoned `Pipe<T>.deinit`, `takeN(count: 0)`, and `toReceiver` cancel and join cleanly while discarding worker traps.
* **Transferability & transitive `deinit` effects:** Uses `std.internal.checkTypeTransferableNoSync` in `pipe.lila` (rejects `Void` and any containsSync type—`sync (const | mut) ptr`, struct/local struct/union, containers, or closures capturing them—inside `Pipe<T>` in addition to `!Escapable`, bare `isolated object`, standalone `link T`, `Invocation`, `LiThreadHandle`, nested `Pipe<U>`, erased closure types (`reflect.kind(pointee) == "erasedClosure"`), plain function pointers or unboxed callables permitting `Globals` (or capturing non-transferable fields), and types with transitive `Globals`-using `deinit`). Shallow `reflect.deinitSideEffects(Pipe<T>)` reports `[Channels, Threads, Blocking]`; static drop-site checking on `Pipe<T>.deinit` and every `std.parallel.pipe` combinator propagates `effectiveDeinitEffects(T)`.

See [docs/language/PARALLEL_PIPE.md](language/PARALLEL_PIPE.md).

### Batch Parallel Pipelines (`std.parallel.batch`)

`std.parallel.batch` provides horizontal, strictly non-ambient (`@effects(Contained)`) batch pipelines over bounded in-memory data with no Channels, Threads, Blocking, Sync, or Globals effects. It works in `@effects(Pure)` when its inputs are local/read-only and no `mut`/`take` external roots are involved, inside `synchronized object` methods, and in `comptime` (synchronous inline execution with identical results and traps). All free pipeline functions are `@effects(Contained)`; `BatchPlan` and the source/step/sink types are public opaque implementation details with private fields/constructors (no custom-source extension API).

```lila
open std.parallel.batch as batch

@effects(Pure)
fn add(a: Int, b: Int) -> Int = a + b

@effects(Pure)
fn square(x: Int) -> Int = x * x

@effects(Pure)
fn addOne(x: view Int) -> Int = x + 1

@effects(Pure)
fn keepMultiplesOf20(x: Int) -> Optional<Int> {
    if x mod 20 == 0 {
        return Some(x)
    }
    return None
}

fn main() {
    let nums: Array<Int> := [1, 2, 3, 4, 5]
    let factor := 2

    // Pure slice pipeline with inline Frozen capture.
    let doubled := nums.asSlice()
        |> batch.fromSlice()
        |> batch.map(fn [factor] (x) = x * factor)
        |> batch.collect() // [2, 4, 6, 8, 10]

    // By-value or view callbacks are accepted for view-mapping sources.
    let squares := batch.fromSliceMap(nums.asSlice(), square) |> batch.collect()
    let incremented := batch.fromSliceMap(nums.asSlice(), addOne) |> batch.collect()

    // Lazy drain pipeline: named plans keep the source mutably borrowed
    // until the plan's enclosing block exits, even after terminal consumption.
    var drained: Array<Int> := [10, 20, 30, 40]
    let sum := batch.fromDrain(mut drained)
        |> batch.filterMap(keepMultiplesOf20)
        |> batch.fold(initial: 0, step: add, combine: add, parts: 4)

    // Explicit segmentation -> ChunkedArray (empty segments are omitted).
    let chunks := nums.asSlice()
        |> batch.fromSlice(parts: 2)
        |> batch.collectChunks()
    println(chunks.chunkCount())          // 2
    println(chunks.chunk(0))              // [1, 2, 3]
    println(chunks.count())               // 5
    let flat := chunks.toArray()          // consuming `take fn`; works for !Copyable T too

    // Vacuous and short-circuiting terminals.
    let none := batch.fromSlice(nums.asSlice()) |> batch.any(fn (x) = x > 9)
    let allPos := batch.fromSlice(nums.asSlice()) |> batch.all(fn (x) = x > 0)
    let firstTwo := batch.fromSlice(nums.asSlice()) |> batch.takeN(count: 2)
}
```

* **Sources:**
  * `fromSlice<T: Copyable>(data: local Slice<T>, parts: Int := 0)` and `fromSliceMap<In, Out, F: @effects(Contained) Callable(view In) -> Out & Frozen>(data: local Slice<In>, f: F, parts: Int := 0)` return zero-copy read-only slice plans (`BatchPlan<local SliceSource<...>, ...>`). They accept `view In` callbacks and ordinary `Copyable` by-value callbacks (the latter receive a value copy for each element); `fromSliceMap` also accepts bare `isolated object` inputs because it only inspects elements through `view In`.
  * `fromDrain<T>(items: mut Array<T>, batchSize: Int := 0)` and `fromDrainMap<In, Out, F: @effects(Contained) Callable(view In) -> Out & Frozen>(items: mut Array<In>, f: F, batchSize: Int := 0)` lazily take ownership of a mutable array. Plan creation does not mutate `items`; a valid terminal detaches into a `MoveSlice<T>`, leaving `items` empty and reusable. Dropping an unexecuted plan leaves `items` intact.
  * `fromDrain*` holds an exclusive lexical borrow of `items`: a named `let plan := batch.fromDrain(mut items)` keeps `items` locked until `plan`'s enclosing block exits, even after a terminal consumes `plan` (LILA has no NLL early unlock). Temporary pipelines (`batch.fromDrain(mut items) |> batch.collect()`) release at the end of the full expression.
  * Slice `parts == 0` auto-sizes to `max(1, poolWorkerCount)`; `parts > 0` uses `k = min(parts, n)`; `parts < 0` traps `"parts must be >= 0"`. Drain `batchSize == 0` auto-sizes with a per-type element cap (`512` for non-`String` Copyable primitives, else `32`) and caps chunk count at `max(1, 2 * poolWorkerCount)`; explicit `batchSize > 0` uses exact chunks `ceil(n / batchSize)` with no pool cap; `batchSize < 0` traps `"batchSize must be >= 0"` before borrowing/mutating `items`.
* **Lazy stages:** `map`, `filterMap`, and `flatMap` return O(1), zero-allocation `BatchPlan`s whose type-level step chain records the callback type. They are strictly lazy and `@lifetime(copy plan)`; callbacks are `@effects(Contained) Callable(...) -> ... & Frozen` (named function items or inline closures with `Frozen` captures).
* **Terminals (`@effects(Contained)`):**
  * `collect -> Array<Out>` flattens chunk outputs in deterministic FIFO order.
  * `collectChunks -> ChunkedArray<Out>` stores non-empty chunk segments in FIFO order. `ChunkedArray<T>` exposes `@effects(Pure)` `count()`, `isEmpty()`, `chunkCount()`, and `@lifetime(self) chunk(index) -> local Slice<T>` (out-of-range traps `"ChunkedArray chunk index out of bounds"`), plus consuming `take fn toArray() -> Array<T>` (call `(take value).toArray()` for non-Copyable receivers). With auto `parts`/`batchSize`, segment boundaries depend on host pool width; element order and flattened contents are deterministic, and chunk layout is host-independent only with explicit non-zero `parts`/`batchSize`.
  * `fold(take plan, take initial: T, step: FStep, combine: FCombine, parts: Int)` requires `parts >= 1` (otherwise traps `"parts must be >= 1"` before draining). Within each chunk the first surviving item initializes that chunk's accumulator without calling `step`; subsequent items call `step(take acc, take item)`. Non-empty chunk accumulators are combined left-to-right starting from `initial`, including when only one chunk survives; empty/all-filtered input returns `initial` without calling `step` or `combine`.
  * `takeN(count: Int)` traps `"takeN count must be >= 0"` when negative; `count == 0` validates and drains/drops a `DrainSource` without running stages; otherwise it returns the exact FIFO prefix of `count` items.
  * `any(pred)` / `all(pred)` return `false` / `true` vacuously on empty or filtered-empty input. Once a chunk produces a decisive result (first `true` for `any`, first `false` for `all`) or a terminal reaches its limit, the runtime marks the lowest decisive chunk index atomically so higher-index chunks stop early.
  * `count() -> Int` counts surviving output items.
* **Determinism, traps & cleanup:** Results are emitted in deterministic FIFO order independent of worker scheduling. Traps propagate from the **lowest-index** failing chunk; an earlier decisive short-circuit prevents higher-index chunks from running once observed, while traps in lower-index chunks always win. Exactly-once `deinit` runs for all consumed, filtered-out, suffix-dropped (including unconsumed `flatMap` arrays), and trap-unwound values in VM and C, including plans dropped lazily without execution.
* **Validation:** Compile-time checks reject `Void`, `Pending`/`Invocation`/`LiThreadHandle`, local borrows, `sync` pointers and containsSync composites, mutable `multiple` pointers, unsealed `link` pointers, erased closure types, ambient-effect callbacks/types, ambient-deinit types, non-`Frozen` captures, bare `isolated object` outputs/accumulators and `fromDrain` inputs (only `fromSliceMap`/`fromDrainMap` read-only `In` permits bare isolated objects), and escaping `BatchPlan`s. Runtime validation traps for `parts`, `batchSize`, `fold` parts, `takeN` count, and chunk bounds occur before draining or stage execution as specified above.

See [docs/language/PARALLEL.md](language/PARALLEL.md) for the full Layer 3 batch specification and cross-links.

---

## 13. Standard Library & Collections

### `Array<T>` & `FixedArray<T, comptime N: Int>`

Both are contiguous, value-semantic collections implementing `MutContiguous<T>` (and thus `Contiguous<T>`), available via `std.prelude` and supported in `comptime`:

```lila
fn arrayDemo() {
    var fixed: FixedArray<Int, 4> := [10, 20, 30, 40]
    fixed[1] := 25

    var nums: Array<Int> := [10, 20, 30]
    nums.add(40)
    let removed := nums.remove(at: 1)    // 20
    println(removed)
    println(nums[1..].toArray())         // Read-only slice sugar -> [30, 40]
}
```

* **Common API:** `count() -> Int`, `isEmpty() -> Bool`, `get(index: Int) -> T` (`a[i]`), `mutating fn set(index: Int, take value: T)` (`a[i] := v`), `at(i) -> view T`, `mutating fn atMut(i) -> mut T`, `tryAt(i) -> Optional<view T>`, `mutating fn tryAtMut(i) -> Optional<mut T>`, `mutating fn swap(i, j)`, `slice(start, end)`, `asSlice()`, `mutSlice(start, end)`, `asMutSlice()`, `splitAt(mid) -> (local Slice<T>, local Slice<T>)`, `splitAtMut(mid) -> (local MutSlice<T>, local MutSlice<T>)`, `iter() -> local SliceIter<T>`, `iterMut() -> local MutSliceIter<T>`, `withSlice(start, end, take body)`, and `withMutSlice(start, end, take body)`.
* **`Array<T>` Extras:** `init()`, `capacity() -> Int`, `mutating fn add(take value: T)`, `mutating fn insert(at: Int, take value: T)`, `mutating fn remove(at: Int) -> T`, `mutating fn clear()`. `FixedArray.set`, `MutSlice.set`, `Deque.pushFront/pushBack`, `Map.set(take key, take value)`, and `Set.insert` likewise declare `take`; lookup/removal `Map.get/containsKey/remove(key)` and `Set.contains/remove(value)` keep non-`take` lookup parameters. Assigning through `a[i] := take p` preserves the `take` marker; overwriting/dropping stored `T` values checks effective deinit effects at the caller.
* **Literals:** Non-empty `[10, 20, 30]` infers `Array<T>`; empty `[]` requires an explicit `Array<T>` or `FixedArray<T, 0>` context.
* **Non-Copyable & `sync` Elements:** `at`/`atMut`/`tryAt`/`tryAtMut`/`swap` work on non-copyable elements (`single ptr`, `deinit`), whereas value-copying methods (`get`, `tryGet`, `first`, `last`, `clone`, `appendAll`, `toArray`) reject non-copyable elements. **ContainsSync gating:** On `Array<T>`/`FixedArray<T, N>` where `containsSync(T)` (sync handles, sync-bearing structs/unions, or nested containers), all borrow APIs are rejected: `at`, `atMut`, `tryAt`, `tryAtMut`, `slice*`, `mutSlice`, `asSlice`, `asMutSlice`, `splitAt*`, `iter`, `iterMut`, `withSlice`, `withMutSlice`, `for view`, `for mut`, bracket slicing `arr[..]`, free `std.collections.{tryAt,tryAtMut,iter,iterMut}`, `MoveSlice.consumeEachView`, `Contiguous<T>`/`MutContiguous<T>` conformance and helpers (including parallel APIs requiring `Contiguous`), and `Slice`/`MutSlice`/`StringSlice` views over sync elements cannot be formed. Value operations remain working: `count`, `isEmpty`, `get`/`a[i]`, `set`/`a[i] := v`, `add`, `insert`, `remove`, `clear`, and structural `for ctx in arr` when the element type is Copyable (element copies). For `!Copyable` containsSync elements, whole-array `for` follows existing non-copyable element rules (rejected rather than implicitly borrowed); additions/removals/moves follow existing `take`/move rules. `Deque`/`Map`/`Set` reject containsSync type arguments at monomorphization.

### Consuming Array Ranges (`MoveSlice<T>`)

`MoveSlice<T>` (`std.collections`, re-exported by `std.prelude`) is an owned, consuming FIFO range over elements detached from an `Array<T>`:

```lila
open std.collections

@effects(Contained)
fn sumAndSplit(take range: MoveSlice<Int>) -> Int {
    let mid := range.remaining() div 2
    let (var left, var right) := splitAt(take range, mid)
    var total := 0
    for x in take left { total := total + x }
    for x in take right { total := total + x }
    return total
}

fn main() {
    var nums: Array<Int> := [1, 2, 3, 4, 5]
    let range := takeMove(mut nums)       // nums is now empty and reusable
    println(range.remaining())            // 5
    println(sumAndSplit(take range))      // 15
    nums.add(9)
    println(nums)                         // [9]
}
```

* **Construction & source array:** `takeMove<T>(items: mut Array<T>) -> MoveSlice<T>` (`@effects(Contained)`) detaches storage in O(1), leaves `items` empty/reusable, and preserves copies of the source array (detach clones shared storage when needed). Empty arrays use a no-detach empty-root fast path. `Array<T>.init()`/empty literals use lazy capacity `0` storage; `reserve`/mutation allocates as needed.
* **Methods & free helpers:** `remaining() -> Int` and `isEmpty() -> Bool` (`@effects(Pure)`); `@effects(Contained) mutating fn next() -> Optional<T>` (FIFO `Iterator<T>` support, moves the element out and clears the slot); `@effects(Contained, Adapts) take fn splitAt(mid)` returns `(left, right)` sharing the detached root; `take fn splitBalanced(parts)` returns balanced ordered chunks (`k = min(parts, n)`, `base = n div k`, `rem = n mod k`; 10 into 4 = `[3,3,2,2]`; empty returns `[]`); `take fn consumeEachView(take f)` invokes `CallableMut(view T) -> Void` per element in FIFO order. Free functions `splitAt`, `splitBalanced`, and `consumeEachView` forward to the methods and are re-exported by `std.prelude`.
* **Cleanup & traps:** Dropping a non-empty slice clears `[cursor, end)` in reverse order; moved elements are never double-dropped. Invalid `splitAt` (`mid < 0` or `mid > remaining()`) traps with `"MoveSlice splitAt index out of bounds"`; `splitBalanced(parts <= 0)` traps with `"splitBalanced parts must be >= 1"`. Both clear remaining elements in reverse before trapping in VM and C. `consumeEachView` clears each slot after its callback returns; on a callback trap VM cleanup drops the remaining suffix in reverse (current slot last).
* **Effects & capabilities:** `MoveSlice<T>` is an owning `!Copyable`, `Escapable`, `!NoDeinit` object with `@banEffects(Globals)` header and explicit `@effects(Contained) deinit`; shallow `reflect.deinitSideEffects(MoveSlice<T>) == [Contained]`. Static drop checks propagate `effectiveDeinitEffects(T)` (ambient `T.deinit` rejected under narrower bounds/Pure); splits/`consumeEachView` carry `Adapts` to propagate concrete element/callback effects. `takeMove` accepts `mut Array<T>` even when `containsSync(T)` (targeted compiler exemption; general user `mut Array<sync>` stays banned). `next`/`splitAt`/`splitBalanced` work on sync-bearing elements, while `consumeEachView` is rejected by the borrow gate. `MoveSlice<T>` is unprintable, rejects `==`/`!=`, `multiple const ptr`, and `synchronized object` fields.
* **Reflection & transfer:** `reflect.isMoveSlice(T)` is true, `reflect.elementType(MoveSlice<T>) == T`, `reflect.kind` is `"object"`, `isEscapable` true, `isCopyable` false, `hasDeinit` true, `isNoDeinit` false, `isFrozen` false. Shared roots use atomic refcounts, so split slices can be moved across threads/channels when `T` is transferable; `std.parallel` validates `MoveSlice<T>` through its element type and permits bare `isolated object` elements (e.g. `offload(invocation f(takeMove(mut arrayOfIsolated)))`) while still rejecting `sync`, ambient-deinit, and non-transferable elements.
* **Non-goals/parity:** Supported in VM, C backend, and `comptime`. Random-access insertion/removal and `FixedArray` consumption are out of scope; `std.parallel.batch` uses `MoveSlice<T>` for drain detachment, `flatMap` suffix cleanup, and chunk flattening. See [docs/language/MOVE_SLICES.md](language/MOVE_SLICES.md) for the complete specification and runtime/C details.


### Contiguous Typespecs, Slices, `StringSlice` & Iterators

* **`Contiguous<T>` & `MutContiguous<T>` (`std.collections`):**
  * `Contiguous<T>` explicitly requires `@effects(Pure)`: `count() -> Int`, `@lifetime(self) fn asSlice() -> local Slice<T>`, `@lifetime(self) fn at(index: Int) -> view T`, and `@lifetime(self) fn splitAt(mid: Int) -> (local Slice<T>, local Slice<T>)`.
  * `MutContiguous<T>` refines `Contiguous<T>` and explicitly requires `@effects(Contained)`: `@lifetime(mut self) mutating fn asMutSlice() -> local MutSlice<T>`, `@lifetime(mut self) mutating fn atMut(index: Int) -> mut T`, `mutating fn swap(i: Int, j: Int)`, and `@lifetime(mut self) mutating fn splitAtMut(mid: Int) -> (local MutSlice<T>, local MutSlice<T>)`.
* **`Slice<T>` & `MutSlice<T>`:**
  * `local object Slice<T>` (`Copyable`, Read-locks backing container): all borrow-returning methods carry `@lifetime(copy self)`. `emptySlice<T>() -> local Slice<T>` (`@lifetime(immortal)`) locks nothing.
  * `local object MutSlice<T>` (`!Copyable`, Exclusively locks backing container): all borrow-returning methods carry `@lifetime(copy self)` (via `@lifetime` sub-contracting). Pass as `param: local MutSlice<T>` or `param: mut MutSlice<T>`.
* **`Iterator<local? Item>`, `SliceIter<T>` & `MutSliceIter<T>`:**
  * `typespec Iterator<local? Item> = object { @lifetime(mut self) mutating fn next() -> Optional<Item> }` (`next()` is **effect-agnostic**).
  * `SliceIter<T>` (`implements Iterator<view T>`, `@lifetime(copy self) @effects(Contained) next()`) allows multiple concurrent `let a := it.next(); let b := it.next()` views under a Read lock. `MutSliceIter<T>` (`implements Iterator<mut T>`) holds an Exclusive `cursorLock` on `self` per live element.
  * Free generic helpers `tryAt` (`@effects(Contained)`), `tryAtMut` (`@effects(Contained)`), `iter` (`@effects(Contained) @lifetime(c)`), and `iterMut` (`@effects(Contained) @lifetime(mut c)`) support custom escapable `Contiguous`/`MutContiguous` implementors. For `Array<T>`/`FixedArray<T, N>` with `containsSync(T)`, `Contiguous<T>`/`MutContiguous<T>` conformance/requirement satisfaction and all helpers/parallel APIs requiring it are rejected, as is every borrow/`Contiguous` API call (including free helpers); `Slice`/`MutSlice`/`StringSlice` views over sync elements cannot be formed.
* **`StringSlice` (`std.string`, `std.prelude`):** Zero-copy UTF-8 byte window created via `std.string.asSlice(s)`, `std.string.sliceBytes(s, start, end)`, or `@lifetime(immortal) emptyStringSlice()`. Exposes `byteCount() -> Int`, `isEmpty() -> Bool`, `@lifetime(copy self) fn subslice(startByte, endByte) -> local StringSlice`, `toString() -> String` (traps on invalid range or mid-code-point split), and `@effects(Contained) format(out: mut StringBuilder)` (it implements `Formattable`). It formats as its logical UTF-8 text, and `==`/`!=` compare logical byte content across slices with different backing strings or offsets.
* **`std.string` Formatting API & `std.io`:** `std.string` exports `Formattable`, `StringBuilder` (`@effects(Pure)` readers `count`/`isEmpty`/`toString`, `@effects(Contained)` `append`/`appendLine`/`clear`), and `@effects(Pure, Adapts) toString<local? T: Formattable>(value: T) -> String`. `std.io.{print,println,write,writeLine,eprint,eprintln}` use Formattable-first default dispatch with structural fallback and `@effects(IO.Console, Adapts)`. `std.convert.toString` remains the structural `__formatValue`-based conversion helper.
* **`Range<T>`, `ClosedRange<T>` & Bracket Slicing Sugar:** `Array`, `FixedArray`, `Slice`, and `MutSlice` support read-only bracket slicing (`c[start..<end]`, `c[start..end]`, `c[r]`, `c[start..]`, `c[..<end]`, `c[..end]`, `c[..]`) returning `local Slice<T>` under a Read lock. Non-`Int` ranges, assigning to a bracket slice (`c[1..<3] := ...`), and bracket slicing on `String`/`StringSlice` are compile errors.
* **`std.convert` Numeric Conversions:** `public union NumericConversionError implements Equatable = | OutOfRange | NotANumber | Infinite`; `@effects(Pure)` checked conversions (`tryConvert<From: Number, To: Number>`, `tryInt8`…`tryInt64`, `tryUInt8`…`tryUInt64`, `tryFloat32`, `tryFloat64`, `tryInt`, `tryFloat`) with exact 1-to-1 parity with trapping `TargetType(expr)`; and `@effects(Pure)` saturating integer conversions (`saturatingConvert<From: Integer, To: Integer>`, `saturatingInt8`…`saturatingUInt64`, `saturatingInt`).
* **Other Standard Library Modules:** `std.collections` also includes `Deque<T>`, `Map<K: Hashable & Equatable, V>`, `Set<T: Hashable & Equatable>`, and algorithms (`contains`, `indexOf`, `binarySearch`, `sort` are `@effects(Pure, Adapts)`; `map`, `filter`, `fold`, `any`); `std.string` includes `StringBuilder`; additional modules cover `std.assert` (`assertEq` is `@effects(Pure, Adapts)`), `std.cmp` (`compare`, `min`, `max`, `clamp` are `@effects(Pure, Adapts)`), `std.convert`, `std.env`, `std.fs`, `std.io`, `std.math`, `std.optional`, `std.path`, `std.random`, `std.result`, `std.threads`, and `std.time`. See [docs/language/STANDARD_LIBRARY.md](language/STANDARD_LIBRARY.md).

---

## 14. Compile-Time Execution, Read-Only Reflection & Roadmap

### `comptime` Constructs & Resource Bounds

Compile-time evaluation runs after static type checking and generic monomorphization under `@effects(Contained)`:

* **`comptime fn`:** Executes exclusively at compile time; cannot declare ambient effects or be referenced at runtime; stripped before execution.
* **`take comptime` Parameters (Deprecated):** Retained for backward compatibility; runtime or generic functions may still declare `take comptime job: single const ptr Invocation<R>`, specializing each statically unique call site. Prefer unboxed generic `CallableOnce() -> R` bounds for new code (all stdlib concurrency APIs use `CallableOnce`).
* **`comptime <expr>`:** Evaluates `<expr>` at compile time and folds the result into a constant (primitives, `struct`, `object` without custom `fn init`, `union`, tuples, `Array`/`FixedArray`, or non-`comptime` function references).
* **`comptime { ... }`:** Compile-time statement block at top level or inside functions/objects, stripped before runtime.
* **`compileError(msg)`:** Valid only in `comptime`; halts compilation with `msg` (inside an elaborated winning branch of `comptime if` / `comptime match`, aborts checking of the enclosing specialization immediately without emitting cascading secondary diagnostics).
* **Restrictions & Limits:** Runtime ambient effects (`IO`, `Blocking`, `Concurrency`, `Globals`) are rejected inside `comptime` (reading `Frozen` `let` globals, effect-free functions, and `Debug.println(...)` are permitted). Enforces a 100,000-step limit and a 128-frame recursion depth limit. Reflection descriptor handles (`ReflectType`, `ReflectFieldInfo`, `ReflectVariantInfo`, `ReflectParamInfo`) cannot escape `comptime` into runtime code.

### Body-Level `comptime if` and `comptime match`

`comptime if` and `comptime match` are strictly block-scoped statements inside callable bodies (top-level `fn` / `comptime fn`, methods, `init`, `deinit`, operators, `where` helpers, closures) and `comptime { ... }` blocks. Dead branches are still lexed and parsed as valid LILA syntax, then pruned before name resolution, type/ownership/borrow/effect checking, strictness lints, generic monomorphization, nested `comptime`/`compileError(...)` evaluation, and IR/VM lowering:

* **`comptime if`:** `comptime if cond { ... } else if cond2 { ... } else { ... }`. Shares the same-line `} else {` / `} else if` rule with runtime `if`; every `else if` is implicitly compile-time (writing `else comptime if` is a parse error). Conditions must have type `Bool` and evaluate under `@effects(Contained)` without depending on runtime variables, local `let` bindings (even those initialized from `comptime <expr>`), ordinary `comptime fn` parameters, mutable or non-`Frozen` globals, or ambient effects. Omitting `else` makes a false condition a no-op.
* **`comptime match`:** Statement-only (`comptime match expr { pattern [if guard] => body }`); expression position is a parse error. Supports unions, tuples, `Bool`, fixed-width integers (`Int*`/`UInt*`), and `String` (`ReflectType` is rejected — use `comptime if` or `comptime match reflect.kind(t)`). All arm patterns are validated against the scrutinee's type (variants, subpattern types, exhaustiveness, reachability, duplicate bindings, and a ban on `var` pattern bindings); guards and arm bodies are checked lazily in source order. Payload bindings in the winning arm are immutable compile-time constants (and usable at runtime when representable; reflection descriptors remain confined to `comptime`).
* **Scoping & Flow State:** Both constructs execute their winner in a fresh lexical block scope (no bindings leak past `}`), perform no branch join across pruned branches (moves, borrows, definite `self` initialization, and definite return reflect only the winning branch), and reject statement-level `where` clauses attached directly to the `comptime if` / `comptime match`.
* **Disallowed at Top Level:** Neither construct is valid directly at file/module top level outside `comptime { ... }`. For mutual recursion cycles across `comptime if` conditions / `comptime fn`, the compiler reports a circular dependency diagnostic naming the cycle chain.

```lila
struct Config {
    port: Int32
    host: String
}

comptime {
    if reflect.fields(Config).count() != 2 {
        compileError("Config must have exactly 2 fields")
    }
    if not reflect.isFrozen(Config) {
        compileError("Config must be Frozen")
    }
}
```

### Read-Only Reflection (`reflect.*`)

Inside `comptime` contexts (and abstractly inside generics — any generic function referencing `reflect.callerSideEffects()` or `reflect.callerPermitsSideEffect(...)`, directly or through `comptime fn` helpers, is automatically specialized and cached per caller effect set), `reflect.*` provides read-only inspection using `ReflectType` (supporting `==`, `!=`, and `.name() -> String`). Every type-taking `reflect.*` query accepts both type expressions and `ReflectType` handles:

| Call | Return Type & Semantics |
| :--- | :--- |
| `reflect.typeOf(T)` | `ReflectType` handle for type `T` |
| `reflect.name(T)` | `String` canonical display name of `T` (tuples use canonical scalar spellings, e.g., `(Int64, String)`) |
| `reflect.kind(T)` | `String` (`"struct"`, `"object"` — including `Array`, `FixedArray`, `Slice`, `MutSlice`, `StringSlice`, channel endpoints, `isolated object`, `synchronized object`, `"union"`, `"newtype"`, `"tuple"`, `"function"` — plain 1-word `(P...) -> R` only, `"erasedClosure"` — pointee of `single const ptr (P...) -> R` / `view (P...) -> R`, `"closure"` — unboxed `__LilaClosure_N`, `"functionItem"` — named `__LilaFnItem_*`, `"pointer"` — all pointer forms: `single`/`multiple`/`sync`/`view`/`mut`/`link`, `"invocation"`, `"threadHandle"`, `"void"`, or `"primitive"`) |
| `reflect.isStruct(T)`, `isObject(T)`, `isIsolated(T)`, `isSynchronized(T)`, `isUnion(T)`, `isNewtype(T)`, `isTuple(T)`, `isPointer(T)`, `isConcrete(T)`, `isVoid(T)`, `isFunction(T)`, `isUnboxedCallable(T)`, `isArray(T)`, `isMoveSlice(T)`, `isInvocation(T)`, `isThreadHandle(T)`, `isPending(T)` | `Bool` (`isIsolated(T)` checks `isolated object` declarations; `isObject(T)` is also `true` and `kind(T) == "object"`; `isFunction(T)` is `true` strictly for plain 1-word `(P...) -> R` — check `reflect.kind(pointee) == "erasedClosure"` for erased closures; `isUnboxedCallable(T)` is `true` for `"closure"` and `"functionItem"`, for which `isStruct(T)` is `false`; `isMoveSlice(T)` is `true` for `std.collections.MoveSlice<T>` and `false` otherwise) |
| `reflect.isPointerMutable(T)` | `Bool` (compile-time error if `T` is not a pointer type) |
| `reflect.isEscapable(T)`, `reflect.isLocal(T)`, `reflect.isCopyable(T)`, `reflect.isNoDeinit(T)`, `reflect.hasDeinit(T)`, `reflect.isFrozen(T)` | `Bool` — 1-to-1 capability lattice queries (`isLocal(T) == !isEscapable(T)`; `hasDeinit(T) == !isNoDeinit(T)`, strictly reflecting user `deinit` or resource teardown, so `hasDeinit(view Int) == false` and `hasDeinit(sync mut ptr C) == false`; `isFrozen(T)` is structurally false whenever `containsSync(T)`) |
| `reflect.deinitSideEffects(T)` | `Array<ReflectSideEffect>` (shallow — direct `deinit` of `T` only, following aliases; `[Pure]` when `T` declares no `deinit` or for unboxed callables — recurse over `reflect.fields(T)` for captured fields; declared/inherited object effect bound for `object` `deinit`, deduced `usedEffects` for `struct` `deinit`) |
| `reflect.pointerAccess(T)` | `ReflectPointerAccess` (`Single`, `Multiple`, `Sync`, `Isolated`, `Local`, `NotAPointer`; `link T` yields `Isolated` with `isPointerMutable == true`; `Sync` covers both `sync mut` and `sync const`, distinguished by `isPointerMutable`) |
| `reflect.pointee(T)`, `reflect.elementType(T)`, `reflect.underlyingType(T)` | `ReflectType` inner / element / underlying handle (`elementType` covers `Array<T>`, `FixedArray<T, N>`, and `MoveSlice<T>`) |
| `reflect.tupleArity(T)` / `reflect.tupleElement(T, i)` | `Int` / `ReflectType` (compile error if `T` is not a tuple or `i` out of bounds) |
| `reflect.fields(T)` | `Array<ReflectFieldInfo>` (`.name()`, `.typeName()`, `.type()`, `.isMutable()`, `.isPublic()`, `.isIsolated()`; returns captured fields for unboxed closures and `[]` for function items and 0-capture closures) |
| `reflect.variants(T)` | `Array<ReflectVariantInfo>` (`.name()`, `.fieldCount()`, `.fieldName(i)`, `.fieldType(i)`, `.fieldTypeHandle(i)`) |
| `reflect.params(f)` / `reflect.args(target)` | `Array<ReflectParamInfo>` (`.name()`, `.typeName()`, `.type()`, `.access()` returning `ReflectParamAccess` (`Value \| Take \| Single \| Multiple \| Sync \| Isolated \| Local`), `.isMutable()`, `.isTransferred()`) |
| `reflect.returnType(target)` | `ReflectType` return type handle of a function or `Invocation` |
| `reflect.annotations(target)` / `reflect.hasAnnotation(target, name)` | `Array<String>` / `Bool` |
| `reflect.sideEffects(target)` / `getFuncSideEffects(f)` / `getObjSideEffects(T)` / `callerSideEffects()` | `Array<ReflectSideEffect>` (`Pure`, `Contained`, `Outside`, `IO`, `IOConsole`, `IOFileSystem`, `IONetwork`, `Environment`, `Time`, `Random`, `Concurrency`, `Channels`, `ChannelsSend`, `ChannelsRecv`, `Threads`, `Sync`, `SyncRead`, `SyncWrite`, `Blocking`, `Globals`, `GlobalsRead`, `GlobalsWrite`; `sideEffects(target)` also accepts `ReflectType` of unboxed callables and erased closures and reports specialized Adapts function-item and stamped `Invocation<R>` effects; `getObjSideEffects(T)` returns `[Contained]` for non-object types) |
| `reflect.hasSideEffect(target, effect)` / `reflect.callerPermitsSideEffect(effect)` | `Bool` (accepts `ReflectType` of unboxed callables and erased closures; hierarchy-aware check: `hasSideEffect(_, Pure)` is `eff.isPure`; `hasSideEffect(_, Contained)` is `!eff.hasAmbientEffects`; `callerPermitsSideEffect(Pure)` is always `true`; `callerPermitsSideEffect(Contained)` is `!callerEffects.isPure`) |
| `reflect.isPure(target)` | `Bool` (accepts `ReflectType` of unboxed callables and erased closures) |

### IR & Backend Contracts

The typed CFG IR (`IRModule`), deterministic ABI layout metadata, drop/deinit ABI, monitor trap-unwind contract, and verifier guarantees are documented in [docs/language/IR_ABI.md](language/IR_ABI.md). Source/IR lowering emits exact IR types and callable signatures without `.any` erasures, records parser-exact source spans per instruction/terminator, and uses ordered numeric method tables for backend emission.

### What Is NOT Yet Implemented

The following features remain outside the current language version:

1. **Future `isolated object` Extensions:** Returning `@lifetime` slices/iterators/borrows derived through internal `link T` from `public` methods on `isolated object`, nested `isolated object` behind `link T`, and `sync const ptr` inside `isolated object` / `link T`.
2. **Additional Pointer & Ownership Extensions:** Storing `sync (const | mut) ptr T` in `object`/`local object`/`isolated object`/`synchronized object` fields or `newtype` wrappers remains banned (`struct`, `local struct`, and `union` structural sync fields/payloads are implemented, as are built-in containers/tuples), destructive `take` on `Result` and user-defined unions, partial field moves, `@allocator(arena)`, and `@threadlocal`.
3. **Additional Standard Library & Language Features:** Top-level conditional compilation (`#if` / `#match` for gating `[public] open` directives and module declarations — separate from body-level `comptime if` / `comptime match`; `@` annotations remain strictly non-transforming), `select` channel multiplexing / unbounded & timed channels, manual locking, runtime existential dispatch, packages, and value-constrained newtypes.
