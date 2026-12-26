// LilaCacheDTOs.swift
//
// Dedicated, explicitly versioned on-disk cache DTOs and exhaustive mapping
// codecs to/from compiler model types. Compiler AST/type/IR/module-tree models
// intentionally do not conform to Codable: the persisted wire format below is
// independent of model field order and layout, and adding/reordering a model
// field or enum case requires an explicit update here.
//
// The DTO schema version is validated by the disk-cache envelope
// (`LilaDiskCacheEnvelope.dtoVersion`) together with the disk format and cache
// schema versions; mismatched or corrupt entries are treated as misses.

import Foundation

enum LilaCacheDTOFormat {
    /// Bump whenever any DTO record changes its persisted shape.
    static let version = 3
}

/// Versioned DTO wrapper for cached C source artifacts.
struct LilaCacheCArtifactDTO: Codable, Equatable, Hashable, Sendable {
    let source: String
}

// MARK: - OpenBindings (generic tag support)

struct LilaCacheOpenBindingsDTO<Tag: Codable & Hashable & Sendable>: Codable, Equatable, Hashable, Sendable {
    var openedAll: [Int]
    var openedItems: [String: [LilaCacheResolvedOpenTargetDTO]]
    var openedUnionVariants: [String: [String]]
    var moduleAliases: [String: [Int]]
    var openedAllTags: [Int: [Tag]]
    var openedItemTags: [String: [Tag]]
    var openedUnionVariantTags: [String: [Tag]]
    var moduleAliasTags: [String: [Tag]]
}

extension OpenBindings {
    func toCacheDTO<TagDTO: Codable & Hashable & Sendable>(
        _ convertTag: (Tag) -> TagDTO
    ) -> LilaCacheOpenBindingsDTO<TagDTO> {
        LilaCacheOpenBindingsDTO(
            openedAll: openedAll,
            openedItems: openedItems.mapValues { $0.map { $0.toCacheDTO() } },
            openedUnionVariants: openedUnionVariants,
            moduleAliases: moduleAliases,
            openedAllTags: openedAllTags.mapValues { $0.map(convertTag) },
            openedItemTags: openedItemTags.mapValues { $0.map(convertTag) },
            openedUnionVariantTags: openedUnionVariantTags.mapValues { $0.map(convertTag) },
            moduleAliasTags: moduleAliasTags.mapValues { $0.map(convertTag) }
        )
    }

    static func fromCacheDTO<TagDTO: Codable & Hashable & Sendable>(
        _ dto: LilaCacheOpenBindingsDTO<TagDTO>,
        _ convertTag: (TagDTO) -> Tag
    ) -> OpenBindings<Tag> {
        var result = OpenBindings<Tag>()
        result.openedAll = dto.openedAll
        result.openedItems = dto.openedItems.mapValues { $0.map { $0.toModel() } }
        result.openedUnionVariants = dto.openedUnionVariants
        result.moduleAliases = dto.moduleAliases
        result.openedAllTags = dto.openedAllTags.mapValues { $0.map(convertTag) }
        result.openedItemTags = dto.openedItemTags.mapValues { $0.map(convertTag) }
        result.openedUnionVariantTags = dto.openedUnionVariantTags.mapValues { $0.map(convertTag) }
        result.moduleAliasTags = dto.moduleAliasTags.mapValues { $0.map(convertTag) }
        return result
    }
}

// MARK: - DTO Records

indirect enum LilaCacheSyntaxSpanKindDTO: Codable, Equatable, Hashable, Sendable {
    case expression
    case statement
    case type
    case typeName
    case typeArgument
    case typeUse
    case parameter
    case parameterName
    case callArgument
    case field
    case fieldName
    case declarationHeader
    case declarationName
    case aliasTarget
    case modulePath
    case typeParameterName
}

struct LilaCacheSyntaxSpanNodeDTO: Codable, Equatable, Hashable, Sendable {
    let span: LilaCacheSourceSpanDTO
    let signature: String
    let isStatement: Bool
    let kind: LilaCacheSyntaxSpanKindDTO
    let children: [LilaCacheSyntaxSpanNodeDTO]
}

indirect enum LilaCacheIRPointerKindDTO: Codable, Equatable, Hashable, Sendable {
    case single(isMutable: Bool)
    case multiple(isMutable: Bool)
    case sync(isMutable: Bool)
    case local(isMutable: Bool)
}

indirect enum LilaCacheIRVisibilityDTO: Codable, Equatable, Hashable, Sendable {
    case `public`
    case `private`
    case `fileprivate`
    case `isolated`
}

indirect enum LilaCacheIRReflectTypeDTO: Codable, Equatable, Hashable, Sendable {
    case fieldInfo
    case variantInfo
    case paramInfo
    case typeInfo
}

indirect enum LilaCacheIREffectDTO: Codable, Equatable, Hashable, Sendable {
    case outside
    case io
    case ioConsole
    case ioFileSystem
    case ioNetwork
    case environment
    case time
    case random
    case concurrency
    case channels
    case channelsSend
    case channelsRecv
    case threads
    case sync
    case syncRead
    case syncWrite
    case blocking
    case globals
    case globalsRead
    case globalsWrite
}

struct LilaCacheIREffectSetDTO: Codable, Equatable, Hashable, Sendable {
    let rawValue: UInt16
}

struct LilaCacheIRLifetimeSourceDTO: Codable, Equatable, Hashable, Sendable {
    let isMutable: Bool
    let isCopy: Bool
    let isImmortal: Bool
    let paramName: String
}

struct LilaCacheIRAnnotationsDTO: Codable, Equatable, Hashable, Sendable {
    let sideEffects: LilaCacheIREffectSetDTO?
    let rawSideEffectTokens: [LilaCacheIREffectDTO]?
    let forbiddenSideEffectTokens: [LilaCacheIREffectDTO]?
    let duplicateTierTokens: [String]
    let lifetime: [LilaCacheIRLifetimeSourceDTO]?
    let rawNames: [String]
}

indirect enum LilaCacheIRUnaryOpDTO: Codable, Equatable, Hashable, Sendable {
    case negate
    case not
    case bitNot
}

indirect enum LilaCacheIRBinaryOpDTO: Codable, Equatable, Hashable, Sendable {
    case add
    case subtract
    case multiply
    case divide
    case intDivide
    case intModulo
    case concat
    case equal
    case notEqual
    case lessThan
    case lessThanOrEqual
    case greaterThan
    case greaterThanOrEqual
    case logicalAnd
    case logicalOr
    case logicalXor
    case bitAnd
    case bitOr
    case bitXor
    case shl
    case shr
}

indirect enum LilaCacheIRConstValueDTO: Codable, Equatable, Hashable, Sendable {
    case int(Int64)
    case bool(Bool)
    case string(String)
    case function(String)
}

indirect enum LilaCacheIRTypeDescriptorDTO: Codable, Equatable, Hashable, Sendable {
    case int8
    case int16
    case int32
    case int64
    case uint8
    case uint16
    case uint32
    case uint64
    case float32
    case float64
    case string
    case bool
    case void
    case selfType
    case custom(String)
    case generic(name: String, args: [LilaCacheIRTypeDescriptorDTO])
    case buffer(LilaCacheIRTypeDescriptorDTO)
    case channelHandle(LilaCacheIRTypeDescriptorDTO)
    case pipeControlHandle
    case pendingHandle
    case pointer(LilaCacheIRPointerKindDTO, LilaCacheIRTypeDescriptorDTO)
    case associated(base: LilaCacheIRTypeDescriptorDTO, member: String)
    case tuple([LilaCacheIRTypeDescriptorDTO])
    case function(params: [LilaCacheIRTypeDescriptorDTO], returnType: LilaCacheIRTypeDescriptorDTO, effects: LilaCacheIREffectSetDTO)
    case invocation(returnType: LilaCacheIRTypeDescriptorDTO, effects: LilaCacheIREffectSetDTO)
    case threadHandle(returnType: LilaCacheIRTypeDescriptorDTO)
    case constant(LilaCacheIRConstValueDTO)
    case reflectDescriptor(LilaCacheIRReflectTypeDTO)
    case localComposite(LilaCacheIRTypeDescriptorDTO)
    case inferred
}

struct LilaCacheIRCaptureSignatureDTO: Codable, Equatable, Hashable, Sendable {
    let index: Int
    let name: String
    let type: LilaCacheIRTypeDTO
    let isOwnedMove: Bool
}

struct LilaCacheIRFunctionSignatureDTO: Codable, Equatable, Hashable, Sendable {
    let params: [LilaCacheIRTypeDTO]
    let returnType: LilaCacheIRTypeDTO
    let effects: LilaCacheIREffectSetDTO
    let captures: [LilaCacheIRCaptureSignatureDTO]
}

struct LilaCacheIRInvocationArgDescriptorDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheIRTypeDescriptorDTO
    let access: String
    let isMutable: Bool
    let isTransferred: Bool
}

struct LilaCacheIRInvocationDescriptorDTO: Codable, Equatable, Hashable, Sendable {
    let targetCanonicalName: String
    let targetDisplayName: String
    let args: [LilaCacheIRInvocationArgDescriptorDTO]
    let returnType: LilaCacheIRTypeDescriptorDTO
    let annotations: LilaCacheIRAnnotationsDTO
    let effectiveEffects: LilaCacheIREffectSetDTO
    let containsLocalAccess: Bool
}

indirect enum LilaCacheLilaArgMarkerDTO: Codable, Equatable, Hashable, Sendable {
    case none
    case mut
    case take
}

indirect enum LilaCacheLilaCallArgOriginDTO: Codable, Equatable, Hashable, Sendable {
    case source
    case defaultArg
    case typespecResolved
}

struct LilaCacheLilaCallArgDTO: Codable, Equatable, Hashable, Sendable {
    let label: String?
    let marker: LilaCacheLilaArgMarkerDTO
    let expr: LilaCacheLilaExprDTO
    let origin: LilaCacheLilaCallArgOriginDTO
}

struct LilaCacheLilaParamDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheLilaTypeDTO
    let isTake: Bool
    let isComptime: Bool
    let isMutable: Bool
    let defaultValue: LilaCacheLilaExprDTO?
}

struct LilaCacheLilaMovedArgInfoDTO: Codable, Equatable, Hashable, Sendable {
    let index: Int
    let varName: String
}

struct LilaCacheLilaStructFieldDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheLilaTypeDTO
}

struct LilaCacheLilaUnionVariantDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let fields: [LilaCacheLilaStructFieldDTO]
}

indirect enum LilaCacheLilaPatternDTO: Codable, Equatable, Hashable, Sendable {
    case wildcard
    case identifier(String)
    case binding(String)
    case mutableBinding(String)
    case intLiteral(Int64)
    case boolLiteral(Bool)
    case stringLiteral(String)
    case variant(typeName: String?, name: String, subpatterns: [LilaCacheLilaPatternDTO])
    case tuple([LilaCacheLilaPatternDTO])
}

struct LilaCacheLilaMatchArmDTO: Codable, Equatable, Hashable, Sendable {
    let pattern: LilaCacheLilaPatternDTO
    let guardExpr: LilaCacheLilaExprDTO?
    let body: [LilaCacheLilaStmtDTO]
    let borrowedBindings: [String: LilaCacheLilaTypeDTO]
}

indirect enum LilaCacheLilaVisibilityDTO: Codable, Equatable, Hashable, Sendable {
    case `public`
    case `private`
    case `fileprivate`
    case isolated
}

struct LilaCacheLilaObjectFieldDTO: Codable, Equatable, Hashable, Sendable {
    let visibility: LilaCacheLilaVisibilityDTO
    let isMutable: Bool
    let name: String
    let type: LilaCacheLilaTypeDTO
    let defaultValue: LilaCacheLilaExprDTO?
    let docComment: String?
}

struct LilaCacheLilaObjectInitDTO: Codable, Equatable, Hashable, Sendable {
    let annotations: LilaCacheLilaAnnotationsDTO
    let visibility: LilaCacheLilaVisibilityDTO
    let params: [LilaCacheLilaParamDTO]
    let body: [LilaCacheLilaStmtDTO]
    let whereDecls: [LilaCacheLilaStmtDTO]
    let docComment: String?
}

struct LilaCacheLilaObjectDeinitDTO: Codable, Equatable, Hashable, Sendable {
    let annotations: LilaCacheLilaAnnotationsDTO
    let body: [LilaCacheLilaStmtDTO]
    let whereDecls: [LilaCacheLilaStmtDTO]
}

struct LilaCacheLilaObjectMethodDTO: Codable, Equatable, Hashable, Sendable {
    let annotations: LilaCacheLilaAnnotationsDTO
    let visibility: LilaCacheLilaVisibilityDTO
    let isMutating: Bool
    let name: String
    let params: [LilaCacheLilaParamDTO]
    let returnType: LilaCacheLilaTypeDTO
    let isSingleExprBody: Bool
    let body: [LilaCacheLilaStmtDTO]
    let whereDecls: [LilaCacheLilaStmtDTO]
    let docComment: String?
}

struct LilaCacheLilaTypespecRefDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let typeArgs: [LilaCacheLilaTypeDTO]
}

indirect enum LilaCacheLilaTypespecMemberDTO: Codable, Equatable, Hashable, Sendable {
    case method(annotations: LilaCacheLilaAnnotationsDTO, isMutating: Bool, name: String, params: [LilaCacheLilaParamDTO], returnType: LilaCacheLilaTypeDTO)
    case field(isMutable: Bool, name: String, type: LilaCacheLilaTypeDTO)
    case operatorReq(annotations: LilaCacheLilaAnnotationsDTO, op: LilaCacheLilaOperatorSymbolDTO, params: [LilaCacheLilaParamDTO], returnType: LilaCacheLilaTypeDTO)
    case associatedType(name: String, constraint: LilaCacheLilaTypespecExprDTO?)
}

indirect enum LilaCacheLilaTypespecExprDTO: Codable, Equatable, Hashable, Sendable {
    case named(name: String, typeArgs: [LilaCacheLilaTypeDTO])
    case behavioral(members: [LilaCacheLilaTypespecMemberDTO])
    case intersection(LilaCacheLilaTypespecExprDTO, LilaCacheLilaTypespecExprDTO)
    case union(LilaCacheLilaTypespecExprDTO, LilaCacheLilaTypespecExprDTO)
}

indirect enum LilaCacheLilaGenericParamKindDTO: Codable, Equatable, Hashable, Sendable {
    case type
    case comptimeValue(LilaCacheLilaTypeDTO)
    case comptimeFunction(LilaCacheLilaTypeDTO)
}

struct LilaCacheLilaTypeParamDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let constraint: LilaCacheLilaTypespecExprDTO?
    let kind: LilaCacheLilaGenericParamKindDTO
    let allowsLocal: Bool
}

struct LilaCacheLilaAssociatedTypeBindingDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheLilaTypeDTO
}

struct LilaCacheLilaOperatorDeclDTO: Codable, Equatable, Hashable, Sendable {
    let annotations: LilaCacheLilaAnnotationsDTO
    let visibility: LilaCacheLilaVisibilityDTO
    let op: LilaCacheLilaOperatorSymbolDTO
    let params: [LilaCacheLilaParamDTO]
    let returnType: LilaCacheLilaTypeDTO
    let isSingleExprBody: Bool
    let body: [LilaCacheLilaStmtDTO]
    let whereDecls: [LilaCacheLilaStmtDTO]
    let docComment: String?
}

struct LilaCacheLilaFieldInitDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let expr: LilaCacheLilaExprDTO
}

indirect enum LilaCacheLilaCaptureSpecDTO: Codable, Equatable, Hashable, Sendable {
    case copyPath([String])
    case moveVar(String)
    case aliasPath(alias: String, path: [String])
}

struct LilaCacheLilaLoweredCaptureDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheLilaTypeDTO
    let initExpr: LilaCacheLilaExprDTO
    let isOwnedMove: Bool
}

struct LilaCacheLilaOpenItemDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let alias: String?
}

indirect enum LilaCacheLilaOpenKindDTO: Codable, Equatable, Hashable, Sendable {
    case all
    case moduleAlias(String)
    case selective([LilaCacheLilaOpenItemDTO])
}

indirect enum LilaCacheLilaForEachModeDTO: Codable, Equatable, Hashable, Sendable {
    case value
    case mutableValue
    case localBorrow
    case localMutBorrow
}

indirect enum LilaCacheLilaExprDTO: Codable, Equatable, Hashable, Sendable {
    case intLiteral(String)
    case floatLiteral(String)
    case int8(Int8)
    case int16(Int16)
    case int32(Int32)
    case int64(Int64)
    case uint8(UInt8)
    case uint16(UInt16)
    case uint32(UInt32)
    case uint64(UInt64)
    case float32(Float)
    case float64(Double)
    case numericConvert(target: LilaCacheLilaTypeDTO, expr: LilaCacheLilaExprDTO)
    case string(String)
    case boolean(Bool)
    case variable(String)
    case selfRef
    case unary(op: LilaCacheLilaUnaryOpDTO, expr: LilaCacheLilaExprDTO)
    case binary(op: LilaCacheLilaBinaryOpDTO, lhs: LilaCacheLilaExprDTO, rhs: LilaCacheLilaExprDTO)
    case call(name: String, args: [LilaCacheLilaCallArgDTO])
    case genericCall(name: String, typeArgs: [LilaCacheLilaTypeDTO], args: [LilaCacheLilaCallArgDTO])
    case memberAccess(target: LilaCacheLilaExprDTO, member: String)
    case methodCall(target: LilaCacheLilaExprDTO, method: String, args: [LilaCacheLilaCallArgDTO])
    case callValue(callee: LilaCacheLilaExprDTO, args: [LilaCacheLilaCallArgDTO])
    case functionRef(String)
    case qualifiedVariant(typeName: String, typeArgs: [LilaCacheLilaTypeDTO], variant: String, args: [LilaCacheLilaCallArgDTO]?)
    case variantCandidates(unionNames: [String], variant: String, args: [LilaCacheLilaCallArgDTO]?)
    case constructUnion(typeName: String, variant: String, args: [LilaCacheLilaCallArgDTO])
    case tupleLiteral([LilaCacheLilaExprDTO])
    case arrayLiteral([LilaCacheLilaExprDTO])
    case unopenedArrayLiteral([LilaCacheLilaExprDTO])
    case subscriptAccess(target: LilaCacheLilaExprDTO, index: LilaCacheLilaExprDTO)
    case rangeExpr(start: LilaCacheLilaExprDTO, end: LilaCacheLilaExprDTO, isInclusive: Bool)
    case rangeSlice(target: LilaCacheLilaExprDTO, start: LilaCacheLilaExprDTO?, end: LilaCacheLilaExprDTO?, isInclusive: Bool)
    case intrinsicCall(name: String, typeArgs: [LilaCacheLilaTypeDTO], args: [LilaCacheLilaExprDTO])
    case constructBuffer(elements: [LilaCacheLilaExprDTO], capacity: Int)
    case constructObjectDirect(typeName: String, fields: [LilaCacheLilaFieldInitDTO])
    case comptimeExpr(LilaCacheLilaExprDTO)
    case compileError(LilaCacheLilaExprDTO)
    case reflectCall(method: String, targetType: LilaCacheLilaTypeDTO?, args: [LilaCacheLilaExprDTO])
    case take(LilaCacheLilaExprDTO)
    case mutBorrow(LilaCacheLilaExprDTO)
    case allocPointer(kind: LilaCacheLilaPointerKindDTO, value: LilaCacheLilaExprDTO)
    case convertPointer(kind: LilaCacheLilaPointerKindDTO, expr: LilaCacheLilaExprDTO)
    case invocation(LilaCacheLilaExprDTO)
    case createInvocation(functionName: String, args: [LilaCacheLilaExprDTO], movedVars: [LilaCacheLilaMovedArgInfoDTO], defaultArgIndices: [Int])
    case tryExpr(LilaCacheLilaExprDTO, targetResultType: String?)
    case closureExpr(annotations: LilaCacheLilaAnnotationsDTO, captures: [LilaCacheLilaCaptureSpecDTO], params: [LilaCacheLilaParamDTO], returnType: LilaCacheLilaTypeDTO?, isSingleExprBody: Bool, body: [LilaCacheLilaStmtDTO])
    case loweredClosure(name: String, annotations: LilaCacheLilaAnnotationsDTO, captures: [LilaCacheLilaLoweredCaptureDTO], params: [LilaCacheLilaParamDTO], returnType: LilaCacheLilaTypeDTO, body: [LilaCacheLilaStmtDTO])
    case optionalTake(target: LilaCacheLilaExprDTO, unionType: LilaCacheLilaTypeDTO)
}

struct LilaCacheComptimeIfBranchDTO: Codable, Equatable, Hashable, Sendable {
    let condition: LilaCacheLilaExprDTO
    let body: [LilaCacheLilaStmtDTO]
    let conditionSpan: LilaCacheSourceSpanDTO?
}

struct LilaCacheWherePrefixRewriteDTO: Codable, Equatable, Hashable, Sendable {
    let from: String
    let to: String
}

struct LilaCacheComptimeIfPayloadDTO: Codable, Equatable, Hashable, Sendable {
    let branches: [LilaCacheComptimeIfBranchDTO]
    let elseBranch: [LilaCacheLilaStmtDTO]?
    let stmtSpan: LilaCacheSourceSpanDTO?
    let resolutionContextID: Int?
    let typeSubstitutions: [String: LilaCacheLilaTypeDTO]
    let selfTypeSubstitution: LilaCacheLilaTypeDTO?
    let wherePrefixRewrites: [LilaCacheWherePrefixRewriteDTO]
    let localNominalMonoPrefix: String?
}

struct LilaCacheComptimeMatchPayloadDTO: Codable, Equatable, Hashable, Sendable {
    let subject: LilaCacheLilaExprDTO
    let arms: [LilaCacheLilaMatchArmDTO]
    let stmtSpan: LilaCacheSourceSpanDTO?
    let subjectSpan: LilaCacheSourceSpanDTO?
    let armPatternSpans: [LilaCacheSourceSpanDTO?]
    let armGuardSpans: [LilaCacheSourceSpanDTO?]
    let resolutionContextID: Int?
    let typeSubstitutions: [String: LilaCacheLilaTypeDTO]
    let selfTypeSubstitution: LilaCacheLilaTypeDTO?
    let wherePrefixRewrites: [LilaCacheWherePrefixRewriteDTO]
    let localNominalMonoPrefix: String?
}

indirect enum LilaCacheLilaStmtDTO: Codable, Equatable, Hashable, Sendable {
    case strictnessDirective(LilaCacheLilaStrictnessLevelDTO)
    case documented(doc: String, stmt: LilaCacheLilaStmtDTO)
    case moduleHeader(visibility: LilaCacheLilaVisibilityDTO?, path: [String])
    case moduleDecl(visibility: LilaCacheLilaVisibilityDTO, path: [String], body: [LilaCacheLilaStmtDTO], strictness: LilaCacheLilaStrictnessLevelDTO?)
    case openDecl(isPublic: Bool, path: [String], kind: LilaCacheLilaOpenKindDTO)
    case letDecl(visibility: LilaCacheLilaVisibilityDTO, name: String, type: LilaCacheLilaTypeDTO?, value: LilaCacheLilaExprDTO)
    case letDestructure(visibility: LilaCacheLilaVisibilityDTO, pattern: LilaCacheLilaPatternDTO, type: LilaCacheLilaTypeDTO?, value: LilaCacheLilaExprDTO)
    case varDecl(name: String, type: LilaCacheLilaTypeDTO?, value: LilaCacheLilaExprDTO)
    case assignment(name: String, value: LilaCacheLilaExprDTO)
    case memberAssignment(target: LilaCacheLilaExprDTO, member: String, value: LilaCacheLilaExprDTO)
    case subscriptAssignment(target: LilaCacheLilaExprDTO, index: LilaCacheLilaExprDTO, value: LilaCacheLilaExprDTO)
    case ifElse(cond: LilaCacheLilaExprDTO, thenBranch: [LilaCacheLilaStmtDTO], elseBranch: [LilaCacheLilaStmtDTO]?, isElseIf: Bool)
    case whileLoop(cond: LilaCacheLilaExprDTO, body: [LilaCacheLilaStmtDTO])
    case forLoop(varName: String, start: LilaCacheLilaExprDTO, end: LilaCacheLilaExprDTO, body: [LilaCacheLilaStmtDTO])
    case forRangeLoop(varName: String, start: LilaCacheLilaExprDTO, end: LilaCacheLilaExprDTO, isInclusive: Bool, body: [LilaCacheLilaStmtDTO])
    case forEachLoop(varName: String, mode: LilaCacheLilaForEachModeDTO, collection: LilaCacheLilaExprDTO, body: [LilaCacheLilaStmtDTO])
    case forEachPatternLoop(pattern: LilaCacheLilaPatternDTO, mode: LilaCacheLilaForEachModeDTO, collection: LilaCacheLilaExprDTO, body: [LilaCacheLilaStmtDTO])
    case breakStmt
    case continueStmt
    case funcDecl(visibility: LilaCacheLilaVisibilityDTO, annotations: LilaCacheLilaAnnotationsDTO, isComptime: Bool, name: String, typeParams: [LilaCacheLilaTypeParamDTO], params: [LilaCacheLilaParamDTO], returnType: LilaCacheLilaTypeDTO, isSingleExprBody: Bool, body: [LilaCacheLilaStmtDTO], whereDecls: [LilaCacheLilaStmtDTO])
    case returnStmt(LilaCacheLilaExprDTO?)
    case block([LilaCacheLilaStmtDTO])
    case structDecl(visibility: LilaCacheLilaVisibilityDTO, isLocal: Bool, name: String, typeParams: [LilaCacheLilaTypeParamDTO], conformances: [LilaCacheLilaTypespecRefDTO], fields: [LilaCacheLilaStructFieldDTO], deinitBody: [LilaCacheLilaStmtDTO]?)
    case unionDecl(visibility: LilaCacheLilaVisibilityDTO, annotations: LilaCacheLilaAnnotationsDTO, name: String, typeParams: [LilaCacheLilaTypeParamDTO], conformances: [LilaCacheLilaTypespecRefDTO], variants: [LilaCacheLilaUnionVariantDTO], associatedTypes: [LilaCacheLilaAssociatedTypeBindingDTO], methods: [LilaCacheLilaObjectMethodDTO], operators: [LilaCacheLilaOperatorDeclDTO])
    case matchStmt(subject: LilaCacheLilaExprDTO, arms: [LilaCacheLilaMatchArmDTO])
    case objectDecl(visibility: LilaCacheLilaVisibilityDTO, annotations: LilaCacheLilaAnnotationsDTO, isSynchronized: Bool, isIsolated: Bool, isLocal: Bool, name: String, typeParams: [LilaCacheLilaTypeParamDTO], conformances: [LilaCacheLilaTypespecRefDTO], associatedTypes: [LilaCacheLilaAssociatedTypeBindingDTO], fields: [LilaCacheLilaObjectFieldDTO], initializer: LilaCacheLilaObjectInitDTO?, deinitDecl: LilaCacheLilaObjectDeinitDTO?, methods: [LilaCacheLilaObjectMethodDTO], operators: [LilaCacheLilaOperatorDeclDTO], whereDecls: [LilaCacheLilaStmtDTO])
    case newtypeDecl(visibility: LilaCacheLilaVisibilityDTO, name: String, underlyingType: LilaCacheLilaTypeDTO, conformances: [LilaCacheLilaTypespecRefDTO])
    case aliasDecl(visibility: LilaCacheLilaVisibilityDTO, name: String, target: String)
    case aliasTypeDecl(visibility: LilaCacheLilaVisibilityDTO, name: String, targetType: LilaCacheLilaTypeDTO)
    case genericAliasDecl(visibility: LilaCacheLilaVisibilityDTO, name: String, typeParams: [LilaCacheLilaTypeParamDTO], targetType: LilaCacheLilaTypeDTO)
    case typespecDecl(visibility: LilaCacheLilaVisibilityDTO, name: String, isSealed: Bool, typeParams: [LilaCacheLilaTypeParamDTO], permittedTypes: [String]?, body: LilaCacheLilaTypespecExprDTO?)
    case comptimeBlock([LilaCacheLilaStmtDTO])
    case comptimeIf(LilaCacheComptimeIfPayloadDTO)
    case comptimeMatch(LilaCacheComptimeMatchPayloadDTO)
    case closureDecl(annotations: LilaCacheLilaAnnotationsDTO, name: String, captures: [LilaCacheLilaCaptureSpecDTO], params: [LilaCacheLilaParamDTO], returnType: LilaCacheLilaTypeDTO?, isSingleExprBody: Bool, body: [LilaCacheLilaStmtDTO], whereDecls: [LilaCacheLilaStmtDTO])
    case stmtWithWhere(stmt: LilaCacheLilaStmtDTO, whereDecls: [LilaCacheLilaStmtDTO])
    case expr(LilaCacheLilaExprDTO)
}

indirect enum LilaCacheLilaUnaryOpDTO: Codable, Equatable, Hashable, Sendable {
    case negate
    case not
    case bitNot
}

indirect enum LilaCacheLilaBinaryOpDTO: Codable, Equatable, Hashable, Sendable {
    case add
    case subtract
    case multiply
    case divide
    case intDivide
    case intModulo
    case concat
    case equal
    case notEqual
    case lessThan
    case lessThanOrEqual
    case greaterThan
    case greaterThanOrEqual
    case logicalAnd
    case logicalOr
    case logicalXor
    case bitAnd
    case bitOr
    case bitXor
    case shl
    case shr
}

indirect enum LilaCacheLilaOperatorSymbolDTO: Codable, Equatable, Hashable, Sendable {
    case add
    case subtract
    case multiply
    case divide
    case intDivide
    case intModulo
    case concat
    case equal
    case notEqual
    case lessThan
    case lessThanOrEqual
    case greaterThan
    case greaterThanOrEqual
    case not
    case bitAnd
    case bitOr
    case bitXor
    case bitNot
    case shl
    case shr
}

indirect enum LilaCacheLilaEffectDTO: Codable, Equatable, Hashable, Sendable {
    case outside
    case io
    case ioConsole
    case ioFileSystem
    case ioNetwork
    case environment
    case time
    case random
    case concurrency
    case channels
    case channelsSend
    case channelsRecv
    case threads
    case sync
    case syncRead
    case syncWrite
    case blocking
    case globals
    case globalsRead
    case globalsWrite
}

struct LilaCacheLilaEffectSetDTO: Codable, Equatable, Hashable, Sendable {
    let rawValue: UInt16
}

struct LilaCacheLilaLifetimeSourceDTO: Codable, Equatable, Hashable, Sendable {
    let isMutable: Bool
    let isCopy: Bool
    let isImmortal: Bool
    let paramName: String
}

struct LilaCacheLilaAnnotationsDTO: Codable, Equatable, Hashable, Sendable {
    let sideEffects: LilaCacheLilaEffectSetDTO?
    let rawSideEffectTokens: [LilaCacheLilaEffectDTO]?
    let forbiddenSideEffectTokens: [LilaCacheLilaEffectDTO]?
    let duplicateTierTokens: [String]
    let lifetime: [LilaCacheLilaLifetimeSourceDTO]?
    let rawNames: [String]
}

indirect enum LilaCacheLilaStrictnessLevelDTO: Codable, Equatable, Hashable, Sendable {
    case easy
    case moderate
    case laborious
}

indirect enum LilaCacheLilaReflectTypeDTO: Codable, Equatable, Hashable, Sendable {
    case fieldInfo
    case variantInfo
    case paramInfo
    case typeInfo
}

indirect enum LilaCacheLilaPointerKindDTO: Codable, Equatable, Hashable, Sendable {
    case single(isMutable: Bool)
    case multiple(isMutable: Bool)
    case sync(isMutable: Bool)
    case local(isMutable: Bool)
}

indirect enum LilaCacheLilaTypeDTO: Codable, Equatable, Hashable, Sendable {
    case int8
    case int16
    case int32
    case int64
    case uint8
    case uint16
    case uint32
    case uint64
    case float32
    case float64
    case string
    case bool
    case void
    case selfType
    case custom(String)
    case generic(name: String, args: [LilaCacheLilaTypeDTO])
    case buffer(LilaCacheLilaTypeDTO)
    case channelHandle(LilaCacheLilaTypeDTO)
    case pipeControlHandle
    case pendingHandle
    case pointer(LilaCacheLilaPointerKindDTO, LilaCacheLilaTypeDTO)
    case associated(base: LilaCacheLilaTypeDTO, member: String)
    case tuple([LilaCacheLilaTypeDTO])
    case function(params: [LilaCacheLilaTypeDTO], returnType: LilaCacheLilaTypeDTO, effects: LilaCacheLilaEffectSetDTO)
    case invocation(returnType: LilaCacheLilaTypeDTO, effects: LilaCacheLilaEffectSetDTO)
    case threadHandle(returnType: LilaCacheLilaTypeDTO)
    case constant(LilaCacheLilaConstValueDTO)
    case reflectDescriptor(LilaCacheLilaReflectTypeDTO)
    case localComposite(LilaCacheLilaTypeDTO)
    case inferred
}

indirect enum LilaCacheLilaConstValueDTO: Codable, Equatable, Hashable, Sendable {
    case int(Int64)
    case bool(Bool)
    case string(String)
    case function(String)
}

struct LilaCacheSourceSpanDTO: Codable, Equatable, Hashable, Sendable {
    let file: String?
    let line: Int
    let column: Int
    let length: Int
    let endLine: Int
    let endColumn: Int
    let utf8Offset: Int
}

indirect enum LilaCacheIRTypeDTO: Codable, Equatable, Hashable, Sendable {
    case int8
    case int16
    case int32
    case int64
    case uint8
    case uint16
    case uint32
    case uint64
    case float32
    case float64
    case string
    case bool
    case void
    case structType(Int)
    case objectType(Int)
    case syncObjectType(Int)
    case unionType(Int)
    case buffer(LilaCacheIRTypeDTO)
    case channelHandle(LilaCacheIRTypeDTO)
    case pipeControlHandle
    case pendingHandle
    case pointer(LilaCacheIRPointerKindDTO, LilaCacheIRTypeDTO)
    case function(LilaCacheIRFunctionSignatureDTO)
    case invocation(LilaCacheIRFunctionSignatureDTO)
    case threadHandle(LilaCacheIRFunctionSignatureDTO)
    case reflectDescriptor(LilaCacheIRReflectTypeDTO)
    case invocationInfo
    case ref(LilaCacheIRTypeDTO)
    case captureCell(LilaCacheIRTypeDTO)
}

indirect enum LilaCacheIRStorageRepresentationDTO: Codable, Equatable, Hashable, Sendable {
    case value
    case heapBox
    case regionHeap
    case sharedHandle
    case bufferStorage
    case captureCell
    case closureEnv
    case stringValue
    case reference
}

indirect enum LilaCacheIRUnionTagEncodingDTO: Codable, Equatable, Hashable, Sendable {
    case uint32VariantIndex
}

indirect enum LilaCacheIRDestructorABIDTO: Codable, Equatable, Hashable, Sendable {
    case none
    case userDeinitThenFields
    case synthesizedUnionDrop
    case pointerBox
    case bufferElements
    case closureCaptures
    case captureCell
    case channelHandle
    case pipeControlHandle
    case pendingHandle
    case invocationPayload
    case threadHandle
    case valueRecord
}

struct LilaCacheIRDestructorRecordDTO: Codable, Equatable, Hashable, Sendable {
    let abi: LilaCacheIRDestructorABIDTO
    let deinitFunc: Int?
    let dropsFieldsAfterDeinit: Bool
}

struct LilaCacheIRDropRecordDTO: Codable, Equatable, Hashable, Sendable {
    let type: LilaCacheIRTypeDTO
    let needsDrop: Bool
    let destructor: LilaCacheIRDestructorRecordDTO
    let representation: LilaCacheIRStorageRepresentationDTO
    let bufferLayout: LilaCacheIRBufferLayoutDTO?
}

indirect enum LilaCacheIRStructSpecialKindDTO: Codable, Equatable, Hashable, Sendable {
    case range
    case closedRange
}

struct LilaCacheIRStructFieldRolesDTO: Codable, Equatable, Hashable, Sendable {
    let start: Int?
    let end: Int?
}

indirect enum LilaCacheIRObjectSpecialKindDTO: Codable, Equatable, Hashable, Sendable {
    case array
    case fixedArray
    case slice
    case mutSlice
    case stringSlice
    case channelEndpoint
}

struct LilaCacheIRObjectFieldRolesDTO: Codable, Equatable, Hashable, Sendable {
    let storage: Int?
    let length: Int?
    let capacity: Int?
    let buffer: Int?
    let offset: Int?
    let base: Int?
    let byteOffset: Int?
    let byteLength: Int?
    let handle: Int?
}

indirect enum LilaCacheIRUnionSpecialKindDTO: Codable, Equatable, Hashable, Sendable {
    case optional
    case result
    case fsError
    case channelSendResult
    case channelTrySendResult
    case channelRecvResult
    case channelTryRecvResult
    case reflectSideEffect
    case reflectPointerAccess
}

indirect enum LilaCacheIRFsErrorVariantRoleDTO: Codable, Equatable, Hashable, Sendable {
    case notFound
    case permissionDenied
    case alreadyExists
    case isDirectory
    case notDirectory
    case invalidUtf8
    case ioFailure
}

indirect enum LilaCacheIRReflectSideEffectVariantRoleDTO: Codable, Equatable, Hashable, Sendable {
    case pure
    case contained
    case effect(LilaCacheIREffectDTO)
    case unknown
}

struct LilaCacheIRUnionVariantRolesDTO: Codable, Equatable, Hashable, Sendable {
    let some: Int?
    let none: Int?
    let ok: Int?
    let err: Int?
    let sent: Int?
    let full: Int?
    let disconnected: Int?
    let value: Int?
    let empty: Int?
    let closed: Int?
    let pure: Int?
    let contained: Int?
    let single: Int?
    let multiple: Int?
    let sync: Int?
    let isolated: Int?
    let local: Int?
    let notAPointer: Int?
    let fsErrorRoles: [LilaCacheIRFsErrorVariantRoleDTO?]
    let reflectSideEffectRoles: [LilaCacheIRReflectSideEffectVariantRoleDTO]
    let channelElementType: LilaCacheIRTypeDescriptorDTO?
}

indirect enum LilaCacheIRBufferDropStrategyDTO: Codable, Equatable, Hashable, Sendable {
    case none
    case traverseElements
}

struct LilaCacheIRBufferLayoutDTO: Codable, Equatable, Hashable, Sendable {
    let elementType: LilaCacheIRTypeDTO
    let elementSize: Int
    let elementAlignment: Int
    let elementNeedsDrop: Bool
    let elementDestructor: LilaCacheIRDestructorRecordDTO
    let skipsUninitializedSlots: Bool
    let dropStrategy: LilaCacheIRBufferDropStrategyDTO
}

indirect enum LilaCacheIRBuiltinLayoutKindDTO: Codable, Equatable, Hashable, Sendable {
    case string
    case buffer
    case channelHandle
    case pipeControlHandle
    case pendingHandle
    case invocationPayload
    case closure
    case captureCell
    case invocation
    case threadHandle
    case ref
    case invocationInfo
}

struct LilaCacheIRBuiltinLayoutDTO: Codable, Equatable, Hashable, Sendable {
    let kind: LilaCacheIRBuiltinLayoutKindDTO
    let size: Int
    let alignment: Int
    let representation: LilaCacheIRStorageRepresentationDTO
    let needsDrop: Bool
    let destructorABI: LilaCacheIRDestructorABIDTO
}

struct LilaCacheIRStructFieldLayoutDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheIRTypeDescriptorDTO
    let irType: LilaCacheIRTypeDTO
    let offset: Int
    let size: Int
    let alignment: Int
}

struct LilaCacheIRStructLayoutDTO: Codable, Equatable, Hashable, Sendable {
    let id: Int
    let name: String
    let fields: [LilaCacheIRStructFieldLayoutDTO]
    let deinitFunc: Int?
    let needsDrop: Bool
    let isTuple: Bool
    let size: Int
    let alignment: Int
    let representation: LilaCacheIRStorageRepresentationDTO
    let destructor: LilaCacheIRDestructorRecordDTO
    let specialKind: LilaCacheIRStructSpecialKindDTO?
    let fieldRoles: LilaCacheIRStructFieldRolesDTO
}

struct LilaCacheIRObjectFieldLayoutDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheIRTypeDescriptorDTO
    let irType: LilaCacheIRTypeDTO
    let isMutable: Bool
    let visibility: LilaCacheIRVisibilityDTO
    let defaultFunc: Int?
    let offset: Int
    let size: Int
    let alignment: Int
}

struct LilaCacheIRMethodEntryDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let methodID: Int
    let funcID: Int
    let isMutating: Bool
    let visibility: LilaCacheIRVisibilityDTO
    let params: [LilaCacheIRParamDTO]
    let returnType: LilaCacheIRTypeDescriptorDTO
    let returnIRType: LilaCacheIRTypeDTO
}

struct LilaCacheIRObjectLayoutDTO: Codable, Equatable, Hashable, Sendable {
    let id: Int
    let name: String
    let isSynchronized: Bool
    let isIsolated: Bool
    let fields: [LilaCacheIRObjectFieldLayoutDTO]
    let initFunc: Int?
    let initVisibility: LilaCacheIRVisibilityDTO
    let initParams: [LilaCacheIRParamDTO]
    let deinitFunc: Int?
    let methods: [LilaCacheIRMethodEntryDTO]
    let needsDrop: Bool
    let size: Int
    let alignment: Int
    let representation: LilaCacheIRStorageRepresentationDTO
    let destructor: LilaCacheIRDestructorRecordDTO
    let specialKind: LilaCacheIRObjectSpecialKindDTO?
    let fieldRoles: LilaCacheIRObjectFieldRolesDTO
}

struct LilaCacheIRUnionVariantLayoutDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let fields: [LilaCacheIRStructFieldLayoutDTO]
    let payloadOffset: Int
    let payloadSize: Int
    let payloadAlignment: Int
}

struct LilaCacheIRUnionLayoutDTO: Codable, Equatable, Hashable, Sendable {
    let id: Int
    let name: String
    let variants: [LilaCacheIRUnionVariantLayoutDTO]
    let needsDrop: Bool
    let methods: [LilaCacheIRMethodEntryDTO]
    let deinitFunc: Int?
    let tagWidth: Int
    let tagEncoding: LilaCacheIRUnionTagEncodingDTO
    let payloadOffset: Int
    let size: Int
    let alignment: Int
    let representation: LilaCacheIRStorageRepresentationDTO
    let destructor: LilaCacheIRDestructorRecordDTO
    let specialKind: LilaCacheIRUnionSpecialKindDTO?
    let variantRoles: LilaCacheIRUnionVariantRolesDTO
}

struct LilaCacheIRGlobalDTO: Codable, Equatable, Hashable, Sendable {
    let id: Int
    let name: String
    let type: LilaCacheIRTypeDescriptorDTO
    let irType: LilaCacheIRTypeDTO
    let isMutable: Bool
    let initFunc: Int?
    let initGroupID: Int?
    let needsDrop: Bool
    let destructor: LilaCacheIRDestructorRecordDTO
    let hasMovedState: Bool
}

indirect enum LilaCacheIRConstDTO: Codable, Equatable, Hashable, Sendable {
    case int8(Int8)
    case int16(Int16)
    case int32(Int32)
    case int64(Int64)
    case uint8(UInt8)
    case uint16(UInt16)
    case uint32(UInt32)
    case uint64(UInt64)
    case float32(Float)
    case float64(Double)
    case string(String)
    case bool(Bool)
    case void
    case uninitialized
    case invocationInfo(LilaCacheIRInvocationDescriptorDTO)
}

indirect enum LilaCacheIRIntrinsicDTO: Codable, Equatable, Hashable, Sendable {
    case trap
    case bufAlloc
    case bufGet
    case bufSet
    case bufSetMut
    case bufClear
    case bufClearMut
    case bufLen
    case bufAt
    case bufAtMut
    case bufSwap
    case bufResize
    case bufTake
    case bufShiftRight
    case bufShiftLeft
    case bufMutDup
    case bufEmpty
    case formatValue
    case builtinCompare
    case builtinHash
    case executeInvocation
    case spawnUnchecked
    case joinThread
    case strLen
    case strByteLen
    case strCharAt
    case strSlice
    case strValidateUtf8Range
    case strByteSlice
    case strCodePointAt
    case strFromCodePoint
    case strIndexOf
    case strLastIndexOf
    case strToLower
    case strToUpper
    case strTrim
    case strTrimStart
    case strTrimEnd
    case floatToString
    case parseFloatValid
    case parseFloatValue
    case mathSqrt
    case mathCbrt
    case mathPow
    case mathSin
    case mathCos
    case mathTan
    case mathAsin
    case mathAcos
    case mathAtan
    case mathAtan2
    case mathHypot
    case mathExp
    case mathLn
    case mathLog10
    case mathLog2
    case mathFloor
    case mathCeil
    case mathRound
    case mathTrunc
    case mathFmod
    case mathIsNaN
    case mathIsInfinite
    case mathIsFinite
    case rngNext
    case rngMix
    case rngToUnitFloat
    case ioWrite
    case ioWriteLine
    case ioWriteErr
    case ioWriteErrLine
    case ioReadLine
    case ioFlush
    case debugPrintln
    case debugNoOp
    case fsReadText
    case fsWriteText
    case fsAppendText
    case fsExists
    case fsIsFile
    case fsIsDir
    case fsRemoveFile
    case fsRemoveDir
    case fsCreateDirAll
    case fsListDir
    case envGet
    case envSet
    case envUnset
    case envArgs
    case envCwd
    case envSetCwd
    case timeNowUnixNanos
    case timeMonotonicNanos
    case timeSleepMillis
    case randUInt64
    case channelOneShotCreate
    case channelBounded
    case channelRendezvous
    case channelMpscBounded
    case channelMpscRendezvous
    case channelMpmcBounded
    case channelMpmcRendezvous
    case channelOneShotSend
    case channelOneShotRecv
    case channelSend
    case channelTrySend
    case channelRecv
    case channelTryRecv
    case channelCloseSender
    case channelCloseReceiver
    case channelSenderIsClosed
    case channelReceiverIsClosed
    case channelMpscCloneSender
    case channelMpmcCloneSender
    case channelMpmcCloneReceiver
    case pipeControlCreate
    case pipeControlCancel
    case pipeControlIsCancelled
    case pipeControlThrowIfTrapped
    case pipeControlDrainAborted
    case pipeControlRegisterChannel
    case pipeControlAttachLastReceiverCancel
    case pipeRecvAbortable
    case pipeRecvAbortablePush
    case pipeSpawn
    case pipeCallSinkGuarded
    case pipeArrayTakeAt
    case pipeOptionalPush
    case parallelOffload
    case parallelRunInline
    case parallelWait
    case parallelHasTrap
    case parallelRethrow
    case parallelTakeResult
    case parallelPendingDrop
    case parallelWorkerCount
    case parallelArrayTakeAt
    case parallelScopedMapChunks
    case parallelScopedMapChunksWith
    case parallelScopedForEachChunkMut
    case parallelScopedForEachChunkMutWith
    case parallelScopedMap
    case parallelScopedMapWith
    case parallelScopedForEachMut
    case parallelScopedForEachMutWith
}

indirect enum LilaCacheIRParallelIntrinsicDTO: Codable, Equatable, Hashable, Sendable {
    case parallelOffload
    case parallelRunInline
    case parallelWait
    case parallelHasTrap
    case parallelRethrow
    case parallelTakeResult
    case parallelPendingDrop
    case parallelWorkerCount
    case parallelArrayTakeAt
    case parallelScopedMapChunks
    case parallelScopedMapChunksWith
    case parallelScopedForEachChunkMut
    case parallelScopedForEachChunkMutWith
    case parallelScopedMap
    case parallelScopedMapWith
    case parallelScopedForEachMut
    case parallelScopedForEachMutWith
}

indirect enum LilaCacheIRPipeIntrinsicDTO: Codable, Equatable, Hashable, Sendable {
    case pipeControlCreate
    case pipeControlCancel
    case pipeControlIsCancelled
    case pipeControlThrowIfTrapped
    case pipeControlDrainAborted
    case pipeControlRegisterChannel
    case pipeControlAttachLastReceiverCancel
    case pipeRecvAbortable
    case pipeRecvAbortablePush
    case pipeSpawn
    case pipeCallSinkGuarded
    case pipeArrayTakeAt
    case pipeOptionalPush
}

indirect enum LilaCacheIRChannelIntrinsicDTO: Codable, Equatable, Hashable, Sendable {
    case channelOneShotCreate
    case channelBounded
    case channelRendezvous
    case channelMpscBounded
    case channelMpscRendezvous
    case channelMpmcBounded
    case channelMpmcRendezvous
    case channelOneShotSend
    case channelOneShotRecv
    case channelSend
    case channelTrySend
    case channelRecv
    case channelTryRecv
    case channelCloseSender
    case channelCloseReceiver
    case channelSenderIsClosed
    case channelReceiverIsClosed
    case channelMpscCloneSender
    case channelMpmcCloneSender
    case channelMpmcCloneReceiver
}

indirect enum LilaCacheIRParamPassModeDTO: Codable, Equatable, Hashable, Sendable {
    case byValue
    case borrowReadOnly
    case borrowMutable
    case ownedTransfer
    case sharedPointer
}

struct LilaCacheIRParamDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheIRTypeDescriptorDTO
    let irType: LilaCacheIRTypeDTO
    let isTake: Bool
    let passMode: LilaCacheIRParamPassModeDTO
    let requiresReference: Bool
}

struct LilaCacheIRLocalDTO: Codable, Equatable, Hashable, Sendable {
    let reg: Int
    let name: String
    let type: LilaCacheIRTypeDTO
    let needsDrop: Bool
    let isMoveFlag: Bool
}

indirect enum LilaCacheIRInstDTO: Codable, Equatable, Hashable, Sendable {
    case loadConst(dst: Int, value: LilaCacheIRConstDTO)
    case copy(dst: Int, src: Int)
    case unary(dst: Int, op: LilaCacheIRUnaryOpDTO, src: Int)
    case binary(dst: Int, op: LilaCacheIRBinaryOpDTO, lhs: Int, rhs: Int)
    case numericConvert(dst: Int, target: LilaCacheIRTypeDTO, src: Int)
    case loadGlobal(dst: Int, globalID: Int)
    case storeGlobal(globalID: Int, src: Int)
    case takeGlobal(dst: Int, globalID: Int, name: String)
    case markGlobalMoved(globalID: Int, name: String)
    case allocCell(dst: Int, initial: Int)
    case loadCell(dst: Int, cell: Int)
    case storeCell(cell: Int, src: Int, dropOld: Bool)
    case makeClosure(dst: Int, funcID: Int, captures: [Int])
    case loadCapture(dst: Int, index: Int)
    case constructStruct(dst: Int, typeID: Int, fields: [Int])
    case constructObject(dst: Int, typeID: Int, fields: [Int])
    case constructSyncObject(dst: Int, typeID: Int, fields: [Int])
    case constructUnion(dst: Int, typeID: Int, variantIndex: Int, fields: [Int])
    case constructBuffer(dst: Int, elements: [Int], capacity: Int)
    case getField(dst: Int, target: Int, fieldIndex: Int)
    case getUnionTag(dst: Int, target: Int)
    case getUnionField(dst: Int, target: Int, fieldIndex: Int)
    case refLocal(dst: Int, target: Int)
    case refGlobal(dst: Int, globalID: Int)
    case refCell(dst: Int, cell: Int)
    case refPointer(dst: Int, ptr: Int)
    case refField(dst: Int, baseRef: Int, fieldIndex: Int, autoDerefPointer: Bool)
    case loadRef(dst: Int, ref: Int)
    case storeRef(ref: Int, src: Int, dropOld: Bool)
    case swapRef(dst: Int, ref: Int, src: Int)
    case makeLocalPtrFromRef(dst: Int, kind: LilaCacheIRPointerKindDTO, ref: Int)
    case allocPointer(dst: Int, kind: LilaCacheIRPointerKindDTO, src: Int)
    case convertPointer(dst: Int, kind: LilaCacheIRPointerKindDTO, src: Int)
    case derefPointer(dst: Int, ptr: Int)
    case initMoveFlag(flag: Int, isMoved: Bool)
    case markMoved(flag: Int)
    case markLive(flag: Int)
    case checkNotMoved(flag: Int, name: String)
    case dropValue(src: Int, drop: LilaCacheIRDropRecordDTO)
    case dropIfLive(src: Int, flag: Int, drop: LilaCacheIRDropRecordDTO)
    case pushDropGuard(reg: Int)
    case popDropGuard(count: Int)
    case pushRegion(obj: Int)
    case popRegion
    case callDirect(dst: Int, funcID: Int, args: [Int])
    case callIndirect(dst: Int, callee: Int, args: [Int])
    case lockMonitor(syncObj: Int)
    case unlockMonitor(syncObj: Int)
    case createInvocation(dst: Int, funcID: Int, captures: [Int], args: [Int])
    case intrinsic(dst: Int, op: LilaCacheIRIntrinsicDTO, typeArgs: [LilaCacheIRTypeDescriptorDTO], args: [Int])
    case compileError(msg: Int)
    case reflect(dst: Int, method: String, targetType: LilaCacheIRTypeDescriptorDTO?, args: [Int])
    case reflectMethod(dst: Int, target: Int, method: String, methodID: Int?, args: [Int])
}

struct LilaCacheIRSwitchCaseDTO: Codable, Equatable, Hashable, Sendable {
    let variantIndex: Int
    let block: Int
}

indirect enum LilaCacheIRTerminatorDTO: Codable, Equatable, Hashable, Sendable {
    case jump(Int)
    case branch(cond: Int, thenBlock: Int, elseBlock: Int)
    case switchTag(tag: Int, cases: [LilaCacheIRSwitchCaseDTO], defaultBlock: Int)
    case returnValue(Int?)
    case unreachable
}

struct LilaCacheIRMonitorUnwindSiteDTO: Codable, Equatable, Hashable, Sendable {
    let blockID: Int
    let instructionIndex: Int?
    let monitors: [Int]
}

struct LilaCacheIRMonitorUnwindContractDTO: Codable, Equatable, Hashable, Sendable {
    let policy: LilaCacheIRMonitorUnwindContractPolicyDTO
    let sites: [LilaCacheIRMonitorUnwindSiteDTO]
}

indirect enum LilaCacheIRMonitorUnwindContractPolicyDTO: Codable, Equatable, Hashable, Sendable {
    case none
    case unlockActiveLIFO
}

struct LilaCacheIRBasicBlockDTO: Codable, Equatable, Hashable, Sendable {
    let id: Int
    let label: String
    let instructions: [LilaCacheIRInstDTO]
    let terminator: LilaCacheIRTerminatorDTO
    let trapUnwindMonitors: [Int]
}

struct LilaCacheIRFunctionDTO: Codable, Equatable, Hashable, Sendable {
    let id: Int
    let name: String
    let displayName: String
    let params: [LilaCacheIRParamDTO]
    let returnType: LilaCacheIRTypeDescriptorDTO
    let returnIRType: LilaCacheIRTypeDTO
    let effects: LilaCacheIREffectSetDTO
    let annotations: LilaCacheIRAnnotationsDTO
    let captureCount: Int
    let captures: [LilaCacheIRCaptureSignatureDTO]
    let isSynchronizedMethod: Bool
    let isIsolatedObjectMethod: Bool
    let isComptimeOnly: Bool
    let paramRegs: [Int]
    let locals: [LilaCacheIRLocalDTO]
    let blocks: [LilaCacheIRBasicBlockDTO]
    let monitorUnwind: LilaCacheIRMonitorUnwindContractDTO
}

struct LilaCacheIRLayoutTableDTO: Codable, Equatable, Hashable, Sendable {
    let structs: [LilaCacheIRStructLayoutDTO]
    let objects: [LilaCacheIRObjectLayoutDTO]
    let unions: [LilaCacheIRUnionLayoutDTO]
    let globals: [LilaCacheIRGlobalDTO]
    let globalInitOrder: [Int]
    let builtinLayouts: [LilaCacheIRBuiltinLayoutDTO]
    let bufferLayouts: [LilaCacheIRBufferLayoutDTO]
    let structIDByName: [String: Int]
    let objectIDByName: [String: Int]
    let unionIDByName: [String: Int]
    let globalIDByName: [String: Int]
}

struct LilaCacheIRFunctionSourceSpansDTO: Codable, Equatable, Hashable, Sendable {
    let instructionSpans: [[LilaCacheSourceSpanDTO?]]
    let terminatorSpans: [LilaCacheSourceSpanDTO?]
}

struct LilaCacheIRModuleDTO: Codable, Equatable, Hashable, Sendable {
    let layouts: LilaCacheIRLayoutTableDTO
    let functions: [LilaCacheIRFunctionDTO]
    let mainFuncID: Int?
    let funcIDByName: [String: Int]
    let functionSourceSpans: [Int: LilaCacheIRFunctionSourceSpansDTO]
}

struct LilaCacheRawOpenDirectiveDTO: Codable, Equatable, Hashable, Sendable {
    let isPublic: Bool
    let path: [String]
    let kind: LilaCacheLilaOpenKindDTO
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

struct LilaCacheLilaTypeCheckerAccessPathDTO: Codable, Equatable, Hashable, Sendable {
    let rootScopeDepth: Int
    let rootName: String
    let fields: [String]
}

indirect enum LilaCacheLilaTypeCheckerBorrowLockModeDTO: Codable, Equatable, Hashable, Sendable {
    case read
    case exclusive
}

struct LilaCacheLilaTypeCheckerProvenanceRootDTO: Codable, Equatable, Hashable, Sendable {
    let path: LilaCacheLilaTypeCheckerAccessPathDTO
    let mode: LilaCacheLilaTypeCheckerBorrowLockModeDTO
    let originatesFromOwnedOrDirectSource: Bool
}

struct LilaCacheLilaTypeCheckerTwoComponentProvenanceDTO: Codable, Equatable, Hashable, Sendable {
    let inherited: [LilaCacheLilaTypeCheckerProvenanceRootDTO]
    let cursorLocks: [LilaCacheLilaTypeCheckerProvenanceRootDTO]
}

struct LilaCacheLilaTypeCheckerUnannotatedWhereHelperUsageDTO: Codable, Equatable, Hashable, Sendable {
    let usedEffects: LilaCacheLilaEffectSetDTO
    let violatesPurity: Bool
    let invokedEffectAgnosticRequirement: Bool
}

struct LilaCacheLilaTypeCheckerTopLevelLetComptimeInfoDTO: Codable, Equatable, Hashable, Sendable {
    let isComptimeEvaluable: Bool
    let disallowedEffects: LilaCacheLilaEffectSetDTO
    let loweredDecl: LilaCacheLilaStmtDTO?
}

struct LilaCacheLilaTypeCheckerTemplateStrictnessAggregateDTO: Codable, Equatable, Hashable, Sendable {
    let displayName: String
    let annotations: LilaCacheLilaAnnotationsDTO
    let level: LilaCacheLilaStrictnessLevelDTO
    let isSingleExprBody: Bool
    let isExempt: Bool
    let paramNames: [String]
    let readParams: Set<String>
    let mutatedParams: Set<String>
    let isMutatingMethod: Bool
    let objectName: String?
    let requiresMutatingViaTypespec: Bool
    let didMutateSelf: Bool
    let usedEffects: LilaCacheLilaEffectSetDTO
    let violatesPurity: Bool
    let invokedEffectAgnosticRequirement: Bool
    let specializationCount: Int
}

struct LilaCacheLilaCompileWarningDTO: Codable, Equatable, Hashable, Sendable {
    let message: String
    let span: LilaCacheSourceSpanDTO?
}

struct LilaCacheOperatorKeyDTO: Codable, Equatable, Hashable, Sendable {
    let op: LilaCacheLilaOperatorSymbolDTO
    let arity: Int
}

struct LilaCacheIsolationOriginDTO: Codable, Equatable, Hashable, Sendable {
    let objectName: String
    let fieldName: String
    let pathDescription: String
}

struct LilaCacheInvocationArgDescriptorDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheLilaTypeDTO
    let access: String
    let isMutable: Bool
    let isTransferred: Bool
}

struct LilaCacheInvocationDescriptorDTO: Codable, Equatable, Hashable, Sendable {
    let targetCanonicalName: String
    let targetDisplayName: String
    let args: [LilaCacheInvocationArgDescriptorDTO]
    let returnType: LilaCacheLilaTypeDTO
    let annotations: LilaCacheLilaAnnotationsDTO
    let effectiveEffects: LilaCacheLilaEffectSetDTO
    let containsLocalAccess: Bool
}

indirect enum LilaCacheInvocationOriginDTO: Codable, Equatable, Hashable, Sendable {
    case unique(LilaCacheInvocationDescriptorDTO)
    case unknown(reason: String)
}

struct LilaCacheCheckedVarBindingDTO: Codable, Equatable, Hashable, Sendable {
    let type: LilaCacheLilaTypeDTO
    let isMutable: Bool
    let localOrigin: LilaCacheLilaTypeCheckerAccessPathDTO?
    let localProvenance: LilaCacheLilaTypeCheckerTwoComponentProvenanceDTO
    let isolationOrigin: LilaCacheIsolationOriginDTO?
    let invocationOrigin: LilaCacheInvocationOriginDTO?
    let containsLocalAccess: Bool
    let derivedThroughLink: Bool
    let isAbstractComptimeInvocation: Bool
    let isTakeParam: Bool
    let isWhereComptimeConst: Bool
    let comptimeMatchConstExpr: LilaCacheLilaExprDTO?
    let comptimeMatchReflectType: LilaCacheLilaTypeDTO?
    let comptimeMatchVMValueID: Int?
}

struct LilaCacheCheckedFunctionSigDTO: Codable, Equatable, Hashable, Sendable {
    let annotations: LilaCacheLilaAnnotationsDTO
    let isComptime: Bool
    let canonicalName: String
    let callGraphID: String
    let typeParams: [LilaCacheLilaTypeParamDTO]
    let params: [LilaCacheLilaParamDTO]
    let returnType: LilaCacheLilaTypeDTO
    let isSingleExprBody: Bool
    let isUnannotatedWhereHelper: Bool
    let rawBody: [LilaCacheLilaStmtDTO]?
    let rawWhereDecls: [LilaCacheLilaStmtDTO]?
    let comptimeBody: [LilaCacheLilaStmtDTO]?
    let definingScopeDepth: Int
}

struct LilaCacheCheckedStructDefDTO: Codable, Equatable, Hashable, Sendable {
    let isLocal: Bool
    let name: String
    let typeParams: [LilaCacheLilaTypeParamDTO]
    let conformances: [LilaCacheLilaTypespecRefDTO]
    let fields: [LilaCacheLilaStructFieldDTO]
    let deinitBody: [LilaCacheLilaStmtDTO]?
    let deinitEffects: LilaCacheLilaEffectSetDTO
    let definingScopeDepth: Int
    let isIsolatedWhereType: Bool
}

struct LilaCacheCheckedUnionDefDTO: Codable, Equatable, Hashable, Sendable {
    let annotations: LilaCacheLilaAnnotationsDTO
    let name: String
    let callGraphID: String
    let typeParams: [LilaCacheLilaTypeParamDTO]
    let conformances: [LilaCacheLilaTypespecRefDTO]
    let associatedTypes: [String: LilaCacheLilaTypeDTO]
    let variants: [LilaCacheLilaUnionVariantDTO]
    let methods: [String: LilaCacheLilaObjectMethodDTO]
    let operators: [LilaCacheOperatorKeyDTO: LilaCacheLilaOperatorDeclDTO]
    let rawMethods: [LilaCacheLilaObjectMethodDTO]
    let rawOperators: [LilaCacheLilaOperatorDeclDTO]
    let definingScopeDepth: Int
    let isBuiltIn: Bool
    let isIsolatedWhereType: Bool
}

struct LilaCacheCheckedObjectDefDTO: Codable, Equatable, Hashable, Sendable {
    let annotations: LilaCacheLilaAnnotationsDTO
    let isLocal: Bool
    let isSynchronized: Bool
    let isIsolated: Bool
    let name: String
    let callGraphID: String
    let typeParams: [LilaCacheLilaTypeParamDTO]
    let conformances: [LilaCacheLilaTypespecRefDTO]
    let associatedTypes: [String: LilaCacheLilaTypeDTO]
    let fields: [LilaCacheLilaObjectFieldDTO]
    let initializer: LilaCacheLilaObjectInitDTO?
    let deinitDecl: LilaCacheLilaObjectDeinitDTO?
    let methods: [String: LilaCacheLilaObjectMethodDTO]
    let operators: [LilaCacheOperatorKeyDTO: LilaCacheLilaOperatorDeclDTO]
    let rawMethods: [LilaCacheLilaObjectMethodDTO]
    let rawOperators: [LilaCacheLilaOperatorDeclDTO]
    let whereDecls: [LilaCacheLilaStmtDTO]
    let definingScopeDepth: Int
}

struct LilaCacheCheckedNewtypeDefDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let immediateUnderlying: LilaCacheLilaTypeDTO
    let baseRuntimeType: LilaCacheLilaTypeDTO
    let conformances: [LilaCacheLilaTypespecRefDTO]
}

struct LilaCacheCheckedTypespecDefDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let isBuiltIn: Bool
    let isSealed: Bool
    let typeParams: [LilaCacheLilaTypeParamDTO]
    let permittedTypes: Set<String>?
    let body: LilaCacheLilaTypespecExprDTO?
}

struct LilaCacheCheckedGenericAliasDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let typeParams: [LilaCacheLilaTypeParamDTO]
    let target: LilaCacheLilaTypeDTO
}

struct LilaCacheCheckedGenericFunctionAliasDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let canonicalName: String
    let aliasTypeParams: [LilaCacheLilaTypeParamDTO]
    let targetFunction: LilaCacheCheckedFunctionSigDTO
    let targetTypeArgs: [LilaCacheLilaTypeDTO]
}

struct LilaCacheLilaTypeScopeDTO: Codable, Equatable, Hashable, Sendable {
    let variables: [String: LilaCacheCheckedVarBindingDTO]
    let functions: [String: LilaCacheCheckedFunctionSigDTO]
    let functionAliases: [String: LilaCacheCheckedFunctionSigDTO]
    let structs: [String: LilaCacheCheckedStructDefDTO]
    let unions: [String: LilaCacheCheckedUnionDefDTO]
    let objects: [String: LilaCacheCheckedObjectDefDTO]
    let newtypes: [String: LilaCacheCheckedNewtypeDefDTO]
    let typeAliases: [String: LilaCacheLilaTypeDTO]
    let typespecs: [String: LilaCacheCheckedTypespecDefDTO]
    let typespecAliases: [String: String]
    let genericAliases: [String: LilaCacheCheckedGenericAliasDTO]
    let genericFunctionAliases: [String: LilaCacheCheckedGenericFunctionAliasDTO]
}

struct LilaCacheLilaCachedReferenceSetsDTO: Codable, Equatable, Hashable, Sendable {
    let vars: Set<String>
    let calls: Set<String>
}

struct LilaCacheLilaStdlibResolvedConstEntryDTO: Codable, Equatable, Hashable, Sendable {
    let canonicalName: String
    let stmt: LilaCacheLilaStmtDTO
}

struct LilaCacheLilaStdlibResolvedOtherEntryDTO: Codable, Equatable, Hashable, Sendable {
    let canonicalName: String?
    let moduleID: Int
    let strictness: LilaCacheLilaStrictnessLevelDTO
    let stmt: LilaCacheLilaStmtDTO
}

struct LilaCacheLilaStdlibResolutionSnapshotDTO: Codable, Equatable, Hashable, Sendable {
    let stdlibTree: LilaCacheLilaModuleTreeDTO
    let stdlibNodePrefixes: [Int: String]
    let stdlibTopModuleIDs: [Int]
    let moduleConstStmts: [LilaCacheLilaStdlibResolvedConstEntryDTO]
    let otherDeclStmts: [LilaCacheLilaStdlibResolvedOtherEntryDTO]
    let canonicalAliasTargets: [String: String]
    let stdlibCanonicalNames: Set<String>
    let funcReferencesByCanonical: [String: LilaCacheLilaCachedReferenceSetsDTO]
    let nominalReferencesByCanonical: [String: LilaCacheLilaCachedReferenceSetsDTO]
    let resolutionWarnings: [LilaCacheLilaCompileWarningDTO]
    let usedWherePrefixes: Set<String>
    let declStrictness: [String: LilaCacheLilaStrictnessLevelDTO]
    let deferredResolutionContexts: [Int: LilaCacheDeferredResolutionContextDTO]
    let nextDeferredContextID: Int
    let deferredComptimeModules: Set<Int>
}

struct LilaCacheLilaCachedDeclEntryDTO: Codable, Equatable, Hashable, Sendable {
    let loweredStmt: LilaCacheLilaStmtDTO?
    let delta: LilaCacheLilaCachedCheckDeltaDTO
}

struct LilaCacheLilaCachedTemplateStrictnessDeltaDTO: Codable, Equatable, Hashable, Sendable {
    let displayName: String
    let annotations: LilaCacheLilaAnnotationsDTO
    let level: LilaCacheLilaStrictnessLevelDTO
    let isSingleExprBody: Bool
    let isExempt: Bool
    let paramNames: [String]
    let isMutatingMethod: Bool
    let objectName: String?
    let requiresMutatingViaTypespec: Bool
    let specializationCountDelta: Int
    let readParamsAdded: Set<String>
    let mutatedParamsAdded: Set<String>
    let didMutateSelfAdded: Bool
    let usedEffectsAdded: LilaCacheLilaEffectSetDTO
    let violatesPurityAdded: Bool
    let invokedEffectAgnosticRequirementAdded: Bool
}

/// Persisted check-delta DTO. Compile errors are intentionally omitted from the
/// wire format; callers must check `LilaCachedCheckDelta.errorsAppended.isEmpty`
/// (via `makePersistableCacheDTO()`) before storing a delta.
struct LilaCacheLilaCachedCheckDeltaDTO: Codable, Equatable, Hashable, Sendable {
    let rootScopeChanges: LilaCacheLilaTypeScopeDTO?
    let nextUniqueIDMinimum: Int
    let instantiatedStructsChanges: [String: LilaCacheCheckedStructDefDTO]
    let instantiatedUnionsChanges: [String: LilaCacheCheckedUnionDefDTO]
    let instantiatedObjectsChanges: [String: LilaCacheCheckedObjectDefDTO]
    let cachedMonoDeclsChanges: [String: LilaCacheLilaStmtDTO]
    let persistedNewtypesChanges: [String: LilaCacheCheckedNewtypeDefDTO]
    let instantiatedFunctionsChanges: [String: LilaCacheCheckedFunctionSigDTO]
    let comptimeFunctionsChanges: [String: LilaCacheCheckedFunctionSigDTO]
    let specializedInvocationParamsChanges: [String: [String: LilaCacheInvocationDescriptorDTO]]
    let specializedCallerEffectsChanges: [String: LilaCacheLilaEffectSetDTO]
    let comptimeInvocationLiteralsChanges: [String: LilaCacheInvocationDescriptorDTO]
    let cachedComptimeDeclsAppended: [LilaCacheLilaStmtDTO]
    let monomorphizedCallSpansChanges: [String: LilaCacheSourceSpanDTO]
    let monomorphizedTypeSpansChanges: [String: LilaCacheSourceSpanDTO]
    let objectWhereScopesChanges: [String: LilaCacheLilaTypeScopeDTO]
    let closureCounterMinimum: Int
    let capturedNestedFunctionCanonicalsAppended: [String]
    let unannotatedWhereHelperUsageChanges: [String: LilaCacheLilaTypeCheckerUnannotatedWhereHelperUsageDTO]
    let loweredFuncDeclsByCanonicalChanges: [String: LilaCacheLilaStmtDTO]
    let loweredTypeDeclsByCanonicalChanges: [String: LilaCacheLilaStmtDTO]
    let topLevelLetComptimeInfoChanges: [String: LilaCacheLilaTypeCheckerTopLevelLetComptimeInfoDTO]
    let whereLetComptimeDeclsChanges: [String: LilaCacheLilaStmtDTO]
    let templateStrictnessAggregatesChanges: [String: LilaCacheLilaCachedTemplateStrictnessDeltaDTO]
    let templateStrictnessOrderAppended: [String]
    let emittedMonoDeclsByDepthAppended: [Int: [LilaCacheLilaStmtDTO]]
    let requiredInstantiationNames: [String]
    let warningsAppended: [LilaCacheLilaCompileWarningDTO]
}

// MARK: - Mapping Codecs

extension SyntaxSpanKind {
    func toCacheDTO() -> LilaCacheSyntaxSpanKindDTO {
        switch self {
        case .expression:
            return .expression
        case .statement:
            return .statement
        case .type:
            return .type
        case .typeName:
            return .typeName
        case .typeArgument:
            return .typeArgument
        case .typeUse:
            return .typeUse
        case .parameter:
            return .parameter
        case .parameterName:
            return .parameterName
        case .callArgument:
            return .callArgument
        case .field:
            return .field
        case .fieldName:
            return .fieldName
        case .declarationHeader:
            return .declarationHeader
        case .declarationName:
            return .declarationName
        case .aliasTarget:
            return .aliasTarget
        case .modulePath:
            return .modulePath
        case .typeParameterName:
            return .typeParameterName
        }
    }
}

extension LilaCacheSyntaxSpanKindDTO {
    func toModel() -> SyntaxSpanKind {
        switch self {
        case .expression:
            return .expression
        case .statement:
            return .statement
        case .type:
            return .type
        case .typeName:
            return .typeName
        case .typeArgument:
            return .typeArgument
        case .typeUse:
            return .typeUse
        case .parameter:
            return .parameter
        case .parameterName:
            return .parameterName
        case .callArgument:
            return .callArgument
        case .field:
            return .field
        case .fieldName:
            return .fieldName
        case .declarationHeader:
            return .declarationHeader
        case .declarationName:
            return .declarationName
        case .aliasTarget:
            return .aliasTarget
        case .modulePath:
            return .modulePath
        case .typeParameterName:
            return .typeParameterName
        }
    }
}

extension SyntaxSpanNode {
    func toCacheDTO() -> LilaCacheSyntaxSpanNodeDTO {
        LilaCacheSyntaxSpanNodeDTO(
            span: (self.span).toCacheDTO(),
            signature: self.signature,
            isStatement: self.isStatement,
            kind: (self.kind).toCacheDTO(),
            children: (self.children).map { __v1 in (__v1).toCacheDTO() }
        )
    }
}

extension LilaCacheSyntaxSpanNodeDTO {
    func toModel() -> SyntaxSpanNode {
        SyntaxSpanNode(
            span: (self.span).toModel(),
            signature: self.signature,
            isStatement: self.isStatement,
            kind: (self.kind).toModel(),
            children: (self.children).map { __v2 in (__v2).toModel() }
        )
    }
}

extension IRPointerKind {
    func toCacheDTO() -> LilaCacheIRPointerKindDTO {
        switch self {
        case .single(isMutable: let __p0):
            return .single(isMutable: __p0)
        case .multiple(isMutable: let __p0):
            return .multiple(isMutable: __p0)
        case .sync(isMutable: let __p0):
            return .sync(isMutable: __p0)
        case .local(isMutable: let __p0):
            return .local(isMutable: __p0)
        }
    }
}

extension LilaCacheIRPointerKindDTO {
    func toModel() -> IRPointerKind {
        switch self {
        case .single(isMutable: let __p0):
            return .single(isMutable: __p0)
        case .multiple(isMutable: let __p0):
            return .multiple(isMutable: __p0)
        case .sync(isMutable: let __p0):
            return .sync(isMutable: __p0)
        case .local(isMutable: let __p0):
            return .local(isMutable: __p0)
        }
    }
}

extension IRVisibility {
    func toCacheDTO() -> LilaCacheIRVisibilityDTO {
        switch self {
        case .public:
            return .public
        case .private:
            return .private
        case .fileprivate:
            return .fileprivate
        case .isolated:
            return .isolated
        }
    }
}

extension LilaCacheIRVisibilityDTO {
    func toModel() -> IRVisibility {
        switch self {
        case .public:
            return .public
        case .private:
            return .private
        case .fileprivate:
            return .fileprivate
        case .isolated:
            return .isolated
        }
    }
}

extension IRReflectType {
    func toCacheDTO() -> LilaCacheIRReflectTypeDTO {
        switch self {
        case .fieldInfo:
            return .fieldInfo
        case .variantInfo:
            return .variantInfo
        case .paramInfo:
            return .paramInfo
        case .typeInfo:
            return .typeInfo
        }
    }
}

extension LilaCacheIRReflectTypeDTO {
    func toModel() -> IRReflectType {
        switch self {
        case .fieldInfo:
            return .fieldInfo
        case .variantInfo:
            return .variantInfo
        case .paramInfo:
            return .paramInfo
        case .typeInfo:
            return .typeInfo
        }
    }
}

extension IREffect {
    func toCacheDTO() -> LilaCacheIREffectDTO {
        switch self {
        case .outside:
            return .outside
        case .io:
            return .io
        case .ioConsole:
            return .ioConsole
        case .ioFileSystem:
            return .ioFileSystem
        case .ioNetwork:
            return .ioNetwork
        case .environment:
            return .environment
        case .time:
            return .time
        case .random:
            return .random
        case .concurrency:
            return .concurrency
        case .channels:
            return .channels
        case .channelsSend:
            return .channelsSend
        case .channelsRecv:
            return .channelsRecv
        case .threads:
            return .threads
        case .sync:
            return .sync
        case .syncRead:
            return .syncRead
        case .syncWrite:
            return .syncWrite
        case .blocking:
            return .blocking
        case .globals:
            return .globals
        case .globalsRead:
            return .globalsRead
        case .globalsWrite:
            return .globalsWrite
        }
    }
}

extension LilaCacheIREffectDTO {
    func toModel() -> IREffect {
        switch self {
        case .outside:
            return .outside
        case .io:
            return .io
        case .ioConsole:
            return .ioConsole
        case .ioFileSystem:
            return .ioFileSystem
        case .ioNetwork:
            return .ioNetwork
        case .environment:
            return .environment
        case .time:
            return .time
        case .random:
            return .random
        case .concurrency:
            return .concurrency
        case .channels:
            return .channels
        case .channelsSend:
            return .channelsSend
        case .channelsRecv:
            return .channelsRecv
        case .threads:
            return .threads
        case .sync:
            return .sync
        case .syncRead:
            return .syncRead
        case .syncWrite:
            return .syncWrite
        case .blocking:
            return .blocking
        case .globals:
            return .globals
        case .globalsRead:
            return .globalsRead
        case .globalsWrite:
            return .globalsWrite
        }
    }
}

extension IREffectSet {
    func toCacheDTO() -> LilaCacheIREffectSetDTO {
        LilaCacheIREffectSetDTO(rawValue: self.rawValue)
    }
}

extension LilaCacheIREffectSetDTO {
    func toModel() -> IREffectSet {
        IREffectSet(
            rawValue: self.rawValue
        )
    }
}

extension IRLifetimeSource {
    func toCacheDTO() -> LilaCacheIRLifetimeSourceDTO {
        LilaCacheIRLifetimeSourceDTO(
            isMutable: self.isMutable,
            isCopy: self.isCopy,
            isImmortal: self.isImmortal,
            paramName: self.paramName
        )
    }
}

extension LilaCacheIRLifetimeSourceDTO {
    func toModel() -> IRLifetimeSource {
        IRLifetimeSource(
            isMutable: self.isMutable,
            isCopy: self.isCopy,
            isImmortal: self.isImmortal,
            paramName: self.paramName
        )
    }
}

extension IRAnnotations {
    func toCacheDTO() -> LilaCacheIRAnnotationsDTO {
        LilaCacheIRAnnotationsDTO(
            sideEffects: (self.sideEffects).map { __v3 in (__v3).toCacheDTO() },
            rawSideEffectTokens: (self.rawSideEffectTokens).map { __v4 in (__v4).map { __v5 in (__v5).toCacheDTO() } },
            forbiddenSideEffectTokens: (self.forbiddenSideEffectTokens).map { __v6 in (__v6).map { __v7 in (__v7).toCacheDTO() } },
            duplicateTierTokens: self.duplicateTierTokens,
            lifetime: (self.lifetime).map { __v8 in (__v8).map { __v9 in (__v9).toCacheDTO() } },
            rawNames: self.rawNames
        )
    }
}

extension LilaCacheIRAnnotationsDTO {
    func toModel() -> IRAnnotations {
        IRAnnotations(
            sideEffects: (self.sideEffects).map { __v10 in (__v10).toModel() },
            rawSideEffectTokens: (self.rawSideEffectTokens).map { __v11 in (__v11).map { __v12 in (__v12).toModel() } },
            forbiddenSideEffectTokens: (self.forbiddenSideEffectTokens).map { __v13 in (__v13).map { __v14 in (__v14).toModel() } },
            duplicateTierTokens: self.duplicateTierTokens,
            lifetime: (self.lifetime).map { __v15 in (__v15).map { __v16 in (__v16).toModel() } },
            rawNames: self.rawNames
        )
    }
}

extension IRUnaryOp {
    func toCacheDTO() -> LilaCacheIRUnaryOpDTO {
        switch self {
        case .negate:
            return .negate
        case .not:
            return .not
        case .bitNot:
            return .bitNot
        }
    }
}

extension LilaCacheIRUnaryOpDTO {
    func toModel() -> IRUnaryOp {
        switch self {
        case .negate:
            return .negate
        case .not:
            return .not
        case .bitNot:
            return .bitNot
        }
    }
}

extension IRBinaryOp {
    func toCacheDTO() -> LilaCacheIRBinaryOpDTO {
        switch self {
        case .add:
            return .add
        case .subtract:
            return .subtract
        case .multiply:
            return .multiply
        case .divide:
            return .divide
        case .intDivide:
            return .intDivide
        case .intModulo:
            return .intModulo
        case .concat:
            return .concat
        case .equal:
            return .equal
        case .notEqual:
            return .notEqual
        case .lessThan:
            return .lessThan
        case .lessThanOrEqual:
            return .lessThanOrEqual
        case .greaterThan:
            return .greaterThan
        case .greaterThanOrEqual:
            return .greaterThanOrEqual
        case .logicalAnd:
            return .logicalAnd
        case .logicalOr:
            return .logicalOr
        case .logicalXor:
            return .logicalXor
        case .bitAnd:
            return .bitAnd
        case .bitOr:
            return .bitOr
        case .bitXor:
            return .bitXor
        case .shl:
            return .shl
        case .shr:
            return .shr
        }
    }
}

extension LilaCacheIRBinaryOpDTO {
    func toModel() -> IRBinaryOp {
        switch self {
        case .add:
            return .add
        case .subtract:
            return .subtract
        case .multiply:
            return .multiply
        case .divide:
            return .divide
        case .intDivide:
            return .intDivide
        case .intModulo:
            return .intModulo
        case .concat:
            return .concat
        case .equal:
            return .equal
        case .notEqual:
            return .notEqual
        case .lessThan:
            return .lessThan
        case .lessThanOrEqual:
            return .lessThanOrEqual
        case .greaterThan:
            return .greaterThan
        case .greaterThanOrEqual:
            return .greaterThanOrEqual
        case .logicalAnd:
            return .logicalAnd
        case .logicalOr:
            return .logicalOr
        case .logicalXor:
            return .logicalXor
        case .bitAnd:
            return .bitAnd
        case .bitOr:
            return .bitOr
        case .bitXor:
            return .bitXor
        case .shl:
            return .shl
        case .shr:
            return .shr
        }
    }
}

extension IRConstValue {
    func toCacheDTO() -> LilaCacheIRConstValueDTO {
        switch self {
        case .int(let __p0):
            return .int(__p0)
        case .bool(let __p0):
            return .bool(__p0)
        case .string(let __p0):
            return .string(__p0)
        case .function(let __p0):
            return .function(__p0)
        }
    }
}

extension LilaCacheIRConstValueDTO {
    func toModel() -> IRConstValue {
        switch self {
        case .int(let __p0):
            return .int(__p0)
        case .bool(let __p0):
            return .bool(__p0)
        case .string(let __p0):
            return .string(__p0)
        case .function(let __p0):
            return .function(__p0)
        }
    }
}

extension IRTypeDescriptor {
    func toCacheDTO() -> LilaCacheIRTypeDescriptorDTO {
        switch self {
        case .int8:
            return .int8
        case .int16:
            return .int16
        case .int32:
            return .int32
        case .int64:
            return .int64
        case .uint8:
            return .uint8
        case .uint16:
            return .uint16
        case .uint32:
            return .uint32
        case .uint64:
            return .uint64
        case .float32:
            return .float32
        case .float64:
            return .float64
        case .string:
            return .string
        case .bool:
            return .bool
        case .void:
            return .void
        case .selfType:
            return .selfType
        case .custom(let __p0):
            return .custom(__p0)
        case .generic(name: let __p0, args: let __p1):
            return .generic(name: __p0, args: (__p1).map { __v17 in (__v17).toCacheDTO() })
        case .buffer(let __p0):
            return .buffer((__p0).toCacheDTO())
        case .channelHandle(let __p0):
            return .channelHandle((__p0).toCacheDTO())
        case .pipeControlHandle:
            return .pipeControlHandle
        case .pendingHandle:
            return .pendingHandle
        case .pointer(let __p0, let __p1):
            return .pointer((__p0).toCacheDTO(), (__p1).toCacheDTO())
        case .associated(base: let __p0, member: let __p1):
            return .associated(base: (__p0).toCacheDTO(), member: __p1)
        case .tuple(let __p0):
            return .tuple((__p0).map { __v18 in (__v18).toCacheDTO() })
        case .function(params: let __p0, returnType: let __p1, effects: let __p2):
            return .function(params: (__p0).map { __v19 in (__v19).toCacheDTO() }, returnType: (__p1).toCacheDTO(), effects: (__p2).toCacheDTO())
        case .invocation(returnType: let __p0, effects: let __p1):
            return .invocation(returnType: (__p0).toCacheDTO(), effects: (__p1).toCacheDTO())
        case .threadHandle(returnType: let __p0):
            return .threadHandle(returnType: (__p0).toCacheDTO())
        case .constant(let __p0):
            return .constant((__p0).toCacheDTO())
        case .reflectDescriptor(let __p0):
            return .reflectDescriptor((__p0).toCacheDTO())
        case .localComposite(let __p0):
            return .localComposite((__p0).toCacheDTO())
        case .inferred:
            return .inferred
        }
    }
}

extension LilaCacheIRTypeDescriptorDTO {
    func toModel() -> IRTypeDescriptor {
        switch self {
        case .int8:
            return .int8
        case .int16:
            return .int16
        case .int32:
            return .int32
        case .int64:
            return .int64
        case .uint8:
            return .uint8
        case .uint16:
            return .uint16
        case .uint32:
            return .uint32
        case .uint64:
            return .uint64
        case .float32:
            return .float32
        case .float64:
            return .float64
        case .string:
            return .string
        case .bool:
            return .bool
        case .void:
            return .void
        case .selfType:
            return .selfType
        case .custom(let __p0):
            return .custom(__p0)
        case .generic(name: let __p0, args: let __p1):
            return .generic(name: __p0, args: (__p1).map { __v20 in (__v20).toModel() })
        case .buffer(let __p0):
            return .buffer((__p0).toModel())
        case .channelHandle(let __p0):
            return .channelHandle((__p0).toModel())
        case .pipeControlHandle:
            return .pipeControlHandle
        case .pendingHandle:
            return .pendingHandle
        case .pointer(let __p0, let __p1):
            return .pointer((__p0).toModel(), (__p1).toModel())
        case .associated(base: let __p0, member: let __p1):
            return .associated(base: (__p0).toModel(), member: __p1)
        case .tuple(let __p0):
            return .tuple((__p0).map { __v21 in (__v21).toModel() })
        case .function(params: let __p0, returnType: let __p1, effects: let __p2):
            return .function(params: (__p0).map { __v22 in (__v22).toModel() }, returnType: (__p1).toModel(), effects: (__p2).toModel())
        case .invocation(returnType: let __p0, effects: let __p1):
            return .invocation(returnType: (__p0).toModel(), effects: (__p1).toModel())
        case .threadHandle(returnType: let __p0):
            return .threadHandle(returnType: (__p0).toModel())
        case .constant(let __p0):
            return .constant((__p0).toModel())
        case .reflectDescriptor(let __p0):
            return .reflectDescriptor((__p0).toModel())
        case .localComposite(let __p0):
            return .localComposite((__p0).toModel())
        case .inferred:
            return .inferred
        }
    }
}

extension IRCaptureSignature {
    func toCacheDTO() -> LilaCacheIRCaptureSignatureDTO {
        LilaCacheIRCaptureSignatureDTO(
            index: self.index,
            name: self.name,
            type: (self.type).toCacheDTO(),
            isOwnedMove: self.isOwnedMove
        )
    }
}

extension LilaCacheIRCaptureSignatureDTO {
    func toModel() -> IRCaptureSignature {
        IRCaptureSignature(
            index: self.index,
            name: self.name,
            type: (self.type).toModel(),
            isOwnedMove: self.isOwnedMove
        )
    }
}

extension IRFunctionSignature {
    func toCacheDTO() -> LilaCacheIRFunctionSignatureDTO {
        LilaCacheIRFunctionSignatureDTO(
            params: (self.params).map { __v23 in (__v23).toCacheDTO() },
            returnType: (self.returnType).toCacheDTO(),
            effects: (self.effects).toCacheDTO(),
            captures: (self.captures).map { __v24 in (__v24).toCacheDTO() }
        )
    }
}

extension LilaCacheIRFunctionSignatureDTO {
    func toModel() -> IRFunctionSignature {
        IRFunctionSignature(
            params: (self.params).map { __v25 in (__v25).toModel() },
            returnType: (self.returnType).toModel(),
            effects: (self.effects).toModel(),
            captures: (self.captures).map { __v26 in (__v26).toModel() }
        )
    }
}

extension IRInvocationArgDescriptor {
    func toCacheDTO() -> LilaCacheIRInvocationArgDescriptorDTO {
        LilaCacheIRInvocationArgDescriptorDTO(
            name: self.name,
            type: (self.type).toCacheDTO(),
            access: self.access,
            isMutable: self.isMutable,
            isTransferred: self.isTransferred
        )
    }
}

extension LilaCacheIRInvocationArgDescriptorDTO {
    func toModel() -> IRInvocationArgDescriptor {
        IRInvocationArgDescriptor(
            name: self.name,
            type: (self.type).toModel(),
            access: self.access,
            isMutable: self.isMutable,
            isTransferred: self.isTransferred
        )
    }
}

extension IRInvocationDescriptor {
    func toCacheDTO() -> LilaCacheIRInvocationDescriptorDTO {
        LilaCacheIRInvocationDescriptorDTO(
            targetCanonicalName: self.targetCanonicalName,
            targetDisplayName: self.targetDisplayName,
            args: (self.args).map { __v27 in (__v27).toCacheDTO() },
            returnType: (self.returnType).toCacheDTO(),
            annotations: (self.annotations).toCacheDTO(),
            effectiveEffects: (self.effectiveEffects).toCacheDTO(),
            containsLocalAccess: self.containsLocalAccess
        )
    }
}

extension LilaCacheIRInvocationDescriptorDTO {
    func toModel() -> IRInvocationDescriptor {
        IRInvocationDescriptor(
            targetCanonicalName: self.targetCanonicalName,
            targetDisplayName: self.targetDisplayName,
            args: (self.args).map { __v28 in (__v28).toModel() },
            returnType: (self.returnType).toModel(),
            annotations: (self.annotations).toModel(),
            effectiveEffects: (self.effectiveEffects).toModel(),
            containsLocalAccess: self.containsLocalAccess
        )
    }
}

extension LilaArgMarker {
    func toCacheDTO() -> LilaCacheLilaArgMarkerDTO {
        switch self {
        case .none:
            return .none
        case .mut:
            return .mut
        case .take:
            return .take
        }
    }
}

extension LilaCacheLilaArgMarkerDTO {
    func toModel() -> LilaArgMarker {
        switch self {
        case .none:
            return .none
        case .mut:
            return .mut
        case .take:
            return .take
        }
    }
}

extension LilaCallArgOrigin {
    func toCacheDTO() -> LilaCacheLilaCallArgOriginDTO {
        switch self {
        case .source:
            return .source
        case .defaultArg:
            return .defaultArg
        case .typespecResolved:
            return .typespecResolved
        }
    }
}

extension LilaCacheLilaCallArgOriginDTO {
    func toModel() -> LilaCallArgOrigin {
        switch self {
        case .source:
            return .source
        case .defaultArg:
            return .defaultArg
        case .typespecResolved:
            return .typespecResolved
        }
    }
}

extension LilaCallArg {
    func toCacheDTO() -> LilaCacheLilaCallArgDTO {
        LilaCacheLilaCallArgDTO(
            label: self.label,
            marker: (self.marker).toCacheDTO(),
            expr: (self.expr).toCacheDTO(),
            origin: (self.origin).toCacheDTO()
        )
    }
}

extension LilaCacheLilaCallArgDTO {
    func toModel() -> LilaCallArg {
        LilaCallArg(
            label: self.label,
            marker: (self.marker).toModel(),
            expr: (self.expr).toModel(),
            origin: (self.origin).toModel()
        )
    }
}

extension LilaParam {
    func toCacheDTO() -> LilaCacheLilaParamDTO {
        LilaCacheLilaParamDTO(
            name: self.name,
            type: (self.type).toCacheDTO(),
            isTake: self.isTake,
            isComptime: self.isComptime,
            isMutable: self.isMutable,
            defaultValue: (self.defaultValue).map { __v29 in (__v29).toCacheDTO() }
        )
    }
}

extension LilaCacheLilaParamDTO {
    func toModel() -> LilaParam {
        LilaParam(
            name: self.name,
            type: (self.type).toModel(),
            isTake: self.isTake,
            isComptime: self.isComptime,
            isMutable: self.isMutable,
            defaultValue: (self.defaultValue).map { __v30 in (__v30).toModel() }
        )
    }
}

extension LilaMovedArgInfo {
    func toCacheDTO() -> LilaCacheLilaMovedArgInfoDTO {
        LilaCacheLilaMovedArgInfoDTO(
            index: self.index,
            varName: self.varName
        )
    }
}

extension LilaCacheLilaMovedArgInfoDTO {
    func toModel() -> LilaMovedArgInfo {
        LilaMovedArgInfo(
            index: self.index,
            varName: self.varName
        )
    }
}

extension LilaStructField {
    func toCacheDTO() -> LilaCacheLilaStructFieldDTO {
        LilaCacheLilaStructFieldDTO(
            name: self.name,
            type: (self.type).toCacheDTO()
        )
    }
}

extension LilaCacheLilaStructFieldDTO {
    func toModel() -> LilaStructField {
        LilaStructField(
            name: self.name,
            type: (self.type).toModel()
        )
    }
}

extension LilaUnionVariant {
    func toCacheDTO() -> LilaCacheLilaUnionVariantDTO {
        LilaCacheLilaUnionVariantDTO(
            name: self.name,
            fields: (self.fields).map { __v31 in (__v31).toCacheDTO() }
        )
    }
}

extension LilaCacheLilaUnionVariantDTO {
    func toModel() -> LilaUnionVariant {
        LilaUnionVariant(
            name: self.name,
            fields: (self.fields).map { __v32 in (__v32).toModel() }
        )
    }
}

extension LilaPattern {
    func toCacheDTO() -> LilaCacheLilaPatternDTO {
        switch self {
        case .wildcard:
            return .wildcard
        case .identifier(let __p0):
            return .identifier(__p0)
        case .binding(let __p0):
            return .binding(__p0)
        case .mutableBinding(let __p0):
            return .mutableBinding(__p0)
        case .intLiteral(let __p0):
            return .intLiteral(__p0)
        case .boolLiteral(let __p0):
            return .boolLiteral(__p0)
        case .stringLiteral(let __p0):
            return .stringLiteral(__p0)
        case .variant(typeName: let __p0, name: let __p1, subpatterns: let __p2):
            return .variant(typeName: __p0, name: __p1, subpatterns: (__p2).map { __v33 in (__v33).toCacheDTO() })
        case .tuple(let __p0):
            return .tuple((__p0).map { __v34 in (__v34).toCacheDTO() })
        }
    }
}

extension LilaCacheLilaPatternDTO {
    func toModel() -> LilaPattern {
        switch self {
        case .wildcard:
            return .wildcard
        case .identifier(let __p0):
            return .identifier(__p0)
        case .binding(let __p0):
            return .binding(__p0)
        case .mutableBinding(let __p0):
            return .mutableBinding(__p0)
        case .intLiteral(let __p0):
            return .intLiteral(__p0)
        case .boolLiteral(let __p0):
            return .boolLiteral(__p0)
        case .stringLiteral(let __p0):
            return .stringLiteral(__p0)
        case .variant(typeName: let __p0, name: let __p1, subpatterns: let __p2):
            return .variant(typeName: __p0, name: __p1, subpatterns: (__p2).map { __v35 in (__v35).toModel() })
        case .tuple(let __p0):
            return .tuple((__p0).map { __v36 in (__v36).toModel() })
        }
    }
}

extension LilaMatchArm {
    func toCacheDTO() -> LilaCacheLilaMatchArmDTO {
        LilaCacheLilaMatchArmDTO(
            pattern: (self.pattern).toCacheDTO(),
            guardExpr: (self.guardExpr).map { __v37 in (__v37).toCacheDTO() },
            body: (self.body).map { __v38 in (__v38).toCacheDTO() },
            borrowedBindings: Dictionary(uniqueKeysWithValues: (self.borrowedBindings).map { (__v39, __v40) in (__v39, (__v40).toCacheDTO()) })
        )
    }
}

extension LilaCacheLilaMatchArmDTO {
    func toModel() -> LilaMatchArm {
        LilaMatchArm(
            pattern: (self.pattern).toModel(),
            guardExpr: (self.guardExpr).map { __v41 in (__v41).toModel() },
            body: (self.body).map { __v42 in (__v42).toModel() },
            borrowedBindings: Dictionary(uniqueKeysWithValues: (self.borrowedBindings).map { (__v43, __v44) in (__v43, (__v44).toModel()) })
        )
    }
}

extension LilaVisibility {
    func toCacheDTO() -> LilaCacheLilaVisibilityDTO {
        switch self {
        case .public:
            return .public
        case .private:
            return .private
        case .fileprivate:
            return .fileprivate
        case .isolated:
            return .isolated
        }
    }
}

extension LilaCacheLilaVisibilityDTO {
    func toModel() -> LilaVisibility {
        switch self {
        case .public:
            return .public
        case .private:
            return .private
        case .fileprivate:
            return .fileprivate
        case .isolated:
            return .isolated
        }
    }
}

extension LilaObjectField {
    func toCacheDTO() -> LilaCacheLilaObjectFieldDTO {
        LilaCacheLilaObjectFieldDTO(
            visibility: (self.visibility).toCacheDTO(),
            isMutable: self.isMutable,
            name: self.name,
            type: (self.type).toCacheDTO(),
            defaultValue: (self.defaultValue).map { __v45 in (__v45).toCacheDTO() },
            docComment: self.docComment
        )
    }
}

extension LilaCacheLilaObjectFieldDTO {
    func toModel() -> LilaObjectField {
        LilaObjectField(
            visibility: (self.visibility).toModel(),
            isMutable: self.isMutable,
            name: self.name,
            type: (self.type).toModel(),
            defaultValue: (self.defaultValue).map { __v46 in (__v46).toModel() },
            docComment: self.docComment
        )
    }
}

extension LilaObjectInit {
    func toCacheDTO() -> LilaCacheLilaObjectInitDTO {
        LilaCacheLilaObjectInitDTO(
            annotations: (self.annotations).toCacheDTO(),
            visibility: (self.visibility).toCacheDTO(),
            params: (self.params).map { __v47 in (__v47).toCacheDTO() },
            body: (self.body).map { __v48 in (__v48).toCacheDTO() },
            whereDecls: (self.whereDecls).map { __v49 in (__v49).toCacheDTO() },
            docComment: self.docComment
        )
    }
}

extension LilaCacheLilaObjectInitDTO {
    func toModel() -> LilaObjectInit {
        LilaObjectInit(
            annotations: (self.annotations).toModel(),
            visibility: (self.visibility).toModel(),
            params: (self.params).map { __v50 in (__v50).toModel() },
            body: (self.body).map { __v51 in (__v51).toModel() },
            whereDecls: (self.whereDecls).map { __v52 in (__v52).toModel() },
            docComment: self.docComment
        )
    }
}

extension LilaObjectDeinit {
    func toCacheDTO() -> LilaCacheLilaObjectDeinitDTO {
        LilaCacheLilaObjectDeinitDTO(
            annotations: (self.annotations).toCacheDTO(),
            body: (self.body).map { __v53 in (__v53).toCacheDTO() },
            whereDecls: (self.whereDecls).map { __v54 in (__v54).toCacheDTO() }
        )
    }
}

extension LilaCacheLilaObjectDeinitDTO {
    func toModel() -> LilaObjectDeinit {
        LilaObjectDeinit(
            annotations: (self.annotations).toModel(),
            body: (self.body).map { __v55 in (__v55).toModel() },
            whereDecls: (self.whereDecls).map { __v56 in (__v56).toModel() }
        )
    }
}

extension LilaObjectMethod {
    func toCacheDTO() -> LilaCacheLilaObjectMethodDTO {
        LilaCacheLilaObjectMethodDTO(
            annotations: (self.annotations).toCacheDTO(),
            visibility: (self.visibility).toCacheDTO(),
            isMutating: self.isMutating,
            name: self.name,
            params: (self.params).map { __v57 in (__v57).toCacheDTO() },
            returnType: (self.returnType).toCacheDTO(),
            isSingleExprBody: self.isSingleExprBody,
            body: (self.body).map { __v58 in (__v58).toCacheDTO() },
            whereDecls: (self.whereDecls).map { __v59 in (__v59).toCacheDTO() },
            docComment: self.docComment
        )
    }
}

extension LilaCacheLilaObjectMethodDTO {
    func toModel() -> LilaObjectMethod {
        LilaObjectMethod(
            annotations: (self.annotations).toModel(),
            visibility: (self.visibility).toModel(),
            isMutating: self.isMutating,
            name: self.name,
            params: (self.params).map { __v60 in (__v60).toModel() },
            returnType: (self.returnType).toModel(),
            isSingleExprBody: self.isSingleExprBody,
            body: (self.body).map { __v61 in (__v61).toModel() },
            whereDecls: (self.whereDecls).map { __v62 in (__v62).toModel() },
            docComment: self.docComment
        )
    }
}

extension LilaTypespecRef {
    func toCacheDTO() -> LilaCacheLilaTypespecRefDTO {
        LilaCacheLilaTypespecRefDTO(
            name: self.name,
            typeArgs: (self.typeArgs).map { __v63 in (__v63).toCacheDTO() }
        )
    }
}

extension LilaCacheLilaTypespecRefDTO {
    func toModel() -> LilaTypespecRef {
        LilaTypespecRef(
            name: self.name,
            typeArgs: (self.typeArgs).map { __v64 in (__v64).toModel() }
        )
    }
}

extension LilaTypespecMember {
    func toCacheDTO() -> LilaCacheLilaTypespecMemberDTO {
        switch self {
        case .method(annotations: let __p0, isMutating: let __p1, name: let __p2, params: let __p3, returnType: let __p4):
            return .method(annotations: (__p0).toCacheDTO(), isMutating: __p1, name: __p2, params: (__p3).map { __v65 in (__v65).toCacheDTO() }, returnType: (__p4).toCacheDTO())
        case .field(isMutable: let __p0, name: let __p1, type: let __p2):
            return .field(isMutable: __p0, name: __p1, type: (__p2).toCacheDTO())
        case .operatorReq(annotations: let __p0, op: let __p1, params: let __p2, returnType: let __p3):
            return .operatorReq(annotations: (__p0).toCacheDTO(), op: (__p1).toCacheDTO(), params: (__p2).map { __v66 in (__v66).toCacheDTO() }, returnType: (__p3).toCacheDTO())
        case .associatedType(name: let __p0, constraint: let __p1):
            return .associatedType(name: __p0, constraint: (__p1).map { __v67 in (__v67).toCacheDTO() })
        }
    }
}

extension LilaCacheLilaTypespecMemberDTO {
    func toModel() -> LilaTypespecMember {
        switch self {
        case .method(annotations: let __p0, isMutating: let __p1, name: let __p2, params: let __p3, returnType: let __p4):
            return .method(annotations: (__p0).toModel(), isMutating: __p1, name: __p2, params: (__p3).map { __v68 in (__v68).toModel() }, returnType: (__p4).toModel())
        case .field(isMutable: let __p0, name: let __p1, type: let __p2):
            return .field(isMutable: __p0, name: __p1, type: (__p2).toModel())
        case .operatorReq(annotations: let __p0, op: let __p1, params: let __p2, returnType: let __p3):
            return .operatorReq(annotations: (__p0).toModel(), op: (__p1).toModel(), params: (__p2).map { __v69 in (__v69).toModel() }, returnType: (__p3).toModel())
        case .associatedType(name: let __p0, constraint: let __p1):
            return .associatedType(name: __p0, constraint: (__p1).map { __v70 in (__v70).toModel() })
        }
    }
}

extension LilaTypespecExpr {
    func toCacheDTO() -> LilaCacheLilaTypespecExprDTO {
        switch self {
        case .named(name: let __p0, typeArgs: let __p1):
            return .named(name: __p0, typeArgs: (__p1).map { __v71 in (__v71).toCacheDTO() })
        case .behavioral(members: let __p0):
            return .behavioral(members: (__p0).map { __v72 in (__v72).toCacheDTO() })
        case .intersection(let __p0, let __p1):
            return .intersection((__p0).toCacheDTO(), (__p1).toCacheDTO())
        case .union(let __p0, let __p1):
            return .union((__p0).toCacheDTO(), (__p1).toCacheDTO())
        }
    }
}

extension LilaCacheLilaTypespecExprDTO {
    func toModel() -> LilaTypespecExpr {
        switch self {
        case .named(name: let __p0, typeArgs: let __p1):
            return .named(name: __p0, typeArgs: (__p1).map { __v73 in (__v73).toModel() })
        case .behavioral(members: let __p0):
            return .behavioral(members: (__p0).map { __v74 in (__v74).toModel() })
        case .intersection(let __p0, let __p1):
            return .intersection((__p0).toModel(), (__p1).toModel())
        case .union(let __p0, let __p1):
            return .union((__p0).toModel(), (__p1).toModel())
        }
    }
}

extension LilaGenericParamKind {
    func toCacheDTO() -> LilaCacheLilaGenericParamKindDTO {
        switch self {
        case .type:
            return .type
        case .comptimeValue(let __p0):
            return .comptimeValue((__p0).toCacheDTO())
        case .comptimeFunction(let __p0):
            return .comptimeFunction((__p0).toCacheDTO())
        }
    }
}

extension LilaCacheLilaGenericParamKindDTO {
    func toModel() -> LilaGenericParamKind {
        switch self {
        case .type:
            return .type
        case .comptimeValue(let __p0):
            return .comptimeValue((__p0).toModel())
        case .comptimeFunction(let __p0):
            return .comptimeFunction((__p0).toModel())
        }
    }
}

extension LilaTypeParam {
    func toCacheDTO() -> LilaCacheLilaTypeParamDTO {
        LilaCacheLilaTypeParamDTO(
            name: self.name,
            constraint: (self.constraint).map { __v75 in (__v75).toCacheDTO() },
            kind: (self.kind).toCacheDTO(),
            allowsLocal: self.allowsLocal
        )
    }
}

extension LilaCacheLilaTypeParamDTO {
    func toModel() -> LilaTypeParam {
        LilaTypeParam(
            name: self.name,
            constraint: (self.constraint).map { __v76 in (__v76).toModel() },
            kind: (self.kind).toModel(),
            allowsLocal: self.allowsLocal
        )
    }
}

extension LilaAssociatedTypeBinding {
    func toCacheDTO() -> LilaCacheLilaAssociatedTypeBindingDTO {
        LilaCacheLilaAssociatedTypeBindingDTO(
            name: self.name,
            type: (self.type).toCacheDTO()
        )
    }
}

extension LilaCacheLilaAssociatedTypeBindingDTO {
    func toModel() -> LilaAssociatedTypeBinding {
        LilaAssociatedTypeBinding(
            name: self.name,
            type: (self.type).toModel()
        )
    }
}

extension LilaOperatorDecl {
    func toCacheDTO() -> LilaCacheLilaOperatorDeclDTO {
        LilaCacheLilaOperatorDeclDTO(
            annotations: (self.annotations).toCacheDTO(),
            visibility: (self.visibility).toCacheDTO(),
            op: (self.op).toCacheDTO(),
            params: (self.params).map { __v77 in (__v77).toCacheDTO() },
            returnType: (self.returnType).toCacheDTO(),
            isSingleExprBody: self.isSingleExprBody,
            body: (self.body).map { __v78 in (__v78).toCacheDTO() },
            whereDecls: (self.whereDecls).map { __v79 in (__v79).toCacheDTO() },
            docComment: self.docComment
        )
    }
}

extension LilaCacheLilaOperatorDeclDTO {
    func toModel() -> LilaOperatorDecl {
        LilaOperatorDecl(
            annotations: (self.annotations).toModel(),
            visibility: (self.visibility).toModel(),
            op: (self.op).toModel(),
            params: (self.params).map { __v80 in (__v80).toModel() },
            returnType: (self.returnType).toModel(),
            isSingleExprBody: self.isSingleExprBody,
            body: (self.body).map { __v81 in (__v81).toModel() },
            whereDecls: (self.whereDecls).map { __v82 in (__v82).toModel() },
            docComment: self.docComment
        )
    }
}

extension LilaFieldInit {
    func toCacheDTO() -> LilaCacheLilaFieldInitDTO {
        LilaCacheLilaFieldInitDTO(
            name: self.name,
            expr: (self.expr).toCacheDTO()
        )
    }
}

extension LilaCacheLilaFieldInitDTO {
    func toModel() -> LilaFieldInit {
        LilaFieldInit(
            name: self.name,
            expr: (self.expr).toModel()
        )
    }
}

extension LilaCaptureSpec {
    func toCacheDTO() -> LilaCacheLilaCaptureSpecDTO {
        switch self {
        case .copyPath(let __p0):
            return .copyPath(__p0)
        case .moveVar(let __p0):
            return .moveVar(__p0)
        case .aliasPath(alias: let __p0, path: let __p1):
            return .aliasPath(alias: __p0, path: __p1)
        }
    }
}

extension LilaCacheLilaCaptureSpecDTO {
    func toModel() -> LilaCaptureSpec {
        switch self {
        case .copyPath(let __p0):
            return .copyPath(__p0)
        case .moveVar(let __p0):
            return .moveVar(__p0)
        case .aliasPath(alias: let __p0, path: let __p1):
            return .aliasPath(alias: __p0, path: __p1)
        }
    }
}

extension LilaLoweredCapture {
    func toCacheDTO() -> LilaCacheLilaLoweredCaptureDTO {
        LilaCacheLilaLoweredCaptureDTO(
            name: self.name,
            type: (self.type).toCacheDTO(),
            initExpr: (self.initExpr).toCacheDTO(),
            isOwnedMove: self.isOwnedMove
        )
    }
}

extension LilaCacheLilaLoweredCaptureDTO {
    func toModel() -> LilaLoweredCapture {
        LilaLoweredCapture(
            name: self.name,
            type: (self.type).toModel(),
            initExpr: (self.initExpr).toModel(),
            isOwnedMove: self.isOwnedMove
        )
    }
}

extension LilaOpenItem {
    func toCacheDTO() -> LilaCacheLilaOpenItemDTO {
        LilaCacheLilaOpenItemDTO(
            name: self.name,
            alias: self.alias
        )
    }
}

extension LilaCacheLilaOpenItemDTO {
    func toModel() -> LilaOpenItem {
        LilaOpenItem(
            name: self.name,
            alias: self.alias
        )
    }
}

extension LilaOpenKind {
    func toCacheDTO() -> LilaCacheLilaOpenKindDTO {
        switch self {
        case .all:
            return .all
        case .moduleAlias(let __p0):
            return .moduleAlias(__p0)
        case .selective(let __p0):
            return .selective((__p0).map { __v83 in (__v83).toCacheDTO() })
        }
    }
}

extension LilaCacheLilaOpenKindDTO {
    func toModel() -> LilaOpenKind {
        switch self {
        case .all:
            return .all
        case .moduleAlias(let __p0):
            return .moduleAlias(__p0)
        case .selective(let __p0):
            return .selective((__p0).map { __v84 in (__v84).toModel() })
        }
    }
}

extension LilaForEachMode {
    func toCacheDTO() -> LilaCacheLilaForEachModeDTO {
        switch self {
        case .value:
            return .value
        case .mutableValue:
            return .mutableValue
        case .localBorrow:
            return .localBorrow
        case .localMutBorrow:
            return .localMutBorrow
        }
    }
}

extension LilaCacheLilaForEachModeDTO {
    func toModel() -> LilaForEachMode {
        switch self {
        case .value:
            return .value
        case .mutableValue:
            return .mutableValue
        case .localBorrow:
            return .localBorrow
        case .localMutBorrow:
            return .localMutBorrow
        }
    }
}

extension LilaExpr {
    func toCacheDTO() -> LilaCacheLilaExprDTO {
        switch self {
        case .intLiteral(let __p0):
            return .intLiteral(__p0)
        case .floatLiteral(let __p0):
            return .floatLiteral(__p0)
        case .int8(let __p0):
            return .int8(__p0)
        case .int16(let __p0):
            return .int16(__p0)
        case .int32(let __p0):
            return .int32(__p0)
        case .int64(let __p0):
            return .int64(__p0)
        case .uint8(let __p0):
            return .uint8(__p0)
        case .uint16(let __p0):
            return .uint16(__p0)
        case .uint32(let __p0):
            return .uint32(__p0)
        case .uint64(let __p0):
            return .uint64(__p0)
        case .float32(let __p0):
            return .float32(__p0)
        case .float64(let __p0):
            return .float64(__p0)
        case .numericConvert(target: let __p0, expr: let __p1):
            return .numericConvert(target: (__p0).toCacheDTO(), expr: (__p1).toCacheDTO())
        case .string(let __p0):
            return .string(__p0)
        case .boolean(let __p0):
            return .boolean(__p0)
        case .variable(let __p0):
            return .variable(__p0)
        case .selfRef:
            return .selfRef
        case .unary(op: let __p0, expr: let __p1):
            return .unary(op: (__p0).toCacheDTO(), expr: (__p1).toCacheDTO())
        case .binary(op: let __p0, lhs: let __p1, rhs: let __p2):
            return .binary(op: (__p0).toCacheDTO(), lhs: (__p1).toCacheDTO(), rhs: (__p2).toCacheDTO())
        case .call(name: let __p0, args: let __p1):
            return .call(name: __p0, args: (__p1).map { __v85 in (__v85).toCacheDTO() })
        case .genericCall(name: let __p0, typeArgs: let __p1, args: let __p2):
            return .genericCall(name: __p0, typeArgs: (__p1).map { __v86 in (__v86).toCacheDTO() }, args: (__p2).map { __v87 in (__v87).toCacheDTO() })
        case .memberAccess(target: let __p0, member: let __p1):
            return .memberAccess(target: (__p0).toCacheDTO(), member: __p1)
        case .methodCall(target: let __p0, method: let __p1, args: let __p2):
            return .methodCall(target: (__p0).toCacheDTO(), method: __p1, args: (__p2).map { __v88 in (__v88).toCacheDTO() })
        case .callValue(callee: let __p0, args: let __p1):
            return .callValue(callee: (__p0).toCacheDTO(), args: (__p1).map { __v89 in (__v89).toCacheDTO() })
        case .functionRef(let __p0):
            return .functionRef(__p0)
        case .qualifiedVariant(typeName: let __p0, typeArgs: let __p1, variant: let __p2, args: let __p3):
            return .qualifiedVariant(typeName: __p0, typeArgs: (__p1).map { __v90 in (__v90).toCacheDTO() }, variant: __p2, args: (__p3).map { __v91 in (__v91).map { __v92 in (__v92).toCacheDTO() } })
        case .variantCandidates(unionNames: let __p0, variant: let __p1, args: let __p2):
            return .variantCandidates(unionNames: __p0, variant: __p1, args: (__p2).map { __v93 in (__v93).map { __v94 in (__v94).toCacheDTO() } })
        case .constructUnion(typeName: let __p0, variant: let __p1, args: let __p2):
            return .constructUnion(typeName: __p0, variant: __p1, args: (__p2).map { __v95 in (__v95).toCacheDTO() })
        case .tupleLiteral(let __p0):
            return .tupleLiteral((__p0).map { __v96 in (__v96).toCacheDTO() })
        case .arrayLiteral(let __p0):
            return .arrayLiteral((__p0).map { __v97 in (__v97).toCacheDTO() })
        case .unopenedArrayLiteral(let __p0):
            return .unopenedArrayLiteral((__p0).map { __v98 in (__v98).toCacheDTO() })
        case .subscriptAccess(target: let __p0, index: let __p1):
            return .subscriptAccess(target: (__p0).toCacheDTO(), index: (__p1).toCacheDTO())
        case .rangeExpr(start: let __p0, end: let __p1, isInclusive: let __p2):
            return .rangeExpr(start: (__p0).toCacheDTO(), end: (__p1).toCacheDTO(), isInclusive: __p2)
        case .rangeSlice(target: let __p0, start: let __p1, end: let __p2, isInclusive: let __p3):
            return .rangeSlice(target: (__p0).toCacheDTO(), start: (__p1).map { __v99 in (__v99).toCacheDTO() }, end: (__p2).map { __v100 in (__v100).toCacheDTO() }, isInclusive: __p3)
        case .intrinsicCall(name: let __p0, typeArgs: let __p1, args: let __p2):
            return .intrinsicCall(name: __p0, typeArgs: (__p1).map { __v101 in (__v101).toCacheDTO() }, args: (__p2).map { __v102 in (__v102).toCacheDTO() })
        case .constructBuffer(elements: let __p0, capacity: let __p1):
            return .constructBuffer(elements: (__p0).map { __v103 in (__v103).toCacheDTO() }, capacity: __p1)
        case .constructObjectDirect(typeName: let __p0, fields: let __p1):
            return .constructObjectDirect(typeName: __p0, fields: (__p1).map { __v104 in (__v104).toCacheDTO() })
        case .comptimeExpr(let __p0):
            return .comptimeExpr((__p0).toCacheDTO())
        case .compileError(let __p0):
            return .compileError((__p0).toCacheDTO())
        case .reflectCall(method: let __p0, targetType: let __p1, args: let __p2):
            return .reflectCall(method: __p0, targetType: (__p1).map { __v105 in (__v105).toCacheDTO() }, args: (__p2).map { __v106 in (__v106).toCacheDTO() })
        case .take(let __p0):
            return .take((__p0).toCacheDTO())
        case .mutBorrow(let __p0):
            return .mutBorrow((__p0).toCacheDTO())
        case .allocPointer(kind: let __p0, value: let __p1):
            return .allocPointer(kind: (__p0).toCacheDTO(), value: (__p1).toCacheDTO())
        case .convertPointer(kind: let __p0, expr: let __p1):
            return .convertPointer(kind: (__p0).toCacheDTO(), expr: (__p1).toCacheDTO())
        case .invocation(let __p0):
            return .invocation((__p0).toCacheDTO())
        case .createInvocation(functionName: let __p0, args: let __p1, movedVars: let __p2, defaultArgIndices: let __p3):
            return .createInvocation(functionName: __p0, args: (__p1).map { __v107 in (__v107).toCacheDTO() }, movedVars: (__p2).map { __v108 in (__v108).toCacheDTO() }, defaultArgIndices: __p3)
        case .tryExpr(let __p0, targetResultType: let __p1):
            return .tryExpr((__p0).toCacheDTO(), targetResultType: __p1)
        case .closureExpr(annotations: let __p0, captures: let __p1, params: let __p2, returnType: let __p3, isSingleExprBody: let __p4, body: let __p5):
            return .closureExpr(annotations: (__p0).toCacheDTO(), captures: (__p1).map { __v109 in (__v109).toCacheDTO() }, params: (__p2).map { __v110 in (__v110).toCacheDTO() }, returnType: (__p3).map { __v111 in (__v111).toCacheDTO() }, isSingleExprBody: __p4, body: (__p5).map { __v112 in (__v112).toCacheDTO() })
        case .loweredClosure(name: let __p0, annotations: let __p1, captures: let __p2, params: let __p3, returnType: let __p4, body: let __p5):
            return .loweredClosure(name: __p0, annotations: (__p1).toCacheDTO(), captures: (__p2).map { __v113 in (__v113).toCacheDTO() }, params: (__p3).map { __v114 in (__v114).toCacheDTO() }, returnType: (__p4).toCacheDTO(), body: (__p5).map { __v115 in (__v115).toCacheDTO() })
        case .optionalTake(target: let __p0, unionType: let __p1):
            return .optionalTake(target: (__p0).toCacheDTO(), unionType: (__p1).toCacheDTO())
        }
    }
}

extension LilaCacheLilaExprDTO {
    func toModel() -> LilaExpr {
        switch self {
        case .intLiteral(let __p0):
            return .intLiteral(__p0)
        case .floatLiteral(let __p0):
            return .floatLiteral(__p0)
        case .int8(let __p0):
            return .int8(__p0)
        case .int16(let __p0):
            return .int16(__p0)
        case .int32(let __p0):
            return .int32(__p0)
        case .int64(let __p0):
            return .int64(__p0)
        case .uint8(let __p0):
            return .uint8(__p0)
        case .uint16(let __p0):
            return .uint16(__p0)
        case .uint32(let __p0):
            return .uint32(__p0)
        case .uint64(let __p0):
            return .uint64(__p0)
        case .float32(let __p0):
            return .float32(__p0)
        case .float64(let __p0):
            return .float64(__p0)
        case .numericConvert(target: let __p0, expr: let __p1):
            return .numericConvert(target: (__p0).toModel(), expr: (__p1).toModel())
        case .string(let __p0):
            return .string(__p0)
        case .boolean(let __p0):
            return .boolean(__p0)
        case .variable(let __p0):
            return .variable(__p0)
        case .selfRef:
            return .selfRef
        case .unary(op: let __p0, expr: let __p1):
            return .unary(op: (__p0).toModel(), expr: (__p1).toModel())
        case .binary(op: let __p0, lhs: let __p1, rhs: let __p2):
            return .binary(op: (__p0).toModel(), lhs: (__p1).toModel(), rhs: (__p2).toModel())
        case .call(name: let __p0, args: let __p1):
            return .call(name: __p0, args: (__p1).map { __v116 in (__v116).toModel() })
        case .genericCall(name: let __p0, typeArgs: let __p1, args: let __p2):
            return .genericCall(name: __p0, typeArgs: (__p1).map { __v117 in (__v117).toModel() }, args: (__p2).map { __v118 in (__v118).toModel() })
        case .memberAccess(target: let __p0, member: let __p1):
            return .memberAccess(target: (__p0).toModel(), member: __p1)
        case .methodCall(target: let __p0, method: let __p1, args: let __p2):
            return .methodCall(target: (__p0).toModel(), method: __p1, args: (__p2).map { __v119 in (__v119).toModel() })
        case .callValue(callee: let __p0, args: let __p1):
            return .callValue(callee: (__p0).toModel(), args: (__p1).map { __v120 in (__v120).toModel() })
        case .functionRef(let __p0):
            return .functionRef(__p0)
        case .qualifiedVariant(typeName: let __p0, typeArgs: let __p1, variant: let __p2, args: let __p3):
            return .qualifiedVariant(typeName: __p0, typeArgs: (__p1).map { __v121 in (__v121).toModel() }, variant: __p2, args: (__p3).map { __v122 in (__v122).map { __v123 in (__v123).toModel() } })
        case .variantCandidates(unionNames: let __p0, variant: let __p1, args: let __p2):
            return .variantCandidates(unionNames: __p0, variant: __p1, args: (__p2).map { __v124 in (__v124).map { __v125 in (__v125).toModel() } })
        case .constructUnion(typeName: let __p0, variant: let __p1, args: let __p2):
            return .constructUnion(typeName: __p0, variant: __p1, args: (__p2).map { __v126 in (__v126).toModel() })
        case .tupleLiteral(let __p0):
            return .tupleLiteral((__p0).map { __v127 in (__v127).toModel() })
        case .arrayLiteral(let __p0):
            return .arrayLiteral((__p0).map { __v128 in (__v128).toModel() })
        case .unopenedArrayLiteral(let __p0):
            return .unopenedArrayLiteral((__p0).map { __v129 in (__v129).toModel() })
        case .subscriptAccess(target: let __p0, index: let __p1):
            return .subscriptAccess(target: (__p0).toModel(), index: (__p1).toModel())
        case .rangeExpr(start: let __p0, end: let __p1, isInclusive: let __p2):
            return .rangeExpr(start: (__p0).toModel(), end: (__p1).toModel(), isInclusive: __p2)
        case .rangeSlice(target: let __p0, start: let __p1, end: let __p2, isInclusive: let __p3):
            return .rangeSlice(target: (__p0).toModel(), start: (__p1).map { __v130 in (__v130).toModel() }, end: (__p2).map { __v131 in (__v131).toModel() }, isInclusive: __p3)
        case .intrinsicCall(name: let __p0, typeArgs: let __p1, args: let __p2):
            return .intrinsicCall(name: __p0, typeArgs: (__p1).map { __v132 in (__v132).toModel() }, args: (__p2).map { __v133 in (__v133).toModel() })
        case .constructBuffer(elements: let __p0, capacity: let __p1):
            return .constructBuffer(elements: (__p0).map { __v134 in (__v134).toModel() }, capacity: __p1)
        case .constructObjectDirect(typeName: let __p0, fields: let __p1):
            return .constructObjectDirect(typeName: __p0, fields: (__p1).map { __v135 in (__v135).toModel() })
        case .comptimeExpr(let __p0):
            return .comptimeExpr((__p0).toModel())
        case .compileError(let __p0):
            return .compileError((__p0).toModel())
        case .reflectCall(method: let __p0, targetType: let __p1, args: let __p2):
            return .reflectCall(method: __p0, targetType: (__p1).map { __v136 in (__v136).toModel() }, args: (__p2).map { __v137 in (__v137).toModel() })
        case .take(let __p0):
            return .take((__p0).toModel())
        case .mutBorrow(let __p0):
            return .mutBorrow((__p0).toModel())
        case .allocPointer(kind: let __p0, value: let __p1):
            return .allocPointer(kind: (__p0).toModel(), value: (__p1).toModel())
        case .convertPointer(kind: let __p0, expr: let __p1):
            return .convertPointer(kind: (__p0).toModel(), expr: (__p1).toModel())
        case .invocation(let __p0):
            return .invocation((__p0).toModel())
        case .createInvocation(functionName: let __p0, args: let __p1, movedVars: let __p2, defaultArgIndices: let __p3):
            return .createInvocation(functionName: __p0, args: (__p1).map { __v138 in (__v138).toModel() }, movedVars: (__p2).map { __v139 in (__v139).toModel() }, defaultArgIndices: __p3)
        case .tryExpr(let __p0, targetResultType: let __p1):
            return .tryExpr((__p0).toModel(), targetResultType: __p1)
        case .closureExpr(annotations: let __p0, captures: let __p1, params: let __p2, returnType: let __p3, isSingleExprBody: let __p4, body: let __p5):
            return .closureExpr(annotations: (__p0).toModel(), captures: (__p1).map { __v140 in (__v140).toModel() }, params: (__p2).map { __v141 in (__v141).toModel() }, returnType: (__p3).map { __v142 in (__v142).toModel() }, isSingleExprBody: __p4, body: (__p5).map { __v143 in (__v143).toModel() })
        case .loweredClosure(name: let __p0, annotations: let __p1, captures: let __p2, params: let __p3, returnType: let __p4, body: let __p5):
            return .loweredClosure(name: __p0, annotations: (__p1).toModel(), captures: (__p2).map { __v144 in (__v144).toModel() }, params: (__p3).map { __v145 in (__v145).toModel() }, returnType: (__p4).toModel(), body: (__p5).map { __v146 in (__v146).toModel() })
        case .optionalTake(target: let __p0, unionType: let __p1):
            return .optionalTake(target: (__p0).toModel(), unionType: (__p1).toModel())
        }
    }
}

extension ComptimeIfBranch {
    func toCacheDTO() -> LilaCacheComptimeIfBranchDTO {
        LilaCacheComptimeIfBranchDTO(
            condition: (self.condition).toCacheDTO(),
            body: (self.body).map { __v147 in (__v147).toCacheDTO() },
            conditionSpan: (self.conditionSpan).map { __v148 in (__v148).toCacheDTO() }
        )
    }
}

extension LilaCacheComptimeIfBranchDTO {
    func toModel() -> ComptimeIfBranch {
        ComptimeIfBranch(
            condition: (self.condition).toModel(),
            body: (self.body).map { __v149 in (__v149).toModel() },
            conditionSpan: (self.conditionSpan).map { __v150 in (__v150).toModel() }
        )
    }
}

extension WherePrefixRewrite {
    func toCacheDTO() -> LilaCacheWherePrefixRewriteDTO {
        LilaCacheWherePrefixRewriteDTO(
            from: self.from,
            to: self.to
        )
    }
}

extension LilaCacheWherePrefixRewriteDTO {
    func toModel() -> WherePrefixRewrite {
        WherePrefixRewrite(
            from: self.from,
            to: self.to
        )
    }
}

extension ComptimeIfPayload {
    func toCacheDTO() -> LilaCacheComptimeIfPayloadDTO {
        LilaCacheComptimeIfPayloadDTO(
            branches: (self.branches).map { __v151 in (__v151).toCacheDTO() },
            elseBranch: (self.elseBranch).map { __v152 in (__v152).map { __v153 in (__v153).toCacheDTO() } },
            stmtSpan: (self.stmtSpan).map { __v154 in (__v154).toCacheDTO() },
            resolutionContextID: self.resolutionContextID,
            typeSubstitutions: Dictionary(uniqueKeysWithValues: (self.typeSubstitutions).map { (__v155, __v156) in (__v155, (__v156).toCacheDTO()) }),
            selfTypeSubstitution: (self.selfTypeSubstitution).map { __v157 in (__v157).toCacheDTO() },
            wherePrefixRewrites: (self.wherePrefixRewrites).map { __v158 in (__v158).toCacheDTO() },
            localNominalMonoPrefix: self.localNominalMonoPrefix
        )
    }
}

extension LilaCacheComptimeIfPayloadDTO {
    func toModel() -> ComptimeIfPayload {
        ComptimeIfPayload(
            branches: (self.branches).map { __v159 in (__v159).toModel() },
            elseBranch: (self.elseBranch).map { __v160 in (__v160).map { __v161 in (__v161).toModel() } },
            stmtSpan: (self.stmtSpan).map { __v162 in (__v162).toModel() },
            resolutionContextID: self.resolutionContextID,
            typeSubstitutions: Dictionary(uniqueKeysWithValues: (self.typeSubstitutions).map { (__v163, __v164) in (__v163, (__v164).toModel()) }),
            selfTypeSubstitution: (self.selfTypeSubstitution).map { __v165 in (__v165).toModel() },
            wherePrefixRewrites: (self.wherePrefixRewrites).map { __v166 in (__v166).toModel() },
            localNominalMonoPrefix: self.localNominalMonoPrefix
        )
    }
}

extension ComptimeMatchPayload {
    func toCacheDTO() -> LilaCacheComptimeMatchPayloadDTO {
        LilaCacheComptimeMatchPayloadDTO(
            subject: (self.subject).toCacheDTO(),
            arms: (self.arms).map { __v167 in (__v167).toCacheDTO() },
            stmtSpan: (self.stmtSpan).map { __v168 in (__v168).toCacheDTO() },
            subjectSpan: (self.subjectSpan).map { __v169 in (__v169).toCacheDTO() },
            armPatternSpans: (self.armPatternSpans).map { __v170 in (__v170).map { __v171 in (__v171).toCacheDTO() } },
            armGuardSpans: (self.armGuardSpans).map { __v172 in (__v172).map { __v173 in (__v173).toCacheDTO() } },
            resolutionContextID: self.resolutionContextID,
            typeSubstitutions: Dictionary(uniqueKeysWithValues: (self.typeSubstitutions).map { (__v174, __v175) in (__v174, (__v175).toCacheDTO()) }),
            selfTypeSubstitution: (self.selfTypeSubstitution).map { __v176 in (__v176).toCacheDTO() },
            wherePrefixRewrites: (self.wherePrefixRewrites).map { __v177 in (__v177).toCacheDTO() },
            localNominalMonoPrefix: self.localNominalMonoPrefix
        )
    }
}

extension LilaCacheComptimeMatchPayloadDTO {
    func toModel() -> ComptimeMatchPayload {
        ComptimeMatchPayload(
            subject: (self.subject).toModel(),
            arms: (self.arms).map { __v178 in (__v178).toModel() },
            stmtSpan: (self.stmtSpan).map { __v179 in (__v179).toModel() },
            subjectSpan: (self.subjectSpan).map { __v180 in (__v180).toModel() },
            armPatternSpans: (self.armPatternSpans).map { __v181 in (__v181).map { __v182 in (__v182).toModel() } },
            armGuardSpans: (self.armGuardSpans).map { __v183 in (__v183).map { __v184 in (__v184).toModel() } },
            resolutionContextID: self.resolutionContextID,
            typeSubstitutions: Dictionary(uniqueKeysWithValues: (self.typeSubstitutions).map { (__v185, __v186) in (__v185, (__v186).toModel()) }),
            selfTypeSubstitution: (self.selfTypeSubstitution).map { __v187 in (__v187).toModel() },
            wherePrefixRewrites: (self.wherePrefixRewrites).map { __v188 in (__v188).toModel() },
            localNominalMonoPrefix: self.localNominalMonoPrefix
        )
    }
}

extension LilaStmt {
    func toCacheDTO() -> LilaCacheLilaStmtDTO {
        switch self {
        case .strictnessDirective(let __p0):
            return .strictnessDirective((__p0).toCacheDTO())
        case .documented(doc: let __p0, stmt: let __p1):
            return .documented(doc: __p0, stmt: (__p1).toCacheDTO())
        case .moduleHeader(visibility: let __p0, path: let __p1):
            return .moduleHeader(visibility: (__p0).map { __v189 in (__v189).toCacheDTO() }, path: __p1)
        case .moduleDecl(visibility: let __p0, path: let __p1, body: let __p2, strictness: let __p3):
            return .moduleDecl(visibility: (__p0).toCacheDTO(), path: __p1, body: (__p2).map { __v190 in (__v190).toCacheDTO() }, strictness: (__p3).map { __v191 in (__v191).toCacheDTO() })
        case .openDecl(isPublic: let __p0, path: let __p1, kind: let __p2):
            return .openDecl(isPublic: __p0, path: __p1, kind: (__p2).toCacheDTO())
        case .letDecl(visibility: let __p0, name: let __p1, type: let __p2, value: let __p3):
            return .letDecl(visibility: (__p0).toCacheDTO(), name: __p1, type: (__p2).map { __v192 in (__v192).toCacheDTO() }, value: (__p3).toCacheDTO())
        case .letDestructure(visibility: let __p0, pattern: let __p1, type: let __p2, value: let __p3):
            return .letDestructure(visibility: (__p0).toCacheDTO(), pattern: (__p1).toCacheDTO(), type: (__p2).map { __v193 in (__v193).toCacheDTO() }, value: (__p3).toCacheDTO())
        case .varDecl(name: let __p0, type: let __p1, value: let __p2):
            return .varDecl(name: __p0, type: (__p1).map { __v194 in (__v194).toCacheDTO() }, value: (__p2).toCacheDTO())
        case .assignment(name: let __p0, value: let __p1):
            return .assignment(name: __p0, value: (__p1).toCacheDTO())
        case .memberAssignment(target: let __p0, member: let __p1, value: let __p2):
            return .memberAssignment(target: (__p0).toCacheDTO(), member: __p1, value: (__p2).toCacheDTO())
        case .subscriptAssignment(target: let __p0, index: let __p1, value: let __p2):
            return .subscriptAssignment(target: (__p0).toCacheDTO(), index: (__p1).toCacheDTO(), value: (__p2).toCacheDTO())
        case .ifElse(cond: let __p0, thenBranch: let __p1, elseBranch: let __p2, isElseIf: let __p3):
            return .ifElse(cond: (__p0).toCacheDTO(), thenBranch: (__p1).map { __v195 in (__v195).toCacheDTO() }, elseBranch: (__p2).map { __v196 in (__v196).map { __v197 in (__v197).toCacheDTO() } }, isElseIf: __p3)
        case .whileLoop(cond: let __p0, body: let __p1):
            return .whileLoop(cond: (__p0).toCacheDTO(), body: (__p1).map { __v198 in (__v198).toCacheDTO() })
        case .forLoop(varName: let __p0, start: let __p1, end: let __p2, body: let __p3):
            return .forLoop(varName: __p0, start: (__p1).toCacheDTO(), end: (__p2).toCacheDTO(), body: (__p3).map { __v199 in (__v199).toCacheDTO() })
        case .forRangeLoop(varName: let __p0, start: let __p1, end: let __p2, isInclusive: let __p3, body: let __p4):
            return .forRangeLoop(varName: __p0, start: (__p1).toCacheDTO(), end: (__p2).toCacheDTO(), isInclusive: __p3, body: (__p4).map { __v200 in (__v200).toCacheDTO() })
        case .forEachLoop(varName: let __p0, mode: let __p1, collection: let __p2, body: let __p3):
            return .forEachLoop(varName: __p0, mode: (__p1).toCacheDTO(), collection: (__p2).toCacheDTO(), body: (__p3).map { __v201 in (__v201).toCacheDTO() })
        case .forEachPatternLoop(pattern: let __p0, mode: let __p1, collection: let __p2, body: let __p3):
            return .forEachPatternLoop(pattern: (__p0).toCacheDTO(), mode: (__p1).toCacheDTO(), collection: (__p2).toCacheDTO(), body: (__p3).map { __v202 in (__v202).toCacheDTO() })
        case .breakStmt:
            return .breakStmt
        case .continueStmt:
            return .continueStmt
        case .funcDecl(visibility: let __p0, annotations: let __p1, isComptime: let __p2, name: let __p3, typeParams: let __p4, params: let __p5, returnType: let __p6, isSingleExprBody: let __p7, body: let __p8, whereDecls: let __p9):
            return .funcDecl(visibility: (__p0).toCacheDTO(), annotations: (__p1).toCacheDTO(), isComptime: __p2, name: __p3, typeParams: (__p4).map { __v203 in (__v203).toCacheDTO() }, params: (__p5).map { __v204 in (__v204).toCacheDTO() }, returnType: (__p6).toCacheDTO(), isSingleExprBody: __p7, body: (__p8).map { __v205 in (__v205).toCacheDTO() }, whereDecls: (__p9).map { __v206 in (__v206).toCacheDTO() })
        case .returnStmt(let __p0):
            return .returnStmt((__p0).map { __v207 in (__v207).toCacheDTO() })
        case .block(let __p0):
            return .block((__p0).map { __v208 in (__v208).toCacheDTO() })
        case .structDecl(visibility: let __p0, isLocal: let __p1, name: let __p2, typeParams: let __p3, conformances: let __p4, fields: let __p5, deinitBody: let __p6):
            return .structDecl(visibility: (__p0).toCacheDTO(), isLocal: __p1, name: __p2, typeParams: (__p3).map { __v209 in (__v209).toCacheDTO() }, conformances: (__p4).map { __v210 in (__v210).toCacheDTO() }, fields: (__p5).map { __v211 in (__v211).toCacheDTO() }, deinitBody: (__p6).map { __v212 in (__v212).map { __v213 in (__v213).toCacheDTO() } })
        case .unionDecl(visibility: let __p0, annotations: let __p1, name: let __p2, typeParams: let __p3, conformances: let __p4, variants: let __p5, associatedTypes: let __p6, methods: let __p7, operators: let __p8):
            return .unionDecl(visibility: (__p0).toCacheDTO(), annotations: (__p1).toCacheDTO(), name: __p2, typeParams: (__p3).map { __v214 in (__v214).toCacheDTO() }, conformances: (__p4).map { __v215 in (__v215).toCacheDTO() }, variants: (__p5).map { __v216 in (__v216).toCacheDTO() }, associatedTypes: (__p6).map { __v217 in (__v217).toCacheDTO() }, methods: (__p7).map { __v218 in (__v218).toCacheDTO() }, operators: (__p8).map { __v219 in (__v219).toCacheDTO() })
        case .matchStmt(subject: let __p0, arms: let __p1):
            return .matchStmt(subject: (__p0).toCacheDTO(), arms: (__p1).map { __v220 in (__v220).toCacheDTO() })
        case .objectDecl(visibility: let __p0, annotations: let __p1, isSynchronized: let __p2, isIsolated: let __p3, isLocal: let __p4, name: let __p5, typeParams: let __p6, conformances: let __p7, associatedTypes: let __p8, fields: let __p9, initializer: let __p10, deinitDecl: let __p11, methods: let __p12, operators: let __p13, whereDecls: let __p14):
            return .objectDecl(visibility: (__p0).toCacheDTO(), annotations: (__p1).toCacheDTO(), isSynchronized: __p2, isIsolated: __p3, isLocal: __p4, name: __p5, typeParams: (__p6).map { __v221 in (__v221).toCacheDTO() }, conformances: (__p7).map { __v222 in (__v222).toCacheDTO() }, associatedTypes: (__p8).map { __v223 in (__v223).toCacheDTO() }, fields: (__p9).map { __v224 in (__v224).toCacheDTO() }, initializer: (__p10).map { __v225 in (__v225).toCacheDTO() }, deinitDecl: (__p11).map { __v226 in (__v226).toCacheDTO() }, methods: (__p12).map { __v227 in (__v227).toCacheDTO() }, operators: (__p13).map { __v228 in (__v228).toCacheDTO() }, whereDecls: (__p14).map { __v229 in (__v229).toCacheDTO() })
        case .newtypeDecl(visibility: let __p0, name: let __p1, underlyingType: let __p2, conformances: let __p3):
            return .newtypeDecl(visibility: (__p0).toCacheDTO(), name: __p1, underlyingType: (__p2).toCacheDTO(), conformances: (__p3).map { __v230 in (__v230).toCacheDTO() })
        case .aliasDecl(visibility: let __p0, name: let __p1, target: let __p2):
            return .aliasDecl(visibility: (__p0).toCacheDTO(), name: __p1, target: __p2)
        case .aliasTypeDecl(visibility: let __p0, name: let __p1, targetType: let __p2):
            return .aliasTypeDecl(visibility: (__p0).toCacheDTO(), name: __p1, targetType: (__p2).toCacheDTO())
        case .genericAliasDecl(visibility: let __p0, name: let __p1, typeParams: let __p2, targetType: let __p3):
            return .genericAliasDecl(visibility: (__p0).toCacheDTO(), name: __p1, typeParams: (__p2).map { __v231 in (__v231).toCacheDTO() }, targetType: (__p3).toCacheDTO())
        case .typespecDecl(visibility: let __p0, name: let __p1, isSealed: let __p2, typeParams: let __p3, permittedTypes: let __p4, body: let __p5):
            return .typespecDecl(visibility: (__p0).toCacheDTO(), name: __p1, isSealed: __p2, typeParams: (__p3).map { __v232 in (__v232).toCacheDTO() }, permittedTypes: __p4, body: (__p5).map { __v233 in (__v233).toCacheDTO() })
        case .comptimeBlock(let __p0):
            return .comptimeBlock((__p0).map { __v234 in (__v234).toCacheDTO() })
        case .comptimeIf(let __p0):
            return .comptimeIf((__p0).toCacheDTO())
        case .comptimeMatch(let __p0):
            return .comptimeMatch((__p0).toCacheDTO())
        case .closureDecl(annotations: let __p0, name: let __p1, captures: let __p2, params: let __p3, returnType: let __p4, isSingleExprBody: let __p5, body: let __p6, whereDecls: let __p7):
            return .closureDecl(annotations: (__p0).toCacheDTO(), name: __p1, captures: (__p2).map { __v235 in (__v235).toCacheDTO() }, params: (__p3).map { __v236 in (__v236).toCacheDTO() }, returnType: (__p4).map { __v237 in (__v237).toCacheDTO() }, isSingleExprBody: __p5, body: (__p6).map { __v238 in (__v238).toCacheDTO() }, whereDecls: (__p7).map { __v239 in (__v239).toCacheDTO() })
        case .stmtWithWhere(stmt: let __p0, whereDecls: let __p1):
            return .stmtWithWhere(stmt: (__p0).toCacheDTO(), whereDecls: (__p1).map { __v240 in (__v240).toCacheDTO() })
        case .expr(let __p0):
            return .expr((__p0).toCacheDTO())
        }
    }
}

extension LilaCacheLilaStmtDTO {
    func toModel() -> LilaStmt {
        switch self {
        case .strictnessDirective(let __p0):
            return .strictnessDirective((__p0).toModel())
        case .documented(doc: let __p0, stmt: let __p1):
            return .documented(doc: __p0, stmt: (__p1).toModel())
        case .moduleHeader(visibility: let __p0, path: let __p1):
            return .moduleHeader(visibility: (__p0).map { __v241 in (__v241).toModel() }, path: __p1)
        case .moduleDecl(visibility: let __p0, path: let __p1, body: let __p2, strictness: let __p3):
            return .moduleDecl(visibility: (__p0).toModel(), path: __p1, body: (__p2).map { __v242 in (__v242).toModel() }, strictness: (__p3).map { __v243 in (__v243).toModel() })
        case .openDecl(isPublic: let __p0, path: let __p1, kind: let __p2):
            return .openDecl(isPublic: __p0, path: __p1, kind: (__p2).toModel())
        case .letDecl(visibility: let __p0, name: let __p1, type: let __p2, value: let __p3):
            return .letDecl(visibility: (__p0).toModel(), name: __p1, type: (__p2).map { __v244 in (__v244).toModel() }, value: (__p3).toModel())
        case .letDestructure(visibility: let __p0, pattern: let __p1, type: let __p2, value: let __p3):
            return .letDestructure(visibility: (__p0).toModel(), pattern: (__p1).toModel(), type: (__p2).map { __v245 in (__v245).toModel() }, value: (__p3).toModel())
        case .varDecl(name: let __p0, type: let __p1, value: let __p2):
            return .varDecl(name: __p0, type: (__p1).map { __v246 in (__v246).toModel() }, value: (__p2).toModel())
        case .assignment(name: let __p0, value: let __p1):
            return .assignment(name: __p0, value: (__p1).toModel())
        case .memberAssignment(target: let __p0, member: let __p1, value: let __p2):
            return .memberAssignment(target: (__p0).toModel(), member: __p1, value: (__p2).toModel())
        case .subscriptAssignment(target: let __p0, index: let __p1, value: let __p2):
            return .subscriptAssignment(target: (__p0).toModel(), index: (__p1).toModel(), value: (__p2).toModel())
        case .ifElse(cond: let __p0, thenBranch: let __p1, elseBranch: let __p2, isElseIf: let __p3):
            return .ifElse(cond: (__p0).toModel(), thenBranch: (__p1).map { __v247 in (__v247).toModel() }, elseBranch: (__p2).map { __v248 in (__v248).map { __v249 in (__v249).toModel() } }, isElseIf: __p3)
        case .whileLoop(cond: let __p0, body: let __p1):
            return .whileLoop(cond: (__p0).toModel(), body: (__p1).map { __v250 in (__v250).toModel() })
        case .forLoop(varName: let __p0, start: let __p1, end: let __p2, body: let __p3):
            return .forLoop(varName: __p0, start: (__p1).toModel(), end: (__p2).toModel(), body: (__p3).map { __v251 in (__v251).toModel() })
        case .forRangeLoop(varName: let __p0, start: let __p1, end: let __p2, isInclusive: let __p3, body: let __p4):
            return .forRangeLoop(varName: __p0, start: (__p1).toModel(), end: (__p2).toModel(), isInclusive: __p3, body: (__p4).map { __v252 in (__v252).toModel() })
        case .forEachLoop(varName: let __p0, mode: let __p1, collection: let __p2, body: let __p3):
            return .forEachLoop(varName: __p0, mode: (__p1).toModel(), collection: (__p2).toModel(), body: (__p3).map { __v253 in (__v253).toModel() })
        case .forEachPatternLoop(pattern: let __p0, mode: let __p1, collection: let __p2, body: let __p3):
            return .forEachPatternLoop(pattern: (__p0).toModel(), mode: (__p1).toModel(), collection: (__p2).toModel(), body: (__p3).map { __v254 in (__v254).toModel() })
        case .breakStmt:
            return .breakStmt
        case .continueStmt:
            return .continueStmt
        case .funcDecl(visibility: let __p0, annotations: let __p1, isComptime: let __p2, name: let __p3, typeParams: let __p4, params: let __p5, returnType: let __p6, isSingleExprBody: let __p7, body: let __p8, whereDecls: let __p9):
            return .funcDecl(visibility: (__p0).toModel(), annotations: (__p1).toModel(), isComptime: __p2, name: __p3, typeParams: (__p4).map { __v255 in (__v255).toModel() }, params: (__p5).map { __v256 in (__v256).toModel() }, returnType: (__p6).toModel(), isSingleExprBody: __p7, body: (__p8).map { __v257 in (__v257).toModel() }, whereDecls: (__p9).map { __v258 in (__v258).toModel() })
        case .returnStmt(let __p0):
            return .returnStmt((__p0).map { __v259 in (__v259).toModel() })
        case .block(let __p0):
            return .block((__p0).map { __v260 in (__v260).toModel() })
        case .structDecl(visibility: let __p0, isLocal: let __p1, name: let __p2, typeParams: let __p3, conformances: let __p4, fields: let __p5, deinitBody: let __p6):
            return .structDecl(visibility: (__p0).toModel(), isLocal: __p1, name: __p2, typeParams: (__p3).map { __v261 in (__v261).toModel() }, conformances: (__p4).map { __v262 in (__v262).toModel() }, fields: (__p5).map { __v263 in (__v263).toModel() }, deinitBody: (__p6).map { __v264 in (__v264).map { __v265 in (__v265).toModel() } })
        case .unionDecl(visibility: let __p0, annotations: let __p1, name: let __p2, typeParams: let __p3, conformances: let __p4, variants: let __p5, associatedTypes: let __p6, methods: let __p7, operators: let __p8):
            return .unionDecl(visibility: (__p0).toModel(), annotations: (__p1).toModel(), name: __p2, typeParams: (__p3).map { __v266 in (__v266).toModel() }, conformances: (__p4).map { __v267 in (__v267).toModel() }, variants: (__p5).map { __v268 in (__v268).toModel() }, associatedTypes: (__p6).map { __v269 in (__v269).toModel() }, methods: (__p7).map { __v270 in (__v270).toModel() }, operators: (__p8).map { __v271 in (__v271).toModel() })
        case .matchStmt(subject: let __p0, arms: let __p1):
            return .matchStmt(subject: (__p0).toModel(), arms: (__p1).map { __v272 in (__v272).toModel() })
        case .objectDecl(visibility: let __p0, annotations: let __p1, isSynchronized: let __p2, isIsolated: let __p3, isLocal: let __p4, name: let __p5, typeParams: let __p6, conformances: let __p7, associatedTypes: let __p8, fields: let __p9, initializer: let __p10, deinitDecl: let __p11, methods: let __p12, operators: let __p13, whereDecls: let __p14):
            return .objectDecl(visibility: (__p0).toModel(), annotations: (__p1).toModel(), isSynchronized: __p2, isIsolated: __p3, isLocal: __p4, name: __p5, typeParams: (__p6).map { __v273 in (__v273).toModel() }, conformances: (__p7).map { __v274 in (__v274).toModel() }, associatedTypes: (__p8).map { __v275 in (__v275).toModel() }, fields: (__p9).map { __v276 in (__v276).toModel() }, initializer: (__p10).map { __v277 in (__v277).toModel() }, deinitDecl: (__p11).map { __v278 in (__v278).toModel() }, methods: (__p12).map { __v279 in (__v279).toModel() }, operators: (__p13).map { __v280 in (__v280).toModel() }, whereDecls: (__p14).map { __v281 in (__v281).toModel() })
        case .newtypeDecl(visibility: let __p0, name: let __p1, underlyingType: let __p2, conformances: let __p3):
            return .newtypeDecl(visibility: (__p0).toModel(), name: __p1, underlyingType: (__p2).toModel(), conformances: (__p3).map { __v282 in (__v282).toModel() })
        case .aliasDecl(visibility: let __p0, name: let __p1, target: let __p2):
            return .aliasDecl(visibility: (__p0).toModel(), name: __p1, target: __p2)
        case .aliasTypeDecl(visibility: let __p0, name: let __p1, targetType: let __p2):
            return .aliasTypeDecl(visibility: (__p0).toModel(), name: __p1, targetType: (__p2).toModel())
        case .genericAliasDecl(visibility: let __p0, name: let __p1, typeParams: let __p2, targetType: let __p3):
            return .genericAliasDecl(visibility: (__p0).toModel(), name: __p1, typeParams: (__p2).map { __v283 in (__v283).toModel() }, targetType: (__p3).toModel())
        case .typespecDecl(visibility: let __p0, name: let __p1, isSealed: let __p2, typeParams: let __p3, permittedTypes: let __p4, body: let __p5):
            return .typespecDecl(visibility: (__p0).toModel(), name: __p1, isSealed: __p2, typeParams: (__p3).map { __v284 in (__v284).toModel() }, permittedTypes: __p4, body: (__p5).map { __v285 in (__v285).toModel() })
        case .comptimeBlock(let __p0):
            return .comptimeBlock((__p0).map { __v286 in (__v286).toModel() })
        case .comptimeIf(let __p0):
            return .comptimeIf((__p0).toModel())
        case .comptimeMatch(let __p0):
            return .comptimeMatch((__p0).toModel())
        case .closureDecl(annotations: let __p0, name: let __p1, captures: let __p2, params: let __p3, returnType: let __p4, isSingleExprBody: let __p5, body: let __p6, whereDecls: let __p7):
            return .closureDecl(annotations: (__p0).toModel(), name: __p1, captures: (__p2).map { __v287 in (__v287).toModel() }, params: (__p3).map { __v288 in (__v288).toModel() }, returnType: (__p4).map { __v289 in (__v289).toModel() }, isSingleExprBody: __p5, body: (__p6).map { __v290 in (__v290).toModel() }, whereDecls: (__p7).map { __v291 in (__v291).toModel() })
        case .stmtWithWhere(stmt: let __p0, whereDecls: let __p1):
            return .stmtWithWhere(stmt: (__p0).toModel(), whereDecls: (__p1).map { __v292 in (__v292).toModel() })
        case .expr(let __p0):
            return .expr((__p0).toModel())
        }
    }
}

extension LilaUnaryOp {
    func toCacheDTO() -> LilaCacheLilaUnaryOpDTO {
        switch self {
        case .negate:
            return .negate
        case .not:
            return .not
        case .bitNot:
            return .bitNot
        }
    }
}

extension LilaCacheLilaUnaryOpDTO {
    func toModel() -> LilaUnaryOp {
        switch self {
        case .negate:
            return .negate
        case .not:
            return .not
        case .bitNot:
            return .bitNot
        }
    }
}

extension LilaBinaryOp {
    func toCacheDTO() -> LilaCacheLilaBinaryOpDTO {
        switch self {
        case .add:
            return .add
        case .subtract:
            return .subtract
        case .multiply:
            return .multiply
        case .divide:
            return .divide
        case .intDivide:
            return .intDivide
        case .intModulo:
            return .intModulo
        case .concat:
            return .concat
        case .equal:
            return .equal
        case .notEqual:
            return .notEqual
        case .lessThan:
            return .lessThan
        case .lessThanOrEqual:
            return .lessThanOrEqual
        case .greaterThan:
            return .greaterThan
        case .greaterThanOrEqual:
            return .greaterThanOrEqual
        case .logicalAnd:
            return .logicalAnd
        case .logicalOr:
            return .logicalOr
        case .logicalXor:
            return .logicalXor
        case .bitAnd:
            return .bitAnd
        case .bitOr:
            return .bitOr
        case .bitXor:
            return .bitXor
        case .shl:
            return .shl
        case .shr:
            return .shr
        }
    }
}

extension LilaCacheLilaBinaryOpDTO {
    func toModel() -> LilaBinaryOp {
        switch self {
        case .add:
            return .add
        case .subtract:
            return .subtract
        case .multiply:
            return .multiply
        case .divide:
            return .divide
        case .intDivide:
            return .intDivide
        case .intModulo:
            return .intModulo
        case .concat:
            return .concat
        case .equal:
            return .equal
        case .notEqual:
            return .notEqual
        case .lessThan:
            return .lessThan
        case .lessThanOrEqual:
            return .lessThanOrEqual
        case .greaterThan:
            return .greaterThan
        case .greaterThanOrEqual:
            return .greaterThanOrEqual
        case .logicalAnd:
            return .logicalAnd
        case .logicalOr:
            return .logicalOr
        case .logicalXor:
            return .logicalXor
        case .bitAnd:
            return .bitAnd
        case .bitOr:
            return .bitOr
        case .bitXor:
            return .bitXor
        case .shl:
            return .shl
        case .shr:
            return .shr
        }
    }
}

extension LilaOperatorSymbol {
    func toCacheDTO() -> LilaCacheLilaOperatorSymbolDTO {
        switch self {
        case .add:
            return .add
        case .subtract:
            return .subtract
        case .multiply:
            return .multiply
        case .divide:
            return .divide
        case .intDivide:
            return .intDivide
        case .intModulo:
            return .intModulo
        case .concat:
            return .concat
        case .equal:
            return .equal
        case .notEqual:
            return .notEqual
        case .lessThan:
            return .lessThan
        case .lessThanOrEqual:
            return .lessThanOrEqual
        case .greaterThan:
            return .greaterThan
        case .greaterThanOrEqual:
            return .greaterThanOrEqual
        case .not:
            return .not
        case .bitAnd:
            return .bitAnd
        case .bitOr:
            return .bitOr
        case .bitXor:
            return .bitXor
        case .bitNot:
            return .bitNot
        case .shl:
            return .shl
        case .shr:
            return .shr
        }
    }
}

extension LilaCacheLilaOperatorSymbolDTO {
    func toModel() -> LilaOperatorSymbol {
        switch self {
        case .add:
            return .add
        case .subtract:
            return .subtract
        case .multiply:
            return .multiply
        case .divide:
            return .divide
        case .intDivide:
            return .intDivide
        case .intModulo:
            return .intModulo
        case .concat:
            return .concat
        case .equal:
            return .equal
        case .notEqual:
            return .notEqual
        case .lessThan:
            return .lessThan
        case .lessThanOrEqual:
            return .lessThanOrEqual
        case .greaterThan:
            return .greaterThan
        case .greaterThanOrEqual:
            return .greaterThanOrEqual
        case .not:
            return .not
        case .bitAnd:
            return .bitAnd
        case .bitOr:
            return .bitOr
        case .bitXor:
            return .bitXor
        case .bitNot:
            return .bitNot
        case .shl:
            return .shl
        case .shr:
            return .shr
        }
    }
}

extension LilaEffect {
    func toCacheDTO() -> LilaCacheLilaEffectDTO {
        switch self {
        case .outside:
            return .outside
        case .io:
            return .io
        case .ioConsole:
            return .ioConsole
        case .ioFileSystem:
            return .ioFileSystem
        case .ioNetwork:
            return .ioNetwork
        case .environment:
            return .environment
        case .time:
            return .time
        case .random:
            return .random
        case .concurrency:
            return .concurrency
        case .channels:
            return .channels
        case .channelsSend:
            return .channelsSend
        case .channelsRecv:
            return .channelsRecv
        case .threads:
            return .threads
        case .sync:
            return .sync
        case .syncRead:
            return .syncRead
        case .syncWrite:
            return .syncWrite
        case .blocking:
            return .blocking
        case .globals:
            return .globals
        case .globalsRead:
            return .globalsRead
        case .globalsWrite:
            return .globalsWrite
        }
    }
}

extension LilaCacheLilaEffectDTO {
    func toModel() -> LilaEffect {
        switch self {
        case .outside:
            return .outside
        case .io:
            return .io
        case .ioConsole:
            return .ioConsole
        case .ioFileSystem:
            return .ioFileSystem
        case .ioNetwork:
            return .ioNetwork
        case .environment:
            return .environment
        case .time:
            return .time
        case .random:
            return .random
        case .concurrency:
            return .concurrency
        case .channels:
            return .channels
        case .channelsSend:
            return .channelsSend
        case .channelsRecv:
            return .channelsRecv
        case .threads:
            return .threads
        case .sync:
            return .sync
        case .syncRead:
            return .syncRead
        case .syncWrite:
            return .syncWrite
        case .blocking:
            return .blocking
        case .globals:
            return .globals
        case .globalsRead:
            return .globalsRead
        case .globalsWrite:
            return .globalsWrite
        }
    }
}

extension LilaEffectSet {
    func toCacheDTO() -> LilaCacheLilaEffectSetDTO {
        LilaCacheLilaEffectSetDTO(rawValue: self.rawValue)
    }
}

extension LilaCacheLilaEffectSetDTO {
    func toModel() -> LilaEffectSet {
        LilaEffectSet(
            rawValue: self.rawValue
        )
    }
}

extension LilaLifetimeSource {
    func toCacheDTO() -> LilaCacheLilaLifetimeSourceDTO {
        LilaCacheLilaLifetimeSourceDTO(
            isMutable: self.isMutable,
            isCopy: self.isCopy,
            isImmortal: self.isImmortal,
            paramName: self.paramName
        )
    }
}

extension LilaCacheLilaLifetimeSourceDTO {
    func toModel() -> LilaLifetimeSource {
        LilaLifetimeSource(
            isMutable: self.isMutable,
            isCopy: self.isCopy,
            isImmortal: self.isImmortal,
            paramName: self.paramName
        )
    }
}

extension LilaAnnotations {
    func toCacheDTO() -> LilaCacheLilaAnnotationsDTO {
        LilaCacheLilaAnnotationsDTO(
            sideEffects: (self.sideEffects).map { __v293 in (__v293).toCacheDTO() },
            rawSideEffectTokens: (self.rawSideEffectTokens).map { __v294 in (__v294).map { __v295 in (__v295).toCacheDTO() } },
            forbiddenSideEffectTokens: (self.forbiddenSideEffectTokens).map { __v296 in (__v296).map { __v297 in (__v297).toCacheDTO() } },
            duplicateTierTokens: self.duplicateTierTokens,
            lifetime: (self.lifetime).map { __v298 in (__v298).map { __v299 in (__v299).toCacheDTO() } },
            rawNames: self.rawNames
        )
    }
}

extension LilaCacheLilaAnnotationsDTO {
    func toModel() -> LilaAnnotations {
        LilaAnnotations(
            sideEffects: (self.sideEffects).map { __v300 in (__v300).toModel() },
            rawSideEffectTokens: (self.rawSideEffectTokens).map { __v301 in (__v301).map { __v302 in (__v302).toModel() } },
            forbiddenSideEffectTokens: (self.forbiddenSideEffectTokens).map { __v303 in (__v303).map { __v304 in (__v304).toModel() } },
            duplicateTierTokens: self.duplicateTierTokens,
            lifetime: (self.lifetime).map { __v305 in (__v305).map { __v306 in (__v306).toModel() } },
            rawNames: self.rawNames
        )
    }
}

extension LilaStrictnessLevel {
    func toCacheDTO() -> LilaCacheLilaStrictnessLevelDTO {
        switch self {
        case .easy:
            return .easy
        case .moderate:
            return .moderate
        case .laborious:
            return .laborious
        }
    }
}

extension LilaCacheLilaStrictnessLevelDTO {
    func toModel() -> LilaStrictnessLevel {
        switch self {
        case .easy:
            return .easy
        case .moderate:
            return .moderate
        case .laborious:
            return .laborious
        }
    }
}

extension LilaReflectType {
    func toCacheDTO() -> LilaCacheLilaReflectTypeDTO {
        switch self {
        case .fieldInfo:
            return .fieldInfo
        case .variantInfo:
            return .variantInfo
        case .paramInfo:
            return .paramInfo
        case .typeInfo:
            return .typeInfo
        }
    }
}

extension LilaCacheLilaReflectTypeDTO {
    func toModel() -> LilaReflectType {
        switch self {
        case .fieldInfo:
            return .fieldInfo
        case .variantInfo:
            return .variantInfo
        case .paramInfo:
            return .paramInfo
        case .typeInfo:
            return .typeInfo
        }
    }
}

extension LilaPointerKind {
    func toCacheDTO() -> LilaCacheLilaPointerKindDTO {
        switch self {
        case .single(isMutable: let __p0):
            return .single(isMutable: __p0)
        case .multiple(isMutable: let __p0):
            return .multiple(isMutable: __p0)
        case .sync(isMutable: let __p0):
            return .sync(isMutable: __p0)
        case .local(isMutable: let __p0):
            return .local(isMutable: __p0)
        }
    }
}

extension LilaCacheLilaPointerKindDTO {
    func toModel() -> LilaPointerKind {
        switch self {
        case .single(isMutable: let __p0):
            return .single(isMutable: __p0)
        case .multiple(isMutable: let __p0):
            return .multiple(isMutable: __p0)
        case .sync(isMutable: let __p0):
            return .sync(isMutable: __p0)
        case .local(isMutable: let __p0):
            return .local(isMutable: __p0)
        }
    }
}

extension LilaType {
    func toCacheDTO() -> LilaCacheLilaTypeDTO {
        switch self {
        case .int8:
            return .int8
        case .int16:
            return .int16
        case .int32:
            return .int32
        case .int64:
            return .int64
        case .uint8:
            return .uint8
        case .uint16:
            return .uint16
        case .uint32:
            return .uint32
        case .uint64:
            return .uint64
        case .float32:
            return .float32
        case .float64:
            return .float64
        case .string:
            return .string
        case .bool:
            return .bool
        case .void:
            return .void
        case .selfType:
            return .selfType
        case .custom(let __p0):
            return .custom(__p0)
        case .generic(name: let __p0, args: let __p1):
            return .generic(name: __p0, args: (__p1).map { __v307 in (__v307).toCacheDTO() })
        case .buffer(let __p0):
            return .buffer((__p0).toCacheDTO())
        case .channelHandle(let __p0):
            return .channelHandle((__p0).toCacheDTO())
        case .pipeControlHandle:
            return .pipeControlHandle
        case .pendingHandle:
            return .pendingHandle
        case .pointer(let __p0, let __p1):
            return .pointer((__p0).toCacheDTO(), (__p1).toCacheDTO())
        case .associated(base: let __p0, member: let __p1):
            return .associated(base: (__p0).toCacheDTO(), member: __p1)
        case .tuple(let __p0):
            return .tuple((__p0).map { __v308 in (__v308).toCacheDTO() })
        case .function(params: let __p0, returnType: let __p1, effects: let __p2):
            return .function(params: (__p0).map { __v309 in (__v309).toCacheDTO() }, returnType: (__p1).toCacheDTO(), effects: (__p2).toCacheDTO())
        case .invocation(returnType: let __p0, effects: let __p1):
            return .invocation(returnType: (__p0).toCacheDTO(), effects: (__p1).toCacheDTO())
        case .threadHandle(returnType: let __p0):
            return .threadHandle(returnType: (__p0).toCacheDTO())
        case .constant(let __p0):
            return .constant((__p0).toCacheDTO())
        case .reflectDescriptor(let __p0):
            return .reflectDescriptor((__p0).toCacheDTO())
        case .localComposite(let __p0):
            return .localComposite((__p0).toCacheDTO())
        case .inferred:
            return .inferred
        }
    }
}

extension LilaCacheLilaTypeDTO {
    func toModel() -> LilaType {
        switch self {
        case .int8:
            return .int8
        case .int16:
            return .int16
        case .int32:
            return .int32
        case .int64:
            return .int64
        case .uint8:
            return .uint8
        case .uint16:
            return .uint16
        case .uint32:
            return .uint32
        case .uint64:
            return .uint64
        case .float32:
            return .float32
        case .float64:
            return .float64
        case .string:
            return .string
        case .bool:
            return .bool
        case .void:
            return .void
        case .selfType:
            return .selfType
        case .custom(let __p0):
            return .custom(__p0)
        case .generic(name: let __p0, args: let __p1):
            return .generic(name: __p0, args: (__p1).map { __v310 in (__v310).toModel() })
        case .buffer(let __p0):
            return .buffer((__p0).toModel())
        case .channelHandle(let __p0):
            return .channelHandle((__p0).toModel())
        case .pipeControlHandle:
            return .pipeControlHandle
        case .pendingHandle:
            return .pendingHandle
        case .pointer(let __p0, let __p1):
            return .pointer((__p0).toModel(), (__p1).toModel())
        case .associated(base: let __p0, member: let __p1):
            return .associated(base: (__p0).toModel(), member: __p1)
        case .tuple(let __p0):
            return .tuple((__p0).map { __v311 in (__v311).toModel() })
        case .function(params: let __p0, returnType: let __p1, effects: let __p2):
            return .function(params: (__p0).map { __v312 in (__v312).toModel() }, returnType: (__p1).toModel(), effects: (__p2).toModel())
        case .invocation(returnType: let __p0, effects: let __p1):
            return .invocation(returnType: (__p0).toModel(), effects: (__p1).toModel())
        case .threadHandle(returnType: let __p0):
            return .threadHandle(returnType: (__p0).toModel())
        case .constant(let __p0):
            return .constant((__p0).toModel())
        case .reflectDescriptor(let __p0):
            return .reflectDescriptor((__p0).toModel())
        case .localComposite(let __p0):
            return .localComposite((__p0).toModel())
        case .inferred:
            return .inferred
        }
    }
}

extension LilaConstValue {
    func toCacheDTO() -> LilaCacheLilaConstValueDTO {
        switch self {
        case .int(let __p0):
            return .int(__p0)
        case .bool(let __p0):
            return .bool(__p0)
        case .string(let __p0):
            return .string(__p0)
        case .function(let __p0):
            return .function(__p0)
        }
    }
}

extension LilaCacheLilaConstValueDTO {
    func toModel() -> LilaConstValue {
        switch self {
        case .int(let __p0):
            return .int(__p0)
        case .bool(let __p0):
            return .bool(__p0)
        case .string(let __p0):
            return .string(__p0)
        case .function(let __p0):
            return .function(__p0)
        }
    }
}

extension SourceSpan {
    func toCacheDTO() -> LilaCacheSourceSpanDTO {
        LilaCacheSourceSpanDTO(
            file: self.file,
            line: self.line,
            column: self.column,
            length: self.length,
            endLine: self.endLine,
            endColumn: self.endColumn,
            utf8Offset: self.utf8Offset
        )
    }
}

extension LilaCacheSourceSpanDTO {
    func toModel() -> SourceSpan {
        SourceSpan(
            file: self.file,
            line: self.line,
            column: self.column,
            length: self.length,
            endLine: self.endLine,
            endColumn: self.endColumn,
            utf8Offset: self.utf8Offset
        )
    }
}

extension IRType {
    func toCacheDTO() -> LilaCacheIRTypeDTO {
        switch self {
        case .int8:
            return .int8
        case .int16:
            return .int16
        case .int32:
            return .int32
        case .int64:
            return .int64
        case .uint8:
            return .uint8
        case .uint16:
            return .uint16
        case .uint32:
            return .uint32
        case .uint64:
            return .uint64
        case .float32:
            return .float32
        case .float64:
            return .float64
        case .string:
            return .string
        case .bool:
            return .bool
        case .void:
            return .void
        case .structType(let __p0):
            return .structType(__p0)
        case .objectType(let __p0):
            return .objectType(__p0)
        case .syncObjectType(let __p0):
            return .syncObjectType(__p0)
        case .unionType(let __p0):
            return .unionType(__p0)
        case .buffer(let __p0):
            return .buffer((__p0).toCacheDTO())
        case .channelHandle(let __p0):
            return .channelHandle((__p0).toCacheDTO())
        case .pipeControlHandle:
            return .pipeControlHandle
        case .pendingHandle:
            return .pendingHandle
        case .pointer(let __p0, let __p1):
            return .pointer((__p0).toCacheDTO(), (__p1).toCacheDTO())
        case .function(let __p0):
            return .function((__p0).toCacheDTO())
        case .invocation(let __p0):
            return .invocation((__p0).toCacheDTO())
        case .threadHandle(let __p0):
            return .threadHandle((__p0).toCacheDTO())
        case .reflectDescriptor(let __p0):
            return .reflectDescriptor((__p0).toCacheDTO())
        case .invocationInfo:
            return .invocationInfo
        case .ref(let __p0):
            return .ref((__p0).toCacheDTO())
        case .captureCell(let __p0):
            return .captureCell((__p0).toCacheDTO())
        }
    }
}

extension LilaCacheIRTypeDTO {
    func toModel() -> IRType {
        switch self {
        case .int8:
            return .int8
        case .int16:
            return .int16
        case .int32:
            return .int32
        case .int64:
            return .int64
        case .uint8:
            return .uint8
        case .uint16:
            return .uint16
        case .uint32:
            return .uint32
        case .uint64:
            return .uint64
        case .float32:
            return .float32
        case .float64:
            return .float64
        case .string:
            return .string
        case .bool:
            return .bool
        case .void:
            return .void
        case .structType(let __p0):
            return .structType(__p0)
        case .objectType(let __p0):
            return .objectType(__p0)
        case .syncObjectType(let __p0):
            return .syncObjectType(__p0)
        case .unionType(let __p0):
            return .unionType(__p0)
        case .buffer(let __p0):
            return .buffer((__p0).toModel())
        case .channelHandle(let __p0):
            return .channelHandle((__p0).toModel())
        case .pipeControlHandle:
            return .pipeControlHandle
        case .pendingHandle:
            return .pendingHandle
        case .pointer(let __p0, let __p1):
            return .pointer((__p0).toModel(), (__p1).toModel())
        case .function(let __p0):
            return .function((__p0).toModel())
        case .invocation(let __p0):
            return .invocation((__p0).toModel())
        case .threadHandle(let __p0):
            return .threadHandle((__p0).toModel())
        case .reflectDescriptor(let __p0):
            return .reflectDescriptor((__p0).toModel())
        case .invocationInfo:
            return .invocationInfo
        case .ref(let __p0):
            return .ref((__p0).toModel())
        case .captureCell(let __p0):
            return .captureCell((__p0).toModel())
        }
    }
}

extension IRStorageRepresentation {
    func toCacheDTO() -> LilaCacheIRStorageRepresentationDTO {
        switch self {
        case .value:
            return .value
        case .heapBox:
            return .heapBox
        case .regionHeap:
            return .regionHeap
        case .sharedHandle:
            return .sharedHandle
        case .bufferStorage:
            return .bufferStorage
        case .captureCell:
            return .captureCell
        case .closureEnv:
            return .closureEnv
        case .stringValue:
            return .stringValue
        case .reference:
            return .reference
        }
    }
}

extension LilaCacheIRStorageRepresentationDTO {
    func toModel() -> IRStorageRepresentation {
        switch self {
        case .value:
            return .value
        case .heapBox:
            return .heapBox
        case .regionHeap:
            return .regionHeap
        case .sharedHandle:
            return .sharedHandle
        case .bufferStorage:
            return .bufferStorage
        case .captureCell:
            return .captureCell
        case .closureEnv:
            return .closureEnv
        case .stringValue:
            return .stringValue
        case .reference:
            return .reference
        }
    }
}

extension IRUnionTagEncoding {
    func toCacheDTO() -> LilaCacheIRUnionTagEncodingDTO {
        switch self {
        case .uint32VariantIndex:
            return .uint32VariantIndex
        }
    }
}

extension LilaCacheIRUnionTagEncodingDTO {
    func toModel() -> IRUnionTagEncoding {
        switch self {
        case .uint32VariantIndex:
            return .uint32VariantIndex
        }
    }
}

extension IRDestructorABI {
    func toCacheDTO() -> LilaCacheIRDestructorABIDTO {
        switch self {
        case .none:
            return .none
        case .userDeinitThenFields:
            return .userDeinitThenFields
        case .synthesizedUnionDrop:
            return .synthesizedUnionDrop
        case .pointerBox:
            return .pointerBox
        case .bufferElements:
            return .bufferElements
        case .closureCaptures:
            return .closureCaptures
        case .captureCell:
            return .captureCell
        case .channelHandle:
            return .channelHandle
        case .pipeControlHandle:
            return .pipeControlHandle
        case .pendingHandle:
            return .pendingHandle
        case .invocationPayload:
            return .invocationPayload
        case .threadHandle:
            return .threadHandle
        case .valueRecord:
            return .valueRecord
        }
    }
}

extension LilaCacheIRDestructorABIDTO {
    func toModel() -> IRDestructorABI {
        switch self {
        case .none:
            return .none
        case .userDeinitThenFields:
            return .userDeinitThenFields
        case .synthesizedUnionDrop:
            return .synthesizedUnionDrop
        case .pointerBox:
            return .pointerBox
        case .bufferElements:
            return .bufferElements
        case .closureCaptures:
            return .closureCaptures
        case .captureCell:
            return .captureCell
        case .channelHandle:
            return .channelHandle
        case .pipeControlHandle:
            return .pipeControlHandle
        case .pendingHandle:
            return .pendingHandle
        case .invocationPayload:
            return .invocationPayload
        case .threadHandle:
            return .threadHandle
        case .valueRecord:
            return .valueRecord
        }
    }
}

extension IRDestructorRecord {
    func toCacheDTO() -> LilaCacheIRDestructorRecordDTO {
        LilaCacheIRDestructorRecordDTO(
            abi: (self.abi).toCacheDTO(),
            deinitFunc: self.deinitFunc,
            dropsFieldsAfterDeinit: self.dropsFieldsAfterDeinit
        )
    }
}

extension LilaCacheIRDestructorRecordDTO {
    func toModel() -> IRDestructorRecord {
        IRDestructorRecord(
            abi: (self.abi).toModel(),
            deinitFunc: self.deinitFunc,
            dropsFieldsAfterDeinit: self.dropsFieldsAfterDeinit
        )
    }
}

extension IRDropRecord {
    func toCacheDTO() -> LilaCacheIRDropRecordDTO {
        LilaCacheIRDropRecordDTO(
            type: (self.type).toCacheDTO(),
            needsDrop: self.needsDrop,
            destructor: (self.destructor).toCacheDTO(),
            representation: (self.representation).toCacheDTO(),
            bufferLayout: (self.bufferLayout).map { __v313 in (__v313).toCacheDTO() }
        )
    }
}

extension LilaCacheIRDropRecordDTO {
    func toModel() -> IRDropRecord {
        IRDropRecord(
            type: (self.type).toModel(),
            needsDrop: self.needsDrop,
            destructor: (self.destructor).toModel(),
            representation: (self.representation).toModel(),
            bufferLayout: (self.bufferLayout).map { __v314 in (__v314).toModel() }
        )
    }
}

extension IRStructSpecialKind {
    func toCacheDTO() -> LilaCacheIRStructSpecialKindDTO {
        switch self {
        case .range:
            return .range
        case .closedRange:
            return .closedRange
        }
    }
}

extension LilaCacheIRStructSpecialKindDTO {
    func toModel() -> IRStructSpecialKind {
        switch self {
        case .range:
            return .range
        case .closedRange:
            return .closedRange
        }
    }
}

extension IRStructFieldRoles {
    func toCacheDTO() -> LilaCacheIRStructFieldRolesDTO {
        LilaCacheIRStructFieldRolesDTO(
            start: self.start,
            end: self.end
        )
    }
}

extension LilaCacheIRStructFieldRolesDTO {
    func toModel() -> IRStructFieldRoles {
        IRStructFieldRoles(
            start: self.start,
            end: self.end
        )
    }
}

extension IRObjectSpecialKind {
    func toCacheDTO() -> LilaCacheIRObjectSpecialKindDTO {
        switch self {
        case .array:
            return .array
        case .fixedArray:
            return .fixedArray
        case .slice:
            return .slice
        case .mutSlice:
            return .mutSlice
        case .stringSlice:
            return .stringSlice
        case .channelEndpoint:
            return .channelEndpoint
        }
    }
}

extension LilaCacheIRObjectSpecialKindDTO {
    func toModel() -> IRObjectSpecialKind {
        switch self {
        case .array:
            return .array
        case .fixedArray:
            return .fixedArray
        case .slice:
            return .slice
        case .mutSlice:
            return .mutSlice
        case .stringSlice:
            return .stringSlice
        case .channelEndpoint:
            return .channelEndpoint
        }
    }
}

extension IRObjectFieldRoles {
    func toCacheDTO() -> LilaCacheIRObjectFieldRolesDTO {
        LilaCacheIRObjectFieldRolesDTO(
            storage: self.storage,
            length: self.length,
            capacity: self.capacity,
            buffer: self.buffer,
            offset: self.offset,
            base: self.base,
            byteOffset: self.byteOffset,
            byteLength: self.byteLength,
            handle: self.handle
        )
    }
}

extension LilaCacheIRObjectFieldRolesDTO {
    func toModel() -> IRObjectFieldRoles {
        IRObjectFieldRoles(
            storage: self.storage,
            length: self.length,
            capacity: self.capacity,
            buffer: self.buffer,
            offset: self.offset,
            base: self.base,
            byteOffset: self.byteOffset,
            byteLength: self.byteLength,
            handle: self.handle
        )
    }
}

extension IRUnionSpecialKind {
    func toCacheDTO() -> LilaCacheIRUnionSpecialKindDTO {
        switch self {
        case .optional:
            return .optional
        case .result:
            return .result
        case .fsError:
            return .fsError
        case .channelSendResult:
            return .channelSendResult
        case .channelTrySendResult:
            return .channelTrySendResult
        case .channelRecvResult:
            return .channelRecvResult
        case .channelTryRecvResult:
            return .channelTryRecvResult
        case .reflectSideEffect:
            return .reflectSideEffect
        case .reflectPointerAccess:
            return .reflectPointerAccess
        }
    }
}

extension LilaCacheIRUnionSpecialKindDTO {
    func toModel() -> IRUnionSpecialKind {
        switch self {
        case .optional:
            return .optional
        case .result:
            return .result
        case .fsError:
            return .fsError
        case .channelSendResult:
            return .channelSendResult
        case .channelTrySendResult:
            return .channelTrySendResult
        case .channelRecvResult:
            return .channelRecvResult
        case .channelTryRecvResult:
            return .channelTryRecvResult
        case .reflectSideEffect:
            return .reflectSideEffect
        case .reflectPointerAccess:
            return .reflectPointerAccess
        }
    }
}

extension IRFsErrorVariantRole {
    func toCacheDTO() -> LilaCacheIRFsErrorVariantRoleDTO {
        switch self {
        case .notFound:
            return .notFound
        case .permissionDenied:
            return .permissionDenied
        case .alreadyExists:
            return .alreadyExists
        case .isDirectory:
            return .isDirectory
        case .notDirectory:
            return .notDirectory
        case .invalidUtf8:
            return .invalidUtf8
        case .ioFailure:
            return .ioFailure
        }
    }
}

extension LilaCacheIRFsErrorVariantRoleDTO {
    func toModel() -> IRFsErrorVariantRole {
        switch self {
        case .notFound:
            return .notFound
        case .permissionDenied:
            return .permissionDenied
        case .alreadyExists:
            return .alreadyExists
        case .isDirectory:
            return .isDirectory
        case .notDirectory:
            return .notDirectory
        case .invalidUtf8:
            return .invalidUtf8
        case .ioFailure:
            return .ioFailure
        }
    }
}

extension IRReflectSideEffectVariantRole {
    func toCacheDTO() -> LilaCacheIRReflectSideEffectVariantRoleDTO {
        switch self {
        case .pure:
            return .pure
        case .contained:
            return .contained
        case .effect(let __p0):
            return .effect((__p0).toCacheDTO())
        case .unknown:
            return .unknown
        }
    }
}

extension LilaCacheIRReflectSideEffectVariantRoleDTO {
    func toModel() -> IRReflectSideEffectVariantRole {
        switch self {
        case .pure:
            return .pure
        case .contained:
            return .contained
        case .effect(let __p0):
            return .effect((__p0).toModel())
        case .unknown:
            return .unknown
        }
    }
}

extension IRUnionVariantRoles {
    func toCacheDTO() -> LilaCacheIRUnionVariantRolesDTO {
        LilaCacheIRUnionVariantRolesDTO(
            some: self.some,
            none: self.none,
            ok: self.ok,
            err: self.err,
            sent: self.sent,
            full: self.full,
            disconnected: self.disconnected,
            value: self.value,
            empty: self.empty,
            closed: self.closed,
            pure: self.pure,
            contained: self.contained,
            single: self.single,
            multiple: self.multiple,
            sync: self.sync,
            isolated: self.isolated,
            local: self.local,
            notAPointer: self.notAPointer,
            fsErrorRoles: (self.fsErrorRoles).map { __v315 in (__v315).map { __v316 in (__v316).toCacheDTO() } },
            reflectSideEffectRoles: (self.reflectSideEffectRoles).map { __v317 in (__v317).toCacheDTO() },
            channelElementType: (self.channelElementType).map { __v318 in (__v318).toCacheDTO() }
        )
    }
}

extension LilaCacheIRUnionVariantRolesDTO {
    func toModel() -> IRUnionVariantRoles {
        IRUnionVariantRoles(
            some: self.some,
            none: self.none,
            ok: self.ok,
            err: self.err,
            sent: self.sent,
            full: self.full,
            disconnected: self.disconnected,
            value: self.value,
            empty: self.empty,
            closed: self.closed,
            pure: self.pure,
            contained: self.contained,
            single: self.single,
            multiple: self.multiple,
            sync: self.sync,
            isolated: self.isolated,
            local: self.local,
            notAPointer: self.notAPointer,
            fsErrorRoles: (self.fsErrorRoles).map { __v319 in (__v319).map { __v320 in (__v320).toModel() } },
            reflectSideEffectRoles: (self.reflectSideEffectRoles).map { __v321 in (__v321).toModel() },
            channelElementType: (self.channelElementType).map { __v322 in (__v322).toModel() }
        )
    }
}

extension IRBufferDropStrategy {
    func toCacheDTO() -> LilaCacheIRBufferDropStrategyDTO {
        switch self {
        case .none:
            return .none
        case .traverseElements:
            return .traverseElements
        }
    }
}

extension LilaCacheIRBufferDropStrategyDTO {
    func toModel() -> IRBufferDropStrategy {
        switch self {
        case .none:
            return .none
        case .traverseElements:
            return .traverseElements
        }
    }
}

extension IRBufferLayout {
    func toCacheDTO() -> LilaCacheIRBufferLayoutDTO {
        LilaCacheIRBufferLayoutDTO(
            elementType: (self.elementType).toCacheDTO(),
            elementSize: self.elementSize,
            elementAlignment: self.elementAlignment,
            elementNeedsDrop: self.elementNeedsDrop,
            elementDestructor: (self.elementDestructor).toCacheDTO(),
            skipsUninitializedSlots: self.skipsUninitializedSlots,
            dropStrategy: (self.dropStrategy).toCacheDTO()
        )
    }
}

extension LilaCacheIRBufferLayoutDTO {
    func toModel() -> IRBufferLayout {
        IRBufferLayout(
            elementType: (self.elementType).toModel(),
            elementSize: self.elementSize,
            elementAlignment: self.elementAlignment,
            elementNeedsDrop: self.elementNeedsDrop,
            elementDestructor: (self.elementDestructor).toModel(),
            skipsUninitializedSlots: self.skipsUninitializedSlots,
            dropStrategy: (self.dropStrategy).toModel()
        )
    }
}

extension IRBuiltinLayoutKind {
    func toCacheDTO() -> LilaCacheIRBuiltinLayoutKindDTO {
        switch self {
        case .string:
            return .string
        case .buffer:
            return .buffer
        case .channelHandle:
            return .channelHandle
        case .pipeControlHandle:
            return .pipeControlHandle
        case .pendingHandle:
            return .pendingHandle
        case .invocationPayload:
            return .invocationPayload
        case .closure:
            return .closure
        case .captureCell:
            return .captureCell
        case .invocation:
            return .invocation
        case .threadHandle:
            return .threadHandle
        case .ref:
            return .ref
        case .invocationInfo:
            return .invocationInfo
        }
    }
}

extension LilaCacheIRBuiltinLayoutKindDTO {
    func toModel() -> IRBuiltinLayoutKind {
        switch self {
        case .string:
            return .string
        case .buffer:
            return .buffer
        case .channelHandle:
            return .channelHandle
        case .pipeControlHandle:
            return .pipeControlHandle
        case .pendingHandle:
            return .pendingHandle
        case .invocationPayload:
            return .invocationPayload
        case .closure:
            return .closure
        case .captureCell:
            return .captureCell
        case .invocation:
            return .invocation
        case .threadHandle:
            return .threadHandle
        case .ref:
            return .ref
        case .invocationInfo:
            return .invocationInfo
        }
    }
}

extension IRBuiltinLayout {
    func toCacheDTO() -> LilaCacheIRBuiltinLayoutDTO {
        LilaCacheIRBuiltinLayoutDTO(
            kind: (self.kind).toCacheDTO(),
            size: self.size,
            alignment: self.alignment,
            representation: (self.representation).toCacheDTO(),
            needsDrop: self.needsDrop,
            destructorABI: (self.destructorABI).toCacheDTO()
        )
    }
}

extension LilaCacheIRBuiltinLayoutDTO {
    func toModel() -> IRBuiltinLayout {
        IRBuiltinLayout(
            kind: (self.kind).toModel(),
            size: self.size,
            alignment: self.alignment,
            representation: (self.representation).toModel(),
            needsDrop: self.needsDrop,
            destructorABI: (self.destructorABI).toModel()
        )
    }
}

extension IRStructFieldLayout {
    func toCacheDTO() -> LilaCacheIRStructFieldLayoutDTO {
        LilaCacheIRStructFieldLayoutDTO(
            name: self.name,
            type: (self.type).toCacheDTO(),
            irType: (self.irType).toCacheDTO(),
            offset: self.offset,
            size: self.size,
            alignment: self.alignment
        )
    }
}

extension LilaCacheIRStructFieldLayoutDTO {
    func toModel() -> IRStructFieldLayout {
        IRStructFieldLayout(
            name: self.name,
            type: (self.type).toModel(),
            irType: (self.irType).toModel(),
            offset: self.offset,
            size: self.size,
            alignment: self.alignment
        )
    }
}

extension IRStructLayout {
    func toCacheDTO() -> LilaCacheIRStructLayoutDTO {
        LilaCacheIRStructLayoutDTO(
            id: self.id,
            name: self.name,
            fields: (self.fields).map { __v323 in (__v323).toCacheDTO() },
            deinitFunc: self.deinitFunc,
            needsDrop: self.needsDrop,
            isTuple: self.isTuple,
            size: self.size,
            alignment: self.alignment,
            representation: (self.representation).toCacheDTO(),
            destructor: (self.destructor).toCacheDTO(),
            specialKind: (self.specialKind).map { __v324 in (__v324).toCacheDTO() },
            fieldRoles: (self.fieldRoles).toCacheDTO()
        )
    }
}

extension LilaCacheIRStructLayoutDTO {
    func toModel() -> IRStructLayout {
        IRStructLayout(
            id: self.id,
            name: self.name,
            fields: (self.fields).map { __v325 in (__v325).toModel() },
            deinitFunc: self.deinitFunc,
            needsDrop: self.needsDrop,
            isTuple: self.isTuple,
            size: self.size,
            alignment: self.alignment,
            representation: (self.representation).toModel(),
            destructor: (self.destructor).toModel(),
            specialKind: (self.specialKind).map { __v326 in (__v326).toModel() },
            fieldRoles: (self.fieldRoles).toModel()
        )
    }
}

extension IRObjectFieldLayout {
    func toCacheDTO() -> LilaCacheIRObjectFieldLayoutDTO {
        LilaCacheIRObjectFieldLayoutDTO(
            name: self.name,
            type: (self.type).toCacheDTO(),
            irType: (self.irType).toCacheDTO(),
            isMutable: self.isMutable,
            visibility: (self.visibility).toCacheDTO(),
            defaultFunc: self.defaultFunc,
            offset: self.offset,
            size: self.size,
            alignment: self.alignment
        )
    }
}

extension LilaCacheIRObjectFieldLayoutDTO {
    func toModel() -> IRObjectFieldLayout {
        IRObjectFieldLayout(
            name: self.name,
            type: (self.type).toModel(),
            irType: (self.irType).toModel(),
            isMutable: self.isMutable,
            visibility: (self.visibility).toModel(),
            defaultFunc: self.defaultFunc,
            offset: self.offset,
            size: self.size,
            alignment: self.alignment
        )
    }
}

extension IRMethodEntry {
    func toCacheDTO() -> LilaCacheIRMethodEntryDTO {
        LilaCacheIRMethodEntryDTO(
            name: self.name,
            methodID: self.methodID,
            funcID: self.funcID,
            isMutating: self.isMutating,
            visibility: (self.visibility).toCacheDTO(),
            params: (self.params).map { __v327 in (__v327).toCacheDTO() },
            returnType: (self.returnType).toCacheDTO(),
            returnIRType: (self.returnIRType).toCacheDTO()
        )
    }
}

extension LilaCacheIRMethodEntryDTO {
    func toModel() -> IRMethodEntry {
        IRMethodEntry(
            name: self.name,
            methodID: self.methodID,
            funcID: self.funcID,
            isMutating: self.isMutating,
            visibility: (self.visibility).toModel(),
            params: (self.params).map { __v328 in (__v328).toModel() },
            returnType: (self.returnType).toModel(),
            returnIRType: (self.returnIRType).toModel()
        )
    }
}

extension IRObjectLayout {
    func toCacheDTO() -> LilaCacheIRObjectLayoutDTO {
        LilaCacheIRObjectLayoutDTO(
            id: self.id,
            name: self.name,
            isSynchronized: self.isSynchronized,
            isIsolated: self.isIsolated,
            fields: (self.fields).map { __v329 in (__v329).toCacheDTO() },
            initFunc: self.initFunc,
            initVisibility: (self.initVisibility).toCacheDTO(),
            initParams: (self.initParams).map { __v330 in (__v330).toCacheDTO() },
            deinitFunc: self.deinitFunc,
            methods: (self.methods).map { __v331 in (__v331).toCacheDTO() },
            needsDrop: self.needsDrop,
            size: self.size,
            alignment: self.alignment,
            representation: (self.representation).toCacheDTO(),
            destructor: (self.destructor).toCacheDTO(),
            specialKind: (self.specialKind).map { __v332 in (__v332).toCacheDTO() },
            fieldRoles: (self.fieldRoles).toCacheDTO()
        )
    }
}

extension LilaCacheIRObjectLayoutDTO {
    func toModel() -> IRObjectLayout {
        IRObjectLayout(
            id: self.id,
            name: self.name,
            isSynchronized: self.isSynchronized,
            isIsolated: self.isIsolated,
            fields: (self.fields).map { __v333 in (__v333).toModel() },
            initFunc: self.initFunc,
            initVisibility: (self.initVisibility).toModel(),
            initParams: (self.initParams).map { __v334 in (__v334).toModel() },
            deinitFunc: self.deinitFunc,
            methods: (self.methods).map { __v335 in (__v335).toModel() },
            needsDrop: self.needsDrop,
            size: self.size,
            alignment: self.alignment,
            representation: (self.representation).toModel(),
            destructor: (self.destructor).toModel(),
            specialKind: (self.specialKind).map { __v336 in (__v336).toModel() },
            fieldRoles: (self.fieldRoles).toModel()
        )
    }
}

extension IRUnionVariantLayout {
    func toCacheDTO() -> LilaCacheIRUnionVariantLayoutDTO {
        LilaCacheIRUnionVariantLayoutDTO(
            name: self.name,
            fields: (self.fields).map { __v337 in (__v337).toCacheDTO() },
            payloadOffset: self.payloadOffset,
            payloadSize: self.payloadSize,
            payloadAlignment: self.payloadAlignment
        )
    }
}

extension LilaCacheIRUnionVariantLayoutDTO {
    func toModel() -> IRUnionVariantLayout {
        IRUnionVariantLayout(
            name: self.name,
            fields: (self.fields).map { __v338 in (__v338).toModel() },
            payloadOffset: self.payloadOffset,
            payloadSize: self.payloadSize,
            payloadAlignment: self.payloadAlignment
        )
    }
}

extension IRUnionLayout {
    func toCacheDTO() -> LilaCacheIRUnionLayoutDTO {
        LilaCacheIRUnionLayoutDTO(
            id: self.id,
            name: self.name,
            variants: (self.variants).map { __v339 in (__v339).toCacheDTO() },
            needsDrop: self.needsDrop,
            methods: (self.methods).map { __v340 in (__v340).toCacheDTO() },
            deinitFunc: self.deinitFunc,
            tagWidth: self.tagWidth,
            tagEncoding: (self.tagEncoding).toCacheDTO(),
            payloadOffset: self.payloadOffset,
            size: self.size,
            alignment: self.alignment,
            representation: (self.representation).toCacheDTO(),
            destructor: (self.destructor).toCacheDTO(),
            specialKind: (self.specialKind).map { __v341 in (__v341).toCacheDTO() },
            variantRoles: (self.variantRoles).toCacheDTO()
        )
    }
}

extension LilaCacheIRUnionLayoutDTO {
    func toModel() -> IRUnionLayout {
        IRUnionLayout(
            id: self.id,
            name: self.name,
            variants: (self.variants).map { __v342 in (__v342).toModel() },
            needsDrop: self.needsDrop,
            methods: (self.methods).map { __v343 in (__v343).toModel() },
            deinitFunc: self.deinitFunc,
            tagWidth: self.tagWidth,
            tagEncoding: (self.tagEncoding).toModel(),
            payloadOffset: self.payloadOffset,
            size: self.size,
            alignment: self.alignment,
            representation: (self.representation).toModel(),
            destructor: (self.destructor).toModel(),
            specialKind: (self.specialKind).map { __v344 in (__v344).toModel() },
            variantRoles: (self.variantRoles).toModel()
        )
    }
}

extension IRGlobal {
    func toCacheDTO() -> LilaCacheIRGlobalDTO {
        LilaCacheIRGlobalDTO(
            id: self.id,
            name: self.name,
            type: (self.type).toCacheDTO(),
            irType: (self.irType).toCacheDTO(),
            isMutable: self.isMutable,
            initFunc: self.initFunc,
            initGroupID: self.initGroupID,
            needsDrop: self.needsDrop,
            destructor: (self.destructor).toCacheDTO(),
            hasMovedState: self.hasMovedState
        )
    }
}

extension LilaCacheIRGlobalDTO {
    func toModel() -> IRGlobal {
        IRGlobal(
            id: self.id,
            name: self.name,
            type: (self.type).toModel(),
            irType: (self.irType).toModel(),
            isMutable: self.isMutable,
            initFunc: self.initFunc,
            initGroupID: self.initGroupID,
            needsDrop: self.needsDrop,
            destructor: (self.destructor).toModel(),
            hasMovedState: self.hasMovedState
        )
    }
}

extension IRConst {
    func toCacheDTO() -> LilaCacheIRConstDTO {
        switch self {
        case .int8(let __p0):
            return .int8(__p0)
        case .int16(let __p0):
            return .int16(__p0)
        case .int32(let __p0):
            return .int32(__p0)
        case .int64(let __p0):
            return .int64(__p0)
        case .uint8(let __p0):
            return .uint8(__p0)
        case .uint16(let __p0):
            return .uint16(__p0)
        case .uint32(let __p0):
            return .uint32(__p0)
        case .uint64(let __p0):
            return .uint64(__p0)
        case .float32(let __p0):
            return .float32(__p0)
        case .float64(let __p0):
            return .float64(__p0)
        case .string(let __p0):
            return .string(__p0)
        case .bool(let __p0):
            return .bool(__p0)
        case .void:
            return .void
        case .uninitialized:
            return .uninitialized
        case .invocationInfo(let __p0):
            return .invocationInfo((__p0).toCacheDTO())
        }
    }
}

extension LilaCacheIRConstDTO {
    func toModel() -> IRConst {
        switch self {
        case .int8(let __p0):
            return .int8(__p0)
        case .int16(let __p0):
            return .int16(__p0)
        case .int32(let __p0):
            return .int32(__p0)
        case .int64(let __p0):
            return .int64(__p0)
        case .uint8(let __p0):
            return .uint8(__p0)
        case .uint16(let __p0):
            return .uint16(__p0)
        case .uint32(let __p0):
            return .uint32(__p0)
        case .uint64(let __p0):
            return .uint64(__p0)
        case .float32(let __p0):
            return .float32(__p0)
        case .float64(let __p0):
            return .float64(__p0)
        case .string(let __p0):
            return .string(__p0)
        case .bool(let __p0):
            return .bool(__p0)
        case .void:
            return .void
        case .uninitialized:
            return .uninitialized
        case .invocationInfo(let __p0):
            return .invocationInfo((__p0).toModel())
        }
    }
}

extension IRIntrinsic {
    func toCacheDTO() -> LilaCacheIRIntrinsicDTO {
        switch self {
        case .trap:
            return .trap
        case .bufAlloc:
            return .bufAlloc
        case .bufGet:
            return .bufGet
        case .bufSet:
            return .bufSet
        case .bufSetMut:
            return .bufSetMut
        case .bufClear:
            return .bufClear
        case .bufClearMut:
            return .bufClearMut
        case .bufLen:
            return .bufLen
        case .bufAt:
            return .bufAt
        case .bufAtMut:
            return .bufAtMut
        case .bufSwap:
            return .bufSwap
        case .bufResize:
            return .bufResize
        case .bufTake:
            return .bufTake
        case .bufShiftRight:
            return .bufShiftRight
        case .bufShiftLeft:
            return .bufShiftLeft
        case .bufMutDup:
            return .bufMutDup
        case .bufEmpty:
            return .bufEmpty
        case .formatValue:
            return .formatValue
        case .builtinCompare:
            return .builtinCompare
        case .builtinHash:
            return .builtinHash
        case .executeInvocation:
            return .executeInvocation
        case .spawnUnchecked:
            return .spawnUnchecked
        case .joinThread:
            return .joinThread
        case .strLen:
            return .strLen
        case .strByteLen:
            return .strByteLen
        case .strCharAt:
            return .strCharAt
        case .strSlice:
            return .strSlice
        case .strValidateUtf8Range:
            return .strValidateUtf8Range
        case .strByteSlice:
            return .strByteSlice
        case .strCodePointAt:
            return .strCodePointAt
        case .strFromCodePoint:
            return .strFromCodePoint
        case .strIndexOf:
            return .strIndexOf
        case .strLastIndexOf:
            return .strLastIndexOf
        case .strToLower:
            return .strToLower
        case .strToUpper:
            return .strToUpper
        case .strTrim:
            return .strTrim
        case .strTrimStart:
            return .strTrimStart
        case .strTrimEnd:
            return .strTrimEnd
        case .floatToString:
            return .floatToString
        case .parseFloatValid:
            return .parseFloatValid
        case .parseFloatValue:
            return .parseFloatValue
        case .mathSqrt:
            return .mathSqrt
        case .mathCbrt:
            return .mathCbrt
        case .mathPow:
            return .mathPow
        case .mathSin:
            return .mathSin
        case .mathCos:
            return .mathCos
        case .mathTan:
            return .mathTan
        case .mathAsin:
            return .mathAsin
        case .mathAcos:
            return .mathAcos
        case .mathAtan:
            return .mathAtan
        case .mathAtan2:
            return .mathAtan2
        case .mathHypot:
            return .mathHypot
        case .mathExp:
            return .mathExp
        case .mathLn:
            return .mathLn
        case .mathLog10:
            return .mathLog10
        case .mathLog2:
            return .mathLog2
        case .mathFloor:
            return .mathFloor
        case .mathCeil:
            return .mathCeil
        case .mathRound:
            return .mathRound
        case .mathTrunc:
            return .mathTrunc
        case .mathFmod:
            return .mathFmod
        case .mathIsNaN:
            return .mathIsNaN
        case .mathIsInfinite:
            return .mathIsInfinite
        case .mathIsFinite:
            return .mathIsFinite
        case .rngNext:
            return .rngNext
        case .rngMix:
            return .rngMix
        case .rngToUnitFloat:
            return .rngToUnitFloat
        case .ioWrite:
            return .ioWrite
        case .ioWriteLine:
            return .ioWriteLine
        case .ioWriteErr:
            return .ioWriteErr
        case .ioWriteErrLine:
            return .ioWriteErrLine
        case .ioReadLine:
            return .ioReadLine
        case .ioFlush:
            return .ioFlush
        case .debugPrintln:
            return .debugPrintln
        case .debugNoOp:
            return .debugNoOp
        case .fsReadText:
            return .fsReadText
        case .fsWriteText:
            return .fsWriteText
        case .fsAppendText:
            return .fsAppendText
        case .fsExists:
            return .fsExists
        case .fsIsFile:
            return .fsIsFile
        case .fsIsDir:
            return .fsIsDir
        case .fsRemoveFile:
            return .fsRemoveFile
        case .fsRemoveDir:
            return .fsRemoveDir
        case .fsCreateDirAll:
            return .fsCreateDirAll
        case .fsListDir:
            return .fsListDir
        case .envGet:
            return .envGet
        case .envSet:
            return .envSet
        case .envUnset:
            return .envUnset
        case .envArgs:
            return .envArgs
        case .envCwd:
            return .envCwd
        case .envSetCwd:
            return .envSetCwd
        case .timeNowUnixNanos:
            return .timeNowUnixNanos
        case .timeMonotonicNanos:
            return .timeMonotonicNanos
        case .timeSleepMillis:
            return .timeSleepMillis
        case .randUInt64:
            return .randUInt64
        case .channelOneShotCreate:
            return .channelOneShotCreate
        case .channelBounded:
            return .channelBounded
        case .channelRendezvous:
            return .channelRendezvous
        case .channelMpscBounded:
            return .channelMpscBounded
        case .channelMpscRendezvous:
            return .channelMpscRendezvous
        case .channelMpmcBounded:
            return .channelMpmcBounded
        case .channelMpmcRendezvous:
            return .channelMpmcRendezvous
        case .channelOneShotSend:
            return .channelOneShotSend
        case .channelOneShotRecv:
            return .channelOneShotRecv
        case .channelSend:
            return .channelSend
        case .channelTrySend:
            return .channelTrySend
        case .channelRecv:
            return .channelRecv
        case .channelTryRecv:
            return .channelTryRecv
        case .channelCloseSender:
            return .channelCloseSender
        case .channelCloseReceiver:
            return .channelCloseReceiver
        case .channelSenderIsClosed:
            return .channelSenderIsClosed
        case .channelReceiverIsClosed:
            return .channelReceiverIsClosed
        case .channelMpscCloneSender:
            return .channelMpscCloneSender
        case .channelMpmcCloneSender:
            return .channelMpmcCloneSender
        case .channelMpmcCloneReceiver:
            return .channelMpmcCloneReceiver
        case .pipeControlCreate:
            return .pipeControlCreate
        case .pipeControlCancel:
            return .pipeControlCancel
        case .pipeControlIsCancelled:
            return .pipeControlIsCancelled
        case .pipeControlThrowIfTrapped:
            return .pipeControlThrowIfTrapped
        case .pipeControlDrainAborted:
            return .pipeControlDrainAborted
        case .pipeControlRegisterChannel:
            return .pipeControlRegisterChannel
        case .pipeControlAttachLastReceiverCancel:
            return .pipeControlAttachLastReceiverCancel
        case .pipeRecvAbortable:
            return .pipeRecvAbortable
        case .pipeRecvAbortablePush:
            return .pipeRecvAbortablePush
        case .pipeSpawn:
            return .pipeSpawn
        case .pipeCallSinkGuarded:
            return .pipeCallSinkGuarded
        case .pipeArrayTakeAt:
            return .pipeArrayTakeAt
        case .pipeOptionalPush:
            return .pipeOptionalPush
        case .parallelOffload:
            return .parallelOffload
        case .parallelRunInline:
            return .parallelRunInline
        case .parallelWait:
            return .parallelWait
        case .parallelHasTrap:
            return .parallelHasTrap
        case .parallelRethrow:
            return .parallelRethrow
        case .parallelTakeResult:
            return .parallelTakeResult
        case .parallelPendingDrop:
            return .parallelPendingDrop
        case .parallelWorkerCount:
            return .parallelWorkerCount
        case .parallelArrayTakeAt:
            return .parallelArrayTakeAt
        case .parallelScopedMapChunks:
            return .parallelScopedMapChunks
        case .parallelScopedMapChunksWith:
            return .parallelScopedMapChunksWith
        case .parallelScopedForEachChunkMut:
            return .parallelScopedForEachChunkMut
        case .parallelScopedForEachChunkMutWith:
            return .parallelScopedForEachChunkMutWith
        case .parallelScopedMap:
            return .parallelScopedMap
        case .parallelScopedMapWith:
            return .parallelScopedMapWith
        case .parallelScopedForEachMut:
            return .parallelScopedForEachMut
        case .parallelScopedForEachMutWith:
            return .parallelScopedForEachMutWith
        }
    }
}

extension LilaCacheIRIntrinsicDTO {
    func toModel() -> IRIntrinsic {
        switch self {
        case .trap:
            return .trap
        case .bufAlloc:
            return .bufAlloc
        case .bufGet:
            return .bufGet
        case .bufSet:
            return .bufSet
        case .bufSetMut:
            return .bufSetMut
        case .bufClear:
            return .bufClear
        case .bufClearMut:
            return .bufClearMut
        case .bufLen:
            return .bufLen
        case .bufAt:
            return .bufAt
        case .bufAtMut:
            return .bufAtMut
        case .bufSwap:
            return .bufSwap
        case .bufResize:
            return .bufResize
        case .bufTake:
            return .bufTake
        case .bufShiftRight:
            return .bufShiftRight
        case .bufShiftLeft:
            return .bufShiftLeft
        case .bufMutDup:
            return .bufMutDup
        case .bufEmpty:
            return .bufEmpty
        case .formatValue:
            return .formatValue
        case .builtinCompare:
            return .builtinCompare
        case .builtinHash:
            return .builtinHash
        case .executeInvocation:
            return .executeInvocation
        case .spawnUnchecked:
            return .spawnUnchecked
        case .joinThread:
            return .joinThread
        case .strLen:
            return .strLen
        case .strByteLen:
            return .strByteLen
        case .strCharAt:
            return .strCharAt
        case .strSlice:
            return .strSlice
        case .strValidateUtf8Range:
            return .strValidateUtf8Range
        case .strByteSlice:
            return .strByteSlice
        case .strCodePointAt:
            return .strCodePointAt
        case .strFromCodePoint:
            return .strFromCodePoint
        case .strIndexOf:
            return .strIndexOf
        case .strLastIndexOf:
            return .strLastIndexOf
        case .strToLower:
            return .strToLower
        case .strToUpper:
            return .strToUpper
        case .strTrim:
            return .strTrim
        case .strTrimStart:
            return .strTrimStart
        case .strTrimEnd:
            return .strTrimEnd
        case .floatToString:
            return .floatToString
        case .parseFloatValid:
            return .parseFloatValid
        case .parseFloatValue:
            return .parseFloatValue
        case .mathSqrt:
            return .mathSqrt
        case .mathCbrt:
            return .mathCbrt
        case .mathPow:
            return .mathPow
        case .mathSin:
            return .mathSin
        case .mathCos:
            return .mathCos
        case .mathTan:
            return .mathTan
        case .mathAsin:
            return .mathAsin
        case .mathAcos:
            return .mathAcos
        case .mathAtan:
            return .mathAtan
        case .mathAtan2:
            return .mathAtan2
        case .mathHypot:
            return .mathHypot
        case .mathExp:
            return .mathExp
        case .mathLn:
            return .mathLn
        case .mathLog10:
            return .mathLog10
        case .mathLog2:
            return .mathLog2
        case .mathFloor:
            return .mathFloor
        case .mathCeil:
            return .mathCeil
        case .mathRound:
            return .mathRound
        case .mathTrunc:
            return .mathTrunc
        case .mathFmod:
            return .mathFmod
        case .mathIsNaN:
            return .mathIsNaN
        case .mathIsInfinite:
            return .mathIsInfinite
        case .mathIsFinite:
            return .mathIsFinite
        case .rngNext:
            return .rngNext
        case .rngMix:
            return .rngMix
        case .rngToUnitFloat:
            return .rngToUnitFloat
        case .ioWrite:
            return .ioWrite
        case .ioWriteLine:
            return .ioWriteLine
        case .ioWriteErr:
            return .ioWriteErr
        case .ioWriteErrLine:
            return .ioWriteErrLine
        case .ioReadLine:
            return .ioReadLine
        case .ioFlush:
            return .ioFlush
        case .debugPrintln:
            return .debugPrintln
        case .debugNoOp:
            return .debugNoOp
        case .fsReadText:
            return .fsReadText
        case .fsWriteText:
            return .fsWriteText
        case .fsAppendText:
            return .fsAppendText
        case .fsExists:
            return .fsExists
        case .fsIsFile:
            return .fsIsFile
        case .fsIsDir:
            return .fsIsDir
        case .fsRemoveFile:
            return .fsRemoveFile
        case .fsRemoveDir:
            return .fsRemoveDir
        case .fsCreateDirAll:
            return .fsCreateDirAll
        case .fsListDir:
            return .fsListDir
        case .envGet:
            return .envGet
        case .envSet:
            return .envSet
        case .envUnset:
            return .envUnset
        case .envArgs:
            return .envArgs
        case .envCwd:
            return .envCwd
        case .envSetCwd:
            return .envSetCwd
        case .timeNowUnixNanos:
            return .timeNowUnixNanos
        case .timeMonotonicNanos:
            return .timeMonotonicNanos
        case .timeSleepMillis:
            return .timeSleepMillis
        case .randUInt64:
            return .randUInt64
        case .channelOneShotCreate:
            return .channelOneShotCreate
        case .channelBounded:
            return .channelBounded
        case .channelRendezvous:
            return .channelRendezvous
        case .channelMpscBounded:
            return .channelMpscBounded
        case .channelMpscRendezvous:
            return .channelMpscRendezvous
        case .channelMpmcBounded:
            return .channelMpmcBounded
        case .channelMpmcRendezvous:
            return .channelMpmcRendezvous
        case .channelOneShotSend:
            return .channelOneShotSend
        case .channelOneShotRecv:
            return .channelOneShotRecv
        case .channelSend:
            return .channelSend
        case .channelTrySend:
            return .channelTrySend
        case .channelRecv:
            return .channelRecv
        case .channelTryRecv:
            return .channelTryRecv
        case .channelCloseSender:
            return .channelCloseSender
        case .channelCloseReceiver:
            return .channelCloseReceiver
        case .channelSenderIsClosed:
            return .channelSenderIsClosed
        case .channelReceiverIsClosed:
            return .channelReceiverIsClosed
        case .channelMpscCloneSender:
            return .channelMpscCloneSender
        case .channelMpmcCloneSender:
            return .channelMpmcCloneSender
        case .channelMpmcCloneReceiver:
            return .channelMpmcCloneReceiver
        case .pipeControlCreate:
            return .pipeControlCreate
        case .pipeControlCancel:
            return .pipeControlCancel
        case .pipeControlIsCancelled:
            return .pipeControlIsCancelled
        case .pipeControlThrowIfTrapped:
            return .pipeControlThrowIfTrapped
        case .pipeControlDrainAborted:
            return .pipeControlDrainAborted
        case .pipeControlRegisterChannel:
            return .pipeControlRegisterChannel
        case .pipeControlAttachLastReceiverCancel:
            return .pipeControlAttachLastReceiverCancel
        case .pipeRecvAbortable:
            return .pipeRecvAbortable
        case .pipeRecvAbortablePush:
            return .pipeRecvAbortablePush
        case .pipeSpawn:
            return .pipeSpawn
        case .pipeCallSinkGuarded:
            return .pipeCallSinkGuarded
        case .pipeArrayTakeAt:
            return .pipeArrayTakeAt
        case .pipeOptionalPush:
            return .pipeOptionalPush
        case .parallelOffload:
            return .parallelOffload
        case .parallelRunInline:
            return .parallelRunInline
        case .parallelWait:
            return .parallelWait
        case .parallelHasTrap:
            return .parallelHasTrap
        case .parallelRethrow:
            return .parallelRethrow
        case .parallelTakeResult:
            return .parallelTakeResult
        case .parallelPendingDrop:
            return .parallelPendingDrop
        case .parallelWorkerCount:
            return .parallelWorkerCount
        case .parallelArrayTakeAt:
            return .parallelArrayTakeAt
        case .parallelScopedMapChunks:
            return .parallelScopedMapChunks
        case .parallelScopedMapChunksWith:
            return .parallelScopedMapChunksWith
        case .parallelScopedForEachChunkMut:
            return .parallelScopedForEachChunkMut
        case .parallelScopedForEachChunkMutWith:
            return .parallelScopedForEachChunkMutWith
        case .parallelScopedMap:
            return .parallelScopedMap
        case .parallelScopedMapWith:
            return .parallelScopedMapWith
        case .parallelScopedForEachMut:
            return .parallelScopedForEachMut
        case .parallelScopedForEachMutWith:
            return .parallelScopedForEachMutWith
        }
    }
}

extension IRParallelIntrinsic {
    func toCacheDTO() -> LilaCacheIRParallelIntrinsicDTO {
        switch self {
        case .parallelOffload: return .parallelOffload
        case .parallelRunInline: return .parallelRunInline
        case .parallelWait: return .parallelWait
        case .parallelHasTrap: return .parallelHasTrap
        case .parallelRethrow: return .parallelRethrow
        case .parallelTakeResult: return .parallelTakeResult
        case .parallelPendingDrop: return .parallelPendingDrop
        case .parallelWorkerCount: return .parallelWorkerCount
        case .parallelArrayTakeAt: return .parallelArrayTakeAt
        case .parallelScopedMapChunks: return .parallelScopedMapChunks
        case .parallelScopedMapChunksWith: return .parallelScopedMapChunksWith
        case .parallelScopedForEachChunkMut: return .parallelScopedForEachChunkMut
        case .parallelScopedForEachChunkMutWith: return .parallelScopedForEachChunkMutWith
        case .parallelScopedMap: return .parallelScopedMap
        case .parallelScopedMapWith: return .parallelScopedMapWith
        case .parallelScopedForEachMut: return .parallelScopedForEachMut
        case .parallelScopedForEachMutWith: return .parallelScopedForEachMutWith
        }
    }
}

extension LilaCacheIRParallelIntrinsicDTO {
    func toModel() -> IRParallelIntrinsic {
        switch self {
        case .parallelOffload: return .parallelOffload
        case .parallelRunInline: return .parallelRunInline
        case .parallelWait: return .parallelWait
        case .parallelHasTrap: return .parallelHasTrap
        case .parallelRethrow: return .parallelRethrow
        case .parallelTakeResult: return .parallelTakeResult
        case .parallelPendingDrop: return .parallelPendingDrop
        case .parallelWorkerCount: return .parallelWorkerCount
        case .parallelArrayTakeAt: return .parallelArrayTakeAt
        case .parallelScopedMapChunks: return .parallelScopedMapChunks
        case .parallelScopedMapChunksWith: return .parallelScopedMapChunksWith
        case .parallelScopedForEachChunkMut: return .parallelScopedForEachChunkMut
        case .parallelScopedForEachChunkMutWith: return .parallelScopedForEachChunkMutWith
        case .parallelScopedMap: return .parallelScopedMap
        case .parallelScopedMapWith: return .parallelScopedMapWith
        case .parallelScopedForEachMut: return .parallelScopedForEachMut
        case .parallelScopedForEachMutWith: return .parallelScopedForEachMutWith
        }
    }
}

extension IRPipeIntrinsic {
    func toCacheDTO() -> LilaCacheIRPipeIntrinsicDTO {
        switch self {
        case .pipeControlCreate:
            return .pipeControlCreate
        case .pipeControlCancel:
            return .pipeControlCancel
        case .pipeControlIsCancelled:
            return .pipeControlIsCancelled
        case .pipeControlThrowIfTrapped:
            return .pipeControlThrowIfTrapped
        case .pipeControlDrainAborted:
            return .pipeControlDrainAborted
        case .pipeControlRegisterChannel:
            return .pipeControlRegisterChannel
        case .pipeControlAttachLastReceiverCancel:
            return .pipeControlAttachLastReceiverCancel
        case .pipeRecvAbortable:
            return .pipeRecvAbortable
        case .pipeRecvAbortablePush:
            return .pipeRecvAbortablePush
        case .pipeSpawn:
            return .pipeSpawn
        case .pipeCallSinkGuarded:
            return .pipeCallSinkGuarded
        case .pipeArrayTakeAt:
            return .pipeArrayTakeAt
        case .pipeOptionalPush:
            return .pipeOptionalPush
        }
    }
}

extension LilaCacheIRPipeIntrinsicDTO {
    func toModel() -> IRPipeIntrinsic {
        switch self {
        case .pipeControlCreate:
            return .pipeControlCreate
        case .pipeControlCancel:
            return .pipeControlCancel
        case .pipeControlIsCancelled:
            return .pipeControlIsCancelled
        case .pipeControlThrowIfTrapped:
            return .pipeControlThrowIfTrapped
        case .pipeControlDrainAborted:
            return .pipeControlDrainAborted
        case .pipeControlRegisterChannel:
            return .pipeControlRegisterChannel
        case .pipeControlAttachLastReceiverCancel:
            return .pipeControlAttachLastReceiverCancel
        case .pipeRecvAbortable:
            return .pipeRecvAbortable
        case .pipeRecvAbortablePush:
            return .pipeRecvAbortablePush
        case .pipeSpawn:
            return .pipeSpawn
        case .pipeCallSinkGuarded:
            return .pipeCallSinkGuarded
        case .pipeArrayTakeAt:
            return .pipeArrayTakeAt
        case .pipeOptionalPush:
            return .pipeOptionalPush
        }
    }
}

extension IRChannelIntrinsic {
    func toCacheDTO() -> LilaCacheIRChannelIntrinsicDTO {
        switch self {
        case .channelOneShotCreate:
            return .channelOneShotCreate
        case .channelBounded:
            return .channelBounded
        case .channelRendezvous:
            return .channelRendezvous
        case .channelMpscBounded:
            return .channelMpscBounded
        case .channelMpscRendezvous:
            return .channelMpscRendezvous
        case .channelMpmcBounded:
            return .channelMpmcBounded
        case .channelMpmcRendezvous:
            return .channelMpmcRendezvous
        case .channelOneShotSend:
            return .channelOneShotSend
        case .channelOneShotRecv:
            return .channelOneShotRecv
        case .channelSend:
            return .channelSend
        case .channelTrySend:
            return .channelTrySend
        case .channelRecv:
            return .channelRecv
        case .channelTryRecv:
            return .channelTryRecv
        case .channelCloseSender:
            return .channelCloseSender
        case .channelCloseReceiver:
            return .channelCloseReceiver
        case .channelSenderIsClosed:
            return .channelSenderIsClosed
        case .channelReceiverIsClosed:
            return .channelReceiverIsClosed
        case .channelMpscCloneSender:
            return .channelMpscCloneSender
        case .channelMpmcCloneSender:
            return .channelMpmcCloneSender
        case .channelMpmcCloneReceiver:
            return .channelMpmcCloneReceiver
        }
    }
}

extension LilaCacheIRChannelIntrinsicDTO {
    func toModel() -> IRChannelIntrinsic {
        switch self {
        case .channelOneShotCreate:
            return .channelOneShotCreate
        case .channelBounded:
            return .channelBounded
        case .channelRendezvous:
            return .channelRendezvous
        case .channelMpscBounded:
            return .channelMpscBounded
        case .channelMpscRendezvous:
            return .channelMpscRendezvous
        case .channelMpmcBounded:
            return .channelMpmcBounded
        case .channelMpmcRendezvous:
            return .channelMpmcRendezvous
        case .channelOneShotSend:
            return .channelOneShotSend
        case .channelOneShotRecv:
            return .channelOneShotRecv
        case .channelSend:
            return .channelSend
        case .channelTrySend:
            return .channelTrySend
        case .channelRecv:
            return .channelRecv
        case .channelTryRecv:
            return .channelTryRecv
        case .channelCloseSender:
            return .channelCloseSender
        case .channelCloseReceiver:
            return .channelCloseReceiver
        case .channelSenderIsClosed:
            return .channelSenderIsClosed
        case .channelReceiverIsClosed:
            return .channelReceiverIsClosed
        case .channelMpscCloneSender:
            return .channelMpscCloneSender
        case .channelMpmcCloneSender:
            return .channelMpmcCloneSender
        case .channelMpmcCloneReceiver:
            return .channelMpmcCloneReceiver
        }
    }
}

extension IRParamPassMode {
    func toCacheDTO() -> LilaCacheIRParamPassModeDTO {
        switch self {
        case .byValue:
            return .byValue
        case .borrowReadOnly:
            return .borrowReadOnly
        case .borrowMutable:
            return .borrowMutable
        case .ownedTransfer:
            return .ownedTransfer
        case .sharedPointer:
            return .sharedPointer
        }
    }
}

extension LilaCacheIRParamPassModeDTO {
    func toModel() -> IRParamPassMode {
        switch self {
        case .byValue:
            return .byValue
        case .borrowReadOnly:
            return .borrowReadOnly
        case .borrowMutable:
            return .borrowMutable
        case .ownedTransfer:
            return .ownedTransfer
        case .sharedPointer:
            return .sharedPointer
        }
    }
}

extension IRParam {
    func toCacheDTO() -> LilaCacheIRParamDTO {
        LilaCacheIRParamDTO(
            name: self.name,
            type: (self.type).toCacheDTO(),
            irType: (self.irType).toCacheDTO(),
            isTake: self.isTake,
            passMode: (self.passMode).toCacheDTO(),
            requiresReference: self.requiresReference
        )
    }
}

extension LilaCacheIRParamDTO {
    func toModel() -> IRParam {
        IRParam(
            name: self.name,
            type: (self.type).toModel(),
            irType: (self.irType).toModel(),
            isTake: self.isTake,
            passMode: (self.passMode).toModel(),
            requiresReference: self.requiresReference
        )
    }
}

extension IRLocal {
    func toCacheDTO() -> LilaCacheIRLocalDTO {
        LilaCacheIRLocalDTO(
            reg: self.reg,
            name: self.name,
            type: (self.type).toCacheDTO(),
            needsDrop: self.needsDrop,
            isMoveFlag: self.isMoveFlag
        )
    }
}

extension LilaCacheIRLocalDTO {
    func toModel() -> IRLocal {
        IRLocal(
            reg: self.reg,
            name: self.name,
            type: (self.type).toModel(),
            needsDrop: self.needsDrop,
            isMoveFlag: self.isMoveFlag
        )
    }
}

extension IRInst {
    func toCacheDTO() -> LilaCacheIRInstDTO {
        switch self {
        case .loadConst(dst: let __p0, value: let __p1):
            return .loadConst(dst: __p0, value: (__p1).toCacheDTO())
        case .copy(dst: let __p0, src: let __p1):
            return .copy(dst: __p0, src: __p1)
        case .unary(dst: let __p0, op: let __p1, src: let __p2):
            return .unary(dst: __p0, op: (__p1).toCacheDTO(), src: __p2)
        case .binary(dst: let __p0, op: let __p1, lhs: let __p2, rhs: let __p3):
            return .binary(dst: __p0, op: (__p1).toCacheDTO(), lhs: __p2, rhs: __p3)
        case .numericConvert(dst: let __p0, target: let __p1, src: let __p2):
            return .numericConvert(dst: __p0, target: (__p1).toCacheDTO(), src: __p2)
        case .loadGlobal(dst: let __p0, globalID: let __p1):
            return .loadGlobal(dst: __p0, globalID: __p1)
        case .storeGlobal(globalID: let __p0, src: let __p1):
            return .storeGlobal(globalID: __p0, src: __p1)
        case .takeGlobal(dst: let __p0, globalID: let __p1, name: let __p2):
            return .takeGlobal(dst: __p0, globalID: __p1, name: __p2)
        case .markGlobalMoved(globalID: let __p0, name: let __p1):
            return .markGlobalMoved(globalID: __p0, name: __p1)
        case .allocCell(dst: let __p0, initial: let __p1):
            return .allocCell(dst: __p0, initial: __p1)
        case .loadCell(dst: let __p0, cell: let __p1):
            return .loadCell(dst: __p0, cell: __p1)
        case .storeCell(cell: let __p0, src: let __p1, dropOld: let __p2):
            return .storeCell(cell: __p0, src: __p1, dropOld: __p2)
        case .makeClosure(dst: let __p0, funcID: let __p1, captures: let __p2):
            return .makeClosure(dst: __p0, funcID: __p1, captures: __p2)
        case .loadCapture(dst: let __p0, index: let __p1):
            return .loadCapture(dst: __p0, index: __p1)
        case .constructStruct(dst: let __p0, typeID: let __p1, fields: let __p2):
            return .constructStruct(dst: __p0, typeID: __p1, fields: __p2)
        case .constructObject(dst: let __p0, typeID: let __p1, fields: let __p2):
            return .constructObject(dst: __p0, typeID: __p1, fields: __p2)
        case .constructSyncObject(dst: let __p0, typeID: let __p1, fields: let __p2):
            return .constructSyncObject(dst: __p0, typeID: __p1, fields: __p2)
        case .constructUnion(dst: let __p0, typeID: let __p1, variantIndex: let __p2, fields: let __p3):
            return .constructUnion(dst: __p0, typeID: __p1, variantIndex: __p2, fields: __p3)
        case .constructBuffer(dst: let __p0, elements: let __p1, capacity: let __p2):
            return .constructBuffer(dst: __p0, elements: __p1, capacity: __p2)
        case .getField(dst: let __p0, target: let __p1, fieldIndex: let __p2):
            return .getField(dst: __p0, target: __p1, fieldIndex: __p2)
        case .getUnionTag(dst: let __p0, target: let __p1):
            return .getUnionTag(dst: __p0, target: __p1)
        case .getUnionField(dst: let __p0, target: let __p1, fieldIndex: let __p2):
            return .getUnionField(dst: __p0, target: __p1, fieldIndex: __p2)
        case .refLocal(dst: let __p0, target: let __p1):
            return .refLocal(dst: __p0, target: __p1)
        case .refGlobal(dst: let __p0, globalID: let __p1):
            return .refGlobal(dst: __p0, globalID: __p1)
        case .refCell(dst: let __p0, cell: let __p1):
            return .refCell(dst: __p0, cell: __p1)
        case .refPointer(dst: let __p0, ptr: let __p1):
            return .refPointer(dst: __p0, ptr: __p1)
        case .refField(dst: let __p0, baseRef: let __p1, fieldIndex: let __p2, autoDerefPointer: let __p3):
            return .refField(dst: __p0, baseRef: __p1, fieldIndex: __p2, autoDerefPointer: __p3)
        case .loadRef(dst: let __p0, ref: let __p1):
            return .loadRef(dst: __p0, ref: __p1)
        case .storeRef(ref: let __p0, src: let __p1, dropOld: let __p2):
            return .storeRef(ref: __p0, src: __p1, dropOld: __p2)
        case .swapRef(dst: let __p0, ref: let __p1, src: let __p2):
            return .swapRef(dst: __p0, ref: __p1, src: __p2)
        case .makeLocalPtrFromRef(dst: let __p0, kind: let __p1, ref: let __p2):
            return .makeLocalPtrFromRef(dst: __p0, kind: (__p1).toCacheDTO(), ref: __p2)
        case .allocPointer(dst: let __p0, kind: let __p1, src: let __p2):
            return .allocPointer(dst: __p0, kind: (__p1).toCacheDTO(), src: __p2)
        case .convertPointer(dst: let __p0, kind: let __p1, src: let __p2):
            return .convertPointer(dst: __p0, kind: (__p1).toCacheDTO(), src: __p2)
        case .derefPointer(dst: let __p0, ptr: let __p1):
            return .derefPointer(dst: __p0, ptr: __p1)
        case .initMoveFlag(flag: let __p0, isMoved: let __p1):
            return .initMoveFlag(flag: __p0, isMoved: __p1)
        case .markMoved(flag: let __p0):
            return .markMoved(flag: __p0)
        case .markLive(flag: let __p0):
            return .markLive(flag: __p0)
        case .checkNotMoved(flag: let __p0, name: let __p1):
            return .checkNotMoved(flag: __p0, name: __p1)
        case .dropValue(src: let __p0, drop: let __p1):
            return .dropValue(src: __p0, drop: (__p1).toCacheDTO())
        case .dropIfLive(src: let __p0, flag: let __p1, drop: let __p2):
            return .dropIfLive(src: __p0, flag: __p1, drop: (__p2).toCacheDTO())
        case .pushDropGuard(reg: let __p0):
            return .pushDropGuard(reg: __p0)
        case .popDropGuard(count: let __p0):
            return .popDropGuard(count: __p0)
        case .pushRegion(obj: let __p0):
            return .pushRegion(obj: __p0)
        case .popRegion:
            return .popRegion
        case .callDirect(dst: let __p0, funcID: let __p1, args: let __p2):
            return .callDirect(dst: __p0, funcID: __p1, args: __p2)
        case .callIndirect(dst: let __p0, callee: let __p1, args: let __p2):
            return .callIndirect(dst: __p0, callee: __p1, args: __p2)
        case .lockMonitor(syncObj: let __p0):
            return .lockMonitor(syncObj: __p0)
        case .unlockMonitor(syncObj: let __p0):
            return .unlockMonitor(syncObj: __p0)
        case .createInvocation(dst: let __p0, funcID: let __p1, captures: let __p2, args: let __p3):
            return .createInvocation(dst: __p0, funcID: __p1, captures: __p2, args: __p3)
        case .intrinsic(dst: let __p0, op: let __p1, typeArgs: let __p2, args: let __p3):
            return .intrinsic(dst: __p0, op: (__p1).toCacheDTO(), typeArgs: (__p2).map { __v345 in (__v345).toCacheDTO() }, args: __p3)
        case .compileError(msg: let __p0):
            return .compileError(msg: __p0)
        case .reflect(dst: let __p0, method: let __p1, targetType: let __p2, args: let __p3):
            return .reflect(dst: __p0, method: __p1, targetType: (__p2).map { __v346 in (__v346).toCacheDTO() }, args: __p3)
        case .reflectMethod(dst: let __p0, target: let __p1, method: let __p2, methodID: let __p3, args: let __p4):
            return .reflectMethod(dst: __p0, target: __p1, method: __p2, methodID: __p3, args: __p4)
        }
    }
}

extension LilaCacheIRInstDTO {
    func toModel() -> IRInst {
        switch self {
        case .loadConst(dst: let __p0, value: let __p1):
            return .loadConst(dst: __p0, value: (__p1).toModel())
        case .copy(dst: let __p0, src: let __p1):
            return .copy(dst: __p0, src: __p1)
        case .unary(dst: let __p0, op: let __p1, src: let __p2):
            return .unary(dst: __p0, op: (__p1).toModel(), src: __p2)
        case .binary(dst: let __p0, op: let __p1, lhs: let __p2, rhs: let __p3):
            return .binary(dst: __p0, op: (__p1).toModel(), lhs: __p2, rhs: __p3)
        case .numericConvert(dst: let __p0, target: let __p1, src: let __p2):
            return .numericConvert(dst: __p0, target: (__p1).toModel(), src: __p2)
        case .loadGlobal(dst: let __p0, globalID: let __p1):
            return .loadGlobal(dst: __p0, globalID: __p1)
        case .storeGlobal(globalID: let __p0, src: let __p1):
            return .storeGlobal(globalID: __p0, src: __p1)
        case .takeGlobal(dst: let __p0, globalID: let __p1, name: let __p2):
            return .takeGlobal(dst: __p0, globalID: __p1, name: __p2)
        case .markGlobalMoved(globalID: let __p0, name: let __p1):
            return .markGlobalMoved(globalID: __p0, name: __p1)
        case .allocCell(dst: let __p0, initial: let __p1):
            return .allocCell(dst: __p0, initial: __p1)
        case .loadCell(dst: let __p0, cell: let __p1):
            return .loadCell(dst: __p0, cell: __p1)
        case .storeCell(cell: let __p0, src: let __p1, dropOld: let __p2):
            return .storeCell(cell: __p0, src: __p1, dropOld: __p2)
        case .makeClosure(dst: let __p0, funcID: let __p1, captures: let __p2):
            return .makeClosure(dst: __p0, funcID: __p1, captures: __p2)
        case .loadCapture(dst: let __p0, index: let __p1):
            return .loadCapture(dst: __p0, index: __p1)
        case .constructStruct(dst: let __p0, typeID: let __p1, fields: let __p2):
            return .constructStruct(dst: __p0, typeID: __p1, fields: __p2)
        case .constructObject(dst: let __p0, typeID: let __p1, fields: let __p2):
            return .constructObject(dst: __p0, typeID: __p1, fields: __p2)
        case .constructSyncObject(dst: let __p0, typeID: let __p1, fields: let __p2):
            return .constructSyncObject(dst: __p0, typeID: __p1, fields: __p2)
        case .constructUnion(dst: let __p0, typeID: let __p1, variantIndex: let __p2, fields: let __p3):
            return .constructUnion(dst: __p0, typeID: __p1, variantIndex: __p2, fields: __p3)
        case .constructBuffer(dst: let __p0, elements: let __p1, capacity: let __p2):
            return .constructBuffer(dst: __p0, elements: __p1, capacity: __p2)
        case .getField(dst: let __p0, target: let __p1, fieldIndex: let __p2):
            return .getField(dst: __p0, target: __p1, fieldIndex: __p2)
        case .getUnionTag(dst: let __p0, target: let __p1):
            return .getUnionTag(dst: __p0, target: __p1)
        case .getUnionField(dst: let __p0, target: let __p1, fieldIndex: let __p2):
            return .getUnionField(dst: __p0, target: __p1, fieldIndex: __p2)
        case .refLocal(dst: let __p0, target: let __p1):
            return .refLocal(dst: __p0, target: __p1)
        case .refGlobal(dst: let __p0, globalID: let __p1):
            return .refGlobal(dst: __p0, globalID: __p1)
        case .refCell(dst: let __p0, cell: let __p1):
            return .refCell(dst: __p0, cell: __p1)
        case .refPointer(dst: let __p0, ptr: let __p1):
            return .refPointer(dst: __p0, ptr: __p1)
        case .refField(dst: let __p0, baseRef: let __p1, fieldIndex: let __p2, autoDerefPointer: let __p3):
            return .refField(dst: __p0, baseRef: __p1, fieldIndex: __p2, autoDerefPointer: __p3)
        case .loadRef(dst: let __p0, ref: let __p1):
            return .loadRef(dst: __p0, ref: __p1)
        case .storeRef(ref: let __p0, src: let __p1, dropOld: let __p2):
            return .storeRef(ref: __p0, src: __p1, dropOld: __p2)
        case .swapRef(dst: let __p0, ref: let __p1, src: let __p2):
            return .swapRef(dst: __p0, ref: __p1, src: __p2)
        case .makeLocalPtrFromRef(dst: let __p0, kind: let __p1, ref: let __p2):
            return .makeLocalPtrFromRef(dst: __p0, kind: (__p1).toModel(), ref: __p2)
        case .allocPointer(dst: let __p0, kind: let __p1, src: let __p2):
            return .allocPointer(dst: __p0, kind: (__p1).toModel(), src: __p2)
        case .convertPointer(dst: let __p0, kind: let __p1, src: let __p2):
            return .convertPointer(dst: __p0, kind: (__p1).toModel(), src: __p2)
        case .derefPointer(dst: let __p0, ptr: let __p1):
            return .derefPointer(dst: __p0, ptr: __p1)
        case .initMoveFlag(flag: let __p0, isMoved: let __p1):
            return .initMoveFlag(flag: __p0, isMoved: __p1)
        case .markMoved(flag: let __p0):
            return .markMoved(flag: __p0)
        case .markLive(flag: let __p0):
            return .markLive(flag: __p0)
        case .checkNotMoved(flag: let __p0, name: let __p1):
            return .checkNotMoved(flag: __p0, name: __p1)
        case .dropValue(src: let __p0, drop: let __p1):
            return .dropValue(src: __p0, drop: (__p1).toModel())
        case .dropIfLive(src: let __p0, flag: let __p1, drop: let __p2):
            return .dropIfLive(src: __p0, flag: __p1, drop: (__p2).toModel())
        case .pushDropGuard(reg: let __p0):
            return .pushDropGuard(reg: __p0)
        case .popDropGuard(count: let __p0):
            return .popDropGuard(count: __p0)
        case .pushRegion(obj: let __p0):
            return .pushRegion(obj: __p0)
        case .popRegion:
            return .popRegion
        case .callDirect(dst: let __p0, funcID: let __p1, args: let __p2):
            return .callDirect(dst: __p0, funcID: __p1, args: __p2)
        case .callIndirect(dst: let __p0, callee: let __p1, args: let __p2):
            return .callIndirect(dst: __p0, callee: __p1, args: __p2)
        case .lockMonitor(syncObj: let __p0):
            return .lockMonitor(syncObj: __p0)
        case .unlockMonitor(syncObj: let __p0):
            return .unlockMonitor(syncObj: __p0)
        case .createInvocation(dst: let __p0, funcID: let __p1, captures: let __p2, args: let __p3):
            return .createInvocation(dst: __p0, funcID: __p1, captures: __p2, args: __p3)
        case .intrinsic(dst: let __p0, op: let __p1, typeArgs: let __p2, args: let __p3):
            return .intrinsic(dst: __p0, op: (__p1).toModel(), typeArgs: (__p2).map { __v347 in (__v347).toModel() }, args: __p3)
        case .compileError(msg: let __p0):
            return .compileError(msg: __p0)
        case .reflect(dst: let __p0, method: let __p1, targetType: let __p2, args: let __p3):
            return .reflect(dst: __p0, method: __p1, targetType: (__p2).map { __v348 in (__v348).toModel() }, args: __p3)
        case .reflectMethod(dst: let __p0, target: let __p1, method: let __p2, methodID: let __p3, args: let __p4):
            return .reflectMethod(dst: __p0, target: __p1, method: __p2, methodID: __p3, args: __p4)
        }
    }
}

extension IRSwitchCase {
    func toCacheDTO() -> LilaCacheIRSwitchCaseDTO {
        LilaCacheIRSwitchCaseDTO(
            variantIndex: self.variantIndex,
            block: self.block
        )
    }
}

extension LilaCacheIRSwitchCaseDTO {
    func toModel() -> IRSwitchCase {
        IRSwitchCase(
            variantIndex: self.variantIndex,
            block: self.block
        )
    }
}

extension IRTerminator {
    func toCacheDTO() -> LilaCacheIRTerminatorDTO {
        switch self {
        case .jump(let __p0):
            return .jump(__p0)
        case .branch(cond: let __p0, thenBlock: let __p1, elseBlock: let __p2):
            return .branch(cond: __p0, thenBlock: __p1, elseBlock: __p2)
        case .switchTag(tag: let __p0, cases: let __p1, defaultBlock: let __p2):
            return .switchTag(tag: __p0, cases: (__p1).map { __v349 in (__v349).toCacheDTO() }, defaultBlock: __p2)
        case .returnValue(let __p0):
            return .returnValue(__p0)
        case .unreachable:
            return .unreachable
        }
    }
}

extension LilaCacheIRTerminatorDTO {
    func toModel() -> IRTerminator {
        switch self {
        case .jump(let __p0):
            return .jump(__p0)
        case .branch(cond: let __p0, thenBlock: let __p1, elseBlock: let __p2):
            return .branch(cond: __p0, thenBlock: __p1, elseBlock: __p2)
        case .switchTag(tag: let __p0, cases: let __p1, defaultBlock: let __p2):
            return .switchTag(tag: __p0, cases: (__p1).map { __v350 in (__v350).toModel() }, defaultBlock: __p2)
        case .returnValue(let __p0):
            return .returnValue(__p0)
        case .unreachable:
            return .unreachable
        }
    }
}

extension IRMonitorUnwindSite {
    func toCacheDTO() -> LilaCacheIRMonitorUnwindSiteDTO {
        LilaCacheIRMonitorUnwindSiteDTO(
            blockID: self.blockID,
            instructionIndex: self.instructionIndex,
            monitors: self.monitors
        )
    }
}

extension LilaCacheIRMonitorUnwindSiteDTO {
    func toModel() -> IRMonitorUnwindSite {
        IRMonitorUnwindSite(
            blockID: self.blockID,
            instructionIndex: self.instructionIndex,
            monitors: self.monitors
        )
    }
}

extension IRMonitorUnwindContract {
    func toCacheDTO() -> LilaCacheIRMonitorUnwindContractDTO {
        LilaCacheIRMonitorUnwindContractDTO(
            policy: (self.policy).toCacheDTO(),
            sites: (self.sites).map { __v351 in (__v351).toCacheDTO() }
        )
    }
}

extension LilaCacheIRMonitorUnwindContractDTO {
    func toModel() -> IRMonitorUnwindContract {
        IRMonitorUnwindContract(
            policy: (self.policy).toModel(),
            sites: (self.sites).map { __v352 in (__v352).toModel() }
        )
    }
}

extension IRMonitorUnwindContract.Policy {
    func toCacheDTO() -> LilaCacheIRMonitorUnwindContractPolicyDTO {
        switch self {
        case .none:
            return .none
        case .unlockActiveLIFO:
            return .unlockActiveLIFO
        }
    }
}

extension LilaCacheIRMonitorUnwindContractPolicyDTO {
    func toModel() -> IRMonitorUnwindContract.Policy {
        switch self {
        case .none:
            return .none
        case .unlockActiveLIFO:
            return .unlockActiveLIFO
        }
    }
}

extension IRBasicBlock {
    func toCacheDTO() -> LilaCacheIRBasicBlockDTO {
        LilaCacheIRBasicBlockDTO(
            id: self.id,
            label: self.label,
            instructions: (self.instructions).map { __v353 in (__v353).toCacheDTO() },
            terminator: (self.terminator).toCacheDTO(),
            trapUnwindMonitors: self.trapUnwindMonitors
        )
    }
}

extension LilaCacheIRBasicBlockDTO {
    func toModel() -> IRBasicBlock {
        IRBasicBlock(
            id: self.id,
            label: self.label,
            instructions: (self.instructions).map { __v354 in (__v354).toModel() },
            terminator: (self.terminator).toModel(),
            trapUnwindMonitors: self.trapUnwindMonitors
        )
    }
}

extension IRFunction {
    func toCacheDTO() -> LilaCacheIRFunctionDTO {
        LilaCacheIRFunctionDTO(
            id: self.id,
            name: self.name,
            displayName: self.displayName,
            params: (self.params).map { __v355 in (__v355).toCacheDTO() },
            returnType: (self.returnType).toCacheDTO(),
            returnIRType: (self.returnIRType).toCacheDTO(),
            effects: (self.effects).toCacheDTO(),
            annotations: (self.annotations).toCacheDTO(),
            captureCount: self.captureCount,
            captures: (self.captures).map { __v356 in (__v356).toCacheDTO() },
            isSynchronizedMethod: self.isSynchronizedMethod,
            isIsolatedObjectMethod: self.isIsolatedObjectMethod,
            isComptimeOnly: self.isComptimeOnly,
            paramRegs: self.paramRegs,
            locals: (self.locals).map { __v357 in (__v357).toCacheDTO() },
            blocks: (self.blocks).map { __v358 in (__v358).toCacheDTO() },
            monitorUnwind: (self.monitorUnwind).toCacheDTO()
        )
    }
}

extension LilaCacheIRFunctionDTO {
    func toModel() -> IRFunction {
        IRFunction(
            id: self.id,
            name: self.name,
            displayName: self.displayName,
            params: (self.params).map { __v359 in (__v359).toModel() },
            returnType: (self.returnType).toModel(),
            returnIRType: (self.returnIRType).toModel(),
            effects: (self.effects).toModel(),
            annotations: (self.annotations).toModel(),
            captureCount: self.captureCount,
            captures: (self.captures).map { __v360 in (__v360).toModel() },
            isSynchronizedMethod: self.isSynchronizedMethod,
            isIsolatedObjectMethod: self.isIsolatedObjectMethod,
            isComptimeOnly: self.isComptimeOnly,
            paramRegs: self.paramRegs,
            locals: (self.locals).map { __v361 in (__v361).toModel() },
            blocks: (self.blocks).map { __v362 in (__v362).toModel() },
            monitorUnwind: (self.monitorUnwind).toModel()
        )
    }
}

extension IRLayoutTable {
    func toCacheDTO() -> LilaCacheIRLayoutTableDTO {
        LilaCacheIRLayoutTableDTO(
            structs: (self.structs).map { __v363 in (__v363).toCacheDTO() },
            objects: (self.objects).map { __v364 in (__v364).toCacheDTO() },
            unions: (self.unions).map { __v365 in (__v365).toCacheDTO() },
            globals: (self.globals).map { __v366 in (__v366).toCacheDTO() },
            globalInitOrder: self.globalInitOrder,
            builtinLayouts: (self.builtinLayouts).map { __v367 in (__v367).toCacheDTO() },
            bufferLayouts: (self.bufferLayouts).map { __v368 in (__v368).toCacheDTO() },
            structIDByName: self.structIDByName,
            objectIDByName: self.objectIDByName,
            unionIDByName: self.unionIDByName,
            globalIDByName: self.globalIDByName
        )
    }
}

extension LilaCacheIRLayoutTableDTO {
    func toModel() -> IRLayoutTable {
        var result = IRLayoutTable()
        result.structs = (self.structs).map { __v369 in (__v369).toModel() }
        result.objects = (self.objects).map { __v370 in (__v370).toModel() }
        result.unions = (self.unions).map { __v371 in (__v371).toModel() }
        result.globals = (self.globals).map { __v372 in (__v372).toModel() }
        result.globalInitOrder = self.globalInitOrder
        result.builtinLayouts = (self.builtinLayouts).map { __v373 in (__v373).toModel() }
        result.bufferLayouts = (self.bufferLayouts).map { __v374 in (__v374).toModel() }
        result.structIDByName = self.structIDByName
        result.objectIDByName = self.objectIDByName
        result.unionIDByName = self.unionIDByName
        result.globalIDByName = self.globalIDByName
        return result
    }
}

extension IRFunctionSourceSpans {
    func toCacheDTO() -> LilaCacheIRFunctionSourceSpansDTO {
        LilaCacheIRFunctionSourceSpansDTO(
            instructionSpans: (self.instructionSpans).map { __v375 in (__v375).map { __v376 in (__v376).map { __v377 in (__v377).toCacheDTO() } } },
            terminatorSpans: (self.terminatorSpans).map { __v378 in (__v378).map { __v379 in (__v379).toCacheDTO() } }
        )
    }
}

extension LilaCacheIRFunctionSourceSpansDTO {
    func toModel() -> IRFunctionSourceSpans {
        IRFunctionSourceSpans(
            instructionSpans: (self.instructionSpans).map { __v380 in (__v380).map { __v381 in (__v381).map { __v382 in (__v382).toModel() } } },
            terminatorSpans: (self.terminatorSpans).map { __v383 in (__v383).map { __v384 in (__v384).toModel() } }
        )
    }
}

extension IRModule {
    func toCacheDTO() -> LilaCacheIRModuleDTO {
        LilaCacheIRModuleDTO(
            layouts: (self.layouts).toCacheDTO(),
            functions: (self.functions).map { __v385 in (__v385).toCacheDTO() },
            mainFuncID: self.mainFuncID,
            funcIDByName: self.funcIDByName,
            functionSourceSpans: Dictionary(uniqueKeysWithValues: (self.functionSourceSpans).map { (__v386, __v387) in (__v386, (__v387).toCacheDTO()) })
        )
    }
}

extension LilaCacheIRModuleDTO {
    func toModel() -> IRModule {
        var result = IRModule()
        result.layouts = (self.layouts).toModel()
        result.functions = (self.functions).map { __v388 in (__v388).toModel() }
        result.mainFuncID = self.mainFuncID
        result.funcIDByName = self.funcIDByName
        result.functionSourceSpans = Dictionary(uniqueKeysWithValues: (self.functionSourceSpans).map { (__v389, __v390) in (__v389, (__v390).toModel()) })
        return result
    }
}

extension RawOpenDirective {
    func toCacheDTO() -> LilaCacheRawOpenDirectiveDTO {
        LilaCacheRawOpenDirectiveDTO(
            isPublic: self.isPublic,
            path: self.path,
            kind: (self.kind).toCacheDTO()
        )
    }
}

extension LilaCacheRawOpenDirectiveDTO {
    func toModel() -> RawOpenDirective {
        RawOpenDirective(
            isPublic: self.isPublic,
            path: self.path,
            kind: (self.kind).toModel()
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
            hasDocComment: self.hasDocComment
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
            hasDocComment: self.hasDocComment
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

extension LilaTypeChecker.AccessPath {
    func toCacheDTO() -> LilaCacheLilaTypeCheckerAccessPathDTO {
        LilaCacheLilaTypeCheckerAccessPathDTO(
            rootScopeDepth: self.rootScopeDepth,
            rootName: self.rootName,
            fields: self.fields
        )
    }
}

extension LilaCacheLilaTypeCheckerAccessPathDTO {
    func toModel() -> LilaTypeChecker.AccessPath {
        LilaTypeChecker.AccessPath(
            rootScopeDepth: self.rootScopeDepth,
            rootName: self.rootName,
            fields: self.fields
        )
    }
}

extension LilaTypeChecker.BorrowLockMode {
    func toCacheDTO() -> LilaCacheLilaTypeCheckerBorrowLockModeDTO {
        switch self {
        case .read:
            return .read
        case .exclusive:
            return .exclusive
        }
    }
}

extension LilaCacheLilaTypeCheckerBorrowLockModeDTO {
    func toModel() -> LilaTypeChecker.BorrowLockMode {
        switch self {
        case .read:
            return .read
        case .exclusive:
            return .exclusive
        }
    }
}

extension LilaTypeChecker.ProvenanceRoot {
    func toCacheDTO() -> LilaCacheLilaTypeCheckerProvenanceRootDTO {
        LilaCacheLilaTypeCheckerProvenanceRootDTO(
            path: (self.path).toCacheDTO(),
            mode: (self.mode).toCacheDTO(),
            originatesFromOwnedOrDirectSource: self.originatesFromOwnedOrDirectSource
        )
    }
}

extension LilaCacheLilaTypeCheckerProvenanceRootDTO {
    func toModel() -> LilaTypeChecker.ProvenanceRoot {
        LilaTypeChecker.ProvenanceRoot(
            path: (self.path).toModel(),
            mode: (self.mode).toModel(),
            originatesFromOwnedOrDirectSource: self.originatesFromOwnedOrDirectSource
        )
    }
}

extension LilaTypeChecker.TwoComponentProvenance {
    func toCacheDTO() -> LilaCacheLilaTypeCheckerTwoComponentProvenanceDTO {
        LilaCacheLilaTypeCheckerTwoComponentProvenanceDTO(
            inherited: (self.inherited).map { __v449 in (__v449).toCacheDTO() },
            cursorLocks: (self.cursorLocks).map { __v450 in (__v450).toCacheDTO() }
        )
    }
}

extension LilaCacheLilaTypeCheckerTwoComponentProvenanceDTO {
    func toModel() -> LilaTypeChecker.TwoComponentProvenance {
        LilaTypeChecker.TwoComponentProvenance(
            inherited: (self.inherited).map { __v451 in (__v451).toModel() },
            cursorLocks: (self.cursorLocks).map { __v452 in (__v452).toModel() }
        )
    }
}

extension LilaTypeChecker.UnannotatedWhereHelperUsage {
    func toCacheDTO() -> LilaCacheLilaTypeCheckerUnannotatedWhereHelperUsageDTO {
        LilaCacheLilaTypeCheckerUnannotatedWhereHelperUsageDTO(
            usedEffects: (self.usedEffects).toCacheDTO(),
            violatesPurity: self.violatesPurity,
            invokedEffectAgnosticRequirement: self.invokedEffectAgnosticRequirement
        )
    }
}

extension LilaCacheLilaTypeCheckerUnannotatedWhereHelperUsageDTO {
    func toModel() -> LilaTypeChecker.UnannotatedWhereHelperUsage {
        LilaTypeChecker.UnannotatedWhereHelperUsage(
            usedEffects: (self.usedEffects).toModel(),
            violatesPurity: self.violatesPurity,
            invokedEffectAgnosticRequirement: self.invokedEffectAgnosticRequirement
        )
    }
}

extension LilaTypeChecker.TopLevelLetComptimeInfo {
    func toCacheDTO() -> LilaCacheLilaTypeCheckerTopLevelLetComptimeInfoDTO {
        LilaCacheLilaTypeCheckerTopLevelLetComptimeInfoDTO(
            isComptimeEvaluable: self.isComptimeEvaluable,
            disallowedEffects: (self.disallowedEffects).toCacheDTO(),
            loweredDecl: (self.loweredDecl).map { __v453 in (__v453).toCacheDTO() }
        )
    }
}

extension LilaCacheLilaTypeCheckerTopLevelLetComptimeInfoDTO {
    func toModel() -> LilaTypeChecker.TopLevelLetComptimeInfo {
        LilaTypeChecker.TopLevelLetComptimeInfo(
            isComptimeEvaluable: self.isComptimeEvaluable,
            disallowedEffects: (self.disallowedEffects).toModel(),
            loweredDecl: (self.loweredDecl).map { __v454 in (__v454).toModel() }
        )
    }
}

extension LilaTypeChecker.TemplateStrictnessAggregate {
    func toCacheDTO() -> LilaCacheLilaTypeCheckerTemplateStrictnessAggregateDTO {
        LilaCacheLilaTypeCheckerTemplateStrictnessAggregateDTO(
            displayName: self.displayName,
            annotations: (self.annotations).toCacheDTO(),
            level: (self.level).toCacheDTO(),
            isSingleExprBody: self.isSingleExprBody,
            isExempt: self.isExempt,
            paramNames: self.paramNames,
            readParams: self.readParams,
            mutatedParams: self.mutatedParams,
            isMutatingMethod: self.isMutatingMethod,
            objectName: self.objectName,
            requiresMutatingViaTypespec: self.requiresMutatingViaTypespec,
            didMutateSelf: self.didMutateSelf,
            usedEffects: (self.usedEffects).toCacheDTO(),
            violatesPurity: self.violatesPurity,
            invokedEffectAgnosticRequirement: self.invokedEffectAgnosticRequirement,
            specializationCount: self.specializationCount
        )
    }
}

extension LilaCacheLilaTypeCheckerTemplateStrictnessAggregateDTO {
    func toModel() -> LilaTypeChecker.TemplateStrictnessAggregate {
        LilaTypeChecker.TemplateStrictnessAggregate(
            displayName: self.displayName,
            annotations: (self.annotations).toModel(),
            level: (self.level).toModel(),
            isSingleExprBody: self.isSingleExprBody,
            isExempt: self.isExempt,
            paramNames: self.paramNames,
            readParams: self.readParams,
            mutatedParams: self.mutatedParams,
            isMutatingMethod: self.isMutatingMethod,
            objectName: self.objectName,
            requiresMutatingViaTypespec: self.requiresMutatingViaTypespec,
            didMutateSelf: self.didMutateSelf,
            usedEffects: (self.usedEffects).toModel(),
            violatesPurity: self.violatesPurity,
            invokedEffectAgnosticRequirement: self.invokedEffectAgnosticRequirement,
            specializationCount: self.specializationCount
        )
    }
}

extension LilaCompileWarning {
    func toCacheDTO() -> LilaCacheLilaCompileWarningDTO {
        LilaCacheLilaCompileWarningDTO(
            message: self.message,
            span: (self.span).map { __v455 in (__v455).toCacheDTO() }
        )
    }
}

extension LilaCacheLilaCompileWarningDTO {
    func toModel() -> LilaCompileWarning {
        LilaCompileWarning(
            message: self.message,
            span: (self.span).map { __v456 in (__v456).toModel() }
        )
    }
}

extension OperatorKey {
    func toCacheDTO() -> LilaCacheOperatorKeyDTO {
        LilaCacheOperatorKeyDTO(
            op: (self.op).toCacheDTO(),
            arity: self.arity
        )
    }
}

extension LilaCacheOperatorKeyDTO {
    func toModel() -> OperatorKey {
        OperatorKey(
            op: (self.op).toModel(),
            arity: self.arity
        )
    }
}

extension IsolationOrigin {
    func toCacheDTO() -> LilaCacheIsolationOriginDTO {
        LilaCacheIsolationOriginDTO(
            objectName: self.objectName,
            fieldName: self.fieldName,
            pathDescription: self.pathDescription
        )
    }
}

extension LilaCacheIsolationOriginDTO {
    func toModel() -> IsolationOrigin {
        IsolationOrigin(
            objectName: self.objectName,
            fieldName: self.fieldName,
            pathDescription: self.pathDescription
        )
    }
}

extension InvocationArgDescriptor {
    func toCacheDTO() -> LilaCacheInvocationArgDescriptorDTO {
        LilaCacheInvocationArgDescriptorDTO(
            name: self.name,
            type: (self.type).toCacheDTO(),
            access: self.access,
            isMutable: self.isMutable,
            isTransferred: self.isTransferred
        )
    }
}

extension LilaCacheInvocationArgDescriptorDTO {
    func toModel() -> InvocationArgDescriptor {
        InvocationArgDescriptor(
            name: self.name,
            type: (self.type).toModel(),
            access: self.access,
            isMutable: self.isMutable,
            isTransferred: self.isTransferred
        )
    }
}

extension InvocationDescriptor {
    func toCacheDTO() -> LilaCacheInvocationDescriptorDTO {
        LilaCacheInvocationDescriptorDTO(
            targetCanonicalName: self.targetCanonicalName,
            targetDisplayName: self.targetDisplayName,
            args: (self.args).map { __v457 in (__v457).toCacheDTO() },
            returnType: (self.returnType).toCacheDTO(),
            annotations: (self.annotations).toCacheDTO(),
            effectiveEffects: (self.effectiveEffects).toCacheDTO(),
            containsLocalAccess: self.containsLocalAccess
        )
    }
}

extension LilaCacheInvocationDescriptorDTO {
    func toModel() -> InvocationDescriptor {
        InvocationDescriptor(
            targetCanonicalName: self.targetCanonicalName,
            targetDisplayName: self.targetDisplayName,
            args: (self.args).map { __v458 in (__v458).toModel() },
            returnType: (self.returnType).toModel(),
            annotations: (self.annotations).toModel(),
            effectiveEffects: (self.effectiveEffects).toModel(),
            containsLocalAccess: self.containsLocalAccess
        )
    }
}

extension InvocationOrigin {
    func toCacheDTO() -> LilaCacheInvocationOriginDTO {
        switch self {
        case .unique(let __p0):
            return .unique((__p0).toCacheDTO())
        case .unknown(reason: let __p0):
            return .unknown(reason: __p0)
        }
    }
}

extension LilaCacheInvocationOriginDTO {
    func toModel() -> InvocationOrigin {
        switch self {
        case .unique(let __p0):
            return .unique((__p0).toModel())
        case .unknown(reason: let __p0):
            return .unknown(reason: __p0)
        }
    }
}

extension CheckedVarBinding {
    func toCacheDTO() -> LilaCacheCheckedVarBindingDTO {
        LilaCacheCheckedVarBindingDTO(
            type: (self.type).toCacheDTO(),
            isMutable: self.isMutable,
            localOrigin: (self.localOrigin).map { __v459 in (__v459).toCacheDTO() },
            localProvenance: (self.localProvenance).toCacheDTO(),
            isolationOrigin: (self.isolationOrigin).map { __v460 in (__v460).toCacheDTO() },
            invocationOrigin: (self.invocationOrigin).map { __v461 in (__v461).toCacheDTO() },
            containsLocalAccess: self.containsLocalAccess,
            derivedThroughLink: self.derivedThroughLink,
            isAbstractComptimeInvocation: self.isAbstractComptimeInvocation,
            isTakeParam: self.isTakeParam,
            isWhereComptimeConst: self.isWhereComptimeConst,
            comptimeMatchConstExpr: (self.comptimeMatchConstExpr).map { __v462 in (__v462).toCacheDTO() },
            comptimeMatchReflectType: (self.comptimeMatchReflectType).map { __v463 in (__v463).toCacheDTO() },
            comptimeMatchVMValueID: self.comptimeMatchVMValueID
        )
    }
}

extension LilaCacheCheckedVarBindingDTO {
    func toModel() -> CheckedVarBinding {
        CheckedVarBinding(
            type: (self.type).toModel(),
            isMutable: self.isMutable,
            localOrigin: (self.localOrigin).map { __v464 in (__v464).toModel() },
            localProvenance: (self.localProvenance).toModel(),
            isolationOrigin: (self.isolationOrigin).map { __v465 in (__v465).toModel() },
            invocationOrigin: (self.invocationOrigin).map { __v466 in (__v466).toModel() },
            containsLocalAccess: self.containsLocalAccess,
            derivedThroughLink: self.derivedThroughLink,
            isAbstractComptimeInvocation: self.isAbstractComptimeInvocation,
            isTakeParam: self.isTakeParam,
            isWhereComptimeConst: self.isWhereComptimeConst,
            comptimeMatchConstExpr: (self.comptimeMatchConstExpr).map { __v467 in (__v467).toModel() },
            comptimeMatchReflectType: (self.comptimeMatchReflectType).map { __v468 in (__v468).toModel() },
            comptimeMatchVMValueID: self.comptimeMatchVMValueID
        )
    }
}

extension CheckedFunctionSig {
    func toCacheDTO() -> LilaCacheCheckedFunctionSigDTO {
        LilaCacheCheckedFunctionSigDTO(
            annotations: (self.annotations).toCacheDTO(),
            isComptime: self.isComptime,
            canonicalName: self.canonicalName,
            callGraphID: self.callGraphID,
            typeParams: (self.typeParams).map { __v469 in (__v469).toCacheDTO() },
            params: (self.params).map { __v470 in (__v470).toCacheDTO() },
            returnType: (self.returnType).toCacheDTO(),
            isSingleExprBody: self.isSingleExprBody,
            isUnannotatedWhereHelper: self.isUnannotatedWhereHelper,
            rawBody: (self.rawBody).map { __v471 in (__v471).map { __v472 in (__v472).toCacheDTO() } },
            rawWhereDecls: (self.rawWhereDecls).map { __v473 in (__v473).map { __v474 in (__v474).toCacheDTO() } },
            comptimeBody: (self.comptimeBody).map { __v475 in (__v475).map { __v476 in (__v476).toCacheDTO() } },
            definingScopeDepth: self.definingScopeDepth
        )
    }
}

extension LilaCacheCheckedFunctionSigDTO {
    func toModel() -> CheckedFunctionSig {
        CheckedFunctionSig(
            annotations: (self.annotations).toModel(),
            isComptime: self.isComptime,
            canonicalName: self.canonicalName,
            callGraphID: self.callGraphID,
            typeParams: (self.typeParams).map { __v477 in (__v477).toModel() },
            params: (self.params).map { __v478 in (__v478).toModel() },
            returnType: (self.returnType).toModel(),
            isSingleExprBody: self.isSingleExprBody,
            isUnannotatedWhereHelper: self.isUnannotatedWhereHelper,
            rawBody: (self.rawBody).map { __v479 in (__v479).map { __v480 in (__v480).toModel() } },
            rawWhereDecls: (self.rawWhereDecls).map { __v481 in (__v481).map { __v482 in (__v482).toModel() } },
            comptimeBody: (self.comptimeBody).map { __v483 in (__v483).map { __v484 in (__v484).toModel() } },
            definingScopeDepth: self.definingScopeDepth
        )
    }
}

extension CheckedStructDef {
    func toCacheDTO() -> LilaCacheCheckedStructDefDTO {
        LilaCacheCheckedStructDefDTO(
            isLocal: self.isLocal,
            name: self.name,
            typeParams: (self.typeParams).map { __v485 in (__v485).toCacheDTO() },
            conformances: (self.conformances).map { __v486 in (__v486).toCacheDTO() },
            fields: (self.fields).map { __v487 in (__v487).toCacheDTO() },
            deinitBody: (self.deinitBody).map { __v488 in (__v488).map { __v489 in (__v489).toCacheDTO() } },
            deinitEffects: (self.deinitEffects).toCacheDTO(),
            definingScopeDepth: self.definingScopeDepth,
            isIsolatedWhereType: self.isIsolatedWhereType
        )
    }
}

extension LilaCacheCheckedStructDefDTO {
    func toModel() -> CheckedStructDef {
        CheckedStructDef(
            isLocal: self.isLocal,
            name: self.name,
            typeParams: (self.typeParams).map { __v490 in (__v490).toModel() },
            conformances: (self.conformances).map { __v491 in (__v491).toModel() },
            fields: (self.fields).map { __v492 in (__v492).toModel() },
            deinitBody: (self.deinitBody).map { __v493 in (__v493).map { __v494 in (__v494).toModel() } },
            deinitEffects: (self.deinitEffects).toModel(),
            definingScopeDepth: self.definingScopeDepth,
            isIsolatedWhereType: self.isIsolatedWhereType
        )
    }
}

extension CheckedUnionDef {
    func toCacheDTO() -> LilaCacheCheckedUnionDefDTO {
        LilaCacheCheckedUnionDefDTO(
            annotations: (self.annotations).toCacheDTO(),
            name: self.name,
            callGraphID: self.callGraphID,
            typeParams: (self.typeParams).map { __v495 in (__v495).toCacheDTO() },
            conformances: (self.conformances).map { __v496 in (__v496).toCacheDTO() },
            associatedTypes: Dictionary(uniqueKeysWithValues: (self.associatedTypes).map { (__v497, __v498) in (__v497, (__v498).toCacheDTO()) }),
            variants: (self.variants).map { __v499 in (__v499).toCacheDTO() },
            methods: Dictionary(uniqueKeysWithValues: (self.methods).map { (__v500, __v501) in (__v500, (__v501).toCacheDTO()) }),
            operators: Dictionary(uniqueKeysWithValues: (self.operators).map { (__v502, __v503) in ((__v502).toCacheDTO(), (__v503).toCacheDTO()) }),
            rawMethods: (self.rawMethods).map { __v504 in (__v504).toCacheDTO() },
            rawOperators: (self.rawOperators).map { __v505 in (__v505).toCacheDTO() },
            definingScopeDepth: self.definingScopeDepth,
            isBuiltIn: self.isBuiltIn,
            isIsolatedWhereType: self.isIsolatedWhereType
        )
    }
}

extension LilaCacheCheckedUnionDefDTO {
    func toModel() -> CheckedUnionDef {
        CheckedUnionDef(
            annotations: (self.annotations).toModel(),
            name: self.name,
            callGraphID: self.callGraphID,
            typeParams: (self.typeParams).map { __v506 in (__v506).toModel() },
            conformances: (self.conformances).map { __v507 in (__v507).toModel() },
            associatedTypes: Dictionary(uniqueKeysWithValues: (self.associatedTypes).map { (__v508, __v509) in (__v508, (__v509).toModel()) }),
            variants: (self.variants).map { __v510 in (__v510).toModel() },
            methods: Dictionary(uniqueKeysWithValues: (self.methods).map { (__v511, __v512) in (__v511, (__v512).toModel()) }),
            operators: Dictionary(uniqueKeysWithValues: (self.operators).map { (__v513, __v514) in ((__v513).toModel(), (__v514).toModel()) }),
            rawMethods: (self.rawMethods).map { __v515 in (__v515).toModel() },
            rawOperators: (self.rawOperators).map { __v516 in (__v516).toModel() },
            definingScopeDepth: self.definingScopeDepth,
            isBuiltIn: self.isBuiltIn,
            isIsolatedWhereType: self.isIsolatedWhereType
        )
    }
}

extension CheckedObjectDef {
    func toCacheDTO() -> LilaCacheCheckedObjectDefDTO {
        LilaCacheCheckedObjectDefDTO(
            annotations: (self.annotations).toCacheDTO(),
            isLocal: self.isLocal,
            isSynchronized: self.isSynchronized,
            isIsolated: self.isIsolated,
            name: self.name,
            callGraphID: self.callGraphID,
            typeParams: (self.typeParams).map { __v517 in (__v517).toCacheDTO() },
            conformances: (self.conformances).map { __v518 in (__v518).toCacheDTO() },
            associatedTypes: Dictionary(uniqueKeysWithValues: (self.associatedTypes).map { (__v519, __v520) in (__v519, (__v520).toCacheDTO()) }),
            fields: (self.fields).map { __v521 in (__v521).toCacheDTO() },
            initializer: (self.initializer).map { __v522 in (__v522).toCacheDTO() },
            deinitDecl: (self.deinitDecl).map { __v523 in (__v523).toCacheDTO() },
            methods: Dictionary(uniqueKeysWithValues: (self.methods).map { (__v524, __v525) in (__v524, (__v525).toCacheDTO()) }),
            operators: Dictionary(uniqueKeysWithValues: (self.operators).map { (__v526, __v527) in ((__v526).toCacheDTO(), (__v527).toCacheDTO()) }),
            rawMethods: (self.rawMethods).map { __v528 in (__v528).toCacheDTO() },
            rawOperators: (self.rawOperators).map { __v529 in (__v529).toCacheDTO() },
            whereDecls: (self.whereDecls).map { __v530 in (__v530).toCacheDTO() },
            definingScopeDepth: self.definingScopeDepth
        )
    }
}

extension LilaCacheCheckedObjectDefDTO {
    func toModel() -> CheckedObjectDef {
        CheckedObjectDef(
            annotations: (self.annotations).toModel(),
            isLocal: self.isLocal,
            isSynchronized: self.isSynchronized,
            isIsolated: self.isIsolated,
            name: self.name,
            callGraphID: self.callGraphID,
            typeParams: (self.typeParams).map { __v531 in (__v531).toModel() },
            conformances: (self.conformances).map { __v532 in (__v532).toModel() },
            associatedTypes: Dictionary(uniqueKeysWithValues: (self.associatedTypes).map { (__v533, __v534) in (__v533, (__v534).toModel()) }),
            fields: (self.fields).map { __v535 in (__v535).toModel() },
            initializer: (self.initializer).map { __v536 in (__v536).toModel() },
            deinitDecl: (self.deinitDecl).map { __v537 in (__v537).toModel() },
            methods: Dictionary(uniqueKeysWithValues: (self.methods).map { (__v538, __v539) in (__v538, (__v539).toModel()) }),
            operators: Dictionary(uniqueKeysWithValues: (self.operators).map { (__v540, __v541) in ((__v540).toModel(), (__v541).toModel()) }),
            rawMethods: (self.rawMethods).map { __v542 in (__v542).toModel() },
            rawOperators: (self.rawOperators).map { __v543 in (__v543).toModel() },
            whereDecls: (self.whereDecls).map { __v544 in (__v544).toModel() },
            definingScopeDepth: self.definingScopeDepth
        )
    }
}

extension CheckedNewtypeDef {
    func toCacheDTO() -> LilaCacheCheckedNewtypeDefDTO {
        LilaCacheCheckedNewtypeDefDTO(
            name: self.name,
            immediateUnderlying: (self.immediateUnderlying).toCacheDTO(),
            baseRuntimeType: (self.baseRuntimeType).toCacheDTO(),
            conformances: (self.conformances).map { __v545 in (__v545).toCacheDTO() }
        )
    }
}

extension LilaCacheCheckedNewtypeDefDTO {
    func toModel() -> CheckedNewtypeDef {
        CheckedNewtypeDef(
            name: self.name,
            immediateUnderlying: (self.immediateUnderlying).toModel(),
            baseRuntimeType: (self.baseRuntimeType).toModel(),
            conformances: (self.conformances).map { __v546 in (__v546).toModel() }
        )
    }
}

extension CheckedTypespecDef {
    func toCacheDTO() -> LilaCacheCheckedTypespecDefDTO {
        LilaCacheCheckedTypespecDefDTO(
            name: self.name,
            isBuiltIn: self.isBuiltIn,
            isSealed: self.isSealed,
            typeParams: (self.typeParams).map { __v547 in (__v547).toCacheDTO() },
            permittedTypes: (self.permittedTypes).map { __v548 in __v548 },
            body: (self.body).map { __v549 in (__v549).toCacheDTO() }
        )
    }
}

extension LilaCacheCheckedTypespecDefDTO {
    func toModel() -> CheckedTypespecDef {
        CheckedTypespecDef(
            name: self.name,
            isBuiltIn: self.isBuiltIn,
            isSealed: self.isSealed,
            typeParams: (self.typeParams).map { __v550 in (__v550).toModel() },
            permittedTypes: (self.permittedTypes).map { __v551 in __v551 },
            body: (self.body).map { __v552 in (__v552).toModel() }
        )
    }
}

extension CheckedGenericAlias {
    func toCacheDTO() -> LilaCacheCheckedGenericAliasDTO {
        LilaCacheCheckedGenericAliasDTO(
            name: self.name,
            typeParams: (self.typeParams).map { __v553 in (__v553).toCacheDTO() },
            target: (self.target).toCacheDTO()
        )
    }
}

extension LilaCacheCheckedGenericAliasDTO {
    func toModel() -> CheckedGenericAlias {
        CheckedGenericAlias(
            name: self.name,
            typeParams: (self.typeParams).map { __v554 in (__v554).toModel() },
            target: (self.target).toModel()
        )
    }
}

extension CheckedGenericFunctionAlias {
    func toCacheDTO() -> LilaCacheCheckedGenericFunctionAliasDTO {
        LilaCacheCheckedGenericFunctionAliasDTO(
            name: self.name,
            canonicalName: self.canonicalName,
            aliasTypeParams: (self.aliasTypeParams).map { __v555 in (__v555).toCacheDTO() },
            targetFunction: (self.targetFunction).toCacheDTO(),
            targetTypeArgs: (self.targetTypeArgs).map { __v556 in (__v556).toCacheDTO() }
        )
    }
}

extension LilaCacheCheckedGenericFunctionAliasDTO {
    func toModel() -> CheckedGenericFunctionAlias {
        CheckedGenericFunctionAlias(
            name: self.name,
            canonicalName: self.canonicalName,
            aliasTypeParams: (self.aliasTypeParams).map { __v557 in (__v557).toModel() },
            targetFunction: (self.targetFunction).toModel(),
            targetTypeArgs: (self.targetTypeArgs).map { __v558 in (__v558).toModel() }
        )
    }
}

extension LilaTypeScope {
    func toCacheDTO() -> LilaCacheLilaTypeScopeDTO {
        LilaCacheLilaTypeScopeDTO(
            variables: Dictionary(uniqueKeysWithValues: self.variables.dictionary.map { (__v559, __v560) in (__v559, (__v560).toCacheDTO()) }),
            functions: Dictionary(uniqueKeysWithValues: self.functions.dictionary.map { (__v561, __v562) in (__v561, (__v562).toCacheDTO()) }),
            functionAliases: Dictionary(uniqueKeysWithValues: self.functionAliases.dictionary.map { (__v563, __v564) in (__v563, (__v564).toCacheDTO()) }),
            structs: Dictionary(uniqueKeysWithValues: self.structs.dictionary.map { (__v565, __v566) in (__v565, (__v566).toCacheDTO()) }),
            unions: Dictionary(uniqueKeysWithValues: self.unions.dictionary.map { (__v567, __v568) in (__v567, (__v568).toCacheDTO()) }),
            objects: Dictionary(uniqueKeysWithValues: self.objects.dictionary.map { (__v569, __v570) in (__v569, (__v570).toCacheDTO()) }),
            newtypes: Dictionary(uniqueKeysWithValues: self.newtypes.dictionary.map { (__v571, __v572) in (__v571, (__v572).toCacheDTO()) }),
            typeAliases: Dictionary(uniqueKeysWithValues: self.typeAliases.dictionary.map { (__v573, __v574) in (__v573, (__v574).toCacheDTO()) }),
            typespecs: Dictionary(uniqueKeysWithValues: self.typespecs.dictionary.map { (__v575, __v576) in (__v575, (__v576).toCacheDTO()) }),
            typespecAliases: self.typespecAliases.dictionary,
            genericAliases: Dictionary(uniqueKeysWithValues: self.genericAliases.dictionary.map { (__v577, __v578) in (__v577, (__v578).toCacheDTO()) }),
            genericFunctionAliases: Dictionary(uniqueKeysWithValues: self.genericFunctionAliases.dictionary.map { (__v579, __v580) in (__v579, (__v580).toCacheDTO()) })
        )
    }
}

extension LilaCacheLilaTypeScopeDTO {
    func toModel() -> LilaTypeScope {
        var result = LilaTypeScope()
        result.variables = LilaJournaledDictionary(.scopeVariables, Dictionary(uniqueKeysWithValues: (self.variables).map { (__v581, __v582) in (__v581, (__v582).toModel()) }))
        result.functions = LilaJournaledDictionary(.scopeFunctions, Dictionary(uniqueKeysWithValues: (self.functions).map { (__v583, __v584) in (__v583, (__v584).toModel()) }))
        result.functionAliases = LilaJournaledDictionary(.scopeFunctionAliases, Dictionary(uniqueKeysWithValues: (self.functionAliases).map { (__v585, __v586) in (__v585, (__v586).toModel()) }))
        result.structs = LilaJournaledDictionary(.scopeStructs, Dictionary(uniqueKeysWithValues: (self.structs).map { (__v587, __v588) in (__v587, (__v588).toModel()) }))
        result.unions = LilaJournaledDictionary(.scopeUnions, Dictionary(uniqueKeysWithValues: (self.unions).map { (__v589, __v590) in (__v589, (__v590).toModel()) }))
        result.objects = LilaJournaledDictionary(.scopeObjects, Dictionary(uniqueKeysWithValues: (self.objects).map { (__v591, __v592) in (__v591, (__v592).toModel()) }))
        result.newtypes = LilaJournaledDictionary(.scopeNewtypes, Dictionary(uniqueKeysWithValues: (self.newtypes).map { (__v593, __v594) in (__v593, (__v594).toModel()) }))
        result.typeAliases = LilaJournaledDictionary(.scopeTypeAliases, Dictionary(uniqueKeysWithValues: (self.typeAliases).map { (__v595, __v596) in (__v595, (__v596).toModel()) }))
        result.typespecs = LilaJournaledDictionary(.scopeTypespecs, Dictionary(uniqueKeysWithValues: (self.typespecs).map { (__v597, __v598) in (__v597, (__v598).toModel()) }))
        result.typespecAliases = LilaJournaledDictionary(.scopeTypespecAliases, self.typespecAliases)
        result.genericAliases = LilaJournaledDictionary(.scopeGenericAliases, Dictionary(uniqueKeysWithValues: (self.genericAliases).map { (__v599, __v600) in (__v599, (__v600).toModel()) }))
        result.genericFunctionAliases = LilaJournaledDictionary(.scopeGenericFunctionAliases, Dictionary(uniqueKeysWithValues: (self.genericFunctionAliases).map { (__v601, __v602) in (__v601, (__v602).toModel()) }))
        return result
    }
}

extension LilaCachedReferenceSets {
    func toCacheDTO() -> LilaCacheLilaCachedReferenceSetsDTO {
        LilaCacheLilaCachedReferenceSetsDTO(
            vars: self.vars,
            calls: self.calls
        )
    }
}

extension LilaCacheLilaCachedReferenceSetsDTO {
    func toModel() -> LilaCachedReferenceSets {
        LilaCachedReferenceSets(
            vars: self.vars,
            calls: self.calls
        )
    }
}

extension LilaStdlibResolvedConstEntry {
    func toCacheDTO() -> LilaCacheLilaStdlibResolvedConstEntryDTO {
        LilaCacheLilaStdlibResolvedConstEntryDTO(
            canonicalName: self.canonicalName,
            stmt: (self.stmt).toCacheDTO()
        )
    }
}

extension LilaCacheLilaStdlibResolvedConstEntryDTO {
    func toModel() -> LilaStdlibResolvedConstEntry {
        LilaStdlibResolvedConstEntry(
            canonicalName: self.canonicalName,
            stmt: (self.stmt).toModel()
        )
    }
}

extension LilaStdlibResolvedOtherEntry {
    func toCacheDTO() -> LilaCacheLilaStdlibResolvedOtherEntryDTO {
        LilaCacheLilaStdlibResolvedOtherEntryDTO(
            canonicalName: self.canonicalName,
            moduleID: self.moduleID,
            strictness: (self.strictness).toCacheDTO(),
            stmt: (self.stmt).toCacheDTO()
        )
    }
}

extension LilaCacheLilaStdlibResolvedOtherEntryDTO {
    func toModel() -> LilaStdlibResolvedOtherEntry {
        LilaStdlibResolvedOtherEntry(
            canonicalName: self.canonicalName,
            moduleID: self.moduleID,
            strictness: (self.strictness).toModel(),
            stmt: (self.stmt).toModel()
        )
    }
}

extension LilaStdlibResolutionSnapshot {
    func toCacheDTO() -> LilaCacheLilaStdlibResolutionSnapshotDTO {
        LilaCacheLilaStdlibResolutionSnapshotDTO(
            stdlibTree: (self.stdlibTree).toCacheDTO(),
            stdlibNodePrefixes: self.stdlibNodePrefixes,
            stdlibTopModuleIDs: self.stdlibTopModuleIDs,
            moduleConstStmts: (self.moduleConstStmts).map { __v603 in (__v603).toCacheDTO() },
            otherDeclStmts: (self.otherDeclStmts).map { __v604 in (__v604).toCacheDTO() },
            canonicalAliasTargets: self.canonicalAliasTargets,
            stdlibCanonicalNames: self.stdlibCanonicalNames,
            funcReferencesByCanonical: Dictionary(uniqueKeysWithValues: (self.funcReferencesByCanonical).map { (__v605, __v606) in (__v605, (__v606).toCacheDTO()) }),
            nominalReferencesByCanonical: Dictionary(uniqueKeysWithValues: (self.nominalReferencesByCanonical).map { (__v607, __v608) in (__v607, (__v608).toCacheDTO()) }),
            resolutionWarnings: (self.resolutionWarnings).map { __v609 in (__v609).toCacheDTO() },
            usedWherePrefixes: self.usedWherePrefixes,
            declStrictness: Dictionary(uniqueKeysWithValues: (self.declStrictness).map { (__v610, __v611) in (__v610, (__v611).toCacheDTO()) }),
            deferredResolutionContexts: Dictionary(uniqueKeysWithValues: (self.deferredResolutionContexts).map { (__v612, __v613) in (__v612, (__v613).toCacheDTO()) }),
            nextDeferredContextID: self.nextDeferredContextID,
            deferredComptimeModules: self.deferredComptimeModules
        )
    }
}

extension LilaCacheLilaStdlibResolutionSnapshotDTO {
    func toModel() -> LilaStdlibResolutionSnapshot {
        LilaStdlibResolutionSnapshot(
            stdlibTree: (self.stdlibTree).toModel(),
            stdlibNodePrefixes: self.stdlibNodePrefixes,
            stdlibTopModuleIDs: self.stdlibTopModuleIDs,
            moduleConstStmts: (self.moduleConstStmts).map { __v614 in (__v614).toModel() },
            otherDeclStmts: (self.otherDeclStmts).map { __v615 in (__v615).toModel() },
            canonicalAliasTargets: self.canonicalAliasTargets,
            stdlibCanonicalNames: self.stdlibCanonicalNames,
            funcReferencesByCanonical: Dictionary(uniqueKeysWithValues: (self.funcReferencesByCanonical).map { (__v616, __v617) in (__v616, (__v617).toModel()) }),
            nominalReferencesByCanonical: Dictionary(uniqueKeysWithValues: (self.nominalReferencesByCanonical).map { (__v618, __v619) in (__v618, (__v619).toModel()) }),
            resolutionWarnings: (self.resolutionWarnings).map { __v620 in (__v620).toModel() },
            usedWherePrefixes: self.usedWherePrefixes,
            declStrictness: Dictionary(uniqueKeysWithValues: (self.declStrictness).map { (__v621, __v622) in (__v621, (__v622).toModel()) }),
            deferredResolutionContexts: Dictionary(uniqueKeysWithValues: (self.deferredResolutionContexts).map { (__v623, __v624) in (__v623, (__v624).toModel()) }),
            nextDeferredContextID: self.nextDeferredContextID,
            deferredComptimeModules: self.deferredComptimeModules
        )
    }
}

extension LilaCachedDeclEntry {
    func toCacheDTO() -> LilaCacheLilaCachedDeclEntryDTO {
        LilaCacheLilaCachedDeclEntryDTO(
            loweredStmt: (self.loweredStmt).map { __v625 in (__v625).toCacheDTO() },
            delta: (self.delta).toCacheDTO()
        )
    }
}

extension LilaCacheLilaCachedDeclEntryDTO {
    func toModel() -> LilaCachedDeclEntry {
        LilaCachedDeclEntry(
            loweredStmt: (self.loweredStmt).map { __v626 in (__v626).toModel() },
            delta: (self.delta).toModel()
        )
    }
}

extension LilaCachedTemplateStrictnessDelta {
    func toCacheDTO() -> LilaCacheLilaCachedTemplateStrictnessDeltaDTO {
        LilaCacheLilaCachedTemplateStrictnessDeltaDTO(
            displayName: self.displayName,
            annotations: (self.annotations).toCacheDTO(),
            level: (self.level).toCacheDTO(),
            isSingleExprBody: self.isSingleExprBody,
            isExempt: self.isExempt,
            paramNames: self.paramNames,
            isMutatingMethod: self.isMutatingMethod,
            objectName: self.objectName,
            requiresMutatingViaTypespec: self.requiresMutatingViaTypespec,
            specializationCountDelta: self.specializationCountDelta,
            readParamsAdded: self.readParamsAdded,
            mutatedParamsAdded: self.mutatedParamsAdded,
            didMutateSelfAdded: self.didMutateSelfAdded,
            usedEffectsAdded: (self.usedEffectsAdded).toCacheDTO(),
            violatesPurityAdded: self.violatesPurityAdded,
            invokedEffectAgnosticRequirementAdded: self.invokedEffectAgnosticRequirementAdded
        )
    }
}

extension LilaCacheLilaCachedTemplateStrictnessDeltaDTO {
    func toModel() -> LilaCachedTemplateStrictnessDelta {
        LilaCachedTemplateStrictnessDelta(
            displayName: self.displayName,
            annotations: (self.annotations).toModel(),
            level: (self.level).toModel(),
            isSingleExprBody: self.isSingleExprBody,
            isExempt: self.isExempt,
            paramNames: self.paramNames,
            isMutatingMethod: self.isMutatingMethod,
            objectName: self.objectName,
            requiresMutatingViaTypespec: self.requiresMutatingViaTypespec,
            specializationCountDelta: self.specializationCountDelta,
            readParamsAdded: self.readParamsAdded,
            mutatedParamsAdded: self.mutatedParamsAdded,
            didMutateSelfAdded: self.didMutateSelfAdded,
            usedEffectsAdded: (self.usedEffectsAdded).toModel(),
            violatesPurityAdded: self.violatesPurityAdded,
            invokedEffectAgnosticRequirementAdded: self.invokedEffectAgnosticRequirementAdded
        )
    }
}

extension LilaCachedCheckDelta {
    func toCacheDTO() -> LilaCacheLilaCachedCheckDeltaDTO {
        LilaCacheLilaCachedCheckDeltaDTO(
            rootScopeChanges: (self.rootScopeChanges).map { __v627 in (__v627).toCacheDTO() },
            nextUniqueIDMinimum: self.nextUniqueIDMinimum,
            instantiatedStructsChanges: Dictionary(uniqueKeysWithValues: (self.instantiatedStructsChanges).map { (__v628, __v629) in (__v628, (__v629).toCacheDTO()) }),
            instantiatedUnionsChanges: Dictionary(uniqueKeysWithValues: (self.instantiatedUnionsChanges).map { (__v630, __v631) in (__v630, (__v631).toCacheDTO()) }),
            instantiatedObjectsChanges: Dictionary(uniqueKeysWithValues: (self.instantiatedObjectsChanges).map { (__v632, __v633) in (__v632, (__v633).toCacheDTO()) }),
            cachedMonoDeclsChanges: Dictionary(uniqueKeysWithValues: (self.cachedMonoDeclsChanges).map { (__v634, __v635) in (__v634, (__v635).toCacheDTO()) }),
            persistedNewtypesChanges: Dictionary(uniqueKeysWithValues: (self.persistedNewtypesChanges).map { (__v636, __v637) in (__v636, (__v637).toCacheDTO()) }),
            instantiatedFunctionsChanges: Dictionary(uniqueKeysWithValues: (self.instantiatedFunctionsChanges).map { (__v638, __v639) in (__v638, (__v639).toCacheDTO()) }),
            comptimeFunctionsChanges: Dictionary(uniqueKeysWithValues: (self.comptimeFunctionsChanges).map { (__v640, __v641) in (__v640, (__v641).toCacheDTO()) }),
            specializedInvocationParamsChanges: Dictionary(uniqueKeysWithValues: (self.specializedInvocationParamsChanges).map { (__v642, __v643) in (__v642, Dictionary(uniqueKeysWithValues: (__v643).map { (__v644, __v645) in (__v644, (__v645).toCacheDTO()) })) }),
            specializedCallerEffectsChanges: Dictionary(uniqueKeysWithValues: (self.specializedCallerEffectsChanges).map { (__v646, __v647) in (__v646, (__v647).toCacheDTO()) }),
            comptimeInvocationLiteralsChanges: Dictionary(uniqueKeysWithValues: (self.comptimeInvocationLiteralsChanges).map { (__v648, __v649) in (__v648, (__v649).toCacheDTO()) }),
            cachedComptimeDeclsAppended: (self.cachedComptimeDeclsAppended).map { __v650 in (__v650).toCacheDTO() },
            monomorphizedCallSpansChanges: Dictionary(uniqueKeysWithValues: (self.monomorphizedCallSpansChanges).map { (__v651, __v652) in (__v651, (__v652).toCacheDTO()) }),
            monomorphizedTypeSpansChanges: Dictionary(uniqueKeysWithValues: (self.monomorphizedTypeSpansChanges).map { (__v653, __v654) in (__v653, (__v654).toCacheDTO()) }),
            objectWhereScopesChanges: Dictionary(uniqueKeysWithValues: (self.objectWhereScopesChanges).map { (__v655, __v656) in (__v655, (__v656).toCacheDTO()) }),
            closureCounterMinimum: self.closureCounterMinimum,
            capturedNestedFunctionCanonicalsAppended: self.capturedNestedFunctionCanonicalsAppended,
            unannotatedWhereHelperUsageChanges: Dictionary(uniqueKeysWithValues: (self.unannotatedWhereHelperUsageChanges).map { (__v657, __v658) in (__v657, (__v658).toCacheDTO()) }),
            loweredFuncDeclsByCanonicalChanges: Dictionary(uniqueKeysWithValues: (self.loweredFuncDeclsByCanonicalChanges).map { (__v659, __v660) in (__v659, (__v660).toCacheDTO()) }),
            loweredTypeDeclsByCanonicalChanges: Dictionary(uniqueKeysWithValues: (self.loweredTypeDeclsByCanonicalChanges).map { (__v661, __v662) in (__v661, (__v662).toCacheDTO()) }),
            topLevelLetComptimeInfoChanges: Dictionary(uniqueKeysWithValues: (self.topLevelLetComptimeInfoChanges).map { (__v663, __v664) in (__v663, (__v664).toCacheDTO()) }),
            whereLetComptimeDeclsChanges: Dictionary(uniqueKeysWithValues: (self.whereLetComptimeDeclsChanges).map { (__v665, __v666) in (__v665, (__v666).toCacheDTO()) }),
            templateStrictnessAggregatesChanges: Dictionary(uniqueKeysWithValues: (self.templateStrictnessAggregatesChanges).map { (__v667, __v668) in (__v667, (__v668).toCacheDTO()) }),
            templateStrictnessOrderAppended: self.templateStrictnessOrderAppended,
            emittedMonoDeclsByDepthAppended: Dictionary(uniqueKeysWithValues: (self.emittedMonoDeclsByDepthAppended).map { (__v669, __v670) in (__v669, (__v670).map { __v671 in (__v671).toCacheDTO() }) }),
            requiredInstantiationNames: self.requiredInstantiationNames,
            warningsAppended: (self.warningsAppended).map { __v672 in (__v672).toCacheDTO() }
        )
    }
}

extension LilaCacheLilaCachedCheckDeltaDTO {
    func toModel() -> LilaCachedCheckDelta {
        LilaCachedCheckDelta(
            rootScopeChanges: (self.rootScopeChanges).map { __v673 in (__v673).toModel() },
            nextUniqueIDMinimum: self.nextUniqueIDMinimum,
            instantiatedStructsChanges: Dictionary(uniqueKeysWithValues: (self.instantiatedStructsChanges).map { (__v674, __v675) in (__v674, (__v675).toModel()) }),
            instantiatedUnionsChanges: Dictionary(uniqueKeysWithValues: (self.instantiatedUnionsChanges).map { (__v676, __v677) in (__v676, (__v677).toModel()) }),
            instantiatedObjectsChanges: Dictionary(uniqueKeysWithValues: (self.instantiatedObjectsChanges).map { (__v678, __v679) in (__v678, (__v679).toModel()) }),
            cachedMonoDeclsChanges: Dictionary(uniqueKeysWithValues: (self.cachedMonoDeclsChanges).map { (__v680, __v681) in (__v680, (__v681).toModel()) }),
            persistedNewtypesChanges: Dictionary(uniqueKeysWithValues: (self.persistedNewtypesChanges).map { (__v682, __v683) in (__v682, (__v683).toModel()) }),
            instantiatedFunctionsChanges: Dictionary(uniqueKeysWithValues: (self.instantiatedFunctionsChanges).map { (__v684, __v685) in (__v684, (__v685).toModel()) }),
            comptimeFunctionsChanges: Dictionary(uniqueKeysWithValues: (self.comptimeFunctionsChanges).map { (__v686, __v687) in (__v686, (__v687).toModel()) }),
            specializedInvocationParamsChanges: Dictionary(uniqueKeysWithValues: (self.specializedInvocationParamsChanges).map { (__v688, __v689) in (__v688, Dictionary(uniqueKeysWithValues: (__v689).map { (__v690, __v691) in (__v690, (__v691).toModel()) })) }),
            specializedCallerEffectsChanges: Dictionary(uniqueKeysWithValues: (self.specializedCallerEffectsChanges).map { (__v692, __v693) in (__v692, (__v693).toModel()) }),
            comptimeInvocationLiteralsChanges: Dictionary(uniqueKeysWithValues: (self.comptimeInvocationLiteralsChanges).map { (__v694, __v695) in (__v694, (__v695).toModel()) }),
            cachedComptimeDeclsAppended: (self.cachedComptimeDeclsAppended).map { __v696 in (__v696).toModel() },
            monomorphizedCallSpansChanges: Dictionary(uniqueKeysWithValues: (self.monomorphizedCallSpansChanges).map { (__v697, __v698) in (__v697, (__v698).toModel()) }),
            monomorphizedTypeSpansChanges: Dictionary(uniqueKeysWithValues: (self.monomorphizedTypeSpansChanges).map { (__v699, __v700) in (__v699, (__v700).toModel()) }),
            objectWhereScopesChanges: Dictionary(uniqueKeysWithValues: (self.objectWhereScopesChanges).map { (__v701, __v702) in (__v701, (__v702).toModel()) }),
            closureCounterMinimum: self.closureCounterMinimum,
            capturedNestedFunctionCanonicalsAppended: self.capturedNestedFunctionCanonicalsAppended,
            unannotatedWhereHelperUsageChanges: Dictionary(uniqueKeysWithValues: (self.unannotatedWhereHelperUsageChanges).map { (__v703, __v704) in (__v703, (__v704).toModel()) }),
            loweredFuncDeclsByCanonicalChanges: Dictionary(uniqueKeysWithValues: (self.loweredFuncDeclsByCanonicalChanges).map { (__v705, __v706) in (__v705, (__v706).toModel()) }),
            loweredTypeDeclsByCanonicalChanges: Dictionary(uniqueKeysWithValues: (self.loweredTypeDeclsByCanonicalChanges).map { (__v707, __v708) in (__v707, (__v708).toModel()) }),
            topLevelLetComptimeInfoChanges: Dictionary(uniqueKeysWithValues: (self.topLevelLetComptimeInfoChanges).map { (__v709, __v710) in (__v709, (__v710).toModel()) }),
            whereLetComptimeDeclsChanges: Dictionary(uniqueKeysWithValues: (self.whereLetComptimeDeclsChanges).map { (__v711, __v712) in (__v711, (__v712).toModel()) }),
            templateStrictnessAggregatesChanges: Dictionary(uniqueKeysWithValues: (self.templateStrictnessAggregatesChanges).map { (__v713, __v714) in (__v713, (__v714).toModel()) }),
            templateStrictnessOrderAppended: self.templateStrictnessOrderAppended,
            emittedMonoDeclsByDepthAppended: Dictionary(uniqueKeysWithValues: (self.emittedMonoDeclsByDepthAppended).map { (__v715, __v716) in (__v715, (__v716).map { __v717 in (__v717).toModel() }) }),
            requiredInstantiationNames: self.requiredInstantiationNames,
            warningsAppended: (self.warningsAppended).map { __v718 in (__v718).toModel() },
            // Compile errors are intentionally not persisted in cache DTOs.
            errorsAppended: []
        )
    }
}

