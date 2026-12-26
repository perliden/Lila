// ModuleTreeBuilder.swift
//
// Pass 1 of module compilation: building the logical module tree, resolving
// `open` directives and re-exports, and lexical/opened symbol lookup.

import Foundation

/// A file-level module header that will be registered into the logical module tree.
private struct FileModuleEntry {
    let file: LilaParsedFile
    let visibility: LilaVisibility?
    let path: [String]
    let body: [LilaStmt]
    let stmtIndexOffset: Int
    let isStdlib: Bool
    let strictness: LilaStrictnessLevel
}

/// A user file without a module header: either the sole entry file or an error candidate.
private struct EntryFileCandidate {
    let file: LilaParsedFile
    let strictness: LilaStrictnessLevel
    let body: [LilaStmt]
    let stmtIndexOffset: Int
}

/// A module body queued for statement collection after all headers are registered.
private struct PendingModuleBody {
    let moduleID: ModuleID
    let openScopeID: OpenScopeID
    let fileID: FileID
    let statements: [LilaStmt]
    let spans: SourceSpanTable
    let stmtIndexOffset: Int
}

private struct InlineModuleTarget {
    let moduleID: ModuleID
    let openScopeID: OpenScopeID
}

private enum PublicOpenVisitState {
    case unvisited
    case visiting
    case visited
}

extension LilaModuleSystem {
    // MARK: - Pass 1: Module Tree Construction

    private static func checkDirectoryModuleAlignment(
        moduleFiles: [FileModuleEntry],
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
        for file in stdlibFiles + userFiles {
            guard let source = file.source else { continue }
            for key in [file.spans.file, file.filePath, file.name].compactMap({ $0 }) {
                tree.fileSources[key] = source
                tree.fileTokens[key] = file.tokens
            }
        }
        // Keep exact parser-produced syntax spans for user files. Stdlib bodies are
        // intentionally excluded so diagnostics caused inside stdlib helpers localize
        // to the user call site via the VM call stack.
        for file in userFiles {
            for (span, nodes) in file.spans.syntaxNodesByStatementSpan {
                tree.syntaxNodesByStatementSpan[span] = nodes
            }
        }

        var entryCandidates: [EntryFileCandidate] = []
        var moduleFiles: [FileModuleEntry] = []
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
            if let first = remaining.first, case .strictnessDirective(let lvl) = first.unwrappingDocAndAllow.stmt {
                explicitStrictness = lvl
                remaining = remaining.dropFirst()
                strippedCount += 1
            }
            if let next = remaining.first, case .moduleHeader(let vis, let path) = next.unwrappingDocAndAllow.stmt {
                strippedCount += 1
                return (explicitStrictness, (vis, path), Array(remaining.dropFirst()), strippedCount)
            }
            return (explicitStrictness, nil, Array(remaining), strippedCount)
        }

        for file in stdlibFiles {
            let parsed = stripLeadingDirectives(file.statements)
            if let header = parsed.header {
                let effectiveStrictness = parsed.strictness ?? .easy
                moduleFiles.append(
                    FileModuleEntry(
                        file: file,
                        visibility: header.vis,
                        path: header.path,
                        body: parsed.remaining,
                        stmtIndexOffset: parsed.strippedCount,
                        isStdlib: true,
                        strictness: effectiveStrictness
                    )
                )
            }
        }

        for file in userFiles {
            let parsed = stripLeadingDirectives(file.statements)
            let effectiveStrictness = parsed.strictness ?? defaultStrictness
            if let header = parsed.header {
                moduleFiles.append(
                    FileModuleEntry(
                        file: file,
                        visibility: header.vis,
                        path: header.path,
                        body: parsed.remaining,
                        stmtIndexOffset: parsed.strippedCount,
                        isStdlib: isFileUnderStdlib(file),
                        strictness: effectiveStrictness
                    )
                )
            } else {
                entryCandidates.append(
                    EntryFileCandidate(
                        file: file,
                        strictness: effectiveStrictness,
                        body: parsed.remaining,
                        stmtIndexOffset: parsed.strippedCount
                    )
                )
            }
        }

        if entryCandidates.count > 1 {
            throw LilaCompileError.multipleEntryFiles(entryCandidates.map(\.file.name))
        }
        if entryCandidates.isEmpty && requireEntryFile {
            throw LilaCompileError.noEntryFile
        }

        checkDirectoryModuleAlignment(
            moduleFiles: moduleFiles,
            entryFile: entryCandidates.first?.file,
            sourceRoot: sourceRoot,
            stdlibRootPath: stdlibRootPath,
            into: &tree.buildWarnings
        )

        // First, register all file-level module headers (merging shared paths & creating implicit parents).
        var pendingModuleBodies: [PendingModuleBody] = []
        for mf in moduleFiles {
            pendingModuleBodies.append(try registerFileLevelModule(mf, into: &tree))
        }

        // Create the entry module if present.
        if let entryCandidate = entryCandidates.first {
            pendingModuleBodies.append(registerEntryModule(entryCandidate, into: &tree))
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

    /// Appends user files to a frozen stdlib-only module tree (from the stdlib
    /// resolution snapshot), preserving stdlib node/ID/open-scope prefixes and
    /// rebuilding only the combined open/reexport view. Returns nil when the
    /// overlay cannot safely preserve legacy semantics (caller falls back).
    static func buildModuleTreeOverlay(
        baseTree: LilaModuleTree,
        userFiles: [LilaParsedFile],
        requireEntryFile: Bool,
        sourceRoot: String? = nil,
        stdlibRootPath: String? = nil,
        isInteractiveRoot: Bool = false,
        defaultStrictness: LilaStrictnessLevel = .easy
    ) throws -> LilaModuleTree? {
        func stripLeadingDirectives(_ statements: [LilaStmt]) -> (strictness: LilaStrictnessLevel?, header: (vis: LilaVisibility?, path: [String])?, remaining: [LilaStmt], strippedCount: Int) {
            var remaining = statements[...]
            var strippedCount = 0
            var explicitStrictness: LilaStrictnessLevel? = nil
            if let first = remaining.first, case .strictnessDirective(let lvl) = first.unwrappingDocAndAllow.stmt {
                explicitStrictness = lvl
                remaining = remaining.dropFirst()
                strippedCount += 1
            }
            if let next = remaining.first, case .moduleHeader(let vis, let path) = next.unwrappingDocAndAllow.stmt {
                strippedCount += 1
                return (explicitStrictness, (vis, path), Array(remaining.dropFirst()), strippedCount)
            }
            return (explicitStrictness, nil, Array(remaining), strippedCount)
        }

        let stdlibRootComps = stdlibRootPath.map { URL(fileURLWithPath: $0).standardizedFileURL.pathComponents }
        func isFileUnderStdlib(_ file: LilaParsedFile) -> Bool {
            guard let stdComps = stdlibRootComps, let path = file.filePath, !path.isEmpty else {
                return false
            }
            let fileComps = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
            return fileComps.starts(with: stdComps) && fileComps.count > stdComps.count
        }

        // Preflight: any user module header colliding with an existing stdlib
        // top-level module must go through the legacy path to preserve exact
        // reserved-name/merge diagnostics.
        for file in userFiles {
            if isFileUnderStdlib(file) { return nil }
            let parsed = stripLeadingDirectives(file.statements)
            if let header = parsed.header, let first = header.path.first,
               baseTree.nodes[baseTree.rootID].childModules[first] != nil {
                return nil
            }
        }
        guard let frozenOpenDirectives = frozenOpenDirectivesForOverlay(in: baseTree) else {
            return nil
        }
        let stdlibNodeCount = baseTree.nodes.count
        let stdlibOpenScopeCount = baseTree.openScopes.count

        var tree = baseTree
        for file in userFiles {
            guard let source = file.source else { continue }
            for key in [file.spans.file, file.filePath, file.name].compactMap({ $0 }) {
                tree.fileSources[key] = source
                tree.fileTokens[key] = file.tokens
            }
        }
        for file in userFiles {
            for (span, nodes) in file.spans.syntaxNodesByStatementSpan {
                tree.syntaxNodesByStatementSpan[span] = nodes
            }
        }

        var entryCandidates: [EntryFileCandidate] = []
        var moduleFiles: [FileModuleEntry] = []
        for file in userFiles {
            let parsed = stripLeadingDirectives(file.statements)
            let effectiveStrictness = parsed.strictness ?? defaultStrictness
            if let header = parsed.header {
                moduleFiles.append(
                    FileModuleEntry(
                        file: file,
                        visibility: header.vis,
                        path: header.path,
                        body: parsed.remaining,
                        stmtIndexOffset: parsed.strippedCount,
                        isStdlib: false,
                        strictness: effectiveStrictness
                    )
                )
            } else {
                entryCandidates.append(
                    EntryFileCandidate(
                        file: file,
                        strictness: effectiveStrictness,
                        body: parsed.remaining,
                        stmtIndexOffset: parsed.strippedCount
                    )
                )
            }
        }
        if entryCandidates.count > 1 {
            throw LilaCompileError.multipleEntryFiles(entryCandidates.map(\.file.name))
        }
        if entryCandidates.isEmpty && requireEntryFile {
            throw LilaCompileError.noEntryFile
        }
        checkDirectoryModuleAlignment(
            moduleFiles: moduleFiles,
            entryFile: entryCandidates.first?.file,
            sourceRoot: sourceRoot,
            stdlibRootPath: stdlibRootPath,
            into: &tree.buildWarnings
        )
        var pendingModuleBodies: [PendingModuleBody] = []
        for mf in moduleFiles {
            pendingModuleBodies.append(try registerFileLevelModule(mf, into: &tree))
        }
        if let entryCandidate = entryCandidates.first {
            pendingModuleBodies.append(registerEntryModule(entryCandidate, into: &tree))
        }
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
        guard validateOverlayNewNodesAndScopes(
            in: tree,
            stdlibNodeCount: stdlibNodeCount,
            stdlibOpenScopeCount: stdlibOpenScopeCount
        ) else {
            return nil
        }
        // Reuse the frozen stdlib open scopes, bindings, and reexport tables;
        // resolve and propagate only the newly added user scopes/edges.
        try resolveOverlayModuleOpens(
            in: &tree,
            frozenDirectives: frozenOpenDirectives,
            stdlibNodeCount: stdlibNodeCount,
            stdlibOpenScopeCount: stdlibOpenScopeCount
        )
        try validatePostOpenModuleShadowing(
            in: tree,
            nodeRange: stdlibNodeCount..<tree.nodes.count,
            openScopeRange: stdlibOpenScopeCount..<tree.openScopes.count
        )
        return tree
    }

    /// Validates that a frozen stdlib tree carries complete resolved open-edge
    /// metadata matching its raw directives, or returns nil to force fallback.
    private static func frozenOpenDirectivesForOverlay(
        in baseTree: LilaModuleTree
    ) -> [ResolvedOpenDirective]? {
        guard baseTree.entryModuleID == nil, baseTree.entryOpenScopeID == nil else { return nil }
        let nodeCount = baseTree.nodes.count
        guard nodeCount >= 1 else { return nil }
        for idx in 1..<nodeCount where !baseTree.nodes[idx].isStdlib {
            return nil
        }
        guard let frozen = baseTree.resolvedOpenDirectives else { return nil }
        var cursor = 0
        for scopeIdx in 0..<baseTree.openScopes.count {
            let scope = baseTree.openScopes[scopeIdx]
            guard scope.moduleID > 0, scope.moduleID < nodeCount else { return nil }
            for (dirIdx, raw) in scope.rawOpens.enumerated() {
                guard cursor < frozen.count else { return nil }
                let edge = frozen[cursor]
                guard edge.scopeIdx == scopeIdx,
                      edge.directiveIndex == dirIdx,
                      edge.directive == raw,
                      edge.targetID > 0,
                      edge.targetID < nodeCount,
                      baseTree.nodes[edge.targetID].isStdlib else {
                    return nil
                }
                cursor += 1
            }
        }
        guard cursor == frozen.count else { return nil }
        return frozen
    }

    /// Ensures every newly added node/scope is user-owned and appended after
    /// the frozen stdlib ranges before incremental open resolution mutates them.
    private static func validateOverlayNewNodesAndScopes(
        in tree: LilaModuleTree,
        stdlibNodeCount: Int,
        stdlibOpenScopeCount: Int
    ) -> Bool {
        guard stdlibNodeCount >= 1,
              stdlibNodeCount <= tree.nodes.count,
              stdlibOpenScopeCount <= tree.openScopes.count else {
            return false
        }
        for nodeIdx in stdlibNodeCount..<tree.nodes.count where tree.nodes[nodeIdx].isStdlib {
            return false
        }
        for scopeIdx in stdlibOpenScopeCount..<tree.openScopes.count {
            let scope = tree.openScopes[scopeIdx]
            guard scope.moduleID >= stdlibNodeCount, scope.moduleID < tree.nodes.count else {
                return false
            }
            if let parent = scope.parent {
                guard parent >= stdlibOpenScopeCount, parent < scopeIdx else { return false }
            }
        }
        return true
    }

    /// Registers one file-level module header, creating implicit ancestor nodes as needed.
    private static func registerFileLevelModule(
        _ mf: FileModuleEntry,
        into tree: inout LilaModuleTree
    ) throws -> PendingModuleBody {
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
        return PendingModuleBody(
            moduleID: parentID,
            openScopeID: fileOpenScopeID,
            fileID: fileID,
            statements: mf.body,
            spans: mf.file.spans,
            stmtIndexOffset: mf.stmtIndexOffset
        )
    }

    /// Creates the synthetic `<entry>` module backing the single entry file.
    private static func registerEntryModule(
        _ candidate: EntryFileCandidate,
        into tree: inout LilaModuleTree
    ) -> PendingModuleBody {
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
        entryNode.strictness = candidate.strictness
        tree.nodes.append(entryNode)
        tree.entryModuleID = entryID
        let entryOpenScopeID = tree.createOpenScope(
            moduleID: entryID,
            parent: nil,
            fileID: entryFileID,
            strictness: candidate.strictness
        )
        tree.entryOpenScopeID = entryOpenScopeID
        return PendingModuleBody(
            moduleID: entryID,
            openScopeID: entryOpenScopeID,
            fileID: entryFileID,
            statements: candidate.body,
            spans: candidate.file.spans,
            stmtIndexOffset: candidate.stmtIndexOffset
        )
    }

    private static func validateModuleSegmentName(_ name: String) throws {
        if LilaType.builtInTypeNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInType(name)
        }
        if LilaType.builtInTypespecNames.contains(name) {
            throw LilaCompileError.cannotRedefineBuiltInTypespec(name)
        }
    }

    /// Returns all module names lexically visible from `moduleID` before `open`s are resolved.
    private static func lexicallyVisibleModules(from moduleID: ModuleID, fileID: FileID? = nil, in tree: LilaModuleTree) -> [(name: String, id: ModuleID)] {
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

    private static func collectPatternBindingNames(_ pattern: LilaPattern, into names: inout [String]) {
        switch pattern {
        case .identifier(let name), .binding(let name), .mutableBinding(let name):
            names.append(name)
        case .tuple(let subs):
            for sub in subs { collectPatternBindingNames(sub, into: &names) }
        case .variant(_, _, let subs):
            for sub in subs { collectPatternBindingNames(sub, into: &names) }
        case .wildcard, .intLiteral, .boolLiteral, .stringLiteral:
            break
        }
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
            let stmtSyntaxContext = stmtSpan.flatMap {
                syntaxDiagnosticContext(forStatementSpan: $0, in: tree)
            } ?? syntaxDiagnosticContext(forRawStatement: rawStmt, in: tree)
            let (doc, stmtAllow, stmt) = rawStmt.unwrappingDocAndAllow
            let hasDoc = isNonEmptyLilaDocComment(doc)
            let scopeAllow = tree.openScopes[openScopeID].allowedWarnings
            let effectiveAllow = scopeAllow.union(stmtAllow)
            let storedStmt: LilaStmt = stmtAllow.isEmpty
                ? stmt
                : .allowWarnings(AllowWarningsPayload(allowedWarnings: stmtAllow, stmt: stmt))
            do {
            switch stmt {
            case .strictnessDirective:
                throw LilaCompileError.strictnessNotAllowed(
                    "'@strictness' is only allowed as the first directive in a file or on an inline 'module' declaration"
                )

            case .documented, .allowWarnings:
                break

            case .moduleHeader:
                // Already stripped at index 0; any other placement is rejected in parser.
                break

            case .openDecl(let isPublic, let path, let kind):
                tree.openScopes[openScopeID].rawOpens.append(
                    RawOpenDirective(isPublic: isPublic, path: path, kind: kind, allowedWarnings: effectiveAllow)
                )

            case .moduleDecl(let visibility, let path, let body, let explicitStrictness):
                let target = try declareInlineModulePath(
                    path,
                    visibility: visibility,
                    hasDoc: hasDoc,
                    from: moduleID,
                    openScopeID: openScopeID,
                    explicitStrictness: explicitStrictness,
                    allowedWarnings: effectiveAllow,
                    effectiveFileID: effectiveFileID,
                    tree: &tree
                )
                try collectStatements(
                    body,
                    into: target.moduleID,
                    openScopeID: target.openScopeID,
                    fileID: effectiveFileID,
                    tree: &tree,
                    isInteractiveRoot: false
                )

            case .varDecl(let name, _, _):
                guard tree.nodes[moduleID].isEntry else {
                    throw LilaCompileError.moduleLevelVarNotSupported(name)
                }
                try recordDeclaredStatement(
                    storedStmt,
                    name: name,
                    kind: .varDecl,
                    visibility: .private,
                    hasDoc: hasDoc,
                    allowedWarnings: effectiveAllow,
                    stmtSpan: stmtSpan,
                    into: moduleID,
                    openScopeID: openScopeID,
                    tree: &tree
                )

            case .letDecl(let vis, let name, _, _):
                try recordDeclaredStatement(
                    storedStmt, name: name, kind: .letDecl, visibility: vis,
                    hasDoc: hasDoc, allowedWarnings: effectiveAllow, stmtSpan: stmtSpan,
                    into: moduleID, openScopeID: openScopeID, tree: &tree
                )

            case .letDestructure(let vis, let pattern, _, _):
                var boundNames: [String] = []
                Self.collectPatternBindingNames(pattern, into: &boundNames)
                for name in boundNames {
                    try registerModuleDeclaration(
                        name: name,
                        kind: .letDecl,
                        visibility: vis,
                        unionVariants: [],
                        hasDocComment: hasDoc,
                        allowedWarnings: effectiveAllow,
                        span: stmtSpan,
                        into: moduleID,
                        openScopeID: openScopeID,
                        tree: &tree
                    )
                }
                tree.nodes[moduleID].childDeclOrder.append(.statement(storedStmt, openScopeID: openScopeID))

            case .funcDecl(let vis, let ann, _, let name, _, _, _, _, _, _):
                try recordDeclaredStatement(
                    storedStmt, name: name, kind: .funcDecl, visibility: vis,
                    hasDoc: hasDoc, allowedWarnings: effectiveAllow.union(ann.allowedWarnings), stmtSpan: stmtSpan,
                    into: moduleID, openScopeID: openScopeID, tree: &tree
                )

            case .structDecl(let vis, _, let name, _, _, _, _):
                try recordDeclaredStatement(
                    storedStmt, name: name, kind: .structDecl, visibility: vis,
                    hasDoc: hasDoc, allowedWarnings: effectiveAllow, stmtSpan: stmtSpan,
                    into: moduleID, openScopeID: openScopeID, tree: &tree
                )

            case .unionDecl(let vis, let ann, let name, _, _, let variants, _, _, _):
                try recordDeclaredStatement(
                    storedStmt, name: name, kind: .unionDecl, visibility: vis,
                    unionVariants: variants.map(\.name),
                    hasDoc: hasDoc, allowedWarnings: effectiveAllow.union(ann.allowedWarnings), stmtSpan: stmtSpan,
                    into: moduleID, openScopeID: openScopeID, tree: &tree
                )

            case .objectDecl(let vis, let ann, _, _, _, let name, _, _, _, _, _, _, _, _, _):
                try recordDeclaredStatement(
                    storedStmt, name: name, kind: .objectDecl, visibility: vis,
                    hasDoc: hasDoc, allowedWarnings: effectiveAllow.union(ann.allowedWarnings), stmtSpan: stmtSpan,
                    into: moduleID, openScopeID: openScopeID, tree: &tree
                )

            case .newtypeDecl(let vis, let name, _, _):
                try recordDeclaredStatement(
                    storedStmt, name: name, kind: .newtypeDecl, visibility: vis,
                    hasDoc: hasDoc, allowedWarnings: effectiveAllow, stmtSpan: stmtSpan,
                    into: moduleID, openScopeID: openScopeID, tree: &tree
                )

            case .aliasDecl(let vis, let name, _),
                 .aliasTypeDecl(let vis, let name, _),
                 .genericAliasDecl(let vis, let name, _, _):
                try recordDeclaredStatement(
                    storedStmt, name: name, kind: .aliasDecl, visibility: vis,
                    hasDoc: hasDoc, allowedWarnings: effectiveAllow, stmtSpan: stmtSpan,
                    into: moduleID, openScopeID: openScopeID, tree: &tree
                )

            case .typespecDecl(let vis, let name, _, _, _, _):
                try recordDeclaredStatement(
                    storedStmt, name: name, kind: .typespecDecl, visibility: vis,
                    hasDoc: hasDoc, allowedWarnings: effectiveAllow, stmtSpan: stmtSpan,
                    into: moduleID, openScopeID: openScopeID, tree: &tree
                )

            case .comptimeBlock:
                tree.nodes[moduleID].childDeclOrder.append(.statement(storedStmt, openScopeID: openScopeID))
            case .comptimeIf:
                try recordInteractiveStatement(storedStmt, label: "comptime if", stmtSpan: stmtSpan, isInteractiveRoot: isInteractiveRoot, into: moduleID, openScopeID: openScopeID, tree: &tree)
            case .comptimeMatch:
                try recordInteractiveStatement(storedStmt, label: "comptime match", stmtSpan: stmtSpan, isInteractiveRoot: isInteractiveRoot, into: moduleID, openScopeID: openScopeID, tree: &tree)

            case .ifElse:
                try recordInteractiveStatement(storedStmt, label: "if", isInteractiveRoot: isInteractiveRoot, into: moduleID, openScopeID: openScopeID, tree: &tree)
            case .matchStmt:
                try recordInteractiveStatement(storedStmt, label: "match", isInteractiveRoot: isInteractiveRoot, into: moduleID, openScopeID: openScopeID, tree: &tree)
            case .whileLoop:
                try recordInteractiveStatement(storedStmt, label: "while", isInteractiveRoot: isInteractiveRoot, into: moduleID, openScopeID: openScopeID, tree: &tree)
            case .forLoop, .forRangeLoop, .forEachLoop, .forEachPatternLoop:
                try recordInteractiveStatement(storedStmt, label: "for", isInteractiveRoot: isInteractiveRoot, into: moduleID, openScopeID: openScopeID, tree: &tree)
            case .breakStmt:
                try recordInteractiveStatement(storedStmt, label: "break", isInteractiveRoot: isInteractiveRoot, into: moduleID, openScopeID: openScopeID, tree: &tree)
            case .continueStmt:
                try recordInteractiveStatement(storedStmt, label: "continue", isInteractiveRoot: isInteractiveRoot, into: moduleID, openScopeID: openScopeID, tree: &tree)
            case .closureDecl:
                try recordInteractiveStatement(storedStmt, label: "closure", isInteractiveRoot: isInteractiveRoot, into: moduleID, openScopeID: openScopeID, tree: &tree)
            case .stmtWithWhere:
                try recordInteractiveStatement(storedStmt, label: "where", isInteractiveRoot: isInteractiveRoot, into: moduleID, openScopeID: openScopeID, tree: &tree)
            case .returnStmt:
                try recordInteractiveStatement(storedStmt, label: "return", isInteractiveRoot: isInteractiveRoot, into: moduleID, openScopeID: openScopeID, tree: &tree)
            case .block:
                try recordInteractiveStatement(storedStmt, label: "block", isInteractiveRoot: isInteractiveRoot, into: moduleID, openScopeID: openScopeID, tree: &tree)
            case .assignment(let name, _):
                try recordInteractiveStatement(storedStmt, label: "assignment to '\(name)'", isInteractiveRoot: isInteractiveRoot, into: moduleID, openScopeID: openScopeID, tree: &tree)
            case .memberAssignment:
                try recordInteractiveStatement(storedStmt, label: "member assignment", isInteractiveRoot: isInteractiveRoot, into: moduleID, openScopeID: openScopeID, tree: &tree)
            case .subscriptAssignment:
                try recordInteractiveStatement(storedStmt, label: "subscript assignment", isInteractiveRoot: isInteractiveRoot, into: moduleID, openScopeID: openScopeID, tree: &tree)
            case .expr:
                try recordInteractiveStatement(storedStmt, label: "expression statement", isInteractiveRoot: isInteractiveRoot, into: moduleID, openScopeID: openScopeID, tree: &tree)
            }
            } catch let error as LilaCompileError {
                throw attachParserDiagnosticSpanIfNeeded(error, context: stmtSyntaxContext)
            }
        }
    }

    /// Registers a declaration statement and appends it to the module body in source order.
    private static func recordDeclaredStatement(
        _ stmt: LilaStmt,
        name: String,
        kind: ModuleDeclKind,
        visibility: LilaVisibility,
        unionVariants: [String] = [],
        hasDoc: Bool,
        allowedWarnings: LilaAllowedWarnings = .empty,
        stmtSpan: SourceSpan?,
        into moduleID: ModuleID,
        openScopeID: OpenScopeID,
        tree: inout LilaModuleTree
    ) throws {
        try registerModuleDeclaration(
            name: name,
            kind: kind,
            visibility: visibility,
            unionVariants: unionVariants,
            hasDocComment: hasDoc,
            allowedWarnings: allowedWarnings,
            span: stmtSpan,
            into: moduleID,
            openScopeID: openScopeID,
            tree: &tree
        )
        tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID))
    }

    /// Accepts an executable top-level statement only for interactive roots.
    private static func recordInteractiveStatement(
        _ stmt: LilaStmt,
        label: String,
        stmtSpan: SourceSpan? = nil,
        isInteractiveRoot: Bool,
        into moduleID: ModuleID,
        openScopeID: OpenScopeID,
        tree: inout LilaModuleTree
    ) throws {
        guard isInteractiveRoot else {
            let err = LilaCompileError.invalidTopLevelStatement(label)
            throw stmtSpan.map { err.withSpan($0) } ?? err
        }
        tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID))
    }

    /// Resolves/creates the nested module path of an inline `module` declaration and returns its body target.
    private static func declareInlineModulePath(
        _ path: [String],
        visibility: LilaVisibility,
        hasDoc: Bool,
        from moduleID: ModuleID,
        openScopeID: OpenScopeID,
        explicitStrictness: LilaStrictnessLevel?,
        allowedWarnings: LilaAllowedWarnings = .empty,
        effectiveFileID: FileID?,
        tree: inout LilaModuleTree
    ) throws -> InlineModuleTarget {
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
        for seg in path {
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
                try validateNewInlineModuleName(seg, under: curParent, viewerFileID: fid, in: tree)
                let created = try createInlineModule(
                    name: seg,
                    parentID: curParent,
                    parentOpenScopeID: curOpenScope,
                    visibility: .fileprivate,
                    ownerFileID: fid,
                    scopeFileID: fid,
                    hasDoc: hasDoc,
                    strictness: resolvedInlineStrictness,
                    allowedWarnings: allowedWarnings,
                    tree: &tree
                )
                curParent = created.moduleID
                curOpenScope = created.openScopeID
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
                tree.nodes[existingID].hasDocComment = tree.nodes[existingID].hasDocComment || hasDoc
                tree.nodes[existingID].strictness = resolvedInlineStrictness
                tree.nodes[existingID].allowedWarnings = tree.nodes[existingID].allowedWarnings.union(allowedWarnings)
                tree.openScopes[curOpenScope].inlineChildModules[seg] = existingID
                let nextOpenScope = tree.createOpenScope(
                    moduleID: existingID,
                    parent: curOpenScope,
                    fileID: effectiveFileID,
                    strictness: resolvedInlineStrictness,
                    allowedWarnings: allowedWarnings
                )
                curOpenScope = nextOpenScope
                curParent = existingID
            } else {
                if let fid = effectiveFileID, tree.nodes[curParent].fileprivateChildModules[fid]?[seg] != nil {
                    throw LilaCompileError.duplicateDeclaration(seg)
                }
                try validateNewInlineModuleName(seg, under: curParent, viewerFileID: effectiveFileID, in: tree)
                let created = try createInlineModule(
                    name: seg,
                    parentID: curParent,
                    parentOpenScopeID: curOpenScope,
                    visibility: visibility,
                    ownerFileID: nil,
                    scopeFileID: effectiveFileID,
                    hasDoc: hasDoc,
                    strictness: resolvedInlineStrictness,
                    allowedWarnings: allowedWarnings,
                    tree: &tree
                )
                curParent = created.moduleID
                curOpenScope = created.openScopeID
            }
        }
        return InlineModuleTarget(moduleID: curParent, openScopeID: curOpenScope)
    }

    private static func validateNewInlineModuleName(
        _ seg: String,
        under parentID: ModuleID,
        viewerFileID: FileID?,
        in tree: LilaModuleTree
    ) throws {
        if tree.nodes[parentID].isEntry, tree.nodes[tree.rootID].childModules[seg] != nil {
            throw LilaCompileError.nameShadowsModule(name: seg, module: seg)
        }
        if let ancestorCollision = findAncestorNamed(seg, from: parentID, in: tree) {
            throw LilaCompileError.nameShadowsModule(name: seg, module: ancestorCollision)
        }
        for (visName, _) in lexicallyVisibleModules(from: parentID, fileID: viewerFileID, in: tree) where visName == seg {
            throw LilaCompileError.nameShadowsModule(name: seg, module: visName)
        }
    }

    private static func createInlineModule(
        name: String,
        parentID: ModuleID,
        parentOpenScopeID: OpenScopeID,
        visibility: LilaVisibility,
        ownerFileID: FileID?,
        scopeFileID: FileID?,
        hasDoc: Bool,
        strictness: LilaStrictnessLevel,
        allowedWarnings: LilaAllowedWarnings = .empty,
        tree: inout LilaModuleTree
    ) throws -> InlineModuleTarget {
        if visibility == .fileprivate && ownerFileID == nil {
            throw LilaCompileError.fileprivateNotAllowed("inline module '\(name)'")
        }
        let newID = tree.nodes.count
        let parentNode = tree.nodes[parentID]
        let prefix = parentNode.canonicalMemberName(name, visibility: visibility, fileID: ownerFileID)
        var node = LilaModuleNode(
            id: newID,
            name: name,
            path: parentNode.path + [name],
            canonicalPrefix: prefix,
            visibility: visibility,
            parent: parentID,
            isEntry: false,
            ownerFileID: ownerFileID,
            isStdlib: parentNode.isStdlib,
            hasInlineDeclaration: true,
            hasFileLevelContribution: false
        )
        node.hasDocComment = hasDoc
        node.strictness = strictness
        node.allowedWarnings = allowedWarnings
        let nextOpenScope = tree.createOpenScope(
            moduleID: newID,
            parent: parentOpenScopeID,
            fileID: scopeFileID,
            strictness: strictness,
            allowedWarnings: allowedWarnings
        )
        tree.nodes.append(node)
        if visibility == .fileprivate, let fid = ownerFileID {
            tree.nodes[parentID].fileprivateChildModules[fid, default: [:]][name] = newID
        } else {
            tree.nodes[parentID].childModules[name] = newID
        }
        tree.nodes[parentID].childDeclOrder.append(.submodule(newID))
        tree.openScopes[parentOpenScopeID].inlineChildModules[name] = newID
        return InlineModuleTarget(moduleID: newID, openScopeID: nextOpenScope)
    }

    private static func findAncestorNamed(_ name: String, from moduleID: ModuleID, in tree: LilaModuleTree) -> String? {
        var cur: ModuleID? = moduleID
        while let id = cur {
            if !tree.nodes[id].isEntry && id != tree.rootID && tree.nodes[id].name == name {
                return tree.nodes[id].canonicalPrefix
            }
            cur = tree.nodes[id].parent
        }
        return nil
    }

    private static func registerModuleDeclaration(
        name: String,
        kind: ModuleDeclKind,
        visibility: LilaVisibility,
        unionVariants: [String],
        hasDocComment: Bool = false,
        allowedWarnings: LilaAllowedWarnings = .empty,
        span: SourceSpan? = nil,
        into moduleID: ModuleID,
        openScopeID: OpenScopeID,
        tree: inout LilaModuleTree
    ) throws {
        try validateModuleSegmentName(name)
        let fileID = tree.openScopes[openScopeID].fileID
        if visibility == .fileprivate && fileID == nil {
            throw LilaCompileError.fileprivateNotAllowed("declaration '\(name)'")
        }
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
            hasDocComment: hasDocComment,
            allowedWarnings: allowedWarnings
        )
        if visibility == .fileprivate {
            guard let fid = fileID else {
                throw LilaCompileError.fileprivateNotAllowed("declaration '\(name)'")
            }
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
                firstMod = try requireVisibleOpenModule(
                    childID, from: moduleID, viewerFileID: viewerFileID, fullPath: fullPath, in: tree
                )
                break
            }
            if let fid = viewerFileID, let fpChildID = tree.nodes[id].fileprivateChildModules[fid]?[first] {
                firstMod = try requireVisibleOpenModule(
                    fpChildID, from: moduleID, viewerFileID: viewerFileID, fullPath: fullPath, in: tree
                )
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
                currentID = try requireVisibleOpenModule(
                    nextID, from: moduleID, viewerFileID: viewerFileID, fullPath: fullPath, in: tree
                )
            } else if let fid = viewerFileID, let fpNextID = tree.nodes[currentID].fileprivateChildModules[fid]?[seg] {
                currentID = try requireVisibleOpenModule(
                    fpNextID, from: moduleID, viewerFileID: viewerFileID, fullPath: fullPath, in: tree
                )
            } else {
                throw LilaCompileError.invalidOpenPath(fullPath)
            }
        }
        return currentID
    }

    private static func requireVisibleOpenModule(
        _ targetID: ModuleID,
        from viewerID: ModuleID,
        viewerFileID: FileID?,
        fullPath: String,
        in tree: LilaModuleTree
    ) throws -> ModuleID {
        guard tree.isModuleVisible(targetID, from: viewerID, viewerFileID: viewerFileID) else {
            throw LilaCompileError.inaccessibleModule(fullPath)
        }
        return targetID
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
                    appendOpenedItem(.module(childID), localName: localName, tag: itemTag, into: &bindings)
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
                    appendOpenedItem(.declaration(decl), localName: localName, tag: itemTag, into: &bindings)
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

    private static func appendOpenedItem<Tag: Hashable & Sendable>(
        _ target: ResolvedOpenTarget,
        localName: String,
        tag: Tag?,
        into bindings: inout OpenBindings<Tag>
    ) {
        bindings.openedItems[localName, default: []].append(target)
        if let tag {
            bindings.openedItemTags[localName, default: []].append(tag)
        }
    }

    static func resolveAllModuleOpens(in tree: inout LilaModuleTree) throws {
        let scopeCount = tree.openScopes.count
        let resolvedDirectives = try resolveOpenDirectives(
            in: &tree,
            scopeRange: 0..<scopeCount
        )

        // Clear and rebuild re-export tables on all module nodes.
        for i in 0..<tree.nodes.count {
            tree.nodes[i].reexportedDecls = [:]
            tree.nodes[i].reexportedModules = [:]
        }

        let publicEdges = resolvedDirectives.filter { $0.directive.isPublic }
        try validatePublicOpenCycles(publicEdges, in: tree)
        if !publicEdges.isEmpty {
            try propagatePublicOpens(publicEdges, in: &tree)
        }
        try applyResolvedOpenDirectives(resolvedDirectives, in: &tree)
        tree.resolvedOpenDirectives = resolvedDirectives
    }

    /// Applies open resolution only to user scopes appended after the frozen
    /// stdlib prefix, preserving stdlib bindings and reexport tables verbatim.
    private static func resolveOverlayModuleOpens(
        in tree: inout LilaModuleTree,
        frozenDirectives: [ResolvedOpenDirective],
        stdlibNodeCount: Int,
        stdlibOpenScopeCount: Int
    ) throws {
        let newScopeRange = stdlibOpenScopeCount..<tree.openScopes.count
        let newDirectives = try resolveOpenDirectives(
            in: &tree,
            scopeRange: newScopeRange
        )

        // Clear and rebuild re-export tables only on newly added user nodes.
        for i in stdlibNodeCount..<tree.nodes.count {
            tree.nodes[i].reexportedDecls = [:]
            tree.nodes[i].reexportedModules = [:]
        }

        let newPublicEdges = newDirectives.filter { $0.directive.isPublic }
        let combinedPublicEdges = frozenDirectives.filter { $0.directive.isPublic } + newPublicEdges
        try validatePublicOpenCycles(combinedPublicEdges, in: tree)
        if !newPublicEdges.isEmpty {
            try propagatePublicOpens(newPublicEdges, in: &tree)
        }
        try applyResolvedOpenDirectives(newDirectives, in: &tree)
        tree.resolvedOpenDirectives = frozenDirectives + newDirectives
    }

    /// Resolves raw `open` paths in `scopeRange` against the lexical hierarchy and resets those scopes' bindings.
    private static func resolveOpenDirectives(
        in tree: inout LilaModuleTree,
        scopeRange: Range<Int>
    ) throws -> [ResolvedOpenDirective] {
        var resolvedDirectives: [ResolvedOpenDirective] = []
        for idx in scopeRange {
            let modID = tree.openScopes[idx].moduleID
            let fileID = tree.openScopes[idx].fileID
            // Reset resolved tables in case of incremental REPL re-resolution.
            tree.openScopes[idx].bindings = OpenBindings()
            for (dirIdx, dir) in tree.openScopes[idx].rawOpens.enumerated() {
                let targetID = try resolveOpenPath(dir.path, from: modID, viewerFileID: fileID, in: tree)
                resolvedDirectives.append(
                    ResolvedOpenDirective(scopeIdx: idx, directiveIndex: dirIdx, directive: dir, targetID: targetID)
                )
            }
        }
        return resolvedDirectives
    }

    /// Detects cycles in the `public open` member re-export graph (`.all` / `.selective`).
    private static func validatePublicOpenCycles(
        _ publicEdges: [ResolvedOpenDirective],
        in tree: LilaModuleTree
    ) throws {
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
        var visitState: [ModuleID: PublicOpenVisitState] = [:]
        var stack: [ModuleID] = []
        func dfsPublicCycle(_ modID: ModuleID) throws {
            switch visitState[modID] ?? .unvisited {
            case .visited:
                return
            case .visiting:
                if let idx = stack.firstIndex(of: modID) {
                    let cycleNames = (Array(stack[idx...]) + [modID]).map { tree.nodes[$0].canonicalPrefix }
                    throw LilaCompileError.circularReexport(cycleNames)
                }
                throw LilaCompileError.circularReexport([tree.nodes[modID].canonicalPrefix])
            case .unvisited:
                visitState[modID] = .visiting
                stack.append(modID)
                for next in adj[modID] ?? [] {
                    try dfsPublicCycle(next)
                }
                stack.removeLast()
                visitState[modID] = .visited
            }
        }
        for owner in adj.keys.sorted() {
            try dfsPublicCycle(owner)
        }
    }

    private static func exportDecl(
        _ decl: ModuleDeclEntry,
        as exportName: String,
        on ownerID: ModuleID,
        ownerEff: EffectiveVisibility,
        in tree: inout LilaModuleTree
    ) throws -> Bool {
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

    private static func exportModule(
        _ childID: ModuleID,
        as exportName: String,
        on ownerID: ModuleID,
        ownerEff: EffectiveVisibility,
        in tree: inout LilaModuleTree
    ) throws -> Bool {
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

    /// Fixed-point propagation of `public open` re-exports.
    private static func propagatePublicOpens(
        _ publicEdges: [ResolvedOpenDirective],
        in tree: inout LilaModuleTree
    ) throws {
        // Each round advances propagation by at most one edge along the acyclic public-open graph,
        // so a chain with at most `publicEdges.count` owner modules stabilizes within that many rounds.
        let maxRounds = publicEdges.count + 2
        var changed = true
        var round = 0
        while changed && round < maxRounds {
            changed = false
            round += 1
            for entry in publicEdges {
                if try propagatePublicOpenDirective(entry, in: &tree) {
                    changed = true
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

    private static func propagatePublicOpenDirective(
        _ entry: ResolvedOpenDirective,
        in tree: inout LilaModuleTree
    ) throws -> Bool {
        let ownerID = tree.openScopes[entry.scopeIdx].moduleID
        let fileID = tree.openScopes[entry.scopeIdx].fileID
        let ownerEff = tree.effectiveVisibility(ofModule: ownerID)
        let targetNode = tree.nodes[entry.targetID]
        var changed = false

        switch entry.directive.kind {
        case .all:
            for (name, childID) in targetNode.childModules where tree.isModuleVisible(childID, from: ownerID, viewerFileID: fileID) {
                if try exportModule(childID, as: name, on: ownerID, ownerEff: ownerEff, in: &tree) {
                    changed = true
                }
            }
            for (name, childID) in targetNode.reexportedModules where tree.isModuleVisible(childID, from: ownerID, viewerFileID: fileID) {
                if try exportModule(childID, as: name, on: ownerID, ownerEff: ownerEff, in: &tree) {
                    changed = true
                }
            }
            for (name, decl) in targetNode.declarations where tree.isDeclarationVisible(owner: decl.ownerModule, visibility: decl.visibility, declFileID: decl.fileID, from: ownerID, viewerFileID: fileID) {
                if try exportDecl(decl, as: name, on: ownerID, ownerEff: ownerEff, in: &tree) {
                    changed = true
                }
            }
            for (name, decl) in targetNode.reexportedDecls where tree.isDeclarationVisible(owner: decl.ownerModule, visibility: decl.visibility, declFileID: decl.fileID, from: ownerID, viewerFileID: fileID) {
                if try exportDecl(decl, as: name, on: ownerID, ownerEff: ownerEff, in: &tree) {
                    changed = true
                }
            }

        case .moduleAlias(let alias):
            if try exportModule(entry.targetID, as: alias, on: ownerID, ownerEff: ownerEff, in: &tree) {
                changed = true
            }

        case .selective(let items):
            for item in items {
                let exportName = item.alias ?? item.name
                if let childID = targetNode.lookupChildModule(item.name, viewerFileID: fileID) {
                    guard tree.isModuleVisible(childID, from: ownerID, viewerFileID: fileID) else {
                        throw LilaCompileError.inaccessibleModule("\(targetNode.canonicalPrefix).\(item.name)")
                    }
                    if try exportModule(childID, as: exportName, on: ownerID, ownerEff: ownerEff, in: &tree) {
                        changed = true
                    }
                } else if let decl = targetNode.lookupDecl(item.name, viewerFileID: fileID) {
                    guard tree.isDeclarationVisible(owner: decl.ownerModule, visibility: decl.visibility, declFileID: decl.fileID, from: ownerID, viewerFileID: fileID) else {
                        throw LilaCompileError.inaccessibleDeclaration(decl.canonicalName)
                    }
                    if try exportDecl(decl, as: exportName, on: ownerID, ownerEff: ownerEff, in: &tree) {
                        changed = true
                    }
                }
            }
        }
        return changed
    }

    /// Populates file-scoped `open` resolution on every OpenScope (now that all re-exports are known).
    private static func applyResolvedOpenDirectives(
        _ resolvedDirectives: [ResolvedOpenDirective],
        in tree: inout LilaModuleTree
    ) throws {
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

    static func validatePostOpenModuleShadowing(
        in tree: LilaModuleTree,
        nodeRange: Range<Int>? = nil,
        openScopeRange: Range<Int>? = nil
    ) throws {
        let nodesToCheck = nodeRange ?? 1..<tree.nodes.count
        let scopesToCheck = openScopeRange ?? 0..<tree.openScopes.count
        for idx in nodesToCheck {
            let visible = allVisibleModulesMap(in: idx, openScopeID: nil, localScopes: [], tree: tree)
            for (name, _) in tree.nodes[idx].declarations {
                try validateNameDoesNotShadowModule(name, visibleModules: visible[name], allowedModuleID: idx)
            }
            for (childName, childID) in tree.nodes[idx].childModules {
                try validateNameDoesNotShadowModule(childName, visibleModules: visible[childName], allowedModuleID: childID)
            }
        }
        for scopeIdx in scopesToCheck {
            let scope = tree.openScopes[scopeIdx]
            let visible = allVisibleModulesMap(in: scope.moduleID, openScopeID: scope.id, localScopes: [], tree: tree)
            for name in scope.declaredNames {
                try validateNameDoesNotShadowModule(name, visibleModules: visible[name], allowedModuleID: scope.moduleID)
            }
            for (childName, childID) in scope.inlineChildModules {
                try validateNameDoesNotShadowModule(childName, visibleModules: visible[childName], allowedModuleID: childID)
            }
        }
    }

    private static func validateNameDoesNotShadowModule(
        _ name: String,
        visibleModules: Set<ModuleID>?,
        allowedModuleID: ModuleID
    ) throws {
        if let ids = visibleModules, ids.contains(where: { $0 != allowedModuleID }) {
            throw LilaCompileError.nameShadowsModule(name: name, module: name)
        }
    }

    // MARK: - Lexical & Opened Name Lookup

    // Single-threaded compilation state; never shared across concurrent tasks.
    final class OpenUsageTracker: @unchecked Sendable {
        struct Entry: Equatable, Sendable {
            let description: String
            let strictness: LilaStrictnessLevel
            let allowedWarnings: LilaAllowedWarnings
            var isUsed: Bool = false
        }

        var entries: [Entry] = []
        var moduleTagToEntryIDs: [OpenOriginTag: [Int]] = [:]

        private func appendEntries(
            path: [String],
            kind: LilaOpenKind,
            strictness: LilaStrictnessLevel,
            allowedWarnings: LilaAllowedWarnings
        ) -> [(itemIndex: Int?, id: Int)] {
            let pathStr = path.joined(separator: ".")
            switch kind {
            case .all:
                let id = entries.count
                entries.append(Entry(description: "open \(pathStr)", strictness: strictness, allowedWarnings: allowedWarnings))
                return [(nil, id)]
            case .moduleAlias(let alias):
                let id = entries.count
                entries.append(Entry(description: "open \(pathStr) as \(alias)", strictness: strictness, allowedWarnings: allowedWarnings))
                return [(nil, id)]
            case .selective(let items):
                return items.enumerated().map { itemIdx, item in
                    let itemDesc = item.alias.map { "\(item.name) as \($0)" } ?? item.name
                    let id = entries.count
                    entries.append(Entry(description: "open \(pathStr) { \(itemDesc) }", strictness: strictness, allowedWarnings: allowedWarnings))
                    return (itemIdx, id)
                }
            }
        }

        func registerModuleScope(_ scope: LilaOpenScope, isInteractiveEntry: Bool) {
            if isInteractiveEntry { return }
            for (dirIdx, dir) in scope.rawOpens.enumerated() where !dir.isPublic {
                let effectiveAllow = scope.allowedWarnings.union(dir.allowedWarnings)
                for (itemIdx, id) in appendEntries(path: dir.path, kind: dir.kind, strictness: scope.strictness, allowedWarnings: effectiveAllow) {
                    let tag = OpenOriginTag(scopeID: scope.id, directiveIndex: dirIdx, itemIndex: itemIdx)
                    moduleTagToEntryIDs[tag, default: []].append(id)
                }
            }
        }

        func registerDirective(
            path: [String],
            kind: LilaOpenKind,
            strictness: LilaStrictnessLevel,
            allowedWarnings: LilaAllowedWarnings = .empty
        ) -> [Int] {
            appendEntries(path: path, kind: kind, strictness: strictness, allowedWarnings: allowedWarnings).map(\.id)
        }

        fileprivate func markModuleTags(_ tags: [OpenOriginTag]) {
            for tag in tags {
                for id in moduleTagToEntryIDs[tag] ?? [] {
                    entries[id].isUsed = true
                }
            }
        }

        fileprivate func markIDs(_ ids: [Int]) {
            for id in ids {
                entries[id].isUsed = true
            }
        }
    }

    struct LocalScope: Equatable, Sendable {
        var valueLocals: Set<String> = []
        var typeLocals: Set<String> = []
        var bindings: OpenBindings<Int> = OpenBindings()
        var whereDecls: [String: ModuleDeclEntry] = [:]
        /// Pattern identifiers that may either bind a local or name a zero-arity union variant;
        /// expression resolution keeps the candidate union names so type checking can decide.
        var patternCandidateLocals: [String: [String]] = [:]

        var strippedOfLocals: LocalScope? {
            let hasBindings = !bindings.openedAll.isEmpty || !bindings.openedItems.isEmpty ||
                !bindings.openedUnionVariants.isEmpty || !bindings.moduleAliases.isEmpty
            guard hasBindings || !whereDecls.isEmpty else { return nil }
            return LocalScope(
                valueLocals: [],
                typeLocals: [],
                bindings: bindings,
                whereDecls: whereDecls,
                patternCandidateLocals: [:]
            )
        }
    }

    private enum ResolvedEntity: Equatable {
        case localBinding(name: String)
        case module(ModuleID)
        case declaration(ModuleDeclEntry)
        case unionVariant(unionCanonicalName: String, ownerModule: ModuleID, visibility: LilaVisibility)

        /// Dedup key for candidates collected from one scope; union variants are keyed by
        /// union canonical name because a variant is resolved through its owning union.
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

    private static func addUnique(_ entity: ResolvedEntity, to list: inout [ResolvedEntity]) {
        let key = entity.identityKey
        if !list.contains(where: { $0.identityKey == key }) {
            list.append(entity)
        }
    }

    @discardableResult
    private static func addVisibleModule(
        _ childID: ModuleID,
        from viewerModule: ModuleID,
        viewerFileID: FileID?,
        into candidates: inout [ResolvedEntity],
        tree: LilaModuleTree
    ) -> Bool {
        guard tree.isModuleVisible(childID, from: viewerModule, viewerFileID: viewerFileID) else {
            return false
        }
        addUnique(.module(childID), to: &candidates)
        return true
    }

    @discardableResult
    private static func addVisibleDeclaration(
        _ decl: ModuleDeclEntry,
        owner: ModuleID,
        from viewerModule: ModuleID,
        viewerFileID: FileID?,
        into candidates: inout [ResolvedEntity],
        tree: LilaModuleTree
    ) -> Bool {
        guard tree.isDeclarationVisible(
            owner: owner,
            visibility: decl.visibility,
            declFileID: decl.fileID,
            from: viewerModule,
            viewerFileID: viewerFileID
        ) else {
            return false
        }
        addUnique(.declaration(decl), to: &candidates)
        return true
    }

    @discardableResult
    private static func addVisibleUnionVariant(
        _ decl: ModuleDeclEntry,
        variantName: String,
        owner: ModuleID,
        from viewerModule: ModuleID,
        viewerFileID: FileID?,
        into candidates: inout [ResolvedEntity],
        tree: LilaModuleTree
    ) -> Bool {
        guard decl.unionVariantNames.contains(variantName),
              tree.isDeclarationVisible(
                  owner: owner,
                  visibility: decl.visibility,
                  declFileID: decl.fileID,
                  from: viewerModule,
                  viewerFileID: viewerFileID
              )
        else {
            return false
        }
        addUnique(
            .unionVariant(
                unionCanonicalName: decl.canonicalName,
                ownerModule: owner,
                visibility: decl.visibility
            ),
            to: &candidates
        )
        return true
    }

    @discardableResult
    private static func collectFromOpenedModule(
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
           addVisibleModule(childID, from: viewerModule, viewerFileID: viewerFileID, into: &candidates, tree: tree) {
            matched = true
        }
        if let childID = openedNode.reexportedModules[name],
           addVisibleModule(childID, from: viewerModule, viewerFileID: viewerFileID, into: &candidates, tree: tree) {
            matched = true
        }
        if let decl = openedNode.declarations[name],
           addVisibleDeclaration(decl, owner: decl.ownerModule, from: viewerModule, viewerFileID: viewerFileID, into: &candidates, tree: tree) {
            matched = true
        }
        if let decl = openedNode.reexportedDecls[name],
           addVisibleDeclaration(decl, owner: decl.ownerModule, from: viewerModule, viewerFileID: viewerFileID, into: &candidates, tree: tree) {
            matched = true
        }
        for decl in openedNode.declarations.values where decl.kind == .unionDecl {
            if addVisibleUnionVariant(decl, variantName: name, owner: decl.ownerModule, from: viewerModule, viewerFileID: viewerFileID, into: &candidates, tree: tree) {
                matched = true
            }
        }
        for decl in openedNode.reexportedDecls.values where decl.kind == .unionDecl {
            if addVisibleUnionVariant(decl, variantName: name, owner: decl.ownerModule, from: viewerModule, viewerFileID: viewerFileID, into: &candidates, tree: tree) {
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
        case patternOrVariant(name: String, unionNames: [String])
    }

    private static func resolveCandidates(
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

    private static func collectFromOpenBindings<Tag: Hashable & Sendable>(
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

    private static func collectFromOpenScope(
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

    private static func collectFromOpenScope(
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

    private static func collectLocalScopeCandidates(
        _ scope: LocalScope,
        name: String,
        moduleID: ModuleID,
        viewerFileID: FileID?,
        ignoreValueLocals: Bool,
        into candidates: inout [ResolvedEntity],
        usedTags: inout [Int],
        tree: LilaModuleTree
    ) {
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
            usedTags: &usedTags,
            tree: tree
        )
    }

    private static func collectModuleScopeCandidates(
        _ node: LilaModuleNode,
        nodeID: ModuleID,
        name: String,
        viewerModule: ModuleID,
        viewerFileID: FileID?,
        into candidates: inout [ResolvedEntity],
        tree: LilaModuleTree
    ) {
        if let childID = node.childModules[name] {
            addVisibleModule(childID, from: viewerModule, viewerFileID: viewerFileID, into: &candidates, tree: tree)
        }
        if let fid = viewerFileID, let fpChildID = node.fileprivateChildModules[fid]?[name] {
            addVisibleModule(fpChildID, from: viewerModule, viewerFileID: viewerFileID, into: &candidates, tree: tree)
        }
        if let reModID = node.reexportedModules[name] {
            addVisibleModule(reModID, from: viewerModule, viewerFileID: viewerFileID, into: &candidates, tree: tree)
        }
        if let decl = node.declarations[name] {
            addVisibleDeclaration(decl, owner: nodeID, from: viewerModule, viewerFileID: viewerFileID, into: &candidates, tree: tree)
        }
        if let fid = viewerFileID, let fpDecl = node.fileprivateDeclarations[fid]?[name] {
            addVisibleDeclaration(fpDecl, owner: nodeID, from: viewerModule, viewerFileID: viewerFileID, into: &candidates, tree: tree)
        }
        if let reDecl = node.reexportedDecls[name] {
            addVisibleDeclaration(reDecl, owner: reDecl.ownerModule, from: viewerModule, viewerFileID: viewerFileID, into: &candidates, tree: tree)
        }
        for decl in node.declarations.values where decl.kind == .unionDecl {
            addVisibleUnionVariant(decl, variantName: name, owner: nodeID, from: viewerModule, viewerFileID: viewerFileID, into: &candidates, tree: tree)
        }
        if let fid = viewerFileID, let fpDecls = node.fileprivateDeclarations[fid] {
            for decl in fpDecls.values where decl.kind == .unionDecl {
                addVisibleUnionVariant(decl, variantName: name, owner: nodeID, from: viewerModule, viewerFileID: viewerFileID, into: &candidates, tree: tree)
            }
        }
        for decl in node.reexportedDecls.values where decl.kind == .unionDecl {
            addVisibleUnionVariant(decl, variantName: name, owner: decl.ownerModule, from: viewerModule, viewerFileID: viewerFileID, into: &candidates, tree: tree)
        }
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
            if !ignoreValueLocals,
               let unionNames = scope.patternCandidateLocals[name],
               !scope.valueLocals.contains(name),
               !scope.typeLocals.contains(name) {
                return .patternOrVariant(name: name, unionNames: unionNames)
            }
            var candidates: [ResolvedEntity] = []
            var localTagIDs: [Int] = []
            collectLocalScopeCandidates(
                scope,
                name: name,
                moduleID: moduleID,
                viewerFileID: viewerFileID,
                ignoreValueLocals: ignoreValueLocals,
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
            collectModuleScopeCandidates(
                node,
                nodeID: id,
                name: name,
                viewerModule: moduleID,
                viewerFileID: viewerFileID,
                into: &candidates,
                tree: tree
            )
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
            guard case .none = preludeRes else { return preludeRes }
        }

        return .none
    }

    private static func allVisibleModulesMap(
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
