# Step 1 Code-Quality Audit: Where Inference

- **Date & Time:** 2026-12-11 19:23 EET
- **Subsystem:** Where Inference
- **Audited Files:**
  - `Sources/LilaCompiler/LilaWhereInference/WherePrefixRewriting.swift`
  - `Sources/LilaCompiler/LilaWhereInference/WhereTypeInference.swift`
- **Verification:** `swift build` (0 warnings), `swift test` (550/550 passed)

## Mechanical Cleanups Applied

Note: There are **0 `@unchecked Sendable` types**, **0 `fatalError` calls**, and **0 `public` declarations** across these 2 files.

- **Function Decomposition & `-Onone` Stack Hygiene:**
  - `WhereTypeInference.swift`: Decomposed `inferAndApplyWhereSignatures` into `collectWhereInferenceTargets`, `promoteDefaultWhereSlots`, `validateAndBuildFinalSignatures`, and `applyResolvedWhereSignatures`.
  - `WhereTypeInference.swift`: Extracted multi-step arms from `inferWalkStatements` into `inferWalkVarDecl`, `inferWalkAssignment`, `inferWalkMemberAssignment`, `inferWalkSubscriptAssignment`, `inferWalkForEachLoop`, and `inferWalkReturnStmt`.
  - `WhereTypeInference.swift`: Extracted all non-trivial arms from the recursive `inferWalkExpr` dispatcher into cohesive private helpers (`inferWalkInvocation`, `inferWalkTryExpr`, `inferWalkVariable`, `inferWalkCallValue`, `inferWalkNamedCall`, `inferWalkGenericCall`, `inferWalkMemberAccess`, `inferWalkMethodCall`, `inferWalkQualifiedVariant`, `inferWalkVariantCandidates`, `inferWalkBinary`, and `inferWalkArrayLiteral`) to shrink per-frame debug stack allocation.
- **Deduplication, Named Types & Visibility Tightening:**
  - `WhereTypeInference.swift`: Introduced named private structs `WhereLetDecl`, `ResolvedWhereSignature`, and `SavedWhereCallableState` (eliminating tuple arrays/dictionaries and the 12-field manual save/restore boilerplate in `checkCallableBodyWithWhere`).
  - `WhereTypeInference.swift`: Added `maxWhereInferencePasses = 128`, `resolveDeclaredType(_:ctx:)` (removing duplicate `resolveType` + `resolveSelfTypeIfValid` calls in `inferWalkVarDecl`), `lookupFieldType(member:on:includeCapabilities:ctx:)`, `expectedFieldSlot(for:at:in:)` overloads, `inferWalkPositionalArgs`, `inferWalkUnknownArgs`, `inferWalkStructFieldArgs`, `inferWalkSubstitutedCall`, and `LilaBinaryOp.isComparison`.
  - `WhereTypeInference.swift`: Tightened file-local types and helpers (`WhereSlotState`, `InferredWhereFunc`, `checkCallableBodyWithWhere`, `bindCallableParameters`, `inferAndApplyWhereSignatures`, `rewriteInferredFuncDecls`, `unify*`, `inferWalk*`, `bindInferencePattern`, `resolveKnownType`, `resolveCandidateParamTypes`, `builtInConversionTarget`, `findCustomBinaryOperator`, `LilaOperatorSymbol.init?(binaryOpOrNil:)`) to `private`, keeping only `checkCallableBody` internal for external callers.
  - `WherePrefixRewriting.swift`: Tightened `rewriteWhereName` to `private`.
- **Dead Code & Defensive Exhaustiveness:**
  - `WherePrefixRewriting.swift`: Removed 11 unused `rewriteWherePrefix` overloads (`LilaObjectInit`, `LilaObjectDeinit`, `LilaObjectMethod`, `LilaOperatorDecl`, `LilaParam`, `LilaType`, `LilaTypespecRef`, `LilaTypespecExpr`, `LilaPattern`, `LilaStmt`, `LilaExpr`) after verifying zero callers across `Sources/` and `Tests/`.
  - `WhereTypeInference.swift`: Removed unread `InferredWhereFunc.paramExplicit` / `returnExplicit`, dead `var resolvedWhere` / `resolvedWhere = stmts` in `checkCallableBodyWithWhere`, and the redundant `cleanedUpWhereScope` flag/closure around a single `defer`.
  - `WhereTypeInference.swift`: Replaced `inferredFuncs[name]!` force-unwrap in `inferWalkVariable` with `guard let updatedEntry = inferredFuncs[name] else { return .unknown }`.
  - `WhereTypeInference.swift`: Replaced `default:` branches in `collectWhereInferenceTargets`, `inferWalkStatements`, `inferWalkExpr`, and `LilaOperatorSymbol.init?(binaryOpOrNil:)` with explicit exhaustive cases so future `LilaStmt`, `LilaExpr`, or `LilaBinaryOp` additions are checked at compile time.
- **Invariant Comments Added:**
  - `WherePrefixRewriting.swift`: Documented why `try!` in `rewriteWherePrefix(in:from:to:)` is infallible (`WherePrefixRewriter` conforms to `LilaASTRewriter` but never throws).
  - `WhereTypeInference.swift`: Documented `defer` cleanup ordering for `emittedMonoDeclsByDepth[whereScopeIdx]` before `popScope()`, `SavedWhereCallableState` isolation of `where` checking from enclosing `self`/`initState`/loop state, function-type unification taking effect union + purity intersection, and writing `sawValueReturn` before recursing in `inferWalkReturnStmt`.

## Obvious Bugs Fixed or Flagged

### Fixed
1. **Skipped `.documented` and `.moduleDecl` traversal (`WherePrefixRewriting.swift:60-66`):** `WherePrefixRewriter.rewriteStmt` previously short-circuited `.documented` and `.moduleDecl` before `stmt.mapChildren(&self)`, which would skip rewriting `where`-prefixed names inside documented declarations or nested module blocks. Removed both from the early-return leaf list so `mapChildren` traverses them.
2. **Missing `.inferred` guard on `where` `let` resolution (`WhereTypeInference.swift:404`, `1099-1106`):** `inferAndApplyWhereSignatures` previously did not guard `rt != .inferred` before calling `resolveType` on `where` `let` annotations (unlike `inferWalkVarDecl`), which would treat `.inferred` as `.concrete(.inferred)`. Unified both paths through `resolveDeclaredType(_:ctx:)`.

### Flagged (Left for Review)
1. **Unwalked child expressions/statements in inference walkers (`WhereTypeInference.swift:881-885`, `1354-1359`):** `inferWalkExpr` returns `.unknown` without descending into child expressions for `.constructUnion`, `.intrinsicCall`, `.constructBuffer`, `.constructObjectDirect`, `.reflectCall`, `.allocPointer`, `.convertPointer`, `.createInvocation`, `.closureExpr`, `.loweredClosure`, `.optionalTake`, and `.compileError`; similarly, `inferWalkStatements` does not descend into `.documented` or `.closureDecl`. (Overlaps with `docs/CODE_HEALTH.md` #4.)
2. **Nested `where` function inference uses outer scope & context (`WhereTypeInference.swift:462-526`, `559-589`):** `collectWhereInferenceTargets` recurses into `nestedWhere` (`isDirectScope: false`), but walks nested function bodies with only the outer `where`'s `let` types (`whereLetTypes`) and validates their final signatures against the outer `ctx` before the enclosing `where` function's own scope exists.
3. **Redundant argument re-walk & pointer-unwrap asymmetry (`WhereTypeInference.swift:1499-1518`):** In `inferWalkNamedCall`, calling an inferred `where` function unwraps `pt.pointeeType` for the initial argument walk (`argExp`), then unconditionally re-walks `args[i].expr` with the non-unwrapped `updatedSlot` whenever `updatedSlot.isKnownConcrete`—risking exponential re-traversal on nested calls and inconsistent pointer expectations.
4. **Minor `checkCallableBody` / `inferWalkGenericCall` asymmetries (`WhereTypeInference.swift:273-355`, `1592-1642`):** `checkCallableBody` passes `registerStrictnessParams` to `bindCallableParameters` only in the no-`where` branch (omitting it in `checkCallableBodyWithWhere`), and `inferWalkGenericCall` returns raw `substituteType(...)` without `resolveKnownType(..., ctx: ctx)` (unlike generic function aliases in `inferWalkNamedCall`).

## Deferred for Step 2

- **Access-Control Tightening:** No `public` declarations exist in `LilaWhereInference/`; `checkCallableBody` and `rewriteWherePrefix(in:from:to:)` are the only symbols accessed outside this folder (all other helpers were safely tightened to `private` in Step 1).
- **Deeper Semantic / Architecture Review:**
  - Items 1–4 in *Flagged (Left for Review)* above (item 1 extends `docs/CODE_HEALTH.md` #4; items 2–4 are appended to `docs/CODE_HEALTH.md` as #14–#16).
