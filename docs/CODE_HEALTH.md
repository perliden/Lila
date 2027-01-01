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

All six deferred `[Debt]` entries from the compiler performance Phases 0–3 work were resolved in the 2026-12-26 cleanup pass: cached bottom-up diagnostic syntax signatures, streaming declaration fingerprints plus persistent `irChunk` disk tier, base+delta module-tree overlay maps, journaled speculative state with type-query/name memoization, dependency-driven `where` fixed-point inference, and multi-file user declaration content/dependency caching. See `Reports/code_health_cleanup_2026-12-26.md`.

### 2026-12-25 — Test-suite build-time investigation

All three deferred `[Debt]` entries from the test-suite build-time investigation were resolved in the 2026-12-26 cleanup pass: per-statement stdlib comptime declaration rewrite caching, incremental debug IR verification on appended functions/layout revisions, and a compact direct binary codec for persistent cache DTOs. See `Reports/code_health_cleanup_2026-12-26.md`.

### 2026-12-26 — Checked & Saturating Conversions and `@allow(...)` (`Reports/checked_and_saturating_conversions_and_allow_2026-12-26.md`)

> **DO NOT IMPLEMENT** — both items below were attempted in the 2026-12-26 compiler performance follow-up (`Reports/compiler_performance_phase1_2026-12-26.md`) and reverted because they caused missing monomorphized/aliased declarations and over-pruned reachable stdlib declarations under cross-test cache reuse. They remain here only so future passes know these approaches were tried and why they failed.

- **[Debt] [DO NOT IMPLEMENT]** `Sources/LilaCompiler/LilaTypeChecker/ComptimeElaborator.swift` (`evaluateSelectorExpr`): On every non-fast-path `comptime if` / `comptime match` selector evaluation (including calls to `comptime fn` helpers), `evaluateSelectorExpr` lowers and bytecode-compiles all program declarations (`monoDecls`, `typeDecls`, `comptimeLetDecls`, `whereLetDecls`, `funcDecls`, `comptimeDecls`) into a fresh `LilaIRLowerer` and `BytecodeModule`. Across dozens of generic specializations this causes O(N²) compile-time blowup (observed >200s and >14% RAM before adding `tryFastEvalPureSelector` for pure `reflect.name`/`reflect.typeOf` selectors). Reuse a per-compilation incremental `LilaIRLowerer`/bytecode environment (or only lower the transitive closure of declarations referenced by `expr`) when falling back to VM evaluation.
- **[Debt] [DO NOT IMPLEMENT]** `Sources/LilaCompiler/LilaModuleSystem/ModuleResolver.swift` (`deferredComptimeModules`, line 924): Presence of `comptime if` / `comptime match` is tracked at module granularity rather than declaration granularity, so opening an unrelated symbol such as `std.convert { intToString }` disables stdlib pruning for the whole program because `std.convert.tryConvert` uses `comptime if`. Track deferred comptime bodies per canonical declaration so pruning only bails out when a reachable declaration actually contains one.

### 2026-12-27 — Generalized Whole-Value `take` & Consuming Methods (`Reports/generalized_whole_value_take_and_consuming_methods_2026-12-27.md`)

- **[Bug]** `Sources/LilaCompiler/LilaIRLowerer/StatementLowering.swift` (`lowerMemberAssignment`, line 149) & `Sources/LilaCompiler/LilaCBackend/CFunctionEmitter.swift` (`emitConst`, `.uninitialized` case, line 571): Inside `fn init`, `self.field := ...` emits `storeRef(..., dropOld: true)` for droppable fields even on first assignment to an uninitialized field. The `.unionType` case now emits sentinel tag `0xFFFFFFFFu` so `lila_drop_` is a safe no-op, but uninitialized non-union `deinit` `struct`/`object` fields in C still zero-initialize and run `deinit` on `{0}` upon first assignment in `init`. Track definite-first-assignment per field during `init` lowering (or emit an initialized flag / pass `dropOld: false` when a field has not yet been assigned and has no default initializer).
- **[Debt]** `Sources/LilaCompiler/LilaAST/ASTDeclarations.swift` (`LilaObjectMethod.init`): `isConsuming: Bool = false` defaults silently, which dropped `isConsuming` across 8+ constructor/rewrite call sites during implementation until manually audited. Replace `isMutating: Bool` + `isConsuming: Bool` with an explicit non-defaulted `MethodReceiverKind` enum (`.readOnly`, `.mutating`, `.consuming`) so future method modifiers fail to compile anywhere they are not preserved.



### 2026-12-29 — Callables & Invocations v2 (`Reports/callables_and_invocations_v2_2026-12-29.md`)

All three deferred `[Debt]` items from the initial Callables & Invocations v2 pass were resolved in the 2026-12-29 follow-up: `IRLayoutTable.typeNeedsDrop(_ lilaType:)` now returns `false` for plain 1-word `.function` pointers and `true` for `.erasedClosure`; distinct `LilaType.erasedClosure` / `IRTypeDescriptor.erasedClosure` cases preserve 1-word layout for `view ((P...) -> R)` and other plain function pointer borrows; and `CallerEffectsReflectDetector` replaces the hardcoded `std.threads.launch` check while keying monomorphization and `LilaCacheKeys.functionSpecializationKey` on `callerAllowedEffects`. See `Reports/callables_and_invocations_v2_2026-12-29.md`. No new open `[Bug]` or `[Debt]` entries remain for this feature.

### 2026-12-30 — Non-take parameter auto-borrowing

- `[Bug]` `Sources/LilaCompiler/LilaIRLowerer/StatementLowering.swift` (`lowerMemberAssignment`): initializing an object field without a default initializer disables `dropOld` for every store to that field during `init` (guarded only by `defaultFunc == nil`). A no-default `var` field with a `deinit` type assigned twice in `init` can leak the first value instead of dropping it before the second store. Fix sketch: thread per-path definite-initialization state (or a hidden IR initialized-field flag) from the checker into lowered member assignments so only the first store skips `dropOld`.

### 2026-12-30 — String formatting, `Formattable` & `fmt"..."`

- **[Debt]** `Sources/LilaCompiler/LilaTypeChecker/TypeDeclChecking.swift` (`checkObjectDeclStmt` / `checkUnionDeclStmt`): non-generic local object/union definitions are inserted into `instantiatedObjects`/`instantiatedUnions` so monomorphized stdlib formatting helpers can resolve local nominal methods after their declaring lexical scope has been truncated. This relies on local nominal canonical names being globally unique; a dedicated persistent local-nominal table (or capturing the declaring scope in specialization) would avoid any future name-collision/visibility ambiguity.

### 2027-01-01 — Typespec default implementations (`Reports/typespec_default_methods_2027-01-01.md`)

- **[Debt]** `Sources/LilaCompiler/LilaModuleSystem/ModuleResolver.swift` (`materializeDefault`) and `Sources/LilaCompiler/LilaTypeChecker/CallChecking.swift` (`isUnannotatedTypespecDefaultHelper`): Default methods are represented as hidden top-level generic helpers (`__LilaTypespecDefault_*`), with unannotated effect checking deferred via caller-bound specialization and locality wrapped in a post-resolution `adjustDefaultHelperLocality` rewrite. Reflection also overlays metadata for those helper monomorphizations, and synchronized objects inline helper bodies into synthesized wrappers. This works but scatters default semantics across parser/module/checker/lowering and depends on canonical-name prefixes. Prefer explicit `CheckedDefaultMethod` metadata plus a dedicated helper symbol kind and typed synchronized wrapper construction so effect/local/locality/reflection rules live in one place.
- **[Debt]** `Sources/LilaCompiler/LilaTypeChecker/MemberAndOperatorChecking.swift` (`resolveReflectQualifiedMemberTarget`) and `Sources/LilaCompiler/LilaIRLowerer.swift` (`registerObjectMethod` / `registerUnionMethod`): Reflection of explicit instance methods relies on a `__LilaMethodRef_<Type>.<member>` function alias and overwriting `instantiatedFunctions` metadata so `reflect.params` hides the receiver. The alias must stay in sync with IR lowering and metadata tables. Prefer carrying a first-class method-reference value/target kind through checking, lowering, and reflection metadata instead of a synthetic function alias.

### 2027-01-01 — Tier 1 generic instance methods (`Reports/generic_methods_2027-01-01.md`)

- **[Bug]** `Sources/LilaCompiler/LilaTypeChecker/ScopeResolution.swift` (`validateResolvedUnionDecl` / `validateResolvedObjectDecl` via `withDeclarationSyntaxContext`): Early resolution/validation errors thrown before statement lowering (e.g., a sync-bearing union generic method with `@lifetime(self)`, or an illegal `take` parameter on a union) receive a stale parser syntax context from the last stdlib declaration (`LilaStandardLibrary/std/collections/array.lila`) instead of the user's declaration span. Fix sketch: make `sourceDeclarationSpan`/`syntaxNodesByStatementSpan` reliably carry top-level union/object validation declarations (or set `ctx.syntaxContext` from the resolved module tree declaration span before invoking member validators) so `attachHeaderDiagnosticSpanIfNeeded` targets the user declaration.
- **[Debt]** `Sources/LilaCompiler/LilaTypeChecker/MemberAndOperatorChecking.swift` (`resolveReflectQualifiedMemberTarget`) (extends the 2027-01-01 typespec-default reflection-alias entry): Generic method templates require a synthetic IR stub function (`__LilaMethodRef_*` with placeholder `Void` signature) inserted into `emittedMonoDeclsByDepth[0]` so reflection can carry the declaration signature through `instantiatedFunctions`. This is another symptom of relying on function aliases for method reflection and assumes depth-0 emission; prefer the first-class method-reference target proposed in the earlier entry instead of stub IR functions.
- **[Debt]** `Sources/LilaCompiler/LilaTypeChecker/GenericMonomorphization.swift` (`checkInvocationMethodCall`): Invocation-target method checking synthesizes capture fields by mirroring method-call receiver/mutability rules rather than sharing a single method-call resolution result carrier with `MemberAndOperatorChecking`. It only supports instance object/union methods (static generic invocation targets remain unsupported) and mutable receiver captures keep their borrow locks until the enclosing scope ends rather than releasing when the invocation is moved into `execute`. Fix sketch: factor a shared checked-method call descriptor (receiver mode/path, params, effects) used by both direct and invocation call sites, and release consumed invocation borrow locks.
