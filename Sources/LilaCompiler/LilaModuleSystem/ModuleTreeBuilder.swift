// ModuleTreeBuilder.swift
//
// Pass 1 of module compilation: building the logical module tree, resolving
// `open` directives and re-exports, and lexical/opened symbol lookup.

import Foundation

extension LilaModuleSystem {
    // MARK: - Pass 1: Module Tree Construction

    static func checkDirectoryModuleAlignment(
        moduleFiles: [(file: LilaParsedFile, visibility: LilaVisibility?, path: [String], body: [LilaStmt], isStdlib: Bool)],
        entryFile: LilaParsedFile?,
        sourceRoot: String?,
        stdlibRootPath: String?,
        into warnings: inout [LilaCompileWarning]
    ) {
        let userRootURL: URL
        if let sourceRoot, !sourceRoot.isEmpty {
            userRootURL = URL(fileURLWithPath: sourceRoot).standardizedFileURL
        } else if let entryPath = entryFile?.filePath, !entryPath.isEmpty {
            userRootURL = URL(fileURLWithPath: entryPath).standardizedFileURL.deletingLastPathComponent()
        } else {
            userRootURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).standardizedFileURL
        }
        let userRootComponents = userRootURL.pathComponents
        let stdlibRootComponents = stdlibRootPath.map { URL(fileURLWithPath: $0).standardizedFileURL.pathComponents }

        for mf in moduleFiles {
            guard let filePath = mf.file.filePath, !filePath.isEmpty else { continue }
            let fileURL = URL(fileURLWithPath: filePath).standardizedFileURL
            let fileComponents = fileURL.pathComponents
            let targetRootComponents: [String]
            if mf.isStdlib {
                guard let stdComps = stdlibRootComponents else { continue }
                targetRootComponents = stdComps
            } else {
                targetRootComponents = userRootComponents
            }
            guard fileComponents.starts(with: targetRootComponents),
                  fileComponents.count > targetRootComponents.count else {
                continue
            }
            let relativeComponents = Array(fileComponents.dropFirst(targetRootComponents.count))
            let dirSegments = Array(relativeComponents.dropLast())
            if dirSegments != mf.path {
                let declared = mf.path.joined(separator: ".")
                let actualRel = relativeComponents.joined(separator: "/")
                let expectedDir = mf.path.joined(separator: "/") + "/"
                warnings.append(
                    LilaCompileWarning(
                        message: "module '\(declared)' is declared in '\(actualRel)' (expected directory '\(expectedDir)')"
                    )
                )
            }
        }
    }

    public static func buildModuleTree(
        userFiles: [LilaParsedFile],
        stdlibFiles: [LilaParsedFile],
        requireEntryFile: Bool,
        sourceRoot: String? = nil,
        stdlibRootPath: String? = nil,
        isInteractiveRoot: Bool = false,
        defaultStrictness: LilaStrictnessLevel = .easy
    ) throws -> LilaModuleTree {
        var tree = LilaModuleTree()

        var entryCandidates: [(file: LilaParsedFile, strictness: LilaStrictnessLevel, body: [LilaStmt], stmtIndexOffset: Int)] = []
        var moduleFiles: [(file: LilaParsedFile, visibility: LilaVisibility?, path: [String], body: [LilaStmt], stmtIndexOffset: Int, isStdlib: Bool, strictness: LilaStrictnessLevel)] = []
        let stdlibRootComps = stdlibRootPath.map { URL(fileURLWithPath: $0).standardizedFileURL.pathComponents }

        func isFileUnderStdlib(_ file: LilaParsedFile) -> Bool {
            guard let stdComps = stdlibRootComps, let path = file.filePath, !path.isEmpty else {
                return false
            }
            let fileComps = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
            return fileComps.starts(with: stdComps) && fileComps.count > stdComps.count
        }

        func stripLeadingDirectives(_ statements: [LilaStmt]) -> (strictness: LilaStrictnessLevel?, header: (vis: LilaVisibility?, path: [String])?, remaining: [LilaStmt], strippedCount: Int) {
            var remaining = statements[...]
            var strippedCount = 0
            var explicitStrictness: LilaStrictnessLevel? = nil
            if let first = remaining.first, case .strictnessDirective(let lvl) = first.unwrappingDoc.stmt {
                explicitStrictness = lvl
                remaining = remaining.dropFirst()
                strippedCount += 1
            }
            if let next = remaining.first, case .moduleHeader(let vis, let path) = next.unwrappingDoc.stmt {
                strippedCount += 1
                return (explicitStrictness, (vis, path), Array(remaining.dropFirst()), strippedCount)
            }
            return (explicitStrictness, nil, Array(remaining), strippedCount)
        }

        for file in stdlibFiles {
            let parsed = stripLeadingDirectives(file.statements)
            if let header = parsed.header {
                let effectiveStrictness = parsed.strictness ?? .easy
                moduleFiles.append((file, header.vis, header.path, parsed.remaining, parsed.strippedCount, true, effectiveStrictness))
            }
        }

        for file in userFiles {
            let parsed = stripLeadingDirectives(file.statements)
            let effectiveStrictness = parsed.strictness ?? defaultStrictness
            if let header = parsed.header {
                moduleFiles.append((file, header.vis, header.path, parsed.remaining, parsed.strippedCount, isFileUnderStdlib(file), effectiveStrictness))
            } else {
                entryCandidates.append((file, effectiveStrictness, parsed.remaining, parsed.strippedCount))
            }
        }

        if entryCandidates.count > 1 {
            throw LilaCompileError.multipleEntryFiles(entryCandidates.map(\.file.name))
        }
        if entryCandidates.isEmpty && requireEntryFile {
            throw LilaCompileError.noEntryFile
        }

        checkDirectoryModuleAlignment(
            moduleFiles: moduleFiles.map { ($0.file, $0.visibility, $0.path, $0.body, $0.isStdlib) },
            entryFile: entryCandidates.first?.file,
            sourceRoot: sourceRoot,
            stdlibRootPath: stdlibRootPath,
            into: &tree.buildWarnings
        )

        // First, register all file-level module headers (merging shared paths & creating implicit parents).
        var pendingModuleBodies: [(moduleID: ModuleID, openScopeID: OpenScopeID, fileID: FileID, statements: [LilaStmt], spans: SourceSpanTable, stmtIndexOffset: Int)] = []
        for mf in moduleFiles {
            if mf.visibility == .fileprivate {
                throw LilaCompileError.fileprivateNotAllowed("file-level module header '\(mf.path.joined(separator: "."))'")
            }
            if mf.visibility == .private && mf.path.count < 2 {
                throw LilaCompileError.privateFileLevelModule(mf.path.joined(separator: "."))
            }
            if !mf.isStdlib, mf.path.first == LilaStdlibNames.root {
                throw LilaCompileError.reservedModuleName(LilaStdlibNames.root)
            }
            for seg in mf.path {
                try validateModuleSegmentName(seg)
            }

            var parentID = tree.rootID
            var curPath: [String] = []
            for (segIdx, seg) in mf.path.enumerated() {
                let isLeaf = (segIdx == mf.path.count - 1)
                let segVisibility: LilaVisibility = (isLeaf && mf.visibility == .private) ? .private : .public
                if let ancestorCollision = findAncestorNamed(seg, from: parentID, in: tree) {
                    throw LilaCompileError.nameShadowsModule(name: seg, module: ancestorCollision)
                }
                curPath.append(seg)
                if let existingID = tree.nodes[parentID].childModules[seg] {
                    if tree.nodes[existingID].visibility != segVisibility {
                        throw LilaCompileError.moduleVisibilityConflict(module: tree.nodes[existingID].canonicalPrefix)
                    }
                    tree.nodes[existingID].hasFileLevelContribution = true
                    if mf.isStdlib {
                        tree.nodes[existingID].isStdlib = true
                    }
                    parentID = existingID
                } else {
                    let newID = tree.nodes.count
                    let prefix = curPath.joined(separator: ".")
                    let node = LilaModuleNode(
                        id: newID,
                        name: seg,
                        path: curPath,
                        canonicalPrefix: prefix,
                        visibility: segVisibility,
                        parent: parentID,
                        isEntry: false,
                        ownerFileID: nil,
                        isStdlib: mf.isStdlib,
                        hasInlineDeclaration: false,
                        hasFileLevelContribution: true
                    )
                    tree.nodes.append(node)
                    tree.nodes[parentID].childModules[seg] = newID
                    tree.nodes[parentID].childDeclOrder.append(.submodule(newID))
                    if prefix == LilaStdlibNames.prelude {
                        tree.preludeModuleID = newID
                    }
                    parentID = newID
                }
            }
            let fileID = tree.allocateFileID()
            let fileOpenScopeID = tree.createOpenScope(
                moduleID: parentID,
                parent: nil,
                fileID: fileID,
                strictness: mf.strictness
            )
            pendingModuleBodies.append((parentID, fileOpenScopeID, fileID, mf.body, mf.file.spans, mf.stmtIndexOffset))
        }

        // Create the entry module if present.
        if let entryCandidate = entryCandidates.first {
            let entryID = tree.nodes.count
            let entryFileID = tree.allocateFileID()
            var entryNode = LilaModuleNode(
                id: entryID,
                name: "<entry>",
                path: [],
                canonicalPrefix: "",
                visibility: .private,
                parent: nil,
                isEntry: true,
                ownerFileID: entryFileID,
                isStdlib: false
            )
            entryNode.strictness = entryCandidate.strictness
            tree.nodes.append(entryNode)
            tree.entryModuleID = entryID
            let entryOpenScopeID = tree.createOpenScope(
                moduleID: entryID,
                parent: nil,
                fileID: entryFileID,
                strictness: entryCandidate.strictness
            )
            tree.entryOpenScopeID = entryOpenScopeID
            pendingModuleBodies.append((entryID, entryOpenScopeID, entryFileID, entryCandidate.body, entryCandidate.file.spans, entryCandidate.stmtIndexOffset))
        }

        // Collect all declarations and nested modules within every file module and entry module.
        for item in pendingModuleBodies {
            try collectStatements(
                item.statements,
                into: item.moduleID,
                openScopeID: item.openScopeID,
                fileID: item.fileID,
                spans: item.spans,
                stmtIndexOffset: item.stmtIndexOffset,
                tree: &tree,
                isInteractiveRoot: isInteractiveRoot && (item.moduleID == tree.entryModuleID)
            )
        }

        // Resolve module-scope `open` and `public open` statements strictly through the lexical module hierarchy.
        try resolveAllModuleOpens(in: &tree)

        // Re-check module-shadowing rules against modules brought into scope by enclosing module-level `open`s.
        try validatePostOpenModuleShadowing(in: tree)

        return tree
    }

    static func validateModuleSegmentName(_ name: String) throws {
        if LilaType.builtInTypeNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInType(name)
        }
        if LilaType.builtInTypespecNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInTypespec(name)
        }
    }

    /// Returns all module names lexically visible from `moduleID` before `open`s are resolved.
    static func lexicallyVisibleModules(from moduleID: ModuleID, fileID: FileID? = nil, in tree: LilaModuleTree) -> [(name: String, id: ModuleID)] {
        let viewerIsStdlib = tree.nodes[moduleID].isStdlib
        var result: [(String, ModuleID)] = []
        var cur: ModuleID? = moduleID
        while let id = cur {
            for (name, childID) in tree.nodes[id].childModules {
                if id == tree.rootID && viewerIsStdlib && !tree.nodes[childID].isStdlib {
                    continue
                }
                if tree.isModuleVisible(childID, from: moduleID, viewerFileID: fileID) {
                    result.append((name, childID))
                }
            }
            if let fid = fileID, let fpMods = tree.nodes[id].fileprivateChildModules[fid] {
                for (name, childID) in fpMods {
                    if tree.isModuleVisible(childID, from: moduleID, viewerFileID: fid) {
                        result.append((name, childID))
                    }
                }
            }
            cur = tree.nodes[id].parent
        }
        for (name, topID) in tree.nodes[tree.rootID].childModules {
            if viewerIsStdlib && !tree.nodes[topID].isStdlib {
                continue
            }
            result.append((name, topID))
        }
        return result
    }

    static func collectStatements(
        _ statements: [LilaStmt],
        into moduleID: ModuleID,
        openScopeID: OpenScopeID,
        fileID: FileID? = nil,
        spans: SourceSpanTable? = nil,
        stmtIndexOffset: Int = 0,
        tree: inout LilaModuleTree,
        isInteractiveRoot: Bool
    ) throws {
        let effectiveFileID = fileID ?? tree.openScopes[openScopeID].fileID
        for (idx, rawStmt) in statements.enumerated() {
            let stmtSpan = spans?.span(forTopLevelStatementAt: idx + stmtIndexOffset)
            let (doc, stmt) = rawStmt.unwrappingDoc
            let hasDoc = isNonEmptyLilaDocComment(doc)
            switch stmt {
            case .strictnessDirective:
                throw LilaCompileError.strictnessNotAllowed(
                    "'@strictness' is only allowed as the first directive in a file or on an inline 'module' declaration"
                )

            case .documented:
                break

            case .moduleHeader:
                // Already stripped at index 0; any other placement is rejected in parser.
                break

            case .openDecl(let isPublic, let path, let kind):
                tree.openScopes[openScopeID].rawOpens.append(RawOpenDirective(isPublic: isPublic, path: path, kind: kind))

            case .moduleDecl(let visibility, let path, let body, let explicitStrictness):
                for seg in path {
                    try validateModuleSegmentName(seg)
                }
                if tree.nodes[moduleID].isEntry && !tree.nodes[moduleID].isStdlib && path.first == LilaStdlibNames.root {
                    throw LilaCompileError.reservedModuleName(LilaStdlibNames.root)
                }
                var curParent = moduleID
                var curOpenScope = openScopeID
                let parentStrictness = tree.openScopes[openScopeID].strictness
                let resolvedInlineStrictness = explicitStrictness ?? parentStrictness
                for (segIdx, seg) in path.enumerated() {
                    let isLeafModule = (segIdx == path.count - 1)
                    if tree.nodes[curParent].declarations[seg] != nil {
                        throw LilaCompileError.duplicateDeclaration(seg)
                    }
                    if let fid = effectiveFileID, tree.nodes[curParent].fileprivateDeclarations[fid]?[seg] != nil {
                        throw LilaCompileError.duplicateDeclaration(seg)
                    }
                    if visibility == .fileprivate {
                        guard let fid = effectiveFileID else {
                            throw LilaCompileError.fileprivateNotAllowed("inline module '\(seg)'")
                        }
                        if tree.nodes[curParent].childModules[seg] != nil ||
                           tree.nodes[curParent].fileprivateChildModules[fid]?[seg] != nil {
                            throw LilaCompileError.duplicateDeclaration(seg)
                        }
                        if tree.nodes[curParent].isEntry, tree.nodes[tree.rootID].childModules[seg] != nil {
                            throw LilaCompileError.nameShadowsModule(name: seg, module: seg)
                        }
                        if let ancestorCollision = findAncestorNamed(seg, from: curParent, in: tree) {
                            throw LilaCompileError.nameShadowsModule(name: seg, module: ancestorCollision)
                        }
                        for (visName, _) in lexicallyVisibleModules(from: curParent, fileID: fid, in: tree) where visName == seg {
                            throw LilaCompileError.nameShadowsModule(name: seg, module: visName)
                        }
                        let newID = tree.nodes.count
                        let prefix = tree.nodes[curParent].canonicalMemberName(seg, visibility: .fileprivate, fileID: fid)
                        var node = LilaModuleNode(
                            id: newID,
                            name: seg,
                            path: tree.nodes[curParent].path + [seg],
                            canonicalPrefix: prefix,
                            visibility: .fileprivate,
                            parent: curParent,
                            isEntry: false,
                            ownerFileID: fid,
                            isStdlib: tree.nodes[curParent].isStdlib,
                            hasInlineDeclaration: true,
                            hasFileLevelContribution: false
                        )
                        node.hasDocComment = hasDoc
                        node.strictness = resolvedInlineStrictness
                        let nextOpenScope = tree.createOpenScope(moduleID: newID, parent: curOpenScope, fileID: fid, strictness: resolvedInlineStrictness)
                        tree.nodes.append(node)
                        tree.nodes[curParent].fileprivateChildModules[fid, default: [:]][seg] = newID
                        tree.nodes[curParent].childDeclOrder.append(.submodule(newID))
                        tree.openScopes[curOpenScope].inlineChildModules[seg] = newID
                        curOpenScope = nextOpenScope
                        curParent = newID
                        continue
                    }

                    if let existingID = tree.nodes[curParent].childModules[seg] {
                        if tree.nodes[existingID].hasInlineDeclaration {
                            throw LilaCompileError.duplicateDeclaration(seg)
                        }
                        if tree.nodes[existingID].visibility != visibility {
                            throw LilaCompileError.moduleVisibilityConflict(module: tree.nodes[existingID].canonicalPrefix)
                        }
                        tree.nodes[existingID].hasInlineDeclaration = true
                        if isLeafModule || hasDoc {
                            tree.nodes[existingID].hasDocComment = tree.nodes[existingID].hasDocComment || hasDoc
                        }
                        tree.nodes[existingID].strictness = resolvedInlineStrictness
                        tree.openScopes[curOpenScope].inlineChildModules[seg] = existingID
                        let nextOpenScope = tree.createOpenScope(moduleID: existingID, parent: curOpenScope, fileID: effectiveFileID, strictness: resolvedInlineStrictness)
                        curOpenScope = nextOpenScope
                        curParent = existingID
                    } else {
                        if let fid = effectiveFileID, tree.nodes[curParent].fileprivateChildModules[fid]?[seg] != nil {
                            throw LilaCompileError.duplicateDeclaration(seg)
                        }
                        if tree.nodes[curParent].isEntry, tree.nodes[tree.rootID].childModules[seg] != nil {
                            throw LilaCompileError.nameShadowsModule(name: seg, module: seg)
                        }
                        if let ancestorCollision = findAncestorNamed(seg, from: curParent, in: tree) {
                            throw LilaCompileError.nameShadowsModule(name: seg, module: ancestorCollision)
                        }
                        for (visName, _) in lexicallyVisibleModules(from: curParent, fileID: effectiveFileID, in: tree) where visName == seg {
                            throw LilaCompileError.nameShadowsModule(name: seg, module: visName)
                        }

                        let newID = tree.nodes.count
                        let prefix = tree.nodes[curParent].canonicalMemberName(seg, visibility: visibility, fileID: nil)
                        var node = LilaModuleNode(
                            id: newID,
                            name: seg,
                            path: tree.nodes[curParent].path + [seg],
                            canonicalPrefix: prefix,
                            visibility: visibility,
                            parent: curParent,
                            isEntry: false,
                            ownerFileID: nil,
                            isStdlib: tree.nodes[curParent].isStdlib,
                            hasInlineDeclaration: true,
                            hasFileLevelContribution: false
                        )
                        node.hasDocComment = hasDoc
                        node.strictness = resolvedInlineStrictness
                        let nextOpenScope = tree.createOpenScope(moduleID: newID, parent: curOpenScope, fileID: effectiveFileID, strictness: resolvedInlineStrictness)
                        tree.nodes.append(node)
                        tree.nodes[curParent].childModules[seg] = newID
                        tree.nodes[curParent].childDeclOrder.append(.submodule(newID))
                        tree.openScopes[curOpenScope].inlineChildModules[seg] = newID
                        curOpenScope = nextOpenScope
                        curParent = newID
                    }
                }
                try collectStatements(body, into: curParent, openScopeID: curOpenScope, fileID: effectiveFileID, tree: &tree, isInteractiveRoot: false)

            case .varDecl(let name, _, _):
                guard tree.nodes[moduleID].isEntry else {
                    throw LilaCompileError.moduleLevelVarNotSupported(name)
                }
                try registerModuleDeclaration(
                    name: name,
                    kind: .varDecl,
                    visibility: .private,
                    unionVariants: [],
                    isComptimeFunc: false,
                    hasDocComment: hasDoc,
                    span: stmtSpan,
                    into: moduleID,
                    openScopeID: openScopeID,
                    tree: &tree
                )
                tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID))

            case .letDecl(let vis, let name, _, _):
                try registerModuleDeclaration(
                    name: name,
                    kind: .letDecl,
                    visibility: vis,
                    unionVariants: [],
                    isComptimeFunc: false,
                    hasDocComment: hasDoc,
                    span: stmtSpan,
                    into: moduleID,
                    openScopeID: openScopeID,
                    tree: &tree
                )
                tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID))

            case .funcDecl(let vis, _, let isComptime, let name, _, _, _, _, _, _):
                try registerModuleDeclaration(
                    name: name,
                    kind: .funcDecl,
                    visibility: vis,
                    unionVariants: [],
                    isComptimeFunc: isComptime,
                    hasDocComment: hasDoc,
                    span: stmtSpan,
                    into: moduleID,
                    openScopeID: openScopeID,
                    tree: &tree
                )
                tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID))

            case .structDecl(let vis, _, let name, _, _, _, _):
                try registerModuleDeclaration(
                    name: name,
                    kind: .structDecl,
                    visibility: vis,
                    unionVariants: [],
                    isComptimeFunc: false,
                    hasDocComment: hasDoc,
                    span: stmtSpan,
                    into: moduleID,
                    openScopeID: openScopeID,
                    tree: &tree
                )
                tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID))

            case .unionDecl(let vis, _, let name, _, _, let variants, _, _, _):
                try registerModuleDeclaration(
                    name: name,
                    kind: .unionDecl,
                    visibility: vis,
                    unionVariants: variants.map(\.name),
                    isComptimeFunc: false,
                    hasDocComment: hasDoc,
                    span: stmtSpan,
                    into: moduleID,
                    openScopeID: openScopeID,
                    tree: &tree
                )
                tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID))

            case .objectDecl(let vis, _, _, _, _, let name, _, _, _, _, _, _, _, _, _):
                try registerModuleDeclaration(
                    name: name,
                    kind: .objectDecl,
                    visibility: vis,
                    unionVariants: [],
                    isComptimeFunc: false,
                    hasDocComment: hasDoc,
                    span: stmtSpan,
                    into: moduleID,
                    openScopeID: openScopeID,
                    tree: &tree
                )
                tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID))

            case .newtypeDecl(let vis, let name, _, _):
                try registerModuleDeclaration(
                    name: name,
                    kind: .newtypeDecl,
                    visibility: vis,
                    unionVariants: [],
                    isComptimeFunc: false,
                    hasDocComment: hasDoc,
                    span: stmtSpan,
                    into: moduleID,
                    openScopeID: openScopeID,
                    tree: &tree
                )
                tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID))

            case .aliasDecl(let vis, let name, _),
                 .aliasTypeDecl(let vis, let name, _),
                 .genericAliasDecl(let vis, let name, _, _):
                try registerModuleDeclaration(
                    name: name,
                    kind: .aliasDecl,
                    visibility: vis,
                    unionVariants: [],
                    isComptimeFunc: false,
                    hasDocComment: hasDoc,
                    span: stmtSpan,
                    into: moduleID,
                    openScopeID: openScopeID,
                    tree: &tree
                )
                tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID))

            case .typespecDecl(let vis, let name, _, _, _, _):
                try registerModuleDeclaration(
                    name: name,
                    kind: .typespecDecl,
                    visibility: vis,
                    unionVariants: [],
                    isComptimeFunc: false,
                    hasDocComment: hasDoc,
                    span: stmtSpan,
                    into: moduleID,
                    openScopeID: openScopeID,
                    tree: &tree
                )
                tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID))

            case .comptimeBlock:
                tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID))

            case .ifElse:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("if") }
            case .matchStmt:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("match") }
            case .whileLoop:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("while") }
            case .forLoop, .forRangeLoop, .forEachLoop:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("for") }
            case .breakStmt:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("break") }
            case .continueStmt:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("continue") }
            case .closureDecl:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("closure") }
            case .stmtWithWhere:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("where") }
            case .returnStmt:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("return") }
            case .block:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("block") }
            case .assignment(let name, _):
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("assignment to '\(name)'") }
            case .memberAssignment:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("member assignment") }
            case .subscriptAssignment:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("subscript assignment") }
            case .expr:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("expression statement") }
            }
        }
    }

    static func findAncestorNamed(_ name: String, from moduleID: ModuleID, in tree: LilaModuleTree) -> String? {
        var cur: ModuleID? = moduleID
        while let id = cur {
            if !tree.nodes[id].isEntry && id != tree.rootID && tree.nodes[id].name == name {
                return tree.nodes[id].canonicalPrefix
            }
            cur = tree.nodes[id].parent
        }
        return nil
    }

    static func registerModuleDeclaration(
        name: String,
        kind: ModuleDeclKind,
        visibility: LilaVisibility,
        unionVariants: [String],
        isComptimeFunc: Bool,
        hasDocComment: Bool = false,
        span: SourceSpan? = nil,
        into moduleID: ModuleID,
        openScopeID: OpenScopeID,
        tree: inout LilaModuleTree
    ) throws {
        if LilaType.builtInTypeNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInType(name)
        }
        if LilaType.builtInTypespecNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInTypespec(name)
        }
        let fileID = tree.openScopes[openScopeID].fileID
        if tree.nodes[moduleID].declarations[name] != nil || tree.nodes[moduleID].childModules[name] != nil {
            throw LilaCompileError.duplicateDeclaration(name)
        }
        if let fid = fileID {
            if tree.nodes[moduleID].fileprivateDeclarations[fid]?[name] != nil ||
               tree.nodes[moduleID].fileprivateChildModules[fid]?[name] != nil {
                throw LilaCompileError.duplicateDeclaration(name)
            }
        }
        if tree.nodes[moduleID].isEntry, tree.nodes[tree.rootID].childModules[name] != nil {
            throw LilaCompileError.nameShadowsModule(name: name, module: name)
        }
        for (visName, visID) in lexicallyVisibleModules(from: moduleID, fileID: fileID, in: tree) where visName == name && visID != moduleID {
            throw LilaCompileError.nameShadowsModule(name: name, module: visName)
        }
        let canonical = tree.nodes[moduleID].canonicalMemberName(name, visibility: visibility, fileID: fileID)
        let entry = ModuleDeclEntry(
            name: name,
            canonicalName: canonical,
            kind: kind,
            visibility: visibility,
            ownerModule: moduleID,
            fileID: (visibility == .fileprivate) ? fileID : nil,
            unionVariantNames: unionVariants,
            hasDocComment: hasDocComment
        )
        if visibility == .fileprivate, let fid = fileID {
            tree.nodes[moduleID].fileprivateDeclarations[fid, default: [:]][name] = entry
        } else {
            tree.nodes[moduleID].declarations[name] = entry
        }
        tree.openScopes[openScopeID].declaredNames.insert(name)
        tree.declVisibilityMap[canonical] = DeclVisibilityInfo(
            ownerModule: moduleID,
            visibility: visibility,
            sourceName: name,
            fileID: (visibility == .fileprivate) ? fileID : nil
        )
        if let span {
            tree.declSpans[canonical] = span
        }
    }

    // MARK: - Open Path Resolution & Re-Exports

    /// Resolves an `open` path strictly through the lexical module hierarchy (never through other `open`s or aliases).
    static func resolveOpenPath(
        _ path: [String],
        from moduleID: ModuleID,
        viewerFileID: FileID? = nil,
        in tree: LilaModuleTree
    ) throws -> ModuleID {
        guard !path.isEmpty else {
            throw LilaCompileError.invalidOpenPath("")
        }
        let fullPath = path.joined(separator: ".")
        let first = path[0]

        var firstMod: ModuleID? = nil
        var cur: ModuleID? = moduleID
        while let id = cur {
            if let childID = tree.nodes[id].childModules[first] {
                guard tree.isModuleVisible(childID, from: moduleID, viewerFileID: viewerFileID) else {
                    throw LilaCompileError.inaccessibleModule(fullPath)
                }
                firstMod = childID
                break
            }
            if let fid = viewerFileID, let fpChildID = tree.nodes[id].fileprivateChildModules[fid]?[first] {
                guard tree.isModuleVisible(fpChildID, from: moduleID, viewerFileID: viewerFileID) else {
                    throw LilaCompileError.inaccessibleModule(fullPath)
                }
                firstMod = fpChildID
                break
            }
            if tree.nodes[id].declarations[first] != nil ||
               (viewerFileID.flatMap { tree.nodes[id].fileprivateDeclarations[$0]?[first] } != nil) {
                throw LilaCompileError.invalidOpenPath(fullPath)
            }
            cur = tree.nodes[id].parent
        }
        if firstMod == nil,
           let topID = tree.nodes[tree.rootID].childModules[first],
           !(tree.nodes[moduleID].isStdlib && !tree.nodes[topID].isStdlib) {
            firstMod = topID
        }
        guard var currentID = firstMod else {
            throw LilaCompileError.invalidOpenPath(fullPath)
        }

        for seg in path.dropFirst() {
            if let nextID = tree.nodes[currentID].childModules[seg] {
                guard tree.isModuleVisible(nextID, from: moduleID, viewerFileID: viewerFileID) else {
                    throw LilaCompileError.inaccessibleModule(fullPath)
                }
                currentID = nextID
            } else if let fid = viewerFileID, let fpNextID = tree.nodes[currentID].fileprivateChildModules[fid]?[seg] {
                guard tree.isModuleVisible(fpNextID, from: moduleID, viewerFileID: viewerFileID) else {
                    throw LilaCompileError.inaccessibleModule(fullPath)
                }
                currentID = fpNextID
            } else {
                throw LilaCompileError.invalidOpenPath(fullPath)
            }
        }
        return currentID
    }

    static func applyResolvedOpen<Tag: Hashable & Sendable>(
        targetID: ModuleID,
        kind: LilaOpenKind,
        tags: [Tag],
        viewerModule: ModuleID,
        viewerFileID: FileID?,
        into bindings: inout OpenBindings<Tag>,
        in tree: LilaModuleTree
    ) throws {
        switch kind {
        case .all:
            if !bindings.openedAll.contains(targetID) {
                bindings.openedAll.append(targetID)
            }
            if !tags.isEmpty {
                bindings.openedAllTags[targetID, default: []].append(contentsOf: tags)
            }
        case .moduleAlias(let alias):
            bindings.moduleAliases[alias, default: []].append(targetID)
            if !tags.isEmpty {
                bindings.moduleAliasTags[alias, default: []].append(contentsOf: tags)
            }
        case .selective(let items):
            let targetNode = tree.nodes[targetID]
            for (itemIdx, item) in items.enumerated() {
                let localName = item.alias ?? item.name
                let itemTag: Tag? = itemIdx < tags.count ? tags[itemIdx] : nil
                if let childID = targetNode.lookupChildModule(item.name, viewerFileID: viewerFileID) {
                    guard tree.isModuleVisible(childID, from: viewerModule, viewerFileID: viewerFileID) else {
                        throw LilaCompileError.inaccessibleModule("\(targetNode.canonicalPrefix).\(item.name)")
                    }
                    bindings.openedItems[localName, default: []].append(.module(childID))
                    if let itemTag {
                        bindings.openedItemTags[localName, default: []].append(itemTag)
                    }
                } else if let decl = targetNode.lookupDecl(item.name, viewerFileID: viewerFileID) {
                    guard tree.isDeclarationVisible(
                        owner: decl.ownerModule,
                        visibility: decl.visibility,
                        declFileID: decl.fileID,
                        from: viewerModule,
                        viewerFileID: viewerFileID
                    ) else {
                        throw LilaCompileError.inaccessibleDeclaration(decl.canonicalName)
                    }
                    bindings.openedItems[localName, default: []].append(.declaration(decl))
                    if let itemTag {
                        bindings.openedItemTags[localName, default: []].append(itemTag)
                    }
                    if decl.kind == .unionDecl {
                        for variant in decl.unionVariantNames {
                            var list = bindings.openedUnionVariants[variant] ?? []
                            if !list.contains(decl.canonicalName) {
                                list.append(decl.canonicalName)
                            }
                            bindings.openedUnionVariants[variant] = list
                            if let itemTag {
                                bindings.openedUnionVariantTags[variant, default: []].append(itemTag)
                            }
                        }
                    }
                } else {
                    throw LilaCompileError.invalidOpenItem(module: targetNode.canonicalPrefix, item: item.name)
                }
            }
        }
    }

    static func resolveAllModuleOpens(in tree: inout LilaModuleTree) throws {
        // 1. Resolve all `open` / `public open` target paths strictly through the lexical hierarchy.
        var resolvedDirectives: [(scopeIdx: Int, directiveIndex: Int, directive: RawOpenDirective, targetID: ModuleID)] = []
        for idx in 0..<tree.openScopes.count {
            let modID = tree.openScopes[idx].moduleID
            let fileID = tree.openScopes[idx].fileID
            // Reset resolved tables in case of incremental REPL re-resolution.
            tree.openScopes[idx].bindings = OpenBindings()
            for (dirIdx, dir) in tree.openScopes[idx].rawOpens.enumerated() {
                let targetID = try resolveOpenPath(dir.path, from: modID, viewerFileID: fileID, in: tree)
                resolvedDirectives.append((idx, dirIdx, dir, targetID))
            }
        }

        // Clear and rebuild re-export tables on all module nodes.
        for i in 0..<tree.nodes.count {
            tree.nodes[i].reexportedDecls = [:]
            tree.nodes[i].reexportedModules = [:]
        }

        // 2. Detect cycles in `public open` member re-export graph (`.all` / `.selective`).
        let publicEdges = resolvedDirectives.filter { $0.directive.isPublic }
        var adj: [ModuleID: [ModuleID]] = [:]
        for entry in publicEdges {
            switch entry.directive.kind {
            case .all, .selective:
                let ownerID = tree.openScopes[entry.scopeIdx].moduleID
                adj[ownerID, default: []].append(entry.targetID)
            case .moduleAlias:
                break
            }
        }
        var visitState: [ModuleID: Int] = [:] // 0 = unvisited, 1 = visiting, 2 = visited
        var stack: [ModuleID] = []
        func dfsPublicCycle(_ modID: ModuleID) throws {
            switch visitState[modID] {
            case 2: return
            case 1:
                if let idx = stack.firstIndex(of: modID) {
                    let cycleNames = (Array(stack[idx...]) + [modID]).map { tree.nodes[$0].canonicalPrefix }
                    throw LilaCompileError.circularReexport(cycleNames)
                }
                throw LilaCompileError.circularReexport([tree.nodes[modID].canonicalPrefix])
            default:
                visitState[modID] = 1
                stack.append(modID)
                for next in adj[modID] ?? [] {
                    try dfsPublicCycle(next)
                }
                stack.removeLast()
                visitState[modID] = 2
            }
        }
        for owner in adj.keys.sorted() {
            try dfsPublicCycle(owner)
        }

        // 3. Fixed-point propagation of `public open` re-exports.
        func exportDecl(_ decl: ModuleDeclEntry, as exportName: String, on ownerID: ModuleID, ownerEff: EffectiveVisibility) throws -> Bool {
            let declEff = tree.effectiveVisibility(owner: decl.ownerModule, visibility: decl.visibility, fileID: decl.fileID)
            guard tree.isEffectiveVisibility(declEff, atLeastAsWideAs: ownerEff) else {
                throw LilaCompileError.publicSignatureExposesLessVisibleType(
                    declaration: tree.nodes[ownerID].canonicalPrefix,
                    type: decl.canonicalName
                )
            }
            if tree.nodes[ownerID].declarations[exportName] != nil ||
               tree.nodes[ownerID].childModules[exportName] != nil ||
               tree.nodes[ownerID].reexportedModules[exportName] != nil {
                throw LilaCompileError.duplicateDeclaration(exportName)
            }
            if let existing = tree.nodes[ownerID].reexportedDecls[exportName] {
                if existing.canonicalName != decl.canonicalName {
                    throw LilaCompileError.duplicateDeclaration(exportName)
                }
                return false
            }
            tree.nodes[ownerID].reexportedDecls[exportName] = decl
            return true
        }

        func exportModule(_ childID: ModuleID, as exportName: String, on ownerID: ModuleID, ownerEff: EffectiveVisibility) throws -> Bool {
            let modEff = tree.effectiveVisibility(ofModule: childID)
            guard tree.isEffectiveVisibility(modEff, atLeastAsWideAs: ownerEff) else {
                throw LilaCompileError.publicSignatureExposesLessVisibleType(
                    declaration: tree.nodes[ownerID].canonicalPrefix,
                    type: tree.nodes[childID].canonicalPrefix
                )
            }
            if tree.nodes[ownerID].declarations[exportName] != nil ||
               tree.nodes[ownerID].childModules[exportName] != nil ||
               tree.nodes[ownerID].reexportedDecls[exportName] != nil {
                throw LilaCompileError.duplicateDeclaration(exportName)
            }
            if let existingID = tree.nodes[ownerID].reexportedModules[exportName] {
                if existingID != childID {
                    throw LilaCompileError.duplicateDeclaration(exportName)
                }
                return false
            }
            tree.nodes[ownerID].reexportedModules[exportName] = childID
            return true
        }

        if !publicEdges.isEmpty {
            let maxRounds = publicEdges.count + 2
            var changed = true
            var round = 0
            while changed && round < maxRounds {
                changed = false
                round += 1
                for entry in publicEdges {
                    let ownerID = tree.openScopes[entry.scopeIdx].moduleID
                    let fileID = tree.openScopes[entry.scopeIdx].fileID
                    let ownerEff = tree.effectiveVisibility(ofModule: ownerID)
                    let targetID = entry.targetID
                    let targetNode = tree.nodes[targetID]

                    switch entry.directive.kind {
                    case .all:
                        for (name, childID) in targetNode.childModules where tree.isModuleVisible(childID, from: ownerID, viewerFileID: fileID) {
                            if try exportModule(childID, as: name, on: ownerID, ownerEff: ownerEff) {
                                changed = true
                            }
                        }
                        for (name, childID) in targetNode.reexportedModules where tree.isModuleVisible(childID, from: ownerID, viewerFileID: fileID) {
                            if try exportModule(childID, as: name, on: ownerID, ownerEff: ownerEff) {
                                changed = true
                            }
                        }
                        for (name, decl) in targetNode.declarations where tree.isDeclarationVisible(owner: decl.ownerModule, visibility: decl.visibility, declFileID: decl.fileID, from: ownerID, viewerFileID: fileID) {
                            if try exportDecl(decl, as: name, on: ownerID, ownerEff: ownerEff) {
                                changed = true
                            }
                        }
                        for (name, decl) in targetNode.reexportedDecls where tree.isDeclarationVisible(owner: decl.ownerModule, visibility: decl.visibility, declFileID: decl.fileID, from: ownerID, viewerFileID: fileID) {
                            if try exportDecl(decl, as: name, on: ownerID, ownerEff: ownerEff) {
                                changed = true
                            }
                        }

                    case .moduleAlias(let alias):
                        if try exportModule(targetID, as: alias, on: ownerID, ownerEff: ownerEff) {
                            changed = true
                        }

                    case .selective(let items):
                        for item in items {
                            let exportName = item.alias ?? item.name
                            if let childID = targetNode.lookupChildModule(item.name, viewerFileID: fileID) {
                                guard tree.isModuleVisible(childID, from: ownerID, viewerFileID: fileID) else {
                                    throw LilaCompileError.inaccessibleModule("\(targetNode.canonicalPrefix).\(item.name)")
                                }
                                if try exportModule(childID, as: exportName, on: ownerID, ownerEff: ownerEff) {
                                    changed = true
                                }
                            } else if let decl = targetNode.lookupDecl(item.name, viewerFileID: fileID) {
                                guard tree.isDeclarationVisible(owner: decl.ownerModule, visibility: decl.visibility, declFileID: decl.fileID, from: ownerID, viewerFileID: fileID) else {
                                    throw LilaCompileError.inaccessibleDeclaration(decl.canonicalName)
                                }
                                if try exportDecl(decl, as: exportName, on: ownerID, ownerEff: ownerEff) {
                                    changed = true
                                }
                            }
                        }
                    }
                }
            }
            // Validate all selective `public open` items resolved after stabilization.
            for entry in publicEdges {
                if case .selective(let items) = entry.directive.kind {
                    let targetNode = tree.nodes[entry.targetID]
                    let fileID = tree.openScopes[entry.scopeIdx].fileID
                    for item in items {
                        if targetNode.lookupChildModule(item.name, viewerFileID: fileID) == nil &&
                           targetNode.lookupDecl(item.name, viewerFileID: fileID) == nil {
                            throw LilaCompileError.invalidOpenItem(module: targetNode.canonicalPrefix, item: item.name)
                        }
                    }
                }
            }
        }

        // 4. Populate file-scoped `open` resolution on every OpenScope (now that all re-exports are known).
        for entry in resolvedDirectives {
            let scopeID = tree.openScopes[entry.scopeIdx].id
            let modID = tree.openScopes[entry.scopeIdx].moduleID
            let fileID = tree.openScopes[entry.scopeIdx].fileID
            let tags: [OpenOriginTag]
            if entry.directive.isPublic {
                tags = []
            } else if case .selective(let items) = entry.directive.kind {
                tags = items.indices.map { OpenOriginTag(scopeID: scopeID, directiveIndex: entry.directiveIndex, itemIndex: $0) }
            } else {
                tags = [OpenOriginTag(scopeID: scopeID, directiveIndex: entry.directiveIndex, itemIndex: nil)]
            }
            try applyResolvedOpen(
                targetID: entry.targetID,
                kind: entry.directive.kind,
                tags: tags,
                viewerModule: modID,
                viewerFileID: fileID,
                into: &tree.openScopes[entry.scopeIdx].bindings,
                in: tree
            )
        }
    }

    static func validatePostOpenModuleShadowing(in tree: LilaModuleTree) throws {
        for idx in 1..<tree.nodes.count {
            let visible = allVisibleModulesMap(in: idx, openScopeID: nil, localScopes: [], tree: tree)
            for (name, _) in tree.nodes[idx].declarations {
                if let ids = visible[name], ids.contains(where: { $0 != idx }) {
                    throw LilaCompileError.nameShadowsModule(name: name, module: name)
                }
            }
            for (childName, childID) in tree.nodes[idx].childModules {
                if let collidingMods = visible[childName], collidingMods.contains(where: { $0 != childID }) {
                    throw LilaCompileError.nameShadowsModule(name: childName, module: childName)
                }
            }
        }
        for scope in tree.openScopes {
            let visible = allVisibleModulesMap(in: scope.moduleID, openScopeID: scope.id, localScopes: [], tree: tree)
            for name in scope.declaredNames {
                if let ids = visible[name], ids.contains(where: { $0 != scope.moduleID }) {
                    throw LilaCompileError.nameShadowsModule(name: name, module: name)
                }
            }
            for (childName, childID) in scope.inlineChildModules {
                if let collidingMods = visible[childName], collidingMods.contains(where: { $0 != childID }) {
                    throw LilaCompileError.nameShadowsModule(name: childName, module: childName)
                }
            }
        }
    }

    // MARK: - Lexical & Opened Name Lookup

    final class OpenUsageTracker {
        struct Entry {
            let description: String
            let strictness: LilaStrictnessLevel
            var isUsed: Bool = false
        }

        var entries: [Entry] = []
        var moduleTagToEntryIDs: [OpenOriginTag: [Int]] = [:]

        private func appendEntries(
            path: [String],
            kind: LilaOpenKind,
            strictness: LilaStrictnessLevel
        ) -> [(itemIndex: Int?, id: Int)] {
            let pathStr = path.joined(separator: ".")
            switch kind {
            case .all:
                let id = entries.count
                entries.append(Entry(description: "open \(pathStr)", strictness: strictness))
                return [(nil, id)]
            case .moduleAlias(let alias):
                let id = entries.count
                entries.append(Entry(description: "open \(pathStr) as \(alias)", strictness: strictness))
                return [(nil, id)]
            case .selective(let items):
                return items.enumerated().map { itemIdx, item in
                    let itemDesc = item.alias.map { "\(item.name) as \($0)" } ?? item.name
                    let id = entries.count
                    entries.append(Entry(description: "open \(pathStr) { \(itemDesc) }", strictness: strictness))
                    return (itemIdx, id)
                }
            }
        }

        func registerModuleScope(_ scope: LilaOpenScope, isInteractiveEntry: Bool) {
            if isInteractiveEntry { return }
            for (dirIdx, dir) in scope.rawOpens.enumerated() where !dir.isPublic {
                for (itemIdx, id) in appendEntries(path: dir.path, kind: dir.kind, strictness: scope.strictness) {
                    let tag = OpenOriginTag(scopeID: scope.id, directiveIndex: dirIdx, itemIndex: itemIdx)
                    moduleTagToEntryIDs[tag, default: []].append(id)
                }
            }
        }

        func registerDirective(path: [String], kind: LilaOpenKind, strictness: LilaStrictnessLevel) -> [Int] {
            appendEntries(path: path, kind: kind, strictness: strictness).map(\.id)
        }

        func markModuleTags(_ tags: [OpenOriginTag]) {
            for tag in tags {
                for id in moduleTagToEntryIDs[tag] ?? [] {
                    entries[id].isUsed = true
                }
            }
        }

        func markIDs(_ ids: [Int]) {
            for id in ids {
                entries[id].isUsed = true
            }
        }
    }

    struct LocalScope {
        var valueLocals: Set<String> = []
        var typeLocals: Set<String> = []
        var bindings: OpenBindings<Int> = OpenBindings()
        var whereDecls: [String: ModuleDeclEntry] = [:]
    }

    enum ResolvedEntity: Equatable {
        case localBinding(name: String)
        case module(ModuleID)
        case declaration(ModuleDeclEntry)
        case unionVariant(unionCanonicalName: String, ownerModule: ModuleID, visibility: LilaVisibility)

        var identityKey: String {
            switch self {
            case .localBinding(let n): return "local:\(n)"
            case .module(let id): return "mod:\(id)"
            case .declaration(let e): return "decl:\(e.canonicalName)"
            case .unionVariant(let u, _, _): return "variant:\(u)"
            }
        }

        func displayDescription(in tree: LilaModuleTree) -> String {
            switch self {
            case .localBinding(let n): return "local '\(n)'"
            case .module(let id): return "module '\(tree.nodes[id].canonicalPrefix)'"
            case .declaration(let e): return "'\(e.canonicalName)'"
            case .unionVariant(let u, _, _): return "variant of '\(u)'"
            }
        }
    }

    static func addUnique(_ entity: ResolvedEntity, to list: inout [ResolvedEntity]) {
        let key = entity.identityKey
        if !list.contains(where: { $0.identityKey == key }) {
            list.append(entity)
        }
    }

    @discardableResult
    static func collectFromOpenedModule(
        _ openedID: ModuleID,
        name: String,
        viewerModule: ModuleID,
        viewerFileID: FileID?,
        into candidates: inout [ResolvedEntity],
        tree: LilaModuleTree
    ) -> Bool {
        var matched = false
        let openedNode = tree.nodes[openedID]
        if let childID = openedNode.childModules[name],
           tree.isModuleVisible(childID, from: viewerModule, viewerFileID: viewerFileID) {
            addUnique(.module(childID), to: &candidates)
            matched = true
        }
        if let childID = openedNode.reexportedModules[name],
           tree.isModuleVisible(childID, from: viewerModule, viewerFileID: viewerFileID) {
            addUnique(.module(childID), to: &candidates)
            matched = true
        }
        if let decl = openedNode.declarations[name],
           tree.isDeclarationVisible(owner: decl.ownerModule, visibility: decl.visibility, declFileID: decl.fileID, from: viewerModule, viewerFileID: viewerFileID) {
            addUnique(.declaration(decl), to: &candidates)
            matched = true
        }
        if let decl = openedNode.reexportedDecls[name],
           tree.isDeclarationVisible(owner: decl.ownerModule, visibility: decl.visibility, declFileID: decl.fileID, from: viewerModule, viewerFileID: viewerFileID) {
            addUnique(.declaration(decl), to: &candidates)
            matched = true
        }
        for decl in openedNode.declarations.values where decl.kind == .unionDecl {
            if tree.isDeclarationVisible(owner: decl.ownerModule, visibility: decl.visibility, declFileID: decl.fileID, from: viewerModule, viewerFileID: viewerFileID),
               decl.unionVariantNames.contains(name) {
                addUnique(
                    .unionVariant(
                        unionCanonicalName: decl.canonicalName,
                        ownerModule: decl.ownerModule,
                        visibility: decl.visibility
                    ),
                    to: &candidates
                )
                matched = true
            }
        }
        for decl in openedNode.reexportedDecls.values where decl.kind == .unionDecl {
            if tree.isDeclarationVisible(owner: decl.ownerModule, visibility: decl.visibility, declFileID: decl.fileID, from: viewerModule, viewerFileID: viewerFileID),
               decl.unionVariantNames.contains(name) {
                addUnique(
                    .unionVariant(
                        unionCanonicalName: decl.canonicalName,
                        ownerModule: decl.ownerModule,
                        visibility: decl.visibility
                    ),
                    to: &candidates
                )
                matched = true
            }
        }
        return matched
    }

    enum LookupResult {
        case none
        case localBinding(String)
        case module(ModuleID)
        case declaration(ModuleDeclEntry)
        case unionVariants([String])
    }

    static func resolveCandidates(
        _ candidates: [ResolvedEntity],
        name: String,
        in tree: LilaModuleTree
    ) throws -> LookupResult {
        guard !candidates.isEmpty else { return .none }
        if candidates.count == 1 {
            switch candidates[0] {
            case .localBinding(let n): return .localBinding(n)
            case .module(let id): return .module(id)
            case .declaration(let e): return .declaration(e)
            case .unionVariant(let u, _, _): return .unionVariants([u])
            }
        }
        // Multiple candidates in the same scope: only allowed if ALL are union variants (disambiguated later by expected type).
        var unionNames: [String] = []
        for c in candidates {
            guard case .unionVariant(let u, _, _) = c else {
                let descs = candidates.map { $0.displayDescription(in: tree) }.sorted()
                throw LilaCompileError.ambiguousName(name: name, candidates: descs)
            }
            unionNames.append(u)
        }
        return .unionVariants(unionNames)
    }

    static func collectFromOpenBindings<Tag: Hashable & Sendable>(
        _ bindings: OpenBindings<Tag>,
        name: String,
        viewerModule: ModuleID,
        viewerFileID: FileID?,
        variantVisibility: LilaVisibility,
        into candidates: inout [ResolvedEntity],
        usedTags: inout [Tag],
        tree: LilaModuleTree
    ) {
        if let aliasMods = bindings.moduleAliases[name] {
            for modID in aliasMods {
                addUnique(.module(modID), to: &candidates)
            }
            if !aliasMods.isEmpty, let tags = bindings.moduleAliasTags[name] {
                usedTags.append(contentsOf: tags)
            }
        }
        if let targets = bindings.openedItems[name] {
            for target in targets {
                switch target {
                case .module(let id):
                    addUnique(.module(id), to: &candidates)
                case .declaration(let decl):
                    addUnique(.declaration(decl), to: &candidates)
                }
            }
            if !targets.isEmpty, let tags = bindings.openedItemTags[name] {
                usedTags.append(contentsOf: tags)
            }
        }
        if let unions = bindings.openedUnionVariants[name] {
            for u in unions {
                addUnique(.unionVariant(unionCanonicalName: u, ownerModule: viewerModule, visibility: variantVisibility), to: &candidates)
            }
            if !unions.isEmpty, let tags = bindings.openedUnionVariantTags[name] {
                usedTags.append(contentsOf: tags)
            }
        }
        for openMod in bindings.openedAll {
            if collectFromOpenedModule(openMod, name: name, viewerModule: viewerModule, viewerFileID: viewerFileID, into: &candidates, tree: tree) {
                if let tags = bindings.openedAllTags[openMod] {
                    usedTags.append(contentsOf: tags)
                }
            }
        }
    }

    static func collectFromOpenScope(
        _ scope: LilaOpenScope,
        name: String,
        viewerModule: ModuleID,
        viewerFileID: FileID?,
        into candidates: inout [ResolvedEntity],
        usedTags: inout [OpenOriginTag],
        tree: LilaModuleTree
    ) {
        collectFromOpenBindings(
            scope.bindings,
            name: name,
            viewerModule: viewerModule,
            viewerFileID: viewerFileID,
            variantVisibility: .public,
            into: &candidates,
            usedTags: &usedTags,
            tree: tree
        )
    }

    static func collectFromOpenScope(
        _ scope: LilaOpenScope,
        name: String,
        viewerModule: ModuleID,
        viewerFileID: FileID?,
        into candidates: inout [ResolvedEntity],
        tree: LilaModuleTree
    ) {
        var ignored: [OpenOriginTag] = []
        collectFromOpenScope(scope, name: name, viewerModule: viewerModule, viewerFileID: viewerFileID, into: &candidates, usedTags: &ignored, tree: tree)
    }

    static func lookupUnqualified(
        _ name: String,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        ignoreValueLocals: Bool = false,
        tree: LilaModuleTree,
        openTracker: OpenUsageTracker? = nil
    ) throws -> LookupResult {
        let viewerFileID = openScopeID.flatMap { tree.openScopes[$0].fileID }

        // 1. Local scopes (innermost to outermost)
        for scope in localScopes.reversed() {
            var candidates: [ResolvedEntity] = []
            var localTagIDs: [Int] = []
            if (!ignoreValueLocals && scope.valueLocals.contains(name)) || scope.typeLocals.contains(name) {
                addUnique(.localBinding(name: name), to: &candidates)
            }
            if let whereEntry = scope.whereDecls[name] {
                addUnique(.declaration(whereEntry), to: &candidates)
            }
            for entry in scope.whereDecls.values where entry.kind == .unionDecl {
                if entry.unionVariantNames.contains(name) {
                    addUnique(
                        .unionVariant(unionCanonicalName: entry.canonicalName, ownerModule: moduleID, visibility: .private),
                        to: &candidates
                    )
                }
            }
            collectFromOpenBindings(
                scope.bindings,
                name: name,
                viewerModule: moduleID,
                viewerFileID: viewerFileID,
                variantVisibility: .private,
                into: &candidates,
                usedTags: &localTagIDs,
                tree: tree
            )
            let res = try resolveCandidates(candidates, name: name, in: tree)
            if case .none = res { continue }
            openTracker?.markIDs(localTagIDs)
            return res
        }

        // 2. Enclosing modules (innermost to outermost)
        var cur: ModuleID? = moduleID
        var curOpenScope: OpenScopeID? = openScopeID
        while let id = cur {
            let node = tree.nodes[id]
            var candidates: [ResolvedEntity] = []
            var scopeTags: [OpenOriginTag] = []

            if let childID = node.childModules[name], tree.isModuleVisible(childID, from: moduleID, viewerFileID: viewerFileID) {
                addUnique(.module(childID), to: &candidates)
            }
            if let fid = viewerFileID, let fpChildID = node.fileprivateChildModules[fid]?[name],
               tree.isModuleVisible(fpChildID, from: moduleID, viewerFileID: viewerFileID) {
                addUnique(.module(fpChildID), to: &candidates)
            }
            if let reModID = node.reexportedModules[name], tree.isModuleVisible(reModID, from: moduleID, viewerFileID: viewerFileID) {
                addUnique(.module(reModID), to: &candidates)
            }
            if let decl = node.declarations[name],
               tree.isDeclarationVisible(owner: id, visibility: decl.visibility, declFileID: decl.fileID, from: moduleID, viewerFileID: viewerFileID) {
                addUnique(.declaration(decl), to: &candidates)
            }
            if let fid = viewerFileID, let fpDecl = node.fileprivateDeclarations[fid]?[name],
               tree.isDeclarationVisible(owner: id, visibility: fpDecl.visibility, declFileID: fpDecl.fileID, from: moduleID, viewerFileID: viewerFileID) {
                addUnique(.declaration(fpDecl), to: &candidates)
            }
            if let reDecl = node.reexportedDecls[name],
               tree.isDeclarationVisible(owner: reDecl.ownerModule, visibility: reDecl.visibility, declFileID: reDecl.fileID, from: moduleID, viewerFileID: viewerFileID) {
                addUnique(.declaration(reDecl), to: &candidates)
            }
            for decl in node.declarations.values where decl.kind == .unionDecl {
                if tree.isDeclarationVisible(owner: id, visibility: decl.visibility, declFileID: decl.fileID, from: moduleID, viewerFileID: viewerFileID),
                   decl.unionVariantNames.contains(name) {
                    addUnique(
                        .unionVariant(unionCanonicalName: decl.canonicalName, ownerModule: id, visibility: decl.visibility),
                        to: &candidates
                    )
                }
            }
            if let fid = viewerFileID, let fpDecls = node.fileprivateDeclarations[fid] {
                for decl in fpDecls.values where decl.kind == .unionDecl {
                    if decl.unionVariantNames.contains(name) {
                        addUnique(
                            .unionVariant(unionCanonicalName: decl.canonicalName, ownerModule: id, visibility: decl.visibility),
                            to: &candidates
                        )
                    }
                }
            }
            for decl in node.reexportedDecls.values where decl.kind == .unionDecl {
                if tree.isDeclarationVisible(owner: decl.ownerModule, visibility: decl.visibility, declFileID: decl.fileID, from: moduleID, viewerFileID: viewerFileID),
                   decl.unionVariantNames.contains(name) {
                    addUnique(
                        .unionVariant(unionCanonicalName: decl.canonicalName, ownerModule: decl.ownerModule, visibility: decl.visibility),
                        to: &candidates
                    )
                }
            }
            while let sID = curOpenScope, tree.openScopes[sID].moduleID == id {
                collectFromOpenScope(tree.openScopes[sID], name: name, viewerModule: moduleID, viewerFileID: viewerFileID, into: &candidates, usedTags: &scopeTags, tree: tree)
                curOpenScope = tree.openScopes[sID].parent
            }
            // §1.2: Entry file shares one lookup scope with the top-level module names.
            if node.isEntry, let topID = tree.nodes[tree.rootID].childModules[name] {
                addUnique(.module(topID), to: &candidates)
            }

            let res = try resolveCandidates(candidates, name: name, in: tree)
            if case .none = res {
                cur = node.parent
                continue
            }
            openTracker?.markModuleTags(scopeTags)
            return res
        }

        // 3. Top-level modules (visible everywhere, except stdlib does not see user top-level modules)
        if let topID = tree.nodes[tree.rootID].childModules[name],
           !(tree.nodes[moduleID].isStdlib && !tree.nodes[topID].isStdlib) {
            return .module(topID)
        }

        // 4. Implicit lower-precedence `std.prelude` fallback
        if let preludeID = tree.preludeModuleID, moduleID != preludeID {
            var preludeCandidates: [ResolvedEntity] = []
            collectFromOpenedModule(preludeID, name: name, viewerModule: moduleID, viewerFileID: viewerFileID, into: &preludeCandidates, tree: tree)
            let preludeRes = try resolveCandidates(preludeCandidates, name: name, in: tree)
            if case .none = preludeRes {} else {
                return preludeRes
            }
        }

        return .none
    }

    static func allVisibleModulesMap(
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        tree: LilaModuleTree
    ) -> [String: Set<ModuleID>] {
        var map: [String: Set<ModuleID>] = [:]
        let viewerFileID = openScopeID.flatMap { tree.openScopes[$0].fileID }
        func record(_ name: String, _ id: ModuleID) {
            map[name, default: []].insert(id)
        }
        func recordOpened(_ openMod: ModuleID) {
            for (name, childID) in tree.nodes[openMod].childModules {
                if tree.isModuleVisible(childID, from: moduleID, viewerFileID: viewerFileID) {
                    record(name, childID)
                }
            }
            for (name, childID) in tree.nodes[openMod].reexportedModules {
                if tree.isModuleVisible(childID, from: moduleID, viewerFileID: viewerFileID) {
                    record(name, childID)
                }
            }
        }
        func recordBindings<Tag: Hashable & Sendable>(_ bindings: OpenBindings<Tag>) {
            for openMod in bindings.openedAll {
                recordOpened(openMod)
            }
            for (alias, ids) in bindings.moduleAliases {
                for id in ids { record(alias, id) }
            }
            for (name, targets) in bindings.openedItems {
                for target in targets {
                    if case .module(let id) = target { record(name, id) }
                }
            }
        }
        for scope in localScopes {
            recordBindings(scope.bindings)
        }
        let viewerIsStdlib = tree.nodes[moduleID].isStdlib
        var cur: ModuleID? = moduleID
        var curOpenScope: OpenScopeID? = openScopeID
        while let id = cur {
            let node = tree.nodes[id]
            for (name, childID) in node.childModules where tree.isModuleVisible(childID, from: moduleID, viewerFileID: viewerFileID) {
                if id == tree.rootID && viewerIsStdlib && !tree.nodes[childID].isStdlib {
                    continue
                }
                record(name, childID)
            }
            if let fid = viewerFileID, let fpMods = node.fileprivateChildModules[fid] {
                for (name, childID) in fpMods where tree.isModuleVisible(childID, from: moduleID, viewerFileID: viewerFileID) {
                    record(name, childID)
                }
            }
            for (name, childID) in node.reexportedModules where tree.isModuleVisible(childID, from: moduleID, viewerFileID: viewerFileID) {
                record(name, childID)
            }
            while let sID = curOpenScope, tree.openScopes[sID].moduleID == id {
                let s = tree.openScopes[sID]
                recordBindings(s.bindings)
                curOpenScope = s.parent
            }
            cur = node.parent
        }
        for (name, topID) in tree.nodes[tree.rootID].childModules {
            if viewerIsStdlib && !tree.nodes[topID].isStdlib {
                continue
            }
            record(name, topID)
        }
        return map
    }

    static func checkLocalBindingDoesNotShadowVisibleModule(
        _ name: String,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        tree: LilaModuleTree
    ) throws {
        let visible = allVisibleModulesMap(in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree)
        if visible[name] != nil {
            throw LilaCompileError.nameShadowsModule(name: name, module: name)
        }
    }

}
