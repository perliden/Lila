// LilaStdlibDerivedMetadata.swift
//
// Lazily derived immutable indexes over a frozen stdlib resolution snapshot.
// Built once per snapshot instance and shared across compilations so module
// resolution does not rebuild symbol indexes, declaration maps, or reference
// sets from the full stdlib tree on every compile.

import Foundation

struct LilaStdlibDerivedDeclaration: Sendable {
    let moduleID: ModuleID
    let refs: Set<String>
}

struct LilaStdlibDerivedMetadata: Sendable {
    let declarationsByCanonical: [String: LilaStdlibDerivedDeclaration]
    let symbolIndex: ProgramSymbolIndex

    static func build(from snapshot: LilaStdlibResolutionSnapshot) -> LilaStdlibDerivedMetadata {
        var declarations: [String: LilaStdlibDerivedDeclaration] = [:]
        declarations.reserveCapacity(snapshot.moduleConstStmts.count + snapshot.otherDeclStmts.count)
        let tree = snapshot.stdlibTree
        for entry in snapshot.moduleConstStmts {
            var refs = Set<String>()
            LilaModuleSystem.collectCanonicalRefs(in: entry.stmt, into: &refs)
            let moduleID = tree.declVisibilityMap[entry.canonicalName]?.ownerModule ?? 0
            declarations[entry.canonicalName] = LilaStdlibDerivedDeclaration(moduleID: moduleID, refs: refs)
        }
        for entry in snapshot.otherDeclStmts {
            guard let canonicalName = entry.canonicalName else { continue }
            var refs = Set<String>()
            LilaModuleSystem.collectCanonicalRefs(in: entry.stmt, into: &refs)
            declarations[canonicalName] = LilaStdlibDerivedDeclaration(
                moduleID: entry.moduleID,
                refs: refs
            )
        }
        return LilaStdlibDerivedMetadata(
            declarationsByCanonical: declarations,
            symbolIndex: ProgramSymbolIndex(tree: tree, markAsFrozenStdlib: true)
        )
    }
}

/// Safe as `@unchecked Sendable`: `lock` guards `cached`.
final class LilaStdlibDerivedMetadataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: LilaStdlibDerivedMetadata?

    func get(build: () -> LilaStdlibDerivedMetadata) -> LilaStdlibDerivedMetadata {
        lock.lock()
        if let cached {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let built = build()
        lock.lock()
        if let cached {
            lock.unlock()
            return cached
        }
        cached = built
        lock.unlock()
        return built
    }
}
