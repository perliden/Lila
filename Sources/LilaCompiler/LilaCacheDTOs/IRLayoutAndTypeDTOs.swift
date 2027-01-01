// IRLayoutAndTypeDTOs.swift
//
// IR type, storage/layout representation, destructor, builtin/struct/object/union layout, global, and constant DTOs.

import Foundation

// MARK: - DTO Records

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
    case moveRoot(LilaCacheIRTypeDTO)
    case channelHandle(LilaCacheIRTypeDTO)
    case pipeControlHandle
    case pendingHandle
    case pointer(LilaCacheIRPointerKindDTO, LilaCacheIRTypeDTO)
    case function(LilaCacheIRFunctionSignatureDTO)
    case erasedClosure(LilaCacheIRFunctionSignatureDTO)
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
    case reflectParamAccess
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
    let take: Int?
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
    case moveRoot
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

struct LilaCacheIRCallableStructTargetDTO: Codable, Equatable, Hashable, Sendable {
    let funcID: Int
    let takesSelf: Bool
    let tier: CallableTier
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
    let callableTarget: LilaCacheIRCallableStructTargetDTO?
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
    let isConsuming: Bool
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
    case methodReference(String)
}

// MARK: - Mapping Codecs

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
        case .function(let __p0):
            return .function((__p0).toCacheDTO())
        case .erasedClosure(let __p0):
            return .erasedClosure((__p0).toCacheDTO())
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
        case .function(let __p0):
            return .function((__p0).toModel())
        case .erasedClosure(let __p0):
            return .erasedClosure((__p0).toModel())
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
        case .reflectParamAccess:
            return .reflectParamAccess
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
        case .reflectParamAccess:
            return .reflectParamAccess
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
            take: self.take,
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
            take: self.take,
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
        case .moveRoot:
            return .moveRoot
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
        case .moveRoot:
            return .moveRoot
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

extension IRCallableStructTarget {
    func toCacheDTO() -> LilaCacheIRCallableStructTargetDTO {
        LilaCacheIRCallableStructTargetDTO(funcID: funcID, takesSelf: takesSelf, tier: tier)
    }
}

extension LilaCacheIRCallableStructTargetDTO {
    func toModel() -> IRCallableStructTarget {
        IRCallableStructTarget(funcID: funcID, takesSelf: takesSelf, tier: tier)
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
            fieldRoles: (self.fieldRoles).toCacheDTO(),
            callableTarget: self.callableTarget?.toCacheDTO()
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
            fieldRoles: (self.fieldRoles).toModel(),
            callableTarget: self.callableTarget?.toModel()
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
            isConsuming: self.isConsuming,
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
            isConsuming: self.isConsuming,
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
        case .methodReference(let __p0):
            return .methodReference(__p0)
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
        case .methodReference(let __p0):
            return .methodReference(__p0)
        }
    }
}
