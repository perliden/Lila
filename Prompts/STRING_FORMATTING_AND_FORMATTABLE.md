# LILA String Formatting, Formattable & fmt"..." Interpolation Specification

Status: Implemented specification (audited against `Sources/LilaCompiler/`,
`LilaStandardLibrary/std/{string,io,prelude}.lila`, the C runtime, and `Tests/`).

Baseline alignments assumed: `@effects`/`@banEffects` + `Adapts`, generalized
whole-value `take` and consuming methods, Callables & Invocations v2, non-`take`
parameter auto-borrowing and strict ownership transfer, static members,
structural `sync (const | mut) ptr` fields in structs/unions, and comptime
evaluation.

## Audit corrections relative to the initial draft

- **`StringBuilder` API:** the repository `std.string.StringBuilder` exposes
  `init()`, `count()`, `isEmpty()`, `mutating fn append(s: String)`,
  `mutating fn appendLine(s: String)`, `mutating fn clear()`, and
  `toString()`. It has **no** `appendSlice(...)` or `withCapacity(Int)`.
  Formatting therefore uses `append(String)` / `toString()` and does not claim
  pre-sizing or a slice append overload.
- **Structural debug formatting:** existing `print`/`println`/`Debug.println`
  formatting of `struct`/`object`/`union`/tuple/container elements does **not**
  quote `String` fields (e.g. `(1, hi)`, `Person(age: 30, name: Anonymous)`).
  `{s:?}` introduces an explicit quoted/escaped string debug form; nested
  container/composite structural formatting remains aligned with
  `Debug.println` (not with the draft's incorrect claim that existing field
  debug already quotes strings).
- **`std.convert.toString` already exists** (`std.convert.toString<local? T>`
  structural formatting via `__formatValue`). `std.string.toString` is added as
  the Formattable-backed helper; the two are distinct free functions and
  existing `std.convert.toString` behavior is preserved.
- **`StringSlice` object header:** changes from `@effects(Pure)` to
  `@effects(Contained)` so its `@effects(Contained) public fn format(...)`
  conformance member is within the object's effect bound; its existing methods
  stay explicitly `@effects(Pure)`.
- **Formatting helpers instead of direct builder intrinsics:** formatting
  lowers during type checking to normal calls and `String` concatenation over a
  small set of `std.string` helpers (backed by `StringBuilder` and the existing
  `__formatValue<T>` structural runtime intrinsic):
  `__formatFormattable`, `__formatFormattableBorrow`, `__formatStructural`,
  `__formatStructuralBorrow`, `__fmtDebugQuoted`, `__fmtDebugQuotedBorrow`,
  `__fmtDebugQuoteString`, plus the compiler-recognized `__formatDisplay<T>`
  used by `std.io`. This keeps zero new IR instructions/VM opcodes and full
  LilaVM/C/comptime parity; structural/built-in slots concatenate their
  formatted segment strings through normal `String` concatenation rather than
  mutating one compiler-local builder. User-defined `Formattable.format` calls
  receive a real local `StringBuilder` and append directly to it. The module
  reachability pruner seeds these synthesized helper roots so stdlib pruning
  never drops them.
- **`take`/`mut` at an interpolation top level** is rejected at parse time (and
  guarded in the checker). Nested `take`/`mut` inside sub-calls remain allowed
  outside Pure-Read Conditions.
- **Unknown `:spec`** is a syntax error at parse time (only `:?` is accepted,
  with no whitespace between `:` and `?`).
- **Compile-time evaluation** works because formatting lowers to ordinary calls
  and the existing structural intrinsic; comptime uses the same code paths.

Goal: Provide compile-time-checked, opt-in string formatting via a `fmt"..."`
string prefix and a local `std.string.StringBuilder`-backed `Formattable`
behavioral typespec for custom formatting, with aligned default dispatch for
`std.io` printing.

## 1. Opt-In `fmt"..."` Interpolation Syntax & Lexical Rules

- Plain `"..."` remains literal and backwards-compatible (`{`/`}` are ordinary
  characters).
- `fmt` immediately followed by `"` (zero whitespace) starts an interpolated
  string. `fmt` remains a non-reserved identifier everywhere else.
- Literal-segment escapes: `\n`, `\t`, `\r`, `\0`, `\\`, `\"`; raw line breaks,
  unknown escapes (including `\{`/`\}` with a `{{`/`}}` hint) are parse errors.
- Greedy brace escaping left-to-right: `{{` -> `{`, `}}` -> `}`;
  `{{{x}}}` -> `{` + `{x}` + `}`; `{{}}` -> `{}`. Unmatched single braces and
  empty `{}` are parse errors.
- Inside `{...}`: normal LILA expression lexing/parsing (including unescaped
  string literals, nested `fmt"..."`, calls, member/method/static calls,
  arithmetic, pipelines `|>`, inline closures). Statements (`if`, `match`,
  `let`, `var`) are not expressions and remain rejected.
- Whitespace is allowed around the expression. A top-level `:` introduces the
  format specifier; `:?` (no whitespace between `:` and `?`) is the only spec in
  v1 and requests structural debug formatting. Other specs are parse errors.
  `:` inside nested calls/labels/typed closure parameters is unaffected.
- Top-level `take` / `mut` in a slot is a compile-time error. Nested usage in
  sub-calls remains allowed subject to normal Pure-Read rules.
- `fmt"..."` is rejected in match string-literal pattern position (even with no
  interpolations); patterns continue accepting plain `"..."` only.

## 2. `Formattable` Typespec & `std.string.toString`

```lila
public typespec Formattable = object {
    fn format(out: mut StringBuilder)
}

@effects(Pure, Adapts)
public fn toString<local? T: Formattable>(value: T) -> String {
    var sb := StringBuilder()
    value.format(mut sb)
    return sb.toString()
}
```

Both `Formattable` and `StringBuilder` are re-exported from `std.prelude`.
The unannotated `format` requirement is effect-agnostic: `@effects(Contained)`
implementations work from `@effects(Pure)` callers (via local `StringBuilder`
mutation), and effectful implementations propagate concrete effects through
`@effects(<Base>, Adapts)` call sites.

Compiler-registered built-in conformances (`@effects(Contained)` semantics
implemented by the compiler): `Int8..Int64` (`Int`), `UInt8..UInt64`,
`Float32`, `Float64` (`Float`), `Bool`, and `String`. `local StringSlice`
explicitly declares `implements Formattable` and a `Contained` `format` method.
Pointer/borrow types to a Formattable type also satisfy `Formattable` for
formatting dispatch (read-only auto-deref; see §3).

User conformance rules:

- `object`, `local object`, `isolated object`, and `union` may opt in via
  `implements Formattable` and implement `public fn format(out: mut StringBuilder)`.
- An `isolated object` implementing `Formattable` is formattable in `{x}`
  (read-only borrow); `{x:?}` and non-Formattable isolated objects are rejected.
- `synchronized object` and `Copyable` containsSync unions may implement
  `Formattable`; formatting through a `sync` handle emits `Sync.Read` and
  remains bound by the monitor ceiling. Both remain rejected in Pure-Read
  Conditions under Snapshot-First and rejected by `{x:?}`.
- `!Copyable` containsSync unions cannot implement `Formattable` (non-consuming
  methods are rejected).
- `struct`, `local struct`, and `newtype` cannot implement `Formattable`
  directly (no methods; `newtype` also has no body) and use structural fallback
  in §3 (`newtype` formats as its underlying type).

## 3. Formatting Dispatch, Fallback Rules & `std.io` Alignment

### 3.1 Static Dispatch Inside `fmt"..."`

For each `{expr}` with concrete type `T`:

1. **`{expr:?}` debug formatting:** bypasses custom `Formattable.format`; uses
   the built-in structural formatter. For `String`, `local StringSlice`, and
   pointers/borrows to them, formats as a quoted, escaped string literal
   (escaping `\n`, `\t`, `\r`, `\0`, `\\`, `\"` and surrounding with `"`).
   Other compiler-printable types match the `Debug.println` /
   `LANGUAGE_REFERENCE.md` printable table (including containers, tuples,
   ranges, structs/objects/unions/newtypes, view/mut/single/multiple-const
   pointers). Unprintable types (`Void`, isolated object, `link T`,
   synchronized object, `sync ptr`, containsSync structs/unions, functions,
   invocations, thread handles, channels, composites containing them) are
   compile-time errors even if the type implements `Formattable`.
2. **`{expr}` default formatting:**
   - **Pointer/borrow auto-deref:** `view U`, `mut U`, `single (const|mut) ptr U`,
     `multiple const ptr U`, and 2-level view/mut over those dispatch against
     `U`'s formatting, borrowing read-only and leaving single-pointer bindings
     `Live` (nonzero new pointer ownership is created; `mut` exclusivity is
     preserved).
   - **String fast path:** a direct `String` expression is appended/used as-is.
   - **`Formattable` dispatch:** if `T` (or its peeled pointee) satisfies
     `Formattable`, call `format(mut StringBuilder)` through a `StringBuilder`
     backed helper and receive the resulting `String`. Built-in conformances
     use the structural formatter to produce their text; `StringSlice` formats
     its sliced UTF-8 text.
   - **Structural fallback:** for non-Formattable compiler-printable types
     (struct, object, union, tuple, `Array`, `FixedArray`, `Slice`, `MutSlice`,
     `Range`, `ClosedRange`, newtype, pointers/borrows to printable types), use
     the existing structural formatter (`__formatValue`) writing the resulting
     text. Container/composite elements are formatted structurally (matching
     `Debug.println`), never recursively invoking custom `Formattable.format`.
   - **Unformattable error:** otherwise compile-time type error (same
     unprintable set as debug, plus non-Formattable isolated/synchronized
     objects, containsSync structs/unions, etc.).
3. Literal segments are decoded once at compile time; empty segments are
   elided. A `fmt"..."` with zero interpolation slots folds to a plain `String`
   literal (zero runtime formatting).

### 3.2 Generics & `@effects(<Base>, Adapts)`

- `<local? T: Formattable>` dispatches parametrically to `format(mut sb)`;
  inside an `Adapts` declaration this is an Adapting Category (2) operation.
- Unconstrained `<local? T>` (and other non-Formattable abstract parameters)
  defer Formattable/printability resolution to monomorphization, rejecting
  unformattable instantiations and propagating concrete formatter effects there.
- Pointer/borrow conformance forwarding is used only for `Formattable`
  (local/single/multiple-const pointers and existing `sync` pointer forwarding);
  it does not make pointers inherit other typespecs.

### 3.3 `std.io` Alignment

- `std.io.{print, println, write, writeLine, eprint, eprintln}` dispatch through
  the same default formatter (`__formatDisplay<T>`) and are annotated
  `@effects(IO.Console, Adapts)` so custom formatter effects propagate at
  monomorphization.
- `Debug.println(value)` remains strictly structural (`__formatValue`), never
  invoking custom `Formattable.format`.

## 4. Checking Order, Lowering, Ownership, Effects & Comptime

- Interpolated expressions are checked once, before lowering, for types,
  borrow/exclusivity, effects, and Pure-Read Conditions. Top-level `take`/`mut`
  is rejected. Compiler-internal `StringBuilder` state in helpers is
  function-local and does not trigger Pure-Read rejections or `@effects(Pure)`
  violations.
- A `fmt"..."` is `@effects(Pure)` when all segment expressions and resolved
  formatter bodies are pure or local-safe `Contained`. Formatter effects
  propagate through the helper and to the enclosing call via `Adapts`.
- Segments are checked and evaluated left-to-right; each segment is checked
  against borrow/exclusivity state sequentially so consecutive mutating calls
  such as `fmt"{it.next()} {it.next()}"` type-check without false cross-segment
  borrow conflicts. Fresh `!Copyable` temporaries follow existing LILA
  full-expression drop rules (dropped at the end of the enclosing full
  expression in reverse evaluation order, e.g. `fmt"{Res()} {Res()}"` drops the
  second temporary before the first), with deinit effects checked against the
  caller; trap unwinding cleans up live temporaries normally.
- Ownership: formatting never consumes a value; single/view/mut pointers and
  isolated objects are read-only borrowed; `StringBuilder` outputs are local.
- Comptime works in `comptime fn`, `comptime { ... }`, `comptime <expr>`, and
  `compileError(fmt"...")` when slots/formatters are comptime-evaluable.
- Zero new IR instructions or VM opcodes: lowers to ordinary calls, the
  existing structural `__formatValue` intrinsic, and string concatenation,
  preserving LilaVM/C/comptime parity.
- Single-literal `fmt"plain"` / `fmt"{{braces}}"` folds to `.string`.
- AST: `LilaExpr.interpolatedString([LilaInterpolatedPart])` is handled
  exhaustively by AST visitor/rewriter, module resolution, type substitution,
  pointer/where passes, cache DTOs, and diagnostics; no `default:` catch-alls.

## 5. Conformance Test Matrix

Positive:

- Basic interpolation, empty-literal folding, greedy brace escaping
  (`fmt"{{{x}}}"` -> `{42}`), unescaped inner quotes/labeled args/pipelines/
  closures/nested `fmt`.
- `fmt` as variable/parameter/field/function name outside interpolation.
- Built-in Formattable conformances (`Int*`, `UInt*`, `Float*`, `Bool`,
  `String`, `local StringSlice`) via `fmt`, `std.string.toString`, and generic
  `<T: Formattable>`.
- User `object`, `local object`, `isolated object`, `synchronized object`
  (emits `Sync.Read`), and `union` implementations, including pointer/borrow
  auto-deref preserving single pointer liveness and exclusivity.
- `{expr:?}` bypassing custom `format` and `{s:?}` quoted/escaped strings and
  slices; structural fallback for struct/newtype/containers/tuples/ranges.
- `std.io.println` using custom `format` with effect propagation; `Debug.println`
  remaining structural.
- `@effects(Pure)` callers with `Contained` formatters; Pure-Read Conditions
  with pure segments; `Adapts` generic dispatch.
- Sequential segment evaluation/drop/borrow release.
- Comptime and LilaVM/C parity.

Negative:

- Empty `{}`, unmatched `{`/`}`, `\{`/`\}`, raw newline in literal, unknown
  `:spec`, `: ?`, statements in slot, `fmt"..."` in match pattern, top-level
  `{take p}`/`{mut x}`.
- Debug on unprintable types (Void, isolated/synchronized objects, sync/link
  pointers, containsSync composites, closures, invocations, thread handles,
  channels) even if Formattable.
- Default on unformattable types (same plus non-Formattable isolated/sync etc).
- Pure-Read Condition rejections (`counter.get()`, sync receiver Snapshot-First,
  mut call/mut arg, Globals.Write/Sync formatter).
- `@effects(Pure)` rejecting effectful formatter (IO.Console/Globals.Read).
- `!Copyable` containsSync union / struct / newtype `implements Formattable`.

## 6. Docs & Follow-ups

Update `docs/LANGUAGE_REFERENCE.md` (§2, §4, §10, §13),
`docs/language/{STANDARD_LIBRARY,SIDE_EFFECTS,TYPESPECS_AND_GENERICS}.md`,
and write an implementation report in `Reports/`. Future work (out of scope):
default `fn toString` on Formattable, `:spec` numeric/width modifiers, and
variadic `println`/`fmt(...)`.
