// LilaBytecode.swift
//
// In-memory register bytecode representation and 1:1 CFG-to-bytecode compiler
// for LILA's unified runtime and compile-time VM.

import Foundation

public enum BytecodeOp: Equatable, Sendable {
    // Constants & Moves
    case loadConst(dst: IRReg, constIndex: Int)
    case copy(dst: IRReg, src: IRReg)

    // Arithmetic, Logic, Comparisons & Conversions
    case unary(dst: IRReg, op: LilaUnaryOp, src: IRReg)
    case binary(dst: IRReg, op: LilaBinaryOp, lhs: IRReg, rhs: IRReg)
    case numericConvert(dst: IRReg, target: LilaType, src: IRReg)

    // Globals
    case loadGlobal(dst: IRReg, globalID: IRGlobalID)
    case storeGlobal(globalID: IRGlobalID, src: IRReg)
    case takeGlobal(dst: IRReg, globalID: IRGlobalID, name: String)
    case markGlobalMoved(globalID: IRGlobalID, name: String)

    // Closures / Capture Cells
    case allocCell(dst: IRReg, initial: IRReg)
    case loadCell(dst: IRReg, cell: IRReg)
    case storeCell(cell: IRReg, src: IRReg, dropOld: Bool)
    case makeClosure(dst: IRReg, funcID: IRFuncID, captures: [IRReg])
    case loadCapture(dst: IRReg, index: Int)

    // Aggregates
    case constructStruct(dst: IRReg, typeID: IRTypeID, fields: [IRReg])
    case constructObject(dst: IRReg, typeID: IRTypeID, fields: [IRReg])
    case constructSyncObject(dst: IRReg, typeID: IRTypeID, fields: [IRReg])
    case constructIsolatedObject(dst: IRReg, typeID: IRTypeID, fields: [IRReg])
    case constructUnion(dst: IRReg, typeID: IRTypeID, variantIndex: Int, fields: [IRReg])
    case constructBuffer(dst: IRReg, elements: [IRReg], capacity: Int)
    case getField(dst: IRReg, target: IRReg, fieldIndex: Int)
    case getUnionTag(dst: IRReg, target: IRReg)
    case getUnionField(dst: IRReg, target: IRReg, fieldIndex: Int)

    // In-place Mutable References (Ref)
    case refLocal(dst: IRReg, target: IRReg)
    case refGlobal(dst: IRReg, globalID: IRGlobalID)
    case refCell(dst: IRReg, cell: IRReg)
    case refPointer(dst: IRReg, ptr: IRReg)
    case refField(dst: IRReg, baseRef: IRReg, fieldIndex: Int, autoDerefPointer: Bool)
    case loadRef(dst: IRReg, ref: IRReg)
    case storeRef(ref: IRReg, src: IRReg, dropOld: Bool)
    case swapRef(dst: IRReg, ref: IRReg, src: IRReg)
    case makeLocalPtrFromRef(dst: IRReg, kind: LilaPointerKind, ref: IRReg)

    // Pointers
    case allocPointer(dst: IRReg, kind: LilaPointerKind, src: IRReg)
    case convertPointer(dst: IRReg, kind: LilaPointerKind, src: IRReg)
    case derefPointer(dst: IRReg, ptr: IRReg)

    // Ownership & Deterministic Cleanup
    case initMoveFlag(flag: IRReg, isMoved: Bool)
    case markMoved(flag: IRReg)
    case markLive(flag: IRReg)
    case checkNotMoved(flag: IRReg, name: String)
    case dropValue(src: IRReg)
    case dropIfLive(src: IRReg, flag: IRReg)
    case pushDropGuard(reg: IRReg)
    case popDropGuard(count: Int)

    // Calls, IO, Monitors & Intrinsics
    case callDirect(dst: IRReg, funcID: IRFuncID, args: [IRReg])
    case callIndirect(dst: IRReg, callee: IRReg, args: [IRReg])
    case lockMonitor(syncObj: IRReg)
    case unlockMonitor(syncObj: IRReg)
    case pushRegion(obj: IRReg)
    case popRegion
    case createInvocation(dst: IRReg, funcID: IRFuncID, captures: [IRReg], args: [IRReg])
    case intrinsic(dst: IRReg, op: IRIntrinsic, args: [IRReg])

    // Compile-Time Only
    case compileError(msg: IRReg)
    case reflect(dst: IRReg, method: String, targetType: LilaType?, args: [IRReg])
    case reflectMethod(dst: IRReg, target: IRReg, method: String, args: [IRReg])

    // Control Flow (PC-relative/absolute targets in BytecodeFunction.instructions)
    case jump(pc: Int)
    case jumpIfFalse(cond: IRReg, pc: Int)
    case switchTag(tag: IRReg, cases: [(variantIndex: Int, pc: Int)], defaultPC: Int)
    case ret(reg: IRReg?)
    case unreachable

    public static func == (lhs: BytecodeOp, rhs: BytecodeOp) -> Bool {
        switch (lhs, rhs) {
        case (.loadConst(let a1, let a2), .loadConst(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.copy(let a1, let a2), .copy(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.unary(let a1, let a2, let a3), .unary(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.binary(let a1, let a2, let a3, let a4), .binary(let b1, let b2, let b3, let b4)): return a1 == b1 && a2 == b2 && a3 == b3 && a4 == b4
        case (.numericConvert(let a1, let a2, let a3), .numericConvert(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.loadGlobal(let a1, let a2), .loadGlobal(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.storeGlobal(let a1, let a2), .storeGlobal(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.takeGlobal(let a1, let a2, let a3), .takeGlobal(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.markGlobalMoved(let a1, let a2), .markGlobalMoved(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.allocCell(let a1, let a2), .allocCell(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.loadCell(let a1, let a2), .loadCell(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.storeCell(let a1, let a2, let a3), .storeCell(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.makeClosure(let a1, let a2, let a3), .makeClosure(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.loadCapture(let a1, let a2), .loadCapture(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.constructStruct(let a1, let a2, let a3), .constructStruct(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.constructObject(let a1, let a2, let a3), .constructObject(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.constructSyncObject(let a1, let a2, let a3), .constructSyncObject(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.constructIsolatedObject(let a1, let a2, let a3), .constructIsolatedObject(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.constructUnion(let a1, let a2, let a3, let a4), .constructUnion(let b1, let b2, let b3, let b4)): return a1 == b1 && a2 == b2 && a3 == b3 && a4 == b4
        case (.constructBuffer(let a1, let a2, let a3), .constructBuffer(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.getField(let a1, let a2, let a3), .getField(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.getUnionTag(let a1, let a2), .getUnionTag(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.getUnionField(let a1, let a2, let a3), .getUnionField(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.refLocal(let a1, let a2), .refLocal(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.refGlobal(let a1, let a2), .refGlobal(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.refCell(let a1, let a2), .refCell(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.refPointer(let a1, let a2), .refPointer(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.refField(let a1, let a2, let a3, let a4), .refField(let b1, let b2, let b3, let b4)): return a1 == b1 && a2 == b2 && a3 == b3 && a4 == b4
        case (.loadRef(let a1, let a2), .loadRef(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.storeRef(let a1, let a2, let a3), .storeRef(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.swapRef(let a1, let a2, let a3), .swapRef(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.makeLocalPtrFromRef(let a1, let a2, let a3), .makeLocalPtrFromRef(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.allocPointer(let a1, let a2, let a3), .allocPointer(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.convertPointer(let a1, let a2, let a3), .convertPointer(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.derefPointer(let a1, let a2), .derefPointer(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.initMoveFlag(let a1, let a2), .initMoveFlag(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.markMoved(let a1), .markMoved(let b1)): return a1 == b1
        case (.markLive(let a1), .markLive(let b1)): return a1 == b1
        case (.checkNotMoved(let a1, let a2), .checkNotMoved(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.dropValue(let a1), .dropValue(let b1)): return a1 == b1
        case (.dropIfLive(let a1, let a2), .dropIfLive(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.pushDropGuard(let a1), .pushDropGuard(let b1)): return a1 == b1
        case (.popDropGuard(let a1), .popDropGuard(let b1)): return a1 == b1
        case (.callDirect(let a1, let a2, let a3), .callDirect(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.callIndirect(let a1, let a2, let a3), .callIndirect(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.lockMonitor(let a1), .lockMonitor(let b1)): return a1 == b1
        case (.unlockMonitor(let a1), .unlockMonitor(let b1)): return a1 == b1
        case (.pushRegion(let a1), .pushRegion(let b1)): return a1 == b1
        case (.popRegion, .popRegion): return true
        case (.createInvocation(let a1, let a2, let a3, let a4), .createInvocation(let b1, let b2, let b3, let b4)): return a1 == b1 && a2 == b2 && a3 == b3 && a4 == b4
        case (.intrinsic(let a1, let a2, let a3), .intrinsic(let b1, let b2, let b3)): return a1 == b1 && a2 == b2 && a3 == b3
        case (.compileError(let a1), .compileError(let b1)): return a1 == b1
        case (.reflect(let a1, let a2, let a3, let a4), .reflect(let b1, let b2, let b3, let b4)): return a1 == b1 && a2 == b2 && a3 == b3 && a4 == b4
        case (.reflectMethod(let a1, let a2, let a3, let a4), .reflectMethod(let b1, let b2, let b3, let b4)): return a1 == b1 && a2 == b2 && a3 == b3 && a4 == b4
        case (.jump(let a), .jump(let b)): return a == b
        case (.jumpIfFalse(let a1, let a2), .jumpIfFalse(let b1, let b2)): return a1 == b1 && a2 == b2
        case (.switchTag(let t1, let c1, let d1), .switchTag(let t2, let c2, let d2)):
            return t1 == t2 && d1 == d2 && c1.count == c2.count &&
                zip(c1, c2).allSatisfy { $0.0.variantIndex == $0.1.variantIndex && $0.0.pc == $0.1.pc }
        case (.ret(let a), .ret(let b)): return a == b
        case (.unreachable, .unreachable): return true
        default: return false
        }
    }
}

public struct BytecodeFunction: Equatable, Sendable {
    public let id: IRFuncID
    public let name: String
    public let displayName: String
    public let paramCount: Int
    public let params: [IRParam]
    public let paramTypes: [LilaType]
    public let hasSelfParam: Bool
    public let captureCount: Int
    public let registerCount: Int
    public let paramRegisters: [IRReg]
    public let returnType: LilaType
    public let effects: LilaEffectSet
    public let isPure: Bool
    public let annotations: LilaAnnotations
    public let isSynchronizedMethod: Bool
    public let isComptimeOnly: Bool
    public let instructions: [BytecodeOp]

    public init(
        id: IRFuncID,
        name: String,
        displayName: String,
        paramCount: Int,
        params: [IRParam],
        paramTypes: [LilaType],
        hasSelfParam: Bool,
        captureCount: Int,
        registerCount: Int,
        paramRegisters: [IRReg],
        returnType: LilaType,
        effects: LilaEffectSet,
        isPure: Bool,
        annotations: LilaAnnotations,
        isSynchronizedMethod: Bool,
        isComptimeOnly: Bool,
        instructions: [BytecodeOp]
    ) {
        self.id = id
        self.name = name
        self.displayName = displayName
        self.paramCount = paramCount
        self.params = params
        self.paramTypes = paramTypes
        self.hasSelfParam = hasSelfParam
        self.captureCount = captureCount
        self.registerCount = registerCount
        self.paramRegisters = paramRegisters
        self.returnType = returnType
        self.effects = effects
        self.isPure = isPure
        self.annotations = annotations
        self.isSynchronizedMethod = isSynchronizedMethod
        self.isComptimeOnly = isComptimeOnly
        self.instructions = instructions
    }
}

public struct BytecodeModule: Equatable, Sendable {
    public var structs: [IRStructLayout] = []
    public var objects: [IRObjectLayout] = []
    public var unions: [IRUnionLayout] = []
    public var globals: [IRGlobal] = []
    public var functions: [BytecodeFunction] = []
    public var constants: [IRConst] = []
    public var mainFuncID: IRFuncID? = nil
    public var globalInitOrder: [IRGlobalID] = []
    public var structIDByName: [String: IRTypeID] = [:]
    public var objectIDByName: [String: IRTypeID] = [:]
    public var unionIDByName: [String: IRTypeID] = [:]

    fileprivate var constantIndexMap: [IRConst: Int] = [:]

    public init() {}

    public func typeNeedsDrop(_ lilaType: LilaType) -> Bool {
        switch lilaType {
        case .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64,
             .float32, .float64, .string, .bool, .void,
             .function, .reflectDescriptor, .constant, .inferred:
            return false
        case .pointer(let kind, _):
            if case .single = kind { return true }
            return false
        case .invocation, .threadHandle, .buffer:
            return true
        case .custom(let name):
            if let sid = structIDByName[name] { return structs[sid].needsDrop }
            if let oid = objectIDByName[name] { return objects[oid].needsDrop }
            if let uid = unionIDByName[name] { return unions[uid].needsDrop }
            return false
        case .generic:
            let mangled = LilaTypeChecker.mangleType(lilaType)
            if let sid = structIDByName[mangled] { return structs[sid].needsDrop }
            if let oid = objectIDByName[mangled] { return objects[oid].needsDrop }
            if let uid = unionIDByName[mangled] { return unions[uid].needsDrop }
            return false
        case .selfType, .associated:
            return false
        case .localComposite(let inner):
            return typeNeedsDrop(inner)
        }
    }

    mutating func internConstant(_ constant: IRConst) -> Int {
        if let idx = constantIndexMap[constant] {
            return idx
        }
        let idx = constants.count
        constants.append(constant)
        constantIndexMap[constant] = idx
        return idx
    }
}

public enum LilaBytecodeCompiler {
    /// Compiles an entire `IRModule` into a `BytecodeModule`.
    public static func compile(_ irModule: IRModule) -> BytecodeModule {
        var bc = BytecodeModule()
        sync(from: irModule, into: &bc)
        return bc
    }

    /// Incrementally synchronizes layouts, globals, and any newly added functions from `irModule` into `bc`.
    public static func sync(from irModule: IRModule, into bc: inout BytecodeModule) {
        bc.structs = irModule.structs
        bc.objects = irModule.objects
        bc.unions = irModule.unions
        bc.globals = irModule.globals
        bc.mainFuncID = irModule.mainFuncID
        bc.globalInitOrder = irModule.globalInitOrder
        bc.structIDByName = irModule.structIDByName
        bc.objectIDByName = irModule.objectIDByName
        bc.unionIDByName = irModule.unionIDByName

        if bc.functions.count < irModule.functions.count {
            for fid in bc.functions.count..<irModule.functions.count {
                let compiled = compileFunction(irModule.functions[fid], into: &bc)
                bc.functions.append(compiled)
            }
        }
    }

    public static func compileFunction(_ irFunc: IRFunction, into bc: inout BytecodeModule) -> BytecodeFunction {
        // 1. Compute block start PCs (first pass sizing)
        var blockStartPC = Array(repeating: 0, count: irFunc.blocks.count)
        var totalOps = 0
        for (bIdx, block) in irFunc.blocks.enumerated() {
            blockStartPC[bIdx] = totalOps
            totalOps += block.instructions.count
            let nextBlockID = bIdx + 1
            switch block.terminator {
            case .jump(let target) where target == nextBlockID:
                // Fallthrough elided!
                break
            case .branch:
                // Emit jumpIfFalse + optional jump if thenBlock != nextBlockID
                if case .branch(_, let thenBlock, _) = block.terminator {
                    totalOps += (thenBlock == nextBlockID) ? 1 : 2
                }
            default:
                totalOps += 1
            }
        }

        // 2. Emit flat instructions with patched PCs
        var ops: [BytecodeOp] = []
        ops.reserveCapacity(totalOps)

        for (bIdx, block) in irFunc.blocks.enumerated() {
            for inst in block.instructions {
                ops.append(lowerInst(inst, into: &bc))
            }
            let nextBlockID = bIdx + 1
            switch block.terminator {
            case .jump(let target):
                if target != nextBlockID {
                    ops.append(.jump(pc: blockStartPC[target]))
                }
            case .branch(let cond, let thenBlock, let elseBlock):
                ops.append(.jumpIfFalse(cond: cond, pc: blockStartPC[elseBlock]))
                if thenBlock != nextBlockID {
                    ops.append(.jump(pc: blockStartPC[thenBlock]))
                }
            case .switchTag(let tag, let cases, let defaultBlock):
                let patchedCases = cases.map { (variantIndex: $0.variantIndex, pc: blockStartPC[$0.block]) }
                ops.append(.switchTag(tag: tag, cases: patchedCases, defaultPC: blockStartPC[defaultBlock]))
            case .returnValue(let reg):
                ops.append(.ret(reg: reg))
            case .unreachable:
                ops.append(.unreachable)
            }
        }

        let hasSelf = !irFunc.locals.isEmpty && irFunc.locals[0].name == "self"
        let paramRegisters = irFunc.paramRegs

        return BytecodeFunction(
            id: irFunc.id,
            name: irFunc.name,
            displayName: irFunc.displayName,
            paramCount: irFunc.params.count,
            params: irFunc.params,
            paramTypes: irFunc.params.map(\.lilaType),
            hasSelfParam: hasSelf,
            captureCount: irFunc.captureCount,
            registerCount: irFunc.locals.count,
            paramRegisters: paramRegisters,
            returnType: irFunc.returnType,
            effects: irFunc.effects,
            isPure: irFunc.isPure,
            annotations: irFunc.annotations,
            isSynchronizedMethod: irFunc.isSynchronizedMethod,
            isComptimeOnly: irFunc.isComptimeOnly,
            instructions: ops
        )
    }

    private static func lowerInst(_ inst: IRInst, into bc: inout BytecodeModule) -> BytecodeOp {
        switch inst {
        case .loadConst(let dst, let value):
            let idx = bc.internConstant(value)
            return .loadConst(dst: dst, constIndex: idx)
        case .copy(let dst, let src):
            return .copy(dst: dst, src: src)
        case .unary(let dst, let op, let src):
            return .unary(dst: dst, op: op, src: src)
        case .binary(let dst, let op, let lhs, let rhs):
            return .binary(dst: dst, op: op, lhs: lhs, rhs: rhs)
        case .numericConvert(let dst, let target, let src):
            return .numericConvert(dst: dst, target: target, src: src)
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
        case .constructIsolatedObject(let dst, let typeID, let fields):
            return .constructIsolatedObject(dst: dst, typeID: typeID, fields: fields)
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
            return .makeLocalPtrFromRef(dst: dst, kind: kind, ref: ref)
        case .allocPointer(let dst, let kind, let src):
            return .allocPointer(dst: dst, kind: kind, src: src)
        case .convertPointer(let dst, let kind, let src):
            return .convertPointer(dst: dst, kind: kind, src: src)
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
        case .dropValue(let src):
            return .dropValue(src: src)
        case .dropIfLive(let src, let flag):
            return .dropIfLive(src: src, flag: flag)
        case .pushDropGuard(let reg):
            return .pushDropGuard(reg: reg)
        case .popDropGuard(let count):
            return .popDropGuard(count: count)
        case .callDirect(let dst, let funcID, let args):
            return .callDirect(dst: dst, funcID: funcID, args: args)
        case .callIndirect(let dst, let callee, let args):
            return .callIndirect(dst: dst, callee: callee, args: args)
        case .lockMonitor(let syncObj):
            return .lockMonitor(syncObj: syncObj)
        case .unlockMonitor(let syncObj):
            return .unlockMonitor(syncObj: syncObj)
        case .pushRegion(let obj):
            return .pushRegion(obj: obj)
        case .popRegion:
            return .popRegion
        case .createInvocation(let dst, let funcID, let captures, let args):
            return .createInvocation(dst: dst, funcID: funcID, captures: captures, args: args)
        case .intrinsic(let dst, let op, let args):
            return .intrinsic(dst: dst, op: op, args: args)
        case .compileError(let msg):
            return .compileError(msg: msg)
        case .reflect(let dst, let method, let targetType, let args):
            return .reflect(dst: dst, method: method, targetType: targetType, args: args)
        case .reflectMethod(let dst, let target, let method, let args):
            return .reflectMethod(dst: dst, target: target, method: method, args: args)
        }
    }
}

// MARK: - Disassembler

extension BytecodeModule {
    public func disassemble() -> String {
        var lines: [String] = []
        lines.append("=== LILA Bytecode Module ===")
        if !constants.isEmpty {
            lines.append("-- Constants (\(constants.count)) --")
            for (idx, c) in constants.enumerated() {
                lines.append("  #\(idx): \(c.displayString)")
            }
        }
        for fn in functions {
            lines.append("")
            let entryTag = (mainFuncID == fn.id) ? " [entry]" : ""
            lines.append("fn#\(fn.id) \(fn.name) (params=\(fn.paramCount), captures=\(fn.captureCount), regs=\(fn.registerCount))\(entryTag):")
            for (pc, op) in fn.instructions.enumerated() {
                let pcStr = String(format: "%04d", pc)
                lines.append("  \(pcStr): \(op.format(in: self))")
            }
        }
        return lines.joined(separator: "\n")
    }
}

extension BytecodeOp {
    public func format(in module: BytecodeModule) -> String {
        func regs(_ rs: [IRReg]) -> String { rs.map { "r\($0)" }.joined(separator: ", ") }
        switch self {
        case .loadConst(let dst, let constIndex):
            let val = constIndex < module.constants.count ? module.constants[constIndex].displayString : "#\(constIndex)"
            return "LOAD_CONST r\(dst), \(val)"
        case .copy(let dst, let src):
            return "COPY r\(dst), r\(src)"
        case .unary(let dst, let op, let src):
            return "UNARY \(op == .negate ? "-" : "!") r\(dst), r\(src)"
        case .binary(let dst, let op, let lhs, let rhs):
            return "BINARY '\(op.symbol)' r\(dst), r\(lhs), r\(rhs)"
        case .numericConvert(let dst, let target, let src):
            return "CONVERT r\(dst), \(target.descriptionName), r\(src)"
        case .loadGlobal(let dst, let gid):
            return "LOAD_GLOBAL r\(dst), g#\(gid)"
        case .storeGlobal(let gid, let src):
            return "STORE_GLOBAL g#\(gid), r\(src)"
        case .takeGlobal(let dst, let gid, let name):
            return "TAKE_GLOBAL r\(dst), g#\(gid) '\(name)'"
        case .markGlobalMoved(let gid, let name):
            return "MARK_GLOBAL_MOVED g#\(gid) '\(name)'"
        case .allocCell(let dst, let initial):
            return "ALLOC_CELL r\(dst), r\(initial)"
        case .loadCell(let dst, let cell):
            return "LOAD_CELL r\(dst), r\(cell)"
        case .storeCell(let cell, let src, let dropOld):
            return "STORE_CELL r\(cell), r\(src)\(dropOld ? " [drop_old]" : "")"
        case .makeClosure(let dst, let funcID, let captures):
            return "MAKE_CLOSURE r\(dst), fn#\(funcID), [\(regs(captures))]"
        case .loadCapture(let dst, let index):
            return "LOAD_CAPTURE r\(dst), #\(index)"
        case .constructStruct(let dst, let typeID, let fields):
            return "CONSTRUCT_STRUCT r\(dst), struct#\(typeID), (\(regs(fields)))"
        case .constructObject(let dst, let typeID, let fields):
            return "CONSTRUCT_OBJECT r\(dst), obj#\(typeID), (\(regs(fields)))"
        case .constructSyncObject(let dst, let typeID, let fields):
            return "CONSTRUCT_SYNC r\(dst), sync#\(typeID), (\(regs(fields)))"
        case .constructIsolatedObject(let dst, let typeID, let fields):
            return "CONSTRUCT_ISOLATED r\(dst), iso#\(typeID), (\(regs(fields)))"
        case .constructUnion(let dst, let typeID, let variantIndex, let fields):
            return "CONSTRUCT_UNION r\(dst), union#\(typeID)#\(variantIndex), (\(regs(fields)))"
        case .constructBuffer(let dst, let elements, let capacity):
            return "CONSTRUCT_BUF r\(dst), cap=\(capacity), [\(regs(elements))]"
        case .getField(let dst, let target, let fieldIndex):
            return "GET_FIELD r\(dst), r\(target), #\(fieldIndex)"
        case .getUnionTag(let dst, let target):
            return "GET_UNION_TAG r\(dst), r\(target)"
        case .getUnionField(let dst, let target, let fieldIndex):
            return "GET_UNION_FIELD r\(dst), r\(target), #\(fieldIndex)"
        case .refLocal(let dst, let target):
            return "REF_LOCAL r\(dst), r\(target)"
        case .refGlobal(let dst, let gid):
            return "REF_GLOBAL r\(dst), g#\(gid)"
        case .refCell(let dst, let cell):
            return "REF_CELL r\(dst), r\(cell)"
        case .refPointer(let dst, let ptr):
            return "REF_PTR r\(dst), r\(ptr)"
        case .refField(let dst, let baseRef, let fieldIndex, let autoDeref):
            return "REF_FIELD r\(dst), r\(baseRef), #\(fieldIndex)\(autoDeref ? " [auto_deref]" : "")"
        case .loadRef(let dst, let ref):
            return "LOAD_REF r\(dst), r\(ref)"
        case .storeRef(let ref, let src, let dropOld):
            return "STORE_REF r\(ref), r\(src)\(dropOld ? " [drop_old]" : "")"
        case .swapRef(let dst, let ref, let src):
            return "SWAP_REF r\(dst), r\(ref), r\(src)"
        case .makeLocalPtrFromRef(let dst, let kind, let ref):
            return "MAKE_LOCAL_PTR r\(dst), (\(kind.modifierDescription)), r\(ref)"
        case .allocPointer(let dst, let kind, let src):
            return "ALLOC_PTR r\(dst), (\(kind.modifierDescription)), r\(src)"
        case .convertPointer(let dst, let kind, let src):
            return "CONVERT_PTR r\(dst), (\(kind.modifierDescription)), r\(src)"
        case .derefPointer(let dst, let ptr):
            return "DEREF_PTR r\(dst), r\(ptr)"
        case .initMoveFlag(let flag, let isMoved):
            return "INIT_MOVED r\(flag), \(isMoved)"
        case .markMoved(let flag):
            return "MARK_MOVED r\(flag)"
        case .markLive(let flag):
            return "MARK_LIVE r\(flag)"
        case .checkNotMoved(let flag, let name):
            return "CHECK_NOT_MOVED r\(flag), '\(name)'"
        case .dropValue(let src):
            return "DROP r\(src)"
        case .dropIfLive(let src, let flag):
            return "DROP_IF_LIVE r\(src), flag=r\(flag)"
        case .pushDropGuard(let reg):
            return "PUSH_DROP_GUARD r\(reg)"
        case .popDropGuard(let count):
            return "POP_DROP_GUARD #\(count)"
        case .callDirect(let dst, let funcID, let args):
            return "CALL r\(dst), fn#\(funcID)(\(regs(args)))"
        case .callIndirect(let dst, let callee, let args):
            return "CALL_INDIRECT r\(dst), r\(callee)(\(regs(args)))"
        case .lockMonitor(let syncObj):
            return "LOCK_MONITOR r\(syncObj)"
        case .unlockMonitor(let syncObj):
            return "UNLOCK_MONITOR r\(syncObj)"
        case .pushRegion(let obj):
            return "PUSH_REGION r\(obj)"
        case .popRegion:
            return "POP_REGION"
        case .createInvocation(let dst, let funcID, let captures, let args):
            return "CREATE_INV r\(dst), fn#\(funcID), caps=[\(regs(captures))], args=(\(regs(args)))"
        case .intrinsic(let dst, let op, let args):
            return "INTRINSIC r\(dst), \(op.rawValue)(\(regs(args)))"
        case .compileError(let msg):
            return "COMPILE_ERROR r\(msg)"
        case .reflect(let dst, let method, let targetType, let args):
            let tt = targetType.map { "<\($0.descriptionName)>" } ?? ""
            return "REFLECT r\(dst), \(method)\(tt)(\(regs(args)))"
        case .reflectMethod(let dst, let target, let method, let args):
            return "REFLECT_METHOD r\(dst), r\(target).\(method)(\(regs(args)))"
        case .jump(let pc):
            return "JMP -> \(String(format: "%04d", pc))"
        case .jumpIfFalse(let cond, let pc):
            return "JMP_IF_FALSE r\(cond) -> \(String(format: "%04d", pc))"
        case .switchTag(let tag, let cases, let defaultPC):
            let cStr = cases.map { "\($0.variantIndex)->\(String(format: "%04d", $0.pc))" }.joined(separator: ", ")
            return "SWITCH_TAG r\(tag) [\(cStr), default->\(String(format: "%04d", defaultPC))]"
        case .ret(let reg):
            if let reg { return "RET r\(reg)" }
            return "RET"
        case .unreachable:
            return "UNREACHABLE"
        }
    }
}
