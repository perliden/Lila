// LilaStdlibFrontendCache.swift
//
// Tier 1 stdlib front-end snapshot: resolves all stdlib declaration headers
// once per content-addressed stdlib snapshot and replays the checked header
// state into each fresh compilation. Also provides the Tier 2 per-declaration
// cache wrapper used while lowering top-level stdlib declarations.

import Foundation

extension LilaTypeChecker {
    /// Applies the cached stdlib header snapshot for `snapshotID`, building it on
    /// first use. Header-snapshot construction is optional: if the full stdlib
    /// header pass fails for any reason, compilation falls back to the normal
    /// uncached path (the real user compilation still reports its diagnostics).
    static func applyStdlibHeaderSnapshot(
        to ctx: inout CheckContext,
        stdlibPath: String?,
        snapshotID: String
    ) {
        guard LilaCompilationCache.shared.isEnabled, !snapshotID.isEmpty else { return }
        if let cached = LilaCompilationCache.shared.lookupStdlibHeader(snapshotID: snapshotID) {
            if cached.canApply(to: ctx) {
                cached.apply(to: &ctx)
                ctx.program.preloadedStdlibHeaders = true
            }
            return
        }
        guard let delta = buildStdlibHeaderDelta(stdlibPath: stdlibPath, snapshotID: snapshotID) else {
            return
        }
        LilaCompilationCache.shared.storeStdlibHeader(snapshotID: snapshotID, delta: delta)
        if delta.canApply(to: ctx) {
            delta.apply(to: &ctx)
            ctx.program.preloadedStdlibHeaders = true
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
        headerCtx.program.entryStrictness = full.entryStrictness
        headerCtx.program.buildMode = .debug
        headerCtx.program.stdlibSnapshotID = snapshotID
        headerCtx.program.deferredResolutionContexts = full.deferredResolutionContexts
        headerCtx.program.nextDeferredResolutionContextID = full.nextDeferredContextID
        headerCtx.program.deferredOpenTracker = full.deferredOpenTracker
        headerCtx.program.diagnosticSourceIndex = DiagnosticSourceIndex(
            sources: full.moduleTree.fileSources,
            tokens: full.moduleTree.fileTokens
        )
        headerCtx.program.syntaxNodesByStatementSpan = full.moduleTree.syntaxNodesByStatementSpan
        let comptimeOffset = full.moduleConstStmts.count
        headerCtx.program.topLevelComptimeStrictness = Dictionary(
            uniqueKeysWithValues: full.comptimeBlockStrictness.map { (comptimeOffset + $0.key, $0.value) }
        )
        let baseline = LilaCheckStateSnapshot.capture(headerCtx)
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
        guard var delta = LilaCachedCheckDelta.make(
            before: baseline,
            after: LilaCheckStateSnapshot.capture(headerCtx)
        ) else {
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
        guard let name,
              ctx.program.env.stdlibCanonicalNames.contains(name),
              let key = LilaCacheKeys.stdlibDeclKey(name: name, ctx: ctx)
        else {
            return try checkStatement(stmt, ctx: &ctx)
        }
        if ctx.program.preloadedStdlibHeaders {
            try ensurePreloadedStdlibSignatureTypesReady(stmt, name: name, ctx: &ctx)
        }
        if let cached = LilaCompilationCache.shared.lookupStdlibDecl(key: key),
           cached.delta.canApply(to: ctx) {
            cached.delta.apply(to: &ctx)
            return cached.loweredStmt
        }
        let baseline = LilaCheckStateSnapshot.capture(ctx)
        let lowered = try checkStatement(stmt, ctx: &ctx)
        if let delta = LilaCachedCheckDelta.make(
            before: baseline,
            after: LilaCheckStateSnapshot.capture(ctx)
        ) {
            LilaCompilationCache.shared.storeStdlibDecl(
                key: key,
                entry: LilaCachedDeclEntry(loweredStmt: lowered, delta: delta)
            )
        }
        return lowered
    }

    /// Header resolution normally calls `ensureTypeReady` on every reachable
    /// declaration's signature types before Pass 4. When stdlib headers are
    /// replayed from the front-end snapshot that work is skipped, so replay the
    /// readiness checks for reachable stdlib declarations here (before a cached
    /// declaration delta is applied).
    private static func ensurePreloadedStdlibSignatureTypesReady(
        _ stmt: LilaStmt,
        name: String,
        ctx: inout CheckContext
    ) throws {
        let env = ctx.program.env
        switch stmt {
        case .funcDecl:
            if let sig = env.lookupFunctionOrAlias(name) {
                try ctx.withSavedState { c in
                    c.bindTypeParams(sig.typeParams)
                    for param in sig.params {
                        try ensureTypeReady(param.type, ctx: &c)
                    }
                    try ensureTypeReady(sig.returnType, ctx: &c)
                }
            }
        case .structDecl:
            if let def = env.lookupStruct(name) {
                try ctx.withSavedState { c in
                    c.bindTypeParams(def.typeParams)
                    for field in def.fields {
                        try ensureTypeReady(field.type, ctx: &c)
                    }
                }
            }
        case .unionDecl:
            if let def = env.lookupUnion(name) {
                try ctx.withSavedState { c in
                    c.bindTypeParams(def.typeParams)
                    for variant in def.variants {
                        for field in variant.fields {
                            try ensureTypeReady(field.type, ctx: &c)
                        }
                    }
                    for method in def.rawMethods {
                        for param in method.params {
                            try ensureTypeReady(param.type, ctx: &c)
                        }
                        try ensureTypeReady(method.returnType, ctx: &c)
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
                try ctx.withSavedState { c in
                    c.bindTypeParams(def.typeParams)
                    for field in def.fields {
                        try ensureTypeReady(field.type, ctx: &c)
                    }
                    if let initializer = def.initializer {
                        for param in initializer.params {
                            try ensureTypeReady(param.type, ctx: &c)
                        }
                    }
                    for method in def.rawMethods {
                        for param in method.params {
                            try ensureTypeReady(param.type, ctx: &c)
                        }
                        try ensureTypeReady(method.returnType, ctx: &c)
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
        case .strictnessDirective, .documented, .moduleHeader, .moduleDecl, .openDecl,
             .assignment, .memberAssignment, .subscriptAssignment, .ifElse, .whileLoop,
             .forLoop, .forRangeLoop, .forEachLoop, .forEachPatternLoop, .breakStmt,
             .continueStmt, .returnStmt, .block, .matchStmt, .comptimeBlock,
             .comptimeIf, .comptimeMatch, .aliasDecl, .aliasTypeDecl,
             .genericAliasDecl, .typespecDecl, .closureDecl, .stmtWithWhere, .expr:
            break
        }
    }
}
