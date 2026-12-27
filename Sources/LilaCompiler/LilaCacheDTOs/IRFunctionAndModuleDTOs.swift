// IRFunctionAndModuleDTOs.swift
//
// IR parameter, local, instruction, terminator, unwind, block, function, layout table, and module DTOs.

import Foundation

// MARK: - DTO Records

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
    case pushConditionalDropGuard(reg: Int, flag: Int)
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

// MARK: - Mapping Codecs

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
        case .pushConditionalDropGuard(reg: let __p0, flag: let __p1):
            return .pushConditionalDropGuard(reg: __p0, flag: __p1)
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
        case .pushConditionalDropGuard(reg: let __p0, flag: let __p1):
            return .pushConditionalDropGuard(reg: __p0, flag: __p1)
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
