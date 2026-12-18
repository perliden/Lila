// ProgramSymbolIndex.swift
//
// Unified read-only symbol index built from `LilaModuleTree` and resolution metadata,
// shared across `LilaModuleSystem` and `LilaTypeChecker` for O(1) canonical lookups.

import Foundation

/// Queryable program-wide symbol index shared between `LilaModuleSystem` and `LilaTypeChecker`.
public struct ProgramSymbolIndex: Equatable, Sendable {
    public let declarationsByCanonical: [String: ModuleDeclEntry]
    public let visibilityByCanonical: [String: DeclVisibilityInfo]
    public let spansByCanonical: [String: SourceSpan]
    public let modulesByCanonicalPrefix: [String: ModuleID]
    public let modulePathsByID: [ModuleID: [String]]
    public let stdlibCanonicalNames: Set<String>
    public let canonicalAliasTargets: [String: String]

    public init(
        tree: LilaModuleTree,
        stdlibCanonicalNames: Set<String> = [],
        canonicalAliasTargets: [String: String] = [:]
    ) {
        var decls: [String: ModuleDeclEntry] = [:]
        var modByPrefix: [String: ModuleID] = [:]
        var pathsByID: [ModuleID: [String]] = [:]

        for node in tree.nodes {
            if !node.canonicalPrefix.isEmpty {
                modByPrefix[node.canonicalPrefix] = node.id
            }
            pathsByID[node.id] = node.path
            // `reexportedDecls` only re-aliases entries already owned by their source modules,
            // so primary and fileprivate tables are the complete set of canonical declarations.
            for (_, entry) in node.declarations {
                decls[entry.canonicalName] = entry
            }
            for (_, fpDecls) in node.fileprivateDeclarations {
                for (_, entry) in fpDecls {
                    decls[entry.canonicalName] = entry
                }
            }
        }

        self.declarationsByCanonical = decls
        self.visibilityByCanonical = tree.declVisibilityMap
        self.spansByCanonical = tree.declSpans
        self.modulesByCanonicalPrefix = modByPrefix
        self.modulePathsByID = pathsByID
        self.stdlibCanonicalNames = stdlibCanonicalNames
        self.canonicalAliasTargets = canonicalAliasTargets
    }

    public func declaration(forCanonical name: String) -> ModuleDeclEntry? {
        declarationsByCanonical[name]
    }

    public func visibility(forCanonical name: String) -> DeclVisibilityInfo? {
        visibilityByCanonical[name]
    }

    public func span(forCanonical name: String) -> SourceSpan? {
        spansByCanonical[name]
    }

    public func ownerModule(forCanonical name: String) -> ModuleID? {
        visibilityByCanonical[name]?.ownerModule
    }

    public func sourceName(forCanonical name: String) -> String? {
        visibilityByCanonical[name]?.sourceName
    }

    public func moduleID(forCanonicalPrefix prefix: String) -> ModuleID? {
        modulesByCanonicalPrefix[prefix]
    }

    public func isStdlib(_ canonicalName: String) -> Bool {
        stdlibCanonicalNames.contains(canonicalName)
    }

    public func resolveAliasTarget(_ canonicalName: String) -> String {
        canonicalAliasTargets[canonicalName] ?? canonicalName
    }

    public func allPublicOrPrivateVisibilityEntries() -> [(canonicalName: String, info: DeclVisibilityInfo)] {
        var entries: [(canonicalName: String, info: DeclVisibilityInfo)] = []
        entries.reserveCapacity(visibilityByCanonical.count)
        for (canonicalName, info) in visibilityByCanonical {
            guard info.visibility == .public || info.visibility == .private else { continue }
            entries.append((canonicalName: canonicalName, info: info))
        }
        // Callers validate signatures in order and throw on the first violation, so sort to keep
        // diagnostics deterministic instead of dictionary-hash-order dependent.
        entries.sort { $0.canonicalName < $1.canonicalName }
        return entries
    }
}
