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
    private final class StdlibCacheBox: @unchecked Sendable {
        let lock = NSLock()
        var entries: [String: [(path: String, mtime: Date?, file: LilaParsedFile)]] = [:]
    }
    private static let stdlibCache = StdlibCacheBox()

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

    static func cachedStdlibFiles(
        in root: URL,
        skippingPaths: Set<String>
    ) throws -> [LilaParsedFile] {
        let stdRoot = root.standardizedFileURL
        let urls = discoverLilaFiles(in: stdRoot)
        let fm = FileManager.default

        var diskRecords: [(path: String, mtime: Date?)] = []
        diskRecords.reserveCapacity(urls.count)
        for url in urls {
            let path = url.standardizedFileURL.path
            let attrs = try? fm.attributesOfItem(atPath: path)
            let mtime = attrs?[.modificationDate] as? Date
            diskRecords.append((path, mtime))
        }

        stdlibCache.lock.lock()
        let cached = stdlibCache.entries[stdRoot.path]
        stdlibCache.lock.unlock()

        if let cached,
           cached.count == diskRecords.count,
           zip(cached, diskRecords).allSatisfy({ $0.0.path == $0.1.path && $0.0.mtime == $0.1.mtime }) {
            return cached.compactMap { entry in
                skippingPaths.contains(entry.path) ? nil : entry.file
            }
        }

        var freshEntries: [(path: String, mtime: Date?, file: LilaParsedFile)] = []
        freshEntries.reserveCapacity(diskRecords.count)
        for rec in diskRecords {
            let url = URL(fileURLWithPath: rec.path)
            guard let data = try? Data(contentsOf: url),
                  let source = String(data: data, encoding: .utf8) else {
                continue
            }
            let stmts = try parseLila(source: source)
            let parsed = LilaParsedFile(name: url.path, statements: stmts, filePath: rec.path)
            freshEntries.append((rec.path, rec.mtime, parsed))
        }

        stdlibCache.lock.lock()
        stdlibCache.entries[stdRoot.path] = freshEntries
        stdlibCache.lock.unlock()

        return freshEntries.compactMap { entry in
            skippingPaths.contains(entry.path) ? nil : entry.file
        }
    }
}

// MARK: - Logical Module Tree Model

public typealias ModuleID = Int
public typealias OpenScopeID = Int
public typealias FileID = Int

public struct RawOpenDirective: Equatable, Sendable {
    public let isPublic: Bool
    public let path: [String]
    public let kind: LilaOpenKind
}

public enum ResolvedOpenTarget: Equatable, Sendable {
    case declaration(ModuleDeclEntry)
    case module(ModuleID)
}

public struct OpenOriginTag: Equatable, Hashable, Sendable {
    public let scopeID: OpenScopeID
    public let directiveIndex: Int
    public let itemIndex: Int?
}

public struct LilaOpenScope: Equatable, Sendable {
    public let id: OpenScopeID
    public let moduleID: ModuleID
    public let parent: OpenScopeID?
    public let fileID: FileID?
    public var strictness: LilaStrictnessLevel = .easy
    public var rawOpens: [RawOpenDirective] = []
    public var openedAll: [ModuleID] = []
    public var openedItems: [String: [ResolvedOpenTarget]] = [:]
    public var openedUnionVariants: [String: [String]] = [:]
    public var moduleAliases: [String: [ModuleID]] = [:]
    public var openedAllTags: [ModuleID: [OpenOriginTag]] = [:]
    public var openedItemTags: [String: [OpenOriginTag]] = [:]
    public var openedUnionVariantTags: [String: [OpenOriginTag]] = [:]
    public var moduleAliasTags: [String: [OpenOriginTag]] = [:]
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
    public let fileID: FileID?
    public let unionVariantNames: [String]
    public let isModuleConst: Bool
    public let isComptimeFunc: Bool
    public let hasDocComment: Bool

    public init(
        name: String,
        canonicalName: String,
        kind: ModuleDeclKind,
        visibility: LilaVisibility,
        ownerModule: ModuleID,
        fileID: FileID?,
        unionVariantNames: [String],
        isModuleConst: Bool,
        isComptimeFunc: Bool,
        hasDocComment: Bool = false
    ) {
        self.name = name
        self.canonicalName = canonicalName
        self.kind = kind
        self.visibility = visibility
        self.ownerModule = ownerModule
        self.fileID = fileID
        self.unionVariantNames = unionVariantNames
        self.isModuleConst = isModuleConst
        self.isComptimeFunc = isComptimeFunc
        self.hasDocComment = hasDocComment
    }
}

public struct LilaModuleNode: Equatable, Sendable {
    public let id: ModuleID
    public let name: String
    public let path: [String]
    public let canonicalPrefix: String
    public let visibility: LilaVisibility
    public let parent: ModuleID?
    public let isEntry: Bool
    public let ownerFileID: FileID?
    public var isStdlib: Bool = false
    public var hasInlineDeclaration: Bool = false
    public var hasFileLevelContribution: Bool = false
    public var hasDocComment: Bool = false
    public var strictness: LilaStrictnessLevel? = nil
    public var openScopeID: OpenScopeID? = nil
    public var childModules: [String: ModuleID] = [:]
    public var fileprivateChildModules: [FileID: [String: ModuleID]] = [:]
    public var declarations: [String: ModuleDeclEntry] = [:]
    public var fileprivateDeclarations: [FileID: [String: ModuleDeclEntry]] = [:]
    public var reexportedDecls: [String: ModuleDeclEntry] = [:]
    public var reexportedModules: [String: ModuleID] = [:]
    public var reexportedUnionVariants: [String: [String]] = [:]
    public var childDeclOrder: [ModuleBodyItem] = []
}

public enum ModuleBodyItem: Equatable, Sendable {
    case statement(LilaStmt, openScopeID: OpenScopeID)
    case submodule(ModuleID)
}

public enum EffectiveVisibility: Equatable, Sendable {
    case programWide
    case restrictedTo(ModuleID)
    case restrictedToFile(fileID: FileID, moduleID: ModuleID)
}

public struct DeclVisibilityInfo: Equatable, Sendable {
    public let ownerModule: ModuleID
    public let visibility: LilaVisibility
    public let sourceName: String
    public let fileID: FileID?
}

public struct LilaModuleTree: Equatable, Sendable {
    public var nodes: [LilaModuleNode]
    public var openScopes: [LilaOpenScope] = []
    public let rootID: ModuleID = 0
    public var entryModuleID: ModuleID?
    public var entryOpenScopeID: OpenScopeID?
    public var preludeModuleID: ModuleID?
    public var nextFileID: FileID = 1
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
                isEntry: false,
                ownerFileID: nil
            )
        ]
    }

    public mutating func allocateFileID() -> FileID {
        let id = nextFileID
        nextFileID += 1
        return id
    }

    public mutating func createOpenScope(
        moduleID: ModuleID,
        parent: OpenScopeID?,
        fileID: FileID?,
        strictness: LilaStrictnessLevel = .easy
    ) -> OpenScopeID {
        let id = openScopes.count
        openScopes.append(LilaOpenScope(id: id, moduleID: moduleID, parent: parent, fileID: fileID, strictness: strictness))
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

    public func isModuleVisible(_ targetID: ModuleID, from viewerID: ModuleID, viewerFileID: FileID? = nil) -> Bool {
        if targetID == rootID { return true }
        let target = nodes[targetID]
        if target.isEntry {
            return isDescendant(viewerID, of: targetID)
        }
        guard let parentID = target.parent else { return false }
        if target.visibility == .fileprivate {
            guard let ownerFile = target.ownerFileID, let viewerFile = viewerFileID, ownerFile == viewerFile else {
                return false
            }
            return isDescendant(viewerID, of: parentID)
        }
        if target.visibility == .private {
            return isDescendant(viewerID, of: parentID)
        }
        if parentID == rootID {
            return true
        }
        return isModuleVisible(parentID, from: viewerID, viewerFileID: viewerFileID)
    }

    public func isDeclarationVisible(
        owner: ModuleID,
        visibility: LilaVisibility,
        declFileID: FileID? = nil,
        from viewerID: ModuleID,
        viewerFileID: FileID? = nil
    ) -> Bool {
        switch visibility {
        case .fileprivate:
            guard let declFileID, let viewerFileID, declFileID == viewerFileID else {
                return false
            }
            return isDescendant(viewerID, of: owner)
        case .private, .isolated:
            return isDescendant(viewerID, of: owner)
        case .public:
            return isModuleVisible(owner, from: viewerID, viewerFileID: viewerFileID)
        }
    }

    public func effectiveVisibility(ofModule id: ModuleID) -> EffectiveVisibility {
        if id == rootID { return .programWide }
        let node = nodes[id]
        if node.isEntry { return .restrictedTo(id) }
        guard let parentID = node.parent else { return .restrictedTo(id) }
        if node.visibility == .fileprivate, let fileID = node.ownerFileID {
            return .restrictedToFile(fileID: fileID, moduleID: parentID)
        }
        if node.visibility == .private {
            return .restrictedTo(parentID)
        }
        return effectiveVisibility(ofModule: parentID)
    }

    public func effectiveVisibility(owner: ModuleID, visibility: LilaVisibility, fileID: FileID? = nil) -> EffectiveVisibility {
        switch visibility {
        case .fileprivate:
            if let fileID {
                return .restrictedToFile(fileID: fileID, moduleID: owner)
            }
            return .restrictedTo(owner)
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
        case (.restrictedTo(let cMod), .restrictedToFile(_, let rMod)):
            return isDescendant(rMod, of: cMod)
        case (.restrictedToFile, .programWide), (.restrictedToFile, .restrictedTo):
            return false
        case (.restrictedToFile(let cf, _), .restrictedToFile(let rf, _)):
            return cf == rf
        }
    }
}

public struct ResolvedProgram: Sendable {
    public let moduleConstStmts: [LilaStmt]
    public let entryGlobalStmts: [LilaStmt]
    public let otherDeclStmts: [LilaStmt]
    public let moduleTree: LilaModuleTree
    public let canonicalAliasTargets: [String: String]
    public let stdlibCanonicalNames: Set<String>
    public let warnings: [LilaCompileWarning]
    public let declStrictness: [String: LilaStrictnessLevel]
    public let entryStrictness: LilaStrictnessLevel
    public let comptimeBlockStrictness: [Int: LilaStrictnessLevel]

    public init(
        moduleConstStmts: [LilaStmt],
        entryGlobalStmts: [LilaStmt],
        otherDeclStmts: [LilaStmt],
        moduleTree: LilaModuleTree,
        canonicalAliasTargets: [String: String],
        stdlibCanonicalNames: Set<String> = [],
        warnings: [LilaCompileWarning] = [],
        declStrictness: [String: LilaStrictnessLevel] = [:],
        entryStrictness: LilaStrictnessLevel = .easy,
        comptimeBlockStrictness: [Int: LilaStrictnessLevel] = [:]
    ) {
        self.moduleConstStmts = moduleConstStmts
        self.entryGlobalStmts = entryGlobalStmts
        self.otherDeclStmts = otherDeclStmts
        self.moduleTree = moduleTree
        self.canonicalAliasTargets = canonicalAliasTargets
        self.stdlibCanonicalNames = stdlibCanonicalNames
        self.warnings = warnings
        self.declStrictness = declStrictness
        self.entryStrictness = entryStrictness
        self.comptimeBlockStrictness = comptimeBlockStrictness
    }
}

// MARK: - Module System Builder & Resolver

public enum LilaModuleSystem {
    private static func loadStandardLibraryParsedFiles(
        stdlibPath: String?,
        existingFiles: [LilaParsedFile]
    ) throws -> (files: [LilaParsedFile], rootPath: String?) {
        guard let root = LilaModuleLoader.locateStandardLibrary(explicitPath: stdlibPath) else {
            return ([], nil)
        }
        let existingPaths = Set(existingFiles.map {
            URL(fileURLWithPath: $0.filePath ?? $0.name).standardizedFileURL.path
        })
        let files = try LilaModuleLoader.cachedStdlibFiles(in: root, skippingPaths: existingPaths)
        return (files, root.standardizedFileURL.path)
    }

    /// Pass 1 + Pass 2 over a complete set of parsed files, returning lowered statements ready for type checking.
    public static func compileFiles(
        _ files: [LilaParsedFile],
        requireEntryFile: Bool = true,
        stdlibPath: String? = nil,
        sourceRoot: String? = nil,
        isInteractiveRoot: Bool = false,
        defaultStrictness: LilaStrictnessLevel = .easy
    ) throws -> ResolvedProgram {
        let std = try loadStandardLibraryParsedFiles(
            stdlibPath: stdlibPath,
            existingFiles: files
        )
        var tree = try buildModuleTree(
            userFiles: files,
            stdlibFiles: std.files,
            requireEntryFile: requireEntryFile,
            sourceRoot: sourceRoot,
            stdlibRootPath: std.rootPath,
            isInteractiveRoot: isInteractiveRoot,
            defaultStrictness: defaultStrictness
        )
        return try resolveAndFlatten(tree: &tree, isInteractiveRoot: isInteractiveRoot)
    }

    /// Incrementally compiles one interactive REPL turn against a persistent `LilaModuleTree`.
    public static func compileInteractiveTurn(
        _ statements: [LilaStmt],
        into existingTree: LilaModuleTree?,
        stdlibPath: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy
    ) throws -> (prelude: ResolvedProgram?, turn: ResolvedProgram) {
        for rawStmt in statements {
            let stmt = rawStmt.unwrappingDoc.stmt
            if case .moduleHeader(_, let path) = stmt {
                throw LilaCompileError.invalidTopLevelStatement("module \(path.joined(separator: "."))")
            }
            if case .strictnessDirective = stmt {
                throw LilaCompileError.strictnessNotAllowed(
                    "'@strictness' directive at top level is not supported in interactive mode; use ':strictness <level>' or '@strictness(...) module Name { ... }'"
                )
            }
        }
        var preludeProgram: ResolvedProgram? = nil
        var tree: LilaModuleTree
        if let existingTree {
            tree = existingTree
        } else {
            let std = try loadStandardLibraryParsedFiles(stdlibPath: stdlibPath, existingFiles: [])
            var initTree = try buildModuleTree(
                userFiles: [LilaParsedFile(name: "<repl>", statements: [])],
                stdlibFiles: std.files,
                requireEntryFile: false,
                stdlibRootPath: std.rootPath,
                isInteractiveRoot: true,
                defaultStrictness: defaultStrictness
            )
            preludeProgram = try resolveAndFlatten(tree: &initTree, isInteractiveRoot: true)
            tree = initTree
        }

        guard let entryID = tree.entryModuleID, let entryOpenScopeID = tree.entryOpenScopeID else {
            throw LilaCompileError.noEntryFile
        }
        tree.openScopes[entryOpenScopeID].strictness = defaultStrictness
        tree.nodes[entryID].strictness = defaultStrictness
        let priorCount = tree.nodes[entryID].childDeclOrder.count
        let savedNodeCount = tree.nodes.count
        let entryFileID = tree.openScopes[entryOpenScopeID].fileID
        try collectStatements(
            statements,
            into: entryID,
            openScopeID: entryOpenScopeID,
            fileID: entryFileID,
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

        var entryCandidates: [(file: LilaParsedFile, strictness: LilaStrictnessLevel, body: [LilaStmt])] = []
        var moduleFiles: [(file: LilaParsedFile, visibility: LilaVisibility?, path: [String], body: [LilaStmt], isStdlib: Bool, strictness: LilaStrictnessLevel)] = []
        let stdlibRootComps = stdlibRootPath.map { URL(fileURLWithPath: $0).standardizedFileURL.pathComponents }

        func isFileUnderStdlib(_ file: LilaParsedFile) -> Bool {
            guard let stdComps = stdlibRootComps, let path = file.filePath, !path.isEmpty else {
                return false
            }
            let fileComps = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
            return fileComps.starts(with: stdComps) && fileComps.count > stdComps.count
        }

        func stripLeadingDirectives(_ statements: [LilaStmt]) -> (strictness: LilaStrictnessLevel?, header: (vis: LilaVisibility?, path: [String])?, remaining: [LilaStmt]) {
            var remaining = statements[...]
            var explicitStrictness: LilaStrictnessLevel? = nil
            if let first = remaining.first, case .strictnessDirective(let lvl) = first.unwrappingDoc.stmt {
                explicitStrictness = lvl
                remaining = remaining.dropFirst()
            }
            if let next = remaining.first, case .moduleHeader(let vis, let path) = next.unwrappingDoc.stmt {
                return (explicitStrictness, (vis, path), Array(remaining.dropFirst()))
            }
            return (explicitStrictness, nil, Array(remaining))
        }

        for file in stdlibFiles {
            let parsed = stripLeadingDirectives(file.statements)
            if let header = parsed.header {
                let effectiveStrictness = parsed.strictness ?? .easy
                moduleFiles.append((file, header.vis, header.path, parsed.remaining, true, effectiveStrictness))
            }
        }

        for file in userFiles {
            let parsed = stripLeadingDirectives(file.statements)
            let effectiveStrictness = parsed.strictness ?? defaultStrictness
            if let header = parsed.header {
                moduleFiles.append((file, header.vis, header.path, parsed.remaining, isFileUnderStdlib(file), effectiveStrictness))
            } else {
                entryCandidates.append((file, effectiveStrictness, parsed.remaining))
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
        var pendingModuleBodies: [(moduleID: ModuleID, openScopeID: OpenScopeID, fileID: FileID, statements: [LilaStmt])] = []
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
            pendingModuleBodies.append((parentID, fileOpenScopeID, fileID, mf.body))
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
            pendingModuleBodies.append((entryID, entryOpenScopeID, entryFileID, entryCandidate.body))
        }

        // Collect all declarations and nested modules within every file module and entry module.
        for item in pendingModuleBodies {
            try collectStatements(
                item.statements,
                into: item.moduleID,
                openScopeID: item.openScopeID,
                fileID: item.fileID,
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

    static func collectStatements(
        _ statements: [LilaStmt],
        into moduleID: ModuleID,
        openScopeID: OpenScopeID,
        fileID: FileID? = nil,
        tree: inout LilaModuleTree,
        isInteractiveRoot: Bool
    ) throws {
        let effectiveFileID = fileID ?? tree.openScopes[openScopeID].fileID
        for rawStmt in statements {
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
                        let parentPrefix = tree.nodes[curParent].canonicalPrefix
                        let fpPrefix = parentPrefix.isEmpty ? "__fp\(fid)" : "\(parentPrefix).__fp\(fid)"
                        let prefix = "\(fpPrefix).\(seg)"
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
                        node.openScopeID = nextOpenScope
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
                        tree.nodes[existingID].openScopeID = nextOpenScope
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
                        let prefix = tree.nodes[curParent].canonicalPrefix.isEmpty
                            ? seg
                            : "\(tree.nodes[curParent].canonicalPrefix).\(seg)"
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
                        node.openScopeID = nextOpenScope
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
                    hasDocComment: hasDoc,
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
        hasDocComment: Bool = false,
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
        let prefix = tree.nodes[moduleID].canonicalPrefix
        let canonical: String
        if visibility == .fileprivate, let fid = fileID {
            let fpPrefix = prefix.isEmpty ? "__fp\(fid)" : "\(prefix).__fp\(fid)"
            canonical = "\(fpPrefix).\(name)"
        } else {
            canonical = prefix.isEmpty ? name : "\(prefix).\(name)"
        }
        let isModuleConst = (kind == .letDecl && !tree.nodes[moduleID].isEntry)
        let entry = ModuleDeclEntry(
            name: name,
            canonicalName: canonical,
            kind: kind,
            visibility: visibility,
            ownerModule: moduleID,
            fileID: (visibility == .fileprivate) ? fileID : nil,
            unionVariantNames: unionVariants,
            isModuleConst: isModuleConst,
            isComptimeFunc: isComptimeFunc,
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

    private static func applyResolvedOpen(
        targetID: ModuleID,
        kind: LilaOpenKind,
        directiveIndex: Int?,
        viewerModule: ModuleID,
        viewerFileID: FileID?,
        into scope: inout LilaOpenScope,
        in tree: LilaModuleTree
    ) throws {
        switch kind {
        case .all:
            if !scope.openedAll.contains(targetID) {
                scope.openedAll.append(targetID)
            }
            if let dirIdx = directiveIndex {
                scope.openedAllTags[targetID, default: []].append(
                    OpenOriginTag(scopeID: scope.id, directiveIndex: dirIdx, itemIndex: nil)
                )
            }
        case .moduleAlias(let alias):
            scope.moduleAliases[alias, default: []].append(targetID)
            if let dirIdx = directiveIndex {
                scope.moduleAliasTags[alias, default: []].append(
                    OpenOriginTag(scopeID: scope.id, directiveIndex: dirIdx, itemIndex: nil)
                )
            }
        case .selective(let items):
            let targetNode = tree.nodes[targetID]
            for (itemIdx, item) in items.enumerated() {
                let localName = item.alias ?? item.name
                let itemTag = directiveIndex.map {
                    OpenOriginTag(scopeID: scope.id, directiveIndex: $0, itemIndex: itemIdx)
                }
                if let childID = targetNode.childModules[item.name] ??
                    viewerFileID.flatMap({ targetNode.fileprivateChildModules[$0]?[item.name] }) ??
                    targetNode.reexportedModules[item.name] {
                    guard tree.isModuleVisible(childID, from: viewerModule, viewerFileID: viewerFileID) else {
                        throw LilaCompileError.inaccessibleModule("\(targetNode.canonicalPrefix).\(item.name)")
                    }
                    scope.openedItems[localName, default: []].append(.module(childID))
                    if let itemTag {
                        scope.openedItemTags[localName, default: []].append(itemTag)
                    }
                } else if let decl = targetNode.declarations[item.name] ??
                            viewerFileID.flatMap({ targetNode.fileprivateDeclarations[$0]?[item.name] }) ??
                            targetNode.reexportedDecls[item.name] {
                    guard tree.isDeclarationVisible(
                        owner: decl.ownerModule,
                        visibility: decl.visibility,
                        declFileID: decl.fileID,
                        from: viewerModule,
                        viewerFileID: viewerFileID
                    ) else {
                        throw LilaCompileError.inaccessibleDeclaration(decl.canonicalName)
                    }
                    scope.openedItems[localName, default: []].append(.declaration(decl))
                    if let itemTag {
                        scope.openedItemTags[localName, default: []].append(itemTag)
                    }
                    if decl.kind == .unionDecl {
                        for variant in decl.unionVariantNames {
                            var list = scope.openedUnionVariants[variant] ?? []
                            if !list.contains(decl.canonicalName) {
                                list.append(decl.canonicalName)
                            }
                            scope.openedUnionVariants[variant] = list
                            if let itemTag {
                                scope.openedUnionVariantTags[variant, default: []].append(itemTag)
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
            tree.openScopes[idx].openedAll = []
            tree.openScopes[idx].openedItems = [:]
            tree.openScopes[idx].openedUnionVariants = [:]
            tree.openScopes[idx].moduleAliases = [:]
            tree.openScopes[idx].openedAllTags = [:]
            tree.openScopes[idx].openedItemTags = [:]
            tree.openScopes[idx].openedUnionVariantTags = [:]
            tree.openScopes[idx].moduleAliasTags = [:]
            for (dirIdx, dir) in tree.openScopes[idx].rawOpens.enumerated() {
                let targetID = try resolveOpenPath(dir.path, from: modID, viewerFileID: fileID, in: tree)
                resolvedDirectives.append((idx, dirIdx, dir, targetID))
            }
        }

        // Clear and rebuild re-export tables on all module nodes.
        for i in 0..<tree.nodes.count {
            tree.nodes[i].reexportedDecls = [:]
            tree.nodes[i].reexportedModules = [:]
            tree.nodes[i].reexportedUnionVariants = [:]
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
            if decl.kind == .unionDecl {
                for variant in decl.unionVariantNames {
                    var list = tree.nodes[ownerID].reexportedUnionVariants[variant] ?? []
                    if !list.contains(decl.canonicalName) {
                        list.append(decl.canonicalName)
                    }
                    tree.nodes[ownerID].reexportedUnionVariants[variant] = list
                }
            }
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
                            if let childID = targetNode.childModules[item.name] ??
                                fileID.flatMap({ targetNode.fileprivateChildModules[$0]?[item.name] }) ??
                                targetNode.reexportedModules[item.name] {
                                guard tree.isModuleVisible(childID, from: ownerID, viewerFileID: fileID) else {
                                    throw LilaCompileError.inaccessibleModule("\(targetNode.canonicalPrefix).\(item.name)")
                                }
                                if try exportModule(childID, as: exportName, on: ownerID, ownerEff: ownerEff) {
                                    changed = true
                                }
                            } else if let decl = targetNode.declarations[item.name] ??
                                        fileID.flatMap({ targetNode.fileprivateDeclarations[$0]?[item.name] }) ??
                                        targetNode.reexportedDecls[item.name] {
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
                        let exists = targetNode.childModules[item.name] != nil ||
                            fileID.flatMap({ targetNode.fileprivateChildModules[$0]?[item.name] }) != nil ||
                            targetNode.reexportedModules[item.name] != nil ||
                            targetNode.declarations[item.name] != nil ||
                            fileID.flatMap({ targetNode.fileprivateDeclarations[$0]?[item.name] }) != nil ||
                            targetNode.reexportedDecls[item.name] != nil
                        if !exists {
                            throw LilaCompileError.invalidOpenItem(module: targetNode.canonicalPrefix, item: item.name)
                        }
                    }
                }
            }
        }

        // 4. Populate file-scoped `open` resolution on every OpenScope (now that all re-exports are known).
        for entry in resolvedDirectives {
            let modID = tree.openScopes[entry.scopeIdx].moduleID
            let fileID = tree.openScopes[entry.scopeIdx].fileID
            try applyResolvedOpen(
                targetID: entry.targetID,
                kind: entry.directive.kind,
                directiveIndex: entry.directive.isPublic ? nil : entry.directiveIndex,
                viewerModule: modID,
                viewerFileID: fileID,
                into: &tree.openScopes[entry.scopeIdx],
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

    private final class OpenUsageTracker {
        struct Entry {
            let description: String
            let strictness: LilaStrictnessLevel
            var isUsed: Bool = false
        }

        var entries: [Entry] = []
        var moduleTagToEntryIDs: [OpenOriginTag: [Int]] = [:]

        func registerModuleScope(_ scope: LilaOpenScope, isInteractiveEntry: Bool) {
            if isInteractiveEntry { return }
            for (dirIdx, dir) in scope.rawOpens.enumerated() where !dir.isPublic {
                let pathStr = dir.path.joined(separator: ".")
                switch dir.kind {
                case .all:
                    let id = entries.count
                    entries.append(Entry(description: "open \(pathStr)", strictness: scope.strictness))
                    let tag = OpenOriginTag(scopeID: scope.id, directiveIndex: dirIdx, itemIndex: nil)
                    moduleTagToEntryIDs[tag, default: []].append(id)
                case .moduleAlias(let alias):
                    let id = entries.count
                    entries.append(Entry(description: "open \(pathStr) as \(alias)", strictness: scope.strictness))
                    let tag = OpenOriginTag(scopeID: scope.id, directiveIndex: dirIdx, itemIndex: nil)
                    moduleTagToEntryIDs[tag, default: []].append(id)
                case .selective(let items):
                    for (itemIdx, item) in items.enumerated() {
                        let itemDesc = item.alias.map { "\(item.name) as \($0)" } ?? item.name
                        let id = entries.count
                        entries.append(Entry(description: "open \(pathStr) { \(itemDesc) }", strictness: scope.strictness))
                        let tag = OpenOriginTag(scopeID: scope.id, directiveIndex: dirIdx, itemIndex: itemIdx)
                        moduleTagToEntryIDs[tag, default: []].append(id)
                    }
                }
            }
        }

        func registerDirective(path: [String], kind: LilaOpenKind, strictness: LilaStrictnessLevel) -> [Int] {
            let pathStr = path.joined(separator: ".")
            switch kind {
            case .all:
                let id = entries.count
                entries.append(Entry(description: "open \(pathStr)", strictness: strictness))
                return [id]
            case .moduleAlias(let alias):
                let id = entries.count
                entries.append(Entry(description: "open \(pathStr) as \(alias)", strictness: strictness))
                return [id]
            case .selective(let items):
                var ids: [Int] = []
                for item in items {
                    let itemDesc = item.alias.map { "\(item.name) as \($0)" } ?? item.name
                    let id = entries.count
                    entries.append(Entry(description: "open \(pathStr) { \(itemDesc) }", strictness: strictness))
                    ids.append(id)
                }
                return ids
            }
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

    private struct LocalScope {
        var valueLocals: Set<String> = []
        var typeLocals: Set<String> = []
        var openedModules: [ModuleID] = []
        var openedItems: [String: [ResolvedOpenTarget]] = [:]
        var openedUnionVariants: [String: [String]] = [:]
        var moduleAliases: [String: [ModuleID]] = [:]
        var openedModuleTagIDs: [ModuleID: [Int]] = [:]
        var openedItemTagIDs: [String: [Int]] = [:]
        var openedUnionVariantTagIDs: [String: [Int]] = [:]
        var moduleAliasTagIDs: [String: [Int]] = [:]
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

    private static func collectFromOpenScope(
        _ scope: LilaOpenScope,
        name: String,
        viewerModule: ModuleID,
        viewerFileID: FileID?,
        into candidates: inout [ResolvedEntity],
        usedTags: inout [OpenOriginTag],
        tree: LilaModuleTree
    ) {
        if let aliasMods = scope.moduleAliases[name] {
            for modID in aliasMods {
                addUnique(.module(modID), to: &candidates)
            }
            if !aliasMods.isEmpty, let tags = scope.moduleAliasTags[name] {
                usedTags.append(contentsOf: tags)
            }
        }
        if let targets = scope.openedItems[name] {
            for target in targets {
                switch target {
                case .module(let id):
                    addUnique(.module(id), to: &candidates)
                case .declaration(let decl):
                    addUnique(.declaration(decl), to: &candidates)
                }
            }
            if !targets.isEmpty, let tags = scope.openedItemTags[name] {
                usedTags.append(contentsOf: tags)
            }
        }
        if let unions = scope.openedUnionVariants[name] {
            for u in unions {
                addUnique(.unionVariant(unionCanonicalName: u, ownerModule: viewerModule, visibility: .public), to: &candidates)
            }
            if !unions.isEmpty, let tags = scope.openedUnionVariantTags[name] {
                usedTags.append(contentsOf: tags)
            }
        }
        for openMod in scope.openedAll {
            if collectFromOpenedModule(openMod, name: name, viewerModule: viewerModule, viewerFileID: viewerFileID, into: &candidates, tree: tree) {
                if let tags = scope.openedAllTags[openMod] {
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
        tree: LilaModuleTree
    ) {
        var ignored: [OpenOriginTag] = []
        collectFromOpenScope(scope, name: name, viewerModule: viewerModule, viewerFileID: viewerFileID, into: &candidates, usedTags: &ignored, tree: tree)
    }

    private static func lookupUnqualified(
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
            if let aliasMods = scope.moduleAliases[name] {
                for modID in aliasMods {
                    addUnique(.module(modID), to: &candidates)
                }
                if !aliasMods.isEmpty, let ids = scope.moduleAliasTagIDs[name] {
                    localTagIDs.append(contentsOf: ids)
                }
            }
            if let targets = scope.openedItems[name] {
                for target in targets {
                    switch target {
                    case .module(let id): addUnique(.module(id), to: &candidates)
                    case .declaration(let decl): addUnique(.declaration(decl), to: &candidates)
                    }
                }
                if !targets.isEmpty, let ids = scope.openedItemTagIDs[name] {
                    localTagIDs.append(contentsOf: ids)
                }
            }
            if let unions = scope.openedUnionVariants[name] {
                for u in unions {
                    addUnique(.unionVariant(unionCanonicalName: u, ownerModule: moduleID, visibility: .private), to: &candidates)
                }
                if !unions.isEmpty, let ids = scope.openedUnionVariantTagIDs[name] {
                    localTagIDs.append(contentsOf: ids)
                }
            }
            for openMod in scope.openedModules {
                if collectFromOpenedModule(openMod, name: name, viewerModule: moduleID, viewerFileID: viewerFileID, into: &candidates, tree: tree) {
                    if let ids = scope.openedModuleTagIDs[openMod] {
                        localTagIDs.append(contentsOf: ids)
                    }
                }
            }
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
        for scope in localScopes {
            for openMod in scope.openedModules {
                recordOpened(openMod)
            }
            for (alias, ids) in scope.moduleAliases {
                for id in ids { record(alias, id) }
            }
            for (name, targets) in scope.openedItems {
                for target in targets {
                    if case .module(let id) = target { record(name, id) }
                }
            }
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
                for openMod in s.openedAll {
                    recordOpened(openMod)
                }
                for (alias, ids) in s.moduleAliases {
                    for id in ids { record(alias, id) }
                }
                for (name, targets) in s.openedItems {
                    for target in targets {
                        if case .module(let id) = target { record(name, id) }
                    }
                }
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
        var moduleConstStmts: [(canonicalName: String, isStdlib: Bool, stmt: LilaStmt)] = []
        var entryGlobalStmts: [LilaStmt] = []
        var otherDeclStmts: [(canonicalName: String?, isStdlib: Bool, moduleID: ModuleID, strictness: LilaStrictnessLevel, stmt: LilaStmt)] = []
        var canonicalAliasTargets: [String: String] = [:]
        var stdlibCanonicalNames: Set<String> = []
        var funcReferencesByCanonical: [String: (vars: Set<String>, calls: Set<String>)] = [:]
        var warnings: [LilaCompileWarning] = (entryStartIndex == nil) ? tree.buildWarnings : []
        var usedWherePrefixes: Set<String> = []
        var hasUserItems = false
        var declStrictness: [String: LilaStrictnessLevel] = [:]
        let entryStrictness: LilaStrictnessLevel = tree.entryOpenScopeID.map { tree.openScopes[$0].strictness } ?? .easy
        let openTracker = OpenUsageTracker()

        for scope in tree.openScopes {
            if let minSub = newSubmoduleStartID {
                if tree.nodes[scope.moduleID].isEntry || scope.moduleID < minSub {
                    continue
                }
            }
            let skipInteractiveEntry = isInteractiveRoot && tree.nodes[scope.moduleID].isEntry
            openTracker.registerModuleScope(scope, isInteractiveEntry: skipInteractiveEntry)
        }

        func checkMissingDoc(
            kind: String,
            name: String,
            hasDoc: Bool,
            strictness: LilaStrictnessLevel
        ) throws {
            guard !hasDoc else { return }
            switch strictness {
            case .easy:
                break
            case .moderate:
                warnings.append(LilaCompileWarning(message: "[missingDocumentation] public \(kind) '\(name)' is missing documentation"))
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
            let targetID = try resolveOpenPath(path, from: moduleID, viewerFileID: viewerFileID, in: tree)
            let tagIDs = openTracker.registerDirective(path: path, kind: kind, strictness: strictness)
            switch kind {
            case .all:
                if !localScope.openedModules.contains(targetID) {
                    localScope.openedModules.append(targetID)
                }
                localScope.openedModuleTagIDs[targetID, default: []].append(contentsOf: tagIDs)
            case .moduleAlias(let alias):
                localScope.moduleAliases[alias, default: []].append(targetID)
                localScope.moduleAliasTagIDs[alias, default: []].append(contentsOf: tagIDs)
            case .selective(let items):
                let targetNode = tree.nodes[targetID]
                for (itemIdx, item) in items.enumerated() {
                    let itemTagID = tagIDs[itemIdx]
                    let localName = item.alias ?? item.name
                    if let childID = targetNode.childModules[item.name] ??
                        viewerFileID.flatMap({ targetNode.fileprivateChildModules[$0]?[item.name] }) ??
                        targetNode.reexportedModules[item.name] {
                        guard tree.isModuleVisible(childID, from: moduleID, viewerFileID: viewerFileID) else {
                            throw LilaCompileError.inaccessibleModule("\(targetNode.canonicalPrefix).\(item.name)")
                        }
                        localScope.openedItems[localName, default: []].append(.module(childID))
                        localScope.openedItemTagIDs[localName, default: []].append(itemTagID)
                    } else if let decl = targetNode.declarations[item.name] ??
                                viewerFileID.flatMap({ targetNode.fileprivateDeclarations[$0]?[item.name] }) ??
                                targetNode.reexportedDecls[item.name] {
                        guard tree.isDeclarationVisible(
                            owner: decl.ownerModule,
                            visibility: decl.visibility,
                            declFileID: decl.fileID,
                            from: moduleID,
                            viewerFileID: viewerFileID
                        ) else {
                            throw LilaCompileError.inaccessibleDeclaration(decl.canonicalName)
                        }
                        localScope.openedItems[localName, default: []].append(.declaration(decl))
                        localScope.openedItemTagIDs[localName, default: []].append(itemTagID)
                        if decl.kind == .unionDecl {
                            for variant in decl.unionVariantNames {
                                var list = localScope.openedUnionVariants[variant] ?? []
                                if !list.contains(decl.canonicalName) {
                                    list.append(decl.canonicalName)
                                }
                                localScope.openedUnionVariants[variant] = list
                                localScope.openedUnionVariantTagIDs[variant, default: []].append(itemTagID)
                            }
                        }
                    } else {
                        throw LilaCompileError.invalidOpenItem(module: targetNode.canonicalPrefix, item: item.name)
                    }
                }
            }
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

        func resolveType(
            _ type: LilaType,
            in moduleID: ModuleID,
            openScopeID: OpenScopeID?,
            localScopes: [LocalScope],
            activeTypeParams: Set<String>,
            assocNames: Set<String>
        ) throws -> LilaType {
            switch type {
            case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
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
                switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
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
                    let resolvedName = try resolveDottedTypeOrTypespecName(parts, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker)
                    return .generic(name: resolvedName, args: resolvedArgs)
                }
                if activeTypeParams.contains(name) || assocNames.contains(name) {
                    return .generic(name: name, args: resolvedArgs)
                }
                switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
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
                        if case .module(let startMod) = try lookupUnqualified(first, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
                            let (decl, remaining) = try walkModulePathToDecl(
                                Array(chain.dropFirst()),
                                startModule: startMod,
                                fullPath: chain.joined(separator: "."),
                                viewerModule: moduleID,
                                viewerFileID: openScopeID.flatMap { tree.openScopes[$0].fileID },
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

            case .localComposite(let inner):
                return .localComposite(try resolveType(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames))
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
                if case .module(let startMod) = try lookupUnqualified(chain[0], in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
                    let (decl, remaining) = try walkModulePathToDecl(
                        Array(chain.dropFirst()),
                        startModule: startMod,
                        fullPath: chain.joined(separator: "."),
                        viewerModule: moduleID,
                        viewerFileID: openScopeID.flatMap { tree.openScopes[$0].fileID },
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
                        tree: tree,
                        openTracker: openTracker
                    )
                } else if case .declaration(let decl) = try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
                    resolvedName = decl.canonicalName
                } else if case .module = try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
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
                                isTake: $0.isTake,
                                isComptime: $0.isComptime,
                                isMutable: $0.isMutable
                            )
                        }
                        let resR = try resolveType(ret, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
                        return .method(annotations: ann, isMutating: isMut, name: mName, params: resP, returnType: resR)
                    case .operatorReq(let ann, let op, let params, let ret):
                        let resP = try params.map {
                            LilaParam(
                                name: $0.name,
                                type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames),
                                isTake: $0.isTake,
                                isComptime: $0.isComptime,
                                isMutable: $0.isMutable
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
                        tree: tree,
                        openTracker: openTracker
                    )
                } else if case .declaration(let decl) = try lookupUnqualified(ref.name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
                    resolvedName = decl.canonicalName
                } else if case .module = try lookupUnqualified(ref.name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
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
            case .intLiteral, .floatLiteral, .int8, .int16, .int32, .int64,
                 .uint8, .uint16, .uint32, .uint64, .float32, .float64, .string, .boolean, .selfRef,
                 .functionRef, .constructUnion, .constructObjectDirect, .variantCandidates:
                return expr

            case .numericConvert(let target, let inner):
                return .numericConvert(
                    target: try resolveType(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: []),
                    expr: try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
                )

            case .variable(let name):
                switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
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
                    if ["Single", "Multiple", "Sync", "Local", "NotAPointer", "Isolated"].contains(name) && !unionNames.contains("ReflectPointerAccess") {
                        unionNames.append("ReflectPointerAccess")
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
                switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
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
                    if ["Single", "Multiple", "Sync", "Local", "NotAPointer", "Isolated"].contains(name) && !unionNames.contains("ReflectPointerAccess") {
                        unionNames.append("ReflectPointerAccess")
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
                        tree: tree,
                        openTracker: openTracker
                    )
                } else {
                    switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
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
                        tree: tree,
                        openTracker: openTracker
                    )
                } else {
                    switch try lookupUnqualified(typeName, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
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
                    if case .module(let startMod) = try lookupUnqualified(first, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
                        let (decl, remaining) = try walkModulePathToDecl(
                            Array(chain.dropFirst()),
                            startModule: startMod,
                            fullPath: chain.joined(separator: "."),
                            viewerModule: moduleID,
                            viewerFileID: openScopeID.flatMap { tree.openScopes[$0].fileID },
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
                    if case .module(let startMod) = try lookupUnqualified(first, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
                        let fullChain = prefixChain + [method]
                        let (decl, remaining) = try walkModulePathToDecl(
                            Array(fullChain.dropFirst()),
                            startModule: startMod,
                            fullPath: fullChain.joined(separator: "."),
                            viewerModule: moduleID,
                            viewerFileID: openScopeID.flatMap { tree.openScopes[$0].fileID },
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
                if case .declaration(let decl) = try lookupUnqualified("Array", in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker),
                   decl.canonicalName == LilaStdlibNames.array {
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

            case .rangeExpr(let start, let end, let isInclusive):
                return .rangeExpr(
                    start: try resolveExpr(start, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                    end: try resolveExpr(end, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                    isInclusive: isInclusive
                )

            case .rangeSlice(let target, let start, let end, let isInclusive):
                return .rangeSlice(
                    target: try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams),
                    start: try start.map { try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams) },
                    end: try end.map { try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams) },
                    isInclusive: isInclusive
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
                        if case .module(let startMod) = try lookupUnqualified(chain[0], in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
                            let (decl, remaining) = try walkModulePathToDecl(
                                Array(chain.dropFirst()),
                                startModule: startMod,
                                fullPath: chain.joined(separator: "."),
                                viewerModule: moduleID,
                                viewerFileID: openScopeID.flatMap { tree.openScopes[$0].fileID },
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

            case .take(let inner):
                return .take(try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))

            case .mutBorrow(let inner):
                return .mutBorrow(try resolveExpr(inner, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))

            case .allocPointer(let kind, let val):
                return .allocPointer(kind: kind, value: try resolveExpr(val, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams))

            case .optionalTake(let target, let unionType):
                let resTarget = try resolveExpr(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
                let resUnion = try resolveType(unionType, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: [])
                return .optionalTake(target: resTarget, unionType: resUnion)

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

            case .closureExpr(let annotations, let captures, let params, let retType, let isSingleExprBody, let body):
                let resParams = try params.map { p in
                    let resT: LilaType = (p.type == .inferred) ? .inferred : try resolveType(p.type, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: [])
                    return LilaParam(name: p.name, type: resT, isTake: p.isTake, isComptime: p.isComptime, isMutable: p.isMutable)
                }
                let resRet: LilaType? = try retType.map { rt in
                    rt == .inferred ? .inferred : try resolveType(rt, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: [])
                }
                var closureLocals = Set(resParams.map(\.name))
                for cap in captures {
                    switch cap {
                    case .copyPath(let path):
                        if path.count == 1 { closureLocals.insert(path[0]) }
                    case .moveVar(let name):
                        closureLocals.insert(name)
                    case .aliasPath(let alias, _):
                        closureLocals.insert(alias)
                    }
                }
                var closureScopes = localScopes
                closureScopes.append(LocalScope(valueLocals: closureLocals))
                let closureStrictness = openScopeID.map { tree.openScopes[$0].strictness } ?? .easy
                let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: closureScopes, activeTypeParams: activeTypeParams, strictness: closureStrictness)
                return .closureExpr(annotations: annotations, captures: captures, params: resParams, returnType: resRet, isSingleExprBody: isSingleExprBody, body: resBody)

            case .loweredClosure:
                return expr

            case .matchExpr(let subject, let arms):
                let resSub = try resolveExpr(subject, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams)
                let armStrictness = openScopeID.map { tree.openScopes[$0].strictness } ?? .easy
                let resArms: [LilaMatchExprArm] = try arms.map { arm in
                    var bound = Set<String>()
                    let resPat = try resolvePattern(arm.pattern, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, boundNames: &bound)
                    var armScopes = localScopes
                    armScopes.append(LocalScope(valueLocals: bound))
                    let resGuard = try arm.guardExpr.map {
                        try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: armScopes, activeTypeParams: activeTypeParams)
                    }
                    let combined = arm.statements + (arm.valueExpr.map { [LilaStmt.expr($0)] } ?? [])
                    let resolvedCombined = try resolveBlockStatements(combined, in: moduleID, openScopeID: openScopeID, localScopes: armScopes, activeTypeParams: activeTypeParams, strictness: armStrictness)
                    let resStmts: [LilaStmt]
                    let resVal: LilaExpr?
                    if arm.valueExpr != nil, let last = resolvedCombined.last, case .expr(let e) = last {
                        resStmts = Array(resolvedCombined.dropLast())
                        resVal = e
                    } else {
                        resStmts = resolvedCombined
                        resVal = nil
                    }
                    return LilaMatchExprArm(pattern: resPat, guardExpr: resGuard, statements: resStmts, valueExpr: resVal, visibleModuleNames: [])
                }
                return .matchExpr(subject: resSub, arms: resArms)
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
            case .intLiteral, .boolLiteral, .stringLiteral:
                return pattern
            case .identifier(let name):
                if case .unionVariants = try? lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
                    // Unqualified zero-arity variant pattern; open usage recorded.
                }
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
                            tree: tree,
                            openTracker: openTracker
                        )
                    } else {
                        switch try lookupUnqualified(tn, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
                        case .module:
                            throw LilaCompileError.moduleUsedAsType(tn)
                        case .declaration(let decl):
                            resTypeName = decl.canonicalName
                        default:
                            resTypeName = tn
                        }
                    }
                } else {
                    if case .unionVariants = try? lookupUnqualified(variantName, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
                        // Unqualified variant pattern; open usage recorded.
                    }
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
            activeTypeParams: Set<String>,
            strictness: LilaStrictnessLevel
        ) throws -> [LilaStmt] {
            var scopes = localScopes
            scopes.append(LocalScope())
            // Pre-populate block-local declarations so forward-referenced/mutually-recursive local decls shadow outer opens.
            for rawStmt in stmts {
                let stmt = rawStmt.unwrappingDoc.stmt
                switch stmt {
                case .closureDecl(_, let name, _, _, _, _, _, _):
                    scopes[scopes.count - 1].valueLocals.insert(name)
                case .funcDecl(_, _, _, let name, _, _, _, _, _):
                    scopes[scopes.count - 1].valueLocals.insert(name)
                case .structDecl(_, _, let name, _, _, _, _),
                     .unionDecl(_, _, let name, _, _, _, _, _, _),
                     .objectDecl(_, _, _, _, _, let name, _, _, _, _, _, _, _, _, _),
                     .newtypeDecl(_, let name, _, _),
                     .typespecDecl(_, let name, _, _, _, _):
                    scopes[scopes.count - 1].typeLocals.insert(name)
                case .aliasDecl(_, let name, _),
                     .aliasTypeDecl(_, let name, _),
                     .genericAliasDecl(_, let name, _, _):
                    scopes[scopes.count - 1].valueLocals.insert(name)
                    scopes[scopes.count - 1].typeLocals.insert(name)
                default:
                    break
                }
            }
            var out: [LilaStmt] = []

            for rawStmt in stmts {
                let stmt = rawStmt.unwrappingDoc.stmt
                switch stmt {
                case .strictnessDirective:
                    throw LilaCompileError.strictnessNotAllowed(
                        "'@strictness' is only allowed at the start of a file or on an inline 'module' declaration"
                    )
                case .documented:
                    break
                case .moduleDecl(_, let path, _, _):
                    throw LilaCompileError.moduleInsideFunction(path.joined(separator: "."))
                case .moduleHeader(_, let path):
                    throw LilaCompileError.moduleInsideFunction(path.joined(separator: "."))

                case .openDecl(let isPublic, let path, let kind):
                    let viewerFileID = openScopeID.flatMap { tree.openScopes[$0].fileID }
                    try applyOpenToLocalScope(
                        isPublic: isPublic,
                        path: path,
                        kind: kind,
                        in: moduleID,
                        viewerFileID: viewerFileID,
                        strictness: strictness,
                        into: &scopes[scopes.count - 1]
                    )

                case .letDecl(let vis, let name, let rawType, let val):
                    if vis == .fileprivate {
                        throw LilaCompileError.fileprivateNotAllowed("local 'let' '\(name)'")
                    }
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
                    switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: scopes, tree: tree, openTracker: openTracker) {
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
                       case .module(let startMod) = try lookupUnqualified(first, in: moduleID, openScopeID: openScopeID, localScopes: scopes, tree: tree, openTracker: openTracker) {
                        let fullChain = prefixChain + [member]
                        let (decl, remaining) = try walkModulePathToDecl(
                            Array(fullChain.dropFirst()),
                            startModule: startMod,
                            fullPath: fullChain.joined(separator: "."),
                            viewerModule: moduleID,
                            viewerFileID: openScopeID.flatMap { tree.openScopes[$0].fileID },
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

                case .ifElse(let cond, let thenB, let elseB):
                    let resCond = try resolveExpr(cond, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    let resThen = try resolveBlockStatements(thenB, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, strictness: strictness)
                    let resElse = try elseB.map {
                        try resolveBlockStatements($0, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, strictness: strictness)
                    }
                    out.append(.ifElse(cond: resCond, thenBranch: resThen, elseBranch: resElse))

                case .whileLoop(let cond, let body):
                    out.append(.whileLoop(
                        cond: try resolveExpr(cond, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams),
                        body: try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, strictness: strictness)
                    ))

                case .forLoop(let varName, let start, let end, let body):
                    let resStart = try resolveExpr(start, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    let resEnd = try resolveExpr(end, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    var bodyScopes = scopes
                    bodyScopes.append(LocalScope(valueLocals: [varName]))
                    let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: bodyScopes, activeTypeParams: activeTypeParams, strictness: strictness)
                    out.append(.forLoop(varName: varName, start: resStart, end: resEnd, body: resBody))

                case .forRangeLoop(let varName, let start, let end, let isInclusive, let body):
                    let resStart = try resolveExpr(start, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    let resEnd = try resolveExpr(end, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    var bodyScopes = scopes
                    bodyScopes.append(LocalScope(valueLocals: [varName]))
                    let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: bodyScopes, activeTypeParams: activeTypeParams, strictness: strictness)
                    out.append(.forRangeLoop(varName: varName, start: resStart, end: resEnd, isInclusive: isInclusive, body: resBody))

                case .forEachLoop(let varName, let mode, let coll, let body):
                    let resColl = try resolveExpr(coll, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    var bodyScopes = scopes
                    bodyScopes.append(LocalScope(valueLocals: [varName]))
                    let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: bodyScopes, activeTypeParams: activeTypeParams, strictness: strictness)
                    out.append(.forEachLoop(varName: varName, mode: mode, collection: resColl, body: resBody))

                case .breakStmt, .continueStmt:
                    out.append(stmt)

                case .returnStmt(let expr):
                    out.append(.returnStmt(try expr.map {
                        try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    }))

                case .block(let body):
                    let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, strictness: strictness)
                    out.append(.block(resBody))

                case .matchStmt(let subject, let arms):
                    let resSub = try resolveExpr(subject, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    let resArms: [LilaMatchArm] = try arms.map { arm in
                        var bound = Set<String>()
                        let resPat = try resolvePattern(arm.pattern, in: moduleID, openScopeID: openScopeID, localScopes: scopes, boundNames: &bound)
                        var armScopes = scopes
                        armScopes.append(LocalScope(valueLocals: bound))
                        let resGuard = try arm.guardExpr.map {
                            try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: armScopes, activeTypeParams: activeTypeParams)
                        }
                        let resBody = try resolveBlockStatements(arm.body, in: moduleID, openScopeID: openScopeID, localScopes: armScopes, activeTypeParams: activeTypeParams, strictness: strictness)
                        return LilaMatchArm(pattern: resPat, guardExpr: resGuard, body: resBody, visibleModuleNames: [])
                    }
                    out.append(.matchStmt(subject: resSub, arms: resArms))

                case .funcDecl(let vis, let ann, let isCt, let name, let tp, let params, let ret, let body, let whereDecls):
                    if vis == .fileprivate {
                        throw LilaCompileError.fileprivateNotAllowed("local function '\(name)'")
                    }
                    guard vis == .private else {
                        throw LilaCompileError.invalidTopLevelStatement("visibility modifier on local function '\(name)'")
                    }
                    let (resTp, fnTypeParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: scopes, outerTypeParams: activeTypeParams)
                    let resParams = try params.map {
                        LilaParam(
                            name: $0.name,
                            type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: fnTypeParams, assocNames: []),
                            isTake: $0.isTake,
                            isComptime: $0.isComptime,
                            isMutable: $0.isMutable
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
                            openScopeID: openScopeID,
                            enclosingStrictness: strictness
                        )
                        out.append(.funcDecl(visibility: .private, annotations: ann, isComptime: isCt, name: name, typeParams: resTp, params: resParams, returnType: resRet, body: resBody, whereDecls: resWhere))
                    } else {
                        var fnScopes = scopes
                        fnScopes.append(LocalScope(valueLocals: fnLocals))
                        let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: fnScopes, activeTypeParams: fnTypeParams, strictness: strictness)
                        out.append(.funcDecl(visibility: .private, annotations: ann, isComptime: isCt, name: name, typeParams: resTp, params: resParams, returnType: resRet, body: resBody, whereDecls: []))
                    }

                case .aliasDecl(let vis, let name, let target):
                    if vis == .fileprivate {
                        throw LilaCompileError.fileprivateNotAllowed("local alias '\(name)'")
                    }
                    guard vis == .private else {
                        throw LilaCompileError.invalidTopLevelStatement("visibility modifier on local alias '\(name)'")
                    }
                    let resolvedTarget = try resolveAliasTargetName(target, in: moduleID, openScopeID: openScopeID, localScopes: scopes)
                    scopes[scopes.count - 1].valueLocals.insert(name)
                    scopes[scopes.count - 1].typeLocals.insert(name)
                    out.append(.aliasDecl(visibility: .private, name: name, target: resolvedTarget))

                case .aliasTypeDecl(let vis, let name, let targetType):
                    if vis == .fileprivate {
                        throw LilaCompileError.fileprivateNotAllowed("local alias '\(name)'")
                    }
                    guard vis == .private else {
                        throw LilaCompileError.invalidTopLevelStatement("visibility modifier on local alias '\(name)'")
                    }
                    let resTarget = try resolveAliasTargetType(targetType, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, assocNames: [])
                    scopes[scopes.count - 1].valueLocals.insert(name)
                    scopes[scopes.count - 1].typeLocals.insert(name)
                    out.append(.aliasTypeDecl(visibility: .private, name: name, targetType: resTarget))

                case .genericAliasDecl(let vis, let name, let tp, let targetType):
                    if vis == .fileprivate {
                        throw LilaCompileError.fileprivateNotAllowed("local alias '\(name)'")
                    }
                    guard vis == .private else {
                        throw LilaCompileError.invalidTopLevelStatement("visibility modifier on local alias '\(name)'")
                    }
                    let (resTp, gaParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: scopes, outerTypeParams: activeTypeParams)
                    let resTarget = try resolveAliasTargetType(targetType, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: gaParams, assocNames: [])
                    scopes[scopes.count - 1].valueLocals.insert(name)
                    scopes[scopes.count - 1].typeLocals.insert(name)
                    out.append(.genericAliasDecl(visibility: .private, name: name, typeParams: resTp, targetType: resTarget))

                case .structDecl(let vis, let isLocal, let name, let tp, let conf, let fields, let deinitBody):
                    if vis == .fileprivate {
                        throw LilaCompileError.fileprivateNotAllowed("local struct '\(name)'")
                    }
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
                        try resolveBlockStatements($0, in: moduleID, openScopeID: openScopeID, localScopes: deinitScopes, activeTypeParams: stParams, strictness: strictness)
                    }
                    scopes[scopes.count - 1].typeLocals.insert(name)
                    out.append(.structDecl(visibility: .private, isLocal: isLocal, name: name, typeParams: resTp, conformances: resConf, fields: resFields, deinitBody: resDeinit))

                case .unionDecl(let vis, let ann, let name, let tp, let conf, let variants, let assoc, let methods, let ops):
                    if vis == .fileprivate {
                        throw LilaCompileError.fileprivateNotAllowed("local union '\(name)'")
                    }
                    guard vis == .private else {
                        throw LilaCompileError.invalidTopLevelStatement("visibility modifier on local union '\(name)'")
                    }
                    scopes[scopes.count - 1].typeLocals.insert(name)
                    out.append(try resolveUnionDeclBody(
                        visibility: .private,
                        annotations: ann,
                        canonicalName: name,
                        typeParams: tp,
                        conformances: conf,
                        variants: variants,
                        associatedTypes: assoc,
                        methods: methods,
                        operators: ops,
                        in: moduleID,
                        openScopeID: openScopeID,
                        localScopes: scopes,
                        outerTypeParams: activeTypeParams,
                        strictness: strictness
                    ))

                case .objectDecl(let vis, let ann, let isSync, let isIso, let isLocal, let name, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops, let whereDecls):
                    if vis == .fileprivate {
                        throw LilaCompileError.fileprivateNotAllowed("local object '\(name)'")
                    }
                    guard vis == .private else {
                        throw LilaCompileError.invalidTopLevelStatement("visibility modifier on local object '\(name)'")
                    }
                    let resolved = try resolveObjectDeclBody(
                        visibility: .private, annotations: ann, isSynchronized: isSync, isIsolated: isIso, isLocal: isLocal, canonicalName: name,
                        displayName: name,
                        typeParams: tp, conformances: conf, associatedTypes: assoc,
                        fields: fields, initializer: initDecl, deinitDecl: deinitDecl,
                        methods: methods, operators: ops, whereDecls: whereDecls,
                        in: moduleID, openScopeID: openScopeID, localScopes: scopes, outerTypeParams: activeTypeParams,
                        strictness: strictness
                    )
                    scopes[scopes.count - 1].typeLocals.insert(name)
                    out.append(resolved)

                case .newtypeDecl(let vis, let name, let underlying, let conf):
                    if vis == .fileprivate {
                        throw LilaCompileError.fileprivateNotAllowed("local newtype '\(name)'")
                    }
                    guard vis == .private else {
                        throw LilaCompileError.invalidTopLevelStatement("visibility modifier on local newtype '\(name)'")
                    }
                    let resU = try resolveType(underlying, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, assocNames: [])
                    let resConf = try resolveConformances(conf, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams)
                    scopes[scopes.count - 1].typeLocals.insert(name)
                    out.append(.newtypeDecl(visibility: .private, name: name, underlyingType: resU, conformances: resConf))

                case .typespecDecl(let vis, let name, let isSealed, let tp, let permitted, let body):
                    if vis == .fileprivate {
                        throw LilaCompileError.fileprivateNotAllowed("local typespec '\(name)'")
                    }
                    guard vis == .private else {
                        throw LilaCompileError.invalidTopLevelStatement("visibility modifier on local typespec '\(name)'")
                    }
                    let (resTp, tsParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: scopes, outerTypeParams: activeTypeParams)
                    let resPerm = try permitted?.map { try resolvePermittedTypeName($0, in: moduleID, openScopeID: openScopeID, localScopes: scopes) }
                    let resBody = try body.map { try resolveTypespecExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: tsParams) }
                    scopes[scopes.count - 1].typeLocals.insert(name)
                    out.append(.typespecDecl(visibility: .private, name: name, isSealed: isSealed, typeParams: resTp, permittedTypes: resPerm, body: resBody))

                case .comptimeBlock(let body):
                    let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, strictness: strictness)
                    out.append(.comptimeBlock(resBody))

                case .closureDecl(let ann, let name, let captures, let params, let ret, let isSingleExprBody, let body, let whereDecls):
                    let resParams = try params.map { p in
                        let resT: LilaType = (p.type == .inferred) ? .inferred : try resolveType(p.type, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, assocNames: [])
                        return LilaParam(name: p.name, type: resT, isTake: p.isTake, isComptime: p.isComptime, isMutable: p.isMutable)
                    }
                    let resRet: LilaType? = try ret.map { rt in
                        rt == .inferred ? .inferred : try resolveType(rt, in: moduleID, openScopeID: openScopeID, localScopes: scopes, activeTypeParams: activeTypeParams, assocNames: [])
                    }
                    scopes[scopes.count - 1].valueLocals.insert(name)
                    var closureLocals = Set(resParams.map(\.name))
                    for cap in captures {
                        switch cap {
                        case .copyPath(let path):
                            if path.count == 1 { closureLocals.insert(path[0]) }
                        case .moveVar(let v):
                            closureLocals.insert(v)
                        case .aliasPath(let alias, _):
                            closureLocals.insert(alias)
                        }
                    }
                    var closureScopes = scopes
                    closureScopes.append(LocalScope(valueLocals: closureLocals))
                    let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: closureScopes, activeTypeParams: activeTypeParams, strictness: strictness)
                    out.append(.closureDecl(annotations: ann, name: name, captures: captures, params: resParams, returnType: resRet, isSingleExprBody: isSingleExprBody, body: resBody, whereDecls: whereDecls))

                case .stmtWithWhere(let innerStmt, let whereDecls):
                    var whereNames = Set<String>()
                    for wd in whereDecls {
                        if case .closureDecl(_, let wName, _, _, _, _, _, _) = wd.unwrappingDoc.stmt {
                            whereNames.insert(wName)
                        } else if case .funcDecl(_, _, _, let wName, _, _, _, _, _) = wd.unwrappingDoc.stmt {
                            whereNames.insert(wName)
                        }
                    }
                    var whereScopes = scopes
                    whereScopes.append(LocalScope(valueLocals: whereNames))
                    let resWhere = try resolveBlockStatements(whereDecls, in: moduleID, openScopeID: openScopeID, localScopes: whereScopes, activeTypeParams: activeTypeParams, strictness: strictness)
                    let resInnerList = try resolveBlockStatements([innerStmt], in: moduleID, openScopeID: openScopeID, localScopes: whereScopes, activeTypeParams: activeTypeParams, strictness: strictness)
                    let resInner = resInnerList[0]
                    if case .letDecl(_, let n, _, _) = innerStmt.unwrappingDoc.stmt {
                        scopes[scopes.count - 1].valueLocals.insert(n)
                    } else if case .varDecl(let n, _, _) = innerStmt.unwrappingDoc.stmt {
                        scopes[scopes.count - 1].valueLocals.insert(n)
                    }
                    out.append(.stmtWithWhere(stmt: resInner, whereDecls: resWhere))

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
                    tree: tree,
                    openTracker: openTracker
                )
            }
            switch try lookupUnqualified(target, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, tree: tree, openTracker: openTracker) {
            case .module:
                throw LilaCompileError.moduleUsedAsType(target)
            case .declaration(let decl):
                return decl.canonicalName
            case .localBinding, .unionVariants, .none:
                return target
            }
        }

        func resolveAliasTargetType(
            _ type: LilaType,
            in moduleID: ModuleID,
            openScopeID: OpenScopeID?,
            localScopes: [LocalScope],
            activeTypeParams: Set<String>,
            assocNames: Set<String>
        ) throws -> LilaType {
            if case .generic(let baseName, let args) = type {
                let resolvedArgs = try args.map {
                    try resolveGenericTypeArg($0, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
                }
                if baseName == "__Buffer" {
                    return .generic(name: baseName, args: resolvedArgs)
                }
                if baseName.contains(".") {
                    let parts = baseName.split(separator: ".").map(String.init)
                    let resolvedBase = try resolveDottedExprCalleeName(
                        parts,
                        in: moduleID,
                        openScopeID: openScopeID,
                        localScopes: localScopes,
                        ignoreValueLocals: false,
                        tree: tree,
                        openTracker: openTracker
                    )
                    return .generic(name: resolvedBase, args: resolvedArgs)
                }
                if activeTypeParams.contains(baseName) || assocNames.contains(baseName) {
                    return .generic(name: baseName, args: resolvedArgs)
                }
                switch try lookupUnqualified(baseName, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: false, tree: tree, openTracker: openTracker) {
                case .module:
                    throw LilaCompileError.moduleUsedAsType(baseName)
                case .declaration(let decl):
                    return .generic(name: decl.canonicalName, args: resolvedArgs)
                case .localBinding, .unionVariants, .none:
                    return .generic(name: baseName, args: resolvedArgs)
                }
            }
            return try resolveType(type, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, activeTypeParams: activeTypeParams, assocNames: assocNames)
        }

        func resolvePermittedTypeName(_ name: String, in moduleID: ModuleID, openScopeID: OpenScopeID?, localScopes: [LocalScope]) throws -> String {
            if name.contains(".") {
                return try resolveDottedTypeOrTypespecName(
                    name.split(separator: ".").map(String.init),
                    in: moduleID,
                    openScopeID: openScopeID,
                    localScopes: localScopes,
                    tree: tree,
                    openTracker: openTracker
                )
            }
            switch try lookupUnqualified(name, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) {
            case .module:
                throw LilaCompileError.moduleUsedAsType(name)
            case .declaration(let decl):
                return decl.canonicalName
            default:
                return name
            }
        }

        func resolveTypeMembers(
            canonicalName: String,
            objComptimeNames: Set<String>,
            objTypeParams: Set<String>,
            associatedTypes: [LilaAssociatedTypeBinding],
            methods: [LilaObjectMethod],
            operators: [LilaOperatorDecl],
            in moduleID: ModuleID,
            openScopeID: OpenScopeID?,
            localScopes: [LocalScope],
            baseScopes: [LocalScope],
            sigScopes: [LocalScope]? = nil,
            whereOuterScopes: [LocalScope]? = nil,
            outerAssocNames: Set<String> = [],
            strictness: LilaStrictnessLevel
        ) throws -> (Set<String>, [LilaAssociatedTypeBinding], [LilaObjectMethod], [LilaOperatorDecl]) {
            let signatureScopes = sigScopes ?? baseScopes
            let memberWhereOuter = whereOuterScopes ?? localScopes
            let assocNames = Set(associatedTypes.map(\.name)).union(outerAssocNames)
            let resAssoc = try associatedTypes.map {
                LilaAssociatedTypeBinding(
                    name: $0.name,
                    type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: signatureScopes, activeTypeParams: objTypeParams, assocNames: assocNames)
                )
            }
            let resMethods = try methods.map { m -> LilaObjectMethod in
                let resParams = try m.params.map {
                    LilaParam(
                        name: $0.name,
                        type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: signatureScopes, activeTypeParams: objTypeParams, assocNames: assocNames),
                        isTake: $0.isTake,
                        isComptime: $0.isComptime,
                        isMutable: $0.isMutable
                    )
                }
                let resRet = try resolveType(m.returnType, in: moduleID, openScopeID: openScopeID, localScopes: signatureScopes, activeTypeParams: objTypeParams, assocNames: assocNames)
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
                        outerScopes: memberWhereOuter,
                        in: moduleID,
                        openScopeID: openScopeID,
                        enclosingStrictness: strictness
                    )
                    return LilaObjectMethod(annotations: m.annotations, visibility: m.visibility, isMutating: m.isMutating, name: m.name, params: resParams, returnType: resRet, body: resBody, whereDecls: resWhere, docComment: m.docComment)
                }
                var mScopes = baseScopes
                mScopes.append(LocalScope(valueLocals: Set(m.params.map(\.name))))
                let resBody = try resolveBlockStatements(m.body, in: moduleID, openScopeID: openScopeID, localScopes: mScopes, activeTypeParams: objTypeParams, strictness: strictness)
                return LilaObjectMethod(annotations: m.annotations, visibility: m.visibility, isMutating: m.isMutating, name: m.name, params: resParams, returnType: resRet, body: resBody, docComment: m.docComment)
            }
            let resOps = try operators.map { op -> LilaOperatorDecl in
                let resParams = try op.params.map {
                    LilaParam(
                        name: $0.name,
                        type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: signatureScopes, activeTypeParams: objTypeParams, assocNames: assocNames),
                        isTake: $0.isTake,
                        isComptime: $0.isComptime,
                        isMutable: $0.isMutable
                    )
                }
                let resRet = try resolveType(op.returnType, in: moduleID, openScopeID: openScopeID, localScopes: signatureScopes, activeTypeParams: objTypeParams, assocNames: assocNames)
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
                        outerScopes: memberWhereOuter,
                        in: moduleID,
                        openScopeID: openScopeID,
                        enclosingStrictness: strictness
                    )
                    return LilaOperatorDecl(annotations: op.annotations, visibility: op.visibility, op: op.op, params: resParams, returnType: resRet, body: resBody, whereDecls: resWhere, docComment: op.docComment)
                }
                var opScopes = baseScopes
                opScopes.append(LocalScope(valueLocals: Set(op.params.map(\.name))))
                let resBody = try resolveBlockStatements(op.body, in: moduleID, openScopeID: openScopeID, localScopes: opScopes, activeTypeParams: objTypeParams, strictness: strictness)
                return LilaOperatorDecl(annotations: op.annotations, visibility: op.visibility, op: op.op, params: resParams, returnType: resRet, body: resBody, docComment: op.docComment)
            }
            return (assocNames, resAssoc, resMethods, resOps)
        }

        func resolveUnionDeclBody(
            visibility: LilaVisibility,
            annotations: LilaAnnotations,
            canonicalName: String,
            typeParams: [LilaTypeParam],
            conformances: [LilaTypespecRef],
            variants: [LilaUnionVariant],
            associatedTypes: [LilaAssociatedTypeBinding],
            methods: [LilaObjectMethod],
            operators: [LilaOperatorDecl],
            in moduleID: ModuleID,
            openScopeID: OpenScopeID?,
            localScopes: [LocalScope],
            outerTypeParams: Set<String>,
            outerAssocNames: Set<String> = [],
            strictness: LilaStrictnessLevel
        ) throws -> LilaStmt {
            let (resTp, uTypeParams) = try resolveTypeParams(typeParams, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, outerTypeParams: outerTypeParams)
            let uComptimeNames = Set(resTp.filter(\.isComptime).map(\.name))
            var uBaseScopes = localScopes
            if !uComptimeNames.isEmpty {
                uBaseScopes.append(LocalScope(valueLocals: uComptimeNames))
            }
            let (assocNames, resAssoc, resMethods, resOps) = try resolveTypeMembers(
                canonicalName: canonicalName,
                objComptimeNames: uComptimeNames,
                objTypeParams: uTypeParams,
                associatedTypes: associatedTypes,
                methods: methods,
                operators: operators,
                in: moduleID,
                openScopeID: openScopeID,
                localScopes: localScopes,
                baseScopes: uBaseScopes,
                outerAssocNames: outerAssocNames,
                strictness: strictness
            )
            let resConf = try resolveConformances(conformances, in: moduleID, openScopeID: openScopeID, localScopes: uBaseScopes, activeTypeParams: uTypeParams)
            let resVariants = try variants.map { v in
                LilaUnionVariant(
                    name: v.name,
                    fields: try v.fields.map {
                        LilaStructField(
                            name: $0.name,
                            type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: uBaseScopes, activeTypeParams: uTypeParams, assocNames: assocNames)
                        )
                    }
                )
            }
            return .unionDecl(
                visibility: visibility,
                annotations: annotations,
                name: canonicalName,
                typeParams: resTp,
                conformances: resConf,
                variants: resVariants,
                associatedTypes: resAssoc,
                methods: resMethods,
                operators: resOps
            )
        }

        func resolveObjectDeclBody(
            visibility: LilaVisibility,
            annotations: LilaAnnotations,
            isSynchronized: Bool,
            isIsolated: Bool,
            isLocal: Bool,
            canonicalName: String,
            displayName: String,
            typeParams: [LilaTypeParam],
            conformances: [LilaTypespecRef],
            associatedTypes: [LilaAssociatedTypeBinding],
            fields: [LilaObjectField],
            initializer: LilaObjectInit?,
            deinitDecl: LilaObjectDeinit?,
            methods: [LilaObjectMethod],
            operators: [LilaOperatorDecl],
            whereDecls: [LilaStmt],
            in moduleID: ModuleID,
            openScopeID: OpenScopeID?,
            localScopes: [LocalScope],
            outerTypeParams: Set<String>,
            strictness: LilaStrictnessLevel
        ) throws -> LilaStmt {
            let (resTp, objTypeParams) = try resolveTypeParams(typeParams, in: moduleID, openScopeID: openScopeID, localScopes: localScopes, outerTypeParams: outerTypeParams)
            let objComptimeNames = Set(resTp.filter(\.isComptime).map(\.name))
            var objSigScopes = localScopes
            if !objComptimeNames.isEmpty {
                objSigScopes.append(LocalScope(valueLocals: objComptimeNames))
            }

            let resWhereDecls: [LilaStmt]
            let objWhereScope: LocalScope?
            if !whereDecls.isEmpty {
                var collisionNames = Set(typeParams.map(\.name))
                collisionNames.formUnion(fields.map(\.name))
                collisionNames.formUnion(methods.map(\.name))
                let (rw, _, entries) = try resolveWhereModuleWithEntries(
                    whereDecls: whereDecls,
                    wherePrefix: allocateWherePrefix(forEnclosing: canonicalName),
                    enclosingDisplayName: displayName,
                    enclosingParamNames: collisionNames,
                    enclosingComptimeNames: [],
                    enclosingTypeParamNames: [],
                    enclosingAssocNames: [],
                    enclosingBody: [],
                    outerScopes: localScopes,
                    in: moduleID,
                    openScopeID: openScopeID,
                    enclosingStrictness: strictness
                )
                resWhereDecls = rw
                objWhereScope = LocalScope(whereDecls: entries)
            } else {
                resWhereDecls = []
                objWhereScope = nil
            }

            var objBodyScopes = localScopes
            var objWhereOuterScopes = localScopes
            if let ws = objWhereScope {
                objBodyScopes.append(ws)
                objWhereOuterScopes.append(ws)
            }
            if !objComptimeNames.isEmpty {
                objBodyScopes.append(LocalScope(valueLocals: objComptimeNames))
            }

            let (assocNames, resAssoc, resMethods, resOps) = try resolveTypeMembers(
                canonicalName: canonicalName,
                objComptimeNames: objComptimeNames,
                objTypeParams: objTypeParams,
                associatedTypes: associatedTypes,
                methods: methods,
                operators: operators,
                in: moduleID,
                openScopeID: openScopeID,
                localScopes: localScopes,
                baseScopes: objBodyScopes,
                sigScopes: objSigScopes,
                whereOuterScopes: objWhereOuterScopes,
                strictness: strictness
            )
            let resConf = try resolveConformances(conformances, in: moduleID, openScopeID: openScopeID, localScopes: objSigScopes, activeTypeParams: objTypeParams)
            let resFields = try fields.map { f in
                LilaObjectField(
                    visibility: f.visibility,
                    isMutable: f.isMutable,
                    name: f.name,
                    type: try resolveType(f.type, in: moduleID, openScopeID: openScopeID, localScopes: objBodyScopes, activeTypeParams: objTypeParams, assocNames: assocNames),
                    defaultValue: try f.defaultValue.map {
                        try resolveExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: objBodyScopes, activeTypeParams: objTypeParams)
                    },
                    docComment: f.docComment
                )
            }
            let resInit = try initializer.map { initDef -> LilaObjectInit in
                let resParams = try initDef.params.map {
                    LilaParam(
                        name: $0.name,
                        type: try resolveType($0.type, in: moduleID, openScopeID: openScopeID, localScopes: objSigScopes, activeTypeParams: objTypeParams, assocNames: assocNames),
                        isTake: $0.isTake,
                        isComptime: $0.isComptime,
                        isMutable: $0.isMutable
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
                        outerScopes: objWhereOuterScopes,
                        in: moduleID,
                        openScopeID: openScopeID,
                        enclosingStrictness: strictness
                    )
                    return LilaObjectInit(annotations: initDef.annotations, visibility: initDef.visibility, params: resParams, body: resBody, whereDecls: resWhere, docComment: initDef.docComment)
                }
                var initScopes = objBodyScopes
                initScopes.append(LocalScope(valueLocals: Set(initDef.params.map(\.name))))
                let resBody = try resolveBlockStatements(initDef.body, in: moduleID, openScopeID: openScopeID, localScopes: initScopes, activeTypeParams: objTypeParams, strictness: strictness)
                return LilaObjectInit(annotations: initDef.annotations, visibility: initDef.visibility, params: resParams, body: resBody, docComment: initDef.docComment)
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
                        outerScopes: objWhereOuterScopes,
                        in: moduleID,
                        openScopeID: openScopeID,
                        enclosingStrictness: strictness
                    )
                    return LilaObjectDeinit(annotations: d.annotations, body: resBody, whereDecls: resWhere)
                }
                let resBody = try resolveBlockStatements(d.body, in: moduleID, openScopeID: openScopeID, localScopes: objBodyScopes, activeTypeParams: objTypeParams, strictness: strictness)
                return LilaObjectDeinit(annotations: d.annotations, body: resBody)
            }
            return .objectDecl(
                visibility: visibility,
                annotations: annotations,
                isSynchronized: isSynchronized,
                isIsolated: isIsolated,
                isLocal: isLocal,
                name: canonicalName,
                typeParams: resTp,
                conformances: resConf,
                associatedTypes: resAssoc,
                fields: resFields,
                initializer: resInit,
                deinitDecl: resDeinit,
                methods: resMethods,
                operators: resOps,
                whereDecls: resWhereDecls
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
            openScopeID: OpenScopeID?,
            enclosingStrictness: LilaStrictnessLevel
        ) throws -> (resolvedWhere: [LilaStmt], resolvedBody: [LilaStmt]) {
            let (rw, rb, _) = try resolveWhereModuleWithEntries(
                whereDecls: whereDecls,
                wherePrefix: wherePrefix,
                enclosingDisplayName: enclosingDisplayName,
                enclosingParamNames: enclosingParamNames,
                enclosingComptimeNames: enclosingComptimeNames,
                enclosingTypeParamNames: enclosingTypeParamNames,
                enclosingAssocNames: enclosingAssocNames,
                enclosingBody: enclosingBody,
                outerScopes: outerScopes,
                in: moduleID,
                openScopeID: openScopeID,
                enclosingStrictness: enclosingStrictness
            )
            return (rw, rb)
        }

        func resolveWhereModuleWithEntries(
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
            openScopeID: OpenScopeID?,
            enclosingStrictness: LilaStrictnessLevel
        ) throws -> (resolvedWhere: [LilaStmt], resolvedBody: [LilaStmt], whereEntries: [String: ModuleDeclEntry]) {
            // 1. Validate permitted constructs and collect `open` directives + declared entries.
            var whereOpenScope = LocalScope()
            var hasWhereOpens = false
            var whereEntries: [String: ModuleDeclEntry] = [:]
            var declaredOrder: [(name: String, entry: ModuleDeclEntry)] = []
            let viewerFileID = openScopeID.flatMap { tree.openScopes[$0].fileID }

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
                if tree.nodes[moduleID].isStdlib {
                    stdlibCanonicalNames.insert(canon)
                }
                declStrictness[canon] = enclosingStrictness
                let entry = ModuleDeclEntry(
                    name: name,
                    canonicalName: canon,
                    kind: kind,
                    visibility: .private,
                    ownerModule: moduleID,
                    fileID: nil,
                    unionVariantNames: unionVariants,
                    isModuleConst: kind == .letDecl,
                    isComptimeFunc: isComptimeFunc
                )
                whereEntries[name] = entry
                declaredOrder.append((name: name, entry: entry))
            }

            for rawDecl in whereDecls {
                let decl = rawDecl.unwrappingDoc.stmt
                switch decl {
                case .openDecl(let isPublic, let path, let kind):
                    if isPublic {
                        throw LilaCompileError.whereDeclNotAllowed(kind: "'public open'")
                    }
                    hasWhereOpens = true
                    try applyOpenToLocalScope(
                        isPublic: false,
                        path: path,
                        kind: kind,
                        in: moduleID,
                        viewerFileID: viewerFileID,
                        strictness: enclosingStrictness,
                        into: &whereOpenScope
                    )
                case .funcDecl(_, _, let isCt, let name, _, _, _, _, _):
                    try registerWhereDecl(name: name, kind: .funcDecl, isComptimeFunc: isCt)
                case .letDecl(_, let name, _, _):
                    try registerWhereDecl(name: name, kind: .letDecl)
                case .structDecl(_, _, let name, _, _, _, _):
                    try registerWhereDecl(name: name, kind: .structDecl)
                case .unionDecl(_, _, let name, _, _, let variants, _, _, _):
                    try registerWhereDecl(name: name, kind: .unionDecl, unionVariants: variants.map(\.name))
                case .objectDecl(_, _, _, _, _, let name, _, _, _, _, _, _, _, _, _):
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
                case .moduleDecl, .moduleHeader, .strictnessDirective:
                    throw LilaCompileError.whereDeclNotAllowed(kind: "'module' declaration")
                default:
                    throw LilaCompileError.whereDeclNotAllowed(kind: "executable statement")
                }
            }

            // 2. Check module collisions and emit shadowing warnings against outer declarations.
            var checkOuterScopes = outerScopes
            if hasWhereOpens {
                checkOuterScopes.append(whereOpenScope)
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
            if hasWhereOpens {
                whereInnerScopes.append(whereOpenScope)
            }
            whereInnerScopes.append(LocalScope(whereDecls: whereEntries))

            var whereConsts: [(canonicalName: String, stmt: LilaStmt)] = []
            var whereOtherDecls: [LilaStmt] = []
            var whereFuncRefs: [String: (vars: Set<String>, calls: Set<String>)] = [:]

            for rawDecl in whereDecls {
                let decl = rawDecl.unwrappingDoc.stmt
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
                            isTake: $0.isTake,
                            isComptime: $0.isComptime,
                            isMutable: $0.isMutable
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
                            openScopeID: openScopeID,
                            enclosingStrictness: enclosingStrictness
                        )
                    } else {
                        resNestedWhere = []
                        var fnScopes = whereInnerScopes
                        fnScopes.append(LocalScope(valueLocals: fnLocals))
                        resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: fnScopes, activeTypeParams: fnTypeParams, strictness: enclosingStrictness)
                    }
                    var refs = (vars: Set<String>(), calls: Set<String>())
                    collectExprReferences(in: resBody, into: &refs)
                    collectExprReferences(in: resNestedWhere, into: &refs)
                    whereFuncRefs[canon] = refs
                    funcReferencesByCanonical[canon] = refs
                    whereOtherDecls.append(.funcDecl(visibility: .private, annotations: ann, isComptime: isCt, name: canon, typeParams: resTp, params: resParams, returnType: resRet, body: resBody, whereDecls: resNestedWhere))

                case .structDecl(_, let isLocal, let name, let tp, let conf, let fields, let deinitBody):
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
                        try resolveBlockStatements($0, in: moduleID, openScopeID: openScopeID, localScopes: deinitScopes, activeTypeParams: stParams, strictness: enclosingStrictness)
                    }
                    whereOtherDecls.append(.structDecl(visibility: .private, isLocal: isLocal, name: canon, typeParams: resTp, conformances: resConf, fields: resFields, deinitBody: resDeinit))

                case .unionDecl(_, let ann, let name, let tp, let conf, let variants, let assoc, let methods, let ops):
                    let canon = whereEntries[name]!.canonicalName
                    whereOtherDecls.append(try resolveUnionDeclBody(
                        visibility: .private,
                        annotations: ann,
                        canonicalName: canon,
                        typeParams: tp,
                        conformances: conf,
                        variants: variants,
                        associatedTypes: assoc,
                        methods: methods,
                        operators: ops,
                        in: moduleID,
                        openScopeID: openScopeID,
                        localScopes: whereInnerScopes,
                        outerTypeParams: enclosingTypeParamNames,
                        outerAssocNames: enclosingAssocNames,
                        strictness: enclosingStrictness
                    ))

                case .objectDecl(_, let ann, let isSync, let isIso, let isLocal, let name, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops, let nestedWhereDecls):
                    let canon = whereEntries[name]!.canonicalName
                    whereOtherDecls.append(try resolveObjectDeclBody(
                        visibility: .private,
                        annotations: ann,
                        isSynchronized: isSync,
                        isIsolated: isIso,
                        isLocal: isLocal,
                        canonicalName: canon,
                        displayName: name,
                        typeParams: tp,
                        conformances: conf,
                        associatedTypes: assoc,
                        fields: fields,
                        initializer: initDecl,
                        deinitDecl: deinitDecl,
                        methods: methods,
                        operators: ops,
                        whereDecls: nestedWhereDecls,
                        in: moduleID,
                        openScopeID: openScopeID,
                        localScopes: whereInnerScopes,
                        outerTypeParams: enclosingTypeParamNames,
                        strictness: enclosingStrictness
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
                    let resTarget = try resolveAliasTargetType(targetType, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: enclosingTypeParamNames, assocNames: enclosingAssocNames)
                    whereOtherDecls.append(.aliasTypeDecl(visibility: .private, name: canon, targetType: resTarget))

                case .genericAliasDecl(_, let name, let tp, let targetType):
                    let canon = whereEntries[name]!.canonicalName
                    let (resTp, gaParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, outerTypeParams: enclosingTypeParamNames)
                    let resTarget = try resolveAliasTargetType(targetType, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: gaParams, assocNames: enclosingAssocNames)
                    whereOtherDecls.append(.genericAliasDecl(visibility: .private, name: canon, typeParams: resTp, targetType: resTarget))

                case .typespecDecl(_, let name, let isSealed, let tp, let permitted, let body):
                    let canon = whereEntries[name]!.canonicalName
                    let (resTp, tsParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, outerTypeParams: enclosingTypeParamNames)
                    let resPerm = try permitted?.map { try resolvePermittedTypeName($0, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes) }
                    let resBody = try body.map { try resolveTypespecExpr($0, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: tsParams) }
                    whereOtherDecls.append(.typespecDecl(visibility: .private, name: canon, isSealed: isSealed, typeParams: resTp, permittedTypes: resPerm, body: resBody))

                case .comptimeBlock(let body):
                    let resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: openScopeID, localScopes: whereInnerScopes, activeTypeParams: enclosingTypeParamNames, strictness: enclosingStrictness)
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
            let resolvedBody = try resolveBlockStatements(enclosingBody, in: moduleID, openScopeID: openScopeID, localScopes: bodyScopes, activeTypeParams: enclosingTypeParamNames, strictness: enclosingStrictness)
            return (resolvedWhereDecls, resolvedBody, whereEntries)
        }

        func canonicalName(for simpleName: String, visibility: LilaVisibility, fileID: FileID?, in moduleID: ModuleID) -> String {
            let prefix = tree.nodes[moduleID].canonicalPrefix
            if visibility == .fileprivate, let fid = fileID {
                let fpPrefix = prefix.isEmpty ? "__fp\(fid)" : "\(prefix).__fp\(fid)"
                return "\(fpPrefix).\(simpleName)"
            }
            return prefix.isEmpty ? simpleName : "\(prefix).\(simpleName)"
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
                        try checkMissingDoc(kind: kind, name: canon, hasDoc: hasDoc, strictness: stmtStrictness)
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

                    case .funcDecl(let vis, let ann, let isCt, let name, let tp, let params, let ret, let body, let whereDecls):
                        let canon = canonicalName(for: name, visibility: vis, fileID: stmtFileID, in: moduleID)
                        recordDeclCanon(canon, isStdlib: modIsStdlib)
                        declStrictness[canon] = stmtStrictness
                        try checkPublicDeclDoc(name, vis: vis, kind: "function", canon: canon)
                        let (resTp, fnTypeParams) = try resolveTypeParams(tp, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], outerTypeParams: [])
                        let resParams = try params.map {
                            LilaParam(
                                name: $0.name,
                                type: try resolveType($0.type, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: [], activeTypeParams: fnTypeParams, assocNames: []),
                                isTake: $0.isTake,
                                isComptime: $0.isComptime,
                                isMutable: $0.isMutable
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
                                openScopeID: stmtOpenScopeID,
                                enclosingStrictness: stmtStrictness
                            )
                        } else {
                            resWhere = []
                            let fnScopes = [LocalScope(valueLocals: fnLocals)]
                            resBody = try resolveBlockStatements(body, in: moduleID, openScopeID: stmtOpenScopeID, localScopes: fnScopes, activeTypeParams: fnTypeParams, strictness: stmtStrictness)
                        }
                        var refs = (vars: Set<String>(), calls: Set<String>())
                        collectExprReferences(in: resBody, into: &refs)
                        collectExprReferences(in: resWhere, into: &refs)
                        funcReferencesByCanonical[canon] = refs
                        otherDeclStmts.append((canon, modIsStdlib, moduleID, stmtStrictness, .funcDecl(visibility: vis, annotations: ann, isComptime: isCt, name: canon, typeParams: resTp, params: resParams, returnType: resRet, body: resBody, whereDecls: resWhere)))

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
                collectCanonicalRefs(in: current, into: &refs)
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
        let sortedModuleConsts = try sortModuleConstants(
            finalConstStmts,
            funcReferencesByCanonical: funcReferencesByCanonical
        )

        return ResolvedProgram(
            moduleConstStmts: sortedModuleConsts,
            entryGlobalStmts: entryGlobalStmts,
            otherDeclStmts: finalOtherStmts,
            moduleTree: tree,
            canonicalAliasTargets: canonicalAliasTargets,
            stdlibCanonicalNames: stdlibCanonicalNames,
            warnings: warnings,
            declStrictness: declStrictness,
            entryStrictness: entryStrictness,
            comptimeBlockStrictness: comptimeBlockStrictness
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
        viewerFileID: FileID? = nil,
        asType: Bool,
        tree: LilaModuleTree
    ) throws -> (decl: ModuleDeclEntry, remaining: [String]) {
        var curMod = startModule
        for idx in 0..<segments.count {
            let seg = segments[idx]
            let node = tree.nodes[curMod]
            if let childID = node.childModules[seg] ??
                viewerFileID.flatMap({ node.fileprivateChildModules[$0]?[seg] }) ??
                node.reexportedModules[seg] {
                guard tree.isModuleVisible(childID, from: viewerModule, viewerFileID: viewerFileID) else {
                    throw LilaCompileError.inaccessibleModule("\(node.canonicalPrefix).\(seg)")
                }
                if idx == segments.count - 1 {
                    if asType {
                        throw LilaCompileError.moduleUsedAsType(fullPath)
                    } else {
                        throw LilaCompileError.moduleUsedAsValue(fullPath)
                    }
                }
                curMod = childID
            } else if let decl = node.declarations[seg] ??
                        viewerFileID.flatMap({ node.fileprivateDeclarations[$0]?[seg] }) ??
                        node.reexportedDecls[seg] {
                guard tree.isDeclarationVisible(owner: decl.ownerModule, visibility: decl.visibility, declFileID: decl.fileID, from: viewerModule, viewerFileID: viewerFileID) else {
                    throw LilaCompileError.inaccessibleDeclaration(decl.canonicalName)
                }
                return (decl, Array(segments[(idx + 1)...]))
            } else {
                if asType {
                    throw LilaCompileError.undefinedType(fullPath)
                } else {
                    throw LilaCompileError.undefinedMember(type: node.canonicalPrefix, member: seg)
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
        tree: LilaModuleTree,
        openTracker: OpenUsageTracker? = nil
    ) throws -> String {
        guard parts.count >= 2 else {
            return parts.first ?? ""
        }
        guard case .module(let startMod) = try lookupUnqualified(parts[0], in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: true, tree: tree, openTracker: openTracker) else {
            throw LilaCompileError.undefinedType(parts.joined(separator: "."))
        }
        let (decl, remaining) = try walkModulePathToDecl(
            Array(parts.dropFirst()),
            startModule: startMod,
            fullPath: parts.joined(separator: "."),
            viewerModule: moduleID,
            viewerFileID: openScopeID.flatMap { tree.openScopes[$0].fileID },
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
        tree: LilaModuleTree,
        openTracker: OpenUsageTracker? = nil
    ) throws -> String {
        guard parts.count >= 2 else {
            return parts.first ?? ""
        }
        guard case .module(let startMod) = try lookupUnqualified(parts[0], in: moduleID, openScopeID: openScopeID, localScopes: localScopes, ignoreValueLocals: ignoreValueLocals, tree: tree, openTracker: openTracker) else {
            throw LilaCompileError.undefinedFunction(parts.joined(separator: "."))
        }
        let (decl, remaining) = try walkModulePathToDecl(
            Array(parts.dropFirst()),
            startModule: startMod,
            fullPath: parts.joined(separator: "."),
            viewerModule: moduleID,
            viewerFileID: openScopeID.flatMap { tree.openScopes[$0].fileID },
            asType: false,
            tree: tree
        )
        guard remaining.isEmpty else {
            throw LilaCompileError.undefinedFunction(parts.joined(separator: "."))
        }
        return decl.canonicalName
    }

    // MARK: - Reachability Pruning Helpers

    private static func collectCanonicalRefs(in type: LilaType, into refs: inout Set<String>) {
        switch type {
        case .custom(let n):
            refs.insert(n)
        case .generic(let n, let args):
            refs.insert(n)
            for a in args { collectCanonicalRefs(in: a, into: &refs) }
        case .pointer(_, let p):
            collectCanonicalRefs(in: p, into: &refs)
        case .buffer(let e):
            collectCanonicalRefs(in: e, into: &refs)
        case .associated(let b, _):
            collectCanonicalRefs(in: b, into: &refs)
        case .function(let ps, let r, _, _):
            for p in ps { collectCanonicalRefs(in: p, into: &refs) }
            collectCanonicalRefs(in: r, into: &refs)
        case .invocation(let r, _, _), .threadHandle(let r):
            collectCanonicalRefs(in: r, into: &refs)
        case .localComposite(let inner):
            collectCanonicalRefs(in: inner, into: &refs)
        default:
            break
        }
    }

    private static func collectCanonicalRefs(in ts: LilaTypespecExpr, into refs: inout Set<String>) {
        switch ts {
        case .named(let n, let args):
            refs.insert(n)
            for a in args { collectCanonicalRefs(in: a, into: &refs) }
        case .behavioral(let members):
            for m in members {
                switch m {
                case .associatedType(_, let c):
                    if let c { collectCanonicalRefs(in: c, into: &refs) }
                case .field(_, _, let t):
                    collectCanonicalRefs(in: t, into: &refs)
                case .method(_, _, _, let ps, let r), .operatorReq(_, _, let ps, let r):
                    for p in ps { collectCanonicalRefs(in: p.type, into: &refs) }
                    collectCanonicalRefs(in: r, into: &refs)
                }
            }
        case .intersection(let l, let r), .union(let l, let r):
            collectCanonicalRefs(in: l, into: &refs)
            collectCanonicalRefs(in: r, into: &refs)
        }
    }

    private static func collectCanonicalRefs(in pattern: LilaPattern, into refs: inout Set<String>) {
        switch pattern {
        case .variant(let tn, _, let subs):
            if let tn { refs.insert(tn) }
            for s in subs { collectCanonicalRefs(in: s, into: &refs) }
        default:
            break
        }
    }

    private static func collectCanonicalRefs(in expr: LilaExpr, into refs: inout Set<String>) {
        switch expr {
        case .variable(let n), .functionRef(let n):
            refs.insert(n)
        case .call(let n, let args):
            refs.insert(n)
            for a in args { collectCanonicalRefs(in: a.expr, into: &refs) }
        case .genericCall(let n, let tArgs, let args):
            refs.insert(n)
            for t in tArgs { collectCanonicalRefs(in: t, into: &refs) }
            for a in args { collectCanonicalRefs(in: a.expr, into: &refs) }
        case .qualifiedVariant(let tn, let tArgs, _, let args):
            refs.insert(tn)
            for t in tArgs { collectCanonicalRefs(in: t, into: &refs) }
            if let args { for a in args { collectCanonicalRefs(in: a.expr, into: &refs) } }
        case .variantCandidates(let us, _, let args):
            for u in us { refs.insert(u) }
            if let args { for a in args { collectCanonicalRefs(in: a.expr, into: &refs) } }
        case .constructUnion(let t, _, let args):
            refs.insert(t)
            for a in args { collectCanonicalRefs(in: a.expr, into: &refs) }
        case .constructObjectDirect(let t, let fields):
            refs.insert(t)
            for f in fields { collectCanonicalRefs(in: f.expr, into: &refs) }
        case .numericConvert(let t, let e):
            collectCanonicalRefs(in: t, into: &refs)
            collectCanonicalRefs(in: e, into: &refs)
        case .unary(_, let e), .comptimeExpr(let e), .compileError(let e),
             .take(let e), .mutBorrow(let e), .allocPointer(_, let e), .convertPointer(_, let e),
             .invocation(let e), .tryExpr(let e, _):
            collectCanonicalRefs(in: e, into: &refs)
        case .optionalTake(let target, let unionType):
            collectCanonicalRefs(in: target, into: &refs)
            collectCanonicalRefs(in: unionType, into: &refs)
        case .binary(_, let l, let r):
            collectCanonicalRefs(in: l, into: &refs)
            collectCanonicalRefs(in: r, into: &refs)
        case .memberAccess(let t, _):
            collectCanonicalRefs(in: t, into: &refs)
        case .methodCall(let t, _, let args):
            collectCanonicalRefs(in: t, into: &refs)
            for a in args { collectCanonicalRefs(in: a.expr, into: &refs) }
        case .callValue(let c, let args):
            collectCanonicalRefs(in: c, into: &refs)
            for a in args { collectCanonicalRefs(in: a.expr, into: &refs) }
        case .arrayLiteral(let elems), .unopenedArrayLiteral(let elems):
            refs.insert(LilaStdlibNames.array)
            for e in elems { collectCanonicalRefs(in: e, into: &refs) }
        case .constructBuffer(let elems, _):
            for e in elems { collectCanonicalRefs(in: e, into: &refs) }
        case .subscriptAccess(let t, let i):
            collectCanonicalRefs(in: t, into: &refs)
            collectCanonicalRefs(in: i, into: &refs)
        case .rangeExpr(let s, let e, let isInclusive):
            refs.insert(isInclusive ? LilaStdlibNames.closedRange : LilaStdlibNames.range)
            collectCanonicalRefs(in: s, into: &refs)
            collectCanonicalRefs(in: e, into: &refs)
        case .rangeSlice(let t, let s, let e, _):
            refs.insert(LilaStdlibNames.slice)
            collectCanonicalRefs(in: t, into: &refs)
            if let s { collectCanonicalRefs(in: s, into: &refs) }
            if let e { collectCanonicalRefs(in: e, into: &refs) }
        case .intrinsicCall(_, let tArgs, let args):
            for t in tArgs { collectCanonicalRefs(in: t, into: &refs) }
            for a in args { collectCanonicalRefs(in: a, into: &refs) }
        case .reflectCall(_, let targetType, let args):
            refs.insert(LilaStdlibNames.array)
            if let targetType { collectCanonicalRefs(in: targetType, into: &refs) }
            for a in args { collectCanonicalRefs(in: a, into: &refs) }
        case .createInvocation(let fnName, let args, _):
            refs.insert(fnName)
            for a in args { collectCanonicalRefs(in: a, into: &refs) }
        case .closureExpr(_, _, let params, let ret, _, let body):
            for p in params { collectCanonicalRefs(in: p.type, into: &refs) }
            if let ret { collectCanonicalRefs(in: ret, into: &refs) }
            for s in body { collectCanonicalRefs(in: s, into: &refs) }
        case .loweredClosure(_, _, let captures, let params, let ret, let body):
            for c in captures {
                collectCanonicalRefs(in: c.type, into: &refs)
                collectCanonicalRefs(in: c.initExpr, into: &refs)
            }
            for p in params { collectCanonicalRefs(in: p.type, into: &refs) }
            collectCanonicalRefs(in: ret, into: &refs)
            for s in body { collectCanonicalRefs(in: s, into: &refs) }
        case .matchExpr(let sub, let arms):
            collectCanonicalRefs(in: sub, into: &refs)
            for arm in arms {
                collectCanonicalRefs(in: arm.pattern, into: &refs)
                if let g = arm.guardExpr { collectCanonicalRefs(in: g, into: &refs) }
                for s in arm.statements { collectCanonicalRefs(in: s, into: &refs) }
                if let v = arm.valueExpr { collectCanonicalRefs(in: v, into: &refs) }
            }
        default:
            break
        }
    }

    private static func collectCanonicalRefs(in stmt: LilaStmt, into refs: inout Set<String>) {
        switch stmt {
        case .letDecl(_, _, let t, let v), .varDecl(_, let t, let v):
            if let t { collectCanonicalRefs(in: t, into: &refs) }
            collectCanonicalRefs(in: v, into: &refs)
        case .assignment(_, let v):
            collectCanonicalRefs(in: v, into: &refs)
        case .memberAssignment(let t, _, let v):
            collectCanonicalRefs(in: t, into: &refs)
            collectCanonicalRefs(in: v, into: &refs)
        case .subscriptAssignment(let t, let i, let v):
            collectCanonicalRefs(in: t, into: &refs)
            collectCanonicalRefs(in: i, into: &refs)
            collectCanonicalRefs(in: v, into: &refs)
        case .ifElse(let c, let t, let e):
            collectCanonicalRefs(in: c, into: &refs)
            for s in t { collectCanonicalRefs(in: s, into: &refs) }
            if let e { for s in e { collectCanonicalRefs(in: s, into: &refs) } }
        case .whileLoop(let c, let b):
            collectCanonicalRefs(in: c, into: &refs)
            for s in b { collectCanonicalRefs(in: s, into: &refs) }
        case .forLoop(_, let st, let en, let b), .forRangeLoop(_, let st, let en, _, let b):
            collectCanonicalRefs(in: st, into: &refs)
            collectCanonicalRefs(in: en, into: &refs)
            for s in b { collectCanonicalRefs(in: s, into: &refs) }
        case .forEachLoop(_, _, let coll, let b):
            collectCanonicalRefs(in: coll, into: &refs)
            for s in b { collectCanonicalRefs(in: s, into: &refs) }
        case .returnStmt(let e):
            if let e { collectCanonicalRefs(in: e, into: &refs) }
        case .matchStmt(let sub, let arms):
            collectCanonicalRefs(in: sub, into: &refs)
            for arm in arms {
                collectCanonicalRefs(in: arm.pattern, into: &refs)
                if let g = arm.guardExpr { collectCanonicalRefs(in: g, into: &refs) }
                for s in arm.body { collectCanonicalRefs(in: s, into: &refs) }
            }
        case .funcDecl(_, _, _, _, let tp, let params, let ret, let body, let whereDecls):
            for p in tp {
                if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
                if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
            }
            for p in params { collectCanonicalRefs(in: p.type, into: &refs) }
            collectCanonicalRefs(in: ret, into: &refs)
            for s in body { collectCanonicalRefs(in: s, into: &refs) }
            for s in whereDecls { collectCanonicalRefs(in: s, into: &refs) }
        case .structDecl(_, _, _, let tp, let conf, let fields, let deinitBody):
            for p in tp {
                if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
                if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
            }
            for c in conf {
                refs.insert(c.name)
                for a in c.typeArgs { collectCanonicalRefs(in: a, into: &refs) }
            }
            for f in fields { collectCanonicalRefs(in: f.type, into: &refs) }
            if let deinitBody { for s in deinitBody { collectCanonicalRefs(in: s, into: &refs) } }
        case .unionDecl(_, _, _, let tp, let conf, let variants, let assoc, let methods, let ops):
            for p in tp {
                if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
                if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
            }
            for c in conf {
                refs.insert(c.name)
                for a in c.typeArgs { collectCanonicalRefs(in: a, into: &refs) }
            }
            for v in variants {
                for f in v.fields { collectCanonicalRefs(in: f.type, into: &refs) }
            }
            for a in assoc { collectCanonicalRefs(in: a.type, into: &refs) }
            for m in methods {
                for p in m.params { collectCanonicalRefs(in: p.type, into: &refs) }
                collectCanonicalRefs(in: m.returnType, into: &refs)
                for s in m.body { collectCanonicalRefs(in: s, into: &refs) }
                for s in m.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            }
            for o in ops {
                for p in o.params { collectCanonicalRefs(in: p.type, into: &refs) }
                collectCanonicalRefs(in: o.returnType, into: &refs)
                for s in o.body { collectCanonicalRefs(in: s, into: &refs) }
                for s in o.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            }
        case .objectDecl(_, _, _, _, _, _, let tp, let conf, let assoc, let fields, let initDecl, let deinitDecl, let methods, let ops, let whereDecls):
            for s in whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            for p in tp {
                if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
                if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
            }
            for c in conf {
                refs.insert(c.name)
                for a in c.typeArgs { collectCanonicalRefs(in: a, into: &refs) }
            }
            for a in assoc { collectCanonicalRefs(in: a.type, into: &refs) }
            for f in fields {
                collectCanonicalRefs(in: f.type, into: &refs)
                if let d = f.defaultValue { collectCanonicalRefs(in: d, into: &refs) }
            }
            if let initDecl {
                for p in initDecl.params { collectCanonicalRefs(in: p.type, into: &refs) }
                for s in initDecl.body { collectCanonicalRefs(in: s, into: &refs) }
                for s in initDecl.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            }
            if let deinitDecl {
                for s in deinitDecl.body { collectCanonicalRefs(in: s, into: &refs) }
                for s in deinitDecl.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            }
            for m in methods {
                for p in m.params { collectCanonicalRefs(in: p.type, into: &refs) }
                collectCanonicalRefs(in: m.returnType, into: &refs)
                for s in m.body { collectCanonicalRefs(in: s, into: &refs) }
                for s in m.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            }
            for o in ops {
                for p in o.params { collectCanonicalRefs(in: p.type, into: &refs) }
                collectCanonicalRefs(in: o.returnType, into: &refs)
                for s in o.body { collectCanonicalRefs(in: s, into: &refs) }
                for s in o.whereDecls { collectCanonicalRefs(in: s, into: &refs) }
            }
        case .newtypeDecl(_, _, let u, let conf):
            collectCanonicalRefs(in: u, into: &refs)
            for c in conf {
                refs.insert(c.name)
                for a in c.typeArgs { collectCanonicalRefs(in: a, into: &refs) }
            }
        case .aliasDecl(_, _, let target):
            refs.insert(target)
        case .aliasTypeDecl(_, _, let targetType):
            collectCanonicalRefs(in: targetType, into: &refs)
        case .genericAliasDecl(_, _, let tp, let targetType):
            for p in tp {
                if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
                if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
            }
            collectCanonicalRefs(in: targetType, into: &refs)
        case .typespecDecl(_, _, _, let tp, let permitted, let body):
            for p in tp {
                if let c = p.constraint { collectCanonicalRefs(in: c, into: &refs) }
                if let ct = p.comptimeType { collectCanonicalRefs(in: ct, into: &refs) }
            }
            if let permitted { for p in permitted { refs.insert(p) } }
            if let body { collectCanonicalRefs(in: body, into: &refs) }
        case .comptimeBlock(let body), .block(let body):
            for s in body { collectCanonicalRefs(in: s, into: &refs) }
        case .closureDecl(_, _, _, let params, let ret, _, let body, let whereDecls):
            for p in params { collectCanonicalRefs(in: p.type, into: &refs) }
            if let ret { collectCanonicalRefs(in: ret, into: &refs) }
            for s in body { collectCanonicalRefs(in: s, into: &refs) }
            for s in whereDecls { collectCanonicalRefs(in: s, into: &refs) }
        case .stmtWithWhere(let innerStmt, let whereDecls):
            collectCanonicalRefs(in: innerStmt, into: &refs)
            for s in whereDecls { collectCanonicalRefs(in: s, into: &refs) }
        case .expr(let e):
            collectCanonicalRefs(in: e, into: &refs)
        default:
            break
        }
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
            case .ifElse(let cond, let thenB, let elseB):
                collectExprReferences(cond, into: &refs)
                collectExprReferences(in: thenB, into: &refs)
                if let elseB { collectExprReferences(in: elseB, into: &refs) }
            case .whileLoop(let cond, let body):
                collectExprReferences(cond, into: &refs)
                collectExprReferences(in: body, into: &refs)
            case .forLoop(_, let s, let e, let body), .forRangeLoop(_, let s, let e, _, let body):
                collectExprReferences(s, into: &refs)
                collectExprReferences(e, into: &refs)
                collectExprReferences(in: body, into: &refs)
            case .forEachLoop(_, _, let c, let body):
                collectExprReferences(c, into: &refs)
                collectExprReferences(in: body, into: &refs)
            case .returnStmt(let expr):
                if let expr { collectExprReferences(expr, into: &refs) }
            case .matchStmt(let sub, let arms):
                collectExprReferences(sub, into: &refs)
                for arm in arms {
                    if let g = arm.guardExpr { collectExprReferences(g, into: &refs) }
                    collectExprReferences(in: arm.body, into: &refs)
                }
            case .funcDecl(_, _, _, _, _, _, _, let body, let whereDecls):
                collectExprReferences(in: body, into: &refs)
                collectExprReferences(in: whereDecls, into: &refs)
            case .comptimeBlock(let body), .block(let body):
                collectExprReferences(in: body, into: &refs)
            case .closureDecl(_, _, _, _, _, _, let body, let whereDecls):
                collectExprReferences(in: body, into: &refs)
                collectExprReferences(in: whereDecls, into: &refs)
            case .stmtWithWhere(let innerStmt, let whereDecls):
                collectExprReferences(in: [innerStmt], into: &refs)
                collectExprReferences(in: whereDecls, into: &refs)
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
             .compileError(let e), .take(let e), .mutBorrow(let e), .allocPointer(_, let e),
             .convertPointer(_, let e), .invocation(let e), .tryExpr(let e, _),
             .optionalTake(let e, _):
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
        case .rangeExpr(let s, let e, _):
            collectExprReferences(s, into: &refs)
            collectExprReferences(e, into: &refs)
        case .rangeSlice(let t, let s, let e, _):
            collectExprReferences(t, into: &refs)
            if let s { collectExprReferences(s, into: &refs) }
            if let e { collectExprReferences(e, into: &refs) }
        case .intrinsicCall(_, _, let args), .reflectCall(_, _, let args):
            for a in args { collectExprReferences(a, into: &refs) }
        case .constructObjectDirect(_, let fields):
            for f in fields { collectExprReferences(f.expr, into: &refs) }
        case .createInvocation(let fnName, let args, _):
            refs.calls.insert(fnName)
            for a in args { collectExprReferences(a, into: &refs) }
        case .closureExpr(_, _, _, _, _, let body):
            collectExprReferences(in: body, into: &refs)
        case .loweredClosure(_, _, let captures, _, _, let body):
            for c in captures { collectExprReferences(c.initExpr, into: &refs) }
            collectExprReferences(in: body, into: &refs)
        case .matchExpr(let sub, let arms):
            collectExprReferences(sub, into: &refs)
            for arm in arms {
                if let g = arm.guardExpr { collectExprReferences(g, into: &refs) }
                collectExprReferences(in: arm.statements, into: &refs)
                if let v = arm.valueExpr { collectExprReferences(v, into: &refs) }
            }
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
