# Forward Pipe Operator (`|>`) Implementation Report — 2026-12-23

- **Original Prompt:** [Prompts/FORWARD_PIPE_OPERATOR.md](../Prompts/FORWARD_PIPE_OPERATOR.md)
- **Status:** Complete — self-contained lexer/parser/AST desugaring, REPL continuation, diagnostic anchoring, living documentation, and 14-test suite (`LilaForwardPipeTests`).

---

## 1. Summary of Changes

### Compiler & CLI
- **`Sources/LilaCompiler/LilaParser/LilaLexer.swift`**
  - Added `"|>"` to `LilaLexer.multiCharOperators` so `|>` greedily emits `.operatorSymbol("|>")` without colliding with `|`, `||`, `->`, or `=>`.
- **`Sources/LilaCompiler/LilaParser/ExpressionParsers.swift`**
  - Added `matchesContextualTakePrefix(in:)` shared by both `UnaryParser` and `CallArgsParser`, treating `take` as ownership transfer only when followed by required whitespace and a valid target starter that is not a binary keyword operator (`div`, `mod`, `shl`, `shr`, `bitAnd`, `bitOr`, `bitXor`, `and`, `or`, `xor`, `in`).
  - Updated `CallArgsParser` to check whether a `mut`/`take`-prefixed argument is actually the LHS of a `|>` pipeline (rolling back transient `ParserSyntaxRecorder` frames on speculative `RangeParser` probe) so `println(take p |> consume(5))` and `println(mut x |> transform())` attribute the prefix to the pipe LHS rather than the outer call argument.
  - Added `PipeForwardParser` at **Level 10** (left-associative, below `RangeParser` Level 9 and above `ComparisonParser` Level 11):
    - Narrow continuation lookahead skipping newlines, `//` line comments, and nested/multi-line `/* ... */` block comments before `|>` (only when `|>` is the next non-trivia token) and immediately after `|>`; `;` still terminates statements.
    - Parses RHS at **Level 9 (Range)**, rejecting binary/range/unary non-call RHS forms (`x |> f() + 1`, `x |> not f()`, `x |> -f()`) with a parenthesization hint.
    - Rejects parenthesized whole-RHS calls (`x |> (f())`) via `isWholeExprParenthesized(_:)` (string/escape/comment aware) while permitting postfix indirect calls (`x |> (fnRef)(a)`, `x |> (getHandler())(a)`, `x |> (fn(v: Int) -> Int = v + 1)()`).
    - Rejects `mut` on the LHS and `take`/`mut` directly before the RHS call; preserves `take`/`mut` inside RHS argument lists.
    - Exhaustive `switch` over `LilaExpr` (no `default:`) desugaring `.call`, `.genericCall`, `.methodCall`, `.callValue`, `.qualifiedVariant(..., args: .some)`, and `.reflectCall(..., targetType: nil, ...)` with `lhs` (or `take inner`) prepended as argument 0, preserving `lhs.start..rhs.end` outer span and child spans.
  - Updated `AtomicParser.parse` to emit `"unexpected token '|>' at start of expression"` for leading `|>` (including after `;`).
  - Updated `ComparisonParser.parse` to delegate to `PipeForwardParser`.
- **`Sources/LilaCompiler/DiagnosticSourceSpan.swift`**
  - Added `.operatorSymbol("|>")` to fallback token-anchoring score heuristics.
- **`Sources/LilaCLI/main.swift`**
  - Added `endsWithIncompletePipe(_:)` to `needsMoreREPLInput(_:)` so trailing-pipe multiline input continues onto the next line in the REPL.

### Documentation & Archive
- **`Prompts/FORWARD_PIPE_OPERATOR.md`**: Archived the specification with all five clarifications folded in.
- **`docs/language/FORWARD_PIPE.md`**: Added focused living reference covering desugaring, evaluation order, precedence, multiline/comment rules, contextual `take`, diagnostics, and semantic integration.
- **`docs/LANGUAGE_REFERENCE.md`**: Updated Section 1 (statement terminators & multiline continuation) and Section 3 (precedence table Levels 10–14 and Forward Pipe Operator subsection cross-linking `docs/language/FORWARD_PIPE.md`).

### Tests
- **`Tests/LilaForwardPipeTests.swift`**: Added 14 tests covering lexing, AST + runtime desugaring (including generics, module calls, constructors, methods, chained postfix, indirect calls, `take`/`mut` inside RHS args), evaluation order (free/method/indirect), precedence, multiline/comment continuation, control-flow/where/single-expr functions, `take` LHS & destructive `take self.slot` (including inside outer call arguments), contextual `take` identifiers/functions, `view`/`@lifetime` provenance and borrow locks, labeled constructor rejection, pure-read conditions, `comptime`, `@sideEffects(Pure)`, diagnostic span precision, and all parse-time error diagnostics with exact line/column checks.

---

## 2. Notable Findings During Implementation

1. **`CallArgsParser` interaction with `take`/`mut` LHS inside outer calls:** While testing `println(take p |> consume(5))`, `CallArgsParser` eagerly consumed `take` as the outer `println` argument marker before `ExpressionParser` saw `|>`, producing a marker mismatch on `consume`. Resolved by probing with `RangeParser` (with `ParserSyntaxRecorder` rollback) and restoring `cursor`/`marker` whenever `|>` follows. The same fix ensures `println(mut x |> transform())` reports the LHS `mut` diagnostic instead of silently rebinding `mut` to the outer call.
2. **Contextual `take` followed by binary keyword operators:** `take div 2 |> bump()` failed inside `CallArgsParser` because only `UnaryParser` initially filtered binary keyword operators. Resolved by extracting `matchesContextualTakePrefix(in:)` and sharing it between `UnaryParser` and `CallArgsParser`.

---

## 3. Verification

- `swift build --build-tests`: succeeded with **0 warnings** across all library, executable, and test targets.
- `swift test` (debug `-Onone`): **850/850 passed**, 0 failures (316.036s), including **14/14** in `LilaForwardPipeTests`.
