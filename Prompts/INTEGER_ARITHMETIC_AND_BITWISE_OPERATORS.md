# Integer Arithmetic, 8-Bit Integers, Boolean Logic, and Bitwise Operators

**Normative Language Specification — Updated for Unified `LilaVM` & Current LILA Syntax**

This specification defines LILA's integer division and remainder operators (`div` and `mod`), floating-point division (`/`), 8-bit integer types (`Int8` and `UInt8`), non-decimal and underscore-separated numeric literals, keyword Boolean logic operators (`and`, `or`, `xor`, `not`), explicitly named bitwise and shift operators (`bitAnd`, `bitOr`, `bitXor`, `bitNot`, `shl`, `shr`), checked overflow and fixed-width bitwise semantics, operator precedence, diagnostics, and compiler/VM architecture.

---

## 1. Overview & Design Philosophy

LILA separates **floating-point division**, **integer arithmetic**, **Boolean logic**, and **bitwise manipulation** into distinct, unmistakable operations with explicit types and safe runtime semantics:

1. **Unambiguous Division Operators (`/` vs. `div` and `mod`)**: Floating-point division uses `/`, integer division uses `div`, and integer remainder uses `mod`. Dividing two integers with `/` is rejected at compile time with a targeted diagnostic pointing directly to `div` and `mod`, preventing accidental truncation bugs and removing any need for silent integer-to-floating-point coercion.
2. **Complete Fixed-Width Integer Spectrum (`Int8`–`Int64`, `UInt8`–`UInt64`)**: Adding `Int8` and `UInt8` completes LILA's power-of-two fixed-width integer hierarchy (`8`, `16`, `32`, `64` bits), integrating uniformly with checked arithmetic, explicit numeric conversions, `for` loops, `Equatable`/`Comparable`/`Hashable`, and sealed integer typespecs (`SignedInt`, `UnsignedInt`, `Integer`, `Number`).
3. **Readable, Unmistakable Keyword Boolean Logic (`and`, `or`, `xor`, `not`)**: Replacing C-style punctuation (`&&`, `||`, `!`) with English keyword operators makes logical expressions self-documenting and eliminates visual or semantic confusion with bitwise operators or `!=`. Legacy `&&`, `||`, and `!` are removed completely (not kept as aliases) with helpful parse errors guiding users to the keyword forms.
4. **Explicitly Named Bitwise Operators (`bitAnd`, `bitOr`, `bitXor`, `bitNot`, `shl`, `shr`)**: Using explicit bitwise names keeps Boolean logic and bit manipulation clearly separated in both appearance and type rules—eliminating classic C-family bugs such as writing `&` when `&&` was intended, or misreading bitwise precedence relative to `==`.
5. **Safe, Explicit, Platform-Independent Semantics**:
   - Integer arithmetic (`+`, `-`, `*`, `div`, `mod`, unary `-`) always checks for overflow and underflow at both runtime and compile time (`comptime`), never silently wrapping (unlike Nim's default wrapping behavior on some builds or C's signed UB).
   - Bitwise operations act on the fixed-width bit representation of integers, right shifts (`shr`) are always **logical** (zero-filling, even for negative signed integers), and out-of-range shift amounts (`< 0` or `>= bitWidth`) fail explicitly rather than relying on CPU-specific shift masking or undefined behavior.
6. **Strict No-Implicit-Conversion Discipline**: LILA never implicitly converts between numeric types—neither between integer widths, nor between signed and unsigned types, nor from integers to floating-point, nor in shift amounts.

---

## 2. Integer Division (`div`), Remainder (`mod`), and Floating-Point Division (`/`)

### 2.1 Operator Separation

| Operator | Operand Types | Result Type | Meaning |
|---|---|---|---|
| `/` | Same `FloatingPoint` type (`Float32` or `Float64`) | Same `FloatingPoint` type | IEEE 754 floating-point division (division by `0.0` / `-0.0` traps) |
| `div` | Same `Integer` type (`Int8`..`Int64`, `UInt8`..`UInt64`) | Same `Integer` type | Integer division truncating toward zero |
| `mod` | Same `Integer` type (`Int8`..`Int64`, `UInt8`..`UInt64`) | Same `Integer` type | Integer remainder matching truncating division |

Examples:

```lila
let a := 7 div 2    // 3
let b := 7 mod 2    // 1
let f := 7.0 / 2.0  // 3.5
```

### 2.2 Rules & Truncation Convention

1. **`/` is exclusively for floating-point division.** Integer operands (whether both operands or only one) are rejected at compile time.
2. **`div` is exclusively for integer division.** Floating-point operands are rejected at compile time.
3. **`mod` is exclusively for integer remainder.** Floating-point operands are rejected at compile time.
4. **Integer division truncates towards zero.** For example:
   - `7 div 2 == 3`
   - `-7 div 3 == -2`
   - `7 div -3 == -2`
   - `-7 div -3 == 2`
5. **Remainder follows the same convention as truncating division.** For any integer `a` and non-zero integer `b` where `a div b` does not overflow, the identity `(a div b) * b + (a mod b) == a` holds, and `a mod b` carries the sign of the dividend `a` (when non-zero). For example:
   - `7 mod 2 == 1`
   - `-7 mod 3 == -1`
   - `7 mod -3 == 1`
   - `-7 mod -3 == -1`
6. **No silent integer-to-floating-point conversion.** LILA does not silently convert integer operands to floating-point operands—even if the surrounding binding has an explicit `Float` annotation such as `let f: Float := 7 / 2`. Both operands remain integers and produce the compile-time diagnostic below.
7. **Division by zero:** Dividing by zero (`0` for `div`/`mod`, or `0.0`/`-0.0` for `/`) raises a runtime `LilaRuntimeError.divisionByZero` error (or a compile-time `LilaCompileError.comptimeError` inside `comptime`).
8. **Signed `min div -1` and `min mod -1` overflow:** For every signed integer type `T`, dividing `T.min` by `-1` overflows because `-T.min` exceeds `T.max`. Consistent with checked arithmetic and the identity `a == (a div b) * b + (a mod b)`, both `T.min div -1` and `T.min mod -1` raise a runtime `LilaRuntimeError.integerOverflow` error (or `LilaCompileError.comptimeError` inside `comptime`).

### 2.3 Helpful Compile-Time Diagnostics

Using `/` with integer operands, or mixing integers and floats across `/`, `div`, or `mod`, produces specific, actionable compile-time diagnostics (`LilaCompileError.invalidOperatorOperands`) rather than a generic type mismatch:

- **Both operands are integers with `/` (e.g., `7 / 2` or `let f: Float := 7 / 2`):**

  ```text
  compile error: The '/' operator requires floating-point operands.

  Both operands are integers ('Int64' and 'Int64').

  For integer division, use 'div'.
  For integer remainder, use 'mod'.
  ```

- **One operand is an integer and the other is floating-point with `/` (e.g., `7 / 2.0` or `Float32(2.0) / Int32(7)`):**
  The diagnostic identifies which side is an integer and which is floating-point, notes that LILA does not implicitly convert integers to floating-point, and suggests explicit conversion (`Float64(...)` / `Float32(...)`) or `div` for integer division:

  ```text
  compile error: The '/' operator requires floating-point operands.

  Left operand is 'Int64', right operand is 'Float64'.
  LILA does not implicitly convert integers to floating-point; use 'Float64(...)' to convert explicitly, or use 'div' for integer division.
  ```

- **Abstract `T: Number` constraint with `/`:**
  Because `Number` includes integer types as well as floating-point types, `/` is not available on `T: Number`. The diagnostic informs the programmer to constrain the type parameter with `FloatingPoint` for `/` or `Integer` for `div` and `mod`.
- **Floating-point operands with `div` or `mod` (e.g., `7.0 div 2.0` or `7.0 mod 2`):**
  The diagnostic states that `'div'` or `'mod'` requires integer operands, names the actual left and right operand types, and (for `div`) suggests `/` for floating-point division.
- **Mixed integer widths with `div` or `mod` (e.g., `Int8 div Int16`):**
  Produces `LilaCompileError.mixedTypeArithmetic(op:lhs:rhs:)` directing the programmer to convert one operand explicitly.

---

## 3. 8-Bit Integer Types (`Int8` and `UInt8`)

### 3.1 Full Fixed-Width Integer System

LILA provides eight fixed-width integer types across signed and unsigned representations:

#### Signed Integers

| Type | Width | Minimum | Maximum |
|---|---:|---:|---:|
| `Int8` | 8 bits | `-128` | `127` |
| `Int16` | 16 bits | `-32,768` | `32,767` |
| `Int32` | 32 bits | `-2,147,483,648` | `2,147,483,647` |
| `Int64` (`Int`) | 64 bits | `-9,223,372,036,854,775,808` | `9,223,372,036,854,775,807` |

#### Unsigned Integers

| Type | Width | Minimum | Maximum |
|---|---:|---:|---:|
| `UInt8` | 8 bits | `0` | `255` |
| `UInt16` | 16 bits | `0` | `65,535` |
| `UInt32` | 32 bits | `0` | `4,294,967,295` |
| `UInt64` | 64 bits | `0` | `18,446,744,073,709,551,615` |

### 3.2 Integration with the Type System & Runtime

`Int8` and `UInt8` behave consistently with LILA's existing integer types across every language feature:

1. **Built-in Type Names:** `"Int8"` and `"UInt8"` are reserved built-in type names (`LilaType.builtInTypeNames`) that cannot be shadowed by user declarations or bindings.
2. **Typespecs & Capabilities:**
   - `Int8` conforms to `SignedInt`, `Integer`, `Number`, `Equatable`, `Comparable`, and `Hashable`.
   - `UInt8` conforms to `UnsignedInt`, `Integer`, `Number`, `Equatable`, `Comparable`, and `Hashable`.
   - Both expose `.compare(other: Self) -> Int` and `.hash() -> UInt64`, allowing direct use as `Map` keys, `Set` elements, and generic type arguments.
3. **Arithmetic & Comparisons:** Support `+`, `-`, `*`, `div`, `mod`, `==`, `!=`, `<`, `<=`, `>`, `>=`, and (for `Int8`) unary `-`. Unary `-` on `UInt8` is a compile-time error. All arithmetic operations perform checked overflow and underflow detection (`Int8(127) + 1`, `Int8(-128) - 1`, `-Int8(-128)`, `Int8(16) * 8`, `UInt8(255) + 1`, `UInt8(0) - 1`, etc. raise `integerOverflow`).
4. **Closed-Range `for` Loops:** `for i in Int8(-2)..Int8(2)` and `for u in UInt8(253)..UInt8(255)` iterate over `Int8` and `UInt8` ranges, terminating cleanly at `Int8.max` (`127`) and `UInt8.max` (`255`) without overflowing the loop counter.
5. **No Implicit Conversions & Explicit `TargetType(expr)` Conversions:**
   - Implicit conversions between `Int8`, `UInt8`, and any other numeric type (even widening such as `Int8` to `Int16` or `Int64`) are forbidden at compile time.
   - Explicit conversions (`Int8(x)`, `UInt8(x)`, `Int64(x)`, `Float64(x)`, etc.) work between `Int8`/`UInt8` and all other numeric types.
   - Narrowing conversions check range at runtime (and `comptime`): values outside `-128...127` for `Int8` or `0...255` for `UInt8` (including negative floats such as `UInt8(-0.5)`) raise `LilaRuntimeError.conversionOverflow`.
6. **Literal Range Checking:** Compile-time literal checking verifies that integer literals assigned or passed into an `Int8` or `UInt8` context fit within `-128...127` or `0...255` respectively (e.g., `let x: Int8 := -129` and `let y: UInt8 := 256` fail at compile time with `integerLiteralOutOfRange`).
7. **Compile-Time Evaluation (`comptime`) & IR/VM Representation:** `Int8` and `UInt8` have dedicated IR types (`i8`, `u8`), constant representations, VM values, and identical tag bytes in `VMValue.builtInHash` (`11` for `Int8`, `12` for `UInt8`).

---

## 4. Numeric Literals (`0b`, `0o`, `0x`, Decimal, and `_`)

### 4.1 Supported Literal Forms

To make bitmasks, shifts, byte constants, and large numbers readable and natural alongside bitwise operators, LILA supports four integer bases and optional interior underscore separators (`_`):

| Base | Prefix | Allowed Digits | Examples |
|---|---|---|---|
| Binary | `0b` or `0B` | `0`, `1` | `0b1100`, `0b1100_1010`, `-0b1000_0000` |
| Octal | `0o` or `0O` | `0`–`7` | `0o77`, `0O3_77` |
| Hexadecimal | `0x` or `0X` | `0`–`9`, `a`–`f`, `A`–`F` | `0xFF`, `0X7f_ff`, `-0x80` |
| Decimal | *(none)* | `0`–`9` | `42`, `1_000_000`, `-128` |

Floating-point literals also permit interior underscores in the integer, fractional, and exponent parts (e.g., `3.14_15`, `1_0.5_0e1_0`).

### 4.2 Literal Validation Rules

1. **No leading or trailing underscores in digit runs:** `0b_1`, `0x_FF`, and `100_` are rejected at parse time with a `LilaParseError`.
2. **At least one valid digit after a base prefix:** Bare `0b`, `0o`, or `0x` is a parse error.
3. **Invalid digits or trailing type suffixes:** Digits invalid for the chosen base (such as `0b102` or `0o8`) and C/Rust-style suffixes (such as `100u8` or `100u32`) are rejected at parse time.
4. **Negative non-decimal literals:** A leading `-` immediately followed by a digit (including `-0b...`, `-0o...`, `-0x...`) parses as a single negative literal primary, allowing exact minimum signed values such as `-0x80` (`-128` in `Int8`) and `-0b1000_0000` to compile without intermediate positive literal overflow.
5. **Contextual typing & generic constants:** Untyped integer literals default to `Int` (`Int64`), adopt any surrounding `Int8`–`UInt64` context (including LHS integer context in `x shl 2` or `mask bitAnd 0x0F`), and are also accepted as non-type compile-time generic arguments (e.g., `FixedArray<Int8, 0x03>`).

---

## 5. Boolean Operators (`and`, `or`, `xor`, `not`)

### 5.1 Operators & Evaluation Rules

| Operator | Arity | Associativity | Evaluation Strategy | Signature |
|---|---|---|---|---|
| `not` | Unary prefix | Right | Evaluates operand | `Bool -> Bool` |
| `and` | Binary infix | Left | **Short-circuiting** | `Bool and Bool -> Bool` |
| `xor` | Binary infix | Left | Evaluates both operands | `Bool xor Bool -> Bool` |
| `or` | Binary infix | Left | **Short-circuiting** | `Bool or Bool -> Bool` |

### 5.2 Short-Circuit Evaluation

- **`and`:** Evaluates the left-hand expression first. If the left expression evaluates to `false`, the right-hand expression is **not** evaluated and the result is immediately `false`.
- **`or`:** Evaluates the left-hand expression first. If the left expression evaluates to `true`, the right-hand expression is **not** evaluated and the result is immediately `true`.
- **`xor`:** Evaluates the left-hand expression, then the right-hand expression, and returns `true` when the two `Bool` values differ (`lhs != rhs`).

Example:

```lila
if x != 0 and 100 div x > 5 {
    println("Quotient is greater than 5")
}
```

When `x == 0`, `x != 0` is `false`, so `100 div x > 5` is never evaluated and no division-by-zero error occurs.

### 5.3 Removal of `&&`, `||`, and `!` (Rationale & Diagnostics)

**Design Rationale:** Keeping `&&`, `||`, and `!` as legacy aliases alongside `and`, `or`, and `not` would split idioms across codebases and reintroduce symbol-vs-keyword ambiguity. Instead, LILA removes `&&`, `||`, and unary `!` completely while keeping `!=` unchanged as the inequality comparison operator.

- Using `!` as a unary prefix operator produces a parse error:
  `"the '!' operator is not supported in LILA; use 'not' for Boolean negation or 'bitNot' for bitwise NOT"`
- Using `operator !` in an object or typespec produces a parse error:
  `"operator '!' is not supported in LILA; use 'operator not'"`
- Using `&&` produces a parse error:
  `"the '&&' operator is not supported in LILA; use 'and' for Boolean AND or 'bitAnd' for bitwise AND"`
- Using `||` produces a parse error:
  `"the '||' operator is not supported in LILA; use 'or' for Boolean OR or 'bitOr' for bitwise OR"`
- Passing integer operands to `and`, `or`, `xor`, or `not` produces a compile error (`invalidOperatorOperands`) pointing to `bitAnd`, `bitOr`, `bitXor`, or `bitNot`.

### 5.4 Keyword Boundaries

`and`, `or`, `xor`, and `not` are reserved keywords (`LilaLexicon.keywords`). When lexed as operators, the parser enforces identifier word boundaries so that identifiers beginning with operator names (such as `android`, `order`, `nothing`, `xorg`) continue to parse as normal identifiers, while parenthesized calls such as `not(flag)` continue to parse as unary `not` applied to `(flag)`.

---

## 6. Bitwise and Shift Operators (`bitAnd`, `bitOr`, `bitXor`, `bitNot`, `shl`, `shr`)

### 6.1 Operators & Examples

| Operator | Arity | Associativity | Meaning | Operand Types |
|---|---|---|---|---|
| `bitNot` | Unary prefix | Right | Bitwise NOT (ones' complement across all bits of the type) | Any `Integer` type `I -> I` |
| `bitAnd` | Binary infix | Left | Bitwise AND | Same `Integer` type `I, I -> I` |
| `bitOr` | Binary infix | Left | Bitwise OR | Same `Integer` type `I, I -> I` |
| `bitXor` | Binary infix | Left | Bitwise XOR | Same `Integer` type `I, I -> I` |
| `shl` | Binary infix | Left | Shift bits left (zero-fill vacated low bits) | Same `Integer` type `I, I -> I` |
| `shr` | Binary infix | Left | Logical shift bits right (zero-fill vacated high bits) | Same `Integer` type `I, I -> I` |

Examples:

```lila
let a := 0b1100
let b := 0b1010

let c := a bitAnd b   // 0b1000 (8)
let d := a bitOr b    // 0b1110 (14)
let e := a bitXor b   // 0b0110 (6)
let f := bitNot a     // bitwise complement across all 64 bits of Int64

let g := a shl 2      // 0b110000 (48)
let h := a shr 2      // 0b0011 (3)
```

### 6.2 Rationale for Explicitly Named Operators

Bitwise operations are relatively rare compared to Boolean logic, arithmetic, and comparisons, yet C-style punctuation (`&`, `|`, `^`, `~`, `<<`, `>>`) invites two perennial classes of mistakes:
- Confusing bitwise `&`/`|`/`~` with logical `&&`/`||`/`!` (and confusing `^` with exponentiation).
- Missing subtle interactions with `<` / `>` / `|` in generics and union syntax.

Naming them explicitly (`bitAnd`, `bitOr`, `bitXor`, `bitNot`, `shl`, `shr`) makes bit-level code self-explanatory at the call site, completely distinct from Boolean `and`/`or`/`xor`/`not`, and unambiguous in the grammar.

### 6.3 Fixed-Width Bitwise & Shift Semantics

1. **Integer types only:** All six bitwise operators apply exclusively to integer types (`Int8`–`Int64` and `UInt8`–`UInt64`). Using them with `Bool` or `Float32`/`Float64` is a compile-time error (`invalidOperatorOperands`)—with specific hints pointing `Bool` operands to `and`/`or`/`xor`/`not`.
2. **Fixed-width bit representation:** Bitwise operators operate on the exact fixed-width bit pattern of the integer type (8, 16, 32, or 64 bits): two's complement representation for signed integers (`Int8`..`Int64`) and unsigned binary representation for unsigned integers (`UInt8`..`UInt64`).
3. **Signed `bitNot`:** `bitNot x` inverts every bit of `x` within its fixed width (for two's complement signed integers, `bitNot x == -x - 1` except without triggering arithmetic overflow—for example, `bitNot Int8(0) == -1`, `bitNot Int8(-1) == 0`, `bitNot Int8(-128) == 127`, and `bitNot Int8(0b0000_1111) == -16`).
4. **Left shift (`shl`):**
   - Shifts the fixed-width bit pattern left by `shift` bits and fills vacated least-significant bits with `0`.
   - Bits shifted past the most-significant bit position of the fixed width are discarded without raising an arithmetic overflow error (for example, `Int8(1) shl Int8(7) == -128`, `UInt8(0x81) shl UInt8(1) == 0x02`).
5. **Logical right shift (`shr`):**
   - **Always performs logical (unsigned) right shifting**, filling vacated most-significant bits with `0`, for both unsigned and signed integer types.
   - Arithmetic sign-extending right shift is **not** performed on signed integers; instead, signed integers shift their underlying two's-complement bit pattern logically as unsigned bits and reinterpret the result as the signed type. For example:
     - `Int8(-1) shr Int8(1) == 127` (`0b1111_1111` -> `0b0111_1111`)
     - `Int8(-128) shr Int8(7) == 1` (`0b1000_0000` -> `0b0000_0001`)
     - `Int64(-1) shr 1 == 9223372036854775807`
   - **Rationale:** Defining `shr` uniformly as logical zero-filling ensures that bitwise operations treat every integer purely as a fixed-width bag of bits, matching `bitNot` and `shl` without unexpected sign propagation.
6. **Shift amount type rule:**
   - **Design Rationale:** Consistent with LILA's strict no-mixed-type rule across all binary operators, `shl` and `shr` require the right-hand shift amount to have the **exact same integer type** as the left-hand operand (for example, `UInt8 shl UInt8` or `Int16 shr Int16`).
   - Untyped integer literals on the right automatically adopt the left operand's integer type (so `x shl 2` compiles directly for any integer variable `x: Int8`, `x: UInt32`, etc., provided `2` fits in `x`'s type). Mixed-type expressions like `a shl b` where `a: UInt8` and `b: Int64` fail with `mixedTypeArithmetic` and require an explicit conversion (`a shl UInt8(b)`).
7. **Out-of-range shift amounts (`< 0` or `>= bitWidth`):**
   - **Design Rationale:** Many CPUs mask shift counts modulo the register width (e.g., shifting a 32-bit integer by 32 yields `x shl 0`), while C/LLVM treat oversized or negative shifts as undefined behavior. LILA rejects CPU-specific masking and silent zeroing in favor of explicit bounds checking.
   - The valid shift range for an integer type of width `W` bits is `0 <= amount < W` (`0..<8` for `Int8`/`UInt8`, `0..<16` for `Int16`/`UInt16`, `0..<32` for `Int32`/`UInt32`, `0..<64` for `Int64`/`UInt64`).
   - Shifting by a negative amount (`amount < 0`) or by an amount greater than or equal to the type's bit width (`amount >= W`) produces:
     - `LilaRuntimeError.invalidShiftAmount(amount:type:bitWidth:)` at runtime (e.g., `"runtime error: shift amount '8' is out of range for 'Int8' (valid range: 0..<8)"`).
     - `LilaCompileError.comptimeError(...)` inside `comptime` evaluation.

---

## 7. Arithmetic, Overflow & Bitwise Semantics

LILA preserves its existing **always-checked integer arithmetic philosophy**:

1. **Checked signed and unsigned arithmetic:** Signed (`Int8`–`Int64`) and unsigned (`UInt8`–`UInt64`) `+`, `-`, `*`, `div`, `mod`, and signed unary `-` always check for overflow and underflow in all build and strictness configurations (`easy`, `moderate`, `laborious`). Overflow or underflow raises `LilaRuntimeError.integerOverflow` at runtime (or `LilaCompileError.comptimeError` in `comptime`).
2. **No wrapping default:** LILA deliberately does **not** adopt Nim's wrapping arithmetic behavior (such as wrapping unsigned subtraction or wrapping signed release builds).
3. **Non-overflowing fixed-width bitwise behavior:** Bitwise operations (`bitAnd`, `bitOr`, `bitXor`, `bitNot`, `shl`, `shr`) are bit-manipulation primitives rather than numerical magnitude operations. They never raise arithmetic overflow when setting, inverting, or shifting bits out of the high end of a fixed-width word (including shifting a `1` bit into or past the sign bit of a signed integer). The only runtime failure on bitwise operations is an out-of-range shift count (`< 0` or `>= bitWidth`) on `shl`/`shr`.

---

## 8. Operator Precedence, Associativity & Overloading

### 8.1 Precedence Hierarchy (Highest to Lowest)

| Level | Operators | Associativity | Category | Built-In Type Rules |
|---|---|---|---|---|
| **1** | `(expr)`, literals, `[...]`, vars, `self`, calls, `f<T>(...)`, `T(...)`, `.member`, `a[i]` | **Left** | Primary & Postfix | — |
| **2** | `-`, `not`, `bitNot` *(also `comptime`, `try`, `invocation`, `takes`)* | **Right** | Unary | `-SignedInt -> SignedInt`, `-Float -> Float`<br>`not Bool -> Bool`, `bitNot Integer -> Integer` |
| **3** | `*`, `/`, `div`, `mod` | **Left** | Multiplicative | `N * N -> N` (`Number`)<br>`F / F -> F` (`FloatingPoint`)<br>`I div I -> I`, `I mod I -> I` (`Integer`) |
| **4** | `+`, `-`, `++` | **Left** | Additive & Concat | `N + N -> N`, `N - N -> N` (`Number`)<br>`String ++ String -> String` |
| **5** | `shl`, `shr` | **Left** | Shift | `I shl I -> I`, `I shr I -> I` (`Integer`) |
| **6** | `bitAnd` | **Left** | Bitwise AND | `I bitAnd I -> I` (`Integer`) |
| **7** | `bitXor` | **Left** | Bitwise XOR | `I bitXor I -> I` (`Integer`) |
| **8** | `bitOr` | **Left** | Bitwise OR | `I bitOr I -> I` (`Integer`) |
| **9** | `==`, `!=`, `<`, `<=`, `>`, `>=` | **Non-associative** | Comparison | `T == T -> Bool`, `T != T -> Bool`<br>`N [<, <=, >, >=] N -> Bool` (`Number`) |
| **10** | `and` | **Left** | Boolean AND (short-circuit) | `Bool and Bool -> Bool` |
| **11** | `xor` | **Left** | Boolean XOR | `Bool xor Bool -> Bool` |
| **12** | `or` | **Left** | Boolean OR (short-circuit) | `Bool or Bool -> Bool` |

### 8.2 Precedence Design Rationale

1. **Bitwise and shift operators bind tighter than comparison operators (Levels 5–8 > Level 9):**
   In C, `&`, `^`, and `|` famously bind looser than `==` and `!=`, causing `(flags & MASK == 0)` to parse as `flags & (MASK == 0)`. LILA places `shl`/`shr`, `bitAnd`, `bitXor`, and `bitOr` **above** comparisons so that natural mask tests such as:
   ```lila
   if flags bitAnd mask == 0 { ... }
   ```
   parse as `(flags bitAnd mask) == 0` without requiring extra parentheses.
2. **Shift binds tighter than bitwise masks, and `bitAnd > bitXor > bitOr`:**
   Arithmetic (`+`, `-`) binds tighter than shifts (`1 + 2 shl 1 == 6`), shifts bind tighter than `bitAnd`, and `bitAnd` > `bitXor` > `bitOr` mirrors standard boolean-algebra product-before-sum conventions (`0b1100 bitOr 0b0110 bitXor 0b0101 == 0b1111`).
3. **Boolean precedence `and > xor > or`:**
   Consistent with `bitAnd > bitXor > bitOr` and logical conjunctive-normal intuition, `and` binds tighter than `xor`, which binds tighter than `or` (`true or false and false == true`, `true or true xor true == true`, `false and true xor true == true`).

### 8.3 Custom Operator Overloading & Typespec Capabilities

- **Overloadable operators on `object` and behavioral `typespec`:**
  - Unary (`1` parameter of type `Self`): `-`, `not`, `bitNot`.
  - Binary (`2` parameters, at least one `Self`): `+`, `-`, `*`, `/`, `div`, `mod`, `++`, `shl`, `shr`, `bitAnd`, `bitXor`, `bitOr`, `==`, `!=`, `<`, `<=`, `>`, `>=`.
  - Short-circuiting / pure-Boolean `and`, `or`, `xor` are **not** overloadable as custom operators.
- **Built-in numeric typespec operator tables (`LilaTypespecChecker`):**
  - `Number` provides `+`, `-`, `*`, comparisons (`==`, `!=`, `<`, `<=`, `>`, `>=`), `compare`, and `hash` (it does **not** provide `/` or `div`/`mod`).
  - `FloatingPoint` additionally provides `/` and unary `-`.
  - `Integer` (`SignedInt | UnsignedInt`) additionally provides `div`, `mod`, `bitAnd`, `bitOr`, `bitXor`, `bitNot`, `shl`, and `shr`.
  - `SignedInt` additionally provides unary `-`.

---

## 9. Compiler, IR, Bytecode VM & Comptime Architecture

Since the consolidation on `LilaVM` (retiring the legacy tree-walking evaluators), all compile-time (`comptime`) and runtime execution runs through one unified pipeline:

1. **AST & Shared Numeric/Bitwise Primitives (`Sources/LilaCompiler/LilaAST.swift`):**
   - `LilaType` includes `.int8` and `.uint8` (`isSignedInteger`, `isUnsignedInteger`, `isBuiltInValueType`, `builtInTypeNames`).
   - `LilaUnaryOp` includes `.bitNot`; `LilaBinaryOp` includes `.intDivide`, `.intModulo`, `.logicalXor`, `.bitAnd`, `.bitOr`, `.bitXor`, `.shl`, `.shr`; `LilaOperatorSymbol` maps all overloadable keyword and symbol operators to mangled names (`idiv`, `mod`, `not`, `bitand`, `bitor`, `bitxor`, `bitnot`, `shl`, `shr`).
   - `LilaNumericLiteralParser` provides one shared parser for decimal, `0b`, `0o`, `0x`, leading `-`, and `_` separators across type checking and IR lowering.
   - `LilaIntegerOps` provides `validateShiftAmount`, `logicalLeftShift`, and `logicalRightShift` (explicitly converting signed integers via unsigned `bitPattern` so Swift's arithmetic `>>`/`&>>` never sign-extends `shr`).
2. **Lexer & Parser (`Sources/LilaCompiler/LilaParser.swift`):**
   - `LilaLexicon.keywords` reserves `div`, `mod`, `and`, `or`, `xor`, `not`, `bitAnd`, `bitOr`, `bitXor`, `bitNot`, `shl`, `shr`.
   - `OperatorEntry` tracks `isKeyword` so `LeftAssociative`, `UnaryParser`, and `OperatorSymbolParser` enforce identifier word boundaries (`!isIdentifierContinue`).
   - `NumericLiteral` and `TypeArgParser` parse binary, octal, hexadecimal, and underscore-separated literals.
   - `UnaryParser`, `ComparisonParser`, and `ExpressionParser` implement the 12-level precedence chain and emit targeted `LilaSyntaxError` diagnostics for removed `&&`, `||`, and `!`.
3. **Static Checking & `where` Inference (`LilaTypeChecker.swift`, `LilaTypespecChecker.swift`, `LilaWhereInference.swift`, `LilaPointerChecker.swift`, `LilaModuleSystem.swift`):**
   - Enforces float-only `/`, integer-only `div`/`mod`/`bit*`/`shl`/`shr`, `Bool`-only `and`/`or`/`xor`/`not`, untyped literal propagation (`isUntypedNumericExpr` and `checkNumericPairFull`), and `Int8`/`UInt8` range/conversion checks.
   - `LilaWhereInference` infers monomorphic parameter and return types seamlessly across `Int8`, `UInt8`, `div`, `mod`, `xor`, `bitNot`, and all bitwise/shift operators.
4. **IR, Bytecode & Unified VM (`LilaIR.swift`, `LilaIRLowerer.swift`, `LilaBytecode.swift`, `LilaVM.swift`, `LilaVMComptimeEvaluator.swift`, `LilaRuntime.swift`):**
   - `IRType` and `IRConst` represent `i8`/`u8` natively; `LilaIRLowerer` lowers `and` and `or` to short-circuiting CFG conditional branches (`and_rhs`/`and_false`, `or_rhs`/`or_true`) while lowering `xor`, `div`, `mod`, and bitwise/shift operations to typed `.binary`/`.unary` instructions.
   - `LilaVM` executes both `.runtime` and `.comptime` modes identically using `LilaIntegerOps` and checked arithmetic (`addingReportingOverflow`, `subtractingReportingOverflow`, `multipliedReportingOverflow`, `dividedReportingOverflow`, `remainderReportingOverflow`).
   - `LilaValue` (`LilaRuntime.swift`) and `VMValue` (`LilaVM.swift`) use matching `builtInHash` tag bytes (`11` for `Int8`, `12` for `UInt8`) and `LilaType.matches(value:)` entries for `Int8`/`UInt8`.
5. **Standard Library, Examples & Test Suite:**
   - Standard-library modules in `LilaStandardLibrary/` (e.g., `std.math`, `std.convert`, `std.collections`, `std.random`, `std.time`, `std.path`) and all examples in `Examples/` (including `Examples/integers_and_bitwise.lila`) use `div`, `mod`, `and`, `or`, and `not`.
   - `Tests/LilaArithmeticAndBitwiseTests.swift` exercises `div`/`mod` truncation, signed/unsigned overflow, division/modulo by zero, `Int8`/`UInt8` bounds/conversions/collections, non-decimal and underscore literals, Boolean short-circuiting and `xor`, logical right shifts and out-of-range shift errors, precedence, custom operators, `where` inference, and all helpful error diagnostics.
