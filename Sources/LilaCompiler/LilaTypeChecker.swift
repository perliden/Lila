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
    enum ConditionRestrictionContext: Equatable, Sendable {
        case ifCondition
        case elseIfCondition
        case matchGuard
        case shortCircuitAndRHS
        case shortCircuitOrRHS

        var description: String {
            switch self {
            case .ifCondition: return "an 'if' condition"
            case .elseIfCondition: return "an 'else if' condition"
            case .matchGuard: return "a 'match' guard"
            case .shortCircuitAndRHS: return "the right-hand side of short-circuiting 'and'"
            case .shortCircuitOrRHS: return "the right-hand side of short-circuiting 'or'"
            }
        }

        var fixHint: String {
            switch self {
            case .ifCondition:
                return "evaluate it in a statement before the 'if'"
            case .elseIfCondition:
                return "extract it into an explicit 'else { ... if ... }' block"
            case .matchGuard:
                return "evaluate it before the 'match' or inside the arm body"
            case .shortCircuitAndRHS, .shortCircuitOrRHS:
                return "extract it into an explicit 'if' statement"
            }
        }
    }

    /// Compiler-internal memo table confined to one `CheckContext`/`ProgramCheckState`.
    /// Only touched synchronously during type checking (never shared across tasks), so the
    /// unchecked `Sendable` conformance is safe.
    final class CapabilitiesCache: @unchecked Sendable {
        struct Key: Hashable {
            let type: LilaType
            let bound: LilaTypespecExpr?
            let isLocalRoot: Bool
        }

        private var entries: [Key: TypeCapabilities] = [:]
        var coordinator: LilaCheckJournalCoordinator?

        func get(_ key: Key) -> TypeCapabilities? { entries[key] }
        func set(_ value: TypeCapabilities, for key: Key) {
            coordinator?.record(.capabilities, key: AnyHashable(key), oldValue: entries[key])
            entries[key] = value
        }
        func clear() {
            if let coordinator, coordinator.isRecording {
                for (key, value) in entries {
                    coordinator.record(.capabilities, key: AnyHashable(key), oldValue: value)
                }
            }
            entries.removeAll(keepingCapacity: true)
        }
        func snapshotEntries() -> [Key: TypeCapabilities] { entries }
        func restoreEntries(_ snapshot: [Key: TypeCapabilities]) { entries = snapshot }
        func restoreEntry(_ key: Key, value: TypeCapabilities?) {
            if let value {
                entries[key] = value
            } else {
                entries.removeValue(forKey: key)
            }
        }
    }

    struct InitDefiniteState: Equatable {
        let objectName: String
        let allFieldNames: [String]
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
        var isInsideIsolatedObject: Bool = false

        var enclosingIsPure: Bool { enclosingAllowedEffects.isPure }
    }

    struct PendingStmtWhereDecl {
        let mangledName: String
        let decl: LilaStmt
        var resolvedType: LilaType? = nil
    }

    struct UnannotatedWhereHelperUsage: Equatable, Sendable {
        var usedEffects: LilaEffectSet = .pure
        var violatesPurity: Bool = false
        var invokedEffectAgnosticRequirement: Bool = false
    }

    final class ProgramCheckState {
        var env: LilaTypeEnv
        var entryStrictness: LilaStrictnessLevel = .easy
        var buildMode: LilaBuildMode = .debug
        /// Content-derived stdlib snapshot identity; empty disables cross-compile caching.
        var stdlibSnapshotID: String = ""
        /// True when stdlib declaration headers were preloaded from the front-end snapshot.
        var preloadedStdlibHeaders: Bool = false
        var declStrictness: [String: LilaStrictnessLevel] = [:]
        var declAllowedWarnings: [String: LilaAllowedWarnings] = [:]
        var topLevelComptimeStrictness: [Int: LilaStrictnessLevel] = [:]
        var strictness = LilaStrictnessTracker()
        var emittedMonoDeclsByDepth = LilaJournaledDictionary<Int, [LilaStmt]>(.emittedMonoDeclsByDepth)
        var activeMonoKeys: [String] = []
        /// While true, function constants that cannot be resolved yet (functions are declared
        /// later in the same pass) postpone instantiation instead of failing.
        var deferFunctionConstants: Bool = false
        var didDeferInstantiation: Bool = false
        var capabilitiesCache = CapabilitiesCache()
        var closureCounter: Int = 0
        /// Deterministic per-scope synthetic-name state (independent of global
        /// compile order) so cached lowered bodies stay hygienic across compiles.
        var syntheticNameCounters: [String: Int] = [:]
        /// Nested functions referenced from a deeper nested callable are boxed into
        /// capture cells by IR lowering, so deferred invocation targets cannot recover them.
        var capturedNestedFunctionCanonicals: Set<String> = []
        var unannotatedWhereHelperUsage = LilaJournaledDictionary<String, UnannotatedWhereHelperUsage>(.unannotatedWhereHelperUsage)
        /// Computed `(@effects(<Base>, Adapts))` specialization summaries keyed by
        /// callable specialization key (`func:<mono>`, `method:<mangled>.<name>`, ...).
        var adaptsSummaries = LilaJournaledDictionary<String, LilaAdaptsSummary>(.adaptsSummaries)
        /// Syntactic template scan for deferred `comptime if`/`comptime match` Adapts bodies.
        var adaptsTemplateMayAdapt: [String: Bool] = [:]
        /// In-progress Adapts specialization collectors/recipes for mutual-recursion fixed point updates.
        var adaptsCollectors: [String: LilaAdaptsEffectCollector] = [:]
        var adaptsSummaryRecipes: [String: LilaAdaptsSummaryRecipe] = [:]
        var adaptsPendingEdges: [String: [String: [LilaAdaptsPendingEdge]]] = [:]
        /// Deferred non-Pure drop-site deinit checks for owned locals; validated at
        /// callable exit so moved/returned locals are not falsely rejected.
        var pendingLocalDeinitChecks: [(key: VarKey, type: LilaType, context: String)] = []
        var diagnosticSourceIndex: DiagnosticSourceIndex = .empty
        var syntaxNodesByStatementSpan = LilaOverlayDictionary<SourceSpan, [SyntaxSpanNode]>()
        var topLevelStatementSpans: [SourceSpan?] = []
        var runtimeHost: LilaRuntimeHost? = nil
        /// Monotonic flag: set when any comptime evaluation observed host state
        /// or nondeterminism, disabling whole-module IR/C artifact caching.
        var comptimeObservedHostSensitiveState: Bool = false
        var deferredResolutionContexts: [Int: DeferredResolutionContext] = [:]
        var nextDeferredResolutionContextID: Int = 1
        var deferredOpenTracker: LilaModuleSystem.OpenUsageTracker? = nil
        var rawTopLevelFuncStmts: [String: (stmt: LilaStmt, span: SourceSpan?)] = [:]
        var rawTopLevelTypeStmts: [String: (stmt: LilaStmt, span: SourceSpan?)] = [:]
        var loweredFuncDeclsByCanonical = LilaJournaledDictionary<String, LilaStmt>(.loweredFuncDeclsByCanonical)
        var loweredTypeDeclsByCanonical = LilaJournaledDictionary<String, LilaStmt>(.loweredTypeDeclsByCanonical)
        var topLevelLetComptimeInfo = LilaJournaledDictionary<String, TopLevelLetComptimeInfo>(.topLevelLetComptimeInfo)
        var whereLetComptimeDecls = LilaJournaledDictionary<String, LilaStmt>(.whereLetComptimeDecls)
        var activeComptimeEvalStack: [String] = []
        var comptimeMatchVMValues: [(name: String, type: LilaType, value: VMValue)] = []
        var templateStrictnessAggregates = LilaJournaledDictionary<String, TemplateStrictnessAggregate>(.templateStrictnessAggregates)
        var templateStrictnessOrder: [String] = []
        /// Semantic signatures of specialized generic instance methods, keyed by
        /// `method:<ownerCallGraphID>.<specializedMethodName>`. Populated before body
        /// checking so recursive generic-method specializations terminate.
        var genericMethodSemanticCache: [String: LilaObjectMethod] = [:]
        /// Lowered specialized instance methods grouped by the emitted owner type name
        /// (`object`/`union` declaration name) and specialized method name.
        var genericMethodLoweredByOwner = LilaJournaledDictionary<String, [String: LilaObjectMethod]>(.genericMethodLoweredByOwner)
        /// Per-compile memoized structural fingerprints for Tier 3 cache keys.
        var structuralFingerprintMemo: [String: String] = [:]
        /// Source/stdlib/config identity enabling comptime memo cache reuse.
        var comptimeMemoIdentity: String = ""
        /// Transitive content fingerprints for user top-level declarations.
        var userDeclarationFingerprints: [String: String] = [:]
        var structuralFingerprintVisiting: Set<String> = []
        /// Bumped whenever nominal/type environment contents change in a way
        /// that can affect memoized recursive type predicates.
        var typeQueryGeneration: Int = 0
        let typeQueryMemo = LilaTypeQueryMemo()
        /// Journal coordinator shared by wrapped state maps for delta capture.
        let journalCoordinator = LilaCheckJournalCoordinator()

        init(env: LilaTypeEnv) {
            var attached = env
            attached.attachCheckJournal(journalCoordinator)
            self.env = attached
            capabilitiesCache.coordinator = journalCoordinator
            emittedMonoDeclsByDepth.attachCoordinator(journalCoordinator)
            genericMethodLoweredByOwner.attachCoordinator(journalCoordinator)
            loweredFuncDeclsByCanonical.attachCoordinator(journalCoordinator)
            loweredTypeDeclsByCanonical.attachCoordinator(journalCoordinator)
            topLevelLetComptimeInfo.attachCoordinator(journalCoordinator)
            whereLetComptimeDecls.attachCoordinator(journalCoordinator)
            unannotatedWhereHelperUsage.attachCoordinator(journalCoordinator)
            adaptsSummaries.attachCoordinator(journalCoordinator)
            templateStrictnessAggregates.attachCoordinator(journalCoordinator)
        }

        /// Replaces the root lexical scope with a prebuilt immutable stdlib
        /// snapshot and reattaches the active mutation journal.
        func replaceRootScope(_ scope: LilaTypeScope) {
            env.scopes[0] = scope
            env.scopes[0].attachCheckJournal(journalCoordinator)
            typeQueryGeneration &+= 1
            typeQueryMemo.clear()
        }

        func freshSyntheticNameProgramHelper(base: String, scopeKey: String) -> String {
            let idx = syntheticNameCounters[scopeKey, default: 0]
            syntheticNameCounters[scopeKey] = idx + 1
            let hash = LilaStableHash.hex(LilaStableHash.fnv1a64(scopeKey))
            return "\(base)#\(hash)_\(idx)"
        }
    }

    struct CallableFrame {
        var returnType: LilaType? = nil
        var objectType: String? = nil
        var selfType: LilaType? = nil
        var selfMode: LilaSelfMode? = nil
        var activeTypeParams: [String: LilaTypespecExpr?] = [:] {
            didSet { refreshTypeParamContextFingerprint() }
        }
        var localTypeParams: Set<String> = [] {
            didSet { refreshTypeParamContextFingerprint() }
        }
        var associatedTypes: [String: LilaType] = [:] {
            didSet { refreshTypeParamContextFingerprint() }
        }
        /// Compact content-derived fingerprint of the active type-parameter
        /// context, refreshed only when those dictionaries change. Memo keys
        /// include the fingerprint instead of copying/hashing the dictionaries
        /// on every predicate lookup; being content-derived it stays correct
        /// across `withSavedState`/copy restores.
        private(set) var typeParamContextFingerprint: UInt64 = 0

        private mutating func refreshTypeParamContextFingerprint() {
            var hasher = Hasher()
            hasher.combine(activeTypeParams)
            hasher.combine(localTypeParams)
            hasher.combine(associatedTypes)
            typeParamContextFingerprint = UInt64(bitPattern: Int64(hasher.finalize()))
        }
        var allowedEffects: LilaEffectSet = .all
        var isPure: Bool { allowedEffects.isPure }
        var usedEffects: LilaEffectSet = .pure
        var violatesPurity: Bool = false
        var invokedEffectAgnosticRequirement: Bool = false
        var paramNames: Set<String> = []
        var params: [LilaParam] = []
        var paramScopeDepth: Int? = nil
        var scopeDepth: Int? = nil
        var key: String? = nil
        var displayName: String = "<function>"
        var lifetime: [LilaLifetimeSource]? = nil
        var isInComptimeContext: Bool = false
        var isInComptimeBlockOrExpr: Bool = false
        var isCheckingAbstractComptimeFunction: Bool = false
        var isInStructDeinit: Bool = false
        var structDeinitFields: Set<String> = []
        var structDeinitFieldScopeDepth: Int? = nil
        var enclosingLocalSelfContext: Bool = false
        var syncObjectName: String? = nil
        var isInsideSyncContext: Bool = false
        var isInsideIsolatedObject: Bool = false
        var allowLinkInCurrentTypeDecl: Bool = false
        var currentMethodVisibility: LilaVisibility? = nil
        var isInsideStdlib: Bool = false
        var isInsideStdThreadsModule: Bool = false
        var isInsideStdParallelPipeModule: Bool = false
        var isInsideStdParallelModule: Bool = false
        var strictness: LilaStrictnessLevel = .easy
        var allowedWarnings: LilaAllowedWarnings = .empty
        var methodMutatedSelf: Bool = false
        var isCheckingMonomorphizedCopy: Bool = false
        var isDeferredComptimeTemplateSpecialization: Bool = false
        var comptimeSelectorKind: ComptimeSelectorKind? = nil
        var callerEffectsForReflect: LilaEffectSet = .contained
        var activeComptimeParamDescriptors: [String: InvocationDescriptor] = [:]
        var allowImmediateCompileError: Bool = false
        var isCheckingComptimeFn: Bool = false
        var lastSpecializationParamUsage: [String: (read: Bool, mutated: Bool)] = [:]
        var topLevelLetSawNonFrozenOrMutableGlobal: Bool = false
        var abstractTypespecMethodCalls: [LilaExpr] = []
        /// Enclosing `@effects(<Base>, Adapts)` deferral context (inherited by closures).
        var isAdaptsScope: Bool = false
        var adaptsBaseEffects: LilaEffectSet = .pure
        /// Non-nil only while checking a monomorphized Adapts body and collecting its summary.
        var adaptsCollector: LilaAdaptsEffectCollector? = nil
        /// True while checking omitted/declaration default parameter expressions of an Adapts callable.
        var isCheckingAdaptsDefaultExpression: Bool = false
        /// True when the currently checked operation is one of the adapting categories.
        var checkingAdaptingOperation: Bool = false
        /// Template-level evidence used by the zero-adapting-operation strictness warning.
        var sawAdaptingOperation: Bool = false
        var isClosureBodyInheritingAdapts: Bool = false
    }

    enum MoveState: Equatable {
        case live
        case maybeMoved
        case moved
    }

    static let selfMoveKey = VarKey(scopeDepth: -1, name: "self")

    struct FlowState {
        /// Variables that MAY have been moved on at least one path (Moved ∪ MaybeMoved).
        var movedVariables: Set<VarKey> = []
        /// Variables that are DEFINITELY moved on ALL paths reaching this program point.
        var definitelyMovedVariables: Set<VarKey> = []
        /// Local Array variables that are definitely empty on all paths because
        /// `takeMove(mut arr)` detached their storage and no later mutation could
        /// repopulate them. Their scope-exit drop carries no element deinit effects.
        var definitelyEmptiedCollections: Set<VarKey> = []
        var bufTakeVariables: Set<VarKey> = []
        var activeLoopMovedCheck: (bodyScopeDepth: Int, baseline: Set<VarKey>)? = nil
        var initState: InitDefiniteState? = nil
        var activeLoopInitCheck: (baselineMaybeLet: Set<String>, baselineDefInit: Set<String>)? = nil
        var isolatedVariables: [VarKey: IsolationOrigin] = [:]
        var escapedVariables: [VarKey: String] = [:]
        var activeBorrowLocks: [ActiveBorrowLock] = []
        var loopDepth: Int = 0
        var currentLoopBodyScopeDepth: Int? = nil
        var iteratedPaths: [AccessPath] = []
        var breakMovedVariables: Set<VarKey> = []
        var breakDefinitelyMovedVariables: Set<VarKey> = []
        var breakDefinitelyEmptiedCollections: Set<VarKey> = []
        var hasBreakEdge: Bool = false
        var breakMaybeAssignedLetFields: Set<String> = []
        var pendingExitBreakMoved: Set<VarKey> = []
        var pendingExitBreakDefMoved: Set<VarKey> = []
        var pendingExitBreakDefEmptied: Set<VarKey> = []
        var pendingExitHasBreakEdge: Bool = false
        var pendingExitBreakMaybeLet: Set<String> = []

        func moveState(of key: VarKey) -> MoveState {
            if definitelyMovedVariables.contains(key) { return .moved }
            if movedVariables.contains(key) { return .maybeMoved }
            return .live
        }

        mutating func markMoved(_ key: VarKey) {
            movedVariables.insert(key)
            definitelyMovedVariables.insert(key)
            definitelyEmptiedCollections.remove(key)
            // A moved binding can no longer be referenced, so its owned borrow
            // locks (e.g. invocation captures consumed by `execute`) end here.
            // Moved `!Copyable` local composites keep their backing borrow locks
            // until the enclosing block exits.
            activeBorrowLocks.removeAll {
                $0.ownerScopeDepth == key.scopeDepth
                    && $0.ownerVarName == key.name
                    && $0.ownerPath == nil
                    && !$0.keepOnMove
            }
        }

        mutating func markLive(_ key: VarKey) {
            movedVariables.remove(key)
            definitelyMovedVariables.remove(key)
            definitelyEmptiedCollections.remove(key)
        }

        mutating func resetForCallable() {
            movedVariables = []
            definitelyMovedVariables = []
            definitelyEmptiedCollections = []
            bufTakeVariables = []
            activeLoopMovedCheck = nil
            initState = nil
            activeLoopInitCheck = nil
            isolatedVariables = [:]
            escapedVariables = [:]
            activeBorrowLocks = []
            loopDepth = 0
            currentLoopBodyScopeDepth = nil
            iteratedPaths = []
            breakMovedVariables = []
            breakDefinitelyMovedVariables = []
            breakDefinitelyEmptiedCollections = []
            hasBreakEdge = false
            breakMaybeAssignedLetFields = []
            pendingExitBreakMoved = []
            pendingExitBreakDefMoved = []
            pendingExitBreakDefEmptied = []
            pendingExitHasBreakEdge = false
            pendingExitBreakMaybeLet = []
        }

        mutating func popScope(remainingScopeCount count: Int) {
            movedVariables = movedVariables.filter { $0.scopeDepth < count }
            definitelyMovedVariables = definitelyMovedVariables.filter { $0.scopeDepth < count }
            definitelyEmptiedCollections = definitelyEmptiedCollections.filter { $0.scopeDepth < count }
            isolatedVariables = isolatedVariables.filter { $0.key.scopeDepth < count }
            escapedVariables = escapedVariables.filter { $0.key.scopeDepth < count }
            bufTakeVariables = bufTakeVariables.filter { $0.scopeDepth < count }
            activeBorrowLocks.removeAll { $0.ownerScopeDepth >= count }
            for i in activeBorrowLocks.indices {
                activeBorrowLocks[i].provenance.cursorLocks.removeAll {
                    $0.path.rootScopeDepth != LilaTypeChecker.tempRootDepth && $0.path.rootScopeDepth >= count
                }
            }
        }
    }

    struct UnboxedCallableHint: Equatable, Sendable {
        let params: [LilaFunctionParam]
        let returnType: LilaType?
    }

    struct SelfRecursiveClosureInfo: Equatable, Sendable {
        let name: String
        let structName: String
        let callTargetCanonicalName: String
        let takesSelf: Bool
        let selfParamName: String
        let params: [LilaParam]
        let returnType: LilaType
    }

    struct CheckContext {
        let program: ProgramCheckState
        var callable = CallableFrame()
        var flow = FlowState()
        var tryExpectedErrorType: LilaType? = nil
        var lastExprInvocationOrigin: InvocationOrigin? = nil
        var lastExprContainsLocalAccess: Bool = false
        var lastExprIsAbstractComptimeInvocation: Bool = false
        var whereCaptureGuard: WhereCaptureGuard? = nil
        var whereCheckContext: WhereCheckContext? = nil
        var isCheckingLocalClosureArg: Bool = false
        var isCheckingTakeCallArg: Bool = false
        var unboxedCallableHint: UnboxedCallableHint? = nil
        var selfRecursiveClosure: SelfRecursiveClosureInfo? = nil
        var isCheckingUnannotatedUnboxedClosureBody: Bool = false
        var isCheckingUnboxedClosureBody: Bool = false
        var closureCapturedVarNames: Set<String> = []
        var closureCopyCaptureNames: Set<String> = []
        var closureMutableCaptureNames: Set<String> = []
        var closureTakeableCaptureNames: Set<String> = []
        var closureMutatedCaptureNames: Set<String> = []
        var closureConsumedCaptureNames: Set<String> = []
        var closureCapturedPaths: [[String]: String] = [:]
        var closureInferredImpure: Bool = false
        var closureInferredReturnTypes: [LilaType]? = nil
        var pendingStatementWhereDecls: [String: PendingStmtWhereDecl] = [:]
        var emittedStatementWhereStmts: [LilaStmt] = []
        var pendingWhereMovedVars: Set<String> = []
        var lastExprProvenance: TwoComponentProvenance = .empty
        var lastExprDerivedThroughLink: Bool = false
        var isCheckingMemberAccessBase: Bool = false
        var readOnlyConditionContext: ConditionRestrictionContext? = nil
        var currentExpression: LilaExpr? = nil
        var lastCheckedExpression: LilaExpr? = nil
        var lastCheckedExpressionSpan: SourceSpan? = nil
        var currentStatement: LilaStmt? = nil
        var currentRegionSpan: SourceSpan? = nil
        var diagnosticSearchStartOffset: Int? = nil
        var syntaxContext: DiagnosticSyntaxContext? = nil
        var headerContainerSpan: SourceSpan? = nil
        var headerAnchorType: LilaType? = nil

        init(env: LilaTypeEnv) {
            self.program = ProgramCheckState(env: env)
        }

        /// Deterministic synthetic symbol name scoped to the current callable or
        /// top-level declaration. Unlike the legacy global counters, names do not
        /// depend on how much unrelated code was compiled earlier in the process.
        mutating func freshSyntheticName(for base: String) -> String {
            let scopeKey: String
            if let key = callable.key, !key.isEmpty {
                scopeKey = key
            } else if let stmt = currentStatement, let name = emittedDeclarationName(stmt) {
                scopeKey = "decl:\(name)"
            } else {
                scopeKey = "scope:\(callable.displayName)"
            }
            return program.freshSyntheticNameProgramHelper(base: base, scopeKey: scopeKey)
        }

        mutating func bindTypeParams(_ typeParams: [LilaTypeParam], clearExisting: Bool = false) {
            if clearExisting {
                callable.activeTypeParams = [:]
                callable.localTypeParams = []
            }
            for tp in typeParams {
                callable.activeTypeParams.updateValue(tp.activeEntry, forKey: tp.name)
                if tp.allowsLocal {
                    callable.localTypeParams.insert(tp.name)
                } else {
                    callable.localTypeParams.remove(tp.name)
                }
            }
        }

        mutating func popScope() {
            let poppedDepth = program.env.scopes.count - 1
            if !callable.isCheckingMonomorphizedCopy {
                program.strictness.finalizeScopes(
                    atOrAbove: poppedDepth,
                    suppress: false,
                    suppressUnusedParameters: callable.isDeferredComptimeTemplateSpecialization
                )
            }
            program.env.popScope()
            program.typeQueryGeneration &+= 1
            program.typeQueryMemo.clear()
            flow.popScope(remainingScopeCount: program.env.scopes.count)
        }

        mutating func resetStatementWhereState() {
            pendingStatementWhereDecls = [:]
            emittedStatementWhereStmts = []
            pendingWhereMovedVars = []
        }

        mutating func withAdaptingOperation<R>(_ body: (inout CheckContext) throws -> R) rethrows -> R {
            let saved = callable.checkingAdaptingOperation
            callable.checkingAdaptingOperation = true
            if callable.isAdaptsScope {
                callable.sawAdaptingOperation = true
            }
            defer { callable.checkingAdaptingOperation = saved }
            return try body(&self)
        }

        mutating func withSavedState<R>(_ body: (inout CheckContext) throws -> R) rethrows -> R {
            let saved = self
            defer { self = saved }
            return try body(&self)
        }

        /// Snapshot only the callable frame when a temporary resolution scope
        /// mutates type parameters/self context without touching flow or syntax state.
        mutating func withSavedCallableState<R>(_ body: (inout CheckContext) throws -> R) rethrows -> R {
            let saved = callable
            defer { callable = saved }
            return try body(&self)
        }

        /// Captures speculative state with lightweight field snapshots and a
        /// journal frame for touched environment/program maps, avoiding full
        /// environment copies and O(cache-size) capability snapshots.
        mutating func withAllowedWarnings<R>(
            _ extra: LilaAllowedWarnings,
            _ body: (inout CheckContext) throws -> R
        ) rethrows -> R {
            let saved = callable.allowedWarnings
            callable.allowedWarnings = saved.union(extra)
            defer { callable.allowedWarnings = saved }
            return try body(&self)
        }

        mutating func captureSpeculativeState() -> SpeculativeStateSnapshot {
            let coordinator = program.journalCoordinator
            let frameID = coordinator.begin()
            return SpeculativeStateSnapshot(
                context: self,
                journalToken: SpeculativeJournalToken(coordinator: coordinator, frameID: frameID),
                envScopes: program.env.scopes,
                envNextUniqueID: program.env.nextUniqueID,
                envCachedComptimeDecls: program.env.cachedComptimeDecls,
                envModuleTree: program.env.moduleTree,
                envSymbolIndex: program.env.symbolIndex,
                entryStrictness: program.entryStrictness,
                declStrictness: program.declStrictness,
                declAllowedWarnings: program.declAllowedWarnings,
                topLevelComptimeStrictness: program.topLevelComptimeStrictness,
                strictness: program.strictness,
                activeMonoKeys: program.activeMonoKeys,
                deferFunctionConstants: program.deferFunctionConstants,
                didDeferInstantiation: program.didDeferInstantiation,
                closureCounter: program.closureCounter,
                syntheticNameCounters: program.syntheticNameCounters,
                capturedNestedFunctionCanonicals: program.capturedNestedFunctionCanonicals,
                templateStrictnessOrder: program.templateStrictnessOrder,
                genericMethodSemanticCache: program.genericMethodSemanticCache
            )
        }

        mutating func restoreSpeculativeState(_ snapshot: SpeculativeStateSnapshot) {
            _ = snapshot.journalToken.restore(on: program)
            self = snapshot.context
            program.env.scopes = snapshot.envScopes
            program.env.nextUniqueID = snapshot.envNextUniqueID
            program.env.cachedComptimeDecls = snapshot.envCachedComptimeDecls
            program.env.moduleTree = snapshot.envModuleTree
            program.env.symbolIndex = snapshot.envSymbolIndex
            program.entryStrictness = snapshot.entryStrictness
            program.declStrictness = snapshot.declStrictness
            program.declAllowedWarnings = snapshot.declAllowedWarnings
            program.topLevelComptimeStrictness = snapshot.topLevelComptimeStrictness
            program.strictness = snapshot.strictness
            program.activeMonoKeys = snapshot.activeMonoKeys
            program.deferFunctionConstants = snapshot.deferFunctionConstants
            program.didDeferInstantiation = snapshot.didDeferInstantiation
            program.closureCounter = snapshot.closureCounter
            program.syntheticNameCounters = snapshot.syntheticNameCounters
            program.capturedNestedFunctionCanonicals = snapshot.capturedNestedFunctionCanonicals
            program.templateStrictnessOrder = snapshot.templateStrictnessOrder
            program.genericMethodSemanticCache = snapshot.genericMethodSemanticCache
            program.typeQueryGeneration &+= 1
            program.typeQueryMemo.clear()
        }

        mutating func withMonomorphizedBody<R>(
            isDeferredComptimeTemplate: Bool = false,
            _ body: (inout CheckContext) throws -> R
        ) rethrows -> R {
            // `program` is a reference shared with saved contexts, so isolate the strictness
            // tracker while checking the generated body and restore it afterward.
            let savedStrictness = program.strictness
            program.strictness = LilaStrictnessTracker()
            defer {
                let finished = program.strictness
                program.strictness = savedStrictness
                if isDeferredComptimeTemplate {
                    program.strictness.mergeDiagnostics(from: finished)
                }
            }
            return try withSavedState { ctx in
                ctx.callable.isCheckingMonomorphizedCopy = !isDeferredComptimeTemplate
                ctx.callable.isDeferredComptimeTemplateSpecialization = isDeferredComptimeTemplate
                ctx.callable.comptimeSelectorKind = nil
                ctx.callable.allowImmediateCompileError = false
                ctx.callable.lastSpecializationParamUsage = [:]
                ctx.resetStatementWhereState()
                ctx.whereCaptureGuard = nil
                ctx.whereCheckContext = nil
                ctx.closureCapturedVarNames = []
                ctx.closureCopyCaptureNames = []
                ctx.closureMutableCaptureNames = []
                ctx.closureTakeableCaptureNames = []
                ctx.closureMutatedCaptureNames = []
                ctx.closureConsumedCaptureNames = []
                ctx.isCheckingUnboxedClosureBody = false
                ctx.closureCapturedPaths = [:]
                ctx.isCheckingLocalClosureArg = false
                ctx.isCheckingMemberAccessBase = false
                ctx.readOnlyConditionContext = nil
                return try body(&ctx)
            }
        }
    }

    /// Cancels a speculative journal frame if the snapshot is abandoned on
    /// success; `restore` consumes it and rolls the touched entries back.
    final class SpeculativeJournalToken {
        private let coordinator: LilaCheckJournalCoordinator
        private let frameID: Int
        private var consumed = false

        init(coordinator: LilaCheckJournalCoordinator, frameID: Int) {
            self.coordinator = coordinator
            self.frameID = frameID
        }

        func restore(on program: ProgramCheckState) -> Bool {
            guard !consumed else { return false }
            consumed = true
            return LilaCheckStateJournal.rollback(frameID: frameID, program: program)
        }

        deinit {
            if !consumed {
                coordinator.cancel(frameID)
            }
        }
    }

    struct SpeculativeStateSnapshot {
        let context: CheckContext
        let journalToken: SpeculativeJournalToken
        let envScopes: [LilaTypeScope]
        let envNextUniqueID: Int
        let envCachedComptimeDecls: [LilaStmt]
        let envModuleTree: LilaModuleTree?
        let envSymbolIndex: ProgramSymbolIndex?
        let entryStrictness: LilaStrictnessLevel
        let declStrictness: [String: LilaStrictnessLevel]
        let declAllowedWarnings: [String: LilaAllowedWarnings]
        let topLevelComptimeStrictness: [Int: LilaStrictnessLevel]
        let strictness: LilaStrictnessTracker
        let activeMonoKeys: [String]
        let deferFunctionConstants: Bool
        let didDeferInstantiation: Bool
        let closureCounter: Int
        let syntheticNameCounters: [String: Int]
        let capturedNestedFunctionCanonicals: Set<String>
        let templateStrictnessOrder: [String]
        let genericMethodSemanticCache: [String: LilaObjectMethod]
    }

    static func persistWhereScopeSymbols(
        scopeIdx: Int,
        whereInternalMonos: [LilaStmt],
        loweredWhereDecls: [LilaStmt],
        ctx: inout CheckContext
    ) {
        let scope = ctx.program.env.scopes[scopeIdx]
        for (sName, sDef) in scope.structs where sDef.typeParams.isEmpty {
            ctx.program.env.instantiatedStructs[sName] = sDef
        }
        for (uName, uDef) in scope.unions where uDef.typeParams.isEmpty {
            ctx.program.env.instantiatedUnions[uName] = uDef
        }
        for (oName, oDef) in scope.objects where oDef.typeParams.isEmpty {
            ctx.program.env.instantiatedObjects[oName] = oDef
        }
        for (nName, nDef) in scope.newtypes {
            ctx.program.env.persistedNewtypes[nName] = nDef
        }
        for fSig in scope.functions.values where fSig.typeParams.isEmpty && !fSig.params.contains(where: \.isComptime) {
            ctx.program.env.instantiatedFunctions[fSig.canonicalName] = fSig
            if fSig.isComptime, ctx.program.env.comptimeFunctions[fSig.canonicalName] == nil {
                ctx.program.env.comptimeFunctions[fSig.canonicalName] = fSig
            }
        }
        ctx.program.emittedMonoDeclsByDepth[0, default: []].append(contentsOf: whereInternalMonos)
        ctx.program.emittedMonoDeclsByDepth[0, default: []].append(contentsOf: loweredWhereDecls)
    }

    struct LValueInfo {
        let type: LilaType
        let canAssignLetField: Bool
    }

    static func makeSyntaxContext(for span: SourceSpan?, ctx: CheckContext) -> DiagnosticSyntaxContext? {
        guard let span else { return nil }
        guard let nodes = ctx.program.syntaxNodesByStatementSpan[span] else {
            return nil
        }
        return DiagnosticSyntaxContext(rootSpan: span, nodes: nodes)
    }

    static func withSyntaxContext<T>(
        forDeclaration canonicalName: String,
        ctx: inout CheckContext,
        _ body: (inout CheckContext) throws -> T
    ) throws -> T {
        let span = sourceDeclarationSpan(for: canonicalName, ctx: ctx)
        guard let span, let nodes = ctx.program.syntaxNodesByStatementSpan[span] else {
            return try body(&ctx)
        }
        if let current = ctx.syntaxContext, current.rootSpan == span {
            return try body(&ctx)
        }
        let saved = ctx.syntaxContext
        ctx.syntaxContext = DiagnosticSyntaxContext(rootSpan: span, nodes: nodes)
        defer { ctx.syntaxContext = saved }
        return try body(&ctx)
    }

    static func sourceDeclarationSpan(for canonicalName: String, ctx: CheckContext) -> SourceSpan? {
        guard let tree = ctx.program.env.moduleTree else { return nil }
        return resolveSyntaxDeclarationSpan(name: canonicalName, declSpans: tree.declSpans)
    }

    static func attachHeaderDiagnosticSpanIfNeeded(
        _ error: LilaCompileError,
        ctx: CheckContext,
        anchorType: LilaType? = nil,
        containerSpan: SourceSpan? = nil
    ) -> LilaCompileError {
        guard error.span == nil, let context = ctx.syntaxContext else { return error }
        let container = containerSpan ?? ctx.headerContainerSpan
        let located = attachParserDiagnosticSpanIfNeeded(
            error,
            context: context,
            anchorType: anchorType ?? ctx.headerAnchorType,
            containerSpan: container
        )
        if located.span != nil { return located }
        // Header/member validators can raise diagnostics not covered by the
        // token-level resolver (e.g. pointer/lifetime rules). Keep them attached
        // to the declaration being validated instead of letting the outer
        // message-based locator fall back to an unrelated stdlib declaration.
        if let container { return error.withSpan(container) }
        if let root = context.rootSpan { return error.withSpan(root) }
        return error
    }

    /// Runs `body` with the parser-recorded syntax tree for a declaration active and
    /// attaches an exact header/type span if the body throws a span-less diagnostic.
    static func withDeclarationSyntaxContext<T>(
        name: String?,
        kind: String? = nil,
        anchorType: LilaType? = nil,
        ctx: inout CheckContext,
        _ body: (inout CheckContext) throws -> T
    ) throws -> T {
        let savedSyntax = ctx.syntaxContext
        let savedContainer = ctx.headerContainerSpan
        let savedAnchor = ctx.headerAnchorType
        defer {
            ctx.syntaxContext = savedSyntax
            ctx.headerContainerSpan = savedContainer
            ctx.headerAnchorType = savedAnchor
        }
        if let name, let span = sourceDeclarationSpan(for: name, ctx: ctx) {
            if let nodes = ctx.program.syntaxNodesByStatementSpan[span] {
                if ctx.syntaxContext?.rootSpan != span {
                    ctx.syntaxContext = DiagnosticSyntaxContext(rootSpan: span, nodes: nodes)
                }
            } else {
                ctx.syntaxContext = nil
            }
        }
        ctx.headerContainerSpan = nil
        ctx.headerAnchorType = anchorType
        do {
            return try body(&ctx)
        } catch let error as LilaCompileError {
            throw attachHeaderDiagnosticSpanIfNeeded(error, ctx: ctx)
        }
    }

    /// Restricts header/type span lookup to one parameter, field, return-type, or member
    /// occurrence while resolving or validating an AST node.
    static func withHeaderSpanContext<T>(
        containerSpan: SourceSpan?,
        anchorType: LilaType?,
        ctx: inout CheckContext,
        _ body: (inout CheckContext) throws -> T
    ) throws -> T {
        let savedContainer = ctx.headerContainerSpan
        let savedAnchor = ctx.headerAnchorType
        ctx.headerContainerSpan = containerSpan
        ctx.headerAnchorType = anchorType
        defer {
            ctx.headerContainerSpan = savedContainer
            ctx.headerAnchorType = savedAnchor
        }
        do {
            return try body(&ctx)
        } catch let error as LilaCompileError {
            throw attachHeaderDiagnosticSpanIfNeeded(error, ctx: ctx)
        }
    }

    static func currentTypeInstantiationSpan(for type: LilaType, ctx: CheckContext) -> SourceSpan? {
        guard let context = ctx.syntaxContext else { return nil }
        return context.resolveHeaderSpan(
            for: .comptimeError(""),
            anchorType: type,
            containerSpan: ctx.headerContainerSpan
        )
    }

    static func attachDiagnosticSpan(
        _ error: LilaCompileError,
        expr: LilaExpr? = nil,
        stmt: LilaStmt? = nil,
        ctx: inout CheckContext
    ) -> LilaCompileError {
        guard error.span == nil else { return error }
        guard let region = ctx.currentRegionSpan else { return error }
        let sourceIndex = ctx.program.diagnosticSourceIndex
        let startOffset = ctx.diagnosticSearchStartOffset
        let rawExpr = expr ?? ctx.currentExpression
        let rawStatement = stmt ?? ctx.currentStatement
        if let rawExpr {
            let located: SourceSpan?
            if rawExpr == ctx.lastCheckedExpression, let lastSpan = ctx.lastCheckedExpressionSpan {
                located = lastSpan
            } else {
                located = ctx.syntaxContext?.resolve(expr: rawExpr)
            }
            if let located {
                ctx.diagnosticSearchStartOffset = located.utf8Offset + located.length
                return error.withSpan(located)
            }
        }
        let headerAnchorType: LilaType? = {
            if let rawStatement {
                switch rawStatement.unwrappingDocAndAllow.stmt {
                case .letDecl(_, _, let type, _), .varDecl(_, let type, _):
                    return type
                case .letDestructure(_, _, let type, _):
                    return type
                default:
                    return nil
                }
            }
            return nil
        }()
        let headerContainer: SourceSpan? = {
            if let rawStatement, let located = ctx.syntaxContext?.resolve(stmt: rawStatement) {
                return located
            }
            return ctx.headerContainerSpan
        }()
        if rawExpr == nil,
           let located = ctx.syntaxContext?.resolveHeaderSpan(
               for: error,
               anchorType: ctx.headerAnchorType ?? headerAnchorType,
               containerSpan: ctx.headerContainerSpan ?? headerContainer
           ) {
            ctx.diagnosticSearchStartOffset = located.utf8Offset + located.length
            return error.withSpan(located)
        }
        if rawExpr == nil, let located = ctx.syntaxContext?.resolve(stmt: rawStatement) {
            ctx.diagnosticSearchStartOffset = located.utf8Offset + located.length
            return error.withSpan(located)
        }
        // Exact parser spans exist for parsed source. Token projections below remain a
        // fallback for synthesized AST nodes and manually constructed files.
        if let rawExpr,
           let located = sourceIndex.locate(expr: rawExpr, in: region, searchStartOffset: startOffset) {
            ctx.diagnosticSearchStartOffset = located.utf8Offset + located.length
            return error.withSpan(located)
        }
        let preferMessage: Bool = {
            guard expr == nil, ctx.currentExpression == nil, let rawStatement else { return false }
            switch rawStatement {
            case .letDecl, .letDestructure, .varDecl:
                return true
            default:
                return false
            }
        }()
        if preferMessage,
           let located = sourceIndex.locate(
               diagnosticMessage: error.description,
               in: region,
               searchStartOffset: startOffset
           ) {
            ctx.diagnosticSearchStartOffset = located.utf8Offset + located.length
            return error.withSpan(located)
        }
        if let rawStatement,
           let located = sourceIndex.locate(stmt: rawStatement, in: region, searchStartOffset: startOffset) {
            ctx.diagnosticSearchStartOffset = located.utf8Offset + located.length
            return error.withSpan(located)
        }
        if let located = sourceIndex.locate(
            diagnosticMessage: error.description,
            in: region,
            searchStartOffset: startOffset
        ) {
            ctx.diagnosticSearchStartOffset = located.utf8Offset + located.length
            return error.withSpan(located)
        }
        return error.withSpan(region)
    }

    static func attachParserDiagnosticSpanIfAvailable(
        _ error: LilaCompileError,
        tree: LilaModuleTree?
    ) -> LilaCompileError {
        guard error.span == nil, let span = resolveParserDiagnosticSpan(for: error, in: tree) else {
            return error
        }
        return error.withSpan(span)
    }

    static func attachDiagnosticSpanByMessage(
        _ error: LilaCompileError,
        spans: [SourceSpan?],
        sourceIndex: DiagnosticSourceIndex
    ) -> LilaCompileError {
        guard error.span == nil else { return error }
        for case let span? in spans {
            if let located = sourceIndex.locate(
                diagnosticMessage: error.description,
                in: span,
                searchStartOffset: nil
            ) {
                return error.withSpan(located)
            }
        }
        return error
    }

    static func topLevelStatementSpan(
        _ stmt: LilaStmt,
        tree: LilaModuleTree,
        index: ProgramSymbolIndex
    ) -> SourceSpan? {
        func lookup(_ name: String) -> SourceSpan? {
            index.span(forCanonical: name) ?? tree.declSpans[name]
        }
        func firstPatternName(_ pattern: LilaPattern) -> String? {
            switch pattern {
            case .identifier(let n), .binding(let n), .mutableBinding(let n):
                return n
            case .tuple(let subs):
                for sub in subs { if let n = firstPatternName(sub) { return n } }
                return nil
            case .variant(_, _, let subs):
                for sub in subs { if let n = firstPatternName(sub) { return n } }
                return nil
            case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
                return nil
            }
        }
        switch stmt {
        case .documented(_, let inner):
            return topLevelStatementSpan(inner, tree: tree, index: index)
        case .allowWarnings(let payload):
            return topLevelStatementSpan(payload.stmt, tree: tree, index: index)
        case .letDecl(_, let name, _, _):
            return lookup(name)
        case .letDestructure(_, let pattern, _, _):
            return firstPatternName(pattern).flatMap(lookup)
        case .varDecl(let name, _, _):
            return lookup(name)
        case .funcDecl(_, _, _, let name, _, _, _, _, _, _),
             .structDecl(_, _, let name, _, _, _, _),
             .unionDecl(_, _, let name, _, _, _, _, _, _),
             .objectDecl(_, _, _, _, _, let name, _, _, _, _, _, _, _, _, _),
             .newtypeDecl(_, let name, _, _),
             .aliasDecl(_, let name, _),
             .aliasTypeDecl(_, let name, _),
             .genericAliasDecl(_, let name, _, _),
             .typespecDecl(_, let name, _, _, _, _):
            return lookup(name)
        case .comptimeBlock, .comptimeIf, .comptimeMatch, .strictnessDirective, .moduleHeader, .moduleDecl, .openDecl,
             .assignment, .memberAssignment, .subscriptAssignment, .ifElse, .whileLoop,
             .forLoop, .forRangeLoop, .forEachLoop, .forEachPatternLoop, .breakStmt,
             .continueStmt, .returnStmt, .block, .matchStmt, .closureDecl,
             .stmtWithWhere, .expr:
            return nil
        }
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
                if let (_, depth) = ctx.program.env.lookupVariableWithDepth(name) {
                    ctx.program.strictness.markVariableMutated(scopeDepth: depth, name: name)
                }
                return
            case .selfRef:
                if ctx.callable.selfMode == .mutating {
                    ctx.callable.methodMutatedSelf = true
                }
                return
            default:
                return
            }
        }
    }

    private static func countReachableStdlibDeclarations(in resolved: ResolvedProgram) -> Int {
        let stdlibNames = resolved.stdlibCanonicalNames
        guard !stdlibNames.isEmpty else { return 0 }
        var count = 0
        for stmt in resolved.moduleConstStmts {
            if let name = emittedDeclarationName(stmt), stdlibNames.contains(name) {
                count += 1
            }
        }
        for stmt in resolved.otherDeclStmts {
            if let name = emittedDeclarationName(stmt), stdlibNames.contains(name) {
                count += 1
            }
        }
        return count
    }

    // MARK: Public Entry Points

    public struct CheckedProgram: Sendable {
        public let lowered: LoweredProgram
        public let statements: [LilaStmt]
        public let mainName: String?
        public let mainReturnType: LilaType
        public let warnings: [LilaCompileWarning]
    }

    /// Type-checks and lowers a complete single-file LILA program, returning `CheckedProgram` with `LoweredProgram` and `CheckedExprTypeTable`.
    public static func checkAndLowerProgram(
        _ statements: [LilaStmt],
        stdlibPath: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        runtimeHost: LilaRuntimeHost? = nil
    ) throws -> CheckedProgram {
        let checked = try checkAndLowerProgram(
            files: [LilaParsedFile(name: "main.lila", statements: statements)],
            requireEntryFile: true,
            stdlibPath: stdlibPath,
            defaultStrictness: defaultStrictness,
            buildMode: buildMode,
            runtimeHost: runtimeHost
        )
        guard checked.mainName != nil else {
            throw LilaCompileError.missingEntryPoint("main")
        }
        return checked
    }

    /// Type-checks and lowers a complete single-file LILA program, validating top-level declarations and `main()`.
    public static func checkProgram(
        _ statements: [LilaStmt],
        stdlibPath: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        runtimeHost: LilaRuntimeHost? = nil
    ) throws -> (statements: [LilaStmt], mainName: String, mainReturnType: LilaType) {
        let checked = try checkProgramWithWarnings(
            statements,
            stdlibPath: stdlibPath,
            defaultStrictness: defaultStrictness,
            buildMode: buildMode,
            runtimeHost: runtimeHost
        )
        return (checked.statements, checked.mainName, checked.mainReturnType)
    }

    public static func checkProgramWithWarnings(
        _ statements: [LilaStmt],
        stdlibPath: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        runtimeHost: LilaRuntimeHost? = nil
    ) throws -> (statements: [LilaStmt], mainName: String, mainReturnType: LilaType, warnings: [LilaCompileWarning]) {
        let checked = try checkAndLowerProgram(
            statements,
            stdlibPath: stdlibPath,
            defaultStrictness: defaultStrictness,
            buildMode: buildMode,
            runtimeHost: runtimeHost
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
        defaultStrictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        runtimeHost: LilaRuntimeHost? = nil
    ) throws -> (statements: [LilaStmt], mainName: String?, mainReturnType: LilaType) {
        let checked = try checkProgramWithWarnings(
            files: files,
            requireEntryFile: requireEntryFile,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            defaultStrictness: defaultStrictness,
            buildMode: buildMode,
            runtimeHost: runtimeHost
        )
        return (checked.statements, checked.mainName, checked.mainReturnType)
    }

    public static func checkProgramWithWarnings(
        files: [LilaParsedFile],
        requireEntryFile: Bool = true,
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        runtimeHost: LilaRuntimeHost? = nil
    ) throws -> (statements: [LilaStmt], mainName: String?, mainReturnType: LilaType, warnings: [LilaCompileWarning]) {
        let checked = try checkAndLowerProgram(
            files: files,
            requireEntryFile: requireEntryFile,
            stdlibPath: stdlibPath,
            sourceRoot: sourceRoot,
            defaultStrictness: defaultStrictness,
            buildMode: buildMode,
            runtimeHost: runtimeHost
        )
        return (checked.statements, checked.mainName, checked.mainReturnType, checked.warnings)
    }

    /// Type-checks and lowers a multi-file LILA program into a strictly lowered `LoweredProgram` + `CheckedExprTypeTable`.
    public static func checkAndLowerProgram(
        files: [LilaParsedFile],
        requireEntryFile: Bool = true,
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        runtimeHost: LilaRuntimeHost? = nil
    ) throws -> CheckedProgram {
        let cacheEnabled = LilaCompilationCache.shared.isEnabled
        let allSourcesAvailable = files.allSatisfy { $0.source != nil }
        let cachedSourceHash: String? = (cacheEnabled && allSourcesAvailable)
            ? LilaCacheKeys.sourceContentHash(files: files)
            : nil
        let preparedStdlib = try LilaModuleSystem.prepareStandardLibraryForCompilation(
            stdlibPath: stdlibPath,
            existingFiles: files
        )
        let checkedProgramKey: String? = (cacheEnabled && allSourcesAvailable)
            ? LilaCacheKeys.checkedProgramKey(
                sourceHash: cachedSourceHash ?? "",
                stdlibSnapshotID: preparedStdlib.snapshotID,
                strictness: defaultStrictness,
                buildMode: buildMode,
                requireEntryFile: requireEntryFile,
                sourceRoot: sourceRoot,
                stdlibPath: stdlibPath
            )
            : nil
        if let checkedProgramKey,
           let cached = LilaCompilationCache.shared.lookupCheckedProgram(key: checkedProgramKey) {
            return cached
        }
        let resolved = try LilaPerformanceProfiler.shared.measure(.moduleResolve) {
            try LilaModuleSystem.compileFilesPrepared(
                files,
                stdlib: preparedStdlib,
                requireEntryFile: requireEntryFile,
                sourceRoot: sourceRoot,
                defaultStrictness: defaultStrictness
            )
        }

        var env = LilaTypeEnv()
        env.moduleTree = resolved.moduleTree
        env.symbolIndex = resolved.symbolIndex
        env.stdlibCanonicalNames = resolved.stdlibCanonicalNames
        var ctx = CheckContext(env: env)
        ctx.program.declStrictness = resolved.declStrictness
        ctx.program.declAllowedWarnings = resolved.declAllowedWarnings
        ctx.program.entryStrictness = resolved.entryStrictness
        ctx.program.buildMode = buildMode
        ctx.program.stdlibSnapshotID = resolved.stdlibSnapshotID
        ctx.program.runtimeHost = runtimeHost
        ctx.program.deferredResolutionContexts = resolved.deferredResolutionContexts
        ctx.program.nextDeferredResolutionContextID = resolved.nextDeferredContextID
        ctx.program.deferredOpenTracker = resolved.deferredOpenTracker
        ctx.program.diagnosticSourceIndex = DiagnosticSourceIndex(moduleTree: resolved.moduleTree)
        ctx.program.syntaxNodesByStatementSpan = resolved.moduleTree.syntaxNodesByStatementSpan
        if let cachedSourceHash {
            ctx.program.comptimeMemoIdentity = LilaCacheKeys.comptimeMemoIdentity(
                files: files,
                stdlibSnapshotID: resolved.stdlibSnapshotID,
                strictness: defaultStrictness,
                buildMode: buildMode,
                sourceHash: cachedSourceHash
            ) ?? ""
        }
        ctx.callable.strictness = resolved.entryStrictness
        let reachableStdlibDeclarationCount = countReachableStdlibDeclarations(in: resolved)
        applyStdlibHeaderSnapshot(
            to: &ctx,
            stdlibPath: stdlibPath,
            snapshotID: resolved.stdlibSnapshotID,
            allowBuild: reachableStdlibDeclarationCount >= minimumReachableStdlibDeclarationsForHeaderBuild
        )
        // Map comptime-block strictness indices onto positions in the flattened declaration list.
        let comptimeOffset = resolved.moduleConstStmts.count + resolved.entryGlobalStmts.count
        for (idx, level) in resolved.comptimeBlockStrictness {
            ctx.program.topLevelComptimeStrictness[comptimeOffset + idx] = level
        }

        let allInputDecls = resolved.moduleConstStmts + resolved.entryGlobalStmts + resolved.otherDeclStmts
        registerTypespecDefaultMethods(from: allInputDecls, into: &ctx.program.env)
        if cacheEnabled && files.count > 1 {
            ctx.program.userDeclarationFingerprints = LilaCacheKeys.buildUserDeclarationFingerprints(
                statements: allInputDecls,
                tree: resolved.moduleTree,
                stdlibCanonicalNames: resolved.stdlibCanonicalNames
            )
        }
        let topLevelSpans = allInputDecls.map {
            topLevelStatementSpan($0, tree: resolved.moduleTree, index: resolved.symbolIndex)
        }
        ctx.program.topLevelStatementSpans = topLevelSpans
        var lowered: [LilaStmt]
        do {
            lowered = try LilaPerformanceProfiler.shared.measure(.typeCheck) {
                try checkStatementList(
                    allInputDecls,
                    isTopLevelProgram: true,
                    statementSpans: topLevelSpans,
                    ctx: &ctx
                )
            }
        } catch let error as LilaCompileError {
            if error.span == nil {
                var locatedError = attachParserDiagnosticSpanIfAvailable(error, tree: resolved.moduleTree)
                if locatedError.span == nil {
                    let sourceIndex = ctx.program.diagnosticSourceIndex
                    for span in topLevelSpans {
                        guard let span else { continue }
                        ctx.currentRegionSpan = span
                        if let found = sourceIndex.locate(
                            diagnosticMessage: error.description,
                            in: span,
                            searchStartOffset: nil
                        ) {
                            locatedError = error.withSpan(found)
                            break
                        }
                    }
                }
                if locatedError.span == nil {
                    locatedError = attachDiagnosticSpan(error, ctx: &ctx)
                }
                throw locatedError
            }
            throw error
        }
        do {
            try LilaPerformanceProfiler.shared.measure(.postAudit) {
                try PostCheckAudits.runProgramAudits(
                    tree: resolved.moduleTree,
                    env: ctx.program.env,
                    canonicalAliasTargets: resolved.canonicalAliasTargets,
                    strictness: &ctx.program.strictness,
                    program: ctx.program
                )
            }
        } catch let error as LilaCompileError {
            var located = attachParserDiagnosticSpanIfAvailable(error, tree: resolved.moduleTree)
            if located.span == nil {
                located = attachDiagnosticSpanByMessage(
                    error,
                    spans: topLevelSpans,
                    sourceIndex: ctx.program.diagnosticSourceIndex
                )
            }
            throw located
        }

        var mainName: String? = nil
        var mainReturnType: LilaType = .void
        if requireEntryFile {
            guard let mainSig = ctx.program.env.scopes[0].functions["main"] else {
                if let entryID = resolved.moduleTree.entryModuleID,
                   let decl = resolved.moduleTree.nodes[entryID].declarations["main"],
                   decl.kind != .funcDecl {
                    throw LilaCompileError.invalidEntryPoint("'main' must be a 'fn' declared directly at the top level of the entry file")
                }
                if ctx.program.env.scopes[0].functionAliases["main"] != nil {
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

        let comptimeConfigurationIdentity = [
            resolved.stdlibSnapshotID,
            LilaCacheConfig.buildKey(for: buildMode),
            defaultStrictness.rawValue,
        ].joined(separator: "|")
        let loweredCacheBaseKey: String? = files.allSatisfy({ $0.source != nil })
            ? LilaCacheKeys.loweredProgramCacheKey(
                files: files,
                stdlibSnapshotID: resolved.stdlibSnapshotID,
                strictness: defaultStrictness,
                buildMode: buildMode,
                mainName: mainName,
                mainReturnType: mainReturnType,
                sourceHash: cachedSourceHash
            )
            : nil
        lowered = try injectGenericMethodSpecializations(into: lowered, program: ctx.program)
        do {
            let evaluation = try LilaVMComptimeEvaluator.evaluatePass(
                statements: lowered,
                typeEnv: ctx.program.env,
                runtimeHost: runtimeHost,
                cacheIdentity: ctx.program.comptimeMemoIdentity.isEmpty
                    ? nil
                    : ctx.program.comptimeMemoIdentity,
                configurationIdentity: comptimeConfigurationIdentity
            )
            lowered = evaluation.statements
            lowered = try injectGenericMethodSpecializations(into: lowered, program: ctx.program)
            if evaluation.observedHostSensitiveState {
                ctx.program.comptimeObservedHostSensitiveState = true
            }
        } catch let error as LilaCompileError {
            var located = attachParserDiagnosticSpanIfAvailable(error, tree: resolved.moduleTree)
            if located.span == nil {
                located = attachDiagnosticSpanByMessage(
                    error,
                    spans: topLevelSpans,
                    sourceIndex: ctx.program.diagnosticSourceIndex
                )
            }
            throw located
        }
        var validationCtx = ctx
        try LilaTypeChecker.validateInheritedDefaultEffectsAtImplementors(ctx: &validationCtx)
        var wrapperCtx = validationCtx
        try LilaTypeChecker.materializeAllSynchronizedDefaultWrappers(ctx: &wrapperCtx)
        let loweredWithDefaults = try LilaTypeChecker.injectSynchronizedDefaultWrappers(
            into: lowered,
            env: wrapperCtx.program.env
        )
        var loweredProgram = try LilaPerformanceProfiler.shared.measure(.loweredAST) {
            try LoweredASTBuilder.lowerProgram(
                statements: loweredWithDefaults,
                mainName: mainName,
                mainReturnType: mainReturnType,
                typeEnv: ctx.program.env,
                allowComptimeNodes: false
            )
        }
        loweredProgram.declarationOrigins = LilaPerformanceProfiler.shared.measure(.loweredAST) {
            computeLoweredStatementOrigins(
                statements: lowered,
                resolved: resolved
            )
        }
        loweredProgram.stdlibSnapshotID = resolved.stdlibSnapshotID
        loweredProgram.buildKey = LilaCacheConfig.buildKey(for: buildMode)
        if let baseKey = loweredCacheBaseKey,
           !ctx.program.comptimeObservedHostSensitiveState {
            // The lowered-content identity is materialized lazily by backends
            // that actually consult the IR/bytecode/C caches. Check-only
            // compilations must not pay whole-program fingerprinting cost.
            loweredProgram.cacheKey = baseKey
        }
        let checked = CheckedProgram(
            lowered: loweredProgram,
            statements: lowered,
            mainName: mainName,
            mainReturnType: mainReturnType,
            warnings: resolved.warnings + ctx.program.strictness.warnings
        )
        if let checkedProgramKey, !ctx.program.comptimeObservedHostSensitiveState {
            LilaCompilationCache.shared.storeCheckedProgram(key: checkedProgramKey, program: checked)
        }
        return checked
    }

    /// Type-checks and lowers interactive REPL statements against an existing `LilaTypeEnv`.
    public static func checkInteractive(
        _ statements: [LilaStmt],
        in typeEnv: LilaTypeEnv,
        stdlibPath: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        runtimeHost: LilaRuntimeHost? = nil
    ) throws -> (statements: [LilaStmt], nextTypeEnv: LilaTypeEnv) {
        let checked = try checkInteractiveWithWarnings(
            statements,
            in: typeEnv,
            stdlibPath: stdlibPath,
            defaultStrictness: defaultStrictness,
            buildMode: buildMode,
            runtimeHost: runtimeHost
        )
        return (checked.statements, checked.nextTypeEnv)
    }

    public static func checkInteractiveWithWarnings(
        _ statements: [LilaStmt],
        in typeEnv: LilaTypeEnv,
        stdlibPath: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        runtimeHost: LilaRuntimeHost? = nil
    ) throws -> (statements: [LilaStmt], nextTypeEnv: LilaTypeEnv, warnings: [LilaCompileWarning]) {
        let checked = try checkAndLowerInteractive(
            statements,
            in: typeEnv,
            stdlibPath: stdlibPath,
            defaultStrictness: defaultStrictness,
            buildMode: buildMode,
            runtimeHost: runtimeHost
        )
        return (checked.statements, checked.nextTypeEnv, checked.warnings)
    }

    private static func checkInteractiveResolvedProgram(
        _ program: ResolvedProgram,
        checkDeadlocksAndStrictness: Bool,
        preloadStdlibHeaders: Bool = false,
        stdlibPath: String? = nil,
        ctx: inout CheckContext,
        warnings: inout [LilaCompileWarning]
    ) throws -> [LilaStmt] {
        warnings.append(contentsOf: program.warnings)
        ctx.program.env.moduleTree = program.moduleTree
        ctx.program.env.symbolIndex = program.symbolIndex
        ctx.program.env.stdlibCanonicalNames.formUnion(program.stdlibCanonicalNames)
        if !program.stdlibSnapshotID.isEmpty {
            ctx.program.stdlibSnapshotID = program.stdlibSnapshotID
            ctx.program.env.stdlibSnapshotID = program.stdlibSnapshotID
        } else if ctx.program.stdlibSnapshotID.isEmpty {
            ctx.program.stdlibSnapshotID = ctx.program.env.stdlibSnapshotID
        }
        if preloadStdlibHeaders,
           !ctx.program.preloadedStdlibHeaders,
           !program.stdlibSnapshotID.isEmpty {
            applyStdlibHeaderSnapshot(
                to: &ctx,
                stdlibPath: stdlibPath,
                snapshotID: program.stdlibSnapshotID
            )
        }
        ctx.program.syntaxNodesByStatementSpan = program.moduleTree.syntaxNodesByStatementSpan
        ctx.program.declStrictness.merge(program.declStrictness) { _, new in new }
        ctx.program.declAllowedWarnings.merge(program.declAllowedWarnings) { _, new in new }
        ctx.program.entryStrictness = program.entryStrictness
        ctx.program.deferredResolutionContexts.merge(program.deferredResolutionContexts) { _, new in new }
        ctx.program.nextDeferredResolutionContextID = max(ctx.program.nextDeferredResolutionContextID, program.nextDeferredContextID)
        if let tracker = program.deferredOpenTracker {
            ctx.program.deferredOpenTracker = tracker
        }
        ctx.callable.strictness = program.entryStrictness
        let comptimeOffset = program.moduleConstStmts.count + program.entryGlobalStmts.count
        ctx.program.topLevelComptimeStrictness = Dictionary(
            uniqueKeysWithValues: program.comptimeBlockStrictness.map { (comptimeOffset + $0.key, $0.value) }
        )
        let allStmts = program.moduleConstStmts + program.entryGlobalStmts + program.otherDeclStmts
        registerTypespecDefaultMethods(from: allStmts, into: &ctx.program.env)
        let lowered = try checkStatementList(
            allStmts,
            isInteractiveRoot: true,
            ctx: &ctx
        )
        do {
            try PostCheckAudits.runInteractiveAudits(
                tree: program.moduleTree,
                env: ctx.program.env,
                canonicalAliasTargets: program.canonicalAliasTargets,
                strictness: ctx.program.strictness,
                checkDeadlocksAndStrictness: checkDeadlocksAndStrictness
            )
        } catch let error as LilaCompileError {
            throw attachParserDiagnosticSpanIfAvailable(error, tree: program.moduleTree)
        }
        return lowered
    }

    public static func checkAndLowerInteractive(
        _ statements: [LilaStmt],
        in typeEnv: LilaTypeEnv,
        stdlibPath: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy,
        buildMode: LilaBuildMode = .debug,
        runtimeHost: LilaRuntimeHost? = nil
    ) throws -> (
        lowered: [LoweredStmt],
        exprTypes: CheckedExprTypeTable,
        statements: [LilaStmt],
        nextTypeEnv: LilaTypeEnv,
        warnings: [LilaCompileWarning]
    ) {
        let (preludeProg, turnProg) = try LilaModuleSystem.compileInteractiveTurn(
            statements,
            into: typeEnv.moduleTree,
            stdlibPath: stdlibPath,
            defaultStrictness: defaultStrictness
        )

        var ctx = CheckContext(env: typeEnv)
        ctx.program.buildMode = buildMode
        ctx.program.runtimeHost = runtimeHost
        ctx.program.stdlibSnapshotID = typeEnv.stdlibSnapshotID
        var warnings: [LilaCompileWarning] = []
        var preludeLowered: [LilaStmt] = []
        if let preludeProg {
            preludeLowered = try checkInteractiveResolvedProgram(
                preludeProg,
                checkDeadlocksAndStrictness: false,
                ctx: &ctx,
                warnings: &warnings
            )
        }

        var lowered = try checkInteractiveResolvedProgram(
            turnProg,
            checkDeadlocksAndStrictness: true,
            ctx: &ctx,
            warnings: &warnings
        )
        lowered = preludeLowered + lowered
        lowered = try injectGenericMethodSpecializations(into: lowered, program: ctx.program)
        // Capture comptime function declarations before `evaluatePass` removes them from
        // `lowered`, so later REPL turns' compile-time VM can still resolve them.
        for stmt in lowered {
            if case .funcDecl(_, _, isComptime: true, _, _, _, _, _, _, _) = stmt {
                ctx.program.env.cachedComptimeDecls.append(stmt)
            }
        }
        lowered = try LilaVMComptimeEvaluator.evaluatePass(
            statements: lowered,
            typeEnv: ctx.program.env,
            runtimeHost: runtimeHost,
            configurationIdentity: [
                ctx.program.stdlibSnapshotID,
                LilaCacheConfig.buildKey(for: buildMode),
                ctx.program.entryStrictness.rawValue,
            ].joined(separator: "|")
        ).statements
        lowered = try injectGenericMethodSpecializations(into: lowered, program: ctx.program)
        // Cache remaining declarations after comptime evaluation for later turns' comptime VM.
        for stmt in lowered {
            switch stmt {
            case .letDecl, .funcDecl, .structDecl, .unionDecl, .objectDecl:
                ctx.program.env.cachedComptimeDecls.append(stmt)
            default:
                break
            }
        }
        let loweredResult = try LoweredASTBuilder.lowerStatements(
            lowered,
            typeEnv: ctx.program.env,
            allowComptimeNodes: false
        )
        return (
            loweredResult.statements,
            loweredResult.exprTypes,
            lowered,
            ctx.program.env,
            warnings + ctx.program.strictness.warnings
        )
    }

}


extension LilaTypeChecker {
    /// Shared newtype/generic runtime erasure used by both the live type environment
    /// and reflection metadata snapshots.
    static func eraseToRuntimeType(
        _ type: LilaType,
        lookupNewtypeBase: (String) -> LilaType?
    ) -> LilaType {
        switch type {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .associated, .function, .constant,
             .reflectDescriptor, .localComposite, .inferred,
             .pipeControlHandle, .pendingHandle:
            return type
        default:
            break
        }
        var activeNewtypes = Set<String>()
        return eraseToRuntimeType(type, lookupNewtypeBase: lookupNewtypeBase, activeNewtypes: &activeNewtypes)
    }

    private static func eraseToRuntimeType(
        _ type: LilaType,
        lookupNewtypeBase: (String) -> LilaType?,
        activeNewtypes: inout Set<String>
    ) -> LilaType {
        switch type {
        case .custom(let name):
            guard !activeNewtypes.contains(name),
                  let base = lookupNewtypeBase(name) else {
                return type
            }
            activeNewtypes.insert(name)
            defer { activeNewtypes.remove(name) }
            return eraseToRuntimeType(base, lookupNewtypeBase: lookupNewtypeBase, activeNewtypes: &activeNewtypes)
        case .generic:
            return .custom(mangleType(type))
        case .buffer(let elem):
            return .buffer(eraseToRuntimeType(elem, lookupNewtypeBase: lookupNewtypeBase, activeNewtypes: &activeNewtypes))
        case .moveRoot(let elem):
            return .moveRoot(eraseToRuntimeType(elem, lookupNewtypeBase: lookupNewtypeBase, activeNewtypes: &activeNewtypes))
        case .channelHandle(let elem):
            return .channelHandle(eraseToRuntimeType(elem, lookupNewtypeBase: lookupNewtypeBase, activeNewtypes: &activeNewtypes))
        case .pipeControlHandle:
            return .pipeControlHandle
        case .pendingHandle:
            return .pendingHandle
        case .pointer(let kind, let pointee):
            return .pointer(kind, eraseToRuntimeType(pointee, lookupNewtypeBase: lookupNewtypeBase, activeNewtypes: &activeNewtypes))
        case .invocation(let returnType, let effects):
            return .invocation(
                returnType: eraseToRuntimeType(returnType, lookupNewtypeBase: lookupNewtypeBase, activeNewtypes: &activeNewtypes),
                effects: effects
            )
        case .threadHandle(let returnType):
            return .threadHandle(returnType: eraseToRuntimeType(returnType, lookupNewtypeBase: lookupNewtypeBase, activeNewtypes: &activeNewtypes))
        case .tuple(let elements):
            return .tuple(elements.map { eraseToRuntimeType($0, lookupNewtypeBase: lookupNewtypeBase, activeNewtypes: &activeNewtypes) })
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .selfType, .associated, .function, .erasedClosure, .constant,
             .reflectDescriptor, .localComposite, .inferred:
            return type
        }
    }
}
