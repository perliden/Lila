// LilaModuleSystem.swift
//
// Logical module tree, standard-library preloading, lexical name & visibility
// resolution, `open` handling, §3.1 public-signature effective-visibility checks,
// and module-level constant dependency ordering.

import Foundation

// MARK: - Standard Library & Source Discovery

public enum LilaSourceLoadError: Error, Equatable, Sendable, CustomStringConvertible {
    case pathNotFound(String)
    case unreadableFile(String)
    case noLilaFilesInDirectory(String)

    public var description: String {
        switch self {
        case .pathNotFound(let path):
            return "Error: Path not found '\(path)'"
        case .unreadableFile(let path):
            return "Error: Could not read file at '\(path)'"
        case .noLilaFilesInDirectory(let path):
            return "Error: No '.lila' source files found in directory '\(path)'"
        }
    }
}

public enum LilaModuleLoader {
    /// Locates the `LilaStandardLibrary` directory.
    public static func locateStandardLibrary(explicitPath: String? = nil) -> URL? {
        let fm = FileManager.default

        func isValidStdlib(_ url: URL) -> Bool {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }

        if let explicitPath, !explicitPath.isEmpty {
            let url = URL(fileURLWithPath: explicitPath)
            if isValidStdlib(url) { return url }
        }

        if let envPath = ProcessInfo.processInfo.environment["LILA_STDLIB_PATH"], !envPath.isEmpty {
            let url = URL(fileURLWithPath: envPath)
            if isValidStdlib(url) { return url }
        }

        func walkUp(from start: URL) -> URL? {
            var dir = start.standardizedFileURL
            while true {
                let candidate = dir.appendingPathComponent("LilaStandardLibrary")
                if isValidStdlib(candidate) {
                    return candidate
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path {
                    return nil
                }
                dir = parent
            }
        }

        if let found = walkUp(from: URL(fileURLWithPath: fm.currentDirectoryPath)) {
            return found
        }

        // Source-tree fallback for `swift test` and developer runs from any working directory.
        let sourceDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        if let found = walkUp(from: sourceDir) {
            return found
        }

        if let arg0 = CommandLine.arguments.first, !arg0.isEmpty {
            let exeDir = URL(fileURLWithPath: arg0).deletingLastPathComponent()
            if let found = walkUp(from: exeDir) {
                return found
            }
        }

        return nil
    }

    /// Recursively discovers all `.lila` files in `directoryURL`, sorted deterministically by standardized path.
    public static func discoverLilaFiles(in directoryURL: URL) -> [URL] {
        let fm = FileManager.default
        let rootURL = directoryURL.standardizedFileURL
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var found: [URL] = []
        for case let fileURL as URL in enumerator {
            guard fileURL.pathExtension == "lila" else { continue }
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey])
            if values?.isRegularFile == true {
                found.append(fileURL.standardizedFileURL)
            }
        }
        return found.sorted { $0.path < $1.path }
    }

    /// Loads `.lila` source files from file and/or directory paths (scanning directories recursively).
    public static func loadSourceFiles(from paths: [String]) throws -> (files: [LilaSourceFile], sourceRoot: String?) {
        let fm = FileManager.default
        var files: [LilaSourceFile] = []
        var seenPaths: Set<String> = []
        var singleDirRoot: String? = nil

        for (index, path) in paths.enumerated() {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir) else {
                throw LilaSourceLoadError.pathNotFound(path)
            }
            let baseURL = URL(fileURLWithPath: path).standardizedFileURL
            if isDir.boolValue {
                if paths.count == 1 && index == 0 {
                    singleDirRoot = baseURL.path
                }
                let discovered = discoverLilaFiles(in: baseURL)
                if discovered.isEmpty {
                    throw LilaSourceLoadError.noLilaFilesInDirectory(path)
                }
                for url in discovered {
                    let stdPath = url.path
                    guard seenPaths.insert(stdPath).inserted else { continue }
                    guard let data = try? Data(contentsOf: url),
                          let source = String(data: data, encoding: .utf8) else {
                        throw LilaSourceLoadError.unreadableFile(url.path)
                    }
                    files.append(LilaSourceFile(name: url.path, source: source, filePath: stdPath))
                }
            } else {
                let stdPath = baseURL.path
                guard seenPaths.insert(stdPath).inserted else { continue }
                guard let data = try? Data(contentsOf: baseURL),
                      let source = String(data: data, encoding: .utf8) else {
                    throw LilaSourceLoadError.unreadableFile(path)
                }
                files.append(LilaSourceFile(name: path, source: source, filePath: stdPath))
            }
        }

        return (files, singleDirRoot)
    }
}

// MARK: - Logical Module Tree Model

public typealias ModuleID = Int
public typealias OpenScopeID = Int

public struct LilaOpenScope: Equatable, Sendable {
    public let id: OpenScopeID
    public let moduleID: ModuleID
    public let parent: OpenScopeID?
    public var rawOpens: [[String]] = []
    public var resolvedOpens: [ModuleID] = []
    public var declaredNames: Set<String> = []
    public var inlineChildModules: [String: ModuleID] = [:]
}

public enum ModuleDeclKind: Equatable, Sendable {
    case funcDecl
    case letDecl
    case varDecl
    case structDecl
    case unionDecl
    case objectDecl
    case newtypeDecl
    case aliasDecl
    case typespecDecl
}

public struct ModuleDeclEntry: Equatable, Sendable {
    public let name: String
    public let canonicalName: String
    public let kind: ModuleDeclKind
    public let visibility: LilaVisibility
    public let ownerModule: ModuleID
    public let unionVariantNames: [String]
    public let isModuleConst: Bool
    public let isComptimeFunc: Bool
}

public struct LilaModuleNode: Equatable, Sendable {
    public let id: ModuleID
    public let name: String
    public let path: [String]
    public let canonicalPrefix: String
    public let visibility: LilaVisibility
    public let parent: ModuleID?
    public let isEntry: Bool
    public var hasInlineDeclaration: Bool = false
    public var hasFileLevelContribution: Bool = false
    public var childModules: [String: ModuleID] = [:]
    public var declarations: [String: ModuleDeclEntry] = [:]
    public var childDeclOrder: [ModuleBodyItem] = []
}

public enum ModuleBodyItem: Equatable, Sendable {
    case statement(LilaStmt, openScopeID: OpenScopeID)
    case submodule(ModuleID)
}

public enum EffectiveVisibility: Equatable, Sendable {
    case programWide
    case restrictedTo(ModuleID)
}

public struct DeclVisibilityInfo: Equatable, Sendable {
    public let ownerModule: ModuleID
    public let visibility: LilaVisibility
    public let sourceName: String
}

public struct LilaModuleTree: Equatable, Sendable {
    public var nodes: [LilaModuleNode]
    public var openScopes: [LilaOpenScope] = []
    public let rootID: ModuleID = 0
    public var entryModuleID: ModuleID?
    public var entryOpenScopeID: OpenScopeID?
    public var declVisibilityMap: [String: DeclVisibilityInfo] = [:]
    public var loadedStdlibFiles: Set<String> = []
    public var buildWarnings: [LilaCompileWarning] = []

    public init() {
        self.nodes = [
            LilaModuleNode(
                id: 0,
                name: "<root>",
                path: [],
                canonicalPrefix: "",
                visibility: .public,
                parent: nil,
                isEntry: false
            )
        ]
    }

    public mutating func createOpenScope(moduleID: ModuleID, parent: OpenScopeID?) -> OpenScopeID {
        let id = openScopes.count
        openScopes.append(LilaOpenScope(id: id, moduleID: moduleID, parent: parent))
        return id
    }

    public func isDescendant(_ candidate: ModuleID, of ancestor: ModuleID) -> Bool {
        var cur: ModuleID? = candidate
        while let id = cur {
            if id == ancestor { return true }
            cur = nodes[id].parent
        }
        return false
    }

    public func isModuleVisible(_ targetID: ModuleID, from viewerID: ModuleID) -> Bool {
        if targetID == rootID { return true }
        let target = nodes[targetID]
        if target.isEntry {
            return isDescendant(viewerID, of: targetID)
        }
        guard let parentID = target.parent else { return false }
        if target.visibility == .private {
            return isDescendant(viewerID, of: parentID)
        }
        if parentID == rootID {
            return true
        }
        return isModuleVisible(parentID, from: viewerID)
    }

    public func isDeclarationVisible(owner: ModuleID, visibility: LilaVisibility, from viewerID: ModuleID) -> Bool {
        switch visibility {
        case .private, .isolated:
            return isDescendant(viewerID, of: owner)
        case .public:
            return isModuleVisible(owner, from: viewerID)
        }
    }

    public func effectiveVisibility(ofModule id: ModuleID) -> EffectiveVisibility {
        if id == rootID { return .programWide }
        let node = nodes[id]
        if node.isEntry { return .restrictedTo(id) }
        guard let parentID = node.parent else { return .restrictedTo(id) }
        if node.visibility == .private {
            return .restrictedTo(parentID)
        }
        return effectiveVisibility(ofModule: parentID)
    }

    public func effectiveVisibility(owner: ModuleID, visibility: LilaVisibility) -> EffectiveVisibility {
        switch visibility {
        case .private, .isolated:
            return .restrictedTo(owner)
        case .public:
            return effectiveVisibility(ofModule: owner)
        }
    }

    public func isEffectiveVisibility(_ candidate: EffectiveVisibility, atLeastAsWideAs required: EffectiveVisibility) -> Bool {
        switch (candidate, required) {
        case (.programWide, _):
            return true
        case (.restrictedTo, .programWide):
            return false
        case (.restrictedTo(let cMod), .restrictedTo(let rMod)):
            return isDescendant(rMod, of: cMod)
        }
    }
}

public struct ResolvedProgram: Sendable {
    public let moduleConstStmts: [LilaStmt]
    public let entryGlobalStmts: [LilaStmt]
    public let otherDeclStmts: [LilaStmt]
    public let moduleTree: LilaModuleTree
    public let canonicalAliasTargets: [String: String]
    public let warnings: [LilaCompileWarning]

    public init(
        moduleConstStmts: [LilaStmt],
        entryGlobalStmts: [LilaStmt],
        otherDeclStmts: [LilaStmt],
        moduleTree: LilaModuleTree,
        canonicalAliasTargets: [String: String],
        warnings: [LilaCompileWarning] = []
    ) {
        self.moduleConstStmts = moduleConstStmts
        self.entryGlobalStmts = entryGlobalStmts
        self.otherDeclStmts = otherDeclStmts
        self.moduleTree = moduleTree
        self.canonicalAliasTargets = canonicalAliasTargets
        self.warnings = warnings
    }
}

// MARK: - Module System Builder & Resolver

public enum LilaModuleSystem {
    private static func loadStandardLibraryParsedFiles(
        stdlibPath: String?,
        existingFiles: [LilaParsedFile]
    ) throws -> [LilaParsedFile] {
        guard let root = LilaModuleLoader.locateStandardLibrary(explicitPath: stdlibPath) else {
            return []
        }
        let existingPaths = Set(existingFiles.map {
            URL(fileURLWithPath: $0.filePath ?? $0.name).standardizedFileURL.path
        })
        let lilaURLs = LilaModuleLoader.discoverLilaFiles(in: root)
        var parsedFiles: [LilaParsedFile] = []
        for url in lilaURLs {
            let stdPath = url.standardizedFileURL.path
            if existingPaths.contains(stdPath) {
                continue
            }
            guard let data = try? Data(contentsOf: url),
                  let source = String(data: data, encoding: .utf8) else {
                continue
            }
            let stmts = try parseLila(source: source)
            parsedFiles.append(LilaParsedFile(name: url.path, statements: stmts, filePath: stdPath))
        }
        return parsedFiles
    }

    /// Pass 1 + Pass 2 over a complete set of parsed files, returning lowered statements ready for type checking.
    public static func compileFiles(
        _ files: [LilaParsedFile],
        requireEntryFile: Bool = true,
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        isInteractiveRoot: Bool = false
    ) throws -> ResolvedProgram {
        let stdFiles = try loadStandardLibraryParsedFiles(
            stdlibPath: stdlibPath,
            existingFiles: files
        )
        var tree = try buildModuleTree(
            userFiles: files,
            stdlibFiles: stdFiles,
            requireEntryFile: requireEntryFile,
            sourceRoot: sourceRoot,
            isInteractiveRoot: isInteractiveRoot
        )
        return try resolveAndFlatten(tree: &tree, isInteractiveRoot: isInteractiveRoot)
    }

    /// Incrementally compiles one interactive REPL turn against a persistent `LilaModuleTree`.
    public static func compileInteractiveTurn(
        _ statements: [LilaStmt],
        into existingTree: LilaModuleTree?,
        stdlibPath: String? = nil
    ) throws -> (prelude: ResolvedProgram?, turn: ResolvedProgram) {
        for stmt in statements {
            if case .moduleHeader(_, let path) = stmt {
                throw LilaCompileError.invalidTopLevelStatement("module \(path.joined(separator: "."))")
            }
        }
        var preludeProgram: ResolvedProgram? = nil
        var tree: LilaModuleTree
        if let existingTree {
            tree = existingTree
        } else {
            let stdFiles = try loadStandardLibraryParsedFiles(stdlibPath: stdlibPath, existingFiles: [])
            var initTree = try buildModuleTree(
                userFiles: [LilaParsedFile(name: "<repl>", statements: [])],
                stdlibFiles: stdFiles,
                requireEntryFile: false,
                isInteractiveRoot: true
            )
            preludeProgram = try resolveAndFlatten(tree: &initTree, isInteractiveRoot: true)
            tree = initTree
        }

        guard let entryID = tree.entryModuleID, let entryOpenScopeID = tree.entryOpenScopeID else {
            throw LilaCompileError.noEntryFile
        }
        let priorCount = tree.nodes[entryID].childDeclOrder.count
        let savedNodeCount = tree.nodes.count
        try collectStatements(
            statements,
            into: entryID,
            openScopeID: entryOpenScopeID,
            tree: &tree,
            isInteractiveRoot: true
        )
        try resolveAllModuleOpens(in: &tree)
        try validatePostOpenModuleShadowing(in: tree)

        let turnProgram = try resolveAndFlatten(
            tree: &tree,
            isInteractiveRoot: true,
            onlyNewEntryItemsFrom: priorCount,
            newSubmoduleStartID: savedNodeCount
        )
        return (preludeProgram, turnProgram)
    }

    // MARK: - Pass 1: Module Tree Construction

    private static func checkDirectoryModuleAlignment(
        moduleFiles: [(file: LilaParsedFile, visibility: LilaVisibility?, path: [String], body: [LilaStmt], isStdlib: Bool)],
        entryFile: LilaParsedFile?,
        sourceRoot: String?,
        into warnings: inout [LilaCompileWarning]
    ) {
        let rootURL: URL
        if let sourceRoot, !sourceRoot.isEmpty {
            rootURL = URL(fileURLWithPath: sourceRoot).standardizedFileURL
        } else if let entryPath = entryFile?.filePath, !entryPath.isEmpty {
            rootURL = URL(fileURLWithPath: entryPath).standardizedFileURL.deletingLastPathComponent()
        } else {
            rootURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).standardizedFileURL
        }
        let rootComponents = rootURL.pathComponents

        for mf in moduleFiles where !mf.isStdlib {
            guard let filePath = mf.file.filePath, !filePath.isEmpty else { continue }
            let fileURL = URL(fileURLWithPath: filePath).standardizedFileURL
            let fileComponents = fileURL.pathComponents
            guard fileComponents.starts(with: rootComponents),
                  fileComponents.count > rootComponents.count else {
                continue
            }
            let relativeComponents = Array(fileComponents.dropFirst(rootComponents.count))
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
        isInteractiveRoot: Bool = false
    ) throws -> LilaModuleTree {
        var tree = LilaModuleTree()

        var entryCandidates: [LilaParsedFile] = []
        var moduleFiles: [(file: LilaParsedFile, visibility: LilaVisibility?, path: [String], body: [LilaStmt], isStdlib: Bool)] = []

        for file in stdlibFiles {
            if case .moduleHeader(let vis, let path)? = file.statements.first {
                moduleFiles.append((file, vis, path, Array(file.statements.dropFirst()), true))
            }
        }

        for file in userFiles {
            if case .moduleHeader(let vis, let path)? = file.statements.first {
                moduleFiles.append((file, vis, path, Array(file.statements.dropFirst()), false))
            } else {
                entryCandidates.append(file)
            }
        }

        if entryCandidates.count > 1 {
            throw LilaCompileError.multipleEntryFiles(entryCandidates.map(\.name))
        }
        if entryCandidates.isEmpty && requireEntryFile {
            throw LilaCompileError.noEntryFile
        }

        checkDirectoryModuleAlignment(
            moduleFiles: moduleFiles,
            entryFile: entryCandidates.first,
            sourceRoot: sourceRoot,
            into: &tree.buildWarnings
        )

        // First, register all file-level module headers (merging shared paths & creating implicit parents).
        var pendingModuleBodies: [(moduleID: ModuleID, openScopeID: OpenScopeID, statements: [LilaStmt])] = []
        for mf in moduleFiles {
            if mf.visibility == .private {
                throw LilaCompileError.privateFileLevelModule(mf.path.joined(separator: "."))
            }
            for seg in mf.path {
                try validateModuleSegmentName(seg)
            }

            var parentID = tree.rootID
            var curPath: [String] = []
            for seg in mf.path {
                if let ancestorCollision = findAncestorNamed(seg, from: parentID, in: tree) {
                    throw LilaCompileError.nameShadowsModule(name: seg, module: ancestorCollision)
                }
                curPath.append(seg)
                if let existingID = tree.nodes[parentID].childModules[seg] {
                    if tree.nodes[existingID].visibility != .public {
                        throw LilaCompileError.moduleVisibilityConflict(module: tree.nodes[existingID].canonicalPrefix)
                    }
                    tree.nodes[existingID].hasFileLevelContribution = true
                    parentID = existingID
                } else {
                    let newID = tree.nodes.count
                    let prefix = curPath.joined(separator: ".")
                    let node = LilaModuleNode(
                        id: newID,
                        name: seg,
                        path: curPath,
                        canonicalPrefix: prefix,
                        visibility: .public,
                        parent: parentID,
                        isEntry: false,
                        hasInlineDeclaration: false,
                        hasFileLevelContribution: true
                    )
                    tree.nodes.append(node)
                    tree.nodes[parentID].childModules[seg] = newID
                    tree.nodes[parentID].childDeclOrder.append(.submodule(newID))
                    parentID = newID
                }
            }
            let fileOpenScopeID = tree.createOpenScope(moduleID: parentID, parent: nil)
            pendingModuleBodies.append((parentID, fileOpenScopeID, mf.body))
        }

        // Create the entry module if present.
        if let entryFile = entryCandidates.first {
            let entryID = tree.nodes.count
            let entryNode = LilaModuleNode(
                id: entryID,
                name: "<entry>",
                path: [],
                canonicalPrefix: "",
                visibility: .private,
                parent: nil,
                isEntry: true
            )
            tree.nodes.append(entryNode)
            tree.entryModuleID = entryID
            let entryOpenScopeID = tree.createOpenScope(moduleID: entryID, parent: nil)
            tree.entryOpenScopeID = entryOpenScopeID
            pendingModuleBodies.append((entryID, entryOpenScopeID, entryFile.statements))
        }

        // Collect all declarations and nested modules within every file module and entry module.
        for item in pendingModuleBodies {
            try collectStatements(
                item.statements,
                into: item.moduleID,
                openScopeID: item.openScopeID,
                tree: &tree,
                isInteractiveRoot: isInteractiveRoot && (item.moduleID == tree.entryModuleID)
            )
        }

        // Resolve module-scope `open` statements strictly through the lexical module hierarchy.
        try resolveAllModuleOpens(in: &tree)

        // Re-check module-shadowing rules against modules brought into scope by enclosing module-level `open`s.
        try validatePostOpenModuleShadowing(in: tree)

        return tree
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
    private static func lexicallyVisibleModules(from moduleID: ModuleID, in tree: LilaModuleTree) -> [(name: String, id: ModuleID)] {
        var result: [(String, ModuleID)] = []
        var cur: ModuleID? = moduleID
        while let id = cur {
            for (name, childID) in tree.nodes[id].childModules {
                if tree.isModuleVisible(childID, from: moduleID) {
                    result.append((name, childID))
                }
            }
            cur = tree.nodes[id].parent
        }
        for (name, topID) in tree.nodes[tree.rootID].childModules {
            result.append((name, topID))
        }
        return result
    }

    static func collectStatements(
        _ statements: [LilaStmt],
        into moduleID: ModuleID,
        openScopeID: OpenScopeID,
        tree: inout LilaModuleTree,
        isInteractiveRoot: Bool
    ) throws {
        for stmt in statements {
            switch stmt {
            case .moduleHeader:
                // Already stripped at index 0; any other placement is rejected in parser.
                break

            case .openDecl(let path):
                tree.openScopes[openScopeID].rawOpens.append(path)

            case .moduleDecl(let visibility, let path, let body):
                for seg in path {
                    try validateModuleSegmentName(seg)
                }
                var curParent = moduleID
                var curOpenScope = openScopeID
                for seg in path {
                    if tree.nodes[curParent].declarations[seg] != nil {
                        throw LilaCompileError.duplicateDeclaration(seg)
                    }
                    if let existingID = tree.nodes[curParent].childModules[seg] {
                        if tree.nodes[existingID].hasInlineDeclaration {
                            throw LilaCompileError.duplicateDeclaration(seg)
                        }
                        if tree.nodes[existingID].visibility != visibility {
                            throw LilaCompileError.moduleVisibilityConflict(module: tree.nodes[existingID].canonicalPrefix)
                        }
                        tree.nodes[existingID].hasInlineDeclaration = true
                        tree.openScopes[curOpenScope].inlineChildModules[seg] = existingID
                        curOpenScope = tree.createOpenScope(moduleID: existingID, parent: curOpenScope)
                        curParent = existingID
                    } else {
                        if tree.nodes[curParent].isEntry, tree.nodes[tree.rootID].childModules[seg] != nil {
                            throw LilaCompileError.nameShadowsModule(name: seg, module: seg)
                        }
                        if let ancestorCollision = findAncestorNamed(seg, from: curParent, in: tree) {
                            throw LilaCompileError.nameShadowsModule(name: seg, module: ancestorCollision)
                        }
                        for (visName, _) in lexicallyVisibleModules(from: curParent, in: tree) where visName == seg {
                            throw LilaCompileError.nameShadowsModule(name: seg, module: visName)
                        }

                        let newID = tree.nodes.count
                        let prefix = tree.nodes[curParent].canonicalPrefix.isEmpty
                            ? seg
                            : "\(tree.nodes[curParent].canonicalPrefix).\(seg)"
                        let node = LilaModuleNode(
                            id: newID,
                            name: seg,
                            path: tree.nodes[curParent].path + [seg],
                            canonicalPrefix: prefix,
                            visibility: visibility,
                            parent: curParent,
                            isEntry: false,
                            hasInlineDeclaration: true,
                            hasFileLevelContribution: false
                        )
                        tree.nodes.append(node)
                        tree.nodes[curParent].childModules[seg] = newID
                        tree.nodes[curParent].childDeclOrder.append(.submodule(newID))
                        tree.openScopes[curOpenScope].inlineChildModules[seg] = newID
                        curOpenScope = tree.createOpenScope(moduleID: newID, parent: curOpenScope)
                        curParent = newID
                    }
                }
                try collectStatements(body, into: curParent, openScopeID: curOpenScope, tree: &tree, isInteractiveRoot: false)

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
                    into: moduleID,
                    openScopeID: openScopeID,
                    tree: &tree
                )
                tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID))

            case .funcDecl(let vis, _, let isComptime, let name, _, _, _, _, _):
                try registerModuleDeclaration(
                    name: name,
                    kind: .funcDecl,
                    visibility: vis,
                    unionVariants: [],
                    isComptimeFunc: isComptime,
                    into: moduleID,
                    openScopeID: openScopeID,
                    tree: &tree
                )
                tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID))

            case .structDecl(let vis, let name, _, _, _, _):
                try registerModuleDeclaration(
                    name: name,
                    kind: .structDecl,
                    visibility: vis,
                    unionVariants: [],
                    isComptimeFunc: false,
                    into: moduleID,
                    openScopeID: openScopeID,
                    tree: &tree
                )
                tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID))

            case .unionDecl(let vis, let name, _, _, let variants):
                try registerModuleDeclaration(
                    name: name,
                    kind: .unionDecl,
                    visibility: vis,
                    unionVariants: variants.map(\.name),
                    isComptimeFunc: false,
                    into: moduleID,
                    openScopeID: openScopeID,
                    tree: &tree
                )
                tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID))

            case .objectDecl(let vis, _, _, let name, _, _, _, _, _, _, _, _):
                try registerModuleDeclaration(
                    name: name,
                    kind: .objectDecl,
                    visibility: vis,
                    unionVariants: [],
                    isComptimeFunc: false,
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
            case .forLoop, .forEachLoop:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("for") }
            case .breakStmt:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("break") }
            case .continueStmt:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("continue") }
            case .returnStmt:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("return") }
            case .assignment(let name, _):
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("assignment to '\(name)'") }
            case .memberAssignment:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("member assignment") }
            case .subscriptAssignment:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("subscript assignment") }
            case .builtInCall(let name, _):
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("call to '\(name)'") }
            case .expr:
                if isInteractiveRoot { tree.nodes[moduleID].childDeclOrder.append(.statement(stmt, openScopeID: openScopeID)) }
                else { throw LilaCompileError.invalidTopLevelStatement("expression statement") }
            }
        }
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
        isComptimeFunc: Bool,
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
        if tree.nodes[moduleID].declarations[name] != nil || tree.nodes[moduleID].childModules[name] != nil {
            throw LilaCompileError.duplicateDeclaration(name)
        }
        if tree.nodes[moduleID].isEntry, tree.nodes[tree.rootID].childModules[name] != nil {
            throw LilaCompileError.nameShadowsModule(name: name, module: name)
        }
        for (visName, _) in lexicallyVisibleModules(from: moduleID, in: tree) where visName == name {
            throw LilaCompileError.nameShadowsModule(name: name, module: visName)
        }
        let prefix = tree.nodes[moduleID].canonicalPrefix
        let canonical = prefix.isEmpty ? name : "\(prefix).\(name)"
        let isModuleConst = (kind == .letDecl && !tree.nodes[moduleID].isEntry)
        let entry = ModuleDeclEntry(
            name: name,
            canonicalName: canonical,
            kind: kind,
            visibility: visibility,
            ownerModule: moduleID,
            unionVariantNames: unionVariants,
            isModuleConst: isModuleConst,
            isComptimeFunc: isComptimeFunc
        )
        tree.nodes[moduleID].declarations[name] = entry
        tree.openScopes[openScopeID].declaredNames.insert(name)
        tree.declVisibilityMap[canonical] = DeclVisibilityInfo(
            ownerModule: moduleID,
            visibility: visibility,
            sourceName: name
        )
    }

    // MARK: - Open Path Resolution

    /// Resolves an `open` path strictly through the lexical module hierarchy (never through other `open`s).
    static func resolveOpenPath(_ path: [String], from moduleID: ModuleID, in tree: LilaModuleTree) throws -> ModuleID {
        guard !path.isEmpty else {
            throw LilaCompileError.invalidOpenPath("")
        }
        let fullPath = path.joined(separator: ".")
        let first = path[0]

        var firstMod: ModuleID? = nil
        var cur: ModuleID? = moduleID
        while let id = cur {
            if let childID = tree.nodes[id].childModules[first] {
                guard tree.isModuleVisible(childID, from: moduleID) else {
                    throw LilaCompileError.inaccessibleModule(fullPath)
                }
                firstMod = childID
                break
            }
            if tree.nodes[id].declarations[first] != nil {
                throw LilaCompileError.invalidOpenPath(fullPath)
            }
            cur = tree.nodes[id].parent
        }
        if firstMod == nil, let topID = tree.nodes[tree.rootID].childModules[first] {
            firstMod = topID
        }
        guard var currentID = firstMod else {
            throw LilaCompileError.invalidOpenPath(fullPath)
        }

        for seg in path.dropFirst() {
            if let nextID = tree.nodes[currentID].childModules[seg] {
                guard tree.isModuleVisible(nextID, from: moduleID) else {
                    throw LilaCompileError.inaccessibleModule(fullPath)
                }
                currentID = nextID
            } else {
                throw LilaCompileError.invalidOpenPath(fullPath)
            }
        }
        return currentID
    }

    static func resolveAllModuleOpens(in tree: inout LilaModuleTree) throws {
        for idx in 0..<tree.openScopes.count {
            let modID = tree.openScopes[idx].moduleID
            var resolved: [ModuleID] = []
            for path in tree.openScopes[idx].rawOpens {
                let targetID = try resolveOpenPath(path, from: modID, in: tree)
                if !resolved.contains(targetID) {
                    resolved.append(targetID)
                }
            }
            tree.openScopes[idx].resolvedOpens = resolved
        }
    }

    static func validatePostOpenModuleShadowing(in tree: LilaModuleTree) throws {
        for idx in 1..<tree.nodes.count {
            let visible = allVisibleModulesMap(in: idx, openScopeID: nil, localScopes: [], tree: tree)
            for (name, _) in tree.nodes[idx].declarations {
                if visible[name] != nil {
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
                if visible[name] != nil {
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

    private struct LocalScope {
        var valueLocals: Set<String> = []
        var typeLocals: Set<String> = []
        var openedModules: [ModuleID] = []
        var whereDecls: [String: ModuleDeclEntry] = [:]
    }

    private enum ResolvedEntity: Equatable {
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

    private static func addUnique(_ entity: ResolvedEntity, to list: inout [ResolvedEntity]) {
        let key = entity.identityKey
        if !list.contains(where: { $0.identityKey == key }) {
            list.append(entity)
        }
    }

    private static func collectFromOpenedModule(
        _ openedID: ModuleID,
        name: String,
        viewerModule: ModuleID,
        into candidates: inout [ResolvedEntity],
        tree: LilaModuleTree
    ) {
        let openedNode = tree.nodes[openedID]
        if let childID = openedNode.childModules[name],
           tree.isModuleVisible(childID, from: viewerModule) {
            addUnique(.module(childID), to: &candidates)
        }
        if let decl = openedNode.declarations[name],
           tree.isDeclarationVisible(owner: openedID, visibility: decl.visibility, from: viewerModule) {
            addUnique(.declaration(decl), to: &candidates)
        }
        for decl in openedNode.declarations.values where decl.kind == .unionDecl {
            if tree.isDeclarationVisible(owner: openedID, visibility: decl.visibility, from: viewerModule),
               decl.unionVariantNames.contains(name) {
                addUnique(
                    .unionVariant(
                        unionCanonicalName: decl.canonicalName,
                        ownerModule: openedID,
                        visibility: decl.visibility
                    ),
                    to: &candidates
                )
            }
        }
    }

    private enum LookupResult {
        case none
        case localBinding(String)
        case module(ModuleID)
        case declaration(ModuleDeclEntry)
        case unionVariants([String])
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

    private static func lookupUnqualified(
        _ name: String,
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        ignoreValueLocals: Bool = false,
        tree: LilaModuleTree
    ) throws -> LookupResult {
        // 1. Local scopes (innermost to outermost)
        for scope in localScopes.reversed() {
            var candidates: [ResolvedEntity] = []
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
            for openMod in scope.openedModules {
                collectFromOpenedModule(openMod, name: name, viewerModule: moduleID, into: &candidates, tree: tree)
            }
            let res = try resolveCandidates(candidates, name: name, in: tree)
            if case .none = res { continue }
            return res
        }

        // 2. Enclosing modules (innermost to outermost)
        var cur: ModuleID? = moduleID
        var curOpenScope: OpenScopeID? = openScopeID
        while let id = cur {
            let node = tree.nodes[id]
            var candidates: [ResolvedEntity] = []

            if let childID = node.childModules[name], tree.isModuleVisible(childID, from: moduleID) {
                addUnique(.module(childID), to: &candidates)
            }
            if let decl = node.declarations[name],
               tree.isDeclarationVisible(owner: id, visibility: decl.visibility, from: moduleID) {
                addUnique(.declaration(decl), to: &candidates)
            }
            for decl in node.declarations.values where decl.kind == .unionDecl {
                if tree.isDeclarationVisible(owner: id, visibility: decl.visibility, from: moduleID),
                   decl.unionVariantNames.contains(name) {
                    addUnique(
                        .unionVariant(unionCanonicalName: decl.canonicalName, ownerModule: id, visibility: decl.visibility),
                        to: &candidates
                    )
                }
            }
            while let sID = curOpenScope, tree.openScopes[sID].moduleID == id {
                for openMod in tree.openScopes[sID].resolvedOpens {
                    collectFromOpenedModule(openMod, name: name, viewerModule: moduleID, into: &candidates, tree: tree)
                }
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
            return res
        }

        // 3. Top-level modules (visible everywhere)
        if let topID = tree.nodes[tree.rootID].childModules[name] {
            return .module(topID)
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
        func record(_ name: String, _ id: ModuleID) {
            map[name, default: []].insert(id)
        }
        for scope in localScopes {
            for openMod in scope.openedModules {
                for (name, childID) in tree.nodes[openMod].childModules {
                    if tree.isModuleVisible(childID, from: moduleID) {
                        record(name, childID)
                    }
                }
            }
        }
        var cur: ModuleID? = moduleID
        var curOpenScope: OpenScopeID? = openScopeID
        while let id = cur {
            let node = tree.nodes[id]
            for (name, childID) in node.childModules where tree.isModuleVisible(childID, from: moduleID) {
                record(name, childID)
            }
            while let sID = curOpenScope, tree.openScopes[sID].moduleID == id {
                for openMod in tree.openScopes[sID].resolvedOpens {
                    for (name, childID) in tree.nodes[openMod].childModules {
                        if tree.isModuleVisible(childID, from: moduleID) {
                            record(name, childID)
                        }
                    }
                }
                curOpenScope = tree.openScopes[sID].parent
            }
            cur = node.parent
        }
        for (name, topID) in tree.nodes[tree.rootID].childModules {
            record(name, topID)
        }
        return map
    }

    private static func checkLocalBindingDoesNotShadowVisibleModule(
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

    // MARK: - Pass 2: Resolution, Lowering & Constant Topological Sort

    public static func resolveAndFlatten(
        tree: inout LilaModuleTree,
        isInteractiveRoot: Bool = false,
        onlyNewEntryItemsFrom entryStartIndex: Int? = nil,
        newSubmoduleStartID: Int? = nil
    ) throws -> ResolvedProgram {
        var moduleConstStmts: [(canonicalName: String, stmt: LilaStmt)] = []
        var entryGlobalStmts: [LilaStmt] = []
        var otherDeclStmts: [LilaStmt] = []
        var canonicalAliasTargets: [String: String] = [:]
        var funcReferencesByCanonical: [String: (vars: Set<String>, calls: Set<String>)] = [:]
        var warnings: [LilaCompileWarning] = (entryStartIndex == nil) ? tree.buildWarnings : []
        var usedWherePrefixes: Set<String> = []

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

        func resolveType(
            _ type: LilaType,
            in moduleID: ModuleID,
            openScopeID: OpenScopeID?,
            localScopes: [LocalScope],
            activeTypeParams: Set<String>,
            assocNames: Set<String>
        ) throws -> LilaType {
            switch type {
            case .int16, .int32, .int64, .uint16, .uint32, .uint64,
                 .float32, .float64, .string, .bool, .void, .selfType, .constant, .reflectDescriptor, .inferred:
                return type

            case .buffer(let elem):
                return .buffer(try resolveType(elem, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))

            case .pointer(let kind, let pointee):
                return .pointer(kind, try resolveType(pointee, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))

            case .custom(let name):
                if activeTypeParams.contains(name) || assocNames.contains(name) {
                    return type
                }
                if LilaType.builtInTypeNames.contains(name) || LilaType.builtInTypespecNames.contains(name) {
                    return type
                }
                switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree) {
                case .module:
                    throw LilaCompileError.moduleUsedAsType(name)
                case .declaration(let decl):
                    return .custom(decl.canonicalName)
                case .localBinding, .unionVariants, .none:
                    return type
                }

            case .generic(let name, let args):
                let resolvedArgs = try args.map {
                    try resolveGenericTypeArg($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
                }
                if name == "__Buffer" {
                    return .generic(name: name, args: resolvedArgs)
                }
                if name.contains(".") {
                    let parts = name.split(separator: ".").map(String.init)
                    let resolvedName = try resolveDottedTypeOrTypespecName(parts, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree)
                    return .generic(name: resolvedName, args: resolvedArgs)
                }
                if activeTypeParams.contains(name) || assocNames.contains(name) {
                    return .generic(name: name, args: resolvedArgs)
                }
                switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree) {
                case .module:
                    throw LilaCompileError.moduleUsedAsType(name)
                case .declaration(let decl):
                    return .generic(name: decl.canonicalName, args: resolvedArgs)
                case .localBinding, .unionVariants, .none:
                    return .generic(name: name, args: resolvedArgs)
                }

            case .associated(let base, let member):
                if let chain = extractDottedCustomChain(type) {
                    if let first = chain.first,
                       !activeTypeParams.contains(first),
                       !assocNames.contains(first),
                       first != "Self" {
                        if case .module(let startMod) = try lookupUnqualified(first, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree) {
                            let (decl, remaining) = try walkModulePathToDecl(
                                Array(chain.dropFirst()),
                                startModule: startMod,
                                fullPath: chain.joined(separator: "."),
                                viewerModule: moduleID,
                                asType: true,
                                tree: tree
                            )
                            var result: LilaType = .custom(decl.canonicalName)
                            for rem in remaining {
                                result = .associated(base: result, member: rem)
                            }
                            return result
                        }
                    }
                }
                let resolvedBase = try resolveType(base, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
                return .associated(base: resolvedBase, member: member)

            case .function(let params, let ret, let effects, let isPure):
                return .function(
                    params: try params.map { try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames) },
                    returnType: try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                    effects: effects,
                    isPure: isPure
                )

            case .invocation(let ret, let effects, let isPure):
                return .invocation(
                    returnType: try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                    effects: effects,
                    isPure: isPure
                )

            case .threadHandle(let ret):
                return .threadHandle(
                    returnType: try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
                )
            }
        }

        func resolveGenericTypeArg(
            _ arg: LilaType,
            in moduleID: ModuleID,
            openScopeID: OpenScopeID?,
            localScopes: [LocalScope],
            activeTypeParams: Set<String>,
            assocNames: Set<String>
        ) throws -> LilaType {
            if let chain = extractDottedCustomChain(arg), chain.count >= 2,
               !activeTypeParams.contains(chain[0]), !assocNames.contains(chain[0]), chain[0] != "Self" {
                if case .module(let startMod) = try lookupUnqualified(chain[0], in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree) {
                    let (decl, remaining) = try walkModulePathToDecl(
                        Array(chain.dropFirst()),
                        startModule: startMod,
                        fullPath: chain.joined(separator: "."),
                        viewerModule: moduleID,
                        asType: true,
                        tree: tree
                    )
                    var result: LilaType = .custom(decl.canonicalName)
                    for rem in remaining {
                        result = .associated(base: result, member: rem)
                    }
                    return result
                }
            }
            return try resolveType(arg, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
        }

        func resolveTypeParams(
            _ typeParams: [LilaTypeParam],
            in moduleID: ModuleID,
            openScopeID: OpenScopeID?,
            localScopes: [LocalScope],
            outerTypeParams: Set<String>
        ) throws -> ([LilaTypeParam], Set<String>) {
            var innerTypeParams = outerTypeParams
            for tp in typeParams {
                innerTypeParams.insert(tp.name)
            }
            let resolved = try typeParams.map { tp -> LilaTypeParam in
                switch tp.kind {
                case .type:
                    let resC = try tp.constraint.map {
                        try resolveTypespecExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: innerTypeParams)
                    }
                    return LilaTypeParam(name: tp.name, constraint: resC, kind: .type)
                case .comptimeValue(let declared):
                    let rt = try resolveType(declared, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: innerTypeParams, assocNames: [])
                    return LilaTypeParam(name: tp.name, kind: .comptimeValue(rt))
                case .comptimeFunction(let declared):
                    let rt = try resolveType(declared, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: innerTypeParams, assocNames: [])
                    return LilaTypeParam(name: tp.name, kind: .comptimeFunction(rt))
                }
            }
            return (resolved, innerTypeParams)
        }

        func resolveTypespecExpr(
            _ expr: LilaTypespecExpr,
            in moduleID: ModuleID,
            openScopeID: OpenScopeID?,
            localScopes: [LocalScope],
            activeTypeParams: Set<String>
        ) throws -> LilaTypespecExpr {
            switch expr {
            case .named(let name, let args):
                let resolvedName: String
                if name.contains(".") {
                    resolvedName = try resolveDottedTypeOrTypespecName(
                        name.split(separator: ".").map(String.init),
                        in: moduleID,
                        openScopeID: openScopeID,
                        localScopes: localScopes,
                        tree: tree
                    )
                } else if case .declaration(let decl) = try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree) {
                    resolvedName = decl.canonicalName
                } else if case .module = try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree) {
                    throw LilaCompileError.moduleUsedAsType(name)
                } else {
                    resolvedName = name
                }
                let resolvedArgs = try args.map {
                    try resolveGenericTypeArg($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: [])
                }
                return .named(name: resolvedName, typeArgs: resolvedArgs)

            case .behavioral(let members):
                var assocNames = Set<String>()
                for m in members {
                    if case .associatedType(let aName, _) = m { assocNames.insert(aName) }
                }
                let resolvedMembers: [LilaTypespecMember] = try members.map { m in
                    switch m {
                    case .associatedType(let aName, let c):
                        return .associatedType(
                            name: aName,
                            constraint: try c.map { try resolveTypespecExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams) }
                        )
                    case .field(let isMut, let fName, let fType):
                        return .field(
                            isMutable: isMut,
                            name: fName,
                            type: try resolveType(fType, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
                        )
                    case .method(let ann, let isMut, let mName, let params, let ret):
                        let resP = try params.map {
                            LilaParam(
                                name: $0.name,
                                type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                                isTakes: $0.isTakes,
                                isComptime: $0.isComptime
                            )
                        }
                        let resR = try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
                        return .method(annotations: ann, isMutating: isMut, name: mName, params: resP, returnType: resR)
                    case .operatorReq(let ann, let op, let params, let ret):
                        let resP = try params.map {
                            LilaParam(
                                name: $0.name,
                                type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                                isTakes: $0.isTakes,
                                isComptime: $0.isComptime
                            )
                        }
                        let resR = try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
                        return .operatorReq(annotations: ann, op: op, params: resP, returnType: resR)
                    }
                }
                return .behavioral(members: resolvedMembers)

            case .intersection(let l, let r):
                return .intersection(
                    try resolveTypespecExpr(l, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                    try resolveTypespecExpr(r, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
                )

            case .union(let l, let r):
                return .union(
                    try resolveTypespecExpr(l, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                    try resolveTypespecExpr(r, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
                )
            }
        }

        func resolveConformances(
            _ refs: [LilaTypespecRef],
            in moduleID: ModuleID,
            openScopeID: OpenScopeID?,
            localScopes: [LocalScope],
            activeTypeParams: Set<String>
        ) throws -> [LilaTypespecRef] {
            try refs.map { ref in
                let resolvedName: String
                if ref.name.contains(".") {
                    resolvedName = try resolveDottedTypeOrTypespecName(
                        ref.name.split(separator: ".").map(String.init),
                        in: moduleID,
                        openScopeID: openScopeID,
                        localScopes: localScopes,
                        tree: tree
                    )
                } else if case .declaration(let decl) = try lookupUnqualified(ref.name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree) {
                    resolvedName = decl.canonicalName
                } else if case .module = try lookupUnqualified(ref.name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree) {
                    throw LilaCompileError.moduleUsedAsType(ref.name)
                } else {
                    resolvedName = ref.name
                }
                let resolvedArgs = try ref.typeArgs.map {
                    try resolveGenericTypeArg($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: [])
                }
                return LilaTypespecRef(name: resolvedName, typeArgs: resolvedArgs)
            }
        }

        func resolveExpr(
            _ expr: LilaExpr,
            in moduleID: ModuleID,
            openScopeID: OpenScopeID?,
            localScopes: [LocalScope],
            activeTypeParams: Set<String>
        ) throws -> LilaExpr {
            switch expr {
            case .intLiteral, .floatLiteral, .int16, .int32, .int64,
                 .uint16, .uint32, .uint64, .float32, .float64, .string, .boolean, .selfRef,
                 .functionRef, .constructUnion, .constructObjectDirect, .variantCandidates:
                return expr

            case .numericConvert(let target, let inner):
                return .numericConvert(
                    target: try resolveType(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: []),
                    expr: try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
                )

            case .variable(let name):
                switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree) {
                case .localBinding:
                    return .variable(name)
                case .module:
                    throw LilaCompileError.moduleUsedAsValue(name)
                case .declaration(let decl):
                    return .variable(decl.canonicalName)
                case .unionVariants(var unionNames):
                    if (name == "Ok" || name == "Err") && !unionNames.contains("Result") {
                        unionNames.append("Result")
                    }
                    if (name == "Some" || name == "None") && !unionNames.contains("Optional") {
                        unionNames.append("Optional")
                    }
                    if unionNames.count == 1 {
                        return .memberAccess(target: .variable(unionNames[0]), member: name)
                    }
                    return .variantCandidates(unionNames: unionNames, variant: name, args: nil)
                case .none:
                    return .variable(name)
                }

            case .unary(let op, let inner):
                return .unary(op: op, expr: try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))

            case .binary(let op, let lhs, let rhs):
                return .binary(
                    op: op,
                    lhs: try resolveExpr(lhs, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                    rhs: try resolveExpr(rhs, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
                )

            case .call(let name, let args):
                let resArgs = try args.map {
                    LilaCallArg(label: $0.label, marker: $0.marker, expr: try resolveExpr($0.expr, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))
                }
                if name == "print" || name == "println" {
                    return .call(name: name, args: resArgs)
                }
                switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree) {
                case .localBinding:
                    return .call(name: name, args: resArgs)
                case .module:
                    throw LilaCompileError.moduleUsedAsValue(name)
                case .declaration(let decl):
                    return .call(name: decl.canonicalName, args: resArgs)
                case .unionVariants(var unionNames):
                    if (name == "Ok" || name == "Err") && !unionNames.contains("Result") {
                        unionNames.append("Result")
                    }
                    if (name == "Some" || name == "None") && !unionNames.contains("Optional") {
                        unionNames.append("Optional")
                    }
                    if unionNames.count == 1 {
                        return .methodCall(target: .variable(unionNames[0]), method: name, args: resArgs)
                    }
                    return .variantCandidates(unionNames: unionNames, variant: name, args: resArgs)
                case .none:
                    return .call(name: name, args: resArgs)
                }

            case .genericCall(let name, let typeArgs, let args):
                let resTypeArgs = try typeArgs.map {
                    try resolveGenericTypeArg($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: [])
                }
                let resArgs = try args.map {
                    LilaCallArg(label: $0.label, marker: $0.marker, expr: try resolveExpr($0.expr, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))
                }
                let resolvedName: String
                if name.contains(".") {
                    resolvedName = try resolveDottedExprCalleeName(
                        name.split(separator: ".").map(String.init),
                        in: moduleID,
                        openScopeID: openScopeID,
                        localScopes: localScopes,
                        tree: tree
                    )
                } else {
                    switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree) {
                    case .module:
                        throw LilaCompileError.moduleUsedAsValue(name)
                    case .declaration(let decl):
                        resolvedName = decl.canonicalName
                    case .localBinding, .unionVariants, .none:
                        resolvedName = name
                    }
                }
                return .genericCall(name: resolvedName, typeArgs: resTypeArgs, args: resArgs)

            case .qualifiedVariant(let typeName, let typeArgs, let variant, let args):
                let resTypeArgs = try typeArgs.map {
                    try resolveGenericTypeArg($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: [])
                }
                let resArgs = try args?.map {
                    LilaCallArg(label: $0.label, marker: $0.marker, expr: try resolveExpr($0.expr, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))
                }
                let resolvedUnion: String
                if typeName.contains(".") {
                    resolvedUnion = try resolveDottedTypeOrTypespecName(
                        typeName.split(separator: ".").map(String.init),
                        in: moduleID,
                        openScopeID: openScopeID,
                        localScopes: localScopes,
                        tree: tree
                    )
                } else {
                    switch try lookupUnqualified(typeName, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree) {
                    case .module:
                        throw LilaCompileError.moduleUsedAsType(typeName)
                    case .declaration(let decl):
                        resolvedUnion = decl.canonicalName
                    default:
                        resolvedUnion = typeName
                    }
                }
                return .qualifiedVariant(typeName: resolvedUnion, typeArgs: resTypeArgs, variant: variant, args: resArgs)

            case .memberAccess:
                if let chain = extractDottedExprChain(expr),
                   let first = chain.first,
                   first != "reflect", first != "self" {
                    if case .module(let startMod) = try lookupUnqualified(first, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree) {
                        let (decl, remaining) = try walkModulePathToDecl(
                            Array(chain.dropFirst()),
                            startModule: startMod,
                            fullPath: chain.joined(separator: "."),
                            viewerModule: moduleID,
                            asType: false,
                            tree: tree
                        )
                        var current: LilaExpr = .variable(decl.canonicalName)
                        for rem in remaining {
                            current = .memberAccess(target: current, member: rem)
                        }
                        return current
                    }
                }
                guard case .memberAccess(let target, let member) = expr else { return expr }
                return .memberAccess(
                    target: try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                    member: member
                )

            case .methodCall(let target, let method, let args):
                let resArgs = try args.map {
                    LilaCallArg(label: $0.label, marker: $0.marker, expr: try resolveExpr($0.expr, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))
                }
                if let prefixChain = extractDottedExprChain(target),
                   let first = prefixChain.first,
                   first != "reflect", first != "self" {
                    if case .module(let startMod) = try lookupUnqualified(first, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree) {
                        let fullChain = prefixChain + [method]
                        let (decl, remaining) = try walkModulePathToDecl(
                            Array(fullChain.dropFirst()),
                            startModule: startMod,
                            fullPath: fullChain.joined(separator: "."),
                            viewerModule: moduleID,
                            asType: false,
                            tree: tree
                        )
                        if remaining.isEmpty {
                            return .call(name: decl.canonicalName, args: resArgs)
                        }
                        var current: LilaExpr = .variable(decl.canonicalName)
                        for rem in remaining.dropLast() {
                            current = .memberAccess(target: current, member: rem)
                        }
                        return .methodCall(target: current, method: remaining.last!, args: resArgs)
                    }
                }
                return .methodCall(
                    target: try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                    method: method,
                    args: resArgs
                )

            case .callValue(let callee, let args):
                return .callValue(
                    callee: try resolveExpr(callee, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                    args: try args.map {
                        LilaCallArg(label: $0.label, marker: $0.marker, expr: try resolveExpr($0.expr, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))
                    }
                )

            case .arrayLiteral(let elems):
                let resElems = try elems.map {
                    try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
                }
                if case .declaration(let decl) = try lookupUnqualified("Array", in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree),
                   decl.canonicalName == "Collections.Array" {
                    return .arrayLiteral(resElems)
                }
                return .unopenedArrayLiteral(resElems)

            case .unopenedArrayLiteral(let elems):
                return .unopenedArrayLiteral(try elems.map {
                    try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
                })

            case .subscriptAccess(let target, let index):
                return .subscriptAccess(
                    target: try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                    index: try resolveExpr(index, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
                )

            case .intrinsicCall(let name, let typeArgs, let args):
                return .intrinsicCall(
                    name: name,
                    typeArgs: try typeArgs.map { try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: []) },
                    args: try args.map { try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams) }
                )

            case .constructBuffer(let elems, let cap):
                return .constructBuffer(
                    elements: try elems.map { try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams) },
                    capacity: cap
                )

            case .comptimeExpr(let inner):
                return .comptimeExpr(try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))

            case .compileError(let msg):
                return .compileError(try resolveExpr(msg, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))

            case .reflectCall(let method, let rawTargetType, let args):
                let resTarget = try rawTargetType.map { t -> LilaType in
                    if let chain = extractDottedCustomChain(t), chain.count >= 2,
                       !activeTypeParams.contains(chain[0]), chain[0] != "Self" {
                        if case .module(let startMod) = try lookupUnqualified(chain[0], in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree) {
                            let (decl, remaining) = try walkModulePathToDecl(
                                Array(chain.dropFirst()),
                                startModule: startMod,
                                fullPath: chain.joined(separator: "."),
                                viewerModule: moduleID,
                                asType: true,
                                tree: tree
                            )
                            var result: LilaType = .custom(decl.canonicalName)
                            for rem in remaining {
                                result = .associated(base: result, member: rem)
                            }
                            return result
                        }
                    }
                    return try resolveType(t, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: [])
                }
                let resArgs = try args.map {
                    try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
                }
                return .reflectCall(method: method, targetType: resTarget, args: resArgs)

            case .takes(let inner):
                return .takes(try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))

            case .allocPointer(let kind, let val):
                return .allocPointer(kind: kind, value: try resolveExpr(val, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))

            case .convertPointer(let kind, let inner):
                return .convertPointer(kind: kind, expr: try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))

            case .invocation(let inner):
                return .invocation(try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))

            case .createInvocation(let fnName, let args, let movedVars):
                return .createInvocation(
                    functionName: fnName,
                    args: try args.map { try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams) },
                    movedVars: movedVars
                )

            case .tryExpr(let inner, let targetResultType):
                return .tryExpr(
                    try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                    targetResultType: targetResultType
                )
            }
        }

        func resolvePattern(
            _ pattern: LilaPattern,
            in moduleID: ModuleID,
            openScopeID: OpenScopeID?,
            localScopes: [LocalScope],
            boundNames: inout Set<String>
        ) throws -> LilaPattern {
            switch pattern {
            case .wildcard:
                return .wildcard
            case .identifier(let name):
                boundNames.insert(name)
                return .identifier(name)
            case .binding(let name):
                boundNames.insert(name)
                return .binding(name)
            case .variant(let rawTypeName, let variantName, let subs):
                let resTypeName: String?
                if let tn = rawTypeName {
                    if tn.contains(".") {
                        resTypeName = try resolveDottedTypeOrTypespecName(
                            tn.split(separator: ".").map(String.init),
                            in: moduleID,
                            openScopeID: openScopeID,
                            localScopes: localScopes,
                            tree: tree
                        )
                    } else {
                        switch try lookupUnqualified(tn, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree) {
                        case .module:
                            throw LilaCompileError.moduleUsedAsType(tn)
                        case .declaration(let decl):
                            resTypeName = decl.canonicalName
                        default:
                            resTypeName = tn
                        }
                    }
                } else {
                    resTypeName = nil
                }
                let resSubs = try subs.map {
                    try resolvePattern($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, boundNames: &boundNames)
                }
                return .variant(typeName: resTypeName, name: variantName, subpatterns: resSubs)
            }
        }

        func resolveBlockStatements(
            _ stmts: [LilaStmt],
            in moduleID: ModuleID,
            openScopeID: OpenScopeID?,
            localScopes: [LocalScope],
            activeTypeParams: Set<String>
        ) throws -> [LilaStmt] {
            var scopes = localScopes
            scopes.append(LocalScope())
            // Pre-populate block-local declarations so forward-referenced/mutually-recursive local decls shadow outer opens.
            for stmt in stmts {
                switch stmt {
                case .funcDecl(_, _, _, let name, _, _, _, _, _):
                    scopes[scopes.count - 1].valueLocals.insert(name)
                case .structDecl(_, let name, _, _, _, _),
                     .unionDecl(_, let name, _, _, _),
                     .objectDecl(_, _, _, let name, _, _, _, _, _, _, _, _),
                     .newtypeDecl(_, let name, _, _),
                     .aliasTypeDecl(_, let name, _),
                     .genericAliasDecl(_, let name, _, _),
                     .typespecDecl(_, let name, _, _, _, _):
                    scopes[scopes.count - 1].typeLocals.insert(name)
                case .aliasDecl(_, let name, _):
                    scopes[scopes.count - 1].valueLocals.insert(name)
                    scopes[scopes.count - 1].typeLocals.insert(name)
                default:
                    break
                }
            }
            var out: [LilaStmt] = []

            for stmt in stmts {
                switch stmt {
                case .moduleDecl(_, let path, _):
                    throw LilaCompileError.moduleInsideFunction(path.joined(separator: "."))
                case .moduleHeader(_, let path):
                    throw LilaCompileError.moduleInsideFunction(path.joined(separator: "."))

                case .openDecl(let path):
                    let targetID = try resolveOpenPath(path, from: moduleID, in: tree)
                    if !scopes[scopes.count - 1].openedModules.contains(targetID) {
                        scopes[scopes.count - 1].openedModules.append(targetID)
                    }

                case .letDecl(let vis, let name, let rawType, let val):
                    guard vis == .private else {
                        throw LilaCompileError.invalidTopLevelStatement("visibility modifier in function/block body")
                    }
                    let resType = try rawType.map { try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, assocNames: []) }
                    let resVal = try resolveExpr(val, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    scopes[scopes.count - 1].valueLocals.insert(name)
                    out.append(.letDecl(visibility: .private, name: name, type: resType, value: resVal))

                case .varDecl(let name, let rawType, let val):
                    let resType = try rawType.map { try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, assocNames: []) }
                    let resVal = try resolveExpr(val, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    scopes[scopes.count - 1].valueLocals.insert(name)
                    out.append(.varDecl(name: name, type: resType, value: resVal))

                case .assignment(let name, let val):
                    let resVal = try resolveExpr(val, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: scopes, tree: tree) {
                    case .localBinding:
                        out.append(.assignment(name: name, value: resVal))
                    case .module:
                        throw LilaCompileError.moduleUsedAsValue(name)
                    case .declaration(let decl):
                        out.append(.assignment(name: decl.canonicalName, value: resVal))
                    case .unionVariants, .none:
                        out.append(.assignment(name: name, value: resVal))
                    }

                case .memberAssignment(let target, let member, let val):
                    let resVal = try resolveExpr(val, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    if let prefixChain = extractDottedExprChain(target),
                       let first = prefixChain.first,
                       first != "reflect", first != "self",
                       case .module(let startMod) = try lookupUnqualified(first, in: moduleID, openScopeID: openScopeID, localScopes: scopes, tree: tree) {
                        let fullChain = prefixChain + [member]
                        let (decl, remaining) = try walkModulePathToDecl(
                            Array(fullChain.dropFirst()),
                            startModule: startMod,
                            fullPath: fullChain.joined(separator: "."),
                            viewerModule: moduleID,
                            asType: false,
                            tree: tree
                        )
                        if remaining.isEmpty {
                            out.append(.assignment(name: decl.canonicalName, value: resVal))
                            break
                        }
                        var current: LilaExpr = .variable(decl.canonicalName)
                        for rem in remaining.dropLast() {
                            current = .memberAccess(target: current, member: rem)
                        }
                        out.append(.memberAssignment(target: current, member: remaining.last!, value: resVal))
                        break
                    }
                    let resTarget = try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    out.append(.memberAssignment(target: resTarget, member: member, value: resVal))

                case .subscriptAssignment(let target, let index, let val):
                    out.append(.subscriptAssignment(
                        target: try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams),
                        index: try resolveExpr(index, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams),
                        value: try resolveExpr(val, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    ))

                case .builtInCall(let name, let arg):
                    out.append(.builtInCall(
                        name: name,
                        arg: try resolveExpr(arg, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    ))

                case .ifElse(let cond, let thenB, let elseB):
                    let resCond = try resolveExpr(cond, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    let resThen = try resolveBlockStatements(thenB, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    let resElse = try elseB.map {
                        try resolveBlockStatements($0, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    }
                    out.append(.ifElse(cond: resCond, thenBranch: resThen, elseBranch: resElse))

                case .whileLoop(let cond, let body):
                    out.append(.whileLoop(
                        cond: try resolveExpr(cond, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams),
                        body: try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    ))

                case .forLoop(let varName, let start, let end, let body):
                    let resStart = try resolveExpr(start, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    let resEnd = try resolveExpr(end, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    var bodyScopes = scopes
                    bodyScopes.append(LocalScope(valueLocals: [varName]))
                    let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: bodyScopes, activeTypeParams: activeTypeParams)
                    out.append(.forLoop(varName: varName, start: resStart, end: resEnd, body: resBody))

                case .forEachLoop(let varName, let coll, let body):
                    let resColl = try resolveExpr(coll, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    var bodyScopes = scopes
                    bodyScopes.append(LocalScope(valueLocals: [varName]))
                    let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: bodyScopes, activeTypeParams: activeTypeParams)
                    out.append(.forEachLoop(varName: varName, collection: resColl, body: resBody))

                case .breakStmt, .continueStmt:
                    out.append(stmt)

                case .returnStmt(let expr):
                    out.append(.returnStmt(try expr.map {
                        try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    }))

                case .matchStmt(let subject, let arms):
                    let resSub = try resolveExpr(subject, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    let resArms: [LilaMatchArm] = try arms.map { arm in
                        var bound = Set<String>()
                        let resPat = try resolvePattern(arm.pattern, in: moduleID, openScopeID: openScopeID, localScopes: scopes, boundNames: &bound)
                        var armScopes = scopes
                        armScopes.append(LocalScope(valueLocals: bound))
                        let resBody = try resolveBlockStatements(arm.body, in: moduleID, openScopeID: openScopeID, localScopes: armScopes, activeTypeParams: activeTypeParams)
                        return LilaMatchArm(pattern: resPat, body: resBody, visibleModuleNames: [])
                    }
                    out.append(.matchStmt(subject: resSub, arms: resArms))

                case .funcDecl(let vis, let ann, let isCt, let name, let tp, let params, let ret, let body, let whereDecls):
                    guard vis == .private else {
                        throw LilaCompileError.invalidTopLevelStatement("visibility modifier on local function '\(name)'")
                    }
                    let (resTp, fnTypeParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: scopes, outerTypeParams: activeTypeParams)
                    let resParams = try params.map {
                        LilaParam(
                            name: $0.name,
                            type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: fnTypeParams, assocNames: []),
                            isTakes: $0.isTakes,
                            isComptime: $0.isComptime
                        )
                    }
                    let resRet = try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: fnTypeParams, assocNames: [])
                    scopes[scopes.count - 1].valueLocals.insert(name)
                    let fnComptimes = Set(resTp.filter(\.isComptime).map(\.name))
                    let fnLocals = Set(params.map(\.name)).union(fnComptimes)
                    if !whereDecls.isEmpty {
                        let parentPrefix = tree.nodes[moduleID].canonicalPrefix
                        let enclCanonBase = parentPrefix.isEmpty ? name : "\(parentPrefix).\(name)"
                        let (resWhere, resBody) = try resolveWhereModule(
                            whereDecls: whereDecls,
                            wherePrefix: allocateWherePrefix(forEnclosing: enclCanonBase),
                            enclosingDisplayName: name,
                            enclosingParamNames: Set(params.map(\.name)),
                            enclosingComptimeNames: fnComptimes,
                            enclosingTypeParamNames: fnTypeParams,
                            enclosingAssocNames: [],
                            enclosingBody: body,
                            outerScopes: scopes,
                            in: moduleID,
                            openScopeID: openScopeID
                        )
                        out.append(.funcDecl(visibility: .private, annotations: ann, isComptime: isCt, name: name, typeParams: resTp, params: resParams, returnType: resRet, body: resBody, whereDecls: resWhere))
                    } else {
                        var fnScopes = scopes
                        fnScopes.append(LocalScope(valueLocals: fnLocals))
                        let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: fnScopes, activeTypeParams: fnTypeParams)
                        out.append(.funcDecl(visibility: .private, annotations: ann, isComptime: isCt, name: name, typeParams: resTp, params: resParams, returnType: resRet, body: resBody, whereDecls: []))
                    }

                case .aliasDecl(let vis, let name, let target):
                    guard vis == .private else {
                        throw LilaCompileError.invalidTopLevelStatement("visibility modifier on local alias '\(name)'")
                    }
                    let resolvedTarget = try resolveAliasTargetName(target, in: moduleID, openScopeID: openScopeID, localScopes: scopes)
                    scopes[scopes.count - 1].valueLocals.insert(name)
                    scopes[scopes.count - 1].typeLocals.insert(name)
                    out.append(.aliasDecl(visibility: .private, name: name, target: resolvedTarget))

                case .aliasTypeDecl(let vis, let name, let targetType):
                    guard vis == .private else {
                        throw LilaCompileError.invalidTopLevelStatement("visibility modifier on local alias '\(name)'")
                    }
                    let resTarget = try resolveType(targetType, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, assocNames: [])
                    scopes[scopes.count - 1].typeLocals.insert(name)
                    out.append(.aliasTypeDecl(visibility: .private, name: name, targetType: resTarget))

                case .genericAliasDecl(let vis, let name, let tp, let targetType):
                    guard vis == .private else {
                        throw LilaCompileError.invalidTopLevelStatement("visibility modifier on local alias '\(name)'")
                    }
                    let (resTp, gaParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: scopes, outerTypeParams: activeTypeParams)
                    let resTarget = try resolveType(targetType, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: gaParams, assocNames: [])
                    scopes[scopes.count - 1].typeLocals.insert(name)
                    out.append(.genericAliasDecl(visibility: .private, name: name, typeParams: resTp, targetType: resTarget))

                case .structDecl(let vis, let name, let tp, let conf, let fields, let deinitBody):
                    guard vis == .private else {
                        throw LilaCompileError.invalidTopLevelStatement("visibility modifier on local struct '\(name)'")
                    }
                    let (resTp, stParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: scopes, outerTypeParams: activeTypeParams)
                    let resConf = try resolveConformances(conf, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: stParams)
                    let resFields = try fields.map {
                        LilaStructField(name: $0.name, type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: stParams, assocNames: []))
                    }
                    var deinitScopes = scopes
                    deinitScopes.append(LocalScope(valueLocals: Set(resFields.map(\.name))))
                    let resDeinit = try deinitBody.map {
                        try resolveBlockStatements($0, in: moduleID, openScopeID: openScopeID, localScopes: deinitScopes, activeTypeParams: stParams)
                    }
                    scopes[scopes.count - 1].typeLocals.insert(name)
                    out.append(.structDecl(visibility: .private, name: name, typeParams: resTp, conformances: resConf, fields: resFields, deinitBody: resDeinit))

                case .unionDecl(let vis, let name, let tp, let conf, let variants):
                    guard vis == .private else {
                        throw LilaCompileError.invalidTopLevelStatement("visibility modifier on local union '\(name)'")
                    }
                    let (resTp, uParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: scopes, outerTypeParams: activeTypeParams)
                    let resConf = try resolveConformances(conf, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: uParams)
                    let resVariants = try variants.map { v in
                        LilaUnionVariant(
                            name: v.name,
                            fields: try v.fields.map {
                                LilaStructField(name: $0.name, type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: uParams, assocNames: []))
                            }
                        )
                    }
                    scopes[scopes.count - 1].typeLocals.insert(name)
                    out.append(.unionDecl(visibility: .private, name: name, typeParams: resTp, conformances: resConf, variants: resVariants))

                case .objectDecl(let vis, let ann, let isSync, let name, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops):
                    guard vis == .private else {
                        throw LilaCompileError.invalidTopLevelStatement("visibility modifier on local object '\(name)'")
                    }
                    let resolved = try resolveObjectDeclBody(
                        visibility: .private, annotations: ann, isSynchronized: isSync, canonicalName: name,
                        typeParams: tp, conformances: conf, associatedTypes: assoc,
                        fields: fields, initializer: initDecl, deinitDecl: deinitDecl,
                        methods: methods, operators: ops,
                        in: moduleID, openScopeID: openScopeID, localScopes: scopes, outerTypeParams: activeTypeParams
                    )
                    scopes[scopes.count - 1].typeLocals.insert(name)
                    out.append(resolved)

                case .newtypeDecl(let vis, let name, let underlying, let conf):
                    guard vis == .private else {
                        throw LilaCompileError.invalidTopLevelStatement("visibility modifier on local newtype '\(name)'")
                    }
                    let resU = try resolveType(underlying, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, assocNames: [])
                    let resConf = try resolveConformances(conf, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    scopes[scopes.count - 1].typeLocals.insert(name)
                    out.append(.newtypeDecl(visibility: .private, name: name, underlyingType: resU, conformances: resConf))

                case .typespecDecl(let vis, let name, let isSealed, let tp, let permitted, let body):
                    guard vis == .private else {
                        throw LilaCompileError.invalidTopLevelStatement("visibility modifier on local typespec '\(name)'")
                    }
                    let (resTp, tsParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: scopes, outerTypeParams: activeTypeParams)
                    let resPerm = try permitted?.map { try resolvePermittedTypeName($0, in: moduleID, openScopeID: openScopeID, localScopes: scopes) }
                    let resBody = try body.map { try resolveTypespecExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: tsParams) }
                    scopes[scopes.count - 1].typeLocals.insert(name)
                    out.append(.typespecDecl(visibility: .private, name: name, isSealed: isSealed, typeParams: resTp, permittedTypes: resPerm, body: resBody))

                case .comptimeBlock(let body):
                    let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    out.append(.comptimeBlock(resBody))

                case .expr(let e):
                    out.append(.expr(try resolveExpr(e, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)))
                }
            }
            return out
        }

        func resolveAliasTargetName(_ target: String, in moduleID: ModuleID, openScopeID: OpenScopeID?, localScopes: [LocalScope]) throws -> String {
            if target.contains(".") {
                return try resolveDottedExprCalleeName(
                    target.split(separator: ".").map(String.init),
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: localScopes,
                    ignoreValueLocals: true,
                    tree: tree
                )
            }
            switch try lookupUnqualified(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree) {
            case .module:
                throw LilaCompileError.moduleUsedAsType(target)
            case .declaration(let decl):
                return decl.canonicalName
            case .localBinding, .unionVariants, .none:
                return target
            }
        }

        func resolvePermittedTypeName(_ name: String, in moduleID: ModuleID, openScopeID: OpenScopeID?, localScopes: [LocalScope]) throws -> String {
            if name.contains(".") {
                return try resolveDottedTypeOrTypespecName(
                    name.split(separator: ".").map(String.init),
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: localScopes,
                    tree: tree
                )
            }
            switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree) {
            case .module:
                throw LilaCompileError.moduleUsedAsType(name)
            case .declaration(let decl):
                return decl.canonicalName
            default:
                return name
            }
        }

        func resolveObjectDeclBody(
            visibility: LilaVisibility,
            annotations: LilaAnnotations,
            isSynchronized: Bool,
            canonicalName: String,
            typeParams: [LilaTypeParam],
            conformances: [LilaTypespecRef],
            associatedTypes: [LilaAssociatedTypeBinding],
            fields: [LilaObjectField],
            initializer: LilaObjectInit?,
            deinitDecl: LilaObjectDeinit?,
            methods: [LilaObjectMethod],
            operators: [LilaOperatorDecl],
            in moduleID: ModuleID,
            openScopeID: OpenScopeID?,
            localScopes: [LocalScope],
            outerTypeParams: Set<String>
        ) throws -> LilaStmt {
            let (resTp, objTypeParams) = try resolveTypeParams(typeParams, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, outerTypeParams: outerTypeParams)
            let objComptimeNames = Set(resTp.filter(\.isComptime).map(\.name))
            var objBaseScopes = localScopes
            if !objComptimeNames.isEmpty {
                objBaseScopes.append(LocalScope(valueLocals: objComptimeNames))
            }
            let assocNames = Set(associatedTypes.map(\.name))
            let resConf = try resolveConformances(conformances, in: moduleID, openScopeID: openScopeID, localScopes: objBaseScopes, activeTypeParams: objTypeParams)
            let resAssoc = try associatedTypes.map {
                LilaAssociatedTypeBinding(
                    name: $0.name,
                    type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: objBaseScopes, activeTypeParams: objTypeParams, assocNames: assocNames)
                )
            }
            let resFields = try fields.map { f in
                LilaObjectField(
                    visibility: f.visibility,
                    isMutable: f.isMutable,
                    name: f.name,
                    type: try resolveType(f.type, in: moduleID, openScopeID: openScopeID, localScopes: objBaseScopes, activeTypeParams: objTypeParams, assocNames: assocNames),
                    defaultValue: try f.defaultValue.map {
                        try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: objBaseScopes, activeTypeParams: objTypeParams)
                    }
                )
            }
            let resInit = try initializer.map { initDef -> LilaObjectInit in
                let resParams = try initDef.params.map {
                    LilaParam(
                        name: $0.name,
                        type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: objBaseScopes, activeTypeParams: objTypeParams, assocNames: assocNames),
                        isTakes: $0.isTakes,
                        isComptime: $0.isComptime
                    )
                }
                if !initDef.whereDecls.isEmpty {
                    let (resWhere, resBody) = try resolveWhereModule(
                        whereDecls: initDef.whereDecls,
                        wherePrefix: allocateWherePrefix(forEnclosing: "\(canonicalName).init"),
                        enclosingDisplayName: "init",
                        enclosingParamNames: Set(initDef.params.map(\.name)),
                        enclosingComptimeNames: objComptimeNames,
                        enclosingTypeParamNames: objTypeParams,
                        enclosingAssocNames: assocNames,
                        enclosingBody: initDef.body,
                        outerScopes: localScopes,
                        in: moduleID,
                        openScopeID: openScopeID
                    )
                    return LilaObjectInit(annotations: initDef.annotations, visibility: initDef.visibility, params: resParams, body: resBody, whereDecls: resWhere)
                }
                var initScopes = objBaseScopes
                initScopes.append(LocalScope(valueLocals: Set(initDef.params.map(\.name))))
                let resBody = try resolveBlockStatements(initDef.body, in: moduleID, openScopeID: openScopeID, localScopes: initScopes, activeTypeParams: objTypeParams)
                return LilaObjectInit(annotations: initDef.annotations, visibility: initDef.visibility, params: resParams, body: resBody)
            }
            let resDeinit = try deinitDecl.map { d -> LilaObjectDeinit in
                if !d.whereDecls.isEmpty {
                    let (resWhere, resBody) = try resolveWhereModule(
                        whereDecls: d.whereDecls,
                        wherePrefix: allocateWherePrefix(forEnclosing: "\(canonicalName).deinit"),
                        enclosingDisplayName: "deinit",
                        enclosingParamNames: [],
                        enclosingComptimeNames: objComptimeNames,
                        enclosingTypeParamNames: objTypeParams,
                        enclosingAssocNames: assocNames,
                        enclosingBody: d.body,
                        outerScopes: localScopes,
                        in: moduleID,
                        openScopeID: openScopeID
                    )
                    return LilaObjectDeinit(annotations: d.annotations, body: resBody, whereDecls: resWhere)
                }
                let resBody = try resolveBlockStatements(d.body, in: moduleID, openScopeID: openScopeID, localScopes: objBaseScopes, activeTypeParams: objTypeParams)
                return LilaObjectDeinit(annotations: d.annotations, body: resBody)
            }
            let resMethods = try methods.map { m -> LilaObjectMethod in
                let resParams = try m.params.map {
                    LilaParam(
                        name: $0.name,
                        type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: objBaseScopes, activeTypeParams: objTypeParams, assocNames: assocNames),
                        isTakes: $0.isTakes,
                        isComptime: $0.isComptime
                    )
                }
                let resRet = try resolveType(m.returnType, in: moduleID, openScopeID: openScopeID, localScopes: objBaseScopes, activeTypeParams: objTypeParams, assocNames: assocNames)
                if !m.whereDecls.isEmpty {
                    let (resWhere, resBody) = try resolveWhereModule(
                        whereDecls: m.whereDecls,
                        wherePrefix: allocateWherePrefix(forEnclosing: "\(canonicalName).\(m.name)"),
                        enclosingDisplayName: m.name,
                        enclosingParamNames: Set(m.params.map(\.name)),
                        enclosingComptimeNames: objComptimeNames,
                        enclosingTypeParamNames: objTypeParams,
                        enclosingAssocNames: assocNames,
                        enclosingBody: m.body,
                        outerScopes: localScopes,
                        in: moduleID,
                        openScopeID: openScopeID
                    )
                    return LilaObjectMethod(annotations: m.annotations, visibility: m.visibility, isMutating: m.isMutating, name: m.name, params: resParams, returnType: resRet, body: resBody, whereDecls: resWhere)
                }
                var mScopes = objBaseScopes
                mScopes.append(LocalScope(valueLocals: Set(m.params.map(\.name))))
                let resBody = try resolveBlockStatements(m.body, in: moduleID, openScopeID: openScopeID, localScopes: mScopes, activeTypeParams: objTypeParams)
                return LilaObjectMethod(annotations: m.annotations, visibility: m.visibility, isMutating: m.isMutating, name: m.name, params: resParams, returnType: resRet, body: resBody)
            }
            let resOps = try operators.map { op -> LilaOperatorDecl in
                let resParams = try op.params.map {
                    LilaParam(
                        name: $0.name,
                        type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: objBaseScopes, activeTypeParams: objTypeParams, assocNames: assocNames),
                        isTakes: $0.isTakes,
                        isComptime: $0.isComptime
                    )
                }
                let resRet = try resolveType(op.returnType, in: moduleID, openScopeID: openScopeID, localScopes: objBaseScopes, activeTypeParams: objTypeParams, assocNames: assocNames)
                if !op.whereDecls.isEmpty {
                    let (resWhere, resBody) = try resolveWhereModule(
                        whereDecls: op.whereDecls,
                        wherePrefix: allocateWherePrefix(forEnclosing: "\(canonicalName).op_\(op.op.mangledName)"),
                        enclosingDisplayName: "operator \(op.op.rawValue)",
                        enclosingParamNames: Set(op.params.map(\.name)),
                        enclosingComptimeNames: objComptimeNames,
                        enclosingTypeParamNames: objTypeParams,
                        enclosingAssocNames: assocNames,
                        enclosingBody: op.body,
                        outerScopes: localScopes,
                        in: moduleID,
                        openScopeID: openScopeID
                    )
                    return LilaOperatorDecl(annotations: op.annotations, visibility: op.visibility, op: op.op, params: resParams, returnType: resRet, body: resBody, whereDecls: resWhere)
                }
                var opScopes = objBaseScopes
                opScopes.append(LocalScope(valueLocals: Set(op.params.map(\.name))))
                let resBody = try resolveBlockStatements(op.body, in: moduleID, openScopeID: openScopeID, localScopes: opScopes, activeTypeParams: objTypeParams)
                return LilaOperatorDecl(annotations: op.annotations, visibility: op.visibility, op: op.op, params: resParams, returnType: resRet, body: resBody)
            }
            return .objectDecl(
                visibility: visibility,
                annotations: annotations,
                isSynchronized: isSynchronized,
                name: canonicalName,
                typeParams: resTp,
                conformances: resConf,
                associatedTypes: resAssoc,
                fields: resFields,
                initializer: resInit,
                deinitDecl: resDeinit,
                methods: resMethods,
                operators: resOps
            )
        }

        func resolveWhereModule(
            whereDecls: [LilaStmt],
            wherePrefix: String,
            enclosingDisplayName: String,
            enclosingParamNames: Set<String>,
            enclosingComptimeNames: Set<String>,
            enclosingTypeParamNames: Set<String>,
            enclosingAssocNames: Set<String>,
            enclosingBody: [LilaStmt],
            outerScopes: [LocalScope],
            in moduleID: ModuleID,
            openScopeID: OpenScopeID?
        ) throws -> (resolvedWhere: [LilaStmt], resolvedBody: [LilaStmt]) {
            // 1. Validate permitted constructs and collect `open` directives + declared entries.
            var whereOpens: [ModuleID] = []
            var whereEntries: [String: ModuleDeclEntry] = [:]
            var declaredOrder: [(name: String, entry: ModuleDeclEntry)] = []

            func registerWhereDecl(name: String, kind: ModuleDeclKind, unionVariants: [String] = [], isComptimeFunc: Bool = false) throws {
                if LilaType.builtInTypeNames.contains(name) {
                    throw LilaCompileError.cannotRedefineBuiltInType(name)
                }
                if LilaType.builtInTypespecNames.contains(name) {
                    throw LilaCompileError.cannotRedefineBuiltInTypespec(name)
                }
                if whereEntries[name] != nil {
                    throw LilaCompileError.duplicateDeclaration(name)
                }
                if name == enclosingDisplayName {
                    throw LilaCompileError.whereDeclConflictsWithEnclosing(name: name, enclosing: enclosingDisplayName)
                }
                if enclosingParamNames.contains(name) {
                    throw LilaCompileError.whereDeclConflictsWithParameter(name: name, param: name, enclosing: enclosingDisplayName)
                }
                let canon = "\(wherePrefix).\(name)"
                let entry = ModuleDeclEntry(
                    name: name,
                    canonicalName: canon,
                    kind: kind,
                    visibility: .private,
                    ownerModule: moduleID,
                    unionVariantNames: unionVariants,
                    isModuleConst: kind == .letDecl,
                    isComptimeFunc: isComptimeFunc
                )
                whereEntries[name] = entry
                declaredOrder.append((name: name, entry: entry))
            }

            for decl in whereDecls {
                switch decl {
                case .openDecl(let path):
                    let targetID = try resolveOpenPath(path, from: moduleID, in: tree)
                    if !whereOpens.contains(targetID) {
                        whereOpens.append(targetID)
                    }
                case .funcDecl(_, _, let isCt, let name, _, _, _, _, _):
                    try registerWhereDecl(name: name, kind: .funcDecl, isComptimeFunc: isCt)
                case .letDecl(_, let name, _, _):
                    try registerWhereDecl(name: name, kind: .letDecl)
                case .structDecl(_, let name, _, _, _, _):
                    try registerWhereDecl(name: name, kind: .structDecl)
                case .unionDecl(_, let name, _, _, let variants):
                    try registerWhereDecl(name: name, kind: .unionDecl, unionVariants: variants.map(\.name))
                case .objectDecl(_, _, _, let name, _, _, _, _, _, _, _, _):
                    try registerWhereDecl(name: name, kind: .objectDecl)
                case .newtypeDecl(_, let name, _, _):
                    try registerWhereDecl(name: name, kind: .newtypeDecl)
                case .aliasDecl(_, let name, _), .aliasTypeDecl(_, let name, _), .genericAliasDecl(_, let name, _, _):
                    try registerWhereDecl(name: name, kind: .aliasDecl)
                case .typespecDecl(_, let name, _, _, _, _):
                    try registerWhereDecl(name: name, kind: .typespecDecl)
                case .comptimeBlock:
                    break
                case .varDecl:
                    throw LilaCompileError.whereDeclNotAllowed(kind: "mutable 'var' declaration")
                case .moduleDecl, .moduleHeader:
                    throw LilaCompileError.whereDeclNotAllowed(kind: "'module' declaration")
                default:
                    throw LilaCompileError.whereDeclNotAllowed(kind: "executable statement")
                }
            }

            // 2. Check module collisions and emit shadowing warnings against outer declarations.
            var checkOuterScopes = outerScopes
            if !whereOpens.isEmpty {
                checkOuterScopes.append(LocalScope(openedModules: whereOpens))
            }
            for (name, _) in declaredOrder {
                try checkLocalBindingDoesNotShadowVisibleModule(name, in: moduleID, openScopeID: openScopeID, localScopes: checkOuterScopes, tree: tree)
                if let outerLookup = try? lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: checkOuterScopes, tree: tree) {
                    switch outerLookup {
                    case .localBinding, .declaration, .unionVariants:
                        warnings.append(
                            LilaCompileWarning(
                                message: "'\(name)' in 'where' module of '\(enclosingDisplayName)' shadows an outer declaration"
                            )
                        )
                    case .module, .none:
                        break
                    }
                }
            }

            // 3. Build inner lookup scopes for declarations inside `where`
            // (`whereOpens` stays strictly inside `whereInnerScopes` and never enters `bodyScopes`).
            var whereInnerScopes = outerScopes
            if !enclosingComptimeNames.isEmpty {
                whereInnerScopes.append(LocalScope(valueLocals: enclosingComptimeNames))
            }
            if !whereOpens.isEmpty {
                whereInnerScopes.append(LocalScope(openedModules: whereOpens))
            }
            whereInnerScopes.append(LocalScope(whereDecls: whereEntries))

            var whereConsts: [(canonicalName: String, stmt: LilaStmt)] = []
            var whereOtherDecls: [LilaStmt] = []
            var whereFuncRefs: [String: (vars: Set<String>, calls: Set<String>)] = [:]

            for decl in whereDecls {
                switch decl {
                case .openDecl:
                    break

                case .letDecl(_, let name, let rawType, let val):
                    let canon = whereEntries[name]!.canonicalName
                    let resType = try rawType.map {
                        try resolveType($0, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: enclosingTypeParamNames, assocNames: enclosingAssocNames)
                    }
                    let resVal = try resolveExpr(val, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: enclosingTypeParamNames)
                    let wrappedVal: LilaExpr
                    if case .comptimeExpr = resVal {
                        wrappedVal = resVal
                    } else {
                        wrappedVal = .comptimeExpr(resVal)
                    }
                    whereConsts.append((canon, .letDecl(visibility: .private, name: canon, type: resType, value: wrappedVal)))

                case .funcDecl(_, let ann, let isCt, let name, let tp, let params, let ret, let body, let nestedWhere):
                    let canon = whereEntries[name]!.canonicalName
                    let (resTp, fnTypeParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, outerTypeParams: enclosingTypeParamNames)
                    let resParams = try params.map {
                        LilaParam(
                            name: $0.name,
                            type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: fnTypeParams, assocNames: enclosingAssocNames),
                            isTakes: $0.isTakes,
                            isComptime: $0.isComptime
                        )
                    }
                    let resRet = try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: fnTypeParams, assocNames: enclosingAssocNames)
                    let fnComptimes = Set(resTp.filter(\.isComptime).map(\.name))
                    let fnLocals = Set(params.map(\.name)).union(fnComptimes)
                    let resNestedWhere: [LilaStmt]
                    let resBody: [LilaStmt]
                    if !nestedWhere.isEmpty {
                        (resNestedWhere, resBody) = try resolveWhereModule(
                            whereDecls: nestedWhere,
                            wherePrefix: allocateWherePrefix(forEnclosing: canon),
                            enclosingDisplayName: name,
                            enclosingParamNames: Set(params.map(\.name)),
                            enclosingComptimeNames: fnComptimes,
                            enclosingTypeParamNames: fnTypeParams,
                            enclosingAssocNames: enclosingAssocNames,
                            enclosingBody: body,
                            outerScopes: whereInnerScopes,
                            in: moduleID,
                            openScopeID: openScopeID
                        )
                    } else {
                        resNestedWhere = []
                        var fnScopes = whereInnerScopes
                        fnScopes.append(LocalScope(valueLocals: fnLocals))
                        resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: fnScopes, activeTypeParams: fnTypeParams)
                    }
                    var refs = (vars: Set<String>(), calls: Set<String>())
                    collectExprReferences(in: resBody, into: &refs)
                    collectExprReferences(in: resNestedWhere, into: &refs)
                    whereFuncRefs[canon] = refs
                    funcReferencesByCanonical[canon] = refs
                    whereOtherDecls.append(.funcDecl(visibility: .private, annotations: ann, isComptime: isCt, name: canon, typeParams: resTp, params: resParams, returnType: resRet, body: resBody, whereDecls: resNestedWhere))

                case .structDecl(_, let name, let tp, let conf, let fields, let deinitBody):
                    let canon = whereEntries[name]!.canonicalName
                    let (resTp, stParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, outerTypeParams: enclosingTypeParamNames)
                    let resConf = try resolveConformances(conf, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: stParams)
                    let resFields = try fields.map {
                        LilaStructField(
                            name: $0.name,
                            type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: stParams, assocNames: enclosingAssocNames)
                        )
                    }
                    var deinitScopes = whereInnerScopes
                    deinitScopes.append(LocalScope(valueLocals: Set(resFields.map(\.name))))
                    let resDeinit = try deinitBody.map {
                        try resolveBlockStatements($0, in: moduleID, openScopeID: openScopeID, localScopes: deinitScopes, activeTypeParams: stParams)
                    }
                    whereOtherDecls.append(.structDecl(visibility: .private, name: canon, typeParams: resTp, conformances: resConf, fields: resFields, deinitBody: resDeinit))

                case .unionDecl(_, let name, let tp, let conf, let variants):
                    let canon = whereEntries[name]!.canonicalName
                    let (resTp, uParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, outerTypeParams: enclosingTypeParamNames)
                    let resConf = try resolveConformances(conf, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: uParams)
                    let resVariants = try variants.map { v in
                        LilaUnionVariant(
                            name: v.name,
                            fields: try v.fields.map {
                                LilaStructField(
                                    name: $0.name,
                                    type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: uParams, assocNames: enclosingAssocNames)
                                )
                            }
                        )
                    }
                    whereOtherDecls.append(.unionDecl(visibility: .private, name: canon, typeParams: resTp, conformances: resConf, variants: resVariants))

                case .objectDecl(_, let ann, let isSync, let name, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops):
                    let canon = whereEntries[name]!.canonicalName
                    whereOtherDecls.append(try resolveObjectDeclBody(
                        visibility: .private,
                        annotations: ann,
                        isSynchronized: isSync,
                        canonicalName: canon,
                        typeParams: tp,
                        conformances: conf,
                        associatedTypes: assoc,
                        fields: fields,
                        initializer: initDecl,
                        deinitDecl: deinitDecl,
                        methods: methods,
                        operators: ops,
                        in: moduleID,
                        openScopeID: openScopeID,
                        localScopes: whereInnerScopes,
                        outerTypeParams: enclosingTypeParamNames
                    ))

                case .newtypeDecl(_, let name, let underlying, let conf):
                    let canon = whereEntries[name]!.canonicalName
                    let resU = try resolveType(underlying, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: enclosingTypeParamNames, assocNames: enclosingAssocNames)
                    let resConf = try resolveConformances(conf, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: enclosingTypeParamNames)
                    whereOtherDecls.append(.newtypeDecl(visibility: .private, name: canon, underlyingType: resU, conformances: resConf))

                case .aliasDecl(_, let name, let target):
                    let canon = whereEntries[name]!.canonicalName
                    let resTarget = try resolveAliasTargetName(target, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes)
                    canonicalAliasTargets[canon] = resTarget
                    whereOtherDecls.append(.aliasDecl(visibility: .private, name: canon, target: resTarget))

                case .aliasTypeDecl(_, let name, let targetType):
                    let canon = whereEntries[name]!.canonicalName
                    let resTarget = try resolveType(targetType, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: enclosingTypeParamNames, assocNames: enclosingAssocNames)
                    whereOtherDecls.append(.aliasTypeDecl(visibility: .private, name: canon, targetType: resTarget))

                case .genericAliasDecl(_, let name, let tp, let targetType):
                    let canon = whereEntries[name]!.canonicalName
                    let (resTp, gaParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, outerTypeParams: enclosingTypeParamNames)
                    let resTarget = try resolveType(targetType, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: gaParams, assocNames: enclosingAssocNames)
                    whereOtherDecls.append(.genericAliasDecl(visibility: .private, name: canon, typeParams: resTp, targetType: resTarget))

                case .typespecDecl(_, let name, let isSealed, let tp, let permitted, let body):
                    let canon = whereEntries[name]!.canonicalName
                    let (resTp, tsParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, outerTypeParams: enclosingTypeParamNames)
                    let resPerm = try permitted?.map { try resolvePermittedTypeName($0, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes) }
                    let resBody = try body.map { try resolveTypespecExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: tsParams) }
                    whereOtherDecls.append(.typespecDecl(visibility: .private, name: canon, isSealed: isSealed, typeParams: resTp, permittedTypes: resPerm, body: resBody))

                case .comptimeBlock(let body):
                    let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: enclosingTypeParamNames)
                    whereOtherDecls.append(.comptimeBlock(resBody))

                default:
                    break
                }
            }

            let sortedWhereConsts = try sortModuleConstants(
                whereConsts,
                funcReferencesByCanonical: whereFuncRefs.merging(funcReferencesByCanonical) { a, _ in a }
            )
            let resolvedWhereDecls = sortedWhereConsts + whereOtherDecls

            // 4. Resolve enclosing body: inner locals -> params -> `where` decls -> outer scopes.
            // Notice `whereOpens` is omitted so `open` in `where` does not leak into enclosingBody.
            var bodyScopes = outerScopes
            bodyScopes.append(LocalScope(whereDecls: whereEntries))
            let bodyLocals = enclosingParamNames.union(enclosingComptimeNames)
            if !bodyLocals.isEmpty {
                bodyScopes.append(LocalScope(valueLocals: bodyLocals))
            }
            let resolvedBody = try resolveBlockStatements(enclosingBody, in: moduleID, openScopeID: openScopeID, localScopes: bodyScopes, activeTypeParams: enclosingTypeParamNames)
            return (resolvedWhereDecls, resolvedBody)
        }

        func canonicalName(for simpleName: String, in moduleID: ModuleID) -> String {
            let prefix = tree.nodes[moduleID].canonicalPrefix
            return prefix.isEmpty ? simpleName : "\(prefix).\(simpleName)"
        }

        func resolveModule(_ moduleID: ModuleID, startItemIndex: Int = 0) throws {
            let node = tree.nodes[moduleID]
            for item in node.childDeclOrder.dropFirst(startItemIndex) {
                switch item {
                case .submodule(let childID):
                    try resolveModule(childID)

                case .statement(let stmt, let stmtOpenScopeID):
                    switch stmt {
                    case .letDecl(let vis, let name, let rawType, let val):
                        let canon = canonicalName(for: name, in: moduleID)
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
                            moduleConstStmts.append((canon, .letDecl(visibility: vis, name: canon, type: resType, value: wrappedVal)))
                        }

                    case .varDecl(let name, let rawType, let val):
                        let canon = canonicalName(for: name, in: moduleID)
                        let resType = try rawType.map { try resolveType($0, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [], assocNames: []) }
                        let resVal = try resolveExpr(val, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [])
                        entryGlobalStmts.append(.varDecl(name: canon, type: resType, value: resVal))

                    case .funcDecl(let vis, let ann, let isCt, let name, let tp, let params, let ret, let body, let whereDecls):
                        let canon = canonicalName(for: name, in: moduleID)
                        let (resTp, fnTypeParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], outerTypeParams: [])
                        let resParams = try params.map {
                            LilaParam(
                                name: $0.name,
                                type: try resolveType($0.type, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: fnTypeParams, assocNames: []),
                                isTakes: $0.isTakes,
                                isComptime: $0.isComptime
                            )
                        }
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
                                openScopeID: stmtOpenScopeID
                            )
                        } else {
                            resWhere = []
                            let fnScopes = [LocalScope(valueLocals: fnLocals)]
                            resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: fnScopes, activeTypeParams: fnTypeParams)
                        }
                        var refs = (vars: Set<String>(), calls: Set<String>())
                        collectExprReferences(in: resBody, into: &refs)
                        collectExprReferences(in: resWhere, into: &refs)
                        funcReferencesByCanonical[canon] = refs
                        otherDeclStmts.append(.funcDecl(visibility: vis, annotations: ann, isComptime: isCt, name: canon, typeParams: resTp, params: resParams, returnType: resRet, body: resBody, whereDecls: resWhere))

                    case .structDecl(let vis, let name, let tp, let conf, let fields, let deinitBody):
                        let canon = canonicalName(for: name, in: moduleID)
                        let (resTp, stParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], outerTypeParams: [])
                        let resConf = try resolveConformances(conf, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: stParams)
                        let resFields = try fields.map {
                            LilaStructField(name: $0.name, type: try resolveType($0.type, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: stParams, assocNames: []))
                        }
                        let deinitScopes = [LocalScope(valueLocals: Set(resFields.map(\.name)))]
                        let resDeinit = try deinitBody.map {
                            try resolveBlockStatements($0, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: deinitScopes, activeTypeParams: stParams)
                        }
                        otherDeclStmts.append(.structDecl(visibility: vis, name: canon, typeParams: resTp, conformances: resConf, fields: resFields, deinitBody: resDeinit))

                    case .unionDecl(let vis, let name, let tp, let conf, let variants):
                        let canon = canonicalName(for: name, in: moduleID)
                        let (resTp, uParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], outerTypeParams: [])
                        let resConf = try resolveConformances(conf, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: uParams)
                        let resVariants = try variants.map { v in
                            LilaUnionVariant(
                                name: v.name,
                                fields: try v.fields.map {
                                    LilaStructField(name: $0.name, type: try resolveType($0.type, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: uParams, assocNames: []))
                                }
                            )
                        }
                        otherDeclStmts.append(.unionDecl(visibility: vis, name: canon, typeParams: resTp, conformances: resConf, variants: resVariants))

                    case .objectDecl(let vis, let ann, let isSync, let name, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops):
                        let canon = canonicalName(for: name, in: moduleID)
                        otherDeclStmts.append(try resolveObjectDeclBody(
                            visibility: vis, annotations: ann, isSynchronized: isSync, canonicalName: canon,
                            typeParams: tp, conformances: conf, associatedTypes: assoc,
                            fields: fields, initializer: initDecl, deinitDecl: deinitDecl,
                            methods: methods, operators: ops,
                            in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], outerTypeParams: []
                        ))

                    case .newtypeDecl(let vis, let name, let underlying, let conf):
                        let canon = canonicalName(for: name, in: moduleID)
                        let resU = try resolveType(underlying, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [], assocNames: [])
                        let resConf = try resolveConformances(conf, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [])
                        otherDeclStmts.append(.newtypeDecl(visibility: vis, name: canon, underlyingType: resU, conformances: resConf))

                    case .aliasDecl(let vis, let name, let target):
                        let canon = canonicalName(for: name, in: moduleID)
                        let resTarget = try resolveAliasTargetName(target, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [])
                        canonicalAliasTargets[canon] = resTarget
                        otherDeclStmts.append(.aliasDecl(visibility: vis, name: canon, target: resTarget))

                    case .aliasTypeDecl(let vis, let name, let targetType):
                        let canon = canonicalName(for: name, in: moduleID)
                        let resTarget = try resolveType(targetType, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [], assocNames: [])
                        otherDeclStmts.append(.aliasTypeDecl(visibility: vis, name: canon, targetType: resTarget))

                    case .genericAliasDecl(let vis, let name, let tp, let targetType):
                        let canon = canonicalName(for: name, in: moduleID)
                        let (resTp, gaParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], outerTypeParams: [])
                        let resTarget = try resolveType(targetType, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: gaParams, assocNames: [])
                        otherDeclStmts.append(.genericAliasDecl(visibility: vis, name: canon, typeParams: resTp, targetType: resTarget))

                    case .typespecDecl(let vis, let name, let isSealed, let tp, let permitted, let body):
                        let canon = canonicalName(for: name, in: moduleID)
                        let (resTp, tsParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], outerTypeParams: [])
                        let resPerm = try permitted?.map { try resolvePermittedTypeName($0, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: []) }
                        let resBody = try body.map { try resolveTypespecExpr($0, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: tsParams) }
                        otherDeclStmts.append(.typespecDecl(visibility: vis, name: canon, isSealed: isSealed, typeParams: resTp, permittedTypes: resPerm, body: resBody))

                    case .comptimeBlock(let body):
                        let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [])
                        otherDeclStmts.append(.comptimeBlock(resBody))

                    default:
                        if isInteractiveRoot && node.isEntry {
                            let resolved = try resolveBlockStatements([stmt], in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: [])
                            otherDeclStmts.append(contentsOf: resolved)
                        }
                    }
                }
            }
        }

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

        // Topologically sort module-level `let` constants and detect cycles.
        let sortedModuleConsts = try sortModuleConstants(
            moduleConstStmts,
            funcReferencesByCanonical: funcReferencesByCanonical
        )

        return ResolvedProgram(
            moduleConstStmts: sortedModuleConsts,
            entryGlobalStmts: entryGlobalStmts,
            otherDeclStmts: otherDeclStmts,
            moduleTree: tree,
            canonicalAliasTargets: canonicalAliasTargets,
            warnings: warnings
        )
    }

    // MARK: - Qualified Path Helpers

    private static func extractDottedCustomChain(_ type: LilaType) -> [String]? {
        switch type {
        case .custom(let n):
            return [n]
        case .associated(let base, let member):
            guard let prefix = extractDottedCustomChain(base) else { return nil }
            return prefix + [member]
        default:
            return nil
        }
    }

    private static func extractDottedExprChain(_ expr: LilaExpr) -> [String]? {
        switch expr {
        case .variable(let n):
            return [n]
        case .memberAccess(let target, let member):
            guard let prefix = extractDottedExprChain(target) else { return nil }
            return prefix + [member]
        default:
            return nil
        }
    }

    private static func walkModulePathToDecl(
        _ segments: [String],
        startModule: ModuleID,
        fullPath: String,
        viewerModule: ModuleID,
        asType: Bool,
        tree: LilaModuleTree
    ) throws -> (decl: ModuleDeclEntry, remaining: [String]) {
        var curMod = startModule
        for idx in 0..<segments.count {
            let seg = segments[idx]
            if let childID = tree.nodes[curMod].childModules[seg] {
                guard tree.isModuleVisible(childID, from: viewerModule) else {
                    throw LilaCompileError.inaccessibleModule("\(tree.nodes[curMod].canonicalPrefix).\(seg)")
                }
                if idx == segments.count - 1 {
                    if asType {
                        throw LilaCompileError.moduleUsedAsType(fullPath)
                    } else {
                        throw LilaCompileError.moduleUsedAsValue(fullPath)
                    }
                }
                curMod = childID
            } else if let decl = tree.nodes[curMod].declarations[seg] {
                guard tree.isDeclarationVisible(owner: curMod, visibility: decl.visibility, from: viewerModule) else {
                    throw LilaCompileError.inaccessibleDeclaration(decl.canonicalName)
                }
                return (decl, Array(segments[(idx + 1)...]))
            } else {
                if asType {
                    throw LilaCompileError.undefinedType(fullPath)
                } else {
                    throw LilaCompileError.undefinedMember(type: tree.nodes[curMod].canonicalPrefix, member: seg)
                }
            }
        }
        if asType {
            throw LilaCompileError.moduleUsedAsType(fullPath)
        } else {
            throw LilaCompileError.moduleUsedAsValue(fullPath)
        }
    }

    private static func resolveDottedTypeOrTypespecName(
        _ parts: [String],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        tree: LilaModuleTree
    ) throws -> String {
        guard parts.count >= 2 else {
            return parts.first ?? ""
        }
        guard case .module(let startMod) = try lookupUnqualified(parts[0], in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree) else {
            throw LilaCompileError.undefinedType(parts.joined(separator: "."))
        }
        let (decl, remaining) = try walkModulePathToDecl(
            Array(parts.dropFirst()),
            startModule: startMod,
            fullPath: parts.joined(separator: "."),
            viewerModule: moduleID,
            asType: true,
            tree: tree
        )
        guard remaining.isEmpty else {
            throw LilaCompileError.undefinedType(parts.joined(separator: "."))
        }
        return decl.canonicalName
    }

    private static func resolveDottedExprCalleeName(
        _ parts: [String],
        in moduleID: ModuleID,
        openScopeID: OpenScopeID?,
        localScopes: [LocalScope],
        ignoreValueLocals: Bool = false,
        tree: LilaModuleTree
    ) throws -> String {
        guard parts.count >= 2 else {
            return parts.first ?? ""
        }
        guard case .module(let startMod) = try lookupUnqualified(parts[0], in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: ignoreValueLocals, tree: tree) else {
            throw LilaCompileError.undefinedFunction(parts.joined(separator: "."))
        }
        let (decl, remaining) = try walkModulePathToDecl(
            Array(parts.dropFirst()),
            startModule: startMod,
            fullPath: parts.joined(separator: "."),
            viewerModule: moduleID,
            asType: false,
            tree: tree
        )
        guard remaining.isEmpty else {
            throw LilaCompileError.undefinedFunction(parts.joined(separator: "."))
        }
        return decl.canonicalName
    }

    // MARK: - Module Constant Dependency Graph & Topological Sort

    private static func collectExprReferences(
        in stmts: [LilaStmt],
        into refs: inout (vars: Set<String>, calls: Set<String>)
    ) {
        for stmt in stmts {
            switch stmt {
            case .letDecl(_, _, _, let val), .varDecl(_, _, let val), .assignment(_, let val):
                collectExprReferences(val, into: &refs)
            case .memberAssignment(let t, _, let v):
                collectExprReferences(t, into: &refs)
                collectExprReferences(v, into: &refs)
            case .subscriptAssignment(let t, let i, let v):
                collectExprReferences(t, into: &refs)
                collectExprReferences(i, into: &refs)
                collectExprReferences(v, into: &refs)
            case .builtInCall(_, let arg):
                collectExprReferences(arg, into: &refs)
            case .ifElse(let cond, let thenB, let elseB):
                collectExprReferences(cond, into: &refs)
                collectExprReferences(in: thenB, into: &refs)
                if let elseB { collectExprReferences(in: elseB, into: &refs) }
            case .whileLoop(let cond, let body):
                collectExprReferences(cond, into: &refs)
                collectExprReferences(in: body, into: &refs)
            case .forLoop(_, let s, let e, let body):
                collectExprReferences(s, into: &refs)
                collectExprReferences(e, into: &refs)
                collectExprReferences(in: body, into: &refs)
            case .forEachLoop(_, let c, let body):
                collectExprReferences(c, into: &refs)
                collectExprReferences(in: body, into: &refs)
            case .returnStmt(let expr):
                if let expr { collectExprReferences(expr, into: &refs) }
            case .matchStmt(let sub, let arms):
                collectExprReferences(sub, into: &refs)
                for arm in arms { collectExprReferences(in: arm.body, into: &refs) }
            case .funcDecl(_, _, _, _, _, _, _, let body, let whereDecls):
                collectExprReferences(in: body, into: &refs)
                collectExprReferences(in: whereDecls, into: &refs)
            case .comptimeBlock(let body):
                collectExprReferences(in: body, into: &refs)
            case .expr(let e):
                collectExprReferences(e, into: &refs)
            default:
                break
            }
        }
    }

    private static func collectExprReferences(
        _ expr: LilaExpr,
        into refs: inout (vars: Set<String>, calls: Set<String>)
    ) {
        switch expr {
        case .variable(let name):
            refs.vars.insert(name)
        case .functionRef(let name):
            refs.calls.insert(name)
        case .call(let name, let args):
            refs.calls.insert(name)
            for a in args { collectExprReferences(a.expr, into: &refs) }
        case .genericCall(let name, _, let args):
            refs.calls.insert(name)
            for a in args { collectExprReferences(a.expr, into: &refs) }
        case .numericConvert(_, let e), .unary(_, let e), .comptimeExpr(let e),
             .compileError(let e), .takes(let e), .allocPointer(_, let e),
             .convertPointer(_, let e), .invocation(let e), .tryExpr(let e, _):
            collectExprReferences(e, into: &refs)
        case .binary(_, let l, let r):
            collectExprReferences(l, into: &refs)
            collectExprReferences(r, into: &refs)
        case .memberAccess(let t, _):
            collectExprReferences(t, into: &refs)
        case .methodCall(let t, _, let args):
            collectExprReferences(t, into: &refs)
            for a in args { collectExprReferences(a.expr, into: &refs) }
        case .callValue(let c, let args):
            collectExprReferences(c, into: &refs)
            for a in args { collectExprReferences(a.expr, into: &refs) }
        case .qualifiedVariant(_, _, _, let args):
            if let args { for a in args { collectExprReferences(a.expr, into: &refs) } }
        case .variantCandidates(_, _, let args):
            if let args { for a in args { collectExprReferences(a.expr, into: &refs) } }
        case .constructUnion(_, _, let args):
            for a in args { collectExprReferences(a.expr, into: &refs) }
        case .arrayLiteral(let elems), .unopenedArrayLiteral(let elems), .constructBuffer(let elems, _):
            for e in elems { collectExprReferences(e, into: &refs) }
        case .subscriptAccess(let t, let i):
            collectExprReferences(t, into: &refs)
            collectExprReferences(i, into: &refs)
        case .intrinsicCall(_, _, let args), .reflectCall(_, _, let args):
            for a in args { collectExprReferences(a, into: &refs) }
        case .constructObjectDirect(_, let fields):
            for f in fields { collectExprReferences(f.expr, into: &refs) }
        case .createInvocation(let fnName, let args, _):
            refs.calls.insert(fnName)
            for a in args { collectExprReferences(a, into: &refs) }
        default:
            break
        }
    }

    private static func sortModuleConstants(
        _ consts: [(canonicalName: String, stmt: LilaStmt)],
        funcReferencesByCanonical: [String: (vars: Set<String>, calls: Set<String>)]
    ) throws -> [LilaStmt] {
        guard !consts.isEmpty else { return [] }
        let constSet = Set(consts.map(\.canonicalName))
        let stmtByName = Dictionary(uniqueKeysWithValues: consts.map { ($0.canonicalName, $0.stmt) })

        var funcCache: [String: Set<String>] = [:]
        func transitiveConstDeps(ofFunc fnName: String, visitedFuncs: inout Set<String>) -> Set<String> {
            if let cached = funcCache[fnName] { return cached }
            guard !visitedFuncs.contains(fnName), let refs = funcReferencesByCanonical[fnName] else { return [] }
            visitedFuncs.insert(fnName)
            var deps = refs.vars.intersection(constSet)
            for callee in refs.calls {
                deps.formUnion(transitiveConstDeps(ofFunc: callee, visitedFuncs: &visitedFuncs))
            }
            funcCache[fnName] = deps
            return deps
        }

        var directDeps: [String: [String]] = [:]
        for (name, stmt) in consts {
            guard case .letDecl(_, _, _, let val) = stmt else { continue }
            var refs = (vars: Set<String>(), calls: Set<String>())
            collectExprReferences(val, into: &refs)
            var deps = refs.vars.intersection(constSet)
            for fnName in refs.calls {
                if constSet.contains(fnName) {
                    deps.insert(fnName)
                }
                var vf = Set<String>()
                deps.formUnion(transitiveConstDeps(ofFunc: fnName, visitedFuncs: &vf))
            }
            directDeps[name] = deps.sorted()
        }

        var state: [String: Int] = [:] // 0 = unvisited, 1 = visiting, 2 = visited
        var stack: [String] = []
        var sorted: [LilaStmt] = []

        func dfs(_ name: String) throws {
            switch state[name] {
            case 2:
                return
            case 1:
                if let idx = stack.firstIndex(of: name) {
                    throw LilaCompileError.circularConstant(Array(stack[idx...]) + [name])
                }
                throw LilaCompileError.circularConstant([name, name])
            default:
                state[name] = 1
                stack.append(name)
                for dep in directDeps[name] ?? [] {
                    try dfs(dep)
                }
                stack.removeLast()
                state[name] = 2
                if let stmt = stmtByName[name] {
                    sorted.append(stmt)
                }
            }
        }

        for (name, _) in consts {
            try dfs(name)
        }
        return sorted
    }
}
