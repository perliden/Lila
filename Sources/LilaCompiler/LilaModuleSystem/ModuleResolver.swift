// ModuleResolver.swift
//
// Pass 2 of module compilation: `ModuleResolutionContext` orchestration,
// module-level declaration rewriting, reachability pruning, and `ResolvedProgram` assembly.
// Type, expression, statement, `where`/decl, and reachability/sort helpers live in
// companion `Module*Resolution.swift` and `ModuleReachabilityAndSort.swift` files.

import Foundation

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
    var funcReferencesByCanonical: [String: (vars: Set<String>, calls: Set<String>)] = [:]
    var warnings: [LilaCompileWarning]
    var usedWherePrefixes: Set<String> = []
    var hasUserItems = false
    var declStrictness: [String: LilaStrictnessLevel] = [:]
    let entryStrictness: LilaStrictnessLevel
    let openTracker = OpenUsageTracker()

    init(
        tree: LilaModuleTree,
        isInteractiveRoot: Bool,
        onlyNewEntryItemsFrom entryStartIndex: Int?,
        newSubmoduleStartID: Int?
    ) {
        self.tree = tree
        self.isInteractiveRoot = isInteractiveRoot
        self.warnings = (entryStartIndex == nil) ? tree.buildWarnings : []
        self.entryStrictness = tree.entryOpenScopeID.map { tree.openScopes[$0].strictness } ?? .easy

        for scope in tree.openScopes {
            if let minSub = newSubmoduleStartID {
                if tree.nodes[scope.moduleID].isEntry || scope.moduleID < minSub {
                    continue
                }
            }
            let skipInteractiveEntry = isInteractiveRoot && tree.nodes[scope.moduleID].isEntry
            openTracker.registerModuleScope(scope, isInteractiveEntry: skipInteractiveEntry)
        }
    }

    func checkMissingDoc(
        kind: String,
        name: String,
        hasDoc: Bool,
        strictness: LilaStrictnessLevel,
        span: SourceSpan? = nil
    ) throws {
        guard !hasDoc else { return }
        switch strictness {
        case .easy:
            break
        case .moderate:
            warnings.append(LilaCompileWarning(message: "[missingDocumentation] public \(kind) '\(name)' is missing documentation", span: span))
        case .laborious:
            throw LilaCompileError.strictnessMissingDocumentation(kind: kind, name: name)
        }
    }

    func applyOpenToLocalScope(
        isPublic: Bool,
        path: [String],
        kind: LilaOpenKind,
        in moduleID: ModuleID,
        viewerFileID: FileID?,
        strictness: LilaStrictnessLevel,
        into localScope: inout LocalScope
    ) throws {
        if isPublic {
            throw LilaCompileError.publicOpenNotAllowedInScope
        }
        let targetID = try LilaModuleSystem.resolveOpenPath(path, from: moduleID, viewerFileID: viewerFileID, in: tree)
        let tagIDs = openTracker.registerDirective(path: path, kind: kind, strictness: strictness)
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

    func canonicalName(for simpleName: String, visibility: LilaVisibility, fileID: FileID?, in moduleID: ModuleID) -> String {
        tree.nodes[moduleID].canonicalMemberName(simpleName, visibility: visibility, fileID: fileID)
    }

    func recordDeclCanon(_ canon: String, isStdlib: Bool) {
        if isStdlib {
            stdlibCanonicalNames.insert(canon)
        } else {
            hasUserItems = true
        }
    }

    func resolveModule(_ moduleID: ModuleID, startItemIndex: Int = 0) throws {
        let node = tree.nodes[moduleID]
        let modIsStdlib = node.isStdlib
        if startItemIndex == 0 && node.hasInlineDeclaration && node.visibility == .public {
            try checkMissingDoc(
                kind: "module",
                name: node.canonicalPrefix,
                hasDoc: node.hasDocComment,
                strictness: node.strictness ?? .easy
            )
        }
        for item in node.childDeclOrder.dropFirst(startItemIndex) {
            switch item {
            case .submodule(let childID):
                try resolveModule(childID)

            case .statement(let stmt, let stmtOpenScopeID):
                let stmtFileID = tree.openScopes[stmtOpenScopeID].fileID
                let stmtStrictness = tree.openScopes[stmtOpenScopeID].strictness
                func checkPublicDeclDoc(_ name: String, vis: LilaVisibility, kind: String, canon: String) throws {
                    guard !node.isEntry, vis == .public else { return }
                    let hasDoc = node.declarations[name]?.hasDocComment ?? false
                    try checkMissingDoc(
                        kind: kind,
                        name: canon,
                        hasDoc: hasDoc,
                        strictness: stmtStrictness,
                        span: tree.declSpans[canon]
                    )
                }
                switch stmt {
                case .letDecl(let vis, let name, let rawType, let val):
                    let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                    recordDeclCanon(canon, isStdlib: modIsStdlib)
                    declStrictness[canon] = stmtStrictness
                    try checkPublicDeclDoc(name, vis: vis, kind: "constant", canon: canon)
                    let resType = try rawType.map { try resolveType($0, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [], assocNames: []) }
                    let resVal = try resolveExpr(val, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [])
                    if node.isEntry {
                        entryGlobalStmts.append(.letDecl(visibility: vis, name: canon, type: resType, value: resVal))
                    } else {
                        let wrappedVal: LilaExpr
                        if case .comptimeExpr = resVal {
                            wrappedVal = resVal
                        } else {
                            wrappedVal = .comptimeExpr(resVal)
                        }
                        moduleConstStmts.append((canon, modIsStdlib, .letDecl(visibility: vis, name: canon, type: resType, value: wrappedVal)))
                    }

                case .varDecl(let name, let rawType, let val):
                    let canon = canonicalName(for: name, visibility: .private, fileID: stmtFileID, in: moduleID)
                    hasUserItems = true
                    declStrictness[canon] = stmtStrictness
                    let resType = try rawType.map { try resolveType($0, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [], assocNames: []) }
                    let resVal = try resolveExpr(val, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [])
                    entryGlobalStmts.append(.varDecl(name: canon, type: resType, value: resVal))

                case .funcDecl(let vis, let ann, let isCt, let name, let tp, let params, let ret, let isSingleExprBody, let body, let whereDecls):
                    let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                    recordDeclCanon(canon, isStdlib: modIsStdlib)
                    declStrictness[canon] = stmtStrictness
                    try checkPublicDeclDoc(name, vis: vis, kind: "function", canon: canon)
                    let (resTp, fnTypeParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], outerTypeParams: [])
                    let resParams = try resolveParams(params, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: fnTypeParams, assocNames: [])
                    let resRet = try resolveType(ret, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: fnTypeParams, assocNames: [])
                    let fnComptimes = Set(resTp.filter(\.isComptime).map(\.name))
                    let fnLocals = Set(params.map(\.name)).union(fnComptimes)
                    let resWhere: [LilaStmt]
                    let resBody: [LilaStmt]
                    if !whereDecls.isEmpty {
                        (resWhere, resBody) = try resolveWhereModule(
                            whereDecls: whereDecls,
                            wherePrefix: allocateWherePrefix(forEnclosing: canon),
                            enclosingDisplayName: name,
                            enclosingParamNames: Set(params.map(\.name)),
                            enclosingComptimeNames: fnComptimes,
                            enclosingTypeParamNames: fnTypeParams,
                            enclosingAssocNames: [],
                            enclosingBody: body,
                            outerScopes: [],
                            in: moduleID,
                            openScopeID: stmtOpenScopeID,
                            enclosingStrictness: stmtStrictness
                        )
                    } else {
                        resWhere = []
                        let fnScopes = [LocalScope(valueLocals: fnLocals)]
                        resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: fnScopes, activeTypeParams: fnTypeParams, strictness: stmtStrictness)
                    }
                    var refs = (vars: Set<String>(), calls: Set<String>())
                    LilaModuleSystem.collectExprReferences(in: resBody, into: &refs)
                    LilaModuleSystem.collectExprReferences(in: resWhere, into: &refs)
                    funcReferencesByCanonical[canon] = refs
                    otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, .funcDecl(visibility: vis, annotations: ann, isComptime: isCt, name: canon, typeParams: resTp, params: resParams, returnType: resRet, isSingleExprBody: isSingleExprBody, body: resBody, whereDecls: resWhere)))

                case .structDecl(let vis, let isLocal, let name, let tp, let conf, let fields, let deinitBody):
                    let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                    recordDeclCanon(canon, isStdlib: modIsStdlib)
                    declStrictness[canon] = stmtStrictness
                    try checkPublicDeclDoc(name, vis: vis, kind: "struct", canon: canon)
                    let (resTp, stParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], outerTypeParams: [])
                    let resConf = try resolveConformances(conf, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: stParams)
                    let resFields = try fields.map {
                        LilaStructField(name: $0.name, type: try resolveType($0.type, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: stParams, assocNames: []))
                    }
                    let deinitScopes = [LocalScope(valueLocals: Set(resFields.map(\.name)))]
                    let resDeinit = try deinitBody.map {
                        try resolveBlockStatements($0, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: deinitScopes, activeTypeParams: stParams, strictness: stmtStrictness)
                    }
                    otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, .structDecl(visibility: vis, isLocal: isLocal, name: canon, typeParams: resTp, conformances: resConf, fields: resFields, deinitBody: resDeinit)))

                case .unionDecl(let vis, let ann, let name, let tp, let conf, let variants, let assoc, let methods, let ops):
                    let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                    recordDeclCanon(canon, isStdlib: modIsStdlib)
                    declStrictness[canon] = stmtStrictness
                    try checkPublicDeclDoc(name, vis: vis, kind: "union", canon: canon)
                    if !node.isEntry && vis == .public {
                        for method in methods where method.visibility == .public {
                            try checkMissingDoc(kind: "method", name: "\(canon).\(method.name)", hasDoc: isNonEmptyLilaDocComment(method.docComment), strictness: stmtStrictness)
                        }
                        for op in ops where op.visibility == .public {
                            try checkMissingDoc(kind: "operator", name: "\(canon).operator \(op.op.rawValue)", hasDoc: isNonEmptyLilaDocComment(op.docComment), strictness: stmtStrictness)
                        }
                    }
                    let resolvedUnion = try resolveUnionDeclBody(
                        visibility: vis,
                        annotations: ann,
                        canonicalName: canon,
                        typeParams: tp,
                        conformances: conf,
                        variants: variants,
                        associatedTypes: assoc,
                        methods: methods,
                        operators: ops,
                        in: moduleID,
                        openScopeID: stmtOpenScopeID,
                        localScopes: [],
                        outerTypeParams: [],
                        strictness: stmtStrictness
                    )
                    otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, resolvedUnion))

                case .objectDecl(let vis, let ann, let isSync, let isIso, let isLocal, let name, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops, let whereDecls):
                    let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                    recordDeclCanon(canon, isStdlib: modIsStdlib)
                    declStrictness[canon] = stmtStrictness
                    try checkPublicDeclDoc(name, vis: vis, kind: "object", canon: canon)
                    if !node.isEntry && vis == .public {
                        for field in fields where field.visibility == .public {
                            try checkMissingDoc(kind: "field", name: "\(canon).\(field.name)", hasDoc: isNonEmptyLilaDocComment(field.docComment), strictness: stmtStrictness)
                        }
                        if let initDecl, initDecl.visibility == .public {
                            try checkMissingDoc(kind: "initializer", name: "\(canon).init", hasDoc: isNonEmptyLilaDocComment(initDecl.docComment), strictness: stmtStrictness)
                        }
                        for method in methods where method.visibility == .public {
                            try checkMissingDoc(kind: "method", name: "\(canon).\(method.name)", hasDoc: isNonEmptyLilaDocComment(method.docComment), strictness: stmtStrictness)
                        }
                        for op in ops where op.visibility == .public {
                            try checkMissingDoc(kind: "operator", name: "\(canon).operator \(op.op.rawValue)", hasDoc: isNonEmptyLilaDocComment(op.docComment), strictness: stmtStrictness)
                        }
                    }
                    let resolvedObj = try resolveObjectDeclBody(
                        visibility: vis, annotations: ann, isSynchronized: isSync, isIsolated: isIso, isLocal: isLocal, canonicalName: canon,
                        displayName: name,
                        typeParams: tp, conformances: conf, associatedTypes: assoc,
                        fields: fields, initializer: initDecl, deinitDecl: deinitDecl,
                        methods: methods, operators: ops, whereDecls: whereDecls,
                        in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], outerTypeParams: [],
                        strictness: stmtStrictness
                    )
                    otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, resolvedObj))

                case .newtypeDecl(let vis, let name, let underlying, let conf):
                    let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                    recordDeclCanon(canon, isStdlib: modIsStdlib)
                    declStrictness[canon] = stmtStrictness
                    try checkPublicDeclDoc(name, vis: vis, kind: "newtype", canon: canon)
                    let resU = try resolveType(underlying, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [], assocNames: [])
                    let resConf = try resolveConformances(conf, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [])
                    otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, .newtypeDecl(visibility: vis, name: canon, underlyingType: resU, conformances: resConf)))

                case .aliasDecl(let vis, let name, let target):
                    let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                    recordDeclCanon(canon, isStdlib: modIsStdlib)
                    declStrictness[canon] = stmtStrictness
                    try checkPublicDeclDoc(name, vis: vis, kind: "alias", canon: canon)
                    let resTarget = try resolveAliasTargetName(target, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [])
                    canonicalAliasTargets[canon] = resTarget
                    otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, .aliasDecl(visibility: vis, name: canon, target: resTarget)))

                case .aliasTypeDecl(let vis, let name, let targetType):
                    let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                    recordDeclCanon(canon, isStdlib: modIsStdlib)
                    declStrictness[canon] = stmtStrictness
                    try checkPublicDeclDoc(name, vis: vis, kind: "alias", canon: canon)
                    let resTarget = try resolveAliasTargetType(targetType, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [], assocNames: [])
                    otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, .aliasTypeDecl(visibility: vis, name: canon, targetType: resTarget)))

                case .genericAliasDecl(let vis, let name, let tp, let targetType):
                    let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                    recordDeclCanon(canon, isStdlib: modIsStdlib)
                    declStrictness[canon] = stmtStrictness
                    try checkPublicDeclDoc(name, vis: vis, kind: "alias", canon: canon)
                    let (resTp, gaParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], outerTypeParams: [])
                    let resTarget = try resolveAliasTargetType(targetType, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: gaParams, assocNames: [])
                    otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, .genericAliasDecl(visibility: vis, name: canon, typeParams: resTp, targetType: resTarget)))

                case .typespecDecl(let vis, let name, let isSealed, let tp, let permitted, let body):
                    let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                    recordDeclCanon(canon, isStdlib: modIsStdlib)
                    declStrictness[canon] = stmtStrictness
                    try checkPublicDeclDoc(name, vis: vis, kind: "typespec", canon: canon)
                    let (resTp, tsParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], outerTypeParams: [])
                    let resPerm = try permitted?.map { try resolvePermittedTypeName($0, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: []) }
                    let resBody = try body.map { try resolveTypespecExpr($0, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: tsParams) }
                    otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, .typespecDecl(visibility: vis, name: canon, isSealed: isSealed, typeParams: resTp, permittedTypes: resPerm, body: resBody)))

                case .comptimeBlock(let body):
                    if !modIsStdlib { hasUserItems = true }
                    let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [], strictness: stmtStrictness)
                    otherDeclStmts.append((nil, modIsStdlib, moduleID, stmtStrictness, .comptimeBlock(resBody)))

                default:
                    if isInteractiveRoot && node.isEntry {
                        hasUserItems = true
                        let resolved = try resolveBlockStatements([stmt], in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [], strictness: stmtStrictness)
                        for s in resolved {
                            otherDeclStmts.append((nil, false, moduleID, stmtStrictness, s))
                        }
                    }
                }
            }
        }
    }

    func finalize(
        onlyNewEntryItemsFrom entryStartIndex: Int?,
        newSubmoduleStartID: Int?
    ) throws -> ResolvedProgram {
        if let entryStartIndex {
            _ = newSubmoduleStartID
            if let entryID = tree.entryModuleID {
                try resolveModule(entryID, startItemIndex: entryStartIndex)
            }
        } else {
            // Resolve all top-level named modules in deterministic order, then the entry module.
            for topName in tree.nodes[tree.rootID].childModules.keys.sorted() {
                if let topID = tree.nodes[tree.rootID].childModules[topName] {
                    try resolveModule(topID)
                }
            }
            if let entryID = tree.entryModuleID {
                try resolveModule(entryID)
            }
        }

        for entry in openTracker.entries where !entry.isUsed {
            switch entry.strictness {
            case .easy:
                break
            case .moderate:
                warnings.append(LilaCompileWarning(message: "[unusedOpen] unused '\(entry.description)'"))
            case .laborious:
                throw LilaCompileError.strictnessUnusedOpen(description: entry.description)
            }
        }

        // Prune unreachable stdlib declarations when compiling a user program (not standalone stdlib check or REPL).
        var finalConstStmts = moduleConstStmts.map { ($0.canonicalName, $0.stmt) }
        var finalOtherEntries = otherDeclStmts

        if !isInteractiveRoot && entryStartIndex == nil && hasUserItems {
            var stdlibDeclMap: [String: (moduleID: ModuleID, stmt: LilaStmt)] = [:]
            for item in moduleConstStmts where item.isStdlib {
                stdlibDeclMap[item.canonicalName] = (tree.declVisibilityMap[item.canonicalName]?.ownerModule ?? 0, item.stmt)
            }
            for item in otherDeclStmts where item.isStdlib {
                if let canon = item.canonicalName {
                    stdlibDeclMap[canon] = (item.moduleID, item.stmt)
                }
            }

            var reachableNames = Set<String>()
            var reachableModules = Set<ModuleID>()
            var worklist: [LilaStmt] = entryGlobalStmts
            for item in moduleConstStmts where !item.isStdlib {
                worklist.append(item.stmt)
            }
            for item in otherDeclStmts where !item.isStdlib {
                worklist.append(item.stmt)
            }

            var cursor = 0
            while cursor < worklist.count {
                let current = worklist[cursor]
                cursor += 1
                var refs = Set<String>()
                LilaModuleSystem.collectCanonicalRefs(in: current, into: &refs)
                for name in refs {
                    if reachableNames.insert(name).inserted {
                        if let found = stdlibDeclMap[name] {
                            reachableModules.insert(found.moduleID)
                            worklist.append(found.stmt)
                        }
                    }
                }
            }

            finalConstStmts = moduleConstStmts.compactMap { item in
                if !item.isStdlib || reachableNames.contains(item.canonicalName) {
                    return (item.canonicalName, item.stmt)
                }
                return nil
            }
            finalOtherEntries = otherDeclStmts.filter { item in
                if !item.isStdlib {
                    return true
                }
                if let canon = item.canonicalName {
                    return reachableNames.contains(canon)
                }
                return reachableModules.contains(item.moduleID)
            }
        }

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
        let sortedModuleConsts = try LilaModuleSystem.sortModuleConstants(
            finalConstStmts,
            funcReferencesByCanonical: funcReferencesByCanonical
        )

        let symbolIndex = ProgramSymbolIndex(
            tree: tree,
            stdlibCanonicalNames: stdlibCanonicalNames,
            canonicalAliasTargets: canonicalAliasTargets
        )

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
            entryStrictness: entryStrictness,
            comptimeBlockStrictness: comptimeBlockStrictness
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
        return try context.finalize(
            onlyNewEntryItemsFrom: entryStartIndex,
            newSubmoduleStartID: newSubmoduleStartID
        )
    }
}
