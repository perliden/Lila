# Code Health Findings

All code-health findings recorded through the 2026-12-22 audits and post-cleanup passes (Diagnostic & SourceSpan Accuracy, Native Tuples, Channels, Pre-Backend IR & Stdlib Boundary, Documentation & Language Reference, and the 2026-12-22 residual-debt pass) have been resolved.

See `Reports/code_health_cleanup_2026-12-22.md` for the first cleanup pass and `Reports/code_health_residual_debt_2026-12-22.md` for the residual-debt pass (per-instance diagnostic spans, declaration/header/type parser spans, IR-owned special-layout roles, `.any` removal from IR, and buffer-storage drop traversal).

Source audit reports remain available at `Reports/audit_ir_lowerer_2026-12-11.md`, `Reports/audit_where_inference_2026-12-11.md`, `Reports/audit_strictness_checker_2026-12-11.md`, `Reports/audit_diagnostics_2026-12-21.md`, `Reports/audit_ir_boundary_2026-12-21.md`, and `Reports/Cleanup-step1.md`.

## 5. Design and Follow-Up Feature Proposals

### 2026-12-22 — Post-Cleanup Residual Restructurings

All five residual restructurings from the first 2026-12-22 pass were resolved in the parallel residual-debt pass. No open code-health `[Bug]` or `[Debt]` entries remain.

### 2026-12-25 — Incremental compilation cache

- `[Debt]` `LilaIRLowerer.lowerProgram` now caches whole-module IR artifacts keyed by compilation identity, but declaration-level relocatable IR chunks are not implemented. Different user programs still re-lower shared stdlib declarations/specializations; only repeated identical compilations skip IR lowering/ABI finalization. Fix sketch: introduce a symbolic `PortableIRChunk` (name-based func/global/type/drop-record references, no finalized ABI state) plus an order-preserving linker that registers skeletons before filling bodies, then link per-declaration/per-specialization chunks against the current module.
- `[Debt]` Stdlib Pass 2 resolution is now cached in `LilaStdlibResolutionSnapshot`, but Pass 1 module-tree construction (`ModuleTreeBuilder.buildModuleTree`: file/module node registration, statement collection, open resolution) still runs over all stdlib files on each compile. Fix sketch: freeze the stdlib module-tree prefix/open-scope/reexport state keyed by the content-addressed stdlib snapshot and append/overlay user nodes on a value copy (with fallback for user files under the stdlib root or std module collisions).
- `[Debt]` `LilaStdlibResolutionSnapshot` is memory-only because its deferred-resolution context/local-scope structs are not `Codable`; disk persistence covers header/declaration/specialization entries only. Fix sketch: add Codable/DTO support for snapshot tree/scopes/context records and route resolution entries through `LilaDiskCacheStore`.
- `[Debt]` Whole-module IR cache keys derive from source content + config and assume deterministic compiler output independent of `LilaRuntimeHost`/comptime side effects; if compile-time host/time/random dependence is added, include lowered-program identity or disable IR module caching for host-sensitive compilations.
