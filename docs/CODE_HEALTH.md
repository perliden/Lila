# Code Health Findings

Open design and follow-up feature proposals. All code-health debt and bug entries from the 2026-12-19 cleanup pass (as well as Design Item #5, `sync const ptr T`, which shipped with Snapshot-First Pure-Read Conditions rather than a pure-read exemption) have been resolved.

Step 1 audit source reports: `Reports/audit_ir_lowerer_2026-12-11.md`, `Reports/audit_where_inference_2026-12-11.md`, `Reports/audit_strictness_checker_2026-12-11.md`, and `Reports/Cleanup-step1.md`.

## 5. Design and Follow-Up Feature Proposals

### #6. Missing Per-Expression `SourceSpan`s in `LilaTypeChecker` / `LilaCompileError`
- **Locations:** `Sources/LilaCompiler/LilaAST/ASTExprAndStmt.swift`, `Sources/LilaCompiler/LilaTypeChecker/Diagnostics.swift`, `Sources/LilaCompiler/LilaAST/SourceSpan.swift`
- **Why it hurts:** `SourceSpanTable` tracks spans only for top-level statements and declarations (to avoid bloating value-type `LilaExpr`/`LilaStmt` enum frames on `-Onone`), and `LilaCompileError` carries no `SourceSpan`. As a result, sub-expression diagnostics (such as pure-read condition violations or pointer/effect errors) cannot report exact file/line/column spans of the offending sub-expression.
- **Fix sketch:** Add an optional side-table mapping expression/statement node IDs or parser offsets to `SourceSpan` without enlarging `LilaExpr`, and attach an optional `SourceSpan` wrapper in compiler error reporting.

### 2026-12-20 — Native Tuples (`Specifications/TUPLES.md`)
- **[Bug] File-scope destructuring expansion copies elements through a hidden global:** `LilaTypeChecker/ScopeResolution.swift` (`expandTopLevelLetDestructure`) lowers file-scope `let (a, b) := rhs` into a hidden tuple global plus per-binding `.memberAccess` initializers, bypassing ownership transfer checks for non-copyable elements and losing `.varDecl` visibility metadata for per-element `var` bindings. Although the module tree enforces visibility, the hidden global/index-copy lowering can duplicate ownership of non-copyable fields and runs module-constant destructuring as runtime globals. Fix by adding native top-level destructuring lowering (or IR-level move/drop extraction) that initializes bindings once without copying through a temporary global.
- **[Debt] Borrowed tuple pattern views point at stack copies of non-copyable fields:** `LilaIRLowerer/StatementLowering.swift` (`bindValueDestructure` read-only pointer path, `bindPointerDestructure`, `collectPatternBindings`) materializes read-only view bindings for non-copyable tuple/variant fields as local pointers to copied field registers rather than true field references. Read-only behavior is preserved for current tests, but identity-based operations and future deinit-aware borrows need genuine read-only `Ref`/field-reference support.
- **[Debt] Tuple spelling aliases diverge from scalar `descriptionName`:** `LilaAST/ASTTypesAndEffects.swift` (`tupleElementDisplayName`) renders `.int64`/`.float64` as `Int`/`Float` inside tuple names (to match `reflect.name((Int, String)) == "(Int, String)"`) while scalar `reflect.name(Int)` remains `Int64` and `Float64`. Centralize a single canonical/user-facing type-spelling policy if scalar and tuple diagnostics should be fully consistent.
