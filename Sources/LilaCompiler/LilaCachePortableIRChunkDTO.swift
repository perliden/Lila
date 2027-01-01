// LilaCachePortableIRChunkDTO.swift
//
// Dedicated persisted DTOs for symbolic, relocatable `PortableIRChunk` values.
// Portable IR chunks reference nominal types, functions, globals, and drop
// records by canonical names rather than module-local numeric IDs, so their
// type representation uses a symbolic DTO instead of the numeric
// `LilaCacheIRTypeDTO`. Shared IR primitives reuse the existing
// `LilaCacheIR...DTO` records and their `toCacheDTO()` / `toModel()` mappings.

import Foundation

// MARK: - DTO Records

indirect enum LilaCachePortableIRTypeDTO: Codable, Equatable, Hashable, Sendable {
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
    case structType(String)
    case objectType(String)
    case syncObjectType(String)
    case unionType(String)
    case buffer(LilaCachePortableIRTypeDTO)
    case moveRoot(LilaCachePortableIRTypeDTO)
    case channelHandle(LilaCachePortableIRTypeDTO)
    case pipeControlHandle
    case pendingHandle
    case pointer(LilaCacheIRPointerKindDTO, LilaCachePortableIRTypeDTO)
    case function(LilaCachePortableIRFunctionSignatureDTO)
    case erasedClosure(LilaCachePortableIRFunctionSignatureDTO)
    case invocation(LilaCachePortableIRFunctionSignatureDTO)
    case threadHandle(LilaCachePortableIRFunctionSignatureDTO)
    case reflectDescriptor(LilaCacheIRReflectTypeDTO)
    case invocationInfo
    case ref(LilaCachePortableIRTypeDTO)
    case captureCell(LilaCachePortableIRTypeDTO)
}

struct LilaCachePortableIRCaptureSignatureDTO: Codable, Equatable, Hashable, Sendable {
    let index: Int
    let name: String
    let type: LilaCachePortableIRTypeDTO
    let isOwnedMove: Bool
}

struct LilaCachePortableIRFunctionSignatureDTO: Codable, Equatable, Hashable, Sendable {
    let params: [LilaCachePortableIRTypeDTO]
    let returnType: LilaCachePortableIRTypeDTO
    let effects: LilaCacheIREffectSetDTO
    let captures: [LilaCachePortableIRCaptureSignatureDTO]
}

struct LilaCachePortableIRParamDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheIRTypeDescriptorDTO
    let irType: LilaCachePortableIRTypeDTO
    let isTake: Bool
    let passMode: LilaCacheIRParamPassModeDTO
    let requiresReference: Bool
}

struct LilaCachePortableIRDropRecordDTO: Codable, Equatable, Hashable, Sendable {
    let type: LilaCachePortableIRTypeDTO
}

indirect enum LilaCachePortableIRInstDTO: Codable, Equatable, Hashable, Sendable {
    case loadConst(dst: Int, value: LilaCacheIRConstDTO)
    case copy(dst: Int, src: Int)
    case unary(dst: Int, op: LilaCacheIRUnaryOpDTO, src: Int)
    case binary(dst: Int, op: LilaCacheIRBinaryOpDTO, lhs: Int, rhs: Int)
    case numericConvert(dst: Int, target: LilaCachePortableIRTypeDTO, src: Int)
    case loadGlobal(dst: Int, global: String)
    case storeGlobal(global: String, src: Int)
    case takeGlobal(dst: Int, global: String, name: String)
    case markGlobalMoved(global: String, name: String)
    case allocCell(dst: Int, initial: Int)
    case loadCell(dst: Int, cell: Int)
    case storeCell(cell: Int, src: Int, dropOld: Bool)
    case makeClosure(dst: Int, function: String, captures: [Int])
    case loadCapture(dst: Int, index: Int)
    case constructStruct(dst: Int, type: String, fields: [Int])
    case constructObject(dst: Int, type: String, fields: [Int])
    case constructSyncObject(dst: Int, type: String, fields: [Int])
    case constructUnion(dst: Int, type: String, variantIndex: Int, fields: [Int])
    case constructBuffer(dst: Int, elements: [Int], capacity: Int)
    case getField(dst: Int, target: Int, fieldIndex: Int)
    case getUnionTag(dst: Int, target: Int)
    case getUnionField(dst: Int, target: Int, fieldIndex: Int)
    case refLocal(dst: Int, target: Int)
    case refGlobal(dst: Int, global: String)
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
    case dropValue(src: Int, drop: LilaCachePortableIRDropRecordDTO)
    case dropIfLive(src: Int, flag: Int, drop: LilaCachePortableIRDropRecordDTO)
    case pushDropGuard(reg: Int)
    case pushConditionalDropGuard(reg: Int, flag: Int)
    case popDropGuard(count: Int)
    case pushRegion(obj: Int)
    case popRegion
    case callDirect(dst: Int, function: String, args: [Int])
    case callIndirect(dst: Int, callee: Int, args: [Int])
    case lockMonitor(syncObj: Int)
    case unlockMonitor(syncObj: Int)
    case createInvocation(dst: Int, function: String, captures: [Int], args: [Int])
    case intrinsic(dst: Int, op: LilaCacheIRIntrinsicDTO, typeArgs: [LilaCacheIRTypeDescriptorDTO], args: [Int])
    case compileError(msg: Int)
    case reflect(dst: Int, method: String, targetType: LilaCacheIRTypeDescriptorDTO?, args: [Int])
    case reflectMethod(dst: Int, target: Int, method: String, methodID: Int?, args: [Int])
}

struct LilaCachePortableIRLocalDTO: Codable, Equatable, Hashable, Sendable {
    let reg: Int
    let name: String
    let type: LilaCachePortableIRTypeDTO
    let needsDrop: Bool
    let isMoveFlag: Bool
}

struct LilaCachePortableIRBasicBlockDTO: Codable, Equatable, Hashable, Sendable {
    let id: Int
    let label: String
    let instructions: [LilaCachePortableIRInstDTO]
    let terminator: LilaCacheIRTerminatorDTO
    let trapUnwindMonitors: [Int]
}

struct LilaCachePortableIRStructFieldDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheIRTypeDescriptorDTO
    let irType: LilaCachePortableIRTypeDTO
}

struct LilaCachePortableIRCallableStructTargetDTO: Codable, Equatable, Hashable, Sendable {
    let function: String
    let takesSelf: Bool
    let tier: CallableTier
}

struct LilaCachePortableIRStructLayoutDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let fields: [LilaCachePortableIRStructFieldDTO]
    let deinitFunc: String?
    let isTuple: Bool
    let specialKind: LilaCacheIRStructSpecialKindDTO?
    let fieldRoles: LilaCacheIRStructFieldRolesDTO
    let callableTarget: LilaCachePortableIRCallableStructTargetDTO?
}

struct LilaCachePortableIRObjectFieldDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheIRTypeDescriptorDTO
    let irType: LilaCachePortableIRTypeDTO
    let isMutable: Bool
    let visibility: LilaCacheIRVisibilityDTO
    let defaultFunc: String?
}

struct LilaCachePortableIRMethodEntryDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let function: String
    let isMutating: Bool
    let visibility: LilaCacheIRVisibilityDTO
    let params: [LilaCachePortableIRParamDTO]
    let returnType: LilaCacheIRTypeDescriptorDTO
    let returnIRType: LilaCachePortableIRTypeDTO
}

struct LilaCachePortableIRObjectLayoutDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let isSynchronized: Bool
    let isIsolated: Bool
    let fields: [LilaCachePortableIRObjectFieldDTO]
    let initFunc: String?
    let initVisibility: LilaCacheIRVisibilityDTO
    let initParams: [LilaCachePortableIRParamDTO]
    let deinitFunc: String?
    let methods: [LilaCachePortableIRMethodEntryDTO]
    let specialKind: LilaCacheIRObjectSpecialKindDTO?
    let fieldRoles: LilaCacheIRObjectFieldRolesDTO
}

struct LilaCachePortableIRUnionVariantDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let fields: [LilaCachePortableIRStructFieldDTO]
}

struct LilaCachePortableIRUnionLayoutDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let variants: [LilaCachePortableIRUnionVariantDTO]
    let methods: [LilaCachePortableIRMethodEntryDTO]
    let deinitFunc: String?
    let specialKind: LilaCacheIRUnionSpecialKindDTO?
    let variantRoles: LilaCacheIRUnionVariantRolesDTO
}

struct LilaCachePortableIRGlobalDTO: Codable, Equatable, Hashable, Sendable {
    let name: String
    let type: LilaCacheIRTypeDescriptorDTO
    let irType: LilaCachePortableIRTypeDTO
    let isMutable: Bool
    let initFunc: String?
    let initGroupGlobalName: String?
}

indirect enum LilaCachePortableIRFunctionOriginDTO: Codable, Equatable, Hashable, Sendable {
    case registration
    case globalInit
    case nestedHelper
}

struct LilaCachePortableIRFunctionDTO: Codable, Equatable, Hashable, Sendable {
    let origin: LilaCachePortableIRFunctionOriginDTO
    let name: String
    let displayName: String
    let params: [LilaCachePortableIRParamDTO]
    let returnType: LilaCacheIRTypeDescriptorDTO
    let returnIRType: LilaCachePortableIRTypeDTO
    let effects: LilaCacheIREffectSetDTO
    let annotations: LilaCacheIRAnnotationsDTO
    let captureCount: Int
    let captures: [LilaCachePortableIRCaptureSignatureDTO]
    let isSynchronizedMethod: Bool
    let isIsolatedObjectMethod: Bool
    let isComptimeOnly: Bool
    let paramRegs: [Int]
    let locals: [LilaCachePortableIRLocalDTO]
    let blocks: [LilaCachePortableIRBasicBlockDTO]
    let monitorUnwind: LilaCacheIRMonitorUnwindContractDTO
    let sourceSpans: LilaCacheIRFunctionSourceSpansDTO?
}

indirect enum LilaCachePortableIRBodyGroupKindDTO: Codable, Equatable, Hashable, Sendable {
    case function(String)
    case globalInit(String)
}

struct LilaCachePortableIRBodyGroupDTO: Codable, Equatable, Hashable, Sendable {
    let kind: LilaCachePortableIRBodyGroupKindDTO
    let functionNames: [String]
}

struct LilaCachePortableIRChunkDTO: Codable, Equatable, Hashable, Sendable {
    let key: String
    let declarationName: String
    let declarationKind: String
    let structs: [LilaCachePortableIRStructLayoutDTO]
    let unions: [LilaCachePortableIRUnionLayoutDTO]
    let objects: [LilaCachePortableIRObjectLayoutDTO]
    let globals: [LilaCachePortableIRGlobalDTO]
    let globalInitOrder: [String]
    let functions: [LilaCachePortableIRFunctionDTO]
    let bodyGroups: [LilaCachePortableIRBodyGroupDTO]
}

// MARK: - Model -> DTO

extension PortableIRType {
    func toCacheDTO() -> LilaCachePortableIRTypeDTO {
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
        case .structType(let name):
            return .structType(name)
        case .objectType(let name):
            return .objectType(name)
        case .syncObjectType(let name):
            return .syncObjectType(name)
        case .unionType(let name):
            return .unionType(name)
        case .buffer(let element):
            return .buffer(element.toCacheDTO())
        case .moveRoot(let element):
            return .moveRoot(element.toCacheDTO())
        case .channelHandle(let element):
            return .channelHandle(element.toCacheDTO())
        case .pipeControlHandle:
            return .pipeControlHandle
        case .pendingHandle:
            return .pendingHandle
        case .pointer(let kind, let pointee):
            return .pointer(kind.toCacheDTO(), pointee.toCacheDTO())
        case .function(let signature):
            return .function(signature.toCacheDTO())
        case .erasedClosure(let signature):
            return .erasedClosure(signature.toCacheDTO())
        case .invocation(let signature):
            return .invocation(signature.toCacheDTO())
        case .threadHandle(let signature):
            return .threadHandle(signature.toCacheDTO())
        case .reflectDescriptor(let reflect):
            return .reflectDescriptor(reflect.toCacheDTO())
        case .invocationInfo:
            return .invocationInfo
        case .ref(let inner):
            return .ref(inner.toCacheDTO())
        case .captureCell(let inner):
            return .captureCell(inner.toCacheDTO())
        }
    }
}

extension PortableIRCaptureSignature {
    func toCacheDTO() -> LilaCachePortableIRCaptureSignatureDTO {
        LilaCachePortableIRCaptureSignatureDTO(
            index: self.index,
            name: self.name,
            type: self.type.toCacheDTO(),
            isOwnedMove: self.isOwnedMove
        )
    }
}

extension PortableIRFunctionSignature {
    func toCacheDTO() -> LilaCachePortableIRFunctionSignatureDTO {
        LilaCachePortableIRFunctionSignatureDTO(
            params: self.params.map { $0.toCacheDTO() },
            returnType: self.returnType.toCacheDTO(),
            effects: self.effects.toCacheDTO(),
            captures: self.captures.map { $0.toCacheDTO() }
        )
    }
}

extension PortableIRParam {
    func toCacheDTO() -> LilaCachePortableIRParamDTO {
        LilaCachePortableIRParamDTO(
            name: self.name,
            type: self.type.toCacheDTO(),
            irType: self.irType.toCacheDTO(),
            isTake: self.isTake,
            passMode: self.passMode.toCacheDTO(),
            requiresReference: self.requiresReference
        )
    }
}

extension PortableIRDropRecord {
    func toCacheDTO() -> LilaCachePortableIRDropRecordDTO {
        LilaCachePortableIRDropRecordDTO(type: self.type.toCacheDTO())
    }
}

extension PortableIRInst {
    func toCacheDTO() -> LilaCachePortableIRInstDTO {
        switch self {
        case .loadConst(let dst, let value):
            return .loadConst(dst: dst, value: value.toCacheDTO())
        case .copy(let dst, let src):
            return .copy(dst: dst, src: src)
        case .unary(let dst, let op, let src):
            return .unary(dst: dst, op: op.toCacheDTO(), src: src)
        case .binary(let dst, let op, let lhs, let rhs):
            return .binary(dst: dst, op: op.toCacheDTO(), lhs: lhs, rhs: rhs)
        case .numericConvert(let dst, let target, let src):
            return .numericConvert(dst: dst, target: target.toCacheDTO(), src: src)
        case .loadGlobal(let dst, let global):
            return .loadGlobal(dst: dst, global: global)
        case .storeGlobal(let global, let src):
            return .storeGlobal(global: global, src: src)
        case .takeGlobal(let dst, let global, let name):
            return .takeGlobal(dst: dst, global: global, name: name)
        case .markGlobalMoved(let global, let name):
            return .markGlobalMoved(global: global, name: name)
        case .allocCell(let dst, let initial):
            return .allocCell(dst: dst, initial: initial)
        case .loadCell(let dst, let cell):
            return .loadCell(dst: dst, cell: cell)
        case .storeCell(let cell, let src, let dropOld):
            return .storeCell(cell: cell, src: src, dropOld: dropOld)
        case .makeClosure(let dst, let function, let captures):
            return .makeClosure(dst: dst, function: function, captures: captures)
        case .loadCapture(let dst, let index):
            return .loadCapture(dst: dst, index: index)
        case .constructStruct(let dst, let type, let fields):
            return .constructStruct(dst: dst, type: type, fields: fields)
        case .constructObject(let dst, let type, let fields):
            return .constructObject(dst: dst, type: type, fields: fields)
        case .constructSyncObject(let dst, let type, let fields):
            return .constructSyncObject(dst: dst, type: type, fields: fields)
        case .constructUnion(let dst, let type, let variantIndex, let fields):
            return .constructUnion(dst: dst, type: type, variantIndex: variantIndex, fields: fields)
        case .constructBuffer(let dst, let elements, let capacity):
            return .constructBuffer(dst: dst, elements: elements, capacity: capacity)
        case .getField(let dst, let target, let fieldIndex):
            return .getField(dst: dst, target: target, fieldIndex: fieldIndex)
        case .getUnionTag(let dst, let target):
            return .getUnionTag(dst: dst, target: target)
        case .getUnionField(let dst, let target, let fieldIndex):
            return .getUnionField(dst: dst, target: target, fieldIndex: fieldIndex)
        case .refLocal(let dst, let target):
            return .refLocal(dst: dst, target: target)
        case .refGlobal(let dst, let global):
            return .refGlobal(dst: dst, global: global)
        case .refCell(let dst, let cell):
            return .refCell(dst: dst, cell: cell)
        case .refPointer(let dst, let ptr):
            return .refPointer(dst: dst, ptr: ptr)
        case .refField(let dst, let baseRef, let fieldIndex, let autoDerefPointer):
            return .refField(dst: dst, baseRef: baseRef, fieldIndex: fieldIndex, autoDerefPointer: autoDerefPointer)
        case .loadRef(let dst, let ref):
            return .loadRef(dst: dst, ref: ref)
        case .storeRef(let ref, let src, let dropOld):
            return .storeRef(ref: ref, src: src, dropOld: dropOld)
        case .swapRef(let dst, let ref, let src):
            return .swapRef(dst: dst, ref: ref, src: src)
        case .makeLocalPtrFromRef(let dst, let kind, let ref):
            return .makeLocalPtrFromRef(dst: dst, kind: kind.toCacheDTO(), ref: ref)
        case .allocPointer(let dst, let kind, let src):
            return .allocPointer(dst: dst, kind: kind.toCacheDTO(), src: src)
        case .convertPointer(let dst, let kind, let src):
            return .convertPointer(dst: dst, kind: kind.toCacheDTO(), src: src)
        case .derefPointer(let dst, let ptr):
            return .derefPointer(dst: dst, ptr: ptr)
        case .initMoveFlag(let flag, let isMoved):
            return .initMoveFlag(flag: flag, isMoved: isMoved)
        case .markMoved(let flag):
            return .markMoved(flag: flag)
        case .markLive(let flag):
            return .markLive(flag: flag)
        case .checkNotMoved(let flag, let name):
            return .checkNotMoved(flag: flag, name: name)
        case .dropValue(let src, let drop):
            return .dropValue(src: src, drop: drop.toCacheDTO())
        case .dropIfLive(let src, let flag, let drop):
            return .dropIfLive(src: src, flag: flag, drop: drop.toCacheDTO())
        case .pushDropGuard(let reg):
            return .pushDropGuard(reg: reg)
        case .pushConditionalDropGuard(let reg, let flag):
            return .pushConditionalDropGuard(reg: reg, flag: flag)
        case .popDropGuard(let count):
            return .popDropGuard(count: count)
        case .pushRegion(let obj):
            return .pushRegion(obj: obj)
        case .popRegion:
            return .popRegion
        case .callDirect(let dst, let function, let args):
            return .callDirect(dst: dst, function: function, args: args)
        case .callIndirect(let dst, let callee, let args):
            return .callIndirect(dst: dst, callee: callee, args: args)
        case .lockMonitor(let syncObj):
            return .lockMonitor(syncObj: syncObj)
        case .unlockMonitor(let syncObj):
            return .unlockMonitor(syncObj: syncObj)
        case .createInvocation(let dst, let function, let captures, let args):
            return .createInvocation(dst: dst, function: function, captures: captures, args: args)
        case .intrinsic(let dst, let op, let typeArgs, let args):
            return .intrinsic(dst: dst, op: op.toCacheDTO(), typeArgs: typeArgs.map { $0.toCacheDTO() }, args: args)
        case .compileError(let msg):
            return .compileError(msg: msg)
        case .reflect(let dst, let method, let targetType, let args):
            return .reflect(dst: dst, method: method, targetType: targetType.map { $0.toCacheDTO() }, args: args)
        case .reflectMethod(let dst, let target, let method, let methodID, let args):
            return .reflectMethod(dst: dst, target: target, method: method, methodID: methodID, args: args)
        }
    }
}

extension PortableIRLocal {
    func toCacheDTO() -> LilaCachePortableIRLocalDTO {
        LilaCachePortableIRLocalDTO(
            reg: self.reg,
            name: self.name,
            type: self.type.toCacheDTO(),
            needsDrop: self.needsDrop,
            isMoveFlag: self.isMoveFlag
        )
    }
}

extension PortableIRBasicBlock {
    func toCacheDTO() -> LilaCachePortableIRBasicBlockDTO {
        LilaCachePortableIRBasicBlockDTO(
            id: self.id,
            label: self.label,
            instructions: self.instructions.map { $0.toCacheDTO() },
            terminator: self.terminator.toCacheDTO(),
            trapUnwindMonitors: self.trapUnwindMonitors
        )
    }
}

extension PortableIRStructField {
    func toCacheDTO() -> LilaCachePortableIRStructFieldDTO {
        LilaCachePortableIRStructFieldDTO(
            name: self.name,
            type: self.type.toCacheDTO(),
            irType: self.irType.toCacheDTO()
        )
    }
}

extension PortableIRCallableStructTarget {
    func toCacheDTO() -> LilaCachePortableIRCallableStructTargetDTO {
        LilaCachePortableIRCallableStructTargetDTO(function: function, takesSelf: takesSelf, tier: tier)
    }
}

extension PortableIRStructLayout {
    func toCacheDTO() -> LilaCachePortableIRStructLayoutDTO {
        LilaCachePortableIRStructLayoutDTO(
            name: self.name,
            fields: self.fields.map { $0.toCacheDTO() },
            deinitFunc: self.deinitFunc,
            isTuple: self.isTuple,
            specialKind: self.specialKind.map { $0.toCacheDTO() },
            fieldRoles: self.fieldRoles.toCacheDTO(),
            callableTarget: self.callableTarget?.toCacheDTO()
        )
    }
}

extension PortableIRObjectField {
    func toCacheDTO() -> LilaCachePortableIRObjectFieldDTO {
        LilaCachePortableIRObjectFieldDTO(
            name: self.name,
            type: self.type.toCacheDTO(),
            irType: self.irType.toCacheDTO(),
            isMutable: self.isMutable,
            visibility: self.visibility.toCacheDTO(),
            defaultFunc: self.defaultFunc
        )
    }
}

extension PortableIRMethodEntry {
    func toCacheDTO() -> LilaCachePortableIRMethodEntryDTO {
        LilaCachePortableIRMethodEntryDTO(
            name: self.name,
            function: self.function,
            isMutating: self.isMutating,
            visibility: self.visibility.toCacheDTO(),
            params: self.params.map { $0.toCacheDTO() },
            returnType: self.returnType.toCacheDTO(),
            returnIRType: self.returnIRType.toCacheDTO()
        )
    }
}

extension PortableIRObjectLayout {
    func toCacheDTO() -> LilaCachePortableIRObjectLayoutDTO {
        LilaCachePortableIRObjectLayoutDTO(
            name: self.name,
            isSynchronized: self.isSynchronized,
            isIsolated: self.isIsolated,
            fields: self.fields.map { $0.toCacheDTO() },
            initFunc: self.initFunc,
            initVisibility: self.initVisibility.toCacheDTO(),
            initParams: self.initParams.map { $0.toCacheDTO() },
            deinitFunc: self.deinitFunc,
            methods: self.methods.map { $0.toCacheDTO() },
            specialKind: self.specialKind.map { $0.toCacheDTO() },
            fieldRoles: self.fieldRoles.toCacheDTO()
        )
    }
}

extension PortableIRUnionVariant {
    func toCacheDTO() -> LilaCachePortableIRUnionVariantDTO {
        LilaCachePortableIRUnionVariantDTO(
            name: self.name,
            fields: self.fields.map { $0.toCacheDTO() }
        )
    }
}

extension PortableIRUnionLayout {
    func toCacheDTO() -> LilaCachePortableIRUnionLayoutDTO {
        LilaCachePortableIRUnionLayoutDTO(
            name: self.name,
            variants: self.variants.map { $0.toCacheDTO() },
            methods: self.methods.map { $0.toCacheDTO() },
            deinitFunc: self.deinitFunc,
            specialKind: self.specialKind.map { $0.toCacheDTO() },
            variantRoles: self.variantRoles.toCacheDTO()
        )
    }
}

extension PortableIRGlobal {
    func toCacheDTO() -> LilaCachePortableIRGlobalDTO {
        LilaCachePortableIRGlobalDTO(
            name: self.name,
            type: self.type.toCacheDTO(),
            irType: self.irType.toCacheDTO(),
            isMutable: self.isMutable,
            initFunc: self.initFunc,
            initGroupGlobalName: self.initGroupGlobalName
        )
    }
}

extension PortableIRFunctionOrigin {
    func toCacheDTO() -> LilaCachePortableIRFunctionOriginDTO {
        switch self {
        case .registration:
            return .registration
        case .globalInit:
            return .globalInit
        case .nestedHelper:
            return .nestedHelper
        }
    }
}

extension PortableIRFunction {
    func toCacheDTO() -> LilaCachePortableIRFunctionDTO {
        LilaCachePortableIRFunctionDTO(
            origin: self.origin.toCacheDTO(),
            name: self.name,
            displayName: self.displayName,
            params: self.params.map { $0.toCacheDTO() },
            returnType: self.returnType.toCacheDTO(),
            returnIRType: self.returnIRType.toCacheDTO(),
            effects: self.effects.toCacheDTO(),
            annotations: self.annotations.toCacheDTO(),
            captureCount: self.captureCount,
            captures: self.captures.map { $0.toCacheDTO() },
            isSynchronizedMethod: self.isSynchronizedMethod,
            isIsolatedObjectMethod: self.isIsolatedObjectMethod,
            isComptimeOnly: self.isComptimeOnly,
            paramRegs: self.paramRegs,
            locals: self.locals.map { $0.toCacheDTO() },
            blocks: self.blocks.map { $0.toCacheDTO() },
            monitorUnwind: self.monitorUnwind.toCacheDTO(),
            sourceSpans: self.sourceSpans.map { $0.toCacheDTO() }
        )
    }
}

extension PortableIRBodyGroupKind {
    func toCacheDTO() -> LilaCachePortableIRBodyGroupKindDTO {
        switch self {
        case .function(let name):
            return .function(name)
        case .globalInit(let name):
            return .globalInit(name)
        }
    }
}

extension PortableIRBodyGroup {
    func toCacheDTO() -> LilaCachePortableIRBodyGroupDTO {
        LilaCachePortableIRBodyGroupDTO(
            kind: self.kind.toCacheDTO(),
            functionNames: self.functionNames
        )
    }
}

extension PortableIRChunk {
    func toCacheDTO() -> LilaCachePortableIRChunkDTO {
        LilaCachePortableIRChunkDTO(
            key: self.key,
            declarationName: self.declarationName,
            declarationKind: self.declarationKind,
            structs: self.structs.map { $0.toCacheDTO() },
            unions: self.unions.map { $0.toCacheDTO() },
            objects: self.objects.map { $0.toCacheDTO() },
            globals: self.globals.map { $0.toCacheDTO() },
            globalInitOrder: self.globalInitOrder,
            functions: self.functions.map { $0.toCacheDTO() },
            bodyGroups: self.bodyGroups.map { $0.toCacheDTO() }
        )
    }
}

// MARK: - DTO -> Model

extension LilaCachePortableIRTypeDTO {
    func toModel() -> PortableIRType {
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
        case .structType(let name):
            return .structType(name)
        case .objectType(let name):
            return .objectType(name)
        case .syncObjectType(let name):
            return .syncObjectType(name)
        case .unionType(let name):
            return .unionType(name)
        case .buffer(let element):
            return .buffer(element.toModel())
        case .moveRoot(let element):
            return .moveRoot(element.toModel())
        case .channelHandle(let element):
            return .channelHandle(element.toModel())
        case .pipeControlHandle:
            return .pipeControlHandle
        case .pendingHandle:
            return .pendingHandle
        case .pointer(let kind, let pointee):
            return .pointer(kind.toModel(), pointee.toModel())
        case .function(let signature):
            return .function(signature.toModel())
        case .erasedClosure(let signature):
            return .erasedClosure(signature.toModel())
        case .invocation(let signature):
            return .invocation(signature.toModel())
        case .threadHandle(let signature):
            return .threadHandle(signature.toModel())
        case .reflectDescriptor(let reflect):
            return .reflectDescriptor(reflect.toModel())
        case .invocationInfo:
            return .invocationInfo
        case .ref(let inner):
            return .ref(inner.toModel())
        case .captureCell(let inner):
            return .captureCell(inner.toModel())
        }
    }
}

extension LilaCachePortableIRCaptureSignatureDTO {
    func toModel() -> PortableIRCaptureSignature {
        PortableIRCaptureSignature(
            index: self.index,
            name: self.name,
            type: self.type.toModel(),
            isOwnedMove: self.isOwnedMove
        )
    }
}

extension LilaCachePortableIRFunctionSignatureDTO {
    func toModel() -> PortableIRFunctionSignature {
        PortableIRFunctionSignature(
            params: self.params.map { $0.toModel() },
            returnType: self.returnType.toModel(),
            effects: self.effects.toModel(),
            captures: self.captures.map { $0.toModel() }
        )
    }
}

extension LilaCachePortableIRParamDTO {
    func toModel() -> PortableIRParam {
        PortableIRParam(
            name: self.name,
            type: self.type.toModel(),
            irType: self.irType.toModel(),
            isTake: self.isTake,
            passMode: self.passMode.toModel(),
            requiresReference: self.requiresReference
        )
    }
}

extension LilaCachePortableIRDropRecordDTO {
    func toModel() -> PortableIRDropRecord {
        PortableIRDropRecord(type: self.type.toModel())
    }
}

extension LilaCachePortableIRInstDTO {
    func toModel() -> PortableIRInst {
        switch self {
        case .loadConst(let dst, let value):
            return .loadConst(dst: dst, value: value.toModel())
        case .copy(let dst, let src):
            return .copy(dst: dst, src: src)
        case .unary(let dst, let op, let src):
            return .unary(dst: dst, op: op.toModel(), src: src)
        case .binary(let dst, let op, let lhs, let rhs):
            return .binary(dst: dst, op: op.toModel(), lhs: lhs, rhs: rhs)
        case .numericConvert(let dst, let target, let src):
            return .numericConvert(dst: dst, target: target.toModel(), src: src)
        case .loadGlobal(let dst, let global):
            return .loadGlobal(dst: dst, global: global)
        case .storeGlobal(let global, let src):
            return .storeGlobal(global: global, src: src)
        case .takeGlobal(let dst, let global, let name):
            return .takeGlobal(dst: dst, global: global, name: name)
        case .markGlobalMoved(let global, let name):
            return .markGlobalMoved(global: global, name: name)
        case .allocCell(let dst, let initial):
            return .allocCell(dst: dst, initial: initial)
        case .loadCell(let dst, let cell):
            return .loadCell(dst: dst, cell: cell)
        case .storeCell(let cell, let src, let dropOld):
            return .storeCell(cell: cell, src: src, dropOld: dropOld)
        case .makeClosure(let dst, let function, let captures):
            return .makeClosure(dst: dst, function: function, captures: captures)
        case .loadCapture(let dst, let index):
            return .loadCapture(dst: dst, index: index)
        case .constructStruct(let dst, let type, let fields):
            return .constructStruct(dst: dst, type: type, fields: fields)
        case .constructObject(let dst, let type, let fields):
            return .constructObject(dst: dst, type: type, fields: fields)
        case .constructSyncObject(let dst, let type, let fields):
            return .constructSyncObject(dst: dst, type: type, fields: fields)
        case .constructUnion(let dst, let type, let variantIndex, let fields):
            return .constructUnion(dst: dst, type: type, variantIndex: variantIndex, fields: fields)
        case .constructBuffer(let dst, let elements, let capacity):
            return .constructBuffer(dst: dst, elements: elements, capacity: capacity)
        case .getField(let dst, let target, let fieldIndex):
            return .getField(dst: dst, target: target, fieldIndex: fieldIndex)
        case .getUnionTag(let dst, let target):
            return .getUnionTag(dst: dst, target: target)
        case .getUnionField(let dst, let target, let fieldIndex):
            return .getUnionField(dst: dst, target: target, fieldIndex: fieldIndex)
        case .refLocal(let dst, let target):
            return .refLocal(dst: dst, target: target)
        case .refGlobal(let dst, let global):
            return .refGlobal(dst: dst, global: global)
        case .refCell(let dst, let cell):
            return .refCell(dst: dst, cell: cell)
        case .refPointer(let dst, let ptr):
            return .refPointer(dst: dst, ptr: ptr)
        case .refField(let dst, let baseRef, let fieldIndex, let autoDerefPointer):
            return .refField(dst: dst, baseRef: baseRef, fieldIndex: fieldIndex, autoDerefPointer: autoDerefPointer)
        case .loadRef(let dst, let ref):
            return .loadRef(dst: dst, ref: ref)
        case .storeRef(let ref, let src, let dropOld):
            return .storeRef(ref: ref, src: src, dropOld: dropOld)
        case .swapRef(let dst, let ref, let src):
            return .swapRef(dst: dst, ref: ref, src: src)
        case .makeLocalPtrFromRef(let dst, let kind, let ref):
            return .makeLocalPtrFromRef(dst: dst, kind: kind.toModel(), ref: ref)
        case .allocPointer(let dst, let kind, let src):
            return .allocPointer(dst: dst, kind: kind.toModel(), src: src)
        case .convertPointer(let dst, let kind, let src):
            return .convertPointer(dst: dst, kind: kind.toModel(), src: src)
        case .derefPointer(let dst, let ptr):
            return .derefPointer(dst: dst, ptr: ptr)
        case .initMoveFlag(let flag, let isMoved):
            return .initMoveFlag(flag: flag, isMoved: isMoved)
        case .markMoved(let flag):
            return .markMoved(flag: flag)
        case .markLive(let flag):
            return .markLive(flag: flag)
        case .checkNotMoved(let flag, let name):
            return .checkNotMoved(flag: flag, name: name)
        case .dropValue(let src, let drop):
            return .dropValue(src: src, drop: drop.toModel())
        case .dropIfLive(let src, let flag, let drop):
            return .dropIfLive(src: src, flag: flag, drop: drop.toModel())
        case .pushDropGuard(let reg):
            return .pushDropGuard(reg: reg)
        case .pushConditionalDropGuard(let reg, let flag):
            return .pushConditionalDropGuard(reg: reg, flag: flag)
        case .popDropGuard(let count):
            return .popDropGuard(count: count)
        case .pushRegion(let obj):
            return .pushRegion(obj: obj)
        case .popRegion:
            return .popRegion
        case .callDirect(let dst, let function, let args):
            return .callDirect(dst: dst, function: function, args: args)
        case .callIndirect(let dst, let callee, let args):
            return .callIndirect(dst: dst, callee: callee, args: args)
        case .lockMonitor(let syncObj):
            return .lockMonitor(syncObj: syncObj)
        case .unlockMonitor(let syncObj):
            return .unlockMonitor(syncObj: syncObj)
        case .createInvocation(let dst, let function, let captures, let args):
            return .createInvocation(dst: dst, function: function, captures: captures, args: args)
        case .intrinsic(let dst, let op, let typeArgs, let args):
            return .intrinsic(dst: dst, op: op.toModel(), typeArgs: typeArgs.map { $0.toModel() }, args: args)
        case .compileError(let msg):
            return .compileError(msg: msg)
        case .reflect(let dst, let method, let targetType, let args):
            return .reflect(dst: dst, method: method, targetType: targetType.map { $0.toModel() }, args: args)
        case .reflectMethod(let dst, let target, let method, let methodID, let args):
            return .reflectMethod(dst: dst, target: target, method: method, methodID: methodID, args: args)
        }
    }
}

extension LilaCachePortableIRLocalDTO {
    func toModel() -> PortableIRLocal {
        PortableIRLocal(
            reg: self.reg,
            name: self.name,
            type: self.type.toModel(),
            needsDrop: self.needsDrop,
            isMoveFlag: self.isMoveFlag
        )
    }
}

extension LilaCachePortableIRBasicBlockDTO {
    func toModel() -> PortableIRBasicBlock {
        PortableIRBasicBlock(
            id: self.id,
            label: self.label,
            instructions: self.instructions.map { $0.toModel() },
            terminator: self.terminator.toModel(),
            trapUnwindMonitors: self.trapUnwindMonitors
        )
    }
}

extension LilaCachePortableIRStructFieldDTO {
    func toModel() -> PortableIRStructField {
        PortableIRStructField(
            name: self.name,
            type: self.type.toModel(),
            irType: self.irType.toModel()
        )
    }
}

extension LilaCachePortableIRCallableStructTargetDTO {
    func toModel() -> PortableIRCallableStructTarget {
        PortableIRCallableStructTarget(function: function, takesSelf: takesSelf, tier: tier)
    }
}

extension LilaCachePortableIRStructLayoutDTO {
    func toModel() -> PortableIRStructLayout {
        PortableIRStructLayout(
            name: self.name,
            fields: self.fields.map { $0.toModel() },
            deinitFunc: self.deinitFunc,
            isTuple: self.isTuple,
            specialKind: self.specialKind.map { $0.toModel() },
            fieldRoles: self.fieldRoles.toModel(),
            callableTarget: self.callableTarget?.toModel()
        )
    }
}

extension LilaCachePortableIRObjectFieldDTO {
    func toModel() -> PortableIRObjectField {
        PortableIRObjectField(
            name: self.name,
            type: self.type.toModel(),
            irType: self.irType.toModel(),
            isMutable: self.isMutable,
            visibility: self.visibility.toModel(),
            defaultFunc: self.defaultFunc
        )
    }
}

extension LilaCachePortableIRMethodEntryDTO {
    func toModel() -> PortableIRMethodEntry {
        PortableIRMethodEntry(
            name: self.name,
            function: self.function,
            isMutating: self.isMutating,
            visibility: self.visibility.toModel(),
            params: self.params.map { $0.toModel() },
            returnType: self.returnType.toModel(),
            returnIRType: self.returnIRType.toModel()
        )
    }
}

extension LilaCachePortableIRObjectLayoutDTO {
    func toModel() -> PortableIRObjectLayout {
        PortableIRObjectLayout(
            name: self.name,
            isSynchronized: self.isSynchronized,
            isIsolated: self.isIsolated,
            fields: self.fields.map { $0.toModel() },
            initFunc: self.initFunc,
            initVisibility: self.initVisibility.toModel(),
            initParams: self.initParams.map { $0.toModel() },
            deinitFunc: self.deinitFunc,
            methods: self.methods.map { $0.toModel() },
            specialKind: self.specialKind.map { $0.toModel() },
            fieldRoles: self.fieldRoles.toModel()
        )
    }
}

extension LilaCachePortableIRUnionVariantDTO {
    func toModel() -> PortableIRUnionVariant {
        PortableIRUnionVariant(
            name: self.name,
            fields: self.fields.map { $0.toModel() }
        )
    }
}

extension LilaCachePortableIRUnionLayoutDTO {
    func toModel() -> PortableIRUnionLayout {
        PortableIRUnionLayout(
            name: self.name,
            variants: self.variants.map { $0.toModel() },
            methods: self.methods.map { $0.toModel() },
            deinitFunc: self.deinitFunc,
            specialKind: self.specialKind.map { $0.toModel() },
            variantRoles: self.variantRoles.toModel()
        )
    }
}

extension LilaCachePortableIRGlobalDTO {
    func toModel() -> PortableIRGlobal {
        PortableIRGlobal(
            name: self.name,
            type: self.type.toModel(),
            irType: self.irType.toModel(),
            isMutable: self.isMutable,
            initFunc: self.initFunc,
            initGroupGlobalName: self.initGroupGlobalName
        )
    }
}

extension LilaCachePortableIRFunctionOriginDTO {
    func toModel() -> PortableIRFunctionOrigin {
        switch self {
        case .registration:
            return .registration
        case .globalInit:
            return .globalInit
        case .nestedHelper:
            return .nestedHelper
        }
    }
}

extension LilaCachePortableIRFunctionDTO {
    func toModel() -> PortableIRFunction {
        PortableIRFunction(
            origin: self.origin.toModel(),
            name: self.name,
            displayName: self.displayName,
            params: self.params.map { $0.toModel() },
            returnType: self.returnType.toModel(),
            returnIRType: self.returnIRType.toModel(),
            effects: self.effects.toModel(),
            annotations: self.annotations.toModel(),
            captureCount: self.captureCount,
            captures: self.captures.map { $0.toModel() },
            isSynchronizedMethod: self.isSynchronizedMethod,
            isIsolatedObjectMethod: self.isIsolatedObjectMethod,
            isComptimeOnly: self.isComptimeOnly,
            paramRegs: self.paramRegs,
            locals: self.locals.map { $0.toModel() },
            blocks: self.blocks.map { $0.toModel() },
            monitorUnwind: self.monitorUnwind.toModel(),
            sourceSpans: self.sourceSpans.map { $0.toModel() }
        )
    }
}

extension LilaCachePortableIRBodyGroupKindDTO {
    func toModel() -> PortableIRBodyGroupKind {
        switch self {
        case .function(let name):
            return .function(name)
        case .globalInit(let name):
            return .globalInit(name)
        }
    }
}

extension LilaCachePortableIRBodyGroupDTO {
    func toModel() -> PortableIRBodyGroup {
        PortableIRBodyGroup(
            kind: self.kind.toModel(),
            functionNames: self.functionNames
        )
    }
}

extension LilaCachePortableIRChunkDTO {
    func toModel() -> PortableIRChunk {
        PortableIRChunk(
            key: self.key,
            declarationName: self.declarationName,
            declarationKind: self.declarationKind,
            structs: self.structs.map { $0.toModel() },
            unions: self.unions.map { $0.toModel() },
            objects: self.objects.map { $0.toModel() },
            globals: self.globals.map { $0.toModel() },
            globalInitOrder: self.globalInitOrder,
            functions: self.functions.map { $0.toModel() },
            bodyGroups: self.bodyGroups.map { $0.toModel() }
        )
    }
}
