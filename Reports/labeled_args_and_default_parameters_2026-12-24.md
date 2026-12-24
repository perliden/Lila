# Implementation Report: Labeled Function Arguments & Default Parameters

**Date:** 2026-12-24  
**Prompt Archive:** [LABELED_ARGUMENTS_AND_DEFAULT_PARAMETERS.md](../Prompts/LABELED_ARGUMENTS_AND_DEFAULT_PARAMETERS.md)

## Summary

Implemented C#-style optional parameter labels, positional-then-labeled mixing, strict declaration-order checking, and label-gated default parameter values (`name: Type := defaultExpr`) across the LILA frontend, module resolver, type checker, pointer/effect checkers, `where` inference, and IR lowerer.

All labeled arguments and default parameter expressions are completely resolved and erased before IR generation. **`LilaIR`, `LilaBytecode`, `LilaVM`, `LilaCBackend`, and `IRVerifier` required zero changes.**

Existing struct, auto-generated object, and union variant constructor rules (all-positional or all-labeled) were preserved untouched.

## Resolved Design Clarifications

- **A1 (Evaluation Order):** Explicit arguments evaluate strictly left-to-right first, followed by omitted default expressions left-to-right in parameter declaration order (enforced identically in `PointerConversionAndCalls.swift` and `LilaIRLowerer/ExpressionLowering.swift` for both direct calls and `invocation f(...)`).
- **A2 (Conforming Methods & `typespec` Labels):** Matching-arity conforming methods may declare defaults on requirement-matching parameters (extra defaulted parameters still fail conformance arity checking). Generic calls through `T: Spec` resolve labels against the `typespec` requirement's parameter names and are sanitized via `TypespecCallSanitizer` so monomorphizations bypass concrete parameter-label/default rules. Concrete calls resolve against the concrete method's parameter names and defaults.
- **A3 (`where` Scoping for `defaultExpr`):** Default expressions resolve in enclosing scope only: `where` helpers see sibling `where` items + outer module scope; a function's header defaults do not see its own trailing `where` block; object `where` items are visible only to `isolated` method defaults (not `public`, `private`, or `init`).
- **A4 (`@strictness` `usedEffects`):** Side effects inside `defaultExpr` are folded into the callee's `usedEffects` during declaration-time checking so `[missingSideEffects]` suggestions and `[broadSideEffects]` checks reflect default expressions.

## Changes Made

### AST, LoweredAST, Rewriter & Diagnostics
- `Sources/LilaCompiler/LilaAST/ASTDeclarations.swift`: Added `LilaCallArgOrigin` (`.source`, `.defaultArg`, `.typespecResolved`), `LilaCallArg.origin` (with `isDefault` / `isTypespecResolved`), and `LilaParam.defaultValue` (with custom `hash(into:)`, `withType(_:)`, `strippingDefault()`).
- `Sources/LilaCompiler/LilaAST/ASTExprAndStmt.swift`: Added `defaultArgIndices: [Int]` to `LilaExpr.createInvocation`.
- `Sources/LilaCompiler/LilaAST/LoweredAST.swift` & `LoweredASTBuilder.swift`: Propagated `isDefault` on `LoweredCallArg` and `defaultArgIndices` on `LoweredExprKind.createInvocation`.
- `Sources/LilaCompiler/LilaAST/ASTVisitorAndRewriter.swift`: Updated `rewriteParam`, `rewriteCallArg`, `LilaStmt.walkChildren` (via `walkParamDefaults`), and `.createInvocation` handling.
- `Sources/LilaCompiler/LilaTypeChecker/Diagnostics.swift`: Added 9 diagnostic cases and messages: `positionalArgumentAfterLabeled`, `outOfOrderArgumentLabel`, `unknownArgumentLabel`, `duplicateCallArgumentLabel`, `defaultedParameterPassedPositionally`, `missingRequiredArgument`, `labeledArgumentOnFunctionValue`, `disallowedDefaultParameter`, and `defaultValueReferencesParamOrSelf`.
- `Sources/LilaCompiler/DiagnosticSyntaxSpans.swift` & `DiagnosticSourceSpan.swift`: Added `callArgument` syntax span tracking and updated `.createInvocation` anchors.

### Parser
- `Sources/LilaCompiler/LilaParser/ExpressionParsers.swift`: Recorded `callArgument` spans in `CallArgsParser`; passed `defaultDisallowedContext: "closures"` in `parseClosureExpr`.
- `Sources/LilaCompiler/LilaParser/StatementAndDeclParsers.swift`: Added optional `:= Expr` parsing and disallowed-context checks (`closures`, `operators`, untyped `where`, `take comptime`, `var`, direct `mut T`) in `ParamListParser` while keeping 1-token `:` lookahead (excluding `:=`) for contextual keyword labels (`take`, `view`, `const`, `sync`, `link`).
- `Sources/LilaCompiler/LilaParser/TypespecAndGenericParsers.swift`: Disallowed defaults on `typespec` requirements.
- `Sources/LilaCompiler/LilaParser/LexiconAndPrimitives.swift`: Rejected defaults in function types (`(Int := 1) -> Int` and `(x: Int := 1) -> Int`).

### Module System
- `Sources/LilaCompiler/LilaModuleSystem/ModuleTypeResolution.swift`: Added `validateDefaultExprNoParamOrSelfRefs` (respecting inner shadowing) and resolved `defaultValue` in callee scope.
- `Sources/LilaCompiler/LilaModuleSystem/ModuleResolver.swift`: Passed `fnComptimes` in `localScopes` when resolving top-level `fn` parameter defaults.
- `Sources/LilaCompiler/LilaModuleSystem/ModuleReachabilityAndSort.swift`: Walked `param.defaultValue` during reachability and dependency sorting for functions, union methods, and object `init`/methods.

### Type Checker & Pointer Checker
- `Sources/LilaCompiler/LilaTypeChecker/CallArgumentResolution.swift` *(new)*: Centralized `ResolvedCallArgSlot`, `DefaultArgEvalContext`, `resolveCallArguments` (stripping resolved labels), `attachCallArgSpan`, `validateDefaultParamPosition`, `withCalleeDefaultScope`, `checkCallableParamDefaults`, `validateSingleParamDefault` (declaration-time effect bound, `@lifetime(immortal)` local provenance, and `usedEffects` folding), `TypespecCallSanitizer` (exact AST node matching), and generic template sanitization helpers.
- `Sources/LilaCompiler/LilaTypeChecker/LilaTypeChecker.swift`: Added `abstractTypespecMethodCalls` to `CallableFrame`.
- `Sources/LilaCompiler/LilaTypeChecker/TypeEnv.swift`: Made `rawBody`/`rawWhereDecls` (`CheckedFunctionSig`), `methods`/`rawMethods` (`CheckedUnionDef`), and `initializer`/`methods`/`rawMethods` (`CheckedObjectDef`) mutable for template sanitization.
- `Sources/LilaCompiler/LilaTypeChecker/ScopeResolution.swift`, `TypeSubstitution.swift`, `StatementChecking.swift`, `TypeDeclChecking.swift`: Preserved/substituted `defaultValue`, validated resolved `mut T` aliases and entry `fn main()` via `validateDefaultParamPosition`, ran `checkCallableParamDefaults` prior to `containsComptimeControlFlow` early returns, and sanitized generic templates when abstract `typespec` calls were recorded.
- `Sources/LilaCompiler/LilaPointerChecker/PointerConversionAndCalls.swift`: Added `defaultContext` to `checkPointerAwareCallArguments*`, evaluated explicit slots left-to-right before `.defaultArg` slots inside `withCalleeDefaultScope`, and preserved `origin`.
- `Sources/LilaCompiler/LilaTypeChecker/CallChecking.swift`, `ExpressionChecking.swift`, `MemberAndOperatorChecking.swift`, `ConstructorAndInferenceChecking.swift`, `GenericMonomorphization.swift`: Wired `resolveCallArguments`, `defaultContext`, explicit-only generic inference, full-length provenance/local-safety/exclusivity checks, `typespec` bypass flag on monomorphized calls, and `.labeledArgumentOnFunctionValue` on function-value/closure calls.
- `Sources/LilaCompiler/LilaWhereInference/WhereTypeInference.swift`: Added `paramDefaults` to `InferredWhereFunc` and mapped labeled arguments/omitted defaults via `mapCallArgIndices`.

### IR Lowerer (No IR/VM/CBackend Changes)
- `Sources/LilaCompiler/LilaIRLowerer/FunctionLowerer.swift`: Added `isLoweringDefaultArg` and `lookupBindingForCurrentExpr(_:)` so caller local variables never shadow callee-scoped globals or functions when lowering default expressions.
- `Sources/LilaCompiler/LilaIRLowerer/ExpressionLowering.swift`: Updated `lowerCallArgs` and `lowerCreateInvocation` to evaluate non-default slots left-to-right first, then default slots left-to-right under `isLoweringDefaultArg = true`.

### Tests
- Updated `Tests/LilaStep6Tests.swift:164` to assert `.labeledArgumentOnFunctionValue`.
- Updated `Tests/LilaStdlibTests.swift:427` to assert `.unknownArgumentLabel(callable: "std.collections.Array<Int64>.remove", label: "wrongLabel")`.
- Added `Tests/LilaLabeledArgsAndDefaultsTests.swift` (28 tests) covering the full Must Accept and Must Reject matrix from Spec §7, exact `LilaCompileError.Kind` and `SourceSpan` assertions, and clarifications A1–A4.

### Documentation
- Updated `docs/LANGUAGE_REFERENCE.md` (§3, §5, §10, §11, §12).
- Updated `docs/language/FORWARD_PIPE.md`, `docs/language/CLOSURES.md`, `docs/language/WHERE_MODULES.md`, `docs/language/TYPESPECS_AND_GENERICS.md`, `docs/language/SIDE_EFFECTS.md`, `docs/language/INVOCATIONS_AND_THREADS.md`, and `docs/language/STRICTNESS_LEVELS.md`.

## Verification Notes

- `swift build --build-tests`: succeeded with **0 warnings** across all library, executable, and test targets.
- Full `swift test` suite (debug `-Onone` mode): **909 / 909 passed, 0 failures** (including all 28 new tests in `Tests/LilaLabeledArgsAndDefaultsTests.swift` and updated assertions in `Tests/LilaStep6Tests.swift` and `Tests/LilaStdlibTests.swift`).
- Note: On an earlier run before the final pass, `LilaChannelsTests.testMpmcLastReceiverDropFifoDeinitAndBlockedSenderWake` exhibited a pre-existing timing flake where `senderThread`'s `WorkItem(id: 99)` `deinit` printed before `main`'s `println("--joined--")` after `mpmc.closeReceiver(take rx2)`. No channel, thread, or VM code was modified.
