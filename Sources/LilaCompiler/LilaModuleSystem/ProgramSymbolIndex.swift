// ProgramSymbolIndex.swift
//
// Unified read-only symbol index built from `LilaModuleTree` and resolution metadata,
// shared across `LilaModuleSystem` and `LilaTypeChecker` for O(1) canonical lookups.

import Foundation

/// Queryable program-wide symbol index shared between `LilaModuleSystem` and `LilaTypeChecker`.
public struct ProgramSymbolIndex: Equatable, Sendable {
    public let declarationsByCanonical: [String: ModuleDeclEntry]
    public let visibilityByCanonical: LilaOverlayDictionary<String, DeclVisibilityInfo>
    public let spansByCanonical: LilaOverlayDictionary<String, SourceSpan>
    public let modulesByCanonicalPrefix: [String: ModuleID]
    /// Canonical declarations belonging to the frozen stdlib snapshot. Their
    /// public-signature visibility was validated when the stdlib snapshot was
    /// built, so user compilations do not need to re-verify them.
    public let frozenStdlibCanonicalNames: Set<String>

    public init(
        tree: LilaModuleTree,
        stdlibBase: ProgramSymbolIndex? = nil,
        markAsFrozenStdlib: Bool = false
    ) {
        var decls: [String: ModuleDeclEntry] = stdlibBase?.declarationsByCanonical ?? [:]
        var modByPrefix: [String: ModuleID] = stdlibBase?.modulesByCanonicalPrefix ?? [:]

        for node in tree.nodes where stdlibBase == nil || !node.isStdlib {
            if !node.canonicalPrefix.isEmpty {
                modByPrefix[node.canonicalPrefix] = node.id
            }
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
        if let stdlibBase {
            self.frozenStdlibCanonicalNames = stdlibBase.frozenStdlibCanonicalNames
        } else if markAsFrozenStdlib {
            self.frozenStdlibCanonicalNames = Set(decls.keys)
        } else {
            self.frozenStdlibCanonicalNames = []
        }
    }

    func declaration(forCanonical name: String) -> ModuleDeclEntry? {
        declarationsByCanonical[name]
    }

    public func visibility(forCanonical name: String) -> DeclVisibilityInfo? {
        visibilityByCanonical[name]
    }

    public func span(forCanonical name: String) -> SourceSpan? {
        spansByCanonical[name]
    }

    func sourceName(forCanonical name: String) -> String? {
        visibilityByCanonical[name]?.sourceName
    }

    public func moduleID(forCanonicalPrefix prefix: String) -> ModuleID? {
        modulesByCanonicalPrefix[prefix]
    }

    public func allPublicOrPrivateVisibilityEntries(
        excluding excluded: Set<String> = []
    ) -> [(canonicalName: String, info: DeclVisibilityInfo)] {
        var entries: [(canonicalName: String, info: DeclVisibilityInfo)] = []
        entries.reserveCapacity(visibilityByCanonical.count)
        for (canonicalName, info) in visibilityByCanonical {
            guard info.visibility == .public || info.visibility == .private else { continue }
            if excluded.contains(canonicalName) { continue }
            entries.append((canonicalName: canonicalName, info: info))
        }
        // Callers validate signatures in order and throw on the first violation, so sort to keep
        // diagnostics deterministic instead of dictionary-hash-order dependent.
        entries.sort { $0.canonicalName < $1.canonicalName }
        return entries
    }
}
