# Code-Health Cleanup — 2027-01-01

Prompt archive: [Prompts/code_health_cleanup_2027-01-01.md](../Prompts/code_health_cleanup_2027-01-01.md)

## Summary

Resolved every open `[Bug]` and `[Debt]` entry in `docs/CODE_HEALTH.md` (excluding the explicitly marked `DO NOT IMPLEMENT` proposals).

### Object-init definite drops (2026-12-27 / 2026-12-30)

- `FunctionLowerer` now allocates a per-field runtime `Bool` initialized flag for every droppable object field without a default initializer while lowering `fn init`.
- `lowerMemberAssignment` emits a conditional store on `self.field` in `init`: the first store skips `dropOld`, subsequent stores drop the previous value. Runtime flags remain correct across branches/loops and cover double assignment without leaking the first value.
- Verified both VM and C-backend drop order in `LilaCodeHealthFixes20270101Tests`.

### Explicit method receiver kind (2026-12-27)

- Added `MethodReceiverKind` (`.readOnly`, `.mutating`, `.consuming`) as a non-defaulted parameter on `LilaObjectMethod.init`, replacing the two defaulted `Bool` parameters across parser, rewriters, DTOs, type checker, typespec checker, and tests.
- Cache DTOs continue to persist boolean flags and reconstruct `MethodReceiverKind`.

### Local nominal metadata (2026-12-30)

- Removed insertion of local non-generic object/union definitions into `instantiatedObjects`/`instantiatedUnions`.
- Added persistent journaled/cached `localNominalUnions`/`localNominalObjects` tables on `LilaTypeEnv`, used by `LoweredASTBuilder` and check-state deltas.
- Generic specialization captures the caller's visible local nominal scope for the duration of helper-body checking, preserving lexical resolution after scope truncation without polluting generic instantiation tables.

### Explicit typespec default metadata & synchronized wrappers (2027-01-01)

- Added `CheckedDefaultMethod` metadata and `LilaTypeEnv.typespecDefaultHelpers` (journaled/cached) populated from resolved typespec declarations.
- Removed prefix-based helper detection from call checking, strictness reporting, and generic-default validation.
- Centralized synchronized-object default wrapper construction in `makeSynchronizedDefaultWrapper`; bulk materialization and on-demand generic default specialization share one path. Bulk materialization skips generic templates, which specialize on demand.
- `injectSynchronizedDefaultWrappers` now propagates errors instead of silently swallowing them.

### First-class method references (2027-01-01)

- Added `.methodReference(String)` to `LilaExpr`, `LoweredExpr`, `IRConst`, and `VMValue`, backed by dedicated `LilaTypeEnv.methodReferenceSignatures` metadata (journaled/cached) and included in exported reflection metadata.
- Removed `__LilaMethodRef_*` function aliases, `instantiatedFunctions` metadata overwrites, and depth-0 placeholder IR stubs for generic method reflection.
- Explicit instance/static methods and inherited default methods (generic and non-generic) all use first-class method-reference values.

### Eager generic-default effect validation & memoization (2027-01-01)

- `validateInheritedDefaultEffectsAtImplementors` now validates generic default helper bodies against implementor header bounds by substituting concrete spec/self arguments while keeping method type parameters abstract; explicit contract intersection behaves like non-generic defaults.
- Canonical constraint keys and alpha-normalized requirement method-signature keys are memoized in `LilaTypeQueryMemo` with generation/context invalidation, and API call sites pass `CheckContext`.

### Diagnostic spans (2027-01-01)

- `attachHeaderDiagnosticSpanIfNeeded` falls back to the active header/container or declaration root span for validators not covered by token-level resolution (e.g. pointer/lifetime rules), so early union/object/typespec validation errors point to the user declaration instead of a stale stdlib span.

### Invocation method calls (2027-01-01)

- Replaced `InvocationMethodCaptureBox`'s duplicated mutable fields with `CheckedMethodCallDescriptor`, constructed by a shared helper in direct method-call checking and consumed by invocation capture synthesis.
- Added static generic invocation targets for `Type.method<...>` (including default static helpers and qualified generic owner calls) with method-type argument inference.
- `FlowState.markMoved` releases borrow locks owned by the moved binding, so an invocation capturing a mutable receiver releases its exclusive lock when moved into `execute`/`launch`/`offload`.

### Tests

- Added `Tests/LilaCodeHealthFixes20270101Tests.swift` covering init reassignment drops (VM/C parity), early-validation user spans, eager generic-default effect validation, static generic invocation, and consumed invocation borrow-lock release.

### Remaining finding

- Logged a newly observed pre-existing local-nominal IR collision when two different local declarations share the same source name (`docs/CODE_HEALTH.md`, 2027-01-01 Code-health cleanup findings).
