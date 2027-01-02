// LilaStdlibFrontendCache.swift
//
// Tier 1 stdlib front-end snapshot: resolves all stdlib declaration headers
// once per content-addressed stdlib snapshot and replays the checked header
// state into each fresh compilation. Also provides the Tier 2 per-declaration
// cache wrapper used while lowering top-level stdlib declarations.

import Foundation

/// Safe as `@unchecked Sendable`: `lock` guards `scopes`.
private final class LilaStdlibPreparedRootScopeCache: @unchecked Sendable {
    private let lock = NSLock()
    private var scopes: [String: LilaTypeScope] = [:]

    func scope(for snapshotID: String, build: () -> LilaTypeScope) -> LilaTypeScope {
        lock.lock()
        if let cached = scopes[snapshotID] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let built = build()
        lock.lock()
        if let cached = scopes[snapshotID] {
            lock.unlock()
            return cached
        }
        scopes[snapshotID] = built
        lock.unlock()
        return built
    }
}

private let lilaStdlibPreparedRootScopeCache = LilaStdlibPreparedRootScopeCache()

extension LilaTypeChecker {
    private static func applyHeaderDelta(
        _ delta: LilaCachedCheckDelta,
        snapshotID: String,
        to ctx: inout CheckContext
    ) {
        if delta.rootScopeChanges != nil {
            let scope = lilaStdlibPreparedRootScopeCache.scope(for: snapshotID) {
                delta.preparedRootScope()
            }
            ctx.program.replaceRootScope(scope)
            delta.apply(to: &ctx, applyRootScope: false)
        } else {
            delta.apply(to: &ctx)
        }
    }

    /// Applies the cached stdlib header snapshot for `snapshotID`, building it on
    /// first use. Header-snapshot construction is optional: if the full stdlib
    /// header pass fails for any reason, compilation falls back to the normal
    /// uncached path (the real user compilation still reports its diagnostics).
    /// Below this many reachable stdlib declarations, building the full
    /// stdlib header snapshot costs more than resolving the few reachable
    /// headers in the real compile (notably for tiny CLI/one-shot programs).
    static let minimumReachableStdlibDeclarationsForHeaderBuild = 2

    static func applyStdlibHeaderSnapshot(
        to ctx: inout CheckContext,
        stdlibPath: String?,
        snapshotID: String,
        allowBuild: Bool = true
    ) {
        guard LilaCompilationCache.shared.isEnabled, !snapshotID.isEmpty else { return }
        LilaPerformanceProfiler.shared.measure(.stdlibHeaderApply) {
            if let cached = LilaCompilationCache.shared.lookupStdlibHeader(snapshotID: snapshotID) {
                if cached.canApply(to: ctx) {
                    applyHeaderDelta(cached, snapshotID: snapshotID, to: &ctx)
                    ctx.program.preloadedStdlibHeaders = true
                }
                return
            }
            guard allowBuild else { return }
            guard let delta = LilaPerformanceProfiler.shared.measure(.stdlibHeaderBuild, {
                buildStdlibHeaderDelta(stdlibPath: stdlibPath, snapshotID: snapshotID)
            }) else {
                return
            }
            LilaCompilationCache.shared.storeStdlibHeader(snapshotID: snapshotID, delta: delta)
            if delta.canApply(to: ctx) {
                applyHeaderDelta(delta, snapshotID: snapshotID, to: &ctx)
                ctx.program.preloadedStdlibHeaders = true
            }
        }
    }

    private static func buildStdlibHeaderDelta(
        stdlibPath: String?,
        snapshotID: String
    ) -> LilaCachedCheckDelta? {
        let full: ResolvedProgram
        do {
            full = try LilaModuleSystem.compileFiles(
                [],
                requireEntryFile: false,
                stdlibPath: stdlibPath,
                sourceRoot: nil,
                isInteractiveRoot: false,
                defaultStrictness: .easy
            )
        } catch {
            return nil
        }
        guard full.stdlibSnapshotID == snapshotID else { return nil }
        let statements = full.moduleConstStmts + full.otherDeclStmts
        let spans = statements.map {
            topLevelStatementSpan($0, tree: full.moduleTree, index: full.symbolIndex)
        }
        var env = LilaTypeEnv()
        env.moduleTree = full.moduleTree
        env.symbolIndex = full.symbolIndex
        env.stdlibCanonicalNames = full.stdlibCanonicalNames
        var headerCtx = CheckContext(env: env)
        headerCtx.program.declStrictness = full.declStrictness
        headerCtx.program.declAllowedWarnings = full.declAllowedWarnings
        headerCtx.program.entryStrictness = full.entryStrictness
        headerCtx.program.buildMode = .debug
        headerCtx.program.stdlibSnapshotID = snapshotID
        headerCtx.program.deferredResolutionContexts = full.deferredResolutionContexts
        headerCtx.program.nextDeferredResolutionContextID = full.nextDeferredContextID
        headerCtx.program.deferredOpenTracker = full.deferredOpenTracker
        headerCtx.program.diagnosticSourceIndex = DiagnosticSourceIndex(moduleTree: full.moduleTree)
        headerCtx.program.syntaxNodesByStatementSpan = full.moduleTree.syntaxNodesByStatementSpan
        registerTypespecDefaultMethods(from: statements, into: &headerCtx.program.env)
        let comptimeOffset = full.moduleConstStmts.count
        headerCtx.program.topLevelComptimeStrictness = Dictionary(
            uniqueKeysWithValues: full.comptimeBlockStrictness.map { (comptimeOffset + $0.key, $0.value) }
        )
        let journal = LilaCheckStateJournal.begin(on: headerCtx)
        do {
            _ = try checkStatementListWithDeclarations(
                statements,
                isTopLevelProgram: true,
                isInteractiveRoot: false,
                stopAfterSignatures: true,
                statementSpans: spans,
                ctx: &headerCtx
            )
        } catch {
            return nil
        }
        guard var delta = journal.finish(headerCtx) else {
            return nil
        }
        // Header resolution may speculatively monomorphize concrete generic types
        // mentioned by unreachable stdlib signatures. Do not replay those
        // instantiations: their nominal dependencies might not be reachable in a
        // given program. Keep only declaration headers and where-scope metadata.
        delta.instantiatedStructsChanges.removeAll()
        delta.instantiatedUnionsChanges.removeAll()
        delta.instantiatedObjectsChanges.removeAll()
        delta.cachedMonoDeclsChanges.removeAll()
        delta.persistedNewtypesChanges.removeAll()
        delta.instantiatedFunctionsChanges.removeAll()
        delta.comptimeFunctionsChanges.removeAll()
        delta.specializedInvocationParamsChanges.removeAll()
        delta.specializedCallerEffectsChanges.removeAll()
        delta.comptimeInvocationLiteralsChanges.removeAll()
        delta.cachedComptimeDeclsAppended.removeAll()
        delta.monomorphizedCallSpansChanges.removeAll()
        delta.monomorphizedTypeSpansChanges.removeAll()
        delta.loweredFuncDeclsByCanonicalChanges.removeAll()
        delta.loweredTypeDeclsByCanonicalChanges.removeAll()
        delta.topLevelLetComptimeInfoChanges.removeAll()
        delta.whereLetComptimeDeclsChanges.removeAll()
        delta.templateStrictnessAggregatesChanges.removeAll()
        delta.templateStrictnessOrderAppended.removeAll()
        delta.emittedMonoDeclsByDepthAppended.removeAll()
        delta.requiredInstantiationNames.removeAll()
        delta.warningsAppended.removeAll()
        delta.errorsAppended.removeAll()
        return delta
    }

    /// Tier 2 wrapper: checks a top-level stdlib declaration body (or abstract
    /// generic declaration template) through the per-declaration cache.
    static func checkTopLevelStdlibDeclCached(
        _ stmt: LilaStmt,
        name: String?,
        ctx: inout CheckContext
    ) throws -> LilaStmt? {
        if let name,
           ctx.program.env.stdlibCanonicalNames.contains(name),
           let key = LilaCacheKeys.stdlibDeclKey(name: name, ctx: ctx) {
            if ctx.program.preloadedStdlibHeaders {
                try ensurePreloadedStdlibSignatureTypesReady(stmt, name: name, ctx: &ctx)
            }
            if let cached = LilaCompilationCache.shared.lookupStdlibDecl(key: key),
               cached.delta.canApply(to: ctx) {
                cached.delta.apply(to: &ctx)
                return cached.loweredStmt
            }
            let journal = LilaCheckStateJournal.begin(on: ctx)
            let lowered = try checkStatement(stmt, ctx: &ctx)
            if let delta = journal.finish(ctx) {
                LilaCompilationCache.shared.storeStdlibDecl(
                    key: key,
                    entry: LilaCachedDeclEntry(loweredStmt: lowered, delta: delta)
                )
            }
            return lowered
        }
        if let name,
           let key = LilaCacheKeys.userDeclKey(name: name, stmt: stmt, ctx: ctx) {
            if let cached = LilaCompilationCache.shared.lookupUserDecl(key: key),
               cached.delta.canApply(to: ctx) {
                cached.delta.apply(to: &ctx)
                return cached.loweredStmt
            }
            let journal = LilaCheckStateJournal.begin(on: ctx)
            let lowered = try checkStatement(stmt, ctx: &ctx)
            if let delta = journal.finish(ctx) {
                LilaCompilationCache.shared.storeUserDecl(
                    key: key,
                    entry: LilaCachedDeclEntry(loweredStmt: lowered, delta: delta)
                )
            }
            return lowered
        }
        return try checkStatement(stmt, ctx: &ctx)
    }

    /// Header resolution normally calls `ensureTypeReady` on every reachable
    /// declaration's signature types before Pass 4. When stdlib headers are
    /// replayed from the front-end snapshot that work is skipped, so replay the
    /// readiness checks for reachable stdlib declarations here (before a cached
    /// declaration delta is applied).
    private static func withScopedTypeParams(
        _ typeParams: [LilaTypeParam],
        ctx: inout CheckContext,
        _ body: (inout CheckContext) throws -> Void
    ) throws {
        if typeParams.isEmpty {
            try body(&ctx)
        } else {
            try ctx.withSavedState { c in
                c.bindTypeParams(typeParams)
                try body(&c)
            }
        }
    }

    struct PreloadedStdlibSignatureGroups {
        var funcs: [(LilaStmt, String)] = []
        var structs: [(LilaStmt, String)] = []
        var unions: [(LilaStmt, String)] = []
        var objects: [(LilaStmt, String)] = []
        var newtypes: [(LilaStmt, String)] = []
        var genericAliases: [(LilaStmt, String)] = []
        var aliasTypes: [(LilaStmt, String)] = []
    }

    static func collectPreloadedStdlibSignatureGroups(
        _ statements: [LilaStmt],
        ctx: CheckContext
    ) -> PreloadedStdlibSignatureGroups {
        var groups = PreloadedStdlibSignatureGroups()
        for stmt in statements {
            let rawStmt = stmt.unwrappingAllow.stmt
            guard let name = emittedDeclarationName(rawStmt),
                  ctx.program.env.stdlibCanonicalNames.contains(name) else {
                continue
            }
            switch rawStmt {
            case .funcDecl:
                groups.funcs.append((rawStmt, name))
            case .structDecl:
                groups.structs.append((rawStmt, name))
            case .unionDecl:
                groups.unions.append((rawStmt, name))
            case .objectDecl:
                groups.objects.append((rawStmt, name))
            case .newtypeDecl:
                groups.newtypes.append((rawStmt, name))
            case .genericAliasDecl:
                groups.genericAliases.append((rawStmt, name))
            case .aliasTypeDecl:
                groups.aliasTypes.append((rawStmt, name))
            case .strictnessDirective, .documented, .allowWarnings, .moduleHeader, .moduleDecl, .openDecl,
                 .letDecl, .letDestructure, .varDecl, .assignment, .memberAssignment,
                 .subscriptAssignment, .ifElse, .whileLoop, .forLoop, .forRangeLoop,
                 .forEachLoop, .forEachPatternLoop, .breakStmt, .continueStmt,
                 .returnStmt, .block, .matchStmt, .aliasDecl, .typespecDecl,
                 .comptimeBlock, .comptimeIf, .comptimeMatch, .closureDecl, .stmtWithWhere, .expr:
                break
            }
        }
        return groups
    }

    static func ensurePreloadedStdlibSignatureGroupReady(
        _ group: [(LilaStmt, String)],
        ctx: inout CheckContext
    ) throws {
        for (rawStmt, name) in group {
            try ensurePreloadedStdlibSignatureTypesReady(rawStmt, name: name, ctx: &ctx)
        }
    }

    private static func ensurePreloadedStdlibSignatureTypesReady(
        _ stmt: LilaStmt,
        name: String,
        ctx: inout CheckContext
    ) throws {
        let env = ctx.program.env
        switch stmt {
        case .aliasTypeDecl:
            if let t = env.lookupTypeAlias(name) {
                try ensureTypeReady(t, ctx: &ctx)
            }
        case .genericAliasDecl:
            if let ga = env.lookupGenericAlias(name) {
                try withScopedTypeParams(ga.typeParams, ctx: &ctx) { c in
                    try ensureTypeReady(ga.target, ctx: &c)
                }
            }
        case .funcDecl:
            if let sig = env.lookupFunctionOrAlias(name) {
                try withScopedTypeParams(sig.typeParams, ctx: &ctx) { c in
                    for param in sig.params {
                        try ensureTypeReady(param.type, ctx: &c)
                    }
                    try ensureTypeReady(sig.returnType, ctx: &c)
                }
            }
        case .structDecl:
            if let def = env.lookupStruct(name) {
                try withScopedTypeParams(def.typeParams, ctx: &ctx) { c in
                    for field in def.fields {
                        try ensureTypeReady(field.type, ctx: &c)
                    }
                }
            }
        case .unionDecl:
            if let def = env.lookupUnion(name) {
                try withScopedTypeParams(def.typeParams, ctx: &ctx) { c in
                    for (_, assocT) in def.associatedTypes.sorted(by: { $0.key < $1.key }) {
                        try ensureTypeReady(assocT, ctx: &c)
                    }
                    for variant in def.variants {
                        for field in variant.fields {
                            try ensureTypeReady(field.type, ctx: &c)
                        }
                    }
                    for method in def.rawMethods {
                        try withScopedTypeParams(method.typeParams, ctx: &c) { mc in
                            for param in method.params {
                                try ensureTypeReady(param.type, ctx: &mc)
                            }
                            try ensureTypeReady(method.returnType, ctx: &mc)
                        }
                    }
                    for op in def.rawOperators {
                        for param in op.params {
                            try ensureTypeReady(param.type, ctx: &c)
                        }
                        try ensureTypeReady(op.returnType, ctx: &c)
                    }
                }
            }
        case .objectDecl:
            if let def = env.lookupObject(name) {
                try withScopedTypeParams(def.typeParams, ctx: &ctx) { c in
                    for (_, assocT) in def.associatedTypes.sorted(by: { $0.key < $1.key }) {
                        try ensureTypeReady(assocT, ctx: &c)
                    }
                    for field in def.fields {
                        try ensureTypeReady(field.type, ctx: &c)
                    }
                    if let initializer = def.initializer {
                        for param in initializer.params {
                            try ensureTypeReady(param.type, ctx: &c)
                        }
                    }
                    for method in def.rawMethods {
                        try withScopedTypeParams(method.typeParams, ctx: &c) { mc in
                            for param in method.params {
                                try ensureTypeReady(param.type, ctx: &mc)
                            }
                            try ensureTypeReady(method.returnType, ctx: &mc)
                        }
                    }
                    for op in def.rawOperators {
                        for param in op.params {
                            try ensureTypeReady(param.type, ctx: &c)
                        }
                        try ensureTypeReady(op.returnType, ctx: &c)
                    }
                }
            }
        case .letDecl(_, _, let rawType, _), .varDecl(_, let rawType, _):
            if let rawType {
                try ensureTypeReady(rawType, ctx: &ctx)
            }
        case .letDestructure(_, _, let rawType, _):
            if let rawType {
                try ensureTypeReady(rawType, ctx: &ctx)
            }
        case .newtypeDecl(_, _, let underlyingType, _):
            try ensureTypeReady(underlyingType, ctx: &ctx)
        case .strictnessDirective, .documented, .allowWarnings, .moduleHeader, .moduleDecl, .openDecl,
             .assignment, .memberAssignment, .subscriptAssignment, .ifElse, .whileLoop,
             .forLoop, .forRangeLoop, .forEachLoop, .forEachPatternLoop, .breakStmt,
             .continueStmt, .returnStmt, .block, .matchStmt, .comptimeBlock,
             .comptimeIf, .comptimeMatch, .aliasDecl, .typespecDecl, .closureDecl, .stmtWithWhere, .expr:
            break
        }
    }
}
