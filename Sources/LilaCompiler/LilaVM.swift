// LilaVM.swift
//
// Unified register-based virtual machine executing LilaBytecode in both:
// - `.runtime` mode (async, IO, pointers, LiThreads, synchronized objects)
// - `.comptime` mode (synchronous, step/depth budgeted, reflect.*, compileError, lazy globals)

import Foundation

public final class LilaVMReplState: @unchecked Sendable {
    public let lowerer: LilaIRLowerer
    public var bytecode: BytecodeModule
    public let globals: VMGlobalStorage

    public struct Snapshot {
        let lowererSnap: LilaIRLowerer.Snapshot
        let bytecode: BytecodeModule
        let globalValues: (values: [VMValue?], moved: [Bool])
    }

    public init() {
        self.lowerer = LilaIRLowerer()
        self.bytecode = BytecodeModule()
        self.globals = VMGlobalStorage()
    }

    public func snapshot() -> Snapshot {
        Snapshot(
            lowererSnap: lowerer.snapshot(),
            bytecode: bytecode,
            globalValues: globals.snapshot()
        )
    }

    public func restore(_ snap: Snapshot) {
        lowerer.restore(snap.lowererSnap)
        bytecode = snap.bytecode
        globals.restore(snap.globalValues)
    }
}

// MARK: - Comptime Host Bridge

public protocol ComptimeVMHostProtocol: AnyObject, Sendable {
    func evaluateReflect(method: String, targetType: LilaType?, args: [VMValue], module: BytecodeModule) throws -> VMValue
    func evaluateReflectMethod(target: VMValue, method: String, args: [VMValue], module: BytecodeModule) throws -> VMValue
}

// MARK: - Compile-Time Reflection Descriptors

public struct VMReflectFieldInfo: Equatable, Sendable {
    public let name: String
    public let typeName: String
    public let fieldType: LilaType
    public let isMutable: Bool
    public let isPublic: Bool
    public let isIsolated: Bool

    public init(name: String, typeName: String, fieldType: LilaType, isMutable: Bool, isPublic: Bool, isIsolated: Bool) {
        self.name = name
        self.typeName = typeName
        self.fieldType = fieldType
        self.isMutable = isMutable
        self.isPublic = isPublic
        self.isIsolated = isIsolated
    }
}

public struct VMReflectVariantInfo: Equatable, Sendable {
    public let name: String
    public let fields: [(name: String, typeName: String, type: LilaType)]

    public init(name: String, fields: [(name: String, typeName: String, type: LilaType)]) {
        self.name = name
        self.fields = fields
    }

    public static func == (lhs: VMReflectVariantInfo, rhs: VMReflectVariantInfo) -> Bool {
        lhs.name == rhs.name &&
        lhs.fields.count == rhs.fields.count &&
        zip(lhs.fields, rhs.fields).allSatisfy { $0.0.name == $0.1.name && $0.0.typeName == $0.1.typeName && $0.0.type == $0.1.type }
    }
}

public struct VMReflectParamInfo: Equatable, Sendable {
    public let name: String
    public let typeName: String
    public let paramType: LilaType
    public let access: String
    public let isMutable: Bool
    public let isTransferred: Bool

    public init(name: String, typeName: String, paramType: LilaType, access: String, isMutable: Bool, isTransferred: Bool) {
        self.name = name
        self.typeName = typeName
        self.paramType = paramType
        self.access = access
        self.isMutable = isMutable
        self.isTransferred = isTransferred
    }
}

// MARK: - Runtime & VM Boxes

public final class VMHeapBox: @unchecked Sendable {
    public var value: VMValue
    public var isCleanedUp: Bool = false

    public init(_ value: VMValue) {
        self.value = value
    }
}

public final class VMRegionSlotRef: @unchecked Sendable {
    public weak var region: VMRegionHeap?
    public let slotID: Int
    public var value: VMValue
    public var isAlive: Bool = true

    public init(region: VMRegionHeap, slotID: Int, value: VMValue) {
        self.region = region
        self.slotID = slotID
        self.value = value
    }
}

public final class VMRegionHeap: @unchecked Sendable {
    private var slots: [VMRegionSlotRef] = []
    private var nextSlotID: Int = 0
    public var allocsSinceGC: Int = 0
    public var isDisposed: Bool = false
    public static let gcThreshold: Int = 256

    public init() {}

    public var liveSlotCount: Int { slots.count }

    public func alloc(_ value: VMValue) -> VMRegionSlotRef {
        let slot = VMRegionSlotRef(region: self, slotID: nextSlotID, value: value)
        nextSlotID += 1
        slots.append(slot)
        allocsSinceGC += 1
        return slot
    }

    public func dispose() {
        guard !isDisposed else { return }
        isDisposed = true
        for slot in slots {
            slot.isAlive = false
            slot.value = .void
        }
        slots.removeAll()
    }

    public func sweep(keeping visited: Set<ObjectIdentifier>) {
        guard !isDisposed else { return }
        var surviving: [VMRegionSlotRef] = []
        surviving.reserveCapacity(slots.count)
        for slot in slots {
            if visited.contains(ObjectIdentifier(slot)) {
                surviving.append(slot)
            } else {
                slot.isAlive = false
                slot.value = .void
            }
        }
        slots = surviving
        allocsSinceGC = 0
    }
}

public final class VMCaptureCell: @unchecked Sendable {
    public var value: VMValue

    public init(_ value: VMValue) {
        self.value = value
    }
}

public final class VMSynchronizedBox: @unchecked Sendable {
    public let monitor = LilaReentrantMonitor()
    private let fieldsLock = NSLock()
    private var fields: [VMValue]

    public init(fields: [VMValue]) {
        self.fields = fields
    }

    public func getField(_ index: Int) -> VMValue {
        fieldsLock.lock()
        defer { fieldsLock.unlock() }
        return fields[index]
    }

    public func setField(_ index: Int, value: VMValue) {
        fieldsLock.lock()
        fields[index] = value
        fieldsLock.unlock()
    }
}

public final class VMInvocationBox: @unchecked Sendable {
    public let funcID: IRFuncID
    public let captures: [VMCaptureCell]
    public let args: [VMValue]
    public let returnType: LilaType
    public let effects: LilaEffectSet
    public let isPure: Bool
    private let lock = NSLock()
    private var consumed: Bool = false

    public init(
        funcID: IRFuncID,
        captures: [VMCaptureCell],
        args: [VMValue],
        returnType: LilaType,
        effects: LilaEffectSet,
        isPure: Bool
    ) {
        self.funcID = funcID
        self.captures = captures
        self.args = args
        self.returnType = returnType
        self.effects = effects
        self.isPure = isPure
    }

    public func consume() -> (funcID: IRFuncID, captures: [VMCaptureCell], args: [VMValue])? {
        lock.lock()
        defer { lock.unlock() }
        guard !consumed else { return nil }
        consumed = true
        return (funcID, captures, args)
    }

    public func takeUnconsumedArgsForCleanup() -> [VMValue]? {
        lock.lock()
        defer { lock.unlock() }
        guard !consumed else { return nil }
        consumed = true
        return args
    }
}

public final class VMThreadHandleBox: @unchecked Sendable {
    public enum JoinAction {
        case immediate(VMValue)
        case awaitTask(Task<VMValue, Error>)
    }

    private enum State {
        case running
        case joining
        case completed(VMValue)
        case failed(Error)
        case joined
        case detached
    }

    public let returnType: LilaType
    public let threadName: String
    private let lock = NSLock()
    private var task: Task<VMValue, Error>?
    private var state: State = .running

    public init(returnType: LilaType, threadName: String) {
        self.returnType = returnType
        self.threadName = threadName
    }

    public func attachTask(_ task: Task<VMValue, Error>) {
        lock.lock()
        defer { lock.unlock() }
        if case .running = state {
            self.task = task
        }
    }

    public func finish(with value: VMValue) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case .detached:
            self.task = nil
            return true
        case .joining:
            state = .joined
            self.task = nil
            return false
        case .running:
            state = .completed(value)
            self.task = nil
            return false
        default:
            return false
        }
    }

    public func markFailed(with error: Error) {
        lock.lock()
        defer { lock.unlock() }
        state = .failed(error)
        self.task = nil
    }

    public func beginJoin() throws -> JoinAction {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case .completed(let value):
            state = .joined
            self.task = nil
            return .immediate(value)
        case .failed(let error):
            state = .joined
            self.task = nil
            throw error
        case .running:
            guard let task else {
                throw LilaRuntimeError.invalidControlFlow("thread handle has no backing task")
            }
            state = .joining
            return .awaitTask(task)
        default:
            throw LilaRuntimeError.invalidControlFlow("thread handle already joined or detached")
        }
    }

    public func endJoin() {
        lock.lock()
        defer { lock.unlock() }
        if case .joining = state {
            state = .joined
        }
        self.task = nil
    }

    public func detach() -> VMValue? {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case .completed(let value):
            state = .detached
            self.task = nil
            return value
        case .running:
            state = .detached
            self.task = nil
            return nil
        default:
            return nil
        }
    }
}

public indirect enum VMRef: @unchecked Sendable, Equatable {
    case frameReg(frame: VMCallFrame, reg: IRReg)
    case global(storage: VMGlobalStorage, id: IRGlobalID)
    case captureCell(VMCaptureCell)
    case heapBox(VMHeapBox)
    case syncBoxField(box: VMSynchronizedBox, fieldIndex: Int)
    case regionSlot(VMRegionSlotRef)
    case field(parent: VMRef, fieldIndex: Int)
    case bufferElement(parent: VMRef, index: Int)

    public static func == (lhs: VMRef, rhs: VMRef) -> Bool {
        switch (lhs, rhs) {
        case (.frameReg(let f1, let r1), .frameReg(let f2, let r2)):
            return f1 === f2 && r1 == r2
        case (.global(let s1, let g1), .global(let s2, let g2)):
            return s1 === s2 && g1 == g2
        case (.captureCell(let a), .captureCell(let b)):
            return a === b
        case (.heapBox(let a), .heapBox(let b)):
            return a === b
        case (.syncBoxField(let b1, let i1), .syncBoxField(let b2, let i2)):
            return b1 === b2 && i1 == i2
        case (.regionSlot(let a), .regionSlot(let b)):
            return a === b
        case (.field(let p1, let i1), .field(let p2, let i2)):
            return p1 == p2 && i1 == i2
        case (.bufferElement(let p1, let i1), .bufferElement(let p2, let i2)):
            return p1 == p2 && i1 == i2
        default:
            return false
        }
    }
}

public enum VMPointerTarget: @unchecked Sendable, Equatable {
    case heapBox(VMHeapBox)
    case ref(VMRef)
    case regionSlot(VMRegionSlotRef)

    public static func == (lhs: VMPointerTarget, rhs: VMPointerTarget) -> Bool {
        switch (lhs, rhs) {
        case (.heapBox(let a), .heapBox(let b)):
            return a === b
        case (.ref(let a), .ref(let b)):
            return a == b
        case (.regionSlot(let a), .regionSlot(let b)):
            return a === b
        default:
            return false
        }
    }
}

public final class VMGlobalStorage: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [VMValue?]
    private var moved: [Bool]

    public init(count: Int = 0) {
        self.values = Array(repeating: nil, count: count)
        self.moved = Array(repeating: false, count: count)
    }

    public func ensureCapacity(_ count: Int) {
        lock.lock()
        defer { lock.unlock() }
        if values.count < count {
            let delta = count - values.count
            values.append(contentsOf: Array(repeating: nil, count: delta))
            moved.append(contentsOf: Array(repeating: false, count: delta))
        }
    }

    public func get(_ id: IRGlobalID) -> VMValue? {
        lock.lock()
        defer { lock.unlock() }
        guard id >= 0 && id < values.count else { return nil }
        return values[id]
    }

    public func set(_ id: IRGlobalID, value: VMValue) {
        lock.lock()
        defer { lock.unlock() }
        if values.count <= id {
            let delta = id - values.count + 1
            values.append(contentsOf: Array(repeating: nil, count: delta))
            moved.append(contentsOf: Array(repeating: false, count: delta))
        }
        values[id] = value
        moved[id] = false
    }

    public func take(_ id: IRGlobalID, name: String) throws -> VMValue {
        lock.lock()
        defer { lock.unlock() }
        guard id >= 0 && id < values.count, let val = values[id] else {
            throw LilaRuntimeError.undefinedVariable(name)
        }
        guard !moved[id] else {
            throw LilaRuntimeError.invalidControlFlow("use of moved variable '\(name)' after 'takes'")
        }
        moved[id] = true
        return val
    }

    public func markMoved(_ id: IRGlobalID, name: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard id >= 0 && id < values.count, values[id] != nil else {
            throw LilaRuntimeError.undefinedVariable(name)
        }
        guard !moved[id] else {
            throw LilaRuntimeError.invalidControlFlow("use of moved variable '\(name)' after 'takes'")
        }
        moved[id] = true
    }

    public func snapshot() -> (values: [VMValue?], moved: [Bool]) {
        lock.lock()
        defer { lock.unlock() }
        return (values, moved)
    }

    public func restore(_ snap: (values: [VMValue?], moved: [Bool])) {
        lock.lock()
        defer { lock.unlock() }
        values = snap.values
        moved = snap.moved
    }
}

// MARK: - VMValue

public enum VMValue: @unchecked Sendable, Equatable {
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
    case structVal(typeID: IRTypeID, fields: [VMValue])
    case objectVal(typeID: IRTypeID, fields: [VMValue])
    case isolatedObject(typeID: IRTypeID, fields: [VMValue], region: VMRegionHeap)
    case syncObject(typeID: IRTypeID, box: VMSynchronizedBox)
    case unionVal(typeID: IRTypeID, variantIndex: Int, fields: [VMValue])
    case buffer(elements: [VMValue?], capacity: Int)
    case closure(funcID: IRFuncID, captures: [VMCaptureCell])
    case pointer(kind: LilaPointerKind, target: VMPointerTarget)
    case invocation(VMInvocationBox)
    case threadHandle(VMThreadHandleBox)
    case ref(VMRef)
    case captureCell(VMCaptureCell)

    // Comptime-only values
    case reflectFieldInfo(VMReflectFieldInfo)
    case reflectVariantInfo(VMReflectVariantInfo)
    case reflectParamInfo(VMReflectParamInfo)
    case reflectType(LilaType)
    case invocationInfo(InvocationDescriptor)

    public static func == (lhs: VMValue, rhs: VMValue) -> Bool {
        switch (lhs, rhs) {
        case (.int8(let a), .int8(let b)): return a == b
        case (.int16(let a), .int16(let b)): return a == b
        case (.int32(let a), .int32(let b)): return a == b
        case (.int64(let a), .int64(let b)): return a == b
        case (.uint8(let a), .uint8(let b)): return a == b
        case (.uint16(let a), .uint16(let b)): return a == b
        case (.uint32(let a), .uint32(let b)): return a == b
        case (.uint64(let a), .uint64(let b)): return a == b
        case (.float32(let a), .float32(let b)): return a == b
        case (.float64(let a), .float64(let b)): return a == b
        case (.string(let a), .string(let b)): return a == b
        case (.bool(let a), .bool(let b)): return a == b
        case (.void, .void), (.uninitialized, .uninitialized): return true
        case (.structVal(let t1, let f1), .structVal(let t2, let f2)): return t1 == t2 && f1 == f2
        case (.objectVal(let t1, let f1), .objectVal(let t2, let f2)): return t1 == t2 && f1 == f2
        case (.isolatedObject(let t1, let f1, let r1), .isolatedObject(let t2, let f2, let r2)): return t1 == t2 && r1 === r2 && f1 == f2
        case (.syncObject(let t1, let b1), .syncObject(let t2, let b2)): return t1 == t2 && b1 === b2
        case (.unionVal(let t1, let v1, let f1), .unionVal(let t2, let v2, let f2)): return t1 == t2 && v1 == v2 && f1 == f2
        case (.buffer(let e1, let c1), .buffer(let e2, let c2)): return c1 == c2 && e1 == e2
        case (.closure(let f1, let c1), .closure(let f2, let c2)):
            return f1 == f2 && c1.count == c2.count && zip(c1, c2).allSatisfy { $0 === $1 }
        case (.pointer(let k1, let t1), .pointer(let k2, let t2)): return k1 == k2 && t1 == t2
        case (.invocation(let a), .invocation(let b)): return a === b
        case (.threadHandle(let a), .threadHandle(let b)): return a === b
        case (.ref(let a), .ref(let b)): return a == b
        case (.captureCell(let a), .captureCell(let b)): return a === b
        case (.reflectFieldInfo(let a), .reflectFieldInfo(let b)): return a == b
        case (.reflectVariantInfo(let a), .reflectVariantInfo(let b)): return a == b
        case (.reflectParamInfo(let a), .reflectParamInfo(let b)): return a == b
        case (.reflectType(let a), .reflectType(let b)): return a == b
        case (.invocationInfo(let a), .invocationInfo(let b)): return a == b
        default: return false
        }
    }

    public static func equals(_ lhs: VMValue, _ rhs: VMValue, module: BytecodeModule) -> Bool {
        switch (lhs, rhs) {
        case (.objectVal(let t1, let f1), .objectVal(let t2, let f2)):
            guard t1 == t2 else { return false }
            let name = t1 < module.objects.count ? module.objects[t1].name : ""
            if name.hasPrefix("\(LilaStdlibNames.array)__mono<"),
               let storageIdx = module.objects[t1].fieldIndex(named: "storage"),
               let lenIdx = module.objects[t1].fieldIndex(named: "len"),
               case .int64(let len1) = f1[lenIdx],
               case .int64(let len2) = f2[lenIdx],
               case .buffer(let e1, _) = f1[storageIdx],
               case .buffer(let e2, _) = f2[storageIdx] {
                guard len1 == len2, len1 >= 0 else { return false }
                let count = Int(len1)
                guard count <= e1.count && count <= e2.count else { return false }
                for i in 0..<count {
                    switch (e1[i], e2[i]) {
                    case (.none, .none): continue
                    case (.some(let a), .some(let b)):
                        if !equals(a, b, module: module) { return false }
                    default:
                        return false
                    }
                }
                return true
            }
            return f1.count == f2.count && zip(f1, f2).allSatisfy { equals($0, $1, module: module) }

        case (.structVal(let t1, let f1), .structVal(let t2, let f2)):
            return t1 == t2 && f1.count == f2.count && zip(f1, f2).allSatisfy { equals($0, $1, module: module) }

        case (.unionVal(let t1, let v1, let f1), .unionVal(let t2, let v2, let f2)):
            return t1 == t2 && v1 == v2 && f1.count == f2.count && zip(f1, f2).allSatisfy { equals($0, $1, module: module) }

        case (.reflectType(let a), .reflectType(let b)):
            return a == b || LilaTypeChecker.mangleType(a) == LilaTypeChecker.mangleType(b)

        default:
            return lhs == rhs
        }
    }

    public func typeName(in module: BytecodeModule) -> String {
        switch self {
        case .int8: return "Int8"
        case .int16: return "Int16"
        case .int32: return "Int32"
        case .int64: return "Int64"
        case .uint8: return "UInt8"
        case .uint16: return "UInt16"
        case .uint32: return "UInt32"
        case .uint64: return "UInt64"
        case .float32: return "Float32"
        case .float64: return "Float64"
        case .string: return "String"
        case .bool: return "Bool"
        case .void, .uninitialized: return "Void"
        case .structVal(let tid, _): return tid < module.structs.count ? module.structs[tid].name : "Struct"
        case .objectVal(let tid, _), .isolatedObject(let tid, _, _), .syncObject(let tid, _): return tid < module.objects.count ? module.objects[tid].name : "Object"
        case .unionVal(let tid, _, _): return tid < module.unions.count ? module.unions[tid].name : "Union"
        case .buffer: return "__Buffer"
        case .closure(let fid, _):
            if fid < module.functions.count {
                let fn = module.functions[fid]
                return LilaType.function(params: fn.paramTypes, returnType: fn.returnType, effects: fn.effects, isPure: fn.isPure).descriptionName
            }
            return "Function"
        case .pointer(let kind, let target):
            switch target {
            case .heapBox(let box): return "\(kind.modifierDescription) \(box.value.typeName(in: module))"
            case .ref: return "\(kind.modifierDescription) Ref"
            case .regionSlot(let slot): return "\(kind.modifierDescription) \(slot.value.typeName(in: module))"
            }
        case .invocation(let box):
            return LilaType.invocation(returnType: box.returnType, effects: box.effects, isPure: box.isPure).descriptionName
        case .threadHandle(let box):
            return LilaType.threadHandle(returnType: box.returnType).descriptionName
        case .ref: return "Ref"
        case .captureCell: return "CaptureCell"
        case .reflectFieldInfo: return "ReflectFieldInfo"
        case .reflectVariantInfo: return "ReflectVariantInfo"
        case .reflectParamInfo: return "ReflectParamInfo"
        case .reflectType: return "ReflectType"
        case .invocationInfo(let d): return "Invocation<\(d.returnType.descriptionName)>"
        }
    }

    public func format(in module: BytecodeModule, readRef: ((VMRef) -> VMValue)? = nil) -> String {
        switch self {
        case .int8(let v): return String(v)
        case .int16(let v): return String(v)
        case .int32(let v): return String(v)
        case .int64(let v): return String(v)
        case .uint8(let v): return String(v)
        case .uint16(let v): return String(v)
        case .uint32(let v): return String(v)
        case .uint64(let v): return String(v)
        case .float32(let v): return String(v)
        case .float64(let v): return String(v)
        case .string(let v): return v
        case .bool(let v): return String(v)
        case .void, .uninitialized: return ""
        case .structVal(let tid, let fields):
            let layout = module.structs[tid]
            if layout.name.hasPrefix("\(LilaStdlibNames.range)__mono<"),
               let startIdx = layout.fieldIndex(named: "start"),
               let endIdx = layout.fieldIndex(named: "end") {
                return "\(fields[startIdx].format(in: module, readRef: readRef))..<\(fields[endIdx].format(in: module, readRef: readRef))"
            }
            if layout.name.hasPrefix("\(LilaStdlibNames.closedRange)__mono<"),
               let startIdx = layout.fieldIndex(named: "start"),
               let endIdx = layout.fieldIndex(named: "end") {
                return "\(fields[startIdx].format(in: module, readRef: readRef))..\(fields[endIdx].format(in: module, readRef: readRef))"
            }
            let pairs = zip(layout.fields.map(\.name), fields).sorted { $0.0 < $1.0 }
            let str = pairs.map { "\($0.0): \($0.1.format(in: module, readRef: readRef))" }.joined(separator: ", ")
            return "\(layout.name)(\(str))"
        case .objectVal(let tid, let fields):
            let layout = module.objects[tid]
            if layout.name.hasPrefix("\(LilaStdlibNames.array)__mono<"),
               let storageIdx = layout.fieldIndex(named: "storage"),
               let lenIdx = layout.fieldIndex(named: "len"),
               case .int64(let len) = fields[lenIdx],
               case .buffer(let elems, _) = fields[storageIdx] {
                let count = max(0, min(Int(len), elems.count))
                let parts = (0..<count).map { elems[$0]?.format(in: module, readRef: readRef) ?? "<uninit>" }
                return "[\(parts.joined(separator: ", "))]"
            }
            if layout.name.hasPrefix("\(LilaStdlibNames.fixedArray)__mono<"),
               let storageIdx = layout.fieldIndex(named: "storage"),
               case .buffer(let elems, _) = fields[storageIdx] {
                let parts = elems.map { $0?.format(in: module, readRef: readRef) ?? "<uninit>" }
                return "[\(parts.joined(separator: ", "))]"
            }
            let pairs = zip(layout.fields.map(\.name), fields).sorted { $0.0 < $1.0 }
            let str = pairs.map { "\($0.0): \($0.1.format(in: module, readRef: readRef))" }.joined(separator: ", ")
            return "\(layout.name)(\(str))"
        case .syncObject(let tid, _):
            return "<synchronized \(module.objects[tid].name)>"
        case .isolatedObject(let tid, _, _):
            return "<isolated \(module.objects[tid].name)>"
        case .unionVal(let tid, let vIdx, let fieldValues):
            let variant = module.unions[tid].variants[vIdx]
            if fieldValues.isEmpty {
                return variant.name
            }
            let fieldStrs = zip(variant.fields.map(\.name), fieldValues).map { "\($0): \($1.format(in: module, readRef: readRef))" }
            return "\(variant.name)(\(fieldStrs.joined(separator: ", ")))"
        case .buffer(_, let cap):
            return "<buffer capacity=\(cap)>"
        case .closure(let fid, _):
            let raw = fid < module.functions.count ? module.functions[fid].displayName : "fn#\(fid)"
            return "<function \(raw.split(separator: "#").first.map(String.init) ?? raw)>"
        case .pointer(_, let target):
            switch target {
            case .heapBox(let box):
                return box.value.format(in: module, readRef: readRef)
            case .ref(let r):
                return readRef?(r).format(in: module, readRef: readRef) ?? "<ref>"
            case .regionSlot(let slot):
                return slot.value.format(in: module, readRef: readRef)
            }
        case .invocation(let box):
            let raw = box.funcID < module.functions.count ? module.functions[box.funcID].displayName : "fn#\(box.funcID)"
            let fnName = raw.split(separator: "#").first.map(String.init) ?? raw
            return "<invocation \(fnName) -> \(box.returnType.descriptionName)>"
        case .threadHandle(let box):
            return "<thread \(box.threadName) -> \(box.returnType.descriptionName)>"
        case .ref, .captureCell:
            return "<ref>"
        case .reflectFieldInfo: return "<ReflectFieldInfo>"
        case .reflectVariantInfo: return "<ReflectVariantInfo>"
        case .reflectParamInfo: return "<ReflectParamInfo>"
        case .reflectType(let t): return "<ReflectType \(t.descriptionName)>"
        case .invocationInfo(let d): return "<invocation \(d.targetDisplayName)>"
        }
    }

    static func builtInCompare(_ lhs: VMValue, _ rhs: VMValue) -> Int64? {
        func cmp<T: Comparable>(_ a: T, _ b: T) -> Int64 {
            if a < b { return -1 }
            if a > b { return 1 }
            return 0
        }
        switch (lhs, rhs) {
        case (.int8(let a), .int8(let b)): return cmp(a, b)
        case (.int16(let a), .int16(let b)): return cmp(a, b)
        case (.int32(let a), .int32(let b)): return cmp(a, b)
        case (.int64(let a), .int64(let b)): return cmp(a, b)
        case (.uint8(let a), .uint8(let b)): return cmp(a, b)
        case (.uint16(let a), .uint16(let b)): return cmp(a, b)
        case (.uint32(let a), .uint32(let b)): return cmp(a, b)
        case (.uint64(let a), .uint64(let b)): return cmp(a, b)
        case (.float32(let a), .float32(let b)):
            if a == b { return 0 }
            if a.isNaN { return b.isNaN ? 0 : 1 }
            if b.isNaN { return -1 }
            return a < b ? -1 : 1
        case (.float64(let a), .float64(let b)):
            if a == b { return 0 }
            if a.isNaN { return b.isNaN ? 0 : 1 }
            if b.isNaN { return -1 }
            return a < b ? -1 : 1
        case (.string(let a), .string(let b)):
            if a == b { return 0 }
            return a < b ? -1 : 1
        case (.bool(let a), .bool(let b)):
            if a == b { return 0 }
            return a ? 1 : -1
        default:
            return nil
        }
    }

    static func builtInHash(_ value: VMValue) -> UInt64? {
        var h: UInt64 = 0xcbf29ce484222325
        @inline(__always)
        func mixByte(_ b: UInt8) {
            h ^= UInt64(b)
            h &*= 0x100000001b3
        }
        func mixInt<T: FixedWidthInteger>(_ val: T) {
            var v = val.littleEndian
            withUnsafeBytes(of: &v) { raw in
                for b in raw { mixByte(b) }
            }
        }
        switch value {
        case .int8(let v): mixByte(11); mixInt(v)
        case .int16(let v): mixByte(1); mixInt(v)
        case .int32(let v): mixByte(2); mixInt(v)
        case .int64(let v): mixByte(3); mixInt(v)
        case .uint8(let v): mixByte(12); mixInt(v)
        case .uint16(let v): mixByte(4); mixInt(v)
        case .uint32(let v): mixByte(5); mixInt(v)
        case .uint64(let v): mixByte(6); mixInt(v)
        case .float32(let v):
            mixByte(7)
            let bits = v.isNaN ? Float.nan.bitPattern : (v == 0.0 ? Float(0.0).bitPattern : v.bitPattern)
            mixInt(bits)
        case .float64(let v):
            mixByte(8)
            let bits = v.isNaN ? Double.nan.bitPattern : (v == 0.0 ? Double(0.0).bitPattern : v.bitPattern)
            mixInt(bits)
        case .string(let s):
            mixByte(9)
            for b in s.utf8 { mixByte(b) }
        case .bool(let b):
            mixByte(10)
            mixByte(b ? 1 : 0)
        default:
            return nil
        }
        return h
    }
}

// MARK: - Execution Mode & Call Frame

public enum VMExecutionMode: @unchecked Sendable {
    case runtime(output: LilaRuntimeHost.OutputHandler)
    case comptime(host: ComptimeVMHostProtocol, maxSteps: Int, maxCallDepth: Int)

    public var isComptime: Bool {
        if case .comptime = self { return true }
        return false
    }
}

public final class VMCallFrame: @unchecked Sendable {
    public let funcID: IRFuncID
    public let function: BytecodeFunction
    public var pc: Int = 0
    public var registers: [VMValue]
    public var captures: [VMCaptureCell]
    public var heldMonitors: [VMSynchronizedBox] = []
    public var guardedDropRegs: [IRReg] = []

    // Return target metadata
    public let dstReg: IRReg?
    public let isDropFrame: Bool
    public let lazyGlobalID: IRGlobalID?
    public let invocationBorrowedDrops: [VMValue]
    public let savedRegionStackDepth: Int

    public init(
        funcID: IRFuncID,
        function: BytecodeFunction,
        captures: [VMCaptureCell],
        dstReg: IRReg?,
        isDropFrame: Bool = false,
        lazyGlobalID: IRGlobalID? = nil,
        invocationBorrowedDrops: [VMValue] = [],
        savedRegionStackDepth: Int = 0
    ) {
        self.funcID = funcID
        self.function = function
        self.registers = Array(repeating: .void, count: max(1, function.registerCount))
        self.captures = captures
        self.dstReg = dstReg
        self.isDropFrame = isDropFrame
        self.lazyGlobalID = lazyGlobalID
        self.invocationBorrowedDrops = invocationBorrowedDrops
        self.savedRegionStackDepth = savedRegionStackDepth
    }
}

// MARK: - LilaVM

public final class LilaVM: @unchecked Sendable {
    public private(set) var module: BytecodeModule
    public let mode: VMExecutionMode
    public let globals: VMGlobalStorage
    public let runtimeHost: LilaRuntimeHost

    private var callStack: [VMCallFrame] = []
    private var dropStack: [DropAction] = []
    private var regionStack: [(region: VMRegionHeap, rootSource: VMValue)] = []
    private var stepCounter: UInt64 = 0

    // Comptime budget & lazy global state
    private var remainingSteps: Int
    private let maxStepsLimit: Int
    private let maxCallDepth: Int
    private var evaluatingGlobals: Set<IRGlobalID> = []

    private enum DropAction {
        case dropValue(VMValue)
        case dropFieldsAfterDeinit(box: VMHeapBox, isStruct: Bool, typeID: IRTypeID)
        case disposeRegion(VMRegionHeap)
    }

    private enum VMSuspension {
        case yield
        case lockMonitor(VMSynchronizedBox, String)
        case joinThread(VMThreadHandleBox, IRReg)
    }

    private enum StepResult {
        case completed(VMValue)
        case suspend(VMSuspension)
    }

    public init(
        module: BytecodeModule,
        mode: VMExecutionMode,
        globals: VMGlobalStorage? = nil,
        runtimeHost: LilaRuntimeHost? = nil
    ) {
        self.module = module
        self.mode = mode
        self.globals = globals ?? VMGlobalStorage(count: module.globals.count)
        self.globals.ensureCapacity(module.globals.count)
        if let runtimeHost {
            self.runtimeHost = runtimeHost
        } else if case .runtime(let output) = mode {
            self.runtimeHost = LilaRuntimeHost(output: output)
        } else {
            self.runtimeHost = LilaRuntimeHost()
        }
        if case .comptime(_, let maxSteps, let maxDepth) = mode {
            self.remainingSteps = maxSteps
            self.maxStepsLimit = maxSteps
            self.maxCallDepth = maxDepth
        } else {
            self.remainingSteps = Int.max
            self.maxStepsLimit = Int.max
            self.maxCallDepth = Int.max
        }
    }

    public func updateModule(_ newModule: BytecodeModule) {
        self.module = newModule
        self.globals.ensureCapacity(newModule.globals.count)
    }

    // MARK: - Public Execution Entry Points

    /// Runs a function synchronously in `.comptime` mode.
    public func runSync(funcID: IRFuncID, captures: [VMCaptureCell] = [], args: [VMValue] = []) throws -> VMValue {
        try pushEntryFrame(funcID: funcID, captures: captures, args: args)
        defer { cleanupFramesOnError() }
        while true {
            switch try runUntilSuspend() {
            case .completed(let val):
                return val
            case .suspend:
                throw LilaCompileError.comptimeUnsupportedOperation("async suspension is not allowed at compile time")
            }
        }
    }

    /// Runs a function asynchronously in `.runtime` mode.
    public func runAsync(funcID: IRFuncID, captures: [VMCaptureCell] = [], args: [VMValue] = []) async throws -> VMValue {
        try pushEntryFrame(funcID: funcID, captures: captures, args: args)
        do {
            while true {
                switch try runUntilSuspend() {
                case .completed(let val):
                    return val
                case .suspend(let susp):
                    switch susp {
                    case .yield:
                        await Task.yield()
                    case .lockMonitor(let box, let threadName):
                        await box.monitor.lock(for: threadName)
                        if let frame = callStack.last {
                            frame.heldMonitors.append(box)
                        }
                    case .joinThread(let handleBox, let dstReg):
                        let joinedVal: VMValue
                        switch try handleBox.beginJoin() {
                        case .immediate(let v):
                            joinedVal = v
                        case .awaitTask(let task):
                            defer { handleBox.endJoin() }
                            do {
                                joinedVal = try await task.value
                            } catch {
                                try LilaTaskContext.coordinator?.checkFatalError()
                                throw error
                            }
                        }
                        if let frame = callStack.last {
                            frame.registers[dstReg] = joinedVal
                        }
                    }
                }
            }
        } catch {
            await cleanupFramesOnErrorAsync()
            throw error
        }
    }

    /// Initializes all top-level globals and invokes `mainFuncID` in `.runtime` mode.
    public func runProgram() async throws -> Int32 {
        for gid in module.globalInitOrder {
            if let initFn = module.globals[gid].initFunc {
                let val = try await runAsync(funcID: initFn)
                globals.set(gid, value: val)
            }
        }
        guard let mainID = module.mainFuncID else {
            throw LilaRuntimeError.missingEntryPoint("main")
        }
        let mainResult = try await runAsync(funcID: mainID)
        try LilaTaskContext.coordinator?.checkFatalError()
        switch mainResult {
        case .int32(let code):
            return code
        case .int64(let code):
            guard let exitCode = Int32(exactly: code) else {
                throw LilaRuntimeError.conversionOverflow(from: "Int64", to: "Int32")
            }
            return exitCode
        default:
            return 0
        }
    }

    private func pushEntryFrame(funcID: IRFuncID, captures: [VMCaptureCell], args: [VMValue]) throws {
        callStack.removeAll(keepingCapacity: true)
        dropStack.removeAll(keepingCapacity: true)
        regionStack.removeAll(keepingCapacity: true)
        guard funcID >= 0 && funcID < module.functions.count else {
            throw LilaRuntimeError.undefinedFunction("fn#\(funcID)")
        }
        let fn = module.functions[funcID]
        let frame = VMCallFrame(funcID: funcID, function: fn, captures: captures, dstReg: nil)
        guard args.count == fn.paramRegisters.count else {
            throw LilaRuntimeError.argumentCountMismatch(expected: fn.paramRegisters.count, actual: args.count)
        }
        for (idx, reg) in fn.paramRegisters.enumerated() {
            frame.registers[reg] = args[idx]
        }
        callStack.append(frame)
    }

    private func cleanupFramesOnError() {
        let threadName = LilaTaskContext.threadName
        for frame in callStack.reversed() {
            for mon in frame.heldMonitors.reversed() {
                mon.monitor.unlock(for: threadName)
            }
        }
        callStack.removeAll(keepingCapacity: true)
        dropStack.removeAll(keepingCapacity: true)
        regionStack.removeAll(keepingCapacity: true)
        evaluatingGlobals.removeAll(keepingCapacity: true)
    }

    private func cleanupFramesOnErrorAsync() async {
        let threadName = LilaTaskContext.threadName
        var guardedValues: [VMValue] = []
        for frame in callStack.reversed() {
            for mon in frame.heldMonitors.reversed() {
                mon.monitor.unlock(for: threadName)
            }
            for reg in frame.guardedDropRegs.reversed() {
                guardedValues.append(frame.registers[reg])
            }
        }
        callStack.removeAll(keepingCapacity: true)
        dropStack.removeAll(keepingCapacity: true)
        regionStack.removeAll(keepingCapacity: true)
        evaluatingGlobals.removeAll(keepingCapacity: true)

        guard !guardedValues.isEmpty else { return }
        // Push in reverse of wanted drop order so LIFO dropStack pops nearest-first
        for val in guardedValues.reversed() {
            dropStack.append(.dropValue(val))
        }
        do {
            try drainDrops()
            while !callStack.isEmpty {
                _ = try await runUntilSuspendStep()
            }
        } catch {
            cleanupFramesOnError()
        }
    }

    // MARK: - Core Synchronous Execution Loop

    private func runUntilSuspend() throws -> StepResult {
        while let frame = callStack.last {
            // Check limits & cancellation
            if mode.isComptime {
                remainingSteps -= 1
                if remainingSteps <= 0 {
                    throw LilaCompileError.comptimeLimitExceeded("exceeded \(maxStepsLimit) execution steps")
                }
            } else {
                try LilaTaskContext.coordinator?.checkFatalError()
                if Task.isCancelled {
                    throw CancellationError()
                }
                stepCounter &+= 1
                if (stepCounter & 0xFF) == 0 {
                    return .suspend(.yield)
                }
            }

            if frame.pc >= frame.function.instructions.count {
                // Implicit void return if fallen off end
                if let val = try handleReturn(value: .void) {
                    return .completed(val)
                }
                continue
            }

            let op = frame.function.instructions[frame.pc]
            frame.pc += 1

            switch op {
            case .loadConst(let dst, let constIdx):
                let c = module.constants[constIdx]
                frame.registers[dst] = vmValue(from: c)

            case .copy(let dst, let src):
                frame.registers[dst] = frame.registers[src]

            case .unary(let dst, let unaryOp, let src):
                let val = frame.registers[src]
                frame.registers[dst] = try evalUnary(unaryOp, val)

            case .binary(let dst, let binOp, let lhs, let rhs):
                let lVal = frame.registers[lhs]
                let rVal = frame.registers[rhs]
                frame.registers[dst] = try evalBinary(binOp, lVal, rVal)

            case .numericConvert(let dst, let target, let src):
                let val = frame.registers[src]
                frame.registers[dst] = try convertNumeric(val, to: target)

            case .loadGlobal(let dst, let gid):
                let g = module.globals[gid]
                if mode.isComptime {
                    if g.isMutable {
                        throw LilaCompileError.comptimeUnsupportedOperation("cannot read mutable global variable '\(g.name)' at compile time")
                    }
                    if let cached = globals.get(gid) {
                        frame.registers[dst] = cached
                    } else {
                        if evaluatingGlobals.contains(gid) {
                            throw LilaCompileError.comptimeError("circular global initializer involving '\(g.name)' during compile-time evaluation")
                        }
                        guard let initFn = g.initFunc else {
                            throw LilaCompileError.comptimeError("uninitialized global '\(g.name)' at compile time")
                        }
                        evaluatingGlobals.insert(gid)
                        try pushCallFrame(funcID: initFn, captures: [], args: [], dstReg: dst, lazyGlobalID: gid)
                    }
                } else {
                    if let val = globals.get(gid) {
                        frame.registers[dst] = val
                    } else {
                        throw LilaRuntimeError.undefinedVariable(g.name)
                    }
                }

            case .storeGlobal(let gid, let src):
                if mode.isComptime {
                    let g = module.globals[gid]
                    throw LilaCompileError.comptimeUnsupportedOperation("cannot modify mutable global variable '\(g.name)' at compile time")
                }
                globals.set(gid, value: frame.registers[src])

            case .takeGlobal(let dst, let gid, let name):
                frame.registers[dst] = try globals.take(gid, name: name)

            case .markGlobalMoved(let gid, let name):
                try globals.markMoved(gid, name: name)

            case .allocCell(let dst, let initial):
                frame.registers[dst] = .captureCell(VMCaptureCell(frame.registers[initial]))

            case .loadCell(let dst, let cellReg):
                guard case .captureCell(let cell) = frame.registers[cellReg] else {
                    throw LilaRuntimeError.invalidControlFlow("expected capture cell")
                }
                frame.registers[dst] = cell.value

            case .storeCell(let cellReg, let src, let dropOld):
                guard case .captureCell(let cell) = frame.registers[cellReg] else {
                    throw LilaRuntimeError.invalidControlFlow("expected capture cell")
                }
                let oldVal = cell.value
                cell.value = frame.registers[src]
                if dropOld {
                    dropStack.append(.dropValue(oldVal))
                    try drainDrops()
                }

            case .makeClosure(let dst, let funcID, let capRegs):
                let cells: [VMCaptureCell] = try capRegs.map { r in
                    guard case .captureCell(let c) = frame.registers[r] else {
                        throw LilaRuntimeError.invalidControlFlow("expected capture cell for closure")
                    }
                    return c
                }
                frame.registers[dst] = .closure(funcID: funcID, captures: cells)

            case .loadCapture(let dst, let index):
                guard index >= 0 && index < frame.captures.count else {
                    throw LilaRuntimeError.invalidControlFlow("capture index out of bounds")
                }
                frame.registers[dst] = .captureCell(frame.captures[index])

            case .constructStruct(let dst, let typeID, let fieldRegs):
                let vals = fieldRegs.map { frame.registers[$0] }
                frame.registers[dst] = .structVal(typeID: typeID, fields: vals)

            case .constructObject(let dst, let typeID, let fieldRegs):
                let vals = fieldRegs.map { frame.registers[$0] }
                frame.registers[dst] = .objectVal(typeID: typeID, fields: vals)

            case .constructSyncObject(let dst, let typeID, let fieldRegs):
                if mode.isComptime {
                    let name = module.objects[typeID].name
                    throw LilaCompileError.comptimeUnsupportedOperation("synchronized object '\(name)' cannot be constructed at compile time")
                }
                let vals = fieldRegs.map { frame.registers[$0] }
                frame.registers[dst] = .syncObject(typeID: typeID, box: VMSynchronizedBox(fields: vals))

            case .constructIsolatedObject(let dst, let typeID, let fieldRegs):
                if mode.isComptime {
                    let name = module.objects[typeID].name
                    throw LilaCompileError.comptimeUnsupportedOperation("isolated object '\(name)' cannot be constructed at compile time")
                }
                let vals = fieldRegs.map { frame.registers[$0] }
                frame.registers[dst] = .isolatedObject(typeID: typeID, fields: vals, region: VMRegionHeap())

            case .constructUnion(let dst, let typeID, let variantIndex, let fieldRegs):
                let vals = fieldRegs.map { frame.registers[$0] }
                frame.registers[dst] = .unionVal(typeID: typeID, variantIndex: variantIndex, fields: vals)

            case .constructBuffer(let dst, let elemRegs, let capacity):
                let evals: [VMValue?] = elemRegs.map { Optional(frame.registers[$0]) }
                let finalCap = max(capacity, evals.count)
                let padded = evals + Array(repeating: nil, count: finalCap - evals.count)
                frame.registers[dst] = .buffer(elements: padded, capacity: finalCap)

            case .getField(let dst, let target, let fieldIndex):
                let targetVal = frame.registers[target]
                switch targetVal {
                case .structVal(_, let fields), .objectVal(_, let fields), .isolatedObject(_, let fields, _):
                    let v = fields[fieldIndex]
                    if case .uninitialized = v {
                        throw LilaRuntimeError.uninitializedField(type: targetVal.typeName(in: module), field: "#\(fieldIndex)")
                    }
                    frame.registers[dst] = v
                case .syncObject(_, let box):
                    let v = box.getField(fieldIndex)
                    if case .uninitialized = v {
                        throw LilaRuntimeError.uninitializedField(type: targetVal.typeName(in: module), field: "#\(fieldIndex)")
                    }
                    frame.registers[dst] = v
                default:
                    throw LilaRuntimeError.typeMismatch(expected: "struct or object", actual: targetVal.typeName(in: module))
                }

            case .getUnionTag(let dst, let target):
                guard case .unionVal(_, let variantIndex, _) = frame.registers[target] else {
                    throw LilaRuntimeError.typeMismatch(expected: "union", actual: frame.registers[target].typeName(in: module))
                }
                frame.registers[dst] = .int64(Int64(variantIndex))

            case .getUnionField(let dst, let target, let fieldIndex):
                guard case .unionVal(_, _, let fields) = frame.registers[target] else {
                    throw LilaRuntimeError.typeMismatch(expected: "union", actual: frame.registers[target].typeName(in: module))
                }
                frame.registers[dst] = fields[fieldIndex]

            case .refLocal(let dst, let target):
                frame.registers[dst] = .ref(.frameReg(frame: frame, reg: target))

            case .refGlobal(let dst, let gid):
                frame.registers[dst] = .ref(.global(storage: globals, id: gid))

            case .refCell(let dst, let cellReg):
                guard case .captureCell(let cell) = frame.registers[cellReg] else {
                    throw LilaRuntimeError.invalidControlFlow("expected capture cell")
                }
                frame.registers[dst] = .ref(.captureCell(cell))

            case .refPointer(let dst, let ptrReg):
                guard case .pointer(let kind, let target) = frame.registers[ptrReg] else {
                    throw LilaRuntimeError.typeMismatch(expected: "pointer", actual: frame.registers[ptrReg].typeName(in: module))
                }
                guard kind.isMutable || kind.isIsolated else {
                    throw LilaRuntimeError.cannotAssignToImmutableVariable("pointer")
                }
                switch target {
                case .heapBox(let box): frame.registers[dst] = .ref(.heapBox(box))
                case .ref(let r): frame.registers[dst] = .ref(r)
                case .regionSlot(let slot): frame.registers[dst] = .ref(.regionSlot(slot))
                }

            case .refField(let dst, let baseRefReg, let fieldIndex, let autoDerefPointer):
                guard case .ref(let baseRef) = frame.registers[baseRefReg] else {
                    throw LilaRuntimeError.invalidControlFlow("expected Ref")
                }
                let parentVal = try Self.readRefStatic(baseRef)
                if case .syncObject(_, let box) = parentVal {
                    if autoDerefPointer {
                        let fVal = box.getField(fieldIndex)
                        if case .pointer(let kind, let target) = fVal {
                            guard kind.isMutable || kind.isIsolated else {
                                throw LilaRuntimeError.cannotAssignToImmutableField(type: parentVal.typeName(in: module), field: "#\(fieldIndex)")
                            }
                            switch target {
                            case .heapBox(let b): frame.registers[dst] = .ref(.heapBox(b))
                            case .ref(let r): frame.registers[dst] = .ref(r)
                            case .regionSlot(let s): frame.registers[dst] = .ref(.regionSlot(s))
                            }
                            break
                        }
                    }
                    frame.registers[dst] = .ref(.syncBoxField(box: box, fieldIndex: fieldIndex))
                } else {
                    let fieldRef: VMRef = .field(parent: baseRef, fieldIndex: fieldIndex)
                    if autoDerefPointer {
                        let fVal = try Self.readRefStatic(fieldRef)
                        if case .pointer(let kind, let target) = fVal {
                            guard kind.isMutable || kind.isIsolated else {
                                throw LilaRuntimeError.cannotAssignToImmutableField(type: parentVal.typeName(in: module), field: "#\(fieldIndex)")
                            }
                            switch target {
                            case .heapBox(let b): frame.registers[dst] = .ref(.heapBox(b))
                            case .ref(let r): frame.registers[dst] = .ref(r)
                            case .regionSlot(let s): frame.registers[dst] = .ref(.regionSlot(s))
                            }
                            break
                        }
                    }
                    frame.registers[dst] = .ref(fieldRef)
                }

            case .loadRef(let dst, let refReg):
                guard case .ref(let r) = frame.registers[refReg] else {
                    throw LilaRuntimeError.invalidControlFlow("expected Ref")
                }
                frame.registers[dst] = try Self.readRefStatic(r)

            case .storeRef(let refReg, let src, let dropOld):
                guard case .ref(let r) = frame.registers[refReg] else {
                    throw LilaRuntimeError.invalidControlFlow("expected Ref")
                }
                let newVal = frame.registers[src]
                let oldVal = try Self.readRefStatic(r)
                try Self.writeRefStatic(r, value: newVal)
                if dropOld {
                    dropStack.append(.dropValue(oldVal))
                    try drainDrops()
                }

            case .swapRef(let dst, let refReg, let src):
                guard case .ref(let r) = frame.registers[refReg] else {
                    throw LilaRuntimeError.invalidControlFlow("expected Ref")
                }
                let newVal = frame.registers[src]
                let oldVal = try Self.readRefStatic(r)
                try Self.writeRefStatic(r, value: newVal)
                frame.registers[dst] = oldVal

            case .makeLocalPtrFromRef(let dst, let kind, let refReg):
                if mode.isComptime {
                    throw LilaCompileError.comptimeUnsupportedOperation("pointers, 'takes', and 'invocation' cannot be evaluated at compile time")
                }
                guard case .ref(let r) = frame.registers[refReg] else {
                    throw LilaRuntimeError.invalidControlFlow("expected Ref")
                }
                frame.registers[dst] = .pointer(kind: kind, target: .ref(r))

            case .allocPointer(let dst, let kind, let src):
                if mode.isComptime {
                    throw LilaCompileError.comptimeUnsupportedOperation("pointers, 'takes', and 'invocation' cannot be evaluated at compile time")
                }
                let inner = frame.registers[src]
                if kind.isIsolated {
                    guard let region = regionStack.last?.region else {
                        throw LilaRuntimeError.invalidControlFlow("allocated isolated ptr outside an isolated object region")
                    }
                    if region.allocsSinceGC >= VMRegionHeap.gcThreshold {
                        collectRegionGarbage(region)
                    }
                    let slot = region.alloc(inner)
                    frame.registers[dst] = .pointer(kind: .isolated, target: .regionSlot(slot))
                } else {
                    frame.registers[dst] = .pointer(kind: kind, target: .heapBox(VMHeapBox(inner)))
                }

            case .convertPointer(let dst, let kind, let src):
                if mode.isComptime {
                    throw LilaCompileError.comptimeUnsupportedOperation("pointers, 'takes', and 'invocation' cannot be evaluated at compile time")
                }
                guard case .pointer(_, let target) = frame.registers[src] else {
                    throw LilaRuntimeError.typeMismatch(expected: "pointer", actual: frame.registers[src].typeName(in: module))
                }
                if kind.isIsolated {
                    guard let region = regionStack.last?.region else {
                        throw LilaRuntimeError.invalidControlFlow("absorbed pointer outside an isolated object region")
                    }
                    switch target {
                    case .heapBox(let box):
                        guard !box.isCleanedUp else {
                            throw LilaRuntimeError.invalidControlFlow("use of moved single pointer during region absorption")
                        }
                        let inner = box.value
                        box.isCleanedUp = true
                        box.value = .void
                        if region.allocsSinceGC >= VMRegionHeap.gcThreshold {
                            collectRegionGarbage(region)
                        }
                        let slot = region.alloc(inner)
                        frame.registers[dst] = .pointer(kind: .isolated, target: .regionSlot(slot))
                    case .regionSlot(let slot):
                        frame.registers[dst] = .pointer(kind: .isolated, target: .regionSlot(slot))
                    case .ref(let r):
                        let inner = try Self.readRefStatic(r)
                        if region.allocsSinceGC >= VMRegionHeap.gcThreshold {
                            collectRegionGarbage(region)
                        }
                        let slot = region.alloc(inner)
                        frame.registers[dst] = .pointer(kind: .isolated, target: .regionSlot(slot))
                    }
                } else {
                    frame.registers[dst] = .pointer(kind: kind, target: target)
                }

            case .derefPointer(let dst, let ptrReg):
                guard case .pointer(_, let target) = frame.registers[ptrReg] else {
                    throw LilaRuntimeError.typeMismatch(expected: "pointer", actual: frame.registers[ptrReg].typeName(in: module))
                }
                switch target {
                case .heapBox(let box): frame.registers[dst] = box.value
                case .ref(let r): frame.registers[dst] = try Self.readRefStatic(r)
                case .regionSlot(let slot):
                    guard slot.isAlive && slot.region?.isDisposed == false else {
                        throw LilaRuntimeError.invalidControlFlow("dangling isolated pointer access")
                    }
                    frame.registers[dst] = slot.value
                }

            case .initMoveFlag(let flagReg, let isMoved):
                frame.registers[flagReg] = .bool(isMoved)

            case .markMoved(let flagReg):
                frame.registers[flagReg] = .bool(true)

            case .markLive(let flagReg):
                frame.registers[flagReg] = .bool(false)

            case .checkNotMoved(let flagReg, let varName):
                if case .bool(true) = frame.registers[flagReg] {
                    throw LilaRuntimeError.invalidControlFlow("use of moved variable '\(varName)' after 'takes'")
                }

            case .dropValue(let src):
                dropStack.append(.dropValue(frame.registers[src]))
                try drainDrops()

            case .dropIfLive(let src, let flagReg):
                if case .bool(false) = frame.registers[flagReg] {
                    dropStack.append(.dropValue(frame.registers[src]))
                    try drainDrops()
                }

            case .pushDropGuard(let reg):
                frame.guardedDropRegs.append(reg)

            case .popDropGuard(let count):
                let n = min(count, frame.guardedDropRegs.count)
                if n > 0 {
                    frame.guardedDropRegs.removeLast(n)
                }

            case .callDirect(let dst, let calleeID, let argRegs):
                let args = argRegs.map { frame.registers[$0] }
                try pushCallFrame(funcID: calleeID, captures: [], args: args, dstReg: dst)

            case .callIndirect(let dst, let calleeReg, let argRegs):
                let calleeVal: VMValue
                switch frame.registers[calleeReg] {
                case .pointer(_, let target):
                    switch target {
                    case .heapBox(let box):
                        calleeVal = box.value
                    case .ref(let r):
                        calleeVal = try Self.readRefStatic(r)
                    case .regionSlot(let slot):
                        calleeVal = slot.value
                    }
                default:
                    calleeVal = frame.registers[calleeReg]
                }
                guard case .closure(let calleeID, let caps) = calleeVal else {
                    throw LilaRuntimeError.typeMismatch(expected: "function", actual: frame.registers[calleeReg].typeName(in: module))
                }
                let args = argRegs.map { frame.registers[$0] }
                try pushCallFrame(funcID: calleeID, captures: caps, args: args, dstReg: dst)

            case .lockMonitor(let syncObjReg):
                if mode.isComptime {
                    throw LilaCompileError.comptimeUnsupportedOperation("synchronized object method cannot be called at compile time")
                }
                guard case .syncObject(_, let box) = frame.registers[syncObjReg] else {
                    throw LilaRuntimeError.typeMismatch(expected: "synchronized object", actual: frame.registers[syncObjReg].typeName(in: module))
                }
                return .suspend(.lockMonitor(box, LilaTaskContext.threadName))

            case .unlockMonitor(let syncObjReg):
                if mode.isComptime {
                    throw LilaCompileError.comptimeUnsupportedOperation("synchronized object method cannot be called at compile time")
                }
                guard case .syncObject(_, let box) = frame.registers[syncObjReg] else {
                    throw LilaRuntimeError.typeMismatch(expected: "synchronized object", actual: frame.registers[syncObjReg].typeName(in: module))
                }
                box.monitor.unlock(for: LilaTaskContext.threadName)
                if let idx = frame.heldMonitors.lastIndex(where: { $0 === box }) {
                    frame.heldMonitors.remove(at: idx)
                }

            case .pushRegion(let objReg):
                let rawVal = frame.registers[objReg]
                let objVal: VMValue
                if case .ref(let r) = rawVal {
                    objVal = try Self.readRefStatic(r)
                } else {
                    objVal = rawVal
                }
                guard case .isolatedObject(_, _, let region) = objVal else {
                    throw LilaRuntimeError.typeMismatch(expected: "isolated object", actual: objVal.typeName(in: module))
                }
                regionStack.append((region: region, rootSource: rawVal))

            case .popRegion:
                if let popped = regionStack.popLast() {
                    if popped.region.allocsSinceGC >= VMRegionHeap.gcThreshold && !popped.region.isDisposed {
                        collectRegionGarbage(popped.region, extraRoot: popped.rootSource)
                    }
                }

            case .createInvocation(let dst, let fnID, let capRegs, let argRegs):
                if mode.isComptime {
                    throw LilaCompileError.comptimeUnsupportedOperation("pointers, 'takes', and 'invocation' cannot be evaluated at compile time")
                }
                let caps: [VMCaptureCell] = capRegs.compactMap {
                    if case .captureCell(let c) = frame.registers[$0] { return c }
                    return nil
                }
                let args = argRegs.map { frame.registers[$0] }
                let fnMeta = module.functions[fnID]
                let invBox = VMInvocationBox(
                    funcID: fnID,
                    captures: caps,
                    args: args,
                    returnType: fnMeta.returnType,
                    effects: fnMeta.effects,
                    isPure: fnMeta.isPure
                )
                frame.registers[dst] = .pointer(kind: .single(isMutable: false), target: .heapBox(VMHeapBox(.invocation(invBox))))

            case .intrinsic(let dst, let intrinsicOp, let argRegs):
                let args = argRegs.map { frame.registers[$0] }
                if let susp = try handleIntrinsic(op: intrinsicOp, args: args, dstReg: dst, frame: frame) {
                    return .suspend(susp)
                }

            case .compileError(let msgReg):
                guard case .comptime = mode else {
                    throw LilaRuntimeError.invalidControlFlow("compileError cannot execute at runtime")
                }
                guard case .string(let msg) = frame.registers[msgReg] else {
                    throw LilaCompileError.typeMismatch(expected: "String", actual: frame.registers[msgReg].typeName(in: module))
                }
                throw LilaCompileError.comptimeError(msg)

            case .reflect(let dst, let method, let targetType, let argRegs):
                guard case .comptime(let host, _, _) = mode else {
                    throw LilaRuntimeError.invalidControlFlow("reflect.* cannot execute at runtime")
                }
                let args = argRegs.map { frame.registers[$0] }
                frame.registers[dst] = try host.evaluateReflect(method: method, targetType: targetType, args: args, module: module)

            case .reflectMethod(let dst, let targetReg, let method, let argRegs):
                let targetVal = frame.registers[targetReg]
                let args = argRegs.map { frame.registers[$0] }
                if case .objectVal(let tid, _) = targetVal,
                   tid < module.objects.count,
                   let methodEntry = module.objects[tid].methods[method] {
                    try pushCallFrame(funcID: methodEntry.funcID, captures: [], args: [targetVal] + args, dstReg: dst)
                    continue
                }
                guard case .comptime(let host, _, _) = mode else {
                    throw LilaRuntimeError.invalidControlFlow("reflect method cannot execute at runtime")
                }
                frame.registers[dst] = try host.evaluateReflectMethod(target: targetVal, method: method, args: args, module: module)

            case .jump(let pc):
                frame.pc = pc

            case .jumpIfFalse(let condReg, let pc):
                guard case .bool(let b) = frame.registers[condReg] else {
                    throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: frame.registers[condReg].typeName(in: module))
                }
                if !b { frame.pc = pc }

            case .switchTag(let tagReg, let cases, let defaultPC):
                guard case .int64(let tag) = frame.registers[tagReg] else {
                    throw LilaRuntimeError.typeMismatch(expected: "Int64", actual: frame.registers[tagReg].typeName(in: module))
                }
                if let hit = cases.first(where: { Int64($0.variantIndex) == tag }) {
                    frame.pc = hit.pc
                } else {
                    frame.pc = defaultPC
                }

            case .ret(let reg):
                if reg == nil && frame.function.returnType != .void {
                    if mode.isComptime {
                        throw LilaCompileError.typeMismatch(expected: frame.function.returnType.descriptionName, actual: "Void")
                    }
                    throw LilaRuntimeError.typeMismatch(expected: frame.function.returnType.descriptionName, actual: "Void")
                }
                let retVal = reg.map { frame.registers[$0] } ?? .void
                if let finalVal = try handleReturn(value: retVal) {
                    return .completed(finalVal)
                }

            case .unreachable:
                throw LilaRuntimeError.invalidControlFlow("executed unreachable instruction")
            }
        }
        return .completed(.void)
    }

    private func pushCallFrame(
        funcID: IRFuncID,
        captures: [VMCaptureCell],
        args: [VMValue],
        dstReg: IRReg?,
        isDropFrame: Bool = false,
        lazyGlobalID: IRGlobalID? = nil,
        invocationBorrowedDrops: [VMValue] = []
    ) throws {
        if mode.isComptime && callStack.count >= maxCallDepth {
            throw LilaCompileError.comptimeLimitExceeded("exceeded maximum recursion depth (\(maxCallDepth))")
        }
        guard funcID >= 0 && funcID < module.functions.count else {
            throw LilaRuntimeError.undefinedFunction("fn#\(funcID)")
        }
        let fn = module.functions[funcID]
        guard args.count == fn.paramRegisters.count else {
            throw LilaRuntimeError.argumentCountMismatch(expected: fn.paramRegisters.count, actual: args.count)
        }
        let newFrame = VMCallFrame(
            funcID: funcID,
            function: fn,
            captures: captures,
            dstReg: dstReg,
            isDropFrame: isDropFrame,
            lazyGlobalID: lazyGlobalID,
            invocationBorrowedDrops: invocationBorrowedDrops,
            savedRegionStackDepth: regionStack.count
        )
        for (idx, reg) in fn.paramRegisters.enumerated() {
            newFrame.registers[reg] = args[idx]
        }
        callStack.append(newFrame)
    }

    private func collectInvocationBorrowedDrops(funcID: IRFuncID, args: [VMValue]) -> [VMValue] {
        guard funcID >= 0 && funcID < module.functions.count else { return [] }
        let fn = module.functions[funcID]
        var drops: [VMValue] = []
        for (idx, param) in fn.params.enumerated() where idx < args.count {
            if !param.passMode.calleeOwnsParameter && module.typeNeedsDrop(param.lilaType) {
                drops.append(args[idx])
            }
        }
        return drops
    }

    private func handleReturn(value: VMValue) throws -> VMValue? {
        let finished = callStack.removeLast()
        let threadName = LilaTaskContext.threadName
        for mon in finished.heldMonitors.reversed() {
            mon.monitor.unlock(for: threadName)
        }
        if regionStack.count > finished.savedRegionStackDepth {
            regionStack.removeLast(regionStack.count - finished.savedRegionStackDepth)
        }
        if let gid = finished.lazyGlobalID {
            evaluatingGlobals.remove(gid)
            globals.set(gid, value: value)
        }
        if finished.isDropFrame {
            try drainDrops()
            return nil
        }
        if let caller = callStack.last {
            if let dst = finished.dstReg {
                caller.registers[dst] = value
            }
            if !finished.invocationBorrowedDrops.isEmpty {
                for v in finished.invocationBorrowedDrops {
                    dropStack.append(.dropValue(v))
                }
                try drainDrops()
            }
            return nil
        }
        return value
    }

    // MARK: - Deterministic Cleanup (`dropStack`)

    private func drainDrops() throws {
        while let action = dropStack.popLast() {
            switch action {
            case .dropFieldsAfterDeinit(let box, let isStruct, let typeID):
                switch box.value {
                case .structVal(_, let fields) where isStruct:
                    let layout = module.structs[typeID]
                    for (idx, fVal) in fields.enumerated() where idx < layout.fields.count {
                        // Push in forward order onto LIFO stack? No: LIFO pop pops LAST pushed first!
                        // Wait: we want REVERSE field order popped first, so push in FORWARD order!
                        if module.typeNeedsDrop(layout.fields[idx].type) {
                            dropStack.append(.dropValue(fVal))
                        }
                    }
                case .objectVal(_, let fields) where !isStruct,
                     .isolatedObject(_, let fields, _) where !isStruct:
                    let layout = module.objects[typeID]
                    for (idx, fVal) in fields.enumerated() where idx < layout.fields.count {
                        if module.typeNeedsDrop(layout.fields[idx].type) {
                            dropStack.append(.dropValue(fVal))
                        }
                    }
                default:
                    break
                }

            case .disposeRegion(let region):
                region.dispose()

            case .dropValue(let val):
                switch val {
                case .pointer(let kind, let target):
                    guard case .single = kind, case .heapBox(let box) = target, !box.isCleanedUp else {
                        continue
                    }
                    box.isCleanedUp = true
                    dropStack.append(.dropValue(box.value))

                case .structVal(let tid, let fields):
                    let layout = module.structs[tid]
                    if let deinitFn = layout.deinitFunc {
                        let tmpBox = VMHeapBox(val)
                        dropStack.append(.dropFieldsAfterDeinit(box: tmpBox, isStruct: true, typeID: tid))
                        try pushCallFrame(funcID: deinitFn, captures: [], args: [.ref(.heapBox(tmpBox))], dstReg: nil, isDropFrame: true)
                        return // Execute deinit frame first; handleReturn will resume drainDrops()!
                    } else {
                        // Push in forward order so LIFO pops reverse field order
                        for (idx, fVal) in fields.enumerated() where idx < layout.fields.count {
                            if module.typeNeedsDrop(layout.fields[idx].type) {
                                dropStack.append(.dropValue(fVal))
                            }
                        }
                    }

                case .objectVal(let tid, let fields):
                    let layout = module.objects[tid]
                    if let deinitFn = layout.deinitFunc {
                        let tmpBox = VMHeapBox(val)
                        dropStack.append(.dropFieldsAfterDeinit(box: tmpBox, isStruct: false, typeID: tid))
                        try pushCallFrame(funcID: deinitFn, captures: [], args: [.ref(.heapBox(tmpBox))], dstReg: nil, isDropFrame: true)
                        return
                    } else {
                        for (idx, fVal) in fields.enumerated() where idx < layout.fields.count {
                            if module.typeNeedsDrop(layout.fields[idx].type) {
                                dropStack.append(.dropValue(fVal))
                            }
                        }
                    }

                case .isolatedObject(let tid, let fields, let region):
                    let layout = module.objects[tid]
                    dropStack.append(.disposeRegion(region))
                    if let deinitFn = layout.deinitFunc {
                        let tmpBox = VMHeapBox(val)
                        dropStack.append(.dropFieldsAfterDeinit(box: tmpBox, isStruct: false, typeID: tid))
                        try pushCallFrame(funcID: deinitFn, captures: [], args: [.ref(.heapBox(tmpBox))], dstReg: nil, isDropFrame: true)
                        regionStack.append((region: region, rootSource: .ref(.heapBox(tmpBox))))
                        return
                    } else {
                        for (idx, fVal) in fields.enumerated() where idx < layout.fields.count {
                            if module.typeNeedsDrop(layout.fields[idx].type) {
                                dropStack.append(.dropValue(fVal))
                            }
                        }
                    }

                case .unionVal(_, _, let fieldValues):
                    for fVal in fieldValues {
                        dropStack.append(.dropValue(fVal))
                    }

                case .buffer(let elements, _):
                    for elem in elements {
                        if let e = elem {
                            dropStack.append(.dropValue(e))
                        }
                    }

                case .invocation(let invBox):
                    if let unconsumed = invBox.takeUnconsumedArgsForCleanup() {
                        for arg in unconsumed {
                            dropStack.append(.dropValue(arg))
                        }
                    }

                case .threadHandle(let handleBox):
                    if let orphaned = handleBox.detach() {
                        dropStack.append(.dropValue(orphaned))
                    }

                case .closure(_, let captures):
                    for cell in captures {
                        dropStack.append(.dropValue(cell.value))
                    }

                default:
                    break
                }
            }
        }
    }

    // MARK: - Local Region Mark-and-Sweep GC

    private func collectRegionGarbage(_ targetRegion: VMRegionHeap, extraRoot: VMValue? = nil) {
        var visited = Set<ObjectIdentifier>()
        var seenRefs = Set<ObjectIdentifier>()
        var worklist: [VMValue] = []

        func pushValue(_ v: VMValue) {
            worklist.append(v)
        }

        func pushRef(_ r: VMRef) {
            switch r {
            case .frameReg(let frame, let reg):
                if reg >= 0 && reg < frame.registers.count {
                    pushValue(frame.registers[reg])
                }
            case .global(let storage, let gid):
                if let gv = storage.get(gid) {
                    pushValue(gv)
                }
            case .captureCell(let cell):
                if seenRefs.insert(ObjectIdentifier(cell)).inserted {
                    pushValue(cell.value)
                }
            case .heapBox(let box):
                if !box.isCleanedUp && seenRefs.insert(ObjectIdentifier(box)).inserted {
                    pushValue(box.value)
                }
            case .syncBoxField(let box, let idx):
                pushValue(box.getField(idx))
            case .regionSlot(let slot):
                if slot.region === targetRegion {
                    if visited.insert(ObjectIdentifier(slot)).inserted {
                        pushValue(slot.value)
                    }
                } else if slot.isAlive && seenRefs.insert(ObjectIdentifier(slot)).inserted {
                    pushValue(slot.value)
                }
            case .field(let parent, _), .bufferElement(let parent, _):
                pushRef(parent)
            }
        }

        for frame in callStack {
            for v in frame.registers { pushValue(v) }
            for cell in frame.captures { pushRef(.captureCell(cell)) }
        }
        for entry in regionStack {
            pushValue(entry.rootSource)
        }
        let globalSnap = globals.snapshot()
        for gv in globalSnap.values {
            if let v = gv { pushValue(v) }
        }
        if let extraRoot {
            pushValue(extraRoot)
        }

        while let val = worklist.popLast() {
            switch val {
            case .structVal(_, let fields), .objectVal(_, let fields), .unionVal(_, _, let fields):
                for f in fields { pushValue(f) }
            case .isolatedObject(_, let fields, _):
                for f in fields { pushValue(f) }
            case .buffer(let elems, _):
                for e in elems {
                    if let elem = e { pushValue(elem) }
                }
            case .closure(_, let caps):
                for cell in caps { pushRef(.captureCell(cell)) }
            case .captureCell(let cell):
                pushRef(.captureCell(cell))
            case .ref(let r):
                pushRef(r)
            case .pointer(_, let target):
                switch target {
                case .heapBox(let box):
                    pushRef(.heapBox(box))
                case .ref(let r):
                    pushRef(r)
                case .regionSlot(let slot):
                    pushRef(.regionSlot(slot))
                }
            default:
                break
            }
        }

        targetRegion.sweep(keeping: visited)
    }

    // MARK: - Intrinsics

    private func extractBufferPointerTarget(_ val: VMValue) throws -> VMPointerTarget {
        switch val {
        case .pointer(_, let target): return target
        case .ref(let r): return .ref(r)
        default:
            throw LilaRuntimeError.typeMismatch(expected: "local mut ptr __Buffer", actual: val.typeName(in: module))
        }
    }

    private func handleIntrinsic(
        op: IRIntrinsic,
        args: [VMValue],
        dstReg: IRReg,
        frame: VMCallFrame
    ) throws -> VMSuspension? {
        switch op {
        case .trap:
            guard case .string(let msg) = args[0] else {
                throw LilaRuntimeError.typeMismatch(expected: "String", actual: args[0].typeName(in: module))
            }
            if mode.isComptime {
                throw LilaCompileError.comptimeError(msg)
            }
            throw LilaRuntimeError.trap(msg)

        case .bufAlloc:
            guard case .int64(let cap) = args[0] else {
                throw LilaRuntimeError.typeMismatch(expected: "Int64", actual: args[0].typeName(in: module))
            }
            guard cap >= 0 else {
                if mode.isComptime { throw LilaCompileError.comptimeError("negative buffer capacity \(cap)") }
                throw LilaRuntimeError.trap("negative buffer capacity \(cap)")
            }
            frame.registers[dstReg] = .buffer(elements: Array(repeating: nil, count: Int(cap)), capacity: Int(cap))

        case .bufGet:
            let bufVal: VMValue
            if case .pointer(_, let ptrTarget) = args[0] {
                bufVal = try Self.readPointerTarget(ptrTarget)
            } else {
                bufVal = args[0]
            }
            guard case .buffer(let elems, _) = bufVal, case .int64(let idx) = args[1] else {
                throw LilaRuntimeError.typeMismatch(expected: "__Buffer/Int64", actual: bufVal.typeName(in: module))
            }
            guard idx >= 0 && Int(idx) < elems.count else {
                let msg = "buffer index \(idx) out of bounds"
                if mode.isComptime { throw LilaCompileError.comptimeError(msg) }
                throw LilaRuntimeError.trap(msg)
            }
            guard let val = elems[Int(idx)] else {
                let msg = "read of uninitialized buffer element at index \(idx)"
                if mode.isComptime { throw LilaCompileError.comptimeError(msg) }
                throw LilaRuntimeError.trap(msg)
            }
            frame.registers[dstReg] = val

        case .bufSetMut:
            let ptrTarget = try extractBufferPointerTarget(args[0])
            let deref = try Self.readPointerTarget(ptrTarget)
            guard case .buffer(var elems, let cap) = deref, case .int64(let idx) = args[1] else {
                throw LilaRuntimeError.typeMismatch(expected: "__Buffer/Int64", actual: deref.typeName(in: module))
            }
            guard idx >= 0 && Int(idx) < elems.count else {
                let msg = "buffer index \(idx) out of bounds"
                if mode.isComptime { throw LilaCompileError.comptimeError(msg) }
                throw LilaRuntimeError.trap(msg)
            }
            if let oldVal = elems[Int(idx)] {
                dropStack.append(.dropValue(oldVal))
                try drainDrops()
            }
            elems[Int(idx)] = args[2]
            try Self.writePointerTarget(ptrTarget, value: VMValue.buffer(elements: elems, capacity: cap))
            frame.registers[dstReg] = .void

        case .bufSet:
            if case .pointer(_, let ptrTarget) = args[0] {
                let deref = try Self.readPointerTarget(ptrTarget)
                guard case .buffer(var elems, let cap) = deref, case .int64(let idx) = args[1] else {
                    throw LilaRuntimeError.typeMismatch(expected: "__Buffer/Int64", actual: deref.typeName(in: module))
                }
                guard idx >= 0 && Int(idx) < elems.count else {
                    let msg = "buffer index \(idx) out of bounds"
                    if mode.isComptime { throw LilaCompileError.comptimeError(msg) }
                    throw LilaRuntimeError.trap(msg)
                }
                if let oldVal = elems[Int(idx)] {
                    dropStack.append(.dropValue(oldVal))
                    try drainDrops()
                }
                elems[Int(idx)] = args[2]
                try Self.writePointerTarget(ptrTarget, value: VMValue.buffer(elements: elems, capacity: cap))
                frame.registers[dstReg] = .void
                return nil
            }
            guard case .buffer(var elems, let cap) = args[0], case .int64(let idx) = args[1] else {
                throw LilaRuntimeError.typeMismatch(expected: "__Buffer/Int64", actual: args[0].typeName(in: module))
            }
            guard idx >= 0 && Int(idx) < elems.count else {
                let msg = "buffer index \(idx) out of bounds"
                if mode.isComptime { throw LilaCompileError.comptimeError(msg) }
                throw LilaRuntimeError.trap(msg)
            }
            if let oldVal = elems[Int(idx)] {
                dropStack.append(.dropValue(oldVal))
                try drainDrops()
            }
            elems[Int(idx)] = args[2]
            frame.registers[dstReg] = .buffer(elements: elems, capacity: cap)

        case .bufClear:
            guard case .buffer(var elems, let cap) = args[0], case .int64(let idx) = args[1] else {
                throw LilaRuntimeError.typeMismatch(expected: "__Buffer/Int64", actual: args[0].typeName(in: module))
            }
            guard idx >= 0 && Int(idx) < elems.count else {
                let msg = "buffer index \(idx) out of bounds"
                if mode.isComptime { throw LilaCompileError.comptimeError(msg) }
                throw LilaRuntimeError.trap(msg)
            }
            elems[Int(idx)] = nil
            frame.registers[dstReg] = .buffer(elements: elems, capacity: cap)

        case .bufClearMut:
            let ptrTarget = try extractBufferPointerTarget(args[0])
            let deref = try Self.readPointerTarget(ptrTarget)
            guard case .buffer(var elems, let cap) = deref, case .int64(let idx) = args[1] else {
                throw LilaRuntimeError.typeMismatch(expected: "__Buffer/Int64", actual: deref.typeName(in: module))
            }
            guard idx >= 0 && Int(idx) < elems.count else {
                let msg = "buffer index \(idx) out of bounds"
                if mode.isComptime { throw LilaCompileError.comptimeError(msg) }
                throw LilaRuntimeError.trap(msg)
            }
            if let oldVal = elems[Int(idx)] {
                dropStack.append(.dropValue(oldVal))
                try drainDrops()
            }
            elems[Int(idx)] = nil
            try Self.writePointerTarget(ptrTarget, value: .buffer(elements: elems, capacity: cap))
            frame.registers[dstReg] = .void

        case .bufLen:
            let bufVal: VMValue
            if case .pointer(_, let ptrTarget) = args[0] {
                bufVal = try Self.readPointerTarget(ptrTarget)
            } else {
                bufVal = args[0]
            }
            guard case .buffer(_, let cap) = bufVal else {
                throw LilaRuntimeError.typeMismatch(expected: "__Buffer", actual: bufVal.typeName(in: module))
            }
            frame.registers[dstReg] = .int64(Int64(cap))

        case .bufAt, .bufAtMut:
            guard case .pointer(let bufKind, let ptrTarget) = args[0] else {
                throw LilaRuntimeError.typeMismatch(expected: "local ptr __Buffer", actual: args[0].typeName(in: module))
            }
            let bufVal = try Self.readPointerTarget(ptrTarget)
            guard case .buffer(let elems, _) = bufVal, case .int64(let idx) = args[1] else {
                throw LilaRuntimeError.typeMismatch(expected: "__Buffer/Int64", actual: bufVal.typeName(in: module))
            }
            guard idx >= 0 && Int(idx) < elems.count else {
                let msg = "buffer index \(idx) out of bounds"
                if mode.isComptime { throw LilaCompileError.comptimeError(msg) }
                throw LilaRuntimeError.trap(msg)
            }
            guard elems[Int(idx)] != nil else {
                let msg = "borrow of uninitialized buffer element at index \(idx)"
                if mode.isComptime { throw LilaCompileError.comptimeError(msg) }
                throw LilaRuntimeError.trap(msg)
            }
            let parentRef: VMRef
            switch ptrTarget {
            case .ref(let r): parentRef = r
            case .heapBox(let b): parentRef = .heapBox(b)
            case .regionSlot(let s): parentRef = .regionSlot(s)
            }
            let outMut = (op == .bufAtMut) && bufKind.isMutable
            frame.registers[dstReg] = .pointer(
                kind: .local(isMultiple: false, isMutable: outMut),
                target: .ref(.bufferElement(parent: parentRef, index: Int(idx)))
            )

        case .bufSwap:
            let ptrTarget = try extractBufferPointerTarget(args[0])
            let bufVal = try Self.readPointerTarget(ptrTarget)
            guard case .buffer(var elems, let cap) = bufVal,
                  case .int64(let i) = args[1],
                  case .int64(let j) = args[2] else {
                throw LilaRuntimeError.typeMismatch(expected: "__Buffer/Int64/Int64", actual: bufVal.typeName(in: module))
            }
            guard i >= 0 && Int(i) < elems.count && j >= 0 && Int(j) < elems.count else {
                let msg = "buffer swap indices \(i), \(j) out of bounds"
                if mode.isComptime { throw LilaCompileError.comptimeError(msg) }
                throw LilaRuntimeError.trap(msg)
            }
            if i != j {
                elems.swapAt(Int(i), Int(j))
                try Self.writePointerTarget(ptrTarget, value: .buffer(elements: elems, capacity: cap))
            }
            frame.registers[dstReg] = .void

        case .bufResize:
            let ptrTarget = try extractBufferPointerTarget(args[0])
            let deref = try Self.readPointerTarget(ptrTarget)
            guard case .buffer(let elems, _) = deref,
                  case .int64(let len) = args[1],
                  case .int64(let newCap) = args[2] else {
                throw LilaRuntimeError.typeMismatch(expected: "__Buffer/Int64/Int64", actual: deref.typeName(in: module))
            }
            guard newCap >= 0 && len >= 0 && Int(len) <= elems.count && Int(len) <= Int(newCap) else {
                let msg = "invalid __bufResize parameters len=\(len) newCap=\(newCap)"
                if mode.isComptime { throw LilaCompileError.comptimeError(msg) }
                throw LilaRuntimeError.trap(msg)
            }
            var newElems: [VMValue?] = Array(repeating: nil, count: Int(newCap))
            for k in 0..<Int(len) {
                newElems[k] = elems[k]
            }
            try Self.writePointerTarget(ptrTarget, value: .buffer(elements: newElems, capacity: Int(newCap)))
            frame.registers[dstReg] = .void

        case .bufTake:
            let ptrTarget = try extractBufferPointerTarget(args[0])
            let bufVal = try Self.readPointerTarget(ptrTarget)
            guard case .buffer(var elems, let cap) = bufVal, case .int64(let idx) = args[1] else {
                throw LilaRuntimeError.typeMismatch(expected: "__Buffer/Int64", actual: bufVal.typeName(in: module))
            }
            guard idx >= 0 && Int(idx) < elems.count, let taken = elems[Int(idx)] else {
                let msg = "buffer take index \(idx) out of bounds or uninitialized"
                if mode.isComptime { throw LilaCompileError.comptimeError(msg) }
                throw LilaRuntimeError.trap(msg)
            }
            elems[Int(idx)] = nil
            try Self.writePointerTarget(ptrTarget, value: .buffer(elements: elems, capacity: cap))
            frame.registers[dstReg] = taken

        case .bufShiftRight:
            let ptrTarget = try extractBufferPointerTarget(args[0])
            let bufVal = try Self.readPointerTarget(ptrTarget)
            guard case .buffer(var elems, let cap) = bufVal,
                  case .int64(let fromIdx) = args[1],
                  case .int64(let len) = args[2] else {
                throw LilaRuntimeError.typeMismatch(expected: "__Buffer/Int64/Int64", actual: bufVal.typeName(in: module))
            }
            guard fromIdx >= 0 && len >= fromIdx && Int(len) + 1 <= elems.count else {
                let msg = "buffer shiftRight range \(fromIdx)..\(len) out of bounds"
                if mode.isComptime { throw LilaCompileError.comptimeError(msg) }
                throw LilaRuntimeError.trap(msg)
            }
            var k = Int(len)
            while k > Int(fromIdx) {
                elems[k] = elems[k - 1]
                k -= 1
            }
            elems[Int(fromIdx)] = nil
            try Self.writePointerTarget(ptrTarget, value: .buffer(elements: elems, capacity: cap))
            frame.registers[dstReg] = .void

        case .bufShiftLeft:
            let ptrTarget = try extractBufferPointerTarget(args[0])
            let bufVal = try Self.readPointerTarget(ptrTarget)
            guard case .buffer(var elems, let cap) = bufVal,
                  case .int64(let fromIdx) = args[1],
                  case .int64(let len) = args[2] else {
                throw LilaRuntimeError.typeMismatch(expected: "__Buffer/Int64/Int64", actual: bufVal.typeName(in: module))
            }
            guard fromIdx >= 0 && len > fromIdx && Int(len) <= elems.count else {
                let msg = "buffer shiftLeft range \(fromIdx)..\(len) out of bounds"
                if mode.isComptime { throw LilaCompileError.comptimeError(msg) }
                throw LilaRuntimeError.trap(msg)
            }
            var k = Int(fromIdx)
            while k + 1 < Int(len) {
                elems[k] = elems[k + 1]
                k += 1
            }
            elems[Int(len) - 1] = nil
            try Self.writePointerTarget(ptrTarget, value: .buffer(elements: elems, capacity: cap))
            frame.registers[dstReg] = .void

        case .bufMutDup:
            frame.registers[dstReg] = args[0]

        case .bufEmpty:
            frame.registers[dstReg] = .pointer(
                kind: .local(isMultiple: false, isMutable: false),
                target: .heapBox(VMHeapBox(.buffer(elements: [], capacity: 0)))
            )

        case .formatValue:
            let str = args[0].format(in: module) { ref in
                (try? Self.readRefStatic(ref)) ?? .void
            }
            frame.registers[dstReg] = .string(str)

        case .builtinCompare:
            func unwrap(_ v: VMValue) throws -> VMValue {
                if case .pointer(_, let target) = v {
                    switch target {
                    case .heapBox(let b): return b.value
                    case .ref(let r): return try Self.readRefStatic(r)
                    case .regionSlot(let s): return s.value
                    }
                }
                return v
            }
            let l = try unwrap(args[0])
            let r = try unwrap(args[1])
            guard let res = VMValue.builtInCompare(l, r) else {
                throw LilaRuntimeError.typeMismatch(expected: l.typeName(in: module), actual: r.typeName(in: module))
            }
            frame.registers[dstReg] = .int64(res)

        case .builtinHash:
            let v: VMValue
            if case .pointer(_, let target) = args[0] {
                switch target {
                case .heapBox(let b): v = b.value
                case .ref(let r): v = try Self.readRefStatic(r)
                case .regionSlot(let s): v = s.value
                }
            } else {
                v = args[0]
            }
            guard let h = VMValue.builtInHash(v) else {
                throw LilaRuntimeError.typeMismatch(expected: "Hashable built-in value", actual: v.typeName(in: module))
            }
            frame.registers[dstReg] = .uint64(h)

        case .executeInvocation:
            if mode.isComptime {
                throw LilaCompileError.comptimeUnsupportedOperation("'__executeInvocation' cannot execute at compile time")
            }
            guard case .pointer(_, let ptrTarget) = args[0],
                  case .heapBox(let ptrBox) = ptrTarget,
                  case .invocation(let invBox) = ptrBox.value else {
                throw LilaRuntimeError.typeMismatch(expected: "single ptr Invocation", actual: args[0].typeName(in: module))
            }
            ptrBox.isCleanedUp = true
            guard let (fnID, caps, invArgs) = invBox.consume() else {
                throw LilaRuntimeError.invalidControlFlow("invocation has already been consumed")
            }
            let borrowedDrops = collectInvocationBorrowedDrops(funcID: fnID, args: invArgs)
            try pushCallFrame(
                funcID: fnID,
                captures: caps,
                args: invArgs,
                dstReg: dstReg,
                invocationBorrowedDrops: borrowedDrops
            )

        case .spawnUnchecked:
            guard case .runtime(let outputHandler) = mode else {
                throw LilaCompileError.comptimeUnsupportedOperation("'__spawnUnchecked' cannot execute at compile time")
            }
            guard case .pointer(_, let ptrTarget) = args[0],
                  case .heapBox(let ptrBox) = ptrTarget,
                  case .invocation(let invBox) = ptrBox.value else {
                throw LilaRuntimeError.typeMismatch(expected: "single ptr Invocation", actual: args[0].typeName(in: module))
            }
            ptrBox.isCleanedUp = true
            guard let (fnID, caps, invArgs) = invBox.consume() else {
                throw LilaRuntimeError.invalidControlFlow("invocation has already been consumed")
            }
            let coordinator = LilaTaskContext.coordinator ?? LilaThreadCoordinator()
            let (threadId, threadName) = coordinator.allocateThread()
            let handleBox = VMThreadHandleBox(returnType: invBox.returnType, threadName: threadName)
            let sharedModule = self.module
            let sharedGlobals = self.globals

            let task = Task.detached(priority: nil) { () async throws -> VMValue in
                return try await LilaTaskContext.$coordinator.withValue(coordinator) {
                    try await LilaTaskContext.$threadName.withValue(threadName) {
                        defer { coordinator.unregisterTask(id: threadId) }
                        let workerVM = LilaVM(
                            module: sharedModule,
                            mode: .runtime(output: outputHandler),
                            globals: sharedGlobals,
                            runtimeHost: self.runtimeHost
                        )
                        do {
                            let result = try await workerVM.runAsync(funcID: fnID, captures: caps, args: invArgs)
                            let borrowedDrops = workerVM.collectInvocationBorrowedDrops(funcID: fnID, args: invArgs)
                            if !borrowedDrops.isEmpty {
                                for v in borrowedDrops {
                                    workerVM.dropStack.append(.dropValue(v))
                                }
                                try workerVM.drainDrops()
                                while !workerVM.callStack.isEmpty {
                                    _ = try await workerVM.runUntilSuspendStep()
                                }
                            }
                            if handleBox.finish(with: result) {
                                // Handle was already detached: run a cleanup drop for the orphaned result!
                                let cleanerVM = LilaVM(module: sharedModule, mode: .runtime(output: outputHandler), globals: sharedGlobals, runtimeHost: self.runtimeHost)
                                cleanerVM.dropStack.append(.dropValue(result))
                                try cleanerVM.drainDrops()
                                while !cleanerVM.callStack.isEmpty {
                                    _ = try await cleanerVM.runUntilSuspendStep()
                                }
                            }
                            return result
                        } catch is CancellationError {
                            let err = CancellationError()
                            handleBox.markFailed(with: err)
                            throw err
                        } catch {
                            let wrapped: LilaRuntimeError
                            if let existing = error as? LilaRuntimeError, case .threadError = existing {
                                wrapped = existing
                            } else {
                                wrapped = .threadError(thread: threadName, message: String(describing: error))
                            }
                            handleBox.markFailed(with: wrapped)
                            coordinator.recordFatalError(wrapped)
                            throw wrapped
                        }
                    }
                }
            }
            handleBox.attachTask(task)
            coordinator.registerCancelableTask(id: threadId) { task.cancel() }
            frame.registers[dstReg] = .pointer(kind: .single(isMutable: false), target: .heapBox(VMHeapBox(.threadHandle(handleBox))))

        case .joinThread:
            if mode.isComptime {
                throw LilaCompileError.comptimeUnsupportedOperation("'__joinThread' cannot execute at compile time")
            }
            guard case .pointer(_, let ptrTarget) = args[0],
                  case .heapBox(let ptrBox) = ptrTarget,
                  case .threadHandle(let handleBox) = ptrBox.value else {
                throw LilaRuntimeError.typeMismatch(expected: "single ptr LiThreadHandle", actual: args[0].typeName(in: module))
            }
            ptrBox.isCleanedUp = true
            return .joinThread(handleBox, dstReg)

        default:
            frame.registers[dstReg] = try executeScalarStdlibIntrinsic(op: op, args: args)
        }
        return nil
    }

    private func executeScalarStdlibIntrinsic(op: IRIntrinsic, args: [VMValue]) throws -> VMValue {
        let scalarArgs: [LilaStdlibIntrinsics.ScalarValue] = try args.map { (arg: VMValue) throws -> LilaStdlibIntrinsics.ScalarValue in
            let unwrapped: VMValue
            if case .pointer(_, let ptrTarget) = arg {
                unwrapped = try Self.readPointerTarget(ptrTarget)
            } else {
                unwrapped = arg
            }
            switch unwrapped {
            case .void: return .void
            case .bool(let b): return .bool(b)
            case .int64(let n): return .int64(n)
            case .uint64(let u): return .uint64(u)
            case .float64(let d): return .float64(d)
            case .string(let s): return .string(s)
            default: return .void
            }
        }
        let result: LilaStdlibIntrinsics.ScalarValue
        do {
            if let pureRes = try LilaStdlibIntrinsics.executePureScalarIntrinsic(name: op.rawValue, args: scalarArgs) {
                result = pureRes
            } else if mode.isComptime {
                throw LilaCompileError.comptimeUnsupportedOperation("'\(op.rawValue)' cannot execute at compile time")
            } else if let effRes = try LilaStdlibIntrinsics.executeEffectfulScalarIntrinsic(
                name: op.rawValue,
                args: scalarArgs,
                host: runtimeHost
            ) {
                result = effRes
            } else {
                throw LilaRuntimeError.undefinedFunction(op.rawValue)
            }
        } catch let trap as LilaIntrinsicTrap {
            switch trap {
            case .trapped(let msg):
                if mode.isComptime {
                    throw LilaCompileError.comptimeError(msg)
                }
                throw LilaRuntimeError.invalidControlFlow("runtime trap: \(msg)")
            }
        }
        switch result {
        case .void: return .void
        case .bool(let b): return .bool(b)
        case .int64(let n): return .int64(n)
        case .uint64(let u): return .uint64(u)
        case .float64(let d): return .float64(d)
        case .string(let s): return .string(s)
        case .stringBuffer(let items):
            return .buffer(elements: items.map { VMValue.string($0) }, capacity: items.count)
        }
    }

    private func runUntilSuspendStep() async throws -> VMValue {
        while true {
            switch try runUntilSuspend() {
            case .completed(let val):
                return val
            case .suspend(let susp):
                switch susp {
                case .yield:
                    await Task.yield()
                case .lockMonitor(let box, let threadName):
                    await box.monitor.lock(for: threadName)
                    if let frame = callStack.last {
                        frame.heldMonitors.append(box)
                    }
                case .joinThread(let handleBox, let dstReg):
                    let joinedVal: VMValue
                    switch try handleBox.beginJoin() {
                    case .immediate(let v):
                        joinedVal = v
                    case .awaitTask(let task):
                        defer { handleBox.endJoin() }
                        joinedVal = try await task.value
                    }
                    if let frame = callStack.last {
                        frame.registers[dstReg] = joinedVal
                    }
                }
            }
        }
    }

    // MARK: - Ref Read/Write

    public static func readPointerTarget(_ target: VMPointerTarget) throws -> VMValue {
        switch target {
        case .heapBox(let b):
            return b.value
        case .ref(let r):
            return try readRefStatic(r)
        case .regionSlot(let s):
            guard s.isAlive && s.region?.isDisposed == false else {
                throw LilaRuntimeError.invalidControlFlow("dangling isolated pointer access")
            }
            return s.value
        }
    }

    public static func writePointerTarget(_ target: VMPointerTarget, value: VMValue) throws {
        switch target {
        case .heapBox(let b):
            b.value = value
        case .ref(let r):
            try writeRefStatic(r, value: value)
        case .regionSlot(let s):
            guard s.isAlive && s.region?.isDisposed == false else {
                throw LilaRuntimeError.invalidControlFlow("dangling isolated pointer write")
            }
            s.value = value
        }
    }

    public static func readRefStatic(_ ref: VMRef) throws -> VMValue {
        switch ref {
        case .frameReg(let frame, let reg):
            return frame.registers[reg]
        case .global(let storage, let gid):
            return storage.get(gid) ?? .void
        case .captureCell(let cell):
            return cell.value
        case .heapBox(let box):
            return box.value
        case .syncBoxField(let box, let idx):
            return box.getField(idx)
        case .regionSlot(let slot):
            guard slot.isAlive && slot.region?.isDisposed == false else {
                throw LilaRuntimeError.invalidControlFlow("dangling isolated pointer access")
            }
            return slot.value
        case .field(let parent, let idx):
            let pVal = try readRefStatic(parent)
            switch pVal {
            case .structVal(_, let fields), .objectVal(_, let fields), .isolatedObject(_, let fields, _):
                return fields[idx]
            case .syncObject(_, let box):
                return box.getField(idx)
            default:
                throw LilaRuntimeError.typeMismatch(expected: "struct or object", actual: "non-aggregate")
            }
        case .bufferElement(let parent, let idx):
            let pVal = try readRefStatic(parent)
            guard case .buffer(let elems, _) = pVal, idx >= 0 && idx < elems.count, let val = elems[idx] else {
                throw LilaRuntimeError.trap("invalid buffer element borrow read at index \(idx)")
            }
            return val
        }
    }

    public static func writeRefStatic(_ ref: VMRef, value: VMValue) throws {
        switch ref {
        case .frameReg(let frame, let reg):
            frame.registers[reg] = value
        case .global(let storage, let gid):
            storage.set(gid, value: value)
        case .captureCell(let cell):
            cell.value = value
        case .heapBox(let box):
            box.value = value
        case .syncBoxField(let box, let idx):
            box.setField(idx, value: value)
        case .regionSlot(let slot):
            guard slot.isAlive && slot.region?.isDisposed == false else {
                throw LilaRuntimeError.invalidControlFlow("dangling isolated pointer write")
            }
            slot.value = value
        case .field(let parent, let idx):
            let pVal = try readRefStatic(parent)
            switch pVal {
            case .structVal(let tid, var fields):
                fields[idx] = value
                try writeRefStatic(parent, value: .structVal(typeID: tid, fields: fields))
            case .objectVal(let tid, var fields):
                fields[idx] = value
                try writeRefStatic(parent, value: .objectVal(typeID: tid, fields: fields))
            case .isolatedObject(let tid, var fields, let region):
                fields[idx] = value
                try writeRefStatic(parent, value: .isolatedObject(typeID: tid, fields: fields, region: region))
            case .syncObject(_, let box):
                box.setField(idx, value: value)
            default:
                throw LilaRuntimeError.typeMismatch(expected: "struct or object", actual: "non-aggregate")
            }
        case .bufferElement(let parent, let idx):
            let pVal = try readRefStatic(parent)
            guard case .buffer(var elems, let cap) = pVal, idx >= 0 && idx < elems.count else {
                throw LilaRuntimeError.trap("invalid buffer element borrow write at index \(idx)")
            }
            elems[idx] = value
            try writeRefStatic(parent, value: .buffer(elements: elems, capacity: cap))
        }
    }

    // MARK: - Arithmetic, Unary & Numeric Conversion Helpers

    private func vmValue(from c: IRConst) -> VMValue {
        switch c {
        case .int8(let v): return .int8(v)
        case .int16(let v): return .int16(v)
        case .int32(let v): return .int32(v)
        case .int64(let v): return .int64(v)
        case .uint8(let v): return .uint8(v)
        case .uint16(let v): return .uint16(v)
        case .uint32(let v): return .uint32(v)
        case .uint64(let v): return .uint64(v)
        case .float32(let v): return .float32(v)
        case .float64(let v): return .float64(v)
        case .string(let s): return .string(s)
        case .bool(let b): return .bool(b)
        case .void: return .void
        case .uninitialized: return .uninitialized
        case .invocationInfo(let d): return .invocationInfo(d)
        }
    }

    private func evalUnary(_ op: LilaUnaryOp, _ val: VMValue) throws -> VMValue {
        switch op {
        case .not:
            guard case .bool(let b) = val else {
                throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: val.typeName(in: module))
            }
            return .bool(!b)
        case .bitNot:
            switch val {
            case .int8(let n): return .int8(~n)
            case .int16(let n): return .int16(~n)
            case .int32(let n): return .int32(~n)
            case .int64(let n): return .int64(~n)
            case .uint8(let n): return .uint8(~n)
            case .uint16(let n): return .uint16(~n)
            case .uint32(let n): return .uint32(~n)
            case .uint64(let n): return .uint64(~n)
            default:
                throw LilaRuntimeError.typeMismatch(expected: "integer", actual: val.typeName(in: module))
            }
        case .negate:
            switch val {
            case .int8(let n):
                let (res, ov) = (0 as Int8).subtractingReportingOverflow(n)
                if ov { throw mode.isComptime ? LilaCompileError.comptimeError("integer overflow during compile-time evaluation") : LilaRuntimeError.integerOverflow }
                return .int8(res)
            case .int16(let n):
                let (res, ov) = (0 as Int16).subtractingReportingOverflow(n)
                if ov { throw mode.isComptime ? LilaCompileError.comptimeError("integer overflow during compile-time evaluation") : LilaRuntimeError.integerOverflow }
                return .int16(res)
            case .int32(let n):
                let (res, ov) = (0 as Int32).subtractingReportingOverflow(n)
                if ov { throw mode.isComptime ? LilaCompileError.comptimeError("integer overflow during compile-time evaluation") : LilaRuntimeError.integerOverflow }
                return .int32(res)
            case .int64(let n):
                let (res, ov) = (0 as Int64).subtractingReportingOverflow(n)
                if ov { throw mode.isComptime ? LilaCompileError.comptimeError("integer overflow during compile-time evaluation") : LilaRuntimeError.integerOverflow }
                return .int64(res)
            case .float32(let f): return .float32(-f)
            case .float64(let d): return .float64(-d)
            default:
                throw LilaRuntimeError.typeMismatch(expected: "signed numeric type", actual: val.typeName(in: module))
            }
        }
    }

    private func checkedIntBinary<T: FixedWidthInteger>(_ op: LilaBinaryOp, _ l: T, _ r: T, typeName: String) throws -> T {
        func ovErr() -> Error {
            mode.isComptime ? LilaCompileError.comptimeError("integer overflow during compile-time evaluation") : LilaRuntimeError.integerOverflow
        }
        func divErr() -> Error {
            mode.isComptime ? LilaCompileError.comptimeError("division by zero during compile-time evaluation") : LilaRuntimeError.divisionByZero
        }
        func shiftErr() -> Error {
            mode.isComptime
                ? LilaCompileError.comptimeError("shift amount '\(r)' is out of range for '\(typeName)' (valid range: 0..<\(T.bitWidth))")
                : LilaRuntimeError.invalidShiftAmount(amount: String(r), type: typeName, bitWidth: T.bitWidth)
        }
        switch op {
        case .add:
            let (res, ov) = l.addingReportingOverflow(r)
            if ov { throw ovErr() }
            return res
        case .subtract:
            let (res, ov) = l.subtractingReportingOverflow(r)
            if ov { throw ovErr() }
            return res
        case .multiply:
            let (res, ov) = l.multipliedReportingOverflow(by: r)
            if ov { throw ovErr() }
            return res
        case .intDivide:
            if r == 0 { throw divErr() }
            let (res, ov) = l.dividedReportingOverflow(by: r)
            if ov { throw ovErr() }
            return res
        case .intModulo:
            if r == 0 { throw divErr() }
            let (res, ov) = l.remainderReportingOverflow(dividingBy: r)
            if ov { throw ovErr() }
            return res
        case .bitAnd:
            return l & r
        case .bitOr:
            return l | r
        case .bitXor:
            return l ^ r
        case .shl:
            guard let shift = LilaIntegerOps.validateShiftAmount(r) else { throw shiftErr() }
            return LilaIntegerOps.logicalLeftShift(l, by: shift)
        case .shr:
            guard let shift = LilaIntegerOps.validateShiftAmount(r) else { throw shiftErr() }
            return LilaIntegerOps.logicalRightShift(l, by: shift)
        default:
            fatalError("unexpected int op")
        }
    }

    private func floatBinary<T: FloatingPoint>(_ op: LilaBinaryOp, _ l: T, _ r: T) throws -> T {
        switch op {
        case .add: return l + r
        case .subtract: return l - r
        case .multiply: return l * r
        case .divide:
            if r == 0 {
                throw mode.isComptime ? LilaCompileError.comptimeError("division by zero during compile-time evaluation") : LilaRuntimeError.divisionByZero
            }
            return l / r
        default:
            fatalError("unexpected float op")
        }
    }

    private func compareValues<T: Comparable>(_ op: LilaBinaryOp, _ l: T, _ r: T) -> Bool {
        switch op {
        case .lessThan: return l < r
        case .lessThanOrEqual: return l <= r
        case .greaterThan: return l > r
        case .greaterThanOrEqual: return l >= r
        default: return false
        }
    }

    private func evalBinary(_ op: LilaBinaryOp, _ lhs: VMValue, _ rhs: VMValue) throws -> VMValue {
        switch op {
        case .add, .subtract, .multiply:
            switch (lhs, rhs) {
            case (.int8(let l), .int8(let r)): return .int8(try checkedIntBinary(op, l, r, typeName: "Int8"))
            case (.int16(let l), .int16(let r)): return .int16(try checkedIntBinary(op, l, r, typeName: "Int16"))
            case (.int32(let l), .int32(let r)): return .int32(try checkedIntBinary(op, l, r, typeName: "Int32"))
            case (.int64(let l), .int64(let r)): return .int64(try checkedIntBinary(op, l, r, typeName: "Int64"))
            case (.uint8(let l), .uint8(let r)): return .uint8(try checkedIntBinary(op, l, r, typeName: "UInt8"))
            case (.uint16(let l), .uint16(let r)): return .uint16(try checkedIntBinary(op, l, r, typeName: "UInt16"))
            case (.uint32(let l), .uint32(let r)): return .uint32(try checkedIntBinary(op, l, r, typeName: "UInt32"))
            case (.uint64(let l), .uint64(let r)): return .uint64(try checkedIntBinary(op, l, r, typeName: "UInt64"))
            case (.float32(let l), .float32(let r)): return .float32(try floatBinary(op, l, r))
            case (.float64(let l), .float64(let r)): return .float64(try floatBinary(op, l, r))
            default:
                throw LilaRuntimeError.typeMismatch(expected: lhs.typeName(in: module), actual: rhs.typeName(in: module))
            }
        case .divide:
            switch (lhs, rhs) {
            case (.float32(let l), .float32(let r)): return .float32(try floatBinary(op, l, r))
            case (.float64(let l), .float64(let r)): return .float64(try floatBinary(op, l, r))
            default:
                throw LilaRuntimeError.typeMismatch(expected: "FloatingPoint", actual: lhs.typeName(in: module))
            }
        case .intDivide, .intModulo, .bitAnd, .bitOr, .bitXor, .shl, .shr:
            switch (lhs, rhs) {
            case (.int8(let l), .int8(let r)): return .int8(try checkedIntBinary(op, l, r, typeName: "Int8"))
            case (.int16(let l), .int16(let r)): return .int16(try checkedIntBinary(op, l, r, typeName: "Int16"))
            case (.int32(let l), .int32(let r)): return .int32(try checkedIntBinary(op, l, r, typeName: "Int32"))
            case (.int64(let l), .int64(let r)): return .int64(try checkedIntBinary(op, l, r, typeName: "Int64"))
            case (.uint8(let l), .uint8(let r)): return .uint8(try checkedIntBinary(op, l, r, typeName: "UInt8"))
            case (.uint16(let l), .uint16(let r)): return .uint16(try checkedIntBinary(op, l, r, typeName: "UInt16"))
            case (.uint32(let l), .uint32(let r)): return .uint32(try checkedIntBinary(op, l, r, typeName: "UInt32"))
            case (.uint64(let l), .uint64(let r)): return .uint64(try checkedIntBinary(op, l, r, typeName: "UInt64"))
            default:
                throw LilaRuntimeError.typeMismatch(expected: "integer", actual: lhs.typeName(in: module))
            }
        case .logicalXor:
            guard case .bool(let l) = lhs, case .bool(let r) = rhs else {
                throw LilaRuntimeError.typeMismatch(expected: "Bool", actual: lhs.typeName(in: module))
            }
            return .bool(l != r)
        case .concat:
            guard case .string(let l) = lhs, case .string(let r) = rhs else {
                throw LilaRuntimeError.typeMismatch(expected: "String", actual: lhs.typeName(in: module))
            }
            return .string(l + r)
        case .equal:
            return .bool(VMValue.equals(lhs, rhs, module: module))
        case .notEqual:
            return .bool(!VMValue.equals(lhs, rhs, module: module))
        case .lessThan, .lessThanOrEqual, .greaterThan, .greaterThanOrEqual:
            switch (lhs, rhs) {
            case (.int8(let l), .int8(let r)): return .bool(compareValues(op, l, r))
            case (.int16(let l), .int16(let r)): return .bool(compareValues(op, l, r))
            case (.int32(let l), .int32(let r)): return .bool(compareValues(op, l, r))
            case (.int64(let l), .int64(let r)): return .bool(compareValues(op, l, r))
            case (.uint8(let l), .uint8(let r)): return .bool(compareValues(op, l, r))
            case (.uint16(let l), .uint16(let r)): return .bool(compareValues(op, l, r))
            case (.uint32(let l), .uint32(let r)): return .bool(compareValues(op, l, r))
            case (.uint64(let l), .uint64(let r)): return .bool(compareValues(op, l, r))
            case (.float32(let l), .float32(let r)): return .bool(compareValues(op, l, r))
            case (.float64(let l), .float64(let r)): return .bool(compareValues(op, l, r))
            default:
                throw LilaRuntimeError.typeMismatch(expected: "numeric", actual: lhs.typeName(in: module))
            }
        case .logicalAnd, .logicalOr:
            fatalError("logical ops are lowered to branches")
        }
    }

    private func convertInt<S: BinaryInteger, T: FixedWidthInteger>(_ src: S, from: String, to: T.Type, toName: String) throws -> T {
        guard let converted = T(exactly: src) else {
            if mode.isComptime { throw LilaCompileError.comptimeError("conversion overflow to '\(toName)'") }
            throw LilaRuntimeError.conversionOverflow(from: from, to: toName)
        }
        return converted
    }

    private func convertFloatToInt(_ d: Double, from: String, to target: LilaType) throws -> VMValue {
        func ovErr() -> Error {
            mode.isComptime ? LilaCompileError.comptimeError("conversion overflow to '\(target.descriptionName)'") : LilaRuntimeError.conversionOverflow(from: from, to: target.descriptionName)
        }
        guard d.isFinite else { throw ovErr() }
        let truncated = d.rounded(.towardZero)
        switch target {
        case .int8:
            guard truncated >= -128.0 && truncated <= 127.0 else { throw ovErr() }
            return .int8(Int8(truncated))
        case .int16:
            guard truncated >= -32768.0 && truncated <= 32767.0 else { throw ovErr() }
            return .int16(Int16(truncated))
        case .int32:
            guard truncated >= -2147483648.0 && truncated <= 2147483647.0 else { throw ovErr() }
            return .int32(Int32(truncated))
        case .int64:
            guard truncated >= -9223372036854775808.0 && truncated < 9223372036854775808.0 else { throw ovErr() }
            return .int64(Int64(truncated))
        case .uint8:
            guard d >= 0.0 && truncated <= 255.0 else { throw ovErr() }
            return .uint8(UInt8(truncated))
        case .uint16:
            guard d >= 0.0 && truncated <= 65535.0 else { throw ovErr() }
            return .uint16(UInt16(truncated))
        case .uint32:
            guard d >= 0.0 && truncated <= 4294967295.0 else { throw ovErr() }
            return .uint32(UInt32(truncated))
        case .uint64:
            guard d >= 0.0 && truncated < 18446744073709551616.0 else { throw ovErr() }
            return .uint64(UInt64(truncated))
        default:
            throw LilaRuntimeError.typeMismatch(expected: target.descriptionName, actual: from)
        }
    }

    private func convertFromInteger<S: BinaryInteger>(_ src: S, fromName: String, to target: LilaType) throws -> VMValue {
        switch target {
        case .int8: return .int8(try convertInt(src, from: fromName, to: Int8.self, toName: "Int8"))
        case .int16: return .int16(try convertInt(src, from: fromName, to: Int16.self, toName: "Int16"))
        case .int32: return .int32(try convertInt(src, from: fromName, to: Int32.self, toName: "Int32"))
        case .int64: return .int64(try convertInt(src, from: fromName, to: Int64.self, toName: "Int64"))
        case .uint8: return .uint8(try convertInt(src, from: fromName, to: UInt8.self, toName: "UInt8"))
        case .uint16: return .uint16(try convertInt(src, from: fromName, to: UInt16.self, toName: "UInt16"))
        case .uint32: return .uint32(try convertInt(src, from: fromName, to: UInt32.self, toName: "UInt32"))
        case .uint64: return .uint64(try convertInt(src, from: fromName, to: UInt64.self, toName: "UInt64"))
        case .float32: return .float32(Float(src))
        case .float64: return .float64(Double(src))
        default:
            throw LilaRuntimeError.typeMismatch(expected: target.descriptionName, actual: fromName)
        }
    }

    private func convertNumeric(_ value: VMValue, to target: LilaType) throws -> VMValue {
        switch value {
        case .int8(let v):
            if target == .int8 { return value }
            return try convertFromInteger(v, fromName: "Int8", to: target)
        case .int16(let v):
            if target == .int16 { return value }
            return try convertFromInteger(v, fromName: "Int16", to: target)
        case .int32(let v):
            if target == .int32 { return value }
            return try convertFromInteger(v, fromName: "Int32", to: target)
        case .int64(let v):
            if target == .int64 { return value }
            return try convertFromInteger(v, fromName: "Int64", to: target)
        case .uint8(let v):
            if target == .uint8 { return value }
            return try convertFromInteger(v, fromName: "UInt8", to: target)
        case .uint16(let v):
            if target == .uint16 { return value }
            return try convertFromInteger(v, fromName: "UInt16", to: target)
        case .uint32(let v):
            if target == .uint32 { return value }
            return try convertFromInteger(v, fromName: "UInt32", to: target)
        case .uint64(let v):
            if target == .uint64 { return value }
            return try convertFromInteger(v, fromName: "UInt64", to: target)
        case .float32(let f):
            if target == .float32 { return value }
            if target == .float64 { return .float64(Double(f)) }
            return try convertFloatToInt(Double(f), from: "Float32", to: target)
        case .float64(let d):
            if target == .float64 { return value }
            if target == .float32 {
                let f = Float(d)
                if d.isFinite && !f.isFinite {
                    if mode.isComptime { throw LilaCompileError.comptimeError("conversion overflow to 'Float32'") }
                    throw LilaRuntimeError.conversionOverflow(from: "Float64", to: "Float32")
                }
                return .float32(f)
            }
            return try convertFloatToInt(d, from: "Float64", to: target)
        default:
            throw LilaRuntimeError.typeMismatch(expected: "numeric", actual: value.typeName(in: module))
        }
    }
}
