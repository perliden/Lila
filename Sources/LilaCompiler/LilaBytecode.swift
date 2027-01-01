// LilaBytecode.swift
//
// In-memory register bytecode representation and 1:1 CFG-to-bytecode compiler
// for LILA's unified runtime and compile-time VM.

import Foundation

public struct BytecodeSwitchCase: Equatable, Sendable {
    public let variantIndex: Int
    public let pc: Int

    public init(variantIndex: Int, pc: Int) {
        self.variantIndex = variantIndex
        self.pc = pc
    }
}

public enum BytecodeOp: Equatable, Sendable {
    // Constants & Moves
    case loadConst(dst: IRReg, constIndex: Int)
    case copy(dst: IRReg, src: IRReg)

    // Arithmetic, Logic, Comparisons & Conversions
    case unary(dst: IRReg, op: IRUnaryOp, src: IRReg)
    case binary(dst: IRReg, op: IRBinaryOp, lhs: IRReg, rhs: IRReg)
    case numericConvert(dst: IRReg, target: IRType, src: IRReg)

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
    case makeLocalPtrFromRef(dst: IRReg, kind: IRPointerKind, ref: IRReg)

    // Pointers
    case allocPointer(dst: IRReg, kind: IRPointerKind, src: IRReg)
    case convertPointer(dst: IRReg, kind: IRPointerKind, src: IRReg)
    case derefPointer(dst: IRReg, ptr: IRReg)

    // Ownership & Deterministic Cleanup
    case initMoveFlag(flag: IRReg, isMoved: Bool)
    case markMoved(flag: IRReg)
    case markLive(flag: IRReg)
    case checkNotMoved(flag: IRReg, name: String)
    case dropValue(src: IRReg, drop: IRDropRecord)
    case dropIfLive(src: IRReg, flag: IRReg, drop: IRDropRecord)
    case pushDropGuard(reg: IRReg)
    case pushConditionalDropGuard(reg: IRReg, flag: IRReg)
    case popDropGuard(count: Int)
    case pushRegion(obj: IRReg)
    case popRegion

    // Calls, IO, Monitors & Intrinsics
    case callDirect(dst: IRReg, funcID: IRFuncID, args: [IRReg])
    case callIndirect(dst: IRReg, callee: IRReg, args: [IRReg])
    case lockMonitor(syncObj: IRReg)
    case unlockMonitor(syncObj: IRReg)
    case createInvocation(dst: IRReg, funcID: IRFuncID, captures: [IRReg], args: [IRReg])
    case intrinsic(dst: IRReg, op: IRIntrinsic, typeArgs: [IRTypeDescriptor], args: [IRReg])

    // Compile-Time Only
    case compileError(msg: IRReg)
    case reflect(dst: IRReg, method: String, targetType: IRTypeDescriptor?, args: [IRReg])
    case reflectMethod(dst: IRReg, target: IRReg, method: String, methodID: IRMethodID?, args: [IRReg])

    // Control Flow (absolute instruction PCs in BytecodeFunction.instructions)
    case jump(pc: Int)
    case jumpIfFalse(cond: IRReg, pc: Int)
    case switchTag(tag: IRReg, cases: [BytecodeSwitchCase], defaultPC: Int)
    case ret(reg: IRReg?)
    case unreachable
}

public struct BytecodeFunction: Equatable, Sendable {
    public let id: IRFuncID
    public let name: String
    public let displayName: String
    public let paramCount: Int
    public let params: [IRParam]
    public let paramTypes: [IRTypeDescriptor]
    public let captureCount: Int
    public let captures: [IRCaptureSignature]
    public let registerCount: Int
    /// Exact IR local types parallel to register indices (empty for legacy/synthetic fixtures).
    public let localTypes: [IRType]
    public let paramRegisters: [IRReg]
    public let returnType: IRTypeDescriptor
    public let returnIRType: IRType
    public let effects: IREffectSet
    public let annotations: IRAnnotations
    public let isSynchronizedMethod: Bool
    public let isIsolatedObjectMethod: Bool
    public let isComptimeOnly: Bool
    public let monitorUnwind: IRMonitorUnwindContract
    public let instructions: [BytecodeOp]

    public var isPure: Bool { effects.isPure }

    public init(
        id: IRFuncID,
        name: String,
        displayName: String,
        paramCount: Int,
        params: [IRParam],
        paramTypes: [IRTypeDescriptor],
        captureCount: Int,
        captures: [IRCaptureSignature] = [],
        registerCount: Int,
        localTypes: [IRType] = [],
        paramRegisters: [IRReg],
        returnType: IRTypeDescriptor,
        returnIRType: IRType,
        effects: IREffectSet,
        annotations: IRAnnotations,
        isSynchronizedMethod: Bool,
        isIsolatedObjectMethod: Bool = false,
        isComptimeOnly: Bool,
        monitorUnwind: IRMonitorUnwindContract = .none,
        instructions: [BytecodeOp]
    ) {
        self.id = id
        self.name = name
        self.displayName = displayName
        self.paramCount = paramCount
        self.params = params
        self.paramTypes = paramTypes
        self.captureCount = captureCount
        self.captures = captures
        self.registerCount = registerCount
        self.localTypes = localTypes
        self.paramRegisters = paramRegisters
        self.returnType = returnType
        self.returnIRType = returnIRType
        self.effects = effects
        self.annotations = annotations
        self.isSynchronizedMethod = isSynchronizedMethod
        self.isIsolatedObjectMethod = isIsolatedObjectMethod
        self.isComptimeOnly = isComptimeOnly
        self.monitorUnwind = monitorUnwind
        self.instructions = instructions
    }
}

/// Hashable cache key for bytecode constant interning.
/// Float constants are keyed by bit pattern so `-0.0` and `0.0` stay distinct,
/// while NaN payloads canonicalize to one key so repeated NaN constants are shared.
private enum BytecodeConstantKey: Hashable {
    case nonFloat(IRConst)
    case float32(UInt32)
    case float64(UInt64)

    init(_ constant: IRConst) {
        switch constant {
        case .int8, .int16, .int32, .int64,
             .uint8, .uint16, .uint32, .uint64,
             .string, .bool, .void, .uninitialized, .invocationInfo, .methodReference:
            self = .nonFloat(constant)
        case .float32(let value):
            self = .float32(value.isNaN ? Float.nan.bitPattern : value.bitPattern)
        case .float64(let value):
            self = .float64(value.isNaN ? Double.nan.bitPattern : value.bitPattern)
        }
    }
}

public struct BytecodeModule: Equatable, Sendable {
    public var layouts = IRLayoutTable()
    public var functions: [BytecodeFunction] = []
    public private(set) var constants: [IRConst] = []
    public var mainFuncID: IRFuncID? = nil
    /// Parser-derived source spans parallel to `functions[].instructions`.
    public var sourceSpansByFunction: [IRFuncID: [SourceSpan?]] = [:]

    // Intern cache derived from `constants`; must be updated only through `internConstant`
    // so it stays authoritative for subsequent incremental compilations.
    fileprivate var constantIndexMap: [BytecodeConstantKey: Int] = [:]

    /// Excludes the derived `constantIndexMap` so equality reflects module contents only.
    public static func == (lhs: BytecodeModule, rhs: BytecodeModule) -> Bool {
        lhs.layouts == rhs.layouts
            && lhs.functions == rhs.functions
            && lhs.constants == rhs.constants
            && lhs.mainFuncID == rhs.mainFuncID
    }

    public var structs: [IRStructLayout] {
        get { layouts.structs }
        set { layouts.structs = newValue }
    }

    public var objects: [IRObjectLayout] {
        get { layouts.objects }
        set { layouts.objects = newValue }
    }

    public var unions: [IRUnionLayout] {
        get { layouts.unions }
        set { layouts.unions = newValue }
    }

    public var globals: [IRGlobal] {
        get { layouts.globals }
        set { layouts.globals = newValue }
    }

    public var globalInitOrder: [IRGlobalID] {
        get { layouts.globalInitOrder }
        set { layouts.globalInitOrder = newValue }
    }

    public var structIDByName: [String: IRTypeID] {
        get { layouts.structIDByName }
        set { layouts.structIDByName = newValue }
    }

    public var objectIDByName: [String: IRTypeID] {
        get { layouts.objectIDByName }
        set { layouts.objectIDByName = newValue }
    }

    public var unionIDByName: [String: IRTypeID] {
        get { layouts.unionIDByName }
        set { layouts.unionIDByName = newValue }
    }

    public var globalIDByName: [String: IRGlobalID] {
        get { layouts.globalIDByName }
        set { layouts.globalIDByName = newValue }
    }

    public init() {}

    /// Restores a persisted bytecode module (used by the cache DTO layer).
    init(
        layouts: IRLayoutTable,
        functions: [BytecodeFunction],
        constants: [IRConst],
        mainFuncID: IRFuncID?,
        sourceSpansByFunction: [IRFuncID: [SourceSpan?]]
    ) {
        self.layouts = layouts
        self.functions = functions
        self.constants = constants
        self.mainFuncID = mainFuncID
        self.sourceSpansByFunction = sourceSpansByFunction
        self.constantIndexMap = [:]
        for (idx, constant) in constants.enumerated() {
            let key = BytecodeConstantKey(constant)
            if constantIndexMap[key] == nil {
                constantIndexMap[key] = idx
            }
        }
    }

    public func typeNeedsDrop(_ lilaType: LilaType) -> Bool {
        layouts.typeNeedsDrop(lilaType)
    }

    public func typeNeedsDrop(_ irType: IRType) -> Bool {
        layouts.typeNeedsDrop(irType)
    }

    mutating func internConstant(_ constant: IRConst) -> Int {
        let key = BytecodeConstantKey(constant)
        if let idx = constantIndexMap[key] {
            return idx
        }
        let idx = constants.count
        constants.append(constant)
        constantIndexMap[key] = idx
        return idx
    }
}

public enum LilaBytecodeCompiler {
    /// Compiles an entire `IRModule` into a `BytecodeModule`, optionally
    /// reusing a cached artifact keyed by the compilation identity.
    public static func compile(_ irModule: IRModule, cacheKey: String? = nil) -> BytecodeModule {
        var cacheLookupKey: String? = nil
        if let cacheKey, !cacheKey.isEmpty, LilaCompilationCache.shared.isEnabled {
            let key = "bytecode|\(cacheKey)"
            if let cached = LilaCompilationCache.shared.lookupBytecodeModule(key: key) {
                return cached
            }
            cacheLookupKey = key
        }
        var bc = BytecodeModule()
        LilaPerformanceProfiler.shared.measure(.bytecodeCompile) {
            sync(from: irModule, into: &bc)
        }
        if let cacheLookupKey {
            LilaCompilationCache.shared.storeBytecodeModule(key: cacheLookupKey, module: bc)
        }
        return bc
    }

    /// Incrementally synchronizes layouts, globals, and any newly added functions from `irModule` into `bc`.
    public static func sync(from irModule: IRModule, into bc: inout BytecodeModule) {
        #if DEBUG
        do {
            if bc.functions.isEmpty && bc.layouts == IRLayoutTable() {
                try IRVerifier.verify(irModule, startingAtFunction: 0, checkValueRecursiveLayouts: false)
            } else {
                try IRVerifier.verifyIncremental(
                    irModule,
                    previousLayouts: bc.layouts,
                    previousFunctionCount: bc.functions.count,
                    checkValueRecursiveLayouts: false
                )
            }
        } catch {
            preconditionFailure("IR verification failed: \(error)")
        }
        #endif

        bc.layouts = irModule.layouts
        bc.mainFuncID = irModule.mainFuncID

        if bc.functions.count < irModule.functions.count {
            for fid in bc.functions.count..<irModule.functions.count {
                let compiled = compileFunction(
                    irModule.functions[fid],
                    sourceSpans: irModule.functionSourceSpans[fid],
                    into: &bc
                )
                bc.functions.append(compiled)
            }
        }
    }

    public static func compileFunction(
        _ irFunc: IRFunction,
        sourceSpans: IRFunctionSourceSpans? = nil,
        into bc: inout BytecodeModule
    ) -> BytecodeFunction {
        // 1. Compute block start PCs (first pass sizing)
        // `terminatorOpCount` must stay in lockstep with `emitTerminator` below.
        var blockStartPC = Array(repeating: 0, count: irFunc.blocks.count)
        var totalOps = 0
        for (bIdx, block) in irFunc.blocks.enumerated() {
            blockStartPC[bIdx] = totalOps
            totalOps += block.instructions.count
            totalOps += terminatorOpCount(block.terminator, nextBlockID: bIdx + 1)
        }

        // 2. Emit flat instructions with patched PCs
        var ops: [BytecodeOp] = []
        ops.reserveCapacity(totalOps)
        var flatSpans: [SourceSpan?] = []
        flatSpans.reserveCapacity(totalOps)

        for (bIdx, block) in irFunc.blocks.enumerated() {
            let blockSpans = sourceSpans?.instructionSpans.indices.contains(bIdx) == true
                ? sourceSpans?.instructionSpans[bIdx] ?? []
                : []
            for (instIdx, inst) in block.instructions.enumerated() {
                ops.append(lowerInst(inst, into: &bc))
                flatSpans.append(instIdx < blockSpans.count ? blockSpans[instIdx] : nil)
            }
            let beforeTerminator = ops.count
            emitTerminator(
                block.terminator,
                nextBlockID: bIdx + 1,
                blockStartPC: blockStartPC,
                into: &ops
            )
            let termSpan = sourceSpans?.terminatorSpans.indices.contains(bIdx) == true
                ? sourceSpans?.terminatorSpans[bIdx]
                : nil
            while flatSpans.count < ops.count {
                flatSpans.append(termSpan)
            }
            _ = beforeTerminator
        }
        bc.sourceSpansByFunction[irFunc.id] = flatSpans

        let paramRegisters = irFunc.paramRegs

        return BytecodeFunction(
            id: irFunc.id,
            name: irFunc.name,
            displayName: irFunc.displayName,
            paramCount: irFunc.params.count,
            params: irFunc.params,
            paramTypes: irFunc.params.map(\.type),
            captureCount: irFunc.captureCount,
            captures: irFunc.captures,
            registerCount: irFunc.locals.count,
            localTypes: irFunc.locals.map(\.type),
            paramRegisters: paramRegisters,
            returnType: irFunc.returnType,
            returnIRType: irFunc.returnIRType,
            effects: irFunc.effects,
            annotations: irFunc.annotations,
            isSynchronizedMethod: irFunc.isSynchronizedMethod,
            isIsolatedObjectMethod: irFunc.isIsolatedObjectMethod,
            isComptimeOnly: irFunc.isComptimeOnly,
            monitorUnwind: irFunc.monitorUnwind,
            instructions: ops
        )
    }

    /// Fallthrough jumps to the immediately following block (and the matching branch
    /// jump) are elided during emission.
    private static func terminatorOpCount(_ terminator: IRTerminator, nextBlockID: IRBlockID) -> Int {
        switch terminator {
        case .jump(let target):
            return target == nextBlockID ? 0 : 1
        case .branch(_, let thenBlock, _):
            return thenBlock == nextBlockID ? 1 : 2
        case .switchTag(_, _, _), .returnValue(_), .unreachable:
            return 1
        }
    }

    private static func emitTerminator(
        _ terminator: IRTerminator,
        nextBlockID: IRBlockID,
        blockStartPC: [Int],
        into ops: inout [BytecodeOp]
    ) {
        switch terminator {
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
            let patchedCases = cases.map { BytecodeSwitchCase(variantIndex: $0.variantIndex, pc: blockStartPC[$0.block]) }
            ops.append(.switchTag(tag: tag, cases: patchedCases, defaultPC: blockStartPC[defaultBlock]))
        case .returnValue(let reg):
            ops.append(.ret(reg: reg))
        case .unreachable:
            ops.append(.unreachable)
        }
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
        case .dropValue(let src, let drop):
            return .dropValue(src: src, drop: drop)
        case .dropIfLive(let src, let flag, let drop):
            return .dropIfLive(src: src, flag: flag, drop: drop)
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
            return .intrinsic(dst: dst, op: op, typeArgs: typeArgs, args: args)
        case .compileError(let msg):
            return .compileError(msg: msg)
        case .reflect(let dst, let method, let targetType, let args):
            return .reflect(dst: dst, method: method, targetType: targetType, args: args)
        case .reflectMethod(let dst, let target, let method, let methodID, let args):
            return .reflectMethod(dst: dst, target: target, method: method, methodID: methodID, args: args)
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
            let val = module.constants.indices.contains(constIndex)
                ? module.constants[constIndex].displayString
                : "#\(constIndex)"
            return "LOAD_CONST r\(dst), \(val)"
        case .copy(let dst, let src):
            return "COPY r\(dst), r\(src)"
        case .unary(let dst, let op, let src):
            let symbol: String
            switch op {
            case .negate: symbol = "-"
            case .not: symbol = "!"
            case .bitNot: symbol = "bitNot"
            }
            return "UNARY \(symbol) r\(dst), r\(src)"
        case .binary(let dst, let op, let lhs, let rhs):
            return "BINARY '\(op.symbol)' r\(dst), r\(lhs), r\(rhs)"
        case .numericConvert(let dst, let target, let src):
            return "CONVERT r\(dst), \(target.displayName), r\(src)"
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
        case .dropValue(let src, let drop):
            return "DROP r\(src) [\(drop.type.displayName), \(drop.destructor.abi.rawValue)]"
        case .dropIfLive(let src, let flag, let drop):
            return "DROP_IF_LIVE r\(src), flag=r\(flag) [\(drop.type.displayName), \(drop.destructor.abi.rawValue)]"
        case .pushDropGuard(let reg):
            return "PUSH_DROP_GUARD r\(reg)"
        case .pushConditionalDropGuard(let reg, let flag):
            return "PUSH_COND_DROP_GUARD r\(reg), flag=r\(flag)"
        case .popDropGuard(let count):
            return "POP_DROP_GUARD #\(count)"
        case .pushRegion(let obj):
            return "PUSH_REGION r\(obj)"
        case .popRegion:
            return "POP_REGION"
        case .callDirect(let dst, let funcID, let args):
            return "CALL r\(dst), fn#\(funcID)(\(regs(args)))"
        case .callIndirect(let dst, let callee, let args):
            return "CALL_INDIRECT r\(dst), r\(callee)(\(regs(args)))"
        case .lockMonitor(let syncObj):
            return "LOCK_MONITOR r\(syncObj)"
        case .unlockMonitor(let syncObj):
            return "UNLOCK_MONITOR r\(syncObj)"
        case .createInvocation(let dst, let funcID, let captures, let args):
            return "CREATE_INV r\(dst), fn#\(funcID), caps=[\(regs(captures))], args=(\(regs(args)))"
        case .intrinsic(let dst, let op, let typeArgs, let args):
            let typeSuffix = typeArgs.isEmpty ? "" : "<\(typeArgs.map(\.descriptionName).joined(separator: ", "))>"
            return "INTRINSIC r\(dst), \(op.rawValue)\(typeSuffix)(\(regs(args)))"
        case .compileError(let msg):
            return "COMPILE_ERROR r\(msg)"
        case .reflect(let dst, let method, let targetType, let args):
            let tt = targetType.map { "<\($0.descriptionName)>" } ?? ""
            return "REFLECT r\(dst), \(method)\(tt)(\(regs(args)))"
        case .reflectMethod(let dst, let target, let method, let methodID, let args):
            let idPart = methodID.map { "#\($0)" } ?? ""
            return "REFLECT_METHOD r\(dst), r\(target).\(method)\(idPart)(\(regs(args)))"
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
