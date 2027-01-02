# Code Health Findings

All code-health `[Bug]` and `[Debt]` entries recorded before the 2027-01-01 cleanup pass have been resolved in that pass. One new pre-existing local-nominal IR collision finding was logged during the pass (see the final section).

See `Reports/code_health_cleanup_2026-12-22.md` for the first cleanup pass, `Reports/code_health_residual_debt_2026-12-22.md` for the residual-debt pass, and `Reports/code_health_cleanup_2027-01-01.md` for the 2027-01-01 pass (object-init definite-drop flags, `MethodReceiverKind`, local nominal metadata, first-class method references, explicit `CheckedDefaultMethod` metadata, eager generic-default effect validation, memoized constraint keys, invocation method descriptors/static generic targets/borrow-lock release, and user-declaration diagnostic spans).

Source audit reports remain available at `Reports/audit_ir_lowerer_2026-12-11.md`, `Reports/audit_where_inference_2026-12-11.md`, `Reports/audit_strictness_checker_2026-12-11.md`, `Reports/audit_diagnostics_2026-12-21.md`, `Reports/audit_ir_boundary_2026-12-21.md`, and `Reports/Cleanup-step1.md`.

## 5. Design and Follow-Up Feature Proposals

### 2026-12-22 — Post-Cleanup Residual Restructurings

All five residual restructurings from the first 2026-12-22 pass were resolved in the parallel residual-debt pass. No open code-health `[Bug]` or `[Debt]` entries remain.

### 2026-12-25 — Incremental compilation cache

All five incremental-compilation cache items were resolved in the parallel follow-up cleanup pass (declaration-level relocatable IR chunks/linker, versioned cache DTOs, host-sensitive IR cache gating, incremental stdlib module-open overlay propagation, and comptime memoization + bytecode artifact caching + journaled check-state deltas). See `Reports/code_health_cleanup_2026-12-25.md` for details. No open code-health `[Bug]` or `[Debt]` entries remain.

### 2026-12-25 — Compiler performance Phases 0–3

All six deferred `[Debt]` entries from the compiler performance Phases 0–3 work were resolved in the 2026-12-26 cleanup pass: cached bottom-up diagnostic syntax signatures, streaming declaration fingerprints plus persistent `irChunk` disk tier, base+delta module-tree overlay maps, journaled speculative state with type-query/name memoization, dependency-driven `where` fixed-point inference, and multi-file user declaration content/dependency caching. See `Reports/code_health_cleanup_2026-12-26.md`.

### 2026-12-25 — Test-suite build-time investigation

All three deferred `[Debt]` entries from the test-suite build-time investigation were resolved in the 2026-12-26 cleanup pass: per-statement stdlib comptime declaration rewrite caching, incremental debug IR verification on appended functions/layout revisions, and a compact direct binary codec for persistent cache DTOs. See `Reports/code_health_cleanup_2026-12-26.md`.

### 2026-12-26 — Checked & Saturating Conversions and `@allow(...)` (`Reports/checked_and_saturating_conversions_and_allow_2026-12-26.md`)

> **DO NOT IMPLEMENT** — both items below were attempted in the 2026-12-26 compiler performance follow-up (`Reports/compiler_performance_phase1_2026-12-26.md`) and reverted because they caused missing monomorphized/aliased declarations and over-pruned reachable stdlib declarations under cross-test cache reuse. They remain here only so future passes know these approaches were tried and why they failed.

- **[Debt] [DO NOT IMPLEMENT]** `Sources/LilaCompiler/LilaTypeChecker/ComptimeElaborator.swift` (`evaluateSelectorExpr`): On every non-fast-path `comptime if` / `comptime match` selector evaluation (including calls to `comptime fn` helpers), `evaluateSelectorExpr` lowers and bytecode-compiles all program declarations (`monoDecls`, `typeDecls`, `comptimeLetDecls`, `whereLetDecls`, `funcDecls`, `comptimeDecls`) into a fresh `LilaIRLowerer` and `BytecodeModule`. Across dozens of generic specializations this causes O(N²) compile-time blowup (observed >200s and >14% RAM before adding `tryFastEvalPureSelector` for pure `reflect.name`/`reflect.typeOf` selectors). Reuse a per-compilation incremental `LilaIRLowerer`/bytecode environment (or only lower the transitive closure of declarations referenced by `expr`) when falling back to VM evaluation.
- **[Debt] [DO NOT IMPLEMENT]** `Sources/LilaCompiler/LilaModuleSystem/ModuleResolver.swift` (`deferredComptimeModules`, line 924): Presence of `comptime if` / `comptime match` is tracked at module granularity rather than declaration granularity, so opening an unrelated symbol such as `std.convert { intToString }` disables stdlib pruning for the whole program because `std.convert.tryConvert` uses `comptime if`. Track deferred comptime bodies per canonical declaration so pruning only bails out when a reachable declaration actually contains one.

### 2026-12-27 — Generalized Whole-Value `take` & Consuming Methods (`Reports/generalized_whole_value_take_and_consuming_methods_2026-12-27.md`)

Both deferred items were resolved in the 2027-01-01 cleanup pass: object-init field drops use per-field runtime initialized flags so the first store to an uninitialized field skips `dropOld` while later stores drop the previous value, and `LilaObjectMethod`/typespec method receiver state uses the non-defaulted `MethodReceiverKind` enum. See `Reports/code_health_cleanup_2027-01-01.md`.

### 2026-12-29 — Callables & Invocations v2 (`Reports/callables_and_invocations_v2_2026-12-29.md`)

All three deferred `[Debt]` items from the initial Callables & Invocations v2 pass were resolved in the 2026-12-29 follow-up: `IRLayoutTable.typeNeedsDrop(_ lilaType:)` now returns `false` for plain 1-word `.function` pointers and `true` for `.erasedClosure`; distinct `LilaType.erasedClosure` / `IRTypeDescriptor.erasedClosure` cases preserve 1-word layout for `view ((P...) -> R)` and other plain function pointer borrows; and `CallerEffectsReflectDetector` replaces the hardcoded `std.threads.launch` check while keying monomorphization and `LilaCacheKeys.functionSpecializationKey` on `callerAllowedEffects`. See `Reports/callables_and_invocations_v2_2026-12-29.md`. No new open `[Bug]` or `[Debt]` entries remain for this feature.

### 2026-12-30 — Non-take parameter auto-borrowing

The object-init double-assignment leak was resolved in the 2027-01-01 cleanup pass by tracking per-field runtime initialized flags and dropping the previous field value only when the field is live. See `Reports/code_health_cleanup_2027-01-01.md`.

### 2026-12-30 — String formatting, `Formattable` & `fmt"..."`

Local non-generic object/union definitions are now stored in dedicated persistent journaled/cached local-nominal tables instead of `instantiatedObjects`/`instantiatedUnions`; generic specialization also captures the caller's visible local nominal scope while its helper body is checked. See `Reports/code_health_cleanup_2027-01-01.md`.

### 2027-01-01 — Typespec default implementations (`Reports/typespec_default_methods_2027-01-01.md`)

Both deferred items were resolved in the 2027-01-01 cleanup pass: default helpers now carry explicit `CheckedDefaultMethod` metadata in the type environment rather than relying on canonical-name prefixes, synchronized default wrappers share one typed construction path, and method reflection uses a first-class method-reference target/value with dedicated metadata tables instead of `__LilaMethodRef_*` function aliases. See `Reports/code_health_cleanup_2027-01-01.md`.

### 2027-01-01 — Tier 1 generic instance methods (`Reports/generic_methods_2027-01-01.md`)

All three items were resolved in the 2027-01-01 cleanup pass: early union/object validation diagnostics fall back to the active user declaration span, generic method templates use first-class method-reference values instead of depth-0 stub IR functions, and invocation method checking shares `CheckedMethodCallDescriptor` with direct method calls, supports static generic targets, and releases consumed invocation borrow locks when the value is moved. See `Reports/code_health_cleanup_2027-01-01.md`.

### 2027-01-01 — Generic typespec method requirements (Tier 2) (`Reports/generic_typespec_methods_2027-01-01.md`)

All three items were resolved in the 2027-01-01 cleanup pass: generic default helpers are validated eagerly against implementor header bounds with concrete spec/self arguments and abstract method parameters, canonical constraint/method-signature keys are memoized in `LilaTypeQueryMemo` with generation invalidation, and Tier 2 early validation diagnostics use the user declaration span. See `Reports/code_health_cleanup_2027-01-01.md`.

### 2027-01-01 — Code-health cleanup findings

- **[Bug]** Local nominal declarations that share the same source-level name in different functions (e.g. two `local object L` declarations) still collide in IR layout construction (`LilaIRLowerer.registerObjectSkeleton`/`registerUnionSkeleton` keyed by simple `name`), so method bodies from the first declaration can be reused for the second. Fix sketch: give local nominal declarations unique canonical type names (using their existing `callGraphID`) consistently across type checking, lowered AST, and IR lowering, or make IR nominal lookup lexical-scope aware.

### 2027-01-02 — Parallel batch pipelines (`Reports/parallel_batch_pipeline_2027-01-02.md`)

Resolved during this feature and follow-up cleanup: generic-method specialization cache pollution via shared owner declarations (now carried in additive `genericMethodLoweredByOwner` deltas, schema v24), moved `!Copyable` local composite borrow-lock retention, preloaded stdlib method generic-parameter scoping, Pure local-safe take provenance, owned-transfer double-drop guards on callee traps, centralized invocation-type detection covering both pointer invocations and generated `__LilaInvocation#...` structs, and authoritative synchronization of injected generic-method specializations into cached owner declarations so comptime VM lowering no longer needs name-based duplicate filtering. No open `[Bug]` or `[Debt]` entries remain for this feature.
