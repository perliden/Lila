# Code Health Findings

All code-health findings recorded through the 2026-12-22 audits and post-cleanup passes (Diagnostic & SourceSpan Accuracy, Native Tuples, Channels, Pre-Backend IR & Stdlib Boundary, Documentation & Language Reference, and the 2026-12-22 residual-debt pass) have been resolved.

See `Reports/code_health_cleanup_2026-12-22.md` for the first cleanup pass and `Reports/code_health_residual_debt_2026-12-22.md` for the residual-debt pass (per-instance diagnostic spans, declaration/header/type parser spans, IR-owned special-layout roles, `.any` removal from IR, and buffer-storage drop traversal).

Source audit reports remain available at `Reports/audit_ir_lowerer_2026-12-11.md`, `Reports/audit_where_inference_2026-12-11.md`, `Reports/audit_strictness_checker_2026-12-11.md`, `Reports/audit_diagnostics_2026-12-21.md`, `Reports/audit_ir_boundary_2026-12-21.md`, and `Reports/Cleanup-step1.md`.

## 5. Design and Follow-Up Feature Proposals

### 2026-12-22 — Post-Cleanup Residual Restructurings

All five residual restructurings from the first 2026-12-22 pass were resolved in the parallel residual-debt pass. No open code-health `[Bug]` or `[Debt]` entries remain.

### 2026-12-25 — Incremental compilation cache

- `[Debt]` `LilaIRLowerer.lowerProgram` caches whole-module IR artifacts (memory + disk) and `LilaCBackend.emitC(files:)` caches C source artifacts keyed by compilation identity, but declaration-level relocatable IR chunks are not implemented. Different user programs still re-lower shared stdlib declarations/specializations; only repeated identical compilations skip IR lowering/ABI finalization. Fix sketch: introduce a symbolic `PortableIRChunk` (name-based func/global/type/drop-record references, no finalized ABI state) plus an order-preserving linker that registers skeletons before filling bodies, then link per-declaration/per-specialization chunks against the current module.
- `[Debt]` The resolution snapshot and cache deltas are persisted with synthesized `Codable` conformances spread across AST/type/IR model types rather than dedicated cache DTOs; adding or reordering model fields can invalidate/change cache encoding. Fix sketch: introduce explicit versioned cache DTO records (with exhaustive mapping codecs) so cache wire format is decoupled from compiler model evolution.
- `[Debt]` Whole-module IR cache keys derive from source content + config and assume deterministic compiler output independent of `LilaRuntimeHost`/comptime side effects; if compile-time host/time/random dependence is added, include lowered-program identity or disable IR module caching for host-sensitive compilations.
- `[Debt]` `buildModuleTreeOverlay` still re-runs `resolveAllModuleOpens` over the copied stdlib tree to recompute combined reexports/bindings; if stdlib open/reexport cost becomes measurable, freeze resolved directive edges and apply only user-scope open resolution + incremental public-open propagation.
- `[Debt]` Pure compile-time evaluations (`LilaVMComptimeEvaluator.evaluatePass`, `ComptimeElaborator.evaluateSelectorExpr`) still execute the VM on each compile outside cached specialization chunks; `LilaBytecodeCompiler.compile` artifacts and per-function IR chunks are not cached, and `LilaCheckStateSnapshot` still captures whole-state maps on cache misses. Fix sketch: memoize pure selector results by structural expression/declaration fingerprints, persist bytecode chunks, and journal delta mutations instead of full snapshots.
