// LilaStdlibResolutionCache.swift
//
// Frozen Pass 2 stdlib module-resolution snapshot: resolved stdlib declaration
// statements, canonical maps, reference tables, where-prefixes, and deferred
// comptime contexts keyed by the content-addressed stdlib snapshot ID. User
// modules are still resolved per compilation against the shared module tree;
// only the stdlib subtree's resolution work is skipped.

import Foundation

struct LilaCachedReferenceSets: Sendable {
    let vars: Set<String>
    let calls: Set<String>

    init(vars: Set<String>, calls: Set<String>) {
        self.vars = vars
        self.calls = calls
    }
}

struct LilaStdlibResolvedConstEntry: Sendable {
    let canonicalName: String
    let stmt: LilaStmt
}

struct LilaStdlibResolvedOtherEntry: Sendable {
    let canonicalName: String?
    let moduleID: ModuleID
    let strictness: LilaStrictnessLevel
    let stmt: LilaStmt
}

struct LilaStdlibResolutionSnapshot: Sendable {
    let stdlibTree: LilaModuleTree
    let stdlibNodePrefixes: [ModuleID: String]
    let stdlibTopModuleIDs: [ModuleID]
    let moduleConstStmts: [LilaStdlibResolvedConstEntry]
    let otherDeclStmts: [LilaStdlibResolvedOtherEntry]
    let canonicalAliasTargets: [String: String]
    let stdlibCanonicalNames: Set<String>
    let funcReferencesByCanonical: [String: LilaCachedReferenceSets]
    let nominalReferencesByCanonical: [String: LilaCachedReferenceSets]
    /// Resolution-time warnings only (tree build warnings are already present
    /// in the per-compile module tree warnings).
    let resolutionWarnings: [LilaCompileWarning]
    let usedWherePrefixes: Set<String>
    let declStrictness: [String: LilaStrictnessLevel]
    let declAllowedWarnings: [String: LilaAllowedWarnings]
    let deferredResolutionContexts: [Int: DeferredResolutionContext]
    let nextDeferredContextID: Int
    let deferredComptimeModules: Set<ModuleID>
    private let derivedMetadataBox = LilaStdlibDerivedMetadataBox()

    var derivedMetadata: LilaStdlibDerivedMetadata {
        derivedMetadataBox.get { LilaStdlibDerivedMetadata.build(from: self) }
    }

    func matches(tree: LilaModuleTree) -> Bool {
        var seenStdNodes: [ModuleID: String] = [:]
        for node in tree.nodes where node.isStdlib {
            seenStdNodes[node.id] = node.canonicalPrefix
        }
        guard seenStdNodes == stdlibNodePrefixes else { return false }
        for topID in stdlibTopModuleIDs {
            guard tree.nodes.indices.contains(topID),
                  tree.nodes[topID].isStdlib,
                  tree.nodes[topID].parent == tree.rootID else {
                return false
            }
        }
        return true
    }
}

extension LilaModuleSystem {
    /// Looks up an already-cached resolution snapshot without building one.
    /// Used by `compileFiles` to skip parsing the entire stdlib on a warm hit.
    static func cachedStdlibResolutionSnapshotIfAvailable(
        snapshotID: String,
        stdlibRootPath: String?,
        userFiles: [LilaParsedFile]
    ) -> LilaStdlibResolutionSnapshot? {
        guard LilaCompilationCache.shared.isEnabled, !snapshotID.isEmpty else { return nil }
        if let path = stdlibRootPath, !path.isEmpty {
            let rootPrefix = URL(fileURLWithPath: path).standardizedFileURL.path + "/"
            for file in userFiles {
                guard let filePath = file.filePath, !filePath.isEmpty else { continue }
                let standardized = URL(fileURLWithPath: filePath).standardizedFileURL.path
                if standardized.hasPrefix(rootPrefix) {
                    return nil
                }
            }
        }
        if let cached = LilaCompilationCache.shared.lookupStdlibResolution(snapshotID: snapshotID),
           cached.stdlibTree.resolvedOpenDirectives != nil {
            return cached
        }
        return nil
    }

    static func loadStdlibResolutionSnapshot(
        snapshotID: String,
        stdlibFiles: [LilaParsedFile],
        stdlibRootPath: String?,
        userFiles: [LilaParsedFile]
    ) -> LilaStdlibResolutionSnapshot? {
        if let cached = cachedStdlibResolutionSnapshotIfAvailable(
            snapshotID: snapshotID,
            stdlibRootPath: stdlibRootPath,
            userFiles: userFiles
        ) {
            return cached
        }
        guard LilaCompilationCache.shared.isEnabled, !snapshotID.isEmpty else { return nil }
        // `cachedStdlibResolutionSnapshotIfAvailable` also rejects user files under
        // the stdlib root; re-check here because the cache may simply have missed.
        if let path = stdlibRootPath, !path.isEmpty {
            let rootPrefix = URL(fileURLWithPath: path).standardizedFileURL.path + "/"
            for file in userFiles {
                guard let filePath = file.filePath, !filePath.isEmpty else { continue }
                let standardized = URL(fileURLWithPath: filePath).standardizedFileURL.path
                if standardized.hasPrefix(rootPrefix) {
                    return nil
                }
            }
        }
        guard let built = buildStdlibResolutionSnapshot(
            stdlibFiles: stdlibFiles,
            stdlibRootPath: stdlibRootPath
        ) else {
            return nil
        }
        LilaCompilationCache.shared.storeStdlibResolution(snapshotID: snapshotID, snapshot: built)
        return built
    }

    private static func buildStdlibResolutionSnapshot(
        stdlibFiles: [LilaParsedFile],
        stdlibRootPath: String?
    ) -> LilaStdlibResolutionSnapshot? {
        let tree: LilaModuleTree
        do {
            tree = try buildModuleTree(
                userFiles: [],
                stdlibFiles: stdlibFiles,
                requireEntryFile: false,
                sourceRoot: nil,
                stdlibRootPath: stdlibRootPath,
                isInteractiveRoot: false,
                defaultStrictness: .easy
            )
        } catch {
            return nil
        }
        var stdlibNodePrefixes: [ModuleID: String] = [:]
        for node in tree.nodes where node.isStdlib {
            stdlibNodePrefixes[node.id] = node.canonicalPrefix
        }
        let topIDs = tree.nodes[tree.rootID].childModules
            .filter { tree.nodes[$0.value].isStdlib }
            .map(\.value)
            .sorted()
        guard topIDs.count <= 1 else { return nil }
        let treeWarningCount = tree.buildWarnings.count
        let context = ModuleResolutionContext(
            tree: tree,
            isInteractiveRoot: false,
            onlyNewEntryItemsFrom: nil,
            newSubmoduleStartID: nil
        )
        do {
            _ = try context.finalize(onlyNewEntryItemsFrom: nil)
        } catch {
            return nil
        }
        let resolutionWarnings = Array(context.warnings.dropFirst(treeWarningCount))
        let consts = context.moduleConstStmts.map {
            LilaStdlibResolvedConstEntry(canonicalName: $0.canonicalName, stmt: $0.stmt)
        }
        let others = context.otherDeclStmts.map {
            LilaStdlibResolvedOtherEntry(
                canonicalName: $0.canonicalName,
                moduleID: $0.moduleID,
                strictness: $0.strictness,
                stmt: $0.stmt
            )
        }
        func convertRefs(_ source: [String: LilaCachedReferenceSets]) -> [String: LilaCachedReferenceSets] {
            source
        }
        return LilaStdlibResolutionSnapshot(
            stdlibTree: tree,
            stdlibNodePrefixes: stdlibNodePrefixes,
            stdlibTopModuleIDs: topIDs,
            moduleConstStmts: consts,
            otherDeclStmts: others,
            canonicalAliasTargets: context.canonicalAliasTargets,
            stdlibCanonicalNames: context.stdlibCanonicalNames,
            funcReferencesByCanonical: convertRefs(context.funcReferencesByCanonical.materialized),
            nominalReferencesByCanonical: convertRefs(context.nominalReferencesByCanonical.materialized),
            resolutionWarnings: resolutionWarnings,
            usedWherePrefixes: context.usedWherePrefixes,
            declStrictness: context.declStrictness,
            declAllowedWarnings: context.declAllowedWarnings,
            deferredResolutionContexts: context.deferredResolutionContexts,
            nextDeferredContextID: context.nextDeferredContextID,
            deferredComptimeModules: context.deferredComptimeModules
        )
    }
}
