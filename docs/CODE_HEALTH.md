# Code Health Findings

All code-health findings recorded through the 2026-12-22 audits and post-cleanup passes (Diagnostic & SourceSpan Accuracy, Native Tuples, Channels, Pre-Backend IR & Stdlib Boundary, Documentation & Language Reference, and the 2026-12-22 residual-debt pass) have been resolved.

See `Reports/code_health_cleanup_2026-12-22.md` for the first cleanup pass and `Reports/code_health_residual_debt_2026-12-22.md` for the residual-debt pass (per-instance diagnostic spans, declaration/header/type parser spans, IR-owned special-layout roles, `.any` removal from IR, and buffer-storage drop traversal).

Source audit reports remain available at `Reports/audit_ir_lowerer_2026-12-11.md`, `Reports/audit_where_inference_2026-12-11.md`, `Reports/audit_strictness_checker_2026-12-11.md`, `Reports/audit_diagnostics_2026-12-21.md`, `Reports/audit_ir_boundary_2026-12-21.md`, and `Reports/Cleanup-step1.md`.

## 5. Design and Follow-Up Feature Proposals

### 2026-12-22 — Post-Cleanup Residual Restructurings

All five residual restructurings from the first 2026-12-22 pass were resolved in the parallel residual-debt pass. No open code-health `[Bug]` or `[Debt]` entries remain.

### 2026-12-25 — Incremental compilation cache

All five incremental-compilation cache items were resolved in the parallel follow-up cleanup pass (declaration-level relocatable IR chunks/linker, versioned cache DTOs, host-sensitive IR cache gating, incremental stdlib module-open overlay propagation, and comptime memoization + bytecode artifact caching + journaled check-state deltas). See `Reports/code_health_cleanup_2026-12-25.md` for details. No open code-health `[Bug]` or `[Debt]` entries remain.

### 2026-12-25 — Compiler performance Phases 0–3

Deferred findings discovered while implementing `docs/COMPILER_PERFORMANCE_PLAN.md`:

- `[Debt]` `DiagnosticSyntaxContext.resolve` (`DiagnosticSyntaxSpans.swift`) still rebuilds recursive expression/statement signatures per checked and lowered expression. The parser recorder builds signatures bottom-up, but checker/lowered-builder resolution remains O(n²) on deeply nested binary expressions. Planned fix: ephemeral signature cache keyed by statement span/AST identity or checker-side child signature tracking.
- `[Debt]` `LilaIRChunkPlanner` (`PortableIRChunkPlanner.swift`) still builds string fingerprints via `LilaStableFingerprint.encode` for stdlib declarations, and relocatable IR chunks are memory-only (no disk tier). Planned fix: direct streaming chunk encoders and a versioned chunk DTO/tier.
- `[Debt]` `LilaModuleTree` overlay (`ModuleTreeBuilder.buildModuleTreeOverlay`) still copy-on-write copies large shared stdlib maps. Planned fix: partition frozen stdlib and user map storage into shared immutable base + per-compile deltas.
- `[Debt]` `LilaCheckStateJournal`/`bundlePreExistingDependencies`, `CheckContext.withSavedState`, and `captureSpeculativeState` still copy/scan more context than touched on some cache-miss paths; recursive type predicates and mangled/canonical-name construction are not yet memoized. Planned fix: targeted undo logs, scope-indexed state, and checker query caches.
- `[Debt]` `where` fixed-point inference still can rewalk the enclosing callable body per iteration (`WhereTypeInference.swift`). Planned fix: dependency worklist and convergence-driven propagation.
- `[Debt]` User declaration-level incremental caching is not yet implemented: whole-program checked snapshots and parsed-file caching cover repeated unchanged compiles/file parses, but single-file edits in a large project still recheck all user declarations (except cached backend artifacts). Planned fix: user declaration content/dependency fingerprints extending Tier 2/3 cache structures.
