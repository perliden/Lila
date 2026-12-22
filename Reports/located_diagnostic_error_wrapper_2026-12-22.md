# Located Diagnostic Error Wrapper (2026-12-22)

- **Context:** Resolved the remaining `docs/CODE_HEALTH.md` debt entry **"Explicit located-diagnostic wrapper and task-store lifecycle"** in an isolated worktree (without editing `docs/CODE_HEALTH.md` or `docs/LANGUAGE_REFERENCE.md`).
- **Original task:** Replace value-keyed diagnostic span storage with per-instance error spans and remove `LilaDiagnosticSpanStore`/its task registry.

## Changes

- Converted `LilaCompileError` and `LilaRuntimeError` from enums to structs with nested `Kind` enums holding the existing cases/payloads and stored `span: SourceSpan?`.
  - Preserved existing case-style construction via static factory funcs/properties named after every prior enum case with the same labels.
  - Preserved equality semantics by comparing only `kind` (spans are ignored for diagnostic equality).
  - Preserved `CustomStringConvertible` descriptions and formatting behavior.
  - Added `init(kind:span:)` and `withSpan(_:)` for explicit span attachment.
- Deleted `LilaDiagnosticSpanStore` and its process-wide task-keyed registry from `LilaAST/SourceSpan.swift`; removed all reset/attach/`span(for:)` calls.
- Updated span localization/propagation sites to carry spans by value:
  - Type-checker expression/statement/localization fallbacks and top-level audit/comptime catches now return copies of errors with spans attached.
  - VM execution catches, comptime evaluation fallbacks, module resolver documentation errors, and module resolution ambiguity catches preserve/attach spans on the specific error value.
  - Worker-thread `threadError` wrapping copies the failing runtime error's span onto the wrapper.
  - CLI rendering and existing `error.span` access continue to work unchanged.
- Migrated all compiler and test error case patterns to match `error.kind` (with casts where the caught value is `Error`).
- Added regression tests in `Tests/LilaDiagnosticSpanPrecisionTests.swift` for:
  - manual errors equal to previously observed located errors having `nil` spans;
  - stable repeated `.span` queries;
  - concurrent compile and runtime diagnostics with equal kinds at different spans retaining their own spans;
  - spans surviving task/await and worker-thread `threadError` boundaries.

## Verification

- `swift build --build-tests` — 0 warnings.
- Full `swift test` in debug (`-Onone`) — 751 tests, 0 failures.

## Caveats

- Pattern matching on `LilaCompileError`/`LilaRuntimeError` now goes through `.kind` (e.g. `guard case .typeMismatch = err.kind`); case-style construction and equality assertions remain source-compatible via static factories and kind-only `Equatable`.
