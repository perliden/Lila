# Code Health Findings

Findings collected during the statement-only `match` refactor across parser, AST, type checker, module system, and IR lowering.

## 1. Unchecked `.block` case & brittle `default:` switches in `DefiniteReturnAudit`
- **Locations:** `Sources/LilaCompiler/LilaTypeChecker/PostCheckAudits.swift` (`DefiniteReturnAudit.stmtDefinitelyReturns` and `DefiniteReturnAudit.containsTopLevelLoopBreak`)
- **Why it hurts:** Both switches omit `.block(let body)` (unlike `branchAlwaysExits` in `PointerTransfersAndLifetimes.swift`) and use catch-all `default:` arms, so nested `{ ... }` blocks inside functions or loops are silently ignored during definite-return and `while true` break analysis and future `LilaStmt` additions will not trigger compiler exhaustiveness checks.
- **Fix sketch:** Replace `default:` with explicit exhaustive `LilaStmt` cases in both switches and handle `.block(let body)` identically to `.comptimeBlock(let body)`.

## 2. Duplicated control-flow divergence and exit predicates
- **Locations:** `Sources/LilaCompiler/LilaTypeChecker/PostCheckAudits.swift` (`DefiniteReturnAudit.definitelyReturns` / `exprDefinitelyDiverges`) and `Sources/LilaCompiler/LilaPointerChecker/PointerTransfersAndLifetimes.swift` (`LilaTypeChecker.branchAlwaysExits` / `stmtAlwaysExits`)
- **Why it hurts:** Control-flow exit/divergence rules are duplicated across two separate AST walkers that subtly disagree on `.block`, `break`/`continue`, and `while true` loops, causing language rules (like adding/changing control-flow constructs) to require synchronized edits in multiple places.
- **Fix sketch:** Consolidate into a single parameterized control-flow exit helper distinguishing function-level return/divergence from local branch-exit (`break`/`continue`).

## 3. Special-cased `Optional<non-copyable>.isSome()` / `isNone()` across multiple compiler layers
- **Locations:** `Sources/LilaCompiler/LilaTypeChecker/GenericMonomorphization.swift` (`skipAllBuiltInMethods`), `Sources/LilaCompiler/LilaTypeChecker/MemberAndOperatorChecking.swift` (`2b2`), `Sources/LilaCompiler/LilaAST/LoweredASTBuilder.swift` (`convertExpr` `.methodCall`), and `Sources/LilaCompiler/LilaIRLowerer/ExpressionLowering.swift` (`lowerExpr` `.methodCall`)
- **Why it hurts:** Because `skipAllBuiltInMethods` omits all built-in union methods whenever a generic argument is non-copyable or comptime-only, `isSome()`/`isNone()` had to be special-cased separately in type checking, `LoweredASTBuilder`, and IR lowering—bypassing standard method borrow-lock and call-graph tracking.
- **Fix sketch:** Filter out only payload-copying/value-returning methods when monomorphizing built-in `Optional`/`Result` for non-copyable types, allowing tag-only methods (`isSome`, `isNone`, `isOk`, `isErr`) to instantiate and lower through the normal union method pipeline.

## 4. Shotgun surgery & catch-all `default:` in manual AST traversals
- **Locations:** `Sources/LilaCompiler/LilaModuleSystem/ModuleReachabilityAndSort.swift` (`collectCanonicalRefs`, `collectExprReferences`), `Sources/LilaCompiler/LilaTypespecChecker/TypeSubstitution.swift` (`substituteExpr` / `substituteStmt`), and `Sources/LilaCompiler/LilaWhereInference/WhereTypeInference.swift` (`inferWalkExpr`)
- **Why it hurts:** Hand-written recursive `switch` traversals duplicate `LilaASTVisitor` and `LilaASTRewriter`, forcing every AST node addition or removal to be manually updated across a dozen files and risking silently skipped variants under catch-all `default:` arms.
- **Fix sketch:** Express read-only reference collection and AST-preserving rewrites on top of `LilaASTVisitor` and `LilaASTRewriter` (overriding only the hooks that inspect or transform specific nodes), and remove catch-all `default:` arms where full AST coverage is expected.

## 5. Follow-Up Design Item: `sync const ptr T` (Read-Only Monitor Handles)
- **Locations:** `Sources/LilaCompiler/LilaTypeChecker/PolicyValidators.swift` (`PureReadConditionValidator.forbidSyncMutPtrArgument`, `forbidBuiltInContainerCallbackIfSyncMutPtr`), `Sources/LilaCompiler/LilaPointerChecker/PointerTypeValidation.swift` (`containsSyncMutPtr`)
- **Why it matters:** Because `sync mut ptr T` allows calling `mutating fn` even through an immutable `let` parameter without a call-site `mut` marker, Level 1 pure-read conditions must conservatively reject passing `sync mut ptr T` (or containers holding it) to helper functions like `fn isReady(c: sync mut ptr Counter) -> Bool`. Introducing a read-only `sync const ptr T` monitor handle (permitting only non-mutating `fn` calls) would allow read-only monitor helpers to be called cleanly inside conditions without weakening Level 1.
- **Fix sketch:** Add `.sync(isMutable: false)` (`sync const ptr T`) with implicit `sync mut ptr T -> sync const ptr T` read-only coercion and non-mutating-only method gating, then keep Level 1's restriction scoped specifically to `sync mut ptr T`.

## 6. Missing Per-Expression `SourceSpan`s in `LilaTypeChecker` / `LilaCompileError`
- **Locations:** `Sources/LilaCompiler/LilaAST/ASTExprAndStmt.swift`, `Sources/LilaCompiler/LilaTypeChecker/Diagnostics.swift`, `Sources/LilaCompiler/LilaAST/SourceSpan.swift`
- **Why it hurts:** `SourceSpanTable` tracks spans only for top-level statements and declarations (to avoid bloating value-type `LilaExpr`/`LilaStmt` enum frames on `-Onone`), and `LilaCompileError` carries no `SourceSpan`. As a result, sub-expression diagnostics (such as Level 1 condition violations or pointer/effect errors) cannot report exact file/line/column spans of the offending sub-expression.
- **Fix sketch:** Add an optional side-table mapping expression/statement node IDs or parser offsets to `SourceSpan` without enlarging `LilaExpr`, and attach an optional `SourceSpan` wrapper in compiler error reporting.

## 7. Split Mutable-Global Write Effect Checks & `else if` AST Ambiguity
- **Locations:** `Sources/LilaCompiler/LilaTypeChecker/StatementChecking.swift` (`checkMutableLValue`, `.ifElse`), `Sources/LilaCompiler/LilaPointerChecker/PointerConversionAndCalls.swift` (`checkPointerAwareCallArgumentsWithProvenance`), `Sources/LilaCompiler/LilaTypeChecker/LoweringBuilders.swift` (`desugarForEachLoop`), `Sources/LilaCompiler/LilaParser/StatementAndDeclParsers.swift` (`IfStatementParser`)
- **Why it hurts:** (a) Mutable-global `State.Write` checks were previously omitted for `mut` arguments and `for mut` loops because `checkVariableAccessEffects` was called only in `.assignment`, `checkMutableLValue`, and `.take`, creating a shotgun-surgery hazard. (b) `IfStatementParser` desugars `else if` directly into `elseBranch: [.ifElse(...)]`, making `else if cond { ... }` indistinguishable in the AST from `else { if cond { ... } }`.
- **Fix sketch:** Centralize mutable-root global effect verification in a single `checkGlobalWritePath(_ expr: LilaExpr, ...)` helper invoked uniformly at all mutation/borrow/move entry points, and optionally tag `else if` on `.ifElse` or a dedicated flag if diagnostic precision between `else if` and `else { if }` is needed.
