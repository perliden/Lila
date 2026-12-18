# Step 1 Deep Code-Quality Cleanup Log


Cumulative per-file audit log. Files listed with `Status: Done` have already been cleaned up and verified.

---

## `Sources/LilaCLI/main.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 14:15 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Tightened all file-local CLI helpers to `private`; replaced `ParsedArguments` top-level mutable globals (`selectedStrictness`, `includeBytecode`, `positionalArgs`, `forwardedProgramArgs`) with an immutable `ParsedArguments` value returned by `parseArguments(_:)`, leaving only `private let args` at top level.
- Deduplicated the unknown-strictness diagnostic into `unknownStrictnessMessage(_:)` shared by CLI flag parsing and REPL `:strictness` handling; extracted `handleStrictnessCommand(_:currentStrictness:)` out of `runREPL`.
- Extracted the trailing-`where` continuation check into `endsWithIncompleteWhere(_:)` using `dropLast`/`last` instead of manual offset indexing; switched brace/paren dispatch to a `switch` and replaced the impossible-nil UTF-8 `Data` branch in `printError` with `Data(_:)`.

### Bugs Fixed or Flagged
- **[Fixed]** `needsMoreREPLInput` (`Sources/LilaCLI/main.swift`): a backslash immediately before a newline inside a string consumed the newline via the `escaped` branch without closing `inString`, so the REPL waited for a closing quote instead of letting the parser report the invalid escape/unterminated string on the next line. Newline now always ends string-scan state and resets `escaped`.
- **[Fixed]** `needsMoreREPLInput` (`Sources/LilaCLI/main.swift`): only `{}` and `()` nesting were tracked, so multiline array literals (`[ ... ]`) were submitted after the first line and failed to parse. Added `bracketDepth` tracking matching `[`/`]` tokens.

### Deferred for Step 2
- `needsMoreREPLInput` duplicates a subset of `LilaLexer` scanning rules (strings/escapes, nested block comments, delimiter nesting); consider exposing a lexer completeness probe so REPL continuation cannot drift from lexer syntax (logged in `docs/CODE_HEALTH.md`).

---

## `Sources/LilaCompiler/IRVerifier.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 14:20 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Extracted `checkModuleIndex` / `checkOptionalFuncID` helpers and `verifyObjectMetadata` / `verifyUnionMetadata` loops out of `verifyModuleMetadata`, deduplicating all `invalidModuleIndex` guard/throw blocks; sorted object/union method iteration by name so diagnostics for malformed IR are deterministic instead of Dictionary-order dependent.
- Extracted `checkBlockTarget` to deduplicate the four `outOfBoundsBlock` checks in `verifyTerminatorBounds` (also removing the temporary array allocation in the `.branch` case).
- Replaced catch-all `default:` arms in `verifyOperandBounds` and the CFG dataflow instruction switch with explicit, exhaustive `IRInst` case lists so new IR instructions fail to compile until their bounds/stack effects are considered.
- Decomposed `verifyCFGDataflow` into `applyInstructionEffects` (use-def checking + drop-guard/monitor stack effects) and `dataflowSuccessors` (terminator use checks, return balance, successor list), plus a shared `undefinedUseError` constructor and `formUnion(defs)`; deduplicated the repeated successor enqueue by using `guard`/`continue` before a single enqueue point.

### Bugs Fixed or Flagged
- **[Fixed]** `line 51` (`IRVerifier.verify(_:startingAtFunction:)`): `start..<module.functions.count` trapped with a fatal Range precondition failure when `startingAtFunction > module.functions.count` (e.g., stale `BytecodeModule.functions.count` during incremental sync). Added `guard start < module.functions.count else { return }`, preserving behavior for in-range starts.
- **[Flagged]** `line 340` (`applyInstructionEffects` / `verifyCFGDataflow`): the file header and `testIRVerifierRejectsUnbalancedDropGuardsMonitorsAndRegions` claim region balance verification, but `pushRegion`/`popRegion` are ignored (no region depth tracked), so unbalanced region IR passes verification while the VM silently tolerates extra `popRegion`. Left unchanged because adding a dedicated `unbalancedRegion` error case and defining cross-predecessor merge semantics for regions is a behavior/API change (logged in `docs/CODE_HEALTH.md`).
- **[Flagged]** `line 230` (`verifyOperandBounds`): `fieldIndex` on `.getField`/`.getUnionField`/`.refField` is never bounds-checked against the target type's layout, so malformed IR can pass verification and trigger an unchecked `fields[fieldIndex]` trap in the VM. Left unchanged because checking it requires type-aware verification of register types (static local types vs runtime struct/object/union values), which is beyond a strictly local fix (logged in `docs/CODE_HEALTH.md`).

### Deferred for Step 2
- Implement region push/pop balance tracking in `verifyCFGDataflow` with a new `IRVerificationError` case.
- Add type-aware validation of field/variant indices (`getField`, `getUnionField`, `refField`, `switchTag` case variant indices) against `IRLocal.type`/layout metadata.

---

## `Sources/LilaCompiler/LilaAST/ASTDeclarations.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 14:24 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Extracted the duplicated `Name<Arg, ...>` rendering shared by `LilaTypespecRef.descriptionName` and `LilaTypespecExpr.descriptionName` into a file-private `genericDescriptionName(_:_:)` helper so the two descriptions cannot drift.
- Documented the non-obvious `LilaMatchArm.==` asymmetry (it deliberately compares source structure only and excludes type-checker-produced `borrowedBindings`).
- Removed two stray double blank lines in the type declarations.

### Bugs Fixed or Flagged
- **[Flagged]** `line 105` (`LilaMatchArm.==`): custom `Equatable` ignores `borrowedBindings`, whereas the corresponding lowered node `LoweredMatchArm.==` (in `LoweredAST.swift`) includes `borrowedBindings`. So two arms that differ only in type-checker-produced borrowed-bindings metadata compare equal on the parsed AST, and the two equality contracts diverge. Left `LilaMatchArm.==` unchanged (its exclusion matches the historical source-structure equality semantics, and no caller depends on the other behavior); deferred to Step 2 to decide on one consistent rule.

### Deferred for Step 2
- Align `LilaMatchArm.==` (source-structure equality) and `LoweredMatchArm.==` (`borrowedBindings` included) on a single documented equality contract, or drop the hand-written `==` if `borrowedBindings` should participate in parsed-AST equality too.

---

## `Sources/LilaCompiler/LilaAST/ASTExprAndStmt.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 14:28 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Chained the near-duplicate `LilaStmt` convenience factory overloads (`funcDecl`, `structDecl`, `objectDecl`, `unionDecl`, `newtypeDecl`) so each narrower overload delegates to the next wider one instead of re-spelling the full enum-case construction; the raw case constructor now appears once per declaration kind, so a new case field only needs updating in the widest factory.
- Documented the single-layer peeling invariant on `LilaStmt.unwrappingDoc` (the parser never nests `.documented` wrappers because a documented statement is not itself documentable).

### Bugs Fixed or Flagged
- None fixed in committed code. Note: the first chaining pass made `newtypeDecl(name:underlyingType:)` resolve to itself (infinite recursion warning); fixed by keeping the widest overload on the raw enum constructor and having the shorter overload pass `conformances: []` explicitly — final build is warning-free.
- **[Flagged]** `line 216` (`LilaStmt.unwrappingDoc`): peels exactly one `.documented` layer and returns a tuple `(doc: String?, stmt: LilaStmt)` by value; nested `.documented` wrappers (not produced by the parser, but possible if a rewriter/consumer constructs one) would be left intact. Left as-is because it is public API and behavior is unambiguous for parser output; documented inline.
- No `@unchecked Sendable` types in this file.

### Deferred for Step 2
- Several public convenience factory overloads on `LilaStmt` have no in-repo callers: `objectDecl(annotations:...)`, `objectDecl(name:typeParams:...)`, all three `unionDecl` overloads, `structDecl(name:typeParams:conformances:fields:deinitBody:)`, `newtypeDecl(name:underlyingType:conformances:)`, and `genericAliasDecl(name:typeParams:targetType:)`. Verify external library consumers, then remove or drop to `internal` (logged in `docs/CODE_HEALTH.md`).
- Consider replacing the public tuple return of `unwrappingDoc` with a small named struct (or bind it once at multi-use call sites) to avoid repeated `LilaStmt` value copies.

---

## `Sources/LilaCompiler/LilaAST/ASTOperatorsAndLiterals.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 14:33 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Extracted `LilaNumericLiteralParser.strippingUnderscores(_:)` to deduplicate the identical underscore-filtering and empty-literal guard shared by `splitSignAndRadix`, `parseDouble`, and `parseFloat`.
- Replaced the catch-all `default: return nil` in `LilaOperatorSymbol.unaryOp` with an explicit exhaustive list of non-unary operator cases so future enum cases fail to compile until classified.
- Simplified `LilaIntegerOps.logicalLeftShift` to a single generic `lhs &<< shift`, removing four redundant `as?`/`as!` type-dispatch branches whose unsigned-bit-pattern round-trip was a no-op for left shifts.
- Rewrote `LilaIntegerOps.logicalRightShift` generically via `T.Magnitude(truncatingIfNeeded:)` instead of per-type `as?`/`as!` branches, documenting why the unsigned reinterpretation gives zero-fill semantics.

### Bugs Fixed or Flagged
- **[Fixed]** `line 254` (`LilaIntegerOps.logicalRightShift`): the fallback `lhs &>> shift` performed an arithmetic (sign-extending) right shift for signed types not explicitly listed (`Int` on 64-bit platforms), contradicting the helper's documented logical/zero-fill semantics (`shr` spec: negative integers zero-fill). Now all `FixedWidthInteger` types reinterpret the bit pattern through their unsigned `Magnitude` before shifting, so `Int(-1) shr 1` yields `Int.max`; behavior for `Int8`/`Int16`/`Int32`/`Int64` and unsigned types is unchanged.
- **[Flagged]** `line 150` (`LilaOperatorSymbol.init(binaryOp:)`): still traps with `fatalError` when given `.logicalAnd`/`.logicalOr`/`.logicalXor`, since the initializer is non-throwing public API and existing callers only pass overloadable binary ops; left unchanged rather than changing the signature to failable in Step 1.

### Deferred for Step 2
- None

---

## `Sources/LilaCompiler/LilaAST/ASTTypesAndEffects.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 14:37 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Deduplicated the reflection-name table: `LilaEffect.init?(reflectVariantName:)` now resolves by scanning `allCases` against the exhaustive `reflectVariantName` switch instead of repeating all 11 string mappings, so a new effect case cannot drift between the two tables.
- Extracted `LilaEffectSet.canonicalOutsideEffects()` out of `canonicalEffects`, reducing its triple-nested `if`/`else` to depth 2 with unchanged canonical ordering (outside/io umbrella collapsing, then environment/time/random, then globals).
- Moved the misplaced `LilaPointerKind` doc comment off `LilaBorrowKind` onto `LilaPointerKind`.
- Documented the `LilaAnnotations` invariant that `rawSideEffectTokens` is parser-only and always paired with `sideEffects`, explaining why `isEmpty`/`hasExplicitEffectAnnotation` only inspect the canonical field.
- No `@unchecked Sendable` types in this file (all value types are genuinely `Sendable`).

### Bugs Fixed or Flagged
- **[Flagged]** `line 241` (`LilaAnnotations.isEmpty` / `hasExplicitEffectAnnotation`): both ignore `rawSideEffectTokens`; currently safe because only the parser sets that field and always alongside `sideEffects`, but a synthetic annotations value with only raw tokens would be treated as empty/no-explicit-annotation while `effectiveEffects()` returns `.outside`. Left unchanged (public value type semantics) and documented inline; logged in `docs/CODE_HEALTH.md`.
- No fixed bugs or serious defects found; `LilaType` traversals, effect umbrella/permits logic, and pointer-kind predicates were verified behaviorally consistent.

### Deferred for Step 2
- Unused/over-wide public members on these value types (`LilaEffectSet.permitsGlobalsRead`, `LilaPointerKind.isPersistent`, `SideEffectSet` typealias, `LilaBorrowKind` except via `borrowKind`, `LilaStdlibNames.sliceIter`/`mutSliceIter`): verify external consumers then remove or tighten to `internal` (logged in `docs/CODE_HEALTH.md`).
- Enforce or eliminate the dual `sideEffects` / `rawSideEffectTokens` representation on `LilaAnnotations` (logged in `docs/CODE_HEALTH.md`).
- `LilaType` classification predicates (`isSignedInteger`, `isUnsignedInteger`, `isFloat`, `isBuiltInValueType`) use `default: false`. Left as-is because they are narrow membership queries rather than semantic dispatch; revisit if a new numeric category is added.

---

## `Sources/LilaCompiler/LilaAST/ASTVisitorAndRewriter.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 14:43 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Deduplicated the repeated `.map { try rewriteX($0) }` child-mapping closures across the `LilaASTRewriter` default implementations and both `mapChildren` dispatchers into file-private one-line helpers (`rewriteTypeParams`, `rewriteParams`, `rewriteCallArgs`, `rewriteExprs`, `rewriteTypes`, `rewriteConformances`, `rewriteObjectMethods`, `rewriteOperatorDecls`, `rewriteStructFields`, `rewriteAssociatedTypes`, `rewriteTypespecMembers`).
- Extracted the twice-duplicated single-item mappings `LilaStructField` (struct decls vs union variants) and `LilaAssociatedTypeBinding` (union vs object decls) into shared helpers so both positions stay in sync.
- Extracted the `.behavioral` `LilaTypespecMember` switch out of `defaultRewriteTypespecExpr` into `rewriteTypespecMember` to flatten the recursive typespec-rewrite frame.
- Extracted the near-duplicate method/operator body-walk loops shared by `.unionDecl` and `.objectDecl` into `walkMethodsAndOperators`, and moved the multi-step `.objectDecl` walk branch into `walkObjectDeclChildren` to shrink the recursive `walkChildren` frame.
- Documented the non-obvious `nil`-removal semantics of `rewriteStmts` (`compactMap`) and the `.block([])` sentinel used when `mapChildren` cannot drop a `.documented` / `.stmtWithWhere` wrapper whose inner statement was removed.

### Bugs Fixed or Flagged
- **[Flagged]** `line 384` (`LilaStmt.mapChildren` `.documented`): `mapChildren` returns a non-optional `LilaStmt`, so a rewriter that removes the wrapped statement can only leave `.block([])` instead of removing the documented statement; the doc comment is dropped while an empty block node survives. Left unchanged because changing the `mapChildren` contract is a cross-file/API design change (logged in `docs/CODE_HEALTH.md`).
- **[Flagged]** `line 599` (`LilaStmt.mapChildren` `.stmtWithWhere`): when a rewriter removes the inner statement, its attached `whereDecls` are silently discarded along with it (the helper doesn't rewrite them in that branch). Left unchanged because the `where` declarations are scoped to the inner statement and dropping them is the safer interpretation; noted inline.
- No `@unchecked Sendable` types in this file; no unchecked indexing, overflow-prone bounds, or concurrency primitives.
- Verified `walkChildren` and `mapChildren` cover exactly the same child fields for every `LilaStmt`/`LilaExpr` case and are exhaustive without `default:`.

### Deferred for Step 2
- Consider a `mapChildren`/`rewriteStmt` removal channel for nested statements (letting a removed inner statement drop its `.documented`/`.stmtWithWhere` wrapper cleanly instead of leaving `.block([])`), so `ComptimeRewriter`-style removals propagate exactly (logged in `docs/CODE_HEALTH.md`).

---

## `Sources/LilaCompiler/LilaAST/LoweredASTBuilder.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 14:52 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Extracted the large `convertStmt` branches into `private` helpers (`convertForRangeLoop`, `convertFuncDecl`, `convertStructDecl`, `convertUnionDecl`, `convertObjectDecl`, `convertMatchStmt`/`convertMatchArm`) and deduplicated the near-identical `.forLoop`/`.forRangeLoop` bodies, leaving `convertStmt` as a thin dispatcher.
- Added `ScopeBinding` plus `convertScopedStmts`/`convertFunctionBody` helpers (using `defer`) so the push-scope/bind/convert/pop and `currentSelfType` save/restore sequences are deduplicated across statements, methods, match arms, and closures and are always unwound on throw.
- Extracted `convertExpr` sub-branches into `convertCallArgs` (replacing five duplicated argument-mapping closures), `convertLoweredClosure`, `callResultType(forCallee:)`, and `methodCallResultType(targetType:method:)`.
- Replaced the catch-all `default:` arms in `convertExpr`'s `LilaBinaryOp` result-type switch and in the `seedDecls` scanner's `LilaStmt` switch with explicit exhaustive cases; replaced `try? scanner.walk(stmts)` with propagated `try` and the seven dictionary copy loops in `seedDecls` with `merge`.
- Removed the write-only `comptimeInvocationLiterals` property/assignment from `Builder` (never read anywhere in the builder).
- Deduplicated pointer/`localComposite` nominal-name peeling in `bindPattern` by reusing `unwrappedNominalName(of:)`, and documented the non-empty global scope-stack invariant and left-to-right argument lowering order that keeps expression IDs deterministic.

### Bugs Fixed or Flagged
- **[Fixed]** `line 306` (`convertScopedStmts` / `convertFunctionBody`, used by `convertStmt`, `convertObjectDecl`, `convertMatchArm`, `convertLoweredClosure`): scope pushes and `currentSelfType` replacements were only undone on the success path, so a thrown `LilaIRLowererError` left `scopes`/`currentSelfType` corrupted for any builder reuse or recovered error. Replaced with `defer`-based helpers; successful-path behavior is unchanged.
- **[Flagged]** `line 775` (`convertExpr` `.variable`, `.functionRef`, `.letDecl`/`.varDecl`, `.call`/`callResultType`, `.callValue`, `convertForRangeLoop`): unresolved names and missing expression-type table entries silently fall back to `.void`, `.function(params: [], returnType: .void)`, or `.int64` instead of reporting malformed internal state. Left unchanged because tightening requires a new error case and could reject partial hand-built ASTs used by tests/tooling; logged in `docs/CODE_HEALTH.md`.
- **[Flagged]** `line 193` (`seedDecls` and the declaration converters / `convertExpr` call + member resolution): `functions`, `structFields`, `objectFields`, `objectMethods`, `unionVariants`, `unionMethods`, and `objectIsSynchronized` are flat, unscoped tables; nested local `funcDecl`/`structDecl`/`objectDecl`/`unionDecl` entries are written globally and never unwound when their enclosing scope pops (and `seedDecls` also collects nested declarations), so local names can shadow/leak into siblings. Left unchanged as a cross-cutting scoping change; logged in `docs/CODE_HEALTH.md`.
- No `@unchecked Sendable` types in this file. Verified all `LilaStmt`/`LilaExpr`/`LilaBinaryOp` switch arms are explicit.

### Deferred for Step 2
- Make builder nominal/function declaration tables scope-aware instead of flat dictionaries, unwinding local declarations on `popScope`.
- Audit and replace silent `.void`/empty-signature/`.int64` type-resolution fallbacks with explicit throwing errors after confirming which partial-AST callers rely on them.
- Consider sharing the intrinsic/reflect method-name → `LilaType` tables (`intrinsicReturnType`, `reflectCallReturnType`, `reflectMethodType`) with `LilaIRLowerer`'s reflection lowering (related to `docs/CODE_HEALTH.md` #13) to avoid stringly-typed drift across compiler layers.

---

## `Sources/LilaCompiler/LilaAST/LoweredAST.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 15:41 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Removed the redundant hand-written `LoweredMatchArm.==`; synthesized `Equatable` compares the same fields in the same order, and added a doc comment explaining why `borrowedBindings` is intentionally included (IR lowering branches on borrowed vs owned bindings) unlike source-structural `LilaMatchArm.==`.
- Extracted the `.objectDecl` branch of `LoweredStmt.walkChildren` into `private walkObjectDeclChildren(_:fields:initializer:deinitDecl:methods:)` to shrink the recursive lowered-walker dispatcher frame for Linux `-Onone`.
- Documented the `CheckedExprTypeTable.maxID` invariant/`merge` overwrite semantics and the `LoweredASTVisitor` return-false skip contract.
- Verified `LoweredStmt.walkChildren` and `LoweredExpr.walkChildren` cover every child-bearing case exhaustively (no `default:`), and that the file contains no `@unchecked Sendable` types.

### Bugs Fixed or Flagged
- **[Flagged]** `line 97` (`LoweredMatchArm.borrowedBindings` / synthesized `==`): equality includes `borrowedBindings` while `LilaMatchArm.==` excludes it. This asymmetry is justified rather than a bug — IR lowering (`StatementLowering.enterMatchArmAndBind`) uses the bindings to choose borrowed vs owned bindings, so two lowered arms differing only there are semantically distinct — and is now documented above the struct.
- No active bugs, unchecked indexing, overflow-prone bounds checks, concurrency hazards, or silent error swallowing found in this file.

### Deferred for Step 2
- `CheckedExprTypeTable.count` and `isEmpty` appear to have no callers; verify external consumers before tightening/removing these public conveniences (broad public→internal sweep is out of Step 1 scope).

---

## `Sources/LilaCompiler/LilaAST/SourceSpan.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 15:46 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- None (file already clean). All functions are short and cohesive, `SourceSpan` merging/index lookup are straightforward, no dead code, no catch-all switches, and no `@unchecked Sendable` types (all value types are genuinely `Sendable`).

### Bugs Fixed or Flagged
- **[Flagged]** `line 170` (`SourceLineIndex.span(from:to:in:file:)`): if `end` precedes `start`, `length` collapses to 0 but `endLine`/`endColumn` are still taken from the earlier `endPos`, producing an inverted span. Left unchanged because the intended behavior for reversed ranges (swap vs. collapse to start) is ambiguous and no in-repo caller passes reversed indices; logged in `docs/CODE_HEALTH.md`.
- **[Flagged]** `line 50` (`SourceSpan.init` default `endColumn`): the default `column + max(0, length)` mixes 1-based scalar columns with UTF-8 byte length, so direct `SourceSpan` construction with a byte length containing multibyte characters (or across lines) yields a wrong `endColumn` unless `endColumn` is passed explicitly. Only in-repo callers using the default pass length 0, so behavior is unaffected; logged in `docs/CODE_HEALTH.md`.
- Verified binary-search bounds (`lineStartUTF8Offsets` always non-empty, clamps before indexing), CRLF/CR/LF line-start handling, UTF-8 lead-byte column counting, and `merged(with:)` start/end tie-breaking are consistent; no silently swallowed errors or concurrency issues found.

### Deferred for Step 2
- Clarify `SourceSpan`/`SourceLineIndex` range semantics for reversed indices and avoid the byte-length column default (logged in `docs/CODE_HEALTH.md`).

---

## `Sources/LilaCompiler/LilaBytecode.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 15:52 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Extracted `terminatorOpCount` and `emitTerminator` from `compileFunction`, replacing the two duplicated terminator switches (including a catch-all `default:`) with exhaustive switches over `IRTerminator` and documenting the sizing/emission lockstep invariant.
- Added an explicit `BytecodeModule.==` that compares only semantic contents (`layouts`, `functions`, `constants`, `mainFuncID`) instead of the synthesized equality that included the private derived `constantIndexMap` intern cache; documented the cache invariant.
- Made `BytecodeOp.format`'s `.unary` mnemonic mapping exhaustive over `LilaUnaryOp`, tightened the `.loadConst` bounds check against negative indices, and corrected the stale control-flow comment to state that jump/switch targets are absolute instruction PCs.
- Verified the file has no `@unchecked Sendable` types (all value types are genuinely `Sendable`), no dead private helpers, and no remaining catch-all `default:` switches.

### Bugs Fixed or Flagged
- **[Fixed]** `line 510` (`BytecodeOp.format` `.unary`): the ternary `op == .negate ? "-" : "!"` rendered `.bitNot` as `!`; replaced with an exhaustive switch (`.negate -> "-"`, `.not -> "!"`, `.bitNot -> "bitNot"`).
- **[Fixed]** `line 503` (`BytecodeOp.format` `.loadConst`): bounds check `constIndex < module.constants.count` accepted negative indices and trapped; now uses `module.constants.indices.contains(constIndex)`.
- **[Fixed]** `line 172` (`BytecodeModule.==`): synthesized `Equatable` compared the private `constantIndexMap` memoization cache, so semantically identical modules built via compilation vs. direct population could compare unequal; explicit equality now ignores the cache.
- **[Flagged]** `line 230` (`BytecodeModule.internConstant`): interning through `[IRConst: Int]` merges `.float64(-0.0)` with `.float64(0.0)` (and `.float32` variants), losing the negative-zero sign when both appear in one module, while NaN keys never compare equal so repeated NaN constants append duplicates. Left unchanged because fixing needs a bit-pattern identity key (and `IRConst` equality is cross-file); logged in `docs/CODE_HEALTH.md`.
- **[Flagged]** `line 297` (`LilaBytecodeCompiler.compileFunction`, `hasSelf`): `hasSelfParam` is inferred from `locals[0].name == "self"` and the public `BytecodeFunction.hasSelfParam` field has no readers in `Sources/` or `Tests/`; brittle coupling to local ordering/name. Left unchanged because replacing the heuristic/removing the public field is cross-file/API work; logged in `docs/CODE_HEALTH.md`.

### Deferred for Step 2
- Verify external consumers of `BytecodeFunction.hasSelfParam` (unread in-repo) and remove it or replace the first-local `"self"` name heuristic with explicit `IRFunction` metadata.
- Public mutable `BytecodeModule.constants` can be mutated outside `internConstant`, desynchronizing `constantIndexMap` and making later incremental `sync`/`compileFunction` calls return stale constant indices; expose read-only constants or make the cache self-validating.
- Design bit-pattern-stable constant interning so `-0.0`/`+0.0` stay distinct and NaN constants deduplicate deterministically.

---

## `Sources/LilaCompiler/LilaIRLowerer/CaptureAnalysis.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 16:06 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Replaced the catch-all `default:` arms in `visitExpr` and statement dispatch with exhaustive switches over `LoweredExprKind`/`LoweredStmt`, and merged the duplicated `.letDecl`/`.varDecl` branch.
- Extracted `withScope` (defer-based scope push/pop), `walkNestedFunctionBody` (isolated free-variable context with saved-state restoration), and `captureDescriptors` (deterministic sorted lookup with an explicit bounds-checked error instead of the silent `?? lookupVar(key.name)` fallback).
- Replaced per-branch manual append/remove/pop bookkeeping with the scope helper and collapsed `capturesByNestedFuncIndex` bookkeeping to direct child declarations only.

### Bugs Fixed or Flagged
- **[Fixed]** `line 210` (`visitNestedFuncDecl` / `walkNestedFunctionBody` / `walkStatements`): fixed `nextNestedIndex` desynchronization (CODE_HEALTH #8). Nested `funcDecl`s inside a nested function body no longer consume the outer function's indices, and unreachable trailing statements after explicit `return`/`break`/`continue` (including through blocks) are skipped to match `FunctionLowerer.lowerStatements`. Previously a sibling nested function after one containing an inner function, or after dead nested declarations, received the wrong capture list and failed with `undefined callable`; both reproducers now lower and run correctly.
- **[Fixed]** `line 63` (`recordIdent` / `VarEntry.isRootOwned`): nested-function-local captures at the same numeric scope depth were inserted into the outer analysis's `capturedKeys`; a same-named outer block local was then treated as captured and boxed into a heap cell (skipping normal scope cleanup). Capture keys are now added to the root `capturedKeys` set only when the binding belongs to the analyzed function. Reproducer IR changed from `cell<i64>` + `alloc_cell`/`load_cell` to a plain local.
- **[Flagged]** `line 22` (`VarEntry.irType` / `captureDescriptors`): value bindings store a placeholder `.any` `irType` (only nested function declarations store `.function`), and `CaptureDescriptor.irType` is consumed by `FunctionLowerer.setupCapturePrologue` to type capture cells. Currently latent because nested `.funcDecl` bodies can reference sibling function declarations but not outer value variables (captured values go through `.loweredClosure`); if value captures ever reach this path, capture cells would be typed `.any`. Left unchanged because deriving the IR type requires module lowering access or a cross-file descriptor change; logged in `docs/CODE_HEALTH.md`.
- **[Flagged]** `line 10` (`CaptureKey`): keys use only `(scopeDepth, name)`, so sibling scopes at the same depth (or sibling functions) are indistinguishable; a function captured in one block can cause a same-named binding in a sibling block to be boxed as captured too. Fixing requires scope-instance identity across `CaptureAnalysis`, `FunctionLowerer`, and `StatementLowering`; left unchanged and logged in `docs/CODE_HEALTH.md`.
- No `@unchecked Sendable` types in this file; no concurrency primitives or unchecked indexing remain.

### Deferred for Step 2
- Replace/derive the `.any` placeholder `CaptureDescriptor.irType` for value captures (or resolve capture-cell IR types from `LilaType` in `FunctionLowerer`).
- Key captures by a unique scope/declaration identity instead of `(scopeDepth, name)` so sibling scopes at the same depth cannot alias.
- If CODE_HEALTH #9 (`.unreachable` merge sentinel) is fixed so all-terminating `if`/`match` blocks stop lowering trailing statements, update `CaptureVisitor.walkStatement`'s `.ifElse`/`.matchStmt` termination propagation to match (currently it mirrors the existing sentinel behavior).

---

## `Sources/LilaCompiler/LilaIRLowerer/ExpressionLowering.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 16:28 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed `lowerMethodCall` into `lowerReflectDescriptorMethodCall`, `lowerUnionMethodCall` (plus `unionTagCheckVariant`), and `lowerObjectMethodCall`; deduplicated reflection-fallback call emission and documented direct synchronized self-call lock elision.
- Extracted `lowerIsolatedObjectWithInit` from `lowerObjectWithInit`, `reflectCallResultType` from `lowerReflectCall`, and `lowerPointerTypedArg`/`recordArgTempOrPush`/`forwardExistingPointerArg` out of `lowerArgValue` to shrink large lowerer frames on Linux `-Onone`.
- Split `resolveMutableRefTyped`'s self/variable branches into `resolveMutableRefForSelf`/`resolveMutableRefForVariable`; replaced its remaining fall-through branch with exhaustive `LoweredExprKind` cases.
- Replaced catch-all `default:` arms with exhaustive switches in `lowerBinary` (`LilaBinaryOp`), `bufferIntrinsicFirstArgMode` (`IRIntrinsic`), `typedOneConstant` (`IRType`), `lookupAggregateField` (`IRType`), `exprLilaType`, and `inferFunctionSignature`; converted narrow `isAddressableExpr`/`isPointerTypedExpr` queries to `if case`.
- Removed a force-unwrap in `lowerCallArgs` and documented why `.syncObjectType` is non-dropping.
- No `@unchecked Sendable` types or concurrency primitives in this file.

### Bugs Fixed or Flagged
- **[Fixed]** `line 503` (`lowerCallValue` unknown-signature fallback): the `.any` call path ignored `recordIfTemp`, so dropped call results never had a temp drop recorded; now records the droppable result when `recordIfTemp` is set.
- **[Fixed]** `line 803` (`lowerCreateInvocation` moved-variable marking): a local variable with no move flag that shadowed a global caused the `else if` branch to mark the shadowed global moved; local lookup now short-circuits the global branch.
- **[Fixed]** `line 1580` (`inferFunctionSignature` `.variable`): a local non-function variable shadowing a global function fell through to the global function signature; the local binding now returns `nil` instead.
- **[Fixed]** `line 331` (`lowerConstructBuffer`): `.any` was used as the "no element type seen" sentinel, so a first element with IR type `.any` was overwritten by a later element's type; now tracks `IRType?` and defaults to `.any` only for empty buffers.
- **[Fixed]** `line 672` (`lowerIntrinsicCall` result temp recording): `recordIfTemp` only recorded `.pointer(.single, _)` results and missed `.executeInvocation`/`.joinThread` whose IR type is `.any` (CODE_HEALTH #10); now records whenever `needsDropForIRType(resType)` holds (unchanged for spawn's single pointer).
- **[Flagged]** `line 930` (`lowerTryExpr`): silent `variantIndex(named: "Ok") ?? 0`, `"Err" ?? 1`, `targetResultType` lookup `?? innerUnionID`, and target `"Err" ?? errIdx` fallbacks can select a wrong variant/tag if a Result union is malformed or a target union lookup fails. Left unchanged because the type checker currently guarantees standard Result shape; logged in `docs/CODE_HEALTH.md`.
- **[Flagged]** `line 672` / `line 748` (`lowerIntrinsicCall` / `intrinsicResultType`): buffer intrinsics wrap the first argument only when it is addressable, while the type checker accepts `.buffer` rvalues for `__bufAt`/`__bufAtMut`/`__bufMutDup`/`__bufSetMut` and the VM expects a pointer/ref; non-addressable buffer rvalues can trap at runtime. `intrinsicResultType` also returns `.any` for `.bufGet` (builder/type checker say element type) and `argTypes.first` for `.bufMutDup` (declared `.pointer(.local(isMutable: true), .buffer(elem))`). Left unchanged because temporary-buffer ownership/escape semantics need a design decision; logged in `docs/CODE_HEALTH.md`.
- **[Flagged]** `line 145` / `line 439` / `line 1580` (`lowerVariable`, `lowerNamedCall`, `inferFunctionSignature`): `lookupVar` and `lookupNestedFunc` scan `scopeStack` separately, so an outer variable can shadow an inner nested function in `lowerVariable`, while an outer nested function can shadow an inner variable in `lowerNamedCall`/`inferFunctionSignature`. Left unchanged (needs a unified frame-order resolver in `FunctionLowerer`/`StatementLowering`); logged in `docs/CODE_HEALTH.md`.
- **[Flagged]** CODE_HEALTH #10 (`lowerConstructObjectDirect`/`lowerObjectWithInit`): partial-temp guards across `try` unwinds remain as documented; adding `pushPartialTemp` around field-init/default-call rvalues changes emitted IR/drop-guard flow, so left for Step 2.
- **[Flagged]** CODE_HEALTH #11 (`lowerCreateInvocation`): nested-function targets still pass `captures: []` and ignore `nested.reg` captures; threading capture cells requires a cross-file nested-function metadata channel.
- **[Flagged]** CODE_HEALTH #12 (`resolveMutableRefForVariable`/`resolveMutableRefTypedForContainer`/default pointer path): global pointer variables and non-addressable pointer containers still unwrap only one pointer layer unlike local pointer variables; the default non-addressable path peels all IR layers while reporting only one `targetLilaType` layer. Left unchanged (subtle pointer semantics; callers currently ignore `targetLilaType`).
- **[Flagged]** CODE_HEALTH #13 (`reflectCallResultType`): reflection method-name table still duplicates `LoweredASTBuilder.reflectCallReturnType` and uses an intentional `.any` fallback for unknown methods; left unchanged (shared descriptor enum is cross-file Step 2 work).
- No active bugs found in concurrency, `@unchecked Sendable`, or overflow-prone bounds checks in this file.

### Deferred for Step 2
- Make `lowerTryExpr` throw explicit errors for missing/invalid `Ok`/`Err` unions and unresolved `targetResultType` instead of numeric fallbacks.
- Handle non-addressable buffer rvalues in `lowerIntrinsicCall` (materialize a local pointer/ref with explicit lifetime/ownership) and align `intrinsicResultType` with `LoweredASTBuilder`/type checker via a shared intrinsic descriptor table.
- Fix lexical lookup precedence across variables and nested functions using a single frame-ordered lookup in `FunctionLowerer`/`StatementLowering`.
- Finish CODE_HEALTH #10 temp/partial-temp guard audit across aggregate constructors/defaults, #11 nested-function captures in `createInvocation`, #12 multi-layer pointer deref unification, and #13 shared reflection method descriptors.

---

## `Sources/LilaCompiler/LilaIRLowerer/FunctionLowerer.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 16:37 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Tightened file-local members to `private` (`params`, `captures`, `comptimeInvParams`, `selfClosureName`, `blocks`, `currentBlockID`, `locals`, `paramRegs`, `stmtTempStack`, `setupPrologue`, `finish`) after confirming no callers in the lowering extensions or tests.
- Extracted `emitMoveFlag(name:)` to deduplicate the identical move-flag allocation/init sequences in `setupParamPrologue` and `bindLocalSlot`.
- Replaced the repeated `lowerer.module.globals[gid]` lookups in `lowerInteractiveBody` with a single bound `global` and `guard`.
- Documented the depth-1 parameter-scope key in `setupParamPrologue` and the explicit `.unreachable` sentinel limitation on `isCurrentBlockTerminated` (linking CODE_HEALTH #9).
- No decomposition was needed: the file has no bloated switch dispatchers or deep nesting; its largest helpers are already cohesive. No `@unchecked Sendable` types, catch-all `default:` switches, dead private helpers, force unwraps, or concurrency primitives in this file.

### Bugs Fixed or Flagged
- **[Fixed]** `line 301` (`setupComptimeInvParams`): iterated the `comptimeInvParams` `Dictionary` directly, so `allocReg`/`load_const` emission order and register numbering varied with hash order when multiple comptime invocation parameters were present; now iterates keys sorted by parameter name for deterministic IR.
- **[Flagged]** `line 104` (`isCurrentBlockTerminated`): treats fresh blocks' `.unreachable` terminator as open, so explicit `.unreachable` merge blocks after all-terminating `if`/`match` branches are also treated as open and can be overwritten by fallthrough cleanup/returns (CODE_HEALTH #9). Left unchanged because fixing requires explicit block-open tracking threaded through `StatementLowering` lowering decisions and synchronized with `CaptureVisitor`'s termination mirroring (CODE_HEALTH #117), plus possibly changing unreachable-code lowering behavior.

### Deferred for Step 2
- Fix CODE_HEALTH #9 (`isCurrentBlockTerminated` / `.unreachable` merge sentinel) together with `CaptureVisitor.walkStatement` termination propagation (#117), using an explicit block-open state or distinct unterminated placeholder in the lowerer.
- Resolve the `.any` placeholder `CaptureDescriptor.irType` for value captures (#116) or derive capture-cell IR types from `LilaType` in `setupCapturePrologue`.

---

## `Sources/LilaCompiler/LilaIRLowerer/StatementLowering.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 16:47 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Extracted the multi-step `.memberAssignment` branch into `lowerMemberAssignment(target:member:valueExpr:)` and `lowerMatchStmt`'s per-arm lowering into `lowerMatchArm`, keeping `lowerStatement`/`lowerMatchStmt` as thin dispatchers.
- Replaced `lowerMatchSubject`'s three-element tuple and `wasPointer` closure with a private `MatchSubject` struct; moved match-subject type resolution into the helper and eliminated the duplicate pointer branch.
- Decomposed `enterMatchArmAndBind` by extracting `bindMatchArmBindings` and `emitBorrowedPatternBinding` for borrowed/owned pattern binding setup.
- Extracted the union variant branch of recursive `emitPatternCheck` into `emitUnionVariantPatternCheck` so the recursive pattern-check frame no longer carries all variant-local layout/loop state.
- Deduplicated `exactIntPatternConst`'s eight integer range checks via `checkedIntPatternConst` and replaced its catch-all `default:` with explicit non-integer `IRType` cases.
- Split `lowerLetValue` into cohesive pointer-coercion helpers (`lowerMutBorrowLetValue`, `lowerPointerTypedLetValue`, `lowerValueLetPointer`), simplified `lowerIfElse`'s redundant all-branches condition, and replaced `lowerForRangeLoop`'s nested local step function with private `emitForRangeStepIncrement`.
- Tightened `PatternBinding` and `emitPatternCheck` to `private` after confirming zero external callers; documented the pre-target temp flush in `lowerMemberAssignment`.
- No `@unchecked Sendable` types, concurrency primitives, force unwraps, silent try/compactMap fallbacks, or catch-all `default:` switches remain in this file.

### Bugs Fixed or Flagged
- **[Flagged]** `line 106` (`lowerMemberAssignment`): value temporaries are still flushed before lowering `target`, so temporaries produced by a non-addressable `target` can miss cleanup; left unchanged because fixing requires redesigning temp ownership around `resolveMemberRef` (CODE_HEALTH #10).
- **[Flagged]** `line 362` (`lowerNestedFuncDecl` capture lookup): resolves capture cells via `lookupVar(cap.key.name)` before exact `captureRegByKey[cap.key]` (CODE_HEALTH #11); left unchanged because exact-key-first is unsafe while `CaptureKey` depths are function-relative and can collide across nested-function boundaries with the current function's own depth-1 locals, so `lookupVar` correctly honors lexical shadowing.
- **[Flagged]** `line 760` (`lowerMatchSubject` / `lowerMatchArm` / `enterMatchArmAndBind`): match subjects still unwrap a single pointer layer before eligibility checks, owned rvalue subjects are dropped only when an arm has no bindings, and per-arm guard-fail cleanup reuses the top scope without popping; all preserved pending the existing match-subject ownership design (CODE_HEALTH #12).
- **[Flagged]** `line 167` (`lowerIfElse`) / `line 256` (`lowerMatchStmt`): `.unreachable` merge blocks after all-terminating branches/arms are still indistinguishable from fresh open blocks in `isCurrentBlockTerminated` (CODE_HEALTH #9); left unchanged as a cross-file control-flow change with `FunctionLowerer`/`CaptureAnalysis`.

### Deferred for Step 2
- Finish the temp-frame ownership audit for `lowerMemberAssignment` and aggregate/object constructors (CODE_HEALTH #10).
- Resolve captures with lexical binding identity rather than function-relative `(scopeDepth, name)` keys, then revisit `lowerNestedFuncDecl` lookup order and nested `createInvocation` captures (CODE_HEALTH #11).
- Unify multi-layer pointer deref and per-arm rvalue subject drop/ownership semantics for `match` (CODE_HEALTH #12).
- Fix the `.unreachable` merge sentinel together with `CaptureVisitor` termination propagation (CODE_HEALTH #9).

---

## `Sources/LilaCompiler/LilaIRLowerer.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 16:59 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed the bloated registration/population paths into cohesive `private` helpers: `registerTopLevelFunction`, `appendGlobal`, the `TypeSkeletonScanner` skeleton-registration helpers (`registerStructSkeleton`/`registerUnionSkeleton`/`registerObjectSkeleton`), per-kind population helpers (`registerStructDeinit`, `registerUnionMethod`, `makeObjectFieldLayouts`, `registerObjectInitializer`, `registerObjectDeinit`, `registerObjectMethod`), and `lowerPendingInit`/`lowerPendingFunctionBody` split out of `lowerAllPending`.
- Deduplicated the two identical built-in reflection union registration blocks into `registerReflectUnionIfNeeded(name:variants:)`, and deduplicated global-record creation into `appendGlobal`; also eliminated a duplicate `module.lowerType(f.type)` lookup per object field.
- Replaced catch-all `default:` switches over `LoweredStmt` in `registerTopLevelAndNestedTypes` and `TypeSkeletonScanner.visitStmt` with explicit exhaustive case lists.
- Tightened file-local members to `private` after confirming zero external callers: `Pending*` nested types, the `pending*` queues, `specializedInvocationParams`, `registerBuiltInReflectUnions`, `registerBuiltInReflectArrayLayouts`, `registerTopLevelAndNestedTypes`, `scanAndRegisterTypeSkeletons`, `populateRegisteredTypes`, `recomputeNeedsDrop`, and `lowerAllPending`. Public entry points remain unchanged per `docs/CODE_HEALTH.md` #13.
- Documented the `Snapshot`/`restore(_:)` invariant that pending queues are drained before every public mutation entry point and cleared on restore; simplified the `printsLastExpr` branch in `lowerInteractiveTurn`. No `@unchecked Sendable` types in this file.

### Bugs Fixed or Flagged
- **[Fixed]** `line 528` (`TypeSkeletonScanner.visitStmt`): the skeleton scanner returned `false` for `.structDecl`/`.unionDecl`/`.objectDecl`, so it never recursed into struct `deinit` bodies, union method bodies, or object initializer/deinit/method bodies to discover nested local nominal type declarations. A `local struct` declared inside an object method failed IR lowering with `undefined callable 'Pair'`; returning `true` after registering the declaration lets the existing `walkChildren` traversal register nested local types in those bodies (verified reproducer now runs and prints `7`).
- **[Fixed]** `line 311` (`registerComptimeEnvironment(declarations:comptimeFunctions:externalGlobals:)`): iterated the `comptimeFunctions` dictionary directly, so the generated `extraDecls` order — and therefore function IDs and emitted IR — varied with dictionary hash order when multiple comptime functions were present; now sorts entries by canonical name.
- **[Flagged]** `line 296` (`registerComptimeEnvironment(declarations:exprTypes:externalGlobals:)`): `registerBuiltInReflectArrayLayouts()` runs after `registerTopLevelAndNestedTypes(...)`, so any top-level declaration stub using an `Array<Reflect...>` type before a monomorphized `Array` declaration exists would resolve the generic to `.any`; conversely, moving it before registration would let the synthetic layout shadow a real monomorphized `Array` declaration and skip its fields/methods. Left unchanged because the correct fix needs to inspect/merge with program-declared array layouts.

### Deferred for Step 2
- Tighten `Snapshot`, `snapshot()`, `restore(_:)`, `lowerInteractiveTurn`, `registerComptimeEnvironment`, `compileComptimeBlock`, and `compileComptimeExpr` from `public` to `internal` (already tracked in `docs/CODE_HEALTH.md` #13; not changed in Step 1).
- The `comptimeFunctions` → `.funcDecl` conversion is duplicated between `LilaIRLowerer.registerComptimeEnvironment` and `LilaVMComptimeEvaluator.ComptimeRewriter.ensureVM`; both iterate the dictionary. The copy in `LilaVMComptimeEvaluator` was not edited here and still needs sorting/deduplication (logged in `docs/CODE_HEALTH.md`).
- Revisit reflect-array layout pre-registration ordering in `registerComptimeEnvironment` so declared `Array<Reflect...>` layouts are registered before declaration stubs are typed without clobbering real monomorphized array layouts (logged in `docs/CODE_HEALTH.md`).

---

## `Sources/LilaCompiler/LilaIR.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 17:07 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Replaced the catch-all `default:` in `IRLayoutTable.lilaTypeContainsSyncPtr` with an explicit exhaustive `LilaType` case list; converted the narrow `resolveNominal` dispatch to an `if case` chain and documented the nominal-ID-as-array-index invariant.
- Deduplicated the repeated module name-lookup ternaries in `IRInst.format` (globals, functions, and nominal constructors) into private helpers (`functionName`/`globalName`/`structName`/`objectName`/`unionName`); switched the bounds checks to `indices.contains` so negative malformed IDs fall back to a name instead of trapping.
- Replaced the binary unary-op formatting ternary (`op == .negate ? "-" : "!"`) with an exhaustive `LilaUnaryOp` switch shared in behavior with `BytecodeOp.format`, so `.bitNot` renders as `bitNot` instead of `!`.
- Deduplicated the repeated `init=fn#` / `deinit=fn#` / `[needsDrop]` suffix construction in `IRModule.dump()` into private `funcRefSuffix`/`dropSuffix` helpers.
- No `@unchecked Sendable` types, force unwraps, `fatalError`s, `try?`/`compactMap` fallbacks, or catch-all `default:` switches remain in this file (all value types are genuinely `Sendable`).

### Bugs Fixed or Flagged
- **[Fixed]** `line 1034` (`IRInst.format` `.unary`): `.bitNot` was formatted as `!`, indistinguishable from `.not`, unlike `BytecodeOp.format` which emits `bitNot`; now an exhaustive `LilaUnaryOp` switch prints `.bitNot` as `bitNot` (dump/disassembly diagnostic fix only).
- **[Fixed]** `line 1002` (`IRInst.functionName` and sibling name-lookup helpers): the previous `id < module.<array>.count` checks accepted negative IDs and then indexed the array (trap on malformed IR); helpers now use `indices.contains(id)` and return the existing `fn#`/`g#`/prefix fallback for negative or out-of-range IDs, preserving behavior for valid IDs.
- **[Flagged]** `line 307` (`IRConst.displayString`): string constants escape only `\n`, leaving quotes, backslashes, `\r`, and tabs unescaped in IR dump/disassembly output; left unchanged because choosing a full escaping scheme is diagnostic-format behavior and not needed for correctness, deferred for a deliberate format decision.
- **[Flagged]** `line 452` (`IRParamPassMode.isBorrow`): public computed property has no callers in `Sources/` or `Tests/`; left in place per Step 1's no-public-removal rule and deferred to Step 2 visibility cleanup.

### Deferred for Step 2
- Verify external library consumers, then remove or tighten the unused public `IRParamPassMode.isBorrow` property (and review the broader public surface of `LilaIR.swift` IR model types if desired).
- Decide on a complete string-literal escaping scheme for `IRConst.displayString` so quotes/backslashes/control characters render unambiguously in IR dumps and bytecode disassembly.

---

## `Sources/LilaCompiler/LilaModuleSystem/ModuleDeclAndWhereResolution.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 17:19 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Extracted shared callable/body and member resolution helpers (`resolveCallableBody`, `resolveObjectMethod`, `resolveOperatorMember`, `resolveObjectWhereBlock`, `resolveObjectInitializer`, `resolveObjectDeinit`) from `resolveTypeMembers` and `resolveObjectDeclBody`; lazy `where`-prefix allocation is documented and preserved.
- Simplified private `resolveTypeMembers` parameters to `bodyScopes`/`signatureScopes`/`whereOuterScopes` (dropping the unused `localScopes` fallback and optional defaults); tightened it to `private` after confirming it has no external callers.
- Decomposed the 310-line `resolveWhereModuleWithEntries` into `collectWhereModuleEntries`, `checkWhereShadowingWarnings`, `resolveWhereModuleDeclarations`, and per-kind `resolveWhereLetDecl`/`resolveWhereFuncDecl`/`resolveWhereStructDecl` helpers using a private `WhereDeclResolutionContext`; tightened `resolveWhereModuleWithEntries` to `private`.
- Replaced the catch-all `default:` arms over `LilaStmt` in both `where` passes with explicit exhaustive case lists; removed the unused `isComptimeFunc` parameter from `registerWhereDecl` and the unread `ModuleDeclEntry` payload from `declaredOrder` (now `declaredNames: [String]`).
- Removed the redundant local `whereFuncRefs` dictionary and merged-map expression (`sortModuleConstants` now reads `funcReferencesByCanonical` directly, whose entries were identical for each `where` function).
- Replaced composite tuples in new helpers with named private structs (`ResolvedCallableBody`, `ObjectWhereResolution`, `WhereModuleDeclCollection`, `ResolvedWhereConst`), and documented the isolated-member signature scope asymmetry and best-effort shadow warning lookup. No `@unchecked Sendable` types in this file.

### Bugs Fixed or Flagged
- **[Fixed]** `line 35` (`WhereDeclResolutionContext.canonicalName(for:)`, all `where` declaration branches): replaced 10 unguarded `whereEntries[name]!` lookups (previously lines 482-619) with a guarded lookup that throws `LilaCompileError.whereDeclNotAllowed` if pass 1 failed to register a declaration, so malformed internal state fails cleanly inside the throwing path.
- **[Flagged]** `line 775` (`checkWhereShadowingWarnings`): `try? lookupUnqualified` silently skips the shadowing warning when the outer lookup is ambiguous (`ambiguousName`). Left as best-effort warning behavior because switching to `try` would reject `where` declarations that shadow ambiguous outer `open` names; documented with a comment.
- **[Flagged]** `line 868` (`resolveWhereModuleDeclarations` `.objectDecl` / `resolveObjectDeclBody`): objects declared inside a `where` module do not receive `outerAssocNames`, unlike the sibling `.unionDecl` branch which forwards `enclosingAssocNames` to `resolveUnionDeclBody`; nested object types therefore cannot shield enclosing associated-type names from outer module/declaration lookup. Left unchanged to preserve behavior; logged in `docs/CODE_HEALTH.md`.
- No `@unchecked Sendable` types, concurrency primitives, overflow-prone bounds checks, or remaining force unwraps/catch-all `default:` switches (only the intentional best-effort `try?` noted above).

### Deferred for Step 2
- Thread `outerAssocNames` through `resolveObjectDeclBody` and its member/`where` scopes, and decide whether an object's own `where` declarations should see enclosing associated types (aligning with nested union behavior).
- Surface ambiguous outer lookups during `where` shadow-warning checks via a dedicated diagnostic rather than `try?` best-effort, if the language wants that to be a hard error.
- Verify external library consumers before any visibility tightening of the remaining `resolveWhereModule` / `resolveUnionDeclBody` / `resolveObjectDeclBody` module-resolution entry points.

---

## `Sources/LilaCompiler/LilaModuleSystem/ModuleExprResolution.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 17:27 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed the large recursive `resolveExpr` switch by extracting multi-step branches into private helpers (`resolveVariableExpr`, `resolveCallExpr`, `resolveGenericCallExpr`, `resolveMemberAccessExpr`, `resolveMethodCallExpr`) and deduplicated the repeated `LilaCallArg`/type-argument mapping (`resolveCallArguments`, `resolveTypeArguments`) and module-prefixed member-chain reconstruction (`buildMemberChainExpr`), shrinking the recursive frame for `-Onone` stack hygiene.
- Replaced the duplicated inline builtin-union variant checks in `appendBuiltinUnionVariantCandidates` with a single `builtinUnionContainingVariant` mapping and tightened the helper to `private` (no external callers).
- Deduplicated the two empty-body `try? lookupUnqualified` pattern-variant open-usage probes into `recordPatternNameLookup` with a comment documenting why ambiguity is intentionally ignored.
- Simplified `.memberAccess` resolution to extract the dotted prefix from `target` directly, removing the tautological `guard case .memberAccess` fallback, and documented the closure-declaration name-visibility ordering and singleton-`copyPath` local-binding invariant in `resolveClosureParts`.

### Bugs Fixed or Flagged
- **[Fixed]** `line 232` (`resolveExpr` `.methodCall`, now `resolveMethodCallExpr`): replaced the force-unwrapped `resolved.remaining.last!` with an explicit `guard let` that returns `.call` when `remaining` is empty, removing an unchecked access inside a throwing resolution path (behavior unchanged for non-empty trailing chains).
- **[Fixed]** `line 89` (`resolveClosureParts`): guarded the unchecked `bodyScopes[bodyScopes.count - 1]` write when `registerLocalName` is set so an empty `localScopes` appends a scope instead of trapping. Current callers always pass a non-empty scope stack, so this is a latent-crash fix only.
- **[Flagged]** `line 481` (`resolvePattern` `.identifier`): every identifier pattern is inserted into `boundNames` even when it names an opened zero-arity union variant (which the type checker later treats as a non-binding variant pattern without an expected type here). Left unchanged because module resolution cannot distinguish a union variant pattern from a binding identifier without the match subject's expected type; logged in `docs/CODE_HEALTH.md`.

### Deferred for Step 2
- Centralize the builtin reflection union variant tables (`ReflectPointerAccess`/`ReflectSideEffect`) currently duplicated across `ModuleExprResolution.swift`, `LilaTypeChecker/TypeEnv.swift`, and `LilaIRLowerer.swift` (logged in `docs/CODE_HEALTH.md`).
- `ModuleStmtResolution.swift` `.memberAssignment` still duplicates the module-prefixed chain rebuild and `resolved.remaining.last!` pattern; consider sharing these chain helpers once that file is cleaned up.

---

## `Sources/LilaCompiler/LilaModuleSystem/ModuleLoader.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 17:30 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Added the mandatory thread-safety rationale comment above the `@unchecked Sendable` `StdlibCacheBox` type (verified all reads/writes of `entries` occur under its `NSLock`).
- Replaced the tuple-array record types (`[(path: String, mtime: Date?)]` and `[(path: String, mtime: Date?, file: LilaParsedFile)]`) with small private named structs (`StdlibDiskEntry`, `StdlibCacheEntry`) for clearer cache data modeling.
- Extracted the inline cache freshness comparison and the duplicated `skippingPaths` filtering `compactMap` in `cachedStdlibFiles` into private helpers `cacheMatchesDisk(_:_:)` and `visibleFiles(from:skippingPaths:)`; behavior is unchanged.

### Bugs Fixed or Flagged
- **[Flagged]** `line 201` (`cachedStdlibFiles`): when a discovered stdlib `.lila` file cannot be read as UTF-8 data, the loop `continue`s silently, omitting the entry from `freshEntries` while leaving it in `diskRecords`. This both swallows the read failure and guarantees every subsequent call fails `cacheMatchesDisk` on the count check and reparses the entire stdlib. Left unchanged because changing the skip to a throw alters user-visible stdlib loading behavior.
- **[Flagged]** `line 102` (`discoverLilaFiles`) and `cachedStdlibFiles` attribute lookup: `try? fileURL.resourceValues(...)` silently drops a discovered `.lila` file on resource-value error (treated as not a regular file), and `try? fm.attributesOfItem` silently records a nil mtime, which can mask same-mtime edits. Left unchanged as best-effort filesystem probing without an explicit error channel in this non-throwing API.

### Deferred for Step 2
- Decide whether unreadable/malformed stdlib `.lila` files should throw a `LilaSourceLoadError` instead of being silently skipped, and store disk records/fresh entries consistently so cache-hit comparison cannot be defeated by skipped files (logged in `docs/CODE_HEALTH.md`).

---

## `Sources/LilaCompiler/LilaModuleSystem/ModuleReachabilityAndSort.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 17:41 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Replaced every catch-all `default:` arm with explicit exhaustive cases across `extractDottedCustomChain`, `extractDottedExprChain`, all `collectCanonicalRefs` overloads (`LilaType`, `LilaTypespecExpr`, `LilaPattern`, `LilaExpr`, `LilaStmt`), and both `collectExprReferences` overloads, so new `LilaType`/`LilaExpr`/`LilaStmt` cases fail to compile until classified. Explicit handling now recurses through `.documented` wrappers and `.moduleDecl` bodies instead of silently skipping them.
- Decomposed the large recursive `collectCanonicalRefs(in: LilaStmt)` switch into cohesive private helpers (`collectTypeParamRefs`, `collectConformanceRefs`, `collectCallableRefs`, `collectStructDeclRefs`, `collectUnionDeclRefs`, `collectObjectDeclRefs`), deduplicating the repeated type-parameter, conformance, and method/operator signature/body/where walk loops and shrinking the recursive frame for `-Onone` stack hygiene.
- Extracted a single-statement `collectExprReference(in:into:)` helper used by `collectExprReferences(in:into:)`, removing the `[innerStmt]` array allocation in `.stmtWithWhere`; tightened type/typespec/pattern/expr/statement reference helpers and the expression-reference helper to `private` after confirming zero external callers.
- Deduplicated the repeated `asType` module/undefined/unresolved error branches in `walkModulePathToDecl` and `resolveDottedDeclName` into small private error constructors, and switched `walkModulePathToDecl` to `enumerated()` with `dropFirst(idx + 1)` for the remaining-path slice.
- Replaced the `sortModuleConstants` DFS visit-state magic `Int` values (0/1/2) with a file-private `ConstantVisitState` enum.

### Bugs Fixed or Flagged
- **[Fixed]** `line 427` (`collectCanonicalRefs(in: LilaStmt)` `.structDecl`): struct conformances were never collected, unlike union/object/newtype declarations, so a stdlib typespec referenced only as a struct conformance could be pruned as unreachable. Now routed through the shared conformance helper.
- **[Fixed]** `line 622` (`transitiveConstDeps` in `sortModuleConstants`): the recursive DFS cached partial transitive constant-dependency sets when it hit a still-visiting callee on a cyclic function call graph (returning `[]` for the back-edge and then memoizing the incomplete result), so a module constant calling a mutually/indirectly recursive helper could be ordered before a constant it actually depends on. Replaced with an iterative worklist per queried callee that unions complete cached sets, keeping cyclic graphs exact while retaining memoization.
- **[Flagged]** `line 535` (`collectExprReference` in `collectExprReferences`): nested nominal declarations (`structDecl`/`unionDecl`/`objectDecl` and aliases/typespecs) are explicitly not traversed, so module-constant dependencies that reach module constants only through a local/`where` nominal's method, initializer, deinit, or field-default body are invisible to `sortModuleConstants`. Left unchanged because blindly walking those separate callable bodies could fabricate circular-constant errors for uninstantiated local types; noted in a comment and logged in `docs/CODE_HEALTH.md`.
- No `@unchecked Sendable` types in this file; no force unwraps, unchecked indexing, concurrency primitives, or dead private helpers introduced.

### Deferred for Step 2
- Migrate `collectCanonicalRefs` / `collectExprReferences` onto `LilaASTVisitor` (tracked in `docs/CODE_HEALTH.md` item #4) so future AST changes cannot desync these hand-written walkers; the remaining walks in `TypeSubstitution.swift` and `WhereTypeInference.swift` are also still tracked there.
- Make module-constant dependency collection call-graph-aware for nested nominal declarations (or explicitly scope/disable them) so references in local type methods/deinits cannot be silently missed without introducing false cycles (logged in `docs/CODE_HEALTH.md`).

---

## `Sources/LilaCompiler/LilaModuleSystem/ModuleResolver.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 17:52 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed the 235-line recursive `resolveModule` switch into a private `resolveModuleStatement` dispatcher plus cohesive per-kind private helpers (`resolveLetDeclStmt`, `resolveVarDeclStmt`, `resolveFuncDeclStmt`, `resolveStructDeclStmt`, `resolveUnionDeclStmt`, `resolveObjectDeclStmt`, `resolveNewtypeDeclStmt`, `resolveAliasDeclStmt`, `resolveAliasTypeDeclStmt`, `resolveGenericAliasDeclStmt`, `resolveTypespecDeclStmt`) sharing a private `ModuleStatementContext`, shrinking the recursive/dispatcher stack frames for Linux `-Onone` stack hygiene.
- Deduplicated the repeated canonical-name registration, `recordDeclCanon`, `declStrictness`, and public missing-doc check sequence into `registerNamedModuleDecl`/`checkPublicDeclDoc`, and merged the duplicated public method/operator doc loops shared by union and object declarations into `checkPublicMethodAndOperatorDocs`. Computed `fnParamNames` once in `resolveFuncDeclStmt`.
- Replaced the catch-all `default:` arm over `LilaStmt` with explicit exhaustive case lists (pass-1-consumed wrapper/directive cases vs interactive-entry executable statements).
- Extracted `emitUnusedOpenDiagnostics` and `pruneUnreachableStdlibDeclarations` (with private `PrunedModuleDeclarations`) out of `finalize`; flattened the reachability probe with `if reachableNames.insert(name).inserted, let found = stdlibDeclMap[name]` and replaced the filter `compactMap` with explicit `filter`/`map`; removed the unused `newSubmoduleStartID` parameter from `finalize` (still consumed by `init`); sorted top-level modules directly by dictionary key to avoid the redundant key lookup.
- Tightened `checkMissingDoc`, `canonicalName(for:visibility:fileID:in:)`, `recordDeclCanon`, and `resolveModule` to `private` after verifying zero external callers; documented the incremental-turn build-warning reset and the anonymous stdlib comptime-block pruning rule. No `@unchecked Sendable` types in this file.

### Bugs Fixed or Flagged
- **[Flagged]** `line 596` (`pruneUnreachableStdlibDeclarations`): a stdlib module-level `let` constant's owning module is looked up via `tree.declVisibilityMap[item.canonicalName]?.ownerModule ?? 0`, silently attributing the constant to root module `0` if the visibility entry is ever missing (which would drop that module's anonymous stdlib comptime blocks from the retention set). The fallback is unreachable for pass-1-registered module declarations, and removing it requires carrying `moduleID` in `moduleConstStmts` (companion-file record shape), so left unchanged.
- No `@unchecked Sendable` types, force unwraps, `fatalError` paths, or catch-all `default:` switches remain in this file.

### Deferred for Step 2
- Add the owning `moduleID` to `moduleConstStmts` records in companion resolution files (or share a canonical→owner index) so stdlib constant reachability no longer needs the `declVisibilityMap` fallback to module `0`.
- `LilaModuleSystem.resolveAndFlatten(tree: inout LilaModuleTree, ...)` never mutates `tree`; after verifying external consumers, change it to a by-value parameter and update the call sites in `LilaModuleSystem.swift`.
- Review remaining internal lifecycle members (`ModuleResolutionContext.init`/`finalize`) for narrowing to `fileprivate` alongside the broader Step 2 visibility pass on the module-resolution context API.

---

## `Sources/LilaCompiler/LilaModuleSystem/ModuleStmtResolution.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 18:07 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed the 350-line recursive `resolveBlockStatements` into a thin entry point over a private `BlockResolutionContext`/`BlockResolutionState` plus a per-statement dispatcher and cohesive private helpers for each declaration/control-flow branch (`resolveLocalLetDecl`, `resolveLocalMemberAssignment`, `resolveLocalMatchArm`, `resolveLocalFuncDecl`, `resolveLocalStmtWithWhere`, `resolveLoopBody`, etc.), shrinking the recursive frame for Linux `-Onone` stack hygiene.
- Extracted block-local declaration pre-population into `predeclareLocalDeclarations` and replaced its catch-all `default:` over `LilaStmt` with an explicit exhaustive case list; replaced the `==` visibility checks in `validateLocalVisibility` with an exhaustive `switch` over `LilaVisibility`.
- Removed redundant re-insertions of predeclared local names (functions, closures, aliases, structs, unions, objects, newtypes, typespecs) during the main statement pass, since `predeclareLocalDeclarations` already registers them in the current block scope before any statement resolves; retained sequential insertion only for `let`/`var` and statement-level `where` bindings.
- Deduplicated `.moduleDecl`/`.moduleHeader` identical error throws, and reused `fnParamNames`/`withActiveTypeParams` so local function bodies and nested struct deinit bodies preserve their own generic type-parameter scope. No `@unchecked Sendable` types in this file.

### Bugs Fixed or Flagged
- **[Fixed]** `line 343` (`resolveLocalMemberAssignment`, previously line 117): replaced the force-unwrapped `resolved.remaining.last!` after the emptiness check with a `guard`/optional binding branch, so chained member assignments resolve cleanly without an unchecked assumption inside the throwing path.
- **[Fixed]** `line 807` (`resolveLocalStmtWithWhere`, previously line 346): replaced unchecked `resInnerList[0]` indexing with `guard let resInner = resInnerList.first` throwing `LilaCompileError.invalidControlFlow` if internal state ever yields no resolved inner statement.
- **[Flagged]** `line 752` (`resolveLocalClosureDecl`): passes `whereDecls` through unresolved (unlike `.funcDecl` and `.stmtWithWhere`). The parser currently always emits empty `whereDecls` for `closureDecl`, so this is latent; left unchanged because resolving closure-bound `where` modules needs naming/prefix and scope decisions beyond this file's current contract.
- **[Flagged]** `line 49` (`resolveBlock`/local declaration helpers): `resolveBlockStatements` carries no enclosing associated-type name set, so local type annotations and nested local nominal declarations resolve with `assocNames: []` / no `outerAssocNames`; inside an object/`where` callable, a local reference to an associated type whose name collides with a visible module-level declaration can be canonicalized to the module declaration. Left unchanged because the fix requires threading the parameter across `ModuleDeclAndWhereResolution`/`ModuleResolver` callers and confirming type-checker block-annotation support; logged in `docs/CODE_HEALTH.md`.

### Deferred for Step 2
- Thread enclosing associated-type names through `resolveBlockStatements` and the local declaration/type-resolution helpers so local blocks inside objects/`where` retain associated-type shielding.
- Share the module-prefixed member-chain reconstruction between `ModuleExprResolution.swift` (`buildMemberChainExpr`) and `ModuleStmtResolution.swift` (`resolveLocalMemberAssignment`), which still maintain parallel chain-building loops.
- Decide whether non-empty `whereDecls` on local `closureDecl` nodes should be resolved or rejected explicitly instead of passed through raw.

---

## `Sources/LilaCompiler/LilaModuleSystem/ModuleTreeBuilder.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 18:25 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Replaced the large tuple record arrays (`moduleFiles`, `entryCandidates`, `pendingModuleBodies`, resolved-open directives) with file-private named structs `FileModuleEntry`, `EntryFileCandidate`, `PendingModuleBody`, `InlineModuleTarget`, and `ResolvedOpenDirective`, and replaced the public-open DFS magic `Int` states with `PublicOpenVisitState`.
- Extracted `registerFileLevelModule` and `registerEntryModule` out of `buildModuleTree`; decomposed `collectStatements` by extracting `recordDeclaredStatement` (deduplicating the ten repeated register-plus-append declaration cases), `recordInteractiveStatement` (deduplicating the fifteen interactive top-level statement branches), and the inline-module path branch (`declareInlineModulePath` / `validateNewInlineModuleName` / `createInlineModule`), which also deduplicates the fileprivate vs non-fileprivate node creation and shadow checks and shrinks the recursive `-Onone` frame.
- Decomposed `resolveAllModuleOpens` into private helpers (`resolveOpenDirectives`, `validatePublicOpenCycles`, `exportDecl`, `exportModule`, `propagatePublicOpens`, `propagatePublicOpenDirective`, `applyResolvedOpenDirectives`); extracted `requireVisibleOpenModule` (four duplicated visibility throws in `resolveOpenPath`), `appendOpenedItem` (`applyResolvedOpen`), and `validateNameDoesNotShadowModule` (four duplicated shadowing checks in `validatePostOpenModuleShadowing`); documented the fixed-point propagation round bound.
- Deduplicated lookup candidate collection with `addVisibleModule`, `addVisibleDeclaration`, and `addVisibleUnionVariant`; rewrote `collectFromOpenedModule` and extracted `collectLocalScopeCandidates` / `collectModuleScopeCandidates` from `lookupUnqualified`, unifying union-variant visibility handling; documented `ResolvedEntity.identityKey` dedup semantics.
- Tightened file-local helpers to `private` after confirming zero external callers (`checkDirectoryModuleAlignment`, `validateModuleSegmentName`, `lexicallyVisibleModules`, `findAncestorNamed`, `registerModuleDeclaration`, `addUnique`, `collectFromOpenedModule`, `collectFromOpenBindings`/`collectFromOpenScope`, `resolveCandidates`, `allVisibleModulesMap`), made `ResolvedEntity` private and `OpenUsageTracker.markModuleTags`/`markIDs` `fileprivate`, and removed the unused `isComptimeFunc` parameter from the private declaration-registration helpers.
- Simplified the redundant `if isLeafModule || hasDoc` guard to an unconditional `hasDocComment = hasDocComment || hasDoc` (behavior-equivalent). No `@unchecked Sendable` types in this file; no force unwraps, `fatalError`, `try?`, or catch-all switches over compiler enums.

### Bugs Fixed or Flagged
- **[Flagged]** `line 767` (`registerModuleDeclaration`): if `visibility == .fileprivate` and `fileID == nil`, the final store falls through to `declarations[name]` with `fileID: nil`, creating a fileprivate-visibility entry in the public table that is invisible to every lookup instead of throwing. Left unchanged because every current file-backed call path allocates a non-nil `fileID`, so only synthetic trees could reach it; changing it would alter internal error behavior for hand-built trees.
- No active bugs fixed; all behavior-preserving cleanups. Verified output/error ordering, visibility checks, open/re-export propagation, and inline-module tree mutation order remain unchanged.

### Deferred for Step 2
- None

---

## `Sources/LilaCompiler/LilaModuleSystem/ModuleTreeModel.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 18:31 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Replaced the `==` visibility chains in `isModuleVisible` and `effectiveVisibility(ofModule:)` with exhaustive `switch` statements over all `LilaVisibility` cases (`.public`/`.isolated` grouped explicitly) so future visibility cases fail to compile instead of silently inheriting public-module behavior; behavior unchanged.
- Deduplicated the canonical-prefix construction in `canonicalMemberName(_:visibility:fileID:)` into a single `prefix` value instead of building the fileprivate/non-fileprivate result strings twice.
- Documented the comparison direction of `isEffectiveVisibility(_:atLeastAsWideAs:)` and the intentional fileprivate-without-file fallback in `effectiveVisibility(ofModule:)`. No `@unchecked Sendable` types in this file; no force unwraps, dead helpers, or catch-all switches.

### Bugs Fixed or Flagged
- **[Flagged]** `line 274` (`effectiveVisibility(ofModule:)`): a `.fileprivate` module node with `ownerFileID == nil` falls back to the parent module's effective visibility (as if public), whereas `isModuleVisible` rejects every viewer for the same node because the file guard fails. Only reachable for synthetic/malformed trees (`ModuleTreeBuilder` stores fileprivate-with-nil-file entries in public tables in its own flagged path, but real file-backed paths always carry a file ID). Left unchanged because choosing `.restrictedTo(id)` vs. false-visibility semantics is a cross-file policy decision; logged in `docs/CODE_HEALTH.md`.
- **[Flagged]** `line 303` (`isEffectiveVisibility(_:atLeastAsWideAs:)` `.restrictedToFile`/`.restrictedToFile` arm): the comparison checks only `cf == rf` and ignores both attached `moduleID`s, so a file-restricted declaration under one module subtree is considered at least as wide as an unrelated file-restricted scope in the same file. Currently latent because declarations in sibling subtrees cannot resolve each other's fileprivate names; left unchanged (behavior-affecting) and logged with a `cf == rf && isDescendant(rMod, of: cMod)` fix sketch in `docs/CODE_HEALTH.md`.

### Deferred for Step 2
- `EffectiveVisibility.restrictedToFile(fileID:moduleID:)` carries a `moduleID` payload that no consumer reads today (all pattern matches bind it as `_`); either honor it in `isEffectiveVisibility` or drop it from the public enum.
- `LilaOpenScope` exposes eight public forwarding computed properties over `bindings` (`openedAll`, `openedItems`, etc.); review in the broad visibility/API sweep whether callers can migrate to `bindings` directly so the mirrored surface cannot drift.

---

## `Sources/LilaCompiler/LilaModuleSystem/ModuleTypeResolution.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 18:37 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed the recursive `resolveType` switch by extracting its multi-step `.custom`, `.generic`, and `.associated` branches into private helpers (`resolveCustomType`, `resolveGenericType`, `resolveAssociatedType`), flattening the nested dotted associated-chain guard and shrinking the recursive `-Onone` stack frame.
- Deduplicated four copies of unqualified type-name lookup/canonicalization and three dotted-name resolutions into private `resolveUnqualifiedTypeName` / `resolveDottedTypeName` helpers, and merged the duplicated generic-type resolution previously split between `resolveType` and `resolveAliasTargetType` behind explicit `asType` / `ignoreValueLocals` lookup-mode flags so each caller's existing lookup semantics are preserved.
- Extracted behavioral typespec member resolution from the recursive `resolveTypespecExpr` into private `resolveBehavioralTypespecMembers`, and documented the two-pass associated-type name collection order and the pre-registration of all generic type-parameter names before constraint resolution.
- No `@unchecked Sendable` types, force unwraps, `fatalError`, `try?`, catch-all `default:` switches, or dead helpers remain in this file.

### Bugs Fixed or Flagged
- **[Flagged]** `line 438` (`resolveAliasTargetType`): generic alias targets resolve with value-tolerant lookup flags (`asType: false`, `ignoreValueLocals: false`) unlike `resolveType` (and unlike non-generic alias targets that fall through to `resolveType`). A local value binding sharing a name with a module-level type can stop lookup at `.localBinding` and skip canonicalization of the generic base, and dotted-path errors use value-kind diagnostics. Left unchanged because behavior is observable and generic aliases also target generic functions, so deciding whether type/function alias paths should split needs type-checker confirmation; logged in `docs/CODE_HEALTH.md`.
- No active bugs fixed; all changes are behavior-preserving refactors.

### Deferred for Step 2
- Clarify alias-target lookup semantics (type aliases vs generic function aliases) and decide whether `resolveAliasTargetType`'s generic branch should use `asType: true` / `ignoreValueLocals: true` or be split by alias kind; see the flagged `docs/CODE_HEALTH.md` entry.

---

## `Sources/LilaCompiler/LilaModuleSystem/ProgramSymbolIndex.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 18:42 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Rewrote `allPublicOrPrivateVisibilityEntries()` from a `compactMap` closure into an explicit capacity-reserved loop over `visibilityByCanonical`, then sorted the result by `canonicalName` so callers that validate entries in order and throw on the first violation produce deterministic diagnostics instead of dictionary-hash-order-dependent ones.
- Documented the non-obvious omission of `reexportedDecls` in the initializer: reexports only alias entries already registered by their source modules, so primary and fileprivate declaration tables are the complete canonical set. No `@unchecked Sendable` types, force unwraps, `fatalError`, `try?`, catch-all switches, or dead private helpers in this file.

### Bugs Fixed or Flagged
- **[Fixed]** `line 85` (`allPublicOrPrivateVisibilityEntries()`): the previous `visibilityByCanonical.compactMap` returned entries in nondeterministic `Dictionary` iteration order; in `LilaTypeChecker.verifyPublicSignatures` the first entry whose signature exposes a less-visible type throws, so multi-violation programs could report a different declaration across runs. Sorting by canonical name makes the first diagnostic stable.
- **[Flagged]** `line 85` (`allPublicOrPrivateVisibilityEntries()`): the predicate intentionally mirrors `verifyPublicSignatures` (`.public || .private` only), but its caller's `env.symbolIndex == nil` fallback still iterates `tree.declVisibilityMap` unsorted, so determinism is only guaranteed on the index path. Left the cross-file caller unchanged and logged the fallback for Step 2.

### Deferred for Step 2
- Sort the `tree.declVisibilityMap.compactMap` fallback in `Sources/LilaCompiler/LilaTypeChecker/EffectsAndAssignability.swift:verifyPublicSignatures` (or require a non-optional `env.symbolIndex`) so diagnostic ordering is deterministic even without the symbol index.
- Review `ProgramSymbolIndex`'s broad public surface for Step 2: `modulePathsByID` has no accessor or readers, `declaration(forCanonical:)` is only exercised by tests, `isStdlib`/`resolveAliasTarget`/`ownerModule`/`sourceName` have no in-repo callers, and `stdlibCanonicalNames`/`canonicalAliasTargets` duplicate fields already stored on `ResolvedProgram`/`LilaTypeEnv`; confirm external consumers before tightening or removing.

---

## `Sources/LilaCompiler/LilaModuleSystem.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 18:45 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Tightened `loadStandardLibraryParsedFiles` from internal to `private` after confirming it has no callers outside this file.
- Audited the rest of this 114-line coordinator file: no `@unchecked Sendable` types, force unwraps, `fatalError`, `try?`, catch-all switches, dead helpers, or duplicated control flow. Confirmed interactive prelude/turn tree handling and state mutation are safe because the tree is passed by value, so throwing paths cannot corrupt the caller's existing tree.

### Bugs Fixed or Flagged
- None found.

### Deferred for Step 2
- None

---

## `Sources/LilaCompiler/LilaParser/ExpressionParsers.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 18:55 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed `PostfixParser.parse` by extracting the multi-step bracket-indexing/slicing path into `parseBracketPostfix` and the generic-call/qualified-variant path into `parseGenericPostfix`, leaving the short call/member cases inline and shrinking the hot postfix parse frame.
- Rewrote `PostfixParser.extractDottedPath` as a small iterative loop (building reversed segments once) instead of recursive array concatenation, removing recursion and O(n²) path copies.
- Deduplicated the four near-identical prefix-unary parse/commit sequences (`not`, `bitNot`, `comptime`, `try`) plus `-`/`invocation`/`take`/`mut` through a single `UnaryParser.parseOperand` helper and a `switch` over the leading word.
- Deduplicated the repeated `hasExplicitRet ? retType : nil` expression in `parseClosureExpr` by computing `returnType` once.
- Tightened file-local helpers/types with zero external callers to `private`: `parseCapturePath`, `parseClosureExpr`, `AtomicParser`, `CallArgsParser`, `PostfixParser`, `UnaryParser`, `LeftAssociative`, `RangeParser`, and `ComparisonParser` (kept `CaptureListParser` internal because `StatementAndDeclParsers` uses it, and `ExpressionParser` public). No `@unchecked Sendable` types, force unwraps, `fatalError`, or catch-all switches over compiler enums in this file; the remaining `try?` uses are deliberate lookahead probes with unchanged fallback behavior.

### Bugs Fixed or Flagged
- **[Fixed]** `parseReflectCallArgs` (`PostfixParser`): the `reflect.<method> does not take labeled arguments` diagnostic was thrown with `at: input` after `CallArgsParser` had already consumed the call, pointing at the end of the argument list instead of the argument list start; captured `callStart` before parsing and used it for the error span (message unchanged).
- **[Flagged]** `PostfixParser.parseBracketPostfix` / `RangeParser.parse` (`rangeSlice` open-ended-range sentinel): `RangeParser` represents `x..]` with a synthetic `.rangeSlice(target: .int64(0), start: x, end: nil, isInclusive: true)`, and `parseBracketPostfix` rewrites any top-level `.rangeSlice(_, openStart, nil, true)` index expression to target the outer expression. A nested slice expression as an index (e.g. `arr[other[1..]]`) therefore parses as a slice of `arr` and silently drops `other`; only reachable for a slice used as an index (which type checking rejects), so left unchanged and logged. No active bugs beyond the diagnostic span fix.

### Deferred for Step 2
- Replace the overloaded `.rangeSlice` open-ended-range sentinel between `RangeParser` and `PostfixParser.parseBracketPostfix` with a parser-only marker (or parse open-ended bracket ranges directly in `parseBracketPostfix`) so nested bracket slices cannot be misattributed to the outer target.

---

## `Sources/LilaCompiler/LilaParser/LexiconAndPrimitives.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 19:10 EET
- **Verification:** `swift build` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Extracted `lineDocBody`, `blockDocBody`, and the nested `appendDoc` helper out of `LilaLexicon.scanStatementSeparatorsCapturingDoc`, removing duplicated doc-slice validation/append blocks.
- Deduplicated `StatementList.parse` separator/doc scanning into a private `consumeSeparators(_:capturingDoc:allowSameLineDoc:)` helper, unifying the capture/non-capture error paths.
- Extracted `@sideEffects(...)` and `@lifetime(...)` parsing from `AnnotationListParser.parse` into private `parseSideEffectsArguments`/`parseLifetimeArguments` helpers with a small `SideEffectArguments` struct, shrinking the main annotation parse frame.
- Decomposed `TypeAnnotation.parse` into `parseAnnotatedType`, `parsePointerModifiedType`, and `parseNamedType`, added shared `rejectFunctionTypePointerModifier`, and moved recursive `dottedCustomChain` to a static helper; tightened `TypeAnnotation.parseFunctionType` to `private`.
- Replaced the catch-all `default:` in `isDocumentableStatement` with an explicit exhaustive `LilaStmt` case list.
- Removed a redundant leading `Spaces` scan in the `parseDelimitedList` loop (spaces are already consumed before the empty check and after commas).
- Audited `@unchecked Sendable`: none in this file; `OperatorEntry` is an immutable `Sendable` value type.

### Bugs Fixed or Flagged
- **[Fixed]** `line 1339` (`TypeAnnotation.parsePointerModifiedType`): `mut @pure (Int) -> Int` and `link @pure (Int) -> Int` previously bypassed the explicit function-type rejection because the guard only checked for an immediate `(`, letting the annotated type fall through to pointee parsing; annotated function types are now recognized first and `mut`/`link` throw the same errors as their unannotated forms while `view @pure (...) -> R` remains valid.
- **[Fixed]** `line 816` (`TypeArgParser.parse`): replaced `try? NumericLiteral().parse(&probe)` (which swallowed malformed-literal diagnostics and reported the generic "expected a type or integer constant" error) with a propagating `try`, so malformed numeric generic arguments report the specific literal error; also switched to `LilaLexicon.isDigit` for the leading-digit check.
- **[Flagged]** `line 302`/`387`/`397`/`409` (`scanStatementSeparatorsCapturingDoc`/`lineDocBody`/`blockDocBody`/`cleanBlockDocComment`): doc-comment normalization drifts from `LilaLexer` (`///` bodies retain a leading space in the parser but the lexer strips one; block docs are heuristically cleaned here but returned raw by the lexer; non-`*` block lines return the original indented `line`). Left unchanged because the normalization contract is unspecified; logged in `docs/CODE_HEALTH.md`.
- **[Flagged]** `line 1214` (`TypeAnnotation.isFunctionTypeAfterParen`): the raw character paren-depth scan does not skip comments or string literal contents, so a parameter list such as `view (/* ) */ Int) -> Int` misdetects function-type vs parenthesized-pointer syntax; left unchanged because a correct fix needs comment/string-aware lookahead; logged.
- **[Flagged]** `line 941` (`isInlineBracedModuleHeader`): the probe allows line breaks between a visibility modifier and `module` (`includesLineBreaks: true`), whereas the consumer parser after visibility uses `Spaces()` with line breaks disabled, so `@strictness(...) public\nmodule m {` can be misclassified as an inline module header and fail with a different parse error; left unchanged (edge diagnostic behavior; logged).
- **[Flagged]** `line 499` (`parseFunctionBody`): internal wrapper has zero callers in `Sources/` or `Tests/`; left in place to avoid deleting a non-private symbol during Step 1 (logged as Step 2 cleanup).

### Deferred for Step 2
- Unify doc-comment normalization between `LilaLexer` and `LilaLexicon.scanStatementSeparatorsCapturingDoc`/`cleanBlockDocComment`.
- Make `TypeAnnotation.isFunctionTypeAfterParen` comment/string-aware (reuse `LilaLexicon` comment scanners).
- Tighten `isInlineBracedModuleHeader` newline policy to match the visibility/`ModuleDeclarationParser` parser (and decide whether visibility-to-`module` line breaks are legal).
- Remove or tighten dead internal wrapper `parseFunctionBody` after checking external/test consumers.
- Deduplicate numeric literal scanning between `NumericLiteral.parse` and `LilaLexer.scanNumericToken` (logged in `docs/CODE_HEALTH.md`).

---

## `Sources/LilaCompiler/LilaParser/LilaLexer.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 19:15 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Replaced the 12-arm inline single-character delimiter `switch` in `LilaLexer.tokenize` with a private `singleCharDelimiterKind(_:)` mapping and linear `continue` flow, and replaced the `cursor.first!` force unwrap with `while let ch = cursor.first`.
- Extracted doc-comment body parsing from `tokenize` into private `lineDocCommentBody(_:)` and `blockDocCommentBody(_:)` helpers (also removing the duplicate UTF-8 index computation in the block-doc branch), and routed newline/doc token emission through the existing `appendToken` helper instead of repeating token/span/leading-space bookkeeping.
- Decomposed `LilaLexer.scanNumericToken` by extracting `scanRadixNumericToken` and `scanFloatExponent` private helpers, flattening the nested `scanRadix` closure and shrinking the numeric-scanner stack frame with unchanged token/lexeme/error behavior.
- Made `LilaTokenStream.peek(_:)` offset clamping overflow-safe without forming `index + offset` before bounds comparisons; no `@unchecked Sendable` types in this file (all value types are genuinely `Sendable`).

### Bugs Fixed or Flagged
- **[Fixed]** `line 74` (`LilaTokenStream.peek(_:)`): `index + offset` was computed before clamping, so extreme positive/negative `offset` values could trap on integer overflow; bounds are now compared against `remaining`/`-index` first with identical results for all non-overflowing offsets.
- **[Flagged]** `line 284`/`line 299` (`lineDocCommentBody`/`blockDocCommentBody`): doc-comment normalization still drifts from parser capture (`LilaLexicon.scanStatementSeparatorsCapturingDoc`/`cleanBlockDocComment`) — the lexer strips one leading space from `///` bodies and returns raw `/** ... */` inner slices; already tracked in `docs/CODE_HEALTH.md`, left unchanged because the shared helper lives in `LexiconAndPrimitives.swift`.
- **[Flagged]** `line 387` (`scanNumericToken`): numeric literal scanning still duplicates `NumericLiteral.parse` rules (radix prefixes, underscores, exponent/trailing-identifier checks); already tracked in `docs/CODE_HEALTH.md`, left unchanged because deduplication requires a shared `LilaLexicon` scanner and cross-file edits.

### Deferred for Step 2
- Unify doc-comment normalization between `LilaLexer` and `LilaLexicon` parser doc capture via one shared helper.
- Consolidate numeric literal scanning into a shared `LilaLexicon` scanner used by both `LilaLexer.scanNumericToken` and `NumericLiteral.parse`.

---

## `Sources/LilaCompiler/LilaParser/StatementAndDeclParsers.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 19:32 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Extracted `parseAliasAfterAs` shared by module and selective-import `as` alias parsing, and `ForStatementParser.parseLoopMode` / `scalarRangeError` to unclutter the loop parser.
- Deduplicated object/union member parsing: added shared `parseAssociatedTypeBindingMember` and `parseOperatorDeclarationMember`, extracted object field/callable/deinit helpers and `parseUnionMethodMember`, and replaced the union member 3-tuple return with a private `UnionMemberDeclarations` struct.
- Split `StatementParser.parseCore` into cohesive private helpers (`parseAtPrefixedStatement`, `parseStrictnessDirectiveStatement`, `parseAnnotatedDeclarationStatement`, `parseIdentifierStatement`, `parseVisibilityPrefixedDeclaration`, `parseBareKeywordStatement`, `parseExpressionOrAssignment`, `makeAssignmentStatement`) plus shared optional-visibility and sealed-typespec helpers, shrinking the main dispatch frame and eliminating repeated visibility/sealed parsing.
- Replaced the catch-all `default:` in `isStatementWhereEligible` with an explicit exhaustive `LilaStmt` switch.
- Passed the computed `hasExplicitReturnType` flag instead of a hard-coded `true` in the closure branch of `FuncDeclarationParser.parse`.
- Tightened file-local parser/helper types and functions to `private` after verifying no cross-file callers (`ParamListParser` and `StatementParser` remain internal); confirmed there are no `@unchecked Sendable` types in this file.

### Bugs Fixed or Flagged
- **[Fixed]** `line 674` (`FuncDeclarationParser.parse`): the closure branch passed `hasExplicitReturnType: true` to `parseFunctionBodyWithFlag` while separately returning the computed `hasExplicitReturnType` flag; now passes the computed value. Current behavior is unchanged because `allowInferredReturnType: true` already permits expression bodies, but the stale literal could diverge from the return-type handling if the body guard changes.
- **[Flagged]** `line 602` (`StatementWhereDeclarationParser.parse`): the annotated branch checks only `public`/`private`/`fileprivate` for visibility rejection, so `@pure isolated fn ...` inside a statement `where` clause reports the generic unsupported-declaration syntax error instead of `LilaCompileError.whereDeclNotAllowed`, unlike the unannotated branch which rejects `isolated`. Left unchanged to preserve existing diagnostics.

### Deferred for Step 2
- None

---

## `Sources/LilaCompiler/LilaParser.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 19:37 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Extracted the shared parse + module-header validation + error-translation pipeline used by `parseLilaWithSpans` and `parseLila(source:fileName:)` into private `parseStatements` and `translateParserError` helpers, removing the duplicated do/catch chain while preserving the exact fallback index behavior (the inout `input` advances identically before error translation).
- Replaced the catch-all `default:` in `validateModuleHeaderPlacement`'s `LilaStmt` switch with an explicit exhaustive case list, documenting that `.documented` is already unwrapped once by the parser.
- Tightened `validateModuleHeaderPlacement` from internal to `private` after confirming zero callers outside this file.
- Audited Sendable/force-unwrap/try?/fatalError usage: no `@unchecked Sendable` types in this file, and `LilaParseError`/`LilaSyntaxError` are plain value types with no force unwraps or silent error swallowing.

### Bugs Fixed or Flagged
- **[Flagged]** `line 88` (`validateModuleHeaderPlacement`): the braceless-module placement error reports `LilaParseError` at the post-parse `input.startIndex` (typically trailing whitespace/end of file) rather than the offending `.moduleHeader` statement, because `LilaStmt.moduleHeader` carries no source position. Left unchanged because fixing the span requires threading per-statement positions from `StatementList`/the parser and changes diagnostics; logged in `docs/CODE_HEALTH.md`.

### Deferred for Step 2
- Deduplicate nested module-header/`@strictness` body validation currently repeated (and partly unreachable) across `BlockParser.parse`, `ModuleDeclarationParser.parse`, and `LilaParser.validateModuleHeaderPlacement` recursion, with divergent diagnostic wording/types; logged in `docs/CODE_HEALTH.md`.
- Track per-statement positions for module headers (e.g., in `StatementList` or `LilaStmt`) so placement diagnostics report the offending header's location instead of end-of-parse position.

---

## `Sources/LilaCompiler/LilaParser/TypespecAndGenericParsers.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 19:43 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Extracted `TypespecBodyParser`'s requirement branches into private helpers (`parseRequirementVisibility`, `parseUniqueRequirementName`, `parseAssociatedTypeRequirement`, `parseFieldRequirement`, `parseMethodRequirement`, `parseOperatorRequirement`), flattening the modifier chain into one switch and sharing duplicate-name rejection across associated types, fields, and methods.
- Unified the duplicated left-associative `|`/`&` typespec chains in `TypespecExprParser` behind a private `parseBinaryChain` helper while preserving exact `||`/`&&` diagnostics and multiline/line-break behavior.
- Replaced `contains` + `insert` duplicate checks in `GenericParamListParser`, `TypespecBodyParser`, and `TypespecExprParser` with single `Set.insert(...).inserted` checks; tightened file-local `TypespecRefParser` and `TypespecBodyParser` to `private` after verifying no cross-file callers. No `@unchecked Sendable` types in this file.

### Bugs Fixed or Flagged
- **[Flagged]** `line 270`/`line 300` (`TypespecBodyParser.parse`, now `parseMethodRequirement`/`parseOperatorRequirement`): body rejection probes only `Spaces(includesLineBreaks: false)` before `{`, so a body brace on the following line is left to the outer member loop and reports the generic "expected typespec requirement" error instead of "cannot have a body"; left unchanged to preserve diagnostics.
- **[Flagged]** `line 170` (`TypespecBodyParser.parse`): the modifier check accepts `public` on every requirement kind and silently discards it because `LilaTypespecMember` carries no visibility, while `private`/`fileprivate`/`isolated` are rejected; left unchanged as language-rule behavior.

### Deferred for Step 2
- None

---

## `Sources/LilaCompiler/LilaPointerChecker/PointerConversionAndCalls.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 19:58 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed the ~800-line `targetMode` switch in `checkPointerAwareCallArgumentsWithProvenance` into private per-mode helpers (`checkTakeSinglePointerArgument`, `checkTakeOptionalSinglePointerArgument`, `checkMutArgument`, `checkMultipleConstPtrArgument`, `checkLinkPtrArgument`, `checkSyncMutPtrArgument`, `checkLocalMutableViewArgument`, `checkViewOrValueArgument`) backed by small private structs (`CallArgEvaluationState`, `EvaluatedCallArg`, `CheckedCallArgument`), shrinking the `-Onone` parent frame.
- Deduplicated repeated argument-checking sequences: take-variable resolution, closure-captured move errors, immediate-newtype runtime erasure, argument conversion validation, sync-pointee/resource-boundary validation, unexpected-marker rejection, pointer-kind to source-kind mapping, and isolated-escape diagnostics (now via existing `DiagnosticBuilder.isolatedEscape`); replaced the force-unwrapped `preCheckedProvenances![i]` lookup with a bounds-checked read.
- Replaced all catch-all `default:` switches over `LilaExpr`/`LilaType` in the path/source/nominal lookup helpers with explicit exhaustive case lists.
- Replaced tuple arrays and local functions in `checkCallSiteBorrowExclusivity` with a private `EffectiveBorrowAccess` struct plus private helpers; removed unreachable overlap checks inside the disjoint-fields branches (the helper already guarantees `!overlaps`).
- Tightened zero-external-caller helpers (`isBorrowedValueType`, `paramAccessMode`, `checkPointerConversion`, `sourceKind`, `isSlotMutablePath`) to `private`; verified there are no `@unchecked Sendable` types, force unwraps, `fatalError`s, or catch-all switches remaining in this file.

### Bugs Fixed or Flagged
- **[Flagged]** `line 1105`/`line 1215` (`checkMultipleConstPtrArgument`/`checkLinkPtrArgument` `.take` branches): unlike `checkTakeSinglePointerArgument` (line ~910) and `ExpressionChecking.checkExpr` `.take`, the `take` call branches that convert a `single (const|mut) ptr` into `multiple const ptr`/`link` do not reject moving out of a struct-deinit field (`isInStructDeinit`/`structDeinitFieldScopeDepth`/`structDeinitFields`). Left unchanged because adding the guard is behavior-changing; logged as a suspected lifecycle hole.
- **[Flagged]** `line 1697`/`1730` (`checkCallSiteBorrowExclusivity`): `areDisjointFieldsOnSameVariable` includes `!a.overlaps(b)`, making the old inner `overlaps` checks unreachable dead code (removed). The disjoint-field `continue` still skips provenance-root overlap checks for same-root disjoint fields; likely intentional but subtle, so semantics left unchanged and logged for confirmation.
- **[Flagged]** `line 530`/`line 545` (`lookupCheckedStructReadOnly`/`lookupCheckedObjectReadOnly`): both are declared `throws` but never throw; this file and `PointerTransfersAndLifetimes.swift` wrap all calls in `try?`. Signature left unchanged because external callers would warn under a non-throwing signature; logged as debt.

### Deferred for Step 2
- Centralize mutable-global write-effect checks (docs `CODE_HEALTH.md` #7): `checkPointerAwareCallArgumentsWithProvenance` (line ~696) still performs its own depth-0 global binding check; extracting the shared helper requires coordinated edits in `StatementChecking.swift`/`LoweringBuilders.swift`.
- Remove the misleading `throws` from `lookupCheckedStructReadOnly`/`lookupCheckedObjectReadOnly` and drop `try?` in this file and `PointerTransfersAndLifetimes.swift`.
- Confirm and, if intended, add the struct-deinit field-move guard to the multiple-const/link `take` branches.
- Confirm whether same-root disjoint-field arguments should bypass provenance-root exclusivity checks in `checkCallSiteBorrowExclusivity`.

---

## `Sources/LilaCompiler/LilaPointerChecker/PointerTransfersAndLifetimes.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 20:12 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed the ~370-line `checkAndLowerPointerValueTransfer` into focused file-private helpers (`checkLocalPointerTransfer`, `checkExistingPointerTransfer`, `resolveSinglePointerTransfer`, `checkFreshPointerAllocation`, `checkNonPointerTargetValueTransfer`, `checkAndLowerUnannotatedPointerTransfer`) plus small shared predicates/checks (`localVariableMoveKey`, `requireAddressableViewBorrowSource`, `validateLinkPointerContext`, `validatePointerTarget`, `isMultipleMutOrSyncPointerType`, `isSelfOrParamAccessPath`), shrinking the recursive `-Onone` frame without changing diagnostics/order or the recursive newtype-erasure calls.
- Deduplicated repeated local-variable move tracking (4 sites), duplicated addressable-view guards, duplicated link-pointer isolation diagnostics, and repeated self/parameter path classification; preserved the recursive calls' omission of `allowLocalFieldStore`/`allowLocalReturn`.
- Replaced catch-all `default:` switches over `LilaPointerKind`, `LilaType`, `LilaExpr`, and `LilaStmt` in `checkExistingPointerTransfer`, `containsMutOrMultiplePtr`, `isImmortalExpr`, `pathTraversesMultipleMutOrLocalMultiple`, `syntacticRootVarKey`, and `stmtAlwaysExits` with explicit exhaustive cases; converted `provenanceForLocalCompositeConstruction`'s `LilaType` switch to `if case`/`else`.
- Removed `try?` from `lookupMemberFieldTypeReadOnly`: made the private helper `throws` and propagated through the already-throwing `verifyCopySourceFieldNotOwned` (callees never throw today, so behavior is unchanged).
- Tightened zero-external-caller helpers `containsMutOrMultiplePtr` (both overloads), `isMultipleMutOrSyncPointerType`, and `stmtAlwaysExits` to `private` after verifying no `Sources/` or `Tests/` callers. Confirmed there are no `@unchecked Sendable` types, force unwraps, `fatalError`s, `compactMap`s, or catch-all `default:` switches remaining in this file.

### Bugs Fixed or Flagged
- **[Flagged]** `line 153` (`checkAndLowerPointerValueTransfer`, second immediate-newtype-conversion recursive call; also `line 128`): the recursive calls omit `allowLocalFieldStore`/`allowLocalReturn`, so they reset to `false`. For pointer targets this is unreachable in the flag-dependent local-target branches (local targets return/throw before recursion), but the non-pointer-target recursion re-enters `checkNonPointerTargetValueTransfer`, where the reset flags can reject a permitted non-copyable local-field store or lifetime return after an immediate newtype conversion. Left unchanged because threading the flags may change accepted programs; logged in `docs/CODE_HEALTH.md`.

### Deferred for Step 2
- `isMutableBinding` on `checkAndLowerPointerValueTransfer` is never read (only forwarded to its recursive calls) and is passed at ~25 call sites across `LilaTypeChecker`; remove the parameter cross-file once the recursion/API is revisited.
- Consolidate `branchAlwaysExits`/`stmtAlwaysExits` with `PostCheckAudits.DefiniteReturnAudit` per `docs/CODE_HEALTH.md` #2 (cross-file; this file's switches are now exhaustive).
- Finish removing the misleading `throws`/`try?` on `lookupCheckedStructReadOnly`/`lookupCheckedObjectReadOnly` in `PointerConversionAndCalls.swift` (this file now propagates); already tracked in the `PointerConversionAndCalls.swift` Step 1 section.

---

## `Sources/LilaCompiler/LilaPointerChecker/PointerTypeValidation.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 20:34 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed the recursive `validatePointerType` entry point into focused `private` helpers (`validateTakePointerType`, `validatePointerTypeKind`, `validateGenericPointerType`, `validateCustomPointerType`, `validateSynchronizedTypeNotBareValue`, `validateLocalTypePosition`, `pointerTypePositionDescription`) to shrink its `-Onone` stack frame and deduplicate the repeated synchronized-object and local-type position checks shared by `.generic` and `.custom, .localComposite`.
- Decomposed `resolveNominalInfo` into `resolveCustomNominalInfo`/`resolveGenericNominalInfo` plus shared `nominalInfo`/`objectNominalInfo`/`structNominalInfo`/`unionNominalInfo`/`substitutedFieldTypes` helpers; removed the redundant `instantiated* ?? lookup*` prefixes in the custom branch because `lookupObject`/`lookupStruct`/`lookupUnion` already prefer instantiated entries.
- Factored the alias-following nominal-flags loop shared by `isLocalCompositeType`, `isIsolatedObjectType`, and `isSynchronizedObjectType` into `resolveNominalFlagsFollowingAliases` (preserving the existing `localComposite` unwrap only for `isLocalCompositeType`).
- Deduplicated provenance mode remapping (`TwoComponentProvenance.downgradedToRead`/`upgradedToExclusive`), non-constant generic-argument filtering (`nonConstantGenericArgs`), nominal-lookup child expansion (`nominalLookupChildTypes`), and recursive-union nominal field expansion (`expandNominalFieldsForUnionRecursion`).
- `NominalCycleWalker`: delegated the `env` initializer to the `source` initializer and moved the cycle `visited` set from stored walker state into a per-`search` local so reusing a walker cannot leak cycle state across searches.
- Replaced catch-all `default:` arms over `LilaType`, `ResolvedNominalInfo`, `BorrowCapability`, and `ParamAccessMode.expectedMarker` with explicit exhaustive cases preserving existing behavior (including the previously implicit skipped traversal cases).
- Tightened to `private` helpers with no external callers (`containsUnconditionalLocalType`, `isIdentityComparableLinkType`, `findResourceViolationForMultiplePtr`, `containsDisallowedIsolatedFieldPtr`, `isPointerFree`).
- Removed force-unwrapped `declTypeParams!` indexing in the generic-argument validation loop and replaced the inline string-closure interpolation in the borrow-position diagnostic with `pointerTypePositionDescription`.

### Bugs Fixed or Flagged
- **[Fixed]** `NominalCycleWalker.search` (original lines 362-425): the `visited` cycle set was stored on the walker, so calling `search` more than once on a reused walker would silently skip types visited by the previous call. State is now local to each `search`; all current callers construct a fresh walker per search, so behavior is unchanged.
- **[Flagged]** `isPointerFree` (original lines 1617-1626): non-array/fixedArray generic arguments are only traversed indirectly through resolved nominal `fieldTypes`; when `NominalCycleWalker` yields `.activeTypeParam` or `.none`, `children` omits `args`, so an unresolved generic application containing a pointer/non-copyable argument could be treated as copyable and pointer-free. Left unchanged because changing generic-argument handling may affect partially resolved/comptime generic cases; confirm intended semantics before fixing.
- **[Flagged]** Predicate walkers (`containsLocalType`, `containsMutableLocal`, `containsIsolatedObject`, `containsUnwrappedIsolatedObject`, `containsSyncPtr`, `containsSyncMutPtr`, `typeHasDeinit`, `isNonCopyable`, `containsDisallowedIsolatedFieldPtr`, `isPointerFree`) skip `.function`, `.associated`, and (in several cases) `.invocation`/`.threadHandle` children, while `containsLinkPtr` traverses function/invocation/threadHandle and `containsDisallowedIsolatedFieldPtr` traverses invocation/threadHandle but not function. Step 1 preserved these skips while making them explicit; review whether any nested resource can hide behind those type forms.

### Deferred for Step 2
- Broad cross-file consolidation of the many predicate-specific `NominalCycleWalker` traversals (also duplicated in `Sources/LilaCompiler/LilaTypespecChecker/TypespecCapabilities.swift` and `ReflectMetadata.swift`) into a shared child-traversal policy so skip rules cannot drift.
- Verify whether the nested `public` provenance/model types in this file (`VarKey`, `AccessPath`, `ProvenanceRoot`, `TwoComponentProvenance`, `ActiveBorrowLock`) are intended external API or can be tightened after checking non-compiler consumers.

---

## `Sources/LilaCompiler/LilaRuntime.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 20:36 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Added `@unchecked Sendable` safety comments directly above all five unchecked types in the file (`LilaReentrantMonitor`, `LilaThreadCoordinator`, `LilaREPLSession`, `LockedBox`, `StdinLineFeed`), documenting the lock/task-confinement invariant each relies on.
- `LilaReentrantMonitor.lock(for:)`: extracted duplicated acquire/reentrant-depth logic into `private func tryAcquireLocked(for:)` (must be called with `stateLock` held).
- `LilaThreadCoordinator`: extracted shared `takeCancelsLocked()` used by both `recordFatalError` and `cancelAllRemaining`; `recordFatalError` now drains the cancel map when snapshotting cancellations so closures are not retained/re-invoked after cancellation.
- `LilaRunner`: extracted `emitWarnings(_:)` to deduplicate the warning-emission loop in the three entry points.
- `LilaRunner.runInteractive`: extracted the snapshot/lower/sync/VM/rollback block into `private func executeInteractiveTurn(lowered:exprTypes:state:coordinator:)`, shrinking the nested `withValue` closure while preserving exact ordering (type env still advances only on success inside the task-local scope, and state rollback still runs on any throw).
- `LilaRunner.runAndCaptureOutputWithWarnings` (files and source overloads): deduplicated identical collector/runner setup into `private static func captureOutputAndWarnings(strictness:run:)`; each overload still calls its original `run(...)` entry point.
- Renamed `StdinLineFeed.nextLine` closure parameter `s` to `cursor` for clarity; no behavioral changes.

### Bugs Fixed or Flagged
- **[Flagged]** `line 377` (`LilaRunner.executeInteractiveTurn`, formerly `runInteractive` line 347): `(try? LilaVM.readRefStatic(ref)) ?? .void` silently swallows ref-read errors when formatting the REPL's printed last expression, printing an empty string instead of surfacing the runtime error. The same silent pattern exists in `Sources/LilaCompiler/LilaVM/VMIntrinsicsAndArithmetic.swift` lines 270, 708, 712. Left unchanged because `VMValue.format(in:readRef:)` takes a non-throwing closure; a proper fix is cross-file and changes error/output behavior for malformed refs.
- **[Flagged]** `line 210` (`LilaREPLSession`): marked `@unchecked Sendable` but has a public mutable `typeEnv` and mutable `vmState` with no internal synchronization; concurrent `runInteractive` calls on one session would race despite the `Sendable` conformance. Current in-repo callers serialize turns, so behavior was left unchanged; the new comment documents caller-serialized usage.
- *(No other obvious local bugs found in this file; monitor handoff/FIFO ordering, overflow-safe line cursor bounds, and thread-coordinator lock ordering were reviewed and are sound.)*

### Deferred for Step 2
- Make `VMValue.format(in:readRef:)` (and related ref traversal) error-propagating (throwing ref-read closure or explicit placeholder/error result) and remove the `(try? readRefStatic) ?? .void` fallbacks in both `LilaRuntime.swift` and `VMIntrinsicsAndArithmetic.swift`.
- Isolate or synchronize REPL session state (`LilaREPLSession` / `LilaVMReplState`) so `Sendable` conformance does not advertise unsupported concurrent access; expose a single serialized turn API and keep stored state non-public where possible.

---

## `Sources/LilaCompiler/LilaStdlibIntrinsics.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 20:37 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Added the mandatory `@unchecked Sendable` safety comment above `LilaRuntimeHost` (immutable `let` state after `init` + `@Sendable` callbacks).
- Decomposed the 100-line pure and 70-line effectful intrinsic dispatchers into cohesive private phase helpers (`executePureStringIntrinsic`, `executePureFloatConversionIntrinsic`, `executePureUnaryMathIntrinsic`, `executePureBinaryMathIntrinsic`, `executePureRngIntrinsic`, and console/filesystem/environment/time-and-random effectful helpers) to shrink debug `-Onone` stack frames; dispatch results and ordering are unchanged.
- Extracted shared `scalarsMatch` helper for the duplicated scalar-search loops in `strIndexOf`/`strLastIndexOf`; renamed `nScalars` to `needleScalars`.
- Replaced overflow-prone `clampedStart + nScalars.count > scalars.count` with `needleScalars.count > scalars.count - clampedStart`, used `Int(clamping:)` for the clamped start, and compared `Int64` indices/ranges against `Int64(count)` before narrowing conversions.
- Deduplicated the environment-name validation guard in `envSet`/`envUnset` via private `isValidEnvironmentName`.

### Bugs Fixed or Flagged
- **[Fixed]** `line 152` (`strIndexOf`): overflow-prone range check `clampedStart + nScalars.count > scalars.count` replaced with subtraction form; `Int64` range/index guards and `Int(clamping:)` avoid narrowing traps on non-64-bit platforms.
- **[Flagged]** `line 399` (`fsAppendText`): `defer { try? handle.close() }` silently discards close errors (which can carry delayed write failures), so the function can return `["ok", ""]` despite a failed close. Left unchanged because propagating close errors changes observable result behavior.
- **[Flagged]** `lines 476-495` (`envSet`/`envUnset`/`envSetCwd`): mutate process-global environment/cwd without serialization while `std.threads` allows concurrent runtime execution; left unchanged as a cross-cutting runtime contract decision.

### Deferred for Step 2
- Verify external library consumers before tightening the many `public` static intrinsic wrappers (and `ScalarValue`) on `LilaStdlibIntrinsics`, which have no in-repo callers outside this file apart from the VM's `executePureScalarIntrinsic`/`executeEffectfulScalarIntrinsic`/`ScalarValue` usage (out of scope for single-file visibility sweeps).

---

## `Sources/LilaCompiler/LilaStrictnessChecker.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 20:39 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Extracted the inline covering-effect closure in `checkRedundantSideEffects` into private static helper `coveringSideEffectParent(of:present:)`, shrinking the loop body and avoiding a per-iteration closure allocation; exhaustive switch over `LilaEffect` preserved.
- Extracted the nested missing-side-effects message builder from `checkCallableSideEffectStrictness` into private static helper `missingSideEffectsDetail(usedEffects:violatesPurity:)`, keeping diagnostic text byte-identical while caching `usedEffects.canonicalString` instead of formatting it twice and reducing the function's `-Onone` stack frame.
- Corrected two stale/misleading comments: the `handleVariableOverwrite` RHS-transfer comment now describes `r = other` consumption accurately (instead of implying `r = f(r)` is handled by that branch), and `reportOverwrittenUnexaminedResultIfNeeded`'s doc comment now states the helper itself removes the key from `unexaminedResults`.

### Bugs Fixed or Flagged
- **[Flagged]** `line 563` (`finalizeScopes` / `emitUnexaminedResultIfNeeded`): `reportedUnexaminedResults.remove(key)` runs before emitting, and `emitUnexaminedResultIfNeeded` immediately re-inserts the marker. This both re-emits an `[unexaminedResult]` error at scope exit after an early-exit report and leaves the marker set after finalization (suppressing a later binding at the same `(depth, name)`); combined with markers keyed by binding rather than value generation, a re-bound value after an overwrite report can also be silently skipped. Left unchanged because the proper fix requires generation IDs carried through `FlowState` snapshots (already tracked as CODE_HEALTH item 17).
- **[Flagged]** `line 28` (`LilaStrictnessTracker.trackedVariables` / `unexaminedResults` / `reportedUnexaminedResults`): mutable state collections are exposed as `public var`, and the public strictness surface includes unread members (`TrackedVariable.key`, `TrackedVariable.isResultType`, `appendExternalWarnings`, most severity statics). Left unchanged per Step 1 public-API scope; already tracked as CODE_HEALTH item 18, with the three mutable storage properties worth adding to that same Step 2 visibility review.

### Deferred for Step 2
- Result report marker keyed by `(scopeDepth, name)` instead of value generation (CODE_HEALTH item 17).
- Tighten/remove unused public strictness surface, including mutable public state collections (CODE_HEALTH item 18).

---

## `Sources/LilaCompiler/LilaTypeChecker/CallChecking.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 20:41 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed `checkCallWithResolvedTypeArgs` by extracting the `execute`/`__spawnUnchecked` branch, `__joinThread` branch, and scoped-symbol resolution loop into private helpers (`checkInvocationThreadIntrinsicCall`, `checkJoinThreadIntrinsicCall`, `resolveScopedCall`), plus shared thread-module guard and direct-violation recording (`requireStdThreadsModuleIntrinsic`, `recordThreadOperationViolation`). Deduplicated the repeated `threadsLaunch`/`threadsJoin` string checks behind `isThreadsOperation`.
- Refactored the buffer-intrinsic branches of `checkIntrinsicCall`: extracted shared `checkBufferIntrinsicArgument` (backed by private `BufferPointerAccess` enum and `CheckedBufferIntrinsicArg` struct) and `checkInt64IntrinsicArg`, plus `checkBufferSetIntrinsic` / `checkBufferAtIntrinsic`. Removed repeated explicit type-arg count, argument count, buffer-shape/mutability, and `Int64` argument guard chains while preserving exact diagnostics, pointer-access variants, and provenance behavior.
- Deduplicated generic type-argument validation and sync-borrow-helper checks in `specializeFunctionValue` and `checkGenericFunctionCallInternal` behind `validateGenericTypeArguments` and `syncBorrowHelperNames`.
- Deduplicated `Result` try-hint initial binding inference, argument-label validation, and non-method lifetime/provenance setup behind `initialTypeBindingsFromTryHint`, `checkArgumentLabels`, `nonMethodLifetimeSources`, and `applyNonMethodCallProvenance`.
- Decomposed `specializeAndEmitFunctionCall` into `validateAbstractComptimeInvocations`, `collectComptimeParamDescriptors`, and `instantiateMonomorphizedFunctionIfNeeded`; extracted `invocationMeta` fallback; replaced the force-unwrapped descriptor fingerprint map lookup with a guarded throw; reduced the recursive/debug frame size.
- Replaced catch-all `default:` arms over compiler enums: `validatePrintableTypeInner` now lists all remaining `LilaType` cases explicitly; `specializeFunctionValue`'s `callExpr` switch is a narrow `if case`; the buffer-shape check uses a narrow `if case`/`else if case` query instead of a `LilaType` switch.
- Cached the `eraseToRuntimeType(argType)` result once in `validatePrintableType`; removed redundant pre-`checkExprFull` `lastExprProvenance = .empty` resets in `__bufAt`/`__bufMutDup` (now covered by `checkExprFull`'s own reset).
- Tightened six internal static helpers with zero callers outside this file to `private`: `checkCallWithResolvedTypeArgs`, `isStdlibIntrinsicName`, `checkIntrinsicCall`, `checkResolvedFunctionSignatureCall`, `checkGenericFunctionCall`, `specializeAndEmitFunctionCall`.

### Bugs Fixed or Flagged
- **[Fixed]** `line 1634` (`specializeAndEmitFunctionCall` / new `instantiateMonomorphizedFunctionIfNeeded`): on a throw during monomorphized-body checking or emission (e.g. a `LilaCompileError` caught/retried by argument inference in the same `CheckContext`), the partially registered `instantiatedFunctions[monoName]` and `specializedInvocationParams`/`specializedCallerEffects`/`specializedCallerIsPure` entries were left behind, so a later retry could see the instantiation as complete and emit a call to a never-emitted monomorphized function. Added deferred rollback cleanup on incomplete instantiation.
- **[Fixed]** `line 1451` (`checkGenericFunctionCallInternal`): replaced `bindings[$0.name]!` force-unwrap with explicit guards that throw `cannotInferTypeArgument` / `comptimeArgumentRequired` if the Phase E binding invariant is ever violated.
- **[Fixed]** `line 1605` (`specializeAndEmitFunctionCall`): replaced `comptimeParamDescriptors[$0.name]!` force-unwrap with a guarded throw (`invalidComptimeParameter`) rather than crashing.
- **[Flagged]** `line 1183` (`checkResolvedFunctionSignatureCall`): the branch for signatures containing `comptime` parameters omits `checkLifetimeArgsNotMultipleMut` before computing call provenance, whereas both the non-comptime branch (`line 1163`) and the generic callee path (`line 1512`) perform it. A lifetime-derived result from a function that also has a `comptime` parameter could therefore miss the `sync mut ptr` multiple-borrow check. Left unchanged because enforcing it is a subtle behavior change; confirm intended rule.
- **[Flagged]** `line 1703` (`specializeAndEmitFunctionCall`): `let rawBody = sig.rawBody ?? []` (and `rawWhereDecls ?? []` at `line 1706`) silently treats a missing raw body as an empty function body during monomorphization. Current callers appear to specialize only body-bearing declarations, so left unchanged, but a malformed/forwarded signature would silently emit an empty monomorphized body instead of a diagnostic.

### Deferred for Step 2
- Confirm whether `checkResolvedFunctionSignatureCall`'s `comptime`-parameter branch should call `checkLifetimeArgsNotMultipleMut` (see Flagged bug) and add a targeted regression test if so.

---

## `Sources/LilaCompiler/LilaTypeChecker/ClosuresAndWhere.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 20:43 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed the ~520-line `checkClosureExpr` into cohesive `private` helpers (`resolveClosureParams`, `resolveClosureReturnType`, `checkClosureBody`) and moved the capture-lowering state into a small file-private `ClosureCaptureState` struct with per-spec handlers (`handleMoveVarCapture`, `handleAliasPathCapture`, `handleCopyPathCapture`), shrinking the `-Onone` frame and removing the three near-identical path-capture validate/append blocks (`validatePathCapture` / `applyPathCapture`, plus file-private `ValidatedPathCapture` / `ClosureBodyCheckResult`).
- Extracted the repeated resolveType → resolveSelfTypeIfValid → resolveAssociatedType → substituteType chain into `resolveClosureAnnotationType` (used by closure params/returns and eager statement-where helpers).
- Replaced cache-all `default:` switches for narrow queries in `isClosureArgExpr` and `extractCapturePathSegments` with `if case` chains; replaced the redundant `annotations.sideEffects ?? .none` fallback in closure-effect selection with `if let explicitEffects = annotations.sideEffects` (removing the duplicate `hasExplicitSideEffects` flag).
- Replaced the eager where-func `[LilaStmt]` staging array + `guard case .funcDecl ... else { continue }` with a file-private `EagerWhereFunc` struct and extracted `registerDeferredWhereClosure` / `checkEagerWhereFuncs` helpers; removed unused `_ = binding` in `resolvePendingStmtWhereDecl`.
- Tightened `checkCapturePathExpr` and `validateCopyableOrSharedCapture` to `private` after confirming zero callers outside this file.

### Bugs Fixed or Flagged
- **[Fixed]** `line 603` (`checkClosureExpr` where-clause scope cleanup): the `defer` popping the where scope was registered after `checkStatementListWithDeclarations(whereDecls, ...)`, so a throw while resolving the closure's `where` declarations leaked the pushed scope in the shared `program.env`. Registered the cleanup `defer` before the `if`/`pushScope` while preserving pop order (body scope pops before where scope).
- **[Fixed]** `line 1053` (`checkStmtWithWhere` saved-function restore): the `savedFunctions` restoration `defer` was registered after the eager-func pre-resolution/checking loop, so a throw in that loop left injected eager signatures in `env.scopes[scopeIdx].functions`. Moved defer registration before calling `checkEagerWhereFuncs` (still restored only after the inner statement and deferred-resolution pass, matching success-path lifetime).
- **[Fixed]** `line 1063` (`checkStmtWithWhere` `emittedStatementWhereStmts`): the prior emitted list was overwritten at `line 1064` and only restored at `line 1079`, so a throw from `checkStatement(innerStmt)` lost the prior contents. Added a `defer` that restores `priorEmitted + current` on both success and unwind.
- **[Flagged]** `line 894` (`checkStmtWithWhere` eager `closureDecl` path): eligible untyped-free/capture-free `closureDecl`s are converted directly to `.funcDecl` without running `checkClosureExpr`'s closure annotation validation (unsupported annotation names and `Globals` side effects), so an eager helper can bypass closure-specific annotation diagnostics that the deferred path rejects. Left unchanged because tightening it is a user-visible diagnostic/semantics decision that may need language-spec confirmation and test updates.

### Deferred for Step 2
- Dead state on `PendingStmtWhereDecl` in `Sources/LilaCompiler/LilaTypeChecker.swift`: `isUsedAsDirectCallArg`, `isUsedOutsideDirectCallArg`, and `expectedLocalType` are never read anywhere, and `resolvedStmt` is only written (never read), so these fields can be audited/removed across files.
- Catch-all `default:` arms over `LilaStmt` in `resolvePendingStmtWhereDecl` and `checkStmtWithWhere` intentionally reject unsupported statement kinds with an explicit `closureError`; converting them to exhaustive per-case rejection would be verbose with no behavioral gain.
- Internal name-mangling prefixes `__cap_`, `__stmt_closure_`, and `__stmt_where_` are still string literals (with `__cap_` also checked via `hasPrefix` when suppressing unused warnings); could be centralized as private constants if the scheme changes further.

---

## `Sources/LilaCompiler/LilaTypeChecker/ConstructorAndInferenceChecking.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 20:45 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Deduplicated the near-identical explicit-generic newtype-conversion branch in `checkGenericStructCall` and `checkGenericObjectCall` into private `tryCheckGenericNewtypeConversion`, documenting the speculative argument-check state rollback invariant.
- Deduplicated the three copies of the newtype-unwrap probe in `checkTypeCall` (struct/object/union branches) into private `tryNewtypeUnwrapConversion`; extracted the numeric type-call branch into private `checkNumericTypeCall`; replaced repeated force-unwrapped label reads (`args[0].label!`) with `if let` bindings.
- Deduplicated type-argument inference: extracted the repeated expected-hint expression into private `inferredArgumentHint` and the repeated check/preChecked/invMeta/unify sequence across Phases A, A2, and C into private `checkInferredArgument`.
- Removed the dead internal wrapper `inferTypeArguments` (zero callers repo-wide, including `Tests/`); tightened file-local-only helpers to `private` (`matchStructArgTypes`, `matchObjectArgTypes`, `collectNamedRefs`, `checkStructConstructor`, `checkObjectConstructor`, plus the new private helpers).
- Deduplicated the four near-identical struct/object constructor field-validation/lowering loops into private `checkAndLowerConstructorFieldArg`, and the two duplicate overlapping-access-path scans into private `validateNoConstructorArgPathOverlap`; simplified the local unlabeled object field loop to `objDef.fields.prefix(args.count)` and missing-field checks to `where` loops. Error messages and check ordering are unchanged.

### Bugs Fixed or Flagged
- **[Flagged]** `lines 186-191` in proposed (`tryCheckGenericNewtypeConversion`, originally `checkGenericStructCall` lines 23-51 / `checkGenericObjectCall` lines 117-145): the speculative argument check only snapshots/restores `ctx.flow.movedVariables`, unlike `checkTypeCall`'s struct/object newtype probes which also snapshot/restore `ctx.program.strictness`. When an explicitly-typed generic conversion (`Box<Int>(arg)`) is not a newtype descendant, strictness tracking side effects (reads/mutations/warnings) from the failed probe are not rolled back before normal inference re-checks the same argument. Left unchanged because fixing may change observable strictness/warning behavior; now centralized in one helper so adding the `savedStrictness` snapshot/restore is a two-line follow-up.
- **[Flagged]** `lines 633-646` in proposed (`checkTypeCall` generic-alias union branch, originally lines 571-584): unlike the custom-union/struct/object newtype paths, this branch passes `args[0].expr` directly to `checkExpr`, dropping `.take` wrapping and skipping `.mut` marker rejection, `selfRef` escape validation, and isolation-origin escape checks (`checkExprFull`'s isolation result is discarded). Also it ignores the argument's type when not a newtype descendant and reports `undefinedType`. Left unchanged because fixing changes accepted/rejected programs and diagnostics for generic union type aliases.
- *(No other bugs found; no ambiguous unchecked indexing/overflow paths introduced.)*

### Deferred for Step 2
- Unify the generic-alias union conversion branch with the shared newtype-conversion/unwrap policy once its intended marker/escape semantics are confirmed (ties to the flagged bug above).
- Consider whether conversion type calls (`Int(x)`, `String(x)`, etc.) should reject `.mut` markers consistently with newtype conversions; behavior left unchanged in Step 1.

---

## `Sources/LilaCompiler/LilaTypeChecker/Diagnostics.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 20:47 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- None (file already clean; `proposed.swift` is byte-identical to the source file).

### Bugs Fixed or Flagged
- **[Flagged]** `line 524` (`DiagnosticBuilder.selfCannotEscape(selfMode:)`): the public builder takes an optional `LilaSelfMode?` but renders `'init'` only for `.initializing` and `'deinit'` for everything else, including `nil`, `.readOnly`, and `.mutating`. All in-repo callers guard `selfMode == .initializing || selfMode == .deinitializing` before calling it, so this is a latent API footgun rather than an active misdiagnosis; left unchanged to avoid changing a public signature across nine other files.
- Reviewed the full `LilaCompileError.description` switch: all cases are explicit (no `default:`), all produce `compile error:` strings, and the giant dispatcher is a flat one-line-per-case switch (not recursive, not a multi-step branch), so it was left intact to avoid churn.

### Deferred for Step 2
- Consider tightening `DiagnosticBuilder.selfCannotEscape` to accept a non-optional `LilaSelfMode` and/or an explicit init/deinit enum (or an `@preconcurrency`-style precondition comment) while updating callers; verify external library consumers before altering this public API.

---

## `Sources/LilaCompiler/LilaTypeChecker/EffectsAndAssignability.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 20:49 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed the ~200-line `verifyPublicSignatures` static function into a file-private `PublicSignatureVisibilityChecker` struct with focused per-declaration helpers (`checkFunction`, `checkStruct`, `checkUnion`, `checkObject`, `checkNewtype`, `checkTypespec`, `checkGenericAlias`, `checkGenericFunctionAlias`) and small recursive type/typespec helpers; `verifyPublicSignatures` is now a thin wrapper. This shrinks the declaration-dispatch frame and separates sibling declaration branches while preserving check order and messages.
- Made the `LilaType` switch in `PublicSignatureVisibilityChecker.checkType` exhaustive (replacing `default:` with explicit leaf/container cases) and likewise removed the catch-all `default:` arms from `typeMentionsAny` and `containsSynchronizedObject`, listing all leaf and skipped `LilaType` cases explicitly.
- Extracted the duplicated member-signature traversal in `validateObjectWhereVisibilityAndInitRules` and `validateIsolatedObjectLinkRules` into a shared private `forEachRestrictedObjectMemberSignature` helper (same traversal/error ordering, including public-field-before-implicit-init checks).
- Deduplicated the isolated-vs-synchronized object error/kind selection with a private `restrictedObjectCompileError` helper and hoisted `kindName` out of the public-let field loop in `validateRestrictedObjectPublicLetFields`.
- Replaced `pk == .multiple(isMutable: true)` with the existing named predicate `pk.isLink` in `validateLifetimeAnnotation`; small local renames (`a`/`m`/`p`/`t` → descriptive names) in rewritten helpers.

### Bugs Fixed or Flagged
- **[Fixed]** `line 122` (`verifyPublicSignatures` fallback visibility entries): The `env.symbolIndex == nil` fallback previously iterated `tree.declVisibilityMap` in dictionary hash order while throwing on the first offending declaration, making `publicSignatureExposesLessVisibleType` diagnostics nondeterministic when multiple violations exist. The fallback now filters/maps explicitly and sorts by canonical name, matching the sorted `ProgramSymbolIndex` path.
- *(No other bugs fixed or flagged.)*

### Deferred for Step 2
- None

---

## `Sources/LilaCompiler/LilaTypeChecker/ExpressionChecking.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 20:50 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed the ~950-line `checkExprFullInner` switch into a compact dispatcher plus `private` per-branch helpers (`checkIntLiteralExpr`, `checkFloatLiteralExpr`, `checkVariableExpr`, `checkFunctionRefExpr`, `checkCallValueExpr`, `checkSelfRefExpr`, `checkUnaryExpr`, `checkQualifiedVariantExpr`, `checkVariantCandidatesExpr`, `checkSubscriptAccessExpr`, `checkIntrinsicCallExpr`, `checkTakeExpr`, `checkTryExpr`) to shrink Linux `-Onone` stack frames.
- Decomposed `checkBinaryExpr` into a dispatcher plus `private` operator helpers (`checkArithmeticBinaryExpr`, `checkDivideBinaryExpr`, `checkIntegerDivModBinaryExpr`, `checkBitwiseBinaryExpr`, `checkConcatBinaryExpr`, `checkEqualityBinaryExpr`, `checkComparisonBinaryExpr`, `checkLogicalBinaryExpr`).
- Deduplicated repeated patterns: custom unary/binary operator resolution wrappers (`resolveCustomUnaryExpr`/`resolveCustomBinaryExpr`), Bool-or-abstract-Bool checks (`isBoolOrAbstractBool`), integer literal range parsing (`parseSignedIntLiteral`/`parseUnsignedIntLiteral`), function-value signature construction (`functionValueType`), Optional-take-place checks in `.take`, and union variant construction in `checkVariantCandidatesExpr`.
- Flattened `checkFloatLiteralExpr`; replaced `switch` defaults with `if case` chains in `checkQualifiedVariantExpr`/`checkVariantCandidatesExpr`/`checkBitwiseBinaryExpr`; replaced manual do/catch context restore in `checkLogicalBinaryExpr` with `defer`; fixed stale `.callValue` comment.
- Tightened file-local helpers to `private` after verifying no external callers: `isNumericOrAbstractNumeric`, `isFloatOrAbstractFloat`, `isSignedNumericOrAbstract`, `checkExprFullInner`, `checkBinaryExpr`.

### Bugs Fixed or Flagged
- **[Fixed]** `proposed.swift` line 794 (`checkSelfRefExpr`, original line 475): replaced `try? lookupCheckedObject(...)` with `try` so readiness/validation errors during isolated-origin lookup are propagated instead of silently swallowed.
- **[Fixed]** `proposed.swift` line 664 (`checkVariableExpr`, original line 368): replaced `bindings[$0.name]!` force-unwrap in the generic function-value path with a throwing guard (`typeMismatch`), avoiding a crash inside a throwing function on malformed binding maps.
- **[Fixed]** `proposed.swift` line 196 (`checkExprFullInner`): reset `ctx.lastExprDerivedThroughLink = false` at the start of each expression check alongside the other per-expression flags, preventing a stale `true` from an earlier expression from leaking into a later check that does not set the flag.
- **[Fixed]** `proposed.swift` lines 1068-1130 (`checkIntrinsicCallExpr`/`requireIntrinsicTypeArg`, original lines 784-830): replaced nine unchecked `typeArgs[0]` subscripts with a bounds-checked helper that throws `LilaCompileError.invalidControlFlow` instead of trapping on a malformed intrinsic AST.
- **[Flagged]** `proposed.swift` line 771 (`checkSelfRefExpr`, original lines 452-455): the closure-captured `self` early path marks the synthesized binding read and returns `.variable(synName)` directly, bypassing the moved-variable, borrow-lock, effect, provenance, and `lastExprDerivedThroughLink` updates performed by `checkVariableExpr`. Left unchanged because fixing it could alter closure capture semantics/diagnostics.
- **[Flagged]** `proposed.swift` line 1133 (`checkTakeExpr`, original lines 875-952): the direct-variable `take` path bypasses pending statement-`where` declaration resolution, `checkWhereCaptureAllowed`, and `markVariableRead` that `checkVariableExpr` performs, and its purity handling differs from `checkOptionalTake` (which marks `violatesPurity`/rejects pure take). Left unchanged pending a semantics review.
- **[Flagged]** `proposed.swift` line 1274 (`checkTryExpr`, original line 1071): `recordVariableEscape(inner, type: actualE, ...)` passes the `Result` error type `actualE` rather than the operand's value/`Result` type; likely a copy/paste typo, but left unchanged because escape semantics for `try` need review.

### Deferred for Step 2
- None.

---

## `Sources/LilaCompiler/LilaTypeChecker/GenericMonomorphization.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 20:53 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Split the ~1,040-line `ensureTypeReady` monomorphizer into focused private helpers: `ensureGenericTypeReady`, `verifyAbstractGenericArguments`, `monomorphizeStruct` + `lowerMonomorphizedStructDeinit`, `monomorphizeUnion` + `validateMonomorphizedUnionVariants` + `lowerMonomorphizedUnionMembers`/methods/operators, and `monomorphizeObject` + object member/field/default/init/deinit/method/operator lowering helpers. This removes the huge recursive checker frame and separates sibling monomorphization branches.
- Replaced large tuple returns from monomorphization/invocation helpers with small private result structs (`MonomorphizedUnionMembers`, `MonomorphizedObjectMembers`, `ResolvedInvocationCall`, `ResolvedInvocationArguments`).
- Extracted shared helpers for repeated scope truncation + object-`where` scope restoration (`withScopedWhereOwners`), type-argument map construction (`typeSubstitutionMap`), struct-field/union-variant/associated-type substitution (`substituteStructFields`, `substituteUnionVariants`, `substituteAssociatedTypes`, `isVoidResultType`), method/operator substitution (`substituteMonomorphizedMethod`, `substituteMonomorphizedOperator`, `substituteMonomorphizedInit`, `substituteMonomorphizedDeinit`), erased parameter mapping (`eraseParamTypes`), and skip-list computation (`skippedCopyMethodsForContainer`, `shouldSkipBuiltInUnionMethod`).
- Deduplicated the two identical generic invocation paths in `checkInvocationExpr` into `resolveGenericInvocationCall`, and moved the non-generic argument precheck/provenance loop into `checkNonGenericInvocationArguments`.
- Removed head-of-function guard force unwrap `sigMatch!` in `checkInvocationExpr` via optional binding, and replaced the generic-call expression fallback with an explicit `LilaCompileError.invalidInvocation` if the helper contract is ever violated.
- Replaced catch-all `default:` switches over compiler/value enums with exhaustive switches or `if case`/`guard case`: `ensureTypeReady` (`LilaType`), `typeParamAllowsVoid` (`LilaType`, both nested switches), `integerConstant` (`LilaType`), `verifyGenericArg` (`LilaConstValue`), `registerComptimeFunctions`, `lookupCheckedStruct`/`lookupCheckedObject`/`lookupCheckedUnionInfo` type dispatch, and `unwrapTakesForDeferredEval`.
- Hoisted loop-invariant `builtInSyncContainers` out of the per-type-parameter loop in `verifyTypeArgsAgainstParams`, hoisted field-loop invariants in object field lowering, and simplified the redundant `Optional` method-filter arms in `shouldSkipBuiltInUnionMethod`.
- Made deterministic the dictionary iteration used to build substituted associated-type maps and abstract object/union method signature maps (`sorted(by:)`), and restored `allowLinkInCurrentTypeDecl` with `defer` in union variant validation.
- Tightened `verifyGenericArg`, `unwrapTakesForDeferredEval`, and `pointerAccessString` to `private` (verified zero callers outside this file, including `Tests/`).
- Confirmed there are no `@unchecked Sendable` types in this file; added concise invariant comments on the new result carriers/scope-restore helper and preserved the `.localComposite` no-recurse behavior comment.

### Bugs Fixed or Flagged
- **[Fixed]** `line 379-402` (`ensureTypeReady` union branch; now `validateMonomorphizedUnionVariants`): `savedAllowLinkUnion` was restored only on the normal path (manual assignment after the variant-field loop), so `validatePointerType`, `containsSyncPtr`, or `ensureTypeReady` throwing during variant validation left `ctx.callable.allowLinkInCurrentTypeDecl` mutated. Restoration now uses `defer`.
- **[Fixed]** `line 1702-1712` / `1808-1818` (`checkInvocationExpr`): both generic call branches had a catch-all `default:` that silently discarded all lowered arguments and fell back to `sig.canonicalName`. The helper contract only returns `.call`/`.genericCall`, so the new shared `resolveGenericInvocationCall` throws `LilaCompileError.invalidInvocation` instead of swallowing malformed/unexpected state.
- **[Fixed]** `line 1651` (`checkInvocationExpr`): replaced `gfaMatch?.targetFunction ?? sigMatch!` (force unwrap after a non-nil guard) with `guard let sig = gfaMatch?.targetFunction ?? sigMatch else { ... }`.
- **[Flagged]** `line 268-303` vs `line 1500-1527` (`shouldSkipBuiltInUnionMethod` vs abstract `lookupCheckedUnionInfo` filtering): concrete built-in union filtering includes `containsLinkPtr` in `tRestricted`/`eRestricted`, skips all methods when any argument is comptime-only (`skipAllBuiltInMethods`), and skips non-Optional/Result built-in methods for non-copyable arguments; abstract lookup omits those restrictions. Left unchanged because unifying changes abstract vs concrete type-checking behavior and needs a semantic decision.
- **[Flagged]** `line 1376-1384`, `line 1412`, `line 1449`, `line 1451-1452`, `line 1529`, `line 1546`, `line 1559-1571` (abstract generic nominal lookups): abstract `lookupCheckedStruct`/`lookupCheckedObject`/`lookupCheckedUnionInfo` drift from concrete monomorphization: object `associatedTypes`, field default expressions, `initializer`/`deinitDecl`, and struct `deinitBody` are not substituted for abstract type params; union/object parameter metadata (`isMutable`, `isComptime`) is dropped in some abstract rebuilds; abstract struct/union `Checked*Def` constructions omit `isIsolatedWhereType` (defaults false). Left unchanged to keep behavior-preserving scope.
- **[Flagged]** `line 70-72` (`ensureTypeReady`): `.localComposite` fell through the previous `default: return`, so its inner type is not checked for monomorphization even though `collectObjectWhereOwners` and `LilaType.forEachChild` traverse into it. Preserved behavior and documented with a comment; decide intended recursion in Step 2.

### Deferred for Step 2
- Unify concrete and abstract built-in union method filtering (`shouldSkipBuiltInUnionMethod` vs inline logic in `lookupCheckedUnionInfo`) after deciding intended link/comptime-only/non-copyable semantics.
- Align abstract nominal lookups with concrete monomorphization for substituted associated types, field default expressions, initializer/deinit/deinit-body substitution, parameter metadata (`isMutable`/`isComptime`), and `isIsolatedWhereType`.
- Decide whether `ensureTypeReady` should recurse into `.localComposite` inner types (currently intentionally preserves prior `default: return` behavior).
- Consider converting the remaining diagnostics-only `default:` over `LilaExpr` in `checkInvocationExpr`'s invocation-target switch into explicit grouped cases if the project wants zero `default:` switches on expression enums.

---

## `Sources/LilaCompiler/LilaTypeChecker/LoweringBuilders.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 20:54 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Simplified abstract custom-operator lookup in `OperatorRewriter.resolveUnary` / `resolveBinary` to use `first(where:)` instead of nested optional/loop matching; also removed force-unwraps of `op.unaryOp` / `op.binaryOp` in these throwing paths, replacing them with explicit `LilaCompileError.invalidOperatorOperands` throws (current callers only pass matching unary/binary symbols, so this is defensive only).
- Deduplicated the read-only bracket-slice diagnostics in `RangeAndLoopDesugarer.desugarSubscriptAssignment` behind a local `isReadOnlyBracketSliceIndex(_:ctx:)` predicate.
- Reused `displayBaseType` for the repeated `unwrapPointerPointee` + `.localComposite` peeling in `desugarRangeSlice` and `desugarForEachLoop`.
- Decomposed the ~370-line `desugarForEachLoop` into a small dispatch function plus cohesive private helpers: `desugarRangeForEachLoop`, `desugarIteratorForEachLoopIfApplicable`, and `desugarStructuralCollectionForEachLoop` (improves Linux `-Onone` stack-frame hygiene by keeping range/iterator/structural branch locals in separate frames).
- Replaced manual `do/catch { ctx.popScope(); throw error }` cleanup and repeated `popScope()` calls with `defer { ctx.popScope() }` in the range, structural-collection, and iterator lowering paths, and flattened resulting `let` tuple destructuring; in `desugarIteratorForEachLoop`, removed the redundant `outerScopeIdx: Int?` sentinel in favor of a `pushedIteratorScope` flag with `defer` cleanup.
- Extracted shared private helpers `checkGlobalWriteAccess(for:ctx:)` (used by both `for mut` structural loops and mutable iterator place loops) and `escalatingProvenanceRoots(_:to:)`; moved the nested `canBorrowInPlace` recursive local function to a private static helper using `if case` instead of a catch-all `default:` switch.
- Replaced immediate-invocation closures used for `elemMethodName` / `elemProvenance` in the structural collection loop with direct `switch`/`if` assignments.

### Bugs Fixed or Flagged
- **[Fixed]** `line 128, 177` (`OperatorRewriter.resolveUnary` / `resolveBinary`): removed force-unwraps of `op.unaryOp` / `op.binaryOp` inside throwing functions; now throws `LilaCompileError.invalidOperatorOperands` with an explicit "no unary/binary form" diagnostic if an unexpected operator symbol reaches abstract operator lowering. No reachable behavior change for current callers.
- **[Flagged]** None.

### Deferred for Step 2
- None (the new helpers are all file-private; broader cross-file centralization of mutable-global write effect checks remains tracked under existing `docs/CODE_HEALTH.md` item #7).

---

## `Sources/LilaCompiler/LilaTypeChecker/MemberAndOperatorChecking.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 20:57 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed `checkMemberAccessExpr`: extracted captured-path substitution (`checkCapturedMemberPath`) and `self`-member lookup (`checkSelfMemberAccess`) into private helpers; replaced manual save/restore of `isCheckingMemberAccessBase` with a scoped `defer`; consolidated duplicated abstract/struct/object field result construction into a local `buildMemberResult` helper; cached the duplicate `containsLinkPtr` call in the `self` object-field path.
- Decomposed giant `checkMethodCallExpr` for Linux `-Onone` stack-frame hygiene by extracting its five large branches into private helpers: `checkWithSliceMethodCall`, `checkAbstractTypeMethodCall`, `checkConcreteObjectMethodCall`, `checkOptionalOrResultSpecialMethodCall`, and `checkUnionOwnMethodCall`. The main function is now a compact dispatcher.
- Deduplicated the Optional/Result special-method path and union-method dispatch to share one `lookupCheckedUnionInfo` result instead of calling it twice; reused the already-computed `methodKey`/`unionMethodKey` for sync-call-graph registration instead of rebuilding the same string; removed a redundant `_ = objDef` binding in the final object lookup.
- Deduplicated the three near-identical array-literal element-check loops (FixedArray, explicit Array, inferred Array) into `checkArrayLiteralElement` preserving container/context diagnostics and seed pre-checking behavior.
- Decomposed `checkReflectCall`: promoted nested reflection target-resolution helpers to private static helpers and extracted the three large method-group switch arms into `checkReflectTypePropertyCall`, `checkReflectFunctionPropertyCall`, and `checkReflectAnnotationCall`; collapsed four duplicated extra-argument checks in the annotations path into one local helper; removed the `rawTargetType!` force unwrap in the function-property error path.

### Bugs Fixed or Flagged
- **[Fixed]** `line 338` (`checkMethodCallExpr` `withSlice`/`withMutSlice` branch, now `checkWithSliceMethodCall`): the iterated-path check guarded on `if isMut` but passed hardcoded `isMutating: false` to `DiagnosticBuilder.cannotMutateWhileIterating`, so `withMutSlice` diagnostics omitted "mutating method". Now passes `isMutating: isMut`.
- **[Fixed]** `line 366` (`checkMethodCallExpr` `withSlice`/`withMutSlice` branch, now `checkWithSliceMethodCall`): `ctx.isCheckingLocalClosureArg` was restored only after a successful `checkExprFull` of the callback; a thrown callback check left the flag stuck at `true` for subsequent checking (e.g., REPL/recovery paths). Now restored with `defer`.
- **[Flagged]** `lines 255-257, 749-754` (`checkMethodCallExpr`): several `try?` probes (`lookupCheckedObject`, `functionFieldType`, `lookupCheckedStruct`, `lookupCheckedUnionInfo`) intentionally/silently discard lookup errors. Replacing them with `try` could change which diagnostic wins for malformed generic instantiation, so left unchanged for Step 2/audit.
- **[Flagged]** `lines 1114, 1155, 1238` (`checkReflectCall` inner `retType` switches, now in `checkReflectTypePropertyCall`/`checkReflectFunctionPropertyCall`/`checkReflectAnnotationCall`): inner `default: retType = .void` arms are unreachable because the outer switch already filters method names, but would silently mistype if the method-name lists drift. Left unchanged; ideally solved by a shared `ReflectMethod` descriptor enum in Step 2.

### Deferred for Step 2
- The post-borrow/lifetime/provenance/final-lowering tail remains duplicated across `checkAbstractTypeMethodCall`, `checkConcreteObjectMethodCall`, and `checkUnionOwnMethodCall` (with intentional mutability/exclusivity differences). Consider consolidating behind an explicit receiver-mutability/exclusivity parameter once the union read-only and object sync rules are audited together.
- Reflection method dispatch is still string-keyed and duplicated across the type checker (`checkReflectCall` plus inner return-type switches), `LoweredASTBuilder`, and `LilaIRLowerer` (related to existing CODE_HEALTH #13 and the Lowered AST Builder "Intrinsic/reflect name → `LilaType` tables" entry); a shared descriptor table/enum would remove dead `default` arms and list-drift risk.

---

## `Sources/LilaCompiler/LilaTypeChecker/PatternMatchingAndUnions.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 20:59 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Replaced catch-all `default:` switches over compiler enums with explicit handling: `resolveUnionReference` alias matching (`LilaType`), `resolveUnqualifiedVariant`/`checkUnionVariantConstruction` union-name matching via shared `nominalBaseName(of:)`, `checkMatchStatement` `seenCatchAllResultArm` (`LilaPattern` exhaustive), and `containsFunctionType` (`LilaType` exhaustive, preserving `.associated` behavior with a comment).
- Decomposed `checkUnionVariantConstruction` into small private helpers: `effectiveExpectedUnionType`, `constructVoidResultOkIfApplicable` (Result Void-`Ok` special case), `constructMonomorphicUnionVariant`, `constructGenericUnionVariant`, `checkUnionConstructionIsolation`, and `validateVariantArgPaths`.
- Deduplicated the two identical overlapping-path validation loops in union variant construction into `validateVariantArgPaths`, using a file-private `VariantArgPath` struct instead of repeated nested tuples.
- Decomposed `prepareMatchArmBindings`: extracted `validateMutablePatternBindings` and `installMatchArmBindings` (keeps lock registration ordering intact).
- Extracted `checkMatchGuardExpr` from `checkMatchStatement`, using `defer` to restore `readOnlyConditionContext` on all exits.
- Extracted `irrefutableDefaultMatrix` in the usefulness checker to remove three duplicated `matrix.compactMap` blocks; flattened union/bool wildcard branches with early returns.
- Removed a redundant `try? lookupCheckedUnionInfo` probe in `missingMatchPatterns` (see Bugs Fixed).
- Flattened `matchVariantArguments` labelled/unlabelled branching with an early `guard`.
- Tightened internal-only helpers to `private static` after verifying zero external callers in `Sources/` and `Tests/` (targeted functions only, not a broad access-control sweep): `matchVariantArguments`, `checkUnionVariantArg` (already private), `prepareMatchArmBindings`, `verifyPatternQualifier`, `checkPattern`, `isIrrefutable`, `isPatternUseful`, `specializeMatrixForLiteral`, `specializeMatrix`, `missingMatchPatterns`, `containsFunctionType(_:env:visited:)`, `containsSelfType`, `patternDescription`, plus all new helpers.
- Confirmed no `@unchecked Sendable` types in this file.

### Bugs Fixed or Flagged
- **[Fixed]** `line 382` (`checkUnionVariantConstruction`): replaced forced unwrap `bindings[$0.name]!` with `guard let bound = bindings[tp.name] else { throw LilaCompileError.cannotInferTypeArgument(param: tp.name, target: unionDef.name) }`.
- **[Fixed]** `line 1171` (`missingMatchPatterns`): removed `(try? lookupCheckedUnionInfo(for: field.type, ctx: &ctx)) != nil` that silently swallowed type-resolution errors and masked them as `"_"`. The redundant probe is gone; union lookup errors now propagate through the existing throwing `isPatternUseful`/`missingMatchPatterns` calls, while non-union fields still display `"_"`.
- **[Fixed]** `lines 766-771` (`checkMatchStatement`): `extraFirstArmCleanup` could fire for arm 0 after `prepareMatchArmBindings` threw before `extraFirstArmSetup` ran. Cleanup is now gated on `didRunFirstArmSetup` after setup completes (the current `LoweringBuilders` closure self-guards via `pushedIterPath`, so no diagnostic change today; future callers no longer risk unbalanced cleanup).
- **[Flagged]** `lines 317-318` vs `lines 385-386` (`checkUnionVariantConstruction`): link-bearing union isolation is asymmetric. The monomorphic branch checks only the selected `variant.fields`, while the generic branch checks `containsLinkPtr(instantiatedType)` across the whole instantiated union/type args. Constructing a payload-free variant (e.g. `None`) of a non-generic union with a link-bearing sibling variant is allowed, but constructing such a variant of a generic union whose instantiation mentions a link type is rejected. Left unchanged because tightening/relaxing either branch changes language-rule acceptance and tests.
- **[Flagged]** `line 491` (`findBorrowScrutineeRoot`): `try? checkExpr` is intentional speculative probing on a copied `ctx` (`var probe = ctx`) to detect a pointer-typed base in a member chain without failing on unrelated base expressions; left as-is rather than propagating probe errors.
- **[Flagged]** `line 1174` (`missingMatchPatterns`): for a nested union field, only `subMissing.first` is rendered (`variant(fieldDisplay)`), so when multiple subpatterns are missing only one is listed. Diagnostic-only incompleteness; changing output format may affect snapshot tests, so left for Step 2.
- **[Flagged]** `line 23` (`checkEqualityPairFull`): the first attempt checks `lhs` before `rhs`; on `cannotInferTypeArgument`/`ambiguousVariant` the catch retries `rhs` then re-checks `lhs` without rolling back type-checker state from the first attempt (potential duplicate move/strictness/env effects for side-effecting lhs expressions). Same speculative-retry pattern exists in `ConstructorAndInferenceChecking.swift:inferTypeArgumentsWithMeta` catch blocks; cross-cutting behavior change left untouched.
- *(No other obvious local bugs found.)*

### Deferred for Step 2
- Unify the link-bearing union construction isolation predicate between monomorphic and generic unions (decide whole-union vs variant-payload rule) and add targeted tests for both branches.
- Decide whether nested non-exhaustive match diagnostics should report all missing subpatterns (e.g. `One(Ok)`, `One(Err)`) rather than only `subMissing.first`, and update snapshot expectations accordingly.
- Audit speculative expression-check retry paths (`checkEqualityPairFull` here and `inferTypeArgumentsWithMeta` in `ConstructorAndInferenceChecking.swift`) for partial move/strictness/program-state leakage on caught inference errors; consider explicit snapshots/rollback or a side-effect-free inference pre-pass.
- Decide whether `containsFunctionType` should follow `LilaType.associated` bases when resolution context is available; currently preserved as returning `false` for `.associated` with an explicit comment.

---

## `Sources/LilaCompiler/LilaTypeChecker/PolicyValidators.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:01 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Updated the file header comment to include `PureReadConditionValidator` (and `VariableAccessKind` behavior) instead of listing only three of the validators.
- `PureReadConditionValidator.forbidBuiltInContainerCallbackIfSyncMutPtr`: removed the temporary `pBase` binding in the callback-parameter check (behavior unchanged).
- `BorrowLockValidator.checkAccess`: renamed `k`/`ownerIdx`/`startIdx` to `rootKey`/`ownerIndex`/`startIndex`, flattened the nested `if`/`else if` conflict branch into a single `guard ... else { continue }` plus one `borrowLockConflict` throw, and moved the temp-root filter into the inner loop's `where` clause. The emitted error arguments are identical to before.
- `BorrowLockValidator`: removed dead internal wrapper `checkCallSiteExclusivity` (verified zero callers in `Sources/` and `Tests/`; all call sites use `checkCallSiteBorrowExclusivity` directly).
- `BorrowLockValidator.recordLock(roots:)`: now delegates to the `provenance:` overload using `TwoComponentProvenance(inherited: roots)`, removing the duplicated append/`ActiveBorrowLock` construction (`isEmpty` guard is preserved by the callee; stored lock is identical).
- `IsolationTransferValidator`: added a small private `IsolatedMemberKind` enum and shared private `isolatedAccessError` builder; `isolatedFieldAccessError` and `isolatedMethodAccessError` now only compute their distinct hint strings and delegate. All diagnostic strings are unchanged.
- `EffectContractValidator.checkVariableAccess`: replaced the immediately-invoked closure computing `isLetGlobalSingleMutPtr` with a direct `if ..., case .pointer(...) = binding.type` condition.
- `EffectContractValidator.validateMemberEffects`: removed the algebraically redundant `(objectIsPure && isMutating)` term from the `isMutating` argument passed to `validateAnnotations` (`a || (a && b) == a`), and extracted the duplicated 7-line `methodExceedsObjectEffects` error construction into private `memberExceedsObjectEffectsError`.
- No `@unchecked Sendable` types exist in this file.

### Bugs Fixed or Flagged
- **[Flagged]** `line 458` (`EffectContractValidator.validateMemberEffects`): `isMutating: isMutating || (objectIsPure && isMutating)` reduces to `isMutating`, suggesting a dropped clause or leftover typo. Simplified to `isMutating` with no behavior change; parent may confirm this was not meant to be a different condition (e.g. `|| annotations.isPure`).
- **[Flagged]** `line 402` (`EffectContractValidator.checkVariableAccess`): global access effect enforcement is gated by `ctx.callable.returnType != nil`, silently skipping `requireEffects` whenever the current callable frame has no return type. In the current code the known nil-returnType contexts are `comptime` blocks/expressions, which are already rejected by the `isInComptimeContext` branch above, so this gate appears defensive/vestigial; left unchanged to preserve behavior.

### Deferred for Step 2
- None

---

## `Sources/LilaCompiler/LilaTypeChecker/PostCheckAudits.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:02 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Replaced catch-all `default:` arms in `DefiniteReturnAudit.stmtDefinitelyReturns`, `exprDefinitelyDiverges`, and `containsTopLevelLoopBreak` with explicit exhaustive `LilaStmt`/`LilaExpr` cases so future AST additions fail to compile until handled.
- Extracted `stmtContainsTopLevelLoopBreak(_:)` as a `private` helper so `.stmtWithWhere` recurses on the inner statement directly instead of allocating a single-element array, and `containsTopLevelLoopBreak` mirrors `definitelyReturns` (`contains`).
- Added `.block(let body)` handling alongside `.comptimeBlock(let body)` in both `stmtDefinitelyReturns` (returns if body definitely returns) and `containsTopLevelLoopBreak` (detects top-level breaks inside bare braced blocks), matching `PointerTransfersAndLifetimes.swift`'s `branchAlwaysExits` treatment of blocks (resolves CODE_HEALTH.md item #1 locally).
- Updated the `containsTopLevelLoopBreak` comment to note closures are also excluded from descent (now enforced structurally by exhaustive cases).

### Bugs Fixed or Flagged
- **[Fixed]** `line 15` (`DefiniteReturnAudit.stmtDefinitelyReturns`): `.block` fell through to `default: false`, so a bare `{ return ... }` block as the final statement of a non-void function was falsely rejected with `missingReturn`. Now recurses into the block body like `.comptimeBlock`.
- **[Fixed]** `line 50` (`DefiniteReturnAudit.containsTopLevelLoopBreak`): `.block` fell through to `default:` (ignored), so `while true { { break } ... }` could be misclassified as definitely returning (and `stmtWithWhere` wrapping a block likewise missed breaks). Now descends into `.block` and handles `.stmtWithWhere` via the direct statement helper.

### Deferred for Step 2
- Duplicated control-flow exit/divergence predicates between `DefiniteReturnAudit` (this file) and `LilaTypeChecker.branchAlwaysExits`/`stmtAlwaysExits` in `LilaPointerChecker/PointerTransfersAndLifetimes.swift` remain intentionally separate for Step 1; consolidation requires a shared helper spanning files (already tracked as CODE_HEALTH.md item #2).

---

## `Sources/LilaCompiler/LilaTypeChecker/ScopeResolution.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:04 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Split the monolithic `checkStatementListWithDeclarations` body into cohesive `private static` helpers: `collectRawScopeDeclarations`, `resolveUnionHeader` (+ `resolveUnionVariants`/`resolveUnionMethods`/`resolveUnionOperators`), `resolveObjectHeader` (+ `validateSynchronizedObjectHeader`, `resolveObjectFields`, `resolveObjectInitializer`, `resolveObjectMethods`, `resolveObjectOperators`), `validateValueTypeAcyclicity`, `validateResolvedTypeDeclarations` (+ `validateResolvedUnionDecl`, `validateResolvedObjectDecl`, `validateResolvedMethodReturn`), `resolveFunctionSignatures`, `commitPendingFunctionAliases`, `finalizeGenericFunctionAliasComptimeArgs`, `retryDeferredInstantiations`, `lowerTopLevelStatements`, and `lowerNestedStatements`. This keeps the main pass orchestration small and reduces `-Onone` stack-frame pressure on Linux.
- Extracted nested recursive `resolveComptimeAliasArg` to a file-private static helper and added `defer` cleanup for its `visiting` set.
- Deduplicated repeated member-signature code with `resolveMemberParam` (union/object methods, initializers, operators), `resolveAssociatedTypes` (union/object associated-type bindings), and `validateResolvedMethodReturn` (union/object method return pointer/lifetime checks).
- Collapsed duplicated `if let lowered` / `else` pendings in `checkExecutableStatementsOnly` and `lowerNestedStatements`, and replaced duplicated mono-declaration partitioning with a small `MonoDeclBuckets` struct + `partitionEmittedMonoDecls` helper.
- Replaced catch-all `default:` switches over `LilaStmt` and `LilaType` with explicit exhaustive cases (`checkStatementList`, Pass 1 collection, `validateValueTypeAcyclicity`, `resolveComptimeAliasArg`, top-level/nested lowering, mono partitioning).
- Flattened the empty-branch where-effect annotation condition in `resolveFunctionSignatures` and added concise invariant comments for declaration order arrays, deferred extensible instantiation state, and where-scope cleanup.
- Replaced force unwraps on raw declaration lookups with guards that throw `LilaCompileError.invalidControlFlow` (`raw.structs`, `raw.unions`, `raw.objects`, `raw.funcs`).
- Restored top-level callable strictness via `defer` in `lowerTopLevelStatements` so a throwing statement cannot leak modified strictness state.
- Removed per-field `[LilaStdlibNames.array, LilaStdlibNames.fixedArray].contains(...)` array allocation in object validation.

### Bugs Fixed or Flagged
- **[Fixed]** `line 725` (`resolveObjectHeader`, originally `checkStatementListWithDeclarations` object Pass 3.2) and `line 1317` (`validateResolvedObjectDecl`, originally Pass 3.5 object validation): both `defer` blocks that pop a pushed where-scope were registered after throwing where-signature/visibility validation calls, so a throw leaked the scope in `ctx.program.env.scopes`; the defers are now registered before any throwing work after push.
- **[Fixed]** `line 355` (`checkStatementListWithDeclarations` Pass 2 defer): `didDeferInstantiation` was reset to `false` at entry but not snapshotted/restored alongside `deferFunctionConstants`, so nested declaration-list checks (e.g. object `where` scopes) could clear an outer pass's pending deferred instantiation flag. Added save/restore in the existing defer.
- **[Fixed]** `line 619` (`resolveUnionOperators`, originally union operator resolution): union operator declarations dropped `isSingleExprBody` (`LilaOperatorDecl` defaulted it to `false`), unlike object operators at original line 991; now passed through consistently.
- **[Fixed]** `line 1164`, `line 1176`, `line 1746` and associated-type ensure loops at `line 1237`, `line 1328`, `line 1698`, `line 1717`: validation/retry loops iterated dictionaries (`resolvedTypespecs`, `resolvedAliasTypes`, `associatedTypes`) whose hash order could vary diagnostics/monomorphization emission order; they now iterate declaration-order arrays or sorted keys.
- **[Flagged]** `Sources/LilaCompiler/LilaTypeChecker/GenericMonomorphization.swift` (`subMethod`/`subOperator` construction around lines 318 and 347, and 630/664): monomorphized method/operator declarations still omit `isSingleExprBody` for both union and object definitions, mirroring the union/object inconsistency fixed locally here. Left unchanged as cross-file and currently the field is not read for operators/methods in the compiler; align in Step 2 if the field becomes meaningful there.

### Deferred for Step 2
- Align `isSingleExprBody` preservation in `GenericMonomorphization.swift` monomorphized method/operator constructors with the union/object resolution fix here (see Flagged item).
- Optional further local dedupe: `resolveUnionMethods`/`resolveObjectMethods` and `resolveUnionOperators`/`resolveObjectOperators` still repeat raw return-type resolution + forbidden-type checks; could share one small return-type resolver if more operator/method variants are added.

---

## `Sources/LilaCompiler/LilaTypeChecker/StatementChecking.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:07 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed the oversized `checkStatement` dispatcher by extracting cohesive private helpers for variable assignment, member assignment (abstract/struct/object paths), `if`/`else`, `for..in` range loops, `continue` loop invariants, returns, and struct `deinit` body lowering. This keeps large sibling branches out of the main `switch` frame for Linux `-Onone` stack hygiene.
- Decomposed the recursive `checkMutableLValue` dispatcher into private helpers for `self`, variable, member-access, and temporary-expression paths, and replaced its catch-all `default:` with an explicit exhaustive `LilaExpr` case list.
- Split `checkVarBinding`'s mut-borrow and ordinary-initializer paths into private helpers using a private `VarBindingInitialization` struct instead of a large shared function body.
- Deduplicated repeated logic: `checkFuncDeclStmt`'s post-body lifetime/strictness tails; `checkLoopBody`'s success/error cleanup; `checkStructFieldAssignment`/`checkObjectFieldAssignment` provenance lookup, local-field lifetime check, and borrow-lock recording; `checkMutableLValue`'s read-only pointer-field diagnostics and link-field pointer checks; repeated early-exit strictness calls in `break`/`continue`/`return`; and repeated `borrowLockPath` / `branchAlwaysExits` / `isTypeAssignable` / `isInvocationType` computations.
- Replaced manual scope pop/restore pairs with `defer` cleanup on the `if` then-branch and `forRangeLoop` error paths, preventing compiler-context scope/`loopDepth` leaks if checking throws.
- Made `BranchSnapshot.filtered(belowScopeCount:)` filter `movedVariables` consistently with `unexaminedResults`, matching `branch(filterBelowScopeCount:)`.
- Simplified `checkVarBinding`'s invocation-origin switch to reuse `isInvocationType`.

### Bugs Fixed or Flagged
- **[Fixed]** `line 758` (`checkStatement`.ifElse then-branch): the then-branch `pushScope()` was not paired with `popScope()` if `checkStatementList` threw, unlike the else branch; now cleaned up via `defer` inside a scoped `do` block. Error-path only; no behavior change on successful compilation.
- **[Fixed]** `line 818` (`checkStatement`.forRangeLoop): missing cleanup of `loopDepth` and pushed scope if body checking threw; now restored via `defer` (`loopDepth -= 1` before `popScope`, preserving original success ordering).
- **[Flagged]** `line 815` (`checkStatement`.forRangeLoop): unlike `.forLoop`, this still does not use `checkLoopBody`/`enterLoop`/`exitLoop` or register the loop variable with `ctx.program.strictness.registerLocal`, so range loops bypass loop flow snapshots (early-exit unexamined-result checks, moved-variable loop escape checks, invocation-state degradation). Left unchanged because switching to `checkLoopBody` would change diagnostics/semantics and needs dedicated tests.
- **[Flagged]** `line 1648` (`checkVarBinding` normal initializer path): global local-view rejection checks `containsLocalType(inferredType, ctx: ctx)` but does not also reject non-empty `valProvenance` (unlike `.assignment` at original line 353 which checks `containsLocalType(valType, ctx: ctx) || !valProvenance.isEmpty`). Left unchanged pending confirmation whether the transfer path already guarantees equivalence for bindings.

### Deferred for Step 2
- `checkStructFieldAssignment` and `checkObjectFieldAssignment` still share a long near-identical value-validation/transfer pipeline (evaluation, isolation/local checks, universal escape guard, local-invocation check, pointer transfer, escape recording); Step 1 extracted the shared lock/lifetime/provenance pieces and named helpers, but full unification would need careful parameterization of struct vs object diagnostics and object `init` state bookkeeping.
- Cross-file `take` guard audit noted in existing `docs/CODE_HEALTH.md` pointer-conversion entry still applies to `checkOptionalTake` in this file (verify whether struct-`deinit` field moves via `Optional.take()` need the same guard as direct `take` arguments).

---

## `Sources/LilaCompiler/LilaTypeChecker.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:08 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Added the mandatory `@unchecked Sendable` safety comment above `CapabilitiesCache` (confined to one `CheckContext`/`ProgramCheckState`, mutated only synchronously during checking; no `Task`/escaping-closure use in the checker).
- Removed dead local API/state: unused `SavedContextState` typealias, trivial `saveState()`/`restoreState(_:)` wrappers inlined into `withSavedState`, and three never-referenced stored fields on `PendingStmtWhereDecl` (`isUsedAsDirectCallArg`, `isUsedOutsideDirectCallArg`, `expectedLocalType`).
- Extracted the duplicated prelude/turn interactive setup in `checkAndLowerInteractive` into `private static checkInteractiveResolvedProgram(_:checkDeadlocksAndStrictness:ctx:warnings:)`, preserving statement-check, audit, and warning ordering.
- Simplified `persistWhereScopeSymbols` to iterate `scope.functions.values` instead of discarding dictionary keys.
- Added brief invariant/ordering comments for the shared-reference strictness swap in `withMonomorphizedBody`, the flattened-list comptime strictness offset, and the two-phase `cachedComptimeDecls` caching around `evaluatePass` in `checkAndLowerInteractive`.

### Bugs Fixed or Flagged
- **[Fixed]** `line 281` (`CheckContext.withMonomorphizedBody`): the isolated monomorphized-body context now resets `isCheckingMemberAccessBase = false` alongside the other transient expression-checking flags (`isCheckingLocalClosureArg`, `readOnlyConditionContext`, etc.), so a monomorphized body checked while the outer context is inspecting a member-access base cannot inherit the flag and skip borrow-lock checks.
- **[Flagged]** `line 66` (`InitDefiniteState.letFieldNames`), `line 132` (`CallableFrame.whereHelperEffectUsage`), `line 95` (`PendingStmtWhereDecl.resolvedStmt`): these stored fields are unread (`letFieldNames` and `whereHelperEffectUsage` are only initialized/reset; `resolvedStmt` is only assigned in `ClosuresAndWhere.swift:864`). Left unchanged because removing them requires editing their cross-file writers/memberwise initializers; deferred to Step 2.
- **[Flagged]** `line 321` (`markTargetRootMutated`) and `line 631` (`checkAndLowerInteractive` cached-decl filter): both use `default:` in narrow early-stop/filter switches. They are not exhaustive semantic dispatch (the function deliberately stops at non-lvalue roots; the filter intentionally ignores non-cached statements), so left unchanged.

### Deferred for Step 2
- Remove the remaining cross-file dead stored properties `InitDefiniteState.letFieldNames`, `CallableFrame.whereHelperEffectUsage`, and `PendingStmtWhereDecl.resolvedStmt`, updating the initializers/writers in `TypeDeclChecking.swift`, `GenericMonomorphization.swift`, and `ClosuresAndWhere.swift`.
- Consider resetting `isCheckingMemberAccessBase` in the other saved-context entry points (`ClosuresAndWhere.swift` closure body setup / `WhereTypeInference.swift` callable setup) as uniform transient-state hygiene.

---

## `Sources/LilaCompiler/LilaTypeChecker/TypeDeclChecking.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:10 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed the large `checkUnionDeclStmt`/`checkObjectDeclStmt` bodies into focused private helpers: `checkUnionMethod`, `checkUnionOperator`, `checkObjectFieldDefaults`, `checkObjectInitializer`, `checkObjectDeinit`, `checkObjectMethod`, and `checkObjectOperator`. This reduces parent stack frames and keeps all existing per-member configuration/check ordering intact.
- Deduplicated repeated member setup/checking logic: parameter runtime-type erasure (`eraseParams`), effect accumulation + per-member strictness diagnostics (`recordMemberEffectsAndCheckStrictness`), type-level effect contract checks (`checkTypeDeclEffectContract`), and unary/binary `LilaObjectMethod` construction in `lowerObjectOperatorToMethod`.
- Deduplicated `hasStructuralCountAndGet` object/union accessibility/signature checks via `hasAccessibleStructuralCountAndGet` and shared signature predicates, and extracted pointer/local-composite/alias unwrapping helpers.
- Replaced catch-all `default:` arms in both `LilaTypespecExpr` switches (`exprImplies` and `extractItem`) with explicit, behavior-preserving `.behavioral, .union` cases.
- Replaced the `pushedObjWhere`/`objWhereScopeIdx = -1` pair with an optional scope index, and registered the scope-cleanup `defer` before checking object-level `where` declarations.
- Reset inherited callable context flags when entering member/field-default checking (`enclosingLocalSelfContext`, union method isolation/link/visibility).

### Bugs Fixed or Flagged
- **[Fixed]** `line 152-196` (`checkObjectDeclStmt` where-decl scope cleanup): The `defer` that pops the object-level `where` scope and removes `emittedMonoDeclsByDepth` was registered *after* the throwing `checkStatementListWithDeclarations` call. A compile error during object `where` checking leaked the pushed `LilaTypeEnv` scope (the shared `ProgramCheckState.env`) instead of unwinding it. The `defer` is now registered immediately before the `if`, using an optional scope index; success-path scope lifetime/order is unchanged.
- **[Fixed]** `line 391-393` (`checkUnionMethod`, originally union method loop ~line 54): Union methods did not configure `isInsideIsolatedObject`, `allowLinkInCurrentTypeDecl`, `currentMethodVisibility`, or `enclosingLocalSelfContext`, so nested/local union methods could inherit stale state from an enclosing isolated object or public method (and disagreed with the adjacent union operator path and generic monomorphization). They are now initialized from `def.isIsolatedWhereType`/`nil`/`false` consistently with union operators.
- **[Fixed]** `lines 393, 468, 524, 588, 666, 722, 814` (member/field-default callable setup): Added missing `ctx.callable.enclosingLocalSelfContext = false` resets so local-self context from an enclosing declaration cannot leak into fresh union/object members or field default initializers. Note: for union methods the added `isInsideIsolatedObject`/`allowLinkInCurrentTypeDecl` values are behavior-affecting for `isIsolatedWhereType` unions; this matches the operator path and is worth watching in the parent test run.
- **[Flagged]** `lines 991, 994` (`hasStructuralCountAndGet`): `try? lookupCheckedObject` / `try? lookupCheckedUnionInfo` silently swallow lookup/instantiation errors (e.g. generic `ensureTypeReady` failures) and fall through as “not structurally countable.” Left unchanged because the function is non-throwing and its sole caller is in `LoweringBuilders.swift`; changing it to propagate diagnostics is cross-file.
- **[Flagged]** `lines 908-921` (`conformsToContiguousIgnoringSync.exprImplies`): Recursive typespec traversal has no visited-set cycle guard (unlike `iteratorItemType`’s `extractItem`), and alias unwrapping loops likewise assume acyclic alias/typespec definitions. Left unchanged to avoid changing cyclic-diagnostic behavior; worth hardening separately.

### Deferred for Step 2
- Make `hasStructuralCountAndGet` diagnostics-preserving (throwing or a nonthrowing lookup path) and update `LoweringBuilders.swift:450`; currently generic instantiation errors are swallowed by `try?`.
- Add cycle guards to typespec-expression traversal and type-alias unwrapping used by `conformsToContiguousIgnoringSync`/`iteratorItemType`/`hasStructuralCountAndGet`.
- No broad visibility tightening attempted: existing static helpers called cross-file remain internal; all newly extracted helpers are `private`.

---

## `Sources/LilaCompiler/LilaTypeChecker/TypeEnv.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:12 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed the ~400-line `LilaTypeEnv.init()` built-in union setup into four `private static` factories (`makeBuiltInResultUnion`, `makeBuiltInOptionalUnion`, `makeBuiltInReflectPointerAccessUnion`, `makeBuiltInReflectSideEffectUnion`), removing the large init frame while keeping the method/union data identical.
- Deduplicated the repeated lexical-scope lookup loops in `lookupStruct`, `lookupUnion`, `lookupObject`, `lookupNewtype`, and `lookupTypeAlias` behind generic `lookupInScopes` / `lookupInScopesOrObjectWhere` helpers (same innermost-first, `hasDeclarationNamed` shadowing, and `*.where.*` fallback semantics).
- Replaced the `lookupVariants` per-dictionary `for … insert` loops with `shadowed.formUnion(...)` and documented nearest-scope shadowing / deterministic sorted candidate order.
- Extracted generic-alias argument validation from `expandGenericAlias` into `validateGenericAliasArg` / `validateComptimeValueAliasArg`, removing repeated error construction and the catch-all `default:` switches over `LilaType` in favor of explicit `if case` checks; switched parameter/argument pairing to `zip`.
- Removed the unused `allowImplicitArray` parameter (and `_ = allowImplicitArray` discard) from `resolveGenericArg` and `resolveType`; no caller in `Sources/` or `Tests/` passes it.
- Replaced the catch-all `default:` in `eraseToRuntimeType` with explicit exhaustive `LilaType` leaf cases.
- Made `lookupFunctionByCanonical`'s canonical-name scan over `scope.functions` deterministic by sorting keys instead of relying on `Dictionary.values` order.
- Added brief invariant comments for the never-popped root scope and the `lookupVariants` shadowing/order rule.

### Bugs Fixed or Flagged
- **[Flagged]** `line 1272` (`LilaTypeEnv.lookupVariants(named:)`): the `shadowed` declaration set omits `scope.genericFunctionAliases.keys`, unlike `LilaTypeScope.hasDeclarationNamed` which includes `genericFunctionAliases`. A generic function alias in an inner scope therefore does not shadow an outer union/type name during variant lookup. Left unchanged because adding it is a resolution-rule behavior change.
- **[Flagged]** `line 1310` (`LilaTypeEnv.lookupTypespec`): recursive re-lookup through `typespecAliases` has no cycle guard; currently safe only because alias resolution stores pre-resolved target names. Left unchanged.

### Deferred for Step 2
- `Sources/LilaCompiler/ReflectMetadata.swift:eraseToRuntimeType` duplicates this file's `eraseToRuntimeType` (newtype/generic/buffer/pointer/invocation/thread-handle recursion); see CODE_HEALTH addendum below.
- Existing CODE_HEALTH entry "Builtin reflection union variant lists are duplicated in three layers" still applies after this pass: the variant name lists moved into `makeBuiltInReflectPointerAccessUnion` / `makeBuiltInReflectSideEffectUnion` but remain string literals duplicated with `ModuleExprResolution.swift` and `LilaIRLowerer.swift`.

---

## `Sources/LilaCompiler/LilaTypeChecker/TypeResolution.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:14 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Replaced the two catch-all `default:` switches (`.localComposite`'s `LilaType` switch and `resolveFunctionConstantArg`'s `ResolvedScopeSymbol` switch) with explicit exhaustive cases.
- Deduplicated `isLocalNominal` in both `CommittedScopeLookup` and `ContextBoundRawLookup` using a single `mangledName ?? baseName` lookup name; deduplicated repeated unapplied-generic arity checks via `requireNoUnappliedGeneric`, repeated generic-function constant diagnostics via `invalidGenericFunctionConstantArgument`, repeated visiting-typespec checks via `RawDeclLookup.requireNotVisitingTypespec`, repeated value-as-type alias/undefined errors via `valueReferenceAsTypeError`, and repeated resolution-options construction via `makeResolutionOptions`.
- Flattened `resolveParameterizedOrSpecializedAlias` to a `guard`-based early exit, extracted shared `resolveAliasTargetArgs` and `substituteAliasTargetTypeArgs` helpers (removing four duplicated argument maps/count checks/substitution blocks), and reused the already-resolved alias type params in `resolveRawGenericAlias` instead of resolving them twice.
- Extracted non-recursive behavioral-typespec member resolution and shared method/operator parameter resolution from recursive `resolveTypespecExpr` into `resolveBehavioralTypespecMembers` and `resolveTypespecMemberParam`, shrinking the recursive `-Onone` frame; replaced `compactMap` associated-type collection with an explicit loop, added the associated-type pre-collection invariant comment, replaced duplicate `contains`+`insert` checks with `insert(...).inserted` in member/parameter resolution, and documented `resolveTypeParams`' pre-registration of all parameter names before constraint resolution.
- Decomposed recursive `resolveSymbolName` into private branch helpers (`resolveRawAliasTargetSymbol`, `resolveRawAliasTypeSymbol`, `resolveRawNewtypeSymbol`, `resolveRawTypespecSymbol`, and `resolveCommittedScopeSymbol`) to reduce its debug stack frame; removed the redundant `typeParamNames` re-union in `resolveTypeWithActiveContext`.
- Tightened `ContextBoundRawLookup`, `resolveParameterizedOrSpecializedAlias`, `resolveTypespecName`, and `resolveTypespecExpr` to `private` after a repo-wide search confirmed zero callers outside this file. Confirmed there are no `@unchecked Sendable` types; `ContextBoundRawLookup` is a stack-local provider holding an `unowned` back-reference to its owning `RawDeclLookup` for the synchronous resolution call.

### Bugs Fixed or Flagged
- **[Fixed]** `lines 488, 515, 560` (`RawDeclLookup.resolveParameterizedOrSpecializedAlias` / `resolveRawGenericAlias`): replaced force-unwrapped `raw.funcs[fname]!`, `pendingGenericFunctionAliases[innerName]!`, and `raw.genericAliases[name]!` inside throwing paths with guarded throws of `undefinedType`; also replaced optional-chain guards in `ContextBoundRawLookup.resolveFunctionConstantArg` (`lines 350, 364` originally) that conflated a missing local-function/pending-alias table entry with a generic-function diagnostic.
- **[Flagged]** `line 345` (`ContextBoundRawLookup.resolveFunctionConstantArg`): `try? rawLookup.resolveSymbolName(...)` intentionally probes whether a bare generic argument is a function and discards resolution errors; left unchanged because the fallback type resolution re-reports the authoritative error, and in particular swallowing `circularTypespec` here lets `resolveNamedType`'s visiting-typespec pre-check report `typespecUsedAsConcreteType` instead (propagating directly would change that diagnostic). Added a concise comment.
- **[Flagged]** `line 604` (`RawDeclLookup.resolveTypespecExpr` `.named` branch): type arguments of named typespec expressions are resolved without the behavioral member `assocNames` set, so an associated type referenced inside a named typespec argument (e.g. a constraint like `Box<Item>`) is not treated as `.associated`; mirrored by `ModuleTypeResolution.resolveTypespecExpr`, so left unchanged to preserve behavior.
- **[Flagged]** `line 697` (`RawDeclLookup.resolveTypespecExpr` `.operatorReq` branch): resolved operator-requirement parameters are rebuilt as `LilaParam(name:type:)`, discarding `isTake`/`isComptime`/`isMutable`, unlike the method branch and `ModuleTypeResolution.resolveParams`; since the parser accepts those modifiers and conformance verification compares `isTake`, a `take` operator requirement can fail to match a `take` implementation. Left unchanged because fixing it changes language/conformance behavior and requires cross-file consistency.

### Deferred for Step 2
- Normalize operator-requirement parameter modifier handling across `TypeResolution.swift`, `ModuleTypeResolution.swift`, object/union operator declaration resolution in `ScopeResolution.swift`, and `ConformanceVerification.swift` (see flagged `.operatorReq` item above).
- Consider adding a non-throwing "is this symbol a non-generic function?" probe to the lookup provider so `ContextBoundRawLookup.resolveFunctionConstantArg` no longer needs `try?` while preserving diagnostic precedence (see flagged `line 345` item).

---

## `Sources/LilaCompiler/LilaTypespecChecker/ConformanceVerification.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:16 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed the ~300-line `verifySingleConformance` into cohesive private helpers (`verifyAssociatedTypeRequirements`, `verifyFieldRequirements`, `verifyMethodRequirements`, `verifyMethodLifetime`, `verifyOperatorRequirements`) and added a local `conformanceError` factory, keeping requirement-check order and diagnostics identical while shrinking `-Onone` stack frames.
- Deduplicated repeated target-type construction and context setup in `verifyAllConformances` / `checkDuplicateConformances` via `declarationTargetType` and `conformanceContext`; extracted the nested duplicate-list closure into `verifyConformanceList` and dropped redundant `conformances.isEmpty` checks (empty lists already no-op); removed the redundant `$0 == ref` predicate (`typespecRefImplies` already checks equality first).
- Simplified the sealed-typespec guard (three identical throw branches collapsed to one equivalent condition), inlined the one-line `isUnionRoot` helper (which ignored its `env` argument) with `case .union = body`, removed the unused `typeParams:` parameter from `validateAndVerifyTypeConformances`, and replaced `verifySingleConformance`'s ad-hoc substitution-map loop with `typeParamSubstitutionMap`.
- Deduplicated generic method/operator substitution in `lookupMethodForConformance` / `lookupOperatorForConformance` into `substitutingMethod` / `substitutingOperator` helpers.
- Replaced catch-all `default:` arms over `LilaType` in `resolveAssocWithMap`, `allAssociatedTypes`, `lookupFieldRequirement`, `lookupMethodForConformance`, and `lookupOperatorForConformance` with explicit exhaustive case lists (including leaf-only cases).
- Tightened file-local helpers to `private` after verifying zero callers outside this file; retained `internal` visibility for `verifyAllConformances`, `typespecRequiresMutatingMethod`, and `allAssociatedTypes` which are called from `ScopeResolution.swift`, `TypeDeclChecking.swift`, and `TypeSubstitution.swift`.
- Updated the stale "inline + applicable extensions" comment in `verifySingleConformance` to describe the actual inline object/union lookup.

### Bugs Fixed or Flagged
- **[Flagged]** `line 416` (`verifySingleConformance` operator loop): operator conformance verification never checks `opReq.annotations.lifetime`, unlike the method path (lines 319-397), even though `docs/LANGUAGE_REFERENCE.md` states operator requirements may carry `@lifetime`; left unchanged as a language-semantics gap needing dedicated tests/rules for operator parameter lifetime mapping.
- **[Flagged]** `line 456` (`verifySingleConformance` built-in operator branch): the built-in operator path compares only parameter types and return type, skipping the `isTake` modifier, `@pure`, and effect-bound checks enforced for user-defined operator implementations (lines 420-455); left unchanged pending confirmation of the intended built-in operator contract.
- *(No behavior-changing bug fixes applied.)*

### Deferred for Step 2
- Consider tightening `lookupOperatorForConformance`/`substitutingOperator` to preserve operator parameter `isComptime`/`isMutable` flags (currently dropped like `LilaParam` default-initialized; not read by current conformance checks, but drifts from `substitutingMethod`).
- Broad `public` → `internal` sweep not attempted; this file exposes no new public symbols.

---

## `Sources/LilaCompiler/LilaTypespecChecker/TypespecCapabilities.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:18 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Removed dead internal helper `containsBehavioral` (zero callers across `Sources/` and `Tests/`) and its only force-unwrap `def.body!`.
- Deduplicated repeated logic with file-private helpers: `mangledEffectTag` (function/invocation mangling), `elementwiseContainerGenericNames`/`elementwiseContainerArgs`/`nonConstantGenericArgs` (shared by `satisfiesNoDeinit`/`isFrozenType`), `activeTypeParamSatisfiesCapability`, `builtInImpliedTypespecNames` (replaces if/else hierarchy chain in `constraintImplies`), `directConformances`/`substitutedConformances`/`conformanceTypeArgs` (extracted from `findConformanceTypeArgs`, collapsing three duplicated struct/object/union substitution loops), `behavioralCapabilities` (extracted from recursive `capabilities(forConstraint:)` to shrink `-Onone` frame locals), and `mergedCapabilityAnnotations` (dedupes method/operator effect+pure merge in `meetCapabilities`).
- Flattened/simplified control flow: `isConcreteType` and `rootTypeParamName` use narrow `if case` instead of `default:`; `capabilities(for:)` collapses the `keys.contains` + subscript double lookup and replaces the unreachable `default:` switch with `if case`/else; `typeSatisfies` binds the associated-type case once; unary arity in `builtInOperatorSignature` lists all remaining `LilaOperatorSymbol` cases instead of `default:`; hoisted the hex-digit table out of the per-byte closure in `mangleType`.
- Tightened file-local-only helpers to `private` after repo-wide caller search (`isPurelyCompositional`, `rootTypeParamName`, `builtInNumericCapabilities`, `joinCapabilities`, `meetCapabilities`, `capabilities(forConstraint:...)`); added brief intersection/union doc comments on `joinCapabilities`/`meetCapabilities`.

### Bugs Fixed or Flagged
- **[Fixed]** `line 578` and `line 580` (`findConformanceTypeArgs`): the built-in `NoDeinit`/`Frozen` conformance probes omitted `localTypeParams: ctx.callable.localTypeParams`, unlike the other call sites in the repo, so `local?` type parameters with `NoDeinit`/`Frozen` bounds could erroneously satisfy those capabilities when checking containers/generic types. Now forwards `ctx.callable.localTypeParams`.
- **[Flagged]** `lines 911-919` (`joinCapabilities`): when both intersection branches declare a field with different types, the left-hand field is silently kept (order-dependent), whereas `meetCapabilities` drops mismatched fields; left unchanged because resolution semantics are unclear.
- **[Flagged]** `lines 240-251` and `lines 319-328` (`satisfiesNoDeinit`/`isFrozenType`): pointer-to-function handling is asymmetric — `NoDeinit` rejects `multiple ptr` to a function but accepts `single ptr` (it descends into `.function`, which skips), and `Frozen` rejects immutable pointers to pure functions even though a bare pure function type skips; left unchanged as it may be intentional resource-boundary policy.
- **[Flagged]** `line 744` (`capabilities(forConstraint:)` / extracted `behavioralCapabilities`): associated-type constraints from behavioral members are stored without substituting `Self` via `selfType`, unlike fields/methods; left unchanged because reachability depends on whether `associatedtype` constraints may reference `Self`.
- **[Flagged]** cross-file calls `Sources/LilaCompiler/LilaTypeChecker/ClosuresAndWhere.swift:141`, `Sources/LilaCompiler/LilaTypeChecker/EffectsAndAssignability.swift:783`, and `Sources/LilaCompiler/LilaPointerChecker/PointerTypeValidation.swift:1391` also omit `localTypeParams` when calling `satisfiesNoDeinit`/`isFrozenType`; left unchanged out of assigned file.

### Deferred for Step 2
- Audit and update the remaining out-of-file `satisfiesNoDeinit`/`isFrozenType` call sites noted above to forward `ctx.callable.localTypeParams`.
- Decide and implement explicit semantics for conflicting fields in `joinCapabilities` vs `meetCapabilities`, and review pointer-to-function policy asymmetries in `satisfiesNoDeinit`/`isFrozenType`.
- Confirm whether `Self` substitution is needed for associated-type constraints coming from behavioral bounds.

---

## `Sources/LilaCompiler/LilaTypespecChecker/TypeSubstitution.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:20 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Replaced the catch-all `default:` arms in `unifyType`, `substituteTypeRaw`, and `resolveAssociatedType` with explicit exhaustive `LilaType` case groups (leaf/equality cases vs child-bearing cases handled via `mapChildren`); restructured the generic-custom binding branch to a `guard` so the non-parameter `.custom` equality path is explicit.
- Extracted large multi-step switch bodies into cohesive `private` helpers to shrink the recursive `-Onone` frames: `resolveAssociatedTypeReference` from `resolveAssociatedType`'s `.associated` branch, `substituteTypespecMemberRaw` from `substituteTypespecExprRaw`'s `.behavioral` branch, and `substituteObjectMethod` / `substituteOperatorDecl` from `substituteMethodsAndOperators`.
- Deduplicated repeated substitution scaffolding with `private` helpers: `substituteParams` (replaces identical `LilaParam` mappings in methods/operators/funcDecl/loweredClosure), `substituteStmts`, `substituteCallArgs` (replaces seven copies of `LilaCallArg` mapping), `substituteConformances` (four copies), `substituteClosureParams` / `substituteClosureReturnType` (identical `.inferred`-preserving closure signature logic shared by `.closureDecl` and `.closureExpr`), and `substituteObjectInit` / `substituteObjectDeinit` (flattens the nested closures in `.objectDecl`, preserving the original init-param and doc-comment behavior).
- Merged the trivial `.functionRef` passthrough case into the existing literal/self leaf group in `substituteExpr`.
- Tightened helpers with zero callers outside this file to `private` (verified via repo-wide search of `Sources/` and `Tests/`): `substituteTypeParams`, `substituteMethodsAndOperators`, and `comptimeValueExpr`.

### Bugs Fixed or Flagged
- **[Flagged]** `line 65` (`LilaTypeChecker.unifyType`, `.invocation` branch): generic unification of `.invocation` types recurses only on `returnType`, ignoring `effects` and `isPure`, unlike the `.function` branch directly above which enforces `cEffects.isSubset(of: pEffects)` and `(!pPure || cPure)` (matching `isTypeAssignable`'s invocation rule in `EffectsAndAssignability.swift`). Left unchanged because adding compatibility checks here is behavior-changing for generic inference and needs dedicated tests; recommended follow-up below.
- **[Flagged]** `line 769` (`LilaTypeChecker.substituteExpr`, `.tryExpr` branch): substitution discards the existing `targetResultType` and always writes `nil`, whereas other AST rewriters preserve it. Currently harmless because substitution runs on raw (pre-type-checked) generic bodies where `targetResultType` is still `nil`, but it is a latent footgun if this helper is ever applied to a checked AST; left unchanged to preserve monomorphization behavior.

### Deferred for Step 2
- Migrate `substituteStmt` / `substituteExpr` off this hand-written recursive walker onto `LilaASTVisitor` / `LilaASTRewriter` so future `LilaStmt`/`LilaExpr` additions cannot desync the traversal (already tracked as CODE_HEALTH.md item #4).

---

## `Sources/LilaCompiler/LilaVMComptimeEvaluator.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:22 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Added the mandatory safety comment for `ComptimeVMHost`'s `@unchecked Sendable` conformance (immutable metadata + compile-pass-confined caller context; see Flagged note).
- Decomposed `ComptimeVMHost.evaluateReflect` into private helpers: lifted metadata/type/effect/array/descriptor builders out of the 500-line method; deduplicated the three custom/generic metadata lookups behind `lookupMetadata`; deduplicated monomorphized-array name checks; grouped `params`/`args`/`returnType`/`getFuncSideEffects`; and extracted the annotation/side-effect query branch into `evaluateAnnotationQuery`.
- Replaced the 5-field callable-metadata tuple and 3-field effect tuple with private `ReflectCallableInfo`/`ReflectEffectsInfo` structs, and centralized the `ReflectSideEffect`/`ReflectPointerAccess` union-name strings.
- Replaced catch-all `default:` switches over compiler enums with explicit exhaustive cases in `isConcreteReflectType` (`LilaType`), `resolveCallableOrInvocationMetadata` (`VMValue`), and `ComptimeRewriter.rewriteStmt` (`LilaStmt`). The unreachable `default: return .void` in the annotation query now throws an internal `comptimeError` instead of silently returning void.
- Extracted `.objectDecl`/`.unionDecl` rewriting into `rewriteObjectDecl`/`rewriteUnionDecl` helpers to shrink the recursive `rewriteStmt` frame. `rewriteMethodsAndOps` now snapshots/restores caller context with `defer` and shares one `applyCallerContext` helper; the now-redundant save/restore in `rewriteUnionDecl` was removed.
- Extracted aggregate conversions from the recursive `vmValueToExpr` into private helpers (`structValueToExpr`, `objectValueToExpr`, `bufferValueToExpr`, `unionValueToExpr`) for Linux `-Onone` frame hygiene.

### Bugs Fixed or Flagged
- **[Fixed]** `line 579/581` (`ComptimeRewriter.ensureVM`): `typeEnv.cachedMonoDecls.values` and `typeEnv.comptimeFunctions` were iterated in dictionary hash order, making monomorphized/comptime declaration order and function IDs nondeterministic. Both are now iterated sorted by key. (Existing CODE_HEALTH IR Lowerer Entry & Registration entry tracked the `comptimeFunctions` half; it also applies to `cachedMonoDecls`.)
- **[Fixed]** `line 491` (`ComptimeVMHost.isConcreteReflectType`), `line 528` (`resolveCallableOrInvocationMetadata`), `line 688` (`ComptimeRewriter.rewriteStmt`): catch-all `default:` cases over `LilaType`/`VMValue`/`LilaStmt` replaced with explicit exhaustive cases so future compiler-enum additions fail to compile until handled.
- **[Fixed]** `line 665` (`ComptimeRewriter.rewriteMethodsAndOps`): caller-effect/purity fields were left set to the last method/operator's context on return; the helper now restores the caller snapshot via `defer` (callers' observable behavior is unchanged because both call sites overwrite or restored context).
- **[Fixed]** `line 519` (`evaluateReflectMethod.evalIndex`): checked `Int(idx) < count` after converting `Int64` (could trap for out-of-range values); now uses `Int(exactly:)` before index math. Also guarded dynamic indices/counts in `vmValueToExpr` (`closure` function ID, struct/object/union IDs, union variant index, and previously `zip`-truncated field counts) and `resolveCallableOrInvocationMetadata` (closure function ID), throwing `LilaCompileError.comptimeError` on malformed internal state instead of trapping or silently truncating.
- **[Flagged]** `line 711/774` (`ComptimeRewriter.rewriteStmt` `.objectDecl`/`.unionDecl`, now `rewriteObjectDecl`/`rewriteUnionDecl`): `hasComptimeOnlyMember` asymmetrically checks object field types (but not initializer/deinit parameter types or operators) while union checking omits variant field types and operators, and either check drops the whole declaration. Left unchanged because resolving whether to strip or reject such declarations is a cross-layer language-rule decision.
- **[Flagged]** `line 9` (`ComptimeVMHost`): public mutable `currentCallerEffects`/`currentCallerIsPure` plus `@unchecked Sendable` is safe under the current single-pass synchronous confinement (`evaluatePass` creates one host; `runSync` reads it on the same thread), verified in-repo, but the public API would allow concurrent external mutation. Left public for API compatibility; see Deferred for Step 2.
- **[Flagged]** `line 417` (`evaluateReflect` annotation queries, now `evaluateAnnotationQuery`): `extraArg` is seeded from `args.last` for `hasAnnotation`/`hasSideEffect`; when `targetType == nil` and only the target argument is passed, the error reports a type mismatch against the target value rather than a missing argument. Behavior preserved exactly (type checker normally guards arity).

### Deferred for Step 2
- Deduplicate `.funcDecl` node construction between `ComptimeRewriter.ensureVM` and `LilaIRLowerer.registerComptimeEnvironment` behind one shared sorted builder (existing CODE_HEALTH IR Lowerer Entry & Registration entry); local sorting is fixed here.
- Tighten `ComptimeVMHost.currentCallerEffects`/`currentCallerIsPure` setters (or pass caller context as a value snapshot) so the host no longer exposes public mutable state under `@unchecked Sendable`.
- Existing CODE_HEALTH AST Visitor & Rewriter entry remains: `.documented`/`.stmtWithWhere` removal still collapses nil to `.block([])` through `mapChildren`; `rewriteStmt` now lists those cases explicitly but preserves behavior.
- Consider a shared reflection-method descriptor/table across `evaluateReflect`, `evaluateAnnotationQuery`, `LilaIRLowerer.lowerReflectCall`, and `LoweredASTBuilder` (related to existing #13 and the Lowered AST Builder intrinsic/reflect table entry).
- Decide the language rule for the `hasComptimeOnlyMember` asymmetry above (flagged) before touching declaration filtering.

---

## `Sources/LilaCompiler/LilaVM.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:24 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Added required safety-rationale comments directly above the `@unchecked Sendable` types `LilaVMReplState` (line 9) and `LilaVM` (line 51), documenting single-task/session confinement and lock-protected shared globals.
- Decomposed `driveAsyncLoop` by extracting suspension dispatch into `private func handleSuspension(_:checkFatalOnJoin:)` and thread-join handling into `private func awaitThreadJoin(_:checkFatalOnJoin:)`, shrinking the async loop frame and flattening the nested `VMSuspension`/`JoinAction` switches (behavior unchanged, including `defer { handleBox.endJoin() }` and fatal-error check ordering).
- Deduplicated error-cleanup logic: extracted `private func unlockHeldMonitorsAndCollectGuardedValues()` (preserving reverse frame/monitor unlock order and guarded-register drop order) and `private func resetErrorStacks()` shared by `cleanupFramesOnError()` and `cleanupFramesOnErrorAsync()`; added a concise ordering comment on the helper.
- Tightened zero-external-caller helpers to `private`: `driveAsyncLoop`, `pushEntryFrame`, `cleanupFramesOnError`, `cleanupFramesOnErrorAsync` (verified no callers outside this file; `drainDropsAsync` remains internal for `VMIntrinsicsAndArithmetic.swift`).

### Bugs Fixed or Flagged
- **[Flagged]** `line 211` (`LilaVM.runProgram`, `switch mainResult` `default:`): any result other than `.int32`/`.int64` (e.g. `.void`, or an unexpected/malformed non-void value) silently returns exit code `0`. The type checker currently guarantees `main` returns `Void`/`Int32`/`Int64`, so this is only a defensive fallback, but it is a catch-all `default:` over `VMValue` that masks unexpected state. Left unchanged because replacing it with an explicit `.void` case plus a runtime error on other variants is behavior-changing; recommended fix is `case .void: return 0` and throw `LilaRuntimeError.typeMismatch(...)` for unexpected variants.
- **[Flagged]** `line 9` (`LilaVMReplState`) and `line 51` (`LilaVM`): both are public `@unchecked Sendable` classes with mutable non-synchronized state. In-repo usage is safe (REPL turns are serialized; each VM is driven by one task, with cross-VM `globals` lock-protected), which is now documented above each type, but external callers could still share a session/VM across tasks and race. Left unchanged because enforcing isolation requires an API/ownership redesign beyond this file.

### Deferred for Step 2
- Consider replacing `LilaVMReplState.Snapshot.globalValues: (values: [VMValue?], moved: [Bool])` with a named snapshot struct shared with `VMGlobalStorage.snapshot()` (cross-file type change; not local to this file).
- Optionally tighten `LilaVMReplState.Snapshot`/`LilaVMReplState` public surface after checking external library consumers.

---

## `Sources/LilaCompiler/LilaVM/VMExecutionLoop.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:25 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed the large `BytecodeOp` switch in `runUntilSuspend` by extracting cohesive multi-step branches into `private` helpers (`executeLoadGlobal`, `executeRefField`, `executeAllocPointer`, `executeConvertPointer`, `executeCallIndirect`, `executeCreateInvocation`, `executeReflectMethod`) and a shared `allocateRegionSlot` helper, shrinking the main debug frame and deduplicating the region-slot allocation/GC-threshold path and its magic `256` (`regionGCAllocationThreshold`).
- Deduplicated repeated unwrap/guard chains: `requirePointer` (via small `VMPointerParts` struct), `requireSyncBox`, unified `readField` for struct/object/sync-box uninitialized-field checks, and defaulted `requireCaptureCell`'s common message.
- Replaced `capRegs.compactMap` in the `.createInvocation` path with a throwing `map` using `requireCaptureCell`, so malformed non-cell captures fail explicitly instead of being silently omitted; hardened `.reflectMethod` with a `tid >= 0` check; cleaned up `constructBuffer`'s redundant `Optional(...)` wrapping.
- Rolled back `evaluatingGlobals.insert(gid)` if pushing a comptime lazy-global init frame throws.
- Extracted the mark-and-sweep reachability state/worklist out of `collectRegion` into a file-private `RegionGCMarker` struct (behavior-preserving traversal order and seed order), reducing the debug frame and separating root seeding from value/ref marking.
- Documented the GC ordering invariant in `allocateRegionSlot` (destination register is rooted before GC runs) and the single-call confinement of `RegionGCMarker`. No `@unchecked Sendable` types exist in this file.

### Bugs Fixed or Flagged
- **[Fixed]** `line 411` (`runUntilSuspend` `.createInvocation` case): `capRegs.compactMap` silently dropped any capture register that was not a `.captureCell`, producing an invocation missing captures instead of an error. Replaced with throwing `map` + `requireCaptureCell`.
- **[Flagged]** `line 598` (`enqueueDeinitFrame` / `drainDrops` line 615 / `handleReturn` line 568 / `collectRegion` line 845): `dropStack` has no boundary marker for a suspended deinit frame. While a deinit frame is executing, pending outer actions (including that object's own `.dropFieldsAfterDeinit` and `.disposeRegion`) sit below any new drops; any nested `drainDrops()` call from deinit body cleanup (`enqueueAndDrain`, store/buffer mutations) or from `collectRegion`'s eviction drain will pop and execute those outer pending actions prematurely while the deinit is still running. Left unchanged because a correct fix needs a cross-file drop-stack floor/boundary mechanism (e.g., a sentinel `DropAction` or per-frame floor in `LilaVM`/`VMCallFrame`).
- **[Flagged]** `line 813` (`collectRegion` `.value` traversal `default: break`): GC reachability does not traverse `.syncObject` box fields, `.invocation` args/captures, or `.threadHandle` payloads. Synchronized objects may validly hold isolated objects (and their region-backed values), so values reachable only through these boxes could be missed during region collection. Left unchanged because `VMSynchronizedBox` exposes no field-snapshot API and changing GC reachability semantics needs careful review.
- **[Flagged]** `line 49` (`runUntilSuspend` fall-off-end implicit return): falling off the end of a non-void function returns `.void` silently, unlike `.ret(nil)` at line 483 which raises a `Void`/return-type mismatch error. Current lowering/verification always emits a terminator, so only malformed bytecode can hit this; left unchanged to preserve behavior.
- **[Flagged]** Existing Code Health items #20 (`popRegion` silently tolerates extra pops here at line 363) and #21 (unchecked `fieldIndex`/variant indexing in `readField`/`getUnionField`/`refField`) still apply to this VM loop; left unchanged pending the verifier fixes.

### Deferred for Step 2
- Add a drop-stack boundary/floor mechanism shared between `LilaVM` drop actions and deinit frames so nested `drainDrops()` during deinit or GC cannot process suspended outer cleanup actions.
- Extend `RegionGCMarker` / `VMSynchronizedBox` traversal (with a field snapshot API) and replace catch-all `default:` over `VMValue` in GC and `drainDrops` with explicit cases so new payload-bearing value cases cannot be silently skipped.
- Deduplicate `LilaVM.pushEntryFrame` (`Sources/LilaCompiler/LilaVM.swift`) with `pushCallFrame`'s parameter copy and isolated-region entry push; cross-file cleanup.
- Preserve the existing behavior of an implicit `.void` return on bytecode fallthrough unless the verifier/lowering contract is tightened to require terminators.

---

## `Sources/LilaCompiler/LilaVM/VMIntrinsicsAndArithmetic.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:27 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Decomposed large `handleIntrinsic` cases (`.bufSwap`, `.bufResize`, `.bufTake`, `.bufShiftRight`, `.bufShiftLeft`, `.spawnUnchecked`) into private helpers to shrink the debug dispatcher stack frame; buffer helpers use overflow-safe `Int64` bounds comparisons.
- Deduplicated buffer slot replacement (`setBufferElement`) shared by `mutateBufferAtTarget` and `.bufSet`.
- Extracted scalar `VMValue` ↔ `LilaStdlibIntrinsics.ScalarValue` conversion helpers and shared overflow/division-by-zero error constructors (`integerOverflowError`, `divisionByZeroError`) used by unary and binary arithmetic.
- Extracted recursive `readRefStatic`/`writeRefStatic` `.field` and `.bufferElement` work into private static helpers; added struct/object field bounds checks.
- Replaced catch-all `default:` arms over `LilaBinaryOp` in `checkedIntBinary`/`floatBinary`/`compareValues` with explicit exhaustive cases, and replaced unreachable `fatalError`s inside throwing arithmetic paths with thrown `LilaRuntimeError.invalidControlFlow`.
- Deduplicated equality ref-comparison closure into `valuesAreEqual`.
- Hoisted `module`, `globals`, and `runtimeHost` before `Task.detached` so the detached task never implicitly captures the parent VM (`self`).
- Tightened file-local helpers to `private` after verifying zero external callers (kept `convertNumeric`, `vmValue(from:)`, `evalUnary`, `evalBinary`, and public pointer/ref APIs as-is for `VMExecutionLoop`/other callers).
- Added brief comments for the scalar-intrinsic `default:` classification and the detached-task state hoisting invariant.

### Bugs Fixed or Flagged
- **[Fixed]** `line 322, 335` (`spawnUnchecked`): the `Task.detached` closure implicitly captured `self` via `self.runtimeHost`; hoisted to local `sharedRuntimeHost` and used for both worker and cleaner VMs.
- **[Fixed]** `line 227` (`bufShiftRight` helper `shiftBufferRight`): overflow-prone `Int(len) + 1 <= elems.count` replaced with `len < Int64(elems.count)`; huge positive `len` now traps cleanly instead of overflowing/crashing.
- **[Fixed]** `line 468, 501, 504` (`readRefStatic`/`writeRefStatic` `.field` helpers): added explicit bounds guards before indexing struct/object `fields[idx]` instead of unchecked indexing on malformed field indices.
- **[Fixed]** `line 633, 648, 730` (`checkedIntBinary`/`floatBinary`/`evalBinary`): removed `fatalError(...)` from throwing functions in favor of `throw LilaRuntimeError.invalidControlFlow(...)`; exhaustive `LilaBinaryOp` cases make future operator additions fail to compile.
- **[Fixed]** `line 62` (`consumeInvocationArg`): `ptrBox.isCleanedUp = true` now runs only after `invBox.consume()` succeeds, rather than also marking the pointer box cleaned when consumption fails.
- **[Flagged]** `line 317, 359` (`spawnUncheckedThread` / `LilaThreadCoordinator`): the detached task can finish and call `coordinator.unregisterTask(id:)` before the parent calls `coordinator.registerCancelableTask(id:)`, leaving a stale cancel closure (retaining the completed `Task`) in `activeTaskCancels`; left unchanged because a race-free fix needs a cross-file coordinator registration protocol.
- **[Flagged]** `line 390` (`scalarValue`/`executeScalarStdlibIntrinsic`): `default: return .void` silently coerces non-scalar `VMValue`s to `.void`, letting the stdlib argument check emit a trap with a misleading `actual` type instead of a direct type mismatch; left unchanged to preserve diagnostics.
- **[Flagged]** `line 270, 708, 712` (`formatValue`, `evalBinary` equality via `valuesAreEqual`): `(try? Self.readRefStatic(ref)) ?? .void` silently turns ref-read failures into `.void`; fixing needs throwing ref-read callbacks in `VMValue.format`/`equals` (cross-file).
- **[Flagged]** `line 455` (`readRefStatic` `.global`): `storage.get(gid) ?? .void` masks missing/uninitialized globals as `.void`; left unchanged because intended lazy/missing-global semantics are unclear.
- **[Flagged]** `line 463, 470, 496, 507` (`readRefStatic`/`writeRefStatic` sync field access): `VMSynchronizedBox.getField/setField` (`VMValuesAndBoxes.swift:90,96`) still index `fields[index]` unchecked; this file now guards plain struct/object fields, but the sync-box accessors need their own bounds validation (related to existing CODE_HEALTH #21).
- **[Flagged]** `line 374` (`handleIntrinsic` `default:`): deliberately routes all remaining scalar stdlib intrinsics by name; left as an explicit commented catch-all because enumerating ~90 cases here would duplicate `LilaStdlibIntrinsics` and drift.

### Deferred for Step 2
- Replace `handleIntrinsic`'s scalar-stdlib `default:` delegation with a shared intrinsic classification/descriptor table spanning `IRIntrinsic` and `LilaStdlibIntrinsics`.
- Make `VMValue.format`/`VMValue.equals` ref-read callbacks throwing (or return an explicit failure) so callers can stop swallowing errors with `try? ... ?? .void`.
- Add bounds validation/count access on `VMSynchronizedBox.getField`/`setField` (or validate field indices in IR verification per #21).
- Make `spawnUnchecked`/`LilaThreadCoordinator` task registration and cancellation race-free.
- Decide whether non-scalar arguments to scalar stdlib intrinsics should throw `typeMismatch` directly instead of degrading to `.void`.

---

## `Sources/LilaCompiler/LilaVM/VMValuesAndBoxes.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:29 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Added concise `@unchecked Sendable` safety comments directly above every unchecked type (`VMHeapBox`, `VMCaptureCell`, `VMSynchronizedBox`, `VMInvocationBox`, `VMThreadHandleBox`, `VMRegionHeap`, `VMRef`, `VMPointerTarget`, `VMGlobalStorage`, `VMValue`, `VMCallFrame`). Converted `VMExecutionMode` from `@unchecked Sendable` to real `Sendable` (both payload types—`@Sendable` `OutputHandler` and `ComptimeVMHostProtocol`—are genuinely Sendable) and documented it.
- `VMThreadHandleBox`: replaced catch-all `default:` arms with explicit exhaustive cases in `finish`, `beginJoin`, and `detach`; tightened lifecycle transitions in `markFailed` and `endJoin` (see Bugs Fixed).
- `VMRegionHeap`: deduplicated repeated `id >= 0 && id < slots.count && slots[id].alive` guards into private `slotIfAlive(_:)` and `requireLiveSlot(_:)` helpers used by `readSlot`, `readSlotIfAlive`, `writeSlot`, and `isAlive`.
- `VMGlobalStorage`: deduplicated identical `take`/`markMoved` validation/moved-check chains into a lock-held private `unmovedValue(_:name:)` helper.
- `VMValue` (stack-frame hygiene + deduplication):
  - Extracted the large recursive `equals` object/array/slice branch into `private static equalsObject(...)`, and extracted `format`'s struct/object branches into `private formatStruct(...)` / `private formatObject(...)`, shrinking the recursive `equals`/`format` frames.
  - Deduplicated the identical pointer-target dereference logic (`extractBuf` local function and `derefLocal` local function) into `private static dereferencePointerTarget(_:readRef:)`.
  - Deduplicated struct/object sorted-field formatting into `private formatFieldList(...)` and closure/invocation display-name stripping into `private strippedFunctionName(_:in:)`.
  - `typeName(in:)` and `equalsObject` now guard `tid`/`fid >= 0` before indexing module layout/function arrays (previously only checked the upper bound).
  - `VMSynchronizedBox.setField` now unlocks via `defer`, matching `getField`.
- Added a comment on `builtInHash` discriminant bytes noting they are a stable runtime hash contract and must not be renumbered.

### Bugs Fixed or Flagged
- **[Fixed]** `line 200` (`VMThreadHandleBox.markFailed`): unconditionally overwrote `state` with `.failed`, clobbering terminal states (`.detached`, `.joined`, `.completed`, `.failed`) if a worker task reported failure after the handle was joined/detached. Now only transitions from `.running`/`.joining` (and clears `task` there).
- **[Fixed]** `line 230` (`VMThreadHandleBox.endJoin`): when an awaited join failed, `markFailed` left `state == .failed`, and `endJoin` only converted `.joining -> .joined`, so the handle was never marked consumed and a later join would rethrow the old error instead of reporting already joined/detached (inconsistent with `beginJoin`'s `.failed` branch). `endJoin` now finalizes both `.joining` and `.failed` to `.joined`.
- **[Fixed]** `line 619` (`VMValue.equals` slice branch): `start1 + count <= b1.count` / `start2 + count <= b2.count` used overflow-prone `Int` addition; replaced with `count <= b1.count`, `count <= b2.count`, `start1 <= b1.count - count`, `start2 <= b2.count - count` (equivalent for valid values, safe against overflow).
- **[Fixed]** `line 572` (`VMValue.equals` object branch) and `lines 676-683` (`VMValue.typeName`): negative `IRTypeID`/`IRFuncID` values passed the upper-bound-only `id < count` checks and then trapped on negative array indexing. Added `id >= 0` guards (plus helper `strippedFunctionName` uses the same guard).
- **[Flagged]** `line 90`/`line 94` (`VMSynchronizedBox.getField`/`setField`): `fields[index]` remains unchecked in this non-throwing public API; malformed IR field indices can trap. Existing `docs/CODE_HEALTH.md` item #21 tracks verifier validation of field/variant indices; left unchanged to avoid changing public throwing surface.
- **[Flagged]** `line 724`/`739`/`759`/`761` (`VMValue.format`): layout lookups (`module.structs[tid]`, `module.objects[tid]`, `module.unions[tid].variants[vIdx]`, `fields[...]`) remain unchecked and assume verifier-validated module/field indices; kept non-throwing diagnostic formatter unchanged.

### Deferred for Step 2
- Public tuple-based API surfaces in this file could be replaced with small named public structs for clarity/synthesized `Equatable`/`Sendable`: `VMReflectVariantInfo.fields` (public tuple array with manual `==`), `VMGlobalStorage.snapshot()/restore(_:)` `(values:moved:)` tuple, and `VMInvocationBox.consume()`'s 3-tuple return (public API reshaping, out of Step 1 scope).
- `VMGlobalStorage.set(_:value:)` relies on verified non-negative global IDs (it still does `extendIfNeeded(to: id + 1)` then indexes `values[id]`); tightening it requires deciding on a throwing/preconditioned API, left for Step 2.

---

## `Sources/LilaCompiler/LilaWhereInference/WherePrefixRewriting.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:31 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Replaced catch-all `default:` arms in `WherePrefixRewriter.rewriteType`, `rewriteStmt`, and `rewriteExpr` with explicit exhaustive cases over `LilaType`, `LilaStmt`, and `LilaExpr`, so new compiler AST cases fail to compile until accounted for.
- Removed the redundant early-return leaf-statement switch in `rewriteStmt` (those leaf cases already have no children and are returned unchanged by `mapChildren` + the declaration rewriter).
- Extracted the post-`mapChildren` statement/expression renaming switches into small non-mutating private helpers `renameDecl(_:)` and `renameReferences(_:)` to shrink the recursive `rewriteStmt`/`rewriteExpr` frames under Linux `-Onone` without changing traversal or ordering.
- Added concise invariant comments explaining that declaration/reference renaming applies only to `oldPrefix.`-qualified `where`-scope names and that helper child rewriting is completed by `mapChildren` beforehand.

### Bugs Fixed or Flagged
- None found.

### Deferred for Step 2
- None

---

## `Sources/LilaCompiler/LilaWhereInference/WhereTypeInference.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:33 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Forwarded `registerStrictnessParams` through `checkCallableBodyWithWhere` into its `bindCallableParameters` call, so `where`-bearing callables honor the caller's strictness-registration setting just like the no-`where` path.
- Restored enclosing callable state on throw during `where` checking in `checkCallableBodyWithWhere` (catching around `checkStatementListWithDeclarations` and restoring `savedState` before rethrowing; existing scope-pop defers still unwind the pushed scopes).
- Extracted `promoteLiteralSlot(_:)` to deduplicate the four identical untyped-int/untyped-float default promotions in `promoteDefaultWhereSlots`.
- Decomposed the inline multi-statement branches of recursive `inferWalkStatements` into `inferWalkIfElse`, `inferWalkWhileLoop`, `inferWalkForLoop`, `inferWalkMatchStmt`, and `inferWalkBlock` to shrink the recursive debug stack frame.
- Decomposed the inline non-trivial branches of recursive `inferWalkExpr` into `inferWalkUnary`, `inferWalkSubscriptAccess`, `inferWalkRangeExpr`, and `inferWalkRangeSlice`.
- Flattened `inferWalkForEachLoop` with `forEachElementType(collectionType:mode:ctx:)`, removing an unreachable inner `case .mutableValue` arm and keeping each `LilaForEachMode` case explicit.
- Extracted `inferWalkWhereFunctionCall` out of `inferWalkNamedCall` and merged the two identical `lookupFunctionOrAlias(calleeName)` lookups into one lookup with nested non-generic/generic handling.
- Deduplicated `resolveDeclaredType` / `resolveKnownType` behind `resolveInferenceType(_:ctx:)` with identical fallback behavior.
- Replaced the two copy-pasted `expectedFieldSlot` overloads for `[LilaStructField]` / `[LilaObjectField]` with one generic key-path-based helper and updated both call sites.
- Replaced `compactMap(\.concreteType)` + count check in `inferWalkVariable` with an explicit loop/guards that return `.unknown` on the first non-concrete slot (no silent dropping).
- No `@unchecked Sendable` types, `fatalError`, force unwraps, or `default:` compiler-enum switches in this file.

### Bugs Fixed or Flagged
- **[Fixed]** `line 221` (`checkCallableBodyWithWhere` / `bindCallableParameters`): the enclosing callable's parameters were always registered for strictness when `whereDecls` was non-empty because `registerStrictnessParams` was not accepted or forwarded by the `where` path (the no-`where` path already passed it). Now forwarded from `checkCallableBody`; resolves the strictness-forwarding half of `docs/CODE_HEALTH.md` #16. Affects only monomorphized `registerStrictnessParams: false` callers with `where` declarations (avoids duplicate registrations).
- **[Fixed]** `line 182` (`checkCallableBodyWithWhere`): if `checkStatementListWithDeclarations` threw while the enclosing callable context was isolated into `where` mode, `savedState.restore(...)` at the normal return path never ran, leaving `CheckContext` with cleared `selfMode`/`initState`/isolation/effect state for the `where` scope (scopes were still popped by the existing `defer`s). Added a `do`/`catch` that restores `savedState` before rethrowing; success path is unchanged.
- **[Flagged]** `line 1554` (`inferWalkWhereFunctionCall`, extracted from `inferWalkNamedCall`): existing `docs/CODE_HEALTH.md` #15 remains — whenever an inferred `where` parameter slot is concrete, the argument is walked a second time with the non-unwrapped `updatedSlot` (`pointeeType` asymmetry) and every concrete slot re-walks unconditionally, risking exponential re-traversal on nested calls. Left unchanged because changing the re-walk condition could alter fixed-point inference results/convergence.
- **[Flagged]** `line 1644` (`inferWalkGenericCall`): existing `docs/CODE_HEALTH.md` #16 return-resolution half remains — generic calls pass `resolveReturn: false` so substituted return types skip `resolveKnownType` (unlike generic function aliases in `inferWalkNamedCall`). Left unchanged because normalizing the return type can change inferred application-visible types.
- **[Flagged]** `line 1731` (`inferWalkMethodCall`): for an unmatched method on `.string`, arguments are walked once with `.unknown` at line 1732, then the code falls through the `deref == .string` block and walks them again with `.unknown` at line 1757 after probing abstract/object/union method tables (which should not apply to `String`). Left unchanged because adding an early return changes probing/fallback behavior for builtin string types.
- **[Flagged]** `line 1869` (`inferWalkBinary`): `(try? unifySlot(...)) ?? lSlot` silently treats incompatible operand slots as the left slot, and the concrete-operand fast path at lines 1850–1866 returns `opType` without running `unifySlot`'s literal-compatibility/conflict checks; this is consistent with the walker's best-effort `try?` probing style (e.g. `resolveDeclaredType`, `lookupFieldType`, `bindInferencePattern`), with the full checker validating later. Left unchanged to avoid changing diagnostics/inference.
- **[Flagged]** `line 532` (`collectWhereInferenceTargets`): existing `docs/CODE_HEALTH.md` #14 unchanged — nested `where` declarations are still collected/walked against the outer `where` scope and validated with outer `ctx`.

### Deferred for Step 2
- Existing `docs/CODE_HEALTH.md` #14: resolve nested `where` inference hierarchically (or restrict outer fixed-point collection to direct-scope functions).
- Existing `docs/CODE_HEALTH.md` #15: make the second argument walk conditional on a slot newly becoming concrete and share the `pointeeType ?? pt` unwrapping rule.
- Existing `docs/CODE_HEALTH.md` #16: normalize generic-call return-type resolution via `resolveKnownType` in `inferWalkGenericCall` once behavior impact is reviewed.
- Existing `docs/CODE_HEALTH.md` #4: the inference walkers (including the newly extracted helpers) remain hand-written recursive switches rather than shared visitor/rewriter hooks.

---

## `Sources/LilaCompiler/ReflectMetadata.swift`
- **Status:** Done
- **Date & Time:** 2026-12-18 21:35 EET
- **Verification:** `swift build --build-tests` (0 warnings), `swift test` (568/568 passed in `-Onone`)

### Cleanups Applied
- Replaced catch-all `default:` arms with explicit exhaustive `LilaType` cases in `eraseToRuntimeType` and `resolveNominalInfo` (non-recursive leaf cases return unchanged/`nil`).
- Decomposed the ~160-line `ReflectMetadataTable.resolveNominalInfo` into a short dispatcher plus private helpers in a `private extension ReflectMetadataTable`: `resolveCustomNominalInfo`, `resolveGenericNominalInfo`, `makeNominalInfo`, `makeUnionNominalInfo`, `unionFieldTypes`, and `substitutedFields`. This removes the duplicated `NominalTypeFlags` construction and type-parameter substitution blocks across the generic object/struct/union and base-name/mangled-name branches while preserving lookup order, alias/newtype precedence, field ordering, and the `includeFields == false` fast path (no `substitutionMap` / flattening work).
- Added concise comments documenting reflect-vs-live nominal resolution, scope shadowing order in `exportReflectMetadata`, the base-name-vs-mangled generic lookup asymmetry, and the canonical/declared function-table merge precedence.

### Bugs Fixed or Flagged
- **[Flagged]** `line 188` (`ReflectMetadataTable.lookupFunctionByCanonical`) and `lines 406-412, 510-519` (`LilaTypeEnv.exportReflectMetadata` / `clearDeclarationNamed`): nominal/alias tables are cleared per scope for every declared name (including names declared as functions), but `functionsByKey`/`functionsByCanonical` are never cleared. An inner non-function declaration shadowing an outer function therefore leaves the outer function metadata reachable, and re-declaring a function under the same key leaves the superseded canonical-name entry behind. Separately, `functions` merges declared keys (`functionsByKey`) and canonical names (`functionsByCanonical`) into one dictionary, so a declared-key entry can overwrite an unrelated function's canonical-name entry that `lookupFunctionByCanonical` reads. Left unchanged because fixing requires deciding declared-vs-canonical key separation and shadowing semantics in coordination with `ComptimeVMHost` consumers.
- *(No strictly local correctness fixes were needed; the refactor is behavior-preserving.)*

### Deferred for Step 2
- Deduplicate nominal-info resolution between live-environment `LilaTypeChecker.resolveNominalInfo` (`Sources/LilaCompiler/LilaPointerChecker/PointerTypeValidation.swift`) and snapshot-based `ReflectMetadataTable.resolveNominalInfo` (`ReflectMetadata.swift`): both independently implement alias/newtype/object/struct/union precedence, generic substitution, and mangled fallback, so a rule change can drift between reflect-time and ordinary type checking. Extract a shared resolution helper over a small lookup-source abstraction.
- Audit the public surface of the reflection metadata API (`ReflectStructMeta`, `ReflectObjectMeta`, `ReflectUnionMeta`, `ReflectUnionVariantMeta`, `ReflectNewtypeMeta`, `ReflectFunctionMeta`, `ReflectObjectFieldMeta`, `ReflectMetadataTable`, `exportReflectMetadata()`, lookup/erase helpers) for Step 2 tightening if only `LilaCompiler` internals, `ComptimeVMHost`, and tests consume them; no visibility changes made here.
