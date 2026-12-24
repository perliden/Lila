# Strictness Levels (`@strictness`)

`@strictness(...)` configures compile-time lint, documentation, and style diagnostics without altering type soundness, pointer safety, isolation, effect checking, checked arithmetic, or runtime behavior.

---

## 1. Syntax, Placement & Precedence

`strictness` is not a reserved keyword—it is recognized only as `@strictness(...)`. The three case-sensitive level arguments are `easy` (default), `moderate`, and `laborious`.

### Allowed Placements

1. **File-level module header:** Immediately before a braceless `[public | private] module <path>` header (after optional doc comments).
   ```lila
   @strictness(laborious)
   module my.app.core
   ```
2. **Entry file (no `module` header):** At statement position `0`, provided the immediately following declaration is not an inline braced `module <path> { ... }` block.
   ```lila
   @strictness(moderate)

   fn main() {
       println("Hello!")
   }
   ```
3. **Inline nested module:** Immediately before `[public | private | fileprivate] module <path> { ... }` (always precedes visibility modifiers, follows doc comments).
   ```lila
   @strictness(laborious)
   public module StrictHelpers {
       /// Doubles `x`.
       @sideEffects(Pure)
       public fn double(x: Int) -> Int = x * 2
   }
   ```

At entry-file position `0`, `@strictness(...)` immediately before an inline braced `module Name { ... }` always attaches to that inline module rather than the entry file.

### Forbidden Placements

- Multiple `@strictness(...)` directives on the same header/module.
- Non-module declarations (`fn`, `struct`, `object`, `union`, `newtype`, `alias`, `typespec`, `let`, `var`, `open`), function types, callable bodies, and `where` modules.
- Top-level `@strictness(...)` in interactive REPL mode (use `:strictness <level>` or an inline `@strictness(...) module Name { ... }` instead).

### CLI & REPL Configuration

- **CLI:** `lila run|check|dump-ir --strictness=easy|moderate|laborious <files-or-dirs...>` (default: `easy`).
- **REPL:** `:strictness` prints the active level; `:strictness easy|moderate|laborious` sets it for subsequent inputs.

### Precedence (Highest to Lowest)

1. Innermost enclosing inline `@strictness(...) module { ... }`
2. Enclosing file-level `@strictness(...)`
3. CLI `--strictness=<level>`
4. Default: `easy`

Narrower scopes may freely tighten or loosen strictness. `where` modules inherit their enclosing declaration's level. Implicitly loaded `LilaStandardLibrary/` files use their own in-file annotations rather than the user's `--strictness` flag.

---

## 2. Complete Rule Matrix

| Rule ID | Check Description | `easy` (default) | `moderate` | `laborious` |
| :--- | :--- | :--- | :--- | :--- |
| `unusedLocal` | Unused local variables and pattern bindings (`_` / `_prefix` exempt) | Warning | Warning | Error |
| `discardedResult` | Standalone `Result<T, E>` expression discarded | Warning | Warning | Error |
| `unusedParameter` | Unused callable parameters (`_` / `_prefix` exempt) | Off | Warning | Error |
| `unusedOpen` | Unused `open` directives and selective imports | Off | Warning | Error |
| `unnecessaryMutability` | Unmutated `var` bindings and non-mutating `mutating fn` (exempt if required by typespec) | Off | Warning | Error |
| `missingDocumentation` | Missing `///` or `/** ... */` doc comment on `public` declarations/members | Off | Warning | Error |
| `tryForbidden` | Use of prefix `try` operator on `Result<T, E>` | Off | Off | Error |
| `unexaminedResult` | `Result<T, E>` not explicitly matched, returned, or forwarded on all paths | Off | Off | Error |
| `nestedNonCapturingFunction` | Non-capturing nested `fn` inside a function body (instead of `where`) | Off | Warning | Warning |
| `implicitNewtypeConversion` | Immediate single-step implicit conversion between a `newtype` and its underlying type | Off | Warning | Error |
| `missingSideEffects` | Unannotated functions & method-bearing objects/unions | Off | Warning (exempts `where`, `= expr`, annotated parents, `synchronized object`, field-only/variant-only types, `fn main()`) | Error (includes `= expr`; preserves `where`, annotated-parent, `synchronized object`, field-only/variant-only types, `fn main()` exemptions) |
| `redundantSideEffects` | Duplicate/subsumed effects in `@sideEffects`/`@forbidSideEffects`, or full-universe `@forbidSideEffects` | Off | Warning | Warning |
| `broadSideEffects` | Explicit `@sideEffects(Outside)` or `@sideEffects(Concurrency)` wider than used effects | Off | Off | Warning (suppressed on generics calling effect-agnostic typespecs, `@forbidSideEffects` headers, `fn main()`) |

Separately from `@strictness`, release builds (`-O` / `--release`) emit a `[debugPrintInRelease]` **warning** (never escalated to an error by `laborious`) for each `Debug.println(...)` call and strip it to a no-op.

---

## 3. Notes on Specific Rules

- **`missingSideEffects` & `@forbidSideEffects`:** An explicit `@forbidSideEffects(...)` on a type header counts as an explicit annotation, satisfying `[missingSideEffects]` for the header and its unannotated members. Side effects inside parameter default expressions (`name: Type := defaultExpr`) contribute to the callee's `usedEffects` for `[missingSideEffects]` suggestions and `[broadSideEffects]` checks.
- **Effect-agnostic typespecs:** During parametric strictness analysis, calls to effect-agnostic typespec requirements contribute `Pure` to `usedEffects`.
- **Unexamined `Result`:** In `laborious`, every `Result<T, E>` value must be consumed by `match`, `return`, assignment/argument forwarding, or a consuming method before exiting scope or being overwritten; discarding with `_` is an error.
- **Doc comments:** `///` line comments and `/** ... */` block comments attach to the immediately following declaration and always precede `@...` annotations and visibility modifiers.
