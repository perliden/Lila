// ModuleResolver.swift
//
// Pass 2 of module compilation: `ModuleResolutionContext` orchestration,
// module-level declaration rewriting, reachability pruning, and `ResolvedProgram` assembly.
// Type, expression, statement, `where`/decl, and reachability/sort helpers live in
// companion `Module*Resolution.swift` and `ModuleReachabilityAndSort.swift` files.

import Foundation

/// Constant per-statement metadata shared by module-level declaration helpers.
private struct ModuleStatementContext {
    let moduleID: ModuleID
    let openScopeID: OpenScopeID
    let fileID: FileID?
    let strictness: LilaStrictnessLevel
    let allowedWarnings: LilaAllowedWarnings
    let isStdlib: Bool
    let isEntry: Bool

    func withAllowedWarnings(_ extra: LilaAllowedWarnings) -> ModuleStatementContext {
        if extra.isEmpty { return self }
        return ModuleStatementContext(
            moduleID: moduleID,
            openScopeID: openScopeID,
            fileID: fileID,
            strictness: strictness,
            allowedWarnings: allowedWarnings.union(extra),
            isStdlib: isStdlib,
            isEntry: isEntry
        )
    }
}

/// Flattened module declarations after stdlib reachability pruning.
private struct PrunedModuleDeclarations {
    let constStmts: [(canonicalName: String, stmt: LilaStmt)]
    let otherEntries: [(canonicalName: String?, isStdlib: Bool, moduleID: ModuleID, strictness: LilaStrictnessLevel, stmt: LilaStmt)]
}

/// Reference-backed Pass 2 module resolution state, avoiding large value copies on stack frames.
final class ModuleResolutionContext {
    typealias LocalScope = LilaModuleSystem.LocalScope
    typealias OpenUsageTracker = LilaModuleSystem.OpenUsageTracker

    let tree: LilaModuleTree
    let isInteractiveRoot: Bool
    var moduleConstStmts: [(canonicalName: String, isStdlib: Bool, stmt: LilaStmt)] = []
    var entryGlobalStmts: [LilaStmt] = []
    var otherDeclStmts: [(canonicalName: String?, isStdlib: Bool, moduleID: ModuleID, strictness: LilaStrictnessLevel, stmt: LilaStmt)] = []
    var canonicalAliasTargets: [String: String] = [:]
    var stdlibCanonicalNames: Set<String> = []
    var funcReferencesByCanonical = LilaReferenceTable()
    var nominalReferencesByCanonical = LilaReferenceTable()
    var warnings: [LilaCompileWarning]
    var usedWherePrefixes: Set<String> = []
    var hasUserItems = false
    var declStrictness: [String: LilaStrictnessLevel] = [:]
    var declAllowedWarnings: [String: LilaAllowedWarnings] = [:]
    let entryStrictness: LilaStrictnessLevel
    let openTracker: OpenUsageTracker
    var currentSyntaxContext: DiagnosticSyntaxContext? = nil
    var deferredResolutionContexts: [Int: DeferredResolutionContext] = [:]
    var nextDeferredContextID: Int = 1
    var nextSyntheticDefaultID: Int = 0
    var defaultHelperMetadata: [String: CheckedDefaultMethod] = [:]
    var hasUserDeferredComptimeControlFlow = false
    var deferredComptimeModules: Set<ModuleID> = []
    let stdlibResolutionSnapshot: LilaStdlibResolutionSnapshot?

    init(
        tree: LilaModuleTree,
        openTracker: OpenUsageTracker,
        deferredResolutionContexts: [Int: DeferredResolutionContext],
        nextDeferredContextID: Int
    ) {
        self.tree = tree
        self.isInteractiveRoot = false
        self.warnings = []
        self.entryStrictness = tree.entryOpenScopeID.map { tree.openScopes[$0].strictness } ?? .easy
        self.openTracker = openTracker
        self.deferredResolutionContexts = deferredResolutionContexts
        self.nextDeferredContextID = nextDeferredContextID
        self.stdlibResolutionSnapshot = nil
    }

    init(
        tree: LilaModuleTree,
        isInteractiveRoot: Bool,
        onlyNewEntryItemsFrom entryStartIndex: Int?,
        newSubmoduleStartID: Int?,
        stdlibResolutionSnapshot: LilaStdlibResolutionSnapshot? = nil
    ) {
        self.tree = tree
        self.isInteractiveRoot = isInteractiveRoot
        self.openTracker = OpenUsageTracker()
        // Build warnings belong to the tree itself; incremental turns only report
        // diagnostics produced while resolving the new items.
        self.warnings = (entryStartIndex == nil) ? tree.buildWarnings : []
        self.entryStrictness = tree.entryOpenScopeID.map { tree.openScopes[$0].strictness } ?? .easy
        self.stdlibResolutionSnapshot = stdlibResolutionSnapshot
        if let snapshot = stdlibResolutionSnapshot {
            self.canonicalAliasTargets = snapshot.canonicalAliasTargets
            self.stdlibCanonicalNames = snapshot.stdlibCanonicalNames
            self.declStrictness = snapshot.declStrictness
            self.declAllowedWarnings = snapshot.declAllowedWarnings
            self.usedWherePrefixes = snapshot.usedWherePrefixes
            self.deferredResolutionContexts = snapshot.deferredResolutionContexts
            self.nextDeferredContextID = snapshot.nextDeferredContextID
            self.deferredComptimeModules = snapshot.deferredComptimeModules
            self.funcReferencesByCanonical = LilaReferenceTable(base: snapshot.funcReferencesByCanonical)
            self.nominalReferencesByCanonical = LilaReferenceTable(base: snapshot.nominalReferencesByCanonical)
        }

        // Frozen stdlib scopes keep their resolved bindings and their strictness
        // is fixed in the snapshot; registering them into the fresh per-compile
        // usage tracker only duplicates work and unused-open entries.
        let frozenStdlibScopeCount = stdlibResolutionSnapshot?.stdlibTree.openScopes.count ?? 0
        for (scopeIndex, scope) in tree.openScopes.enumerated() {
            if stdlibResolutionSnapshot != nil && scopeIndex < frozenStdlibScopeCount {
                continue
            }
            if let minSub = newSubmoduleStartID {
                if tree.nodes[scope.moduleID].isEntry || scope.moduleID < minSub {
                    continue
                }
            }
            let skipInteractiveEntry = isInteractiveRoot && tree.nodes[scope.moduleID].isEntry
            openTracker.registerModuleScope(scope, isInteractiveEntry: skipInteractiveEntry)
        }
    }

    private func appendStdlibSnapshotEntries(_ snapshot: LilaStdlibResolutionSnapshot) {
        moduleConstStmts.reserveCapacity(moduleConstStmts.count + snapshot.moduleConstStmts.count)
        otherDeclStmts.reserveCapacity(otherDeclStmts.count + snapshot.otherDeclStmts.count)
        for entry in snapshot.moduleConstStmts {
            moduleConstStmts.append((entry.canonicalName, true, entry.stmt))
        }
        for entry in snapshot.otherDeclStmts {
            otherDeclStmts.append((
                entry.canonicalName,
                true,
                entry.moduleID,
                entry.strictness,
                entry.stmt
            ))
        }
        warnings.append(contentsOf: snapshot.resolutionWarnings)
    }

    private func checkMissingDoc(
        kind: String,
        name: String,
        hasDoc: Bool,
        strictness: LilaStrictnessLevel,
        allowedWarnings: LilaAllowedWarnings = .empty,
        span: SourceSpan? = nil
    ) throws {
        guard !hasDoc else { return }
        let treeSpan: SourceSpan? = {
            guard kind == "module", currentSyntaxContext == nil else { return nil }
            let allNodes = allSyntaxNodes(in: tree)
            guard !allNodes.isEmpty else { return nil }
            let context = DiagnosticSyntaxContext(rootSpan: nil, nodes: allNodes)
            return context.declarationNameSpan(kind: "module", name: name)
                ?? context.declarationHeaderSpan(kind: "module", name: name)
        }()
        let exactSpan = currentSyntaxContext?.declarationNameSpan(name: name)
            ?? currentSyntaxContext?.fieldNameSpan(name: name)
            ?? currentSyntaxContext?.declarationHeaderSpan(name: name)
            ?? treeSpan
            ?? span
        switch strictness {
        case .easy:
            break
        case .moderate:
            if !allowedWarnings.contains(.missingDocumentation) {
                warnings.append(LilaCompileWarning(message: "[missingDocumentation] public \(kind) '\(name)' is missing documentation", span: exactSpan))
            }
        case .laborious:
            let error = LilaCompileError.strictnessMissingDocumentation(kind: kind, name: name)
            if let exactSpan {
                throw error.withSpan(exactSpan)
            }
            throw error
        }
    }

    func applyOpenToLocalScope(
        isPublic: Bool,
        path: [String],
        kind: LilaOpenKind,
        in moduleID: ModuleID,
        viewerFileID: FileID?,
        strictness: LilaStrictnessLevel,
        allowedWarnings: LilaAllowedWarnings = .empty,
        into localScope: inout LocalScope
    ) throws {
        if isPublic {
            throw LilaCompileError.publicOpenNotAllowedInScope
        }
        let targetID = try LilaModuleSystem.resolveOpenPath(path, from: moduleID, viewerFileID: viewerFileID, in: tree)
        let tagIDs = openTracker.registerDirective(path: path, kind: kind, strictness: strictness, allowedWarnings: allowedWarnings)
        try LilaModuleSystem.applyResolvedOpen(
            targetID: targetID,
            kind: kind,
            tags: tagIDs,
            viewerModule: moduleID,
            viewerFileID: viewerFileID,
            into: &localScope.bindings,
            in: tree
        )
    }

    func allocateWherePrefix(forEnclosing canonicalName: String) -> String {
        let direct = "\(canonicalName).where"
        if usedWherePrefixes.insert(direct).inserted {
            return direct
        }
        var idx = 2
        while true {
            let candidate = "\(canonicalName)#\(idx).where"
            if usedWherePrefixes.insert(candidate).inserted {
                return candidate
            }
            idx += 1
        }
    }

    private func canonicalName(for simpleName: String, visibility: LilaVisibility, fileID: FileID?, in moduleID: ModuleID) -> String {
        tree.nodes[moduleID].canonicalMemberName(simpleName, visibility: visibility, fileID: fileID)
    }

    private func recordDeclCanon(_ canon: String, isStdlib: Bool) {
        if isStdlib {
            stdlibCanonicalNames.insert(canon)
        } else {
            hasUserItems = true
        }
    }

    func recordNominalReferences(for stmt: LilaStmt) {
        guard let entry = LilaModuleSystem.collectNominalDeclarationReferences(in: stmt) else { return }
        nominalReferencesByCanonical[entry.name] = entry.refs
    }

    private func resolveModule(_ moduleID: ModuleID, startItemIndex: Int = 0) throws {
        let node = tree.nodes[moduleID]
        if startItemIndex == 0 && node.hasInlineDeclaration && node.visibility == .public {
            try checkMissingDoc(
                kind: "module",
                name: node.canonicalPrefix,
                hasDoc: node.hasDocComment,
                strictness: node.strictness ?? .easy,
                allowedWarnings: node.allowedWarnings
            )
        }
        for item in node.childDeclOrder.dropFirst(startItemIndex) {
            switch item {
            case .submodule(let childID):
                try resolveModule(childID)

            case .statement(let rawStmt, let stmtOpenScopeID):
                let (_, stmtAllow, stmt) = rawStmt.unwrappingDocAndAllow
                let context = ModuleStatementContext(
                    moduleID: moduleID,
                    openScopeID: stmtOpenScopeID,
                    fileID: tree.openScopes[stmtOpenScopeID].fileID,
                    strictness: tree.openScopes[stmtOpenScopeID].strictness,
                    allowedWarnings: tree.openScopes[stmtOpenScopeID].allowedWarnings.union(stmtAllow),
                    isStdlib: node.isStdlib,
                    isEntry: node.isEntry
                )
                let savedSyntax = currentSyntaxContext
                currentSyntaxContext = syntaxDiagnosticContext(forRawStatement: rawStmt, in: tree)
                do {
                    try resolveModuleStatement(stmt, in: context)
                    currentSyntaxContext = savedSyntax
                } catch let error as LilaCompileError {
                    let located = attachParserDiagnosticSpanIfNeeded(error, context: currentSyntaxContext)
                    currentSyntaxContext = savedSyntax
                    throw located
                }
            }
        }
    }

    private func resolveModuleStatement(_ stmt: LilaStmt, in context: ModuleStatementContext) throws {
        switch stmt {
        case .letDecl(let vis, let name, let rawType, let val):
            try resolveLetDeclStmt(visibility: vis, name: name, rawType: rawType, value: val, in: context)

        case .letDestructure(let vis, let pattern, let rawType, let val):
            try resolveLetDestructureStmt(visibility: vis, pattern: pattern, rawType: rawType, value: val, in: context)

        case .varDecl(let name, let rawType, let val):
            try resolveVarDeclStmt(name: name, rawType: rawType, value: val, in: context)

        case .funcDecl(let vis, let ann, let isCt, let name, let tp, let params, let ret, let isSingleExprBody, let body, let whereDecls):
            try resolveFuncDeclStmt(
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
                in: context
            )

        case .structDecl(let vis, let isLocal, let name, let tp, let conf, let fields, let deinitBody):
            try resolveStructDeclStmt(
                visibility: vis,
                isLocal: isLocal,
                name: name,
                typeParams: tp,
                conformances: conf,
                fields: fields,
                deinitBody: deinitBody,
                in: context
            )

        case .unionDecl(let vis, let ann, let name, let tp, let conf, let variants, let assoc, let methods, let ops):
            try resolveUnionDeclStmt(
                visibility: vis,
                annotations: ann,
                name: name,
                typeParams: tp,
                conformances: conf,
                variants: variants,
                associatedTypes: assoc,
                methods: methods,
                operators: ops,
                in: context
            )

        case .objectDecl(let vis, let ann, let isSync, let isIso, let isLocal, let name, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops, let whereDecls):
            try resolveObjectDeclStmt(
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
                in: context
            )

        case .newtypeDecl(let vis, let name, let underlying, let conf):
            try resolveNewtypeDeclStmt(visibility: vis, name: name, underlyingType: underlying, conformances: conf, in: context)

        case .aliasDecl(let vis, let name, let target):
            try resolveAliasDeclStmt(visibility: vis, name: name, target: target, in: context)

        case .aliasTypeDecl(let vis, let name, let targetType):
            try resolveAliasTypeDeclStmt(visibility: vis, name: name, targetType: targetType, in: context)

        case .genericAliasDecl(let vis, let name, let tp, let targetType):
            try resolveGenericAliasDeclStmt(visibility: vis, name: name, typeParams: tp, targetType: targetType, in: context)

        case .typespecDecl(let vis, let name, let isSealed, let tp, let permitted, let body):
            try resolveTypespecDeclStmt(
                visibility: vis,
                name: name,
                isSealed: isSealed,
                typeParams: tp,
                permittedTypes: permitted,
                body: body,
                in: context
            )

        case .comptimeBlock(let body):
            if !context.isStdlib { hasUserItems = true }
            let rawBody = try resolveBlockStatements(
                body,
                in: context.moduleID,
                openScopeID: context.openScopeID,
                localScopes: [],
                activeTypeParams: [],
                strictness: context.strictness,
                allowedWarnings: context.allowedWarnings,
                inTopLevelComptimeBlock: true
            )
            let resBody = context.allowedWarnings.isEmpty
                ? rawBody
                : rawBody.map { .allowWarnings(AllowWarningsPayload(allowedWarnings: context.allowedWarnings, stmt: $0)) }
            otherDeclStmts.append((nil, context.isStdlib, context.moduleID, context.strictness, .comptimeBlock(resBody)))

        case .allowWarnings(let payload):
            try resolveModuleStatement(payload.stmt, in: context.withAllowedWarnings(payload.allowedWarnings))

        case .openDecl, .moduleDecl, .moduleHeader, .strictnessDirective, .documented:
            // Consumed or stripped during pass-1 module tree construction.
            break

        case .assignment, .memberAssignment, .subscriptAssignment, .ifElse, .matchStmt,
             .whileLoop, .forLoop, .forRangeLoop, .forEachLoop, .forEachPatternLoop,
             .breakStmt, .continueStmt, .comptimeIf, .comptimeMatch,
             .closureDecl, .stmtWithWhere, .returnStmt, .block, .expr:
            // Executable statements are only admitted at the interactive entry root.
            guard isInteractiveRoot && context.isEntry else { return }
            hasUserItems = true
            let resolved = try resolveBlockStatements(
                [stmt],
                in: context.moduleID,
                openScopeID: context.openScopeID,
                localScopes: [],
                activeTypeParams: [],
                strictness: context.strictness,
                allowedWarnings: context.allowedWarnings
            )
            for s in resolved {
                let wrapped: LilaStmt = context.allowedWarnings.isEmpty
                    ? s
                    : .allowWarnings(AllowWarningsPayload(allowedWarnings: context.allowedWarnings, stmt: s))
                otherDeclStmts.append((nil, false, context.moduleID, context.strictness, wrapped))
            }
        }
    }

    private func checkPublicDeclDoc(
        name: String,
        visibility: LilaVisibility,
        kind: String,
        canon: String,
        in context: ModuleStatementContext
    ) throws {
        guard !context.isEntry, visibility == .public else { return }
        let hasDoc = tree.nodes[context.moduleID].declarations[name]?.hasDocComment ?? false
        try checkMissingDoc(
            kind: kind,
            name: canon,
            hasDoc: hasDoc,
            strictness: context.strictness,
            allowedWarnings: context.allowedWarnings,
            span: tree.declSpans[canon]
        )
    }

    private func registerNamedModuleDecl(
        name: String,
        visibility: LilaVisibility,
        docKind: String,
        in context: ModuleStatementContext
    ) throws -> String {
        let canon = canonicalName(for: name, visibility: visibility, fileID: context.fileID, in: context.moduleID)
        recordDeclCanon(canon, isStdlib: context.isStdlib)
        declStrictness[canon] = context.strictness
        declAllowedWarnings[canon] = context.allowedWarnings
        try checkPublicDeclDoc(name: name, visibility: visibility, kind: docKind, canon: canon, in: context)
        return canon
    }

    private func checkPublicMethodAndOperatorDocs(
        canonicalName: String,
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        strictness: LilaStrictnessLevel,
        ownerAllowedWarnings: LilaAllowedWarnings
    ) throws {
        for method in methods where method.visibility == .public {
            try checkMissingDoc(
                kind: "method",
                name: "\(canonicalName).\(method.name)",
                hasDoc: isNonEmptyLilaDocComment(method.docComment),
                strictness: strictness,
                allowedWarnings: ownerAllowedWarnings.union(method.annotations.allowedWarnings)
            )
        }
        for op in operators where op.visibility == .public {
            try checkMissingDoc(
                kind: "operator",
                name: "\(canonicalName).operator \(op.op.rawValue)",
                hasDoc: isNonEmptyLilaDocComment(op.docComment),
                strictness: strictness,
                allowedWarnings: ownerAllowedWarnings.union(op.annotations.allowedWarnings)
            )
        }
    }

    private func resolveLetDeclStmt(
        visibility: LilaVisibility,
        name: String,
        rawType: LilaType?,
        value: LilaExpr,
        in context: ModuleStatementContext
    ) throws {
        let canon = try registerNamedModuleDecl(name: name, visibility: visibility, docKind: "constant", in: context)
        let resType = try rawType.map { try resolveType($0, in: context.moduleID, openScopeID: context.openScopeID, localScopes: [], activeTypeParams: [], assocNames: []) }
        let resVal = try resolveExpr(value, in: context.moduleID, openScopeID: context.openScopeID, localScopes: [], activeTypeParams: [])
        if context.isEntry {
            entryGlobalStmts.append(.letDecl(visibility: visibility, name: canon, type: resType, value: resVal))
        } else {
            let wrappedVal: LilaExpr
            if case .comptimeExpr = resVal {
                wrappedVal = resVal
            } else {
                wrappedVal = .comptimeExpr(resVal)
            }
            moduleConstStmts.append((canon, context.isStdlib, .letDecl(visibility: visibility, name: canon, type: resType, value: wrappedVal)))
        }
    }

    private func resolveLetDestructureStmt(
        visibility: LilaVisibility,
        pattern: LilaPattern,
        rawType: LilaType?,
        value: LilaExpr,
        in context: ModuleStatementContext
    ) throws {
        let resType = try rawType.map { try resolveType($0, in: context.moduleID, openScopeID: context.openScopeID, localScopes: [], activeTypeParams: [], assocNames: []) }
        let resVal = try resolveExpr(value, in: context.moduleID, openScopeID: context.openScopeID, localScopes: [], activeTypeParams: [])
        var names: [String] = []
        let resPat = try canonicalizeDestructurePattern(
            pattern,
            visibility: visibility,
            docKind: "constant",
            in: context,
            names: &names
        )
        guard let primaryName = names.first else {
            throw LilaCompileError.invalidTopLevelStatement("destructuring 'let' binding must bind at least one name")
        }
        if context.isEntry {
            entryGlobalStmts.append(.letDestructure(visibility: visibility, pattern: resPat, type: resType, value: resVal))
        } else {
            let wrappedVal: LilaExpr
            if case .comptimeExpr = resVal {
                wrappedVal = resVal
            } else {
                wrappedVal = .comptimeExpr(resVal)
            }
            moduleConstStmts.append((primaryName, context.isStdlib, .letDestructure(visibility: visibility, pattern: resPat, type: resType, value: wrappedVal)))
        }
    }

    private func canonicalizeDestructurePattern(
        _ pattern: LilaPattern,
        visibility: LilaVisibility,
        docKind: String,
        in context: ModuleStatementContext,
        names: inout [String]
    ) throws -> LilaPattern {
        switch pattern {
        case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
            return pattern
        case .identifier(let name):
            let canon = try registerNamedModuleDecl(name: name, visibility: visibility, docKind: docKind, in: context)
            names.append(canon)
            return .identifier(canon)
        case .binding(let name):
            let canon = try registerNamedModuleDecl(name: name, visibility: visibility, docKind: docKind, in: context)
            names.append(canon)
            return .binding(canon)
        case .mutableBinding(let name):
            let canon = try registerNamedModuleDecl(name: name, visibility: visibility, docKind: docKind, in: context)
            names.append(canon)
            return .mutableBinding(canon)
        case .tuple(let subs):
            return .tuple(try subs.map { try canonicalizeDestructurePattern($0, visibility: visibility, docKind: docKind, in: context, names: &names) })
        case .variant(let typeName, let variantName, let subs):
            return .variant(
                typeName: typeName,
                name: variantName,
                subpatterns: try subs.map { try canonicalizeDestructurePattern($0, visibility: visibility, docKind: docKind, in: context, names: &names) }
            )
        }
    }

    private func resolveVarDeclStmt(
        name: String,
        rawType: LilaType?,
        value: LilaExpr,
        in context: ModuleStatementContext
    ) throws {
        let canon = canonicalName(for: name, visibility: .private, fileID: context.fileID, in: context.moduleID)
        hasUserItems = true
        declStrictness[canon] = context.strictness
        declAllowedWarnings[canon] = context.allowedWarnings
        let resType = try rawType.map { try resolveType($0, in: context.moduleID, openScopeID: context.openScopeID, localScopes: [], activeTypeParams: [], assocNames: []) }
        let resVal = try resolveExpr(value, in: context.moduleID, openScopeID: context.openScopeID, localScopes: [], activeTypeParams: [])
        entryGlobalStmts.append(.varDecl(name: canon, type: resType, value: resVal))
    }

    private func resolveFuncDeclStmt(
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
        in context: ModuleStatementContext
    ) throws {
        let fnContext = context.withAllowedWarnings(annotations.allowedWarnings)
        let canon = try registerNamedModuleDecl(name: name, visibility: visibility, docKind: "function", in: fnContext)
        let (resTp, fnTypeParams) = try resolveTypeParams(typeParams, in: fnContext.moduleID, openScopeID: fnContext.openScopeID, localScopes: [], outerTypeParams: [])
        let fnComptimes = Set(resTp.filter(\.isComptime).map(\.name))
        let paramLocalScopes = fnComptimes.isEmpty ? [] : [LocalScope(valueLocals: fnComptimes)]
        let resParams = try resolveParams(params, in: fnContext.moduleID, openScopeID: fnContext.openScopeID, localScopes: paramLocalScopes, activeTypeParams: fnTypeParams, assocNames: [])
        let resRet = try resolveType(returnType, in: fnContext.moduleID, openScopeID: fnContext.openScopeID, localScopes: [], activeTypeParams: fnTypeParams, assocNames: [])
        let fnParamNames = Set(params.map(\.name))
        let fnLocals = fnParamNames.union(fnComptimes)
        let resWhere: [LilaStmt]
        let resBody: [LilaStmt]
        if !whereDecls.isEmpty {
            (resWhere, resBody) = try resolveWhereModule(
                whereDecls: whereDecls,
                wherePrefix: allocateWherePrefix(forEnclosing: canon),
                enclosingDisplayName: name,
                enclosingParamNames: fnParamNames,
                enclosingComptimeNames: fnComptimes,
                enclosingTypeParamNames: fnTypeParams,
                enclosingAssocNames: [],
                enclosingBody: body,
                outerScopes: [],
                in: fnContext.moduleID,
                openScopeID: fnContext.openScopeID,
                enclosingStrictness: fnContext.strictness,
                enclosingAllowedWarnings: fnContext.allowedWarnings
            )
        } else {
            resWhere = []
            let fnScopes = [LocalScope(valueLocals: fnLocals)]
            resBody = try resolveBlockStatements(
                body,
                in: fnContext.moduleID,
                openScopeID: fnContext.openScopeID,
                localScopes: fnScopes,
                activeTypeParams: fnTypeParams,
                strictness: fnContext.strictness,
                allowedWarnings: fnContext.allowedWarnings
            )
        }
        var refs = (vars: Set<String>(), calls: Set<String>())
        LilaModuleSystem.collectExprReferences(in: resBody, into: &refs)
        LilaModuleSystem.collectExprReferences(in: resWhere, into: &refs)
        funcReferencesByCanonical[canon] = refs
        otherDeclStmts.append((canon, fnContext.isStdlib, fnContext.moduleID, fnContext.strictness, .funcDecl(visibility: visibility, annotations: annotations, isComptime: isComptime, name: canon, typeParams: resTp, params: resParams, returnType: resRet, isSingleExprBody: isSingleExprBody, body: resBody, whereDecls: resWhere)))
    }

    private func resolveStructDeclStmt(
        visibility: LilaVisibility,
        isLocal: Bool,
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        fields: [LilaStructField],
        deinitBody: [LilaStmt]?,
        in context: ModuleStatementContext
    ) throws {
        let canon = try registerNamedModuleDecl(name: name, visibility: visibility, docKind: "struct", in: context)
        let (resTp, stParams) = try resolveTypeParams(typeParams, in: context.moduleID, openScopeID: context.openScopeID, localScopes: [], outerTypeParams: [])
        let resConf = try resolveConformances(conformances, in: context.moduleID, openScopeID: context.openScopeID, localScopes: [], activeTypeParams: stParams)
        let resFields = try fields.map {
            LilaStructField(name: $0.name, type: try resolveType($0.type, in: context.moduleID, openScopeID: context.openScopeID, localScopes: [], activeTypeParams: stParams, assocNames: []))
        }
        let deinitScopes = [LocalScope(valueLocals: Set(resFields.map(\.name)))]
        let resDeinit = try deinitBody.map {
            try resolveBlockStatements(
                $0,
                in: context.moduleID,
                openScopeID: context.openScopeID,
                localScopes: deinitScopes,
                activeTypeParams: stParams,
                strictness: context.strictness,
                allowedWarnings: context.allowedWarnings
            )
        }
        let resolved = LilaStmt.structDecl(visibility: visibility, isLocal: isLocal, name: canon, typeParams: resTp, conformances: resConf, fields: resFields, deinitBody: resDeinit)
        recordNominalReferences(for: resolved)
        otherDeclStmts.append((canon, context.isStdlib, context.moduleID, context.strictness, resolved))
    }

    private func resolveUnionDeclStmt(
        visibility: LilaVisibility,
        annotations: LilaAnnotations,
        name: String,
        typeParams: [LilaTypeParam],
        conformances: [LilaTypespecRef],
        variants: [LilaUnionVariant],
        associatedTypes: [LilaAssociatedTypeBinding],
        methods: [LilaObjectMethod],
        operators: [LilaOperatorDecl],
        in context: ModuleStatementContext
    ) throws {
        let typeContext = context.withAllowedWarnings(annotations.allowedWarnings)
        let canon = try registerNamedModuleDecl(name: name, visibility: visibility, docKind: "union", in: typeContext)
        if !typeContext.isEntry && visibility == .public {
            try checkPublicMethodAndOperatorDocs(canonicalName: canon, methods: methods, operators: operators, strictness: typeContext.strictness, ownerAllowedWarnings: typeContext.allowedWarnings)
        }
        let resolvedUnion = try resolveUnionDeclBody(
            visibility: visibility,
            annotations: annotations,
            canonicalName: canon,
            typeParams: typeParams,
            conformances: conformances,
            variants: variants,
            associatedTypes: associatedTypes,
            methods: methods,
            operators: operators,
            in: typeContext.moduleID,
            openScopeID: typeContext.openScopeID,
            localScopes: [],
            outerTypeParams: [],
            strictness: typeContext.strictness,
            allowedWarnings: typeContext.allowedWarnings
        )
        recordNominalReferences(for: resolvedUnion)
        otherDeclStmts.append((canon, typeContext.isStdlib, typeContext.moduleID, typeContext.strictness, resolvedUnion))
    }

    private func resolveObjectDeclStmt(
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
        in context: ModuleStatementContext
    ) throws {
        let typeContext = context.withAllowedWarnings(annotations.allowedWarnings)
        let canon = try registerNamedModuleDecl(name: name, visibility: visibility, docKind: "object", in: typeContext)
        if !typeContext.isEntry && visibility == .public {
            for field in fields where field.visibility == .public {
                try checkMissingDoc(
                    kind: "field",
                    name: "\(canon).\(field.name)",
                    hasDoc: isNonEmptyLilaDocComment(field.docComment),
                    strictness: typeContext.strictness,
                    allowedWarnings: typeContext.allowedWarnings.union(field.allowedWarnings)
                )
            }
            if let initializer, initializer.visibility == .public {
                try checkMissingDoc(
                    kind: "initializer",
                    name: "\(canon).init",
                    hasDoc: isNonEmptyLilaDocComment(initializer.docComment),
                    strictness: typeContext.strictness,
                    allowedWarnings: typeContext.allowedWarnings.union(initializer.annotations.allowedWarnings)
                )
            }
            try checkPublicMethodAndOperatorDocs(canonicalName: canon, methods: methods, operators: operators, strictness: typeContext.strictness, ownerAllowedWarnings: typeContext.allowedWarnings)
        }
        let resolvedObj = try resolveObjectDeclBody(
            visibility: visibility, annotations: annotations, isSynchronized: isSynchronized, isIsolated: isIsolated, isLocal: isLocal, canonicalName: canon,
            displayName: name,
            typeParams: typeParams, conformances: conformances, associatedTypes: associatedTypes,
            fields: fields, initializer: initializer, deinitDecl: deinitDecl,
            methods: methods, operators: operators, whereDecls: whereDecls,
            in: typeContext.moduleID, openScopeID: typeContext.openScopeID, localScopes: [], outerTypeParams: [],
            strictness: typeContext.strictness,
            allowedWarnings: typeContext.allowedWarnings
        )
        recordNominalReferences(for: resolvedObj)
        otherDeclStmts.append((canon, typeContext.isStdlib, typeContext.moduleID, typeContext.strictness, resolvedObj))
    }

    private func resolveNewtypeDeclStmt(
        visibility: LilaVisibility,
        name: String,
        underlyingType: LilaType,
        conformances: [LilaTypespecRef],
        in context: ModuleStatementContext
    ) throws {
        let canon = try registerNamedModuleDecl(name: name, visibility: visibility, docKind: "newtype", in: context)
        let resU = try resolveType(underlyingType, in: context.moduleID, openScopeID: context.openScopeID, localScopes: [], activeTypeParams: [], assocNames: [])
        let resConf = try resolveConformances(conformances, in: context.moduleID, openScopeID: context.openScopeID, localScopes: [], activeTypeParams: [])
        otherDeclStmts.append((canon, context.isStdlib, context.moduleID, context.strictness, .newtypeDecl(visibility: visibility, name: canon, underlyingType: resU, conformances: resConf)))
    }

    private func resolveAliasDeclStmt(
        visibility: LilaVisibility,
        name: String,
        target: String,
        in context: ModuleStatementContext
    ) throws {
        let canon = try registerNamedModuleDecl(name: name, visibility: visibility, docKind: "alias", in: context)
        let resTarget = try resolveAliasTargetName(target, in: context.moduleID, openScopeID: context.openScopeID, localScopes: [])
        canonicalAliasTargets[canon] = resTarget
        otherDeclStmts.append((canon, context.isStdlib, context.moduleID, context.strictness, .aliasDecl(visibility: visibility, name: canon, target: resTarget)))
    }

    private func resolveAliasTypeDeclStmt(
        visibility: LilaVisibility,
        name: String,
        targetType: LilaType,
        in context: ModuleStatementContext
    ) throws {
        let canon = try registerNamedModuleDecl(name: name, visibility: visibility, docKind: "alias", in: context)
        let resTarget = try resolveAliasTargetType(targetType, in: context.moduleID, openScopeID: context.openScopeID, localScopes: [], activeTypeParams: [], assocNames: [])
        otherDeclStmts.append((canon, context.isStdlib, context.moduleID, context.strictness, .aliasTypeDecl(visibility: visibility, name: canon, targetType: resTarget)))
    }

    private func resolveGenericAliasDeclStmt(
        visibility: LilaVisibility,
        name: String,
        typeParams: [LilaTypeParam],
        targetType: LilaType,
        in context: ModuleStatementContext
    ) throws {
        let canon = try registerNamedModuleDecl(name: name, visibility: visibility, docKind: "alias", in: context)
        let (resTp, gaParams) = try resolveTypeParams(typeParams, in: context.moduleID, openScopeID: context.openScopeID, localScopes: [], outerTypeParams: [])
        let resTarget = try resolveAliasTargetType(targetType, in: context.moduleID, openScopeID: context.openScopeID, localScopes: [], activeTypeParams: gaParams, assocNames: [])
        otherDeclStmts.append((canon, context.isStdlib, context.moduleID, context.strictness, .genericAliasDecl(visibility: visibility, name: canon, typeParams: resTp, targetType: resTarget)))
    }

    private func resolveTypespecDeclStmt(
        visibility: LilaVisibility,
        name: String,
        isSealed: Bool,
        typeParams: [LilaTypeParam],
        permittedTypes: [String]?,
        body: LilaTypespecExpr?,
        in context: ModuleStatementContext
    ) throws {
        let canon = try registerNamedModuleDecl(name: name, visibility: visibility, docKind: "typespec", in: context)
        let (resTp, tsParams) = try resolveTypeParams(typeParams, in: context.moduleID, openScopeID: context.openScopeID, localScopes: [], outerTypeParams: [])
        let resPerm = try permittedTypes?.map { try resolvePermittedTypeName($0, in: context.moduleID, openScopeID: context.openScopeID, localScopes: []) }
        let resolvedBody = try body.map { try resolveTypespecExpr($0, in: context.moduleID, openScopeID: context.openScopeID, localScopes: [], activeTypeParams: tsParams) }
        let resBody = try resolvedBody.map {
            try materializeTypespecDefaults(
                $0,
                specCanonicalName: canon,
                specTypeParams: resTp,
                in: context,
                activeTypeParams: tsParams
            )
        }
        otherDeclStmts.append((canon, context.isStdlib, context.moduleID, context.strictness, .typespecDecl(visibility: visibility, name: canon, isSealed: isSealed, typeParams: resTp, permittedTypes: resPerm, body: resBody)))
    }

    private func materializeTypespecDefaults(
        _ expr: LilaTypespecExpr,
        specCanonicalName: String,
        specTypeParams: [LilaTypeParam],
        in context: ModuleStatementContext,
        activeTypeParams: Set<String>
    ) throws -> LilaTypespecExpr {
        switch expr {
        case .named, .callable:
            return expr
        case .intersection(let lhs, let rhs):
            return .intersection(
                try materializeTypespecDefaults(lhs, specCanonicalName: specCanonicalName, specTypeParams: specTypeParams, in: context, activeTypeParams: activeTypeParams),
                try materializeTypespecDefaults(rhs, specCanonicalName: specCanonicalName, specTypeParams: specTypeParams, in: context, activeTypeParams: activeTypeParams)
            )
        case .union(let lhs, let rhs):
            return .union(
                try materializeTypespecDefaults(lhs, specCanonicalName: specCanonicalName, specTypeParams: specTypeParams, in: context, activeTypeParams: activeTypeParams),
                try materializeTypespecDefaults(rhs, specCanonicalName: specCanonicalName, specTypeParams: specTypeParams, in: context, activeTypeParams: activeTypeParams)
            )
        case .behavioral(let members):
            var assocNames = Set<String>()
            for member in members {
                if case .associatedType(let name, _) = member { assocNames.insert(name) }
            }
            let newMembers = try members.map { member -> LilaTypespecMember in
                switch member {
                case .associatedType, .field, .staticConstant:
                    return member
                case .method(let annotations, let isMutating, let isConsuming, let name, let typeParams, let params, let returnType, let defaultImpl):
                    let updated = try materializeDefault(
                        defaultImpl,
                        annotations: annotations,
                        specCanonicalName: specCanonicalName,
                        specTypeParams: specTypeParams,
                        memberTypeParams: typeParams,
                        params: params,
                        returnType: returnType,
                        includeSelf: true,
                        isMutating: isMutating,
                        isConsuming: isConsuming,
                        memberName: name,
                        memberKind: .instance(isMutating: isMutating, isConsuming: isConsuming),
                        memberDisplay: "method '\(name)'",
                        context: context,
                        activeTypeParams: activeTypeParams,
                        assocNames: assocNames
                    )
                    return .method(annotations: annotations, isMutating: isMutating, isConsuming: isConsuming, name: name, typeParams: typeParams, params: params, returnType: returnType, defaultImpl: updated)
                case .operatorReq(let annotations, let op, let params, let returnType, let defaultImpl):
                    let updated = try materializeDefault(
                        defaultImpl,
                        annotations: annotations,
                        specCanonicalName: specCanonicalName,
                        specTypeParams: specTypeParams,
                        memberTypeParams: [],
                        params: params,
                        returnType: returnType,
                        includeSelf: false,
                        isMutating: false,
                        isConsuming: false,
                        memberName: "operator \(op.rawValue)",
                        memberKind: .operatorRequirement(op, params.count),
                        memberDisplay: "operator '\(op.rawValue)'",
                        context: context,
                        activeTypeParams: activeTypeParams,
                        assocNames: assocNames
                    )
                    return .operatorReq(annotations: annotations, op: op, params: params, returnType: returnType, defaultImpl: updated)
                case .staticMethod(let annotations, let name, let typeParams, let params, let returnType, let defaultImpl):
                    let updated = try materializeDefault(
                        defaultImpl,
                        annotations: annotations,
                        specCanonicalName: specCanonicalName,
                        specTypeParams: specTypeParams,
                        memberTypeParams: typeParams,
                        params: params,
                        returnType: returnType,
                        includeSelf: false,
                        isMutating: false,
                        isConsuming: false,
                        memberName: name,
                        memberKind: .staticMethod,
                        memberDisplay: "static function '\(name)'",
                        context: context,
                        activeTypeParams: activeTypeParams,
                        assocNames: assocNames
                    )
                    return .staticMethod(annotations: annotations, name: name, typeParams: typeParams, params: params, returnType: returnType, defaultImpl: updated)
                }
            }
            return .behavioral(members: newMembers)
        }
    }

    private func materializeDefault(
        _ defaultImpl: LilaTypespecDefaultBody?,
        annotations: LilaAnnotations,
        specCanonicalName: String,
        specTypeParams: [LilaTypeParam],
        memberTypeParams: [LilaTypeParam],
        params: [LilaParam],
        returnType: LilaType,
        includeSelf: Bool,
        isMutating: Bool,
        isConsuming: Bool,
        memberName: String,
        memberKind: CheckedDefaultMethod.Kind,
        memberDisplay: String,
        context: ModuleStatementContext,
        activeTypeParams: Set<String>,
        assocNames: Set<String>
    ) throws -> LilaTypespecDefaultBody? {
        guard let defaultImpl, defaultImpl.helperName == nil else { return defaultImpl }
        let memberComptimeNames = Set(memberTypeParams.filter(\.isComptime).map(\.name))
        var localNames = Set(params.map(\.name)).union(memberComptimeNames)
        if includeSelf { localNames.insert("self") }
        let localScope = localNames.isEmpty ? [] : [LocalScope(valueLocals: localNames)]
        var resolvedBodyActiveTypeParams = activeTypeParams
        for tp in memberTypeParams { resolvedBodyActiveTypeParams.insert(tp.name) }
        let resolvedBody = try resolveBlockStatements(
            defaultImpl.body,
            in: context.moduleID,
            openScopeID: context.openScopeID,
            localScopes: localScope,
            activeTypeParams: resolvedBodyActiveTypeParams,
            activeAssocNames: assocNames,
            strictness: context.strictness,
            allowedWarnings: context.allowedWarnings.union(annotations.allowedWarnings)
        )

        let helperName = allocateSyntheticDefaultName(
            specCanonicalName: specCanonicalName,
            display: memberDisplay
        )
        let hiddenSelf = "__LilaDefaultSelf"
        let receiverName = "__LilaDefaultReceiver"
        let selfConstraint = LilaTypespecExpr.named(
            name: specCanonicalName,
            typeArgs: specTypeParams.map { .custom($0.name) }
        )
        let selfParam = LilaTypeParam(name: hiddenSelf, constraint: selfConstraint, kind: .type, allowsLocal: !isMutating && assocNames.isEmpty)
        var helperParams: [LilaParam] = []
        if includeSelf {
            let selfType: LilaType
            if isConsuming {
                selfType = .custom(hiddenSelf)
            } else if isMutating {
                selfType = .pointer(.local(isMutable: true), .custom(hiddenSelf))
            } else {
                selfType = .custom(hiddenSelf)
            }
            helperParams.append(LilaParam(name: receiverName, type: selfType, isTake: isConsuming))
        }
        helperParams.append(contentsOf: params.map { p in
            LilaParam(
                name: p.name,
                type: p.type,
                isTake: p.isTake,
                isComptime: p.isComptime,
                isMutable: p.isMutable,
                defaultValue: p.defaultValue,
                isGenericTake: p.isGenericTake
            )
        })

        var rewriter = DefaultSelfRewriter(replacement: hiddenSelf, receiver: receiverName, associatedNames: assocNames)
        let rewrittenParams = try helperParams.map { try rewriter.rewriteParam($0) }
        let rewrittenReturn = try rewriter.rewriteType(returnType)
        let rewrittenBody = try rewriter.rewriteStmts(resolvedBody)
        let rewrittenMemberTypeParams = try memberTypeParams.map {
            try rewriter.rewriteTypeParam($0)
        }

        let helperAnnotations = helperAnnotationsForDefault(
            annotations,
            receiverName: includeSelf ? receiverName : nil,
            includeSelf: includeSelf,
            isMutating: isMutating,
            isConsuming: isConsuming,
            returnType: returnType
        )
        let helperStmt = LilaStmt.funcDecl(
            visibility: .private,
            annotations: helperAnnotations,
            isComptime: false,
            name: helperName,
            typeParams: specTypeParams + [selfParam] + rewrittenMemberTypeParams,
            params: rewrittenParams,
            returnType: rewrittenReturn,
            isSingleExprBody: defaultImpl.isSingleExprBody,
            body: rewrittenBody,
            whereDecls: []
        )
        declStrictness[helperName] = context.strictness
        declAllowedWarnings[helperName] = context.allowedWarnings.union(helperAnnotations.allowedWarnings)
        defaultHelperMetadata[helperName] = CheckedDefaultMethod(
            specCanonicalName: specCanonicalName,
            memberName: memberName,
            kind: memberKind,
            isUnannotated: !annotations.hasExplicitEffectAnnotation
        )
        var refs = (vars: Set<String>(), calls: Set<String>())
        LilaModuleSystem.collectExprReferences(in: rewrittenBody, into: &refs)
        funcReferencesByCanonical[helperName] = refs
        otherDeclStmts.append((helperName, context.isStdlib, context.moduleID, context.strictness, helperStmt))
        return LilaTypespecDefaultBody(body: [], isSingleExprBody: defaultImpl.isSingleExprBody, helperName: helperName)
    }

    private func helperAnnotationsForDefault(
        _ annotations: LilaAnnotations,
        receiverName: String?,
        includeSelf: Bool,
        isMutating: Bool,
        isConsuming: Bool,
        returnType: LilaType
    ) -> LilaAnnotations {
        var lifetime: [LilaLifetimeSource]? = annotations.lifetime
        if let receiverName {
            if let current = lifetime {
                lifetime = current.map { source in
                    guard source.paramName == "self" else { return source }
                    return LilaLifetimeSource(
                        isMutable: source.isMutable,
                        isCopy: source.isCopy,
                        isImmortal: source.isImmortal,
                        paramName: receiverName
                    )
                }
            } else if !isConsuming && containsLocalBorrow(returnType) {
                lifetime = [LilaLifetimeSource(isMutable: isMutating, paramName: receiverName)]
            }
        }
        let hiddenWarnings = LilaAllowedWarnings([.missingEffects, .missingDocumentation, .broadEffects])
        let mergedAllowed = annotations.allowedWarnings.union(hiddenWarnings)
        guard lifetime != annotations.lifetime || mergedAllowed != annotations.allowedWarnings else { return annotations }
        return LilaAnnotations(
            sideEffects: annotations.sideEffects,
            rawSideEffectTokens: annotations.rawSideEffectTokens,
            forbiddenSideEffectTokens: annotations.forbiddenSideEffectTokens,
            duplicateTierTokens: annotations.duplicateTierTokens,
            adaptsEffects: annotations.adaptsEffects,
            adaptsCount: annotations.adaptsCount,
            lifetime: lifetime,
            rawNames: annotations.rawNames,
            allowedWarnings: mergedAllowed
        )
    }

    private func containsLocalBorrow(_ type: LilaType) -> Bool {
        switch type {
        case .pointer(.local, _):
            return true
        case .tuple(let elems):
            return elems.contains(where: containsLocalBorrow)
        case .generic(_, let args):
            return args.contains(where: containsLocalBorrow)
        case .pointer(_, let inner), .localComposite(let inner):
            return containsLocalBorrow(inner)
        default:
            return false
        }
    }

    private func allocateSyntheticDefaultName(specCanonicalName: String, display: String) -> String {
        nextSyntheticDefaultID += 1
        let base = specCanonicalName.replacingOccurrences(of: ".", with: "_")
        return "__LilaTypespecDefault_\(base)_\(nextSyntheticDefaultID)"
    }

    private func emitUnusedOpenDiagnostics() throws {
        for entry in openTracker.entries where !entry.isUsed {
            switch entry.strictness {
            case .easy:
                break
            case .moderate:
                if !entry.allowedWarnings.contains(.unusedOpen) {
                    warnings.append(LilaCompileWarning(message: "[unusedOpen] unused '\(entry.description)'"))
                }
            case .laborious:
                throw LilaCompileError.strictnessUnusedOpen(description: entry.description)
            }
        }
    }

    /// Drops stdlib declarations unreachable from user code and retained stdlib declarations.
    /// Stdlib comptime blocks have no canonical name and stay when any declaration in their
    /// owning module is reachable.
    private func pruneUnreachableStdlibDeclarations() -> PrunedModuleDeclarations? {
        var reachableNames = Set<String>()
        var reachableModules = Set<ModuleID>()
        var userWorklist: [LilaStmt] = entryGlobalStmts
        for item in moduleConstStmts where !item.isStdlib {
            userWorklist.append(item.stmt)
        }
        for item in otherDeclStmts where !item.isStdlib {
            userWorklist.append(item.stmt)
        }

        // Formatting/display helpers are synthesized by the type checker and
        // never appear as source references, so seed them as roots explicitly.
        let formatRoots = LilaStdlibNames.formatRuntimeRoots

        if let metadata = stdlibResolutionSnapshot?.derivedMetadata {
            // Walk user statements as usual, but traverse stdlib declarations via
            // their precomputed reference sets instead of re-walking stdlib ASTs.
            let declarations = metadata.declarationsByCanonical
            var pendingNames: [String] = formatRoots
            pendingNames.reserveCapacity(128 + formatRoots.count)
            for current in userWorklist {
                var refs = Set<String>()
                LilaModuleSystem.collectCanonicalRefs(in: current, into: &refs)
                pendingNames.append(contentsOf: refs)
            }
            var cursor = 0
            while cursor < pendingNames.count {
                let name = pendingNames[cursor]
                cursor += 1
                guard reachableNames.insert(name).inserted else { continue }
                guard let info = declarations[name] else { continue }
                reachableModules.insert(info.moduleID)
                pendingNames.append(contentsOf: info.refs)
            }
        } else {
            var stdlibDeclMap: [String: (moduleID: ModuleID, refs: Set<String>)] = [:]
            for item in moduleConstStmts where item.isStdlib {
                var refs = Set<String>()
                LilaModuleSystem.collectCanonicalRefs(in: item.stmt, into: &refs)
                stdlibDeclMap[item.canonicalName] = (tree.declVisibilityMap[item.canonicalName]?.ownerModule ?? 0, refs)
            }
            for item in otherDeclStmts where item.isStdlib {
                if let canon = item.canonicalName {
                    var refs = Set<String>()
                    LilaModuleSystem.collectCanonicalRefs(in: item.stmt, into: &refs)
                    stdlibDeclMap[canon] = (item.moduleID, refs)
                }
            }
            var pendingNames: [String] = formatRoots
            for current in userWorklist {
                var refs = Set<String>()
                LilaModuleSystem.collectCanonicalRefs(in: current, into: &refs)
                pendingNames.append(contentsOf: refs)
            }
            var cursor = 0
            while cursor < pendingNames.count {
                let name = pendingNames[cursor]
                cursor += 1
                guard reachableNames.insert(name).inserted else { continue }
                guard let found = stdlibDeclMap[name] else { continue }
                reachableModules.insert(found.moduleID)
                pendingNames.append(contentsOf: found.refs)
            }
        }

        if !reachableModules.isDisjoint(with: deferredComptimeModules) {
            return nil
        }

        let constStmts: [(canonicalName: String, stmt: LilaStmt)] = moduleConstStmts
            .filter { !$0.isStdlib || reachableNames.contains($0.canonicalName) }
            .map { ($0.canonicalName, $0.stmt) }
        let otherEntries = otherDeclStmts.filter { item in
            if !item.isStdlib {
                return true
            }
            if let canon = item.canonicalName {
                return reachableNames.contains(canon)
            }
            return reachableModules.contains(item.moduleID)
        }
        return PrunedModuleDeclarations(constStmts: constStmts, otherEntries: otherEntries)
    }

    private func adjustDefaultHelperLocality(
        _ entries: [(canonicalName: String?, isStdlib: Bool, moduleID: ModuleID, strictness: LilaStrictnessLevel, stmt: LilaStmt)]
    ) -> [(canonicalName: String?, isStdlib: Bool, moduleID: ModuleID, strictness: LilaStrictnessLevel, stmt: LilaStmt)] {
        var bodies: [String: LilaTypespecExpr] = [:]
        for item in entries {
            if case .typespecDecl(_, let name, _, _, _, let body) = item.stmt, let body {
                bodies[name] = body
            }
        }
        func impliesEscapable(_ expr: LilaTypespecExpr, visited: Set<String>) -> Bool {
            switch expr {
            case .named(let name, _):
                if ["Escapable", "Frozen", "Number", "SignedInt", "UnsignedInt", "Integer", "FloatingPoint"].contains(name) {
                    return true
                }
                guard !visited.contains(name), let body = bodies[name] else { return false }
                var next = visited
                next.insert(name)
                return impliesEscapable(body, visited: next)
            case .callable:
                return false
            case .behavioral:
                return false
            case .intersection(let l, let r):
                return impliesEscapable(l, visited: visited) || impliesEscapable(r, visited: visited)
            case .union(let l, let r):
                return impliesEscapable(l, visited: visited) && impliesEscapable(r, visited: visited)
            }
        }
        return entries.map { item in
            guard case .funcDecl(let visibility, let annotations, let isComptime, let name, let typeParams, let params, let ret, let isSingle, let body, let whereDecls) = item.stmt,
                  let meta = defaultHelperMetadata[name],
                  let specBody = bodies[meta.specCanonicalName],
                  let selfIdx = typeParams.firstIndex(where: { $0.name == "__LilaDefaultSelf" }) else {
                return item
            }
            let shouldAllowLocal = typeParams[selfIdx].allowsLocal && !impliesEscapable(specBody, visited: [])
            if typeParams[selfIdx].allowsLocal == shouldAllowLocal { return item }
            var newTPs = typeParams
            newTPs[selfIdx] = LilaTypeParam(
                name: typeParams[selfIdx].name,
                constraint: typeParams[selfIdx].constraint,
                kind: typeParams[selfIdx].kind,
                allowsLocal: shouldAllowLocal
            )
            let updated = LilaStmt.funcDecl(
                visibility: visibility,
                annotations: annotations,
                isComptime: isComptime,
                name: name,
                typeParams: newTPs,
                params: params,
                returnType: ret,
                isSingleExprBody: isSingle,
                body: body,
                whereDecls: whereDecls
            )
            return (item.canonicalName, item.isStdlib, item.moduleID, item.strictness, updated)
        }
    }

    func finalize(onlyNewEntryItemsFrom entryStartIndex: Int?) throws -> ResolvedProgram {
        if let entryStartIndex {
            if let entryID = tree.entryModuleID {
                try resolveModule(entryID, startItemIndex: entryStartIndex)
            }
        } else {
            // Resolve all top-level named modules in deterministic order, then the entry module.
            // When a frozen stdlib resolution snapshot is present, insert its entries at
            // the sorted position of the stdlib top-level module and skip re-resolving it.
            let snapshot = stdlibResolutionSnapshot
            var appliedStdlibSnapshot = false
            for (_, topID) in tree.nodes[tree.rootID].childModules.sorted(by: { $0.key < $1.key }) {
                if let snapshot, !appliedStdlibSnapshot,
                   snapshot.stdlibTopModuleIDs.contains(topID) {
                    appendStdlibSnapshotEntries(snapshot)
                    appliedStdlibSnapshot = true
                    continue
                }
                try resolveModule(topID)
            }
            if let entryID = tree.entryModuleID {
                try resolveModule(entryID)
            }
        }

        var activeDeferredComptimeCF = hasUserDeferredComptimeControlFlow

        // Prune unreachable stdlib declarations when compiling a user program (not standalone stdlib check or REPL).
        var finalConstStmts: [(canonicalName: String, stmt: LilaStmt)] = moduleConstStmts.map { ($0.canonicalName, $0.stmt) }
        var finalOtherEntries = otherDeclStmts

        if !isInteractiveRoot && entryStartIndex == nil && hasUserItems && !hasUserDeferredComptimeControlFlow {
            if let pruned = LilaPerformanceProfiler.shared.measure(.resolvePrune, {
                pruneUnreachableStdlibDeclarations()
            }) {
                finalConstStmts = pruned.constStmts
                finalOtherEntries = pruned.otherEntries
            } else {
                activeDeferredComptimeCF = true
            }
        }

        if !activeDeferredComptimeCF {
            try emitUnusedOpenDiagnostics()
        }

        finalOtherEntries = adjustDefaultHelperLocality(finalOtherEntries)

        var finalOtherStmts: [LilaStmt] = []
        var comptimeBlockStrictness: [Int: LilaStrictnessLevel] = [:]
        finalOtherStmts.reserveCapacity(finalOtherEntries.count)
        for (idx, item) in finalOtherEntries.enumerated() {
            finalOtherStmts.append(item.stmt)
            if case .comptimeBlock = item.stmt {
                comptimeBlockStrictness[idx] = item.strictness
            }
        }

        // Topologically sort module-level `let` constants and detect cycles.
        let sortedModuleConsts = try LilaPerformanceProfiler.shared.measure(.resolveSort) {
            try LilaModuleSystem.sortModuleConstants(
                finalConstStmts,
                funcReferencesByCanonical: funcReferencesByCanonical,
                nominalReferencesByCanonical: nominalReferencesByCanonical
            )
        }

        let symbolIndex = LilaPerformanceProfiler.shared.measure(.resolveSymbolIndex) {
            ProgramSymbolIndex(
                tree: tree,
                stdlibBase: stdlibResolutionSnapshot?.derivedMetadata.symbolIndex
            )
        }

        return ResolvedProgram(
            moduleConstStmts: sortedModuleConsts,
            entryGlobalStmts: entryGlobalStmts,
            otherDeclStmts: finalOtherStmts,
            moduleTree: tree,
            symbolIndex: symbolIndex,
            canonicalAliasTargets: canonicalAliasTargets,
            stdlibCanonicalNames: stdlibCanonicalNames,
            warnings: warnings,
            declStrictness: declStrictness,
            declAllowedWarnings: declAllowedWarnings,
            entryStrictness: entryStrictness,
            comptimeBlockStrictness: comptimeBlockStrictness,
            deferredResolutionContexts: deferredResolutionContexts,
            nextDeferredContextID: nextDeferredContextID,
            deferredOpenTracker: activeDeferredComptimeCF ? openTracker : nil
        )
    }
}

extension LilaModuleSystem {
    // MARK: - Pass 2: Resolution, Lowering & Constant Topological Sort

    public static func resolveAndFlatten(
        tree: inout LilaModuleTree,
        isInteractiveRoot: Bool = false,
        onlyNewEntryItemsFrom entryStartIndex: Int? = nil,
        newSubmoduleStartID: Int? = nil
    ) throws -> ResolvedProgram {
        let context = ModuleResolutionContext(
            tree: tree,
            isInteractiveRoot: isInteractiveRoot,
            onlyNewEntryItemsFrom: entryStartIndex,
            newSubmoduleStartID: newSubmoduleStartID
        )
        do {
            return try context.finalize(
                onlyNewEntryItemsFrom: entryStartIndex
            )
        } catch let error as LilaCompileError {
            if error.span == nil,
               let span = resolveParserDiagnosticSpan(for: error, in: tree) {
                throw error.withSpan(span)
            }
            throw error
        }
    }

    static func resolveAndFlatten(
        tree: inout LilaModuleTree,
        isInteractiveRoot: Bool,
        onlyNewEntryItemsFrom entryStartIndex: Int?,
        newSubmoduleStartID: Int?,
        stdlibResolutionSnapshot: LilaStdlibResolutionSnapshot?
    ) throws -> ResolvedProgram {
        let usableSnapshot = stdlibResolutionSnapshot.flatMap { $0.matches(tree: tree) ? $0 : nil }
        let context = ModuleResolutionContext(
            tree: tree,
            isInteractiveRoot: isInteractiveRoot,
            onlyNewEntryItemsFrom: entryStartIndex,
            newSubmoduleStartID: newSubmoduleStartID,
            stdlibResolutionSnapshot: usableSnapshot
        )
        do {
            return try context.finalize(
                onlyNewEntryItemsFrom: entryStartIndex
            )
        } catch let error as LilaCompileError {
            if error.span == nil,
               let span = resolveParserDiagnosticSpan(for: error, in: tree) {
                throw error.withSpan(span)
            }
            throw error
        }
    }
}


/// Rewrites `Self` types and type-qualified `Self` references inside a synthesized
/// typespec default helper so the body can be checked against an abstract type
/// parameter constrained by the declaring typespec.
private struct DefaultSelfRewriter: LilaASTRewriter {
    let replacement: String
    let receiver: String
    let associatedNames: Set<String>

    mutating func rewriteType(_ type: LilaType) throws -> LilaType {
        try rewriteSelfType(type)
    }

    private func rewriteSelfType(_ type: LilaType) throws -> LilaType {
        if type == .selfType { return .custom(replacement) }
        if case .custom(let name) = type, associatedNames.contains(name) {
            return .associated(base: .custom(replacement), member: name)
        }
        return try type.mapChildren { try rewriteSelfType($0) }
    }

    mutating func rewriteExpr(_ expr: LilaExpr) throws -> LilaExpr {
        switch expr {
        case .selfRef:
            return .variable(receiver)
        case .variable("Self"):
            return .variable(replacement)
        case .call("Self", let args):
            return try LilaExpr.call(name: replacement, args: args).mapChildren(&self)
        case .genericCall("Self", let typeArgs, let args):
            return try LilaExpr.genericCall(name: replacement, typeArgs: typeArgs, args: args).mapChildren(&self)
        case .genericCall(let name, let typeArgs, let args) where name.hasPrefix("Self."):
            let member = String(name.dropFirst("Self.".count))
            return try LilaExpr.genericMethodCall(
                target: .variable(replacement),
                method: member,
                typeArgs: typeArgs,
                args: args
            ).mapChildren(&self)
        case .qualifiedVariant("Self", let typeArgs, let variant, let args):
            return try LilaExpr.qualifiedVariant(typeName: replacement, typeArgs: typeArgs, variant: variant, args: args).mapChildren(&self)
        case .qualifiedGenericCall("Self", let typeArgs, let method, let methodTypeArgs, let args):
            return try LilaExpr.qualifiedGenericCall(typeName: replacement, typeArgs: typeArgs, method: method, methodTypeArgs: methodTypeArgs, args: args).mapChildren(&self)
        default:
            return try expr.mapChildren(&self)
        }
    }
}
