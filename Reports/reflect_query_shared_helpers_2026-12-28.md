# Shared Reflect Type Queries Report (2026-12-28)

Prompt archive: `Prompts/reflect_query_shared_helpers_2026-12-28.md`.

## Change

Resolved the `docs/CODE_HEALTH.md` debt for duplicated pure reflect query
semantics between the fast comptime selector evaluator and `ComptimeVMHost`.

- New `LilaReflectTypeQueries.swift`:
  - `LilaReflectTypeQuerySource`: adapts either `LilaTypeEnv` or
    `ReflectMetadataTable` to the shared nominal lookups and
    `NominalLookupSource`.
  - `LilaReflectTypeQuery`: single implementation of pure targeted reflect
    queries (`name`, `typeOf`, `kind`, tuple/struct/object/union/newtype/
    function/pointer/invocation/thread/pending/void checks, capability checks,
    `pointee`, `isPointerMutable`, `isConcrete`), plus throwing wrappers for VM
    diagnostics.
  - `LilaReflectPointerAccessVariant.classify`: shared pointer-kind → variant
    classification used by both `pointerAccess` union construction and the fast
    equality path.
- `ComptimeElaborator.swift`: removed local reflect query helpers; fast selector
  path now delegates to `LilaReflectTypeQuery.evaluateTargeted` and keeps only
  AST literal/boolean/equality handling.
- `LilaVMComptimeEvaluator.swift`: `ComptimeVMHost.evaluateReflect` dispatches
  shared pure queries through `evaluateTargetedThrowing`; module/layout-dependent
  queries remain in the host. Removed duplicate cases and unused
  `isConcreteReflectType`.

## Verification

- `swift build --build-tests`: succeeds with 0 warnings.
- Full debug `swift test`: **293.70 s**, 1,086 tests, 0 failures
  (pre-refactor: 292.84 s; difference is normal run-to-run noise).
- Auto-micro-batching targeted profile unchanged: 11.30 s, `typeCheck` 4.46 s,
  2 `bytecodeCompile` calls (0.50 s).
