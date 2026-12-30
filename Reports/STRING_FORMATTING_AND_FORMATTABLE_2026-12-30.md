# String Formatting, `Formattable` & `fmt"..."` Interpolation — 2026-12-30

Source specification: `Prompts/STRING_FORMATTING_AND_FORMATTABLE.md`.

## Summary of changes

- **Syntax & AST**
  - Added `fmt"..."` interpolation parsing (`FmtStringParser.swift`) with greedy `{{`/`}}` escaping, literal escape validation, full expression slots (nested quotes/closures/labels/comments/pipelines/nested `fmt`), `:?` debug specifier, parse-time rejection of empty slots/unmatched braces/unknown specs/top-level `take` or `mut`, and rejection of `fmt"..."` in match patterns.
  - Added `LilaExpr.interpolatedString([LilaInterpolatedPart])` and exhaustive visitor/rewriter, module resolution, type substitution, pointer/where passes, diagnostics signature/anchor, lowered-AST rejection, and cache DTO support.
  - Extended `LilaLexer`/token cache DTO with `.interpolatedString` tokens recognized only for standalone `fmt` immediately followed by `"`.
- **Standard library**
  - Added `public typespec Formattable = object { fn format(out: mut StringBuilder) }`, `@effects(Pure, Adapts) toString<local? T: Formattable>`, and compiler-internal formatting helpers in `std.string`; `StringSlice` now implements `Formattable` (header changed to `@effects(Contained)`, pure methods retained) and `StringBuilder` read-only methods are explicitly `@effects(Pure)`.
  - Re-exported `Formattable` and `StringBuilder` in `std.prelude`.
  - Migrated `std.io.{print, println, write, writeLine, eprint, eprintln}` to `__formatDisplay<T>` with `@effects(IO.Console, Adapts)`; `Debug.println` remains strictly structural.
- **Type checker / dispatch**
  - Added `FormatChecking.swift`: static slot dispatch (direct `String` fast path, Formattable value/borrow helpers, structural value/borrow helpers, quoted/escaped debug string helpers), deferred unconstrained generic dispatch at monomorphization, and `__formatDisplay` handling.
  - Added compiler-registered `Formattable` conformances for built-in scalar/String types and pointer/borrow forwarding for Formattable; added compiler-synthesized built-in `format(out: mut StringBuilder)` lowering to `StringBuilder.append(__formatValue(...))` with local-safe `Contained` checks and Adapts collector integration.
  - Added explicit conformance rejection for non-copyable sync-bearing types implementing `Formattable`; seeded synthesized format helpers into stdlib reachability pruning; registered non-generic local object/union defs for helper specialization lookup.
- **Docs & tests**
  - Updated `docs/LANGUAGE_REFERENCE.md`, `docs/language/{STANDARD_LIBRARY,SIDE_EFFECTS,TYPESPECS_AND_GENERICS}.md`.
  - Added `Tests/LilaStringFormattingAndFormattableTests.swift` (16 tests: syntax/lexer/AST cache, builtins/user/local/isolated/sync/union conformances, pointer auto-deref, `{:?}` quoting/structural fallback, std.io vs Debug alignment, sequential segment checks, comptime, C-backend parity, Pure/Adapts/Pure-Read/effect/conformance rejections).

## Audit findings resolved in the spec

- `StringBuilder` has `append`, `appendLine`, `clear`, `count`, `isEmpty`, `toString`; no `appendSlice` or `withCapacity` (spec corrected).
- Existing structural container/object debug output does not quote nested String fields; `{s:?}` adds explicit quoted/escaped string formatting while nested composites stay aligned with `Debug.println` (spec corrected).
- `std.convert.toString` already exists as structural conversion helper; added distinct `std.string.toString` for Formattable (spec clarified).
- Fresh temporary drops follow existing LILA full-expression reverse drop order rather than per-segment immediate drops; segment expressions are still checked/evaluated left-to-right and borrow-checked sequentially (spec corrected).
- Formatting lowers to ordinary calls + existing `__formatValue` + string concatenation (no new IR/VM opcodes); custom formatters still write into real local `StringBuilder`s.
