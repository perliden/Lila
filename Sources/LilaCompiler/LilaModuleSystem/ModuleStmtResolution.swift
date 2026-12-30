// ModuleStmtResolution.swift
//
// Function/block-level statement resolution and local visibility validation
// for `ModuleResolutionContext`.

import Foundation

/// Immutable resolution inputs shared by every statement in one lexical block.
private struct BlockResolutionContext {
    let moduleID: ModuleID
    let openScopeID: OpenScopeID?
    let activeTypeParams: Set<String>
    let activeAssocNames: Set<String>
    let strictness: LilaStrictnessLevel
    let allowedWarnings: LilaAllowedWarnings
    let inTopLevelComptimeBlock: Bool

    func withActiveTypeParams(_ activeTypeParams: Set<String>) -> BlockResolutionContext {
        BlockResolutionContext(
            moduleID: moduleID,
            openScopeID: openScopeID,
            activeTypeParams: activeTypeParams,
            activeAssocNames: activeAssocNames,
            strictness: strictness,
            allowedWarnings: allowedWarnings,
            inTopLevelComptimeBlock: inTopLevelComptimeBlock
        )
    }

    func withAllowedWarnings(_ extra: LilaAllowedWarnings) -> BlockResolutionContext {
        if extra.isEmpty { return self }
        return BlockResolutionContext(
            moduleID: moduleID,
            openScopeID: openScopeID,
            activeTypeParams: activeTypeParams,
            activeAssocNames: activeAssocNames,
            strictness: strictness,
            allowedWarnings: allowedWarnings.union(extra),
            inTopLevelComptimeBlock: inTopLevelComptimeBlock
        )
    }
}

/// Mutable lexical-scope stack and output list for one block being resolved.
private struct BlockResolutionState {
    var scopes: [LilaModuleSystem.LocalScope]
    var out: [LilaStmt] = []
}

extension ModuleResolutionContext {
    func resolveBlockStatements(
        _ stmts: [LilaStmt],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        activeTypeParams: Set<String>,
        activeAssocNames: Set<String> = [],
        strictness: LilaStrictnessLevel,
        allowedWarnings: LilaAllowedWarnings = .empty,
        inTopLevelComptimeBlock: Bool = false
    ) throws -> [LilaStmt] {
        let context = BlockResolutionContext(
            moduleID: moduleID,
            openScopeID: openScopeID,
            activeTypeParams: activeTypeParams,
            activeAssocNames: activeAssocNames,
            strictness: strictness,
            allowedWarnings: allowedWarnings,
            inTopLevelComptimeBlock: inTopLevelComptimeBlock
        )
        return try resolveBlock(stmts, in: context, localScopes: localScopes)
    }

    private func captureDeferredContext(
        in context: BlockResolutionContext,
        scopes: [LocalScope]
    ) -> Int {
        let stripped = scopes.compactMap(\.strippedOfLocals)
        let id = nextDeferredContextID
        nextDeferredContextID += 1
        deferredResolutionContexts[id] = DeferredResolutionContext(
            moduleID: context.moduleID,
            openScopeID: context.openScopeID,
            activeTypeParams: context.activeTypeParams,
            activeAssocNames: context.activeAssocNames,
            strictness: context.strictness,
            allowedWarnings: context.allowedWarnings,
            lookupScopes: stripped,
            inTopLevelComptimeBlock: context.inTopLevelComptimeBlock
        )
        deferredComptimeModules.insert(context.moduleID)
        if !tree.nodes[context.moduleID].isStdlib {
            hasUserDeferredComptimeControlFlow = true
        }
        return id
    }

    private func buildDeferredScopes(
        from deferred: DeferredResolutionContext,
        liveValueLocals: Set<String>,
        liveTypeLocals: Set<String>,
        extraPatternCandidates: [String: [String]] = [:]
    ) -> [LocalScope] {
        var scopes = deferred.lookupScopes
        if !liveValueLocals.isEmpty || !liveTypeLocals.isEmpty || !extraPatternCandidates.isEmpty {
            scopes.append(LocalScope(
                valueLocals: liveValueLocals,
                typeLocals: liveTypeLocals,
                patternCandidateLocals: extraPatternCandidates
            ))
        }
        return scopes
    }

    func resolveDeferredExpr(
        _ expr: LilaExpr,
        context deferred: DeferredResolutionContext,
        liveValueLocals: Set<String>,
        liveTypeLocals: Set<String>
    ) throws -> LilaExpr {
        let scopes = buildDeferredScopes(
            from: deferred,
            liveValueLocals: liveValueLocals,
            liveTypeLocals: liveTypeLocals
        )
        return try resolveExpr(
            expr,
            in: deferred.moduleID,
            openScopeID: deferred.openScopeID,
            localScopes: scopes,
            activeTypeParams: deferred.activeTypeParams,
            assocNames: deferred.activeAssocNames
        )
    }

    func resolveDeferredPattern(
        _ pattern: LilaPattern,
        context deferred: DeferredResolutionContext,
        liveValueLocals: Set<String>,
        liveTypeLocals: Set<String>
    ) throws -> (pattern: LilaPattern, boundNames: Set<String>, patternCandidates: [String: [String]]) {
        let scopes = buildDeferredScopes(
            from: deferred,
            liveValueLocals: liveValueLocals,
            liveTypeLocals: liveTypeLocals
        )
        var bound = Set<String>()
        var candidates: [String: [String]] = [:]
        let resolved = try resolvePattern(
            pattern,
            in: deferred.moduleID,
            openScopeID: deferred.openScopeID,
            localScopes: scopes,
            isTopLevel: true,
            boundNames: &bound,
            patternCandidates: &candidates
        )
        return (resolved, bound, candidates)
    }

    func resolveDeferredBlock(
        _ stmts: [LilaStmt],
        context deferred: DeferredResolutionContext,
        liveValueLocals: Set<String>,
        liveTypeLocals: Set<String>,
        extraPatternCandidates: [String: [String]] = [:]
    ) throws -> [LilaStmt] {
        let scopes = buildDeferredScopes(
            from: deferred,
            liveValueLocals: liveValueLocals,
            liveTypeLocals: liveTypeLocals,
            extraPatternCandidates: extraPatternCandidates
        )
        let blockCtx = BlockResolutionContext(
            moduleID: deferred.moduleID,
            openScopeID: deferred.openScopeID,
            activeTypeParams: deferred.activeTypeParams,
            activeAssocNames: deferred.activeAssocNames,
            strictness: deferred.strictness,
            allowedWarnings: deferred.allowedWarnings,
            inTopLevelComptimeBlock: deferred.inTopLevelComptimeBlock
        )
        return try resolveBlock(stmts, in: blockCtx, localScopes: scopes)
    }

    private func resolveBlock(
        _ stmts: [LilaStmt],
        in context: BlockResolutionContext,
        localScopes: [LocalScope]
    ) throws -> [LilaStmt] {
        var state = BlockResolutionState(scopes: localScopes)
        state.scopes.append(LocalScope())
        // Pre-populate block-local declarations so forward-referenced/mutually-recursive local decls shadow outer opens.
        let scopeIndex = state.scopes.count - 1
        predeclareLocalDeclarations(in: stmts, into: &state.scopes[scopeIndex])
        for rawStmt in stmts {
            let stmt = rawStmt.unwrappingDoc.stmt
            try resolveBlockStatement(stmt, in: context, state: &state)
        }
        return state.out
    }

    /// Resolves one already-unwrapped statement into the current block's scopes/output.
    private func resolveBlockStatement(
        _ stmt: LilaStmt,
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        switch stmt {
        case .strictnessDirective:
            throw LilaCompileError.strictnessNotAllowed(
                "'@strictness' is only allowed at the start of a file or on an inline 'module' declaration"
            )
        case .documented:
            // `unwrappingDoc` peels doc wrappers; nested wrappers are peeled by `.allowWarnings`.
            break
        case .allowWarnings(let payload):
            var innerState = BlockResolutionState(scopes: state.scopes)
            try resolveBlockStatement(
                payload.stmt.unwrappingDoc.stmt,
                in: context.withAllowedWarnings(payload.allowedWarnings),
                state: &innerState
            )
            state.scopes = innerState.scopes
            if payload.allowedWarnings.isEmpty {
                state.out.append(contentsOf: innerState.out)
            } else {
                for outStmt in innerState.out {
                    state.out.append(.allowWarnings(AllowWarningsPayload(allowedWarnings: payload.allowedWarnings, stmt: outStmt)))
                }
            }
        case .moduleDecl(_, let path, _, _), .moduleHeader(_, let path):
            throw LilaCompileError.moduleInsideFunction(path.joined(separator: "."))

        case .openDecl(let isPublic, let path, let kind):
            try resolveLocalOpenDecl(isPublic: isPublic, path: path, kind: kind, in: context, state: &state)
        case .letDecl(let vis, let name, let rawType, let val):
            try resolveLocalLetDecl(visibility: vis, name: name, rawType: rawType, value: val, in: context, state: &state)
        case .letDestructure(let vis, let pattern, let rawType, let val):
            try resolveLocalLetDestructure(visibility: vis, pattern: pattern, rawType: rawType, value: val, in: context, state: &state)
        case .varDecl(let name, let rawType, let val):
            try resolveLocalVarDecl(name: name, rawType: rawType, value: val, in: context, state: &state)
        case .assignment(let name, let val):
            try resolveLocalAssignment(name: name, value: val, in: context, state: &state)
        case .memberAssignment(let target, let member, let val):
            try resolveLocalMemberAssignment(target: target, member: member, value: val, in: context, state: &state)
        case .subscriptAssignment(let target, let index, let val):
            try resolveLocalSubscriptAssignment(target: target, index: index, value: val, in: context, state: &state)

        case .ifElse(let cond, let thenB, let elseB, let isElseIf):
            try resolveLocalIfElse(cond: cond, thenBranch: thenB, elseBranch: elseB, isElseIf: isElseIf, in: context, state: &state)
        case .whileLoop(let cond, let body):
            try resolveLocalWhileLoop(cond: cond, body: body, in: context, state: &state)
        case .forLoop(let varName, let start, let end, let body):
            try resolveLocalForLoop(varName: varName, start: start, end: end, body: body, in: context, state: &state)
        case .forRangeLoop(let varName, let start, let end, let isInclusive, let body):
            try resolveLocalForRangeLoop(varName: varName, start: start, end: end, isInclusive: isInclusive, body: body, in: context, state: &state)
        case .forEachLoop(let varName, let mode, let coll, let body):
            try resolveLocalForEachLoop(varName: varName, mode: mode, collection: coll, body: body, in: context, state: &state)
        case .forEachPatternLoop(let pattern, let mode, let coll, let body):
            try resolveLocalForEachPatternLoop(pattern: pattern, mode: mode, collection: coll, body: body, in: context, state: &state)

        case .breakStmt, .continueStmt:
            state.out.append(stmt)

        case .returnStmt(let expr):
            try resolveLocalReturn(expr: expr, in: context, state: &state)
        case .block(let body):
            try resolveLocalBlock(body, in: context, state: &state)
        case .matchStmt(let subject, let arms):
            try resolveLocalMatch(subject: subject, arms: arms, in: context, state: &state)

        case .funcDecl(let vis, let ann, let isCt, let name, let tp, let params, let ret, let isSingleExprBody, let body, let whereDecls):
            try resolveLocalFuncDecl(
                visibility: vis,
                annotations: ann,
                isComptime: isCt,
                name: name,
                typeParams: tp,
                params: params,
                returnType: ret,
                isSingleExprBody: isSingleExprBody,
                body: body,
                whereDecls: whereDecls,
                in: context,
                state: &state
            )
        case .aliasDecl(let vis, let name, let target):
            try resolveLocalAliasDecl(visibility: vis, name: name, target: target, in: context, state: &state)
        case .aliasTypeDecl(let vis, let name, let targetType):
            try resolveLocalAliasTypeDecl(visibility: vis, name: name, targetType: targetType, in: context, state: &state)
        case .genericAliasDecl(let vis, let name, let tp, let targetType):
            try resolveLocalGenericAliasDecl(visibility: vis, name: name, typeParams: tp, targetType: targetType, in: context, state: &state)
        case .structDecl(let vis, let isLocal, let name, let tp, let conf, let fields, let deinitBody):
            try resolveLocalStructDecl(
                visibility: vis,
                isLocal: isLocal,
                name: name,
                typeParams: tp,
                conformances: conf,
                fields: fields,
                deinitBody: deinitBody,
                in: context,
                state: &state
            )
        case .unionDecl(let vis, let ann, let name, let tp, let conf, let variants, let assoc, let methods, let ops):
            try resolveLocalUnionDecl(
                visibility: vis,
                annotations: ann,
                name: name,
                typeParams: tp,
                conformances: conf,
                variants: variants,
                associatedTypes: assoc,
                methods: methods,
                operators: ops,
                in: context,
                state: &state
            )
        case .objectDecl(let vis, let ann, let isSync, let isIso, let isLocal, let name, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops, let whereDecls):
            try resolveLocalObjectDecl(
                visibility: vis,
                annotations: ann,
                isSynchronized: isSync,
                isIsolated: isIso,
                isLocal: isLocal,
                name: name,
                typeParams: tp,
                conformances: conf,
                associatedTypes: assoc,
                fields: fields,
                initializer: initDecl,
                deinitDecl: deinitDecl,
                methods: methods,
                operators: ops,
                whereDecls: whereDecls,
                in: context,
                state: &state
            )
        case .newtypeDecl(let vis, let name, let underlying, let conf):
            try resolveLocalNewtypeDecl(visibility: vis, name: name, underlyingType: underlying, conformances: conf, in: context, state: &state)
        case .typespecDecl(let vis, let name, let isSealed, let tp, let permitted, let body):
            try resolveLocalTypespecDecl(
                visibility: vis,
                name: name,
                isSealed: isSealed,
                typeParams: tp,
                permittedTypes: permitted,
                body: body,
                in: context,
                state: &state
            )

        case .comptimeBlock(let body):
            try resolveLocalComptimeBlock(body, in: context, state: &state)
        case .comptimeIf(let payload):
            let ctxID = captureDeferredContext(in: context, scopes: state.scopes)
            state.out.append(.comptimeIf(payload.withResolutionContext(ctxID)))
        case .comptimeMatch(let payload):
            let ctxID = captureDeferredContext(in: context, scopes: state.scopes)
            state.out.append(.comptimeMatch(payload.withResolutionContext(ctxID)))
        case .closureDecl(let ann, let name, let captures, let params, let ret, let isSingleExprBody, let body, let whereDecls):
            try resolveLocalClosureDecl(
                annotations: ann,
                name: name,
                captures: captures,
                params: params,
                returnType: ret,
                isSingleExprBody: isSingleExprBody,
                body: body,
                whereDecls: whereDecls,
                in: context,
                state: &state
            )
        case .stmtWithWhere(let innerStmt, let whereDecls):
            try resolveLocalStmtWithWhere(innerStmt: innerStmt, whereDecls: whereDecls, in: context, state: &state)
        case .expr(let e):
            try resolveLocalExpr(e, in: context, state: &state)
        }
    }

    private func predeclareLocalDeclarations(in stmts: [LilaStmt], into scope: inout LocalScope) {
        for rawStmt in stmts {
            let stmt = rawStmt.unwrappingDocAndAllow.stmt
            switch stmt {
            case .closureDecl(_, let name, _, _, _, _, _, _),
                 .funcDecl(_, _, _, let name, _, _, _, _, _, _):
                scope.valueLocals.insert(name)
            case .structDecl(_, _, let name, _, _, _, _),
                 .unionDecl(_, _, let name, _, _, _, _, _, _),
                 .objectDecl(_, _, _, _, _, let name, _, _, _, _, _, _, _, _, _),
                 .newtypeDecl(_, let name, _, _),
                 .typespecDecl(_, let name, _, _, _, _):
                scope.typeLocals.insert(name)
            case .aliasDecl(_, let name, _),
                 .aliasTypeDecl(_, let name, _),
                 .genericAliasDecl(_, let name, _, _):
                scope.valueLocals.insert(name)
                scope.typeLocals.insert(name)
            case .strictnessDirective, .documented, .allowWarnings, .moduleHeader, .moduleDecl,
                 .openDecl, .letDecl, .letDestructure, .varDecl, .assignment, .memberAssignment,
                 .subscriptAssignment, .ifElse, .whileLoop, .forLoop, .forRangeLoop,
                 .forEachLoop, .forEachPatternLoop, .breakStmt, .continueStmt, .returnStmt, .block,
                 .matchStmt, .comptimeBlock, .comptimeIf, .comptimeMatch, .stmtWithWhere, .expr:
                break
            }
        }
    }

    private func validateLocalVisibility(
        _ vis: LilaVisibility,
        kind: String,
        name: String,
        nonPrivateMessage: String? = nil
    ) throws {
        switch vis {
        case .private:
            return
        case .fileprivate:
            throw LilaCompileError.fileprivateNotAllowed("local \(kind) '\(name)'")
        case .public, .isolated:
            throw LilaCompileError.invalidTopLevelStatement(nonPrivateMessage ?? "visibility modifier on local \(kind) '\(name)'")
        }
    }

    private func resolveLocalOpenDecl(
        isPublic: Bool,
        path: [String],
        kind: LilaOpenKind,
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        if context.inTopLevelComptimeBlock {
            throw LilaCompileError.invalidTopLevelStatement("'open' directive inside top-level 'comptime' block")
        }
        let viewerFileID = context.openScopeID.flatMap { tree.openScopes[$0].fileID }
        let scopeIndex = state.scopes.count - 1
        try applyOpenToLocalScope(
            isPublic: isPublic,
            path: path,
            kind: kind,
            in: context.moduleID,
            viewerFileID: viewerFileID,
            strictness: context.strictness,
            allowedWarnings: context.allowedWarnings,
            into: &state.scopes[scopeIndex]
        )
    }

    private func resolveLocalLetDecl(
        visibility: LilaVisibility,
        name: String,
        rawType: LilaType?,
        value: LilaExpr,
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        try validateLocalVisibility(visibility, kind: "'let'", name: name, nonPrivateMessage: "visibility modifier in function/block body")
        let scopes = state.scopes
        let resType = try rawType.map { try resolveType($0, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames) }
        let resVal = try resolveExpr(value, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        state.scopes[state.scopes.count - 1].valueLocals.insert(name)
        state.out.append(.letDecl(visibility: .private, name: name, type: resType, value: resVal))
    }

    private func collectDestructurePatternNames(_ pattern: LilaPattern, into names: inout Set<String>) {
        switch pattern {
        case .identifier(let name), .binding(let name), .mutableBinding(let name):
            names.insert(name)
        case .tuple(let subs):
            for sub in subs { collectDestructurePatternNames(sub, into: &names) }
        case .variant(_, _, let subs):
            for sub in subs { collectDestructurePatternNames(sub, into: &names) }
        case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
            break
        }
    }

    private func resolveLocalLetDestructure(
        visibility: LilaVisibility,
        pattern: LilaPattern,
        rawType: LilaType?,
        value: LilaExpr,
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        try validateLocalVisibility(visibility, kind: "'let'", name: "destructuring", nonPrivateMessage: "visibility modifier in function/block body")
        let scopes = state.scopes
        let resType = try rawType.map { try resolveType($0, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames) }
        let resVal = try resolveExpr(value, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        var boundNames = Set<String>()
        let resPattern = try resolveDestructurePattern(pattern, boundNames: &boundNames, in: context, localScopes: scopes)
        state.scopes[state.scopes.count - 1].valueLocals.formUnion(boundNames)
        state.out.append(.letDestructure(visibility: .private, pattern: resPattern, type: resType, value: resVal))
    }

    private func resolveDestructurePattern(
        _ pattern: LilaPattern,
        boundNames: inout Set<String>,
        in context: BlockResolutionContext,
        localScopes: [LocalScope]
    ) throws -> LilaPattern {
        switch pattern {
        case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
            return pattern
        case .identifier(let name):
            boundNames.insert(name)
            return .identifier(name)
        case .binding(let name):
            boundNames.insert(name)
            return .binding(name)
        case .mutableBinding(let name):
            boundNames.insert(name)
            return .mutableBinding(name)
        case .tuple(let subs):
            return .tuple(try subs.map { try resolveDestructurePattern($0, boundNames: &boundNames, in: context, localScopes: localScopes) })
        case .variant(let typeName, let variantName, let subs):
            let resTypeName = try typeName.map {
                try resolveNamedTypeOrTypespec($0, in: context.moduleID, openScopeID: context.openScopeID, localScopes: localScopes)
            }
            return .variant(
                typeName: resTypeName,
                name: variantName,
                subpatterns: try subs.map { try resolveDestructurePattern($0, boundNames: &boundNames, in: context, localScopes: localScopes) }
            )
        }
    }

    private func resolveLocalVarDecl(
        name: String,
        rawType: LilaType?,
        value: LilaExpr,
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        let scopes = state.scopes
        let resType = try rawType.map { try resolveType($0, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames) }
        let resVal = try resolveExpr(value, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        state.scopes[state.scopes.count - 1].valueLocals.insert(name)
        state.out.append(.varDecl(name: name, type: resType, value: resVal))
    }

    private func resolveLocalAssignment(
        name: String,
        value: LilaExpr,
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        let resVal = try resolveExpr(value, in: context.moduleID, openScopeID: context.openScopeID, localScopes: state.scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        switch try LilaModuleSystem.lookupUnqualified(name, in: context.moduleID, openScopeID: context.openScopeID, localScopes: state.scopes, tree: tree, openTracker: openTracker) {
        case .localBinding:
            state.out.append(.assignment(name: name, value: resVal))
        case .module:
            throw LilaCompileError.moduleUsedAsValue(name)
        case .declaration(let decl):
            state.out.append(.assignment(name: decl.canonicalName, value: resVal))
        case .unionVariants, .patternOrVariant, .none:
            state.out.append(.assignment(name: name, value: resVal))
        }
    }

    private func resolveLocalMemberAssignment(
        target: LilaExpr,
        member: String,
        value: LilaExpr,
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        let resVal = try resolveExpr(value, in: context.moduleID, openScopeID: context.openScopeID, localScopes: state.scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        if let prefixChain = LilaModuleSystem.extractDottedExprChain(target),
           let resolved = try resolveModulePrefixedExprChain(prefixChain + [member], in: context.moduleID, openScopeID: context.openScopeID, localScopes: state.scopes) {
            if let lastMember = resolved.remaining.last {
                var current: LilaExpr = .variable(resolved.canonicalName)
                for rem in resolved.remaining.dropLast() {
                    current = .memberAccess(target: current, member: rem)
                }
                state.out.append(.memberAssignment(target: current, member: lastMember, value: resVal))
            } else {
                state.out.append(.assignment(name: resolved.canonicalName, value: resVal))
            }
            return
        }
        let resTarget = try resolveExpr(target, in: context.moduleID, openScopeID: context.openScopeID, localScopes: state.scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        state.out.append(.memberAssignment(target: resTarget, member: member, value: resVal))
    }

    private func resolveLocalSubscriptAssignment(
        target: LilaExpr,
        index: LilaExpr,
        value: LilaExpr,
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        let resTarget = try resolveExpr(target, in: context.moduleID, openScopeID: context.openScopeID, localScopes: state.scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        let resIndex = try resolveExpr(index, in: context.moduleID, openScopeID: context.openScopeID, localScopes: state.scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        let resVal = try resolveExpr(value, in: context.moduleID, openScopeID: context.openScopeID, localScopes: state.scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        state.out.append(.subscriptAssignment(target: resTarget, index: resIndex, value: resVal))
    }

    private func resolveLocalIfElse(
        cond: LilaExpr,
        thenBranch: [LilaStmt],
        elseBranch: [LilaStmt]?,
        isElseIf: Bool,
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        let scopes = state.scopes
        let resCond = try resolveExpr(cond, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        let resThen = try resolveBlock(thenBranch, in: context, localScopes: scopes)
        let resElse = try elseBranch.map {
            try resolveBlock($0, in: context, localScopes: scopes)
        }
        state.out.append(.ifElse(cond: resCond, thenBranch: resThen, elseBranch: resElse, isElseIf: isElseIf))
    }

    private func resolveLocalWhileLoop(
        cond: LilaExpr,
        body: [LilaStmt],
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        let scopes = state.scopes
        let resCond = try resolveExpr(cond, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        let resBody = try resolveBlock(body, in: context, localScopes: scopes)
        state.out.append(.whileLoop(cond: resCond, body: resBody))
    }

    private func resolveLoopBody(
        _ body: [LilaStmt],
        variable varName: String,
        in context: BlockResolutionContext,
        localScopes: [LocalScope]
    ) throws -> [LilaStmt] {
        var bodyScopes = localScopes
        bodyScopes.append(LocalScope(valueLocals: [varName]))
        return try resolveBlock(body, in: context, localScopes: bodyScopes)
    }

    private func resolveLocalForLoop(
        varName: String,
        start: LilaExpr,
        end: LilaExpr,
        body: [LilaStmt],
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        let scopes = state.scopes
        let resStart = try resolveExpr(start, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        let resEnd = try resolveExpr(end, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        let resBody = try resolveLoopBody(body, variable: varName, in: context, localScopes: scopes)
        state.out.append(.forLoop(varName: varName, start: resStart, end: resEnd, body: resBody))
    }

    private func resolveLocalForRangeLoop(
        varName: String,
        start: LilaExpr,
        end: LilaExpr,
        isInclusive: Bool,
        body: [LilaStmt],
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        let scopes = state.scopes
        let resStart = try resolveExpr(start, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        let resEnd = try resolveExpr(end, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        let resBody = try resolveLoopBody(body, variable: varName, in: context, localScopes: scopes)
        state.out.append(.forRangeLoop(varName: varName, start: resStart, end: resEnd, isInclusive: isInclusive, body: resBody))
    }

    private func resolveLocalForEachLoop(
        varName: String,
        mode: LilaForEachMode,
        collection: LilaExpr,
        body: [LilaStmt],
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        let scopes = state.scopes
        let resColl = try resolveExpr(collection, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        let resBody = try resolveLoopBody(body, variable: varName, in: context, localScopes: scopes)
        state.out.append(.forEachLoop(varName: varName, mode: mode, collection: resColl, body: resBody))
    }

    private func resolveLocalForEachPatternLoop(
        pattern: LilaPattern,
        mode: LilaForEachMode,
        collection: LilaExpr,
        body: [LilaStmt],
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        let scopes = state.scopes
        let resColl = try resolveExpr(collection, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        var boundNames = Set<String>()
        let resPattern = try resolveDestructurePattern(pattern, boundNames: &boundNames, in: context, localScopes: scopes)
        var bodyScopes = scopes
        bodyScopes.append(LocalScope(valueLocals: boundNames))
        let resBody = try resolveBlock(body, in: context, localScopes: bodyScopes)
        state.out.append(.forEachPatternLoop(pattern: resPattern, mode: mode, collection: resColl, body: resBody))
    }

    private func resolveLocalReturn(
        expr: LilaExpr?,
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        let scopes = state.scopes
        let resExpr = try expr.map {
            try resolveExpr($0, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        }
        state.out.append(.returnStmt(resExpr))
    }

    private func resolveLocalBlock(
        _ body: [LilaStmt],
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        let resBody = try resolveBlock(body, in: context, localScopes: state.scopes)
        state.out.append(.block(resBody))
    }

    private func resolveLocalMatch(
        subject: LilaExpr,
        arms: [LilaMatchArm],
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        let scopes = state.scopes
        let resSub = try resolveExpr(subject, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        let resArms: [LilaMatchArm] = try arms.map {
            try resolveLocalMatchArm($0, in: context, localScopes: scopes)
        }
        state.out.append(.matchStmt(subject: resSub, arms: resArms))
    }

    private func resolveLocalMatchArm(
        _ arm: LilaMatchArm,
        in context: BlockResolutionContext,
        localScopes: [LocalScope]
    ) throws -> LilaMatchArm {
        var bound = Set<String>()
        var candidates: [String: [String]] = [:]
        let resPat = try resolvePattern(
            arm.pattern,
            in: context.moduleID,
            openScopeID: context.openScopeID,
            localScopes: localScopes,
            isTopLevel: true,
            boundNames: &bound,
            patternCandidates: &candidates
        )
        var armScopes = localScopes
        armScopes.append(LocalScope(valueLocals: bound, patternCandidateLocals: candidates))
        let resGuard = try arm.guardExpr.map {
            try resolveExpr($0, in: context.moduleID, openScopeID: context.openScopeID, localScopes: armScopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        }
        let resBody = try resolveBlock(arm.body, in: context, localScopes: armScopes)
        return LilaMatchArm(pattern: resPat, guardExpr: resGuard, body: resBody)
    }

    private func resolveLocalFuncDecl(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        isComptime: Bool,
        name: String,
        typeParams: [LilaTypeParam],
        params: [LilaParam],
        returnType: LilaType,
        isSingleExprBody: Bool,
        body: [LilaStmt],
        whereDecls: [LilaStmt],
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        try validateLocalVisibility(visibility, kind: "function", name: name)
        let scopes = state.scopes
        let (resTp, fnTypeParams) = try resolveTypeParams(typeParams, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, outerTypeParams: context.activeTypeParams)
        let resParams = try resolveParams(params, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: fnTypeParams, assocNames: context.activeAssocNames)
        let resRet = try resolveType(returnType, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: fnTypeParams, assocNames: context.activeAssocNames)
        let fnComptimes = Set(resTp.filter(\.isComptime).map(\.name))
        let fnParamNames = Set(params.map(\.name))
        let resWhere: [LilaStmt]
        let resBody: [LilaStmt]
        let fnAllow = context.allowedWarnings.union(annotations.allowedWarnings)
        if !whereDecls.isEmpty {
            let parentPrefix = tree.nodes[context.moduleID].canonicalPrefix
            let enclCanonBase = parentPrefix.isEmpty ? name : "\(parentPrefix).\(name)"
            let resolved = try resolveWhereModule(
                whereDecls: whereDecls,
                wherePrefix: allocateWherePrefix(forEnclosing: enclCanonBase),
                enclosingDisplayName: name,
                enclosingParamNames: fnParamNames,
                enclosingComptimeNames: fnComptimes,
                enclosingTypeParamNames: fnTypeParams,
                enclosingAssocNames: context.activeAssocNames,
                enclosingBody: body,
                outerScopes: scopes,
                in: context.moduleID,
                openScopeID: context.openScopeID,
                enclosingStrictness: context.strictness,
                enclosingAllowedWarnings: fnAllow
            )
            resWhere = resolved.resolvedWhere
            resBody = resolved.resolvedBody
        } else {
            resWhere = []
            let fnLocals = fnParamNames.union(fnComptimes)
            var fnScopes = scopes
            fnScopes.append(LocalScope(valueLocals: fnLocals))
            resBody = try resolveBlock(body, in: context.withActiveTypeParams(fnTypeParams).withAllowedWarnings(annotations.allowedWarnings), localScopes: fnScopes)
        }
        state.out.append(.funcDecl(
            visibility: .private,
            annotations: annotations,
            isComptime: isComptime,
            name: name,
            typeParams: resTp,
            params: resParams,
            returnType: resRet,
            isSingleExprBody: isSingleExprBody,
            body: resBody,
            whereDecls: resWhere
        ))
    }

    private func resolveLocalAliasDecl(
        visibility: LilaVisibility,
        name: String,
        target: String,
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        try validateLocalVisibility(visibility, kind: "alias", name: name)
        let resolvedTarget = try resolveAliasTargetName(
            target,
            in: context.moduleID,
            openScopeID: context.openScopeID,
            localScopes: state.scopes,
            assocNames: context.activeAssocNames
        )
        state.out.append(.aliasDecl(visibility: .private, name: name, target: resolvedTarget))
    }

    private func resolveLocalAliasTypeDecl(
        visibility: LilaVisibility,
        name: String,
        targetType: LilaType,
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        try validateLocalVisibility(visibility, kind: "alias", name: name)
        let resTarget = try resolveAliasTargetType(targetType, in: context.moduleID, openScopeID: context.openScopeID, localScopes: state.scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        state.out.append(.aliasTypeDecl(visibility: .private, name: name, targetType: resTarget))
    }

    private func resolveLocalGenericAliasDecl(
        visibility: LilaVisibility,
        name: String,
        typeParams: [LilaTypeParam],
        targetType: LilaType,
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        try validateLocalVisibility(visibility, kind: "alias", name: name)
        let scopes = state.scopes
        let (resTp, gaParams) = try resolveTypeParams(typeParams, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, outerTypeParams: context.activeTypeParams)
        let resTarget = try resolveAliasTargetType(targetType, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: gaParams, assocNames: context.activeAssocNames)
        state.out.append(.genericAliasDecl(visibility: .private, name: name, typeParams: resTp, targetType: resTarget))
    }

    private func resolveLocalStructDecl(
        visibility: LilaVisibility,
        isLocal: Bool,
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        fields: [LilaStructField],
        deinitBody: [LilaStmt]?,
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        try validateLocalVisibility(visibility, kind: "struct", name: name)
        let scopes = state.scopes
        let (resTp, stParams) = try resolveTypeParams(typeParams, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, outerTypeParams: context.activeTypeParams)
        let resConf = try resolveConformances(conformances, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: stParams)
        let resFields = try fields.map {
            LilaStructField(name: $0.name, type: try resolveType($0.type, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: stParams, assocNames: context.activeAssocNames))
        }
        var deinitScopes = scopes
        deinitScopes.append(LocalScope(valueLocals: Set(resFields.map(\.name))))
        let deinitContext = context.withActiveTypeParams(stParams)
        let resDeinit = try deinitBody.map {
            try resolveBlock($0, in: deinitContext, localScopes: deinitScopes)
        }
        state.out.append(.structDecl(
            visibility: .private,
            isLocal: isLocal,
            name: name,
            typeParams: resTp,
            conformances: resConf,
            fields: resFields,
            deinitBody: resDeinit
        ))
    }

    private func resolveLocalUnionDecl(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        variants: [LilaUnionVariant],
        associatedTypes: [LilaAssociatedTypeBinding],
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        try validateLocalVisibility(visibility, kind: "union", name: name)
        let scopes = state.scopes
        let resolved = try resolveUnionDeclBody(
            visibility: .private,
            annotations: annotations,
            canonicalName: name,
            typeParams: typeParams,
            conformances: conformances,
            variants: variants,
            associatedTypes: associatedTypes,
            methods: methods,
            operators: operators,
            in: context.moduleID,
            openScopeID: context.openScopeID,
            localScopes: scopes,
            outerTypeParams: context.activeTypeParams,
            outerAssocNames: context.activeAssocNames,
            strictness: context.strictness,
            allowedWarnings: context.allowedWarnings.union(annotations.allowedWarnings)
        )
        state.out.append(resolved)
    }

    private func resolveLocalObjectDecl(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        isSynchronized: Bool,
        isIsolated: Bool,
        isLocal: Bool,
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        associatedTypes: [LilaAssociatedTypeBinding],
        fields: [LilaObjectField],
        initializer: LilaObjectInit?,
        deinitDecl: LilaObjectDeinit?,
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        whereDecls: [LilaStmt],
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        try validateLocalVisibility(visibility, kind: "object", name: name)
        let resolved = try resolveObjectDeclBody(
            visibility: .private, annotations: annotations, isSynchronized: isSynchronized, isIsolated: isIsolated, isLocal: isLocal, canonicalName: name,
            displayName: name,
            typeParams: typeParams, conformances: conformances, associatedTypes: associatedTypes,
            fields: fields, initializer: initializer, deinitDecl: deinitDecl,
            methods: methods, operators: operators, whereDecls: whereDecls,
            in: context.moduleID, openScopeID: context.openScopeID, localScopes: state.scopes, outerTypeParams: context.activeTypeParams,
            outerAssocNames: context.activeAssocNames,
            strictness: context.strictness,
            allowedWarnings: context.allowedWarnings.union(annotations.allowedWarnings)
        )
        state.out.append(resolved)
    }

    private func resolveLocalNewtypeDecl(
        visibility: LilaVisibility,
        name: String,
        underlyingType: LilaType,
        conformances: [LilaTypespecRef],
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        try validateLocalVisibility(visibility, kind: "newtype", name: name)
        let scopes = state.scopes
        let resU = try resolveType(underlyingType, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        let resConf = try resolveConformances(conformances, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: context.activeTypeParams)
        state.out.append(.newtypeDecl(visibility: .private, name: name, underlyingType: resU, conformances: resConf))
    }

    private func resolveLocalTypespecDecl(
        visibility: LilaVisibility,
        name: String,
        isSealed: Bool,
        typeParams: [LilaTypeParam],
        permittedTypes: [String]?,
        body: LilaTypespecExpr?,
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        try validateLocalVisibility(visibility, kind: "typespec", name: name)
        let scopes = state.scopes
        let (resTp, tsParams) = try resolveTypeParams(typeParams, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, outerTypeParams: context.activeTypeParams)
        let resPerm = try permittedTypes?.map { try resolvePermittedTypeName($0, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes) }
        let resBody = try body.map { try resolveTypespecExpr($0, in: context.moduleID, openScopeID: context.openScopeID, localScopes: scopes, activeTypeParams: tsParams) }
        state.out.append(.typespecDecl(visibility: .private, name: name, isSealed: isSealed, typeParams: resTp, permittedTypes: resPerm, body: resBody))
    }

    private func resolveLocalComptimeBlock(
        _ body: [LilaStmt],
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        let resBody = try resolveBlock(body, in: context, localScopes: state.scopes)
        state.out.append(.comptimeBlock(resBody))
    }

    private func resolveLocalClosureDecl(
        annotations: LilaAnnotations,
        name: String,
        captures: [LilaCaptureSpec],
        params: [LilaParam],
        returnType: LilaType?,
        isSingleExprBody: Bool,
        body: [LilaStmt],
        whereDecls: [LilaStmt],
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        let resolved = try resolveClosureParts(
            captures: captures,
            params: params,
            retType: returnType,
            body: body,
            in: context.moduleID,
            openScopeID: context.openScopeID,
            localScopes: state.scopes,
            activeTypeParams: context.activeTypeParams,
            assocNames: context.activeAssocNames,
            strictness: context.strictness,
            allowedWarnings: context.allowedWarnings.union(annotations.allowedWarnings),
            registerLocalName: name
        )
        state.out.append(.closureDecl(
            annotations: annotations,
            name: name,
            captures: resolved.captures,
            params: resolved.params,
            returnType: resolved.returnType,
            isSingleExprBody: isSingleExprBody,
            body: resolved.body,
            whereDecls: whereDecls
        ))
    }

    private func resolveLocalStmtWithWhere(
        innerStmt: LilaStmt,
        whereDecls: [LilaStmt],
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        let scopes = state.scopes
        var whereNames = Set<String>()
        for wd in whereDecls {
            if case .closureDecl(_, let wName, _, _, _, _, _, _) = wd.unwrappingDocAndAllow.stmt {
                whereNames.insert(wName)
            } else if case .funcDecl(_, _, _, let wName, _, _, _, _, _, _) = wd.unwrappingDocAndAllow.stmt {
                whereNames.insert(wName)
            }
        }
        var whereScopes = scopes
        whereScopes.append(LocalScope(valueLocals: whereNames))
        let resWhere = try resolveBlock(whereDecls, in: context, localScopes: whereScopes)
        let resInnerList = try resolveBlock([innerStmt], in: context, localScopes: whereScopes)
        guard let resInner = resInnerList.first else {
            throw LilaCompileError.invalidControlFlow("statement-level 'where' inner statement did not resolve")
        }
        // Only the eligible binding statements introduce a name into the enclosing block.
        let innerUnwrapped = innerStmt.unwrappingDocAndAllow.stmt
        if case .letDecl(_, let n, _, _) = innerUnwrapped {
            state.scopes[state.scopes.count - 1].valueLocals.insert(n)
        } else if case .varDecl(let n, _, _) = innerUnwrapped {
            state.scopes[state.scopes.count - 1].valueLocals.insert(n)
        } else if case .letDestructure(_, let pattern, _, _) = innerUnwrapped {
            var names = Set<String>()
            collectDestructurePatternNames(pattern, into: &names)
            state.scopes[state.scopes.count - 1].valueLocals.formUnion(names)
        }
        state.out.append(.stmtWithWhere(stmt: resInner, whereDecls: resWhere))
    }

    private func resolveLocalExpr(
        _ expr: LilaExpr,
        in context: BlockResolutionContext,
        state: inout BlockResolutionState
    ) throws {
        let resExpr = try resolveExpr(expr, in: context.moduleID, openScopeID: context.openScopeID, localScopes: state.scopes, activeTypeParams: context.activeTypeParams, assocNames: context.activeAssocNames)
        state.out.append(.expr(resExpr))
    }
}
