# Code Health Findings

Open design and follow-up feature proposals. All code-health debt and bug entries from the 2026-12-19 cleanup pass (as well as Design Item #5, `sync const ptr T`, which shipped with Snapshot-First Pure-Read Conditions rather than a pure-read exemption) have been resolved.

Step 1 audit source reports: `Reports/audit_ir_lowerer_2026-12-11.md`, `Reports/audit_where_inference_2026-12-11.md`, `Reports/audit_strictness_checker_2026-12-11.md`, and `Reports/Cleanup-step1.md`.

## 5. Design and Follow-Up Feature Proposals

### #6. Missing Per-Expression `SourceSpan`s in `LilaTypeChecker` / `LilaCompileError`
- **Locations:** `Sources/LilaCompiler/LilaAST/ASTExprAndStmt.swift`, `Sources/LilaCompiler/LilaTypeChecker/Diagnostics.swift`, `Sources/LilaCompiler/LilaAST/SourceSpan.swift`
- **Why it hurts:** `SourceSpanTable` tracks spans only for top-level statements and declarations (to avoid bloating value-type `LilaExpr`/`LilaStmt` enum frames on `-Onone`), and `LilaCompileError` carries no `SourceSpan`. As a result, sub-expression diagnostics (such as pure-read condition violations or pointer/effect errors) cannot report exact file/line/column spans of the offending sub-expression.
- **Fix sketch:** Add an optional side-table mapping expression/statement node IDs or parser offsets to `SourceSpan` without enlarging `LilaExpr`, and attach an optional `SourceSpan` wrapper in compiler error reporting.
