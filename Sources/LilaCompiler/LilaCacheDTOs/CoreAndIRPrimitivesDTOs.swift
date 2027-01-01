// CoreAndIRPrimitivesDTOs.swift
//
// Core cache format, OpenBindings, syntax spans, and IR primitive DTOs.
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

// MARK: - DTO Records

enum LilaCacheDTOFormat {
    /// Bump whenever any DTO record changes its persisted shape.
    static let version = 9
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
    let adaptsEffects: Bool
    let adaptsCount: Int
    let lifetime: [LilaCacheIRLifetimeSourceDTO]?
    let rawNames: [String]
    let allowedWarnings: UInt32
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
    case moveRoot(LilaCacheIRTypeDescriptorDTO)
    case channelHandle(LilaCacheIRTypeDescriptorDTO)
    case pipeControlHandle
    case pendingHandle
    case pointer(LilaCacheIRPointerKindDTO, LilaCacheIRTypeDescriptorDTO)
    case associated(base: LilaCacheIRTypeDescriptorDTO, member: String)
    case tuple([LilaCacheIRTypeDescriptorDTO])
    case function(params: [LilaCacheIRFunctionParamDescriptorDTO], returnType: LilaCacheIRTypeDescriptorDTO, effects: LilaCacheIREffectSetDTO)
    case erasedClosure(params: [LilaCacheIRFunctionParamDescriptorDTO], returnType: LilaCacheIRTypeDescriptorDTO, effects: LilaCacheIREffectSetDTO)
    case invocation(returnType: LilaCacheIRTypeDescriptorDTO, effects: LilaCacheIREffectSetDTO)
    case threadHandle(returnType: LilaCacheIRTypeDescriptorDTO)
    case constant(LilaCacheIRConstValueDTO)
    case reflectDescriptor(LilaCacheIRReflectTypeDTO)
    case localComposite(LilaCacheIRTypeDescriptorDTO)
    case inferred
}

struct LilaCacheIRFunctionParamDescriptorDTO: Codable, Equatable, Hashable, Sendable {
    let type: LilaCacheIRTypeDescriptorDTO
    let isTake: Bool
}

struct LilaCacheIRCaptureSignatureDTO: Codable, Equatable, Hashable, Sendable {
    let index: Int
    let name: String
    let type: LilaCacheIRTypeDTO
    let isOwnedMove: Bool
}

struct LilaCacheIRFunctionSignatureDTO: Codable, Equatable, Hashable, Sendable {
    let params: [LilaCacheIRTypeDTO]
    let paramIsTake: [Bool]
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
            adaptsEffects: self.adaptsEffects,
            adaptsCount: self.adaptsCount,
            lifetime: (self.lifetime).map { __v8 in (__v8).map { __v9 in (__v9).toCacheDTO() } },
            rawNames: self.rawNames,
            allowedWarnings: self.allowedWarnings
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
            adaptsEffects: self.adaptsEffects,
            adaptsCount: self.adaptsCount,
            lifetime: (self.lifetime).map { __v15 in (__v15).map { __v16 in (__v16).toModel() } },
            rawNames: self.rawNames,
            allowedWarnings: self.allowedWarnings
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
        case .moveRoot(let __p0):
            return .moveRoot((__p0).toCacheDTO())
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
            return .function(params: (__p0).map { LilaCacheIRFunctionParamDescriptorDTO(type: $0.type.toCacheDTO(), isTake: $0.isTake) }, returnType: (__p1).toCacheDTO(), effects: (__p2).toCacheDTO())
        case .erasedClosure(params: let __p0, returnType: let __p1, effects: let __p2):
            return .erasedClosure(params: (__p0).map { LilaCacheIRFunctionParamDescriptorDTO(type: $0.type.toCacheDTO(), isTake: $0.isTake) }, returnType: (__p1).toCacheDTO(), effects: (__p2).toCacheDTO())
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
        case .moveRoot(let __p0):
            return .moveRoot((__p0).toModel())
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
            return .function(params: (__p0).map { IRFunctionParamDescriptor(type: $0.type.toModel(), isTake: $0.isTake) }, returnType: (__p1).toModel(), effects: (__p2).toModel())
        case .erasedClosure(params: let __p0, returnType: let __p1, effects: let __p2):
            return .erasedClosure(params: (__p0).map { IRFunctionParamDescriptor(type: $0.type.toModel(), isTake: $0.isTake) }, returnType: (__p1).toModel(), effects: (__p2).toModel())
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
            paramIsTake: self.paramIsTake,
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
            paramIsTake: self.paramIsTake,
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
