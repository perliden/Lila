# LILA Compiler Architecture Cleanup Specification

**Status:** Proposed Roadmap (following Baseline Cleanup Batches 1–5)  
**Scope:** `Sources/LilaCompiler/` and `Sources/LilaCLI/` (50,585 LOC after baseline cleanup)  
**Audience:** Language designers, compiler contributors, and backend implementers

---

## Executive Summary

Following the structural analysis of the type checker, we audited all major subsystems of the LILA compiler (`LilaAST`, `LilaParser`, `LilaModuleSystem`, `LilaTypeChecker` / `LilaPointerChecker` / `LilaTypespecChecker` / `LilaWhereInference` / `LilaStrictnessChecker`, `LilaIR` / `LilaIRLowerer` / `LilaBytecode`, `LilaVM` / `LilaVMComptimeEvaluator` / `LilaRuntime` / `LilaStdlibIntrinsics`, and `LilaCLI`).

We completed five incremental, behavior-preserving cleanup batches across the codebase (~1.6k net LOC removed across 50,585 remaining lines, latent bugs fixed, 512/512 tests passing). However, those localized cleanups intentionally left deeper architectural boundaries intact so semantics stayed unchanged.

This specification captures the **larger structural problems** that still create friction when adding language features or new backends, and outlines concrete, phased sketches to fix each one safely.

> [!IMPORTANT]
> Any future refactoring of `CheckContext` or recursive checking passes **must account for Linux `-Onone` stack-frame sizing** under Swift Concurrency's 8 MB worker-thread stack limit (detailed in §5.1).

---

## 1. Completed Cleanup Baseline (Batches 1–5)

Before undertaking the larger architectural phases below, five localized cleanup batches have already landed and been verified with `swift build` (0 warnings) and `swift test` (512/512 passing, 0 failures):

| Batch | Subsystem | Key Cleanups & Bug Fixes Completed |
| --- | --- | --- |
| **1** | **Type Checker Ecosystem** | Replaced the 57-field `SavedContextState` mirror with `CheckContext` self-copy snapshotting while keeping direct stored properties and preserving the 11 program-level fields; added `CheckedVarBinding.withInvocationState` (fixing dropped `localProvenance` / `isTakeParam`); introduced `FlowSnapshot` (`joinIfElse`, `joinArms`) and `checkLoopBody` across `if`/`while`/`for`/`match`; added `LilaType.anyChild(_:)` and lightweight `NominalTypeFlags` + `resolveNominalInfo` (replacing duplicated range strings and nominal walks); extracted `persistWhereScopeSymbols` and deleted duplicate `typeReferencesAnyParam`; fixed missing resets and `isMutable` preservation in `GenericMonomorphization`. |
| **2** | **Parser & AST** | Added `LilaLexicon.matchContextualKeyword` and `parseDelimitedList`; consolidated radix parsing (`0b`/`0o`/`0x`), `where`-clause parsing (`parseOptionalWhereBlock`), and object modifier parsing (`parseObjectModifierKeyword`); removed dead parser helpers (`isInlineSpace`, `skipBlockComment`); fixed unreachable `case "isolated":` in `WhereDeclarationParser`; added `LilaType.formatEffectPrefix`. |
| **3** | **Module System** | Introduced generic `OpenBindings<Tag>` replacing 8 duplicated fields in `LilaOpenScope` and unifying `applyResolvedOpen` / `collectFromOpenBindings`; removed dead fields (`loadedStdlibFiles`, `openScopeID`, `reexportedUnionVariants`, `isModuleConst`, `isComptimeFunc`); factored `LilaModuleNode` lookup/canonical helpers and `ModuleLoader.readAndAppendFile`; consolidated `ModuleResolver` expression/param/visibility helpers and fixed duplicate `lookupUnqualified` calls. |
| **4** | **IR, Bytecode & IR Lowerer** | Replaced tuple-based `switchTag` cases with `IRSwitchCase` and `BytecodeSwitchCase`, eliminating manual `Equatable` conformances in `LilaIR` and `LilaBytecode`; aligned `BytecodeModule.typeNeedsDrop(.buffer)` with `IRModule`; fixed `IRModule.dump()` to label isolated objects; removed dead state (`objectFieldDefaults`, `nextScopeDepth`, `VarSlot.scopeDepth`) and negative `globalID` sentinels (`PendingInit`); grouped self metadata into `SelfContext`; fixed `lowerInteractiveTurn` prologue ordering & duplicate `finish()`; updated `CaptureAnalyzer` for `.block`/`.comptimeBlock`/`.optionalTake`; unified `.forLoop`/`.forRangeLoop` and extracted pointer/match/field/constructor helpers. |
| **5** | **VM, Comptime, Runtime, Intrinsics & CLI** | Unified async VM execution and async drop draining (`driveAsyncLoop`, `drainDropsAsync`); added `VMPointerTarget.asVMRef` and routed `.callIndirect`/`.builtinCompare`/`.builtinHash` through `readPointerTarget` (enforcing isolated-slot liveness); extracted buffer mutation, invocation consumption, overflow/trap error, and integer binary helpers; removed unused `typeEnv` from `vmValueToExpr`; used dynamic `ReflectPointerAccess` variant lookup in `ComptimeVMHost`; unified `LockedBox<Value>` and `requireExistingPath`; merged REPL multiline scanning into one pass and fixed `-- --help` forwarding in `LilaCLI`. |

---

## 2. Cross-Cutting Structural Problem: Missing AST Visitor / Rewriter Infrastructure

### Problem

`LilaStmt`, `LilaExpr`, and `LilaType` currently have no shared recursive traversal or rewriting abstraction. Instead, at least seven subsystems manually re-implement switches over the entire AST:

1. `ModuleResolver` (`ModuleResolver.swift`, 2,813 LOC)
2. `LilaTypeChecker` (`StatementChecking.swift` / `ExpressionChecking.swift` / `PatternMatchingAndUnions.swift`)
3. `WherePrefixRewriting` (`WherePrefixRewriting.swift`, 528 LOC)
4. `LilaStrictnessChecker` (`LilaStrictnessChecker.swift`, 479 LOC)
5. `LilaVMComptimeEvaluator` (`lowerStmts` / `lowerExpr` in `LilaVMComptimeEvaluator.swift`)
6. `CaptureAnalyzer` (`CaptureAnalysis.swift`, 230 LOC)
7. `LilaIRLowerer.scanAndRegisterTypeSkeletons` (`LilaIRLowerer.swift`)

Every time a new AST node is added (for example `.block`, `.forRangeLoop`, `.optionalTake`, or `.constructObjectDirect`), one or more of these ad-hoc switches silently falls into `default: break` or `default: return expr`, causing latent bugs in capture analysis, nested type discovery, strictness checking, or comptime folding.

### Fix Sketch

Introduce two small, compiler-wide utilities in `Sources/LilaCompiler/LilaAST/`:

```swift
public protocol LilaASTVisitor {
    mutating func visitStmt(_ stmt: LilaStmt) throws -> Bool // false skips default child walk
    mutating func visitExpr(_ expr: LilaExpr) throws -> Bool
}

public protocol LilaASTRewriter {
    mutating func rewriteStmt(_ stmt: LilaStmt) throws -> LilaStmt?
    mutating func rewriteExpr(_ expr: LilaExpr) throws -> LilaExpr?
}

extension LilaStmt {
    public func walkChildren(_ visitor: inout some LilaASTVisitor) throws { ... }
    public func mapChildren(_ rewriter: inout some LilaASTRewriter) throws -> LilaStmt { ... }
}

extension LilaExpr {
    public func walkChildren(_ visitor: inout some LilaASTVisitor) throws { ... }
    public func mapChildren(_ rewriter: inout some LilaASTRewriter) throws -> LilaExpr { ... }
}
```

- Exhaustive switches inside `walkChildren` and `mapChildren` (with **no `default:` case**) turn missing new AST cases into compile-time Swift errors in one central place.
- `CaptureAnalyzer`, `LilaIRLowerer.scanAndRegisterTypeSkeletons`, `WherePrefixRewriting`, `LilaStrictnessChecker`, and `LilaVMComptimeEvaluator`'s recursive identity rewriting become tiny 30–80 line passes that override only the nodes they inspect or transform.
- Complement `LilaType.anyChild(_:)` with `LilaType.mapChildren(_:)` so type substitution and type erasure no longer repeat structural switches.

---

## 3. Parser & AST (`LilaParser/`, `LilaAST/`)

Largest files: `StatementAndDeclParsers.swift` (2,184 LOC), `LexiconAndPrimitives.swift` (1,644 LOC), `ExpressionParsers.swift` (750 LOC), `ASTExprAndStmt.swift` (534 LOC), `ASTTypesAndEffects.swift` (490 LOC).

### Structural Problems

1. **No `SourceSpan` on AST Nodes or IR/VM Diagnostics:** `LilaParseError` reports line/column offsets during parsing, but once AST nodes are constructed, location metadata is discarded. Type errors, pointer/lifetime diagnostics, and VM runtime traps cannot point to source files/lines/columns without guessing or passing strings around.
2. **Mixed Surface AST & Lowered-Only Nodes:** `LilaExpr` and `LilaStmt` mix parsed user syntax (`.closureExpr`, `.arrayLiteral`, `.subscriptAccess`, `.rangeExpr`, `.rangeSlice`, `.genericCall`, `.qualifiedVariant`, `.variantCandidates`, `.forEachLoop`, `.subscriptAssignment`, `.documented`) with checker-lowered forms (`.loweredClosure`, `.constructBuffer`, `.constructObjectDirect`, `.functionRef`, `.intrinsicCall`). `LilaIRLowerer` and `CaptureAnalyzer` must still carry throw-on-unlowered `case` branches for surface nodes.
3. **Character-by-Character Substring Parsing Without Pre-Lexed Token Stream:** Parsing works directly against `Substring` indices (`skipWhitespace`, `skipIdentifier`, speculative backtracking). Every lookahead or contextual keyword check re-scans comments and whitespace, inflating `StatementAndDeclParsers.swift`.

### Fix Sketch

- **Token Stream Front-End:** Split `LilaLexer` into an explicit `[Token]` producer with `TokenKind` + `SourceSpan(file:line:column:length)`. Parser combinators then consume tokens in O(1) without repeated whitespace/comment skipping.
- **Attach `SourceSpan` Metadata:** Wrap statements/expressions in lightweight spanned containers (or side-table node IDs to avoid bloating value-type AST enums and Swift debug stack frames).
- **Split `SurfaceAST` vs `LoweredAST` (or Checked Typed AST):** Desugar `.forEachLoop`, `.subscriptAssignment`, `.arrayLiteral`, `.closureExpr`, `.genericCall`, and `.qualifiedVariant` at the end of type checking into a strictly smaller `CheckedStmt` / `CheckedExpr` representation where unlowered cases do not exist.

---

## 4. Module System (`LilaModuleSystem/`)

Largest files: `ModuleResolver.swift` (2,813 LOC), `ModuleTreeBuilder.swift` (1,564 LOC).

### Structural Problems

1. **2,813-LOC Monolithic `ModuleResolver`:** `ModuleResolver` mixes qualified/unqualified symbol resolution, visibility enforcement, `where`-scope lookup, operator/subscript/collection desugaring hints, closure capture/open-visibility capture, and diagnostic reporting in one massive file.
2. **Duplicated Symbol Resolution Logic Between Module Resolution & Type Checking:** `ModuleResolver` resolves module aliases, re-exports, and `open` imports and rewrites AST names before the type checker runs, yet `ScopeResolution.swift` (2,668 LOC) repeats raw vs committed symbol resolution and `open` visibility checks because monomorphization, `where` inference, and reflection inspect raw module scopes again later.
3. **Whole-Program Rebuilding on Multi-File Changes:** Module loading, tree building, and resolution operate as a single-shot whole-program pass without module interface summaries.

### Fix Sketch

- **Split `ModuleResolver` by Phase & Kind:** Separate (a) declaration table construction (`ModuleScopeIndex`), (b) statement/declaration header rewriting, (c) expression name qualification, and (d) visibility validation into focused files under 500 LOC each.
- **Unify Name Lookup Behind a `SymbolTable` Service:** Retain resolved `ModuleNode` / `OpenBindings` indexes inside a queryable `ProgramSymbolIndex` shared directly with `LilaTypeChecker` and `ComptimeVMHost`, eliminating ad-hoc canonical name string splitting/mangling during later passes.

---

## 5. Type Checker Ecosystem (`LilaTypeChecker/`, `LilaPointerChecker/`, `LilaTypespecChecker/`, `LilaWhereInference/`)

This subsystem accounts for more than half of the compiler (~26k LOC across 23 files), led by `ScopeResolution.swift` (2,668 LOC), `StatementChecking.swift` (2,180 LOC), `GenericMonomorphization.swift` (1,875 LOC), `CallChecking.swift` (1,735 LOC), `TypeEnv.swift` (1,552 LOC), `MemberAndOperatorChecking.swift` (1,534 LOC), `PointerTypeValidation.swift` (1,462 LOC), `WhereTypeInference.swift` (1,420 LOC), and `ExpressionChecking.swift` (1,411 LOC).

### 5.1 Monolithic `CheckContext` & the Linux `-Onone` Stack-Frame Constraint

- **Remaining Structural Issue:** Batch 1 replaced the duplicated `SavedContextState` mirror with `typealias SavedContextState = CheckContext`, preventing field-drift bugs, yet `CheckContext` still bundles 50+ unrelated concerns: symbol environments (`env`), generic substitutions (`activeTypeParams`, `typeParamBounds`), callable contracts (`currentReturnType`, `currentSelfType`, `allowedEffects`), flow-sensitive ownership (`movedVars`, `initializedFields`, `activeBorrowLocks`), closure capture state, `where` inference state, and monomorphization worklists. Entering a callable, closure, loop, or monomorphized body still copies the entire `struct`.

> [!WARNING]
> **Critical Discovery (`-Onone` Linux 8 MB Stack Limit):** During Batch 1, wrapping `CheckContext`'s stored properties in computed forwarding properties (`get { state.field } set { state.field = newValue }`) caused Swift's debug compiler (`-Onone`) to inflate the stack frames of recursive functions like `checkStatement` and `checkExprFullInner` (~135–152 KB per frame), triggering a `SIGSEGV` stack overflow on deep generic recursion tests (`infiniteMono` at depth 32 on Linux Concurrency worker threads with an 8 MB stack). Embedding full `CheckedObjectDef` values inside local helper return tuples had a similar frame-size multiplier.

- **Fix Sketch (Stack-Safe Decomposition):**
  1. Extract global/program-wide mutable caches, `LilaTypeEnv`, warning sinks, and monomorphization queues out of value-copied frames into a **`final class ProgramCheckState`** (single reference pointer `8 bytes` on the stack, zero CoW copying at frame boundaries).
  2. Keep **`struct CallableFrame`** small (return type, effect/purity contract, `self` mode, active generic map, `local` lifetime) and pass it `in` or save/restore only when entering a callable—never across every expression call.
  3. Keep **`struct FlowState`** strictly scoped to statement-level flow tracking (moves, field init, borrow locks, unexamined results, static invocation uniqueness).
  4. Never turn fields of heavily recursive value-type checker functions into computed accessor proxies; store flat references/small structs cleanly so `-Onone` frame sizes stay tiny.

### 5.2 Unified Type Resolution & Exclusivity Constraints

- **Problem:** `ScopeResolution.swift` (2,668 LOC) maintains two parallel type resolvers (`resolveType` on committed `TypeEnv` scopes vs `resolveTypeRaw` / uncommitted multi-pass declarations). Additionally, five manual `saveState()` / `defer { restoreState(...) }` sites capture `ctx` in nested helper closures, which causes Swift Law of Exclusivity conflicts if wrapped in `inout` higher-order `withSavedState` helpers.
- **Fix Sketch:** Define a small `protocol TypeLookupProvider` implemented by `CommittedScopeLookup` and `RawDeclLookup`, unify type resolution behind a single walker parameterized by `lookup: any TypeLookupProvider`, and convert those nested helpers into `static` / explicit-parameter functions taking `inout ProgramCheckState` + `CallableFrame`.

### 5.3 Full `FlowState` Lattice & Higher-Order Control-Flow / Callable Wrappers

- **Problem:** Batch 1 introduced `FlowSnapshot` (`joinIfElse`, `joinArms`) and `checkLoopBody` for branches, matches, and loops, eliminating the worst copy-paste drift. However, `FlowSnapshot` currently saves/restores fields directly on `CheckContext`, and callable checking (free functions, methods, initializers, destructors, operators) still repeats parameter validation, void/`comptime` rejection, lifetime validation, effect resolution, and definite-return checks across `TypeDeclChecking.swift`, `ScopeResolution.swift`, and `GenericMonomorphization.swift`.
- **Fix Sketch:** Promote `FlowSnapshot` into the canonical `var flow: FlowState` property with `enterLoop()`, `exitLoop()`, `branch()`, and `join(_:)`; extract a unified `checkCallableBody(signature:params:selfMode:body:)` wrapper that owns callable frame entry/exit and definite-return verification.

### 5.4 Separating Policy Rules & AST Desugaring from Traversal

- **Problem:** `StatementChecking.swift` (2,180 LOC), `CallChecking.swift` (1,735 LOC), `MemberAndOperatorChecking.swift` (1,534 LOC), and `ExpressionChecking.swift` (1,411 LOC) simultaneously execute type inference, ownership transfer, escape/isolation checking, borrow lock exclusivity (`LilaPointerChecker`), effect/purity checks, strictness linting, and AST rewriting (creating synthetic temporaries, `.loweredClosure`, `.intrinsicCall`, `.constructObjectDirect`, `.forRangeLoop`, operator-to-method calls).
- **Fix Sketch:**
  - Isolate **policy validators** (`BorrowLockValidator`, `IsolationTransferValidator`, `EffectContractValidator`) called at explicit semantic hooks rather than inline conditionals.
  - Isolate **AST lowering builders** (`ClosureLifter`, `RangeAndLoopDesugarer`, `OperatorRewriter`) so checking builds type annotations/side-tables first and a dedicated post-check lowering pass emits lowered AST nodes.
  - Move post-check structural audits (definite return, unused bindings / `LilaStrictnessChecker`, signature visibility leaks) out of inline flags into dedicated passes over the checked AST.

### 5.5 Centralized Cycle-Guarded Type Visitor / Transformer

- **Problem:** Batch 1 unified `containsAnyTypeParam`, `containsComptimeOnlyType`, `containsSelfType`, and lightweight nominal checks (`resolveNominalInfo`). Several deeper walks in `PointerTypeValidation.swift`, `TypeSubstitution.swift`, `TypespecCapabilities.swift`, and `EffectsAndAssignability.swift` still write explicit recursive switches over `LilaType` and manually track `visited: Set<String>` cycle guards.
- **Fix Sketch:** Extend `LilaType.anyChild` with `LilaType.mapChildren` and a generic `NominalCycleWalker` helper encapsulating recursive structural visitation with memoized cycle detection.

### 5.6 Diagnostic Catalog (`Diagnostics.swift`)

- **Problem:** `Diagnostics.swift` (498 LOC) defines typed error enums, yet pointer/isolation/typespec/strictness files format dozens of multi-sentence diagnostic strings inline (`"cannot ... because ..."`), coupling semantic rules to exact error prose.
- **Fix Sketch:** Move recurring message templates into `DiagnosticBuilder` factory methods and structured `LilaCompileError` cases, keeping existing user-facing strings stable while decluttering checker logic.

---

## 6. IR, IR Lowerer & Bytecode (`LilaIR.swift`, `LilaBytecode.swift`, `LilaIRLowerer/`)

Largest files: `ExpressionLowering.swift` (1,654 LOC), `LilaIR.swift` (1,064 LOC), `LilaIRLowerer.swift` (862 LOC), `StatementLowering.swift` (657 LOC), `LilaBytecode.swift` (587 LOC), `FunctionLowerer.swift` (477 LOC).

### Structural Problems

1. **Imperative Drop, Unwind & Monitor Stack Bookkeeping:** `FunctionLowerer` manually tracks four parallel mutable stacks during lowering (`scopeStack`, `stmtTempStack`, `activePartialTemps` paired with explicit `pushDropGuard`/`popDropGuard` opcodes, and `heldMonitors` for `synchronized object` unlocking on `return` and `try` early exits). An early return, `break`, `continue`, or nested `try` inside a partial expression must manually call the right combination of `flushCurrentTempFrame`, `emitCleanupAllScopes`, and `emitUnwindCleanup`.
2. **Repeated `IRModule` / `BytecodeModule` Layout Queries:** `IRModule` and `BytecodeModule` duplicate layout tables (`structs`, `objects`, `unions`, `globals`, `*IDByName`) and `typeNeedsDrop` switches. Now that Batch 4 aligned `.buffer` drop behavior, keeping two independent implementations remains fragile.
3. **Lowering Interleaved with Monomorphized Name Resolution & Type Inference:** `LilaIRLowerer.inferExprType` and `FunctionLowerer.exprLilaType` still re-infer `LilaType` from unannotated `LilaExpr` nodes (`.` variables, member access, calls) during IR generation because the AST does not retain resolved `LilaType` per expression node.
4. **No Post-Lowering IR / CFG Verifier Pass:** Lowered `IRModule` functions have no structural verification pass before bytecode emission or future C/LLVM native codegen (checking register definitions before uses, basic-block terminator completeness, `pushDropGuard`/`popDropGuard` balance, and `lockMonitor`/`unlockMonitor` pairing).

### Fix Sketch

- **Shared `ModuleLayoutTable`:** Extract struct/object/union/global metadata and `typeNeedsDrop` into a shared `IRLayoutTable` referenced by both `IRModule` and `BytecodeModule` (instead of copying 8 arrays/dictionaries in `LilaBytecodeCompiler.sync`).
- **Typed Expressions Before Lowering:** Record a `[ExprID: LilaType]` side-table (or `TypedExpr`) during type checking so `FunctionLowerer` reads exact resolved expression types instead of maintaining fragile partial heuristics (`inferExprType`, `exprLilaType`, `inferFunctionSignature`).
- **Lexical Region / Unwind IR Scopes (`CleanupScope`):** Model drop guards, monitor locks, and isolated region enter/exit as explicit lexical cleanup scopes in `FunctionLowerer` (`withCleanupScope`), emitting unwind edges mechanically for `return`, `break`, `continue`, and `try`.
- **Add `IRVerifier.verify(_:)`:** Run a fast linear CFG/register/guard sanity check in debug builds and test suites prior to bytecode compilation and future `3a`/`3b` native backends.

---

## 7. VM, Comptime Evaluator, Runtime, Intrinsics & CLI

Largest files: `LilaVMComptimeEvaluator.swift` (1,086 LOC), `VMIntrinsicsAndArithmetic.swift` (853 LOC), `VMValuesAndBoxes.swift` (831 LOC), `VMExecutionLoop.swift` (800 LOC), `LilaStdlibIntrinsics.swift` (737 LOC), `LilaRuntime.swift` (593 LOC), `LilaCLI/main.swift` (314 LOC).

### Structural Problems

1. **`VMValue` Tagged Boxing & Heap Allocation Overhead:** Every value in registers (`[VMValue]`), arrays (`[VMValue?]`), and fields is a large Swift indirect enum carrying heap boxes, locks, and reflection descriptors. Fine for correctness tests and comptime, but `Array<T>` storage mutates by copying `[VMValue?]` slices inside `VMHeapBox` / `VMRef` read-modify-write cycles.
2. **`ComptimeVMHost` Mutating `IRModule`/`BytecodeModule` On-The-Fly:** Evaluating `reflect.fields` / `reflect.variants` / `annotations` dynamically synthesizes missing `Array<...>` object layouts directly into `lowerer.module` and hot-swaps `vm?.updateModule(synced)`. Meanwhile `ComptimeVMHost` reaches back into raw `LilaTypeEnv` scopes (`lookupStruct`/`lookupObject`/`lookupUnion`/`eraseToRuntimeType`), coupling VM execution tightly to type-checker internals.
3. **Sync vs Async Execution Entry Divergence & Comptime Restrictions:** `runSync` and `runAsync` now share `driveAsyncLoop`, yet comptime checks (`if mode.isComptime { throw ... }`) are scattered across individual opcodes and intrinsics rather than validated up front or enforced through a capability table on `VMExecutionMode`.
4. **Positional Buffer Storage Representation for Structured Data:** Several intrinsics (`ioReadLine`, `fsReadText`, `fsListDir`, `envGet`, `envCwd`, `envSetCwd`) communicate status + payload back to LILA stdlib via untyped `[String]` buffers (`["ok", ...]`, `["not_found", path]`), relying on undocumented index conventions synced manually with `.lila` stdlib wrappers.

### Fix Sketch

- **Decouple Reflection Snapshot From `LilaTypeEnv`:** Have the type checker export a read-only `ReflectMetadataTable` (and pre-register reflection array layouts alongside `ReflectPointerAccess` in `LilaIRLowerer`) so `ComptimeVMHost` never mutates `IRModule` mid-instruction or depends on live `LilaTypeEnv` state.
- **Pre-Check Runtime-Only Opcodes & Capability Matrix:** Tag `IRIntrinsic` and `BytecodeOp` with comptime-capability metadata (`isComptimeAllowed`), turning scattered runtime-mode checks into one consistent policy check.
- **Pre-Allocated Mutable Backing Store for `Array`/`__Buffer` in VM:** Back `.buffer` by a small class reference (`final class VMBufferStorage`) cleanly owned/CoW-guarded as needed (with care for value-semantics isolation rules) instead of reallocating Swift arrays on every `storeRef`.
- **Clean CLI Option Parser:** Replace manual `argIdx` loops in `LilaCLI/main.swift` with a small declarative command/flag table if CLI subcommands expand further (e.g., native compile/test subcommands).

---

## 8. Prioritized Multi-Phase Refactoring Roadmap

Each phase below should land as an independent PR/series of PRs gated by full `swift build` (0 warnings), `swift test` (all tests passing), and `-Onone` deep-recursion tests.

| Phase | Target Work | Payoff | Risk | Prerequisite |
| --- | --- | --- | --- | --- |
| **Phase 1** | **AST Visitor / Rewriter & Cycle-Guarded Type Visitor** (`§2`, `§5.5`) — Add exhaustive `walkChildren`/`mapChildren` on `LilaStmt`/`LilaExpr` and `LilaType.mapChildren`; migrate `CaptureAnalyzer`, `scanAndRegisterTypeSkeletons`, `LilaVMComptimeEvaluator`, and `WherePrefixRewriting`. | Very High — eliminates entire classes of missing-AST-case bugs immediately. | Low — mechanical migration per pass. | None |
| **Phase 2** | **IR Layout Deduplication, `IRVerifier`, & Comptime Reflection Snapshot** (`§6`, `§7`) — Share `IRLayoutTable`, pre-register reflection array types, decouple `ComptimeVMHost` from `LilaTypeEnv`, and add `IRVerifier` before bytecode compilation. | High — makes IR/VM self-contained and prepares `3a`/`3b` native backends cleanly. | Low–Medium — well-tested VM/comptime suite catches drift quickly. | None |
| **Phase 3** | **Split `CheckContext` Into `ProgramCheckState` + `CallableFrame` + `FlowState` Lattice** (`§5.1`, `§5.3`) — Extract reference-backed `ProgramCheckState` and complete `FlowState` + `checkCallableBody` wrapper while preserving `-Onone` small stack frames. | Very High — eliminates context-copying bugs and boilerplate across 20k LOC of checking. | Medium — must benchmark/test `-Onone` Linux 8 MB recursion limits carefully. | Benchmark `infiniteMono` at depth 32 |
| **Phase 4** | **Unify Type Resolvers & Separate Checking From Lowering/Policies** (`§5.2`, `§5.4`, `§3`) — Introduce `TypeLookupProvider`, checked-expression side-tables, `SurfaceAST` vs `LoweredAST`, and `DiagnosticBuilder`. | Very High — cuts cognitive load of type checking and IR lowering in half. | Medium–High — touches closure lifting, generics, and `where` inference ordering. | Phases 1 & 3 |
| **Phase 5** | **Token-Stream Lexer with `SourceSpan` & Modularized `ModuleResolver`** (`§3`, `§4`) — Add token stream + spans for accurate diagnostics and split `ModuleResolver.swift` by phase. | High — unlocks file:line:col errors everywhere and cleanly isolates module resolution. | Medium — parser/error-message tests may need span-format updates if enabled. | Phase 1 |

---

## Verification Gate Checklist (All Future Phases)

1. `swift build` compiles with zero new warnings.
2. `swift test` passes all existing and new tests in debug (`-Onone`) mode (explicitly exercising deep generic recursion tests under Linux's 8 MB Concurrency worker-thread stack).
3. `lila dump-ir --bytecode` snapshots remain clean or intentionally improved per phase.
4. No unlowered AST variants reach `LilaIRLowerer` after Phase 4.
