// ModuleTreeAndTokenDTOs.swift
//
// Module-tree, open-directive, visibility, deferred resolution, and lexer token DTOs.

import Foundation

// MARK: - DTO Records

struct LilaCacheRawOpenDirectiveDTO: Codable, Equatable, Hashable, Sendable {
    let isPublic: Bool
    let path: [String]
    let kind: LilaCacheLilaOpenKindDTO
    let allowedWarnings: UInt32
}

indirect enum LilaCacheResolvedOpenTargetDTO: Codable, Equatable, Hashable, Sendable {
    case declaration(LilaCacheModuleDeclEntryDTO)
    case module(Int)
}

struct LilaCacheOpenOriginTagDTO: Codable, Equatable, Hashable, Sendable {
    let scopeID: Int
    let directiveIndex: Int
    let itemIndex: Int?
}

struct LilaCacheLilaOpenScopeDTO: Codable, Equatable, Hashable, Sendable {
    let id: Int
    let moduleID: Int
    let parent: Int?
    let fileID: Int?
    let strictness: LilaCacheLilaStrictnessLevelDTO
    let allowedWarnings: UInt32
    let rawOpens: [LilaCacheRawOpenDirectiveDTO]
    let bindings: LilaCacheOpenBindingsDTO<LilaCacheOpenOriginTagDTO>
    let declaredNames: Set<String>
    let inlineChildModules: [String: Int]
}

indirect enum LilaCacheModuleDeclKindDTO: Codable, Equatable, Hashable, Sendable {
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

struct LilaCacheModuleDeclEntryDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let canonicalName: String
    let kind: LilaCacheModuleDeclKindDTO
    let visibility: LilaCacheLilaVisibilityDTO
    let ownerModule: Int
    let fileID: Int?
    let unionVariantNames: [String]
    let hasDocComment: Bool
    let allowedWarnings: UInt32
}

struct LilaCacheLilaModuleNodeDTO: Codable, Equatable, Hashable, Sendable {
    let id: Int
    let name: String
    let path: [String]
    let canonicalPrefix: String
    let visibility: LilaCacheLilaVisibilityDTO
    let parent: Int?
    let isEntry: Bool
    let ownerFileID: Int?
    let isStdlib: Bool
    let hasInlineDeclaration: Bool
    let hasFileLevelContribution: Bool
    let hasDocComment: Bool
    let strictness: LilaCacheLilaStrictnessLevelDTO?
    let allowedWarnings: UInt32
    let childModules: [String: Int]
    let fileprivateChildModules: [Int: [String: Int]]
    let declarations: [String: LilaCacheModuleDeclEntryDTO]
    let fileprivateDeclarations: [Int: [String: LilaCacheModuleDeclEntryDTO]]
    let reexportedDecls: [String: LilaCacheModuleDeclEntryDTO]
    let reexportedModules: [String: Int]
    let childDeclOrder: [LilaCacheModuleBodyItemDTO]
}

indirect enum LilaCacheModuleBodyItemDTO: Codable, Equatable, Hashable, Sendable {
    case statement(LilaCacheLilaStmtDTO, openScopeID: Int)
    case submodule(Int)
}

struct LilaCacheDeclVisibilityInfoDTO: Codable, Equatable, Hashable, Sendable {
    let ownerModule: Int
    let visibility: LilaCacheLilaVisibilityDTO
    let sourceName: String
    let fileID: Int?
}

struct LilaCacheResolvedOpenDirectiveDTO: Codable, Equatable, Hashable, Sendable {
    let scopeIdx: Int
    let directiveIndex: Int
    let directive: LilaCacheRawOpenDirectiveDTO
    let targetID: Int
}

struct LilaCacheLilaModuleTreeDTO: Codable, Equatable, Hashable, Sendable {
    let nodes: [LilaCacheLilaModuleNodeDTO]
    let openScopes: [LilaCacheLilaOpenScopeDTO]
    let entryModuleID: Int?
    let entryOpenScopeID: Int?
    let preludeModuleID: Int?
    let nextFileID: Int
    let declVisibilityMap: [String: LilaCacheDeclVisibilityInfoDTO]
    let declSpans: [String: LilaCacheSourceSpanDTO]
    let fileSources: [String: String]
    let fileTokens: [String: [LilaCacheLilaTokenDTO]]
    let syntaxNodesByStatementSpan: [LilaCacheSourceSpanDTO: [LilaCacheSyntaxSpanNodeDTO]]
    let buildWarnings: [LilaCacheLilaCompileWarningDTO]
    let resolvedOpenDirectives: [LilaCacheResolvedOpenDirectiveDTO]?
}

struct LilaCacheDeferredResolutionContextDTO: Codable, Equatable, Hashable, Sendable {
    let moduleID: Int
    let openScopeID: Int?
    let activeTypeParams: Set<String>
    let activeAssocNames: Set<String>
    let strictness: LilaCacheLilaStrictnessLevelDTO
    let allowedWarnings: UInt32
    let lookupScopes: [LilaCacheLilaModuleSystemLocalScopeDTO]
    let inTopLevelComptimeBlock: Bool
}

struct LilaCacheLilaModuleSystemLocalScopeDTO: Codable, Equatable, Hashable, Sendable {
    let valueLocals: Set<String>
    let typeLocals: Set<String>
    let bindings: LilaCacheOpenBindingsDTO<Int>
    let whereDecls: [String: LilaCacheModuleDeclEntryDTO]
    let patternCandidateLocals: [String: [String]]
}

indirect enum LilaCacheLilaTokenKindDTO: Codable, Equatable, Hashable, Sendable {
    case keyword(String)
    case identifier(String)
    case intLiteral(String)
    case floatLiteral(String)
    case stringLiteral(String)
    case interpolatedString(String)
    case docComment(String)
    case operatorSymbol(String)
    case lParen
    case rParen
    case lBrace
    case rBrace
    case lBracket
    case rBracket
    case comma
    case colon
    case semicolon
    case dot
    case at
    case question
    case newline
    case eof
}

struct LilaCacheLilaTokenDTO: Codable, Equatable, Hashable, Sendable {
    let kind: LilaCacheLilaTokenKindDTO
    let lexeme: String
    let span: LilaCacheSourceSpanDTO
    let hadLeadingSpace: Bool
}

// MARK: - Mapping Codecs

extension RawOpenDirective {
    func toCacheDTO() -> LilaCacheRawOpenDirectiveDTO {
        LilaCacheRawOpenDirectiveDTO(
            isPublic: self.isPublic,
            path: self.path,
            kind: (self.kind).toCacheDTO(),
            allowedWarnings: self.allowedWarnings.rawValue
        )
    }
}

extension LilaCacheRawOpenDirectiveDTO {
    func toModel() -> RawOpenDirective {
        RawOpenDirective(
            isPublic: self.isPublic,
            path: self.path,
            kind: (self.kind).toModel(),
            allowedWarnings: LilaAllowedWarnings(rawValue: self.allowedWarnings)
        )
    }
}

extension ResolvedOpenTarget {
    func toCacheDTO() -> LilaCacheResolvedOpenTargetDTO {
        switch self {
        case .declaration(let __p0):
            return .declaration((__p0).toCacheDTO())
        case .module(let __p0):
            return .module(__p0)
        }
    }
}

extension LilaCacheResolvedOpenTargetDTO {
    func toModel() -> ResolvedOpenTarget {
        switch self {
        case .declaration(let __p0):
            return .declaration((__p0).toModel())
        case .module(let __p0):
            return .module(__p0)
        }
    }
}

extension OpenOriginTag {
    func toCacheDTO() -> LilaCacheOpenOriginTagDTO {
        LilaCacheOpenOriginTagDTO(
            scopeID: self.scopeID,
            directiveIndex: self.directiveIndex,
            itemIndex: self.itemIndex
        )
    }
}

extension LilaCacheOpenOriginTagDTO {
    func toModel() -> OpenOriginTag {
        OpenOriginTag(
            scopeID: self.scopeID,
            directiveIndex: self.directiveIndex,
            itemIndex: self.itemIndex
        )
    }
}

extension LilaOpenScope {
    func toCacheDTO() -> LilaCacheLilaOpenScopeDTO {
        LilaCacheLilaOpenScopeDTO(
            id: self.id,
            moduleID: self.moduleID,
            parent: self.parent,
            fileID: self.fileID,
            strictness: (self.strictness).toCacheDTO(),
            allowedWarnings: self.allowedWarnings.rawValue,
            rawOpens: (self.rawOpens).map { __v391 in (__v391).toCacheDTO() },
            bindings: (self.bindings).toCacheDTO { __v392 in (__v392).toCacheDTO() },
            declaredNames: self.declaredNames,
            inlineChildModules: self.inlineChildModules
        )
    }
}

extension LilaCacheLilaOpenScopeDTO {
    func toModel() -> LilaOpenScope {
        LilaOpenScope(
            id: self.id,
            moduleID: self.moduleID,
            parent: self.parent,
            fileID: self.fileID,
            strictness: (self.strictness).toModel(),
            allowedWarnings: LilaAllowedWarnings(rawValue: self.allowedWarnings),
            rawOpens: (self.rawOpens).map { __v393 in (__v393).toModel() },
            bindings: OpenBindings<OpenOriginTag>.fromCacheDTO(self.bindings) { __v394 in (__v394).toModel() },
            declaredNames: self.declaredNames,
            inlineChildModules: self.inlineChildModules
        )
    }
}

extension ModuleDeclKind {
    func toCacheDTO() -> LilaCacheModuleDeclKindDTO {
        switch self {
        case .funcDecl:
            return .funcDecl
        case .letDecl:
            return .letDecl
        case .varDecl:
            return .varDecl
        case .structDecl:
            return .structDecl
        case .unionDecl:
            return .unionDecl
        case .objectDecl:
            return .objectDecl
        case .newtypeDecl:
            return .newtypeDecl
        case .aliasDecl:
            return .aliasDecl
        case .typespecDecl:
            return .typespecDecl
        }
    }
}

extension LilaCacheModuleDeclKindDTO {
    func toModel() -> ModuleDeclKind {
        switch self {
        case .funcDecl:
            return .funcDecl
        case .letDecl:
            return .letDecl
        case .varDecl:
            return .varDecl
        case .structDecl:
            return .structDecl
        case .unionDecl:
            return .unionDecl
        case .objectDecl:
            return .objectDecl
        case .newtypeDecl:
            return .newtypeDecl
        case .aliasDecl:
            return .aliasDecl
        case .typespecDecl:
            return .typespecDecl
        }
    }
}

extension ModuleDeclEntry {
    func toCacheDTO() -> LilaCacheModuleDeclEntryDTO {
        LilaCacheModuleDeclEntryDTO(
            name: self.name,
            canonicalName: self.canonicalName,
            kind: (self.kind).toCacheDTO(),
            visibility: (self.visibility).toCacheDTO(),
            ownerModule: self.ownerModule,
            fileID: self.fileID,
            unionVariantNames: self.unionVariantNames,
            hasDocComment: self.hasDocComment,
            allowedWarnings: self.allowedWarnings.rawValue
        )
    }
}

extension LilaCacheModuleDeclEntryDTO {
    func toModel() -> ModuleDeclEntry {
        ModuleDeclEntry(
            name: self.name,
            canonicalName: self.canonicalName,
            kind: (self.kind).toModel(),
            visibility: (self.visibility).toModel(),
            ownerModule: self.ownerModule,
            fileID: self.fileID,
            unionVariantNames: self.unionVariantNames,
            hasDocComment: self.hasDocComment,
            allowedWarnings: LilaAllowedWarnings(rawValue: self.allowedWarnings)
        )
    }
}

extension LilaModuleNode {
    func toCacheDTO() -> LilaCacheLilaModuleNodeDTO {
        LilaCacheLilaModuleNodeDTO(
            id: self.id,
            name: self.name,
            path: self.path,
            canonicalPrefix: self.canonicalPrefix,
            visibility: (self.visibility).toCacheDTO(),
            parent: self.parent,
            isEntry: self.isEntry,
            ownerFileID: self.ownerFileID,
            isStdlib: self.isStdlib,
            hasInlineDeclaration: self.hasInlineDeclaration,
            hasFileLevelContribution: self.hasFileLevelContribution,
            hasDocComment: self.hasDocComment,
            strictness: (self.strictness).map { __v395 in (__v395).toCacheDTO() },
            allowedWarnings: self.allowedWarnings.rawValue,
            childModules: self.childModules,
            fileprivateChildModules: self.fileprivateChildModules,
            declarations: Dictionary(uniqueKeysWithValues: (self.declarations).map { (__v396, __v397) in (__v396, (__v397).toCacheDTO()) }),
            fileprivateDeclarations: Dictionary(uniqueKeysWithValues: (self.fileprivateDeclarations).map { (__v398, __v399) in (__v398, Dictionary(uniqueKeysWithValues: (__v399).map { (__v400, __v401) in (__v400, (__v401).toCacheDTO()) })) }),
            reexportedDecls: Dictionary(uniqueKeysWithValues: (self.reexportedDecls).map { (__v402, __v403) in (__v402, (__v403).toCacheDTO()) }),
            reexportedModules: self.reexportedModules,
            childDeclOrder: (self.childDeclOrder).map { __v404 in (__v404).toCacheDTO() }
        )
    }
}

extension LilaCacheLilaModuleNodeDTO {
    func toModel() -> LilaModuleNode {
        LilaModuleNode(
            id: self.id,
            name: self.name,
            path: self.path,
            canonicalPrefix: self.canonicalPrefix,
            visibility: (self.visibility).toModel(),
            parent: self.parent,
            isEntry: self.isEntry,
            ownerFileID: self.ownerFileID,
            isStdlib: self.isStdlib,
            hasInlineDeclaration: self.hasInlineDeclaration,
            hasFileLevelContribution: self.hasFileLevelContribution,
            hasDocComment: self.hasDocComment,
            strictness: (self.strictness).map { __v405 in (__v405).toModel() },
            allowedWarnings: LilaAllowedWarnings(rawValue: self.allowedWarnings),
            childModules: self.childModules,
            fileprivateChildModules: self.fileprivateChildModules,
            declarations: Dictionary(uniqueKeysWithValues: (self.declarations).map { (__v406, __v407) in (__v406, (__v407).toModel()) }),
            fileprivateDeclarations: Dictionary(uniqueKeysWithValues: (self.fileprivateDeclarations).map { (__v408, __v409) in (__v408, Dictionary(uniqueKeysWithValues: (__v409).map { (__v410, __v411) in (__v410, (__v411).toModel()) })) }),
            reexportedDecls: Dictionary(uniqueKeysWithValues: (self.reexportedDecls).map { (__v412, __v413) in (__v412, (__v413).toModel()) }),
            reexportedModules: self.reexportedModules,
            childDeclOrder: (self.childDeclOrder).map { __v414 in (__v414).toModel() }
        )
    }
}

extension ModuleBodyItem {
    func toCacheDTO() -> LilaCacheModuleBodyItemDTO {
        switch self {
        case .statement(let __p0, openScopeID: let __p1):
            return .statement((__p0).toCacheDTO(), openScopeID: __p1)
        case .submodule(let __p0):
            return .submodule(__p0)
        }
    }
}

extension LilaCacheModuleBodyItemDTO {
    func toModel() -> ModuleBodyItem {
        switch self {
        case .statement(let __p0, openScopeID: let __p1):
            return .statement((__p0).toModel(), openScopeID: __p1)
        case .submodule(let __p0):
            return .submodule(__p0)
        }
    }
}

extension DeclVisibilityInfo {
    func toCacheDTO() -> LilaCacheDeclVisibilityInfoDTO {
        LilaCacheDeclVisibilityInfoDTO(
            ownerModule: self.ownerModule,
            visibility: (self.visibility).toCacheDTO(),
            sourceName: self.sourceName,
            fileID: self.fileID
        )
    }
}

extension LilaCacheDeclVisibilityInfoDTO {
    func toModel() -> DeclVisibilityInfo {
        DeclVisibilityInfo(
            ownerModule: self.ownerModule,
            visibility: (self.visibility).toModel(),
            sourceName: self.sourceName,
            fileID: self.fileID
        )
    }
}

extension LilaModuleTree {
    func toCacheDTO() -> LilaCacheLilaModuleTreeDTO {
        LilaCacheLilaModuleTreeDTO(
            nodes: (self.nodes).map { __v415 in (__v415).toCacheDTO() },
            openScopes: (self.openScopes).map { __v416 in (__v416).toCacheDTO() },
            entryModuleID: self.entryModuleID,
            entryOpenScopeID: self.entryOpenScopeID,
            preludeModuleID: self.preludeModuleID,
            nextFileID: self.nextFileID,
            declVisibilityMap: Dictionary(uniqueKeysWithValues: (self.declVisibilityMap.dictionary).map { (__v417, __v418) in (__v417, (__v418).toCacheDTO()) }),
            declSpans: Dictionary(uniqueKeysWithValues: (self.declSpans.dictionary).map { (__v419, __v420) in (__v419, (__v420).toCacheDTO()) }),
            fileSources: self.fileSources.dictionary,
            fileTokens: Dictionary(uniqueKeysWithValues: (self.fileTokens.dictionary).map { (__v421, __v422) in (__v421, (__v422).map { __v423 in (__v423).toCacheDTO() }) }),
            syntaxNodesByStatementSpan: Dictionary(uniqueKeysWithValues: (self.syntaxNodesByStatementSpan.dictionary).map { (__v424, __v425) in ((__v424).toCacheDTO(), (__v425).map { __v426 in (__v426).toCacheDTO() }) }),
            buildWarnings: (self.buildWarnings).map { __v427 in (__v427).toCacheDTO() },
            resolvedOpenDirectives: self.resolvedOpenDirectives?.map { $0.toCacheDTO() }
        )
    }
}

extension ResolvedOpenDirective {
    func toCacheDTO() -> LilaCacheResolvedOpenDirectiveDTO {
        LilaCacheResolvedOpenDirectiveDTO(
            scopeIdx: scopeIdx,
            directiveIndex: directiveIndex,
            directive: directive.toCacheDTO(),
            targetID: targetID
        )
    }
}

extension LilaCacheResolvedOpenDirectiveDTO {
    func toModel() -> ResolvedOpenDirective {
        ResolvedOpenDirective(
            scopeIdx: scopeIdx,
            directiveIndex: directiveIndex,
            directive: directive.toModel(),
            targetID: targetID
        )
    }
}

extension LilaCacheLilaModuleTreeDTO {
    func toModel() -> LilaModuleTree {
        var result = LilaModuleTree()
        result.nodes = (self.nodes).map { __v428 in (__v428).toModel() }
        result.openScopes = (self.openScopes).map { __v429 in (__v429).toModel() }
        result.entryModuleID = self.entryModuleID
        result.entryOpenScopeID = self.entryOpenScopeID
        result.preludeModuleID = self.preludeModuleID
        result.nextFileID = self.nextFileID
        result.declVisibilityMap = LilaOverlayDictionary(Dictionary(uniqueKeysWithValues: (self.declVisibilityMap).map { (__v430, __v431) in (__v430, (__v431).toModel()) }))
        result.declSpans = LilaOverlayDictionary(Dictionary(uniqueKeysWithValues: (self.declSpans).map { (__v432, __v433) in (__v432, (__v433).toModel()) }))
        result.fileSources = LilaOverlayDictionary(self.fileSources)
        result.fileTokens = LilaOverlayDictionary(Dictionary(uniqueKeysWithValues: (self.fileTokens).map { (__v434, __v435) in (__v434, (__v435).map { __v436 in (__v436).toModel() }) }))
        result.syntaxNodesByStatementSpan = LilaOverlayDictionary(Dictionary(uniqueKeysWithValues: (self.syntaxNodesByStatementSpan).map { (__v437, __v438) in ((__v437).toModel(), (__v438).map { __v439 in (__v439).toModel() }) }))
        result.buildWarnings = (self.buildWarnings).map { __v440 in (__v440).toModel() }
        result.resolvedOpenDirectives = self.resolvedOpenDirectives?.map { $0.toModel() }
        return result
    }
}

extension DeferredResolutionContext {
    func toCacheDTO() -> LilaCacheDeferredResolutionContextDTO {
        LilaCacheDeferredResolutionContextDTO(
            moduleID: self.moduleID,
            openScopeID: self.openScopeID,
            activeTypeParams: self.activeTypeParams,
            activeAssocNames: self.activeAssocNames,
            strictness: (self.strictness).toCacheDTO(),
            allowedWarnings: self.allowedWarnings.rawValue,
            lookupScopes: (self.lookupScopes).map { __v441 in (__v441).toCacheDTO() },
            inTopLevelComptimeBlock: self.inTopLevelComptimeBlock
        )
    }
}

extension LilaCacheDeferredResolutionContextDTO {
    func toModel() -> DeferredResolutionContext {
        DeferredResolutionContext(
            moduleID: self.moduleID,
            openScopeID: self.openScopeID,
            activeTypeParams: self.activeTypeParams,
            activeAssocNames: self.activeAssocNames,
            strictness: (self.strictness).toModel(),
            allowedWarnings: LilaAllowedWarnings(rawValue: self.allowedWarnings),
            lookupScopes: (self.lookupScopes).map { __v442 in (__v442).toModel() },
            inTopLevelComptimeBlock: self.inTopLevelComptimeBlock
        )
    }
}

extension LilaModuleSystem.LocalScope {
    func toCacheDTO() -> LilaCacheLilaModuleSystemLocalScopeDTO {
        LilaCacheLilaModuleSystemLocalScopeDTO(
            valueLocals: self.valueLocals,
            typeLocals: self.typeLocals,
            bindings: (self.bindings).toCacheDTO { __v443 in __v443 },
            whereDecls: Dictionary(uniqueKeysWithValues: (self.whereDecls).map { (__v444, __v445) in (__v444, (__v445).toCacheDTO()) }),
            patternCandidateLocals: self.patternCandidateLocals
        )
    }
}

extension LilaCacheLilaModuleSystemLocalScopeDTO {
    func toModel() -> LilaModuleSystem.LocalScope {
        LilaModuleSystem.LocalScope(
            valueLocals: self.valueLocals,
            typeLocals: self.typeLocals,
            bindings: OpenBindings<Int>.fromCacheDTO(self.bindings) { __v446 in __v446 },
            whereDecls: Dictionary(uniqueKeysWithValues: (self.whereDecls).map { (__v447, __v448) in (__v447, (__v448).toModel()) }),
            patternCandidateLocals: self.patternCandidateLocals
        )
    }
}

extension LilaTokenKind {
    func toCacheDTO() -> LilaCacheLilaTokenKindDTO {
        switch self {
        case .keyword(let __p0):
            return .keyword(__p0)
        case .identifier(let __p0):
            return .identifier(__p0)
        case .intLiteral(let __p0):
            return .intLiteral(__p0)
        case .floatLiteral(let __p0):
            return .floatLiteral(__p0)
        case .stringLiteral(let __p0):
            return .stringLiteral(__p0)
        case .interpolatedString(let __p0):
            return .interpolatedString(__p0)
        case .docComment(let __p0):
            return .docComment(__p0)
        case .operatorSymbol(let __p0):
            return .operatorSymbol(__p0)
        case .lParen:
            return .lParen
        case .rParen:
            return .rParen
        case .lBrace:
            return .lBrace
        case .rBrace:
            return .rBrace
        case .lBracket:
            return .lBracket
        case .rBracket:
            return .rBracket
        case .comma:
            return .comma
        case .colon:
            return .colon
        case .semicolon:
            return .semicolon
        case .dot:
            return .dot
        case .at:
            return .at
        case .question:
            return .question
        case .newline:
            return .newline
        case .eof:
            return .eof
        }
    }
}

extension LilaCacheLilaTokenKindDTO {
    func toModel() -> LilaTokenKind {
        switch self {
        case .keyword(let __p0):
            return .keyword(__p0)
        case .identifier(let __p0):
            return .identifier(__p0)
        case .intLiteral(let __p0):
            return .intLiteral(__p0)
        case .floatLiteral(let __p0):
            return .floatLiteral(__p0)
        case .stringLiteral(let __p0):
            return .stringLiteral(__p0)
        case .interpolatedString(let __p0):
            return .interpolatedString(__p0)
        case .docComment(let __p0):
            return .docComment(__p0)
        case .operatorSymbol(let __p0):
            return .operatorSymbol(__p0)
        case .lParen:
            return .lParen
        case .rParen:
            return .rParen
        case .lBrace:
            return .lBrace
        case .rBrace:
            return .rBrace
        case .lBracket:
            return .lBracket
        case .rBracket:
            return .rBracket
        case .comma:
            return .comma
        case .colon:
            return .colon
        case .semicolon:
            return .semicolon
        case .dot:
            return .dot
        case .at:
            return .at
        case .question:
            return .question
        case .newline:
            return .newline
        case .eof:
            return .eof
        }
    }
}

extension LilaToken {
    func toCacheDTO() -> LilaCacheLilaTokenDTO {
        LilaCacheLilaTokenDTO(
            kind: (self.kind).toCacheDTO(),
            lexeme: self.lexeme,
            span: (self.span).toCacheDTO(),
            hadLeadingSpace: self.hadLeadingSpace
        )
    }
}

extension LilaCacheLilaTokenDTO {
    func toModel() -> LilaToken {
        LilaToken(
            kind: (self.kind).toModel(),
            lexeme: self.lexeme,
            span: (self.span).toModel(),
            hadLeadingSpace: self.hadLeadingSpace
        )
    }
}
