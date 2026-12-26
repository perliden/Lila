// ModuleTreeModel.swift
//
// Data model types for the logical module tree, open scopes, declaration
// visibility entries, and flattened resolved programs (`LilaModuleTree`, `ResolvedProgram`).

import Foundation

// MARK: - Logical Module Tree Model

public typealias ModuleID = Int
public typealias OpenScopeID = Int
public typealias FileID = Int

public struct RawOpenDirective: Equatable, Sendable {
    public let isPublic: Bool
    public let path: [String]
    public let kind: LilaOpenKind
    public let allowedWarnings: LilaAllowedWarnings

    public init(isPublic: Bool, path: [String], kind: LilaOpenKind, allowedWarnings: LilaAllowedWarnings = .empty) {
        self.isPublic = isPublic
        self.path = path
        self.kind = kind
        self.allowedWarnings = allowedWarnings
    }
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

/// A raw module-scope `open` directive paired with its lexical target module.
/// Frozen on stdlib module trees so overlays can reuse stdlib open resolution.
struct ResolvedOpenDirective: Equatable, Sendable {
    let scopeIdx: Int
    let directiveIndex: Int
    let directive: RawOpenDirective
    let targetID: ModuleID
}

public struct OpenBindings<Tag: Hashable & Sendable>: Equatable, Sendable {
    public var openedAll: [ModuleID] = []
    public var openedItems: [String: [ResolvedOpenTarget]] = [:]
    public var openedUnionVariants: [String: [String]] = [:]
    public var moduleAliases: [String: [ModuleID]] = [:]
    public var openedAllTags: [ModuleID: [Tag]] = [:]
    public var openedItemTags: [String: [Tag]] = [:]
    public var openedUnionVariantTags: [String: [Tag]] = [:]
    public var moduleAliasTags: [String: [Tag]] = [:]
}

public struct LilaOpenScope: Equatable, Sendable {
    public let id: OpenScopeID
    public let moduleID: ModuleID
    public let parent: OpenScopeID?
    public let fileID: FileID?
    public var strictness: LilaStrictnessLevel = .easy
    public var allowedWarnings: LilaAllowedWarnings = .empty
    public var rawOpens: [RawOpenDirective] = []
    public var bindings: OpenBindings<OpenOriginTag> = OpenBindings()
    public var declaredNames: Set<String> = []
    public var inlineChildModules: [String: ModuleID] = [:]

    public var openedAll: [ModuleID] { get { bindings.openedAll } set { bindings.openedAll = newValue } }
    public var openedItems: [String: [ResolvedOpenTarget]] { get { bindings.openedItems } set { bindings.openedItems = newValue } }
    public var openedUnionVariants: [String: [String]] { get { bindings.openedUnionVariants } set { bindings.openedUnionVariants = newValue } }
    public var moduleAliases: [String: [ModuleID]] { get { bindings.moduleAliases } set { bindings.moduleAliases = newValue } }
    public var openedAllTags: [ModuleID: [OpenOriginTag]] { get { bindings.openedAllTags } set { bindings.openedAllTags = newValue } }
    public var openedItemTags: [String: [OpenOriginTag]] { get { bindings.openedItemTags } set { bindings.openedItemTags = newValue } }
    public var openedUnionVariantTags: [String: [OpenOriginTag]] { get { bindings.openedUnionVariantTags } set { bindings.openedUnionVariantTags = newValue } }
    public var moduleAliasTags: [String: [OpenOriginTag]] { get { bindings.moduleAliasTags } set { bindings.moduleAliasTags = newValue } }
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
    public let hasDocComment: Bool
    public let allowedWarnings: LilaAllowedWarnings

    public init(
        name: String,
        canonicalName: String,
        kind: ModuleDeclKind,
        visibility: LilaVisibility,
        ownerModule: ModuleID,
        fileID: FileID?,
        unionVariantNames: [String],
        hasDocComment: Bool = false,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) {
        self.name = name
        self.canonicalName = canonicalName
        self.kind = kind
        self.visibility = visibility
        self.ownerModule = ownerModule
        self.fileID = fileID
        self.unionVariantNames = unionVariantNames
        self.hasDocComment = hasDocComment
        self.allowedWarnings = allowedWarnings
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
    public var allowedWarnings: LilaAllowedWarnings = .empty
    public var childModules: [String: ModuleID] = [:]
    public var fileprivateChildModules: [FileID: [String: ModuleID]] = [:]
    public var declarations: [String: ModuleDeclEntry] = [:]
    public var fileprivateDeclarations: [FileID: [String: ModuleDeclEntry]] = [:]
    public var reexportedDecls: [String: ModuleDeclEntry] = [:]
    public var reexportedModules: [String: ModuleID] = [:]
    public var childDeclOrder: [ModuleBodyItem] = []

    public func lookupChildModule(_ name: String, viewerFileID: FileID?) -> ModuleID? {
        childModules[name]
            ?? viewerFileID.flatMap { fileprivateChildModules[$0]?[name] }
            ?? reexportedModules[name]
    }

    public func lookupDecl(_ name: String, viewerFileID: FileID?) -> ModuleDeclEntry? {
        declarations[name]
            ?? viewerFileID.flatMap { fileprivateDeclarations[$0]?[name] }
            ?? reexportedDecls[name]
    }

    public func canonicalMemberName(_ name: String, visibility: LilaVisibility, fileID: FileID?) -> String {
        let prefix: String
        if visibility == .fileprivate, let fid = fileID {
            prefix = canonicalPrefix.isEmpty ? "__fp\(fid)" : "\(canonicalPrefix).__fp\(fid)"
        } else {
            prefix = canonicalPrefix
        }
        return prefix.isEmpty ? name : "\(prefix).\(name)"
    }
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
    public var declVisibilityMap = LilaOverlayDictionary<String, DeclVisibilityInfo>()
    public var declSpans = LilaOverlayDictionary<String, SourceSpan>()
    public var fileSources = LilaOverlayDictionary<String, String>()
    public var fileTokens = LilaOverlayDictionary<String, [LilaToken]>()
    /// Parser-recorded syntax occurrence lists keyed by exact source statement span.
    public var syntaxNodesByStatementSpan = LilaOverlayDictionary<SourceSpan, [SyntaxSpanNode]>()
    public var buildWarnings: [LilaCompileWarning] = []
    /// Resolved open directive edges for all scopes in this tree (`nil` on
    /// older cached trees whose snapshot predates frozen edge metadata).
    var resolvedOpenDirectives: [ResolvedOpenDirective]? = nil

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
        strictness: LilaStrictnessLevel = .easy,
        allowedWarnings: LilaAllowedWarnings = .empty
    ) -> OpenScopeID {
        let id = openScopes.count
        var scope = LilaOpenScope(id: id, moduleID: moduleID, parent: parent, fileID: fileID, strictness: strictness)
        scope.allowedWarnings = allowedWarnings
        openScopes.append(scope)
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
        switch target.visibility {
        case .fileprivate:
            guard let ownerFile = target.ownerFileID, let viewerFile = viewerFileID, ownerFile == viewerFile else {
                return false
            }
            return isDescendant(viewerID, of: parentID)
        case .private:
            return isDescendant(viewerID, of: parentID)
        case .public, .isolated:
            // Module visibility is inherited from the enclosing module (`.isolated` is not
            // accepted on module declarations, but is grouped here for exhaustiveness).
            if parentID == rootID {
                return true
            }
            return isModuleVisible(parentID, from: viewerID, viewerFileID: viewerFileID)
        }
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
        switch node.visibility {
        case .fileprivate:
            if let fileID = node.ownerFileID {
                return .restrictedToFile(fileID: fileID, moduleID: parentID)
            }
            // A malformed fileprivate module without an owning file must never widen
            // to its parent's visibility (isModuleVisible rejects it for every viewer).
            return .restrictedTo(id)
        case .private:
            return .restrictedTo(parentID)
        case .public, .isolated:
            return effectiveVisibility(ofModule: parentID)
        }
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

    /// Returns whether a declaration visible at `candidate` is also visible wherever `required`
    /// is visible (i.e. `candidate`'s scope is at least as wide as `required`'s).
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
        case (.restrictedToFile(let cf, let cMod), .restrictedToFile(let rf, let rMod)):
            return cf == rf && isDescendant(rMod, of: cMod)
        }
    }
}

/// Captured module/open/`where` lookup context attached to an unelaborated
/// `comptime if` or `comptime match` node during Pass 2 module resolution.
/// Local variable and local type bindings are intentionally omitted and supplied
/// live by the type checker during elaboration.
struct DeferredResolutionContext: Equatable, Sendable {
    let moduleID: ModuleID
    let openScopeID: OpenScopeID?
    let activeTypeParams: Set<String>
    let activeAssocNames: Set<String>
    let strictness: LilaStrictnessLevel
    let allowedWarnings: LilaAllowedWarnings
    let lookupScopes: [LilaModuleSystem.LocalScope]
    let inTopLevelComptimeBlock: Bool
}

public struct ResolvedProgram: Sendable {
    public let moduleConstStmts: [LilaStmt]
    public let entryGlobalStmts: [LilaStmt]
    public let otherDeclStmts: [LilaStmt]
    public let moduleTree: LilaModuleTree
    public let symbolIndex: ProgramSymbolIndex
    public let canonicalAliasTargets: [String: String]
    public let stdlibCanonicalNames: Set<String>
    public let warnings: [LilaCompileWarning]
    public let declStrictness: [String: LilaStrictnessLevel]
    public let declAllowedWarnings: [String: LilaAllowedWarnings]
    public let entryStrictness: LilaStrictnessLevel
    public let comptimeBlockStrictness: [Int: LilaStrictnessLevel]
    /// Content-derived identity of the stdlib snapshot used to resolve this program.
    public var stdlibSnapshotID: String = ""
    let deferredResolutionContexts: [Int: DeferredResolutionContext]
    let nextDeferredContextID: Int
    let deferredOpenTracker: LilaModuleSystem.OpenUsageTracker?

    public init(
        moduleConstStmts: [LilaStmt],
        entryGlobalStmts: [LilaStmt],
        otherDeclStmts: [LilaStmt],
        moduleTree: LilaModuleTree,
        symbolIndex: ProgramSymbolIndex? = nil,
        canonicalAliasTargets: [String: String],
        stdlibCanonicalNames: Set<String> = [],
        warnings: [LilaCompileWarning] = [],
        declStrictness: [String: LilaStrictnessLevel] = [:],
        declAllowedWarnings: [String: LilaAllowedWarnings] = [:],
        entryStrictness: LilaStrictnessLevel = .easy,
        comptimeBlockStrictness: [Int: LilaStrictnessLevel] = [:]
    ) {
        self.moduleConstStmts = moduleConstStmts
        self.entryGlobalStmts = entryGlobalStmts
        self.otherDeclStmts = otherDeclStmts
        self.moduleTree = moduleTree
        self.symbolIndex = symbolIndex ?? ProgramSymbolIndex(tree: moduleTree)
        self.canonicalAliasTargets = canonicalAliasTargets
        self.stdlibCanonicalNames = stdlibCanonicalNames
        self.warnings = warnings
        self.declStrictness = declStrictness
        self.declAllowedWarnings = declAllowedWarnings
        self.entryStrictness = entryStrictness
        self.comptimeBlockStrictness = comptimeBlockStrictness
        self.deferredResolutionContexts = [:]
        self.nextDeferredContextID = 1
        self.deferredOpenTracker = nil
    }

    init(
        moduleConstStmts: [LilaStmt],
        entryGlobalStmts: [LilaStmt],
        otherDeclStmts: [LilaStmt],
        moduleTree: LilaModuleTree,
        symbolIndex: ProgramSymbolIndex? = nil,
        canonicalAliasTargets: [String: String],
        stdlibCanonicalNames: Set<String> = [],
        warnings: [LilaCompileWarning] = [],
        declStrictness: [String: LilaStrictnessLevel] = [:],
        declAllowedWarnings: [String: LilaAllowedWarnings] = [:],
        entryStrictness: LilaStrictnessLevel = .easy,
        comptimeBlockStrictness: [Int: LilaStrictnessLevel] = [:],
        deferredResolutionContexts: [Int: DeferredResolutionContext],
        nextDeferredContextID: Int,
        deferredOpenTracker: LilaModuleSystem.OpenUsageTracker?
    ) {
        self.moduleConstStmts = moduleConstStmts
        self.entryGlobalStmts = entryGlobalStmts
        self.otherDeclStmts = otherDeclStmts
        self.moduleTree = moduleTree
        self.symbolIndex = symbolIndex ?? ProgramSymbolIndex(tree: moduleTree)
        self.canonicalAliasTargets = canonicalAliasTargets
        self.stdlibCanonicalNames = stdlibCanonicalNames
        self.warnings = warnings
        self.declStrictness = declStrictness
        self.declAllowedWarnings = declAllowedWarnings
        self.entryStrictness = entryStrictness
        self.comptimeBlockStrictness = comptimeBlockStrictness
        self.deferredResolutionContexts = deferredResolutionContexts
        self.nextDeferredContextID = nextDeferredContextID
        self.deferredOpenTracker = deferredOpenTracker
    }
}

