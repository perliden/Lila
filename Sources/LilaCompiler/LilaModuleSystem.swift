// LilaModuleSystem.swift
//
// Entry points (`compileFiles`, `compileInteractiveTurn`) coordinating Pass 1
// module tree construction and Pass 2 resolution/lowering in `LilaModuleSystem`.

import Foundation

// MARK: - Module System Builder & Resolver

struct LilaStdlibPreparation {
    let root: URL?
    let rootPath: String?
    let records: [LilaModuleLoader.StdlibFileRecord]
    let snapshotID: String
}

public enum LilaModuleSystem {
    /// Locates the stdlib and computes its content-addressed manifest once per
    /// compile. Callers can inspect `snapshotID` for whole-program cache keys
    /// before deciding whether module resolution itself can be skipped.
    static func prepareStandardLibraryForCompilation(
        stdlibPath: String?,
        existingFiles: [LilaParsedFile]
    ) throws -> LilaStdlibPreparation {
        guard let root = LilaModuleLoader.locateStandardLibrary(explicitPath: stdlibPath) else {
            return LilaStdlibPreparation(root: nil, rootPath: nil, records: [], snapshotID: "")
        }
        let existingPaths = Set(existingFiles.map {
            URL(fileURLWithPath: $0.filePath ?? $0.name).standardizedFileURL.path
        })
        let manifest = try LilaPerformanceProfiler.shared.measure(.stdlibSnapshot) {
            try LilaModuleLoader.cachedStdlibManifest(in: root, skippingPaths: existingPaths)
        }
        return LilaStdlibPreparation(
            root: manifest.root,
            rootPath: manifest.root.path,
            records: manifest.records,
            snapshotID: manifest.snapshotID
        )
    }

    private static func loadStandardLibraryParsedFiles(
        stdlibPath: String?,
        existingFiles: [LilaParsedFile]
    ) throws -> (files: [LilaParsedFile], rootPath: String?, snapshotID: String) {
        let manifest = try prepareStandardLibraryForCompilation(
            stdlibPath: stdlibPath,
            existingFiles: existingFiles
        )
        guard let root = manifest.root else {
            return ([], manifest.rootPath, manifest.snapshotID)
        }
        let files = try LilaModuleLoader.cachedStdlibParsedFiles(in: root, records: manifest.records)
        return (files, manifest.rootPath, manifest.snapshotID)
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
        let prepared = try prepareStandardLibraryForCompilation(
            stdlibPath: stdlibPath,
            existingFiles: files
        )
        return try compileFilesPrepared(
            files,
            stdlib: prepared,
            requireEntryFile: requireEntryFile,
            sourceRoot: sourceRoot,
            isInteractiveRoot: isInteractiveRoot,
            defaultStrictness: defaultStrictness
        )
    }

    static func compileFilesPrepared(
        _ files: [LilaParsedFile],
        stdlib std: LilaStdlibPreparation,
        requireEntryFile: Bool = true,
        sourceRoot: String? = nil,
        isInteractiveRoot: Bool = false,
        defaultStrictness: LilaStrictnessLevel = .easy
    ) throws -> ResolvedProgram {
        var parsedStdlibFiles: [LilaParsedFile]? = nil
        func loadStdlibFilesIfNeeded() throws -> [LilaParsedFile] {
            if let parsedStdlibFiles { return parsedStdlibFiles }
            guard let root = std.root else {
                parsedStdlibFiles = []
                return []
            }
            let parsed = try LilaModuleLoader.cachedStdlibParsedFiles(in: root, records: std.records)
            parsedStdlibFiles = parsed
            return parsed
        }

        var stdlibResolutionSnapshot: LilaStdlibResolutionSnapshot? = nil
        if !isInteractiveRoot {
            stdlibResolutionSnapshot = LilaModuleSystem.cachedStdlibResolutionSnapshotIfAvailable(
                snapshotID: std.snapshotID,
                stdlibRootPath: std.rootPath,
                userFiles: files
            )
            if stdlibResolutionSnapshot == nil, LilaCompilationCache.shared.isEnabled, !std.snapshotID.isEmpty {
                let parsedStdlib = try loadStdlibFilesIfNeeded()
                stdlibResolutionSnapshot = LilaModuleSystem.loadStdlibResolutionSnapshot(
                    snapshotID: std.snapshotID,
                    stdlibFiles: parsedStdlib,
                    stdlibRootPath: std.rootPath,
                    userFiles: files
                )
            }
        }

        var tree: LilaModuleTree
        if let snapshot = stdlibResolutionSnapshot {
            do {
                if let overlaid = try LilaPerformanceProfiler.shared.measure(.moduleOverlay, {
                    try buildModuleTreeOverlay(
                        baseTree: snapshot.stdlibTree,
                        userFiles: files,
                        requireEntryFile: requireEntryFile,
                        sourceRoot: sourceRoot,
                        stdlibRootPath: std.rootPath,
                        isInteractiveRoot: isInteractiveRoot,
                        defaultStrictness: defaultStrictness
                    )
                }) {
                    tree = overlaid
                } else {
                    let parsedStdlib = try loadStdlibFilesIfNeeded()
                    tree = try buildModuleTree(
                        userFiles: files,
                        stdlibFiles: parsedStdlib,
                        requireEntryFile: requireEntryFile,
                        sourceRoot: sourceRoot,
                        stdlibRootPath: std.rootPath,
                        isInteractiveRoot: isInteractiveRoot,
                        defaultStrictness: defaultStrictness
                    )
                }
            } catch {
                // Overlay construction is speculative; rerun the legacy path so
                // diagnostics/spans/order are identical to the uncached path.
                let parsedStdlib = try loadStdlibFilesIfNeeded()
                tree = try buildModuleTree(
                    userFiles: files,
                    stdlibFiles: parsedStdlib,
                    requireEntryFile: requireEntryFile,
                    sourceRoot: sourceRoot,
                    stdlibRootPath: std.rootPath,
                    isInteractiveRoot: isInteractiveRoot,
                    defaultStrictness: defaultStrictness
                )
            }
        } else {
            let parsedStdlib = try loadStdlibFilesIfNeeded()
            tree = try LilaPerformanceProfiler.shared.measure(.moduleOverlay) {
                try buildModuleTree(
                    userFiles: files,
                    stdlibFiles: parsedStdlib,
                    requireEntryFile: requireEntryFile,
                    sourceRoot: sourceRoot,
                    stdlibRootPath: std.rootPath,
                    isInteractiveRoot: isInteractiveRoot,
                    defaultStrictness: defaultStrictness
                )
            }
        }
        var resolved: ResolvedProgram
        if let stdlibResolutionSnapshot {
            resolved = try resolveAndFlatten(
                tree: &tree,
                isInteractiveRoot: isInteractiveRoot,
                onlyNewEntryItemsFrom: nil,
                newSubmoduleStartID: nil,
                stdlibResolutionSnapshot: stdlibResolutionSnapshot
            )
        } else {
            resolved = try resolveAndFlatten(tree: &tree, isInteractiveRoot: isInteractiveRoot)
        }
        resolved.stdlibSnapshotID = std.snapshotID
        return resolved
    }

    /// Incrementally compiles one interactive REPL turn against a persistent `LilaModuleTree`.
    public static func compileInteractiveTurn(
        _ statements: [LilaStmt],
        into existingTree: LilaModuleTree?,
        stdlibPath: String? = nil,
        defaultStrictness: LilaStrictnessLevel = .easy
    ) throws -> (prelude: ResolvedProgram?, turn: ResolvedProgram) {
        for rawStmt in statements {
            let stmt = rawStmt.unwrappingDocAndAllow.stmt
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
            let replFile = LilaParsedFile(name: "<repl>", statements: [])
            let snapshot = LilaModuleSystem.loadStdlibResolutionSnapshot(
                snapshotID: std.snapshotID,
                stdlibFiles: std.files,
                stdlibRootPath: std.rootPath,
                userFiles: [replFile]
            )
            var initTree: LilaModuleTree
            if let snapshot {
                do {
                    if let overlaid = try buildModuleTreeOverlay(
                        baseTree: snapshot.stdlibTree,
                        userFiles: [replFile],
                        requireEntryFile: false,
                        stdlibRootPath: std.rootPath,
                        isInteractiveRoot: true,
                        defaultStrictness: defaultStrictness
                    ) {
                        initTree = overlaid
                    } else {
                        initTree = try buildModuleTree(
                            userFiles: [replFile],
                            stdlibFiles: std.files,
                            requireEntryFile: false,
                            stdlibRootPath: std.rootPath,
                            isInteractiveRoot: true,
                            defaultStrictness: defaultStrictness
                        )
                    }
                } catch {
                    initTree = try buildModuleTree(
                        userFiles: [replFile],
                        stdlibFiles: std.files,
                        requireEntryFile: false,
                        stdlibRootPath: std.rootPath,
                        isInteractiveRoot: true,
                        defaultStrictness: defaultStrictness
                    )
                }
                var prelude = try resolveAndFlatten(
                    tree: &initTree,
                    isInteractiveRoot: true,
                    onlyNewEntryItemsFrom: nil,
                    newSubmoduleStartID: nil,
                    stdlibResolutionSnapshot: snapshot
                )
                prelude.stdlibSnapshotID = std.snapshotID
                preludeProgram = prelude
            } else {
                initTree = try buildModuleTree(
                    userFiles: [replFile],
                    stdlibFiles: std.files,
                    requireEntryFile: false,
                    stdlibRootPath: std.rootPath,
                    isInteractiveRoot: true,
                    defaultStrictness: defaultStrictness
                )
                var prelude = try resolveAndFlatten(tree: &initTree, isInteractiveRoot: true)
                prelude.stdlibSnapshotID = std.snapshotID
                preludeProgram = prelude
            }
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

}
