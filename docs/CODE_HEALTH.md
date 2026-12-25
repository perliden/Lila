# Code Health Findings

All code-health findings recorded through the 2026-12-22 audits and post-cleanup passes (Diagnostic & SourceSpan Accuracy, Native Tuples, Channels, Pre-Backend IR & Stdlib Boundary, Documentation & Language Reference, and the 2026-12-22 residual-debt pass) have been resolved.

See `Reports/code_health_cleanup_2026-12-22.md` for the first cleanup pass and `Reports/code_health_residual_debt_2026-12-22.md` for the residual-debt pass (per-instance diagnostic spans, declaration/header/type parser spans, IR-owned special-layout roles, `.any` removal from IR, and buffer-storage drop traversal).

Source audit reports remain available at `Reports/audit_ir_lowerer_2026-12-11.md`, `Reports/audit_where_inference_2026-12-11.md`, `Reports/audit_strictness_checker_2026-12-11.md`, `Reports/audit_diagnostics_2026-12-21.md`, `Reports/audit_ir_boundary_2026-12-21.md`, and `Reports/Cleanup-step1.md`.

## 5. Design and Follow-Up Feature Proposals

### 2026-12-22 — Post-Cleanup Residual Restructurings

All five residual restructurings from the first 2026-12-22 pass were resolved in the parallel residual-debt pass. No open code-health `[Bug]` or `[Debt]` entries remain.

### 2026-12-25 — Incremental compilation cache

All five incremental-compilation cache items were resolved in the parallel follow-up cleanup pass (declaration-level relocatable IR chunks/linker, versioned cache DTOs, host-sensitive IR cache gating, incremental stdlib module-open overlay propagation, and comptime memoization + bytecode artifact caching + journaled check-state deltas). See `Reports/code_health_cleanup_2026-12-25.md` for details. No open code-health `[Bug]` or `[Debt]` entries remain.

### 2026-12-25 — Compiler performance Phases 0–1

Deferred findings discovered while implementing `docs/COMPILER_PERFORMANCE_PLAN.md` Phase 0–1:

- `[Debt]` `DiagnosticSyntaxContext.resolve` (`DiagnosticSyntaxSpans.swift`) still rebuilds recursive expression/statement signatures per checked and lowered expression. The parser recorder now builds signatures bottom-up, but the checker and `LoweredASTBuilder` remain O(n²) on deeply nested binary expressions. Planned fix: ephemeral signature cache keyed by statement span/AST identity or checker-side child signature tracking (Phase 2).
- `[Debt]` `PublicSignatureVisibilityChecker.verifyAllDeclarations` (`LilaTypeChecker/EffectsAndAssignability.swift`) re-verifies every frozen stdlib public/private signature entry each compile, and `ProgramSymbolIndex.allPublicOrPrivateVisibilityEntries()` filters/sorts the full visibility map. Planned fix: cache/skip unchanged stdlib entries (Phase 2).
- `[Debt]` `LilaIRChunkPlanner.mergePlan` (`PortableIRChunkPlanner.swift`) computes fingerprints and reference sets for all statements before filtering to chunkable stdlib declarations, and `LilaStableFingerprint.encode` still builds strings for chunk encoding. IR chunks are also memory-only (no disk tier). Planned fix: lazy/filtered planning, direct streaming encoders, disk-persisted chunks (Phase 2).
- `[Debt]` `LilaModuleTree` overlay (`ModuleTreeBuilder.buildModuleTreeOverlay`) still copy-on-write copies large shared stdlib maps, and `ModuleResolutionContext` registers all stdlib scopes in a fresh `OpenUsageTracker` each compile. Planned fix: partition frozen stdlib/user map storage and reuse frozen tracker state (Phase 2).
- `[Debt]` `LilaCheckStateJournal`/`bundlePreExistingDependencies`, `CheckContext.withSavedState`, and `captureSpeculativeState` still copy/scan more context than touched on some cache-miss paths. Planned fix: targeted undo logs and scope-indexed state (Phase 2).
