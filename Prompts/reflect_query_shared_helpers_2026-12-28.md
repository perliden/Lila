# Shared Reflect Type Queries (2026-12-28)

## Request

> Fix the newly added debt, and report test suite time after that, then commit
> to git after that.

The debt was the duplicated pure `reflect.<method>(T)` semantics between
`ComptimeElaborator`'s fast selector evaluator and
`ComptimeVMHost.evaluateReflect`.

## Implementation

- Added `Sources/LilaCompiler/LilaReflectTypeQueries.swift` with a shared
  `LilaReflectTypeQuerySource` (env or metadata table), shared
  `LilaReflectTypeQuery` pure type/capability query implementations, and shared
  `LilaReflectPointerAccessVariant.classify`.
- `ComptimeElaborator`'s fast selector path now delegates directly to
  `LilaReflectTypeQuery.evaluateTargeted`, keeping only AST boolean/string
  algebra and `pointerAccess` equality bridging.
- `ComptimeVMHost.evaluateReflect` dispatches shared pure queries through
  `evaluateTargetedThrowing` and retains only module/layout-dependent queries
  (arrays, descriptors, side effects, invocation args, pointerAccess union
  construction, etc.).
- Removed the now-unused host `isConcreteReflectType` and local fast helpers.

## Verification

- `swift build --build-tests`: 0 warnings.
- Full debug `swift test`: **293.70 s**, 1,086 tests, 0 failures (within noise
  of 292.84 s before refactor).
