// LilaModuleSystem.swift
//
// Entry points (`compileFiles`, `compileInteractiveTurn`) coordinating Pass 1
// module tree construction and Pass 2 resolution/lowering in `LilaModuleSystem`.

import Foundation

// MARK: - Module System Builder & Resolver

public enum LilaModuleSystem {
    private static func loadStandardLibraryParsedFiles(
        stdlibPath: String?,
        existingFiles: [LilaParsedFile]
    ) throws -> (files: [LilaParsedFile], rootPath: String?, snapshotID: String) {
        guard let root = LilaModuleLoader.locateStandardLibrary(explicitPath: stdlibPath) else {
            return ([], nil, "")
        }
        let existingPaths = Set(existingFiles.map {
            URL(fileURLWithPath: $0.filePath ?? $0.name).standardizedFileURL.path
        })
        let snapshot = try LilaModuleLoader.cachedStdlibSnapshot(in: root, skippingPaths: existingPaths)
        return (snapshot.files, root.standardizedFileURL.path, snapshot.snapshotID)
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
        let stdlibResolutionSnapshot: LilaStdlibResolutionSnapshot? = isInteractiveRoot
            ? nil
            : LilaModuleSystem.loadStdlibResolutionSnapshot(
                snapshotID: std.snapshotID,
                stdlibFiles: std.files,
                stdlibRootPath: std.rootPath,
                userFiles: files
            )
        var tree: LilaModuleTree
        if let snapshot = stdlibResolutionSnapshot {
            do {
                if let overlaid = try buildModuleTreeOverlay(
                    baseTree: snapshot.stdlibTree,
                    userFiles: files,
                    requireEntryFile: requireEntryFile,
                    sourceRoot: sourceRoot,
                    stdlibRootPath: std.rootPath,
                    isInteractiveRoot: isInteractiveRoot,
                    defaultStrictness: defaultStrictness
                ) {
                    tree = overlaid
                } else {
                    tree = try buildModuleTree(
                        userFiles: files,
                        stdlibFiles: std.files,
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
                tree = try buildModuleTree(
                    userFiles: files,
                    stdlibFiles: std.files,
                    requireEntryFile: requireEntryFile,
                    sourceRoot: sourceRoot,
                    stdlibRootPath: std.rootPath,
                    isInteractiveRoot: isInteractiveRoot,
                    defaultStrictness: defaultStrictness
                )
            }
        } else {
            tree = try buildModuleTree(
                userFiles: files,
                stdlibFiles: std.files,
                requireEntryFile: requireEntryFile,
                sourceRoot: sourceRoot,
                stdlibRootPath: std.rootPath,
                isInteractiveRoot: isInteractiveRoot,
                defaultStrictness: defaultStrictness
            )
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
