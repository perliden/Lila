// LilaTypeChecker.swift
//
// Compile-time type checker, alias/newtype resolver, typespec verifier,
// generic monomorphizer, and AST lowerer for LILA.
// Runs before IR lowering and LilaVM execution so that all type errors, typespec conformance
// checks, generic constraints, literal range checks, mixed-type arithmetic,
// newtype nominal distinctions, and alias resolution/cycle errors are caught
// statically, while typespecs, aliases, newtypes, and generics are erased/monomorphized
// before runtime.

import Foundation




// MARK: - Type Checker & Lowerer

public enum LilaTypeChecker {
    final class CapabilitiesCache: @unchecked Sendable {
        struct Key: Hashable {
            let type: LilaType
            let bound: LilaTypespecExpr?
        }

        private var entries: [Key: TypeCapabilities] = [:]

        func get(_ key: Key) -> TypeCapabilities? { entries[key] }
        func set(_ value: TypeCapabilities, for key: Key) { entries[key] = value }
        func clear() { entries.removeAll(keepingCapacity: true) }
    }

    struct InitDefiniteState: Equatable {
        let objectName: String
        let allFieldNames: [String]
        let letFieldNames: Set<String>
        var definitelyInitialized: Set<String>
        var maybeAssignedLetFields: Set<String>

        func firstUninitializedField() -> String? {
            allFieldNames.first { !definitelyInitialized.contains($0) }
        }
    }

    struct WhereCaptureGuard: Equatable {
        let minAllowedScopeDepth: Int
        let enclosingDisplayName: String
    }

    struct WhereCheckContext: Equatable {
        let enclosingDisplayName: String
        let enclosingAllowedEffects: LilaEffectSet
        let enclosingIsPure: Bool
    }

    typealias SavedContextState = CheckContext

    struct PendingStmtWhereDecl {
        let mangledName: String
        let decl: LilaStmt
        var isUsedAsDirectCallArg: Bool = false
        var isUsedOutsideDirectCallArg: Bool = false
        var expectedLocalType: LilaType? = nil
        var resolvedStmt: LilaStmt? = nil
        var resolvedType: LilaType? = nil
    }

    struct CheckContext {
        var env: LilaTypeEnv
        var currentReturnType: LilaType? = nil
        var currentObjectType: String? = nil
        var currentSelfType: LilaType? = nil
        var selfMode: LilaSelfMode? = nil
        var loopDepth: Int = 0
        var activeTypeParams: [String: LilaTypespecExpr?] = [:]
        var currentAssociatedTypes: [String: LilaType] = [:]
        var currentAllowedEffects: LilaEffectSet = .all
        var currentIsPure: Bool = false
        var currentParamNames: Set<String> = []
        var currentParamScopeDepth: Int? = nil
        var isInComptimeContext: Bool = false
        var isInComptimeBlockOrExpr: Bool = false
        var tryExpectedErrorType: LilaType? = nil
        var currentMatchVisibleModuleNames: Set<String> = []
        var movedVariables: Set<VarKey> = []
        var bufTakeVariables: Set<VarKey> = []
        var activeLoopMovedCheck: (bodyScopeDepth: Int, baseline: Set<VarKey>)? = nil
        var initState: InitDefiniteState? = nil
        var activeLoopInitCheck: (baselineMaybeLet: Set<String>, baselineDefInit: Set<String>)? = nil
        var isolatedVariables: [VarKey: IsolationOrigin] = [:]
        var escapedVariables: [VarKey: String] = [:]
        var currentCallableScopeDepth: Int? = nil
        var isInStructDeinit: Bool = false
        var structDeinitFields: Set<String> = []
        var structDeinitFieldScopeDepth: Int? = nil
        var enclosingLocalSelfContext: Bool = false
        var iteratedPaths: [AccessPath] = []
        var isCheckingAbstractComptimeFunction: Bool = false
        var isInsideStdlib: Bool = false
        var isInsideStdThreadsModule: Bool = false
        var lastExprInvocationOrigin: InvocationOrigin? = nil
        var lastExprContainsLocalAccess: Bool = false
        var lastExprIsAbstractComptimeInvocation: Bool = false
        var whereCaptureGuard: WhereCaptureGuard? = nil
        var whereCheckContext: WhereCheckContext? = nil
        var currentCallableKey: String? = nil
        var currentSyncObjectName: String? = nil
        var isInsideSyncContext: Bool = false
        var currentIsolatedObjectName: String? = nil
        var isInIsolatedMutableContext: Bool = false
        var isCheckingConfinedGenericContainer: Bool = false
        var currentStrictness: LilaStrictnessLevel = .easy
        var entryStrictness: LilaStrictnessLevel = .easy
        var declStrictness: [String: LilaStrictnessLevel] = [:]
        var topLevelComptimeStrictness: [Int: LilaStrictnessLevel] = [:]
        var currentMethodMutatedSelf: Bool = false
        var isCheckingMonomorphizedCopy: Bool = false
        var currentLoopBodyScopeDepth: Int? = nil
        var strictness = LilaStrictnessTracker()
        var emittedMonoDeclsByDepth: [Int: [LilaStmt]] = [:]
        var activeMonoKeys: [String] = []
        /// While true, function constants that cannot be resolved yet (functions are declared
        /// later in the same pass) postpone instantiation instead of failing.
        var deferFunctionConstants: Bool = false
        var didDeferInstantiation: Bool = false
        var capabilitiesCache = CapabilitiesCache()
        var isCheckingLocalClosureArg: Bool = false
        var closureCapturedVarNames: Set<String> = []
        var closureCapturedPaths: [[String]: String] = [:]
        var closureInferredImpure: Bool = false
        var closureInferredReturnTypes: [LilaType]? = nil
        var pendingStatementWhereDecls: [String: PendingStmtWhereDecl] = [:]
        var emittedStatementWhereStmts: [LilaStmt] = []
        var pendingWhereMovedVars: Set<String> = []
        var closureCounter: Int = 0
        var activeBorrowLocks: [ActiveBorrowLock] = []
        var lastExprProvenance: [ProvenanceRoot] = []
        var isCheckingMemberAccessBase: Bool = false
        var currentCallableLifetime: [LilaLifetimeSource]? = nil

        mutating func popScope() {
            let poppedDepth = env.scopes.count - 1
            if !isCheckingMonomorphizedCopy {
                strictness.finalizeScopes(atOrAbove: poppedDepth, suppress: false)
            }
            env.popScope()
            let count = env.scopes.count
            isolatedVariables = isolatedVariables.filter { $0.key.scopeDepth < count }
            escapedVariables = escapedVariables.filter { $0.key.scopeDepth < count }
            bufTakeVariables = bufTakeVariables.filter { $0.scopeDepth < count }
            activeBorrowLocks.removeAll { $0.ownerScopeDepth >= count }
        }

        func saveState() -> SavedContextState {
            var copy = self
            copy.env = .emptyPlaceholder
            copy.declStrictness = [:]
            copy.topLevelComptimeStrictness = [:]
            copy.strictness = LilaStrictnessTracker()
            copy.emittedMonoDeclsByDepth = [:]
            copy.activeMonoKeys = []
            return copy
        }

        mutating func restoreState(_ saved: SavedContextState) {
            let currentEnv = env
            let currentEntryStrictness = entryStrictness
            let currentDeclStrictness = declStrictness
            let currentTopLevelComptimeStrictness = topLevelComptimeStrictness
            let currentStrictness = strictness
            let currentEmittedMonoDeclsByDepth = emittedMonoDeclsByDepth
            let currentActiveMonoKeys = activeMonoKeys
            let currentDeferFunctionConstants = deferFunctionConstants
            let currentDidDeferInstantiation = didDeferInstantiation
            let currentCapabilitiesCache = capabilitiesCache
            let currentClosureCounter = closureCounter
            self = saved
            env = currentEnv
            entryStrictness = currentEntryStrictness
            declStrictness = currentDeclStrictness
            topLevelComptimeStrictness = currentTopLevelComptimeStrictness
            strictness = currentStrictness
            emittedMonoDeclsByDepth = currentEmittedMonoDeclsByDepth
            activeMonoKeys = currentActiveMonoKeys
            deferFunctionConstants = currentDeferFunctionConstants
            didDeferInstantiation = currentDidDeferInstantiation
            capabilitiesCache = currentCapabilitiesCache
            closureCounter = currentClosureCounter
        }

        mutating func resetStatementWhereState() {
            pendingStatementWhereDecls = [:]
            emittedStatementWhereStmts = []
            pendingWhereMovedVars = []
        }

        mutating func withSavedState<R>(_ body: (inout CheckContext) throws -> R) rethrows -> R {
            let saved = saveState()
            defer { restoreState(saved) }
            return try body(&self)
        }

        mutating func withMonomorphizedBody<R>(_ body: (inout CheckContext) throws -> R) rethrows -> R {
            let savedStrictness = strictness
            strictness = LilaStrictnessTracker()
            defer { strictness = savedStrictness }
            return try withSavedState { ctx in
                ctx.isCheckingMonomorphizedCopy = true
                ctx.resetStatementWhereState()
                ctx.whereCaptureGuard = nil
                ctx.whereCheckContext = nil
                ctx.closureCapturedVarNames = []
                ctx.closureCapturedPaths = [:]
                ctx.isCheckingLocalClosureArg = false
                ctx.currentIsolatedObjectName = nil
                ctx.isInIsolatedMutableContext = false
                ctx.isCheckingConfinedGenericContainer = false
                return try body(&ctx)
            }
        }
    }

    static func persistWhereScopeSymbols(
        scopeIdx: Int,
        whereInternalMonos: [LilaStmt],
        loweredWhereDecls: [LilaStmt],
        ctx: inout CheckContext
    ) {
        let scope = ctx.env.scopes[scopeIdx]
        for (sName, sDef) in scope.structs where sDef.typeParams.isEmpty {
            ctx.env.instantiatedStructs[sName] = sDef
        }
        for (uName, uDef) in scope.unions where uDef.typeParams.isEmpty {
            ctx.env.instantiatedUnions[uName] = uDef
        }
        for (oName, oDef) in scope.objects where oDef.typeParams.isEmpty {
            ctx.env.instantiatedObjects[oName] = oDef
        }
        for (nName, nDef) in scope.newtypes {
            ctx.env.persistedNewtypes[nName] = nDef
        }
        for (_, fSig) in scope.functions where fSig.typeParams.isEmpty && !fSig.params.contains(where: \.isComptime) {
            ctx.env.instantiatedFunctions[fSig.canonicalName] = fSig
            if fSig.isComptime, ctx.env.comptimeFunctions[fSig.canonicalName] == nil {
                ctx.env.comptimeFunctions[fSig.canonicalName] = fSig
            }
        }
        ctx.emittedMonoDeclsByDepth[0, default: []].append(contentsOf: whereInternalMonos)
        ctx.emittedMonoDeclsByDepth[0, default: []].append(contentsOf: loweredWhereDecls)
    }

    struct LValueInfo {
        let type: LilaType
        let canAssignLetField: Bool
    }

    static func markTargetRootMutated(_ expr: LilaExpr, ctx: inout CheckContext) {
        var current = expr
        while true {
            switch current {
            case .memberAccess(let inner, _):
                current = inner
            case .subscriptAccess(let inner, _):
                current = inner
            case .variable(let name):
                if let (_, depth) = ctx.env.lookupVariableWithDepth(name) {
                    ctx.strictness.markVariableMutated(scopeDepth: depth, name: name)
                }
                return
            case .selfRef:
                if ctx.selfMode == .mutating {
                    ctx.currentMethodMutatedSelf = true
                }
                return
            default:
                return
            }
        }
    }

    // MARK: Public Entry Points

    /// Type-checks and lowers a complete single-file LILA program, validating top-level declarations and `main()`.
    public static func checkProgram(
        _ statements: [LilaStmt],
        stdlibPath: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy
    ) throws -> (statements: [LilaStmt], mainName: String, mainReturnType: LilaType) {
        let checked = try checkProgramWithWarnings(
            statements,
            stdlibPath: stdlibPath,
            defaultStrictness: defaultStrictness
        )
        return (checked.statements, checked.mainName, checked.mainReturnType)
    }

    public static func checkProgramWithWarnings(
        _ statements: [LilaStmt],
        stdlibPath: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy
    ) throws -> (statements: [LilaStmt], mainName: String, mainReturnType: LilaType, warnings: [LilaCompileWarning]) {
        let checked = try checkProgramWithWarnings(
            files: [LilaParsedFile(name: "main.lila", statements: statements)],
            requireEntryFile: true,
            stdlibPath: stdlibPath,
            defaultStrictness: defaultStrictness
        )
        guard let mainName = checked.mainName else {
            throw LilaCompileError.missingEntryPoint("main")
        }
        return (checked.statements, mainName, checked.mainReturnType, checked.warnings)
    }

    /// Type-checks and lowers a multi-file LILA program, validating modules, visibility, and optionally `main()`.
    public static func checkProgram(
        files: [LilaParsedFile],
        requireEntryFile: Bool = true,
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy
    ) throws -> (statements: [LilaStmt], mainName: String?, mainReturnType: LilaType) {
        let checked = try checkProgramWithWarnings(
            files: files,
            requireEntryFile: requireEntryFile,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            defaultStrictness: defaultStrictness
        )
        return (checked.statements, checked.mainName, checked.mainReturnType)
    }

    public static func checkProgramWithWarnings(
        files: [LilaParsedFile],
        requireEntryFile: Bool = true,
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy
    ) throws -> (statements: [LilaStmt], mainName: String?, mainReturnType: LilaType, warnings: [LilaCompileWarning]) {
        let resolved = try LilaModuleSystem.compileFiles(
            files,
            requireEntryFile: requireEntryFile,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            defaultStrictness: defaultStrictness
        )

        var env = LilaTypeEnv()
        env.moduleTree = resolved.moduleTree
        env.stdlibCanonicalNames = resolved.stdlibCanonicalNames
        var ctx = CheckContext(env: env)
        ctx.declStrictness = resolved.declStrictness
        ctx.entryStrictness = resolved.entryStrictness
        ctx.currentStrictness = resolved.entryStrictness
        let comptimeOffset = resolved.moduleConstStmts.count + resolved.entryGlobalStmts.count
        for (idx, level) in resolved.comptimeBlockStrictness {
            ctx.topLevelComptimeStrictness[comptimeOffset + idx] = level
        }

        let allInputDecls = resolved.moduleConstStmts + resolved.entryGlobalStmts + resolved.otherDeclStmts
        var lowered = try checkStatementList(
            allInputDecls,
            isTopLevelProgram: true,
            ctx: &ctx
        )
        ctx.strictness.finalizeScopes(atOrAbove: 0, suppress: false)

        try verifyPublicSignatures(
            tree: resolved.moduleTree,
            env: ctx.env,
            canonicalAliasTargets: resolved.canonicalAliasTargets
        )
        try verifySynchronizedDeadlockFreedom(env: ctx.env)

        if let strictErr = ctx.strictness.errors.first {
            throw strictErr
        }

        var mainName: String? = nil
        var mainReturnType: LilaType = .void
        if requireEntryFile {
            guard let mainSig = ctx.env.scopes[0].functions["main"] else {
                if let entryID = resolved.moduleTree.entryModuleID,
                   let decl = resolved.moduleTree.nodes[entryID].declarations["main"],
                   decl.kind != .funcDecl {
                    throw LilaCompileError.invalidEntryPoint("'main' must be a 'fn' declared directly at the top level of the entry file")
                }
                if ctx.env.scopes[0].functionAliases["main"] != nil {
                    throw LilaCompileError.invalidEntryPoint("'main' must be a 'fn' declared directly at the top level of the entry file")
                }
                throw LilaCompileError.missingEntryPoint("main")
            }
            guard !mainSig.isComptime else {
                throw LilaCompileError.invalidEntryPoint("entry point 'main' cannot be 'comptime'")
            }
            guard mainSig.typeParams.isEmpty else {
                throw LilaCompileError.invalidEntryPoint("entry point 'main' cannot be generic")
            }
            guard mainSig.params.isEmpty else {
                throw LilaCompileError.invalidEntryPoint("entry point 'main' must take no parameters")
            }
            guard mainSig.returnType == .void || mainSig.returnType == .int32 || mainSig.returnType == .int64 else {
                throw LilaCompileError.invalidEntryPoint(
                    "entry point 'main' must return 'Void', 'Int32', or 'Int', found '\(mainSig.returnType.descriptionName)'"
                )
            }
            mainName = mainSig.canonicalName
            mainReturnType = mainSig.returnType
        }

        lowered = try LilaVMComptimeEvaluator.evaluatePass(statements: lowered, typeEnv: ctx.env)
        return (lowered, mainName, mainReturnType, resolved.warnings + ctx.strictness.warnings)
    }

    /// Type-checks and lowers interactive REPL statements against an existing `LilaTypeEnv`.
    public static func checkInteractive(
        _ statements: [LilaStmt],
        in typeEnv: LilaTypeEnv,
        stdlibPath: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy
    ) throws -> (statements: [LilaStmt], nextTypeEnv: LilaTypeEnv) {
        let checked = try checkInteractiveWithWarnings(
            statements,
            in: typeEnv,
            stdlibPath: stdlibPath,
            defaultStrictness: defaultStrictness
        )
        return (checked.statements, checked.nextTypeEnv)
    }

    public static func checkInteractiveWithWarnings(
        _ statements: [LilaStmt],
        in typeEnv: LilaTypeEnv,
        stdlibPath: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy
    ) throws -> (statements: [LilaStmt], nextTypeEnv: LilaTypeEnv, warnings: [LilaCompileWarning]) {
        let (preludeProg, turnProg) = try LilaModuleSystem.compileInteractiveTurn(
            statements,
            into: typeEnv.moduleTree,
            stdlibPath: stdlibPath,
            defaultStrictness: defaultStrictness
        )

        var ctx = CheckContext(env: typeEnv)
        var warnings: [LilaCompileWarning] = []
        var preludeLowered: [LilaStmt] = []
        if let preludeProg {
            warnings.append(contentsOf: preludeProg.warnings)
            ctx.env.moduleTree = preludeProg.moduleTree
            ctx.env.stdlibCanonicalNames.formUnion(preludeProg.stdlibCanonicalNames)
            ctx.declStrictness.merge(preludeProg.declStrictness) { _, new in new }
            ctx.entryStrictness = preludeProg.entryStrictness
            ctx.currentStrictness = preludeProg.entryStrictness
            let preludeOffset = preludeProg.moduleConstStmts.count + preludeProg.entryGlobalStmts.count
            ctx.topLevelComptimeStrictness = Dictionary(
                uniqueKeysWithValues: preludeProg.comptimeBlockStrictness.map { (preludeOffset + $0.key, $0.value) }
            )
            let preludeAll = preludeProg.moduleConstStmts + preludeProg.entryGlobalStmts + preludeProg.otherDeclStmts
            preludeLowered = try checkStatementList(
                preludeAll,
                isInteractiveRoot: true,
                ctx: &ctx
            )
            try verifyPublicSignatures(
                tree: preludeProg.moduleTree,
                env: ctx.env,
                canonicalAliasTargets: preludeProg.canonicalAliasTargets
            )
        }

        warnings.append(contentsOf: turnProg.warnings)
        ctx.env.moduleTree = turnProg.moduleTree
        ctx.env.stdlibCanonicalNames.formUnion(turnProg.stdlibCanonicalNames)
        ctx.declStrictness.merge(turnProg.declStrictness) { _, new in new }
        ctx.entryStrictness = turnProg.entryStrictness
        ctx.currentStrictness = turnProg.entryStrictness
        let turnOffset = turnProg.moduleConstStmts.count + turnProg.entryGlobalStmts.count
        ctx.topLevelComptimeStrictness = Dictionary(
            uniqueKeysWithValues: turnProg.comptimeBlockStrictness.map { (turnOffset + $0.key, $0.value) }
        )
        let turnAll = turnProg.moduleConstStmts + turnProg.entryGlobalStmts + turnProg.otherDeclStmts
        var lowered = try checkStatementList(turnAll, isInteractiveRoot: true, ctx: &ctx)
        try verifyPublicSignatures(
            tree: turnProg.moduleTree,
            env: ctx.env,
            canonicalAliasTargets: turnProg.canonicalAliasTargets
        )
        try verifySynchronizedDeadlockFreedom(env: ctx.env)
        if let strictErr = ctx.strictness.errors.first {
            throw strictErr
        }
        lowered = preludeLowered + lowered
        for stmt in lowered {
            if case .funcDecl(_, _, isComptime: true, _, _, _, _, _, _) = stmt {
                ctx.env.cachedComptimeDecls.append(stmt)
            }
        }
        lowered = try LilaVMComptimeEvaluator.evaluatePass(statements: lowered, typeEnv: ctx.env)
        for stmt in lowered {
            switch stmt {
            case .letDecl, .funcDecl, .structDecl, .unionDecl, .objectDecl:
                ctx.env.cachedComptimeDecls.append(stmt)
            default:
                break
            }
        }
        return (lowered, ctx.env, warnings + ctx.strictness.warnings)
    }

}
