# Step 1 Code-Quality Audit: IR Lowerer

- **Date & Time:** 2026-12-11 18:58 EET
- **Subsystem:** IR Lowerer
- **Audited Files:**
  - `Sources/LilaCompiler/LilaIRLowerer.swift`
  - `Sources/LilaCompiler/LilaIRLowerer/CaptureAnalysis.swift`
  - `Sources/LilaCompiler/LilaIRLowerer/FunctionLowerer.swift`
  - `Sources/LilaCompiler/LilaIRLowerer/StatementLowering.swift`
  - `Sources/LilaCompiler/LilaIRLowerer/ExpressionLowering.swift`
- **Verification:** `swift build` (0 warnings), `swift test` (550/550 passed)

## Mechanical Cleanups Applied

Note: There are **0 `@unchecked Sendable` types** and **0 `fatalError` calls** across these 5 files.

- **Function Decomposition & `-Onone` Stack Hygiene:**
  - `LilaIRLowerer.swift`: Split `populateRegisteredTypes()` into `populatePendingStructs()`, `populatePendingUnions()`, and `populatePendingObjects()`.
  - `CaptureAnalysis.swift`: Extracted `CaptureVisitor.visitNestedFuncDecl(name:params:returnType:body:)` from `visitStmt`.
  - `FunctionLowerer.swift`: Split `setupPrologue(body:)` into `setupSelfRegister()`, `setupCapturePrologue(into:)`, `setupParamPrologue(into:)`, and `setupComptimeInvParams(into:)`.
  - `StatementLowering.swift`: Extracted `lowerVarBinding`, `lowerAssignment`, `lowerIfElse`, `lowerWhileLoop`, `lowerReturnStmt`, `lowerMatchStmt`, and `lowerNestedFuncDecl` from `lowerStatement(_:)`.
  - `ExpressionLowering.swift`: Extracted multi-step `lowerExpr` arms into cohesive private helpers (`lowerVariable`, `lowerFunctionRef`, `lowerSelfRef`, `lowerBinary`, `lowerShortCircuitBinary`, `lowerTake`, `lowerMutBorrow`, `lowerAllocPointer`, `lowerConvertPointer`, `lowerConstructBuffer`, `lowerConstructObjectDirect`, `lowerOptionalTake`, `lowerConstructUnion`, `lowerMemberAccess`, `lowerNamedCall`, `lowerCallValue`, `lowerMethodCall`, `lowerIntrinsicCall`, `intrinsicResultType`, `lowerCreateInvocation`, `lowerLoweredClosure`, `lowerTryExpr`, `lowerReflectCall`), and split `lowerObjectInstantiation` into `lowerObjectWithInit` and `lowerObjectMemberwise`.
- **Deduplication & Named Types:**
  - `LilaIRLowerer.swift`: Replaced `structASTDecls`/`objectASTDecls` tuple dictionaries and `pendingUnionDefs` tuple array with `PendingStructDef`, `PendingUnionDef`, and `PendingObjectDef` structs; extracted `mergeExprTypes(_:)` and `lowerParams(_:)`.
  - `CaptureAnalysis.swift`: Replaced `VarEntry` tuple typealias with `struct VarEntry`.
  - `FunctionLowerer.swift`: Replaced `(reg: IRReg, funcID: IRFuncID)` tuple with `NestedFuncBinding`; extracted `emitUnlockHeldMonitors()` and `emitVoidReturn()`.
  - `StatementLowering.swift`: Replaced 4-tuple pattern bindings with `PatternBinding`; unified `.letDecl`/`.varDecl` in `lowerVarBinding`; added `exactIntPatternConst(_:for:)`.
  - `ExpressionLowering.swift`: Added `BufferFirstArgMode` + `bufferIntrinsicFirstArgMode(for:)` to eliminate duplicated intrinsic opcode lists; added `pointeeIRType(of:)`, `recordTempIfRvalue(_:expr:irType:)`, `pushPartialTempIfRvalue(_:expr:irType:)`, `recordResultTempIfNeeded(_:lilaType:recordIfTemp:)`, `emitIndirectCall(...)`, and `emitSynchronizedCall(...)`.
- **Dead Code & Defensive Error Handling:**
  - Removed unread `CaptureDescriptor.isMutable`, `FunctionLowerer.returnIRType`, `VarSlot.isMutable`, `bindLocalSlot(..., isMutable:)`, unused `finish(terminator:)` parameter, and unused `lowerInteractiveBody` return value.
  - Replaced `try!` in `scanAndRegisterTypeSkeletons(in:)` and `CaptureAnalyzer.analyze(params:body:)` with propagating `throws`, replaced 4 dictionary force-unwraps (`module.structIDByName[name]!`, `module.objectIDByName[name]!`) with direct `PendingStructDef`/`PendingObjectDef` IDs, and replaced `default:` in `lowerInteractiveTurn` with explicit `LoweredStmt` cases.
- **Invariant Comments Added:**
  - Documented 1-based depth alignment between `CaptureVisitor.scopes` and `FunctionLowerer.scopeStack`, 4-phase type registration order, why synchronized objects skip `needsDrop`, `.unreachable` as unterminated sentinel, reverse `emitUnwindCleanup` ordering, statement-order lowering of nested functions, `isInclusive` overflow guard in `lowerForRangeLoop`, `guardFailBlock` cleanup without popping `scopeStack`, non-single closure temp recording, and post-argument move marking in `lowerCreateInvocation`.

## Obvious Bugs Fixed or Flagged

### Fixed
1. **Out-of-range integer pattern trap (`StatementLowering.swift:exactIntPatternConst`):** Replaced unchecked `Int8(v)`/`Int16(v)`/`Int32(v)`/`UInt*(v)` casts (which trapped on out-of-range literals) with `init?(exactly:)` throwing `LilaIRLowererError.unsupportedConstruct`.
2. **Unchecked positional argument index (`ExpressionLowering.swift:orderNamedOrPositionalArgs`):** Added `guard i < items.count` throwing `LilaIRLowererError.unsupportedConstruct` before indexing `items[fIdx]`/`ordered[fIdx]`.
3. **Unchecked `Err` variant index in `try` lowering (`ExpressionLowering.swift:lowerTryExpr`):** Added `guard tErrIdx < targetU.variants.count` throwing `LilaIRLowererError.unsupportedConstruct` before indexing `targetU.variants[tErrIdx]`.
4. **Double-wrapped pointer `IRType` on `convertPointer` (`ExpressionLowering.swift:lowerCreateInvocation`, `lowerArgValue`):** Passed `Self.pointeeIRType(of: valType)` instead of `valType` so registers do not receive nested `.pointer(paramKind, .pointer(...))` IR types.
5. **Silent `default: return .int64(1)` coercion (`ExpressionLowering.swift:typedOneConstant`):** Changed to `throws` and threw `LilaIRLowererError.unsupportedConstruct` for non-integer IR types.
6. **Silent `compactMap` capture drop (`CaptureAnalysis.swift:visitNestedFuncDecl`):** Replaced `compactMap` with `try sortedFree.map` that looks up by `(key.scopeDepth, key.name)` first and throws `LilaIRLowererError.unsupportedConstruct` if metadata is missing.
7. **Non-deterministic Dictionary iteration & brittle REPL re-population check (`LilaIRLowerer.swift:populateRegisteredTypes`):** Replaced `structASTDecls`/`objectASTDecls` dictionaries with deterministic pending queues drained after population.

### Flagged (Left for Review)
1. **Dead nested `funcDecl` desynchronizes `nextNestedFuncIndex` (`CaptureAnalysis.swift:165`, `StatementLowering.swift:21`, `StatementLowering.swift:299`):** `CaptureVisitor` assigns `nextNestedIndex` across all nested `funcDecl`s, including those after `return`/`break`/`continue`, whereas `lowerStatements` breaks once `isCurrentBlockTerminated` is true—skipping `nextNestedFuncIndex += 1` and misaligning captures for subsequent nested functions in sibling branches.
2. **`.unreachable` sentinel overwrites terminated merge blocks (`FunctionLowerer.swift:102`, `StatementLowering.swift:188-190`, `StatementLowering.swift:293-295`):** `isCurrentBlockTerminated` treats `.unreachable` as unterminated, so when `lowerIfElse` or `lowerMatchStmt` terminates its `mergeBlock` with `.unreachable`, the enclosing `lowerFunctionBody` sees `!isCurrentBlockTerminated` and overwrites `.unreachable` with scope cleanup and `.returnValue(...)`.
3. **Premature temp flush in `memberAssignment` (`StatementLowering.swift:37-43`):** `flushCurrentTempFrame(excludingReg: valReg)` runs before `resolveMemberRef(target: target, member: member)`, so any rvalue temporaries allocated while lowering `target` inside `resolveMutableRefTypedForContainer` are recorded in the outer statement's temp frame rather than flushed at the assignment boundary.
4. **Unreachable `.pointer(.single, _)` temp check in `lowerIntrinsicCall` (`ExpressionLowering.swift:646-650`):** `.executeInvocation` and `.joinThread` have `resType = .any`, so `if case .pointer(.single, _) = resType` never matches them (only `.spawnUnchecked` matches); if those intrinsics can return owned `Single` pointers at runtime, temp tracking should use the call's `LilaType` instead of `resType`.
5. **Missing partial-temp drop guards in `constructObjectDirect` and non-isolated object `init` (`ExpressionLowering.swift:348-379`, `ExpressionLowering.swift:1132-1159`):** Unlike `constructBuffer`, `constructUnion`, and `lowerCallArgs`, field init expressions in `lowerConstructObjectDirect` and default functions in non-isolated `lowerObjectWithInit` do not push `pushPartialTemp` guards if a later field or `init` argument triggers `try` unwinding.
6. **`createInvocation` drops closure captures (`ExpressionLowering.swift:722-787`):** When `fnName` resolves to a nested function, `lowerCreateInvocation` hardcodes `captureRegs = []`, losing any outer captures when the invocation is executed.
7. **Shadowed variable capture resolution (`StatementLowering.swift:331-339`):** `lowerNestedFuncDecl` checks `lookupVar(cap.key.name)` before `captureRegByKey[cap.key]`, which can bind an inner shadowing variable's capture cell instead of the outer variable recorded in `cap.key.scopeDepth`.
8. **Pointer-deref loop asymmetry (`ExpressionLowering.swift:1264-1305`, `ExpressionLowering.swift:1347-1359`):** `resolveMutableRefTyped` loops through multi-level pointers for local variables and fallback `default:` expressions, but only unwraps a single pointer layer for globals (`gid`) and non-addressable containers in `resolveMutableRefTypedForContainer`.
9. **Match rvalue subject drop condition (`StatementLowering.swift:673-689`, `StatementLowering.swift:424-426`):** `lowerMatchSubject` derefs pointer subjects before computing `dropUnusedRvalueSubject`, and `enterMatchArmAndBind` only drops `subjectReg` when `bindings.isEmpty`—which can mis-handle rvalue pointers or multi-field variants where only some fields are bound or wildcarded.

## Deferred for Step 2

- **Access-Control Tightening (`LilaIRLowerer.swift`):** `Snapshot`, `snapshot()`, `restore(_:)`, both `lowerInteractiveTurn` overloads, `registerComptimeEnvironment(declarations:exprTypes:externalGlobals:)`, both `compileComptimeBlock` overloads, and both `compileComptimeExpr` overloads are `public` despite only being called within `LilaCompiler` (verified across `Sources/LilaCLI` and `Tests/`).
- **Deeper Semantic / Lifetime Review:** Items 1–9 in *Flagged (Left for Review)* above, plus checking whether `FunctionLowerer.heldMonitors` and VM `frame.heldMonitors` duplicate monitor-unlock logic on unwind, and replacing stringly-typed `reflectCall` method dispatch in `ExpressionLowering.swift:923` with a shared `ReflectMethod` descriptor table.
- *Note:* Special-casing of `Optional<non-copyable>.isSome()`/`.isNone()` in `ExpressionLowering.swift` is already tracked in `docs/CODE_HEALTH.md` (#3).
