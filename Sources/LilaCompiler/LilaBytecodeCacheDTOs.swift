// LilaBytecodeCacheDTOs.swift
//
// Explicit versioned cache DTOs for persisted `BytecodeModule` artifacts and
// exhaustive mapping codecs to/from the compiler's bytecode model.

import Foundation

struct LilaCacheBytecodeSwitchCaseDTO: Codable, Equatable, Hashable, Sendable {
    let variantIndex: Int
    let pc: Int
}

indirect enum LilaCacheBytecodeOpDTO: Codable, Equatable, Hashable, Sendable {
    case loadConst(dst: Int, constIndex: Int)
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
    case jump(pc: Int)
    case jumpIfFalse(cond: Int, pc: Int)
    case switchTag(tag: Int, cases: [LilaCacheBytecodeSwitchCaseDTO], defaultPC: Int)
    case ret(reg: Int?)
    case unreachable
}

struct LilaCacheBytecodeFunctionDTO: Codable, Equatable, Hashable, Sendable {
    let id: Int
    let name: String
    let displayName: String
    let paramCount: Int
    let params: [LilaCacheIRParamDTO]
    let paramTypes: [LilaCacheIRTypeDescriptorDTO]
    let captureCount: Int
    let captures: [LilaCacheIRCaptureSignatureDTO]
    let registerCount: Int
    let localTypes: [LilaCacheIRTypeDTO]
    let paramRegisters: [Int]
    let returnType: LilaCacheIRTypeDescriptorDTO
    let returnIRType: LilaCacheIRTypeDTO
    let effects: LilaCacheIREffectSetDTO
    let annotations: LilaCacheIRAnnotationsDTO
    let isSynchronizedMethod: Bool
    let isIsolatedObjectMethod: Bool
    let isComptimeOnly: Bool
    let monitorUnwind: LilaCacheIRMonitorUnwindContractDTO
    let instructions: [LilaCacheBytecodeOpDTO]
}

struct LilaCacheBytecodeModuleDTO: Codable, Equatable, Hashable, Sendable {
    let layouts: LilaCacheIRLayoutTableDTO
    let functions: [LilaCacheBytecodeFunctionDTO]
    let constants: [LilaCacheIRConstDTO]
    let mainFuncID: Int?
    let sourceSpansByFunction: [Int: [LilaCacheSourceSpanDTO?]]
}

extension BytecodeSwitchCase {
    func toCacheDTO() -> LilaCacheBytecodeSwitchCaseDTO {
        LilaCacheBytecodeSwitchCaseDTO(variantIndex: variantIndex, pc: pc)
    }
}

extension LilaCacheBytecodeSwitchCaseDTO {
    func toModel() -> BytecodeSwitchCase {
        BytecodeSwitchCase(variantIndex: variantIndex, pc: pc)
    }
}

extension BytecodeOp {
    func toCacheDTO() -> LilaCacheBytecodeOpDTO {
        switch self {
        case .loadConst(let dst, let constIndex):
            return .loadConst(dst: dst, constIndex: constIndex)
        case .copy(let dst, let src):
            return .copy(dst: dst, src: src)
        case .unary(let dst, let op, let src):
            return .unary(dst: dst, op: op.toCacheDTO(), src: src)
        case .binary(let dst, let op, let lhs, let rhs):
            return .binary(dst: dst, op: op.toCacheDTO(), lhs: lhs, rhs: rhs)
        case .numericConvert(let dst, let target, let src):
            return .numericConvert(dst: dst, target: target.toCacheDTO(), src: src)
        case .loadGlobal(let dst, let globalID):
            return .loadGlobal(dst: dst, globalID: globalID)
        case .storeGlobal(let globalID, let src):
            return .storeGlobal(globalID: globalID, src: src)
        case .takeGlobal(let dst, let globalID, let name):
            return .takeGlobal(dst: dst, globalID: globalID, name: name)
        case .markGlobalMoved(let globalID, let name):
            return .markGlobalMoved(globalID: globalID, name: name)
        case .allocCell(let dst, let initial):
            return .allocCell(dst: dst, initial: initial)
        case .loadCell(let dst, let cell):
            return .loadCell(dst: dst, cell: cell)
        case .storeCell(let cell, let src, let dropOld):
            return .storeCell(cell: cell, src: src, dropOld: dropOld)
        case .makeClosure(let dst, let funcID, let captures):
            return .makeClosure(dst: dst, funcID: funcID, captures: captures)
        case .loadCapture(let dst, let index):
            return .loadCapture(dst: dst, index: index)
        case .constructStruct(let dst, let typeID, let fields):
            return .constructStruct(dst: dst, typeID: typeID, fields: fields)
        case .constructObject(let dst, let typeID, let fields):
            return .constructObject(dst: dst, typeID: typeID, fields: fields)
        case .constructSyncObject(let dst, let typeID, let fields):
            return .constructSyncObject(dst: dst, typeID: typeID, fields: fields)
        case .constructUnion(let dst, let typeID, let variantIndex, let fields):
            return .constructUnion(dst: dst, typeID: typeID, variantIndex: variantIndex, fields: fields)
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
        case .refGlobal(let dst, let globalID):
            return .refGlobal(dst: dst, globalID: globalID)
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
        case .callDirect(let dst, let funcID, let args):
            return .callDirect(dst: dst, funcID: funcID, args: args)
        case .callIndirect(let dst, let callee, let args):
            return .callIndirect(dst: dst, callee: callee, args: args)
        case .lockMonitor(let syncObj):
            return .lockMonitor(syncObj: syncObj)
        case .unlockMonitor(let syncObj):
            return .unlockMonitor(syncObj: syncObj)
        case .createInvocation(let dst, let funcID, let captures, let args):
            return .createInvocation(dst: dst, funcID: funcID, captures: captures, args: args)
        case .intrinsic(let dst, let op, let typeArgs, let args):
            return .intrinsic(
                dst: dst,
                op: op.toCacheDTO(),
                typeArgs: typeArgs.map { $0.toCacheDTO() },
                args: args
            )
        case .compileError(let msg):
            return .compileError(msg: msg)
        case .reflect(let dst, let method, let targetType, let args):
            return .reflect(dst: dst, method: method, targetType: targetType.map { $0.toCacheDTO() }, args: args)
        case .reflectMethod(let dst, let target, let method, let methodID, let args):
            return .reflectMethod(dst: dst, target: target, method: method, methodID: methodID, args: args)
        case .jump(let pc):
            return .jump(pc: pc)
        case .jumpIfFalse(let cond, let pc):
            return .jumpIfFalse(cond: cond, pc: pc)
        case .switchTag(let tag, let cases, let defaultPC):
            return .switchTag(tag: tag, cases: cases.map { $0.toCacheDTO() }, defaultPC: defaultPC)
        case .ret(let reg):
            return .ret(reg: reg)
        case .unreachable:
            return .unreachable
        }
    }
}

extension LilaCacheBytecodeOpDTO {
    func toModel() -> BytecodeOp {
        switch self {
        case .loadConst(let dst, let constIndex):
            return .loadConst(dst: dst, constIndex: constIndex)
        case .copy(let dst, let src):
            return .copy(dst: dst, src: src)
        case .unary(let dst, let op, let src):
            return .unary(dst: dst, op: op.toModel(), src: src)
        case .binary(let dst, let op, let lhs, let rhs):
            return .binary(dst: dst, op: op.toModel(), lhs: lhs, rhs: rhs)
        case .numericConvert(let dst, let target, let src):
            return .numericConvert(dst: dst, target: target.toModel(), src: src)
        case .loadGlobal(let dst, let globalID):
            return .loadGlobal(dst: dst, globalID: globalID)
        case .storeGlobal(let globalID, let src):
            return .storeGlobal(globalID: globalID, src: src)
        case .takeGlobal(let dst, let globalID, let name):
            return .takeGlobal(dst: dst, globalID: globalID, name: name)
        case .markGlobalMoved(let globalID, let name):
            return .markGlobalMoved(globalID: globalID, name: name)
        case .allocCell(let dst, let initial):
            return .allocCell(dst: dst, initial: initial)
        case .loadCell(let dst, let cell):
            return .loadCell(dst: dst, cell: cell)
        case .storeCell(let cell, let src, let dropOld):
            return .storeCell(cell: cell, src: src, dropOld: dropOld)
        case .makeClosure(let dst, let funcID, let captures):
            return .makeClosure(dst: dst, funcID: funcID, captures: captures)
        case .loadCapture(let dst, let index):
            return .loadCapture(dst: dst, index: index)
        case .constructStruct(let dst, let typeID, let fields):
            return .constructStruct(dst: dst, typeID: typeID, fields: fields)
        case .constructObject(let dst, let typeID, let fields):
            return .constructObject(dst: dst, typeID: typeID, fields: fields)
        case .constructSyncObject(let dst, let typeID, let fields):
            return .constructSyncObject(dst: dst, typeID: typeID, fields: fields)
        case .constructUnion(let dst, let typeID, let variantIndex, let fields):
            return .constructUnion(dst: dst, typeID: typeID, variantIndex: variantIndex, fields: fields)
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
        case .refGlobal(let dst, let globalID):
            return .refGlobal(dst: dst, globalID: globalID)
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
        case .callDirect(let dst, let funcID, let args):
            return .callDirect(dst: dst, funcID: funcID, args: args)
        case .callIndirect(let dst, let callee, let args):
            return .callIndirect(dst: dst, callee: callee, args: args)
        case .lockMonitor(let syncObj):
            return .lockMonitor(syncObj: syncObj)
        case .unlockMonitor(let syncObj):
            return .unlockMonitor(syncObj: syncObj)
        case .createInvocation(let dst, let funcID, let captures, let args):
            return .createInvocation(dst: dst, funcID: funcID, captures: captures, args: args)
        case .intrinsic(let dst, let op, let typeArgs, let args):
            return .intrinsic(
                dst: dst,
                op: op.toModel(),
                typeArgs: typeArgs.map { $0.toModel() },
                args: args
            )
        case .compileError(let msg):
            return .compileError(msg: msg)
        case .reflect(let dst, let method, let targetType, let args):
            return .reflect(dst: dst, method: method, targetType: targetType?.toModel(), args: args)
        case .reflectMethod(let dst, let target, let method, let methodID, let args):
            return .reflectMethod(dst: dst, target: target, method: method, methodID: methodID, args: args)
        case .jump(let pc):
            return .jump(pc: pc)
        case .jumpIfFalse(let cond, let pc):
            return .jumpIfFalse(cond: cond, pc: pc)
        case .switchTag(let tag, let cases, let defaultPC):
            return .switchTag(tag: tag, cases: cases.map { $0.toModel() }, defaultPC: defaultPC)
        case .ret(let reg):
            return .ret(reg: reg)
        case .unreachable:
            return .unreachable
        }
    }
}

extension BytecodeFunction {
    func toCacheDTO() -> LilaCacheBytecodeFunctionDTO {
        LilaCacheBytecodeFunctionDTO(
            id: id,
            name: name,
            displayName: displayName,
            paramCount: paramCount,
            params: params.map { $0.toCacheDTO() },
            paramTypes: paramTypes.map { $0.toCacheDTO() },
            captureCount: captureCount,
            captures: captures.map { $0.toCacheDTO() },
            registerCount: registerCount,
            localTypes: localTypes.map { $0.toCacheDTO() },
            paramRegisters: paramRegisters,
            returnType: returnType.toCacheDTO(),
            returnIRType: returnIRType.toCacheDTO(),
            effects: effects.toCacheDTO(),
            annotations: annotations.toCacheDTO(),
            isSynchronizedMethod: isSynchronizedMethod,
            isIsolatedObjectMethod: isIsolatedObjectMethod,
            isComptimeOnly: isComptimeOnly,
            monitorUnwind: monitorUnwind.toCacheDTO(),
            instructions: instructions.map { $0.toCacheDTO() }
        )
    }
}

extension LilaCacheBytecodeFunctionDTO {
    func toModel() -> BytecodeFunction {
        BytecodeFunction(
            id: id,
            name: name,
            displayName: displayName,
            paramCount: paramCount,
            params: params.map { $0.toModel() },
            paramTypes: paramTypes.map { $0.toModel() },
            captureCount: captureCount,
            captures: captures.map { $0.toModel() },
            registerCount: registerCount,
            localTypes: localTypes.map { $0.toModel() },
            paramRegisters: paramRegisters,
            returnType: returnType.toModel(),
            returnIRType: returnIRType.toModel(),
            effects: effects.toModel(),
            annotations: annotations.toModel(),
            isSynchronizedMethod: isSynchronizedMethod,
            isIsolatedObjectMethod: isIsolatedObjectMethod,
            isComptimeOnly: isComptimeOnly,
            monitorUnwind: monitorUnwind.toModel(),
            instructions: instructions.map { $0.toModel() }
        )
    }
}

extension BytecodeModule {
    func toCacheDTO() -> LilaCacheBytecodeModuleDTO {
        LilaCacheBytecodeModuleDTO(
            layouts: layouts.toCacheDTO(),
            functions: functions.map { $0.toCacheDTO() },
            constants: constants.map { $0.toCacheDTO() },
            mainFuncID: mainFuncID,
            sourceSpansByFunction: sourceSpansByFunction.mapValues {
                $0.map { $0.map { $0.toCacheDTO() } }
            }
        )
    }
}

extension LilaCacheBytecodeModuleDTO {
    func toModel() -> BytecodeModule {
        BytecodeModule(
            layouts: layouts.toModel(),
            functions: functions.map { $0.toModel() },
            constants: constants.map { $0.toModel() },
            mainFuncID: mainFuncID,
            sourceSpansByFunction: sourceSpansByFunction.mapValues {
                $0.map { $0?.toModel() }
            }
        )
    }
}
