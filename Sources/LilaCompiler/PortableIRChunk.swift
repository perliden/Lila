// PortableIRChunk.swift
//
// Symbolic, declaration-level relocatable IR chunks and an order-preserving
// linker. Chunks intentionally contain no module-local numeric IDs and no
// finalized ABI state: nominal types, functions, globals, and drop records are
// referenced by canonical names, and offsets/sizes/destructors/buffer layouts
// are recomputed when chunks are linked into a target module.

import Foundation

// MARK: - Symbolic Types & Signatures

public indirect enum PortableIRType: Equatable, Hashable, Sendable {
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
    case buffer(PortableIRType)
    case moveRoot(PortableIRType)
    case channelHandle(PortableIRType)
    case pipeControlHandle
    case pendingHandle
    case pointer(IRPointerKind, PortableIRType)
    case function(PortableIRFunctionSignature)
    case erasedClosure(PortableIRFunctionSignature)
    case invocation(PortableIRFunctionSignature)
    case threadHandle(PortableIRFunctionSignature)
    case reflectDescriptor(IRReflectType)
    case invocationInfo
    case ref(PortableIRType)
    case captureCell(PortableIRType)
}

public struct PortableIRCaptureSignature: Equatable, Hashable, Sendable {
    public let index: Int
    public let name: String
    public let type: PortableIRType
    public let isOwnedMove: Bool

    public init(index: Int, name: String, type: PortableIRType, isOwnedMove: Bool = false) {
        self.index = index
        self.name = name
        self.type = type
        self.isOwnedMove = isOwnedMove
    }
}

public struct PortableIRFunctionSignature: Equatable, Hashable, Sendable {
    public let params: [PortableIRType]
    public let returnType: PortableIRType
    public let effects: IREffectSet
    public let captures: [PortableIRCaptureSignature]

    public init(
        params: [PortableIRType],
        returnType: PortableIRType,
        effects: IREffectSet,
        captures: [PortableIRCaptureSignature]
    ) {
        self.params = params
        self.returnType = returnType
        self.effects = effects
        self.captures = captures
    }
}

public struct PortableIRParam: Equatable, Hashable, Sendable {
    public let name: String
    public let type: IRTypeDescriptor
    public let irType: PortableIRType
    public let isTake: Bool
    public let passMode: IRParamPassMode
    public let requiresReference: Bool

    public init(
        name: String,
        type: IRTypeDescriptor,
        irType: PortableIRType,
        isTake: Bool,
        passMode: IRParamPassMode,
        requiresReference: Bool
    ) {
        self.name = name
        self.type = type
        self.irType = irType
        self.isTake = isTake
        self.passMode = passMode
        self.requiresReference = requiresReference
    }
}

/// Finalized drop metadata is deliberately stripped from chunks: only the
/// symbolic value type is retained and the drop record is recomputed by the
/// linker after nominal layouts and ABI finalization.
public struct PortableIRDropRecord: Equatable, Hashable, Sendable {
    public let type: PortableIRType

    public init(type: PortableIRType) {
        self.type = type
    }
}

// MARK: - Symbolic Instructions

public enum PortableIRInst: Equatable, Sendable {
    case loadConst(dst: IRReg, value: IRConst)
    case copy(dst: IRReg, src: IRReg)

    case unary(dst: IRReg, op: IRUnaryOp, src: IRReg)
    case binary(dst: IRReg, op: IRBinaryOp, lhs: IRReg, rhs: IRReg)
    case numericConvert(dst: IRReg, target: PortableIRType, src: IRReg)

    case loadGlobal(dst: IRReg, global: String)
    case storeGlobal(global: String, src: IRReg)
    case takeGlobal(dst: IRReg, global: String, name: String)
    case markGlobalMoved(global: String, name: String)

    case allocCell(dst: IRReg, initial: IRReg)
    case loadCell(dst: IRReg, cell: IRReg)
    case storeCell(cell: IRReg, src: IRReg, dropOld: Bool)
    case makeClosure(dst: IRReg, function: String, captures: [IRReg])
    case loadCapture(dst: IRReg, index: Int)

    case constructStruct(dst: IRReg, type: String, fields: [IRReg])
    case constructObject(dst: IRReg, type: String, fields: [IRReg])
    case constructSyncObject(dst: IRReg, type: String, fields: [IRReg])
    case constructUnion(dst: IRReg, type: String, variantIndex: Int, fields: [IRReg])
    case constructBuffer(dst: IRReg, elements: [IRReg], capacity: Int)
    case getField(dst: IRReg, target: IRReg, fieldIndex: Int)
    case getUnionTag(dst: IRReg, target: IRReg)
    case getUnionField(dst: IRReg, target: IRReg, fieldIndex: Int)

    case refLocal(dst: IRReg, target: IRReg)
    case refGlobal(dst: IRReg, global: String)
    case refCell(dst: IRReg, cell: IRReg)
    case refPointer(dst: IRReg, ptr: IRReg)
    case refField(dst: IRReg, baseRef: IRReg, fieldIndex: Int, autoDerefPointer: Bool)
    case loadRef(dst: IRReg, ref: IRReg)
    case storeRef(ref: IRReg, src: IRReg, dropOld: Bool)
    case swapRef(dst: IRReg, ref: IRReg, src: IRReg)
    case makeLocalPtrFromRef(dst: IRReg, kind: IRPointerKind, ref: IRReg)

    case allocPointer(dst: IRReg, kind: IRPointerKind, src: IRReg)
    case convertPointer(dst: IRReg, kind: IRPointerKind, src: IRReg)
    case derefPointer(dst: IRReg, ptr: IRReg)

    case initMoveFlag(flag: IRReg, isMoved: Bool)
    case markMoved(flag: IRReg)
    case markLive(flag: IRReg)
    case checkNotMoved(flag: IRReg, name: String)
    case dropValue(src: IRReg, drop: PortableIRDropRecord)
    case dropIfLive(src: IRReg, flag: IRReg, drop: PortableIRDropRecord)
    case pushDropGuard(reg: IRReg)
    case pushConditionalDropGuard(reg: IRReg, flag: IRReg)
    case popDropGuard(count: Int)
    case pushRegion(obj: IRReg)
    case popRegion

    case callDirect(dst: IRReg, function: String, args: [IRReg])
    case callIndirect(dst: IRReg, callee: IRReg, args: [IRReg])
    case lockMonitor(syncObj: IRReg)
    case unlockMonitor(syncObj: IRReg)
    case createInvocation(dst: IRReg, function: String, captures: [IRReg], args: [IRReg])
    case intrinsic(dst: IRReg, op: IRIntrinsic, typeArgs: [IRTypeDescriptor], args: [IRReg])

    case compileError(msg: IRReg)
    case reflect(dst: IRReg, method: String, targetType: IRTypeDescriptor?, args: [IRReg])
    case reflectMethod(dst: IRReg, target: IRReg, method: String, methodID: IRMethodID?, args: [IRReg])
}

public struct PortableIRLocal: Equatable, Sendable {
    public let reg: IRReg
    public let name: String
    public let type: PortableIRType
    public let needsDrop: Bool
    public let isMoveFlag: Bool

    public init(reg: IRReg, name: String, type: PortableIRType, needsDrop: Bool, isMoveFlag: Bool) {
        self.reg = reg
        self.name = name
        self.type = type
        self.needsDrop = needsDrop
        self.isMoveFlag = isMoveFlag
    }
}

public struct PortableIRBasicBlock: Equatable, Sendable {
    public let id: IRBlockID
    public let label: String
    public let instructions: [PortableIRInst]
    public let terminator: IRTerminator
    public let trapUnwindMonitors: [IRReg]

    public init(
        id: IRBlockID,
        label: String,
        instructions: [PortableIRInst],
        terminator: IRTerminator,
        trapUnwindMonitors: [IRReg]
    ) {
        self.id = id
        self.label = label
        self.instructions = instructions
        self.terminator = terminator
        self.trapUnwindMonitors = trapUnwindMonitors
    }
}

// MARK: - Portable Layout Records (No Finalized ABI State)

public struct PortableIRStructField: Equatable, Sendable {
    public let name: String
    public let type: IRTypeDescriptor
    public let irType: PortableIRType

    public init(name: String, type: IRTypeDescriptor, irType: PortableIRType) {
        self.name = name
        self.type = type
        self.irType = irType
    }
}

public struct PortableIRCallableStructTarget: Equatable, Sendable {
    public let function: String
    public let takesSelf: Bool
    public let tier: CallableTier

    public init(function: String, takesSelf: Bool, tier: CallableTier = .call) {
        self.function = function
        self.takesSelf = takesSelf
        self.tier = tier
    }
}

public struct PortableIRStructLayout: Equatable, Sendable {
    public let name: String
    public let fields: [PortableIRStructField]
    public let deinitFunc: String?
    public let isTuple: Bool
    public let specialKind: IRStructSpecialKind?
    public let fieldRoles: IRStructFieldRoles
    public let callableTarget: PortableIRCallableStructTarget?

    public init(
        name: String,
        fields: [PortableIRStructField],
        deinitFunc: String?,
        isTuple: Bool,
        specialKind: IRStructSpecialKind?,
        fieldRoles: IRStructFieldRoles,
        callableTarget: PortableIRCallableStructTarget? = nil
    ) {
        self.name = name
        self.fields = fields
        self.deinitFunc = deinitFunc
        self.isTuple = isTuple
        self.specialKind = specialKind
        self.fieldRoles = fieldRoles
        self.callableTarget = callableTarget
    }
}

public struct PortableIRObjectField: Equatable, Sendable {
    public let name: String
    public let type: IRTypeDescriptor
    public let irType: PortableIRType
    public let isMutable: Bool
    public let visibility: IRVisibility
    public let defaultFunc: String?

    public init(
        name: String,
        type: IRTypeDescriptor,
        irType: PortableIRType,
        isMutable: Bool,
        visibility: IRVisibility,
        defaultFunc: String?
    ) {
        self.name = name
        self.type = type
        self.irType = irType
        self.isMutable = isMutable
        self.visibility = visibility
        self.defaultFunc = defaultFunc
    }
}

public struct PortableIRMethodEntry: Equatable, Sendable {
    public let name: String
    public let function: String
    public let isMutating: Bool
    public let visibility: IRVisibility
    public let params: [PortableIRParam]
    public let returnType: IRTypeDescriptor
    public let returnIRType: PortableIRType

    public init(
        name: String,
        function: String,
        isMutating: Bool,
        visibility: IRVisibility,
        params: [PortableIRParam],
        returnType: IRTypeDescriptor,
        returnIRType: PortableIRType
    ) {
        self.name = name
        self.function = function
        self.isMutating = isMutating
        self.visibility = visibility
        self.params = params
        self.returnType = returnType
        self.returnIRType = returnIRType
    }
}

public struct PortableIRObjectLayout: Equatable, Sendable {
    public let name: String
    public let isSynchronized: Bool
    public let isIsolated: Bool
    public let fields: [PortableIRObjectField]
    public let initFunc: String?
    public let initVisibility: IRVisibility
    public let initParams: [PortableIRParam]
    public let deinitFunc: String?
    public let methods: [PortableIRMethodEntry]
    public let specialKind: IRObjectSpecialKind?
    public let fieldRoles: IRObjectFieldRoles

    public init(
        name: String,
        isSynchronized: Bool,
        isIsolated: Bool,
        fields: [PortableIRObjectField],
        initFunc: String?,
        initVisibility: IRVisibility,
        initParams: [PortableIRParam],
        deinitFunc: String?,
        methods: [PortableIRMethodEntry],
        specialKind: IRObjectSpecialKind?,
        fieldRoles: IRObjectFieldRoles
    ) {
        self.name = name
        self.isSynchronized = isSynchronized
        self.isIsolated = isIsolated
        self.fields = fields
        self.initFunc = initFunc
        self.initVisibility = initVisibility
        self.initParams = initParams
        self.deinitFunc = deinitFunc
        self.methods = methods
        self.specialKind = specialKind
        self.fieldRoles = fieldRoles
    }
}

public struct PortableIRUnionVariant: Equatable, Sendable {
    public let name: String
    public let fields: [PortableIRStructField]

    public init(name: String, fields: [PortableIRStructField]) {
        self.name = name
        self.fields = fields
    }
}

public struct PortableIRUnionLayout: Equatable, Sendable {
    public let name: String
    public let variants: [PortableIRUnionVariant]
    public let methods: [PortableIRMethodEntry]
    public let deinitFunc: String?
    public let specialKind: IRUnionSpecialKind?
    public let variantRoles: IRUnionVariantRoles

    public init(
        name: String,
        variants: [PortableIRUnionVariant],
        methods: [PortableIRMethodEntry],
        deinitFunc: String?,
        specialKind: IRUnionSpecialKind?,
        variantRoles: IRUnionVariantRoles
    ) {
        self.name = name
        self.variants = variants
        self.methods = methods
        self.deinitFunc = deinitFunc
        self.specialKind = specialKind
        self.variantRoles = variantRoles
    }
}

public struct PortableIRGlobal: Equatable, Sendable {
    public let name: String
    public let type: IRTypeDescriptor
    public let irType: PortableIRType
    public let isMutable: Bool
    public let initFunc: String?
    public let initGroupGlobalName: String?

    public init(
        name: String,
        type: IRTypeDescriptor,
        irType: PortableIRType,
        isMutable: Bool,
        initFunc: String?,
        initGroupGlobalName: String?
    ) {
        self.name = name
        self.type = type
        self.irType = irType
        self.isMutable = isMutable
        self.initFunc = initFunc
        self.initGroupGlobalName = initGroupGlobalName
    }
}

// MARK: - Portable Function & Body Groups

public enum PortableIRFunctionOrigin: String, Equatable, Sendable {
    /// Registered during skeleton/populate phases (top-level functions, type
    /// methods/init/deinit/defaults, synthetic union drops).
    case registration
    /// Initializer stub allocated while lowering a top-level global init body.
    case globalInit
    /// Nested function/closure allocated while lowering an owning body.
    case nestedHelper
}

public struct PortableIRFunction: Equatable, Sendable {
    public let origin: PortableIRFunctionOrigin
    public let name: String
    public let displayName: String
    public let params: [PortableIRParam]
    public let returnType: IRTypeDescriptor
    public let returnIRType: PortableIRType
    public let effects: IREffectSet
    public let annotations: IRAnnotations
    public let captureCount: Int
    public let captures: [PortableIRCaptureSignature]
    public let isSynchronizedMethod: Bool
    public let isIsolatedObjectMethod: Bool
    public let isComptimeOnly: Bool
    public let paramRegs: [IRReg]
    public let locals: [PortableIRLocal]
    public let blocks: [PortableIRBasicBlock]
    public let monitorUnwind: IRMonitorUnwindContract
    public let sourceSpans: IRFunctionSourceSpans?

    public var hasBody: Bool { !blocks.isEmpty }
}

public enum PortableIRBodyGroupKind: Equatable, Hashable, Sendable {
    case function(String)
    case globalInit(String)
}

public struct PortableIRBodyGroup: Equatable, Sendable {
    public let kind: PortableIRBodyGroupKind
    /// Functions allocated while lowering this pending body, in allocation order.
    /// For `.globalInit`, the first entry is the initializer stub itself and the
    /// remainder are nested helpers. For `.function`, only nested helpers are listed.
    public let functionNames: [String]

    public init(kind: PortableIRBodyGroupKind, functionNames: [String]) {
        self.kind = kind
        self.functionNames = functionNames
    }
}

public struct PortableIRChunk: Equatable, Sendable {
    public let key: String
    public let declarationName: String
    public let declarationKind: String
    public let structs: [PortableIRStructLayout]
    public let unions: [PortableIRUnionLayout]
    public let objects: [PortableIRObjectLayout]
    public let globals: [PortableIRGlobal]
    public let globalInitOrder: [String]
    public let functions: [PortableIRFunction]
    public let bodyGroups: [PortableIRBodyGroup]

    public init(
        key: String,
        declarationName: String,
        declarationKind: String,
        structs: [PortableIRStructLayout],
        unions: [PortableIRUnionLayout],
        objects: [PortableIRObjectLayout],
        globals: [PortableIRGlobal],
        globalInitOrder: [String],
        functions: [PortableIRFunction],
        bodyGroups: [PortableIRBodyGroup]
    ) {
        self.key = key
        self.declarationName = declarationName
        self.declarationKind = declarationKind
        self.structs = structs
        self.unions = unions
        self.objects = objects
        self.globals = globals
        self.globalInitOrder = globalInitOrder
        self.functions = functions
        self.bodyGroups = bodyGroups
    }

    public func functionMap() throws -> [String: PortableIRFunction] {
        var map: [String: PortableIRFunction] = [:]
        for fn in functions {
            if map[fn.name] != nil {
                throw PortableIRChunkError.duplicateSymbol("function '\(fn.name)' in chunk '\(key)'")
            }
            map[fn.name] = fn
        }
        return map
    }

    public func bodyGroup(_ kind: PortableIRBodyGroupKind) -> PortableIRBodyGroup? {
        bodyGroups.first { $0.kind == kind }
    }
}

public enum PortableIRChunkError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidState(String)
    case missingType(String)
    case missingFunction(String)
    case missingGlobal(String)
    case missingBodyGroup(String)
    case missingBody(String)
    case duplicateSymbol(String)
    case ambiguousSymbol(String)
    case incompatibleSkeleton(String)

    public var description: String {
        switch self {
        case .invalidState(let message): return "portable IR chunk error: \(message)"
        case .missingType(let name): return "portable IR chunk: missing type '\(name)'"
        case .missingFunction(let name): return "portable IR chunk: missing function '\(name)'"
        case .missingGlobal(let name): return "portable IR chunk: missing global '\(name)'"
        case .missingBodyGroup(let name): return "portable IR chunk: missing body group '\(name)'"
        case .missingBody(let name): return "portable IR chunk: missing body for function '\(name)'"
        case .duplicateSymbol(let name): return "portable IR chunk: duplicate symbol '\(name)'"
        case .ambiguousSymbol(let name): return "portable IR chunk: ambiguous symbol '\(name)'"
        case .incompatibleSkeleton(let message): return "portable IR chunk: incompatible skeleton: \(message)"
        }
    }
}

// MARK: - Symbolization (IRModule -> PortableIRChunk)

struct PortableIRSymbolizationContext {
    let module: IRModule
    let functionNameByID: [IRFuncID: String]
    let globalNameByID: [IRGlobalID: String]

    init(module: IRModule) throws {
        self.module = module
        var fnNames: [IRFuncID: String] = [:]
        for fn in module.functions {
            fnNames[fn.id] = fn.name
        }
        var gNames: [IRGlobalID: String] = [:]
        for g in module.globals {
            gNames[g.id] = g.name
        }
        self.functionNameByID = fnNames
        self.globalNameByID = gNames
    }

    func functionName(_ id: IRFuncID) throws -> String {
        guard let name = functionNameByID[id] else {
            throw PortableIRChunkError.invalidState("unknown function id \(id) during chunk capture")
        }
        return name
    }

    func optionalFunctionName(_ id: IRFuncID?) throws -> String? {
        guard let id else { return nil }
        return try functionName(id)
    }

    func globalName(_ id: IRGlobalID) throws -> String {
        guard let name = globalNameByID[id] else {
            throw PortableIRChunkError.invalidState("unknown global id \(id) during chunk capture")
        }
        return name
    }

    func optionalGlobalName(_ id: IRGlobalID?) throws -> String? {
        guard let id else { return nil }
        return try globalName(id)
    }

    func structName(_ id: IRTypeID) throws -> String {
        guard module.structs.indices.contains(id) else {
            throw PortableIRChunkError.missingType("struct#\(id)")
        }
        return module.structs[id].name
    }

    func objectName(_ id: IRTypeID) throws -> String {
        guard module.objects.indices.contains(id) else {
            throw PortableIRChunkError.missingType("object#\(id)")
        }
        return module.objects[id].name
    }

    func unionName(_ id: IRTypeID) throws -> String {
        guard module.unions.indices.contains(id) else {
            throw PortableIRChunkError.missingType("union#\(id)")
        }
        return module.unions[id].name
    }

    func symbolizeType(_ type: IRType) throws -> PortableIRType {
        switch type {
        case .int8: return .int8
        case .int16: return .int16
        case .int32: return .int32
        case .int64: return .int64
        case .uint8: return .uint8
        case .uint16: return .uint16
        case .uint32: return .uint32
        case .uint64: return .uint64
        case .float32: return .float32
        case .float64: return .float64
        case .string: return .string
        case .bool: return .bool
        case .void: return .void
        case .structType(let sid): return .structType(try structName(sid))
        case .objectType(let oid): return .objectType(try objectName(oid))
        case .syncObjectType(let oid): return .syncObjectType(try objectName(oid))
        case .unionType(let uid): return .unionType(try unionName(uid))
        case .buffer(let elem): return .buffer(try symbolizeType(elem))
        case .moveRoot(let elem): return .moveRoot(try symbolizeType(elem))
        case .channelHandle(let elem): return .channelHandle(try symbolizeType(elem))
        case .pipeControlHandle: return .pipeControlHandle
        case .pendingHandle: return .pendingHandle
        case .pointer(let kind, let pointee): return .pointer(kind, try symbolizeType(pointee))
        case .function(let sig): return .function(try symbolizeSignature(sig))
        case .erasedClosure(let sig): return .erasedClosure(try symbolizeSignature(sig))
        case .invocation(let sig): return .invocation(try symbolizeSignature(sig))
        case .threadHandle(let sig): return .threadHandle(try symbolizeSignature(sig))
        case .reflectDescriptor(let r): return .reflectDescriptor(r)
        case .invocationInfo: return .invocationInfo
        case .ref(let inner): return .ref(try symbolizeType(inner))
        case .captureCell(let inner): return .captureCell(try symbolizeType(inner))
        }
    }

    func symbolizeSignature(_ sig: IRFunctionSignature) throws -> PortableIRFunctionSignature {
        PortableIRFunctionSignature(
            params: try sig.params.map { try symbolizeType($0) },
            returnType: try symbolizeType(sig.returnType),
            effects: sig.effects,
            captures: try sig.captures.map {
                PortableIRCaptureSignature(
                    index: $0.index,
                    name: $0.name,
                    type: try symbolizeType($0.type),
                    isOwnedMove: $0.isOwnedMove
                )
            }
        )
    }

    func symbolizeParam(_ param: IRParam) throws -> PortableIRParam {
        PortableIRParam(
            name: param.name,
            type: param.type,
            irType: try symbolizeType(param.irType),
            isTake: param.isTake,
            passMode: param.passMode,
            requiresReference: param.requiresReference
        )
    }

    func symbolizeInst(_ inst: IRInst) throws -> PortableIRInst {
        switch inst {
        case .loadConst(let dst, let value):
            return .loadConst(dst: dst, value: value)
        case .copy(let dst, let src):
            return .copy(dst: dst, src: src)
        case .unary(let dst, let op, let src):
            return .unary(dst: dst, op: op, src: src)
        case .binary(let dst, let op, let lhs, let rhs):
            return .binary(dst: dst, op: op, lhs: lhs, rhs: rhs)
        case .numericConvert(let dst, let target, let src):
            return .numericConvert(dst: dst, target: try symbolizeType(target), src: src)
        case .loadGlobal(let dst, let gid):
            return .loadGlobal(dst: dst, global: try globalName(gid))
        case .storeGlobal(let gid, let src):
            return .storeGlobal(global: try globalName(gid), src: src)
        case .takeGlobal(let dst, let gid, let name):
            return .takeGlobal(dst: dst, global: try globalName(gid), name: name)
        case .markGlobalMoved(let gid, let name):
            return .markGlobalMoved(global: try globalName(gid), name: name)
        case .allocCell(let dst, let initial):
            return .allocCell(dst: dst, initial: initial)
        case .loadCell(let dst, let cell):
            return .loadCell(dst: dst, cell: cell)
        case .storeCell(let cell, let src, let dropOld):
            return .storeCell(cell: cell, src: src, dropOld: dropOld)
        case .makeClosure(let dst, let fid, let captures):
            return .makeClosure(dst: dst, function: try functionName(fid), captures: captures)
        case .loadCapture(let dst, let index):
            return .loadCapture(dst: dst, index: index)
        case .constructStruct(let dst, let tid, let fields):
            return .constructStruct(dst: dst, type: try structName(tid), fields: fields)
        case .constructObject(let dst, let tid, let fields):
            return .constructObject(dst: dst, type: try objectName(tid), fields: fields)
        case .constructSyncObject(let dst, let tid, let fields):
            return .constructSyncObject(dst: dst, type: try objectName(tid), fields: fields)
        case .constructUnion(let dst, let tid, let variantIndex, let fields):
            return .constructUnion(dst: dst, type: try unionName(tid), variantIndex: variantIndex, fields: fields)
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
        case .refGlobal(let dst, let gid):
            return .refGlobal(dst: dst, global: try globalName(gid))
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
            return .dropValue(src: src, drop: try symbolizeDrop(drop))
        case .dropIfLive(let src, let flag, let drop):
            return .dropIfLive(src: src, flag: flag, drop: try symbolizeDrop(drop))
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
        case .callDirect(let dst, let fid, let args):
            return .callDirect(dst: dst, function: try functionName(fid), args: args)
        case .callIndirect(let dst, let callee, let args):
            return .callIndirect(dst: dst, callee: callee, args: args)
        case .lockMonitor(let syncObj):
            return .lockMonitor(syncObj: syncObj)
        case .unlockMonitor(let syncObj):
            return .unlockMonitor(syncObj: syncObj)
        case .createInvocation(let dst, let fid, let captures, let args):
            return .createInvocation(dst: dst, function: try functionName(fid), captures: captures, args: args)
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

    func symbolizeDrop(_ drop: IRDropRecord) throws -> PortableIRDropRecord {
        PortableIRDropRecord(type: try symbolizeType(drop.type))
    }

    func symbolizeFunction(_ fn: IRFunction, origin: PortableIRFunctionOrigin, sourceSpans: IRFunctionSourceSpans?) throws -> PortableIRFunction {
        PortableIRFunction(
            origin: origin,
            name: fn.name,
            displayName: fn.displayName,
            params: try fn.params.map { try symbolizeParam($0) },
            returnType: fn.returnType,
            returnIRType: try symbolizeType(fn.returnIRType),
            effects: fn.effects,
            annotations: fn.annotations,
            captureCount: fn.captureCount,
            captures: try fn.captures.map {
                PortableIRCaptureSignature(
                    index: $0.index,
                    name: $0.name,
                    type: try symbolizeType($0.type),
                    isOwnedMove: $0.isOwnedMove
                )
            },
            isSynchronizedMethod: fn.isSynchronizedMethod,
            isIsolatedObjectMethod: fn.isIsolatedObjectMethod,
            isComptimeOnly: fn.isComptimeOnly,
            paramRegs: fn.paramRegs,
            locals: try fn.locals.map {
                PortableIRLocal(
                    reg: $0.reg,
                    name: $0.name,
                    type: try symbolizeType($0.type),
                    needsDrop: $0.needsDrop,
                    isMoveFlag: $0.isMoveFlag
                )
            },
            blocks: try fn.blocks.map { block in
                PortableIRBasicBlock(
                    id: block.id,
                    label: block.label,
                    instructions: try block.instructions.map { try symbolizeInst($0) },
                    terminator: block.terminator,
                    trapUnwindMonitors: block.trapUnwindMonitors
                )
            },
            monitorUnwind: fn.monitorUnwind,
            sourceSpans: sourceSpans
        )
    }

    func symbolizeStructField(_ field: IRStructFieldLayout) throws -> PortableIRStructField {
        PortableIRStructField(
            name: field.name,
            type: field.type,
            irType: try symbolizeType(field.irType)
        )
    }

    func symbolizeStruct(_ layout: IRStructLayout) throws -> PortableIRStructLayout {
        let portableCallable: PortableIRCallableStructTarget?
        if let target = layout.callableTarget {
            portableCallable = PortableIRCallableStructTarget(
                function: try functionName(target.funcID),
                takesSelf: target.takesSelf,
                tier: target.tier
            )
        } else {
            portableCallable = nil
        }
        return PortableIRStructLayout(
            name: layout.name,
            fields: try layout.fields.map { try symbolizeStructField($0) },
            deinitFunc: try optionalFunctionName(layout.deinitFunc),
            isTuple: layout.isTuple,
            specialKind: layout.specialKind,
            fieldRoles: layout.fieldRoles,
            callableTarget: portableCallable
        )
    }

    func symbolizeMethod(_ method: IRMethodEntry) throws -> PortableIRMethodEntry {
        PortableIRMethodEntry(
            name: method.name,
            function: try functionName(method.funcID),
            isMutating: method.isMutating,
            visibility: method.visibility,
            params: try method.params.map { try symbolizeParam($0) },
            returnType: method.returnType,
            returnIRType: try symbolizeType(method.returnIRType)
        )
    }

    func symbolizeObject(_ layout: IRObjectLayout) throws -> PortableIRObjectLayout {
        PortableIRObjectLayout(
            name: layout.name,
            isSynchronized: layout.isSynchronized,
            isIsolated: layout.isIsolated,
            fields: try layout.fields.map {
                PortableIRObjectField(
                    name: $0.name,
                    type: $0.type,
                    irType: try symbolizeType($0.irType),
                    isMutable: $0.isMutable,
                    visibility: $0.visibility,
                    defaultFunc: try optionalFunctionName($0.defaultFunc)
                )
            },
            initFunc: try optionalFunctionName(layout.initFunc),
            initVisibility: layout.initVisibility,
            initParams: try layout.initParams.map { try symbolizeParam($0) },
            deinitFunc: try optionalFunctionName(layout.deinitFunc),
            methods: try layout.methods.map { try symbolizeMethod($0) },
            specialKind: layout.specialKind,
            fieldRoles: layout.fieldRoles
        )
    }

    func symbolizeUnion(_ layout: IRUnionLayout) throws -> PortableIRUnionLayout {
        PortableIRUnionLayout(
            name: layout.name,
            variants: try layout.variants.map { variant in
                PortableIRUnionVariant(
                    name: variant.name,
                    fields: try variant.fields.map { try symbolizeStructField($0) }
                )
            },
            methods: try layout.methods.map { try symbolizeMethod($0) },
            deinitFunc: try optionalFunctionName(layout.deinitFunc),
            specialKind: layout.specialKind,
            variantRoles: layout.variantRoles
        )
    }

    func symbolizeGlobal(_ global: IRGlobal) throws -> PortableIRGlobal {
        let groupGlobalName: String?
        if let groupID = global.initGroupID {
            groupGlobalName = try globalName(groupID)
        } else {
            groupGlobalName = nil
        }
        return PortableIRGlobal(
            name: global.name,
            type: global.type,
            irType: try symbolizeType(global.irType),
            isMutable: global.isMutable,
            initFunc: try optionalFunctionName(global.initFunc),
            initGroupGlobalName: groupGlobalName
        )
    }
}

extension PortableIRChunk {
    /// Captures a symbolic chunk from the final module state. The caller supplies
    /// the declaration unit's owned symbols in their original module order plus
    /// its body-group records; all numeric module IDs and finalized ABI state are
    /// stripped during symbolization.
    static func capture(
        key: String,
        declarationName: String,
        declarationKind: String,
        module: IRModule,
        structNames: [String],
        unionNames: [String],
        objectNames: [String],
        globalNames: [String],
        globalInitOrderNames: [String],
        functionNames: [String],
        bodyGroups: [PortableIRBodyGroup]
    ) throws -> PortableIRChunk {
        let context = try PortableIRSymbolizationContext(module: module)

        let structs: [PortableIRStructLayout] = try structNames.map { name in
            guard let id = module.structIDByName[name], module.structs.indices.contains(id) else {
                throw PortableIRChunkError.missingType(name)
            }
            return try context.symbolizeStruct(module.structs[id])
        }
        let unions: [PortableIRUnionLayout] = try unionNames.map { name in
            guard let id = module.unionIDByName[name], module.unions.indices.contains(id) else {
                throw PortableIRChunkError.missingType(name)
            }
            return try context.symbolizeUnion(module.unions[id])
        }
        let objects: [PortableIRObjectLayout] = try objectNames.map { name in
            guard let id = module.objectIDByName[name], module.objects.indices.contains(id) else {
                throw PortableIRChunkError.missingType(name)
            }
            return try context.symbolizeObject(module.objects[id])
        }
        let globals: [PortableIRGlobal] = try globalNames.map { name in
            guard let id = module.globalIDByName[name], module.globals.indices.contains(id) else {
                throw PortableIRChunkError.missingGlobal(name)
            }
            return try context.symbolizeGlobal(module.globals[id])
        }

        // Build name -> ID lookup, rejecting duplicate owned function names:
        // symbolic chunks can only reference functions deterministically by name.
        var funcIDByName: [String: IRFuncID] = [:]
        for (idx, fn) in module.functions.enumerated() {
            if funcIDByName[fn.name] != nil {
                // Duplicate names make name-based relocation ambiguous. Only
                // reject when this unit owns/needs that name.
                if functionNames.contains(fn.name) {
                    throw PortableIRChunkError.duplicateSymbol(fn.name)
                }
                continue
            }
            funcIDByName[fn.name] = idx
        }
        let referencedByLayout = layoutReferencedFunctionNames(
            structs: structs,
            unions: unions,
            objects: objects
        )
        let topLevelFunctionNames = Set(module.funcIDByName.keys)
        let ownedFunctionSet = Set(functionNames)
        guard ownedFunctionSet.count == functionNames.count else {
            throw PortableIRChunkError.duplicateSymbol("owned function list contains duplicates")
        }

        let functions: [PortableIRFunction] = try functionNames.map { name in
            guard let fid = funcIDByName[name], module.functions.indices.contains(fid) else {
                throw PortableIRChunkError.missingFunction(name)
            }
            let fn = module.functions[fid]
            let origin: PortableIRFunctionOrigin
            if referencedByLayout.contains(name) || topLevelFunctionNames.contains(name) {
                origin = .registration
            } else if globals.contains(where: { $0.initFunc == name }) {
                origin = .globalInit
            } else {
                origin = .nestedHelper
            }
            return try context.symbolizeFunction(
                fn,
                origin: origin,
                sourceSpans: module.functionSourceSpans[fid]
            )
        }

        // Every body group must reference names owned by this chunk.
        for group in bodyGroups {
            for fnName in group.functionNames where !ownedFunctionSet.contains(fnName) {
                throw PortableIRChunkError.missingFunction(fnName)
            }
        }

        return PortableIRChunk(
            key: key,
            declarationName: declarationName,
            declarationKind: declarationKind,
            structs: structs,
            unions: unions,
            objects: objects,
            globals: globals,
            globalInitOrder: globalInitOrderNames,
            functions: functions,
            bodyGroups: bodyGroups
        )
    }

    private static func layoutReferencedFunctionNames(
        structs: [PortableIRStructLayout],
        unions: [PortableIRUnionLayout],
        objects: [PortableIRObjectLayout]
    ) -> Set<String> {
        var names = Set<String>()
        for st in structs {
            if let name = st.deinitFunc { names.insert(name) }
        }
        for u in unions {
            if let name = u.deinitFunc { names.insert(name) }
            for m in u.methods { names.insert(m.function) }
        }
        for o in objects {
            if let name = o.initFunc { names.insert(name) }
            if let name = o.deinitFunc { names.insert(name) }
            for f in o.fields {
                if let name = f.defaultFunc { names.insert(name) }
            }
            for m in o.methods { names.insert(m.function) }
        }
        // Global initializer stubs are allocated during the body-fill phase,
        // not the skeleton registration phase, so they are classified from the
        // chunk globals' `initFunc` references instead.
        return names
    }
}

// MARK: - Resolution (PortableIRChunk -> IRModule)

struct PortableIRResolutionContext {
    let module: IRModule
    let functionIDs: [String: IRFuncID]

    init(module: IRModule, functionIDs: [String: IRFuncID]) {
        self.module = module
        self.functionIDs = functionIDs
    }

    init(module: IRModule) throws {
        self.module = module
        self.functionIDs = try PortableIRChunkLinker.uniqueFunctionNameMap(module)
    }

    func resolveType(_ type: PortableIRType) throws -> IRType {
        switch type {
        case .int8: return .int8
        case .int16: return .int16
        case .int32: return .int32
        case .int64: return .int64
        case .uint8: return .uint8
        case .uint16: return .uint16
        case .uint32: return .uint32
        case .uint64: return .uint64
        case .float32: return .float32
        case .float64: return .float64
        case .string: return .string
        case .bool: return .bool
        case .void: return .void
        case .structType(let name):
            guard let id = module.structIDByName[name] else {
                throw PortableIRChunkError.missingType(name)
            }
            return .structType(id)
        case .objectType(let name):
            guard let id = module.objectIDByName[name] else {
                throw PortableIRChunkError.missingType(name)
            }
            return .objectType(id)
        case .syncObjectType(let name):
            guard let id = module.objectIDByName[name] else {
                throw PortableIRChunkError.missingType(name)
            }
            return .syncObjectType(id)
        case .unionType(let name):
            guard let id = module.unionIDByName[name] else {
                throw PortableIRChunkError.missingType(name)
            }
            return .unionType(id)
        case .buffer(let elem): return .buffer(try resolveType(elem))
        case .moveRoot(let elem): return .moveRoot(try resolveType(elem))
        case .channelHandle(let elem): return .channelHandle(try resolveType(elem))
        case .pipeControlHandle: return .pipeControlHandle
        case .pendingHandle: return .pendingHandle
        case .pointer(let kind, let pointee): return .pointer(kind, try resolveType(pointee))
        case .function(let sig): return .function(try resolveSignature(sig))
        case .erasedClosure(let sig): return .erasedClosure(try resolveSignature(sig))
        case .invocation(let sig): return .invocation(try resolveSignature(sig))
        case .threadHandle(let sig): return .threadHandle(try resolveSignature(sig))
        case .reflectDescriptor(let r): return .reflectDescriptor(r)
        case .invocationInfo: return .invocationInfo
        case .ref(let inner): return .ref(try resolveType(inner))
        case .captureCell(let inner): return .captureCell(try resolveType(inner))
        }
    }

    func resolveSignature(_ sig: PortableIRFunctionSignature) throws -> IRFunctionSignature {
        IRFunctionSignature(
            params: try sig.params.map { try resolveType($0) },
            returnType: try resolveType(sig.returnType),
            effects: sig.effects,
            captures: try sig.captures.map {
                IRCaptureSignature(
                    index: $0.index,
                    name: $0.name,
                    type: try resolveType($0.type),
                    isOwnedMove: $0.isOwnedMove
                )
            }
        )
    }

    func resolveParam(_ param: PortableIRParam) throws -> IRParam {
        IRParam(
            name: param.name,
            type: param.type,
            irType: try resolveType(param.irType),
            isTake: param.isTake,
            passMode: param.passMode,
            requiresReference: param.requiresReference
        )
    }

    func resolveFunctionID(_ name: String) throws -> IRFuncID {
        guard let id = functionIDs[name] else {
            throw PortableIRChunkError.missingFunction(name)
        }
        return id
    }

    func resolveGlobalID(_ name: String) throws -> IRGlobalID {
        guard let id = module.globalIDByName[name] else {
            throw PortableIRChunkError.missingGlobal(name)
        }
        return id
    }

    func resolveDrop(_ drop: PortableIRDropRecord) throws -> IRDropRecord {
        let type = try resolveType(drop.type)
        return module.layouts.dropRecord(for: type)
    }

    func resolveInst(_ inst: PortableIRInst) throws -> IRInst {
        switch inst {
        case .loadConst(let dst, let value):
            return .loadConst(dst: dst, value: value)
        case .copy(let dst, let src):
            return .copy(dst: dst, src: src)
        case .unary(let dst, let op, let src):
            return .unary(dst: dst, op: op, src: src)
        case .binary(let dst, let op, let lhs, let rhs):
            return .binary(dst: dst, op: op, lhs: lhs, rhs: rhs)
        case .numericConvert(let dst, let target, let src):
            return .numericConvert(dst: dst, target: try resolveType(target), src: src)
        case .loadGlobal(let dst, let global):
            return .loadGlobal(dst: dst, globalID: try resolveGlobalID(global))
        case .storeGlobal(let global, let src):
            return .storeGlobal(globalID: try resolveGlobalID(global), src: src)
        case .takeGlobal(let dst, let global, let name):
            return .takeGlobal(dst: dst, globalID: try resolveGlobalID(global), name: name)
        case .markGlobalMoved(let global, let name):
            return .markGlobalMoved(globalID: try resolveGlobalID(global), name: name)
        case .allocCell(let dst, let initial):
            return .allocCell(dst: dst, initial: initial)
        case .loadCell(let dst, let cell):
            return .loadCell(dst: dst, cell: cell)
        case .storeCell(let cell, let src, let dropOld):
            return .storeCell(cell: cell, src: src, dropOld: dropOld)
        case .makeClosure(let dst, let function, let captures):
            return .makeClosure(dst: dst, funcID: try resolveFunctionID(function), captures: captures)
        case .loadCapture(let dst, let index):
            return .loadCapture(dst: dst, index: index)
        case .constructStruct(let dst, let type, let fields):
            guard let id = module.structIDByName[type] else {
                throw PortableIRChunkError.missingType(type)
            }
            return .constructStruct(dst: dst, typeID: id, fields: fields)
        case .constructObject(let dst, let type, let fields):
            guard let id = module.objectIDByName[type] else {
                throw PortableIRChunkError.missingType(type)
            }
            return .constructObject(dst: dst, typeID: id, fields: fields)
        case .constructSyncObject(let dst, let type, let fields):
            guard let id = module.objectIDByName[type] else {
                throw PortableIRChunkError.missingType(type)
            }
            return .constructSyncObject(dst: dst, typeID: id, fields: fields)
        case .constructUnion(let dst, let type, let variantIndex, let fields):
            guard let id = module.unionIDByName[type] else {
                throw PortableIRChunkError.missingType(type)
            }
            return .constructUnion(dst: dst, typeID: id, variantIndex: variantIndex, fields: fields)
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
            return .refGlobal(dst: dst, globalID: try resolveGlobalID(global))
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
            return .dropValue(src: src, drop: try resolveDrop(drop))
        case .dropIfLive(let src, let flag, let drop):
            return .dropIfLive(src: src, flag: flag, drop: try resolveDrop(drop))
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
            return .callDirect(dst: dst, funcID: try resolveFunctionID(function), args: args)
        case .callIndirect(let dst, let callee, let args):
            return .callIndirect(dst: dst, callee: callee, args: args)
        case .lockMonitor(let syncObj):
            return .lockMonitor(syncObj: syncObj)
        case .unlockMonitor(let syncObj):
            return .unlockMonitor(syncObj: syncObj)
        case .createInvocation(let dst, let function, let captures, let args):
            return .createInvocation(dst: dst, funcID: try resolveFunctionID(function), captures: captures, args: args)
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

    func resolveStub(_ fn: PortableIRFunction, id: IRFuncID) throws -> IRFunction {
        IRFunction(
            id: id,
            name: fn.name,
            displayName: fn.displayName,
            params: try fn.params.map { try resolveParam($0) },
            returnType: fn.returnType,
            returnIRType: try resolveType(fn.returnIRType),
            effects: fn.effects,
            annotations: fn.annotations,
            captureCount: fn.captureCount,
            captures: try fn.captures.map {
                IRCaptureSignature(
                    index: $0.index,
                    name: $0.name,
                    type: try resolveType($0.type),
                    isOwnedMove: $0.isOwnedMove
                )
            },
            isSynchronizedMethod: fn.isSynchronizedMethod,
            isIsolatedObjectMethod: fn.isIsolatedObjectMethod,
            isComptimeOnly: fn.isComptimeOnly,
            paramRegs: [],
            locals: [],
            blocks: [],
            monitorUnwind: IRMonitorUnwindContract.none
        )
    }

    func resolveBody(_ fn: PortableIRFunction, stub: IRFunction) throws -> IRFunction {
        let mappedLocals = try fn.locals.map {
            IRLocal(
                reg: $0.reg,
                name: $0.name,
                type: try resolveType($0.type),
                needsDrop: $0.needsDrop,
                isMoveFlag: $0.isMoveFlag
            )
        }
        let mappedBlocks = try fn.blocks.map { block in
            IRBasicBlock(
                id: block.id,
                label: block.label,
                instructions: try block.instructions.map { try resolveInst($0) },
                terminator: block.terminator,
                trapUnwindMonitors: block.trapUnwindMonitors
            )
        }
        return IRFunction(
            id: stub.id,
            name: stub.name,
            displayName: stub.displayName,
            params: stub.params,
            returnType: stub.returnType,
            returnIRType: stub.returnIRType,
            effects: stub.effects,
            annotations: stub.annotations,
            captureCount: stub.captureCount,
            captures: stub.captures,
            isSynchronizedMethod: stub.isSynchronizedMethod,
            isIsolatedObjectMethod: stub.isIsolatedObjectMethod,
            isComptimeOnly: stub.isComptimeOnly,
            paramRegs: fn.paramRegs,
            locals: mappedLocals,
            blocks: mappedBlocks,
            monitorUnwind: fn.monitorUnwind
        )
    }
}

// MARK: - Order-Preserving Chunk Linker

struct PortableIRChunkLinker {
    /// Builds a unique name -> function-ID map, rejecting duplicate names only
    /// when a caller asks for a specific ambiguous symbol.
    static func functionNameCandidates(_ module: IRModule) -> [String: [IRFuncID]] {
        var map: [String: [IRFuncID]] = [:]
        for (idx, fn) in module.functions.enumerated() {
            map[fn.name, default: []].append(idx)
        }
        return map
    }

    static func uniqueFunctionNameMap(_ module: IRModule) throws -> [String: IRFuncID] {
        var map: [String: IRFuncID] = [:]
        for (idx, fn) in module.functions.enumerated() {
            if map[fn.name] != nil {
                throw PortableIRChunkError.duplicateSymbol("function '\(fn.name)' in target module")
            }
            map[fn.name] = idx
        }
        return map
    }

    static func resolveFunctionID(named name: String, module: IRModule) throws -> IRFuncID {
        let candidates = functionNameCandidates(module)[name] ?? []
        guard let first = candidates.first else {
            throw PortableIRChunkError.missingFunction(name)
        }
        guard candidates.count == 1 else {
            throw PortableIRChunkError.ambiguousSymbol(name)
        }
        return first
    }

    /// Recomputes transitive `needsDrop` flags from nominal layout skeletons,
    /// mirroring `LilaIRLowerer.recomputeNeedsDrop()` so stripped chunks finalize
    /// to the same ABI as freshly lowered modules.
    static func recomputeNeedsDrop(in module: inout IRModule) {
        for i in module.structs.indices {
            module.structs[i].needsDrop = module.structs[i].deinitFunc != nil
        }
        for i in module.objects.indices {
            let o = module.objects[i]
            module.objects[i].needsDrop = !o.isSynchronized && (o.isIsolated || o.deinitFunc != nil)
        }
        for i in module.unions.indices {
            module.unions[i].needsDrop = false
        }
        var changed = true
        while changed {
            changed = false
            for i in module.structs.indices {
                let s = module.structs[i]
                let needs = s.deinitFunc != nil || s.fields.contains { module.typeNeedsDrop($0.irType) }
                if needs && !s.needsDrop {
                    module.structs[i].needsDrop = true
                    changed = true
                }
            }
            for i in module.objects.indices {
                let o = module.objects[i]
                if o.isSynchronized { continue }
                let needs = o.isIsolated || o.deinitFunc != nil || o.fields.contains { module.typeNeedsDrop($0.irType) }
                if needs && !o.needsDrop {
                    module.objects[i].needsDrop = true
                    changed = true
                }
            }
            for i in module.unions.indices {
                let u = module.unions[i]
                let needs = u.variants.contains { v in v.fields.contains { module.typeNeedsDrop($0.irType) } }
                if needs && !u.needsDrop {
                    module.unions[i].needsDrop = true
                    changed = true
                }
            }
        }
    }

    // MARK: Standalone Whole-Chunk Linking

    /// Links ordered chunks into `module`. All chunk skeletons/symbols are
    /// registered deterministically before any body is filled, so forward and
    /// mutual references resolve. Existing module symbols are reused by name
    /// instead of being duplicated. Finalized ABI state is recomputed here.
    static func link(
        chunks: [PortableIRChunk],
        into module: inout IRModule,
        mainFunctionName: String? = nil
    ) throws {
        guard !chunks.isEmpty else { return }
        var chunkFunctionMaps: [[String: PortableIRFunction]] = []
        for chunk in chunks {
            chunkFunctionMaps.append(try chunk.functionMap())
        }
        try validateChunkSet(chunks: chunks, functionMaps: chunkFunctionMaps)

        // 1. Register nominal type skeletons (per kind in chunk/declaration order).
        for chunk in chunks {
            for st in chunk.structs where module.structIDByName[st.name] == nil {
                let id = module.structs.count
                module.structs.append(IRStructLayout(id: id, name: st.name, fields: [], isTuple: st.isTuple))
                module.structIDByName[st.name] = id
            }
            for un in chunk.unions where module.unionIDByName[un.name] == nil {
                let id = module.unions.count
                module.unions.append(IRUnionLayout(id: id, name: un.name, variants: []))
                module.unionIDByName[un.name] = id
            }
            for obj in chunk.objects where module.objectIDByName[obj.name] == nil {
                let id = module.objects.count
                module.objects.append(IRObjectLayout(id: id, name: obj.name, isSynchronized: obj.isSynchronized, isIsolated: obj.isIsolated, fields: []))
                module.objectIDByName[obj.name] = id
            }
        }

        // Shared function map builder for skeleton-registration phases. Type
        // layout fields only need type IDs (already assigned) and function IDs
        // for referenced stubs; stubs are allocated in exact lowerer phase order.
        let functionMaps = chunkFunctionMaps
        var registeredFunctionIDs: [String: IRFuncID] = [:]
        for (idx, fn) in module.functions.enumerated() {
            // Preserve existing target functions by name; duplicate names are
            // resolved lazily and fail validation if referenced.
            if registeredFunctionIDs[fn.name] == nil {
                registeredFunctionIDs[fn.name] = idx
            }
        }

        func findChunkFunction(named name: String) throws -> PortableIRFunction {
            for map in functionMaps {
                if let fn = map[name] { return fn }
            }
            throw PortableIRChunkError.missingFunction(name)
        }

        func ensureFunctionStub(named name: String) throws -> IRFuncID {
            if let existing = registeredFunctionIDs[name] {
                return existing
            }
            let fn = try findChunkFunction(named: name)
            let id = module.functions.count
            let ctx = PortableIRResolutionContext(module: module, functionIDs: registeredFunctionIDs.merging([name: id]) { a, _ in a })
            let stub = try ctx.resolveStub(fn, id: id)
            module.functions.append(stub)
            registeredFunctionIDs[name] = id
            return id
        }

        // 2. Populate structs in global struct order (allocates deinit stubs first).
        for chunk in chunks {
            for st in chunk.structs {
                guard let sid = module.structIDByName[st.name], module.structs.indices.contains(sid) else {
                    throw PortableIRChunkError.missingType(st.name)
                }
                if !module.structs[sid].fields.isEmpty || module.structs[sid].deinitFunc != nil {
                    continue
                }
                let ctx = PortableIRResolutionContext(module: module, functionIDs: registeredFunctionIDs)
                let fields = try st.fields.map {
                    IRStructFieldLayout(name: $0.name, type: $0.type, irType: try ctx.resolveType($0.irType))
                }
                var deinitID: IRFuncID? = nil
                if let deinitName = st.deinitFunc {
                    deinitID = try ensureFunctionStub(named: deinitName)
                }
                var callableTarget: IRCallableStructTarget? = nil
                if let portableTarget = st.callableTarget {
                    let targetID = try ensureFunctionStub(named: portableTarget.function)
                    callableTarget = IRCallableStructTarget(funcID: targetID, takesSelf: portableTarget.takesSelf, tier: portableTarget.tier)
                }
                module.structs[sid] = IRStructLayout(
                    id: sid,
                    name: st.name,
                    fields: fields,
                    deinitFunc: deinitID,
                    isTuple: st.isTuple,
                    specialKind: st.specialKind,
                    fieldRoles: st.fieldRoles,
                    callableTarget: callableTarget
                )
            }
        }

        // 3. Populate unions in global union order (allocates union method stubs).
        for chunk in chunks {
            for un in chunk.unions {
                guard let uid = module.unionIDByName[un.name], module.unions.indices.contains(uid) else {
                    throw PortableIRChunkError.missingType(un.name)
                }
                if !module.unions[uid].variants.isEmpty || !module.unions[uid].methods.isEmpty || module.unions[uid].deinitFunc != nil {
                    continue
                }
                let ctx = PortableIRResolutionContext(module: module, functionIDs: registeredFunctionIDs)
                let variants = try un.variants.map { variant in
                    IRUnionVariantLayout(
                        name: variant.name,
                        fields: try variant.fields.map {
                            IRStructFieldLayout(name: $0.name, type: $0.type, irType: try ctx.resolveType($0.irType))
                        }
                    )
                }
                var methodEntries: [IRMethodEntry] = []
                for m in un.methods {
                    let fid = try ensureFunctionStub(named: m.function)
                    let resolvedParams = try m.params.map { try ctx.resolveParam($0) }
                    methodEntries.append(IRMethodEntry(
                        name: m.name,
                        funcID: fid,
                        isMutating: m.isMutating,
                        visibility: m.visibility,
                        params: resolvedParams,
                        returnType: m.returnType,
                        returnIRType: try ctx.resolveType(m.returnIRType)
                    ))
                }
                module.unions[uid] = IRUnionLayout(
                    id: uid,
                    name: un.name,
                    variants: variants,
                    needsDrop: false,
                    methods: methodEntries,
                    deinitFunc: nil,
                    specialKind: un.specialKind,
                    variantRoles: un.variantRoles
                )
            }
        }

        // 4. Populate objects in global object order (field defaults, init,
        // deinit, methods in the lowerer's exact allocation order).
        for chunk in chunks {
            for obj in chunk.objects {
                guard let oid = module.objectIDByName[obj.name], module.objects.indices.contains(oid) else {
                    throw PortableIRChunkError.missingType(obj.name)
                }
                let existing = module.objects[oid]
                if !existing.fields.isEmpty || existing.initFunc != nil || existing.deinitFunc != nil || !existing.methods.isEmpty {
                    continue
                }
                let ctx = PortableIRResolutionContext(module: module, functionIDs: registeredFunctionIDs)
                var fields: [IRObjectFieldLayout] = []
                for field in obj.fields {
                    var defaultID: IRFuncID? = nil
                    if let defaultName = field.defaultFunc {
                        defaultID = try ensureFunctionStub(named: defaultName)
                    }
                    fields.append(IRObjectFieldLayout(
                        name: field.name,
                        type: field.type,
                        irType: try ctx.resolveType(field.irType),
                        isMutable: field.isMutable,
                        visibility: field.visibility,
                        defaultFunc: defaultID
                    ))
                }
                var initID: IRFuncID? = nil
                if let initName = obj.initFunc {
                    initID = try ensureFunctionStub(named: initName)
                }
                let resolvedInitParams = try obj.initParams.map { try ctx.resolveParam($0) }
                var deinitID: IRFuncID? = nil
                if let deinitName = obj.deinitFunc {
                    deinitID = try ensureFunctionStub(named: deinitName)
                }
                var methods: [IRMethodEntry] = []
                for m in obj.methods {
                    let fid = try ensureFunctionStub(named: m.function)
                    let resolvedParams = try m.params.map { try ctx.resolveParam($0) }
                    methods.append(IRMethodEntry(
                        name: m.name,
                        funcID: fid,
                        isMutating: m.isMutating,
                        visibility: m.visibility,
                        params: resolvedParams,
                        returnType: m.returnType,
                        returnIRType: try ctx.resolveType(m.returnIRType)
                    ))
                }
                module.objects[oid] = IRObjectLayout(
                    id: oid,
                    name: obj.name,
                    isSynchronized: obj.isSynchronized,
                    isIsolated: obj.isIsolated,
                    fields: fields,
                    initFunc: initID,
                    initVisibility: obj.initVisibility,
                    initParams: resolvedInitParams,
                    deinitFunc: deinitID,
                    methods: methods,
                    specialKind: obj.specialKind,
                    fieldRoles: obj.fieldRoles
                )
            }
        }

        // 5. Register top-level functions and globals in chunk order.
        for chunk in chunks {
            if chunk.declarationKind == "func",
               let fn = chunk.functionMapIfSingle(name: chunk.declarationName),
               fn.origin == .registration {
                let fid = try ensureFunctionStub(named: fn.name)
                if module.funcIDByName[fn.name] == nil {
                    module.funcIDByName[fn.name] = fid
                }
            }
            for global in chunk.globals {
                if let existing = module.globalIDByName[global.name] {
                    if !module.globals.indices.contains(existing) {
                        throw PortableIRChunkError.missingGlobal(global.name)
                    }
                    continue
                }
                let ctx = PortableIRResolutionContext(module: module, functionIDs: registeredFunctionIDs)
                let gid = module.globals.count
                module.globals.append(IRGlobal(
                    id: gid,
                    name: global.name,
                    type: global.type,
                    irType: try ctx.resolveType(global.irType),
                    isMutable: global.isMutable,
                    initFunc: nil,
                    needsDrop: false,
                    destructor: .none,
                    hasMovedState: true
                ))
                module.globalIDByName[global.name] = gid
            }
            for globalName in chunk.globalInitOrder
                where module.globalIDByName[globalName] != nil {
                if let gid = module.globalIDByName[globalName],
                   !module.globalInitOrder.contains(gid) {
                    module.globalInitOrder.append(gid)
                }
            }
        }

        // 6. Synthesize union drop stubs in global union order after top-level
        // declarations, matching `synthesizeUnionDeinitFunctions()`.
        for chunk in chunks {
            for un in chunk.unions {
                guard let uid = module.unionIDByName[un.name] else {
                    throw PortableIRChunkError.missingType(un.name)
                }
                if let deinitName = un.deinitFunc, module.unions[uid].deinitFunc == nil {
                    let fid = try ensureFunctionStub(named: deinitName)
                    module.unions[uid].deinitFunc = fid
                }
            }
        }

        // 7. Recompute needsDrop and finalize ABI before resolving bodies.
        recomputeNeedsDrop(in: &module)
        try module.finalizeABI()

        let allFunctionIDMap = try uniqueFunctionNameMap(module)

        // Plan and fill body groups without partial mutation on failure.
        // We build a mutable ID map as we go, pre-validating each group.
        var currentIDMap = allFunctionIDMap

        func planAndAppendFunctions(_ names: [String], chunkMap: [String: PortableIRFunction], allowExisting: Bool) throws -> [IRFuncID] {
            var ids: [IRFuncID] = []
            var plannedMap = currentIDMap
            var nextID = module.functions.count
            var functionsToAppend: [(IRFuncID, PortableIRFunction)] = []
            for name in names {
                if let existing = plannedMap[name] {
                    if allowExisting {
                        ids.append(existing)
                        continue
                    }
                    throw PortableIRChunkError.duplicateSymbol(name)
                }
                guard let fn = chunkMap[name] else {
                    throw PortableIRChunkError.missingFunction(name)
                }
                guard fn.origin == .globalInit || fn.origin == .nestedHelper || fn.origin == .registration else {
                    throw PortableIRChunkError.invalidState("unexpected origin for appended function '\(name)'")
                }
                let id = nextID
                nextID += 1
                plannedMap[name] = id
                ids.append(id)
                functionsToAppend.append((id, fn))
            }
            // Resolve all stubs and bodies before mutating the target module.
            var resolved: [IRFunction] = []
            var resolvedSpans: [(IRFuncID, IRFunctionSourceSpans?)] = []
            for (id, fn) in functionsToAppend {
                let ctx = PortableIRResolutionContext(module: module, functionIDs: plannedMap)
                let stub = try ctx.resolveStub(fn, id: id)
                let body = fn.hasBody ? try ctx.resolveBody(fn, stub: stub) : stub
                resolved.append(body)
                resolvedSpans.append((id, fn.sourceSpans))
            }
            for fn in resolved {
                module.functions.append(fn)
            }
            for (id, spans) in resolvedSpans {
                if let spans {
                    module.functionSourceSpans[id] = spans
                }
            }
            currentIDMap = plannedMap
            return ids
        }

        func fillExistingBody(named name: String, chunkMap: [String: PortableIRFunction]) throws {
            guard let fn = chunkMap[name] else {
                throw PortableIRChunkError.missingFunction(name)
            }
            guard fn.hasBody else { return }
            let id = try resolveFunctionID(named: name, module: module)
            let ctx = PortableIRResolutionContext(module: module, functionIDs: currentIDMap)
            let existing = module.functions[id]
            let body = try ctx.resolveBody(fn, stub: existing)
            module.functions[id] = body
            if let spans = fn.sourceSpans {
                module.functionSourceSpans[id] = spans
            }
        }

        // 8. Synthetic union drop bodies are populated before pending bodies.
        for chunk in chunks {
            let chunkMap = try chunk.functionMap()
            for un in chunk.unions {
                guard let deinitName = un.deinitFunc else { continue }
                guard let fn = chunkMap[deinitName], fn.hasBody else { continue }
                try fillExistingBody(named: deinitName, chunkMap: chunkMap)
            }
        }

        func fillBodyGroup(parentName: String, chunk: PortableIRChunk, chunkMap: [String: PortableIRFunction]) throws {
            if let group = chunk.bodyGroup(.function(parentName)) {
                _ = try planAndAppendFunctions(group.functionNames, chunkMap: chunkMap, allowExisting: true)
            }
            try fillExistingBody(named: parentName, chunkMap: chunkMap)
        }

        // 9. Field default bodies in global object/field order.
        for chunk in chunks {
            let chunkMap = try chunk.functionMap()
            for obj in chunk.objects {
                for field in obj.fields {
                    guard let defaultName = field.defaultFunc else { continue }
                    try fillBodyGroup(parentName: defaultName, chunk: chunk, chunkMap: chunkMap)
                }
            }
        }

        // 10. Top-level global initializer groups in global order.
        for chunk in chunks {
            let chunkMap = try chunk.functionMap()
            for globalName in chunk.globalInitOrder {
                guard let gid = module.globalIDByName[globalName] else {
                    throw PortableIRChunkError.missingGlobal(globalName)
                }
                guard let group = chunk.bodyGroup(.globalInit(globalName)) else {
                    throw PortableIRChunkError.missingBodyGroup("globalInit(\(globalName))")
                }
                let ids = try planAndAppendFunctions(group.functionNames, chunkMap: chunkMap, allowExisting: true)
                guard let firstID = ids.first else {
                    throw PortableIRChunkError.missingBodyGroup("globalInit(\(globalName))")
                }
                module.globals[gid].initFunc = firstID
                if let globalRecord = chunk.globals.first(where: { $0.name == globalName }),
                   let groupName = globalRecord.initGroupGlobalName,
                   let groupGID = module.globalIDByName[groupName] {
                    module.globals[gid].initGroupID = groupGID
                }
            }
        }

        // 11. Pending function bodies in exact lowerer queue order:
        // struct deinit, union methods, object init/deinit/methods, top-level funcs.
        for chunk in chunks {
            let chunkMap = try chunk.functionMap()
            for st in chunk.structs {
                if let deinitName = st.deinitFunc {
                    try fillBodyGroup(parentName: deinitName, chunk: chunk, chunkMap: chunkMap)
                }
            }
            for un in chunk.unions {
                for m in un.methods {
                    try fillBodyGroup(parentName: m.function, chunk: chunk, chunkMap: chunkMap)
                }
            }
            for obj in chunk.objects {
                var ordered: [String] = []
                if let initName = obj.initFunc { ordered.append(initName) }
                if let deinitName = obj.deinitFunc { ordered.append(deinitName) }
                ordered.append(contentsOf: obj.methods.map(\.function))
                for fnName in ordered {
                    try fillBodyGroup(parentName: fnName, chunk: chunk, chunkMap: chunkMap)
                }
            }
            if chunk.declarationKind == "func" {
                let name = chunk.declarationName
                if let fn = chunkMap[name], fn.origin == .registration {
                    try fillBodyGroup(parentName: name, chunk: chunk, chunkMap: chunkMap)
                }
            }
        }

        // 12. Fill any remaining owned helper bodies not associated with a group
        // (only possible for chunks without explicit body groups).
        for (chunkIndex, chunk) in chunks.enumerated() {
            let chunkMap = chunkFunctionMaps[chunkIndex]
            for fn in chunk.functions where fn.hasBody {
                if let targetID = try? PortableIRChunkLinker.resolveFunctionID(named: fn.name, module: module),
                   module.functions[targetID].blocks.isEmpty {
                    try fillExistingBody(named: fn.name, chunkMap: chunkMap)
                }
            }
        }

        try module.finalizeABI()
        if let mainFunctionName {
            module.mainFuncID = try resolveFunctionID(named: mainFunctionName, module: module)
        }
    }

    private static func validateChunkSet(
        chunks: [PortableIRChunk],
        functionMaps: [[String: PortableIRFunction]]
    ) throws {
        var seenFunctions = Set<String>()
        for (idx, chunk) in chunks.enumerated() {
            let map = functionMaps[idx]
            for fn in chunk.functions {
                if !seenFunctions.insert(fn.name).inserted {
                    throw PortableIRChunkError.duplicateSymbol("function '\(fn.name)' across chunks")
                }
            }
            for group in chunk.bodyGroups {
                for name in group.functionNames where map[name] == nil {
                    throw PortableIRChunkError.missingFunction(name)
                }
            }
        }
    }
}

private extension PortableIRChunk {
    func functionMapIfSingle(name: String) -> PortableIRFunction? {
        functions.first { $0.name == name }
    }
}
